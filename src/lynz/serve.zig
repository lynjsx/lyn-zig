//! The server of an app made from `.lynz` files. `lynz serve` and `lynz build` generate a `main.zig` that calls `main`
//! with the project's functions (its pages, endpoints, server functions and Admin Console panels); this puts them on
//! an `App` with Studio, the Admin Console, live channels and HMR, the project's `//lyn:` directives, and the
//! project's own setup (`"bootstrap"` in lyn.json, see docs/projects.md).
const std = @import("std");
const files_mod = @import("../core/files.zig");
const settings_mod = @import("../compiler/settings.zig");
const lynz = @import("lynz.zig");
const app_mod = @import("../http/app.zig");
const server_mod = @import("../http/server.zig");
const req_mod = @import("../http/request.zig");
const res_mod = @import("../http/response.zig");
const rpc_mod = @import("../http/rpc.zig");
const admin_mod = @import("../admin/admin.zig");
const admin_schema = @import("../admin/schema.zig");
const directives_mod = @import("../compiler/directives.zig");
const project = @import("../compiler/project.zig");
const hmr_mod = @import("../dev/hmr.zig");
const studio_mod = @import("../dev/studio.zig");
const activity_mod = @import("../dev/activity.zig");
const tasks_mod = @import("../dev/tasks.zig");
const people_mod = @import("../dev/people.zig");
const codegen = @import("../compiler/codegen.zig");
const perms_mod = @import("../auth/permissions.zig");
const live_mod = @import("../live/live.zig");
const queue_mod = @import("../queue/queue.zig");
const env_mod = @import("../config/env.zig");
const security = @import("../http/security.zig");
const db_mod = @import("../db/db.zig");
const auth_mod = @import("../auth/auth.zig");
const users_mod = @import("../auth/users.zig");
const schedule_mod = @import("../schedule/schedule.zig");
const running = @import("../core/running.zig");
const whence = @import("../core/whence.zig");
const sync_mod = @import("../core/sync.zig");
const mail_mod = @import("../mail/mail.zig");
const cache_mod = @import("../cache/cache.zig");
const split_mod = @import("../service/split.zig");
const outbound = @import("../core/outbound.zig");

const Request = req_mod.Request;
const Response = res_mod.Response;

pub const Page = struct { symbol: []const u8, file: []const u8, render: lynz.PageFn, layouts: ?[]const lynz.Layout = null };
pub const EndpointFn = *const fn (req: *Request) anyerror!Response;
pub const Endpoint = struct { symbol: []const u8, file: []const u8, handler: EndpointFn };
pub const Rpc = struct { name: []const u8, handler: rpc_mod.RpcHandlerFn };
pub const AdminFn = @import("../admin/schema.zig").OwnFn;
/// A `.lynz` file of the project, relative to the project folder ("ui/pages/index.lynz")
pub const SourceFile = whence.Source;

/// What the project's setup function (`pub fn setup(s: *lyn.lynz.serve.Setup) !void` in the file named by
/// `"bootstrap"` in lyn.json) gets, before the server starts: middlewares, jobs, scheduled tasks, users, live channels...
/// It runs in every process of the app: the server, `queue:work`, `schedule:work`, a test.
pub const Setup = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *app_mod.App,
    env: *const env_mod.Env,
    /// The app's database: the file that `DB_PATH` (.env) names, or else lyn.json's `database`. Null without them. When the
    /// file can't be opened, each statement fails until it can (`db.isOpen()`).
    db: ?*db_mod.Connection,
    queue: *queue_mod.Queue,
    scheduler: *schedule_mod.Scheduler,
    live: *live_mod.LiveHub,
    permissions: *perms_mod.Permissions,
    auth: *auth_mod.AuthManager,
    admin: *admin_mod.AdminPanel,
    /// What `lyn.mail.send` uses, as `MAIL_DRIVER` and the others say; change it here if you need to
    mailer: *mail_mod.Mailer,
    cache: *cache_mod.Cache,
    production: bool,
    host: *Host,

    /// Makes `conn` the app's database instead of the one that is open already: jobs, sessions, schedules and live channels are
    /// kept there. It must live as long as the app (allocate it with `s.allocator`).
    pub fn useDb(self: *Setup, conn: *db_mod.Connection) !void {
        try self.host.attachDb(conn);
        self.db = conn;
    }

    /// The app has users of its own, in this table of its database. From then on `//lyn:auth`, `//lyn:permission`,
    /// `permission="..."` and `isAllowed(...)` are about the signed-in user and the roles in `permissions`, and no longer
    /// about who may use the Admin Console.
    pub fn useUsers(self: *Setup, table: auth_mod.UserTable) !void {
        const conn = self.db orelse return error.NoDatabase;
        if (conn.isOpen()) {
            try self.permissions.attachDb(conn);
            try self.permissions.loadDb();
        } else {
            // The roles that the setup makes from here on are saved once the database is back (`Host.readRoles`)
            self.host.roles_from = self.permissions.count();
        }
        try self.permissions.record();
        self.auth.users = table;
        self.app.authenticate = users_mod.authenticate;
        self.app.authenticate_ctx = self.auth;
    }

    /// The app's accounts, when they are in no table that Studio finds by itself (`useUsers`, or a table `users`):
    /// Account Impersonation and the Admin Console's quick sign-in list them. `list` gets an arena.
    pub fn accounts(self: *Setup, list: people_mod.ListFn) void {
        self.host.people.list = list;
    }
};

pub const Account = people_mod.Account;

pub const SetupFn = *const fn (s: *Setup) anyerror!void;

pub const Spec = struct {
    lyn_json: ?[]const u8 = null,
    sources: []const SourceFile = &.{},
    pages: []const Page = &.{},
    endpoints: []const Endpoint = &.{},
    rpcs: []const Rpc = &.{},
    admin: []const AdminFn = &.{},
    layout: ?lynz.LayoutFn = null,
    not_found: ?lynz.PageFn = null,
    setup: ?SetupFn = null,
};

/// The running app's live channels, for server functions that change something browsers show with
/// `lyn.live`/`lyn.liveChannel`: `if (lyn.lynz.serve.live()) |hub| try hub.notify("orders", "{}");`.
pub fn live() ?*live_mod.LiveHub {
    return running.live();
}

/// How the app runs, decided from the process environment first, then the project's `.env` (H-02).
pub const ServeMode = struct {
    production: bool,
    secret: ?[]const u8,
    admin_password: ?[]const u8,
    admin_password_hash: ?[]const u8,

    /// The first of the older names that is still used, and what it is called now.
    old_name: ?[2][]const u8 = null,

    /// `LYN_ENV` or `APP_ENV`, and its value, when that is no name that anybody knows: it counts as production.
    unknown_stage: ?[2][]const u8 = null,
    /// `LYN_ENV` or `APP_ENV` says something
    named_stage: bool = false,
    /// The line of `.env` that isn't UTF-8 text, when it is only for this that the app runs as in production
    odd_line: ?usize = null,

    pub fn resolve(environ: ?*const std.process.Environ.Map, env: *const env_mod.Env) ServeMode {
        var out: ServeMode = .{
            .production = env.unreadable,
            .secret = null,
            .admin_password = null,
            .admin_password_hash = null,
        };
        for ([_][]const u8{ "LYN_ENV", "APP_ENV" }) |key| {
            const v = lookupEnv(environ, env, key);
            if (v) |x| out.named_stage = out.named_stage or std.mem.trim(u8, x, " \t\r\n").len > 0;
            if (security.isProductionValue(v)) out.production = true;
            if (security.isUnknownStage(v) and out.unknown_stage == null) out.unknown_stage = .{ key, std.mem.trim(u8, v.?, " \t\r\n") };
        }
        if (!out.production and env.odd_line > 0) {
            out.production = true;
            out.odd_line = env.odd_line;
        }
        out.secret = out.named(environ, env, "APP_KEY", "APP_SECRET");
        out.admin_password = out.named(environ, env, "LYN_ADMIN_PASSWORD", "ADMIN_PASSWORD");
        out.admin_password_hash = out.named(environ, env, "LYN_ADMIN_PASSWORD_HASH", "ADMIN_PASSWORD_HASH");
        return out;
    }

    /// A setting that lyn-zig called something else before. What the process was started with comes first, whatever the name.
    fn named(self: *ServeMode, environ: ?*const std.process.Environ.Map, env: *const env_mod.Env, now: []const u8, before: []const u8) ?[]const u8 {
        for ([_]?*const std.process.Environ.Map{ environ, null }) |from| for ([_][]const u8{ now, before }) |key| {
            const v = (if (from) |m| m.get(key) else env.get(key)) orelse continue;
            if (v.len == 0) continue;
            if (key.ptr == before.ptr and self.old_name == null) self.old_name = .{ before, now };
            return v;
        };
        return null;
    }

    /// Why this counts as production, when it may not have been meant so.
    pub fn tellStage(self: *const ServeMode, out: *std.Io.Writer) !void {
        if (self.unknown_stage) |s| {
            try out.print("warning: {s}=", .{s[0]});
            // (from outside, perhaps: no control characters, and not a whole file)
            for (s[1][0..@min(s[1].len, 60)]) |c| try out.writeByte(if (std.ascii.isPrint(c)) c else '?');
            try out.writeAll(" counts as production. Where you develop, write local, development or test.\n");
        }
        if (self.odd_line) |n| try out.print("warning: line {d} of .env isn't text in UTF-8, so the app runs as in production. Save the file as UTF-8.\n", .{n});
    }

    pub const weak_key = "APP_KEY must be set to at least 32 random bytes in production (e.g. `openssl rand -hex 32`).\n";

    /// Production refuses to start without a strong APP_KEY.
    pub fn check(self: ServeMode) !void {
        if (!self.production) return;
        try security.requireSecret(self.secret orelse return error.WeakSecret);
    }
};

