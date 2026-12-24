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
const security = @import("security.zig");
const node_mod = @import("../core/node.zig");
const sync_mod = @import("../core/sync.zig");
const trace_mod = @import("../core/trace.zig");
const mask = @import("../core/mask.zig");
const whence = @import("../core/whence.zig");
const db_mod = @import("../db/db.zig");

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
    /// "page", "endpoint", "rpc", "static", "studio"...
    kind: []const u8,
    timestamp_sec: i64,
    /// Only during the call: `on_request` copies what it keeps.
    req: *const Request,
    /// Null when the handler failed: the server answers 500 then
    res: ?*const Response = null,
    trace: ?*const trace_mod.Trace = null,
    err: ?[]const u8 = null,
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
    /// Production mode (H-02): set from `LYN_ENV`/`APP_ENV` (see `security.isProductionEnv`). Turns off Studio,
    /// HMR and error details regardless of `debug`/`hot`.
    production: bool = false,
    /// Body limit for endpoints and uploads (H-06); `/_lyn/rpc` uses `rpc.max_body_bytes` (1 MiB).
    max_upload_bytes: usize = 10 * 1024 * 1024, // 10 MiB
    trusted_origins: []const []const u8 = &.{},
    /// Proxies whose `X-Forwarded-For`/`X-Forwarded-Proto` are believed (exact IPs, or prefixes ending in "." or ":").
    trusted_proxies: []const []const u8 = &.{},
    /// Default security headers on every response (H-05); null turns them off.
    security_headers: ?middleware.SecurityHeaders = .{},

    routes: router_mod.RouteTable,
    rpc: rpc_mod.ServerRegistry,
    /// Answers every request instead of the app: a process that runs one `//lyn:service` (service/split.zig)
    service: ?struct { handler: *const fn (ctx: ?*anyopaque, req: *Request) anyerror!Response, ctx: ?*anyopaque } = null,
    pipeline: middleware.Pipeline,
    /// Middlewares for single routes, by the names in `RouteEntry.middlewares`.
    named: middleware.Pipeline,
    contexts: context_mod.ContextRegistry,
    rate_limiter: middleware.RateLimiter,

    studio: ?SubHandler = null,
    admin: ?SubHandler = null,
    live: ?SubHandler = null,
    hmr: ?SubHandler = null,
    hmr_stream: ?StreamHandler = null,
    broadcast: ?SubHandler = null,

    /// Finds out who asks (sets `req.user_id`) before anything else looks at the request.
    authenticate: ?*const fn (ctx: ?*anyopaque, req: *Request) void = null,
    authenticate_ctx: ?*anyopaque = null,
    /// Development only: the account that the developer acts as (Studio's Account Impersonation), after `authenticate`.
    act_as: ?*const fn (ctx: ?*anyopaque, req: *Request) void = null,
    act_as_ctx: ?*anyopaque = null,

    on_request: ?ProfilerFn = null,
    on_request_ctx: ?*anyopaque = null,

    now_sec_override: ?i64 = null,

    pub fn init(allocator: std.mem.Allocator) App {
        return .{
            .allocator = allocator,
            .routes = router_mod.RouteTable.init(allocator),
            .rpc = rpc_mod.ServerRegistry.init(allocator),
            .pipeline = middleware.Pipeline.init(allocator),
            .named = middleware.Pipeline.init(allocator),
            .contexts = context_mod.ContextRegistry.init(allocator),
            .rate_limiter = middleware.RateLimiter.init(allocator),
        };
    }

    pub fn deinit(self: *App) void {
        self.routes.deinit();
        self.rpc.deinit();
        self.pipeline.deinit();
        self.named.deinit();
        self.contexts.deinit();
        self.rate_limiter.deinit();
    }

    pub fn use(self: *App, name: []const u8, func: middleware.MiddlewareFn, ctx: ?*anyopaque) !void {
        try self.pipeline.use(name, func, ctx);
    }

    /// Registers a middleware for the routes that name it in `RouteEntry.middlewares`.
    pub fn defineMiddleware(self: *App, name: []const u8, func: middleware.MiddlewareFn, ctx: ?*anyopaque) !void {
        try self.named.use(name, func, ctx);
        try self.rpc.named.use(name, func, ctx);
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

    /// Error names in 500 responses only in development (H-02).
    pub fn showErrorDetails(self: *const App) bool {
        return !self.production and (self.debug or self.hot);
    }

    /// Whether the answer to this visitor may say what went wrong: in development, to the developer at this computer.
    /// Everybody else gets what production says. For an error page of your own, too.
    pub fn showsErrorsTo(self: *const App, req: *const Request) bool {
        return self.showErrorDetails() and security.mayReadErrors(req);
    }

    /// The answer when a handler returned an error that isn't the visitor's. What it was is always in the log, and in
    /// development also which statement of the app it came from.
    pub fn failed(self: *const App, req: *const Request, err: anyerror) !Response {
        const way = @errorReturnTrace();
        var arena: std.heap.ArenaAllocator = .init(req.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const at = if (self.showErrorDetails()) whence.note(a, way) else "";
        if (!@import("builtin").is_test) std.log.err("{s} {s}: {f}{s}", .{ req.method, security.logSafe(a, req.path), db_mod.named(err), at });
        return self.tell(req, try std.fmt.allocPrint(a, "Internal Server Error: {f}{s}", .{ db_mod.named(err), at }));
    }

    /// The answer that something went wrong: `said`, without the passwords in it, to the developer at this computer, and to
    /// everybody else nothing about it.
    pub fn tell(self: *const App, req: *const Request, said: []const u8) !Response {
        const a = req.allocator;
        const wants = req.header("accept") orelse "";
        const page = std.mem.indexOf(u8, wants, "text/html") != null;
        if (!self.showsErrorsTo(req))
            return Response.text(a, 500, if (page and self.showErrorDetails()) "Internal Server Error\n\n" ++ security.where_errors_are else "Internal Server Error");
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const shown = try mask.secrets(arena.allocator(), .ofApp(), said);
        // (the browser's side of a server function shows the text of `error`)
        if (req.header("x-lyn-rpc") != null or (!page and std.mem.indexOf(u8, wants, "application/json") != null)) return Response.jsonValue(a, 500, .{ .@"error" = shown });
        return Response.text(a, 500, shown);
    }

    /// Body limit for a request path (H-06): RPC/JSON calls are small, endpoints/uploads larger.
    pub fn bodyLimitFor(self: *const App, path: []const u8) usize {
        if (std.mem.eql(u8, path, "/_lyn/rpc")) return self.rpc.max_body_bytes;
        return self.max_upload_bytes;
    }

    pub fn handle(self: *App, req: *Request) !Response {
        const start_ns: i96 = if (self.io) |io| std.Io.Clock.awake.now(io).nanoseconds else 0;
        var kind: []const u8 = "page";

        // Client IP and scheme: forwarded values only from a trusted proxy (H-12)
        if (req.peer_ip == null) req.peer_ip = req.remote_ip;
        if (self.trusted_proxies.len > 0) {
            req.remote_ip = security.clientIpFromForwarded(req.peer_ip.?, req.header("x-forwarded-for"), self.trusted_proxies);
            if (!std.mem.eql(u8, req.remote_ip, req.peer_ip.?)) {
                if (req.header("x-forwarded-proto")) |proto| req.is_https = std.ascii.eqlIgnoreCase(std.mem.trim(u8, proto, " "), "https");
            }
        }

        // `/admin/` and `/admin` are the same route, so middlewares see the same path (`target` keeps the original)
        req.path = router_mod.normalizePath(req.path);

        const outer_request = sync_mod.in_request;
        sync_mod.in_request = true;
        defer sync_mod.in_request = outer_request;

        // Component nodes built while handling this request
        var nodes = std.heap.ArenaAllocator.init(req.allocator);
        defer nodes.deinit();
        const outer_scope = node_mod.enterScope(nodes.allocator());
        defer node_mod.leaveScope(outer_scope);

        // What the request does, for Studio's Profiler (nobody listens in production)
        var notes: trace_mod.Trace = .{ .allocator = nodes.allocator() };
        const outer_trace = trace_mod.current;
        if (self.on_request != null) trace_mod.current = &notes;
        defer trace_mod.current = outer_trace;

        const res = self.answer(req, &kind) catch |err| {
            self.recordProfile(req, null, kind, start_ns, &notes, @errorName(err));
            return err;
        };
        self.recordProfile(req, &res, kind, start_ns, &notes, null);
        return res;
    }

    fn answer(self: *App, req: *Request, kind: *[]const u8) !Response {
        if (self.service) |sv| {
            kind.* = "rpc";
            var res = try sv.handler(sv.ctx, req);
            errdefer res.deinit();
            for (req.out_cookies.items) |c| try res.addHeader("Set-Cookie", c);
            try defaultCacheControl(req, &res, "rpc");
            return res;
        }

        if (self.authenticate) |f| if (req.user_id == null) f(self.authenticate_ctx, req);

        if (!self.production) if (self.act_as) |f| f(self.act_as_ctx, req);

        var res = try self.handleInner(req, kind);
        errdefer res.deinit();
        for (req.out_cookies.items) |c| try res.addHeader("Set-Cookie", c);
        try defaultCacheControl(req, &res, kind.*);
        if (self.security_headers) |*sh| try sh.apply(req, &res);
        return res;
    }

    fn handleInner(self: *App, req: *Request, kind: *[]const u8) !Response {
        // Admin Console & Studio bypass global CORS middleware (Admin strips CORS & sets DENY)
        if (self.admin) |adm| {
            if (matchesPrefix(req.path, adm.prefix)) {
                kind.* = "admin";
                return adm.handler(adm.ctx, req);
            }
        }
        // Studio is development tooling: never served in production (H-01/H-02)
        if (self.studio) |stu| {
            if (matchesPrefix(req.path, stu.prefix) and !self.production) {
                kind.* = "studio";
                return stu.handler(stu.ctx, req);
            }
        }

        var dispatch_ctx = DispatchCtx{ .app = self, .kind = kind };
        return self.pipeline.run(req, dispatchCore, &dispatch_ctx);
    }

    /// Answers a request that the app itself makes for the visitor of another one (the Admin Console's call of an
    /// endpoint): with the app's middlewares, the route's guards and its rate limit.
    pub fn callRoute(self: *App, req: *Request) !Response {
        var kind: []const u8 = "endpoint";
        var ctx = DispatchCtx{ .app = self, .kind = &kind };
        return self.pipeline.run(req, dispatchCore, &ctx);
    }

    /// H-39: a response for one user must not be kept by a shared cache. Without a `Cache-Control` a cache may store
    /// a page on its own judgement, so answers that depend on who asks get one unless the handler set its own.
    fn defaultCacheControl(req: *const Request, res: *Response, kind: []const u8) !void {
        if (res.getHeader("Cache-Control") != null) return;
        const value = if (std.mem.eql(u8, kind, "rpc") or std.mem.eql(u8, kind, "studio"))
            "no-store"
        else if (req.user_id != null or req.header("cookie") != null or req.header("authorization") != null or res.getHeader("Set-Cookie") != null)
            "private, no-cache"
        else
            return;
        try res.setHeader("Cache-Control", value);
    }

    fn recordProfile(self: *App, req: *const Request, res: ?*const Response, kind: []const u8, start_ns: i96, notes: *const trace_mod.Trace, err: ?[]const u8) void {
        const hook = self.on_request orelse return;
        const end_ns: i96 = if (self.io) |io| std.Io.Clock.awake.now(io).nanoseconds else start_ns;
        const dur_us: u64 = if (end_ns > start_ns) @intCast(@divTrunc(end_ns - start_ns, 1000)) else 0;
        hook(self.on_request_ctx, .{
            .method = req.method,
            .path = req.path,
            .status = if (res) |x| x.status else 500,
            .duration_us = dur_us,
            .kind = kind,
            .timestamp_sec = self.currentEpochSec(),
            .req = req,
            .res = res,
            .trace = notes,
            .err = err,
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
                // Kept only under the address of this version: never an older runtime with a newer page
                const current = if (req.query("v")) |v| std.mem.eql(u8, v, runtime_mod.version) else false;
                try res.setHeader("Cache-Control", if (self.hot) "no-store" else if (current) "public, max-age=31536000, immutable" else "no-cache");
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

        // 4. HMR SSE hub (/_lyn/hmr): development only
        if (self.hmr) |h| {
            if (matchesPrefix(req.path, h.prefix) and !self.production) {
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
            if (trace_mod.current) |t| {
                t.handler = route.name;
                t.pattern = route.pattern;
            }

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
                // Only a Bearer token exempts the request from the cross-site check (H-07)
                if (!middleware.hasBearerAuthorization(req) and !middleware.verifySameOrigin(req, self.trusted_origins)) {
                    return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Cross-site request blocked\"}");
                }
            }

            // Route-level rate limiting
            if (route.rate_limit_max > 0) {
                var ip_buf: [security.rate_key_len]u8 = undefined;
                const rl_key = try std.fmt.allocPrint(req.allocator, "route:{s}:{s}:{s}", .{ route.method, route.pattern, security.rateLimitAddress(&ip_buf, req.remote_ip) });
                defer req.allocator.free(rl_key);
                const check = try self.rate_limiter.hit(rl_key, route.rate_limit_max, route.rate_limit_decay, self.currentEpochSec());
                if (!check.allowed) {
                    var res = if (route.kind == .endpoint or req.isJsonRequest())
                        try Response.jsonRaw(req.allocator, 429, "{\"error\":\"Too Many Requests\"}")
                    else
                        try Response.text(req.allocator, 429, "Too Many Requests");
                    var buf: [32]u8 = undefined;
                    const retry = std.fmt.bufPrint(&buf, "{d}", .{check.retry_after_sec}) catch "60";
                    try res.setHeader("Retry-After", retry);
                    return res;
                }
            }

            // Route-level auth / permission check via RPC guard hook (shared auth layer). Fails closed (H-13):
            // an ability or permission with no guard registered to check it is denied, never skipped.
            if (route.auth_required or route.auth_ability != null or route.permission_key != null) {
                var ok = req.user_id != null;
                if (self.rpc.guard_fn) |guard| {
                    ok = guard(self.rpc.guard_ctx, req, route.name, route.auth_required, route.auth_ability, route.permission_key);
                } else if (route.auth_ability != null or route.permission_key != null) {
                    if (!@import("builtin").is_test) std.log.warn("route {s} needs an ability/permission but no guard is registered (app.rpc.setGuard): denied", .{route.pattern});
                    ok = false;
                }
                if (!ok) {
                    if (route.kind == .page) {
                        if (route.auth_redirect) |redir| {
                            return Response.redirect(req.allocator, redir, 302);
                        }
                        // (whoever is signed in and may not see the page is told so: signing in again wouldn't help)
                        if (req.user_id == null and self.hasSignIn(req)) return Response.redirect(req.allocator, "/login", 302);
                    }
                    const code: u16 = if (req.user_id == null) 401 else 403;
                    if (route.kind == .page and code == 403 and !self.production) if (route.permission_key) |key| {
                        const said = try std.fmt.allocPrint(req.allocator, "Forbidden: this account needs the permission {s}. While you develop, give it a role that has it in the Admin Console: /_lyn/admin, Access Control\n", .{key});
                        defer req.allocator.free(said);
                        return Response.text(req.allocator, code, said);
                    };
                    return if (route.kind == .endpoint or req.isJsonRequest())
                        Response.jsonRaw(req.allocator, code, if (code == 401) "{\"error\":\"Unauthorized\"}" else "{\"error\":\"Forbidden\"}")
                    else
                        Response.text(req.allocator, code, if (code == 401) "Unauthorized" else "Forbidden");
                }
            }

            if (route.middlewares.len == 0) return route.handler(route.ctx, req) catch |err| badInput(req, err);
            return self.named.runNamed(route.middlewares, req, route.handler, route.ctx) catch |err| {
                // Fails closed: the missing one may have been what protects the route
                if (err == error.UnknownMiddleware and !@import("builtin").is_test) std.log.err("route {s} names a middleware that app.defineMiddleware() doesn't know", .{route.pattern});
                return badInput(req, err);
            };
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

        // 8. 404: JSON for API clients (whatever page the app has for browsers), then the custom NotFound page
        if (req.isJsonRequest()) {
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Not Found\"}");
        }
        if (self.routes.not_found_handler) |nf| {
            var res = try nf(self.routes.not_found_ctx, req);
            res.status = 404;
            return res;
        }
        return Response.html(req.allocator, 404, "<!DOCTYPE html><html><head><title>404 Not Found</title></head><body><h1>404 Not Found</h1></body></html>");
    }

    /// Whether the app has a page to sign in at, which this request isn't for already, and which is open.
    fn hasSignIn(self: *const App, req: *const Request) bool {
        if (!std.ascii.eqlIgnoreCase(req.method, "GET") and !std.ascii.eqlIgnoreCase(req.method, "HEAD")) return false;
        if (std.mem.eql(u8, router_mod.normalizePath(req.path), "/login")) return false;
        for (self.routes.routes.items) |*r| {
            if (r.kind == .page and std.mem.eql(u8, router_mod.normalizePath(r.pattern), "/login")) return !r.auth_required and r.auth_ability == null and r.permission_key == null;
        }
        return false;
    }

    fn tryServeStatic(self: *const App, io: std.Io, req: *const Request) !?Response {
        if (req.path.len <= 1) return null;
        const rel = req.path[1..];
        if (!isSafeRelativePath(rel)) return null;

        const full = try std.fs.path.join(req.allocator, &.{ self.base_dir, self.public_dir, rel });
        defer req.allocator.free(full);
        const root = try std.fs.path.join(req.allocator, &.{ self.base_dir, self.public_dir });
        defer req.allocator.free(root);
        // Symlinks that resolve outside public/ are not followed (H-10)
        if (!security.pathWithinRoot(io, req.allocator, root, full)) return null;

        const data = std.Io.Dir.cwd().readFileAlloc(io, full, req.allocator, .limited(16 * 1024 * 1024)) catch return null;
        var res = Response.init(req.allocator, 200);
        errdefer res.deinit();
        try res.setHeader("Content-Type", mimeForPath(rel));
        try res.setHeader("Cache-Control", if (self.hot) "no-cache" else "public, max-age=3600");
        res.setBodyOwned(data);
        return res;
    }
};

/// A request body that isn't JSON, or is too deep or too big for `parseJsonBody`, is the client's mistake: `400` with
/// `{"error": ...}` when the handler returns the error (`try req.parseJsonBody(...)`), never a `500`. Signing in too
/// often (`error.TooManyAttempts` of `lyn.auth.attempt`) is a `429`. Other errors go on.
pub fn badInput(req: *Request, err: anyerror) anyerror!Response {
    if (err == error.TooManyAttempts) return Response.tooManyAttempts(req.allocator);
    const message = switch (err) {
        error.InvalidJson => "{\"error\":\"Invalid JSON body\"}",
        error.JsonTooDeep => "{\"error\":\"JSON body nested too deeply\"}",
        error.JsonTooManyKeys => "{\"error\":\"JSON body has too many keys\"}",
        error.InvalidBoundary => "{\"error\":\"Invalid form: its boundary is longer than 70 characters\"}",
        error.TooManyParts => return Response.jsonRaw(req.allocator, 413, "{\"error\":\"The form has too many fields or files\"}"),
        else => return err,
    };
    return Response.jsonRaw(req.allocator, 400, message);
}

pub fn matchesPrefix(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, path, prefix)) return true;
    return path.len > prefix.len and std.mem.startsWith(u8, path, prefix) and path[prefix.len] == '/';
}

