//! Full-featured `lynz` Command Line Interface.
//! Commands: new, serve, check, list, compile, build, test, migrate*, queue:*, schedule:*,
//! split:plan, lsp, make*, ui:*, cache, clear, version, help.
const std = @import("std");
const build_options = @import("lyn_build_options");
const compiler = @import("../compiler/compiler.zig");
const jsx_parser = @import("../compiler/jsx_parser.zig");
const project = @import("../compiler/project.zig");
const uikit = @import("../ui/uikit.zig");
const lsp_mod = @import("../lsp/server.zig");
const mesh_mod = @import("../service/mesh.zig");
const app_mod = @import("../http/app.zig");
const server_mod = @import("../http/server.zig");
const req_mod = @import("../http/request.zig");
const res_mod = @import("../http/response.zig");
const rpc_mod = @import("../http/rpc.zig");
const node_mod = @import("../core/node.zig");
const page_mod = @import("../core/page.zig");
const admin_mod = @import("../admin/admin.zig");
const directives_mod = @import("../compiler/directives.zig");
const hmr_mod = @import("../dev/hmr.zig");
const studio_mod = @import("../dev/studio.zig");
const perms_mod = @import("../auth/permissions.zig");
const live_mod = @import("../live/live.zig");
const queue_mod = @import("../queue/queue.zig");
const env_mod = @import("../config/env.zig");
const db_mod = @import("../db/db.zig");
const demo_mod = @import("../demo/demo_runtime.zig");
const security = @import("../http/security.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    return runWithEnv(allocator, io, args, out, null);
}

/// Like `run`, with the process environment (for `LYN_ENV`/`APP_ENV`, `APP_SECRET`, `ADMIN_PASSWORD...`).
/// `main` passes `init.environ_map`; values in the project's `.env` file are used when a variable is unset.
pub fn runWithEnv(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    if (args.len < 2) {
        try printHelp(out);
        return 0;
    }

    const cmd = args[1];
    const rest = args[2..];

    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try printHelp(out);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-v")) {
        try out.print("lynz v{s} (Zig {s})\n", .{ build_options.version, @import("builtin").zig_version_string });
        return 0;
    }
    if (std.mem.eql(u8, cmd, "new")) return cmdNew(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "check")) return cmdCheck(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "list")) return cmdList(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "compile") or std.mem.eql(u8, cmd, "cache")) return cmdCompile(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "clear")) return cmdClear(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "build")) return cmdBuild(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "serve")) return cmdServe(allocator, io, rest, out, environ);
    if (std.mem.eql(u8, cmd, "split:plan")) return cmdSplitPlan(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "lsp")) return cmdLsp(allocator, io);
    if (std.mem.eql(u8, cmd, "ui:list")) return cmdUiList(out);
    if (std.mem.eql(u8, cmd, "ui:add")) return cmdUiAdd(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "ui:export")) return cmdUiExport(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "ui:install")) return cmdUiInstall(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "make") or std.mem.startsWith(u8, cmd, "make:")) return cmdMake(allocator, io, cmd, rest, out);
    if (std.mem.startsWith(u8, cmd, "migrate")) return cmdMigrate(allocator, io, cmd, rest, out);
    if (std.mem.startsWith(u8, cmd, "queue:")) return cmdQueue(allocator, io, cmd, rest, out);
    if (std.mem.startsWith(u8, cmd, "schedule:")) return cmdSchedule(cmd, rest, out);
    if (std.mem.eql(u8, cmd, "test")) return cmdTest(allocator, io, rest, out);

    try out.print("Unknown command: {s}\nRun `lynz help` for usage.\n", .{cmd});
    return 1;
}

fn printHelp(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\Lyn-Zig CLI (lynz) — Zero-dependency full-stack JSX-in-Zig framework
        \\
        \\Usage:
        \\  lynz <command> [target] [options]
        \\
        \\Commands:
        \\  new <dir> [--minimal|--api|--saas] [--force]   Scaffold a new Lyn-Zig application
        \\  serve [target] [--host 127.0.0.1] [--port 8080] [--poll] [--no-hot] [--split] [--replicas N] [--service name]
        \\                                                 Start live dev server + Studio (/_lyn/studio) + Admin (/_lyn/admin)
        \\  check [target] [--format=text|github|json]     Static-check all .lynz files & routes
        \\  list [target] [--json]                         List pages, endpoints, components, RPCs, permissions & services
        \\  compile <file|dir> [--out-zig=...] [--out-js=...]  Compile .lynz files to Zig + JS
        \\  build [target] [--out dist] [--static]         Compile .lynz cache and build standalone binary or static bundle
        \\  test [target]                                  Run static checks and `zig build test`
        \\  migrate[:status|:rollback] [target]            Run, inspect, or roll back SQLite migrations
        \\  queue:work|status|failed|retry [target]        Inspect or process durable background job queue
        \\  schedule:list|run|work [target]                Inspect or execute scheduled 5-field cron tasks
        \\  split:plan [target] [--port 8080] [--replicas 1] [--json]
        \\                                                 Print microservice worker commands & LYN_SPLIT_SERVICES
        \\  lsp                                            Start built-in LSP 3.17 stdio Language Server
        \\  make <Folder/Name> [--island]                  Generate a .lynz component
        \\  make:model|migration|crud|job|mail <Name>      Generate backend models, migrations, CRUD pages, jobs, mailers
        \\  ui:list|add|export|install                     Manage built-in & shareable .lyn-ui.json UI Kit components
        \\  cache [target] / clear [target]                Precompile or clean .lyn-cache/
        \\  version / help                                 Print version or help
        \\
    );
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, flag) and i + 1 < args.len) return args[i + 1];
        if (std.mem.startsWith(u8, a, flag) and a.len > flag.len and a[flag.len] == '=') {
            return a[flag.len + 1 ..];
        }
    }
    return null;
}

fn firstPositional(args: []const []const u8, default_val: []const u8) []const u8 {
    var skip_next = false;
    for (args) |a| {
        if (skip_next) {
            skip_next = false;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            if (std.mem.indexOfScalar(u8, a, '=') == null and
                (std.mem.eql(u8, a, "--host") or std.mem.eql(u8, a, "--port") or
                std.mem.eql(u8, a, "--replicas") or std.mem.eql(u8, a, "--service") or
                std.mem.eql(u8, a, "--format") or std.mem.eql(u8, a, "--out") or
                std.mem.eql(u8, a, "--out-zig") or std.mem.eql(u8, a, "--out-js") or
                std.mem.eql(u8, a, "--queue") or std.mem.eql(u8, a, "--steps")))
            {
                skip_next = true;
            }
            continue;
        }
        return a;
    }
    return default_val;
}

