//! HTTP Response builder supporting HTML, JSON, text, redirects, cookies, ETag 304, and SSE.
const std = @import("std");
const Header = @import("request.zig").Header;
const security = @import("security.zig");

/// Header names/values containing CR, LF or NUL are refused (H-08), so user data can never split a response.
pub const HeaderError = error{ InvalidHeaderName, InvalidHeaderValue, UnsafeRedirect };

pub const CookieOptions = struct {
    path: []const u8 = "/",
    domain: ?[]const u8 = null,
    max_age: ?i64 = null,
    http_only: bool = true,
    secure: bool = false,
    same_site: []const u8 = "Lax",
};

pub const Response = struct {
    allocator: std.mem.Allocator,
    status: u16 = 200,
    headers: std.ArrayList(Header) = .empty,
    owned_strings: std.ArrayList([]u8) = .empty,
    body: []const u8 = "",
    body_owned: bool = false,

    pub fn init(allocator: std.mem.Allocator, status: u16) Response {
        return .{
            .allocator = allocator,
            .status = status,
        };
    }

    pub fn deinit(self: *Response) void {
        if (self.body_owned) {
            self.allocator.free(@constCast(self.body));
        }
        for (self.owned_strings.items) |s| {
            self.allocator.free(s);
        }
        self.owned_strings.deinit(self.allocator);
        self.headers.deinit(self.allocator);
    }

    fn checkHeader(name: []const u8, value: []const u8) HeaderError!void {
        if (!security.isToken(name)) return error.InvalidHeaderName;
        if (!security.isSafeHeaderValue(value)) return error.InvalidHeaderValue;
    }

    /// A header's own copy of its value. A `Location` is written in ASCII (`/caf\u{e9}` is `/caf%C3%A9`): on the way, or in
    /// the browser, a byte outside it can be read as another character. Other values keep their bytes, UTF-8 as a rule.
    fn valueCopy(self: *Response, name: []const u8, value: []const u8) ![]u8 {
        var plain = value.len;
        if (std.ascii.eqlIgnoreCase(name, "location")) for (value) |c| {
            if (c >= 0x80) plain += 2;
        };
        if (plain == value.len) return self.allocator.dupe(u8, value);
        const copy = try self.allocator.alloc(u8, plain);
        var n: usize = 0;
        for (value) |c| {
            if (c >= 0x80) {
                copy[n..][0..3].* = .{ '%', "0123456789ABCDEF"[c >> 4], "0123456789ABCDEF"[c & 15] };
                n += 3;
            } else {
                copy[n] = c;
                n += 1;
            }
        }
        return copy;
    }

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void {
        try checkHeader(name, value);
        const vcopy = try self.valueCopy(name, value);
        try self.owned_strings.append(self.allocator, vcopy);
        for (self.headers.items) |*h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) {
                h.value = vcopy;
                return;
            }
        }
        const ncopy = try self.allocator.dupe(u8, name);
        try self.owned_strings.append(self.allocator, ncopy);
        try self.headers.append(self.allocator, .{ .name = ncopy, .value = vcopy });
    }

    pub fn addHeader(self: *Response, name: []const u8, value: []const u8) !void {
        try checkHeader(name, value);
        const ncopy = try self.allocator.dupe(u8, name);
        try self.owned_strings.append(self.allocator, ncopy);
        const vcopy = try self.valueCopy(name, value);
        try self.owned_strings.append(self.allocator, vcopy);
        try self.headers.append(self.allocator, .{ .name = ncopy, .value = vcopy });
    }

    /// Adds a name to `Vary`, keeping the ones that are there.
    pub fn addVary(self: *Response, name: []const u8) !void {
        const current = self.getHeader("Vary") orelse return self.setHeader("Vary", name);
        var it = std.mem.splitScalar(u8, current, ',');
        while (it.next()) |part| {
            const v = std.mem.trim(u8, part, " \t");
            if (std.mem.eql(u8, v, "*") or std.ascii.eqlIgnoreCase(v, name)) return;
        }
        const joined = try std.fmt.allocPrint(self.allocator, "{s}, {s}", .{ current, name });
        defer self.allocator.free(joined);
        try self.setHeader("Vary", joined);
    }

    pub fn removeHeader(self: *Response, name: []const u8) void {
        var i: usize = 0;
        while (i < self.headers.items.len) {
            if (std.ascii.eqlIgnoreCase(self.headers.items[i].name, name)) {
                _ = self.headers.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    pub fn getHeader(self: *const Response, name: []const u8) ?[]const u8 {
        for (self.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn setCookie(self: *Response, name: []const u8, value: []const u8, opts: CookieOptions) !void {
        if (!security.isToken(name)) return error.InvalidHeaderName;
        for (value) |c| {
            // RFC 6265 cookie-octet: no CTLs, whitespace, DQUOTE, comma, semicolon or backslash
            if (c < 0x21 or c == 0x7f or c == '"' or c == ',' or c == ';' or c == '\\') return error.InvalidHeaderValue;
        }
        for ([_][]const u8{ opts.path, opts.domain orelse "", opts.same_site }) |attr| {
            if (!security.isSafeHeaderValue(attr) or std.mem.indexOfScalar(u8, attr, ';') != null) return error.InvalidHeaderValue;
        }
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, name);
        try buf.append(self.allocator, '=');
        try buf.appendSlice(self.allocator, value);
        try buf.appendSlice(self.allocator, "; Path=");
        try buf.appendSlice(self.allocator, opts.path);
        if (opts.domain) |d| {
            try buf.appendSlice(self.allocator, "; Domain=");
            try buf.appendSlice(self.allocator, d);
        }
        if (opts.max_age) |age| {
            var tmp: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "; Max-Age={d}", .{age}) catch unreachable;
            try buf.appendSlice(self.allocator, s);
        }
        if (opts.http_only) try buf.appendSlice(self.allocator, "; HttpOnly");
        if (opts.secure) try buf.appendSlice(self.allocator, "; Secure");
        if (opts.same_site.len > 0) {
            try buf.appendSlice(self.allocator, "; SameSite=");
            try buf.appendSlice(self.allocator, opts.same_site);
        }
        const cookie_val = try buf.toOwnedSlice(self.allocator);
        try self.owned_strings.append(self.allocator, cookie_val);
        const ncopy = try self.allocator.dupe(u8, "Set-Cookie");
        try self.owned_strings.append(self.allocator, ncopy);
        try self.headers.append(self.allocator, .{ .name = ncopy, .value = cookie_val });
    }

    pub fn setBodyOwned(self: *Response, data: []u8) void {
        if (self.body_owned) {
            self.allocator.free(@constCast(self.body));
        }
        self.body = data;
        self.body_owned = true;
    }

    pub fn html(allocator: std.mem.Allocator, status: u16, content: []const u8) !Response {
        var res = Response.init(allocator, status);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "text/html; charset=utf-8");
        res.setBodyOwned(try allocator.dupe(u8, content));
        return res;
    }

    pub fn htmlOwned(allocator: std.mem.Allocator, status: u16, content: []u8) !Response {
        var res = Response.init(allocator, status);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "text/html; charset=utf-8");
        res.setBodyOwned(content);
        return res;
    }

    pub fn text(allocator: std.mem.Allocator, status: u16, content: []const u8) !Response {
        var res = Response.init(allocator, status);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "text/plain; charset=utf-8");
        res.setBodyOwned(try allocator.dupe(u8, content));
        return res;
    }

    /// What a visitor gets after too many tries to sign in (`error.TooManyAttempts`).
    pub fn tooManyAttempts(allocator: std.mem.Allocator) !Response {
        var res = try jsonRaw(allocator, 429, "{\"error\":\"Too many attempts. Try again in a minute.\"}");
        errdefer res.deinit();
        try res.setHeader("Retry-After", "60");
        return res;
    }

    pub fn jsonRaw(allocator: std.mem.Allocator, status: u16, raw_json: []const u8) !Response {
        var res = Response.init(allocator, status);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "application/json; charset=utf-8");
        res.setBodyOwned(try allocator.dupe(u8, raw_json));
        return res;
    }

    /// `value` as a JSON response, written by `lyn.rpc.encodeValue`: invalid UTF-8 as U+FFFD, NaN and inf as `null`.
    pub fn jsonValue(allocator: std.mem.Allocator, status: u16, value: anytype) !Response {
        const bytes = try @import("rpc.zig").encodeValue(allocator, value);
        errdefer allocator.free(bytes);
        var res = Response.init(allocator, status);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "application/json; charset=utf-8");
        res.setBodyOwned(bytes);
        return res;
    }

    /// Redirects within this site only (H-09): `location` must be a local path ("/x"); `//host`, `/\host` and
    /// absolute URLs return `error.UnsafeRedirect`. Use `redirectExternal` for an intended other site.
    pub fn redirect(allocator: std.mem.Allocator, location: []const u8, status: u16) !Response {
        if (!security.isLocalRedirect(location)) return error.UnsafeRedirect;
        return redirectExternal(allocator, location, status);
    }

    /// Redirects to any URL the application chose (never pass user input here without an allow-list). It has no control
    /// characters: what a browser drops could make another address of it than the one that was checked.
    pub fn redirectExternal(allocator: std.mem.Allocator, location: []const u8, status: u16) !Response {
        for (location) |c| if (c < 0x20 or c == 0x7f) return error.InvalidHeaderValue;
        var res = Response.init(allocator, if (status == 0) 302 else status);
        errdefer res.deinit();
        try res.setHeader("Location", location);
        return res;
    }

    pub fn noContent(allocator: std.mem.Allocator) Response {
        return Response.init(allocator, 204);
    }

    pub fn notModified(allocator: std.mem.Allocator, etag: []const u8) !Response {
        var res = Response.init(allocator, 304);
        errdefer res.deinit();
        try res.setHeader("ETag", etag);
        return res;
    }

    pub fn sse(allocator: std.mem.Allocator, events_payload: []const u8) !Response {
        var res = Response.init(allocator, 200);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "text/event-stream; charset=utf-8");
        try res.setHeader("Cache-Control", "private, no-cache");
        try res.setHeader("Connection", "keep-alive");
        res.setBodyOwned(try allocator.dupe(u8, events_payload));
        return res;
    }

    pub fn statusPhrase(code: u16) []const u8 {
        return switch (code) {
            200 => "OK",
            201 => "Created",
            202 => "Accepted",
            204 => "No Content",
            301 => "Moved Permanently",
            302 => "Found",
            303 => "See Other",
            304 => "Not Modified",
            307 => "Temporary Redirect",
            308 => "Permanent Redirect",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            405 => "Method Not Allowed",
            409 => "Conflict",
            413 => "Payload Too Large",
            422 => "Unprocessable Entity",
            429 => "Too Many Requests",
            500 => "Internal Server Error",
            502 => "Bad Gateway",
            503 => "Service Unavailable",
            508 => "Loop Detected",
            else => "OK",
        };
    }
};