/// A public/ path that may be served (H-10): no traversal, backslashes or control bytes, and no dotfiles or
/// dot-directories (`.env`, `.git/`), except `/.well-known/`.
pub fn isSafeRelativePath(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/' or rel[0] == '\\') return false;
    var segs = std.mem.splitScalar(u8, rel, '/');
    var first = true;
    while (segs.next()) |seg| {
        defer first = false;
        if (seg.len == 0) return false;
        if (seg[0] == '.' and !(first and std.mem.eql(u8, seg, ".well-known"))) return false;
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
    try std.testing.expectEqualStrings("no-cache", res2.getHeader("Cache-Control").?);

    inline for (.{ .{ "/_lyn/lyn.js?v=" ++ runtime_mod.version, "public, max-age=31536000, immutable" }, .{ "/_lyn/lyn.js?v=older", "no-cache" } }) |case| {
        var req_v = try Request.init(allocator, "GET", case[0]);
        defer req_v.deinit();
        var res_v = try app.handle(&req_v);
        defer res_v.deinit();
        try std.testing.expectEqualStrings(case[1], res_v.getHeader("Cache-Control").?);
    }

    var req3 = try Request.init(allocator, "GET", "/does-not-exist");
    defer req3.deinit();
    var res3 = try app.handle(&req3);
    defer res3.deinit();
    try std.testing.expectEqual(@as(u16, 404), res3.status);
}

fn guardedPage(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.text(req.allocator, 200, "admin-only");
}

test "App fails closed without a guard, sends default security headers, honours trusted proxies (H-05/H-12/H-13)" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    try app.routes.add(.{ .method = "GET", .pattern = "/admin", .kind = .page, .name = "Admin", .handler = guardedPage, .auth_ability = "admin" });
    try app.routes.addPage("/", "Index", homePage, null);

    var req = try Request.init(allocator, "GET", "/admin");
    defer req.deinit();
    req.user_id = "member-without-guard";
    var res = try app.handle(&req);
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 403), res.status);

    var req2 = try Request.init(allocator, "GET", "/");
    defer req2.deinit();
    var res2 = try app.handle(&req2);
    defer res2.deinit();
    try std.testing.expectEqualStrings("nosniff", res2.getHeader("X-Content-Type-Options").?);
    try std.testing.expectEqualStrings("SAMEORIGIN", res2.getHeader("X-Frame-Options").?);
    try std.testing.expectEqualStrings("strict-origin-when-cross-origin", res2.getHeader("Referrer-Policy").?);
    try std.testing.expectEqualStrings("same-origin", res2.getHeader("Cross-Origin-Opener-Policy").?);
    try std.testing.expect(res2.getHeader("Strict-Transport-Security") == null);

    // X-Forwarded-For ignored from an untrusted peer, used from a trusted one
    var req3 = try Request.init(allocator, "GET", "/");
    defer req3.deinit();
    req3.remote_ip = "198.51.100.7";
    try req3.addHeader("X-Forwarded-For", "203.0.113.9");
    var res3 = try app.handle(&req3);
    defer res3.deinit();
    try std.testing.expectEqualStrings("198.51.100.7", req3.remote_ip);

    app.trusted_proxies = &.{"127.0.0.1"};
    var req4 = try Request.init(allocator, "GET", "/");
    defer req4.deinit();
    req4.remote_ip = "127.0.0.1";
    try req4.addHeader("X-Forwarded-For", "203.0.113.9");
    try req4.addHeader("X-Forwarded-Proto", "https");
    var res4 = try app.handle(&req4);
    defer res4.deinit();
    try std.testing.expectEqualStrings("203.0.113.9", req4.remote_ip);
    try std.testing.expect(req4.is_https);
    try std.testing.expect(!req4.isLoopback());
}