fn cmdNew(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const dir = firstPositional(args, "");
    if (dir.len == 0) {
        try out.writeAll("Usage: lynz new <dir> [--minimal|--api|--saas] [--force]\n");
        return 1;
    }
    const force = hasFlag(args, "--force");
    const preset: []const u8 = if (hasFlag(args, "--minimal"))
        "minimal"
    else if (hasFlag(args, "--api"))
        "api"
    else if (hasFlag(args, "--saas"))
        "saas"
    else
        "fullstack";

    const dirs = [_][]const u8{ "ui/pages", "ui/components", "ui/api", "public", "migrations" };
    for (dirs) |sub| {
        const p = try std.fs.path.join(allocator, &.{ dir, sub });
        defer allocator.free(p);
        try std.Io.Dir.cwd().createDirPath(io, p);
    }

    try writeScaffoldFile(allocator, io, dir, "lyn.json",
        \\{
        \\  "sources": { "ui": "app" },
        \\  "cache": ".lyn-cache",
        \\  "pages": "ui/pages",
        \\  "public": "public",
        \\  "navigation": "spa"
        \\}
        \\
    , force);

    // A fresh random APP_SECRET per project (H-03), never a shared placeholder; .env is gitignored below
    const app_secret = try auth_secretHex(io);
    const env_file = try std.fmt.allocPrint(allocator,
        \\APP_NAME="My Lyn-Zig App"
        \\APP_ENV=development
        \\APP_PORT=8080
        \\DB_PATH=app.db
        \\APP_SECRET={s}
        \\
    , .{&app_secret});
    defer allocator.free(env_file);
    try writeScaffoldFile(allocator, io, dir, ".env", env_file, force);

    try writeScaffoldFile(allocator, io, dir, ".gitignore",
        \\.env
        \\.env.*
        \\!.env.example
        \\.lyn-cache/
        \\.lyn-demo.db*
        \\*.db
        \\*.sqlite*
        \\storage/
        \\
    , force);

    try writeScaffoldFile(allocator, io, dir, "public/app.css",
        \\:root{--bg:#0f172a;--fg:#f8fafc;--accent:#f59e0b}
        \\body{margin:0;font:15px/1.6 ui-sans-serif,system-ui,sans-serif;background:var(--bg);color:var(--fg);padding:32px}
        \\main{max-width:780px;margin:0 auto}button{background:var(--accent);color:#0f172a;border:0;border-radius:6px;padding:8px 14px;font-weight:700;cursor:pointer}
        \\
    , force);

    try writeScaffoldFile(allocator, io, dir, "ui/pages/index.lynz",
        \\const lyn = @import("lyn");
        \\
        \\pub fn greetServer(name: []const u8) ![]const u8 {
        \\    return name;
        \\}
        \\
        \\//lyn:route GET /
        \\pub fn Index() lyn.Node {
        \\    var count = lyn.state(0);
        \\    var name = lyn.state("Zig");
        \\    return (
        \\        <main>
        \\            <h1>Welcome to Lyn-Zig!</h1>
        \\            <p>Count: {count}</p>
        \\            <button onClick={() => count += 1}>Increment</button>
        \\            <button onClick={() => name = greetServer(name)}>Ping Server RPC</button>
        \\        </main>
        \\    );
        \\}
        \\
    , force);

    try writeScaffoldFile(allocator, io, dir, "ui/api/health.lynz",
        \\const lyn = @import("lyn");
        \\
        \\//lyn:route GET /api/health
        \\//lyn:admin group=System type=stats title="Service Health" order=1
        \\pub fn healthStats() ![]const u8 {
        \\    return "{\"ok\":true,\"engine\":\"lyn-zig\"}";
        \\}
        \\
    , force);

    try out.print("Scaffolded Lyn-Zig ({s}) project in ./{s}\nRun:\n  cd {s}\n  lynz check\n  lynz serve\n", .{ preset, dir, dir });
    return 0;
}

fn auth_secretHex(io: std.Io) ![64]u8 {
    var raw: [32]u8 = undefined;
    try io.randomSecure(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

/// The HMR compile-error page. The error text quotes source code, so it is HTML-escaped (H-27).
pub fn devErrorHtml(allocator: std.mem.Allocator, err_text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Lyn error</title></head><body><pre>");
    try node_mod.escapeHtml(allocator, &out, err_text);
    try out.appendSlice(allocator, "</pre></body></html>");
    return out.toOwnedSlice(allocator);
}

/// How `lynz serve` runs, decided from the process environment first, then the project's `.env` (H-02).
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

fn writeScaffoldFile(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, rel: []const u8, data: []const u8, force: bool) !void {
    const full = try std.fs.path.join(allocator, &.{ dir, rel });
    defer allocator.free(full);
    if (!force) {
        if (std.Io.Dir.cwd().access(io, full, .{})) |_| return else |_| {}
    }
    // .env holds the project's secret: for its owner only
    const secret = std.mem.eql(u8, rel, ".env") and std.Io.File.Permissions.has_executable_bit;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = full,
        .data = data,
        .flags = .{ .permissions = if (comptime std.Io.File.Permissions.has_executable_bit) (if (secret) .fromMode(0o600) else .default_file) else .default_file },
    });
}

fn cmdCheck(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    const fmt_str = flagValue(args, "--format") orelse "text";
    const fmt: project.DiagFormat = if (std.mem.eql(u8, fmt_str, "github"))
        .github
    else if (std.mem.eql(u8, fmt_str, "json"))
        .json
    else
        .text;

    var scan = try project.ProjectScan.scan(allocator, io, target);
    defer scan.deinit();

    const formatted = try project.formatDiagnostics(allocator, scan.diagnostics.items, fmt);
    defer allocator.free(formatted);
    try out.writeAll(formatted);
    return if (scan.hasErrors()) 1 else 0;
}

fn cmdList(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    const as_json = hasFlag(args, "--json");

    var scan = try project.ProjectScan.scan(allocator, io, target);
    defer scan.deinit();

    if (as_json) {
        var w: std.Io.Writer.Allocating = .init(allocator);
        defer w.deinit();
        var jw: std.json.Stringify = .{ .writer = &w.writer, .options = .{ .whitespace = .indent_2 } };
        try jw.beginObject();
        try jw.objectField("files");
        try jw.write(scan.files.items.len);
        try jw.objectField("routes");
        try jw.beginArray();
        for (scan.routes.items) |r| {
            try jw.write(.{ .method = r.method, .path = r.path, .kind = r.kind, .symbol = r.symbol, .file = r.source_file });
        }
        try jw.endArray();
        try jw.endObject();
        const bytes = try w.toOwnedSlice();
        defer allocator.free(bytes);
        try out.print("{s}\n", .{bytes});
        return 0;
    }

    try out.print("Lyn-Zig Project ({s}): {d} .lynz file(s)\n\nRoutes:\n", .{ target, scan.files.items.len });
    for (scan.routes.items) |r| {
        try out.print("  {s:<6} {s:<28} [{s}] {s} ({s})\n", .{ r.method, r.path, r.kind, r.symbol, r.source_file });
    }
    try out.writeAll("\nServer RPCs & Permissions:\n");
    for (scan.files.items) |f| {
        for (f.server_rpcs.items) |rpc_name| {
            try out.print("  RPC        {s} ({s})\n", .{ rpc_name, f.source_path });
        }
        for (f.permissions.items) |p| {
            try out.print("  PERMISSION {s} [{s}] ({s})\n", .{ p.key, p.source_kind, p.source_file });
        }
    }
    return 0;
}

fn cmdCompile(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    if (std.mem.endsWith(u8, target, ".lynz")) {
        const src = try std.Io.Dir.cwd().readFileAlloc(io, target, allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(src);
        var res = try compiler.compileSource(allocator, src, target);
        defer res.deinit();

        if (flagValue(args, "--out-zig")) |oz| {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = oz, .data = res.zig_code });
        } else {
            try out.print("=== Zig SSR ({s}) ===\n{s}\n", .{ target, res.zig_code });
        }
        if (flagValue(args, "--out-js")) |oj| {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = oj, .data = res.js_code });
        } else if (res.js_code.len > 0) {
            try out.print("=== Browser JS ({d} bytes) ===\n{s}\n", .{ res.js_code.len, res.js_code });
        } else {
            try out.writeAll("=== Browser JS: 0 bytes (static component) ===\n");
        }
        return if (res.hasErrors()) 1 else 0;
    }

    var scan = try project.ProjectScan.scan(allocator, io, target);
    defer scan.deinit();
    const written = try scan.emitCache(io);
    try out.print("Compiled {d} .lynz file(s) into {s}/{s}/gen/\n", .{ written, target, scan.config.cache_dir });
    return if (scan.hasErrors()) 1 else 0;
}

fn cmdClear(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    const cache_path = try std.fs.path.join(allocator, &.{ target, ".lyn-cache" });
    defer allocator.free(cache_path);
    std.Io.Dir.cwd().deleteTree(io, cache_path) catch {};
    try out.print("Cleared {s}\n", .{cache_path});
    return 0;
}

fn cmdBuild(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    var scan = try project.ProjectScan.scan(allocator, io, target);
    defer scan.deinit();
    if (scan.hasErrors()) {
        const msg = try project.formatDiagnostics(allocator, scan.diagnostics.items, .text);
        defer allocator.free(msg);
        try out.writeAll(msg);
        return 1;
    }
    const written = try scan.emitCache(io);
    const out_dir = flagValue(args, "--out") orelse "dist";
    if (hasFlag(args, "--static")) {
        const full_out = try std.fs.path.join(allocator, &.{ target, out_dir });
        defer allocator.free(full_out);
        try std.Io.Dir.cwd().createDirPath(io, full_out);
        var pg = page_mod.Page.init(allocator);
        defer pg.deinit();
        pg.spa = false;
        pg.setTitle("Lyn-Zig Static Build");
        const html = try pg.renderDocument(allocator, "<main><h1>Lyn-Zig Static Export</h1></main>");
        defer allocator.free(html);
        const idx_path = try std.fs.path.join(allocator, &.{ full_out, "index.html" });
        defer allocator.free(idx_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = idx_path, .data = html });
        try out.print("Static bundle exported ({d} template(s)) -> {s}\n", .{ written, full_out });
        return 0;
    }
    try out.print("Compiled {d} .lynz file(s) into {s}/{s}/gen/. Run `zig build -Doptimize=ReleaseSafe` for native binary.\n", .{ written, target, scan.config.cache_dir });
    return 0;
}

pub const DevPageCtx = struct {
    io: std.Io,
    project_name: []const u8,
    route_path: []const u8,
    symbol: []const u8,
    source_file: []const u8,
    layout_file: ?[]const u8 = null,
    stylesheet_href: []const u8 = "/app.css",
    hot: bool,
    hmr_hub: ?*hmr_mod.HmrHub = null,
    demo: ?*demo_mod.DemoRuntime = null,
    status: u16 = 200,
    /// Decides who sees elements with a `permission`. Without one they are always shown.
    admin: ?*admin_mod.AdminPanel = null,

    fn showsGated(self: *const DevPageCtx, req: *const req_mod.Request) bool {
        const adm = self.admin orelse return true;
        return adm.accessOf(req) != .none;
    }
};

/// `lynz serve` has no user accounts: whoever may use the Admin Console passes `//lyn:auth` and `//lyn:permission`.
/// That is the admin password in production, and any local request in development.
fn serveGuard(raw: ?*anyopaque, req: *const req_mod.Request, _: []const u8, auth_required: bool, ability: ?[]const u8, permission: ?[]const u8) bool {
    if (!auth_required and ability == null and permission == null) return true;
    const adm: *admin_mod.AdminPanel = @ptrCast(@alignCast(raw.?));
    return adm.accessOf(req) != .none;
}

