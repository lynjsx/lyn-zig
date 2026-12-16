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

    pub fn validate(self: UploadedFile, rules: UploadRules) UploadValidationError!void {
        if (self.data.len == 0) return error.EmptyFile;
        if (rules.max_bytes > 0 and self.data.len > rules.max_bytes) return error.FileTooLarge;

        if (rules.allowed_mimes.len > 0) {
            var matched = false;
            for (rules.allowed_mimes) |m| {
                if (std.ascii.eqlIgnoreCase(self.content_type, m)) {
                    matched = true;
                    break;
                }
                // Support wildcard like "image/*"
                if (std.mem.endsWith(u8, m, "/*")) {
                    const prefix = m[0 .. m.len - 1];
                    if (self.content_type.len >= prefix.len and std.ascii.eqlIgnoreCase(self.content_type[0..prefix.len], prefix)) {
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

    pub fn saveTo(self: UploadedFile, io: std.Io, dest_path: []const u8) !void {
        if (std.fs.path.dirname(dest_path)) |parent| {
            if (parent.len > 0) {
                try std.Io.Dir.cwd().createDirPath(io, parent);
            }
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest_path, .data = self.data });
    }
};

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
    remote_ip: []const u8 = "127.0.0.1",
    params: std.StringHashMapUnmanaged([]const u8) = .empty,
    query_params: std.StringHashMapUnmanaged([]u8) = .empty,
    cookies: std.StringHashMapUnmanaged([]const u8) = .empty,
    user_id: ?[]const u8 = null,
    user_email: ?[]const u8 = null,
    user_role: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    impersonated_by: ?[]const u8 = null,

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
        self.headers.deinit(self.allocator);
        self.params.deinit(self.allocator);
        var qit = self.query_params.iterator();
        while (qit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.query_params.deinit(self.allocator);
        self.cookies.deinit(self.allocator);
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

    pub fn query(self: *const Request, key: []const u8) ?[]const u8 {
        return self.query_params.get(key);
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

    pub fn parseJsonBody(self: *const Request, allocator: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
        if (self.body.len == 0) {
            return std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
        }
        return std.json.parseFromSlice(std.json.Value, allocator, self.body, .{});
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

        const delim = try std.fmt.allocPrint(allocator, "--{s}", .{boundary});
        defer allocator.free(delim);

        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, self.body, pos, delim)) |start| {
            var part_start = start + delim.len;
            if (part_start + 2 <= self.body.len and std.mem.eql(u8, self.body[part_start .. part_start + 2], "--")) {
                break; // closing boundary
            }
            if (part_start + 2 <= self.body.len and std.mem.eql(u8, self.body[part_start .. part_start + 2], "\r\n")) {
                part_start += 2;
            } else if (part_start < self.body.len and self.body[part_start] == '\n') {
                part_start += 1;
            }

            const next_delim = std.mem.indexOfPos(u8, self.body, part_start, delim) orelse break;
            var part_end = next_delim;
            if (part_end >= 2 and std.mem.eql(u8, self.body[part_end - 2 .. part_end], "\r\n")) {
                part_end -= 2;
            } else if (part_end >= 1 and self.body[part_end - 1] == '\n') {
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

            if (self.query_params.fetchRemove(k)) |old| {
                self.allocator.free(old.key);
                self.allocator.free(old.value);
            }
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

fn extractQuotedParam(header_val: []const u8, needle: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, header_val, needle) orelse return null;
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

pub fn isLoopbackAddress(ip: []const u8) bool {
    const clean = std.mem.trim(u8, ip, " []");
    return std.mem.eql(u8, clean, "127.0.0.1") or
        std.mem.eql(u8, clean, "::1") or
        std.mem.eql(u8, clean, "localhost") or
        std.mem.startsWith(u8, clean, "127.");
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