test "response builders, json serialization, and cookies" {
    const allocator = std.testing.allocator;
    var res = try Response.jsonValue(allocator, 201, .{ .ok = true, .count = @as(i64, 3) });
    defer res.deinit();
    try res.setCookie("lyn_session", "tok_123", .{ .http_only = true, .same_site = "Strict", .max_age = 3600 });

    try std.testing.expectEqual(@as(u16, 201), res.status);
    try std.testing.expectEqualStrings("{\"ok\":true,\"count\":3}", res.body);
    try std.testing.expect(std.mem.indexOf(u8, res.getHeader("Set-Cookie").?, "HttpOnly") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.getHeader("Set-Cookie").?, "SameSite=Strict") != null);
}

test "response refuses header splitting and off-site redirects (H-08, H-09)" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnsafeRedirect, Response.redirect(allocator, "/next\r\nSet-Cookie: pwn=1", 302));
    try std.testing.expectError(error.InvalidHeaderValue, Response.redirectExternal(allocator, "https://x.example/\r\nSet-Cookie: pwn=1", 302));
    try std.testing.expectError(error.UnsafeRedirect, Response.redirect(allocator, "//evil.example/x", 302));
    try std.testing.expectError(error.UnsafeRedirect, Response.redirect(allocator, "https://evil.example/", 302));
    var ok = try Response.redirect(allocator, "/dashboard", 302);
    defer ok.deinit();
    try std.testing.expectEqualStrings("/dashboard", ok.getHeader("Location").?);
    // A browser drops some of these, and "//evil.example" is left; no server or proxy on the way makes another path of it
    for ([_][]const u8{ "\x00", "\t", "\r", "\n", "\r\n", "\x01", "\x0b", "\x1f", "\x7f", "\\" }) |c| {
        for ([_][]const u8{ "/{s}/evil.example", "{s}//evil.example", "{s}/ok", "/ok{s}", "/ok?next={s}" }) |form| {
            const at = try std.mem.replaceOwned(u8, allocator, form, "{s}", c);
            defer allocator.free(at);
            try std.testing.expectError(error.UnsafeRedirect, Response.redirect(allocator, at, 302));
            if (c[0] != '\\') try std.testing.expectError(error.InvalidHeaderValue, Response.redirectExternal(allocator, at, 302));
        }
    }
    for ([_][]const u8{ "", " //evil.example", " /ok", "ok", "?ok", "javascript:alert(1)", "/\\evil.example" }) |at| try std.testing.expectError(error.UnsafeRedirect, Response.redirect(allocator, at, 302));
    for ([_][2][]const u8{
        .{ "/", "/" },
        .{ "/a//b", "/a//b" },
        .{ "/a b", "/a b" },
        .{ "/caf\u{e9}?x=//evil.example#y", "/caf%C3%A9?x=//evil.example#y" },
        // Cut to one byte, these would be a line break and a slash
        .{ "/\u{10d}\u{10a}", "/%C4%8D%C4%8A" },
        .{ "/\u{12f}/other.example", "/%C4%AF/other.example" },
        .{ "/\u{1f600}%20\xff", "/%F0%9F%98%80%20%FF" },
    }) |c| {
        var res = try Response.redirect(allocator, c[0], 0);
        defer res.deinit();
        try std.testing.expectEqualStrings(c[1], res.getHeader("location").?);
        try std.testing.expectEqual(@as(u16, 302), res.status);
        // The same for an app that writes the header itself; what isn't an address stays as it is
        var own = Response.init(allocator, 303);
        defer own.deinit();
        try own.setHeader("location", c[0]);
        try std.testing.expectEqualStrings(c[1], own.getHeader("Location").?);
        try own.addHeader("LOCATION", c[0]);
        try std.testing.expectEqualStrings(c[1], own.headers.items[1].value);
        try own.setHeader("X-Title", c[0]);
        try std.testing.expectEqualStrings(c[0], own.getHeader("X-Title").?);
    }

    var res = Response.init(allocator, 200);
    defer res.deinit();
    try std.testing.expectError(error.InvalidHeaderValue, res.setHeader("X-A", "a\nb"));
    try std.testing.expectError(error.InvalidHeaderValue, res.setHeader("X-A", "a\x00b"));
    try std.testing.expectError(error.InvalidHeaderName, res.addHeader("X-A\r\nX-B", "v"));
    try std.testing.expectError(error.InvalidHeaderValue, res.setCookie("sid", "v\r\nX-Evil: 1", .{}));
    try std.testing.expectError(error.InvalidHeaderValue, res.setCookie("sid", "v; Domain=evil", .{}));
    try std.testing.expectEqual(@as(usize, 0), res.headers.items.len);
}
