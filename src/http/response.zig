//! HTTP Response builder supporting HTML, JSON, text, redirects, cookies, ETag 304, and SSE.
const std = @import("std");
const Header = @import("request.zig").Header;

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

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void {
        const vcopy = try self.allocator.dupe(u8, value);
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
        const ncopy = try self.allocator.dupe(u8, name);
        try self.owned_strings.append(self.allocator, ncopy);
        const vcopy = try self.allocator.dupe(u8, value);
        try self.owned_strings.append(self.allocator, vcopy);
        try self.headers.append(self.allocator, .{ .name = ncopy, .value = vcopy });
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

    pub fn jsonRaw(allocator: std.mem.Allocator, status: u16, raw_json: []const u8) !Response {
        var res = Response.init(allocator, status);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "application/json; charset=utf-8");
        res.setBodyOwned(try allocator.dupe(u8, raw_json));
        return res;
    }

    pub fn jsonValue(allocator: std.mem.Allocator, status: u16, value: anytype) !Response {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.write(value);
        const bytes = try out.toOwnedSlice();
        var res = Response.init(allocator, status);
        errdefer res.deinit();
        try res.setHeader("Content-Type", "application/json; charset=utf-8");
        res.setBodyOwned(bytes);
        return res;
    }

    pub fn redirect(allocator: std.mem.Allocator, location: []const u8, status: u16) !Response {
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
        try res.setHeader("Cache-Control", "no-cache");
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