/// What there is to say about the settings, once: what lyn.json has wrong, and the older names and folders that are used.
pub fn tellAboutSettings(cfg: *const project.ProjectConfig, mode: *const ServeMode, out: *std.Io.Writer) !void {
    for (cfg.problems.items) |p| try out.print("{s}\n", .{p.message});
    for (cfg.notices.items) |n| try out.print("{s}\n", .{n});
    if (mode.old_name) |n| try out.print("{s} is now {s} (both work)\n", .{ n[0], n[1] });
    try mode.tellStage(out);
}

/// The file `lynz serve` writes after each build: "ok <id>", or "error\n<what failed>". The app shows a failed build
/// on its pages (with the HMR overlay) until a build succeeds and `lynz serve` starts the new app.
pub const status_dir = ".lyn-cache/app/status";
pub const status_file = ".lyn-cache/app/status/build.txt";

/// `lynz serve` starts the app with `--supervised` and a pipe on its stdin: when `lynz serve` ends (Ctrl+C, a crash),
/// the pipe closes and the app ends too.
fn exitOnStdinEof() void {
    var buf: [256]u8 = undefined;
    while (true) {
        const n = std.posix.read(std.posix.STDIN_FILENO, &buf) catch std.process.exit(0);
        if (n == 0) std.process.exit(0);
    }
}

pub fn main(init: std.process.Init, spec: *const Spec) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stdout_buf: [4096]u8 = undefined;
    var stdout_w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buf);
    const code = try run(init.gpa, init.io, if (args.len > 0) args[1..] else args, &stdout_w.interface, init.environ_map, spec);
    stdout_w.interface.flush() catch {};
    if (code != 0) std.process.exit(code);
}

fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, flag) and i + 1 < args.len) return args[i + 1];
        if (std.mem.startsWith(u8, a, flag) and a.len > flag.len and a[flag.len] == '=') return a[flag.len + 1 ..];
    }
    return null;
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

pub fn detectStylesheetHref(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, public_dir: []const u8) ?[]const u8 {
    const candidates = [_][]const u8{ "site.css", "style.css", "app.css" };
    for (candidates) |c| {
        const full = std.fs.path.join(allocator, &.{ project_dir, public_dir, c }) catch continue;
        defer allocator.free(full);
        if (std.Io.Dir.cwd().access(io, full, .{})) |_| {
            return std.fmt.allocPrint(allocator, "/{s}", .{c}) catch null;
        } else |_| {}
    }
    return null;
}

const BuildStatus = struct { io: std.Io, path: []const u8 };

fn buildError(ctx: ?*anyopaque, allocator: std.mem.Allocator) ?[]const u8 {
    const st: *const BuildStatus = @ptrCast(@alignCast(ctx orelse return null));
    const bytes = std.Io.Dir.cwd().readFileAlloc(st.io, st.path, allocator, .limited(4 * 1024 * 1024)) catch return null;
    if (!std.mem.startsWith(u8, bytes, "error\n")) return null;
    return bytes["error\n".len..];
}

/// Who may see `permission="key"` and pass `//lyn:auth` and `//lyn:permission`, when the project's setup set no guard of
/// its own. An app with users (`Setup.useUsers`): the signed-in user, by role. One without: whoever may use the Admin
/// Console (the admin password in production, any local request in development).
pub const Access = struct {
    admin: *admin_mod.AdminPanel,
    auth: ?*auth_mod.AuthManager = null,

    fn users(self: *const Access) ?*auth_mod.AuthManager {
        const m = self.auth orelse return null;
        return if (m.users != null) m else null;
    }

    pub fn allows(self: *const Access, req: *const Request, ability: ?[]const u8, permission: ?[]const u8) bool {
        const m = self.users() orelse return self.admin.accessOf(req) != .none;
        const uid = req.user_id orelse return false;
        if (ability) |a| if (!m.can(uid, a)) return false;
        if (permission) |p| if (!m.can(uid, p)) return false;
        return true;
    }

    pub fn guard(raw: ?*anyopaque, req: *const Request, _: []const u8, auth_required: bool, ability: ?[]const u8, permission: ?[]const u8) bool {
        if (!auth_required and ability == null and permission == null) return true;
        const self: *const Access = @ptrCast(@alignCast(raw.?));
        return self.allows(req, ability, permission);
    }
};

const Gate = struct { access: *const Access, req: *const Request };

fn gateFor(setup_ctx: ?*anyopaque, req: *Request) ?*anyopaque {
    const g = req.allocator.create(Gate) catch return null;
    g.* = .{ .access = @ptrCast(@alignCast(setup_ctx orelse return null)), .req = req };
    return g;
}

fn gateCheck(ctx: ?*anyopaque, permission: []const u8) bool {
    const g: *const Gate = @ptrCast(@alignCast(ctx orelse return false));
    return g.access.allows(g.req, null, permission);
}

/// The permissions of whoever asks, for `isAllowed(...)` in the browser.
fn grantsOf(setup_ctx: ?*anyopaque, req: *Request) ?[]const u8 {
    const access: *const Access = @ptrCast(@alignCast(setup_ctx orelse return null));
    const m = access.users() orelse return if (access.admin.accessOf(req) != .none) "[\"*\"]" else "[]";
    const p = m.permissions orelse return "[]";
    return p.effectivePermissionsJson(req.allocator, req.user_id) catch "[]";
}

pub const PageCtx = struct { setup: *const lynz.PageSetup, title: []const u8, render: lynz.PageFn, status: u16 = 200, layouts: ?[]const lynz.Layout = null };

fn pageHandler(raw: ?*anyopaque, req: *Request) anyerror!Response {
    const ctx: *const PageCtx = @ptrCast(@alignCast(raw.?));
    return (if (ctx.layouts) |l| lynz.renderPageIn(ctx.setup, ctx.title, ctx.status, l, ctx.render, req) else lynz.renderPage(ctx.setup, ctx.title, ctx.status, ctx.render, req)) catch |err| switch (err) {
        error.MissingParam, error.InvalidParam => Response.html(req.allocator, 400, "<!DOCTYPE html>\n<title>Bad request</title><h1>400 Bad request</h1><p>A parameter of this page is missing or not valid.</p>\n"),
        // (`return`: else Zig forgets the way that the error came, see core/whence.zig)
        else => return err,
    };
}

pub const EndpointCtx = struct { handler: EndpointFn };

fn endpointHandler(raw: ?*anyopaque, req: *Request) anyerror!Response {
    const ctx: *const EndpointCtx = @ptrCast(@alignCast(raw.?));
    return ctx.handler(req) catch |err| switch (err) {
        error.MissingParam, error.InvalidParam, error.MissingUpload => Response.jsonRaw(req.allocator, 400, "{\"error\":\"A parameter is missing or not valid\"}"),
        else => return err,
    };
}

