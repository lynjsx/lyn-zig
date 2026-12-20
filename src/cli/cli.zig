//! Full-featured `lynz` Command Line Interface.
//! Commands: new, serve, check, list, compile, build, test, migrate*, queue:*, schedule:*,
//! split:plan, lsp, make*, ui:*, cache, clear, version, help.
const std = @import("std");
const build_options = @import("lyn_build_options");
const compiler = @import("../compiler/compiler.zig");
const jsx_parser = @import("../compiler/jsx_parser.zig");
const project = @import("../compiler/project.zig");
const codegen = @import("../compiler/codegen.zig");
const serve_mod = @import("../lynz/serve.zig");
const uikit = @import("../ui/uikit.zig");
const lsp_mod = @import("../lsp/server.zig");
const mesh_mod = @import("../service/mesh.zig");
const app_mod = @import("../http/app.zig");
const server_mod = @import("../http/server.zig");
const client_mod = @import("../http/client.zig");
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
const make_mod = @import("make.zig");
const auth_mod = @import("../auth/auth.zig");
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
    if (std.mem.eql(u8, cmd, "compile") or std.mem.eql(u8, cmd, "cache")) return cmdCompile(allocator, io, rest, out, environ);
    if (std.mem.eql(u8, cmd, "clear")) return cmdClear(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "build")) return cmdBuild(allocator, io, rest, out, environ);
    if (std.mem.eql(u8, cmd, "serve")) return cmdServe(allocator, io, rest, out, environ);
    if (std.mem.eql(u8, cmd, "split:plan")) return cmdSplitPlan(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "lsp")) return cmdLsp(allocator, io);
    if (std.mem.eql(u8, cmd, "ui:list")) return cmdUiList(out);
    if (std.mem.eql(u8, cmd, "ui:add")) return cmdUiAdd(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "ui:export")) return cmdUiExport(allocator, io, rest, out);
    if (std.mem.eql(u8, cmd, "ui:install")) return cmdUiInstall(allocator, io, rest, out);
    if (std.mem.startsWith(u8, cmd, "make:")) return make_mod.run(allocator, io, ".", cmd, rest, out);
    if (std.mem.eql(u8, cmd, "make")) return cmdMake(allocator, io, cmd, rest, out);
    if (std.mem.startsWith(u8, cmd, "migrate")) return cmdMigrate(allocator, io, cmd, rest, out, environ);
    const app_commands = [_][]const u8{ "queue:work", "queue:status", "queue:failed", "queue:retry", "queue:forget", "schedule:list", "schedule:run", "schedule:work" };
    for (app_commands) |c| if (std.mem.eql(u8, cmd, c)) return runApp(allocator, io, cmd, rest, out, environ);
    if (std.mem.eql(u8, cmd, "test")) return cmdTest(allocator, io, rest, out, environ);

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
        \\  serve [target] [--host 127.0.0.1] [--port 8080] [--poll] [--no-hot] [--work]
        \\        [--split [--replicas 1]] [--service name] [--reuse]
        \\                                                 Build the project's app, run it, rebuild on changes:
        \\                                                 Studio (/_lyn/studio) + Admin (/_lyn/admin)
        \\                                                 --reuse: fine, too, when it is already served there
        \\  check [target] [--format=text|github|json]     Static-check all .lynz files & routes
        \\  list [target] [--json]                         List pages, endpoints, components, RPCs, permissions & services
        \\  compile <file|dir> [--out-zig=...] [--app-out=...]
        \\                                                 Show the Zig a .lynz file becomes, or write the app of a project
        \\  build [target] [--out dist] [--optimize ReleaseSafe]
        \\                                                 Build the project's app into one program: <out>/app
        \\  test [target] [--filter name]                  Run the static checks and the project's tests/*.zig
        \\  migrate[:status|:rollback] [target]            Run, inspect, or roll back SQLite migrations
        \\  queue:work [target] [--queue a,b] [--threads N] [--stop-when-empty]
        \\                                                 Run the app's background jobs (in its DB_PATH database)
        \\  queue:status|failed|retry|forget [target] [id|--all]
        \\                                                 Count jobs; list, run again or delete the failed ones
        \\  schedule:work|list [target], schedule:run [target] [name]
        \\                                                 Run the app's scheduled tasks; list them; run the due ones (or one) now
        \\  split:plan [target] [--port 8080] [--replicas 1] [--json]
        \\                                                 Print microservice worker commands & LYN_SPLIT_SERVICES
        \\  lsp                                            Start built-in LSP 3.17 stdio Language Server
        \\  make <Folder/Name> [--island]                  Generate a .lynz component
        \\  make:crud <Name> [title:string done:bool ...]  Generate a migration, a model and a page that edits its rows
        \\  make:model|migration|job|mail <Name> [fields]  Generate one of them, a background job or a mail, and register it
        \\  ui:list|add|export|install                     Manage built-in & shareable .lyn-ui.json UI Kit components
        \\  cache [target] / clear [target]                Write the app into .lyn-cache/app, or delete .lyn-cache/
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

/// Flags whose value is the next word, unless it came with a `=`.
fn valueFlag(a: []const u8) bool {
    const flags = [_][]const u8{ "--host", "--port", "--replicas", "--service", "--format", "--out", "--out-zig", "--app-out", "--lyn-root", "--optimize", "--queue", "--steps", "--threads", "--filter" };
    for (flags) |f| if (std.mem.eql(u8, a, f)) return true;
    return false;
}