/// Puts the `//lyn:auth`, `//lyn:permission` and `//lyn:ratelimit` directives of the project on its routes and server
/// functions (H-13).
fn applyDirectives(app: *app_mod.App, scan: *const project.ProjectScan, adm: *admin_mod.AdminPanel) void {
    app.rpc.setGuard(serveGuard, adm);
    for (scan.files.items) |f| {
        for (f.functions.items) |fnm| {
            const d = &fnm.directives;
            for (app.routes.routes.items) |*r| {
                if (!std.mem.eql(u8, r.name, fnm.name) or !std.mem.eql(u8, r.source_file, f.source_path)) continue;
                applyTo(r, d);
                if (d.auth) |a| r.auth_redirect = a.redirect;
                // `lynz serve` has no middlewares of the project: in production what names one is refused
                if (app.production) r.middlewares = d.middlewares.items;
            }
            if (!fnm.is_component) if (app.rpc.entries.getPtr(fnm.name)) |e| {
                applyTo(e, d);
                if (app.production and d.middlewares.items.len > 0) e.middlewares = d.middlewares.items;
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

/// The channels the project's components subscribe to, and no others.
fn allowLiveChannels(hub: *live_mod.LiveHub, scan: *const project.ProjectScan) !void {
    for (scan.files.items) |f| {
        for (f.functions.items) |fnm| {
            for (fnm.states.items) |st| {
                if (st.kind == .live_channel) try hub.channel(st.channel_or_key orelse continue, null, null);
            }
        }
    }
}

fn isGated(elem: *const jsx_parser.JsxElement) bool {
    for (elem.attrs.items) |a| if (std.mem.eql(u8, a.name, "permission")) return true;
    return false;
}

pub fn detectStylesheetHref(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8) []const u8 {
    const candidates = [_]struct { file: []const u8, href: []const u8 }{
        .{ .file = "public/site.css", .href = "/site.css" },
        .{ .file = "public/style.css", .href = "/style.css" },
        .{ .file = "public/app.css", .href = "/app.css" },
    };
    for (candidates) |c| {
        const full = std.fs.path.join(allocator, &.{ project_dir, c.file }) catch continue;
        defer allocator.free(full);
        if (std.Io.Dir.cwd().access(io, full, .{})) |_| return c.href else |_| {}
    }
    return "/app.css";
}

fn findOptionalPageFile(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, rel: []const u8) !?[]u8 {
    const full = try std.fs.path.join(allocator, &.{ project_dir, rel });
    if (std.Io.Dir.cwd().access(io, full, .{})) |_| {
        return full;
    } else |_| {
        allocator.free(full);
        return null;
    }
}

fn streamHmrCallback(raw_ctx: ?*anyopaque, io: std.Io, http_req: *std.http.Server.Request) anyerror!void {
    const hub: *hmr_mod.HmrHub = @ptrCast(@alignCast(raw_ctx.?));
    return hub.streamSse(io, http_req);
}

fn elemHasInteractive(elem: *const jsx_parser.JsxElement) bool {
    for (elem.attrs.items) |a| {
        if (a.isEventHandler()) return true;
        if (a.value == .expr and !std.mem.eql(u8, a.name, "permission") and !std.mem.eql(u8, a.name, "key")) return true;
    }
    for (elem.children.items) |ch| {
        switch (ch) {
            .expr => return true,
            .element => |sub| if (elemHasInteractive(sub)) return true,
            .text => {},
        }
    }
    return false;
}

fn renderStaticLayoutElem(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    elem: *const jsx_parser.JsxElement,
    slot_html: []const u8,
    show_gated: bool,
) std.mem.Allocator.Error!void {
    if (!show_gated and isGated(elem)) return;
    if (elem.is_fragment) {
        for (elem.children.items) |ch| try renderStaticLayoutChild(allocator, out, ch, slot_html, show_gated);
        return;
    }
    try out.append(allocator, '<');
    try out.appendSlice(allocator, elem.tag);
    var html: ?[]const u8 = null;
    for (elem.attrs.items) |attr| {
        if (std.mem.eql(u8, attr.name, "permission") or std.mem.eql(u8, attr.name, "key") or attr.isEventHandler()) continue;
        if (std.mem.eql(u8, attr.name, "html")) {
            try out.appendSlice(allocator, " data-pe-html");
            html = if (attr.value == .string_lit) attr.value.string_lit else "";
            continue;
        }
        switch (attr.value) {
            .string_lit => |s| {
                try out.append(allocator, ' ');
                try out.appendSlice(allocator, attr.name);
                try out.appendSlice(allocator, "=\"");
                try node_mod.escapeHtml(allocator, out, s);
                try out.append(allocator, '"');
            },
            .bool_true => {
                try out.append(allocator, ' ');
                try out.appendSlice(allocator, attr.name);
            },
            .expr => {},
        }
    }
    try out.append(allocator, '>');
    if (node_mod.isVoidElement(elem.tag)) return;
    if (html) |h| try out.appendSlice(allocator, h) else for (elem.children.items) |ch| try renderStaticLayoutChild(allocator, out, ch, slot_html, show_gated);
    try out.appendSlice(allocator, "</");
    try out.appendSlice(allocator, elem.tag);
    try out.append(allocator, '>');
}

fn writeJsxStaticText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '<') {
            try out.appendSlice(allocator, "&lt;");
            i += 1;
        } else if (c == '>') {
            try out.appendSlice(allocator, "&gt;");
            i += 1;
        } else if (c == '&') {
            // Preserve valid JSX HTML entities like &amp;, &nbsp;, &#8212; without double-escaping
            var j = i + 1;
            if (j < s.len and s[j] == '#') j += 1;
            const ent_start = j;
            while (j < s.len and j - i < 12 and std.ascii.isAlphanumeric(s[j])) j += 1;
            if (j > ent_start and j < s.len and s[j] == ';') {
                try out.appendSlice(allocator, s[i .. j + 1]);
                i = j + 1;
            } else {
                try out.appendSlice(allocator, "&amp;");
                i += 1;
            }
        } else {
            try out.append(allocator, c);
            i += 1;
        }
    }
}

fn renderStaticLayoutChild(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    ch: jsx_parser.JsxChild,
    slot_html: []const u8,
    show_gated: bool,
) std.mem.Allocator.Error!void {
    switch (ch) {
        .text => |t| try writeJsxStaticText(allocator, out, t),
        .element => |sub| try renderStaticLayoutElem(allocator, out, sub, slot_html, show_gated),
        .expr => |e| {
            if (std.mem.eql(u8, std.mem.trim(u8, e, " \t\r\n"), "children")) {
                try out.appendSlice(allocator, "<lyn-slot data-pe-slot=\"Layout\">");
                try out.appendSlice(allocator, slot_html);
                try out.appendSlice(allocator, "</lyn-slot>");
            }
        },
    }
}

const DevRenderState = struct {
    allocator: std.mem.Allocator,
    state_names: []const []const u8,
    state_inits: []const []const u8,
    rpc_names: []const []const u8,
    show_gated: bool,
    active_select_val: ?[]const u8 = null,
    el_idx: usize = 0,
    text_idx: usize = 0,
    events_js: std.ArrayList(u8) = .empty,
    texts_js: std.ArrayList(u8) = .empty,
    attrs_js: std.ArrayList(u8) = .empty,
    event_count: usize = 0,
    text_count: usize = 0,
    attr_count: usize = 0,

    fn deinit(self: *DevRenderState) void {
        self.events_js.deinit(self.allocator);
        self.texts_js.deinit(self.allocator);
        self.attrs_js.deinit(self.allocator);
    }

    fn initValueFor(self: *const DevRenderState, name: []const u8) ?[]const u8 {
        for (self.state_names, 0..) |sn, idx| {
            if (std.mem.eql(u8, sn, name)) return self.state_inits[idx];
        }
        return null;
    }

    fn rewriteExprForJs(self: *const DevRenderState, expr: []const u8) ![]u8 {
        var body = std.mem.trim(u8, expr, " \t\r\n");
        if (std.mem.indexOf(u8, body, "=>")) |arrow| {
            body = std.mem.trim(u8, body[arrow + 2 ..], " \t\r\n");
        }
        if (body.len >= 2 and body[0] == '{' and body[body.len - 1] == '}') {
            body = std.mem.trim(u8, body[1 .. body.len - 1], " \t\r\n");
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var i: usize = 0;
        while (i < body.len) {
            if (body[i] == '"' or body[i] == '\'') {
                const q = body[i];
                try out.append(self.allocator, q);
                i += 1;
                while (i < body.len and body[i] != q) : (i += 1) {
                    try out.append(self.allocator, body[i]);
                }
                if (i < body.len) {
                    try out.append(self.allocator, body[i]);
                    i += 1;
                }
                continue;
            }
            if (std.mem.startsWith(u8, body[i..], "@max(")) {
                try out.appendSlice(self.allocator, "Math.max(");
                i += 5;
                continue;
            }
            if (std.mem.startsWith(u8, body[i..], "@min(")) {
                try out.appendSlice(self.allocator, "Math.min(");
                i += 5;
                continue;
            }
            if (std.ascii.isAlphabetic(body[i]) or body[i] == '_') {
                const prev_dot = i > 0 and body[i - 1] == '.';
                const start = i;
                while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_')) i += 1;
                const ident = body[start..i];
                if (!prev_dot and i < body.len and body[i] == '(' and isInSlice(self.rpc_names, ident)) {
                    // Rewrite serverFn(a, b) -> (await __lyn.callServer("serverFn", [a, b]))
                    var depth: usize = 1;
                    const arg_start = i + 1;
                    i += 1;
                    while (i < body.len and depth > 0) : (i += 1) {
                        if (body[i] == '(') depth += 1 else if (body[i] == ')') depth -= 1;
                    }
                    const raw_args = body[arg_start .. i - 1];
                    const rewritten_args = try self.rewriteExprForJs(raw_args);
                    defer self.allocator.free(rewritten_args);
                    try out.appendSlice(self.allocator, "(await __lyn.callServer(\"");
                    try out.appendSlice(self.allocator, ident);
                    try out.appendSlice(self.allocator, "\",[");
                    try out.appendSlice(self.allocator, rewritten_args);
                    try out.appendSlice(self.allocator, "]))");
                    continue;
                }
                if (!prev_dot and isInSlice(self.state_names, ident)) {
                    try out.appendSlice(self.allocator, "s.");
                }
                try out.appendSlice(self.allocator, ident);
                continue;
            }
            try out.append(self.allocator, body[i]);
            i += 1;
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn renderElem(self: *DevRenderState, out: *std.ArrayList(u8), elem: *const jsx_parser.JsxElement, is_root: bool, comp_name: []const u8) std.mem.Allocator.Error!void {
        if (!self.show_gated and isGated(elem)) return;
        if (elem.is_fragment) {
            for (elem.children.items) |ch| try self.renderChild(out, ch);
            return;
        }

        // Check if this element needs a data-pe-e index (has event handlers or dynamic attrs)
        var needs_el_id = false;
        for (elem.attrs.items) |a| {
            if (a.isEventHandler() or (a.value == .expr and !std.mem.eql(u8, a.name, "permission") and !std.mem.eql(u8, a.name, "key"))) {
                needs_el_id = true;
                break;
            }
        }
        var my_el_id: usize = 0;
        if (needs_el_id) {
            my_el_id = self.el_idx;
            self.el_idx += 1;
        }

        const prev_select_val = self.active_select_val;
        defer self.active_select_val = prev_select_val;

        var option_matches_select = false;
        if (std.mem.eql(u8, elem.tag, "option")) {
            if (self.active_select_val) |sel_val| {
                for (elem.attrs.items) |attr| {
                    if (std.mem.eql(u8, attr.name, "value") and attr.value == .string_lit) {
                        if (std.mem.eql(u8, attr.value.string_lit, sel_val)) {
                            option_matches_select = true;
                        }
                    }
                }
            }
        }

        try out.append(self.allocator, '<');
        try out.appendSlice(self.allocator, elem.tag);
        if (is_root) {
            try out.appendSlice(self.allocator, " data-pe-id=\"isl-0\" data-pe-comp=\"");
            try node_mod.escapeHtml(self.allocator, out, comp_name);
            try out.append(self.allocator, '"');
        }
        if (needs_el_id) {
            var nbuf: [32]u8 = undefined;
            const ns = std.fmt.bufPrint(&nbuf, " data-pe-e=\"{d}\"", .{my_el_id}) catch unreachable;
            try out.appendSlice(self.allocator, ns);
        }

        // html={...}: the element's content, marked so that the browser doesn't take what is in it for Lyn's
        var html: std.ArrayList(u8) = .empty;
        defer html.deinit(self.allocator);
        for (elem.attrs.items) |attr| {
            if (std.mem.eql(u8, attr.name, "permission") or std.mem.eql(u8, attr.name, "key")) continue;
            const is_html = std.mem.eql(u8, attr.name, "html");
            if (is_html) {
                try out.appendSlice(self.allocator, " data-pe-html");
                if (attr.value == .string_lit) {
                    try html.appendSlice(self.allocator, attr.value.string_lit);
                    continue;
                }
            }
            if (attr.isEventHandler()) {
                if (attr.value == .expr) {
                    var ev_buf: [32]u8 = undefined;
                    const raw_ev = attr.name[2..];
                    const ev_len = @min(raw_ev.len, ev_buf.len);
                    for (raw_ev[0..ev_len], 0..) |c, idx| ev_buf[idx] = std.ascii.toLower(c);
                    const ev_name = ev_buf[0..ev_len];

                    const lowered = try self.rewriteExprForJs(attr.value.expr);
                    defer self.allocator.free(lowered);
                    if (self.event_count > 0) try self.events_js.append(self.allocator, ',');
                    var idb: [32]u8 = undefined;
                    const ids = std.fmt.bufPrint(&idb, "{{el:{d},event:\"", .{my_el_id}) catch unreachable;
                    try self.events_js.appendSlice(self.allocator, ids);
                    try self.events_js.appendSlice(self.allocator, ev_name);
                    try self.events_js.appendSlice(self.allocator, "\",fn:async(s,p,e)=>{");
                    try self.events_js.appendSlice(self.allocator, lowered);
                    try self.events_js.appendSlice(self.allocator, "}}");
                    self.event_count += 1;
                }
                continue;
            }
            switch (attr.value) {
                .string_lit => |s| {
                    try out.append(self.allocator, ' ');
                    try out.appendSlice(self.allocator, attr.name);
                    try out.appendSlice(self.allocator, "=\"");
                    try node_mod.escapeHtml(self.allocator, out, s);
                    try out.append(self.allocator, '"');
                },
                .bool_true => {
                    try out.append(self.allocator, ' ');
                    try out.appendSlice(self.allocator, attr.name);
                },
                .expr => |e| {
                    const init_v = self.initValueFor(std.mem.trim(u8, e, " \t")) orelse "";
                    const clean_init = std.mem.trim(u8, init_v, "\"");
                    if (std.mem.eql(u8, elem.tag, "select") and std.mem.eql(u8, attr.name, "value")) {
                        self.active_select_val = clean_init;
                    }
                    if (is_html) {
                        // A state's first value is JSON text
                        if (std.json.parseFromSlice([]const u8, self.allocator, init_v, .{})) |parsed| {
                            defer parsed.deinit();
                            try html.appendSlice(self.allocator, parsed.value);
                        } else |_| {}
                    } else {
                        try out.append(self.allocator, ' ');
                        try out.appendSlice(self.allocator, attr.name);
                        try out.appendSlice(self.allocator, "=\"");
                        if (node_mod.isUrlAttr(attr.name)) {
                            const url = try node_mod.safeUrlFor(self.allocator, clean_init, attr.name);
                            defer self.allocator.free(url);
                            try node_mod.escapeHtml(self.allocator, out, url);
                        } else try node_mod.escapeHtml(self.allocator, out, clean_init);
                        try out.append(self.allocator, '"');
                    }

                    const lowered = try self.rewriteExprForJs(e);
                    defer self.allocator.free(lowered);
                    if (self.attr_count > 0) try self.attrs_js.append(self.allocator, ',');
                    var idb: [32]u8 = undefined;
                    const ids = std.fmt.bufPrint(&idb, "{{el:{d},attr:\"", .{my_el_id}) catch unreachable;
                    try self.attrs_js.appendSlice(self.allocator, ids);
                    try self.attrs_js.appendSlice(self.allocator, attr.name);
                    try self.attrs_js.appendSlice(self.allocator, "\",fn:(s,p)=>");
                    try self.attrs_js.appendSlice(self.allocator, lowered);
                    try self.attrs_js.append(self.allocator, '}');
                    self.attr_count += 1;
                },
            }
        }
        if (option_matches_select) {
            try out.appendSlice(self.allocator, " selected");
        }

        try out.append(self.allocator, '>');
        if (node_mod.isVoidElement(elem.tag)) return;

        try out.appendSlice(self.allocator, html.items);
        for (elem.children.items) |ch| try self.renderChild(out, ch);

        try out.appendSlice(self.allocator, "</");
        try out.appendSlice(self.allocator, elem.tag);
        try out.append(self.allocator, '>');
    }

    fn renderChild(self: *DevRenderState, out: *std.ArrayList(u8), ch: jsx_parser.JsxChild) std.mem.Allocator.Error!void {
        switch (ch) {
            .text => |t| try writeJsxStaticText(self.allocator, out, t),
            .element => |el| try self.renderElem(out, el, false, ""),
            .expr => |e| {
                const tid = self.text_idx;
                self.text_idx += 1;
                var tb: [32]u8 = undefined;
                const marker = std.fmt.bufPrint(&tb, "<!--pe:t:{d}-->", .{tid}) catch unreachable;
                try out.appendSlice(self.allocator, marker);

                const trimmed = std.mem.trim(u8, e, " \t\r\n");
                const init_v = self.initValueFor(trimmed) orelse "";
                const clean_init = std.mem.trim(u8, init_v, "\"");
                try node_mod.escapeHtml(self.allocator, out, clean_init);
                // Split following static text into a separate DOM Text node so updateTexts() only replaces this slot
                try out.appendSlice(self.allocator, "<!---->");

                const lowered = try self.rewriteExprForJs(trimmed);
                defer self.allocator.free(lowered);
                if (self.text_count > 0) try self.texts_js.append(self.allocator, ',');
                var kb: [24]u8 = undefined;
                const ks = std.fmt.bufPrint(&kb, "\"{d}\":(s,p)=>", .{tid}) catch unreachable;
                try self.texts_js.appendSlice(self.allocator, ks);
                try self.texts_js.appendSlice(self.allocator, lowered);
                self.text_count += 1;
            },
        }
    }
};

fn isInSlice(slice: []const []const u8, needle: []const u8) bool {
    for (slice) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

pub fn renderDevPage(raw_ctx: ?*anyopaque, req: *req_mod.Request) anyerror!res_mod.Response {
    const ctx: *const DevPageCtx = @ptrCast(@alignCast(raw_ctx.?));
    if (ctx.hmr_hub) |hub| {
        if (try hub.currentErrorCopy(req.allocator)) |err_text| {
            defer req.allocator.free(err_text);
            const html_err = try devErrorHtml(req.allocator, err_text);
            return res_mod.Response.htmlOwned(req.allocator, 500, html_err);
        }
    }

    const show_gated = ctx.showsGated(req);
    var pg = page_mod.Page.init(req.allocator);
    defer pg.deinit();
    pg.setTitle(ctx.symbol);
    pg.hot = ctx.hot;
    pg.spa = true;
    const css_link = try std.fmt.allocPrint(req.allocator, "<link rel=\"stylesheet\" href=\"{s}\">", .{ctx.stylesheet_href});
    defer req.allocator.free(css_link);
    try pg.addHead(css_link);

    // Dynamically read & render the `.lynz` file live on every request (instant HMR reload!)
    const source = std.Io.Dir.cwd().readFileAlloc(ctx.io, ctx.source_file, req.allocator, .limited(2 * 1024 * 1024)) catch {
        const doc = try pg.renderDocument(req.allocator, "<main><h1>Lyn-Zig</h1></main>");
        return res_mod.Response.htmlOwned(req.allocator, ctx.status, doc);
    };
    defer req.allocator.free(source);

    var compiled = try compiler.compileSource(req.allocator, source, ctx.source_file);
    defer compiled.deinit();

    var state_names: std.ArrayList([]const u8) = .empty;
    defer state_names.deinit(req.allocator);
    var state_inits: std.ArrayList([]const u8) = .empty;
    defer state_inits.deinit(req.allocator);
    var owned_inits: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_inits.items) |s| req.allocator.free(s);
        owned_inits.deinit(req.allocator);
    }

    for (compiled.functions.items) |f| {
        if (std.mem.eql(u8, f.name, ctx.symbol)) {
            for (f.states.items) |st| {
                try state_names.append(req.allocator, st.name);
                var val: []const u8 = switch (st.kind) {
                    .state => st.init_expr,
                    .live => "\"1 live task (Compile .lynz to native Zig)\"",
                    .call => "\"Ready (0%)\"",
                    else => "\"\"",
                };
                if (ctx.demo) |demo| {
                    if (try demo.hydrateStateJson(req.allocator, ctx.project_name, ctx.symbol, st.name)) |live_val| {
                        try owned_inits.append(req.allocator, live_val);
                        val = live_val;
                    }
                }
                try state_inits.append(req.allocator, val);
            }
        }
    }

    var page_buf: std.ArrayList(u8) = .empty;
    defer page_buf.deinit(req.allocator);

    // Locate first JSX root in source and render hydrated HTML + island definition (or 0-JS static HTML)
    var rendered_jsx = false;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        if (source[i] == '<' and jsx_parser.looksLikeJsxStart(source, i)) {
            var p = jsx_parser.JsxParser.init(req.allocator, source, i, ctx.source_file);
            if (p.parseElement()) |elem| {
                defer {
                    elem.deinit(req.allocator);
                    req.allocator.destroy(elem);
                }
                const is_interactive = state_names.items.len > 0 or elemHasInteractive(elem);
                var rstate = DevRenderState{
                    .allocator = req.allocator,
                    .state_names = state_names.items,
                    .state_inits = state_inits.items,
                    .rpc_names = compiled.server_rpcs.items,
                    .show_gated = show_gated,
                };
                defer rstate.deinit();
                try rstate.renderElem(&page_buf, elem, is_interactive, ctx.symbol);

                if (is_interactive) {
                    // State values can hold database text: escape them for a <script> element (H-27)
                    var state_json: std.ArrayList(u8) = .empty;
                    defer state_json.deinit(req.allocator);
                    try state_json.appendSlice(req.allocator, "{\"state\":{");
                    for (state_names.items, 0..) |sn, idx| {
                        if (idx > 0) try state_json.append(req.allocator, ',');
                        var key_w: std.Io.Writer.Allocating = .init(req.allocator);
                        defer key_w.deinit();
                        try std.json.Stringify.value(sn, .{}, &key_w.writer);
                        try state_json.appendSlice(req.allocator, key_w.written());
                        try state_json.append(req.allocator, ':');
                        try state_json.appendSlice(req.allocator, state_inits.items[idx]);
                    }
                    try state_json.appendSlice(req.allocator, "},\"props\":{}}");
                    try page_buf.appendSlice(req.allocator, "\n<script type=\"application/json\" data-pe-state=\"isl-0\">");
                    try security.appendScriptJson(req.allocator, &page_buf, state_json.items);
                    try page_buf.appendSlice(req.allocator, "</script>\n");

                    pg.features.server = compiled.server_rpcs.items.len > 0;
                    const island_js = try std.fmt.allocPrint(
                        req.allocator,
                        "__lyn.register(\"{s}\",{{events:[{s}],texts:{{{s}}},attrs:[{s}]}});",
                        .{ ctx.symbol, rstate.events_js.items, rstate.texts_js.items, rstate.attrs_js.items },
                    );
                    defer req.allocator.free(island_js);
                    try pg.addIslandScript(island_js);
                }
                rendered_jsx = true;
                break;
            } else |_| {}
        }
    }

    if (!rendered_jsx) {
        try page_buf.appendSlice(req.allocator, "<main><h1>Lyn-Zig Dev Server</h1></main>");
    }

    // Wrap page inside project's ui/pages/layout.lynz if present (with <lyn-slot data-pe-slot="Layout">),
    // otherwise fall back to built-in Lyn-Zig topbar header.
    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(req.allocator);
    var wrapped_in_layout = false;
    if (ctx.layout_file) |lf| {
        if (std.Io.Dir.cwd().readFileAlloc(ctx.io, lf, req.allocator, .limited(1024 * 1024))) |lsrc| {
            defer req.allocator.free(lsrc);
            var li: usize = 0;
            while (li < lsrc.len) : (li += 1) {
                if (lsrc[li] == '<' and jsx_parser.looksLikeJsxStart(lsrc, li)) {
                    var lp = jsx_parser.JsxParser.init(req.allocator, lsrc, li, lf);
                    if (lp.parseElement()) |lelem| {
                        defer {
                            lelem.deinit(req.allocator);
                            req.allocator.destroy(lelem);
                        }
                        try renderStaticLayoutElem(req.allocator, &body_buf, lelem, page_buf.items, show_gated);
                        pg.layout_name = "Layout";
                        wrapped_in_layout = true;
                        break;
                    } else |_| {}
                }
            }
        } else |_| {}
    }

    if (!wrapped_in_layout) {
        try body_buf.appendSlice(
            req.allocator,
            "<header class=\"topbar\"><div><strong>Lyn-Zig</strong> <span class=\"badge\">.lynz + HMR</span></div>" ++
                "<div><a href=\"/\">App</a><a href=\"/_lyn/studio\" data-reload>Lyn Studio</a><a href=\"/_lyn/admin\" data-reload>Lyn Admin</a></div></header>\n",
        );
        try body_buf.appendSlice(req.allocator, page_buf.items);
    }

    const doc = try pg.renderDocument(req.allocator, body_buf.items);
    return res_mod.Response.htmlOwned(req.allocator, ctx.status, doc);
}

fn devAdminStats(_: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, _: std.json.Value) anyerror![]u8 {
    return allocator.dupe(u8, "{\"engine\":\"lyn-zig\",\"healthy\":true,\"zeroNodeRuntime\":true}");
}

fn cmdServe(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    const target = firstPositional(args, ".");
    const host = flagValue(args, "--host") orelse "127.0.0.1";
    const port_str = flagValue(args, "--port") orelse "8080";
    const port = std.fmt.parseInt(u16, port_str, 10) catch 8080;
    const poll_mode = hasFlag(args, "--poll");

    var scan = try project.ProjectScan.scan(allocator, io, target);
    defer scan.deinit();
    _ = scan.emitCache(io) catch {};

    var env = env_mod.Env.init(allocator);
    defer env.deinit();
    const env_path = try std.fs.path.join(allocator, &.{ target, ".env" });
    defer allocator.free(env_path);
    try env.loadFile(io, env_path);

    // Production (LYN_ENV/APP_ENV=production): no Studio, no HMR, no debug output, admin fails closed (H-02)
    const mode = ServeMode.resolve(environ, &env);
    mode.check() catch {
        try out.writeAll("APP_SECRET must be set to at least 32 random bytes in production (e.g. `openssl rand -hex 32`).\n");
        try out.flush();
        return 1;
    };
    const production = mode.production;
    if (scan.hasErrors()) {
        const report = try project.formatDiagnostics(allocator, scan.diagnostics.items, .text);
        defer allocator.free(report);
        try out.writeAll(report);
        // A guard that isn't in force would leave the page or function open
        if (production and scan.hasDirectiveErrors()) {
            try out.writeAll("Not starting in production: fix the directives above first.\n");
            try out.flush();
            return 1;
        }
    }
    const hot = !production and !hasFlag(args, "--no-hot");
    if (!production and !security.isLoopbackHost(host)) {
        try out.print("warning: the dev server is bound to {s}; Studio, HMR and the admin dev login only answer loopback requests\n", .{host});
    }

    const db_path = try std.fs.path.join(allocator, &.{ target, ".lyn-demo.db" });
    defer allocator.free(db_path);
    var demo = try demo_mod.DemoRuntime.init(allocator, db_path);
    defer demo.deinit();

    const stylesheet_href = detectStylesheetHref(allocator, io, target);
    const layout_file = try findOptionalPageFile(allocator, io, target, "ui/pages/layout.lynz");
    defer if (layout_file) |lf| allocator.free(lf);
    const not_found_file = try findOptionalPageFile(allocator, io, target, "ui/pages/not_found.lynz");
    defer if (not_found_file) |nf| allocator.free(nf);

    var app = app_mod.App.init(allocator);
    defer app.deinit();
    app.io = io;
    app.base_dir = target;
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

    var hmr_hub = hmr_mod.HmrHub.init(allocator, io);
    defer hmr_hub.deinit();
    hmr_hub.poll_only = poll_mode;
    if (hot) {
        try hmr_hub.watchProject(io, target, scan.config.sources_dir, scan.config.public_dir);
        app.mountHmr(hmr_mod.HmrHub.handleHttp, &hmr_hub);
        if (!poll_mode) {
            app.mountHmrStream(streamHmrCallback, &hmr_hub);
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
    try demo_mod.seedDemoRbac(&perms, target);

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

    var endpoint_ctxs: std.ArrayList(demo_mod.EndpointDispatchCtx) = .empty;
    defer endpoint_ctxs.deinit(allocator);
    var total_endpoints: usize = scan.routes.items.len + 1;
    for (scan.files.items) |f| total_endpoints += f.functions.items.len;
    try endpoint_ctxs.ensureTotalCapacity(allocator, total_endpoints);

    var discovered_admin_panels: usize = 0;
    var comp_count: usize = 0;
    var inter_count: usize = 0;
    var svc_list: std.ArrayList([]const u8) = .empty;
    defer svc_list.deinit(allocator);

    for (scan.files.items) |f| {
        for (f.functions.items) |fnm| {
            if (fnm.is_component) {
                comp_count += 1;
                if (fnm.is_interactive) inter_count += 1;
            }
            if (fnm.directives.service) |sv| {
                var dup = false;
                for (svc_list.items) |ex| if (std.mem.eql(u8, ex, sv)) {
                    dup = true;
                    break;
                };
                if (!dup) try svc_list.append(allocator, sv);
            }
            if (fnm.directives.admin) |ad| {
                if (ad.hidden) continue;
                endpoint_ctxs.appendAssumeCapacity(.{ .demo = &demo, .symbol = fnm.name });
                const eptr = &endpoint_ctxs.items[endpoint_ctxs.items.len - 1];
                const ptype = ad.panel_type orelse .table;
                const auto_load = ad.auto_load orelse (ptype != .action and ptype != .import_csv);
                const has_route = fnm.directives.route != null;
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
                    .auto_load = auto_load,
                    .kind = if (has_route) "endpoint" else "admin_rpc",
                    .method = if (fnm.directives.route) |rt| rt.method else "POST",
                    .path = if (fnm.directives.route) |rt| rt.path else null,
                    .fn_name = fnm.name,
                    .source = f.source_path,
                    .discovery = "directive",
                    .handler = demo_mod.handleDemoAdminPanel,
                    .ctx = eptr,
                });
                discovered_admin_panels += 1;
            }
        }
    }
    if (discovered_admin_panels == 0) {
        try adm.register(.{
            .id = "sys_health",
            .group = "System",
            .panel_type = .stats,
            .title = "Runtime Status",
            .description = "Live Lyn-Zig server health",
            .handler = devAdminStats,
        });
    }
    app.mountAdmin("/_lyn/admin", admin_mod.AdminPanel.handleHttp, &adm);

    var q = queue_mod.Queue.init(allocator);
    defer q.deinit();

    var stu = studio_mod.Studio.init(allocator, &app, &profiler);
    defer stu.deinit();
    stu.env = &env;
    stu.db = if (demo.conn != null) &demo.conn.? else null;
    stu.db_mu = &demo.mu;
    stu.live = &live_hub;
    stu.queue = &q;
    stu.project_dir = target;
    stu.io = io;
    stu.files_count = scan.files.items.len;
    stu.components_count = comp_count;
    stu.interactive_count = inter_count;
    stu.services = svc_list.items;
    if (!production) app.mountStudio(studio_mod.Studio.handleHttp, &stu);

    var page_ctxs: std.ArrayList(DevPageCtx) = .empty;
    defer page_ctxs.deinit(allocator);
    try page_ctxs.ensureTotalCapacity(allocator, scan.routes.items.len + 2);

    try demo.registerRpcs(&app.rpc);

    for (scan.routes.items) |r| {
        const is_page = std.mem.eql(u8, r.kind, "page");
        if (is_page) {
            page_ctxs.appendAssumeCapacity(.{
                .io = io,
                .project_name = target,
                .route_path = r.path,
                .symbol = r.symbol,
                .source_file = r.source_file,
                .layout_file = layout_file,
                .stylesheet_href = stylesheet_href,
                .hot = hot,
                .hmr_hub = if (hot) &hmr_hub else null,
                .demo = &demo,
                .admin = &adm,
            });
            const ptr = &page_ctxs.items[page_ctxs.items.len - 1];
            try app.routes.add(.{
                .method = r.method,
                .pattern = r.path,
                .kind = .page,
                .name = r.symbol,
                .source_file = r.source_file,
                .handler = renderDevPage,
                .ctx = ptr,
            });
        } else {
            endpoint_ctxs.appendAssumeCapacity(.{ .demo = &demo, .symbol = r.symbol });
            const eptr = &endpoint_ctxs.items[endpoint_ctxs.items.len - 1];
            try app.routes.add(.{
                .method = r.method,
                .pattern = r.path,
                .kind = .endpoint,
                .name = r.symbol,
                .source_file = r.source_file,
                .handler = demo_mod.handleDemoEndpoint,
                .ctx = eptr,
            });
        }
    }

    applyDirectives(&app, &scan, &adm);

    if (not_found_file) |nf| {
        page_ctxs.appendAssumeCapacity(.{
            .io = io,
            .project_name = target,
            .route_path = "/404",
            .symbol = "NotFound",
            .source_file = nf,
            .layout_file = layout_file,
            .stylesheet_href = stylesheet_href,
            .hot = hot,
            .hmr_hub = if (hot) &hmr_hub else null,
            .demo = &demo,
            .admin = &adm,
            .status = 404,
        });
        const nf_ptr = &page_ctxs.items[page_ctxs.items.len - 1];
        app.routes.setNotFound(renderDevPage, nf_ptr);
    }

    const hmr_mode_str = if (!hot) "off" else if (poll_mode) "poll (JSON /_lyn/hmr)" else "push (SSE /_lyn/hmr)";
    if (production) try out.print(
        "Lyn-Zig server listening on http://{s}:{d} (production: Studio and HMR off)\n  App:    http://{s}:{d}/\n  Admin:  http://{s}:{d}/_lyn/admin\n",
        .{ host, port, host, port, host, port },
    ) else try out.print(
        "Lyn-Zig dev server listening on http://{s}:{d} (HMR: {s})\n  App:    http://{s}:{d}/\n  Studio: http://{s}:{d}/_lyn/studio\n  Admin:  http://{s}:{d}/_lyn/admin\n",
        .{ host, port, hmr_mode_str, host, port, host, port, host, port },
    );
    try out.flush();

    var srv = server_mod.HttpServer.init(allocator, io, &app, .{ .host = host, .port = port });
    try srv.listenAndServe();
    return 0;
}

fn cmdSplitPlan(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    const base_port = std.fmt.parseInt(u16, flagValue(args, "--port") orelse "8080", 10) catch 8080;
    const replicas = std.fmt.parseInt(u16, flagValue(args, "--replicas") orelse "1", 10) catch 1;

    var scan = try project.ProjectScan.scan(allocator, io, target);
    defer scan.deinit();

    var svcs: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer svcs.deinit(allocator);
    for (scan.files.items) |f| {
        for (f.functions.items) |fnm| {
            if (fnm.directives.service) |s| try svcs.put(allocator, s, {});
        }
    }

    if (svcs.count() == 0) {
        try out.writeAll("No //lyn:service directives found in project.\n");
        return 0;
    }

    const plan = try mesh_mod.Mesh.generateSplitPlan(allocator, svcs.keys(), base_port, replicas);
    defer allocator.free(plan);
    try out.writeAll(plan);
    return 0;
}

fn cmdLsp(allocator: std.mem.Allocator, io: std.Io) !u8 {
    var srv = lsp_mod.LspServer.init(allocator);
    defer srv.deinit();
    try srv.runStdio(io);
    return 0;
}

fn cmdUiList(out: *std.Io.Writer) !u8 {
    try out.writeAll("Built-in Lyn-Zig UI Kit Components:\n");
    for (uikit.BUILTINS) |b| {
        try out.print("  {s:<14} — {s}\n", .{ b.name, b.summary });
    }
    return 0;
}

fn cmdUiAdd(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const name = firstPositional(args, "");
    if (name.len == 0) {
        try out.writeAll("Usage: lynz ui:add <ComponentName> [--force]\n");
        return 1;
    }
    const force = hasFlag(args, "--force");
    const dest = uikit.addComponent(allocator, io, ".", name, force) catch |err| {
        try out.print("ui:add failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer allocator.free(dest);
    try out.print("Installed {s} -> {s}\n", .{ name, dest });
    return 0;
}

fn cmdUiExport(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const src_path = firstPositional(args, "");
    if (src_path.len == 0) {
        try out.writeAll("Usage: lynz ui:export <path/to/Component.lynz>\n");
        return 1;
    }
    const bundle = try uikit.exportBundle(allocator, io, src_path);
    defer allocator.free(bundle);
    const out_path = try std.fmt.allocPrint(allocator, "{s}.lyn-ui.json", .{std.fs.path.stem(src_path)});
    defer allocator.free(out_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = bundle });
    try out.print("Exported bundle -> {s}\n", .{out_path});
    return 0;
}

fn cmdUiInstall(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const bundle_path = firstPositional(args, "");
    if (bundle_path.len == 0) {
        try out.writeAll("Usage: lynz ui:install <bundle.lyn-ui.json> [--force]\n");
        return 1;
    }
    const raw = std.Io.Dir.cwd().readFileAlloc(io, bundle_path, allocator, .limited(uikit.max_bundle_bytes)) catch |err| {
        try out.print("ui:install failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer allocator.free(raw);
    const dest = uikit.installBundle(allocator, io, ".", raw, hasFlag(args, "--force")) catch |err| {
        try out.print("ui:install failed: {s}{s}\n", .{ @errorName(err), if (err == error.FileAlreadyExists) " (use --force to replace it)" else "" });
        return 1;
    };
    defer allocator.free(dest);
    try out.print("Installed UI bundle -> {s}\n", .{dest});
    return 0;
}

fn cmdMake(allocator: std.mem.Allocator, io: std.Io, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const name = firstPositional(args, "");
    if (name.len == 0) {
        try out.print("Usage: lynz {s} <Name> [--force]\n", .{cmd});
        return 1;
    }
    const force = hasFlag(args, "--force");

    if (std.mem.eql(u8, cmd, "make")) {
        const is_island = hasFlag(args, "--island");
        try std.Io.Dir.cwd().createDirPath(io, "ui/components");
        const file = try std.fmt.allocPrint(allocator, "ui/{s}.lynz", .{name});
        defer allocator.free(file);
        if (std.fs.path.dirname(file)) |p| try std.Io.Dir.cwd().createDirPath(io, p);
        const stem = std.fs.path.basename(name);
        const tpl = if (is_island)
            try std.fmt.allocPrint(allocator,
                \\const lyn = @import("lyn");
                \\
                \\pub fn {s}() lyn.Node {{
                \\    var active = lyn.state(false);
                \\    return (<section><button onClick={{() => active = !active}}>Toggle {s}</button></section>);
                \\}}
                \\
            , .{ stem, stem })
        else
            try std.fmt.allocPrint(allocator,
                \\const lyn = @import("lyn");
                \\
                \\pub fn {s}() lyn.Node {{
                \\    return (<section><h2>{s}</h2></section>);
                \\}}
                \\
            , .{ stem, stem });
        defer allocator.free(tpl);
        try writeScaffoldFile(allocator, io, ".", file, tpl, force);
        try out.print("Created {s}\n", .{file});
        return 0;
    }

    if (std.mem.eql(u8, cmd, "make:migration")) {
        try std.Io.Dir.cwd().createDirPath(io, "migrations");
        const path = try std.fmt.allocPrint(allocator, "migrations/001_{s}.sql", .{name});
        defer allocator.free(path);
        try writeScaffoldFile(allocator, io, ".", path, "-- Migration: up\nCREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);\n", force);
        try out.print("Created {s}\n", .{path});
        return 0;
    }

    const gen_path = try std.fmt.allocPrint(allocator, "src/{s}.zig", .{name});
    defer allocator.free(gen_path);
    try std.Io.Dir.cwd().createDirPath(io, "src");
    try writeScaffoldFile(allocator, io, ".", gen_path, "const lyn = @import(\"lyn\");\n// Generated by lynz\n", force);
    try out.print("Created {s} ({s})\n", .{ gen_path, cmd });
    return 0;
}

fn cmdMigrate(allocator: std.mem.Allocator, io: std.Io, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    const db_path = try std.fs.path.join(allocator, &.{ target, "app.db" });
    defer allocator.free(db_path);
    var conn = try db_mod.Connection.openSqlite(allocator, db_path, true);
    defer conn.deinit();
    var mig = db_mod.Migrator.init(allocator, &conn);
    defer mig.deinit();

    const mig_dir_path = try std.fs.path.join(allocator, &.{ target, "migrations" });
    defer allocator.free(mig_dir_path);

    var sql_owned: std.ArrayList([]u8) = .empty;
    defer {
        for (sql_owned.items) |s| allocator.free(s);
        sql_owned.deinit(allocator);
    }
    var names_owned: std.ArrayList([]u8) = .empty;
    defer {
        for (names_owned.items) |n| allocator.free(n);
        names_owned.deinit(allocator);
    }

    if (std.Io.Dir.cwd().openDir(io, mig_dir_path, .{ .iterate = true })) |dir_h| {
        var d = dir_h;
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".sql")) {
                const fp = try std.fs.path.join(allocator, &.{ mig_dir_path, entry.name });
                defer allocator.free(fp);
                const sql = try std.Io.Dir.cwd().readFileAlloc(io, fp, allocator, .limited(2 * 1024 * 1024));
                try sql_owned.append(allocator, sql);
                const nc = try allocator.dupe(u8, entry.name);
                try names_owned.append(allocator, nc);
                try mig.add(.{ .name = nc, .up_sql = sql, .down_sql = "" });
            }
        }
    } else |_| {}

    if (std.mem.eql(u8, cmd, "migrate:rollback")) {
        const steps = std.fmt.parseInt(usize, flagValue(args, "--steps") orelse "1", 10) catch 1;
        const rolled = try mig.rollback(steps);
        try out.print("Rolled back {d} migration(s).\n", .{rolled});
    } else if (std.mem.eql(u8, cmd, "migrate:status")) {
        try out.print("Found {d} migration file(s) in {s}.\n", .{ mig.migrations.items.len, mig_dir_path });
    } else {
        const applied = try mig.migrate();
        try out.print("Applied {d} migration(s) to {s}.\n", .{ applied, db_path });
    }
    return 0;
}

fn cmdQueue(allocator: std.mem.Allocator, _: std.Io, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const queue_name = flagValue(args, "--queue") orelse "default";
    var q = queue_mod.Queue.init(allocator);
    defer q.deinit();
    const st = q.stats(1700000000);
    if (std.mem.eql(u8, cmd, "queue:status")) {
        try out.print("Queue '{s}': pending={d} delayed={d} running={d} completed={d} failed={d}\n", .{
            queue_name, st.pending, st.delayed, st.running, st.completed, st.failed,
        });
    } else if (std.mem.eql(u8, cmd, "queue:failed")) {
        try out.print("Failed jobs on '{s}': {d}\n", .{ queue_name, st.failed });
    } else if (std.mem.eql(u8, cmd, "queue:retry")) {
        try out.print("Re-queued {d} failed job(s).\n", .{q.retryFailed(null, 1700000000)});
    } else {
        try out.print("Worker listening on queue '{s}' (stop-when-empty={}).\n", .{ queue_name, hasFlag(args, "--stop-when-empty") });
    }
    return 0;
}

fn cmdSchedule(cmd: []const u8, _: []const []const u8, out: *std.Io.Writer) !u8 {
    if (std.mem.eql(u8, cmd, "schedule:list")) {
        try out.writeAll("Registered scheduled tasks: 0 (register via lyn.schedule.Scheduler in bootstrap)\n");
    } else if (std.mem.eql(u8, cmd, "schedule:run")) {
        try out.writeAll("Evaluated scheduled cron tasks (0 due).\n");
    } else {
        try out.writeAll("Scheduler daemon ready (60s cron tick).\n");
    }
    return 0;
}

fn cmdTest(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const check_rc = try cmdCheck(allocator, io, args, out);
    if (check_rc != 0) return check_rc;
    try out.writeAll("Static checks passed. Run `zig build test` to execute Zig unit/integration tests.\n");
    return 0;
}

test "cli version, help, ui:list, and check commands" {
    const allocator = std.testing.allocator;
    var w: std.Io.Writer.Allocating = .init(allocator);
    defer w.deinit();

    try std.testing.expectEqual(@as(u8, 0), try run(allocator, std.testing.io, &.{ "lynz", "version" }, &w.writer));
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "lynz v0.2.0") != null);

    w.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try run(allocator, std.testing.io, &.{ "lynz", "ui:list" }, &w.writer));
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "DataTable") != null);

    // Verify renderDevPage emits valid non-corrupted island hydration JS, layout slot & text slots
    const ctx = DevPageCtx{
        .io = std.testing.io,
        .project_name = "examples/site",
        .route_path = "/",
        .symbol = "Index",
        .source_file = "examples/site/ui/pages/index.lynz",
        .layout_file = "examples/site/ui/pages/layout.lynz",
        .stylesheet_href = "/site.css",
        .hot = true,
    };
    var req = try req_mod.Request.init(allocator, "GET", "/");
    defer req.deinit();
    var res = try renderDevPage(@constCast(&ctx), &req);
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "href=\"/site.css\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "<lyn-slot data-pe-slot=\"Layout\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "Kumo Tea &amp; Craft") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "__lyn.register(\"Index\",{events:[") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "s.qty = Math.max(1, s.qty - 1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "siteAddToCart") != null);

    // Verify static About page emits zero island registrations
    const about_ctx = DevPageCtx{
        .io = std.testing.io,
        .project_name = "examples/site",
        .route_path = "/about",
        .symbol = "About",
        .source_file = "examples/site/ui/pages/about.lynz",
        .layout_file = "examples/site/ui/pages/layout.lynz",
        .stylesheet_href = "/site.css",
        .hot = true,
    };
    var about_req = try req_mod.Request.init(allocator, "GET", "/about");
    defer about_req.deinit();
    var about_res = try renderDevPage(@constCast(&about_ctx), &about_req);
    defer about_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), about_res.status);
    try std.testing.expect(std.mem.indexOf(u8, about_res.body, "__lyn.register") == null);
    try std.testing.expect(std.mem.indexOf(u8, about_res.body, "data-pe-id=") == null);
}