fn streamHmr(raw_ctx: ?*anyopaque, io: std.Io, http_req: *std.http.Server.Request) anyerror!void {
    const hub: *hmr_mod.HmrHub = @ptrCast(@alignCast(raw_ctx.?));
    return hub.streamSse(io, http_req);
}

/// Puts the `//lyn:auth`, `//lyn:permission`, `//lyn:ratelimit` and `//lyn:middleware` directives of the project on its
/// routes and server functions (H-13).
pub fn applyDirectives(app: *app_mod.App, scan: *const project.ProjectScan) void {
    for (scan.files.items) |f| {
        for (f.functions.items) |fnm| {
            const d = &fnm.directives;
            for (app.routes.routes.items) |*r| {
                if (!std.mem.eql(u8, r.name, fnm.name) or !std.mem.eql(u8, r.source_file, f.source_path)) continue;
                applyTo(r, d);
                if (d.auth) |a| r.auth_redirect = a.redirect;
                if (d.middlewares.items.len > 0) r.middlewares = d.middlewares.items;
            }
            if (!fnm.is_component) if (app.rpc.entries.getPtr(fnm.name)) |e| {
                applyTo(e, d);
                if (d.middlewares.items.len > 0) e.middlewares = d.middlewares.items;
            };
        }
    }
}

fn applyTo(entry: anytype, d: *const directives_mod.FunctionDirectives) void {
    if (d.auth) |a| {
        entry.auth_required = true;
        entry.auth_ability = a.ability;
    }
    if (comptime @hasField(@TypeOf(entry.*), "service_name")) entry.service_name = d.service;
    if (d.requiredPermission()) |key| entry.permission_key = key;
    if (d.rate_limit) |rl| {
        entry.rate_limit_max = rl.max;
        entry.rate_limit_decay = rl.decay_seconds;
    }
}

/// The channels the project's components follow (`lyn.live`, `lyn.liveChannel`), and no others.
pub fn allowLiveChannels(hub: *live_mod.LiveHub, scan: *const project.ProjectScan) !void {
    for (scan.files.items) |f| {
        for (f.functions.items) |fnm| {
            for (fnm.states.items) |st| {
                if (st.kind == .live_channel) {
                    try hub.channel(st.channel_or_key orelse continue, null, null);
                } else if (st.kind == .live) {
                    // lyn.live("orders", load()) or lyn.live(&.{ "a", "b" }, load()): the strings before the first ','
                    // outside brackets
                    var depth: usize = 0;
                    var i: usize = 0;
                    const args = st.init_expr;
                    while (i < args.len) : (i += 1) {
                        switch (args[i]) {
                            '(', '[', '{' => depth += 1,
                            ')', ']', '}' => depth -|= 1,
                            ',' => if (depth == 0) break,
                            '"' => {
                                const end = std.mem.indexOfScalarPos(u8, args, i + 1, '"') orelse break;
                                try hub.channel(args[i + 1 .. end], null, null);
                                i = end;
                            },
                            else => {},
                        }
                    }
                }
            }
        }
    }
}

/// The routes of the project's pages and endpoints, its server functions and its `//lyn:` directives, on `app`.
pub const Routes = struct {
    allocator: std.mem.Allocator,
    pages: std.ArrayList(PageCtx) = .empty,
    endpoints: std.ArrayList(EndpointCtx) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Routes) void {
        self.arena.deinit();
        self.pages.deinit(self.allocator);
        self.endpoints.deinit(self.allocator);
    }
};

pub fn mountRoutes(allocator: std.mem.Allocator, app: *app_mod.App, spec: *const Spec, scan: *const project.ProjectScan, setup: *const lynz.PageSetup, app_name: []const u8) !Routes {
    var r: Routes = .{ .allocator = allocator, .arena = .init(allocator) };
    errdefer r.deinit();
    // (the routes point at these: no growing after this)
    try r.pages.ensureTotalCapacity(allocator, scan.routes.items.len + 1);
    try r.endpoints.ensureTotalCapacity(allocator, scan.routes.items.len);
    for (scan.routes.items) |route| {
        if (std.mem.eql(u8, route.kind, "page")) {
            const pg = for (spec.pages) |p| {
                if (std.mem.eql(u8, p.symbol, route.symbol) and std.mem.eql(u8, p.file, route.source_file)) break p;
            } else continue;
            r.pages.appendAssumeCapacity(.{ .setup = setup, .title = app_name, .render = pg.render, .layouts = pg.layouts });
            const around: []const []const u8 = if (pg.layouts) |list| blk: {
                const names = try r.arena.allocator().alloc([]const u8, list.len);
                for (list, names) |l, *n| n.* = l.name;
                break :blk names;
            } else if (spec.layout != null) &.{"Layout"} else &.{};
            try app.routes.add(.{
                .method = route.method,
                .pattern = route.path,
                .kind = .page,
                .name = route.symbol,
                .source_file = route.source_file,
                .handler = pageHandler,
                .ctx = &r.pages.items[r.pages.items.len - 1],
                .layouts = around,
            });
        } else {
            const ep = for (spec.endpoints) |e| {
                if (std.mem.eql(u8, e.symbol, route.symbol) and std.mem.eql(u8, e.file, route.source_file)) break e;
            } else continue;
            r.endpoints.appendAssumeCapacity(.{ .handler = ep.handler });
            try app.routes.add(.{
                .method = route.method,
                .pattern = route.path,
                .kind = .endpoint,
                .name = route.symbol,
                .source_file = route.source_file,
                .handler = endpointHandler,
                .ctx = &r.endpoints.items[r.endpoints.items.len - 1],
            });
        }
    }
    for (spec.rpcs) |f| try app.rpc.register(.{ .name = f.name, .handler = f.handler, .param_names = try paramNames(r.arena.allocator(), scan, f.name) });
    applyDirectives(app, scan);
    if (spec.not_found) |nf| {
        r.pages.appendAssumeCapacity(.{ .setup = setup, .title = app_name, .render = nf, .status = 404 });
        app.routes.setNotFound(pageHandler, &r.pages.items[r.pages.items.len - 1]);
    }
    return r;
}

/// The names of what a caller gives to a server function, in their order.
fn paramNames(a: std.mem.Allocator, scan: *const project.ProjectScan, name: []const u8) !?[]const []const u8 {
    for (scan.files.items) |f| for (f.functions.items) |x| {
        if (x.is_component or !x.is_pub or !std.mem.eql(u8, x.name, name)) continue;
        var out: std.ArrayList([]const u8) = .empty;
        for (try codegen.parseParams(a, x.params_raw)) |p| {
            const t = std.mem.trim(u8, p.type_src, " \t\r\n");
            if (std.mem.endsWith(u8, t, "Allocator") or std.mem.endsWith(u8, t, "Request")) continue;
            try out.append(a, p.name);
        }
        return out.items;
    };
    return null;
}

/// The scan of the project an app was built from (its `.lynz` files are in it): what `run` puts on its routes.
pub fn scanOf(allocator: std.mem.Allocator, spec: *const Spec) !project.ProjectScan {
    const cfg = try project.ProjectConfig.parse(allocator, spec.lyn_json);
    var embedded: std.ArrayList(project.Embedded) = .empty;
    defer embedded.deinit(allocator);
    for (spec.sources) |src| try embedded.append(allocator, .{ .rel = src.rel, .content = src.content });
    return project.ProjectScan.fromSources(allocator, "", cfg, embedded.items);
}

fn lookupEnv(environ: ?*const std.process.Environ.Map, env: *const env_mod.Env, key: []const u8) ?[]const u8 {
    if (environ) |m| if (m.get(key)) |v| return v;
    return env.get(key);
}

/// The file of the app's database, in a folder that is there: `DB_PATH`, or else what lyn.json says. Null for none,
/// and `error.NotSqlite`, which `out` was told about, for another kind of database.
pub fn databaseFile(a: std.mem.Allocator, io: std.Io, dir: []const u8, cfg: *const project.ProjectConfig, env_path: ?[]const u8, out: *std.Io.Writer) !?[]const u8 {
    const named = cfg.databasePath(env_path) orelse return null;
    const given = settings_mod.sqlitePath(named) catch |err| {
        try out.print("{s}\n", .{try settings_mod.notSqlite(a, named)});
        return err;
    };
    if (std.mem.startsWith(u8, given, ":memory:") or std.mem.startsWith(u8, given, "file:")) return given;
    const path = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(a, &.{ dir, given });
    // (a new project has no database/ yet, and SQLite makes the file but not its folder)
    if (std.fs.path.dirname(path)) |d| files_mod.makeFolder(io, d, .default_dir) catch {};
    return path;
}