fn firstPositional(args: []const []const u8, default_val: []const u8) []const u8 {
    var skip_next = false;
    for (args) |a| {
        if (skip_next) {
            skip_next = false;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            skip_next = valueFlag(a);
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

    const dirs = [_][]const u8{ "ui/pages", "ui/components", "ui/api", "public", "migrations", "app", "tests", ".vscode" };
    for (dirs) |sub| {
        const p = try std.fs.path.join(allocator, &.{ dir, sub });
        defer allocator.free(p);
        try std.Io.Dir.cwd().createDirPath(io, p);
    }

    try writeScaffoldFile(allocator, io, dir, "lyn.json",
        \\{
        \\  "sources": "ui",
        \\  "bootstrap": "app/setup.zig",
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
        \\dist/
        \\*.db
        \\*.sqlite*
        \\storage/
        \\
    , force);

    // Breakpoints in handlers (docs/editors.md); an editor's files are kept, even with --force
    try writeScaffoldFile(allocator, io, dir, ".vscode/launch.json", @embedFile("vscode/launch.json"), false);
    try writeScaffoldFile(allocator, io, dir, ".vscode/tasks.json", @embedFile("vscode/tasks.json"), false);
    try writeScaffoldFile(allocator, io, dir, ".vscode/settings.json", @embedFile("vscode/settings.json"), false);

    try writeScaffoldFile(allocator, io, dir, "public/app.css",
        \\:root{--bg:#0f172a;--fg:#f8fafc;--accent:#f59e0b}
        \\body{margin:0;font:15px/1.6 ui-sans-serif,system-ui,sans-serif;background:var(--bg);color:var(--fg);padding:32px}
        \\main{max-width:780px;margin:0 auto}button{background:var(--accent);color:#0f172a;border:0;border-radius:6px;padding:8px 14px;font-weight:700;cursor:pointer}
        \\
    , force);

    try writeScaffoldFile(allocator, io, dir, "ui/pages/index.lynz",
        \\const std = @import("std");
        \\const lyn = @import("lyn");
        \\
        \\// A server function: called from the browser below, it runs here, on the server
        \\pub fn greetServer(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
        \\    return std.fmt.allocPrint(allocator, "Hello from Zig, {s}!", .{name});
        \\}
        \\
        \\//lyn:route GET /
        \\pub fn Index() lyn.Node {
        \\    var count = lyn.state(0);
        \\    var greeting = lyn.state("Not called yet");
        \\    return (
        \\        <main>
        \\            <h1>Welcome to Lyn-Zig!</h1>
        \\            <p>Count: {count}</p>
        \\            <button onClick={() => count += 1}>Increment</button>
        \\            <button onClick={() => greeting = greetServer("Zig")}>Ping Server RPC</button>
        \\            <p>Server says: {greeting}</p>
        \\        </main>
        \\    );
        \\}
        \\
    , force);

    try writeScaffoldFile(allocator, io, dir, "app/setup.zig", make_mod.setup_template, force);
    try writeScaffoldFile(allocator, io, dir, "tests/app_test.zig",
        \\const std = @import("std");
        \\const lyn = @import("lyn");
        \\
        \\// `lynz test` runs this: the whole app, with a database of its own in memory
        \\test "the home page" {
        \\    var t = try lyn.testing.start(&@import("app").spec, .{});
        \\    defer t.deinit();
        \\    var home = try t.http.get("/");
        \\    defer home.deinit();
        \\    _ = try (try home.assertOk()).assertSee("Welcome to Lyn-Zig!");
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

/// How the app runs, decided from the process environment first, then the project's `.env` (H-02).
pub const ServeMode = serve_mod.ServeMode;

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
    // Server functions the browser calls (and only those are reachable over POST /_lyn/rpc)
    if (scan.gen) |gen| for (gen.rpcs) |r| {
        try out.print("  RPC        {s} ({s})\n", .{ r.name, scan.files.items[r.file].source_path });
    };
    for (scan.files.items) |f| {
        for (f.permissions.items) |p| {
            try out.print("  PERMISSION {s} [{s}] ({s})\n", .{ p.key, p.source_kind, p.source_file });
        }
    }
    return 0;
}

fn cmdCompile(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    const target = firstPositional(args, ".");
    if (std.mem.endsWith(u8, target, ".lynz")) {
        // One file on its own: the components and server functions of other files are unknown to it
        const src = try std.Io.Dir.cwd().readFileAlloc(io, target, allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(src);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const res = try codegen.generate(arena.allocator(), &.{.{ .path = target, .rel = std.fs.path.basename(target), .src = src }});
        const diags = try project.formatDiagnostics(allocator, res.diagnostics, .text);
        defer allocator.free(diags);
        if (flagValue(args, "--out-zig")) |oz| {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = oz, .data = res.files[0].code });
        } else {
            try out.print("=== Zig ({s}) ===\n{s}\n", .{ target, res.files[0].code });
        }
        if (res.files[0].islands == 0) {
            try out.writeAll("=== Browser JS: 0 bytes (no islands) ===\n");
        } else {
            try out.print("=== {d} island(s): their browser code is the `.js` of each `lyn.lynz.IslandDef` above ===\n", .{res.files[0].islands});
        }
        try out.writeAll(diags);
        return if (res.hasErrors()) 1 else 0;
    }

    var scan = try project.ProjectScan.scan(allocator, io, target);
    defer scan.deinit();
    const diags = try project.formatDiagnostics(allocator, scan.diagnostics.items, .text);
    defer allocator.free(diags);
    try out.writeAll(diags);
    if (scan.hasErrors()) return 1;
    const lyn_root = if (flagValue(args, "--lyn-root")) |r| try allocator.dupe(u8, r) else (try findLynRoot(allocator, io, environ)) orelse return noLynRoot(out);
    defer allocator.free(lyn_root);
    const app_dir = try scan.emitApp(io, .{ .lyn_root = lyn_root, .sqlite = build_options.enable_sqlite, .out_dir = flagValue(args, "--app-out") });
    defer allocator.free(app_dir);
    try out.print("Compiled {d} .lynz file(s) into {s}/ (gen/ has the Zig of each file; `zig build` there builds the app)\n", .{ scan.files.items.len, app_dir });
    return 0;
}

fn cmdClear(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    var cfg = try project.ProjectConfig.loadOrDefault(allocator, io, target);
    defer cfg.deinit(allocator);
    const cache_path = try std.fs.path.join(allocator, &.{ target, cfg.cache_dir });
    defer allocator.free(cache_path);
    std.Io.Dir.cwd().deleteTree(io, cache_path) catch {};
    try out.print("Cleared {s}\n", .{cache_path});
    return 0;
}

/// `lynz build`: the project's app as one program (ReleaseSafe), copied to `<target>/<out>/app`.
fn cmdBuild(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    const target = firstPositional(args, ".");
    if (hasFlag(args, "--static")) {
        try out.writeAll("lynz build --static is not supported: pages are rendered per request. Build the app and run it.\n");
        return 1;
    }
    const lyn_root = (try findLynRoot(allocator, io, environ)) orelse return noLynRoot(out);
    defer allocator.free(lyn_root);
    const builder: AppBuild = .{ .allocator = allocator, .io = io, .target = target, .lyn_root = lyn_root, .environ = environ, .optimize = flagValue(args, "--optimize") orelse "ReleaseSafe" };
    var failure: std.ArrayList(u8) = .empty;
    defer failure.deinit(allocator);
    try out.print("Building {s} ({s})...\n", .{ target, builder.optimize });
    try out.flush();
    const app_dir = (try builder.build(&failure)) orelse {
        try out.writeAll(failure.items);
        return 1;
    };
    defer allocator.free(app_dir);
    const exe = try std.fs.path.join(allocator, &.{ app_dir, "zig-out", "bin", "app" });
    defer allocator.free(exe);
    const out_dir = try std.fs.path.join(allocator, &.{ target, flagValue(args, "--out") orelse "dist" });
    defer allocator.free(out_dir);
    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    const dest = try std.fs.path.join(allocator, &.{ out_dir, "app" });
    defer allocator.free(dest);
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), exe, std.Io.Dir.cwd(), dest, io, .{});
    try out.print("Built {s}: run it in the project folder (it reads .env and serves public/): ./{s}/app --port 8080\n", .{ dest, flagValue(args, "--out") orelse "dist" });
    return 0;
}

/// The lyn-zig checkout the apps of `.lynz` projects build against: `LYN_ZIG_ROOT`, else the checkout this `lynz` was
/// built in (`zig-out/bin/lynz` is two folders down from it).
fn findLynRoot(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !?[]u8 {
    const cwd = std.Io.Dir.cwd();
    if (environ) |e| if (e.get("LYN_ZIG_ROOT")) |r| {
        const real = cwd.realPathFileAlloc(io, r, allocator) catch return null;
        defer allocator.free(real);
        return try allocator.dupe(u8, real);
    };
    const exe_dir = std.process.executableDirPathAlloc(io, allocator) catch return null;
    defer allocator.free(exe_dir);
    var dir: []const u8 = exe_dir;
    var up: usize = 0;
    while (up < 3) : (up += 1) {
        const probe = try std.fs.path.join(allocator, &.{ dir, "src", "lynz", "serve.zig" });
        defer allocator.free(probe);
        if (cwd.access(io, probe, .{})) |_| return try allocator.dupe(u8, dir) else |_| {}
        dir = std.fs.path.dirname(dir) orelse return null;
    }
    return null;
}

fn noLynRoot(out: *std.Io.Writer) !u8 {
    try out.writeAll(
        \\lynz builds each project into a Zig program that uses the lyn-zig sources, and could not find them.
        \\Set LYN_ZIG_ROOT to your lyn-zig checkout (the folder with build.zig), or run the lynz that `zig build`
        \\made in that checkout (zig-out/bin/lynz).
        \\
    );
    return 1;
}

/// The app a `.lynz` project is: written to `<target>/<cache>/app` and built there with `zig build`.
const AppBuild = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    target: []const u8,
    lyn_root: []const u8,
    environ: ?*const std.process.Environ.Map,
    optimize: []const u8 = "Debug",
    /// "test" also builds and runs the project's tests/
    step: []const u8 = "install",
    filter: ?[]const u8 = null,
    /// Breakpoints in handlers: for the pages of a development server only
    source_maps: bool = false,

    /// The folder of the built app (the caller frees it); null when the project doesn't compile, with what went wrong
    /// in `failure` (the generated files' paths turned back into the `.lynz` files' paths).
    fn build(self: *const AppBuild, failure: *std.ArrayList(u8)) !?[]u8 {
        const allocator = self.allocator;
        var scan = try project.ProjectScan.scan(allocator, self.io, self.target);
        defer scan.deinit();
        if (scan.hasErrors()) {
            const report = try project.formatDiagnostics(allocator, scan.diagnostics.items, .text);
            defer allocator.free(report);
            try failure.appendSlice(allocator, report);
            return null;
        }
        if (self.source_maps) try scan.withSourceMaps(self.io);
        const app_dir = scan.emitApp(self.io, .{ .lyn_root = self.lyn_root, .sqlite = build_options.enable_sqlite }) catch |err| {
            try failure.print(allocator, "could not write the app: {s}{s}\n", .{ @errorName(err), if (err == error.BootstrapNotFound) " (the \"bootstrap\" file of lyn.json)" else "" });
            return null;
        };
        const zig_exe = if (self.environ) |e| e.get("ZIG") orelse "zig" else "zig";
        const opt_arg = try std.fmt.allocPrint(allocator, "-Doptimize={s}", .{self.optimize});
        defer allocator.free(opt_arg);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ zig_exe, "build", self.step, opt_arg });
        const filter_arg = try std.fmt.allocPrint(allocator, "-Dtest-filter={s}", .{self.filter orelse ""});
        defer allocator.free(filter_arg);
        if (self.filter != null) try argv.append(allocator, filter_arg);
        const res = std.process.run(allocator, self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = app_dir },
            .stderr_limit = .limited(4 * 1024 * 1024),
            .stdout_limit = .limited(4 * 1024 * 1024),
        }) catch |err| {
            try failure.print(allocator, "could not run `{s} build` in {s}: {s} (set ZIG to the zig executable)\n", .{ zig_exe, app_dir, @errorName(err) });
            allocator.free(app_dir);
            return null;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        if (res.term == .exited and res.term.exited == 0) return app_dir;
        defer allocator.free(app_dir);
        try appendMappedErrors(allocator, self.io, failure, &scan, app_dir, res.stderr);
        return null;
    }
};

/// The compiler's messages about `gen/pages/index.zig` are about `ui/pages/index.lynz`: a generated file keeps the
/// lines of its `.lynz` file.
fn appendMappedErrors(allocator: std.mem.Allocator, io: std.Io, out: *std.ArrayList(u8), scan: *const project.ProjectScan, app_dir: []const u8, text: []const u8) !void {
    const gen = scan.gen orelse return out.appendSlice(allocator, text);
    var mapped: []u8 = try allocator.dupe(u8, text);
    defer allocator.free(mapped);
    const real_app = std.Io.Dir.cwd().realPathFileAlloc(io, app_dir, allocator) catch null;
    defer if (real_app) |r| allocator.free(r);
    for ([_]?[]const u8{ real_app, app_dir }) |maybe| {
        const p = maybe orelse continue;
        const with_slash = try std.fmt.allocPrint(allocator, "{s}/", .{p});
        defer allocator.free(with_slash);
        const next = try std.mem.replaceOwned(u8, allocator, mapped, with_slash, "");
        allocator.free(mapped);
        mapped = next;
    }
    for (gen.files, 0..) |gf, i| {
        const from = try std.fmt.allocPrint(allocator, "gen/{s}:", .{gf.rel_zig});
        defer allocator.free(from);
        const lynz_path = try std.fs.path.join(allocator, &.{ scan.root, scan.config.sources_dir, scan.rels.items[i] });
        defer allocator.free(lynz_path);
        const to = try std.fmt.allocPrint(allocator, "{s}:", .{lynz_path});
        defer allocator.free(to);
        const next = try std.mem.replaceOwned(u8, allocator, mapped, from, to);
        allocator.free(mapped);
        mapped = next;
    }
    // Without `zig build`'s own lines (its step tree, the command that failed, its summary)
    var lines = std.mem.splitScalar(u8, mapped, '\n');
    var in_summary = false;
    while (lines.next()) |line| {
        const t = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, line, "Build Summary:")) in_summary = true;
        if (in_summary) continue;
        if (std.mem.eql(u8, line, "install") or std.mem.startsWith(u8, t, "+- ") or std.mem.startsWith(u8, t, "|") or
            std.mem.startsWith(u8, line, "failed command: ")) continue;
        if (line.len == 0 and lines.peek() == null) break;
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }
}

