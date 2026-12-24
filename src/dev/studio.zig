//! Lyn Studio (`/_lyn/studio`): the page that every port of Lyn shares, and the API it asks. lyn-php's
//! `docs/studio-api.md` says what each action gets and gives.
//!
//! It is only there in development, for requests of this computer (`security.devRequestRefusal`). What changes something
//! needs a POST with `X-Lyn-Studio: 1` from Studio's own page. What fetches code from elsewhere needs the header too: an
//! `<img>` of any page can send a GET. So does what the app sent to people: events and mails. A demo runs that code, in a
//! frame of Studio alone (`demo.zig`).
//!
//! What it only shows it leaves as it is: no table is made for it. Every message goes through `core/mask.zig`.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const App = @import("../http/app.zig").App;
const RouteEntry = @import("../http/router.zig").RouteEntry;
const fields_mod = @import("../http/fields.zig");
const security = @import("../http/security.zig");
const env_mod = @import("../config/env.zig");
const db_mod = @import("../db/db.zig");
const inspect = @import("../db/inspect.zig");
const queue_mod = @import("../queue/queue.zig");
const cache_mod = @import("../cache/cache.zig");
const live_mod = @import("../live/live.zig");
const schedule_mod = @import("../schedule/schedule.zig");
const auth_mod = @import("../auth/auth.zig");
const sync = @import("../core/sync.zig");
const trace = @import("../core/trace.zig");
const files = @import("../core/files.zig");
const mask = @import("../core/mask.zig");
const texts = @import("../core/texts.zig");
const rpc = @import("../http/rpc.zig");
const project = @import("../compiler/project.zig");
const codegen = @import("../compiler/codegen.zig");
const directives = @import("../compiler/directives.zig");
const graph_mod = @import("../compiler/graph.zig");
const split_mod = @import("../service/split.zig");
const uikit = @import("../ui/uikit.zig");
const crud = @import("../ui/crud.zig");
const remote_mod = @import("../ui/remote.zig");
const pages = @import("pages.zig");
const people_mod = @import("people.zig");
const demo = @import("demo.zig");
const activity_mod = @import("activity.zig");
const tasks_mod = @import("tasks.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Fields = fields_mod.Fields;
const Refusal = fields_mod.Refusal;

pub const HmrHub = @import("hmr.zig").HmrHub;
pub const Profiler = @import("profiler.zig").Profiler;

const prefix = "/_lyn/studio";
const no_db = "Database is not connected";

/// Of the Live Hub page: events, and how much of a payload; channels, and among how many events those are looked for; how
/// much can be sent.
const most_events = 50;
const most_shown = 8 * 1024;
const most_channels = 200;
const most_looked_at = 1000;
const most_sent = 64 * 1024;

/// What changes something: a POST of Studio's page
const changes = [_][]const u8{
    "impersonation/start", "impersonation/stop", "env/reveal",   "db/query",    "migrations/run", "migrations/rollback", "queue/work",
    "queue/retry",         "queue/forget",       "cache/forget", "cache/flush", "profiler/clear", "ui/remote/install",   "ui/add",
    "ui/crud",             "ui/export",          "ui/install",   "live/send",   "schedules/run",  "mail/clear",
};

pub const Studio = struct {
    allocator: Allocator,
    app: *App,
    profiler: *Profiler,
    env: ?*const env_mod.Env = null,
    db: ?*db_mod.Connection = null,
    queue: ?*queue_mod.Queue = null,
    cache: ?*cache_mod.Cache = null,
    live: ?*live_mod.LiveHub = null,
    scheduler: ?*schedule_mod.Scheduler = null,
    /// Run now of the scheduled tasks
    tasks: tasks_mod.Runs,
    /// Where the last mails and runs are kept (`lynz serve` sets it)
    activity: ?*const activity_mod.Store = null,
    split: ?*const split_mod.Split = null,
    people: people_mod.People = .{},
    /// Signs the cookie of who acts as an account
    secret: []const u8 = "",
    /// Under which names it may be opened (`LYN_STUDIO_HOSTS`)
    names: security.Names = .{ .any_address = true },
    /// The project as the app was built from it
    scan: ?*const project.ProjectScan = null,
    project_dir: []const u8 = ".",
    io: ?std.Io = null,
    remote: remote_mod.Remote,
    /// The `lynz` that serves the app, which makes the demos
    lynz: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    /// One change of the project's files or tables at a time, so that a second click finds what the first one did
    changing: sync.Mutex = .{},

    pub fn init(allocator: Allocator, app: *App, profiler: *Profiler) Studio {
        return .{ .allocator = allocator, .app = app, .profiler = profiler, .remote = .init(allocator), .tasks = .{ .allocator = allocator } };
    }

    /// Before the scheduler's: a task that somebody started here may still run.
    pub fn deinit(self: *Studio) void {
        self.tasks.deinit();
        self.remote.deinit();
    }

    fn settings(self: *const Studio) mask.Settings {
        return .{ .env = self.env, .environ = self.environ };
    }

    pub fn handleHttp(raw: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *Studio = @ptrCast(@alignCast(raw.?));
        var arena = std.heap.ArenaAllocator.init(req.allocator);
        defer arena.deinit();
        var res = try self.respond(req, arena.allocator());
        errdefer res.deinit();
        if (res.getHeader("Cache-Control") == null) try res.setHeader("Cache-Control", "no-store");
        return res;
    }

    fn respond(self: *Studio, req: *Request, a: Allocator) anyerror!Response {
        // Development only, and only for local requests (H-01, H-02). `App` never comes here in production.
        if (self.app.production or security.devRequestRefusalAs(req, self.names) != null) {
            return security.devRefusalResponseAs(req, self.names, "Lyn Studio is restricted to localhost in development mode");
        }
        if (!security.isOwnOrigin(req)) return problem(req, 403, "Cross-origin requests to Lyn Studio are not allowed");
        // Somebody looks at Studio: mails and runs are kept for the next 24 hours
        if (self.activity) |store| store.renew();

        const sub = if (std.mem.startsWith(u8, req.path, prefix)) req.path[prefix.len..] else "";
        if (sub.len == 0 or std.mem.eql(u8, sub, "/")) {
            var res = try Response.html(req.allocator, 200, try pages.studioPage(a));
            errdefer res.deinit();
            for ([_][2][]const u8{ .{ "X-Content-Type-Options", "nosniff" }, .{ "X-Frame-Options", "DENY" }, .{ "Referrer-Policy", "no-referrer" } }) |h| try res.setHeader(h[0], h[1]);
            return res;
        }
        if (!std.mem.startsWith(u8, sub, "/api/")) return problem(req, 404, "Not Found");
        const action = sub["/api/".len..];
        const is_demo = std.mem.eql(u8, action, "ui/remote/demo");

        var refusal: Refusal = .{ .a = a };
        const kit: uikit.Kit = .{ .a = a, .io = self.io orelse std.Io.Threaded.global_single_threaded.io(), .dir = self.project_dir, .refusal = &refusal };
        const call: Call = .{ .s = self, .a = a, .req = req, .refusal = &refusal, .kit = kit };
        var res = call.answer(action) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            const status, const said = if (err == error.Refused) .{ refusal.status, refusal.message } else .{ 500, db_mod.explain(err) };
            const message = try call.shown(said);
            break :blk if (is_demo) try Response.text(req.allocator, status, message) else try problem(req, status, message);
        };
        errdefer res.deinit();
        if (is_demo) for (demo.headers) |h| try res.setHeader(h[0], h[1]);
        return res;
    }
};

