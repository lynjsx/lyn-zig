//! Page & JSON Endpoint Router supporting file-based URLs, `{param}` / `[param]` segments,
//! nested layouts, `NotFound`, and route metadata (auth, permission, rate-limit, admin).
const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;

pub const RouteKind = enum {
    page,
    endpoint,
};

pub const HandlerFn = *const fn (ctx: ?*anyopaque, req: *Request) anyerror!Response;

pub const RouteEntry = struct {
    method: []const u8, // "GET", "POST", "PUT", "PATCH", "DELETE", or "*"
    pattern: []const u8, // e.g., "/products/{slug}" or "/api/tasks/{id}"
    kind: RouteKind,
    name: []const u8, // component or endpoint symbol name
    source_file: []const u8 = "",
    handler: HandlerFn,
    ctx: ?*anyopaque = null,
    auth_required: bool = false,
    auth_ability: ?[]const u8 = null,
    auth_redirect: ?[]const u8 = null,
    permission_key: ?[]const u8 = null,
    rate_limit_max: u32 = 0,
    rate_limit_decay: u32 = 60,
    service_name: ?[]const u8 = null,
    middlewares: []const []const u8 = &.{},
    /// Of a page: the layouts around it, the outermost first (for Studio)
    layouts: []const []const u8 = &.{},
};

pub const MatchResult = struct {
    route: *const RouteEntry,
    params: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *MatchResult, allocator: std.mem.Allocator) void {
        self.params.deinit(allocator);
    }
};

pub const RouteTable = struct {
    allocator: std.mem.Allocator,
    routes: std.ArrayList(RouteEntry) = .empty,
    not_found_handler: ?HandlerFn = null,
    not_found_ctx: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator) RouteTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *RouteTable) void {
        self.routes.deinit(self.allocator);
    }

    pub fn add(self: *RouteTable, entry: RouteEntry) !void {
        try self.routes.append(self.allocator, entry);
    }

    pub fn addPage(self: *RouteTable, pattern: []const u8, name: []const u8, handler: HandlerFn, ctx: ?*anyopaque) !void {
        try self.add(.{
            .method = "GET",
            .pattern = pattern,
            .kind = .page,
            .name = name,
            .handler = handler,
            .ctx = ctx,
        });
    }

    pub fn addEndpoint(self: *RouteTable, method: []const u8, pattern: []const u8, name: []const u8, handler: HandlerFn, ctx: ?*anyopaque) !void {
        try self.add(.{
            .method = method,
            .pattern = pattern,
            .kind = .endpoint,
            .name = name,
            .handler = handler,
            .ctx = ctx,
        });
    }

    pub fn setNotFound(self: *RouteTable, handler: HandlerFn, ctx: ?*anyopaque) void {
        self.not_found_handler = handler;
        self.not_found_ctx = ctx;
    }

    /// Matches method + path, prioritizing exact/static routes before parameterized ones.
    pub fn match(self: *const RouteTable, allocator: std.mem.Allocator, method: []const u8, path: []const u8) !?MatchResult {
        const clean_path = normalizePath(path);

        // Pass 1: static exact match
        for (self.routes.items) |*route| {
            if (!methodMatches(route.method, method)) continue;
            if (std.mem.indexOfScalar(u8, route.pattern, '{') != null or
                std.mem.indexOfScalar(u8, route.pattern, '[') != null or
                std.mem.indexOfScalar(u8, route.pattern, '*') != null) continue;
            if (std.mem.eql(u8, normalizePath(route.pattern), clean_path)) {
                return MatchResult{ .route = route };
            }
        }

        // Pass 2: parameterized / wildcard pattern match
        for (self.routes.items) |*route| {
            if (!methodMatches(route.method, method)) continue;
            var params: std.StringHashMapUnmanaged([]const u8) = .empty;
            errdefer params.deinit(allocator);
            if (try matchPattern(allocator, normalizePath(route.pattern), clean_path, &params)) {
                return MatchResult{ .route = route, .params = params };
            }
            params.deinit(allocator);
        }

        return null;
    }

    /// Converts a file path under `ui/pages/` into its canonical Lyn URL route.
    /// Examples:
    ///   "index.lynz" -> "/"
    ///   "about.lynz" -> "/about"
    ///   "products/show.lynz" -> "/products/show"
    ///   "products/[slug].lynz" -> "/products/{slug}"
    pub fn filePathToRoute(allocator: std.mem.Allocator, rel_path: []const u8) ![]u8 {
        var clean = rel_path;
        if (std.mem.endsWith(u8, clean, ".lynz")) {
            clean = clean[0 .. clean.len - 5];
        } else if (std.mem.endsWith(u8, clean, ".lyn")) {
            clean = clean[0 .. clean.len - 4];
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var segs = std.mem.splitScalar(u8, clean, '/');
        while (segs.next()) |seg| {
            if (seg.len == 0) continue;
            // Skip trailing "index"
            if (std.ascii.eqlIgnoreCase(seg, "index")) continue;
            try out.append(allocator, '/');
            if (seg.len >= 3 and seg[0] == '[' and seg[seg.len - 1] == ']') {
                try out.append(allocator, '{');
                try out.appendSlice(allocator, seg[1 .. seg.len - 1]);
                try out.append(allocator, '}');
            } else {
                for (seg) |c| {
                    try out.append(allocator, std.ascii.toLower(c));
                }
            }
        }
        if (out.items.len == 0) {
            try out.append(allocator, '/');
        }
        return out.toOwnedSlice(allocator);
    }
};

