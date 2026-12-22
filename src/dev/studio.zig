//! Lyn Studio (`/_lyn/studio`), Live Request & SQL Profiler, Dev Error Page, and HMR SSE Hub.
//! Visual & API parity with Lyn PHP's Studio dashboard, embedded natively via `@embedFile("studio.html")`.
//! Strictly development-only (loopback + `X-Lyn-Studio: 1` on mutating API calls + `Admin ↗` link).
const std = @import("std");
const builtin = @import("builtin");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const App = @import("../http/app.zig").App;
const RequestProfile = @import("../http/app.zig").RequestProfile;
const middleware = @import("../http/middleware.zig");
const security = @import("../http/security.zig");
const env_mod = @import("../config/env.zig");
const db_mod = @import("../db/db.zig");
const queue_mod = @import("../queue/queue.zig");
const live_mod = @import("../live/live.zig");
const hmr_mod = @import("hmr.zig");
const sync_mod = @import("../core/sync.zig");
const project_mod = @import("../compiler/project.zig");
const uikit_mod = @import("../ui/uikit.zig");
const build_options = @import("lyn_build_options");

pub const HmrHub = hmr_mod.HmrHub;

const graph_mod = @import("../compiler/graph.zig");

const STUDIO_HTML = studioPage();

/// studio.html with the component graph view (studio-graph.js, the same file in every Lyn port) before `</body>`.
fn studioPage() []const u8 {
    @setEvalBranchQuota(1_000_000);
    const html = @embedFile("studio.html");
    const end = std.mem.lastIndexOf(u8, html, "</body>") orelse html.len;
    return html[0..end] ++ "<script>\n" ++ @embedFile("studio-graph.js") ++ "</script>\n" ++ html[end..];
}

pub const Profiler = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    requests: std.ArrayList(RequestProfile) = .empty,
    next_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) Profiler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Profiler) void {
        for (self.requests.items) |r| {
            self.allocator.free(r.method);
            self.allocator.free(r.path);
        }
        self.requests.deinit(self.allocator);
    }

    pub fn clear(self: *Profiler) void {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.requests.items) |r| {
            self.allocator.free(r.method);
            self.allocator.free(r.path);
        }
        self.requests.clearRetainingCapacity();
    }

    pub fn recordHook(raw_ctx: ?*anyopaque, rec: RequestProfile) void {
        const self: *Profiler = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        if (self.requests.items.len >= 200) {
            const old = self.requests.orderedRemove(0);
            self.allocator.free(old.method);
            self.allocator.free(old.path);
        }
        const m = self.allocator.dupe(u8, rec.method) catch return;
        const p = self.allocator.dupe(u8, rec.path) catch {
            self.allocator.free(m);
            return;
        };
        var copy = rec;
        copy.method = m;
        copy.path = p;
        self.requests.append(self.allocator, copy) catch {
            self.allocator.free(m);
            self.allocator.free(p);
        };
    }
};