/// What the app is made from: the `.lynz` files, lyn.json, .env and the bootstrap file. A change to any of them
/// rebuilds it.
fn projectFingerprint(allocator: std.mem.Allocator, io: std.Io, watchers: []const *hmr_mod.Watcher, target: []const u8, cfg: *const project.ProjectConfig) !u64 {
    var h = std.hash.Wyhash.init(0);
    for (watchers) |w| {
        var snap = try w.scan(io);
        defer snap.deinit();
        h.update(&snap.code);
    }
    const extra = [_]?[]const u8{ "lyn.json", ".env", cfg.bootstrap };
    for (extra) |maybe| {
        const rel = maybe orelse continue;
        const p = try std.fs.path.join(allocator, &.{ target, rel });
        defer allocator.free(p);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, p, allocator, .limited(8 * 1024 * 1024)) catch {
            h.update("\x00missing");
            continue;
        };
        defer allocator.free(bytes);
        h.update(rel);
        h.update(bytes);
    }
    return h.final();
}

fn writeStatus(io: std.Io, path: []const u8, data: []const u8) void {
    if (std.fs.path.dirname(path)) |d| std.Io.Dir.cwd().createDirPath(io, d) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch {};
}

/// `lynz serve`: builds the project's app, runs it, and in development rebuilds and restarts it when a `.lynz` file
/// (or lyn.json, .env, the bootstrap file) changes. While a change doesn't compile, the running app shows the errors
/// on its pages (with HMR) and keeps serving the last build.
fn cmdServe(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    const target = firstPositional(args, ".");
    const host = flagValue(args, "--host") orelse "127.0.0.1";
    const port_arg = flagValue(args, "--port");
    if (port_arg) |p| _ = std.fmt.parseInt(u16, p, 10) catch {
        try out.print("not a port: {s}\n", .{p});
        return 1;
    };

    var env = env_mod.Env.init(allocator);
    defer env.deinit();
    const env_path = try std.fs.path.join(allocator, &.{ target, ".env" });
    defer allocator.free(env_path);
    try env.loadFile(io, env_path);
    const mode = ServeMode.resolve(environ, &env);
    mode.check() catch {
        try out.writeAll("APP_SECRET must be set to at least 32 random bytes in production (e.g. `openssl rand -hex 32`).\n");
        return 1;
    };
    const hot = !mode.production and !hasFlag(args, "--no-hot");

    const lyn_root = (try findLynRoot(allocator, io, environ)) orelse return noLynRoot(out);
    defer allocator.free(lyn_root);

    var cfg = try project.ProjectConfig.loadOrDefault(allocator, io, target);
    defer cfg.deinit(allocator);
    const abs_target = std.Io.Dir.cwd().realPathFileAlloc(io, target, allocator) catch {
        try out.print("no such folder: {s}\n", .{target});
        return 1;
    };
    defer allocator.free(abs_target);
    const status_path = try std.fs.path.join(allocator, &.{ abs_target, cfg.cache_dir, "app", "status", "build.txt" });
    defer allocator.free(status_path);

    const port_text = port_arg orelse (if (environ) |e| e.get("APP_PORT") else null) orelse env.get("APP_PORT") orelse "8080";
    const port = std.fmt.parseInt(u16, port_text, 10) catch {
        try out.print("not a port: {s}\n", .{port_text});
        return 1;
    };
    const project_id = projectId(abs_target);
    // Before the build, which may take a while
    if (port != 0 and server_mod.portTaken(io, host, port)) {
        if (hasFlag(args, "--reuse") and try servesProject(allocator, io, host, port, &project_id)) {
            try out.print("Already running at http://{s}:{d}\n", .{ host, port });
            return 0;
        }
        try out.print("http://{s}:{d} is already in use by another server: stop it, or choose a port with --port\n", .{ host, port });
        return 1;
    }

    const builder: AppBuild = .{ .allocator = allocator, .io = io, .target = target, .lyn_root = lyn_root, .environ = environ, .optimize = if (mode.production) "ReleaseSafe" else "Debug", .source_maps = hot };

    var watcher = try hmr_mod.Watcher.init(allocator, target);
    defer watcher.deinit();
    const sources = try std.fs.path.join(allocator, &.{ target, cfg.sources_dir });
    defer allocator.free(sources);
    try watcher.addCodeDir(sources);
    watcher.code_exts = &.{".lynz"};
    // The setup file's folder: models, jobs... (a setup file in the project's root: only that file)
    var app_code = try hmr_mod.Watcher.init(allocator, target);
    defer app_code.deinit();
    app_code.code_exts = &.{".zig"};
    const app_dir_path = if (cfg.bootstrap) |b| (if (std.fs.path.dirname(b)) |d| try std.fs.path.join(allocator, &.{ target, d }) else null) else null;
    defer if (app_dir_path) |p| allocator.free(p);
    if (app_dir_path) |p| try app_code.addCodeDir(p);

    var split: Split = .{ .allocator = allocator, .io = io, .environ = environ };
    defer split.deinit();
    if (hasFlag(args, "--split")) if (!try split.plan(target, args, port_arg orelse env.get("APP_PORT") orelse "8080", mode.production, &env, out)) return 1;

    var child: ?std.process.Child = null;
    defer if (child) |*c| c.kill(io);
    var last: ?u64 = null;
    var built_once = false;
    while (true) {
        const fp = try projectFingerprint(allocator, io, &.{ &watcher, &app_code }, target, &cfg);
        if (last == null or last.? != fp) {
            last = fp;
            try out.print("[lynz] building {s}{s}\n", .{ target, if (built_once) "" else " (the first build compiles lyn-zig too: it takes a while)" });
            try out.flush();
            var failure: std.ArrayList(u8) = .empty;
            defer failure.deinit(allocator);
            if (try builder.build(&failure)) |app_dir| {
                defer allocator.free(app_dir);
                if (child) |*c| {
                    c.kill(io);
                    child = null;
                }
                split.stop();
                const ok = try std.fmt.allocPrint(allocator, "ok {x}\n", .{fp});
                defer allocator.free(ok);
                writeStatus(io, status_path, ok);
                const exe = try std.fs.path.join(allocator, &.{ abs_target, cfg.cache_dir, "app", "zig-out", "bin", "app" });
                defer allocator.free(exe);
                var argv: std.ArrayList([]const u8) = .empty;
                defer argv.deinit(allocator);
                try argv.appendSlice(allocator, &.{ exe, "--host", host, "--status", status_path, "--supervised", "--project", &project_id });
                if (port_arg) |p| try argv.appendSlice(allocator, &.{ "--port", p });
                if (!hot) try argv.append(allocator, "--no-hot");
                if (hasFlag(args, "--poll")) try argv.append(allocator, "--poll");
                if (hasFlag(args, "--work")) try argv.append(allocator, "--work");
                if (flagValue(args, "--service")) |n| try argv.appendSlice(allocator, &.{ "--service", n });
                split.start(exe, target, status_path) catch |err| {
                    try out.print("[lynz] could not start the services: {s}\n", .{@errorName(err)});
                    return 1;
                };
                child = std.process.spawn(io, .{ .argv = argv.items, .cwd = .{ .path = target }, .stdin = .pipe, .environ_map = if (split.env) |*e| e else null }) catch |err| {
                    try out.print("[lynz] could not start {s}: {s}\n", .{ exe, @errorName(err) });
                    return 1;
                };
                built_once = true;
            } else {
                const st = try std.fmt.allocPrint(allocator, "error\n{s}", .{failure.items});
                defer allocator.free(st);
                writeStatus(io, status_path, st);
                try out.writeAll(failure.items);
                if (child != null) {
                    try out.writeAll("[lynz] not rebuilt: the app keeps running the last build, and its pages show these errors until they are fixed\n");
                } else if (hot) {
                    try out.writeAll("[lynz] nothing to serve until the errors above are fixed (lynz serve rebuilds when a file changes)\n");
                }
            }
            try out.flush();
        }
        if (!hot) {
            var c = child orelse return 1;
            child = null;
            _ = c.wait(io) catch {};
            return 0;
        }
        io.sleep(.fromMilliseconds(300), .awake) catch {};
        if (child) |*c| if (endedWith(c)) |code| {
            if (c.stdin) |pipe| pipe.close(io);
            child = null;
            // (the app said so)
            if (code == serve_mod.no_port) return 1;
        };
    }
}