test "what went wrong is told to the developer at this computer, and to nobody else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    const Case = struct { told: bool, ip: []const u8 = "127.0.0.1", headers: []const [2][]const u8 = &.{} };
    const at = [2][]const u8{ "Host", "localhost:8080" };
    const cases = [_]Case{
        .{ .told = true },
        .{ .told = true, .ip = "::1", .headers = &.{ at, .{ "Sec-Fetch-Site", "same-origin" }, .{ "Origin", "http://localhost:8080" } } },
        .{ .told = true, .headers = &.{ at, .{ "X-Forwarded-For", "127.0.0.1" } } },
        // A link on another site, or a provider's way back: the site can't read the page that opens
        .{ .told = true, .headers = &.{ at, .{ "Sec-Fetch-Site", "cross-site" }, .{ "Sec-Fetch-Mode", "navigate" } } },
        // ...but its script could, where the app allows that (CORS)
        .{ .told = false, .headers = &.{ at, .{ "Sec-Fetch-Site", "cross-site" }, .{ "Sec-Fetch-Mode", "cors" } } },
        .{ .told = false, .headers = &.{ at, .{ "Origin", "https://other.example" }, .{ "Sec-Fetch-Mode", "navigate" } } },
        .{ .told = false, .ip = "192.0.2.7" },
        .{ .told = false, .ip = "192.0.2.7", .headers = &.{ at, .{ "X-Forwarded-For", "127.0.0.1" } } },
        .{ .told = false, .ip = "" },
        .{ .told = false, .headers = &.{ at, .{ "X-Forwarded-For", "192.0.2.7" } } },
        .{ .told = false, .headers = &.{ at, .{ "X-Forwarded-For", "192.0.2.7" }, .{ "Sec-Fetch-Site", "cross-site" }, .{ "Sec-Fetch-Mode", "navigate" } } },
        .{ .told = false, .headers = &.{.{ "Host", "rebound.example" }} },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        for ([_][]const u8{ "text/html,application/xhtml+xml,*/*;q=0.8", "application/json", "" }) |wants| {
            var req = try Request.init(a, "GET", "/print");
            req.remote_ip = c.ip;
            for (c.headers) |h| try req.addHeader(h[0], h[1]);
            if (wants.len > 0) try req.addHeader("Accept", wants);
            const plain = "Internal Server Error";
            const elsewhere = if (std.mem.startsWith(u8, wants, "text/html")) plain ++ "\n\n" ++ security.where_errors_are else plain;
            for ([_]struct { debug: bool, hot: bool, production: bool, says: []const u8 }{
                .{ .debug = true, .hot = false, .production = false, .says = if (c.told) plain ++ ": NoPaper" else elsewhere },
                .{ .debug = false, .hot = true, .production = false, .says = if (c.told) plain ++ ": NoPaper" else elsewhere },
                .{ .debug = false, .hot = false, .production = false, .says = plain },
                .{ .debug = true, .hot = true, .production = true, .says = plain },
            }) |s| {
                app.debug = s.debug;
                app.hot = s.hot;
                app.production = s.production;
                const res = try app.failed(&req, error.NoPaper);
                try std.testing.expectEqual(@as(u16, 500), res.status);
                const json = std.mem.eql(u8, wants, "application/json") and std.mem.endsWith(u8, s.says, "NoPaper");
                try std.testing.expectEqualStrings(if (json) "{\"error\":\"Internal Server Error: NoPaper\"}" else s.says, res.body);
            }
        }
    }
    // The visitor whom a trusted proxy names isn't the one who connected
    app.debug = true;
    app.production = false;
    app.trusted_proxies = &.{"192.0.2.1"};
    try app.routes.addPage("/", "Index", homePage, null);
    var req = try Request.init(a, "GET", "/");
    req.remote_ip = "192.0.2.1";
    try req.addHeader("X-Forwarded-For", "127.0.0.1");
    _ = try app.handle(&req);
    try std.testing.expectEqualStrings("127.0.0.1", req.remote_ip);
    try std.testing.expect(!app.showsErrorsTo(&req));
}