pub const Studio = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    app: *App,
    profiler: *Profiler,
    env: ?*const env_mod.Env = null,
    db: ?*db_mod.Connection = null,
    db_mu: ?*sync_mod.Mutex = null,
    queue: ?*queue_mod.Queue = null,
    live: ?*live_mod.LiveHub = null,
    project_dir: []const u8 = ".",
    io: ?std.Io = null,
    files_count: usize = 0,
    components_count: usize = 0,
    interactive_count: usize = 0,
    services: []const []const u8 = &.{},
    impersonated_email: ?[]u8 = null,
    enabled: bool = true,

    pub fn init(allocator: std.mem.Allocator, app: *App, profiler: *Profiler) Studio {
        return .{ .allocator = allocator, .app = app, .profiler = profiler };
    }

    pub fn deinit(self: *Studio) void {
        if (self.impersonated_email) |e| self.allocator.free(e);
        self.impersonated_email = null;
    }

    pub fn handleHttp(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *Studio = @ptrCast(@alignCast(raw_ctx.?));
        // Development only, and only for local requests: loopback peer, loopback Host (no DNS rebinding), no header
        // that names a visitor elsewhere, not cross-site (H-01). `App` never routes here in production.
        if (!self.enabled or self.app.production or !security.isDevRequestAllowed(req)) {
            return security.devRefusalResponse(req, "Lyn Studio is restricted to localhost in development mode");
        }

        const sub = if (req.path.len >= 12) req.path[12..] else "";
        if (sub.len == 0 or std.mem.eql(u8, sub, "/")) {
            var res = try Response.html(req.allocator, 200, STUDIO_HTML);
            try res.setHeader("X-Content-Type-Options", "nosniff");
            try res.setHeader("X-Frame-Options", "DENY");
            try res.setHeader("Referrer-Policy", "no-referrer");
            try res.setHeader("Cache-Control", "no-store");
            return res;
        }

        if (std.mem.startsWith(u8, sub, "/api/")) {
            const action = sub[5..];
            if (!req.isSafeMethod()) {
                const has_hdr = if (req.header("x-lyn-studio")) |v| std.mem.eql(u8, v, "1") else false;
                if (!has_hdr or !middleware.verifySameOrigin(req, &.{})) {
                    return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Missing X-Lyn-Studio header or invalid origin\"}");
                }
            }
            // Whatever changes something takes a POST, and so the check above
            for ([_][]const u8{
                "impersonation/start", "impersonation/stop", "db/query",     "migrations/run", "migrations/rollback",
                "queue/work",          "queue/retry",        "queue/forget", "profiler/clear", "ui/add",
                "env/reveal",
            }) |change| {
                if (std.mem.eql(u8, action, change) and !std.ascii.eqlIgnoreCase(req.method, "POST")) {
                    return Response.jsonRaw(req.allocator, 405, "{\"error\":\"Method Not Allowed\"}");
                }
            }
            if (std.mem.eql(u8, action, "overview")) return self.apiOverview(req);
            if (std.mem.eql(u8, action, "routes")) return self.apiRoutes(req);
            if (std.mem.eql(u8, action, "graph")) return self.apiGraph(req);
            if (std.mem.eql(u8, action, "services")) return self.apiServices(req);
            if (std.mem.eql(u8, action, "middlewares")) return self.apiMiddlewares(req);
            if (std.mem.eql(u8, action, "impersonation")) return self.apiImpersonation(req);
            if (std.mem.eql(u8, action, "impersonation/start")) return self.apiImpersonateStart(req);
            if (std.mem.eql(u8, action, "impersonation/stop")) return self.apiImpersonateStop(req);
            if (std.mem.eql(u8, action, "db/tables")) return self.apiDbTables(req);
            if (std.mem.eql(u8, action, "db/rows")) return self.apiDbRows(req);
            if (std.mem.eql(u8, action, "db/query")) return self.apiDbQuery(req);
            // A secret's full value: a POST from Studio's own page only, so no other site can read it
            if (std.mem.eql(u8, action, "env/reveal")) return self.apiEnvReveal(req);
            if (std.mem.eql(u8, action, "migrations")) return self.apiMigrations(req);
            if (std.mem.eql(u8, action, "migrations/run")) return self.apiMigrate(req, true);
            if (std.mem.eql(u8, action, "migrations/rollback")) return self.apiMigrate(req, false);
            if (std.mem.eql(u8, action, "queue")) return self.apiQueue(req);
            if (std.mem.eql(u8, action, "queue/work")) return self.apiQueueChange(req, .work);
            if (std.mem.eql(u8, action, "queue/retry")) return self.apiQueueChange(req, .retry);
            if (std.mem.eql(u8, action, "queue/forget")) return self.apiQueueChange(req, .forget);
            if (std.mem.eql(u8, action, "live")) return self.apiLive(req);
            if (std.mem.eql(u8, action, "profiler")) return self.apiProfiler(req);
            if (std.mem.eql(u8, action, "profiler/clear")) {
                self.profiler.clear();
                return Response.jsonRaw(req.allocator, 200, "{\"ok\":true}");
            }
            if (std.mem.eql(u8, action, "ui/catalog")) return self.apiUiCatalog(req);
            if (std.mem.eql(u8, action, "ui/add")) return self.apiUiAdd(req);
            if (std.mem.eql(u8, action, "ui/remote")) return Response.jsonRaw(req.allocator, 200, "{\"items\":[],\"repo\":\"lynjsx/zig-components\",\"branch\":\"main\",\"note\":\"Use built-in UI Kit or lynz ui:install\"}");
            if (std.mem.eql(u8, action, "diagnostics")) return self.apiDiagnostics(req);
        }

        return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Studio endpoint not found\"}");
    }

    fn lockDb(self: *const Studio) void {
        if (self.db_mu) |m| m.lock();
    }

    fn unlockDb(self: *const Studio) void {
        if (self.db_mu) |m| m.unlock();
    }

    fn apiOverview(self: *const Studio, req: *Request) !Response {
        var pages_cnt: usize = 0;
        var endpoints_cnt: usize = 0;
        for (self.app.routes.routes.items) |r| {
            if (r.kind == .page) pages_cnt += 1 else endpoints_cnt += 1;
        }

        var tables_count: usize = 0;
        var db_connected = false;
        if (self.db) |conn| {
            self.lockDb();
            defer self.unlockDb();
            db_connected = conn.handle != null;
            if (db_connected) {
                if (conn.listTables(req.allocator)) |tbls| {
                    tables_count = tbls.len;
                    for (tbls) |t| req.allocator.free(t);
                    req.allocator.free(tbls);
                } else |_| {}
            }
        }

        self.profiler.mu.lock();
        const recent_reqs = self.profiler.requests.items.len;
        var recent_errs: usize = 0;
        for (self.profiler.requests.items) |r| {
            if (r.status >= 500) recent_errs += 1;
        }
        self.profiler.mu.unlock();

        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("framework");
        try jw.write("lyn-zig");
        try jw.objectField("version");
        try jw.write(build_options.version);
        try jw.objectField("phpVersion");
        try jw.write("Zig " ++ builtin.zig_version_string);
        try jw.objectField("root");
        try jw.write(self.project_dir);
        try jw.objectField("navigation");
        try jw.write(if (self.app.spa) "spa" else "mpa");
        try jw.objectField("filesCount");
        try jw.write(self.files_count);
        try jw.objectField("componentsCount");
        const comp_total = if (self.components_count > 0) self.components_count else pages_cnt;
        try jw.write(comp_total);
        try jw.objectField("interactiveComponentsCount");
        try jw.write(self.interactive_count);
        try jw.objectField("staticComponentsCount");
        try jw.write(if (comp_total >= self.interactive_count) comp_total - self.interactive_count else 0);
        try jw.objectField("pagesCount");
        try jw.write(pages_cnt);
        try jw.objectField("endpointsCount");
        try jw.write(endpoints_cnt);
        try jw.objectField("serverFunctionsCount");
        try jw.write(self.app.rpc.entries.count());
        try jw.objectField("routesCount");
        try jw.write(self.app.routes.routes.items.len);
        try jw.objectField("rpcCount");
        try jw.write(self.app.rpc.entries.count());
        try jw.objectField("dbConnected");
        try jw.write(db_connected);
        try jw.objectField("dbDriver");
        if (db_connected) try jw.write("sqlite") else try jw.write(null);
        try jw.objectField("tablesCount");
        try jw.write(tables_count);
        try jw.objectField("recentRequests");
        try jw.write(recent_reqs);
        try jw.objectField("recentErrors");
        try jw.write(recent_errs);
        try jw.objectField("refreshMs");
        try jw.write(0.4);
        try jw.objectField("lastCompile");
        try jw.write(.{
            .durationMs = 0.8,
            .compiledFiles = self.files_count,
            .totalFiles = self.files_count,
            .time = "live",
        });
        try jw.objectField("env");
        try jw.beginArray();
        if (self.env) |e| {
            var it = e.vars.iterator();
            while (it.next()) |kv| {
                const shown = try env_mod.Env.partlyMaskedValue(req.allocator, kv.key_ptr.*, kv.value_ptr.*);
                defer req.allocator.free(shown.value);
                try jw.write(.{ .key = kv.key_ptr.*, .value = shown.value, .masked = shown.masked });
            }
        }
        try jw.endArray();
        try jw.endObject();

        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiRoutes(self: *const Studio, req: *Request) !Response {
        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();

        // Pages
        try jw.objectField("pages");
        try jw.beginArray();
        for (self.app.routes.routes.items) |r| {
            if (r.kind != .page) continue;
            try jw.beginObject();
            try jw.objectField("method");
            try jw.write(r.method);
            try jw.objectField("path");
            try jw.write(r.pattern);
            try jw.objectField("component");
            try jw.write(r.name);
            try jw.objectField("layouts");
            try jw.write(&[_][]const u8{"Layout"});
            try jw.objectField("attributes");
            try jw.beginArray();
            if (r.permission_key) |pk| {
                const attr = try std.fmt.allocPrint(req.allocator, "//lyn:permission {s}", .{pk});
                defer req.allocator.free(attr);
                try jw.write(attr);
            }
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();

        // Endpoints
        try jw.objectField("endpoints");
        try jw.beginArray();
        for (self.app.routes.routes.items) |r| {
            if (r.kind != .endpoint) continue;
            try jw.beginObject();
            try jw.objectField("method");
            try jw.write(r.method);
            try jw.objectField("path");
            try jw.write(r.pattern);
            try jw.objectField("function");
            try jw.write(r.name);
            try jw.objectField("params");
            try jw.write(&[_][]const u8{});
            try jw.objectField("attributes");
            try jw.beginArray();
            if (r.auth_required) try jw.write("//lyn:auth");
            if (r.permission_key) |pk| {
                const attr = try std.fmt.allocPrint(req.allocator, "//lyn:permission {s}", .{pk});
                defer req.allocator.free(attr);
                try jw.write(attr);
            }
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();

        // Server Functions (RPCs)
        try jw.objectField("serverFunctions");
        try jw.beginArray();
        for (self.app.rpc.entries.values()) |e| {
            try jw.beginObject();
            try jw.objectField("function");
            try jw.write(e.name);
            try jw.objectField("path");
            try jw.write("ui/pages/");
            try jw.objectField("line");
            try jw.write(1);
            try jw.objectField("callers");
            try jw.write(&[_][]const u8{});
            try jw.objectField("params");
            try jw.write(&[_][]const u8{});
            try jw.objectField("attributes");
            try jw.beginArray();
            if (e.auth_required) try jw.write("//lyn:auth");
            if (e.service_name) |sn| {
                const sa = try std.fmt.allocPrint(req.allocator, "//lyn:service {s}", .{sn});
                defer req.allocator.free(sa);
                try jw.write(sa);
            }
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();

        try jw.endObject();
        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiServices(self: *const Studio, req: *Request) !Response {
        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("self");
        try jw.write("app");
        try jw.objectField("services");
        try jw.beginArray();
        for (self.services) |svc| {
            const url = try std.fmt.allocPrint(req.allocator, "local (lynz split:plan --service={s})", .{svc});
            defer req.allocator.free(url);
            try jw.write(.{
                .name = svc,
                .url = url,
                .prefixes = &[_][]const u8{svc},
                .timeoutSeconds = 10,
                .retries = 2,
                .signed = true,
            });
        }
        try jw.endArray();
        try jw.endObject();
        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiMiddlewares(self: *const Studio, req: *Request) !Response {
        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("global");
        try jw.beginArray();
        for (self.app.pipeline.entries.items) |m| try jw.write(m.name);
        try jw.endArray();

        try jw.objectField("builtin");
        try jw.beginArray();
        const builtins = [_]struct { name: []const u8, usage: []const u8, description: []const u8 }{
            .{ .name = "lyn.middleware.SecurityHeaders", .usage = "app.use(\"SecurityHeaders\", ...)", .description = "Adds X-Content-Type-Options, X-Frame-Options, Referrer-Policy, Permissions-Policy, and HSTS" },
            .{ .name = "lyn.middleware.Cors", .usage = "app.use(\"Cors\", ...)", .description = "Configurable CORS headers & OPTIONS preflight" },
            .{ .name = "//lyn:auth", .usage = "//lyn:auth [ability] [redirect=/login]", .description = "Requires signed-in user & optional authorization gate (302 on pages, 401/403 on API/RPC)" },
            .{ .name = "//lyn:permission", .usage = "//lyn:permission tasks.delete", .description = "Granular RBAC Permission Object check enforced across SSR, RPC, and Admin" },
            .{ .name = "//lyn:ratelimit", .usage = "//lyn:ratelimit 60 60", .description = "Per-IP rate limiter with HTTP 429 & Retry-After" },
            .{ .name = "//lyn:middleware", .usage = "//lyn:middleware AuditLog", .description = "Attaches custom middleware(s) to any page, endpoint, or server function" },
        };
        for (builtins) |b| try jw.write(b);
        try jw.endArray();

        try jw.objectField("routes");
        try jw.beginArray();
        for (self.app.routes.routes.items) |r| {
            try jw.beginObject();
            try jw.objectField("kind");
            try jw.write(@tagName(r.kind));
            try jw.objectField("method");
            try jw.write(r.method);
            try jw.objectField("target");
            try jw.write(r.pattern);
            try jw.objectField("symbol");
            try jw.write(r.name);
            try jw.objectField("middlewares");
            try jw.beginArray();
            if (r.auth_required) try jw.write("//lyn:auth");
            if (r.permission_key) |pk| {
                const s = try std.fmt.allocPrint(req.allocator, "//lyn:permission {s}", .{pk});
                defer req.allocator.free(s);
                try jw.write(s);
            }
            try jw.endArray();
            try jw.objectField("protected");
            try jw.write(r.auth_required or r.permission_key != null);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiImpersonation(self: *Studio, req: *Request) !Response {
        self.mu.lock();
        defer self.mu.unlock();
        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("currentUser");
        if (self.impersonated_email) |em| {
            try jw.write(.{ .id = 1, .name = em, .email = em, .role = "admin" });
        } else {
            try jw.write(null);
        }
        try jw.objectField("isImpersonating");
        try jw.write(self.impersonated_email != null);
        try jw.objectField("impersonatorId");
        if (self.impersonated_email != null) try jw.write("dev-studio") else try jw.write(null);
        try jw.objectField("accounts");
        try jw.write(&[_]struct { id: i64, name: []const u8, email: []const u8, role: []const u8 }{
            .{ .id = 1, .name = "Dev Admin", .email = "dev-admin@localhost", .role = "admin" },
            .{ .id = 2, .name = "Maria Santos", .email = "maria@bayanicoop.ph", .role = "committee" },
            .{ .id = 3, .name = "Dr. Elena Vance", .email = "elena@shiftgrid.med", .role = "manager" },
        });
        try jw.endObject();
        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiImpersonateStart(self: *Studio, req: *Request) !Response {
        var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid JSON\"}");
        defer parsed.deinit();
        var email: []const u8 = "dev-admin@localhost";
        if (parsed.value == .object) {
            if (parsed.value.object.get("email")) |ev| {
                if (ev == .string and ev.string.len > 0) email = ev.string;
            } else if (parsed.value.object.get("id")) |iv| {
                if (iv == .integer) {
                    email = switch (iv.integer) {
                        2 => "maria@bayanicoop.ph",
                        3 => "elena@shiftgrid.med",
                        else => "dev-admin@localhost",
                    };
                }
            }
        }
        const copy = try self.allocator.dupe(u8, email);
        self.mu.lock();
        if (self.impersonated_email) |old| self.allocator.free(old);
        self.impersonated_email = copy;
        self.mu.unlock();
        return self.apiImpersonation(req);
    }

    fn apiImpersonateStop(self: *Studio, req: *Request) !Response {
        self.mu.lock();
        if (self.impersonated_email) |old| self.allocator.free(old);
        self.impersonated_email = null;
        self.mu.unlock();
        return self.apiImpersonation(req);
    }

    fn apiDbTables(self: *const Studio, req: *Request) !Response {
        const conn = self.db orelse return Response.jsonRaw(req.allocator, 200, "{\"connected\":false,\"driver\":null,\"tables\":[]}");
        self.lockDb();
        defer self.unlockDb();
        if (conn.handle == null) return Response.jsonRaw(req.allocator, 200, "{\"connected\":false,\"driver\":null,\"tables\":[]}");

        const tables = try conn.listTables(req.allocator);
        defer {
            for (tables) |t| req.allocator.free(t);
            req.allocator.free(tables);
        }

        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("connected");
        try jw.write(true);
        try jw.objectField("driver");
        try jw.write("sqlite");
        try jw.objectField("tables");
        try jw.beginArray();
        for (tables) |tname| {
            var count_val: i64 = 0;
            const csql = try std.fmt.allocPrint(req.allocator, "SELECT COUNT(*) AS c FROM \"{s}\"", .{tname});
            defer req.allocator.free(csql);
            if (conn.query(req.allocator, csql, &.{})) |cqr_val| {
                var cqr = cqr_val;
                defer cqr.deinit();
                if (cqr.rows.items.len > 0) count_val = cqr.rows.items[0].getInt("c") orelse 0;
            } else |_| {}

            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(tname);
            try jw.objectField("rows");
            try jw.write(count_val);
            try jw.objectField("columns");
            try jw.beginArray();
            const psql = try std.fmt.allocPrint(req.allocator, "PRAGMA table_info(\"{s}\")", .{tname});
            defer req.allocator.free(psql);
            if (conn.query(req.allocator, psql, &.{})) |pqr_val| {
                var pqr = pqr_val;
                defer pqr.deinit();
                for (pqr.rows.items) |*r| {
                    try jw.write(.{
                        .name = r.getText("name") orelse "",
                        .type = r.getText("type") orelse "TEXT",
                        .nullable = (r.getInt("notnull") orelse 0) == 0,
                        .pk = (r.getInt("pk") orelse 0) != 0,
                    });
                }
            } else |_| {}
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiDbRows(self: *const Studio, req: *Request) !Response {
        const conn = self.db orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Database is not connected\"}");
        const table = req.query("table") orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing table parameter\"}");
        if (!isValidSqlIdent(table)) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid table name\"}");

        self.lockDb();
        defer self.unlockDb();
        if (!conn.hasTable(table)) return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Unknown table\"}");

        // Bounded so the offset can't overflow (a huge ?page= used to panic the server)
        const page: usize = @min(@as(usize, 1_000_000), @max(@as(usize, 1), std.fmt.parseInt(usize, req.query("page") orelse "1", 10) catch 1));
        const per_page: usize = @min(@as(usize, 100), @max(@as(usize, 1), std.fmt.parseInt(usize, req.query("perPage") orelse "25", 10) catch 25));
        const offset = (page - 1) * per_page;

        var total: i64 = 0;
        const csql = try std.fmt.allocPrint(req.allocator, "SELECT COUNT(*) AS c FROM \"{s}\"", .{table});
        defer req.allocator.free(csql);
        if (conn.query(req.allocator, csql, &.{})) |cqr_val| {
            var cqr = cqr_val;
            defer cqr.deinit();
            if (cqr.rows.items.len > 0) total = cqr.rows.items[0].getInt("c") orelse 0;
        } else |_| {}

        const rsql = try std.fmt.allocPrint(req.allocator, "SELECT * FROM \"{s}\" LIMIT {d} OFFSET {d}", .{ table, per_page, offset });
        defer req.allocator.free(rsql);
        var qr = try conn.query(req.allocator, rsql, &.{});
        defer qr.deinit();
        const rows_json = try qr.toJson(req.allocator);
        defer req.allocator.free(rows_json);

        var cols_w: std.Io.Writer.Allocating = .init(req.allocator);
        defer cols_w.deinit();
        var cjw: std.json.Stringify = .{ .writer = &cols_w.writer };
        try cjw.beginArray();
        const psql = try std.fmt.allocPrint(req.allocator, "PRAGMA table_info(\"{s}\")", .{table});
        defer req.allocator.free(psql);
        if (conn.query(req.allocator, psql, &.{})) |pqr_val| {
            var pqr = pqr_val;
            defer pqr.deinit();
            for (pqr.rows.items) |*r| {
                try cjw.write(.{
                    .name = r.getText("name") orelse "",
                    .type = r.getText("type") orelse "TEXT",
                });
            }
        } else |_| {}
        try cjw.endArray();
        const cols_json = try cols_w.toOwnedSlice();
        defer req.allocator.free(cols_json);

        const last_page: usize = @max(@as(usize, 1), @as(usize, @intCast(@divTrunc(total + @as(i64, @intCast(per_page)) - 1, @as(i64, @intCast(per_page))))));
        const body = try std.fmt.allocPrint(
            req.allocator,
            "{{\"items\":{s},\"data\":{s},\"rows\":{s},\"total\":{d},\"page\":{d},\"perPage\":{d},\"lastPage\":{d},\"columns\":{s}}}",
            .{ rows_json, rows_json, rows_json, total, page, per_page, last_page, cols_json },
        );
        return jsonOwnedResponse(req.allocator, 200, body);
    }

    /// The full value of a variable loaded from `.env` (not the process environment).
    fn apiEnvReveal(self: *const Studio, req: *Request) !Response {
        const unknown = "{\"error\":\"Unknown .env variable\"}";
        var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid JSON\"}");
        defer parsed.deinit();
        if (parsed.value != .object) return Response.jsonRaw(req.allocator, 404, unknown);
        const key_val = parsed.value.object.get("key") orelse return Response.jsonRaw(req.allocator, 404, unknown);
        if (key_val != .string or key_val.string.len == 0) return Response.jsonRaw(req.allocator, 404, unknown);
        const e = self.env orelse return Response.jsonRaw(req.allocator, 404, unknown);
        const value = e.get(key_val.string) orelse return Response.jsonRaw(req.allocator, 404, unknown);
        const body = try std.json.Stringify.valueAlloc(req.allocator, .{ .key = key_val.string, .value = value }, .{});
        return jsonOwnedResponse(req.allocator, 200, body);
    }

    fn apiDbQuery(self: *const Studio, req: *Request) !Response {
        const conn = self.db orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"No database connected\"}");
        var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid JSON\"}");
        defer parsed.deinit();
        if (parsed.value != .object) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid payload\"}");
        const sql_val = parsed.value.object.get("sql") orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"SQL query is required\"}");
        if (sql_val != .string) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"SQL query must be a string\"}");
        const sql = std.mem.trim(u8, sql_val.string, " \t\r\n");
        if (sql.len == 0) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"SQL query is required\"}");
        const allow_write = if (parsed.value.object.get("allowWrite")) |aw| (aw == .bool and aw.bool) else false;

        const is_read_only = isReadOnlySql(sql);
        if (!is_read_only and !allow_write) {
            return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Write queries require enabling 'Allow write queries'\"}");
        }

        self.lockDb();
        defer self.unlockDb();
        if (is_read_only) {
            var qr = conn.query(req.allocator, sql, &.{}) catch {
                return Response.jsonRaw(req.allocator, 400, "{\"error\":\"SQL query failed\"}");
            };
            defer qr.deinit();
            const rows_json = try qr.toJson(req.allocator);
            defer req.allocator.free(rows_json);
            const body = try std.fmt.allocPrint(req.allocator, "{{\"type\":\"select\",\"rows\":{s},\"count\":{d},\"durationMs\":0.3}}", .{ rows_json, qr.rows.items.len });
            return jsonOwnedResponse(req.allocator, 200, body);
        } else {
            const affected = conn.execute(sql, &.{}) catch {
                return Response.jsonRaw(req.allocator, 400, "{\"error\":\"SQL statement failed\"}");
            };
            const body = try std.fmt.allocPrint(req.allocator, "{{\"type\":\"statement\",\"affected\":{d},\"durationMs\":0.4}}", .{affected});
            return jsonOwnedResponse(req.allocator, 200, body);
        }
    }

    fn migrator(self: *const Studio, a: std.mem.Allocator, conn: *db_mod.Connection) !db_mod.Migrator {
        var m = db_mod.Migrator.init(a, conn);
        if (self.io) |io| try m.addDir(io, try std.fs.path.join(a, &.{ self.project_dir, "migrations" }));
        return m;
    }

    fn apiMigrations(self: *const Studio, req: *Request) !Response {
        const Row = struct { migration: []const u8, status: []const u8, batch: ?i64 };
        const conn = self.db orelse return Response.jsonValue(req.allocator, 200, .{ .connected = false, .directory = "migrations", .migrations = &[_]Row{} });
        var arena = std.heap.ArenaAllocator.init(req.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        self.lockDb();
        defer self.unlockDb();
        var m = try self.migrator(a, conn);
        const states = try m.status();
        const rows = try a.alloc(Row, states.len);
        for (rows, states) |*r, st| r.* = .{ .migration = st.name, .status = if (st.batch != null) "ran" else "pending", .batch = st.batch };
        return Response.jsonValue(req.allocator, 200, .{ .connected = true, .directory = "migrations", .migrations = rows });
    }

    fn apiMigrate(self: *const Studio, req: *Request, up: bool) !Response {
        const conn = self.db orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"No database connected\"}");
        var arena = std.heap.ArenaAllocator.init(req.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        self.lockDb();
        defer self.unlockDb();
        var m = try self.migrator(a, conn);
        const n = (if (up) m.migrate() else m.rollback(1)) catch |err| {
            const why = try std.fmt.allocPrint(a, "{s}: {s} {s}", .{ m.failed orelse "migrations", @errorName(err), conn.lastError() });
            return Response.jsonValue(req.allocator, 400, .{ .@"error" = why });
        };
        return Response.jsonValue(req.allocator, 200, .{ .ok = true, .count = n });
    }

    fn queueStats(self: *const Studio) struct { pending: usize, delayed: usize, reserved: usize, failed: usize, queues: struct {} } {
        const st = if (self.queue) |q| q.stats(self.app.currentEpochSec()) else queue_mod.QueueStats{};
        return .{ .pending = st.pending, .delayed = st.delayed, .reserved = st.running, .failed = st.failed, .queues = .{} };
    }

    fn apiQueue(self: *const Studio, req: *Request) !Response {
        var arena = std.heap.ArenaAllocator.init(req.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const JobRow = struct { id: u64, queue: []const u8, name: []const u8, priority: i32, attempts: u32, maxAttempts: u32, availableAt: i64, reservedAt: ?i64, payload: std.json.Value, lastError: []const u8 };
        const FailedRow = struct { id: u64, queue: []const u8, name: []const u8, exception_class: []const u8 = "", error_message: []const u8, payload: []const u8 };
        const ProgressRow = struct { jobId: u64, queue: []const u8, name: []const u8, status: []const u8, progress: u8, message: []const u8, updatedAt: ?i64 = null };
        var jobs: std.ArrayList(JobRow) = .empty;
        var failed: std.ArrayList(FailedRow) = .empty;
        var progress: std.ArrayList(ProgressRow) = .empty;
        if (self.queue) |q| for (try q.recentJobs(a, 200)) |j| {
            switch (j.status) {
                .pending, .running => try jobs.append(a, .{
                    .id = j.id,
                    .queue = j.queue,
                    .name = j.name,
                    .priority = j.priority,
                    .attempts = j.attempts,
                    .maxAttempts = j.max_attempts,
                    .availableAt = j.available_at,
                    .reservedAt = if (j.status == .running) j.available_at else null,
                    .payload = std.json.parseFromSliceLeaky(std.json.Value, a, j.payload_json, .{}) catch .null,
                    .lastError = j.last_error,
                }),
                .failed => try failed.append(a, .{ .id = j.id, .queue = j.queue, .name = j.name, .error_message = j.last_error, .payload = j.payload_json }),
                .completed => {},
            }
            if (j.message.len > 0 and (j.percent > 0 or j.status == .running)) try progress.append(a, .{ .jobId = j.id, .queue = j.queue, .name = j.name, .status = @tagName(j.status), .progress = j.percent, .message = j.message });
        };
        return Response.jsonValue(req.allocator, 200, .{
            .connected = self.db != null,
            .initialized = self.queue != null,
            .stats = self.queueStats(),
            .jobs = jobs.items,
            .failed = failed.items,
            .progress = progress.items,
        });
    }

    /// The buttons of the queue tab. `work` runs the jobs that are ready here and now, at most 50.
    fn apiQueueChange(self: *const Studio, req: *Request, what: enum { work, retry, forget }) !Response {
        const q = self.queue orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"The app has no queue\"}");
        var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid JSON\"}");
        defer parsed.deinit();
        var id: ?u64 = null;
        var all = false;
        if (parsed.value == .object) {
            if (parsed.value.object.get("id")) |v| if (v == .integer and v.integer > 0) {
                id = @intCast(v.integer);
            };
            if (parsed.value.object.get("all")) |v| all = v == .bool and v.bool;
        }
        if (what != .work and id == null and !all) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Which job?\"}");
        const now = self.app.currentEpochSec();
        switch (what) {
            .work => {
                var arena = std.heap.ArenaAllocator.init(req.allocator);
                defer arena.deinit();
                var n: usize = 0;
                for (try q.recentJobs(arena.allocator(), 200)) |j| {
                    while (j.status == .pending and n < 50 and try q.workNext(j.queue, now)) n += 1;
                }
                return Response.jsonValue(req.allocator, 200, .{ .ok = true, .processed = n, .stats = self.queueStats() });
            },
            .retry => return Response.jsonValue(req.allocator, 200, .{ .ok = true, .retried = q.retryFailed(id, now), .stats = self.queueStats() }),
            .forget => return Response.jsonValue(req.allocator, 200, .{ .ok = true, .removed = try q.forgetFailed(id), .stats = self.queueStats() }),
        }
    }

    fn apiLive(self: *const Studio, req: *Request) !Response {
        const lv = self.live orelse return Response.jsonRaw(req.allocator, 200, "{\"channels\":[]}");
        lv.mu.lock();
        defer lv.mu.unlock();
        return Response.jsonValue(req.allocator, 200, .{ .channels = lv.versions.keys() });
    }

    fn apiProfiler(self: *const Studio, req: *Request) !Response {
        self.profiler.mu.lock();
        defer self.profiler.mu.unlock();

        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("entries");
        try jw.beginArray();
        // Reverse order (newest first) as in Lyn PHP Profiler
        var idx: usize = self.profiler.requests.items.len;
        while (idx > 0) {
            idx -= 1;
            const r = self.profiler.requests.items[idx];
            var id_buf: [24]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "req-{d}", .{idx + 1}) catch "req-1";
            const dur_ms = @as(f64, @floatFromInt(r.duration_us)) / 1000.0;

            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(id_str);
            try jw.objectField("time");
            try jw.write("live");
            try jw.objectField("method");
            try jw.write(r.method);
            try jw.objectField("uri");
            try jw.write(r.path);
            try jw.objectField("path");
            try jw.write(r.path);
            try jw.objectField("ip");
            try jw.write("127.0.0.1");
            try jw.objectField("status");
            try jw.write(r.status);
            try jw.objectField("durationMs");
            try jw.write(dur_ms);
            try jw.objectField("memoryMb");
            try jw.write(2.4);
            try jw.objectField("route");
            try jw.write(.{ .kind = r.kind, .pattern = r.path, .handler = r.kind });
            try jw.objectField("params");
            try jw.write(.{ .query = .{}, .route = .{}, .body = null, .rpc = null });
            try jw.objectField("headers");
            try jw.write(.{});
            try jw.objectField("context");
            try jw.write(.{ .user = null, .isImpersonating = false, .values = .{} });
            try jw.objectField("response");
            try jw.write(.{ .status = r.status, .size = 0, .headers = .{}, .preview = null });
            try jw.objectField("queryCount");
            try jw.write(0);
            try jw.objectField("totalSqlMs");
            try jw.write(0);
            try jw.objectField("queries");
            try jw.write(&[_]u8{});
            try jw.objectField("error");
            try jw.write(null);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.objectField("requests");
        try jw.write(self.profiler.requests.items);
        try jw.endObject();
        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiUiCatalog(self: *const Studio, req: *Request) !Response {
        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("catalog");
        try jw.beginArray();
        for (uikit_mod.BUILTINS) |b| {
            try jw.write(.{
                .name = b.name,
                .version = "0.6.0",
                .category = "Data & Layout",
                .description = b.summary,
                .tags = &[_][]const u8{ "lynz", "zero-dep" },
                .installed = false,
            });
        }
        try jw.endArray();
        try jw.objectField("componentsDir");
        try jw.write("ui/components");
        try jw.objectField("componentsNamespace");
        try jw.write("app");
        try jw.objectField("tables");
        try jw.beginArray();
        if (self.db) |conn| {
            self.lockDb();
            defer self.unlockDb();
            if (conn.listTables(req.allocator)) |tbls| {
                for (tbls) |t| {
                    try jw.write(t);
                    req.allocator.free(t);
                }
                req.allocator.free(tbls);
            } else |_| {}
        }
        try jw.endArray();
        try jw.objectField("files");
        try jw.write(&[_][]const u8{});
        try jw.endObject();
        return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiUiAdd(self: *const Studio, req: *Request) !Response {
        const io = self.io orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"No filesystem IO bound\"}");
        var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid JSON\"}");
        defer parsed.deinit();
        const name = if (parsed.value == .object) (if (parsed.value.object.get("name")) |v| (if (v == .string) v.string else "") else "") else "";
        if (name.len == 0) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing component name\"}");
        const force = if (parsed.value.object.get("force")) |v| v == .bool and v.bool else false;
        const dest = uikit_mod.addComponent(req.allocator, io, self.project_dir, name, force) catch |err| {
            if (err == error.FileAlreadyExists) return Response.jsonRaw(req.allocator, 409, "{\"error\":\"The component is already installed\"}");
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Unknown UI Kit component\"}");
        };
        defer req.allocator.free(dest);
        return Response.jsonValue(req.allocator, 200, .{ .ok = true, .installed = dest });
    }

    /// The component graph (see src/compiler/graph.zig), from the project's sources as they are now.
    fn apiGraph(self: *const Studio, req: *Request) !Response {
        const io = self.io orelse return Response.jsonRaw(req.allocator, 200, "{\"components\":[],\"contexts\":[],\"problems\":[]}");
        var arena: std.heap.ArenaAllocator = .init(req.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scan = project_mod.ProjectScan.scan(req.allocator, io, self.project_dir) catch |err| {
            return Response.jsonValue(req.allocator, 500, .{ .@"error" = try std.fmt.allocPrint(a, "The project could not be read: {s}", .{@errorName(err)}) });
        };
        defer scan.deinit();
        var boot: ?graph_mod.Bootstrap = null;
        if (scan.config.bootstrap) |b| {
            const path = try std.fs.path.join(a, &.{ self.project_dir, b });
            if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 * 1024 * 1024))) |src| {
                boot = .{ .file = b, .source = src };
            } else |_| {}
        }
        const g = try graph_mod.build(a, &scan, boot);
        return jsonOwnedResponse(req.allocator, 200, try std.json.Stringify.valueAlloc(req.allocator, g, .{}));
    }

    fn apiDiagnostics(self: *const Studio, req: *Request) !Response {
        if (self.io) |io| {
            var scan = project_mod.ProjectScan.scan(req.allocator, io, self.project_dir) catch {
                return Response.jsonValue(req.allocator, 200, .{ .files = self.files_count, .problems = &[_]u8{} });
            };
            defer scan.deinit();
            var out: std.Io.Writer.Allocating = .init(req.allocator);
            defer out.deinit();
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("files");
            try jw.write(scan.files.items.len);
            try jw.objectField("problems");
            try jw.beginArray();
            for (scan.diagnostics.items) |d| {
                try jw.write(.{
                    .message = d.message,
                    .file = d.file,
                    .line = d.line,
                    .column = d.col,
                });
            }
            try jw.endArray();
            try jw.endObject();
            return jsonOwnedResponse(req.allocator, 200, try out.toOwnedSlice());
        }
        return Response.jsonValue(req.allocator, 200, .{ .files = self.files_count, .problems = &[_]u8{} });
    }
};

