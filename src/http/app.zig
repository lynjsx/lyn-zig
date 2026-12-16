//! Full-stack Lyn-Zig HTTP Application container (`App`).
//! Routes requests across embedded browser runtimes (`/_lyn/*.js`), RPC (`/_lyn/rpc`),
//! Live (`/_lyn/live`), HMR (`/_lyn/hmr`), Studio (`/_lyn/studio`), Admin (`/_lyn/admin`),
//! Broadcast (`/_lyn/events`), static assets (`public/`), pages, and JSON/multipart endpoints.
const std = @import("std");
const runtime_mod = @import("../runtime/embed.zig");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const router_mod = @import("router.zig");
const middleware = @import("middleware.zig");
const rpc_mod = @import("rpc.zig");
const context_mod = @import("../core/context.zig");

pub const SubHandler = struct {
    prefix: []const u8,
    handler: router_mod.HandlerFn,
    ctx: ?*anyopaque = null,
};

pub const SseStreamFn = *const fn (ctx: ?*anyopaque, io: std.Io, http_req: *std.http.Server.Request) anyerror!void;

pub const StreamHandler = struct {
    prefix: []const u8,
    stream_fn: SseStreamFn,
    ctx: ?*anyopaque = null,
};

pub const RequestProfile = struct {
    method: []const u8,
    path: []const u8,
    status: u16,
    duration_us: u64,
    kind: []const u8,
    timestamp_sec: i64,
};

pub const ProfilerFn = *const fn (ctx: ?*anyopaque, rec: RequestProfile) void;

