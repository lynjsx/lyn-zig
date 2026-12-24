//! An HTTP/1.1 client for calling other servers: `lyn.http.get(allocator, io, "https://api.example.com/x", .{})`.
//! Closed by default: private networks and this machine are refused, redirects aren't followed, certificates are
//! checked, and the time and the size of the answer are limited.
const std = @import("std");
const outbound = @import("../core/outbound.zig");

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Options = struct {
    method: []const u8 = "GET",
    headers: []const Header = &.{},
    body: []const u8 = "",
    /// For the whole call, redirects included.
    timeout_ms: u32 = 30_000,
    /// `error.ResponseTooLarge` past this
    max_response: usize = 8 * 1024 * 1024,
    /// Each one is checked like the first address. `Authorization` and `Cookie` don't go to another server.
    max_redirects: u8 = 0,
    /// Also this machine and private networks. Never for an address a visitor can choose.
    allow_private: bool = false,
    /// Set to true once the server was reached: from then on it may have acted on the request, whatever error follows
    reached: ?*bool = null,
};

pub const Response = struct {
    arena: std.heap.ArenaAllocator,
    status: u16,
    headers: []const Header,
    body: []const u8,

    pub fn deinit(self: *Response) void {
        self.arena.deinit();
    }

    pub fn ok(self: *const Response) bool {
        return self.status >= 200 and self.status < 300;
    }

    pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
        return headerOf(self.headers, name);
    }

    /// The body as `T`; it lives as long as the response.
    pub fn json(self: *Response, comptime T: type) !T {
        return std.json.parseFromSliceLeaky(T, self.arena.allocator(), self.body, .{ .ignore_unknown_fields = true });
    }
};

fn headerOf(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

pub const Url = struct {
    tls: bool,
    host: []const u8,
    port: u16,
    /// Path and query, never empty
    target: []const u8,

    /// Only `http://` and `https://` URLs of plain ASCII, without a user and password in them.
    pub fn parse(a: std.mem.Allocator, url: []const u8) !Url {
        for (url) |c| if (c <= 0x20 or c >= 0x7f or c == '\\') return error.InvalidUrl;
        const https = std.ascii.startsWithIgnoreCase(url, "https://");
        if (!https and !std.ascii.startsWithIgnoreCase(url, "http://")) return error.UnsupportedScheme;
        var rest = url[if (https) 8 else 7..];
        if (std.mem.indexOfScalar(u8, rest, '#')) |i| rest = rest[0..i];
        const end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
        const authority = rest[0..end];
        if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;
        var host = authority;
        var port: u16 = if (https) 443 else 80;
        const after: ?[]const u8 = if (std.mem.startsWith(u8, authority, "[")) blk: {
            const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
            host = authority[1..close];
            const tail = authority[close + 1 ..];
            if (tail.len == 0) break :blk null;
            if (tail[0] != ':') return error.InvalidUrl;
            break :blk tail[1..];
        } else if (std.mem.indexOfScalar(u8, authority, ':')) |i| blk: {
            host = authority[0..i];
            break :blk authority[i + 1 ..];
        } else null;
        if (after) |p| {
            for (p) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
            port = std.fmt.parseInt(u16, p, 10) catch return error.InvalidUrl;
        }
        if (host.len == 0 or port == 0) return error.InvalidUrl;
        const target = rest[end..];
        return .{
            .tls = https,
            .host = host,
            .port = port,
            .target = if (target.len == 0) "/" else if (target[0] == '?') try std.fmt.allocPrint(a, "/{s}", .{target}) else target,
        };
    }

    fn sameOrigin(a: Url, b: Url) bool {
        return a.tls == b.tls and a.port == b.port and std.ascii.eqlIgnoreCase(a.host, b.host);
    }
};

pub fn get(allocator: std.mem.Allocator, io: std.Io, url: []const u8, opts: Options) !Response {
    return request(allocator, io, url, opts);
}

/// Sends `value` as JSON.
pub fn postJson(allocator: std.mem.Allocator, io: std.Io, url: []const u8, value: anytype, opts: Options) !Response {
    const body = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(body);
    const headers = try std.mem.concat(allocator, Header, &.{ opts.headers, &.{.{ .name = "Content-Type", .value = "application/json" }} });
    defer allocator.free(headers);
    var o = opts;
    o.method = "POST";
    o.body = body;
    o.headers = headers;
    return request(allocator, io, url, o);
}

/// `name=value&...`, encoded, for an `application/x-www-form-urlencoded` body or a query.
pub fn formEncode(allocator: std.mem.Allocator, fields: []const Header) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (fields, 0..) |f, i| {
        if (i > 0) try out.writer.writeByte('&');
        inline for (.{ f.name, f.value }, 0..) |s, j| {
            if (j == 1) try out.writer.writeByte('=');
            for (s) |c| {
                if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') try out.writer.writeByte(c) else try out.writer.print("%{X:0>2}", .{c});
            }
        }
    }
    return out.toOwnedSlice();
}