/// The exit code of an app that ended by itself (another program may have taken its port during the build); 255 for a
/// crash, null while it runs.
fn endedWith(child: *const std.process.Child) ?u8 {
    if (@import("builtin").os.tag == .windows) return null;
    const pid = child.id orelse return null;
    var status: c_int = 0;
    const got = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
    const st: u32 = @bitCast(status);
    if (got != pid) return null;
    return if (std.posix.W.IFEXITED(st)) std.posix.W.EXITSTATUS(st) else 255;
}

/// Names a project on its development server without telling where its folder is.
fn projectId(abs_target: []const u8) [16]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(abs_target, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

/// Whether the development server at this address is this project's own.
fn servesProject(allocator: std.mem.Allocator, io: std.Io, host: []const u8, port: u16, id: []const u8) !bool {
    const at = server_mod.reachable(host);
    const v6 = std.mem.indexOfScalar(u8, at, ':') != null;
    const url = try std.fmt.allocPrint(allocator, "http://{s}{s}{s}:{d}/_lyn/hmr", .{ if (v6) "[" else "", at, if (v6) "]" else "", port });
    defer allocator.free(url);
    var res = client_mod.get(allocator, io, url, .{ .timeout_ms = 5000, .max_response = 64 * 1024, .allow_private = true }) catch return false;
    defer res.deinit();
    return std.mem.eql(u8, res.header("X-Lyn-Project") orelse "", id);
}

/// The service processes of `lynz serve --split`: one for each `//lyn:service` (or `--replicas`), on the ports after the
/// app's own, and the environment in which they and the main process find each other.
const Split = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    env: ?std.process.Environ.Map = null,
    workers: std.ArrayList(Worker) = .empty,
    children: std.ArrayList(std.process.Child) = .empty,

    const Worker = struct { service: []u8, port: u16 };

    fn deinit(self: *Split) void {
        self.stop();
        self.children.deinit(self.allocator);
        for (self.workers.items) |w| self.allocator.free(w.service);
        self.workers.deinit(self.allocator);
        if (self.env) |*e| e.deinit();
    }

    fn plan(self: *Split, target: []const u8, args: []const []const u8, port_text: []const u8, production: bool, dotenv: *const env_mod.Env, out: *std.Io.Writer) !bool {
        const base = std.fmt.parseInt(u16, port_text, 10) catch 0;
        const replicas = std.fmt.parseInt(u16, flagValue(args, "--replicas") orelse "1", 10) catch 0;
        if (base == 0 or replicas == 0 or replicas > 32) {
            try out.writeAll("--port is a port, and --replicas a number from 1 to 32\n");
            return false;
        }
        var svcs = try servicesOf(self.allocator, self.io, target);
        defer svcs.deinit();
        if (svcs.map.count() == 0) {
            try out.writeAll("No //lyn:service functions in this project: there is nothing to split off.\n");
            return false;
        }
        var spec: std.ArrayList(u8) = .empty;
        defer spec.deinit(self.allocator);
        var port = base;
        for (svcs.map.keys(), 0..) |name, i| {
            try spec.print(self.allocator, "{s}{s}=", .{ if (i > 0) ";" else "", name });
            for (0..replicas) |r| {
                port = std.math.add(u16, port, 1) catch return error.NoPortsLeft;
                try spec.print(self.allocator, "{s}http://127.0.0.1:{d}", .{ if (r > 0) "," else "", port });
                try self.workers.append(self.allocator, .{ .service = try self.allocator.dupe(u8, name), .port = port });
            }
        }
        self.env = if (self.environ) |e| try e.clone(self.allocator) else .init(self.allocator);
        try self.env.?.put("LYN_SPLIT_SERVICES", spec.items);
        const given = self.env.?.get("INTERNAL_SERVICE_KEY") orelse dotenv.get("INTERNAL_SERVICE_KEY") orelse "";
        if (security.requireSecret(given)) |_| {} else |_| {
            if (production or given.len > 0) {
                try out.writeAll("INTERNAL_SERVICE_KEY must be at least 32 random bytes (e.g. `openssl rand -hex 32`).\n");
                return false;
            }
            // In development, one for this run: the processes get it in their environment, which `ps` doesn't show others
            const key = try auth_mod.randomSecretHex(self.io);
            try self.env.?.put("INTERNAL_SERVICE_KEY", &key);
        }
        return true;
    }

    fn start(self: *Split, exe: []const u8, target: []const u8, status_path: []const u8) !void {
        for (self.workers.items) |w| {
            var buf: [8]u8 = undefined;
            const port = try std.fmt.bufPrint(&buf, "{d}", .{w.port});
            try self.children.append(self.allocator, try std.process.spawn(self.io, .{
                .argv = &.{ exe, "--service", w.service, "--port", port, "--status", status_path, "--supervised", "--no-hot" },
                .cwd = .{ .path = target },
                .stdin = .pipe,
                .environ_map = &self.env.?,
            }));
        }
    }

    fn stop(self: *Split) void {
        for (self.children.items) |*c| c.kill(self.io);
        self.children.clearRetainingCapacity();
    }
};