test "an error tells the developer the statement that it came from, and never a password" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const F = struct {
        var line: u32 = 0;

        fn page(_: ?*anyopaque, _: *Request) anyerror!Response {
            line = @src().line + 1;
            return error.NoPaper;
        }
    };
    const before = whence.use(.{ .root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "src", a), .cache = ".lyn-cache", .sources = &.{} });
    defer _ = whence.use(before);
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    app.debug = true;
    try app.routes.add(.{ .method = "GET", .pattern = "/print", .kind = .endpoint, .name = "print", .handler = F.page });
    for ([_]struct { ip: []const u8 = "127.0.0.1", rpc: bool = false, production: bool = false, told: bool }{
        .{ .told = true },
        .{ .told = true, .rpc = true },
        .{ .told = false, .ip = "192.0.2.7" },
        .{ .told = false, .ip = "192.0.2.7", .rpc = true },
        .{ .told = false, .production = true },
    }) |c| {
        app.production = c.production;
        var req = try Request.init(a, "GET", "/print");
        req.remote_ip = c.ip;
        if (c.rpc) try req.addHeader("X-Lyn-Rpc", "1");
        const res = app.handle(&req) catch |err| try app.failed(&req, err);
        try std.testing.expectEqual(@as(u16, 500), res.status);
        if (!c.told) {
            try std.testing.expectEqualStrings("Internal Server Error", res.body);
            continue;
        }
        const said = try std.fmt.allocPrint(a, "Internal Server Error: NoPaper (http/app.zig:{d})", .{F.line});
        if (@import("builtin").mode != .debug and std.mem.indexOf(u8, res.body, "app.zig") == null) continue; // (built without the way of an error)
        try std.testing.expectEqualStrings(if (c.rpc) try std.fmt.allocPrint(a, "{{\"error\":\"{s}\"}}", .{said}) else said, res.body);
    }
    app.production = false;
    var req = try Request.init(a, "GET", "/print");
    req.remote_ip = "127.0.0.1";
    const res = try app.tell(&req, "no answer from redis://ada:hunter2@cache.example");
    try std.testing.expectEqualStrings("no answer from redis://" ++ mask.text ++ "@cache.example", res.body);
}