fn methodMatches(route_method: []const u8, req_method: []const u8) bool {
    if (std.mem.eql(u8, route_method, "*")) return true;
    if (std.ascii.eqlIgnoreCase(route_method, req_method)) return true;
    if (std.ascii.eqlIgnoreCase(route_method, "GET") and std.ascii.eqlIgnoreCase(req_method, "HEAD")) return true;
    return false;
}

pub fn normalizePath(p: []const u8) []const u8 {
    if (p.len <= 1) return if (p.len == 0) "/" else p;
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') end -= 1;
    return p[0..end];
}

fn matchPattern(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    path: []const u8,
    params: *std.StringHashMapUnmanaged([]const u8),
) !bool {
    // Only the one leading slash: `//admin` is not `/admin`, and a middleware that looks at the path sees the former
    var pat_it = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, pattern, "/")) pattern[1..] else pattern, '/');
    var path_it = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, path, "/")) path[1..] else path, '/');

    while (true) {
        const p_seg = pat_it.next();
        const u_seg = path_it.next();

        if (p_seg == null and u_seg == null) return true;
        if (p_seg == null or u_seg == null) return false;

        const ps = p_seg.?;
        const us = u_seg.?;

        if (ps.len >= 3 and ((ps[0] == '{' and ps[ps.len - 1] == '}') or (ps[0] == '[' and ps[ps.len - 1] == ']'))) {
            const name = ps[1 .. ps.len - 1];
            if (us.len == 0) return false;
            try params.put(allocator, name, us);
        } else if (std.mem.eql(u8, ps, "*")) {
            return true;
        } else if (!std.mem.eql(u8, ps, us)) {
            return false;
        }
    }
}

fn dummyHandler(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.text(req.allocator, 200, "ok");
}

test "router static/dynamic matching and filePathToRoute" {
    const allocator = std.testing.allocator;
    var rt = RouteTable.init(allocator);
    defer rt.deinit();

    try rt.addPage("/", "Index", dummyHandler, null);
    try rt.addPage("/products/{slug}", "ProductShow", dummyHandler, null);
    try rt.addEndpoint("POST", "/api/tasks/{id}/move", "moveTask", dummyHandler, null);

    var m = (try rt.match(allocator, "GET", "/products/matcha-green/")).?;
    defer m.deinit(allocator);
    try std.testing.expectEqualStrings("ProductShow", m.route.name);
    try std.testing.expectEqualStrings("matcha-green", m.params.get("slug").?);

    var m2 = (try rt.match(allocator, "POST", "/api/tasks/42/move")).?;
    defer m2.deinit(allocator);
    try std.testing.expectEqualStrings("42", m2.params.get("id").?);

    const r1 = try RouteTable.filePathToRoute(allocator, "index.lynz");
    defer allocator.free(r1);
    try std.testing.expectEqualStrings("/", r1);

    const r2 = try RouteTable.filePathToRoute(allocator, "Products/[slug].lynz");
    defer allocator.free(r2);
    try std.testing.expectEqualStrings("/products/{slug}", r2);
}