const Services = struct {
    scan: project.ProjectScan,
    map: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn deinit(self: *Services) void {
        self.map.deinit(self.scan.allocator);
        self.scan.deinit();
    }
};

fn servicesOf(allocator: std.mem.Allocator, io: std.Io, target: []const u8) !Services {
    var out: Services = .{ .scan = try project.ProjectScan.scan(allocator, io, target) };
    errdefer out.deinit();
    for (out.scan.files.items) |f| {
        for (f.functions.items) |fnm| if (fnm.directives.service) |s| try out.map.put(out.scan.allocator, s, {});
    }
    return out;
}

fn cmdSplitPlan(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    const base_port = std.fmt.parseInt(u16, flagValue(args, "--port") orelse "8080", 10) catch 8080;
    const replicas = std.fmt.parseInt(u16, flagValue(args, "--replicas") orelse "1", 10) catch 1;

    var found = try servicesOf(allocator, io, target);
    defer found.deinit();
    const svcs = &found.map;

    if (svcs.count() == 0) {
        try out.writeAll("No //lyn:service directives found in project.\n");
        return 0;
    }

    const plan = try mesh_mod.Mesh.generateSplitPlan(allocator, svcs.keys(), base_port, replicas);
    defer allocator.free(plan);
    try out.writeAll(plan);
    try out.writeAll("\nThe program of `lynz build` takes the same: ./dist/app --service <name> --port <port>. All of it on this machine: lynz serve --split.\n");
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

    return 1;
}