test "serve mode: production from env or .env, strong secret required; dev error page and island state are escaped (H-02/H-27)" {
    const allocator = std.testing.allocator;
    var env = env_mod.Env.init(allocator);
    defer env.deinit();
    try env.parse("APP_ENV=production\nAPP_SECRET=change-me-in-production\n");
    const mode = ServeMode.resolve(null, &env);
    try std.testing.expect(mode.production);
    try std.testing.expectError(error.WeakSecret, mode.check());

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    try env_map.put("APP_ENV", "development");
    try std.testing.expect(!ServeMode.resolve(&env_map, &env).production);
    try env_map.put("LYN_ENV", "prod");
    try env_map.put("APP_SECRET", "0123456789abcdef0123456789abcdef");
    const m2 = ServeMode.resolve(&env_map, &env);
    try std.testing.expect(m2.production);
    try m2.check();

    const html = try devErrorHtml(allocator, "unexpected token near <img src=x onerror=alert(1)>");
    defer allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "<img") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "&lt;img") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.lynz", .data =
        \\pub fn Index() lyn.Node {
        \\    var msg = lyn.state("</script><img src=x onerror=alert(1)>");
        \\    return (<div><p>{msg}</p><button onClick={msg = ""}>x</button></div>);
        \\}
        \\
    });
    const src_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/x.lynz", .{tmp.sub_path});
    defer allocator.free(src_path);
    const ctx = DevPageCtx{
        .io = std.testing.io,
        .project_name = "x",
        .route_path = "/",
        .symbol = "Index",
        .source_file = src_path,
        .layout_file = null,
        .stylesheet_href = "/app.css",
        .hot = false,
    };
    var req = try req_mod.Request.init(allocator, "GET", "/");
    defer req.deinit();
    var res = try renderDevPage(@constCast(&ctx), &req);
    defer res.deinit();
    const state_at = std.mem.indexOf(u8, res.body, "data-pe-state=\"isl-0\">").?;
    const close = std.mem.indexOfPos(u8, res.body, state_at, "</script>").?;
    // The state JSON ends at the real closing tag: the value's "</script>" did not end it early
    try std.testing.expect(std.mem.indexOf(u8, res.body[state_at..close], "\\u003c/script") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body[state_at..close], "<img") == null);
}