/// The app of a project, put together and not yet listening: what `run`, the queue worker, the scheduler and tests
/// (`lyn.testing.start`) all begin with. One at a time in a process: `lyn.db.default()`, `lyn.queue.dispatch` and the
/// like are about this one.
pub const Host = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    spec: *const Spec,
    /// The project's folder
    dir: []const u8,
    env: env_mod.Env,
    mode: ServeMode,
    production: bool,
    hot: bool,
    scan: project.ProjectScan,
    app: app_mod.App,
    profiler: studio_mod.Profiler,
    live_hub: live_mod.LiveHub,
    hmr_hub: hmr_mod.HmrHub,
    status: BuildStatus,
    perms: perms_mod.Permissions,
    auth: auth_mod.AuthManager,
    adm: admin_mod.AdminPanel,
    queue: queue_mod.Queue,
    scheduler: schedule_mod.Scheduler,
    mailer: mail_mod.Mailer,
    cache: cache_mod.Cache,
    db: ?*db_mod.Connection = null,
    people: people_mod.People = .{},
    own_db: ?db_mod.Connection = null,
    /// Where the last mails and runs are kept for Studio
    store: ?activity_mod.Store = null,
    /// Of a database that was away during the setup: the roles that were made before `useUsers`, and after the setup
    roles_from: ?perms_mod.Permissions.Count = null,
    roles_to: perms_mod.Permissions.Count = .{},
    set_up: std.atomic.Value(bool) = .init(false),
    split: ?split_mod.Split = null,
    stu: studio_mod.Studio,
    services: std.ArrayList([]const u8) = .empty,
    access: Access,
    pages: lynz.PageSetup,
    routes: Routes,
    stop: std.atomic.Value(bool) = .init(false),

    pub const Options = struct {
        environ: ?*const std.process.Environ.Map = null,
        /// Instead of the `.env` file.
        env_text: ?[]const u8 = null,
        hot: bool = false,
        poll: bool = false,
        status_path: []const u8 = status_file,
        /// Apply the project's migrations to the database first (tests do).
        migrate: bool = false,
        /// Another folder of migrations than the one that lyn.json names.
        migrations: ?[]const u8 = null,
        /// The project's folder: `.env`, `public/` and the database are in it.
        dir: []const u8 = ".",
        /// Say what lyn.json has wrong (`lynz serve` says it itself).
        tell: bool = true,
        /// The `lynz` that serves the app (`--lynz`): it makes the demos of Studio's Online Explorer
        lynz: ?[]const u8 = null,
        /// Run only the functions of this `//lyn:service` (`--service`, `LYN_SERVICE`)
        service: ?[]const u8 = null,
        /// The program of `lynz build`: it runs as in production where neither `LYN_ENV` nor `APP_ENV` says anything
        built: bool = false,
        /// Keep the last mails and the last runs of scheduled tasks for Studio, in development: the app's server and its
        /// commands do, tests don't
        keep: bool = false,
    };

    /// Null when the app can't start: the reason is in `out`.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, spec: *const Spec, opts: Options, out: *std.Io.Writer) !?*Host {
        var env = env_mod.Env.init(allocator);
        errdefer env.deinit();
        const env_path = try std.fs.path.join(allocator, &.{ opts.dir, ".env" });
        defer allocator.free(env_path);
        if (opts.env_text) |t| try env.parse(t) else if (!try env.loadOrTell(io, env_path, out)) {
            env.deinit();
            return null;
        }
        var mode = ServeMode.resolve(opts.environ, &env);
        const by_itself = opts.built and !mode.named_stage and !mode.production;
        if (by_itself) mode.production = true;
        mode.check() catch {
            if (opts.tell) try mode.tellStage(out);
            try out.writeAll(ServeMode.weak_key);
            if (by_itself) try out.writeAll("(A built app runs as in production unless LYN_ENV or APP_ENV says something else: APP_ENV=development is for your own computer.)\n");
            env.deinit();
            return null;
        };
        const production = mode.production;

        var scan = try scanOf(allocator, spec);
        errdefer scan.deinit();
        try scan.config.findOldFolders(io, opts.dir);
        if (opts.tell) try tellAboutSettings(&scan.config, &mode, out);
        if (scan.config.fatal) {
            try out.writeAll("Not starting: without what lyn.json says there, the app would run without its pages or its setup.\n");
            scan.deinit();
            env.deinit();
            return null;
        }
        if (production and scan.hasDirectiveErrors()) {
            const report = try project.formatDiagnostics(allocator, scan.diagnostics.items, .text);
            defer allocator.free(report);
            try out.writeAll(report);
            try out.writeAll("Not starting in production: fix the directives above first.\n");
            scan.deinit();
            env.deinit();
            return null;
        }

        // In development an app without a (long enough) APP_KEY gets one for this run
        const random_secret = try auth_mod.randomSecretHex(io);
        const given = mode.secret orelse "";
        var auth = try auth_mod.AuthManager.init(allocator, if (security.requireSecret(given)) |_| given else |_| &random_secret);
        errdefer auth.deinit();

        const has_admin_pw = (mode.admin_password != null and mode.admin_password.?.len > 0) or
            (mode.admin_password_hash != null and mode.admin_password_hash.?.len > 0);
        const cfg_arena = scan.config.arena.allocator();
        const title = if (scan.config.name) |n| try std.fmt.allocPrint(cfg_arena, "{s} Admin", .{n}) else "Lyn Admin";
        const h = try allocator.create(Host);
        errdefer allocator.destroy(h);
        h.* = .{
            .allocator = allocator,
            .io = io,
            .spec = spec,
            .env = env,
            .mode = mode,
            .production = production,
            .hot = opts.hot and !production,
            .scan = scan,
            .app = app_mod.App.init(allocator),
            .profiler = studio_mod.Profiler.init(allocator),
            .live_hub = live_mod.LiveHub.init(allocator),
            .hmr_hub = hmr_mod.HmrHub.init(allocator, io),
            .status = .{ .io = io, .path = opts.status_path },
            .perms = perms_mod.Permissions.init(allocator),
            .auth = auth,
            .dir = opts.dir,
            .adm = admin_mod.AdminPanel.init(allocator, .{
                .title = title,
                .production = production,
                .allow_loopback_dev = !production and !has_admin_pw,
                .admin_password = mode.admin_password,
                .admin_password_hash = mode.admin_password_hash,
                .studio_url = if (production) null else "/_lyn/studio",
            }),
            .queue = queue_mod.Queue.init(allocator),
            .scheduler = schedule_mod.Scheduler.init(allocator),
            .mailer = .init(allocator, .log),
            .cache = .{ .allocator = allocator, .store = .{ .memory = .init(allocator) } },
            .stu = undefined,
            .access = undefined,
            .pages = undefined,
            .routes = .{ .allocator = allocator, .arena = .init(allocator) },
        };
        h.stu = studio_mod.Studio.init(allocator, &h.app, &h.profiler);
        h.access = .{ .admin = &h.adm, .auth = &h.auth };
        h.auth.attachPermissions(&h.perms);

        running.io = io;
        running.allocator = allocator;
        running.production = production;
        running.secret = h.auth.secret;
        running.env = &h.env;
        running.environ = opts.environ;
        running.setMailer(&h.mailer);
        running.setCache(&h.cache);
        running.setQueue(&h.queue);
        running.setLive(&h.live_hub);
        running.setAuth(&h.auth);
        // (what went wrong is told with the statement that it came from)
        const root = std.Io.Dir.cwd().realPathFileAlloc(io, opts.dir, cfg_arena) catch opts.dir;
        _ = whence.use(.{ .root = root, .cache = scan.config.cache_dir, .sources = spec.sources });
        if (opts.keep and !production) {
            h.store = .{
                .allocator = allocator,
                .io = io,
                .dir = try std.fs.path.join(cfg_arena, &.{ opts.dir, h.scan.config.cache_dir, "studio" }),
                .settings = .{ .env = &h.env, .environ = opts.environ },
            };
            running.setActivity(&h.store.?);
        }
        if (!try h.assemble(opts, out)) {
            h.destroy();
            return null;
        }
        return h;
    }

    pub fn destroy(self: *Host) void {
        self.stu.deinit(); // (waits for a task that somebody started there)
        running.setActivity(null);
        _ = whence.use(null);
        running.env = null;
        running.environ = null;
        running.setMailer(null);
        running.setCache(null);
        running.setQueue(null);
        running.setLive(null);
        running.setAuth(null);
        running.setDb(null);
        running.secret = "";
        self.stop.store(true, .release);
        self.scheduler.deinit();
        self.mailer.deinit();
        if (self.split) |*s| s.deinit();
        self.cache.deinit();
        self.queue.deinit();
        self.routes.deinit();
        if (self.pages.stylesheet_href) |x| self.allocator.free(x);
        self.services.deinit(self.allocator);
        self.adm.deinit();
        self.auth.deinit();
        self.perms.deinit();
        self.hmr_hub.deinit();
        self.live_hub.deinit();
        self.profiler.deinit();
        self.app.deinit();
        if (self.own_db) |*c| c.deinit();
        self.scan.deinit();
        self.env.deinit();
        self.allocator.destroy(self);
    }

    fn envValue(self: *const Host, environ: ?*const std.process.Environ.Map, key: []const u8) ?[]const u8 {
        return lookupEnv(environ, &self.env, key);
    }

    /// The app's database from now on. One that is away gets the tables for this once it can be opened.
    pub fn attachDb(self: *Host, conn: *db_mod.Connection) !void {
        if (conn.isOpen()) try self.makeTables(conn) else conn.whenOpen(isBack, self);
        conn.whenReplaced(isReplaced, self);
        self.queue.db = conn;
        self.scheduler.db = conn;
        self.auth.db = conn;
        self.live_hub.shared = conn;
        // A page that follows "notes" with lyn.live is told when the app writes to the table notes
        for (self.live_hub.rules.items) |r| if (std.mem.indexOfScalar(u8, r.pattern, '*') == null) try self.live_hub.watch(r.pattern);
        self.live_hub.bindDb(conn);
        self.db = conn;
        self.stu.db = conn;
        self.people.db = conn;
        self.adm.sessions.db = conn;
        self.stu.people = self.people;
        self.adm.people = self.people;
        running.setDb(conn);
    }

    fn makeTables(self: *Host, conn: *db_mod.Connection) !void {
        try self.queue.attachDb(conn);
        try self.scheduler.attachDb(conn);
        try self.auth.attachDb(conn);
        try self.live_hub.useDb(conn);
    }

    fn isBack(raw: ?*anyopaque, conn: *db_mod.Connection) anyerror!void {
        const self: *Host = @ptrCast(@alignCast(raw.?));
        try self.makeTables(conn);
        if (self.set_up.load(.acquire)) try self.readRoles(conn);
    }

    /// (The new file's roles are read by themselves: `Permissions.refresh`.)
    fn isReplaced(raw: ?*anyopaque, conn: *db_mod.Connection) anyerror!void {
        const self: *Host = @ptrCast(@alignCast(raw.?));
        try self.makeTables(conn);
        try self.perms.giveAgain();
    }

    /// What the Console changed stays, on top of what the setup has just said.
    fn readRoles(self: *Host, conn: *db_mod.Connection) !void {
        if (self.roles_from) |from| try self.perms.catchUp(conn, from, self.roles_to) else try self.perms.keepIn(conn);
    }

    /// The file that `DB_PATH` or lyn.json names. The app starts without it too, and says so: Studio then shows what is
    /// wrong, and every statement tries the file again.
    fn openOwnDb(self: *Host, path: []const u8, opts: Options, out: *std.Io.Writer) !bool {
        if (db_mod.Connection.openSqlite(self.allocator, path, true)) |c| {
            self.own_db = c;
            const conn = &self.own_db.?;
            if (opts.migrate) {
                var m = db_mod.Migrator.init(self.allocator, conn);
                defer m.deinit();
                try m.addDir(self.io, opts.migrations orelse try std.fs.path.join(self.scan.config.arena.allocator(), &.{ self.dir, self.scan.config.migrations_dir }));
                _ = m.migrate() catch |err| {
                    const why = db_mod.explain(err);
                    if (m.failed) |which| try out.print("the migration {s} failed: {s} ({s})\n", .{ which, why, @errorName(err) }) else try out.print("the migrations could not be run: {s} ({s})\n", .{ why, @errorName(err) });
                    return false;
                };
            }
            if (self.attachDb(conn)) |_| return true else |err| {
                if (err == error.OutOfMemory) return err;
                try out.print("warning: the database {s} can't be used: {s}\n", .{ path, db_mod.explain(err) });
                conn.deinit();
                self.own_db = null;
            }
        } else |err| {
            if (err == error.OutOfMemory) return err;
            try out.print("warning: the database {s} could not be opened: {s}\n", .{ path, db_mod.explain(err) });
        }
        self.own_db = try .openLater(self.allocator, path, true);
        try self.attachDb(&self.own_db.?);
        return true;
    }

    fn assemble(self: *Host, opts: Options, out: *std.Io.Writer) !bool {
        const allocator = self.allocator;
        const io = self.io;
        const scan = &self.scan;
        const app = &self.app;
        self.pages = .{};
        app.io = io;
        app.base_dir = self.dir;
        app.public_dir = scan.config.public_dir;
        app.spa = std.mem.eql(u8, scan.config.navigation, "spa");
        app.hot = self.hot;
        app.debug = !self.production;
        app.production = self.production;
        // Studio lists the requests, and there is no Studio in production: nothing is kept of them there
        if (!self.production) {
            app.on_request = studio_mod.Profiler.recordHook;
            app.on_request_ctx = &self.profiler;
        }

        if (running.setting("LYN_CA_FILE")) |p| if (outbound.extra_ca_file == null or !std.mem.eql(u8, outbound.extra_ca_file.?, p)) {
            outbound.extra_ca_file = try std.heap.smp_allocator.dupe(u8, p);
            outbound.reloadCertificates();
        };
        const settings = struct {
            fn get(_: void, key: []const u8) ?[]const u8 {
                return running.setting(key);
            }
        };
        self.mailer = mail_mod.Mailer.fromSettings(allocator, {}, settings.get) catch |err| {
            try out.print("the mail settings can't be used: {s} (MAIL_DRIVER, SMTP_PORT, SMTP_TLS: see docs/mail.md)\n", .{@errorName(err)});
            return false;
        };
        self.mailer.io = io;
        self.cache = cache_mod.Cache.fromSettings(allocator, io) catch |err| {
            try out.print("the cache settings can't be used: {s} (CACHE_STORE, REDIS_ADDR: see docs/cache.md)\n", .{@errorName(err)});
            return false;
        };
        try self.queue.on(mail_mod.job_name, mail_mod.runQueued);

        try allowLiveChannels(&self.live_hub, scan);
        app.mountLive(live_mod.LiveHub.handleHttp, &self.live_hub);

        // HMR: CSS in the public folder, and the status of the last build (`lynz serve` writes it)
        self.hmr_hub.poll_only = opts.poll;
        if (self.hot) {
            var w = try hmr_mod.Watcher.init(allocator, self.dir);
            try w.addCodeDir(std.fs.path.dirname(opts.status_path) orelse ".");
            w.code_exts = &.{".txt"};
            try w.addCssDir(scan.config.public_dir);
            var snap = try w.scan(io);
            self.hmr_hub.last.code = snap.code;
            self.hmr_hub.last.css = snap.css;
            snap.deinit();
            self.hmr_hub.watcher = w;
            app.mountHmr(hmr_mod.HmrHub.handleHttp, &self.hmr_hub);
            if (!opts.poll) {
                app.mountHmrStream(streamHmr, &self.hmr_hub);
                try self.hmr_hub.startWatcher();
            }
        }

        for (scan.files.items) |f| {
            for (f.permissions.items) |p| {
                // (a key is asked for in many places, and one of them says what it is)
                if (p.label == null and self.perms.defs.contains(p.key)) continue;
                try self.perms.defineWithSource(p.key, p.label orelse p.key, p.group orelse "", p.description orelse "", p.source_kind);
            }
        }
        try self.findServices();
        self.adm.io = io;
        self.adm.attachAuth(&self.auth, &self.perms);
        self.adm.app = app;
        self.adm.scan = scan;
        self.adm.opts.secret = self.auth.secret;
        self.adm.opts.hosts = running.setting("LYN_ADMIN_HOSTS");
        self.adm.opts.admin_user = running.setting("LYN_ADMIN_USER") orelse running.setting("LYN_ADMIN_EMAIL");
        app.mountAdmin("/_lyn/admin", admin_mod.AdminPanel.handleHttp, &self.adm);

        self.stu.env = &self.env;
        self.stu.live = &self.live_hub;
        self.stu.queue = &self.queue;
        self.stu.scheduler = &self.scheduler;
        self.stu.activity = if (self.store) |*x| x else null;
        self.stu.cache = &self.cache;
        self.stu.project_dir = self.dir;
        self.stu.io = io;
        self.stu.scan = scan;
        self.stu.secret = self.auth.secret;
        self.stu.names.allowed = running.setting("LYN_STUDIO_HOSTS");
        self.stu.lynz = opts.lynz;
        self.stu.environ = opts.environ;
        self.people = .{ .auth = &self.auth, .permissions = &self.perms };
        self.profiler.registry = &app.rpc;
        self.profiler.who = studio_mod.whoIs;
        self.profiler.who_ctx = &self.people;
        if (!self.production) {
            app.act_as = studio_mod.actAs;
            app.act_as_ctx = &self.stu;
        }
        if (!self.production) app.mountStudio(studio_mod.Studio.handleHttp, &self.stu);

        // (a page without a title of its own has it)
        const app_name = self.env.get("APP_NAME") orelse scan.config.name orelse folder: {
            const whole = std.Io.Dir.cwd().realPathFileAlloc(io, self.dir, scan.config.arena.allocator()) catch break :folder "Lyn App";
            break :folder try settings_mod.titleOf(scan.config.arena.allocator(), std.fs.path.basename(whole));
        };
        self.pages = .{
            .stylesheet_href = detectStylesheetHref(allocator, io, self.dir, scan.config.public_dir),
            .spa = app.spa,
            .hot = self.hot,
            .layout = self.spec.layout,
            .error_text = if (self.hot) buildError else null,
            .error_ctx = &self.status,
            .permission_check = gateCheck,
            .permission_ctx_for = gateFor,
            .grants_for = if (self.perms.defs.count() > 0) grantsOf else null,
            .setup_ctx = &self.access,
            .contexts = &app.contexts,
        };
        self.routes = try mountRoutes(allocator, app, self.spec, scan, &self.pages, app_name);
        app.rpc.setGuard(Access.guard, &self.access);
        self.adm.project_items = try admin_schema.itemsOf(self.adm.arena.allocator(), app, scan, self.spec.admin);
        if (!try self.joinSplit(opts.service orelse running.setting("LYN_SERVICE"), out)) return false;
        self.queue.setProgressListener(live_mod.LiveHub.jobProgress, &self.live_hub);

        if (db_mod.sqlite_enabled) if (databaseFile(scan.config.arena.allocator(), io, self.dir, &scan.config, self.envValue(opts.environ, "DB_PATH"), out) catch |err| if (err == error.NotSqlite) return false else return err) |path| {
            if (!try self.openOwnDb(path, opts, out)) return false;
        };

        if (self.spec.setup) |f| {
            var s: Setup = .{
                .allocator = allocator,
                .io = io,
                .app = app,
                .env = &self.env,
                .db = self.db,
                .queue = &self.queue,
                .scheduler = &self.scheduler,
                .live = &self.live_hub,
                .permissions = &self.perms,
                .auth = &self.auth,
                .admin = &self.adm,
                .mailer = &self.mailer,
                .cache = &self.cache,
                .production = self.production,
                .host = self,
            };
            f(&s) catch |err| {
                try out.print("the project's setup failed: {s}\n", .{db_mod.explain(err)});
                return false;
            };
        }
        self.perms.endRecord();
        if (self.db) |conn| {
            self.roles_to = self.perms.count();
            self.set_up.store(true, .release);
            if (!conn.isOpen()) {
                self.perms.db = conn; // (a change that can't be saved is an error from now on)
            } else if (self.perms.db == null) self.readRoles(conn) catch |err| {
                try out.print("the roles in the database can't be read: {s}\n", .{db_mod.explain(err)});
                return false;
            };
        }
        self.stu.people = self.people;
        self.adm.people = self.people;
        self.stu.split = if (self.split) |*x| x else null;
        // After the project's own rules: those come first
        try self.live_hub.channel("job:*", live_mod.LiveHub.jobGuard, null);
        // The others still run
        try self.scheduler.tellBroken(out);
        try self.tellUnknownMiddlewares(out);
        return true;
    }

    /// The compiler can't know the names: the setup defines them.
    fn tellUnknownMiddlewares(self: *Host, out: *std.Io.Writer) !void {
        for (self.scan.files.items) |f| for (f.functions.items) |x| for (x.directives.middlewares.items) |name| {
            if (!self.app.named.knows(name)) try out.print("warning: {s}:{d} names the middleware \"{s}\", which the app's setup doesn't define (s.app.defineMiddleware): each request there fails\n", .{ f.source_path, x.line, name });
        };
    }

    /// `--service` and `LYN_SPLIT_SERVICES`: this process is one of several (docs/microservices.md).
    fn joinSplit(self: *Host, service: ?[]const u8, out: *std.Io.Writer) !bool {
        const spec = running.setting("LYN_SPLIT_SERVICES");
        if (service == null and spec == null) return true;
        if (service) |name| for (self.services.items) |s| {
            if (std.mem.eql(u8, s, name)) break;
        } else {
            try out.print("no function of this app is marked //lyn:service {s}\n", .{name});
            return false;
        };
        self.split = split_mod.Split.init(self.allocator, &self.app, running.setting("INTERNAL_SERVICE_KEY") orelse "") catch {
            try out.writeAll("INTERNAL_SERVICE_KEY must be set to the same 32 random bytes or more in every process of a split app (e.g. `openssl rand -hex 32`).\n");
            return false;
        };
        self.split.?.attach(service, spec) catch |err| {
            try out.print("LYN_SPLIT_SERVICES can't be used: {s} (it looks like billing=http://127.0.0.1:8081,http://127.0.0.1:8082;search=http://127.0.0.1:8083)\n", .{@errorName(err)});
            return false;
        };
        return true;
    }

    /// The `//lyn:service` names of the project.
    fn findServices(self: *Host) !void {
        for (self.scan.files.items) |f| for (f.functions.items) |fnm| {
            const name = fnm.directives.service orelse continue;
            for (self.services.items) |have| {
                if (std.mem.eql(u8, have, name)) break;
            } else try self.services.append(self.allocator, name);
        };
    }

    fn workInBackground(self: *Host) void {
        _ = self.queue.runWorker(self.io, .{ .stop = &self.stop }) catch |err| std.log.err("the queue worker stopped: {s}", .{@errorName(err)});
    }

    fn scheduleInBackground(self: *Host) void {
        self.scheduler.work(self.io, &self.stop) catch |err| std.log.err("the scheduler stopped: {s}", .{@errorName(err)});
    }
};