test "too often: a page says so in words, an endpoint in JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    try app.routes.add(.{ .method = "GET", .pattern = "/page", .kind = .page, .name = "Page", .handler = homePage, .rate_limit_max = 1, .rate_limit_decay = 60 });
    try app.routes.add(.{ .method = "GET", .pattern = "/data", .kind = .endpoint, .name = "data", .handler = homePage, .rate_limit_max = 1, .rate_limit_decay = 60 });
    const json = "{\"error\":\"Too Many Requests\"}";
    for ([_]struct { []const u8, []const u8, u16, []const u8 }{
        .{ "/page", "text/html", 200, "<h1>" },
        .{ "/page", "text/html", 429, "Too Many Requests" },
        .{ "/page", "application/json", 429, json },
        .{ "/data", "text/html", 200, "<h1>" },
        .{ "/data", "text/html", 429, json },
    }) |c| {
        var req = try Request.init(a, "GET", c[0]);
        try req.addHeader("Accept", c[1]);
        const res = try app.handle(&req);
        try std.testing.expectEqual(c[2], res.status);
        try std.testing.expect(std.mem.startsWith(u8, res.body, c[3]));
        try std.testing.expectEqual(c[2] == 429, res.getHeader("Retry-After") != null);
        if (c[2] == 429) try std.testing.expectEqual(c[3].len == json.len, std.mem.startsWith(u8, res.getHeader("Content-Type").?, "application/json"));
    }
}