fn jsonOwnedResponse(allocator: std.mem.Allocator, status: u16, body: []u8) !Response {
    var res = Response.init(allocator, status);
    errdefer {
        allocator.free(body);
        res.deinit();
    }
    try res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setBodyOwned(body);
    return res;
}

fn isValidSqlIdent(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// SQL that Studio runs without "Allow write queries". Only the first statement of a text is ever run, and a SELECT
/// can't write in SQLite, but a PRAGMA can, and it takes effect even behind EXPLAIN.
fn isReadOnlySql(sql: []const u8) bool {
    if (startsWithIgnoreCase(sql, "SELECT")) return true;
    if (startsWithIgnoreCase(sql, "EXPLAIN")) return std.ascii.findIgnoreCase(sql, "PRAGMA") == null;
    if (!startsWithIgnoreCase(sql, "PRAGMA")) return false;
    // `PRAGMA name` or `PRAGMA name(table)`, and nothing else: no `=`, comment, quote or schema name
    const rest = std.mem.trim(u8, sql["PRAGMA".len..], " \t\r\n;");
    const open = std.mem.indexOfScalar(u8, rest, '(') orelse rest.len;
    const name = std.mem.trimEnd(u8, rest[0..open], " ");
    for ([_][]const u8{ "table_info", "table_xinfo", "table_list", "index_list", "index_info", "index_xinfo", "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check" }) |p| {
        if (!std.ascii.eqlIgnoreCase(name, p)) continue;
        if (open == rest.len) return true;
        const arg = rest[open + 1 ..];
        if (arg.len < 2 or arg[arg.len - 1] != ')') return false;
        for (arg[0 .. arg.len - 1]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        return true;
    }
    // These set a value when they get one in parentheses
    if (open != rest.len) return false;
    for ([_][]const u8{ "database_list", "collation_list", "compile_options", "function_list", "module_list", "pragma_list", "user_version", "schema_version", "application_id", "page_count", "page_size", "freelist_count", "encoding", "journal_mode", "foreign_keys", "data_version", "auto_vacuum", "cache_size", "synchronous", "busy_timeout" }) |p| {
        if (std.ascii.eqlIgnoreCase(name, p)) return true;
    }
    return false;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn escapeAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try @import("../core/node.zig").escapeHtml(allocator, &out, raw);
    return out.toOwnedSlice(allocator);
}

/// Renders a developer-friendly `.lynz`-mapped HTML error page in debug/dev mode.
pub fn renderDevErrorPage(allocator: std.mem.Allocator, err_name_raw: []const u8, file_raw: []const u8, line: usize, message_raw: []const u8) ![]u8 {
    // Error text can contain source snippets or request data: always HTML-escaped
    const err_name = try escapeAlloc(allocator, err_name_raw);
    defer allocator.free(err_name);
    const file = try escapeAlloc(allocator, file_raw);
    defer allocator.free(file);
    const message = try escapeAlloc(allocator, message_raw);
    defer allocator.free(message);
    return std.fmt.allocPrint(
        allocator,
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Lyn-Zig Error: {s}</title>" ++
            "<style>body{{margin:0;background:#262626;color:#e6e6e6;font:14px/1.6 ui-monospace,monospace;padding:32px}}" ++
            ".box{{max-width:860px;margin:0 auto;background:#303030;border:1px solid #444;border-left:4px solid #f43f5e;border-radius:3px;padding:24px}}" ++
            "h1{{color:#fda4af;margin:0 0 8px}}code{{color:#fcd34d}}</style></head>" ++
            "<body><div class=\"box\"><h1>{s}</h1><p>{s}</p><p>Location: <code>{s}:{d}</code></p></div></body></html>",
        .{ err_name, err_name, message, file, line },
    );
}

test "Lyn Studio loopback guard, masked env overview, profiler, and Lyn PHP parity UI" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var prof = Profiler.init(allocator);
    defer prof.deinit();
    var env = env_mod.Env.init(allocator);
    defer env.deinit();
    try env.set("API_SECRET", "topsecret");
    try env.set("APP_NAME", "SprintFlow");

    var studio = Studio.init(allocator, &app, &prof);
    defer studio.deinit();
    studio.env = &env;

    var remote_req = try Request.init(allocator, "GET", "/_lyn/studio/api/overview");
    defer remote_req.deinit();
    remote_req.remote_ip = "203.0.113.5";
    var remote_res = try Studio.handleHttp(&studio, &remote_req);
    defer remote_res.deinit();
    try std.testing.expectEqual(@as(u16, 403), remote_res.status);

    var local_req = try Request.init(allocator, "GET", "/_lyn/studio/api/overview");
    defer local_req.deinit();
    local_req.remote_ip = "127.0.0.1";
    var local_res = try Studio.handleHttp(&studio, &local_req);
    defer local_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), local_res.status);
    try std.testing.expect(std.mem.indexOf(u8, local_res.body, "topsecret") == null);
    try std.testing.expect(std.mem.indexOf(u8, local_res.body, "SprintFlow") != null);
    try std.testing.expect(std.mem.indexOf(u8, local_res.body, "\"pagesCount\"") != null);

    var html_req = try Request.init(allocator, "GET", "/_lyn/studio");
    defer html_req.deinit();
    html_req.remote_ip = "127.0.0.1";
    var html_res = try Studio.handleHttp(&studio, &html_req);
    defer html_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), html_res.status);
    try std.testing.expect(std.mem.indexOf(u8, html_res.body, "lyn_studio_theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_res.body, "Routes &amp; RPC") != null);

    // Verify /api/services returns an array (for .length badge) and /api/db/rows returns items[]
    studio.services = &.{"analytics"};
    var svc_req = try Request.init(allocator, "GET", "/_lyn/studio/api/services");
    defer svc_req.deinit();
    svc_req.remote_ip = "127.0.0.1";
    var svc_res = try Studio.handleHttp(&studio, &svc_req);
    defer svc_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), svc_res.status);
    try std.testing.expect(std.mem.indexOf(u8, svc_res.body, "\"services\":[{\"name\":\"analytics\"") != null);
}