/// The `queue:*` and `schedule:*` commands of an app's program. `lynz queue:work` and the others build the app and run
/// it with these; `./dist/app queue:work` does the same without `lynz`.
fn command(h: *Host, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(h.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const now = running.secondsOf(h.io);
    const name: ?[]const u8 = if (args.len > 0 and !std.mem.startsWith(u8, args[0], "--")) args[0] else null;

    if (std.mem.startsWith(u8, cmd, "queue:")) {
        if (h.db == null) {
            try out.writeAll("This app has no database, so its jobs are in the memory of the server, which runs them itself.\nName one in lyn.json (\"database\": \"database/app.sqlite\") or with DB_PATH in .env to keep jobs on disk and run them with queue:work.\n");
            return 1;
        }
        const of: ?[]const u8 = flagValue(args, "--queue");
        if (std.mem.eql(u8, cmd, "queue:work")) {
            var queues: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, of orelse "default", ',');
            while (it.next()) |q| try queues.append(a, std.mem.trim(u8, q, " "));
            const asked = flagValue(args, "--threads") orelse "1";
            const threads = for (asked) |c| {
                if (!std.ascii.isDigit(c)) break 0;
            } else std.fmt.parseInt(u16, asked, 10) catch 0;
            if (threads == 0) {
                try out.print("--threads takes the number of jobs at the same time, from 1 to 64, not \"{s}\"\n", .{asked});
                return 1;
            }
            const until_empty = hasFlag(args, "--stop-when-empty");
            if (h.queue.handlers.count() <= 1) try out.writeAll("warning: the app's setup registers no job handlers (s.queue.on(...)): every job will fail\n");
            if (!until_empty) try out.print("Working on queue {s} ({d} job{s} at a time). Ctrl+C stops after the current one.\n", .{ of orelse "default", @min(threads, 64), if (threads > 1) "s" else "" });
            try out.flush();
            stopOnSignal(&h.stop);
            const ran = h.queue.runWorker(h.io, .{ .queues = queues.items, .stop_when_empty = until_empty, .threads = @min(threads, 64), .stop = &h.stop }) catch |err| {
                try out.print("queue:work couldn't do its work: {s}\n", .{db_mod.explain(err)});
                return 1;
            };
            try out.print("Ran {d} job(s).\n", .{ran});
            return 0;
        }
        if (std.mem.eql(u8, cmd, "queue:status")) {
            const st = try h.queue.countsOf(of, now);
            try out.print("Queue {s}: pending={d} delayed={d} running={d} completed={d} failed={d}\n", .{ of orelse "(all)", st.pending, st.delayed, st.running, st.completed, st.failed });
            return 0;
        }
        if (std.mem.eql(u8, cmd, "queue:failed")) {
            const failed = try h.queue.failedJobs(a, 100);
            for (failed) |j| try out.print("{d}  {s}  {s}  after {d} attempt(s): {s}\n", .{ j.id, j.queue, j.name, j.attempts, j.last_error });
            try out.print("{d} failed job(s).\n", .{failed.len});
            return 0;
        }
        if (std.mem.eql(u8, cmd, "queue:retry") or std.mem.eql(u8, cmd, "queue:forget")) {
            const all = hasFlag(args, "--all");
            const id: ?u64 = if (name) |n| std.fmt.parseInt(u64, n, 10) catch {
                try out.print("not a job number: {s}\n", .{n});
                return 1;
            } else null;
            if (id == null and !all) {
                try out.print("Usage: lynz {s} <job number>, or --all (see queue:failed)\n", .{cmd});
                return 1;
            }
            const retry = std.mem.eql(u8, cmd, "queue:retry");
            const n = if (retry) try h.queue.runAgain(id, now) else try h.queue.forgetFailed(id);
            try out.print("{s} {d} failed job(s).\n", .{ if (retry) "Queued again" else "Deleted", n });
            return if (n == 0 and id != null) 1 else 0;
        }
    }

    if (std.mem.eql(u8, cmd, "schedule:list")) {
        for (h.scheduler.tasks.items) |t| try out.print("{s:<16} {s}{s}{s}{s}\n", .{ t.cron, t.name, if (t.without_overlapping) "  (no overlap)" else "", if (t.description.len > 0) "  " else "", t.description });
        try out.print("{d} scheduled task(s). Times are UTC.\n", .{h.scheduler.tasks.items.len});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "schedule:run")) {
        if (name) |n| {
            const found = h.scheduler.runNow(h.io, n, now) catch |err| switch (err) {
                error.StillRunning => {
                    try out.print("{s} is still running.\n", .{n});
                    return 1;
                },
                else => return err,
            };
            if (!found) {
                try out.print("no scheduled task is called {s} (see schedule:list)\n", .{n});
                return 1;
            }
            h.scheduler.finish(h.io);
            runJobsInMemory(h);
            if (h.scheduler.failures.load(.monotonic) > 0) {
                try out.print("{s} failed: the log says why.\n", .{n});
                return 1;
            }
            try out.print("Ran {s}.\n", .{n});
            return 0;
        }
        const n = try h.scheduler.tick(h.io, now);
        h.scheduler.finish(h.io);
        runJobsInMemory(h);
        try out.print("Ran {d} task(s) due this minute.\n", .{n});
        // (also when nothing was due: the next one would fail)
        h.people.reach() catch |err| {
            try out.print("the database can't be used: {s}\n", .{db_mod.explain(err)});
            return 1;
        };
        const failed = h.scheduler.failures.load(.monotonic);
        if (failed > 0) try out.print("{d} failed: the log says why.\n", .{failed});
        return if (failed > 0) 1 else 0;
    }
    if (std.mem.eql(u8, cmd, "schedule:work")) {
        try out.print("Scheduler running {d} task(s). Ctrl+C stops it after the tasks that run.\n", .{h.scheduler.tasks.items.len});
        try out.flush();
        stopOnSignal(&h.stop);
        try h.scheduler.work(h.io, &h.stop);
        return 0;
    }
    try out.print("unknown command: {s}\n", .{cmd});
    return 1;
}