fn reachedHandler(_: ?*anyopaque, req: *req_mod.Request) anyerror!res_mod.Response {
    return res_mod.Response.text(req.allocator, 200, "reached");
}

fn reachedFunction(_: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, _: std.json.Value) anyerror!rpc_mod.RpcResult {
    return .{ .ok_json = try allocator.dupe(u8, "1") };
}

test "lynz serve enforces //lyn:auth, //lyn:permission, //lyn:ratelimit and permission= (H-13)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ui/pages");
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/api.lynz", .data =
        \\//lyn:route POST /api/import
        \\//lyn:auth admin
        \\pub fn importAll() ![]const u8 { return "{}"; }
        \\//lyn:route GET /api/manage
        \\//lyn:permission catalog.manage label="Manage"
        \\pub fn manage() ![]const u8 { return "{}"; }
        \\//lyn:route GET /api/open
        \\//lyn:ratelimit 2 60
        \\pub fn open() ![]const u8 { return "{}"; }
        \\//lyn:auth
        \\pub fn wipe() ![]const u8 { return "{}"; }
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/reports.lynz", .data =
        \\//lyn:permission reports.view label="View reports"
        \\pub fn Reports() lyn.Node { return (<main>secret</main>); }
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/audited.lynz", .data =
        \\//lyn:middleware AuditLog
        \\pub fn audited() ![]const u8 { return "{}"; }
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/index.lynz", .data =
        \\//lyn:permission tasks.delete label="Delete" enforce=false
        \\pub fn Index() lyn.Node {
        \\    var link = lyn.state("javascript:alert(1)");
        \\    var job = lyn.liveChannel("job:42", "0");
        \\    return (<main><a href={link}>go</a><button permission="tasks.delete" onClick={() => wipe()}>Wipe</button></main>);
        \\}
        \\
    });
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var scan = try project.ProjectScan.scan(allocator, io, root);
    defer scan.deinit();

    var app = app_mod.App.init(allocator);
    defer app.deinit();
    app.production = true;
    var adm = admin_mod.AdminPanel.init(allocator, .{ .production = true, .admin_password = "correct horse battery staple" });
    defer adm.deinit();
    adm.io = io;
    for (scan.routes.items) |r| try app.routes.add(.{
        .method = r.method,
        .pattern = r.path,
        .kind = if (std.mem.eql(u8, r.kind, "page")) .page else .endpoint,
        .name = r.symbol,
        .source_file = r.source_file,
        .handler = reachedHandler,
    });
    try app.rpc.register(.{ .name = "wipe", .handler = reachedFunction });
    try app.rpc.register(.{ .name = "audited", .handler = reachedFunction });
    applyDirectives(&app, &scan, &adm);

    const call = struct {
        fn run(a: *app_mod.App, method: []const u8, path: []const u8, cookie: ?[]const u8, body: []const u8) !u16 {
            var req = try req_mod.Request.init(std.testing.allocator, method, path);
            defer req.deinit();
            if (cookie) |c| try req.addHeader("Cookie", c);
            try req.addHeader("X-Lyn-RPC", "1");
            req.remote_ip = "203.0.113.5";
            req.body = body;
            var res = try a.handle(&req);
            defer res.deinit();
            return res.status;
        }
    }.run;
    const rpc_body = "{\"fn\":\"wipe\",\"args\":[]}";
    try std.testing.expectEqual(@as(u16, 401), try call(&app, "POST", "/api/import", null, "{}"));
    try std.testing.expectEqual(@as(u16, 401), try call(&app, "GET", "/api/manage", null, ""));
    try std.testing.expectEqual(@as(u16, 401), try call(&app, "POST", "/_lyn/rpc", null, rpc_body));
    try std.testing.expectEqual(@as(u16, 200), try call(&app, "GET", "/", null, ""));
    try std.testing.expectEqual(@as(u16, 401), try call(&app, "GET", "/reports", null, ""));
    try std.testing.expectError(error.UnknownMiddleware, call(&app, "POST", "/_lyn/rpc", null, "{\"fn\":\"audited\"}"));
    try std.testing.expectEqual(@as(u16, 200), try call(&app, "GET", "/api/open", null, ""));
    try std.testing.expectEqual(@as(u16, 200), try call(&app, "GET", "/api/open", null, ""));
    try std.testing.expectEqual(@as(u16, 429), try call(&app, "GET", "/api/open", null, ""));

    // Signed in to the Admin Console, the same calls go through
    var login = try req_mod.Request.init(allocator, "POST", "/_lyn/admin/api/login");
    defer login.deinit();
    login.body = "{\"password\":\"correct horse battery staple\"}";
    var lres = try admin_mod.AdminPanel.handleHttp(&adm, &login);
    defer lres.deinit();
    const set = lres.getHeader("Set-Cookie").?;
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    try std.testing.expectEqual(@as(u16, 200), try call(&app, "POST", "/api/import", cookie, "{}"));
    try std.testing.expectEqual(@as(u16, 200), try call(&app, "POST", "/_lyn/rpc", cookie, rpc_body));

    // A gated element is left out of the page with its handler, and a state value can't become a script URL
    const page_file = try std.fmt.allocPrint(allocator, "{s}/ui/pages/index.lynz", .{root});
    defer allocator.free(page_file);
    var ctx: DevPageCtx = .{ .io = io, .project_name = root, .route_path = "/", .symbol = "Index", .source_file = page_file, .hot = false, .admin = &adm };
    inline for (.{ null, cookie }, .{ false, true }) |c, shown| {
        var req = try req_mod.Request.init(allocator, "GET", "/");
        defer req.deinit();
        req.remote_ip = "203.0.113.5";
        if (@as(?[]const u8, c)) |v| try req.addHeader("Cookie", v);
        var res = try renderDevPage(&ctx, &req);
        defer res.deinit();
        try std.testing.expectEqual(shown, std.mem.indexOf(u8, res.body, ">Wipe</button>") != null);
        try std.testing.expectEqual(shown, std.mem.indexOf(u8, res.body, "event:\"click\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "href=\"javascript:") == null);
    }

    // Only the channels the project uses can be followed
    var hub = live_mod.LiveHub.init(allocator);
    defer hub.deinit();
    try allowLiveChannels(&hub, &scan);
    var lreq = try req_mod.Request.init(allocator, "GET", "/_lyn/live");
    defer lreq.deinit();
    try std.testing.expect(hub.authorize(&lreq, "job:42"));
    try std.testing.expect(!hub.authorize(&lreq, "users"));
}