test "static paths refuse dotfiles and traversal (H-10)" {
    try std.testing.expect(!isSafeRelativePath(".env"));
    try std.testing.expect(!isSafeRelativePath("assets/.git/config"));
    try std.testing.expect(!isSafeRelativePath("../etc/passwd"));
    try std.testing.expect(!isSafeRelativePath("a//b"));
    try std.testing.expect(isSafeRelativePath(".well-known/security.txt"));
    try std.testing.expect(isSafeRelativePath("css/site.css"));
}

fn greetPage(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.text(req.allocator, 200, req.user_id orelse "guest");
}

fn publicPage(_: ?*anyopaque, req: *Request) anyerror!Response {
    var res = try Response.text(req.allocator, 200, "same for all");
    try res.setHeader("Cache-Control", "public, max-age=60");
    return res;
}

test "responses for one user are not left to shared caches (H-39)" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    try app.routes.addPage("/", "Index", greetPage, null);
    try app.routes.addPage("/public", "Public", publicPage, null);
    for ([_]struct { []const u8, []const u8, bool, ?[]const u8 }{
        .{ "GET", "/", false, null },
        .{ "GET", "/", true, "private, no-cache" },
        .{ "GET", "/missing", true, "private, no-cache" },
        .{ "GET", "/public", true, "public, max-age=60" },
        .{ "POST", "/_lyn/rpc", false, "no-store" },
    }) |c| {
        var req = try Request.init(allocator, c[0], c[1]);
        defer req.deinit();
        if (c[2]) try req.addHeader("Cookie", "sid=1");
        var res = try app.handle(&req);
        defer res.deinit();
        if (c[3]) |want| try std.testing.expectEqualStrings(want, res.getHeader("Cache-Control").?) else try std.testing.expect(res.getHeader("Cache-Control") == null);
    }
}