pub const App = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io = null,
    base_dir: []const u8 = ".",
    public_dir: []const u8 = "public",
    spa: bool = true,
    hot: bool = false,
    debug: bool = false,
    max_upload_bytes: usize = 32 * 1024 * 1024, // 32 MiB
    trusted_origins: []const []const u8 = &.{},

    routes: router_mod.RouteTable,
    rpc: rpc_mod.ServerRegistry,
    pipeline: middleware.Pipeline,
    contexts: context_mod.ContextRegistry,
    rate_limiter: middleware.RateLimiter,

    studio: ?SubHandler = null,
    admin: ?SubHandler = null,
    live: ?SubHandler = null,
    hmr: ?SubHandler = null,
    hmr_stream: ?StreamHandler = null,
    broadcast: ?SubHandler = null,

    on_request: ?ProfilerFn = null,
    on_request_ctx: ?*anyopaque = null,

    now_sec_override: ?i64 = null,

    pub fn init(allocator: std.mem.Allocator) App {
        return .{
            .allocator = allocator,
            .routes = router_mod.RouteTable.init(allocator),
            .rpc = rpc_mod.ServerRegistry.init(allocator),
            .pipeline = middleware.Pipeline.init(allocator),
            .contexts = context_mod.ContextRegistry.init(allocator),
            .rate_limiter = middleware.RateLimiter.init(allocator),
        };
    }

    pub fn deinit(self: *App) void {
        self.routes.deinit();
        self.rpc.deinit();
        self.pipeline.deinit();
        self.contexts.deinit();
        self.rate_limiter.deinit();
    }

    pub fn use(self: *App, name: []const u8, func: middleware.MiddlewareFn, ctx: ?*anyopaque) !void {
        try self.pipeline.use(name, func, ctx);
    }

    pub fn mountStudio(self: *App, handler: router_mod.HandlerFn, ctx: ?*anyopaque) void {
        self.studio = .{ .prefix = "/_lyn/studio", .handler = handler, .ctx = ctx };
    }

    pub fn mountAdmin(self: *App, prefix: []const u8, handler: router_mod.HandlerFn, ctx: ?*anyopaque) void {
        self.admin = .{ .prefix = if (prefix.len > 0) prefix else "/_lyn/admin", .handler = handler, .ctx = ctx };
    }

    pub fn mountLive(self: *App, handler: router_mod.HandlerFn, ctx: ?*anyopaque) void {
        self.live = .{ .prefix = "/_lyn/live", .handler = handler, .ctx = ctx };
    }

    pub fn mountHmr(self: *App, handler: router_mod.HandlerFn, ctx: ?*anyopaque) void {
        self.hmr = .{ .prefix = "/_lyn/hmr", .handler = handler, .ctx = ctx };
    }

    pub fn mountHmrStream(self: *App, stream_fn: SseStreamFn, ctx: ?*anyopaque) void {
        self.hmr_stream = .{ .prefix = "/_lyn/hmr", .stream_fn = stream_fn, .ctx = ctx };
    }

    pub fn mountBroadcast(self: *App, handler: router_mod.HandlerFn, ctx: ?*anyopaque) void {
        self.broadcast = .{ .prefix = "/_lyn/events", .handler = handler, .ctx = ctx };
    }

    pub fn currentEpochSec(self: *const App) i64 {
        if (self.now_sec_override) |v| return v;
        if (self.io) |io| {
            const ts = std.Io.Clock.real.now(io);
            return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
        }
        return 1700000000;
    }

    pub fn handle(self: *App, req: *Request) !Response {
        const start_ns: i96 = if (self.io) |io| std.Io.Clock.awake.now(io).nanoseconds else 0;
        var kind: []const u8 = "page";

        // Admin Console & Studio bypass global CORS middleware (Admin strips CORS & sets DENY)
        if (self.admin) |adm| {
            if (matchesPrefix(req.path, adm.prefix)) {
                const res = try adm.handler(adm.ctx, req);
                self.recordProfile(req, res.status, "admin", start_ns);
                return res;
            }
        }
        if (self.studio) |stu| {
            if (matchesPrefix(req.path, stu.prefix)) {
                const res = try stu.handler(stu.ctx, req);
                self.recordProfile(req, res.status, "studio", start_ns);
                return res;
            }
        }

        var dispatch_ctx = DispatchCtx{ .app = self, .kind = &kind };
        const res = try self.pipeline.run(req, dispatchCore, &dispatch_ctx);
        self.recordProfile(req, res.status, kind, start_ns);
        return res;
    }

    fn recordProfile(self: *App, req: *const Request, status: u16, kind: []const u8, start_ns: i96) void {
        const hook = self.on_request orelse return;
        const end_ns: i96 = if (self.io) |io| std.Io.Clock.awake.now(io).nanoseconds else start_ns;
        const dur_us: u64 = if (end_ns > start_ns) @intCast(@divTrunc(end_ns - start_ns, 1000)) else 0;
        hook(self.on_request_ctx, .{
            .method = req.method,
            .path = req.path,
            .status = status,
            .duration_us = dur_us,
            .kind = kind,
            .timestamp_sec = self.currentEpochSec(),
        });
    }

    const DispatchCtx = struct {
        app: *App,
        kind: *[]const u8,
    };

    fn dispatchCore(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const dctx: *DispatchCtx = @ptrCast(@alignCast(raw_ctx.?));
        const self = dctx.app;

        // 1. Embedded browser runtime scripts (/_lyn/*.js)
        if (std.mem.startsWith(u8, req.path, "/_lyn/") and std.mem.endsWith(u8, req.path, ".js")) {
            const fname = req.path[6..];
            if (runtime_mod.moduleScript(fname)) |script| {
                dctx.kind.* = "runtime";
                var res = Response.init(req.allocator, 200);
                errdefer res.deinit();
                try res.setHeader("Content-Type", "application/javascript; charset=utf-8");
                try res.setHeader("Cache-Control", if (self.hot) "no-store" else "public, max-age=31536000, immutable");
                res.setBodyOwned(try req.allocator.dupe(u8, script));
                return res;
            }
        }

        // 2. Direct Server Function RPC (POST /_lyn/rpc)
        if (std.mem.eql(u8, req.path, "/_lyn/rpc")) {
            dctx.kind.* = "rpc";
            return self.rpc.handleHttp(req, self.trusted_origins, self.currentEpochSec());
        }

        // 3. Realtime live() hub (/_lyn/live)
        if (self.live) |lv| {
            if (matchesPrefix(req.path, lv.prefix)) {
                dctx.kind.* = "live";
                return lv.handler(lv.ctx, req);
            }
        }

        // 4. HMR SSE hub (/_lyn/hmr)
        if (self.hmr) |h| {
            if (matchesPrefix(req.path, h.prefix)) {
                dctx.kind.* = "hmr";
                return h.handler(h.ctx, req);
            }
        }

        // 5. Broadcast SSE / WS (/_lyn/events)
        if (self.broadcast) |bc| {
            if (matchesPrefix(req.path, bc.prefix)) {
                dctx.kind.* = "broadcast";
                return bc.handler(bc.ctx, req);
            }
        }

        // 6. Registered Pages and Endpoints
        if (try self.routes.match(req.allocator, req.method, req.path)) |matched_val| {
            var matched = matched_val;
            defer matched.deinit(req.allocator);

            const route = matched.route;
            dctx.kind.* = if (route.kind == .page) "page" else "endpoint";

            // Copy matched params onto Request
            var pit = matched.params.iterator();
            while (pit.next()) |e| {
                try req.params.put(req.allocator, e.key_ptr.*, e.value_ptr.*);
            }

            // Cross-site protection on unsafe endpoints
            if (route.kind == .endpoint and !req.isSafeMethod()) {
                if (req.body.len > self.max_upload_bytes) {
                    return Response.jsonRaw(req.allocator, 413, "{\"error\":\"Payload Too Large\"}");
                }
                const has_auth = req.header("authorization") != null;
                if (!has_auth and !middleware.verifySameOrigin(req, self.trusted_origins)) {
                    return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Cross-site request blocked\"}");
                }
            }

            // Route-level rate limiting
            if (route.rate_limit_max > 0) {
                const rl_key = try std.fmt.allocPrint(req.allocator, "route:{s}:{s}:{s}", .{ route.method, route.pattern, req.remote_ip });
                defer req.allocator.free(rl_key);
                const check = try self.rate_limiter.hit(rl_key, route.rate_limit_max, route.rate_limit_decay, self.currentEpochSec());
                if (!check.allowed) {
                    var res = try Response.jsonRaw(req.allocator, 429, "{\"error\":\"Too Many Requests\"}");
                    var buf: [32]u8 = undefined;
                    const retry = std.fmt.bufPrint(&buf, "{d}", .{check.retry_after_sec}) catch "60";
                    try res.setHeader("Retry-After", retry);
                    return res;
                }
            }

            // Route-level auth / permission check via RPC guard hook (shared auth layer)
            if (route.auth_required or route.auth_ability != null or route.permission_key != null) {
                var ok = req.user_id != null;
                if (self.rpc.guard_fn) |guard| {
                    ok = guard(self.rpc.guard_ctx, req, route.name, route.auth_required, route.auth_ability, route.permission_key);
                }
                if (!ok) {
                    if (route.kind == .page) {
                        if (route.auth_redirect) |redir| {
                            return Response.redirect(req.allocator, redir, 302);
                        }
                    }
                    const code: u16 = if (req.user_id == null) 401 else 403;
                    return if (route.kind == .endpoint or req.isJsonRequest())
                        Response.jsonRaw(req.allocator, code, if (code == 401) "{\"error\":\"Unauthorized\"}" else "{\"error\":\"Forbidden\"}")
                    else
                        Response.text(req.allocator, code, if (code == 401) "Unauthorized" else "Forbidden");
                }
            }

            return route.handler(route.ctx, req);
        }

        // 7. Static files under public/ (GET/HEAD only, path-traversal hardened)
        if (self.io) |io| {
            if (std.ascii.eqlIgnoreCase(req.method, "GET") or std.ascii.eqlIgnoreCase(req.method, "HEAD")) {
                if (try self.tryServeStatic(io, req)) |static_res| {
                    dctx.kind.* = "static";
                    return static_res;
                }
            }
        }

        // 7b. Suppress noisy browser /favicon.ico 404s when no public/favicon.ico exists
        if (std.mem.eql(u8, req.path, "/favicon.ico")) {
            return Response.noContent(req.allocator);
        }

        // 8. Custom NotFound page or default 404
        if (self.routes.not_found_handler) |nf| {
            var res = try nf(self.routes.not_found_ctx, req);
            res.status = 404;
            return res;
        }
        if (req.isJsonRequest()) {
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Not Found\"}");
        }
        return Response.html(req.allocator, 404, "<!DOCTYPE html><html><head><title>404 Not Found</title></head><body><h1>404 Not Found</h1></body></html>");
    }

    fn tryServeStatic(self: *const App, io: std.Io, req: *const Request) !?Response {
        if (req.path.len <= 1) return null;
        const rel = req.path[1..];
        if (!isSafeRelativePath(rel)) return null;

        const full = try std.fs.path.join(req.allocator, &.{ self.base_dir, self.public_dir, rel });
        defer req.allocator.free(full);

        const data = std.Io.Dir.cwd().readFileAlloc(io, full, req.allocator, .limited(16 * 1024 * 1024)) catch return null;
        var res = Response.init(req.allocator, 200);
        errdefer res.deinit();
        try res.setHeader("Content-Type", mimeForPath(rel));
        try res.setHeader("Cache-Control", if (self.hot) "no-cache" else "public, max-age=3600");
        res.setBodyOwned(data);
        return res;
    }
};