pub fn request(allocator: std.mem.Allocator, io: std.Io, url: []const u8, opts: Options) !Response {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    if (!isToken(opts.method)) return error.InvalidMethod;
    for (opts.headers) |h| {
        if (!isToken(h.name) or std.mem.indexOfAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
        for ([_][]const u8{ "host", "content-length", "transfer-encoding", "connection" }) |own|
            if (std.ascii.eqlIgnoreCase(h.name, own)) return error.InvalidHeader;
    }
    var left: u32 = opts.timeout_ms;
    var u = try Url.parse(a, url);
    const first = u;
    var method = opts.method;
    var body = opts.body;
    var hop: u8 = 0;
    while (true) : (hop += 1) {
        const t0 = std.Io.Clock.awake.now(io);
        var got = try exchange(a, io, u, method, opts, body, left, u.sameOrigin(first));
        const spent: u32 = @intCast(std.math.clamp(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0.nanoseconds, std.time.ns_per_ms), 0, std.math.maxInt(u32)));
        left -|= spent;
        const follow = switch (got.status) {
            301, 302, 303, 307, 308 => opts.max_redirects > 0,
            else => false,
        };
        if (follow) if (headerOf(got.headers, "location")) |loc| {
            if (hop >= opts.max_redirects) return error.TooManyRedirects;
            if (left == 0) return error.Timeout;
            const next = try Url.parse(a, try resolve(a, u, loc));
            if (u.tls and !next.tls) return error.InsecureRedirect;
            if (got.status == 303 or (got.status < 303 and std.ascii.eqlIgnoreCase(method, "POST"))) {
                if (!std.ascii.eqlIgnoreCase(method, "HEAD")) method = "GET";
                body = "";
            }
            u = next;
            continue;
        };
        got.arena = arena;
        return got;
    }
}

fn resolve(a: std.mem.Allocator, base: Url, loc: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, loc, "://")) |i| if (std.mem.indexOfAny(u8, loc[0..i], "/?#") == null) return loc;
    const scheme = if (base.tls) "https" else "http";
    if (std.mem.startsWith(u8, loc, "//")) return std.fmt.allocPrint(a, "{s}:{s}", .{ scheme, loc });
    const path_end = std.mem.indexOfScalar(u8, base.target, '?') orelse base.target.len;
    const dir = if (std.mem.startsWith(u8, loc, "/")) "" else if (std.mem.startsWith(u8, loc, "?")) base.target[0..path_end] else base.target[0 .. std.mem.lastIndexOfScalar(u8, base.target[0..path_end], '/').? + 1];
    const six = std.mem.indexOfScalar(u8, base.host, ':') != null;
    return std.fmt.allocPrint(a, "{s}://{s}{s}{s}:{d}{s}{s}", .{ scheme, if (six) "[" else "", base.host, if (six) "]" else "", base.port, dir, loc });
}

fn isToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return true;
}

fn exchange(a: std.mem.Allocator, io: std.Io, u: Url, method: []const u8, opts: Options, body: []const u8, timeout_ms: u32, same_origin: bool) !Response {
    const conn = try outbound.Conn.open(a, io, .{ .host = u.host, .port = u.port, .allow_private = opts.allow_private, .timeout_ms = timeout_ms });
    defer conn.close();
    if (opts.reached) |r| r.* = true;
    if (u.tls) try conn.startTls(u.host);
    return talk(a, conn, u, method, opts, body, same_origin) catch |err| if (conn.timedOut()) error.Timeout else err;
}

