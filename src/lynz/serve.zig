//! The server of an app made from `.lynz` files. `lynz serve` and `lynz build` generate a `main.zig` that calls `main`
//! with the project's functions (its pages, endpoints, server functions and Admin Console panels); this puts them on
//! an `App` with Studio, the Admin Console, live channels and HMR, the project's `//lyn:` directives, and the
//! project's own setup (`"bootstrap"` in lyn.json, see docs/projects.md).
const std = @import("std");
const lynz = @import("lynz.zig");
const app_mod = @import("../http/app.zig");
const server_mod = @import("../http/server.zig");
const req_mod = @import("../http/request.zig");
const res_mod = @import("../http/response.zig");
const rpc_mod = @import("../http/rpc.zig");
const admin_mod = @import("../admin/admin.zig");
const directives_mod = @import("../compiler/directives.zig");
const project = @import("../compiler/project.zig");
const hmr_mod = @import("../dev/hmr.zig");
const studio_mod = @import("../dev/studio.zig");
const perms_mod = @import("../auth/permissions.zig");
const live_mod = @import("../live/live.zig");
const queue_mod = @import("../queue/queue.zig");
const env_mod = @import("../config/env.zig");
const security = @import("../http/security.zig");

const Request = req_mod.Request;
const Response = res_mod.Response;

pub const Page = struct { symbol: []const u8, file: []const u8, render: lynz.PageFn };
pub const EndpointFn = *const fn (req: *Request) anyerror!Response;
pub const Endpoint = struct { symbol: []const u8, file: []const u8, handler: EndpointFn };
pub const Rpc = struct { name: []const u8, handler: rpc_mod.RpcHandlerFn };
pub const AdminFn = struct { symbol: []const u8, file: []const u8, handler: admin_mod.AdminInvokeFn };
/// A `.lynz` file of the project, relative to the project folder ("ui/pages/index.lynz")
pub const SourceFile = struct { path: []const u8, rel: []const u8, content: []const u8 };

/// What the project's setup function (`pub fn setup(s: *lyn.lynz.serve.Setup) !void` in the file named by
/// `"bootstrap"` in lyn.json) gets, before the server starts: middlewares, a database, live channels, a guard...
pub const Setup = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *app_mod.App,
    env: *const env_mod.Env,
    live: *live_mod.LiveHub,
    permissions: *perms_mod.Permissions,
    admin: *admin_mod.AdminPanel,
    production: bool,
};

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

var live_hub_ptr: std.atomic.Value(?*live_mod.LiveHub) = .init(null);

/// The running app's live channels, for server functions that change something browsers show with
/// `lyn.live`/`lyn.liveChannel`: `if (lyn.lynz.serve.live()) |hub| try hub.notify("orders", "{}");`.
pub fn live() ?*live_mod.LiveHub {
    return live_hub_ptr.load(.acquire);
}

/// How the app runs, decided from the process environment first, then the project's `.env` (H-02).
pub const ServeMode = struct {
    production: bool,
    secret: ?[]const u8,
    admin_password: ?[]const u8,
    admin_password_hash: ?[]const u8,

    pub fn resolve(environ: ?*const std.process.Environ.Map, env: *const env_mod.Env) ServeMode {
        const lookup = struct {
            fn f(e: ?*const std.process.Environ.Map, file: *const env_mod.Env, key: []const u8) ?[]const u8 {
                if (e) |m| if (m.get(key)) |v| return v;
                return file.get(key);
            }
        }.f;
        const production = security.isProductionValue(lookup(environ, env, "LYN_ENV")) or
            security.isProductionValue(lookup(environ, env, "APP_ENV"));
        return .{
            .production = production,
            .secret = lookup(environ, env, "APP_SECRET"),
            .admin_password = lookup(environ, env, "ADMIN_PASSWORD"),
            .admin_password_hash = lookup(environ, env, "ADMIN_PASSWORD_HASH"),
        };
    }

    /// Production refuses to start without a strong APP_SECRET.
    pub fn check(self: ServeMode) !void {
        if (!self.production) return;
        try security.requireSecret(self.secret orelse return error.WeakSecret);
    }
};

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

/// Elements with `permission="key"` are shown to whoever may use the Admin Console: the app has no user accounts of
/// its own until its setup adds them (then its guard decides).
const Gate = struct { allowed: bool };

fn gateFor(setup_ctx: ?*anyopaque, req: *Request) ?*anyopaque {
    const adm: *admin_mod.AdminPanel = @ptrCast(@alignCast(setup_ctx orelse return null));
    const g = req.allocator.create(Gate) catch return null;
    g.* = .{ .allowed = adm.accessOf(req) != .none };
    return g;
}