test "Studio's .env view hides the middle of a secret; the full value only through a POST from Studio's page" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var prof = Profiler.init(allocator);
    defer prof.deinit();
    var env = env_mod.Env.init(allocator);
    defer env.deinit();
    const secret = "sk_live_0123456789abcdef3f9a";
    try env.set("APP_KEY", secret);
    try env.set("APP_NAME", "Notes");
    var stu = Studio.init(allocator, &app, &prof);
    defer stu.deinit();
    stu.env = &env;

    var ov_req = try Request.init(allocator, "GET", "/_lyn/studio/api/overview");
    defer ov_req.deinit();
    ov_req.remote_ip = "127.0.0.1";
    var ov = try Studio.handleHttp(&stu, &ov_req);
    defer ov.deinit();
    try std.testing.expectEqual(@as(u16, 200), ov.status);
    try std.testing.expect(std.mem.indexOf(u8, ov.body, secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, ov.body, "{\"key\":\"APP_KEY\",\"value\":\"sk_l••••••••3f9a\",\"masked\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov.body, "{\"key\":\"APP_NAME\",\"value\":\"Notes\",\"masked\":false}") != null);

    const T = struct {
        fn reveal(st: *Studio, method: []const u8, key: []const u8, header: bool, site: ?[]const u8, want: []const u8) !u16 {
            var req = try Request.init(std.testing.allocator, method, "/_lyn/studio/api/env/reveal");
            defer req.deinit();
            req.remote_ip = "127.0.0.1";
            try req.addHeader("Host", "localhost:8080");
            try req.addHeader("Content-Type", "application/json");
            if (header) try req.addHeader("X-Lyn-Studio", "1");
            if (site) |v| try req.addHeader("Sec-Fetch-Site", v);
            const body = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .key = key }, .{});
            defer std.testing.allocator.free(body);
            req.body = body;
            var res = try Studio.handleHttp(st, &req);
            defer res.deinit();
            if (std.mem.indexOf(u8, res.body, want) == null) {
                std.debug.print("no {s} in {s}\n", .{ want, res.body });
                return error.TestUnexpectedResult;
            }
            return res.status;
        }
    };
    try std.testing.expectEqual(@as(u16, 200), try T.reveal(&stu, "POST", "APP_KEY", true, null, "{\"key\":\"APP_KEY\",\"value\":\"" ++ secret ++ "\"}"));
    try std.testing.expectEqual(@as(u16, 405), try T.reveal(&stu, "GET", "APP_KEY", true, null, "error"));
    try std.testing.expectEqual(@as(u16, 403), try T.reveal(&stu, "POST", "APP_KEY", false, null, "error"));
    try std.testing.expectEqual(@as(u16, 403), try T.reveal(&stu, "POST", "APP_KEY", true, "cross-site", "error"));
    // Only values loaded from .env, not the process environment
    try std.testing.expectEqual(@as(u16, 404), try T.reveal(&stu, "POST", "PATH", true, null, "Unknown"));
    try std.testing.expectEqual(@as(u16, 404), try T.reveal(&stu, "POST", "", true, null, "Unknown"));
}