/// Starts the project's own program with a command of its own (`queue:work`, `schedule:run`...): builds the app first,
/// so that the project's job handlers and scheduled tasks are in it. This process becomes the app where the system can
/// do that, so Ctrl+C and a service manager's signals reach the worker.
fn runApp(allocator: std.mem.Allocator, io: std.Io, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    // The first word is the project's folder when there is one of that name: `queue:retry my-app 12`, `queue:retry 12`
    var target: []const u8 = ".";
    var target_at: ?usize = null;
    for (args, 0..) |a, i| {
        if (i > 0 and valueFlag(args[i - 1])) continue;
        if (std.mem.startsWith(u8, a, "--")) continue;
        var d = std.Io.Dir.cwd().openDir(io, a, .{}) catch break;
        d.close(io);
        target = a;
        target_at = i;
        break;
    }
    const lyn_root = (try findLynRoot(allocator, io, environ)) orelse return noLynRoot(out);
    defer allocator.free(lyn_root);
    var env = env_mod.Env.init(allocator);
    defer env.deinit();
    const env_path = try std.fs.path.join(allocator, &.{ target, ".env" });
    defer allocator.free(env_path);
    try env.loadFile(io, env_path);
    const mode = ServeMode.resolve(environ, &env);
    const builder: AppBuild = .{ .allocator = allocator, .io = io, .target = target, .lyn_root = lyn_root, .environ = environ, .optimize = if (mode.production) "ReleaseSafe" else "Debug" };
    var failure: std.ArrayList(u8) = .empty;
    defer failure.deinit(allocator);
    const app_dir = (try builder.build(&failure)) orelse {
        try out.writeAll(failure.items);
        return 1;
    };
    defer allocator.free(app_dir);
    const rel = try std.fs.path.join(allocator, &.{ app_dir, "zig-out", "bin", "app" });
    defer allocator.free(rel);
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, rel, allocator);
    defer allocator.free(exe);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ exe, cmd });
    // The app reads its command's argument right after the command
    for (args, 0..) |a, i| if (i != target_at and !std.mem.startsWith(u8, a, "--") and (i == 0 or !valueFlag(args[i - 1]))) try argv.append(allocator, a);
    for (args, 0..) |a, i| if (std.mem.startsWith(u8, a, "--")) {
        try argv.append(allocator, a);
        if (valueFlag(a) and i + 1 < args.len) try argv.append(allocator, args[i + 1]);
    };
    try out.flush();
    if (std.process.can_replace) {
        const err = std.process.replace(io, .{ .argv = argv.items, .cwd = .{ .path = target } });
        try out.print("could not start {s}: {s}\n", .{ exe, @errorName(err) });
        return 1;
    }
    var child = try std.process.spawn(io, .{ .argv = argv.items, .cwd = .{ .path = target } });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}