/// `App.act_as`: the request is from the account that the developer acts as, if there still is one.
pub fn actAs(raw: ?*anyopaque, req: *Request) void {
    const self: *const Studio = @ptrCast(@alignCast(raw.?));
    if (req.cookie(people_mod.cookie_name) == null) return;
    var arena = std.heap.ArenaAllocator.init(req.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = people_mod.actingAs(a, self.secret, req, self.app.currentEpochSec()) orelse return;
    // (nor when it can't be looked up)
    if ((self.people.known(a) catch return) and (self.people.find(a, id) catch return) == null) return;
    const kept = req.allocator.dupe(u8, id) catch return;
    if (req.acting_id) |old| req.allocator.free(old);
    req.acting_id = kept;
    req.impersonated_by = req.user_id;
    req.user_id = kept;
    req.acting_as = true;
}

/// `Profiler.who`
pub fn whoIs(raw: ?*anyopaque, a: Allocator, id: []const u8) ?Value {
    const people: *const people_mod.People = @ptrCast(@alignCast(raw.?));
    return people_mod.toJson(a, (people.find(a, id) catch return null) orelse return null) catch null;
}

fn problem(req: *const Request, status: u16, message: []const u8) !Response {
    return Response.jsonValue(req.allocator, status, .{ .@"error" = message });
}

/// One request of the API. What it takes from `a` is gone afterwards.
const Call = struct {
    s: *Studio,
    a: Allocator,
    req: *Request,
    refusal: *Refusal,
    kit: uikit.Kit,

    fn no(self: Call, status: u16, comptime fmt: []const u8, args: anytype) Refusal.Error {
        return self.refusal.no(status, fmt, args);
    }

    fn ok(self: Call, value: anytype) !Response {
        return Response.jsonValue(self.req.allocator, 200, value);
    }

    /// A message as Studio shows it: without secrets, and not longer than somebody reads.
    fn shown(self: Call, said: []const u8) ![]const u8 {
        return mask.message(self.a, self.s.settings(), said);
    }

    fn shownIf(self: Call, said: ?[]const u8) !?[]const u8 {
        return try self.shown(said orelse return null);
    }

    /// The same of a job, whole: what it says may be long, and is looked at for its end.
    fn ofJob(self: Call, said: []const u8) !?[]const u8 {
        return if (said.len > 0) try mask.secrets(self.a, self.s.settings(), said) else null;
    }

    fn answer(self: Call, action: []const u8) anyerror!Response {
        for (changes) |c| if (std.mem.eql(u8, action, c)) {
            if (!std.mem.eql(u8, self.req.method, "POST")) {
                var res = try problem(self.req, 405, "Method Not Allowed");
                errdefer res.deinit();
                try res.setHeader("Allow", "POST");
                return res;
            }
            try self.isStudios();
            return self.change(action, try Fields.of(self.req, self.refusal));
        };
        const reads = .{
            .{ "overview", overview },           .{ "routes", routes },           .{ "graph", graph },
            .{ "services", services },           .{ "middlewares", middlewares }, .{ "impersonation", impersonation },
            .{ "db/tables", dbTables },          .{ "db/rows", dbRows },          .{ "migrations", migrations },
            .{ "queue", jobs },                  .{ "cache", cached },            .{ "profiler", profiled },
            .{ "ui/catalog", uiCatalog },        .{ "ui/remote", uiRemote },      .{ "ui/remote/preview", uiRemotePreview },
            .{ "ui/remote/demo", uiRemoteDemo }, .{ "diagnostics", diagnostics }, .{ "live", live },
            .{ "schedules", schedules },         .{ "mail", mails },              .{ "mail/message", mail },
        };
        inline for (reads) |r| if (std.mem.eql(u8, action, r[0])) return r[1](self);
        return self.no(404, "Unknown studio endpoint", .{});
    }

    /// A call of Studio's own page: another site can't send the header without asking first, which Studio never allows.
    fn isStudios(self: Call) !void {
        if (!std.mem.eql(u8, self.req.header("x-lyn-studio") orelse "", "1")) return self.no(403, "Missing X-Lyn-Studio header", .{});
        if (!security.isOwnPage(self.req)) return self.no(403, "Cross-site requests to Lyn Studio are not allowed", .{});
    }

    fn change(self: Call, action: []const u8, body: Fields) anyerror!Response {
        const is = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        const one = std.mem.startsWith(u8, action, "ui/") or std.mem.startsWith(u8, action, "migrations/");
        if (one) self.s.changing.lock();
        defer if (one) self.s.changing.unlock();

        if (is(action, "impersonation/start")) return self.impersonate(body);
        if (is(action, "impersonation/stop")) return self.stopImpersonating();
        // A secret's full value: a POST from Studio's own page only, so no other site can read it
        if (is(action, "env/reveal")) {
            const key = try body.raw("key");
            const value = (if (self.s.env) |e| e.get(key) else null) orelse return self.no(404, "Unknown .env variable", .{});
            return self.ok(.{ .key = key, .value = value });
        }
        if (is(action, "db/query")) return self.dbQuery(body);
        if (is(action, "migrations/run")) return self.migrate(true, body);
        if (is(action, "migrations/rollback")) return self.migrate(false, body);
        if (std.mem.startsWith(u8, action, "queue/")) return self.queueDo(action["queue/".len..], body);
        if (is(action, "cache/forget")) {
            const key = try body.raw("key");
            if (key.len == 0) return self.no(422, "Missing key", .{});
            try (self.s.cache orelse return self.no(404, "The app has no cache", .{})).forget(key);
            return self.ok(.{ .ok = true });
        }
        if (is(action, "cache/flush")) {
            (self.s.cache orelse return self.no(404, "The app has no cache", .{})).flush() catch |err| {
                if (err == error.SharedCache) return self.no(409, "Redis may hold keys of other apps too: set CACHE_PREFIX in .env, and only this app's are cleared", .{});
                return err;
            };
            return self.ok(.{ .ok = true });
        }
        if (is(action, "profiler/clear")) {
            self.s.profiler.clear();
            return self.ok(.{ .ok = true });
        }
        if (is(action, "live/send")) return self.sendEvent(body);
        if (is(action, "schedules/run")) return self.runTask(body);
        if (is(action, "mail/clear")) {
            if (self.s.activity) |store| store.clearMails();
            return self.ok(.{ .ok = true });
        }
        if (is(action, "ui/remote/install")) return self.uiRemoteInstall(body);
        if (is(action, "ui/add")) {
            const name = try body.text("name");
            const force = try body.flag("force");
            if (name.len == 0) return self.no(400, "Component name is required", .{});
            return self.installed(try self.kit.add(name, force));
        }
        if (is(action, "ui/crud")) return self.uiCrud(body);
        if (is(action, "ui/export")) return self.uiExport(body);
        const bundle = try body.text("bundle");
        const force = try body.flag("force");
        if (bundle.len == 0) return self.no(400, "Paste a .lyn-ui.json bundle to install", .{});
        return self.installed(try self.kit.installText(bundle, force));
    }

    // --- Overview, routes, middlewares ----------------------------------------------------------------------------------

    fn overview(self: Call) anyerror!Response {
        const s = self.s;
        const start = trace.microseconds();
        const scan = try project.ProjectScan.scan(self.a, self.kit.io, s.project_dir);
        const refresh = msSince(start);
        var components: usize = 0;
        var interactive: usize = 0;
        for (scan.files.items) |f| for (f.functions.items) |x| if (x.is_component) {
            components += 1;
            interactive += @intFromBool(x.is_interactive);
        };
        var page_count: usize = 0;
        for (s.app.routes.routes.items) |r| page_count += @intFromBool(r.kind == .page);
        const EnvRow = struct { key: []const u8, value: []const u8, masked: bool };
        var env: std.ArrayList(EnvRow) = .empty;
        if (s.env) |e| for (e.vars.keys(), e.vars.values()) |key, value| {
            const masked = try env_mod.Env.partlyMaskedValue(self.a, key, value);
            try env.append(self.a, .{ .key = key, .value = masked.value, .masked = masked.masked });
        };
        const seen = s.profiler.counts();
        const root = std.Io.Dir.cwd().realPathFileAlloc(self.kit.io, s.project_dir, self.a) catch s.project_dir;
        const last = files.read(self.a, self.kit.io, try self.kit.path(try std.fmt.allocPrint(self.a, "{s}/{s}", .{ scan.config.cache_dir, compile_file })), 4096) catch "";
        const compiled: Value = if (std.json.parseFromSliceLeaky(LastCompile, self.a, last, .{})) |_| try std.json.parseFromSliceLeaky(Value, self.a, last, .{}) else |_| .null;
        // Studio asks for this first, and shows nothing without it: also when the database is away
        const tables: ?usize = if (s.db) |c| (if (inspect.names(self.a, c)) |all| all.len else |err| if (err == error.OutOfMemory) return err else null) else null;
        return self.ok(.{
            .root = root,
            .navigation = scan.config.navigation,
            .filesCount = scan.files.items.len,
            .componentsCount = components,
            .interactiveComponentsCount = interactive,
            .staticComponentsCount = components - interactive,
            .pagesCount = page_count,
            .endpointsCount = s.app.routes.routes.items.len - page_count,
            .serverFunctionsCount = s.app.rpc.entries.count(),
            .dbConnected = tables != null,
            .dbDriver = @as(?[]const u8, if (s.db != null) "sqlite" else null),
            .tablesCount = tables orelse 0,
            .recentRequests = seen.requests,
            .recentErrors = seen.errors,
            .lastCompile = compiled,
            .refreshMs = refresh,
            .env = env.items,
            .framework = pages.Framework{ .fileExt = try std.fmt.allocPrint(self.a, ".{s}", .{scan.config.extension}) },
            .features = pages.studio_features,
            .text = pages.StudioText{},
        });
    }

    /// What the sources say of a function, by its name (and file, when that is known). Null for one that code registered.
    fn sourceOf(self: Call, name: []const u8, file: ?[]const u8) ?struct { file: usize, index: usize } {
        const scan = self.s.scan orelse return null;
        for (scan.files.items, 0..) |f, i| {
            if (file) |want| if (!std.mem.eql(u8, want, f.source_path)) continue;
            for (f.functions.items, 0..) |x, j| if (std.mem.eql(u8, x.name, name) and (file != null or (!x.is_component and x.is_pub))) return .{ .file = i, .index = j };
        }
        return null;
    }

    const Param = struct { name: []const u8, type: []const u8, optional: bool };

    /// Those that a caller gives: the framework has the allocator and the request.
    fn paramsOf(self: Call, raw: []const u8) ![]const Param {
        var out: std.ArrayList(Param) = .empty;
        for (try codegen.parseParams(self.a, raw)) |p| {
            const t = std.mem.trim(u8, p.type_src, " \t\r\n");
            if (std.mem.endsWith(u8, t, "Allocator") or std.mem.endsWith(u8, t, "Request")) continue;
            try out.append(self.a, .{ .name = p.name, .type = t, .optional = std.mem.startsWith(u8, t, "?") });
        }
        return out.items;
    }

    /// The components whose code has this word in it.
    fn callersOf(self: Call, name: []const u8) ![]const []const u8 {
        const scan = self.s.scan.?;
        var out: std.ArrayList([]const u8) = .empty;
        for (scan.files.items, 0..) |f, i| for (f.functions.items, 0..) |x, j| {
            if (!x.is_component) continue;
            const until = if (j + 1 < f.functions.items.len) f.functions.items[j + 1].line else std.math.maxInt(usize);
            if (hasWord(linesOf(scan.sources_owned.items[i], x.line, until), name)) try out.append(self.a, x.name);
        };
        return out.items;
    }

    fn routes(self: Call) anyerror!Response {
        const PageRow = struct { method: []const u8, path: []const u8, component: []const u8, layouts: []const []const u8, attributes: []const []const u8 };
        const EndpointRow = struct { method: []const u8, path: []const u8, function: []const u8, params: []const Param, attributes: []const []const u8 };
        const FnRow = struct { function: []const u8, path: []const u8, line: usize, callers: []const []const u8, params: []const Param, signature: []const u8, attributes: []const []const u8 };
        var page_rows: std.ArrayList(PageRow) = .empty;
        var endpoints: std.ArrayList(EndpointRow) = .empty;
        var functions: std.ArrayList(FnRow) = .empty;
        for (self.s.app.routes.routes.items) |*r| {
            const attributes = try self.attributesOf(r);
            if (r.kind == .page) {
                try page_rows.append(self.a, .{ .method = "GET", .path = r.pattern, .component = r.name, .layouts = r.layouts, .attributes = attributes });
                continue;
            }
            const at = self.sourceOf(r.name, r.source_file);
            const raw = if (at) |x| self.s.scan.?.files.items[x.file].functions.items[x.index].params_raw else "";
            try endpoints.append(self.a, .{ .method = r.method, .path = r.pattern, .function = r.name, .params = try self.paramsOf(raw), .attributes = attributes });
        }
        for (self.s.app.rpc.entries.values()) |*e| {
            const attributes = try self.attributesOf(e);
            const at = self.sourceOf(e.name, null) orelse {
                // One of the app's code: only its name is known
                try functions.append(self.a, .{ .function = e.name, .path = "", .line = 0, .callers = &.{}, .params = &.{}, .signature = try std.fmt.allocPrint(self.a, "{s}({s})", .{ e.name, e.params_sig }), .attributes = attributes });
                continue;
            };
            const file = &self.s.scan.?.files.items[at.file];
            const x = &file.functions.items[at.index];
            const params = try self.paramsOf(x.params_raw);
            var signature: std.ArrayList(u8) = .empty;
            try signature.print(self.a, "{s}(", .{e.name});
            for (params, 0..) |p, i| try signature.print(self.a, "{s}{s}: {s}", .{ if (i > 0) ", " else "", p.name, p.type });
            try signature.print(self.a, ") {s}", .{std.mem.trim(u8, x.return_type, " ")});
            try functions.append(self.a, .{ .function = e.name, .path = file.source_path, .line = x.line, .callers = try self.callersOf(e.name), .params = params, .signature = signature.items, .attributes = attributes });
        }
        return self.ok(.{ .pages = page_rows.items, .endpoints = endpoints.items, .serverFunctions = functions.items });
    }

    fn attributesOf(self: Call, e: anytype) ![]const []const u8 {
        return directives.written(self.a, e);
    }

    fn graph(self: Call) anyerror!Response {
        const scan = try project.ProjectScan.scan(self.a, self.kit.io, self.s.project_dir);
        var boot: ?graph_mod.Bootstrap = null;
        if (scan.config.bootstrap) |b| {
            if (files.read(self.a, self.kit.io, try self.kit.path(b), 4 * 1024 * 1024)) |source| boot = .{ .file = b, .source = source } else |_| {}
        }
        return self.ok(try graph_mod.build(self.a, &scan, boot));
    }

    /// The functions with `//lyn:service` that run in processes of their own.
    fn services(self: Call) anyerror!Response {
        const Row = struct { name: []const u8, url: []const u8, urls: []const []const u8, replicas: usize, prefixes: []const []const u8, timeoutSeconds: u32, retries: usize, signed: bool };
        var rows: std.ArrayList(Row) = .empty;
        var me: []const u8 = "app";
        if (self.s.split) |sp| {
            me = sp.mesh.self_service orelse "app";
            for (sp.mesh.services.keys(), sp.mesh.services.values()) |name, *ep| {
                var urls: std.ArrayList([]const u8) = .empty;
                for (ep.urls.items) |u| try urls.append(self.a, try std.fmt.allocPrint(self.a, "{s}/_lyn/rpc", .{std.mem.trimEnd(u8, u, "/")}));
                if (urls.items.len == 0) continue;
                var own: std.ArrayList([]const u8) = .empty;
                for (self.s.app.rpc.entries.values()) |*e| if (std.mem.eql(u8, e.service_name orelse "", name)) try own.append(self.a, e.name);
                // (another copy gets the call when one doesn't answer)
                try rows.append(self.a, .{ .name = name, .url = urls.items[0], .urls = urls.items, .replicas = urls.items.len, .prefixes = own.items, .timeoutSeconds = sp.timeout_ms / 1000, .retries = urls.items.len - 1, .signed = true });
            }
        }
        return self.ok(.{ .self = me, .services = rows.items });
    }

    fn middlewares(self: Call) anyerror!Response {
        const app = self.s.app;
        const Row = struct { kind: []const u8, method: []const u8, target: []const u8, symbol: []const u8, middlewares: []const []const u8, protected: bool };
        var global: std.ArrayList([]const u8) = .empty;
        if (app.security_headers != null) try global.append(self.a, "SecurityHeaders");
        for (app.pipeline.entries.items) |m| try global.append(self.a, m.name);
        var rows: std.ArrayList(Row) = .empty;
        for (app.routes.routes.items) |*r| try rows.append(self.a, .{ .kind = @tagName(r.kind), .method = r.method, .target = r.pattern, .symbol = r.name, .middlewares = try self.attributesOf(r), .protected = r.auth_required or r.permission_key != null });
        for (app.rpc.entries.values()) |*e| try rows.append(self.a, .{ .kind = "rpc", .method = "RPC", .target = try std.fmt.allocPrint(self.a, "{s}()", .{e.name}), .symbol = e.name, .middlewares = try self.attributesOf(e), .protected = e.auth_required or e.permission_key != null });
        return self.ok(.{ .global = global.items, .builtin = pages.builtin_middlewares, .routes = rows.items });
    }

    // --- Acting as an account --------------------------------------------------------------------------------------------

    const Identity = struct { currentUser: Value, isImpersonating: bool, impersonatorId: ?[]const u8 };

    fn person(self: Call, id: ?[]const u8) !Value {
        const p = try self.s.people.find(self.a, id orelse return .null) orelse people_mod.Account{ .id = id.? };
        return people_mod.toJson(self.a, p);
    }

    /// Who the request would be from if the developer acted as nobody.
    fn ownId(self: Call) ?[]const u8 {
        return if (self.req.acting_as) self.req.impersonated_by else self.req.user_id;
    }

    fn identity(self: Call) !Identity {
        const acting = self.req.acting_as;
        return .{ .currentUser = try self.person(self.req.user_id), .isImpersonating = acting, .impersonatorId = if (acting) self.ownId() else null };
    }

    fn impersonation(self: Call) anyerror!Response {
        var accounts: std.ArrayList(Value) = .empty;
        for (try self.s.people.accounts(self.a, 50)) |p| try accounts.append(self.a, try people_mod.toJson(self.a, p));
        const now = try self.identity();
        return self.ok(.{ .currentUser = now.currentUser, .isImpersonating = now.isImpersonating, .impersonatorId = now.impersonatorId, .accounts = accounts.items });
    }

    fn impersonate(self: Call, body: Fields) anyerror!Response {
        const id = try body.id("id") orelse "";
        const email = try body.text("email");
        if (id.len == 0 and email.len == 0) return self.no(400, "Specify an account id or email to impersonate", .{});
        if (self.s.secret.len == 0) return self.no(409, "This app has no key to sign with, so Studio can't act as an account of it", .{});
        const found = try if (id.len > 0) self.s.people.find(self.a, id) else self.s.people.findByEmail(self.a, email);
        // (an app that doesn't list its accounts knows what the id is)
        const free = id.len > 0 and id.len <= 200 and !try self.s.people.known(self.a) and for (id) |c| {
            if (std.ascii.isControl(c)) break false;
        } else true;
        const target = if (found) |p| p.id else if (free) id else return self.no(404, "There is no account \"{s}\"", .{if (id.len > 0) id else email});
        const cookie = try people_mod.cookieFor(self.a, self.s.secret, target, self.s.app.currentEpochSec());
        try self.req.setCookie(people_mod.cookie_name, cookie, .{ .max_age = people_mod.cookie_max_age, .secure = self.req.is_https, .same_site = "Strict" });
        return self.ok(.{ .ok = true, .currentUser = try self.person(target), .isImpersonating = true, .impersonatorId = self.ownId() });
    }

    /// Ends acting as an account. Whoever does not act as one is signed out, as the button says.
    fn stopImpersonating(self: Call) anyerror!Response {
        const own = if (self.req.acting_as) self.ownId() else null;
        if (!self.req.acting_as and self.req.user_id != null) auth_mod.logout(self.req) catch |err| if (err != error.NoUsers) return err;
        if (self.req.cookie(people_mod.cookie_name) != null) try self.req.setCookie(people_mod.cookie_name, "", .{ .max_age = 0, .secure = self.req.is_https, .same_site = "Strict" });
        return self.ok(.{ .ok = true, .currentUser = try self.person(own), .isImpersonating = false, .impersonatorId = @as(?[]const u8, null) });
    }

    // --- Database ---------------------------------------------------------------------------------------------------------

    fn needDb(self: Call) !*db_mod.Connection {
        return self.s.db orelse self.no(400, no_db, .{});
    }

    /// The app has one database, which is called `default`.
    fn isDefault(self: Call, name: []const u8) !void {
        if (name.len == 0 or std.mem.eql(u8, name, "default")) return;
        return self.no(404, "No connection is called \"{s}\"", .{try texts.short(self.a, name, 100)});
    }

    /// A parameter of the address, exactly as it was sent. A list (`?id[]=...`) isn't "none".
    fn asked(self: Call, name: []const u8) ![]const u8 {
        for (self.req.query_pairs.items) |pair| {
            if (pair[0].len > name.len and pair[0][name.len] == '[' and std.mem.startsWith(u8, pair[0], name)) return self.no(422, "\"{s}\" must be text", .{name});
        }
        return self.req.query(name) orelse "";
    }

    fn dbTables(self: Call) anyerror!Response {
        try self.isDefault(try self.asked("connection"));
        const conn = self.s.db orelse return self.ok(.{ .connected = false, .tables = &[_]Value{} });
        var tables: std.ArrayList(Value) = .empty;
        for (try inspect.names(self.a, conn)) |name| {
            const t = try inspect.table(self.a, conn, name);
            var row: std.json.ObjectMap = .empty;
            try row.put(self.a, "name", .{ .string = t.name });
            try row.put(self.a, "rows", if (t.rows) |n| .{ .integer = n } else .null);
            if (t.@"error") |why| try row.put(self.a, "error", .{ .string = try self.shown(why) });
            try row.put(self.a, "columns", try self.valueOf(t.columns));
            try tables.append(self.a, .{ .object = row });
        }
        return self.ok(.{ .connected = true, .driver = "sqlite", .tables = tables.items });
    }

    fn valueOf(self: Call, v: anytype) !Value {
        return std.json.parseFromSliceLeaky(Value, self.a, try rpc.encodeValue(self.a, v), .{});
    }

    fn dbRows(self: Call) anyerror!Response {
        try self.isDefault(try self.asked("connection"));
        const conn = try self.needDb();
        const name = self.req.query("table") orelse "";
        for (try inspect.names(self.a, conn)) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else return self.no(404, "Unknown table", .{});
        const page = try self.numberParam("page", 1, 1_000_000_000);
        const per = try self.numberParam("perPage", 25, 100);
        const t = try inspect.table(self.a, conn, name);
        if (t.@"error") |why| return self.no(500, "{s}", .{why});
        const total: usize = @intCast(t.rows orelse 0);
        const rows = switch (try inspect.page(self.a, conn, &t, (page - 1) * per, per)) {
            .ok => |x| x.rows orelse &.{},
            .refused, .failed, .broken => |why| return self.no(500, "{s}", .{why}),
        };
        const last = @max(1, (total + per - 1) / per);
        return self.ok(.{ .items = rows, .total = total, .page = page, .perPage = per, .lastPage = last, .hasMore = page < last, .columns = t.columns });
    }

    /// (`0` and what isn't a number are the first page, as in lyn-php.)
    fn numberParam(self: Call, name: []const u8, default: usize, most: usize) !usize {
        const given = self.req.query(name) orelse return default;
        return std.math.clamp(std.fmt.parseInt(usize, given, 10) catch 1, 1, most);
    }

    fn dbQuery(self: Call, body: Fields) anyerror!Response {
        try self.isDefault(try body.raw("connection"));
        const conn = try self.needDb();
        const sql = try body.text("sql");
        const writes = try body.flag("allowWrite");
        if (sql.len == 0) return self.no(400, "SQL query is required", .{});
        const done = switch (try inspect.run(self.a, conn, sql, .{ .read_only = !writes })) {
            .ok => |x| x,
            .refused => |why| return self.no(403, "Not run, because {s}. To run it anyway, enable \"Allow write queries\"", .{why}),
            .failed => |why| return self.no(422, "{s}", .{why}),
            .broken => |why| return self.no(500, "{s}", .{why}),
        };
        const ms = hundredths(@as(f64, @floatFromInt(done.duration_us)) / 1000);
        if (done.rows) |rows| return self.ok(.{ .type = "select", .rows = rows, .count = rows.len, .durationMs = ms });
        return self.ok(.{ .type = "statement", .affected = done.affected, .durationMs = ms });
    }

    const MigrationRow = struct { migration: []const u8, status: []const u8, batch: ?i64, ran_at: ?[]const u8 };

    fn migrator(self: Call, conn: *db_mod.Connection) !struct { m: db_mod.Migrator, dir: []const u8 } {
        const cfg = try self.kit.config();
        const dir = try self.kit.path(cfg.migrations_dir);
        var m = db_mod.Migrator.init(self.a, conn);
        try m.addDir(self.kit.io, dir);
        return .{ .m = m, .dir = dir };
    }

    fn states(self: Call, m: *db_mod.Migrator) ![]const MigrationRow {
        var out: std.ArrayList(MigrationRow) = .empty;
        for (try m.status()) |st| try out.append(self.a, .{ .migration = st.name, .status = if (st.batch != null) "ran" else "pending", .batch = st.batch, .ran_at = st.applied_at });
        return out.items;
    }

    fn migrations(self: Call) anyerror!Response {
        try self.isDefault(try self.asked("connection"));
        const conn = self.s.db orelse return self.ok(.{ .connected = false, .migrations = &[_]Value{} });
        var it = try self.migrator(conn);
        return self.ok(.{ .connected = true, .directory = it.dir, .migrations = try self.states(&it.m) });
    }

    fn migrate(self: Call, up: bool, body: Fields) anyerror!Response {
        try self.isDefault(try body.raw("connection"));
        const conn = try self.needDb();
        var it = try self.migrator(conn);
        _ = (if (up) it.m.migrate() else it.m.rollback(1)) catch |err| {
            if (err == error.OutOfMemory) return err;
            const why = switch (err) {
                error.MigrationMissing => "its file isn't there any more",
                error.MigrationNotReversible => "it has no \"-- down\" part",
                else => try self.a.dupe(u8, db_mod.explain(err)),
            };
            const which = it.m.failed orelse return self.no(500, "The migrations could not be run: {s}", .{why});
            return self.no(500, "The migration {s} failed: {s}", .{ which, why });
        };
        const done = it.m.done.items;
        const now = try self.states(&it.m);
        if (up) return self.ok(.{ .ok = true, .applied = done, .migrations = now });
        return self.ok(.{ .ok = true, .rolledBack = done, .migrations = now });
    }

    // --- Queue and cache ----------------------------------------------------------------------------------------------------

    fn stats(self: Call) !Value {
        const q = self.s.queue.?;
        const n = try q.countsOf(null, self.s.app.currentEpochSec());
        var o: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "pending", "delayed", "reserved", "failed" }, [_]usize{ n.pending, n.delayed, n.running, n.failed }) |k, v| try o.put(self.a, k, .{ .integer = @intCast(v) });
        var by: std.json.ObjectMap = .empty;
        for (try q.queueCounts(self.a)) |c| try by.put(self.a, c.name, .{ .integer = @intCast(c.jobs) });
        try o.put(self.a, "queues", .{ .object = by });
        return .{ .object = o };
    }

    /// The JSON of a job, or its text when it is none that can be sent on. (100: it stands inside of the answer.)
    fn parsed(self: Call, text: ?[]const u8) !Value {
        const t = text orelse return .null;
        if (!try rpc.isSendable(self.a, t, 100)) return .{ .string = t };
        return inspect.exact(self.a, std.json.parseFromSliceLeaky(Value, self.a, t, .{}) catch return .{ .string = t });
    }

    fn jobs(self: Call) anyerror!Response {
        const none = &[_]Value{};
        const q = self.s.queue orelse return self.ok(.{ .connected = self.s.db != null, .initialized = false, .stats = @as(Value, .null), .jobs = none, .failed = none, .progress = none });
        const Job = struct { id: u64, queue: []const u8, name: []const u8, payload: Value, attempts: u32, maxAttempts: u32, priority: i32, availableAt: i64, reservedAt: ?i64, reservedBy: ?[]const u8, uniqueKey: ?[]const u8, lastError: ?[]const u8, createdAt: i64 };
        const Failed = struct { id: u64, queue: []const u8, name: []const u8, payload: []const u8, attempts: u32, exception_class: []const u8, error_message: []const u8, trace: ?[]const u8 = null, failed_at: i64 };
        const Progress = struct { jobId: u64, queue: []const u8, name: []const u8, status: []const u8, progress: u8, message: []const u8, result: Value, @"error": ?[]const u8, updatedAt: i64 };
        var waiting: std.ArrayList(Job) = .empty;
        var failed: std.ArrayList(Failed) = .empty;
        var progress: std.ArrayList(Progress) = .empty;
        for (try q.listJobs(self.a, .waiting, 50)) |j| try waiting.append(self.a, .{ .id = j.id, .queue = j.queue, .name = j.name, .payload = try self.parsed(j.payload_json), .attempts = j.attempts, .maxAttempts = j.max_attempts, .priority = j.priority, .availableAt = j.available_at, .reservedAt = j.reserved_at, .reservedBy = j.reserved_by, .uniqueKey = j.unique_key, .lastError = try self.ofJob(j.last_error), .createdAt = j.created_at });
        for (try q.listJobs(self.a, .failed, 50)) |j| try failed.append(self.a, .{ .id = j.id, .queue = j.queue, .name = j.name, .payload = j.payload_json, .attempts = j.attempts, .exception_class = "error", .error_message = try self.ofJob(j.last_error) orelse "", .failed_at = j.updated_at });
        for (try q.listJobs(self.a, .progress, 25)) |j| try progress.append(self.a, .{ .jobId = j.id, .queue = j.queue, .name = j.name, .status = @tagName(j.status), .progress = j.percent, .message = try self.ofJob(j.message) orelse "", .result = try self.parsed(j.result_json), .@"error" = try self.ofJob(j.last_error), .updatedAt = j.updated_at });
        return self.ok(.{ .connected = true, .initialized = true, .stats = try self.stats(), .jobs = waiting.items, .failed = failed.items, .progress = progress.items });
    }

    fn queueDo(self: Call, what: []const u8, body: Fields) anyerror!Response {
        const q = self.s.queue orelse return self.no(400, no_db, .{});
        const now = self.s.app.currentEpochSec();
        if (std.mem.eql(u8, what, "work")) {
            const most = try body.number("maxJobs", 25, 1, 100);
            const wanted = try body.text("queue");
            var names: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, wanted, ", ");
            while (it.next()) |n| try names.append(self.a, n);
            if (names.items.len == 0) for (try q.queueCounts(self.a)) |c| try names.append(self.a, c.name);
            var done: i64 = 0;
            for (names.items) |n| while (done < most and try q.workNext(n, now)) {
                done += 1;
            };
            return self.ok(.{ .ok = true, .processed = done, .stats = try self.stats() });
        }
        const id = try body.id("id");
        const all = try body.flag("all");
        if (!all and id == null) return self.no(400, "Specify a failed job id or all=true", .{});
        const row: ?u64 = if (all) null else if (fields_mod.rowId(id.?)) |n| @intCast(n) else return self.no(404, "There is no failed job {s}", .{id.?});
        const retry = std.mem.eql(u8, what, "retry");
        const n = if (retry) try q.runAgain(row, now) else try q.forgetFailed(row);
        if (row != null and n == 0) return self.no(404, "There is no failed job {s}", .{id.?});
        if (!retry) return self.ok(.{ .ok = true, .removed = n, .stats = try self.stats() });
        if (all) return self.ok(.{ .ok = true, .retried = n, .stats = try self.stats() });
        return self.ok(.{ .ok = true, .retried = n, .jobId = body.sent("id"), .stats = try self.stats() });
    }

    /// The keys of the cache, not the values: those may be what one visitor saw.
    fn cached(self: Call) anyerror!Response {
        const Row = struct { key: []const u8, bytes: usize, expiresAt: ?i64 };
        var rows: std.ArrayList(Row) = .empty;
        var why: ?[]const u8 = null;
        var listed = true;
        if (self.s.cache) |c| if (c.items(self.a, 200)) |items| {
            listed = items != null;
            if (items) |all| for (all) |i| try rows.append(self.a, .{ .key = i.key, .bytes = i.bytes, .expiresAt = i.expires_at });
        } else |err| {
            if (err == error.OutOfMemory) return err;
            why = if (err == error.NoDatabase) "CACHE_STORE is database, and the app has none" else try self.shown(db_mod.explain(err));
        };
        return self.ok(.{ .store = if (self.s.cache) |c| c.storeName() else "None", .listed = listed, .entries = rows.items, .now = self.s.app.currentEpochSec(), .@"error" = why });
    }

    fn profiled(self: Call) anyerror!Response {
        return Response.jsonRaw(self.req.allocator, 200, try self.s.profiler.toJson(self.a));
    }

    // --- Activity -----------------------------------------------------------------------------------------------------------

    /// The channels that pages can follow, and the last event of each. What the app sends is for people, so only Studio's
    /// page gets it.
    fn live(self: Call) anyerror!Response {
        try self.isStudios();
        const Channel = struct { name: []const u8, pattern: bool, subscribers: ?usize = null };
        const Event = struct { id: u64, channel: []const u8, event: ?[]const u8 = null, payload: []const u8, createdAt: ?i64 };
        var channels: std.ArrayList(Channel) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var events: std.ArrayList(Event) = .empty;
        var why: ?[]const u8 = null;
        const hub = self.s.live;
        const shared = if (hub) |h| h.shared != null else false;
        if (hub) |h| {
            for (h.rules.items) |rule| if (!(try seen.getOrPut(self.a, rule.pattern)).found_existing) {
                try channels.append(self.a, .{ .name = rule.pattern, .pattern = live_mod.isPattern(rule.pattern) });
            };
            if (self.recent(h)) |all| {
                for (all[0]) |e| try events.append(self.a, .{ .id = e.seq, .channel = e.channel, .payload = e.payload, .createdAt = e.at });
                for (all[1]) |e| if (!(try seen.getOrPut(self.a, e.channel)).found_existing) try channels.append(self.a, .{ .name = e.channel, .pattern = false });
            } else |err| {
                if (err == error.OutOfMemory) return err;
                why = try self.shown(db_mod.explain(err));
            }
        }
        return self.ok(.{
            .transport = @as([]const u8, if (shared) "database" else "memory"),
            .scope = @as([]const u8, if (shared) "shared" else "process"),
            .history = "latest",
            .payloads = true,
            .@"error" = why,
            .channels = channels.items[0..@min(channels.items.len, most_channels)],
            .events = @as(?[]const Event, if (why == null) events.items else null),
        });
    }

    /// The events to show, and those with the names of the channels.
    fn recent(self: Call, hub: *live_mod.LiveHub) ![2][]const live_mod.LiveHub.Kept {
        const first = try hub.newest(self.a, most_events, most_shown);
        return .{ first, if (first.len < most_events) first else try hub.newest(self.a, most_looked_at, 0) };
    }

    /// Sends an event as the app does: `hub.notify`.
    fn sendEvent(self: Call, body: Fields) anyerror!Response {
        const channel = try body.text("channel");
        const text = try body.raw("payload");
        if (channel.len == 0) return self.no(400, "A channel is required", .{});
        if (live_mod.isPattern(channel)) return self.no(422, "\"{s}\" stands for many channels: write the name of one", .{try texts.short(self.a, channel, 100)});
        if (std.mem.indexOfScalar(u8, channel, 0) != null) return self.no(422, "A channel's name has no NUL in it", .{});
        if (text.len > most_sent) return self.no(422, "\"payload\" is longer than 64 KiB", .{});
        const payload = if (std.mem.trim(u8, text, " \t\r\n").len == 0) "null" else text;
        if (!try live_mod.isPayload(self.a, payload)) return self.no(422, "\"payload\" isn't valid JSON", .{});
        const hub = self.s.live orelse return self.no(409, "This app has no live channels", .{});
        try hub.notify(channel, payload);
        return self.ok(.{ .ok = true, .registered = hub.isRegistered(channel) });
    }

    /// Where a task is among the app's, and its name: another task that takes its place isn't found by it.
    fn taskId(self: Call, i: usize, t: *const schedule_mod.ScheduledTask) ![]const u8 {
        return std.fmt.allocPrint(self.a, "{d}:{s}", .{ i, try texts.utf8(self.a, t.name) });
    }

    fn schedules(self: Call) anyerror!Response {
        const Row = struct { id: []const u8, name: []const u8, description: ?[]const u8, expression: []const u8, timezone: []const u8 = "UTC", problem: ?[]const u8, nextRun: ?i64, running: bool, lastRun: ?activity_mod.Last };
        var rows: std.ArrayList(Row) = .empty;
        const store = self.s.activity;
        if (self.s.scheduler) |s| {
            const known: std.StringArrayHashMapUnmanaged(activity_mod.Known) = if (store) |x| try x.runs(self.a) else .empty;
            const now = self.s.app.currentEpochSec();
            for (s.tasks.items, try s.keys(self.a), 0..) |t, *key, i| {
                const cron: schedule_mod.CronExpression = .{ .expr = t.cron };
                const of = known.get(key) orelse activity_mod.Known{};
                const here = try s.stateOf(self.a, t);
                var last = of.last orelse here.last;
                if (last) |*x| x.@"error" = try self.shownIf(x.@"error");
                try rows.append(self.a, .{
                    .id = try self.taskId(i, t),
                    .name = t.name,
                    .description = if (t.description.len > 0) t.description else null,
                    .expression = t.cron,
                    .problem = if (cron.valid()) null else try self.shown(try std.fmt.allocPrint(self.a, "\"{s}\" is no cron expression (minute hour day month weekday)", .{t.cron})),
                    .nextRun = cron.next(now),
                    .running = of.running or here.running or self.s.tasks.isGoing(t),
                    .lastRun = last,
                });
            }
        }
        return self.ok(.{ .scope = @as([]const u8, if (store != null) "shared" else "process"), .tasks = rows.items });
    }

    /// Runs one task now, as the scheduler's command would.
    fn runTask(self: Call, body: Fields) anyerror!Response {
        const id = try body.id("id") orelse return self.no(400, "An id is required", .{});
        const s = self.s.scheduler orelse return self.no(404, "No task has this id", .{});
        const t = for (s.tasks.items, 0..) |t, i| {
            if (std.mem.eql(u8, try self.taskId(i, t), id)) break t;
        } else return self.no(404, "No task has this id", .{});
        var answer_ = try self.s.tasks.now(self.a, self.kit.io, s, t);
        answer_.@"error" = try self.shownIf(answer_.@"error");
        return self.ok(answer_);
    }

    fn mails(self: Call) anyerror!Response {
        try self.isStudios();
        const store = self.s.activity orelse return self.ok(.{ .scope = "process", .messages = &[_]activity_mod.Summary{} });
        return self.ok(.{ .scope = "shared", .messages = try store.mails(self.a) });
    }

    fn mail(self: Call) anyerror!Response {
        try self.isStudios();
        const id = try self.asked("id");
        if (id.len == 0) return self.no(400, "An id is required", .{});
        const m = (if (self.s.activity) |store| try store.mail(self.a, id) else null) orelse return self.no(404, "This mail is no longer kept", .{});
        var out: std.json.ObjectMap = .empty;
        try out.put(self.a, "id", .{ .string = id });
        const all = try self.valueOf(m);
        for (all.object.keys(), all.object.values()) |k, v| try out.put(self.a, k, v);
        return self.ok(Value{ .object = out });
    }

    // --- UI kit -------------------------------------------------------------------------------------------------------------

    fn installed(self: Call, path: []const u8) !Response {
        return self.ok(.{ .ok = true, .path = path, .namespace = "" });
    }

    /// The project's source files, by their paths in the project.
    fn sources(self: Call, cfg: *const project.ProjectConfig) ![]const []const u8 {
        const scan = try project.ProjectScan.scan(self.a, self.kit.io, self.s.project_dir);
        var out: std.ArrayList([]const u8) = .empty;
        for (scan.rels.items) |rel| try out.append(self.a, if (std.mem.eql(u8, cfg.sources_dir, ".")) rel else try std.fmt.allocPrint(self.a, "{s}/{s}", .{ cfg.sources_dir, rel }));
        return out.items;
    }

    fn uiCatalog(self: Call) anyerror!Response {
        const cfg = try self.kit.config();
        const Row = struct { name: []const u8, version: []const u8, category: []const u8, description: []const u8, tags: []const []const u8, installed: bool };
        var rows: std.ArrayList(Row) = .empty;
        for (uikit.BUILTINS) |b| try rows.append(self.a, .{ .name = b.name, .version = b.version, .category = b.category, .description = b.summary, .tags = b.tags, .installed = try self.kit.isInstalled(&cfg, b.name) });
        var tables: std.ArrayList([]const u8) = .empty;
        // (only offered for a page of rows: components can be added while the database is away)
        const names: []const []const u8 = if (self.s.db) |c| inspect.names(self.a, c) catch |err| (if (err == error.OutOfMemory) return err else &.{}) else &.{};
        for (names) |n| if (!std.mem.startsWith(u8, n, "_lyn_")) try tables.append(self.a, n);
        // (a component is found by its name, wherever its file is: there is no namespace)
        return self.ok(.{ .catalog = rows.items, .componentsDir = cfg.components_dir, .componentsNamespace = "", .tables = tables.items, .files = try self.sources(&cfg) });
    }

    fn param(self: Call, name: []const u8, default: []const u8) []const u8 {
        const v = std.mem.trim(u8, self.req.query(name) orelse "", " \t\r\n");
        return if (v.len > 0) v else default;
    }

    fn uiRemote(self: Call) anyerror!Response {
        try self.isStudios();
        const list = try self.s.remote.list(self.kit, self.param("repo", pages.default_repo), self.param("branch", remote_mod.default_branch), std.mem.eql(u8, self.param("refresh", ""), "1"));
        const cfg = try self.kit.config();
        return self.ok(.{ .repo = list.repo, .branch = list.branch, .commit = list.commit, .source = list.source, .empty = list.empty, .cached = list.cached, .categories = list.categories, .tags = list.tags, .items = list.items, .componentsDir = cfg.components_dir, .componentsNamespace = "" });
    }

    fn uiRemotePreview(self: Call) anyerror!Response {
        try self.isStudios();
        const file = self.param("file", "");
        if (file.len == 0) return self.no(400, "File parameter is required", .{});
        return self.ok(try self.s.remote.preview(self.kit, file, self.param("repo", pages.default_repo), self.param("branch", remote_mod.default_branch)));
    }

    fn uiRemoteDemo(self: Call) anyerror!Response {
        var framed = false;
        for (self.req.headers.items) |h| if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-site")) {
            framed = std.ascii.eqlIgnoreCase(std.mem.trim(u8, h.value, " \t"), "same-origin");
            if (!framed) break;
        };
        if (!framed) return self.no(403, "Lyn Studio only shows this page inside Studio itself (it needs a browser that sends Sec-Fetch-Site: same-origin).", .{});
        const file, const example_file = .{ self.param("file", ""), self.param("demo", "") };
        if (file.len == 0 or example_file.len == 0) return self.no(400, "Both file and demo parameters are required", .{});
        const repo = self.param("repo", pages.default_repo);
        // (the branch may move between the two: both are of one commit)
        const component = try self.s.remote.preview(self.kit, file, repo, self.param("branch", remote_mod.default_branch));
        const example = try self.s.remote.preview(self.kit, example_file, repo, component.commit);
        const title = try std.fmt.allocPrint(self.a, "{s} Demo", .{std.fs.path.stem(component.file)});
        return Response.html(self.req.allocator, 200, try demo.page(self.kit, self.s.lynz, self.s.environ, component.source, example.source, title));
    }

    fn uiRemoteInstall(self: Call, body: Fields) anyerror!Response {
        const file = try body.text("file");
        const force = try body.flag("force");
        const commit = try body.text("commit");
        const repo = try body.textOr("repo", pages.default_repo);
        const branch = try body.textOr("branch", remote_mod.default_branch);
        if (file.len == 0) return self.no(400, "Component file is required", .{});
        // Install the commit that was looked at, not whatever the branch is at by now
        if (commit.len > 0 and !remote_mod.isCommit(commit)) return self.no(422, "\"commit\" must be the 40 or 64 hexadecimal digits of a commit", .{});
        const done = try self.s.remote.install(self.kit, .{ .file = file, .repo = repo, .branch = branch, .commit = if (commit.len > 0) commit else null, .force = force });
        return self.ok(.{ .ok = true, .path = done.path, .namespace = "", .commit = done.commit, .sha256 = done.sha256 });
    }

    fn uiCrud(self: Call, body: Fields) anyerror!Response {
        const model = try body.text("model");
        const given = try body.text("fields");
        const options: crud.Options = .{ .force = try body.flag("force"), .auth = try body.flag("auth"), .virtual_list = try body.flag("virtual"), .conn = self.s.db };
        if (model.len == 0) return self.no(400, "Model or table name is required", .{});
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, given, ", \t\r\n");
        while (it.next()) |w| try words.append(self.a, w);
        const made = try crud.generate(self.kit, model, words.items, options);
        return self.ok(.{ .ok = true, .path = made.page, .component = made.component, .table = made.table, .route = made.route, .mode = if (options.virtual_list) "VirtualList" else "Table" });
    }

    fn uiExport(self: Call, body: Fields) anyerror!Response {
        const file = std.mem.trimStart(u8, try body.text("file"), "/\\");
        const about: uikit.About = .{ .name = try body.text("name"), .version = try body.text("version"), .author = try body.text("author"), .description = try body.text("description") };
        if (file.len == 0 or std.mem.indexOf(u8, file, "..") != null) return self.no(400, "Valid project .lynz or .lzig file is required", .{});
        const cfg = try self.kit.config();
        const known = for (try self.sources(&cfg)) |f| {
            if (std.mem.eql(u8, f, file)) break true;
        } else false;
        if (!known or !security.pathWithinRoot(self.kit.io, self.a, self.s.project_dir, try self.kit.path(file))) return self.no(404, "Only .lynz and .lzig files inside the project's sources can be exported", .{});
        return self.ok(.{ .ok = true, .bundle = try self.kit.exportOf(file, about) });
    }

    /// What the compiler says of the project's files as they are now, and which files it looked at.
    /// A file as every list shows it: in the project's folder, however that one was given.
    fn inProject(self: Call, path: []const u8) []const u8 {
        const rest = if (std.mem.startsWith(u8, path, self.s.project_dir)) path[self.s.project_dir.len..] else path;
        return std.mem.trimStart(u8, rest, "/\\");
    }

    fn diagnostics(self: Call) anyerror!Response {
        const Row = struct { message: []const u8, file: []const u8, line: usize, column: usize, severity: []const u8 = "error" };
        const Checked = struct { file: []const u8, errors: usize = 0, warnings: usize = 0 };
        const scan = try project.ProjectScan.scan(self.a, self.kit.io, self.s.project_dir);
        var rows: std.ArrayList(Row) = .empty;
        for (scan.config.problems.items) |p| try rows.append(self.a, .{ .message = p.message, .file = "lyn.json", .line = 1, .column = 1 });
        for (scan.diagnostics.items) |d| try rows.append(self.a, .{ .message = d.message, .file = self.inProject(d.file), .line = d.line, .column = d.col, .severity = if (d.severity == .err) "error" else "warning" });
        var checked: std.StringArrayHashMapUnmanaged(Checked) = .empty;
        for (scan.files.items) |*f| try checked.put(self.a, self.inProject(f.source_path), .{ .file = self.inProject(f.source_path) });
        for (rows.items) |r| if (r.file.len > 0) {
            // (also one that is no component: lyn.json)
            const of = try checked.getOrPutValue(self.a, r.file, .{ .file = r.file });
            if (std.mem.eql(u8, r.severity, "error")) of.value_ptr.errors += 1 else of.value_ptr.warnings += 1;
        };
        std.mem.sort(Checked, checked.values(), {}, struct {
            fn before(_: void, x: Checked, y: Checked) bool {
                if (x.errors != y.errors) return x.errors > y.errors;
                if (x.warnings != y.warnings) return x.warnings > y.warnings;
                return std.mem.lessThan(u8, x.file, y.file);
            }
        }.before);
        return self.ok(.{ .files = scan.files.items.len, .checked = checked.values(), .problems = rows.items });
    }
};