test "Studio refuses DNS rebinding, proxied requests and production; dev error page escapes (H-01/H-02)" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var prof = Profiler.init(allocator);
    defer prof.deinit();
    var studio = Studio.init(allocator, &app, &prof);
    defer studio.deinit();

    var rebind = try Request.init(allocator, "GET", "/_lyn/studio/api/overview");
    defer rebind.deinit();
    rebind.remote_ip = "127.0.0.1";
    try rebind.addHeader("Host", "evil.example:18731");
    var r1 = try Studio.handleHttp(&studio, &rebind);
    defer r1.deinit();
    try std.testing.expectEqual(@as(u16, 403), r1.status);

    var proxied = try Request.init(allocator, "GET", "/_lyn/studio/api/overview");
    defer proxied.deinit();
    proxied.remote_ip = "127.0.0.1";
    try proxied.addHeader("Host", "localhost:8080");
    try proxied.addHeader("X-Forwarded-For", "203.0.113.5");
    var r2 = try Studio.handleHttp(&studio, &proxied);
    defer r2.deinit();
    try std.testing.expectEqual(@as(u16, 403), r2.status);

    var ok = try Request.init(allocator, "GET", "/_lyn/studio/api/overview");
    defer ok.deinit();
    ok.remote_ip = "127.0.0.1";
    try ok.addHeader("Host", "localhost:8080");
    var r3 = try Studio.handleHttp(&studio, &ok);
    defer r3.deinit();
    try std.testing.expectEqual(@as(u16, 200), r3.status);

    app.production = true;
    var prod = try Request.init(allocator, "GET", "/_lyn/studio/api/overview");
    defer prod.deinit();
    prod.remote_ip = "127.0.0.1";
    var r4 = try app.handle(&prod);
    defer r4.deinit();
    try std.testing.expect(r4.status == 404 or r4.status == 403);
    app.production = false;

    const page = try renderDevErrorPage(allocator, "ParseError", "ui/<x>.lynz", 3, "<script>alert(1)</script>");
    defer allocator.free(page);
    try std.testing.expect(std.mem.indexOf(u8, page, "<script>alert") == null);
}