fn pathGuard(_: ?*anyopaque, req: *Request, next: middleware.NextFn, next_ctx: ?*anyopaque) anyerror!Response {
    if (std.mem.eql(u8, req.path, "/admin") or std.mem.startsWith(u8, req.path, "/admin/")) return Response.text(req.allocator, 403, "no");
    return next(next_ctx, req);
}

fn denyAll(_: ?*anyopaque, req: *Request, _: middleware.NextFn, _: ?*anyopaque) anyerror!Response {
    return Response.text(req.allocator, 403, "no");
}

fn plainHandler(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.text(req.allocator, 200, "secret");
}

test "a path that reaches a route is the one its middleware sees, and named middlewares run (H-13)" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    try app.use("guard", pathGuard, null);
    try app.routes.addEndpoint("GET", "/admin", "admin", plainHandler, null);
    try app.routes.addEndpoint("GET", "/admin/{id}", "adminItem", plainHandler, null);
    for ([_][]const u8{ "/admin", "/admin/", "//admin", "/admin//", "///admin/5", "//admin/5", "/admin%20", "/admin%0A", "/%61dmin" }) |path| {
        var req = try Request.init(allocator, "GET", path);
        defer req.deinit();
        var res = try app.handle(&req);
        defer res.deinit();
        try std.testing.expect(res.status == 403 or res.status == 404);
    }

    try app.routes.add(.{ .method = "GET", .pattern = "/reports", .kind = .endpoint, .name = "reports", .handler = plainHandler, .middlewares = &.{"staffOnly"} });
    var req = try Request.init(allocator, "GET", "/reports");
    defer req.deinit();
    try std.testing.expectError(error.UnknownMiddleware, app.handle(&req));
    try app.defineMiddleware("staffOnly", denyAll, null);
    var res = try app.handle(&req);
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 403), res.status);

    // Server functions too
    try app.rpc.register(.{ .name = "wipe", .handler = plainFunction, .middlewares = &.{"staffOnly"} });
    try app.rpc.register(.{ .name = "typo", .handler = plainFunction, .middlewares = &.{"stafOnly"} });
    try app.rpc.register(.{ .name = "open", .handler = plainFunction });
    var call = try Request.init(allocator, "POST", "/_lyn/rpc");
    defer call.deinit();
    try call.addHeader("X-Lyn-Rpc", "1");
    call.body = "{\"fn\":\"typo\"}";
    try std.testing.expectError(error.UnknownMiddleware, app.handle(&call));
    for ([_][]const u8{ "{\"fn\":\"wipe\"}", "{\"fn\":\"open\"}" }, [_]u16{ 403, 200 }) |body, status| {
        call.body = body;
        var r = try app.handle(&call);
        defer r.deinit();
        try std.testing.expectEqual(status, r.status);
    }
}