pub fn matchesPrefix(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, path, prefix)) return true;
    return path.len > prefix.len and std.mem.startsWith(u8, path, prefix) and path[prefix.len] == '/';
}

pub fn isSafeRelativePath(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or rel[0] == '\\') return false;
    var segs = std.mem.splitScalar(u8, rel, '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return false;
        for (seg) |c| {
            if (c == '\\' or c == 0 or c < 0x20) return false;
        }
    }
    return true;
}

pub fn mimeForPath(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".htm")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".json")) return "application/json; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, path, ".gif")) return "image/gif";
    if (std.mem.endsWith(u8, path, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    if (std.mem.endsWith(u8, path, ".woff2")) return "font/woff2";
    if (std.mem.endsWith(u8, path, ".txt")) return "text/plain; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".csv")) return "text/csv; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".xml")) return "application/xml; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

fn homePage(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.html(req.allocator, 200, "<h1>Welcome to Lyn-Zig</h1>");
}

test "App routes pages, embedded runtime assets, and 404s" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();

    try app.routes.addPage("/", "Index", homePage, null);

    var req1 = try Request.init(allocator, "GET", "/");
    defer req1.deinit();
    var res1 = try app.handle(&req1);
    defer res1.deinit();
    try std.testing.expectEqual(@as(u16, 200), res1.status);
    try std.testing.expectEqualStrings("<h1>Welcome to Lyn-Zig</h1>", res1.body);

    var req2 = try Request.init(allocator, "GET", "/_lyn/lyn.js");
    defer req2.deinit();
    var res2 = try app.handle(&req2);
    defer res2.deinit();
    try std.testing.expectEqual(@as(u16, 200), res2.status);
    try std.testing.expect(res2.body.len > 1000);

    var req3 = try Request.init(allocator, "GET", "/does-not-exist");
    defer req3.deinit();
    var res3 = try app.handle(&req3);
    defer res3.deinit();
    try std.testing.expectEqual(@as(u16, 404), res3.status);
}
