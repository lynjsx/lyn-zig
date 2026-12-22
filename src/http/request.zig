//! HTTP Request abstraction, query/cookie/header parsing, and multipart `UploadedFile`.
const std = @import("std");

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const UploadRules = struct {
    max_bytes: usize = 10 * 1024 * 1024, // 10 MiB default
    allowed_mimes: []const []const u8 = &.{},
    allowed_extensions: []const []const u8 = &.{},
    require_image: bool = false,
};

pub const UploadValidationError = error{
    FileTooLarge,
    EmptyFile,
    DisallowedMimeType,
    DisallowedExtension,
    NotAnImage,
};

pub const UploadedFile = struct {
    field_name: []const u8,
    filename: []const u8,
    content_type: []const u8,
    data: []const u8,

    pub fn size(self: UploadedFile) usize {
        return self.data.len;
    }

    /// The extension of the CLIENT's file name. Never use it to name stored files: see `sniffedExtension`.
    pub fn extension(self: UploadedFile) []const u8 {
        const dot = std.mem.lastIndexOfScalar(u8, self.filename, '.') orelse return "";
        if (dot + 1 >= self.filename.len) return "";
        return self.filename[dot + 1 ..];
    }

    /// Computes SHA-256 hex digest of the uploaded file payload.
    pub fn sha256Hex(self: UploadedFile) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.data, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// Sniffs common magic bytes for image validation.
    pub fn looksLikeImage(self: UploadedFile) bool {
        if (self.data.len >= 8 and std.mem.eql(u8, self.data[0..8], "\x89PNG\r\n\x1a\n")) return true;
        if (self.data.len >= 3 and self.data[0] == 0xFF and self.data[1] == 0xD8 and self.data[2] == 0xFF) return true;
        if (self.data.len >= 6 and (std.mem.eql(u8, self.data[0..6], "GIF87a") or std.mem.eql(u8, self.data[0..6], "GIF89a"))) return true;
        if (self.data.len >= 12 and std.mem.eql(u8, self.data[0..4], "RIFF") and std.mem.eql(u8, self.data[8..12], "WEBP")) return true;
        return false;
    }

    /// The type of the content, from its magic bytes (H-29). Content that is not a recognised binary format is
    /// `text/plain` when it is valid UTF-8 without NUL, else `application/octet-stream`: a client-declared
    /// `image/png` on a PHP script does not make it an image.
    pub fn sniffedMime(self: UploadedFile) []const u8 {
        const d = self.data;
        if (d.len >= 8 and std.mem.eql(u8, d[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
        if (d.len >= 3 and d[0] == 0xFF and d[1] == 0xD8 and d[2] == 0xFF) return "image/jpeg";
        if (d.len >= 6 and (std.mem.eql(u8, d[0..6], "GIF87a") or std.mem.eql(u8, d[0..6], "GIF89a"))) return "image/gif";
        if (d.len >= 12 and std.mem.eql(u8, d[0..4], "RIFF") and std.mem.eql(u8, d[8..12], "WEBP")) return "image/webp";
        if (d.len >= 5 and std.mem.eql(u8, d[0..5], "%PDF-")) return "application/pdf";
        if (d.len >= 4 and std.mem.eql(u8, d[0..4], "PK\x03\x04")) return "application/zip";
        if (std.mem.indexOfScalar(u8, d, 0) == null and std.unicode.utf8ValidateSlice(d)) return "text/plain";
        return "application/octet-stream";
    }

    /// Extension for storing the file, derived from the sniffed content type, never from the client name.
    pub fn sniffedExtension(self: UploadedFile) []const u8 {
        const m = self.sniffedMime();
        if (std.mem.eql(u8, m, "image/png")) return "png";
        if (std.mem.eql(u8, m, "image/jpeg")) return "jpg";
        if (std.mem.eql(u8, m, "image/gif")) return "gif";
        if (std.mem.eql(u8, m, "image/webp")) return "webp";
        if (std.mem.eql(u8, m, "application/pdf")) return "pdf";
        if (std.mem.eql(u8, m, "application/zip")) return "zip";
        if (std.mem.eql(u8, m, "text/plain")) return "txt";
        return "bin";
    }

    /// A random file name for storage: 32 hex characters + the sniffed extension (H-29).
    pub fn safeStoredName(self: UploadedFile, allocator: std.mem.Allocator, io: std.Io) ![]u8 {
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        return std.fmt.allocPrint(allocator, "{s}.{s}", .{ &hex, self.sniffedExtension() });
    }

    /// The client file name reduced to a safe display name: path, NUL/control characters and leading dots
    /// removed, at most 200 bytes. For showing to users, not for storage paths.
    pub fn safeFilename(self: UploadedFile, allocator: std.mem.Allocator) ![]u8 {
        var base = self.filename;
        if (std.mem.lastIndexOfAny(u8, base, "/\\")) |i| base = base[i + 1 ..];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (base) |c| {
            if (c < 0x20 or c == 0x7f or c == '"' or c == ':') continue;
            if (out.items.len == 0 and (c == '.' or c == ' ')) continue;
            if (out.items.len >= 200) break;
            try out.append(allocator, c);
        }
        if (out.items.len == 0) try out.appendSlice(allocator, "file");
        return out.toOwnedSlice(allocator);
    }

    pub fn validate(self: UploadedFile, rules: UploadRules) UploadValidationError!void {
        if (self.data.len == 0) return error.EmptyFile;
        if (rules.max_bytes > 0 and self.data.len > rules.max_bytes) return error.FileTooLarge;

        if (rules.allowed_mimes.len > 0) {
            // Checked against the sniffed type (H-29); the client's Content-Type is not trusted.
            const actual = self.sniffedMime();
            var matched = false;
            for (rules.allowed_mimes) |m| {
                if (std.ascii.eqlIgnoreCase(actual, m)) {
                    matched = true;
                    break;
                }
                // Support wildcard like "image/*"
                if (std.mem.endsWith(u8, m, "/*")) {
                    const prefix = m[0 .. m.len - 1];
                    if (actual.len >= prefix.len and std.ascii.eqlIgnoreCase(actual[0..prefix.len], prefix)) {
                        matched = true;
                        break;
                    }
                }
            }
            if (!matched) return error.DisallowedMimeType;
        }

        if (rules.allowed_extensions.len > 0) {
            const ext = self.extension();
            var matched = false;
            for (rules.allowed_extensions) |allowed| {
                const clean = if (allowed.len > 0 and allowed[0] == '.') allowed[1..] else allowed;
                if (std.ascii.eqlIgnoreCase(ext, clean)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return error.DisallowedExtension;
        }

        if (rules.require_image and !self.looksLikeImage()) {
            return error.NotAnImage;
        }
    }

    /// Writes the file to `dest_path`, which must be a path the application chose (see `safeStoredName`):
    /// `..` segments, NUL and control characters are refused. Created 0600.
    pub fn saveTo(self: UploadedFile, io: std.Io, dest_path: []const u8) !void {
        if (dest_path.len == 0) return error.InvalidPath;
        var segs = std.mem.splitAny(u8, dest_path, "/\\");
        while (segs.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return error.InvalidPath;
            for (seg) |c| if (c < 0x20 or c == 0x7f) return error.InvalidPath;
        }
        if (std.fs.path.dirname(dest_path)) |parent| {
            if (parent.len > 0) {
                try std.Io.Dir.cwd().createDirPath(io, parent);
            }
        }
        var f = try std.Io.Dir.cwd().createFile(io, dest_path, .{ .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, self.data);
    }
};

/// Limits on multipart bodies (H-06).
pub const max_multipart_parts: usize = 100;
pub const max_multipart_fields: usize = 1000;

/// Limits on JSON request bodies (H-36).
pub const max_json_depth: usize = 128;
pub const max_json_keys: usize = 10_000;

/// One pass over the raw text, before std.json builds anything. Invalid JSON is left for the parser to refuse.
pub fn checkJsonShape(body: []const u8) error{ JsonTooDeep, JsonTooManyKeys }!void {
    var keys: [max_json_depth + 1]usize = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) switch (body[i]) {
        '"' => {
            i += 1;
            while (i < body.len and body[i] != '"') : (i += 1) {
                if (body[i] == '\\') i += 1;
            }
        },
        '{', '[' => {
            if (depth == max_json_depth) return error.JsonTooDeep;
            depth += 1;
            keys[depth] = 0;
        },
        '}', ']' => depth -|= 1,
        ':' => if (depth > 0) {
            keys[depth] += 1;
            if (keys[depth] > max_json_keys) return error.JsonTooManyKeys;
        },
        else => {},
    };
}

pub const MultipartData = struct {
    allocator: std.mem.Allocator,
    fields: std.StringHashMapUnmanaged([]const u8) = .empty,
    files: std.ArrayList(UploadedFile) = .empty,

    pub fn deinit(self: *MultipartData) void {
        self.fields.deinit(self.allocator);
        self.files.deinit(self.allocator);
    }

    pub fn file(self: *const MultipartData, field_name: []const u8) ?UploadedFile {
        for (self.files.items) |f| {
            if (std.mem.eql(u8, f.field_name, field_name)) return f;
        }
        return null;
    }
};

pub const Request = struct {
    allocator: std.mem.Allocator,
    method: []const u8 = "GET",
    target: []const u8 = "/",
    path: []const u8 = "/",
    query_string: []const u8 = "",
    headers: std.ArrayList(Header) = .empty,
    body: []const u8 = "",
    /// The socket peer address, or the client address from `X-Forwarded-For` when the peer is one of
    /// `App.trusted_proxies` (H-12). Never taken from headers otherwise. Empty when nobody said it: such a request is
    /// not a local one (`lyn.testing` says 127.0.0.1).
    remote_ip: []const u8 = "",
    /// The socket peer address as accepted (before any trusted-proxy resolution). `App` sets it from `remote_ip`.
    peer_ip: ?[]const u8 = null,
    /// The request arrived over HTTPS (set by `App` from `X-Forwarded-Proto` of a trusted proxy, or by a TLS server).
    is_https: bool = false,
    params: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The last value of each query key (see `query`); the strings are in `query_pairs`.
    query_params: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Every `key=value` of the query string, decoded, in order: repeated keys included (see `queryAll`).
    query_pairs: std.ArrayList([2][]u8) = .empty,
    cookies: std.StringHashMapUnmanaged([]const u8) = .empty,
    user_id: ?[]const u8 = null,
    user_email: ?[]const u8 = null,
    user_role: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    impersonated_by: ?[]const u8 = null,
    /// The developer acts as `user_id` (Studio's Account Impersonation); development only.
    acting_as: bool = false,
    /// Then `user_id` is this text, and `impersonated_by` who the request is from otherwise
    acting_id: ?[]u8 = null,
    /// `Set-Cookie` values for the response, whatever the handler answers with: see `setCookie`.
    out_cookies: std.ArrayList([]u8) = .empty,
    /// `user_id` when this request owns the text.
    owned_user_id: ?[]const u8 = null,
    bound_body: ?std.json.Value = null,
    bound_arena: ?*std.heap.ArenaAllocator = null,

    /// The fields of the body by name, for endpoint parameters: a JSON object, or a form's fields as strings. Null for
    /// a body of another kind.
    pub fn bodyFields(self: *Request) !?std.json.Value {
        if (self.bound_body) |v| return if (v == .null) null else v;
        if (self.body.len == 0 or self.isSafeMethod()) return null;
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(self.allocator);
        self.bound_arena = arena;
        const a = arena.allocator();
        const ct = self.contentType();
        var out: std.json.Value = .null;
        if (std.ascii.startsWithIgnoreCase(ct, "application/json")) {
            out = (try self.parseJsonBody(a)).value;
        } else if (std.ascii.startsWithIgnoreCase(ct, "application/x-www-form-urlencoded")) {
            out = .{ .object = .empty };
            var pairs = std.mem.splitScalar(u8, self.body, '&');
            var n: usize = 0;
            while (pairs.next()) |pair| {
                if (pair.len == 0) continue;
                n += 1;
                if (n > max_multipart_fields) return error.JsonTooManyKeys;
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
                const k = try urlDecode(a, pair[0..eq]);
                try out.object.put(a, k, .{ .string = try urlDecode(a, pair[@min(eq + 1, pair.len)..]) });
            }
        } else if (std.ascii.startsWithIgnoreCase(ct, "multipart/form-data")) {
            out = .{ .object = .empty };
            const mp = try self.parseMultipart(a);
            var it = mp.fields.iterator();
            while (it.next()) |e| try out.object.put(a, e.key_ptr.*, .{ .string = e.value_ptr.* });
        }
        self.bound_body = out;
        return if (out == .null) null else out;
    }

    /// Sets a cookie on the response to this request. For server functions, whose result has no headers of its own.
    pub fn setCookie(self: *Request, name: []const u8, value: []const u8, opts: @import("response.zig").CookieOptions) !void {
        var tmp = @import("response.zig").Response.init(self.allocator, 200);
        defer tmp.deinit();
        try tmp.setCookie(name, value, opts);
        const line = try self.allocator.dupe(u8, tmp.getHeader("Set-Cookie").?);
        errdefer self.allocator.free(line);
        try self.out_cookies.append(self.allocator, line);
    }

    pub fn init(allocator: std.mem.Allocator, method: []const u8, target: []const u8) !Request {
        var req: Request = .{
            .allocator = allocator,
            .method = method,
            .target = target,
        };
        if (std.mem.indexOfScalar(u8, target, '?')) |qidx| {
            req.path = target[0..qidx];
            req.query_string = target[qidx + 1 ..];
            try req.parseQueryString(req.query_string);
        } else {
            req.path = target;
        }
        return req;
    }

    pub fn deinit(self: *Request) void {
        if (self.acting_id) |t| self.allocator.free(t);
        self.headers.deinit(self.allocator);
        self.params.deinit(self.allocator);
        for (self.query_pairs.items) |pair| {
            self.allocator.free(pair[0]);
            self.allocator.free(pair[1]);
        }
        self.query_pairs.deinit(self.allocator);
        self.query_params.deinit(self.allocator);
        self.cookies.deinit(self.allocator);
        for (self.out_cookies.items) |c| self.allocator.free(c);
        self.out_cookies.deinit(self.allocator);
        if (self.owned_user_id) |u| self.allocator.free(u);
        if (self.bound_arena) |a| {
            a.deinit();
            self.allocator.destroy(a);
        }
    }

    pub fn addHeader(self: *Request, name: []const u8, value: []const u8) !void {
        try self.headers.append(self.allocator, .{ .name = name, .value = value });
        if (std.ascii.eqlIgnoreCase(name, "cookie")) {
            try self.parseCookieHeader(value);
        }
    }

    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn host(self: *const Request) []const u8 {
        return self.header("host") orelse "127.0.0.1";
    }

    pub fn contentType(self: *const Request) []const u8 {
        return self.header("content-type") orelse "";
    }

    /// The URL-decoded value of query key `key`. A key given more than once (`?tag=a&tag=b`) gives its last value
    /// (`"b"`); `queryAll` gives them all. Keys are matched as written: `tag[]` is a key of its own, not `tag`.
    pub fn query(self: *const Request, key: []const u8) ?[]const u8 {
        return self.query_params.get(key);
    }

    /// Every value of query key `key`, in the order of the URL (`?tag=a&tag=&tag=b` gives `"a"`, `""`, `"b"`); empty
    /// when there is none. Multi-selects and repeated filters send their values this way. The slice is allocated
    /// with `allocator` (free it, or use the request's arena); the strings belong to the request.
    pub fn queryAll(self: *const Request, allocator: std.mem.Allocator, key: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.query_pairs.items) |pair| {
            if (std.mem.eql(u8, pair[0], key)) try out.append(allocator, pair[1]);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn queryInt(self: *const Request, key: []const u8, default_val: i64) i64 {
        const v = self.query(key) orelse return default_val;
        return std.fmt.parseInt(i64, v, 10) catch default_val;
    }

    pub fn queryBool(self: *const Request, key: []const u8) bool {
        const v = self.query(key) orelse return false;
        return std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "yes");
    }

    pub fn param(self: *const Request, key: []const u8) ?[]const u8 {
        return self.params.get(key);
    }

    pub fn cookie(self: *const Request, name: []const u8) ?[]const u8 {
        return self.cookies.get(name);
    }

    /// The client is loopback: the socket peer, or the forwarded client when the peer is a trusted proxy.
    /// Forwarding headers from untrusted peers never change this. Not enough to know the developer by: a tunnel on this
    /// computer is loopback too (see `security.isDevRequestAllowed`).
    pub fn isLoopback(self: *const Request) bool {
        return isLoopbackAddress(self.remote_ip);
    }

    pub fn isJsonRequest(self: *const Request) bool {
        const ct = self.contentType();
        if (std.mem.indexOf(u8, ct, "application/json") != null) return true;
        if (self.header("accept")) |acc| {
            if (std.mem.indexOf(u8, acc, "application/json") != null) return true;
        }
        return false;
    }

    pub fn isSafeMethod(self: *const Request) bool {
        return std.ascii.eqlIgnoreCase(self.method, "GET") or
            std.ascii.eqlIgnoreCase(self.method, "HEAD") or
            std.ascii.eqlIgnoreCase(self.method, "OPTIONS");
    }

    /// Parses the body as JSON. Bodies nested deeper than `max_json_depth` or with more than `max_json_keys` keys in
    /// one object are refused (H-36): std.json panics when a value nested deeper than 256 is written out again, and
    /// its object maps hash with a fixed seed, so very large objects can be made slow on purpose.
    pub fn parseJsonBody(self: *const Request, allocator: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
        if (self.body.len == 0) {
            return std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
        }
        try checkJsonShape(self.body);
        // One error for any text that isn't JSON (a syntax error, a lone surrogate, a duplicate key): App answers it,
        // and the other two, with 400 when a handler returns them (`try req.parseJsonBody(...)`)
        return std.json.parseFromSlice(std.json.Value, allocator, self.body, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
    }

    pub fn parseMultipart(self: *const Request, allocator: std.mem.Allocator) !MultipartData {
        var result: MultipartData = .{ .allocator = allocator };
        errdefer result.deinit();

        const ct = self.contentType();
        const bkey = "boundary=";
        const bidx = std.mem.indexOf(u8, ct, bkey) orelse return result;
        var boundary = std.mem.trim(u8, ct[bidx + bkey.len ..], " \t\"");
        if (std.mem.indexOfScalar(u8, boundary, ';')) |semi| {
            boundary = std.mem.trim(u8, boundary[0..semi], " \t\"");
        }
        if (boundary.len == 0) return result;
        // RFC 2046 allows 70 characters. The search below costs body length times boundary length at worst (H-36)
        if (boundary.len > 70) return error.InvalidBoundary;

        const delim = try std.fmt.allocPrint(allocator, "--{s}", .{boundary});
        defer allocator.free(delim);

        var pos: usize = 0;
        var parts: usize = 0;
        while (findDelimiter(self.body, pos, delim)) |start| {
            parts += 1;
            if (parts > max_multipart_fields) return error.TooManyParts;
            var part_start = start + delim.len;
            if (part_start + 2 <= self.body.len and std.mem.eql(u8, self.body[part_start .. part_start + 2], "--")) {
                break; // closing boundary
            }
            if (part_start + 2 <= self.body.len and std.mem.eql(u8, self.body[part_start .. part_start + 2], "\r\n")) {
                part_start += 2;
            } else if (part_start < self.body.len and self.body[part_start] == '\n') {
                part_start += 1;
            }

            const next_delim = findDelimiter(self.body, part_start, delim) orelse break;
            var part_end = next_delim;
            // The line break before the delimiter, unless it is the one that ended the delimiter before (an empty part)
            if (part_end >= part_start + 2 and std.mem.eql(u8, self.body[part_end - 2 .. part_end], "\r\n")) {
                part_end -= 2;
            } else if (part_end > part_start and self.body[part_end - 1] == '\n') {
                part_end -= 1;
            }

            const part = self.body[part_start..part_end];
            const hdr_end_sep = if (std.mem.indexOf(u8, part, "\r\n\r\n")) |idx|
                .{ idx, @as(usize, 4) }
            else if (std.mem.indexOf(u8, part, "\n\n")) |idx|
                .{ idx, @as(usize, 2) }
            else {
                pos = next_delim;
                continue;
            };

            const raw_headers = part[0..hdr_end_sep[0]];
            const payload = part[hdr_end_sep[0] + hdr_end_sep[1] ..];

            var field_name: []const u8 = "";
            var filename: ?[]const u8 = null;
            var part_ct: []const u8 = "application/octet-stream";

            var lines = std.mem.splitScalar(u8, raw_headers, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r ");
                if (line.len == 0) continue;
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const hname = std.mem.trim(u8, line[0..colon], " \t");
                const hval = std.mem.trim(u8, line[colon + 1 ..], " \t");

                if (std.ascii.eqlIgnoreCase(hname, "content-disposition")) {
                    if (extractQuotedParam(hval, "name=")) |n| field_name = n;
                    if (extractQuotedParam(hval, "filename=")) |fnm| filename = fnm;
                } else if (std.ascii.eqlIgnoreCase(hname, "content-type")) {
                    part_ct = hval;
                }
            }

            if (filename) |fnm| {
                if (result.files.items.len >= max_multipart_parts) return error.TooManyParts;
                try result.files.append(allocator, .{
                    .field_name = field_name,
                    .filename = fnm,
                    .content_type = part_ct,
                    .data = payload,
                });
            } else if (field_name.len > 0) {
                try result.fields.put(allocator, field_name, payload);
            }

            pos = next_delim;
        }
        return result;
    }

    fn parseQueryString(self: *Request, qs: []const u8) !void {
        if (qs.len == 0) return;
        var pairs = std.mem.splitScalar(u8, qs, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=');
            const raw_k = if (eq) |i| pair[0..i] else pair;
            const raw_v = if (eq) |i| pair[i + 1 ..] else "";
            const k = try urlDecode(self.allocator, raw_k);
            errdefer self.allocator.free(k);
            const v = try urlDecode(self.allocator, raw_v);
            errdefer self.allocator.free(v);

            try self.query_pairs.append(self.allocator, .{ k, v });
            // The last value wins; its key string is the one kept
            _ = self.query_params.remove(k);
            try self.query_params.put(self.allocator, k, v);
        }
    }

    fn parseCookieHeader(self: *Request, raw: []const u8) !void {
        var pairs = std.mem.splitScalar(u8, raw, ';');
        while (pairs.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " \t");
            if (trimmed.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const k = std.mem.trim(u8, trimmed[0..eq], " \t");
            const v = std.mem.trim(u8, trimmed[eq + 1 ..], " \t\"");
            if (k.len > 0) try self.cookies.put(self.allocator, k, v);
        }
    }
};

/// The next boundary delimiter that starts a line: the same bytes inside a line are file content.
fn findDelimiter(body: []const u8, from: usize, delim: []const u8) ?usize {
    var pos = from;
    while (std.mem.indexOfPos(u8, body, pos, delim)) |i| {
        if (i == 0 or body[i - 1] == '\n') return i;
        pos = i + 1;
    }
    return null;
}

/// A parameter of a Content-Disposition value (`needle` is `name=`). Only matched outside quotes and at the start of
/// a parameter: `filename="name=x"` has no `name`.
fn extractQuotedParam(header_val: []const u8, needle: []const u8) ?[]const u8 {
    const idx = blk: {
        var quoted = false;
        for (header_val, 0..) |c, i| {
            if (c == '"') quoted = !quoted;
            if (quoted or (i > 0 and header_val[i - 1] != ';' and header_val[i - 1] != ' ' and header_val[i - 1] != '\t')) continue;
            if (std.ascii.startsWithIgnoreCase(header_val[i..], needle)) break :blk i;
        }
        return null;
    };
    const after = header_val[idx + needle.len ..];
    if (after.len >= 2 and after[0] == '"') {
        const end = std.mem.indexOfScalarPos(u8, after, 1, '"') orelse return null;
        return after[1..end];
    }
    const end = std.mem.indexOfScalar(u8, after, ';') orelse after.len;
    return std.mem.trim(u8, after[0..end], " \t");
}

pub fn urlDecode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        if (input[i] == '+') {
            try out.append(allocator, ' ');
        } else if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexVal(input[i + 1]);
            const lo = hexVal(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(allocator, (hi.? << 4) | lo.?);
                i += 2;
                continue;
            }
            try out.append(allocator, input[i]);
        } else {
            try out.append(allocator, input[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// An address of this computer: 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1. Only a whole address is one, not
/// 127.1, 0177.0.0.1, 127.example.com or ::1%lo0.
pub fn isLoopbackAddress(ip: []const u8) bool {
    return switch (std.Io.net.IpAddress.parse(std.mem.trim(u8, ip, " \t"), 0) catch return false) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| if (std.Io.net.Ip4Address.fromIp6(a)) |v4| v4.bytes[0] == 127 else std.mem.eql(u8, &a.bytes, &std.Io.net.Ip6Address.loopback(0).bytes),
    };
}

test "request query, cookie, and multipart upload parsing + validation" {
    const allocator = std.testing.allocator;
    var req = try Request.init(allocator, "POST", "/api/upload?page=2&q=hello+zig&dry=true");
    defer req.deinit();

    try req.addHeader("Cookie", "lyn_sess=abc123; theme=dark");
    try req.addHeader("Content-Type", "multipart/form-data; boundary=----LynBound");
    req.body =
        "------LynBound\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n\r\n" ++
        "Avatar\r\n" ++
        "------LynBound\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"pic.png\"\r\n" ++
        "Content-Type: image/png\r\n\r\n" ++
        "\x89PNG\r\n\x1a\nPAYLOAD\r\n" ++
        "------LynBound--\r\n";

    try std.testing.expectEqualStrings("hello zig", req.query("q").?);
    try std.testing.expectEqual(@as(i64, 2), req.queryInt("page", 1));
    try std.testing.expect(req.queryBool("dry"));
    try std.testing.expectEqualStrings("abc123", req.cookie("lyn_sess").?);

    var mp = try req.parseMultipart(allocator);
    defer mp.deinit();
    try std.testing.expectEqualStrings("Avatar", mp.fields.get("title").?);
    const f = mp.file("file").?;
    try std.testing.expectEqualStrings("pic.png", f.filename);
    try std.testing.expectEqualStrings("png", f.extension());
    try f.validate(.{ .max_bytes = 1024, .allowed_mimes = &.{"image/*"}, .allowed_extensions = &.{"png"}, .require_image = true });
}

test "uploads: content sniffing beats client name and MIME (H-29), multipart caps (H-06)" {
    const allocator = std.testing.allocator;
    const php = UploadedFile{ .field_name = "f", .filename = "../../evil.php.png", .content_type = "image/png", .data = "<?php system($_GET[c]); ?>" };
    try std.testing.expectError(error.DisallowedMimeType, php.validate(.{ .allowed_mimes = &.{"image/*"}, .allowed_extensions = &.{"png"} }));
    try std.testing.expectEqualStrings("txt", php.sniffedExtension());
    const name = try php.safeFilename(allocator);
    defer allocator.free(name);
    try std.testing.expectEqualStrings("evil.php.png", name);
    const stored = try php.safeStoredName(allocator, std.testing.io);
    defer allocator.free(stored);
    try std.testing.expect(std.mem.endsWith(u8, stored, ".txt") and stored.len == 36);
    try std.testing.expectError(error.InvalidPath, php.saveTo(std.testing.io, "uploads/../../etc/x"));

    var req = try Request.init(allocator, "POST", "/up");
    defer req.deinit();
    try req.addHeader("Content-Type", "multipart/form-data; boundary=B");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    for (0..max_multipart_fields + 1) |i| {
        try body.print(allocator, "--B\r\nContent-Disposition: form-data; name=\"f{d}\"\r\n\r\nx\r\n", .{i});
    }
    try body.appendSlice(allocator, "--B--\r\n");
    req.body = body.items;
    try std.testing.expectError(error.TooManyParts, req.parseMultipart(allocator));

    try std.testing.expect(isLoopbackAddress("::ffff:127.0.0.1"));
    try std.testing.expect(!isLoopbackAddress("127.evil"));
    try std.testing.expect(!isLoopbackAddress("2001:db8:0:0:0:0:0:7"));
}

test "JSON bodies have a depth and a key limit (H-36)" {
    const a = std.testing.allocator;
    var req = try Request.init(a, "POST", "/");
    defer req.deinit();
    const deep = "[" ++ @as([300]u8, @splat('[')) ++ "1" ++ @as([300]u8, @splat(']')) ++ "]";
    req.body = deep;
    // std.json.Stringify panics in safe builds when a handler sends this value back
    try std.testing.expectError(error.JsonTooDeep, req.parseJsonBody(a));
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(a);
    try many.appendSlice(a, "{\"k\":0");
    for (0..max_json_keys) |i| try many.print(a, ",\"k{d}\":0", .{i});
    try many.append(a, '}');
    req.body = many.items;
    try std.testing.expectError(error.JsonTooManyKeys, req.parseJsonBody(a));
    req.body = "{\"a\":[{\"b\":\"[[[{{{::::\\\"\"}]}";
    var ok = try req.parseJsonBody(a);
    defer ok.deinit();
}

test "multipart: long boundaries refused, delimiters only at line starts, names not read from file names (H-36)" {
    const a = std.testing.allocator;
    var req = try Request.init(a, "POST", "/");
    defer req.deinit();
    const long: [71]u8 = @splat('b');
    try req.addHeader("Content-Type", "multipart/form-data; boundary=" ++ &long);
    try std.testing.expectError(error.InvalidBoundary, req.parseMultipart(a));

    var req2 = try Request.init(a, "POST", "/");
    defer req2.deinit();
    try req2.addHeader("Content-Type", "multipart/form-data; boundary=BB");
    req2.body = "--BB\r\nContent-Disposition: form-data; filename=\"name=role;\"; name=\"file\"\r\n\r\n" ++
        "text --BB\r\nContent-Disposition: form-data; name=\"role\"\r\n\r\nadmin\r\n--BB--\r\n";
    var mp = try req2.parseMultipart(a);
    defer mp.deinit();
    // The text "--BB" inside the upload used to end it there and start a "role" field
    try std.testing.expect(mp.fields.get("role") == null);
    const f = mp.file("file").?;
    try std.testing.expectEqualStrings("name=role;", f.filename);
    try std.testing.expect(std.mem.endsWith(u8, f.data, "admin"));
}

test "multipart: two delimiters in a row don't stop the server (H-37)" {
    for ([_][]const u8{ "--B\r\n--B--\r\n", "--B\n--B--", "--B\r\n--B\r\n--B--" }) |body| {
        var req = try Request.init(std.testing.allocator, "POST", "/upload");
        defer req.deinit();
        try req.addHeader("Content-Type", "multipart/form-data; boundary=B");
        req.body = body;
        var form = try req.parseMultipart(std.testing.allocator);
        defer form.deinit();
        try std.testing.expectEqual(@as(usize, 0), form.fields.count() + form.files.items.len);
    }
}

test "repeated query keys: query gives the last value, queryAll gives every one (DC-20)" {
    const a = std.testing.allocator;
    var req = try Request.init(a, "GET", "/api/query?tag=a&tag=&tag=b&tag%5B%5D=1&tag%5B%5D=2&q=x+y");
    defer req.deinit();
    try std.testing.expectEqualStrings("b", req.query("tag").?);
    const tags = try req.queryAll(a, "tag");
    defer a.free(tags);
    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqualStrings("a", tags[0]);
    try std.testing.expectEqualStrings("", tags[1]);
    try std.testing.expectEqualStrings("b", tags[2]);
    const brackets = try req.queryAll(a, "tag[]");
    defer a.free(brackets);
    try std.testing.expectEqual(@as(usize, 2), brackets.len);
    try std.testing.expectEqualStrings("2", req.query("tag[]").?);
    try std.testing.expectEqualStrings("x y", req.query("q").?);
    const none = try req.queryAll(a, "missing");
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