/// Without a database, the jobs that a task queued are in this process, and nobody else runs them.
fn runJobsInMemory(h: *Host) void {
    if (h.db != null) return;
    _ = h.queue.runWorker(h.io, .{ .stop_when_empty = true }) catch |err| std.log.err("the jobs of the task didn't run: {s}", .{@errorName(err)});
}

/// `schedule:run --studio=...`: the app's server has one task run here (`dev/tasks.zig`), and is told how it ended.
fn runForStudio(allocator: std.mem.Allocator, io: std.Io, asked_for: []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map, spec: *const Spec) !u8 {
    const asked = tasks_mod.Asked.parse(asked_for) orelse {
        try out.writeAll("--studio is what Run now of Lyn Studio uses. To run a task by hand: lynz schedule:run <name>\n");
        return 1;
    };
    const to = tasks_mod.takePipe();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const h = (Host.create(allocator, io, spec, .{ .environ = environ, .keep = true }, out) catch |err| blk: {
        try out.print("the app doesn't start: {s}\n", .{db_mod.explain(err)});
        break :blk null;
    }) orelse {
        try tasks_mod.report(arena.allocator(), io, to, .failed("The app doesn't start: the server's log says why"));
        return 1;
    };
    defer h.destroy();
    try tasks_mod.report(arena.allocator(), io, to, try tasks_mod.perform(arena.allocator(), io, &h.scheduler, &asked));
    runJobsInMemory(h);
    return 0;
}