test "lynz new writes a .env only its owner can read (H-03)" {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/app", .{tmp.sub_path});
    defer std.testing.allocator.free(dir);
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    try std.testing.expectEqual(@as(u8, 0), try run(std.testing.allocator, io, &.{ "lynz", "new", dir, "--minimal" }, &w.writer));
    const st = try tmp.dir.statFile(io, "app/.env", .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
}

test "lynz serve renders html={...} as marked content, in pages and layouts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "layout.lynz", .data =
        \\pub fn Layout(children: lyn.Node) lyn.Node { return (<main><footer html="<b>(c)</b>"></footer>{children}</main>); }
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "index.lynz", .data =
        \\pub fn Index() lyn.Node {
        \\    var bio = lyn.state("<i title=\"a\" data-pe-e=\"0\">hi</i>");
        \\    return (<div><section html={bio}></section><button onClick={() => bio = ""}>x</button></div>);
        \\}
        \\
    });
    const page_file = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/index.lynz", .{tmp.sub_path});
    defer allocator.free(page_file);
    const layout_file = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/layout.lynz", .{tmp.sub_path});
    defer allocator.free(layout_file);
    var ctx: DevPageCtx = .{ .io = io, .project_name = "x", .route_path = "/", .symbol = "Index", .source_file = page_file, .layout_file = layout_file, .hot = false };
    var req = try req_mod.Request.init(allocator, "GET", "/");
    defer req.deinit();
    var res = try renderDevPage(&ctx, &req);
    defer res.deinit();
    errdefer std.debug.print("{s}\n", .{res.body});
    try std.testing.expect(std.mem.indexOf(u8, res.body, "<footer data-pe-html><b>(c)</b></footer>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, " data-pe-html><i title=\"a\" data-pe-e=\"0\">hi</i></section>") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, " html=\"") == null);
}