fn gateCheck(ctx: ?*anyopaque, _: []const u8) bool {
    const g: *const Gate = @ptrCast(@alignCast(ctx orelse return false));
    return g.allowed;
}

pub const PageCtx = struct { setup: *const lynz.PageSetup, title: []const u8, render: lynz.PageFn, status: u16 = 200 };

fn pageHandler(raw: ?*anyopaque, req: *Request) anyerror!Response {
    const ctx: *const PageCtx = @ptrCast(@alignCast(raw.?));
    return lynz.renderPage(ctx.setup, ctx.title, ctx.status, ctx.render, req) catch |err| switch (err) {
        error.MissingParam, error.InvalidParam => Response.html(req.allocator, 400, "<!DOCTYPE html>\n<title>Bad request</title><h1>400 Bad request</h1><p>A parameter of this page is missing or not valid.</p>\n"),
        else => err,
    };
}

pub const EndpointCtx = struct { handler: EndpointFn };

fn endpointHandler(raw: ?*anyopaque, req: *Request) anyerror!Response {
    const ctx: *const EndpointCtx = @ptrCast(@alignCast(raw.?));
    return ctx.handler(req) catch |err| switch (err) {
        error.MissingParam, error.InvalidParam, error.MissingUpload => Response.jsonRaw(req.allocator, 400, "{\"error\":\"A parameter is missing or not valid\"}"),
        else => err,
    };
}

fn streamHmr(raw_ctx: ?*anyopaque, io: std.Io, http_req: *std.http.Server.Request) anyerror!void {
    const hub: *hmr_mod.HmrHub = @ptrCast(@alignCast(raw_ctx.?));
    return hub.streamSse(io, http_req);
}