/// Where `lynz serve` notes how long the last build took, in the cache folder.
pub const compile_file = "studio-compile.json";

pub const LastCompile = struct { durationMs: f64, compiledFiles: usize, totalFiles: usize, time: []const u8, timestamp: f64 };

fn hundredths(n: f64) f64 {
    return @round(n * 100) / 100;
}

fn msSince(start_us: u64) f64 {
    return hundredths(@as(f64, @floatFromInt(trace.microseconds() -| start_us)) / 1000);
}

/// Lines `from` (counted from 1) up to the one before `until`.
fn linesOf(source: []const u8, from: usize, until: usize) []const u8 {
    var line: usize = 1;
    var start: usize = source.len;
    for (source, 0..) |c, i| {
        if (line == from and start == source.len) start = i;
        if (line == until) return source[start..i];
        if (c == '\n') line += 1;
    }
    return source[start..];
}

fn hasWord(text: []const u8, word: []const u8) bool {
    const inWord = struct {
        fn f(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '_';
        }
    }.f;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| : (from = at + 1) {
        const end = at + word.len;
        if ((at == 0 or !inWord(text[at - 1])) and (end == text.len or !inWord(text[end]))) return true;
    }
    return false;
}

fn escapeAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try @import("../core/node.zig").escapeHtml(allocator, &out, raw);
    return out.toOwnedSlice(allocator);
}

/// Renders a developer-friendly `.lynz`-mapped HTML error page in debug/dev mode.
pub fn renderDevErrorPage(allocator: std.mem.Allocator, err_name_raw: []const u8, file_raw: []const u8, line: usize, message_raw: []const u8) ![]u8 {
    // Error text can contain source snippets, request data or a password: always escaped, and never with the password
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const err_name = try escapeAlloc(a, err_name_raw);
    const file = try escapeAlloc(a, file_raw);
    const message = try escapeAlloc(a, try mask.secrets(a, .ofApp(), message_raw));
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

test {
    _ = @import("studio_tests.zig");
    _ = @import("studio_activity_tests.zig");
}