fn cmdMigrate(gpa: std.mem.Allocator, io: std.Io, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    if (!db_mod.sqlite_enabled) {
        try out.writeAll("This lynz was built without SQLite (-Dsqlite=false): it has no database to migrate.\n");
        return 1;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const target = firstPositional(args, ".");
    var env = env_mod.Env.init(a);
    try env.loadFile(io, try std.fs.path.join(a, &.{ target, ".env" }));
    const given = blk: {
        if (environ) |e| if (e.get("DB_PATH")) |p| if (p.len > 0) break :blk p;
        const p = env.get("DB_PATH") orelse "";
        break :blk if (p.len > 0) p else "app.db";
    };
    const db_path = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(a, &.{ target, given });
    var conn = db_mod.Connection.openSqlite(gpa, db_path, true) catch |err| {
        try out.print("could not open the database {s}: {s}\n", .{ db_path, @errorName(err) });
        return 1;
    };
    defer conn.deinit();
    var mig = db_mod.Migrator.init(gpa, &conn);
    defer mig.deinit();
    const dir = try std.fs.path.join(a, &.{ target, "migrations" });
    try mig.addDir(io, dir);

    if (std.mem.eql(u8, cmd, "migrate:status")) {
        const states = try mig.status();
        defer mig.allocator.free(states);
        var waiting: usize = 0;
        for (states) |s| {
            if (s.batch) |b| try out.print("  applied (batch {d})  {s}\n", .{ b, s.name }) else {
                waiting += 1;
                try out.print("  pending            {s}\n", .{s.name});
            }
        }
        try out.print("{d} migration(s) in {s}, {d} pending ({s}).\n", .{ states.len, dir, waiting, db_path });
        return 0;
    }
    if (std.mem.eql(u8, cmd, "migrate:rollback")) {
        const steps = std.fmt.parseInt(usize, flagValue(args, "--steps") orelse "1", 10) catch {
            try out.writeAll("--steps is a number\n");
            return 1;
        };
        const rolled = mig.rollback(steps) catch |err| return migrationFailed(out, &mig, &conn, err);
        try out.print("Rolled back {d} migration(s).\n", .{rolled});
        return 0;
    }
    if (!std.mem.eql(u8, cmd, "migrate")) {
        try out.print("Unknown command: {s} (migrate, migrate:status, migrate:rollback)\n", .{cmd});
        return 1;
    }
    const applied = mig.migrate() catch |err| return migrationFailed(out, &mig, &conn, err);
    try out.print("Applied {d} migration(s) to {s}.\n", .{ applied, db_path });
    return 0;
}

fn migrationFailed(out: *std.Io.Writer, mig: *const db_mod.Migrator, conn: *db_mod.Connection, err: anyerror) !u8 {
    const name = mig.failed orelse "?";
    switch (err) {
        error.MigrationNotReversible => try out.print("{s} has no `-- down` part: nothing was rolled back for it.\n", .{name}),
        error.MigrationMissing => try out.print("the file of the applied migration {s} is gone: it can't be rolled back.\n", .{name}),
        else => try out.print("{s} failed and was undone: {s} ({s})\n", .{ name, conn.lastError(), @errorName(err) }),
    }
    return 1;
}

/// `lynz test`: the static checks, then `tests/*.zig` of the project, compiled against its app (`@import("app").spec`).
fn cmdTest(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    const check_rc = try cmdCheck(allocator, io, args, out);
    if (check_rc != 0) return check_rc;
    const target = firstPositional(args, ".");
    const tests = try std.fs.path.join(allocator, &.{ target, "tests" });
    defer allocator.free(tests);
    std.Io.Dir.cwd().access(io, tests, .{}) catch {
        try out.print("No tests: there is no folder {s} (docs/testing.md).\n", .{tests});
        return 0;
    };
    const lyn_root = (try findLynRoot(allocator, io, environ)) orelse return noLynRoot(out);
    defer allocator.free(lyn_root);
    try out.writeAll("Building and running the tests...\n");
    try out.flush();
    const builder: AppBuild = .{ .allocator = allocator, .io = io, .target = target, .lyn_root = lyn_root, .environ = environ, .step = "test", .filter = flagValue(args, "--filter") };
    var failure: std.ArrayList(u8) = .empty;
    defer failure.deinit(allocator);
    const app_dir = (try builder.build(&failure)) orelse {
        try out.writeAll(failure.items);
        try out.writeAll("Tests failed.\n");
        return 1;
    };
    allocator.free(app_dir);
    try out.writeAll("All tests passed.\n");
    return 0;
}

test "cli version, help, ui:list, and check commands" {
    const allocator = std.testing.allocator;
    var w: std.Io.Writer.Allocating = .init(allocator);
    defer w.deinit();

    try std.testing.expectEqual(@as(u8, 0), try run(allocator, std.testing.io, &.{ "lynz", "version" }, &w.writer));
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "lynz v0.5.2") != null);

    w.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try run(allocator, std.testing.io, &.{ "lynz", "ui:list" }, &w.writer));
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "DataTable") != null);

    w.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try run(allocator, std.testing.io, &.{ "lynz", "check", "examples/site" }, &w.writer));
}