fn runtimeStatus(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror![]u8 {
    return allocator.dupe(u8, "{\"engine\":\"lyn-zig\",\"healthy\":true}");
}

/// Who may pass `//lyn:auth` and `//lyn:permission` when the project's setup set no guard of its own: whoever may use
/// the Admin Console (the admin password in production, any local request in development).
pub fn adminGuard(raw: ?*anyopaque, req: *const Request, _: []const u8, auth_required: bool, ability: ?[]const u8, permission: ?[]const u8) bool {
    if (!auth_required and ability == null and permission == null) return true;
    const adm: *admin_mod.AdminPanel = @ptrCast(@alignCast(raw.?));
    return adm.accessOf(req) != .none;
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

    pub fn deinit(self: *Routes) void {
        self.pages.deinit(self.allocator);
        self.endpoints.deinit(self.allocator);
    }
};

pub fn mountRoutes(allocator: std.mem.Allocator, app: *app_mod.App, spec: *const Spec, scan: *const project.ProjectScan, setup: *const lynz.PageSetup, app_name: []const u8) !Routes {
    var r: Routes = .{ .allocator = allocator };
    errdefer r.deinit();
    // (the routes point at these: no growing after this)
    try r.pages.ensureTotalCapacity(allocator, scan.routes.items.len + 1);
    try r.endpoints.ensureTotalCapacity(allocator, scan.routes.items.len);
    for (scan.routes.items) |route| {
        if (std.mem.eql(u8, route.kind, "page")) {
            const pg = for (spec.pages) |p| {
                if (std.mem.eql(u8, p.symbol, route.symbol) and std.mem.eql(u8, p.file, route.source_file)) break p;
            } else continue;
            r.pages.appendAssumeCapacity(.{ .setup = setup, .title = app_name, .render = pg.render });
            try app.routes.add(.{
                .method = route.method,
                .pattern = route.path,
                .kind = .page,
                .name = route.symbol,
                .source_file = route.source_file,
                .handler = pageHandler,
                .ctx = &r.pages.items[r.pages.items.len - 1],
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
    for (spec.rpcs) |f| try app.rpc.register(.{ .name = f.name, .handler = f.handler });
    applyDirectives(app, scan);
    if (spec.not_found) |nf| {
        r.pages.appendAssumeCapacity(.{ .setup = setup, .title = app_name, .render = nf, .status = 404 });
        app.routes.setNotFound(pageHandler, &r.pages.items[r.pages.items.len - 1]);
    }
    return r;
}

/// The scan of the project an app was built from (its `.lynz` files are in it): what `run` puts on its routes.
pub fn scanOf(allocator: std.mem.Allocator, spec: *const Spec) !project.ProjectScan {
    const cfg = try project.ProjectConfig.parse(allocator, spec.lyn_json);
    var embedded: std.ArrayList(project.Embedded) = .empty;
    defer embedded.deinit(allocator);
    for (spec.sources) |src| try embedded.append(allocator, .{ .rel = src.rel, .content = src.content });
    return project.ProjectScan.fromSources(allocator, "", cfg, embedded.items);
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map, spec: *const Spec) !u8 {
    var env = env_mod.Env.init(allocator);
    defer env.deinit();
    try env.loadFile(io, ".env");

    const host = flagValue(args, "--host") orelse "127.0.0.1";
    const port_str = flagValue(args, "--port") orelse (if (environ) |e| e.get("APP_PORT") else null) orelse env.get("APP_PORT") orelse "8080";
    const port = std.fmt.parseInt(u16, port_str, 10) catch {
        try out.print("not a port: {s}\n", .{port_str});
        return 1;
    };
    const poll_mode = hasFlag(args, "--poll");
    const status_path = flagValue(args, "--status") orelse status_file;
    if (hasFlag(args, "--supervised")) {
        const t = try std.Thread.spawn(.{}, exitOnStdinEof, .{});
        t.detach();
    }

    const mode = ServeMode.resolve(environ, &env);
    mode.check() catch {
        try out.writeAll("APP_SECRET must be set to at least 32 random bytes in production (e.g. `openssl rand -hex 32`).\n");
        return 1;
    };
    const production = mode.production;

    var scan = try scanOf(allocator, spec);
    defer scan.deinit();
    if (production and scan.hasDirectiveErrors()) {
        const report = try project.formatDiagnostics(allocator, scan.diagnostics.items, .text);
        defer allocator.free(report);
        try out.writeAll(report);
        try out.writeAll("Not starting in production: fix the directives above first.\n");
        return 1;
    }
    const hot = !production and !hasFlag(args, "--no-hot");
    if (!production and !security.isLoopbackHost(host)) {
        try out.print("warning: the server is bound to {s}; Studio, HMR and the admin dev login only answer loopback requests\n", .{host});
    }

    var app = app_mod.App.init(allocator);
    defer app.deinit();
    app.io = io;
    app.base_dir = ".";
    app.public_dir = scan.config.public_dir;
    app.spa = std.mem.eql(u8, scan.config.navigation, "spa");
    app.hot = hot;
    app.debug = !production;
    app.production = production;

    var profiler = studio_mod.Profiler.init(allocator);
    defer profiler.deinit();
    app.on_request = studio_mod.Profiler.recordHook;
    app.on_request_ctx = &profiler;

    var live_hub = live_mod.LiveHub.init(allocator);
    defer live_hub.deinit();
    try allowLiveChannels(&live_hub, &scan);
    app.mountLive(live_mod.LiveHub.handleHttp, &live_hub);
    live_hub_ptr.store(&live_hub, .release);
    defer live_hub_ptr.store(null, .release);

    // HMR: CSS in the public folder, and the status of the last build (`lynz serve` writes it)
    var hmr_hub = hmr_mod.HmrHub.init(allocator, io);
    defer hmr_hub.deinit();
    hmr_hub.poll_only = poll_mode;
    var status: BuildStatus = .{ .io = io, .path = status_path };
    if (hot) {
        var w = try hmr_mod.Watcher.init(allocator, ".");
        try w.addCodeDir(std.fs.path.dirname(status_path) orelse ".");
        w.code_exts = &.{".txt"};
        try w.addCssDir(scan.config.public_dir);
        var snap = try w.scan(io);
        hmr_hub.last.code = snap.code;
        hmr_hub.last.css = snap.css;
        snap.deinit();
        hmr_hub.watcher = w;
        app.mountHmr(hmr_mod.HmrHub.handleHttp, &hmr_hub);
        if (!poll_mode) {
            app.mountHmrStream(streamHmr, &hmr_hub);
            try hmr_hub.startWatcher();
        }
    }

    var perms = perms_mod.Permissions.init(allocator);
    defer perms.deinit();
    for (scan.files.items) |f| {
        for (f.permissions.items) |p| {
            try perms.defineWithSource(p.key, p.label orelse p.key, p.group orelse "", p.description orelse "", p.source_kind);
        }
    }

    const has_admin_pw = (mode.admin_password != null and mode.admin_password.?.len > 0) or
        (mode.admin_password_hash != null and mode.admin_password_hash.?.len > 0);
    var adm = admin_mod.AdminPanel.init(allocator, .{
        .title = "Lyn-Zig Admin",
        .production = production,
        .allow_loopback_dev = !production and !has_admin_pw,
        .admin_password = mode.admin_password,
        .admin_password_hash = mode.admin_password_hash,
        .studio_url = if (production) null else "/_lyn/studio",
    });
    defer adm.deinit();
    adm.io = io;
    adm.permissions = &perms;

    // Admin Console panels: functions with //lyn:admin
    var panels: usize = 0;
    var comp_count: usize = 0;
    var inter_count: usize = 0;
    var services: std.ArrayList([]const u8) = .empty;
    defer services.deinit(allocator);
    for (scan.files.items) |f| {
        for (f.functions.items) |fnm| {
            if (fnm.is_component) {
                comp_count += 1;
                if (fnm.is_interactive) inter_count += 1;
            }
            if (fnm.directives.service) |sv| {
                var dup = false;
                for (services.items) |ex| {
                    if (std.mem.eql(u8, ex, sv)) dup = true;
                }
                if (!dup) try services.append(allocator, sv);
            }
            const ad = fnm.directives.admin orelse continue;
            if (ad.hidden) continue;
            const entry = for (spec.admin) |e| {
                if (std.mem.eql(u8, e.symbol, fnm.name) and std.mem.eql(u8, e.file, f.source_path)) break e;
            } else continue;
            const ptype = ad.panel_type orelse .table;
            try adm.register(.{
                .id = fnm.name,
                .group = ad.group,
                .panel_type = ptype,
                .title = ad.title orelse fnm.name,
                .description = ad.description orelse "",
                .icon = ad.icon orelse "",
                .order = ad.order,
                .columns_csv = ad.columns,
                .confirm = ad.confirm,
                .danger = ad.danger,
                .ability = ad.ability,
                .submit_label = ad.submit_label orelse "",
                .auto_load = ad.auto_load orelse (ptype != .action and ptype != .import_csv),
                .kind = if (fnm.directives.route != null) "endpoint" else "admin_rpc",
                .method = if (fnm.directives.route) |rt| rt.method else "POST",
                .path = if (fnm.directives.route) |rt| rt.path else null,
                .fn_name = fnm.name,
                .source = f.source_path,
                .discovery = "directive",
                .handler = entry.handler,
            });
            panels += 1;
        }
    }
    if (panels == 0) {
        try adm.register(.{
            .id = "sys_health",
            .group = "System",
            .panel_type = .stats,
            .title = "Runtime Status",
            .description = "Live Lyn-Zig server health",
            .handler = runtimeStatus,
        });
    }
    app.mountAdmin("/_lyn/admin", admin_mod.AdminPanel.handleHttp, &adm);

    var q = queue_mod.Queue.init(allocator);
    defer q.deinit();

    var stu = studio_mod.Studio.init(allocator, &app, &profiler);
    defer stu.deinit();
    stu.env = &env;
    stu.live = &live_hub;
    stu.queue = &q;
    stu.project_dir = ".";
    stu.io = io;
    stu.files_count = scan.files.items.len;
    stu.components_count = comp_count;
    stu.interactive_count = inter_count;
    stu.services = services.items;
    if (!production) app.mountStudio(studio_mod.Studio.handleHttp, &stu);

    // Pages
    const app_name = env.get("APP_NAME") orelse "Lyn-Zig App";
    var setup: lynz.PageSetup = .{
        .stylesheet_href = detectStylesheetHref(allocator, io, ".", scan.config.public_dir),
        .spa = app.spa,
        .hot = hot,
        .layout = spec.layout,
        .error_text = if (hot) buildError else null,
        .error_ctx = &status,
        .permission_check = gateCheck,
        .permission_ctx_for = gateFor,
        .setup_ctx = &adm,
    };
    defer if (setup.stylesheet_href) |h| allocator.free(h);

    var routes = try mountRoutes(allocator, &app, spec, &scan, &setup, app_name);
    defer routes.deinit();
    app.rpc.setGuard(adminGuard, &adm);

    if (spec.setup) |f| {
        var s: Setup = .{ .allocator = allocator, .io = io, .app = &app, .env = &env, .live = &live_hub, .permissions = &perms, .admin = &adm, .production = production };
        f(&s) catch |err| {
            try out.print("the project's setup failed: {s}\n", .{@errorName(err)});
            return 1;
        };
    }

    const hmr_str = if (!hot) "off" else if (poll_mode) "poll (JSON /_lyn/hmr)" else "push (SSE /_lyn/hmr)";
    if (production) try out.print(
        "Lyn-Zig server listening on http://{s}:{d} (production: Studio and HMR off)\n  App:    http://{s}:{d}/\n  Admin:  http://{s}:{d}/_lyn/admin\n",
        .{ host, port, host, port, host, port },
    ) else try out.print(
        "Lyn-Zig dev server listening on http://{s}:{d} (HMR: {s})\n  App:    http://{s}:{d}/\n  Studio: http://{s}:{d}/_lyn/studio\n  Admin:  http://{s}:{d}/_lyn/admin\n",
        .{ host, port, hmr_str, host, port, host, port, host, port },
    );
    try out.flush();

    var srv = server_mod.HttpServer.init(allocator, io, &app, .{ .host = host, .port = port });
    try srv.listenAndServe();
    return 0;
}