/// The app's program, for a task in a process of its own. Null where the system doesn't say which it is.
fn ownProgram(h: *Host) ?tasks_mod.Program {
    // (the file may have been replaced since)
    if (@import("builtin").os.tag == .linux) return .{ .path = "/proc/self/exe" };
    return .{ .path = std.process.executablePathAlloc(h.io, h.scan.config.arena.allocator()) catch return null };
}

var signal_stop: ?*std.atomic.Value(bool) = null;

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    // A second signal ends the process at once
    if (signal_stop) |s| if (s.swap(true, .acq_rel)) std.process.exit(130);
}

fn stopOnSignal(stop: *std.atomic.Value(bool)) void {
    signal_stop = stop;
    if (@import("builtin").os.tag == .windows) return;
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
}

/// Answers requests until the end; or says why it can't.
fn listen(srv: *server_mod.HttpServer, port: u16, out: *std.Io.Writer) !u8 {
    srv.listenAndServe() catch |err| {
        if (err != error.AddressInUse) return err;
        try portInUse(port, out);
        return 1;
    };
    return 0;
}

fn portInUse(port: u16, out: *std.Io.Writer) !void {
    try out.print("Port {d} is in use by another program: end that one, or take another port with --port {d}, APP_PORT or \"port\" in lyn.json.\n", .{ port, if (port < 65535) port + 1 else 8080 });
}

/// Whether the app can have this port; says so if it can't. `lynz serve` asks before it builds the app.
pub fn portIsFree(io: std.Io, host: []const u8, port: u16, out: *std.Io.Writer) !bool {
    const addr = std.Io.net.IpAddress.parse(host, port) catch return true; // (the app says what is wrong with it)
    var server = addr.listen(io, .{ .reuse_address = true }) catch |err| {
        if (err != error.AddressInUse) return true;
        try portInUse(port, out);
        return false;
    };
    server.deinit(io);
    // macOS lets one program have 127.0.0.1:port beside another one's 0.0.0.0:port: whoever answers there is asked too
    if (addr != .ip4) return true;
    const any = std.mem.eql(u8, &addr.ip4.bytes, &.{ 0, 0, 0, 0 });
    const there: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = if (any) .{ 127, 0, 0, 1 } else addr.ip4.bytes, .port = port } };
    var stream = there.connect(io, .{ .mode = .stream }) catch return true;
    stream.close(io);
    try portInUse(port, out);
    return false;
}