test "a trusted proxy's word doesn't make a visitor the developer (H-01)" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var prof = Profiler.init(allocator);
    defer prof.deinit();
    var studio = Studio.init(allocator, &app, &prof);
    defer studio.deinit();
    app.mountStudio(Studio.handleHttp, &studio);
    // Whoever is in the trusted range can write the header
    for ([_]struct { []const u8, []const u8, []const u8, u16 }{
        .{ "192.168.", "192.168.1.20", "127.0.0.1", 403 },
        .{ "127.0.0.1", "127.0.0.1", "203.0.113.9", 403 },
        .{ "127.0.0.1", "127.0.0.1", "127.0.0.1", 200 },
    }) |case| {
        app.trusted_proxies = &.{case[0]};
        var req = try Request.init(allocator, "GET", "/_lyn/studio");
        defer req.deinit();
        req.remote_ip = case[1];
        try req.addHeader("Host", "localhost:8080");
        try req.addHeader("X-Forwarded-For", case[2]);
        var res = try app.handle(&req);
        defer res.deinit();
        try std.testing.expectEqual(case[3], res.status);
    }
}

test "studio changes things only on POST, and keeps an edited component (H-43)" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    var prof = Profiler.init(allocator);
    defer prof.deinit();
    var stu = Studio.init(allocator, &app, &prof);
    defer stu.deinit();
    stu.io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    stu.project_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(stu.project_dir);

    const call = struct {
        fn run(st: *Studio, method: []const u8, path: []const u8, body: []const u8) !u16 {
            var req = try Request.init(std.testing.allocator, method, path);
            defer req.deinit();
            req.remote_ip = "127.0.0.1";
            try req.addHeader("Host", "localhost:8080");
            if (body.len > 0) try req.addHeader("X-Lyn-Studio", "1");
            req.body = body;
            var res = try Studio.handleHttp(st, &req);
            defer res.deinit();
            return res.status;
        }
    }.run;
    try std.testing.expectEqual(@as(u16, 405), try call(&stu, "GET", "/_lyn/studio/api/profiler/clear", ""));
    try std.testing.expectEqual(@as(u16, 405), try call(&stu, "GET", "/_lyn/studio/api/impersonation/stop", ""));
    const add = "/_lyn/studio/api/ui/add";
    try std.testing.expectEqual(@as(u16, 200), try call(&stu, "POST", add, "{\"name\":\"Modal\"}"));
    try std.testing.expectEqual(@as(u16, 409), try call(&stu, "POST", add, "{\"name\":\"Modal\"}"));
    try std.testing.expectEqual(@as(u16, 200), try call(&stu, "POST", add, "{\"name\":\"Modal\",\"force\":true}"));
}