fn plainFunction(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror!rpc_mod.RpcResult {
    return .{ .ok_json = try allocator.dupe(u8, "1") };
}

const OverrideProbe = struct {
    perms: @import("../auth/permissions.zig").Permissions,
    app: App,

    fn handler(raw: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *OverrideProbe = @ptrCast(@alignCast(raw.?));
        if (std.mem.eql(u8, req.path, "/grant")) try self.perms.setGrantOverride(&.{"*"});
        return Response.text(req.allocator, if (self.perms.allowed(req.user_id, "users.delete")) 200 else 403, "");
    }

    fn status(self: *OverrideProbe, path: []const u8) !u16 {
        var req = try Request.init(std.testing.allocator, "GET", path);
        defer req.deinit();
        var res = try self.app.handle(&req);
        defer res.deinit();
        return res.status;
    }

    fn visitor(self: *OverrideProbe, out: *u16) void {
        out.* = self.status("/x") catch 0;
    }
};

test "permissions granted for a test or in a request don't reach other visitors (H-47)" {
    const allocator = std.testing.allocator;
    var p: OverrideProbe = .{ .perms = .init(allocator), .app = App.init(allocator) };
    defer p.perms.deinit();
    defer p.app.deinit();
    for ([_][]const u8{ "/x", "/grant" }) |path| try p.app.routes.addEndpoint("GET", path, "probe", OverrideProbe.handler, &p);

    try std.testing.expectError(error.GrantOverrideInRequest, p.status("/grant"));
    try std.testing.expectEqual(@as(u16, 403), try p.status("/x"));
    // Set by a test, it holds for the requests that this test makes, and not for another thread's
    try p.perms.setGrantOverride(&.{"users.*"});
    try std.testing.expectEqual(@as(u16, 200), try p.status("/x"));
    var other: u16 = 0;
    const t = try std.Thread.spawn(.{}, OverrideProbe.visitor, .{ &p, &other });
    t.join();
    try std.testing.expectEqual(@as(u16, 403), other);
    try p.perms.setGrantOverride(null);
    try std.testing.expectEqual(@as(u16, 403), try p.status("/x"));
}

fn jsonEcho(_: ?*anyopaque, req: *Request) anyerror!Response {
    var parsed = try req.parseJsonBody(req.allocator);
    defer parsed.deinit();
    return Response.jsonValue(req.allocator, 200, parsed.value);
}

fn customNotFound(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.html(req.allocator, 404, "<!DOCTYPE html><h1>Lost?</h1>");
}

test "a body that isn't JSON is a 400 with {\"error\"} on every path, never a 500" {
    const a = std.testing.allocator;
    var app = App.init(a);
    defer app.deinit();
    try app.routes.addEndpoint("POST", "/api/echo", "echo", jsonEcho, null);
    try app.rpc.register(.{ .name = "open", .handler = plainFunction });
    const deep = "[" ++ @as([300]u8, @splat('[')) ++ "1" ++ @as([300]u8, @splat(']')) ++ "]";
    for ([_][]const u8{ "/api/echo", "/_lyn/rpc" }) |path| {
        for ([_][]const u8{ "{\"a\":", "{\"a\":1,\"a\":2}", "[\"\\ud800\"]", "nope", deep }) |body| {
            var req = try Request.init(a, "POST", path);
            defer req.deinit();
            try req.addHeader("X-Lyn-Rpc", "1");
            try req.addHeader("Content-Type", "application/json");
            req.body = body;
            // `try req.parseJsonBody(...)` in an endpoint used to give 500 Internal Server Error
            var res = try app.handle(&req);
            defer res.deinit();
            try std.testing.expectEqual(@as(u16, 400), res.status);
            try std.testing.expect(std.mem.startsWith(u8, res.body, "{\"error\":\""));
        }
    }
    // A form that can't be read as one, too
    try app.routes.addEndpoint("POST", "/api/form", "form", formParts, null);
    for ([_]struct { []const u8, []const u8, u16 }{
        .{ "x", "--x\r\n\r\n--x--", 200 },
        .{ "x", std.mem.sliceAsBytes(&many_parts), 413 },
        .{ &@as([71]u8, @splat('b')), "", 400 },
    }) |c| {
        var req = try Request.init(a, "POST", "/api/form");
        defer req.deinit();
        const kind = try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{c[0]});
        defer a.free(kind);
        try req.addHeader("Content-Type", kind);
        req.body = c[1];
        var res = try app.handle(&req);
        defer res.deinit();
        try std.testing.expectEqual(c[2], res.status);
        if (c[2] != 200) try std.testing.expect(std.mem.startsWith(u8, res.body, "{\"error\":\""));
    }
    var ok = try Request.init(a, "POST", "/api/echo");
    defer ok.deinit();
    ok.body = "{\"n\":2.5,\"s\":\"\\u00e9\"}";
    var res = try app.handle(&ok);
    defer res.deinit();
    try std.testing.expectEqualStrings("{\"n\":2.5,\"s\":\"\u{e9}\"}", res.body);
}

const many_parts: [20_000][9]u8 = @splat("--x\r\n\r\n\r\n".*);

fn formParts(_: ?*anyopaque, req: *Request) anyerror!Response {
    var form = try req.parseMultipart(req.allocator);
    defer form.deinit();
    return Response.text(req.allocator, 200, "read");
}

fn tooOften(_: ?*anyopaque, _: *Request) anyerror!Response {
    return error.TooManyAttempts;
}

fn tooOftenCalled(_: ?*anyopaque, _: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror!rpc_mod.RpcResult {
    return error.TooManyAttempts;
}

test "signing in too often is a 429, not a 500, in an endpoint and in a server function" {
    const a = std.testing.allocator;
    var app = App.init(a);
    defer app.deinit();
    try app.routes.addEndpoint("POST", "/api/login", "login", tooOften, null);
    try app.rpc.register(.{ .name = "signIn", .handler = tooOftenCalled });
    for ([_][]const u8{ "/api/login", "/_lyn/rpc" }) |path| {
        var req = try Request.init(a, "POST", path);
        defer req.deinit();
        try req.addHeader("X-Lyn-Rpc", "1");
        try req.addHeader("Content-Type", "application/json");
        req.body = "{\"fn\":\"signIn\",\"args\":[]}";
        var res = try app.handle(&req);
        defer res.deinit();
        try std.testing.expectEqual(@as(u16, 429), res.status);
        try std.testing.expectEqualStrings("60", res.getHeader("Retry-After").?);
    }
}

test "API clients get the JSON 404 even when the app has its own NotFound page (DC-22)" {
    const a = std.testing.allocator;
    var app = App.init(a);
    defer app.deinit();
    app.routes.setNotFound(customNotFound, null);
    var api = try Request.init(a, "GET", "/api/nope");
    defer api.deinit();
    try api.addHeader("Accept", "application/json");
    var res = try app.handle(&api);
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 404), res.status);
    try std.testing.expectEqualStrings("{\"error\":\"Not Found\"}", res.body);
    var page = try Request.init(a, "GET", "/nope");
    defer page.deinit();
    try page.addHeader("Accept", "text/html");
    var pres = try app.handle(&page);
    defer pres.deinit();
    try std.testing.expectEqual(@as(u16, 404), pres.status);
    try std.testing.expect(std.mem.indexOf(u8, pres.body, "Lost?") != null);
}