test "serve mode: production from env or .env, strong secret required; the dev error page is escaped (H-02/H-27)" {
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
    app.rpc.setGuard(serve_mod.adminGuard, &adm);
    serve_mod.applyDirectives(&app, &scan);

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

    // Only the channels the project uses can be followed
    var hub = live_mod.LiveHub.init(allocator);
    defer hub.deinit();
    try serve_mod.allowLiveChannels(&hub, &scan);
    var lreq = try req_mod.Request.init(allocator, "GET", "/_lyn/live");
    defer lreq.deinit();
    try std.testing.expect(hub.authorize(&lreq, "job:42"));
    try std.testing.expect(!hub.authorize(&lreq, "users"));
}

test "the project lynz new writes passes lynz check, and the UI kit's components too (DC-07)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/app", .{tmp.sub_path});
    defer std.testing.allocator.free(dir);
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    try std.testing.expectEqual(@as(u8, 0), try run(std.testing.allocator, io, &.{ "lynz", "new", dir }, &w.writer));
    for (uikit.BUILTINS) |c| {
        const rel = try std.fmt.allocPrint(std.testing.allocator, "app/ui/components/{s}", .{c.filename});
        defer std.testing.allocator.free(rel);
        try tmp.dir.writeFile(io, .{ .sub_path = rel, .data = c.source });
    }
    w.clearRetainingCapacity();
    const code = try run(std.testing.allocator, io, &.{ "lynz", "check", dir }, &w.writer);
    errdefer std.debug.print("{s}\n", .{w.written()});
    try std.testing.expectEqual(@as(u8, 0), code);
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