/// What the app's own program takes. (`--status`, `--supervised` and `--lynz` come from `lynz serve`, `--studio` from Studio.)
const own_commands = [_][]const u8{ "queue:work", "queue:status", "queue:failed", "queue:retry", "queue:forget", "schedule:list", "schedule:run", "schedule:work" };
const own_values = [_][]const u8{ "--host", "--port", "--service", "--queue", "--threads", "--status", "--lynz", "--studio" };
const own_flags = [_][]const u8{ "--poll", "--no-hot", "--work", "--stop-when-empty", "--all", "--supervised" };

fn isOne(word: []const u8, of: []const []const u8) bool {
    for (of) |x| if (std.mem.eql(u8, x, word)) return true;
    return false;
}

/// False when the program was called with something that it doesn't know, which `out` was told.
fn understands(args: []const []const u8, out: *std.Io.Writer) !bool {
    if (args.len > 0 and args[0].len > 0 and args[0][0] != '-' and !isOne(args[0], &own_commands)) {
        try out.print("Unknown command: {s}. Without one, the app is served; there are queue:work, queue:status, queue:failed, queue:retry, queue:forget, schedule:list, schedule:run and schedule:work too\n", .{args[0]});
        return false;
    }
    for (args, 0..) |w, i| {
        if (w.len < 2 or w[0] != '-' or (i > 0 and isOne(args[i - 1], &own_values))) continue;
        const eq = std.mem.indexOfScalar(u8, w, '=');
        if (isOne(w[0 .. eq orelse w.len], &own_values) and (eq != null or i + 1 < args.len)) continue;
        if (isOne(w, &own_flags)) continue;
        if (isOne(w, &own_values)) try out.print("{s} needs a value: {s}=...\n", .{ w, w }) else try out.print("Unknown option {s}. There are --host=, --port=, --service=, --work, and --queue=, --threads=, --stop-when-empty and --all for the commands of the queue\n", .{w});
        return false;
    }
    return true;
}

test "the program of an app refuses what it doesn't know" {
    const T = std.testing;
    var said: std.Io.Writer.Allocating = .init(T.allocator);
    defer said.deinit();
    for ([_][]const []const u8{ &.{}, &.{ "--port", "8080", "--host=::1" }, &.{ "queue:retry", "12" }, &.{ "--status", "-x", "--supervised" }, &.{ "schedule:run", "tidy" } }) |ok| try T.expect(try understands(ok, &said.writer));
    try T.expectEqualStrings("", said.written());
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{"--prot=80"}, "Unknown option --prot=80. There are --host=" },
        .{ &.{"--port"}, "--port needs a value" },
        .{ &.{"--work=1"}, "Unknown option --work=1" },
        .{ &.{"migrate"}, "Unknown command: migrate." },
    }) |c| {
        said.clearRetainingCapacity();
        try T.expect(!try understands(c[0], &said.writer));
        try T.expect(std.mem.indexOf(u8, said.written(), c[1]) != null);
    }
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map, spec: *const Spec) !u8 {
    const cmd: ?[]const u8 = if (args.len > 0 and !std.mem.startsWith(u8, args[0], "--")) args[0] else null;
    if (!try understands(args, out)) return 1;
    const poll_mode = hasFlag(args, "--poll");
    if (cmd) |c| if (std.mem.eql(u8, c, "schedule:run")) if (flagValue(args, tasks_mod.flag)) |x| return runForStudio(allocator, io, x, out, environ, spec);
    if (hasFlag(args, "--supervised")) {
        const t = try std.Thread.spawn(.{}, exitOnStdinEof, .{});
        t.detach();
    }
    const h = (try Host.create(allocator, io, spec, .{
        .environ = environ,
        .hot = cmd == null and !hasFlag(args, "--no-hot"),
        .poll = poll_mode,
        .status_path = flagValue(args, "--status") orelse status_file,
        .service = flagValue(args, "--service"),
        .tell = !hasFlag(args, "--supervised"),
        .lynz = flagValue(args, "--lynz"),
        .keep = true,
        .built = @import("builtin").mode != .debug,
    }, out)) orelse return 1;
    defer h.destroy();
    if (cmd) |c| return command(h, c, args[1..], out) catch |err| {
        if (!db_mod.isDatabaseError(err)) return err;
        try out.print("the database can't be used: {s}\n", .{db_mod.explain(err)});
        return 1;
    };
    if (h.store) |*store| {
        store.renew();
        store.tidy();
    }
    h.stu.tasks.program = ownProgram(h);
    h.stu.tasks.environ = environ;

    const host = flagValue(args, "--host") orelse "127.0.0.1";
    const port_str: ?[]const u8 = flagValue(args, "--port") orelse h.envValue(environ, "APP_PORT");
    const port = if (port_str) |p| std.fmt.parseInt(u16, p, 10) catch {
        try out.print("not a port: {s}\n", .{p});
        return 1;
    } else h.scan.config.port;
    if (!h.production and !security.isLoopbackHost(host)) {
        try out.print("warning: the server is bound to {s}; Studio, HMR and the admin dev login only answer loopback requests\n", .{host});
    }

    // Jobs in memory can only be run here; jobs in the database by `lynz queue:work`, or here with --work
    const work = hasFlag(args, "--work") and h.app.service == null;
    if (work or (h.db == null and h.queue.handlers.count() > 0)) (try std.Thread.spawn(.{}, Host.workInBackground, .{h})).detach();
    if (work and h.scheduler.tasks.items.len > 0) (try std.Thread.spawn(.{}, Host.scheduleInBackground, .{h})).detach();

    if (h.app.service != null) {
        try out.print("Service {s} listening on http://{s}:{d}: it answers the app's main process only\n", .{ h.split.?.mesh.self_service.?, host, port });
        try out.flush();
        var service_srv = server_mod.HttpServer.init(allocator, io, &h.app, .{ .host = host, .port = port });
        return listen(&service_srv, port, out);
    }

    const hmr_str = if (!h.hot) "off" else if (poll_mode) "poll (JSON /_lyn/hmr)" else "push (SSE /_lyn/hmr)";
    if (h.production) try out.print(
        "Lyn-Zig server listening on http://{s}:{d} (production: Studio and HMR off)\n  App:    http://{s}:{d}/\n  Admin:  http://{s}:{d}/_lyn/admin\n",
        .{ host, port, host, port, host, port },
    ) else try out.print(
        "Lyn-Zig dev server listening on http://{s}:{d} (HMR: {s})\n  App:    http://{s}:{d}/\n  Studio: http://{s}:{d}/_lyn/studio\n  Admin:  http://{s}:{d}/_lyn/admin\n",
        .{ host, port, hmr_str, host, port, host, port, host, port },
    );
    if (work) try out.print("  Jobs and {d} scheduled task(s) run in this process\n", .{h.scheduler.tasks.items.len});
    try out.flush();

    var srv = server_mod.HttpServer.init(allocator, io, &h.app, .{ .host = host, .port = port });
    return listen(&srv, port, out);
}

test "a port of another program is told before anything is built, whichever address that program has" {
    const T = std.testing;
    const io = T.io;
    for ([_][]const u8{ "0.0.0.0", "127.0.0.1" }) |theirs| for ([_][]const u8{ "0.0.0.0", "127.0.0.1" }) |ours| {
        const addr = try std.Io.net.IpAddress.parse(theirs, 0);
        var server = try addr.listen(io, .{});
        const port = server.socket.address.ip4.port;
        var said: std.Io.Writer.Allocating = .init(T.allocator);
        defer said.deinit();
        {
            defer server.deinit(io);
            try T.expect(!try portIsFree(io, ours, port, &said.writer));
            try T.expect(std.mem.indexOf(u8, said.written(), "is in use by another program") != null);
        }
        said.clearRetainingCapacity();
        try T.expect(try portIsFree(io, ours, port, &said.writer));
        try T.expectEqualStrings("", said.written());
    };
    // An address that isn't one is the app's to explain
    var said: std.Io.Writer.Allocating = .init(T.allocator);
    defer said.deinit();
    try T.expect(try portIsFree(io, "not an address", 1, &said.writer));
}