test "Studio's read-only SQL can't change the database or its settings" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE t (n INTEGER)");
    var app = App.init(allocator);
    defer app.deinit();
    var prof = Profiler.init(allocator);
    defer prof.deinit();
    var stu = Studio.init(allocator, &app, &prof);
    defer stu.deinit();
    stu.db = &conn;

    const Case = struct { []const u8, u16 };
    for ([_]Case{
        .{ "SELECT COUNT(*) AS n FROM t; DROP TABLE t", 200 }, // only the first statement runs
        .{ "EXPLAIN QUERY PLAN SELECT * FROM t", 200 },
        .{ "EXPLAIN DELETE FROM t", 200 }, // shown, not run
        .{ "pragma table_info(t);", 200 },
        .{ "PRAGMA user_version", 200 },
        .{ "PRAGMA user_version = 7", 403 },
        .{ "PRAGMA user_version(7)", 403 },
        .{ "PRAGMA main.user_version = 7", 403 },
        .{ "PRAGMA/**/foreign_keys=OFF", 403 },
        .{ "PRAGMA foreign_keys -- \n = OFF", 403 },
        .{ "EXPLAIN PRAGMA foreign_keys = OFF", 403 },
        .{ "EXPLAIN /* */ pragma foreign_keys = OFF", 403 },
        .{ "PRAGMA writable_schema = 1", 403 },
        .{ "PRAGMA wal_checkpoint", 403 },
        .{ "WITH x AS (SELECT 1) DELETE FROM t", 403 },
        .{ "/* SELECT */ DROP TABLE t", 403 },
        .{ "ATTACH 'x.db' AS x", 403 },
    }) |case| {
        var req = try Request.init(allocator, "POST", "/_lyn/studio/api/db/query");
        defer req.deinit();
        req.remote_ip = "127.0.0.1";
        try req.addHeader("Host", "localhost:8080");
        try req.addHeader("X-Lyn-Studio", "1");
        const body = try std.json.Stringify.valueAlloc(allocator, .{ .sql = case[0] }, .{});
        defer allocator.free(body);
        req.body = body;
        var res = try Studio.handleHttp(&stu, &req);
        defer res.deinit();
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], res.status);
    }
    var left = try conn.query(allocator, "SELECT (SELECT foreign_keys FROM pragma_foreign_keys) AS fk, (SELECT user_version FROM pragma_user_version) AS v, COUNT(*) AS n FROM t", &.{});
    defer left.deinit();
    try std.testing.expectEqual(@as(?i64, 1), left.rows.items[0].getInt("fk"));
    try std.testing.expectEqual(@as(?i64, 0), left.rows.items[0].getInt("v"));
}