fn talk(a: std.mem.Allocator, conn: *outbound.Conn, u: Url, method: []const u8, opts: Options, body: []const u8, same_origin: bool) !Response {
    const w = conn.writer();
    const six = std.mem.indexOfScalar(u8, u.host, ':') != null;
    try w.print("{s} {s} HTTP/1.1\r\nHost: {s}{s}{s}", .{ method, u.target, if (six) "[" else "", u.host, if (six) "]" else "" });
    if (u.port != @as(u16, if (u.tls) 443 else 80)) try w.print(":{d}", .{u.port});
    try w.writeAll("\r\nConnection: close\r\nAccept-Encoding: identity\r\n");
    if (headerOf(opts.headers, "user-agent") == null) try w.writeAll("User-Agent: lyn-zig\r\n");
    for (opts.headers) |h| {
        if (!same_origin and (std.ascii.eqlIgnoreCase(h.name, "authorization") or std.ascii.eqlIgnoreCase(h.name, "cookie") or std.ascii.eqlIgnoreCase(h.name, "proxy-authorization"))) continue;
        if (body.len == 0 and opts.body.len > 0 and std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    const wants_body = for ([_][]const u8{ "POST", "PUT", "PATCH" }) |m| {
        if (std.ascii.eqlIgnoreCase(m, method)) break true;
    } else false;
    if (body.len > 0 or wants_body) try w.print("Content-Length: {d}\r\n", .{body.len});
    try w.writeAll("\r\n");
    try w.writeAll(body);
    try conn.flush();
    return readResponse(a, conn.reader(), std.ascii.eqlIgnoreCase(method, "HEAD"), opts.max_response);
}

fn line(r: *std.Io.Reader, budget: *usize) ![]const u8 {
    const l = r.takeDelimiterInclusive('\n') catch |err| return if (err == error.StreamTooLong) error.HeadersTooLarge else err;
    if (l.len > budget.*) return error.HeadersTooLarge;
    budget.* -= l.len;
    return std.mem.trimEnd(u8, l, "\r\n");
}

/// The answer read from `r`; the `arena` of what comes back is not set yet.
fn readResponse(a: std.mem.Allocator, r: *std.Io.Reader, head: bool, max: usize) !Response {
    var budget: usize = 64 * 1024;
    var status: u16 = 100;
    var headers: std.ArrayList(Header) = .empty;
    while (status < 200) {
        headers.clearRetainingCapacity();
        const first = try line(r, &budget);
        if (first.len < 12 or !std.mem.startsWith(u8, first, "HTTP/1.") or first[8] != ' ') return error.InvalidResponse;
        status = std.fmt.parseInt(u16, first[9..12], 10) catch return error.InvalidResponse;
        if (status < 100 or status == 101) return error.InvalidResponse;
        while (true) {
            const l = try line(r, &budget);
            if (l.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse return error.InvalidResponse;
            if (!isToken(l[0..colon])) return error.InvalidResponse;
            try headers.append(a, .{ .name = try a.dupe(u8, l[0..colon]), .value = try a.dupe(u8, std.mem.trim(u8, l[colon + 1 ..], " \t")) });
        }
    }
    var body: std.ArrayList(u8) = .empty;
    if (!head and status != 204 and status != 304) {
        if (headerOf(headers.items, "transfer-encoding")) |te| {
            if (!std.ascii.eqlIgnoreCase(te, "chunked")) return error.InvalidResponse;
            while (true) {
                const l = try line(r, &budget);
                const hex = std.mem.trim(u8, l[0 .. std.mem.indexOfScalar(u8, l, ';') orelse l.len], " \t");
                if (hex.len == 0 or hex[0] == '+' or hex[0] == '-') return error.InvalidResponse;
                const n = std.fmt.parseInt(usize, hex, 16) catch return error.InvalidResponse;
                if (n == 0) break;
                if (n > max - body.items.len) return error.ResponseTooLarge;
                try r.readSliceAll(try body.addManyAsSlice(a, n));
                if ((try line(r, &budget)).len != 0) return error.InvalidResponse;
            }
        } else if (headerOf(headers.items, "content-length")) |cl| {
            const n = std.fmt.parseInt(usize, cl, 10) catch return error.InvalidResponse;
            if (n > max) return error.ResponseTooLarge;
            try r.readSliceAll(try body.addManyAsSlice(a, n));
        } else {
            r.appendRemaining(a, &body, .limited(max)) catch |err| return if (err == error.StreamTooLong) error.ResponseTooLarge else err;
        }
    }
    return .{ .arena = undefined, .status = status, .headers = headers.items, .body = body.items };
}

test "URLs of outgoing requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try Url.parse(a, "https://api.example.com?x=1#frag");
    try std.testing.expectEqualStrings("api.example.com", u.host);
    try std.testing.expectEqualStrings("/?x=1", u.target);
    try std.testing.expectEqual(@as(u16, 443), u.port);
    const six = try Url.parse(a, "http://[::1]:8080/a");
    try std.testing.expectEqualStrings("::1", six.host);
    try std.testing.expectEqual(@as(u16, 8080), six.port);
    for ([_][]const u8{ "ftp://x/", "http://", "http://user:pw@host/", "http://a b/", "http://h/\r\nX: 1", "http://h:99999/", "http://h:+1/", "file:///etc/passwd", "http://h\\@evil/" }) |bad|
        if (Url.parse(a, bad)) |_| return error.TestUnexpectedResult else |_| {};
    try std.testing.expectEqualStrings("https://h:443/a/c", try resolve(a, try Url.parse(a, "https://h/a/b?q=/x"), "c"));
    try std.testing.expectEqualStrings("https://h:443/c", try resolve(a, try Url.parse(a, "https://h/a/b"), "/c"));
    try std.testing.expectEqualStrings("https://o/c", try resolve(a, try Url.parse(a, "https://h/a/b"), "//o/c"));
}

test "answers: lengths, chunks, limits and nonsense" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct {
        fn read(al: std.mem.Allocator, text: []const u8, max: usize) !Response {
            var r: std.Io.Reader = .fixed(text);
            return readResponse(al, &r, false, max);
        }
    };
    try std.testing.expectEqualStrings("abcde", (try T.read(a, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabcdeXX", 10)).body);
    try std.testing.expectEqualStrings("abcde", (try T.read(a, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2;x=1\r\nde\r\n0\r\n\r\n", 10)).body);
    try std.testing.expectEqualStrings("rest", (try T.read(a, "HTTP/1.0 200 OK\r\n\r\nrest", 10)).body);
    try std.testing.expectError(error.ResponseTooLarge, T.read(a, "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n", 10));
    try std.testing.expectError(error.ResponseTooLarge, T.read(a, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\n", 10));
    try std.testing.expectError(error.ResponseTooLarge, T.read(a, "HTTP/1.0 200 OK\r\n\r\nmore than ten", 10));
    try std.testing.expectError(error.EndOfStream, T.read(a, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nab", 10));
    try std.testing.expectError(error.InvalidResponse, T.read(a, "SSH-2.0-x\r\n\r\n", 10));
}

test "a call to this machine is refused, and headers can't smuggle others" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.PrivateAddress, get(a, io, "http://127.0.0.1:9/", .{}));
    try std.testing.expectError(error.PrivateAddress, get(a, io, "http://[::ffff:169.254.169.254]/latest", .{}));
    try std.testing.expectError(error.InvalidHeader, get(a, io, "http://127.0.0.1:9/", .{ .headers = &.{.{ .name = "X", .value = "1\r\nY: 2" }} }));
    try std.testing.expectError(error.InvalidHeader, get(a, io, "http://127.0.0.1:9/", .{ .headers = &.{.{ .name = "Host", .value = "x" }} }));
}

test "this machine is this machine, however its address is written" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // The host ends at the first of / ? #, and nothing stands before it
    for ([_][2][]const u8{ .{ "http://localhost?x", "localhost" }, .{ "http://localhost#x", "localhost" }, .{ "http://localhost?@public.example/", "localhost" }, .{ "http://localhost#@public.example/", "localhost" }, .{ "http://LocalHost:80/", "LocalHost" }, .{ "http://localhost./", "localhost." }, .{ "http://[::ffff:127.0.0.1]/", "::ffff:127.0.0.1" }, .{ "http://fda.example/", "fda.example" } }) |c| {
        try std.testing.expectEqualStrings(c[1], (try Url.parse(arena.allocator(), c[0])).host);
    }
    for ([_][]const u8{
        "http://localhost?x",       "http://localhost#x",           "http://a@b@localhost/",   "http://localhost./",        "http://[::ffff:127.0.0.1]/",   "http://public.example@localhost/",
        "http://localhost:80",      "http://127.0.0.1?x",           "http://127.0.0.1#x",      "http://[::1]",              "http://[::1]?x",               "http://[::127.0.0.1]/",
        "http://[::ffff:7f00:1]/",  "http://[::ffff:10.0.0.1]:80/", "http://[127.0.0.1]/",     "http://0.0.0.0/",           "http://[::]/",                 "http://192.168.0.1#@public.example",
        "http://169.254.169.254?x", "http://[fd00::1]/",            "http://[fe80::1%25lo0]/", "http://localhost%2epublic", "http://[::1].public.example/", "https://localhost?x",
    }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        if (get(a, io, url, .{ .timeout_ms = 5000 })) |res| {
            var r = res;
            r.deinit();
            return error.Reached;
        } else |err| switch (err) {
            // Refused by what it is, or no address at all. (A connection that fails would have been tried.)
            error.PrivateAddress, error.InvalidUrl, error.InvalidHost, error.UnknownHostName => {},
            else => return err,
        }
    }
}