test "Studio shows and changes the app's own jobs and migrations" {
    if (comptime !db_mod.sqlite_enabled) return;
    const a = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(a, ":memory:", false);
    defer conn.deinit();
    var app = @import("../http/app.zig").App.init(a);
    defer app.deinit();
    var prof = Profiler.init(a);
    defer prof.deinit();
    var q = queue_mod.Queue.init(a);
    defer q.deinit();
    try q.attachDb(&conn);
    const T = struct {
        fn job(_: *queue_mod.JobContext) !void {
            return error.Broken;
        }
        fn ask(s: *Studio, method: []const u8, path: []const u8, body: []const u8, want: []const u8) !void {
            var req = try Request.init(std.testing.allocator, method, path);
            defer req.deinit();
            req.remote_ip = "127.0.0.1";
            try req.addHeader("Host", "localhost");
            try req.addHeader("X-Lyn-Studio", "1");
            try req.addHeader("Content-Type", "application/json");
            req.body = body;
            var res = try Studio.handleHttp(s, &req);
            defer res.deinit();
            if (std.mem.indexOf(u8, res.body, want) == null) {
                std.debug.print("{s}: no {s} in {s}\n", .{ path, want, res.body });
                return error.TestUnexpectedResult;
            }
        }
    };
    try q.on("report", T.job);
    _ = try q.dispatch("report", "{\"week\":51}", .{ .max_attempts = 1 }, 0);
    var s = Studio.init(a, &app, &prof);
    defer s.deinit();
    s.db = &conn;
    s.queue = &q;
    s.io = std.testing.io;
    s.project_dir = "tests/nowhere";
    try T.ask(&s, "GET", "/_lyn/studio/api/queue", "", "\"payload\":{\"week\":51}");
    try T.ask(&s, "POST", "/_lyn/studio/api/queue/work", "{}", "\"processed\":1");
    try T.ask(&s, "GET", "/_lyn/studio/api/queue", "", "\"error_message\":\"Broken\"");
    try T.ask(&s, "POST", "/_lyn/studio/api/queue/retry", "{}", "Which job?");
    try T.ask(&s, "POST", "/_lyn/studio/api/queue/retry", "{\"all\":true}", "\"retried\":1");
    try T.ask(&s, "POST", "/_lyn/studio/api/queue/work", "{}", "\"processed\":1");
    try T.ask(&s, "POST", "/_lyn/studio/api/queue/forget", "{\"id\":1}", "\"removed\":1");
    try T.ask(&s, "GET", "/_lyn/studio/api/migrations", "", "\"migrations\":[]");
}

test "Studio's Components tab: the page carries the graph view, and api/graph draws the project" {
    const a = std.testing.allocator;
    var app = App.init(a);
    defer app.deinit();
    var prof = Profiler.init(a);
    defer prof.deinit();
    var s = Studio.init(a, &app, &prof);
    defer s.deinit();
    s.io = std.testing.io;
    s.project_dir = "examples/site";

    const get = struct {
        fn run(st: *Studio, path: []const u8) !Response {
            var req = try Request.init(std.testing.allocator, "GET", path);
            defer req.deinit();
            req.remote_ip = "127.0.0.1";
            try req.addHeader("Host", "localhost");
            return Studio.handleHttp(st, &req);
        }
    }.run;

    var ui = try get(&s, "/_lyn/studio");
    defer ui.deinit();
    try std.testing.expectEqual(@as(u16, 200), ui.status);
    try std.testing.expect(std.mem.indexOf(u8, ui.body, "data-tab=\"graph\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ui.body, "window.LynGraph = { mount, layout };") != null);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, ui.body, "\n"), "</html>"));

    var res = try get(&s, "/_lyn/studio/api/graph");
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 200), res.status);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, res.body, .{});
    defer parsed.deinit();
    const comps = parsed.value.object.get("components").?.array.items;
    var pages: usize = 0;
    for (comps) |c| {
        if (std.mem.eql(u8, c.object.get("kind").?.string, "page")) pages += 1;
    }
    try std.testing.expect(pages >= 3);
    try std.testing.expect(parsed.value.object.get("contexts").? == .array);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("problems").?.array.items.len);
}
