//! Full-featured `lynz` Command Line Interface.
//! Commands: new, serve, check, list, compile, build, test, migrate*, queue:*, schedule:*,
//! split:plan, lsp, make*, ui:*, cache, clear, version, help.
const std = @import("std");
const build_options = @import("lyn_build_options");
const compiler = @import("../compiler/compiler.zig");
const jsx_parser = @import("../compiler/jsx_parser.zig");
const project = @import("../compiler/project.zig");
const cache_folder = @import("../compiler/cache_folder.zig");
const host_check = @import("../lsp/host_check.zig");
const codegen = @import("../compiler/codegen.zig");
const source_file = @import("../compiler/source_file.zig");
const serve_mod = @import("../lynz/serve.zig");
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
const make_mod = @import("make.zig");
const scaffold = @import("scaffold.zig");
const command_line = @import("command_line.zig");
const auth_mod = @import("../auth/auth.zig");
const security = @import("../http/security.zig");
const files = @import("../core/files.zig");
const demo_commands = @import("demo.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    return runWithEnv(allocator, io, args, out, null);
}

/// Like `run`, with the process environment (for `LYN_ENV`/`APP_ENV`, `APP_KEY`, `LYN_ADMIN_PASSWORD...`).
/// `main` passes `init.environ_map`; values in the project's `.env` file are used when a variable is unset.
pub fn runWithEnv(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    if (args.len < 2) {
        try printHelp(out);
        return 0;
    }

    const cmd = command_line.commandOf(args[1]);
    const given = args[2..];
    const is = struct {
        fn is(x: []const u8, names: []const []const u8) bool {
            for (names) |n| if (std.mem.eql(u8, x, n)) return true;
            return false;
        }
    }.is;

    if (is(cmd, &.{ "help", "--help", "-h" }) or hasFlag(given, "--help") or hasFlag(given, "-h")) {
        try printHelp(out);
        return 0;
    }
    if (is(cmd, &.{ "version", "--version", "-v" })) {
        try out.print("lynz v{s} (Zig {s})\n", .{ build_options.version, @import("builtin").zig_version_string });
        return 0;
    }
    // (what editors and Studio's demos start)
    if (is(cmd, &.{"lsp"})) return cmdLsp(allocator, io, environ);
    if (is(cmd, &.{"demo:render"})) return demo_commands.render(allocator, io, given, out, environ);
    if (is(cmd, &.{"demo:build"})) return demo_commands.build(allocator, io, given, environ);
    if (is(cmd, &.{"demo:run"})) return demo_commands.run(allocator, io, given, environ);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (command_line.commands) |c| {
        if (std.mem.eql(u8, c.name, cmd)) break;
    } else {
        try out.print("{s}\n", .{try command_line.unknown(a, args[1])});
        return 1;
    }
    if (try command_line.problemWith(a, args[1], given)) |problem| {
        try out.print("{s}\n", .{problem});
        return 1;
    }
    if (is(cmd, &.{"new"})) return scaffold.run(allocator, io, given, out, environ);
    if (is(cmd, &.{"ui:list"})) return cmdUiList(out);
    if (is(cmd, &.{"compile"}) and source_file.is(firstPositional(given, "."))) return cmdCompile(allocator, io, given, out, environ);

    // The app that the command is about: in the folder that it names, or in the one where it is typed
    const app_command = std.mem.startsWith(u8, cmd, "queue:") or std.mem.startsWith(u8, cmd, "schedule:");
    const named = std.mem.startsWith(u8, cmd, "make:") or std.mem.startsWith(u8, cmd, "ui:");
    const other_words = is(cmd, &.{ "queue:retry", "queue:forget", "schedule:run" });
    const asked = if (named) "." else if (other_words) folderAmong(io, given) orelse "." else firstPositional(given, ".");
    const folder = try command_line.appFolder(a, io, asked) orelse {
        try out.print("{s}\n", .{try command_line.noApp(a, io, asked, environ)});
        return 1;
    };
    var rest = given;
    if (!named and !std.mem.eql(u8, folder, asked)) {
        var words: std.ArrayList([]const u8) = .empty;
        try words.append(a, folder);
        var skipped = false;
        for (given) |w| {
            if (!skipped and w.ptr == asked.ptr) skipped = true else try words.append(a, w);
        }
        rest = words.items;
    }

    if (named) {
        if (std.mem.startsWith(u8, cmd, "ui:")) return cmdUi(allocator, io, folder, cmd, rest, out);
        if (is(cmd, &.{ "make:component", "make:page" })) return cmdMake(allocator, io, folder, cmd, rest, out);
        return make_mod.run(allocator, io, folder, cmd, rest, out, environ);
    }
    if (app_command) return runApp(allocator, io, cmd, rest, out, environ);
    if (std.mem.startsWith(u8, cmd, "migrate")) return cmdMigrate(allocator, io, cmd, rest, out, environ);
    if (is(cmd, &.{"check"})) return cmdCheck(allocator, io, rest, out, true);
    if (is(cmd, &.{"list"})) return cmdList(allocator, io, rest, out);
    if (is(cmd, &.{"compile"})) return cmdCompile(allocator, io, rest, out, environ);
    if (is(cmd, &.{"clear"})) return cmdClear(allocator, io, rest, out);
    if (is(cmd, &.{"build"})) return cmdBuild(allocator, io, rest, out, environ);
    if (is(cmd, &.{"serve"})) return cmdServe(allocator, io, rest, out, environ);
    if (is(cmd, &.{"split:plan"})) return cmdSplitPlan(allocator, io, rest, out);
    return cmdTest(allocator, io, rest, out, environ);
}

/// The word that is the project's folder, for commands that take other words too: `queue:retry my-app 12`.
fn folderAmong(io: std.Io, args: []const []const u8) ?[]const u8 {
    for (args, 0..) |w, i| {
        if (i > 0 and valueFlag(args[i - 1])) continue;
        if (std.mem.startsWith(u8, w, "--")) continue;
        var d = std.Io.Dir.cwd().openDir(io, w, .{}) catch return null;
        d.close(io);
        return w;
    }
    return null;
}

fn printHelp(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\Lyn-Zig CLI (lynz) — Zero-dependency full-stack JSX-in-Zig framework
        \\
        \\Usage:
        \\  lynz <command> [target] [options]
        \\
        \\Commands:
        \\  new <dir> [--minimal|--api|--saas] [--ext=lzig] [--force]
        \\                                                 Make a new app: pages, sign-up and sign-in, a dashboard; or only
        \\                                                 pages (--minimal), an API (--api), or projects and settings (--saas)
        \\  serve [folder] [--host 127.0.0.1] [--port 8080] [--poll] [--no-hot] [--work]
        \\        [--split [--replicas 1]] [--service name]
        \\                                                 Build the app, run it, rebuild on changes (dev is another name):
        \\                                                 Studio (/_lyn/studio) + Admin (/_lyn/admin)
        \\  check [folder] [--format=text|github|json]     Check all .lynz/.lzig files and routes, without building the app
        \\  build [folder] [--out dist] [--optimize ReleaseSafe]
        \\                                                 Build the app into one program: <out>/app
        \\  clear [folder]                                 Delete the files that the other commands made (.lyn-cache/)
        \\  test [folder] [--filter name]                  Run the checks and the app's tests/*.zig
        \\  migrate [folder]                               Run the new files of database/migrations
        \\  migrate:rollback [folder] [--steps 1]          Undo the last ones
        \\  migrate:status [folder]                        List them, and which have run
        \\  make:page <folder/name> [--island]             Write a page
        \\  make:component <Folder/Name> [--island]        Write a component (make is another name)
        \\  make:migration <create_notes> [title:string]   Write a migration
        \\  make:crud <Name> [title:string price:float ...] [--fields=title:string,price:float] [--public] [--auth] [--virtual]
        \\                                                 Write a page that edits a table's rows, and the table's migration
        \\  make:model|job|mail <Name> [fields]            Write one of them, a background job or a mail, and register it
        \\  ui:list                                        List the components of the UI kit
        \\  ui:add <Name>|--all [--force]                  Add one of them to the app, or all
        \\  ui:export <Name|file> / ui:install <file>      Share components as .lyn-ui.json files
        \\  schedule:list [folder]                         List the app's scheduled tasks
        \\  schedule:run [folder] [name]                   Run the due ones now, or this one
        \\  schedule:work [folder]                         Run them at their times
        \\  queue:work [folder] [--queue a,b] [--threads N] [--stop-when-empty]
        \\                                                 Run the app's background jobs (in its database)
        \\  queue:status|failed|retry|forget [folder] [id|--all]
        \\                                                 Count jobs; list, run again or delete the failed ones
        \\  list [folder] [--json]                         List pages, endpoints, server functions and permissions
        \\  compile <file|folder> [--out-zig=...] [--app-out=...]
        \\                                                 Show the Zig a .lynz file becomes, or write the app's Zig
        \\  split:plan [folder] [--port 8080] [--replicas 1] [--json]
        \\                                                 Print microservice worker commands & LYN_SPLIT_SERVICES
        \\  lsp                                            Start the language server, for editors
        \\  version / help                                 Print the version, or this
        \\
    );
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

pub fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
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
    if (command_line.takesValue(a)) return true;
    const flags = [_][]const u8{ "--host", "--port", "--replicas", "--service", "--format", "--out", "--out-zig", "--app-out", "--lyn-root", "--optimize", "--queue", "--steps", "--threads", "--filter", "--cache", "--zig", "--zig-lib" };
    for (flags) |f| if (std.mem.eql(u8, a, f)) return true;
    return false;
}

pub fn firstPositional(args: []const []const u8, default_val: []const u8) []const u8 {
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

/// What lyn.json has wrong, and the older names and folders that still work: once per command, not once per build.
fn tellAboutSettings(cfg: *const project.ProjectConfig, mode: ?*const ServeMode, out: *std.Io.Writer) !void {
    const none: ServeMode = .{ .production = false, .secret = null, .admin_password = null, .admin_password_hash = null };
    try serve_mod.tellAboutSettings(cfg, mode orelse &none, out);
}

fn cmdCheck(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, alone: bool) !u8 {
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
    const settings_path = try std.fs.path.join(allocator, &.{ target, "lyn.json" });
    defer allocator.free(settings_path);
    for (scan.config.problems.items) |p| try scan.diagnostics.append(allocator, .{ .file = settings_path, .line = p.line, .col = 1, .code = "LYNZ040", .message = p.message });

    const formatted = try project.formatDiagnostics(allocator, scan.diagnostics.items, fmt);
    defer allocator.free(formatted);
    try out.writeAll(formatted);
    if (alone and fmt == .text and scan.diagnostics.items.len == 0) try out.writeAll("(Zig's own errors, like a name that nothing has, show when the app is built: lynz serve, lynz build)\n");
    if (fmt != .json) for (scan.config.notices.items) |n| try out.print("{s}\n", .{n});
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

    try out.print("Lyn-Zig Project ({s}): {d} source file(s)\n\nRoutes:\n", .{ target, scan.files.items.len });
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
    if (source_file.is(target)) {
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
    const app_dir = scan.emitApp(io, .{ .lyn_root = lyn_root, .sqlite = build_options.enable_sqlite, .out_dir = flagValue(args, "--app-out") }) catch |err| {
        if (err != error.FolderHasOtherCode) return err;
        try out.print("The app can't be written: {s}{s} has code that lynz didn't make. Name an empty folder.\n", .{ flagValue(args, "--app-out") orelse scan.config.cache_dir, if (flagValue(args, "--app-out") == null) "/app" else "" });
        return 1;
    };
    defer allocator.free(app_dir);
    try out.print("Compiled {d} source file(s) into {s}/ (gen/ has the Zig of each file; `zig build` there builds the app)\n", .{ scan.files.items.len, app_dir });
    return 0;
}

/// How long something took, for people.
const Took = struct {
    since: std.Io.Timestamp,
    io: std.Io,

    pub fn format(self: Took, w: *std.Io.Writer) !void {
        const ms = @divTrunc(self.since.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds, std.time.ns_per_ms);
        try w.print("{d}.{d} s", .{ @as(u64, @intCast(@divTrunc(ms, 1000))), @as(u64, @intCast(@divTrunc(@mod(ms, 1000), 100))) });
    }
};

/// `lynz clear`: deletes what lynz made in the cache folder, never anything of the app (`cache_folder`).
fn cmdClear(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const target = firstPositional(args, ".");
    var cfg = try project.ProjectConfig.loadOrDefault(allocator, io, target);
    defer cfg.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    switch (try cache_folder.clear(arena.allocator(), io, target, &cfg)) {
        .cleared => {
            if (cfg.cache_wanted != null) for (cfg.problems.items) |p| if (std.mem.startsWith(u8, p.message, "lyn.json: \"cache\"")) try out.print("{s}\n", .{p.message});
            try out.print("Cleared {s}\n", .{try std.fs.path.join(arena.allocator(), &.{ target, cfg.cache_dir })});
        },
        .refused, .failed => |why| {
            try out.print("{s}\n", .{why});
            return 1;
        },
    }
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
    try out.print("Building {s} ({s}): this takes a minute or two...\n", .{ target, builder.optimize });
    try out.flush();
    const started = std.Io.Clock.awake.now(io);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const app_dir = (try builder.build(&failure)) orelse {
        try out.writeAll(failure.items);
        return 1;
    };
    defer allocator.free(app_dir);
    const exe = try std.fs.path.join(allocator, &.{ app_dir, "zig-out", "bin", "app" });
    defer allocator.free(exe);
    const given = flagValue(args, "--out") orelse "dist";
    const out_dir = if (std.fs.path.isAbsolute(given)) try allocator.dupe(u8, given) else try std.fs.path.join(allocator, &.{ target, given });
    defer allocator.free(out_dir);
    files.makeFolder(io, out_dir, .default_dir) catch |err| {
        try out.print("The folder {s} can't be made: {s}\n", .{ out_dir, @errorName(err) });
        return 1;
    };
    const dest = try std.fs.path.join(allocator, &.{ out_dir, "app" });
    defer allocator.free(dest);
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), exe, std.Io.Dir.cwd(), dest, io, .{});
    try out.print("Built {s} in {f}. Run it in the project's folder, where it reads .env and serves public/:\n  {s} --port 8080\n", .{ dest, Took{ .since = started, .io = io }, try command_line.quoted(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s}{s}/app", .{ if (std.fs.path.isAbsolute(given)) "" else "./", given })) });
    return 0;
}

/// The lyn-zig checkout the apps of `.lynz` projects build against: `LYN_ZIG_ROOT`, else the checkout this `lynz` was
/// built in (`zig-out/bin/lynz` is two folders down from it).
pub fn findLynRoot(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !?[]u8 {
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
    sqlite: bool = build_options.enable_sqlite,

    /// The folder of the built app (the caller frees it); null when the project doesn't compile, with what went wrong
    /// in `failure` (the generated files' paths turned back into the `.lynz` files' paths).
    fn build(self: *const AppBuild, failure: *std.ArrayList(u8)) !?[]u8 {
        const allocator = self.allocator;
        const started = std.Io.Clock.awake.now(self.io);
        var scan = try project.ProjectScan.scan(allocator, self.io, self.target);
        defer scan.deinit();
        if (scan.config.fatal) {
            for (scan.config.problems.items) |p| try failure.print(allocator, "{s}\n", .{p.message});
            return null;
        }
        if (scan.hasErrors()) {
            const report = try project.formatDiagnostics(allocator, scan.diagnostics.items, .text);
            defer allocator.free(report);
            try failure.appendSlice(allocator, report);
            return null;
        }
        // One at a time: `lynz test` next to `lynz serve` writes the same files
        const lock_path = try std.fs.path.join(allocator, &.{ self.target, scan.config.cache_dir, "app.lock" });
        defer allocator.free(lock_path);
        var lock = files.Lock.take(self.io, lock_path) catch |err| {
            try failure.print(allocator, "could not write in the cache folder {s}: {s}\n", .{ std.fs.path.dirname(lock_path).?, @errorName(err) });
            return null;
        };
        defer lock.release(self.io);
        const app_dir = scan.emitApp(self.io, .{ .lyn_root = self.lyn_root, .sqlite = self.sqlite }) catch |err| {
            try failure.print(allocator, "could not write the app: {s}{s}\n", .{ @errorName(err), switch (err) {
                error.BootstrapNotFound => " (the \"bootstrap\" file of lyn.json)",
                error.FolderHasOtherCode => " (the app/ folder in the \"cache\" folder of lyn.json has code that lynz didn't make)",
                else => "",
            } });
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
        var done = self.compiler(argv.items, app_dir);
        // An optimized build with debug information takes about 3 GB, and one without it half of that. (With Debug, Zig
        // uses its own backend, which takes little.)
        const first = done catch null;
        if (first != null and stopped(first.?) and !std.mem.eql(u8, self.optimize, "Debug")) {
            allocator.free(first.?.stdout);
            allocator.free(first.?.stderr);
            std.log.warn("the compiler was stopped, most likely because the memory was full. It builds once more without debug information, which takes half of it", .{});
            try argv.append(allocator, "-Dstrip=true");
            done = self.compiler(argv.items, app_dir);
        }
        const res = done catch |err| {
            try failure.print(allocator, "could not run `{s} build` in {s}: {s} (set ZIG to the zig executable)\n", .{ zig_exe, app_dir, @errorName(err) });
            allocator.free(app_dir);
            return null;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        if (res.term == .exited and res.term.exited == 0) {
            const ms = @as(f64, @floatFromInt(@divTrunc(started.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds, 1000))) / 1000;
            self.note(&scan, ms) catch {};
            return app_dir;
        }
        defer allocator.free(app_dir);
        if (stopped(res)) {
            try failure.appendSlice(allocator, "The compiler was stopped, most likely because the memory was full: an app needs about 2 GB to be built. Build it on another computer with the same system, or add swap space.\n");
            return null;
        }
        try appendMappedErrors(allocator, self.io, failure, &scan, app_dir, res.stderr);
        return null;
    }

    fn compiler(self: *const AppBuild, argv: []const []const u8, app_dir: []const u8) std.process.RunError!std.process.RunResult {
        return std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .cwd = .{ .path = app_dir },
            .stderr_limit = .limited(4 * 1024 * 1024),
            .stdout_limit = .limited(4 * 1024 * 1024),
        });
    }

    /// The system ended the compiler: what Linux does to a program when the memory is full.
    fn stopped(res: std.process.RunResult) bool {
        return switch (res.term) {
            .exited => |code| code != 0 and std.mem.indexOf(u8, res.stderr, "terminated with signal KILL") != null,
            .signal => |signal| signal == .KILL,
            else => false,
        };
    }

    /// What Studio says about the last build.
    fn note(self: *const AppBuild, scan: *const project.ProjectScan, ms: f64) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const at = @as(f64, @floatFromInt(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, 1_000_000))) / 1000;
        const day = (std.time.epoch.EpochSeconds{ .secs = @intFromFloat(at) }).getDaySeconds();
        const last: studio_mod.LastCompile = .{
            .durationMs = ms,
            .compiledFiles = scan.changed,
            .totalFiles = scan.rels.items.len,
            .time = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute() }),
            .timestamp = at,
        };
        try files.replace(self.io, try std.fs.path.join(a, &.{ self.target, scan.config.cache_dir, studio_mod.compile_file }), try std.json.Stringify.valueAlloc(a, last, .{}));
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
        if (std.mem.indexOf(u8, mapped, from) == null) continue;
        if (std.Io.Dir.cwd().readFileAlloc(io, lynz_path, allocator, .limited(8 * 1024 * 1024))) |source| {
            defer allocator.free(source);
            const placed = try placeInMarkup(allocator, from[0 .. from.len - 1], mapped, source, gf.code);
            allocator.free(mapped);
            mapped = placed;
        } else |_| {}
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

/// Markup of several lines is one line of Zig: an error in it is put on the line of the source that has the name it is
/// about, with that line instead of the Zig made from it.
fn placeInMarkup(allocator: std.mem.Allocator, file: []const u8, said: []const u8, source: []const u8, code: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, said, '\n');
    var skipping = false;
    while (lines.next()) |line| {
        // (the lines below a message that show the Zig begin with spaces)
        if (skipping and std.mem.startsWith(u8, line, "    ")) continue;
        skipping = false;
        const found: []const host_check.Diag = if (std.mem.startsWith(u8, line, file)) try host_check.mapErrors(a, file, line, source, code) else &.{};
        const own = if (found.len == 1) nthLine(source, found[0].line) else null;
        if (own != null and !std.mem.eql(u8, own.?, nthLine(code, found[0].line) orelse "")) {
            const d = found[0];
            const shown = std.mem.trimStart(u8, own.?, " \t");
            try out.print(allocator, "{s}:{d}:{d}: error: {s}\n    {s}\n", .{ file, d.line + 1, d.col + 1, d.message, shown });
            try out.appendNTimes(allocator, ' ', 4 + (d.col -| (own.?.len - shown.len)));
            try out.append(allocator, '^');
            skipping = true;
        } else try out.appendSlice(allocator, line);
        if (lines.peek() != null) try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

fn nthLine(text: []const u8, n: usize) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (0..n) |_| _ = lines.next() orelse return null;
    return std.mem.trimEnd(u8, lines.next() orelse return null, "\r");
}

test "an error in markup of several lines is on its line of the source" {
    const t = std.testing;
    const source = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    return (\n        <p>\n            <b>{wrong}</b>\n        </p>\n    );\n}\nconst x = 1;\n";
    const code = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    return (\n        el(\"p\", el(\"b\", (wrong)))\n\n\n    );\n}\nconst x = 1;\n";
    for ([_][2][]const u8{
        .{ "gen/p.zig:4:26: error: use of undeclared identifier 'wrong'\n        el(\"p\", el(\"b\", (wrong)))\n                   ^~~~~\nreferenced by:\n    x: main.zig:1\n", "gen/p.zig:5:17: error: use of undeclared identifier 'wrong'\n    <b>{wrong}</b>\n        ^\nreferenced by:\n    x: main.zig:1\n" },
        // A line that is as it was written, a note, and another file stay
        .{ "gen/p.zig:9:1: error: no\n    const x = 1;\n    ^~~~~", "gen/p.zig:9:1: error: no\n    const x = 1;\n    ^~~~~" },
        .{ "gen/p.zig:4:26: note: here\n    el()", "gen/p.zig:4:26: note: here\n    el()" },
        .{ "gen/q.zig:4:26: error: 'wrong'\n    el()\n", "gen/q.zig:4:26: error: 'wrong'\n    el()\n" },
        .{ "gen/p.zig:999:1: error: 'wrong'", "gen/p.zig:999:1: error: 'wrong'" },
    }) |c| {
        const got = try placeInMarkup(t.allocator, "gen/p.zig", c[0], source, code);
        defer t.allocator.free(got);
        try t.expectEqualStrings(c[1], got);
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
    if (std.fs.path.dirname(path)) |d| files.makeFolder(io, d, .default_dir) catch {};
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
    if (!try env.loadOrTell(io, env_path, out)) return 1;
    const mode = ServeMode.resolve(environ, &env);
    mode.check() catch {
        try mode.tellStage(out);
        try out.writeAll(ServeMode.weak_key);
        return 1;
    };
    const hot = !mode.production and !hasFlag(args, "--no-hot");
    // Studio makes its demos with it
    const own: ?[:0]const u8 = if (mode.production) null else std.process.executablePathAlloc(io, allocator) catch null;
    defer if (own) |p| allocator.free(p);

    const lyn_root = (try findLynRoot(allocator, io, environ)) orelse return noLynRoot(out);
    defer allocator.free(lyn_root);

    var cfg = try project.ProjectConfig.loadOrDefault(allocator, io, target);
    defer cfg.deinit(allocator);
    try tellAboutSettings(&cfg, &mode, out);
    const abs_target = std.Io.Dir.cwd().realPathFileAlloc(io, target, allocator) catch {
        try out.print("no such folder: {s}\n", .{target});
        return 1;
    };
    defer allocator.free(abs_target);
    const status_path = try std.fs.path.join(allocator, &.{ abs_target, cfg.cache_dir, "app", "status", "build.txt" });
    defer allocator.free(status_path);

    const builder: AppBuild = .{ .allocator = allocator, .io = io, .target = target, .lyn_root = lyn_root, .environ = environ, .optimize = if (mode.production) "ReleaseSafe" else "Debug" };

    var watcher = try hmr_mod.Watcher.init(allocator, target);
    defer watcher.deinit();
    const sources = try std.fs.path.join(allocator, &.{ target, cfg.sources_dir });
    defer allocator.free(sources);
    try watcher.addCodeDir(sources);
    watcher.code_exts = &source_file.endings;
    // The setup file's folder: models, jobs... (a setup file in the project's root: only that file)
    var app_code = try hmr_mod.Watcher.init(allocator, target);
    defer app_code.deinit();
    app_code.code_exts = &.{".zig"};
    const app_dir_path = if (cfg.bootstrap) |b| (if (std.fs.path.dirname(b)) |d| try std.fs.path.join(allocator, &.{ target, d }) else null) else null;
    defer if (app_dir_path) |p| allocator.free(p);
    if (app_dir_path) |p| try app_code.addCodeDir(p);

    var port_buf: [8]u8 = undefined;
    const app_port: ?[]const u8 = blk: {
        if (environ) |e| if (e.get("APP_PORT")) |p| break :blk p;
        break :blk env.get("APP_PORT");
    };
    const port_text = port_arg orelse app_port orelse try std.fmt.bufPrint(&port_buf, "{d}", .{cfg.port});
    if (std.fmt.parseInt(u16, port_text, 10) catch null) |p| if (!try serve_mod.portIsFree(io, host, p, out)) return 1;
    var split: Split = .{ .allocator = allocator, .io = io, .environ = environ };
    defer split.deinit();
    if (hasFlag(args, "--split")) if (!try split.plan(target, args, port_text, mode.production, &env, out)) return 1;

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
            const started = std.Io.Clock.awake.now(io);
            var failure: std.ArrayList(u8) = .empty;
            defer failure.deinit(allocator);
            if (try builder.build(&failure)) |app_dir| {
                defer allocator.free(app_dir);
                try out.print("[lynz] built in {f}\n", .{Took{ .since = started, .io = io }});
                try out.flush();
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
                try argv.appendSlice(allocator, &.{ exe, "--host", host, "--status", status_path, "--supervised" });
                if (port_arg) |p| try argv.appendSlice(allocator, &.{ "--port", p });
                if (!hot) try argv.append(allocator, "--no-hot");
                if (own) |p| try argv.appendSlice(allocator, &.{ "--lynz", p });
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
    }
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

fn cmdLsp(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !u8 {
    // Zig checks the pages too; the lyn-zig checkout (when found) also lets it check their types
    const lyn_root = findLynRoot(allocator, io, environ) catch null;
    defer if (lyn_root) |r| allocator.free(r);
    var srv = lsp_mod.LspServer.initHost(allocator, io, environ, lyn_root);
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

/// `ui:add`, `ui:export` and `ui:install`: what Studio's UI Components tab does too.
fn cmdUi(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const what = firstPositional(args, "");
    if (std.mem.eql(u8, cmd, "ui:add") and hasFlag(args, "--all")) {
        for (uikit.BUILTINS) |b| {
            var refusal: uikit.Refusal = .{ .a = a };
            const kit: uikit.Kit = .{ .a = a, .io = io, .dir = dir, .refusal = &refusal };
            const cfg = try kit.config();
            if (!hasFlag(args, "--force") and try kit.isInstalled(&cfg, b.name)) {
                try out.print("{s} is there already (--force writes over it)\n", .{b.name});
                continue;
            }
            const code = uiCommand(&kit, cmd, b.name, hasFlag(args, "--force"), out) catch |err| {
                try out.print("{s} failed: {s}\n", .{ cmd, if (err == error.Refused) refusal.message else @errorName(err) });
                return 1;
            };
            if (code != 0) return code;
        }
        return 0;
    }
    if (what.len == 0) {
        try out.print("Usage: lynz {s} {s}\n", .{ cmd, if (std.mem.eql(u8, cmd, "ui:add"))
            "<ComponentName> [--force], or --all (lynz ui:list names them)"
        else if (std.mem.eql(u8, cmd, "ui:export"))
            "<ComponentName or path/to/Component.lynz>"
        else
            "<bundle.lyn-ui.json> [--force]" });
        return 1;
    }
    var refusal: uikit.Refusal = .{ .a = a };
    const kit: uikit.Kit = .{ .a = a, .io = io, .dir = dir, .refusal = &refusal };
    return uiCommand(&kit, cmd, what, hasFlag(args, "--force"), out) catch |err| {
        try out.print("{s} failed: {s}\n", .{ cmd, if (err == error.Refused) refusal.message else @errorName(err) });
        return 1;
    };
}

fn uiCommand(kit: *const uikit.Kit, cmd: []const u8, what: []const u8, force: bool, out: *std.Io.Writer) !u8 {
    if (std.mem.eql(u8, cmd, "ui:add")) {
        try out.print("Installed {s} -> {s}\n", .{ what, try kit.add(what, force) });
        return 0;
    }
    if (std.mem.eql(u8, cmd, "ui:install")) {
        const raw = try std.Io.Dir.cwd().readFileAlloc(kit.io, what, kit.a, .limited(uikit.max_bundle_bytes));
        try out.print("Installed UI bundle -> {s}\n", .{try kit.installText(raw, force)});
        return 0;
    }
    const cfg = try kit.config();
    const is_file = source_file.is(what);
    const bundle = if (!is_file and !try kit.isInstalled(&cfg, what))
        try kit.exportBuiltin(uikit.findBuiltin(what) orelse return kit.refusal.no(404, "there is no component {s} in {s} or in the kit", .{ what, cfg.components_dir }))
    else
        try kit.exportOf(if (is_file) what else try kit.place(&cfg, what), .{});
    const file = try std.fmt.allocPrint(kit.a, "{s}.lyn-ui.json", .{bundle.object.get("name").?.string});
    try @import("../core/files.zig").replace(kit.io, try kit.path(file), try std.json.Stringify.valueAlloc(kit.a, bundle, .{ .whitespace = .indent_2 }));
    try out.print("Exported bundle -> {s}\n", .{file});
    return 0;
}

fn cmdMake(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const given = firstPositional(args, "");
    const for_page = std.mem.eql(u8, cmd, "make:page");
    if (given.len == 0) {
        try out.print("Usage: lynz {s} [--island] [--force]\n", .{if (for_page) "make:page <folder/name>" else "make:component <Name>"});
        return 1;
    }
    const is_page = for_page or std.mem.startsWith(u8, given, "pages/");
    const name = if (for_page and !std.mem.startsWith(u8, given, "pages/")) try std.fmt.allocPrint(a, "pages/{s}", .{given}) else given;
    const cfg = try project.ProjectConfig.loadOrDefault(a, io, dir);
    const file = componentPath(a, io, dir, &cfg, name) catch |err| {
        if (err == error.OutOfMemory) return err;
        try out.print("{s} is not a {s}\n", .{ given, if (for_page) "page's name: letters, digits, _ and /, like about or shop/list" else "component's name: letters, digits, _ and /, like Card or Admin/Card" });
        return 1;
    };
    const path = try std.fs.path.join(a, &.{ dir, file });
    try files.makeFolder(io, std.fs.path.dirname(path).?, .default_dir);
    const stem = std.fs.path.basename(name);
    const tpl = if (hasFlag(args, "--island"))
        try std.fmt.allocPrint(a,
            \\const lyn = @import("lyn");
            \\
            \\pub fn {s}() lyn.Node {{
            \\    var active = lyn.state(false);
            \\    return (<section><button onClick={{() => active = !active}}>Toggle {s}</button></section>);
            \\}}
            \\
        , .{ stem, stem })
    else if (is_page) blk: {
        const title = try scaffold.titleOf(a, stem);
        const called = try std.mem.replaceOwned(u8, a, title, " ", "");
        break :blk try std.fmt.allocPrint(a,
            \\const lyn = @import("lyn");
            \\
            \\pub fn {s}Page() lyn.Node {{
            \\    lyn.title("{s}");
            \\    return (<section><h1>{s}</h1></section>);
            \\}}
            \\
        , .{ called, title, title });
    } else try std.fmt.allocPrint(a,
        \\const lyn = @import("lyn");
        \\
        \\pub fn {s}() lyn.Node {{
        \\    return (<section><h2>{s}</h2></section>);
        \\}}
        \\
    , .{ stem, stem });
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = tpl, .flags = .{ .exclusive = !hasFlag(args, "--force") } }) catch |err| {
        try out.print("{s}: {s}\n", .{ file, if (err == error.PathAlreadyExists) "it is there already: not changed (--force overwrites it)" else @errorName(err) });
        return 1;
    };
    try out.print("Created {s}\n", .{file});
    if (is_page) try out.print("It is at /{s}\n", .{std.mem.trimEnd(u8, if (std.mem.eql(u8, stem, "index")) name["pages/".len .. name.len - "index".len] else name["pages/".len..], "/")});
    return 0;
}

/// Where `lynz make Admin/Card` goes: `Card` and `Admin/Card` into the components folder, `pages/x` and `components/x`
/// into those of the sources folder.
fn componentPath(a: std.mem.Allocator, io: std.Io, dir: []const u8, cfg: *const project.ProjectConfig, name: []const u8) ![]u8 {
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return error.BadName;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.BadName;
    }
    const stem = std.fs.path.basename(name);
    if (!std.ascii.isAlphabetic(stem[0]) or std.mem.indexOfScalar(u8, stem, '-') != null) return error.BadName;
    const folder, const rest = for ([_]struct { []const u8, ?[]const u8 }{ .{ "components/", cfg.components_dir }, .{ "pages/", cfg.pages_dir } }) |f| {
        if (f[1]) |to| if (std.mem.startsWith(u8, name, f[0])) break .{ to, name[f[0].len..] };
    } else .{ cfg.components_dir, name };
    return source_file.target(a, io, dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, rest }), cfg.extension);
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
    if (!try env.loadOrTell(io, env_path, out)) return 1;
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
        // (not with the `cwd` of `replace`, which Zig 0.17 leaves out on Linux: the app would look for its lyn.json and its
        // database in the folder where the command was typed)
        std.process.setCurrentPath(io, target) catch |err| {
            try out.print("could not open {s}: {s}\n", .{ target, @errorName(err) });
            return 1;
        };
        const err = std.process.replace(io, .{ .argv = argv.items });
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
    if (!try env.loadOrTell(io, try std.fs.path.join(a, &.{ target, ".env" }), out)) return 1;
    const cfg = try project.ProjectConfig.loadOrDefault(a, io, target);
    try tellAboutSettings(&cfg, null, out);
    const env_db: ?[]const u8 = blk: {
        if (environ) |e| if (e.get("DB_PATH")) |p| break :blk p;
        break :blk env.get("DB_PATH");
    };
    const db_path = (serve_mod.databaseFile(a, io, target, &cfg, env_db, out) catch |err| if (err == error.NotSqlite) return 1 else return err) orelse blk: {
        // (before lyn.json had a "database", this command made one of its own)
        const old = try std.fs.path.join(a, &.{ target, "app.db" });
        std.Io.Dir.cwd().access(io, old, .{}) catch {
            try out.writeAll("This project has no database: name one in lyn.json (\"database\": \"database/app.sqlite\") or with DB_PATH in .env.\n");
            return 1;
        };
        try out.writeAll("app.db is used as neither lyn.json nor DB_PATH names a database: add \"database\": \"app.db\" to lyn.json\n");
        break :blk old;
    };
    var conn = db_mod.Connection.openSqlite(gpa, db_path, true) catch |err| {
        try out.print("could not open the database {s}: {s}\n", .{ db_path, @errorName(err) });
        return 1;
    };
    defer conn.deinit();
    var mig = db_mod.Migrator.init(gpa, &conn);
    defer mig.deinit();
    const dir = try std.fs.path.join(a, &.{ target, cfg.migrations_dir });
    try mig.addDir(io, dir);

    if (mig.migrations.items.len == 0) try out.print("There are no migrations in {s} yet: lynz make:migration create_notes title:string writes one\n", .{dir});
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
    const name = mig.failed orelse {
        try out.print("the migrations could not be run: {s} ({s})\n", .{ conn.lastError(), @errorName(err) });
        return 1;
    };
    switch (err) {
        error.MigrationNotReversible => try out.print("{s} has no `-- down` part: nothing was rolled back for it.\n", .{name}),
        error.MigrationMissing => try out.print("the file of the applied migration {s} is gone: it can't be rolled back.\n", .{name}),
        else => try out.print("{s} failed and was undone: {s} ({s})\n", .{ name, conn.lastError(), @errorName(err) }),
    }
    return 1;
}

/// `lynz test`: the static checks, then `tests/*.zig` of the project, compiled against its app (`@import("app").spec`).
fn cmdTest(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    const check_rc = try cmdCheck(allocator, io, args, out, false);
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

test {
    _ = .{ demo_commands, make_mod, scaffold, @import("extension_tests.zig") };
}

test "cli version, help, ui:list, and check commands" {
    const allocator = std.testing.allocator;
    var w: std.Io.Writer.Allocating = .init(allocator);
    defer w.deinit();

    try std.testing.expectEqual(@as(u8, 0), try run(allocator, std.testing.io, &.{ "lynz", "version" }, &w.writer));
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "lynz v" ++ build_options.version) != null);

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

    // A name that nobody knows, and a file that isn't UTF-8 text or can't be read, are production too, and are told
    const Odd = struct { []const u8, bool, []const u8 };
    for ([_]Odd{
        .{ "APP_ENV=staging", true, "APP_ENV=staging counts as production" },
        .{ "LYN_ENV=\"pro\\ndution\"", true, "LYN_ENV=pro?dution counts as production" },
        .{ "APP_ENV=production# live", true, "APP_ENV=production# live counts" },
        .{ "APP_ENV=local\nNAME=Caf\xe9", true, "line 2 of .env" },
        .{ "NAME=Caf\xe9\nAPP_ENV=production", true, "" },
        .{ "LYN_ENV=\nAPP_ENV=Prod", true, "" },
        .{ "APP_ENV=Testing", false, "" },
        .{ "NAME=x", false, "" },
    }) |case| {
        var e = env_mod.Env.init(allocator);
        defer e.deinit();
        try e.parse(case[0]);
        const m = ServeMode.resolve(null, &e);
        try std.testing.expectEqual(case[1], m.production);
        var w: std.Io.Writer.Allocating = .init(allocator);
        defer w.deinit();
        try m.tellStage(&w.writer);
        if (case[2].len == 0) try std.testing.expectEqualStrings("", w.written()) else try std.testing.expect(std.mem.indexOf(u8, w.written(), case[2]) != null);
    }
    var gone = env_mod.Env.init(allocator);
    defer gone.deinit();
    try std.testing.expectError(error.EnvUnreadable, gone.parse("A\x00=\x00"));
    try std.testing.expect(ServeMode.resolve(null, &gone).production);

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

/// A command as the terminal gives it, and what it says.
const Said = struct {
    w: std.Io.Writer.Allocating,

    fn expect(self: *Said, code: u8, got: u8, words: []const []const u8) !void {
        errdefer std.debug.print("{s}\n", .{self.w.written()});
        try std.testing.expectEqual(code, got);
        for (words) |x| if (std.mem.indexOf(u8, self.w.written(), x) == null) {
            std.debug.print("not said: {s}\n", .{x});
            return error.TestUnexpectedResult;
        };
        self.w.clearRetainingCapacity();
    }
};

test "make and ui: write in the project's folders, once, and say what they can't do" {
    const t = std.testing;
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    const gpa = t.allocator;
    var said: Said = .{ .w = .init(kit.a) };
    const w = &said.w.writer;
    try box.put("lyn.json", "{\"sources\": \"web\", \"components\": \"web/parts\", \"pages\": \"web/site\"}");
    try said.expect(0, try cmdMake(gpa, t.io, kit.dir, "make:component", &.{"Admin/Card"}, w), &.{"Created web/parts/Admin/Card.lynz"});
    try said.expect(0, try cmdMake(gpa, t.io, kit.dir, "make:component", &.{ "components/Bell", "--island" }, w), &.{"Created web/parts/Bell.lynz"});
    try said.expect(0, try cmdMake(gpa, t.io, kit.dir, "make:component", &.{"pages/shop/list"}, w), &.{ "Created web/site/shop/list.lynz", "It is at /shop/list\n" });
    try said.expect(0, try cmdMake(gpa, t.io, kit.dir, "make:page", &.{"help/our_team"}, w), &.{ "Created web/site/help/our_team.lynz", "It is at /help/our_team\n" });
    try t.expect(std.mem.indexOf(u8, try box.read("web/site/help/our_team.lynz"), "pub fn OurTeamPage() lyn.Node {\n    lyn.title(\"Our Team\");") != null);
    try said.expect(0, try cmdMake(gpa, t.io, kit.dir, "make:page", &.{ "help/index", "--island" }, w), &.{"It is at /help\n"});
    try said.expect(1, try cmdMake(gpa, t.io, kit.dir, "make:page", &.{}, w), &.{"Usage: lynz make:page"});
    try said.expect(1, try cmdMake(gpa, t.io, kit.dir, "make:page", &.{"../x"}, w), &.{"../x is not a page's name"});
    try t.expect(std.mem.indexOf(u8, try box.read("web/parts/Bell.lynz"), "lyn.state(false)") != null);
    try said.expect(1, try cmdMake(gpa, t.io, kit.dir, "make:component", &.{"Bell"}, w), &.{ "web/parts/Bell.lynz: it is there already", "--force" });
    try said.expect(0, try cmdMake(gpa, t.io, kit.dir, "make:component", &.{ "Bell", "--force" }, w), &.{"Created"});
    try t.expect(std.mem.indexOf(u8, try box.read("web/parts/Bell.lynz"), "lyn.state") == null);
    try box.put("web/parts/file", "");
    try said.expect(1, try cmdMake(gpa, t.io, kit.dir, "make:component", &.{}, w), &.{"Usage: lynz make"});
    for ([_][]const u8{ "../Card", "/etc/Card", "a//b", "Card.lynz", "a-b", "1st", "Caf\u{e9}", "a\nb", "x\x00" }) |bad| try said.expect(1, try cmdMake(gpa, t.io, kit.dir, "make:component", &.{bad}, w), &.{"is not a component's name"});

    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:add", &.{}, w), &.{"Usage: lynz ui:add <ComponentName>"});
    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:export", &.{}, w), &.{"Usage: lynz ui:export"});
    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:install", &.{}, w), &.{"Usage: lynz ui:install"});
    try said.expect(0, try cmdUi(gpa, t.io, kit.dir, "ui:add", &.{"modal"}, w), &.{"-> web/parts/Modal.lynz"});
    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:add", &.{"Modal"}, w), &.{"ui:add failed: "});
    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:add", &.{"Nothing"}, w), &.{"ui:add failed: "});
    try said.expect(0, try cmdUi(gpa, t.io, kit.dir, "ui:add", &.{"--all"}, w), &.{ "-> web/parts/DataTable.lynz", "Modal is there already" });
    try std.Io.Dir.cwd().deleteFile(t.io, try kit.path("web/parts/Pagination.lynz"));
    // One of the project, by its name or its file, and one of the kit that isn't in the project
    try said.expect(0, try cmdUi(gpa, t.io, kit.dir, "ui:export", &.{"Modal"}, w), &.{"Exported bundle -> Modal.lyn-ui.json"});
    try said.expect(0, try cmdUi(gpa, t.io, kit.dir, "ui:export", &.{"web/parts/Bell.lynz"}, w), &.{"Exported bundle -> Bell.lyn-ui.json"});
    try said.expect(0, try cmdUi(gpa, t.io, kit.dir, "ui:export", &.{"Pagination"}, w), &.{"Exported bundle -> Pagination.lyn-ui.json"});
    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:export", &.{"Nothing"}, w), &.{ "there is no component Nothing", "web/parts" });
    try t.expect(std.mem.indexOf(u8, try box.read("Pagination.lyn-ui.json"), "\"lyn-ui/v1\"") != null);
    const bundle = try kit.path("Pagination.lyn-ui.json");
    try said.expect(0, try cmdUi(gpa, t.io, kit.dir, "ui:install", &.{bundle}, w), &.{"Installed UI bundle -> web/parts/Pagination.lynz"});
    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:install", &.{bundle}, w), &.{"ui:install failed: "});
    try said.expect(0, try cmdUi(gpa, t.io, kit.dir, "ui:install", &.{ bundle, "--force" }, w), &.{"Installed"});
    try said.expect(1, try cmdUi(gpa, t.io, kit.dir, "ui:install", &.{"none.json"}, w), &.{"FileNotFound"});
}

test "commands and options that there aren't, and folders without an app: said, and nothing is made" {
    const t = std.testing;
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    var said: Said = .{ .w = .init(kit.a) };
    const w = &said.w.writer;
    const gpa = t.allocator;
    try said.expect(1, try run(gpa, t.io, &.{ "lynz", "make:cruud", "x" }, w), &.{ "Unknown command: make:cruud. There are new, serve, ", "(see lynz help)" });
    try said.expect(1, try run(gpa, t.io, &.{ "lynz", "serve", kit.dir, "--prot=80" }, w), &.{"Unknown option --prot=80 for lynz serve. There are --host=, --port=, "});
    try said.expect(1, try run(gpa, t.io, &.{ "lynz", "new", try kit.path("x"), "--sass" }, w), &.{"Unknown option --sass for lynz new"});
    try t.expectEqual(null, files.kindOf(t.io, try kit.path("x")));
    for ([_][]const u8{ "help", "--help", "-h" }) |h| try said.expect(0, try run(gpa, t.io, &.{ "lynz", h }, w), &.{ "make:page", "schedule:run", "queue:work" });
    try said.expect(0, try run(gpa, t.io, &.{ "lynz", "serve", "--help" }, w), &.{"Usage:"});
    // (every command that the help names is one, and the other way round)
    try printHelp(w);
    for (command_line.commands) |c| {
        errdefer std.debug.print("{s}\n", .{c.name});
        const colon = std.mem.indexOfScalar(u8, c.name, ':');
        try t.expect(std.mem.indexOf(u8, said.w.written(), c.name) != null or std.mem.indexOf(u8, said.w.written(), try std.fmt.allocPrint(kit.a, "|{s}", .{c.name[colon.? + 1 ..]})) != null);
    }
    said.w.clearRetainingCapacity();
    for ([_][]const u8{ "check", "list", "serve", "dev", "build", "test", "clear", "migrate", "migrate:status", "migrate:rollback", "queue:work", "schedule:list", "split:plan" }) |c| {
        errdefer std.debug.print("{s}\n", .{c});
        try said.expect(1, try run(gpa, t.io, &.{ "lynz", c, kit.dir }, w), &.{ "There is no lyn.json in ", " or above: ", " new my-app makes an app" });
        try said.expect(1, try run(gpa, t.io, &.{ "lynz", c, "/no/such/folder" }, w), &.{"There is no lyn.json in /no/such/folder or above"});
    }
    var d = try std.Io.Dir.cwd().openDir(t.io, kit.dir, .{ .iterate = true });
    defer d.close(t.io);
    var it = d.iterate();
    try t.expectEqual(null, try it.next(t.io));
    // From a folder of the app, it is about the app
    try box.put("lyn.json", "{}");
    try box.put("ui/pages/index.lynz", "const lyn = @import(\"lyn\");\npub fn Index() lyn.Node { return (<main>x</main>); }\n");
    try said.expect(0, try run(gpa, t.io, &.{ "lynz", "list", try kit.path("ui/pages"), "--json" }, w), &.{"\"Index\""});
    try said.expect(0, try run(gpa, t.io, &.{ "lynz", "check", kit.dir }, w), &.{ "OK: 0 diagnostics", "when the app is built" });
}

test "migrate: the project's database, an older project's, and none" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const t = std.testing;
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    const gpa = t.allocator;
    var said: Said = .{ .w = .init(kit.a) };
    const w = &said.w.writer;
    const dir = kit.dir;
    var environ = std.process.Environ.Map.init(kit.a);
    try said.expect(1, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{ "There is no lyn.json in ", " new my-app makes an app" });
    try box.put("ui/x.lynz", "");
    try said.expect(1, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{"This project has no database"});
    try box.put("migrations/001_a.sql", "-- up\r\nCREATE TABLE a (id INTEGER);\r\n-- down\r\nDROP TABLE a;\r\n");
    try box.put("app.db", "");
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate:status", dir }, w, &environ), &.{ "migrations/ is now database/migrations/", "app.db is used as neither", "pending            001_a", "1 pending" });
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{"Applied 1 migration"});
    try box.put("lyn.json", "{\"database\": \"database/app.sqlite\", \"migrations\": \"migrations\", \"port\": \"x\"}");
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{ "\"port\" has to be a number", "Applied 1 migration", "database/app.sqlite" });
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{"Applied 0 migration"});
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate:status", dir }, w, &environ), &.{ "applied (batch 1)  001_a", "0 pending" });
    try said.expect(1, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate:rollback", dir, "--steps", "all" }, w, &environ), &.{"--steps is a number"});
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate:rollback", dir }, w, &environ), &.{"1"});
    // One that fails is named, whatever is wrong with it
    try box.put("migrations/002_b.sql", "CREATE TABLE b (id INTEGER);\nINSERT INTO nowhere VALUES (1);\n");
    try said.expect(1, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{"002_b.sql failed and was undone: no such table: nowhere"});
    try box.put("migrations/002_b.sql", "CREATE TABLE b (id INTEGER);\n");
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{"Applied 1 migration"});
    try said.expect(1, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate:rollback", dir }, w, &environ), &.{"002_b.sql has no `-- down` part"});
    try std.Io.Dir.cwd().deleteFile(t.io, try kit.path("migrations/002_b.sql"));
    try said.expect(1, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate:rollback", dir }, w, &environ), &.{"the file of the applied migration 002_b.sql is gone"});
    // What the environment names comes first, then .env
    try box.put(".env", "DB_PATH=from-env.db\n");
    try said.expect(0, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{"from-env.db"});
    try environ.put("DB_PATH", "database");
    try said.expect(1, try runWithEnv(gpa, t.io, &.{ "lynz", "migrate", dir }, w, &environ), &.{"could not open the database"});
}

test "clear never deletes the app" {
    const t = std.testing;
    const own = [_][]const u8{ ".env", ".git/HEAD", "app/boot.zig", "app/src/tax.zig", "app/gen/a.zig", "bin/run.sh", "data/prices.csv", "database/app.sqlite", "database/migrations/001_a.sql", "public/a.css", "storage/a.pdf", "ui/pages/index.lynz" };
    const Case = struct { cache: []const u8, holds: []const u8 };
    for ([_]Case{
        .{ .cache = ".", .holds = "the app itself" },            .{ .cache = "./", .holds = "the app itself" },
        .{ .cache = "..", .holds = "the app itself" },           .{ .cache = "ui/..", .holds = "the app itself" },
        .{ .cache = "ABSOLUTE", .holds = "the app itself" },     .{ .cache = "self", .holds = "the app itself" },
        .{ .cache = "ui", .holds = "the app's ui" },             .{ .cache = "ui/", .holds = "the app's ui" },
        .{ .cache = "ui/pages", .holds = "the app's ui/pages" }, .{ .cache = "public", .holds = "the app's public" },
        .{ .cache = "to-public", .holds = "the app's public" },  .{ .cache = "database", .holds = "the app's database" },
        .{ .cache = "app", .holds = "the app's app" },           .{ .cache = "storage", .holds = "the app's storage" },
        .{ .cache = ".git", .holds = "the app's .git" },
    }) |c| {
        var box: uikit.Sandbox = undefined;
        const kit = try box.init();
        defer box.deinit();
        var said: Said = .{ .w = .init(kit.a) };
        for (own) |f| try box.put(f, f);
        try box.tmp.dir.symLink(t.io, ".", "self", .{ .is_directory = true });
        try box.tmp.dir.symLink(t.io, "public", "to-public", .{ .is_directory = true });
        const cache = if (std.mem.eql(u8, c.cache, "ABSOLUTE")) try std.Io.Dir.cwd().realPathFileAlloc(t.io, kit.dir, kit.a) else c.cache;
        try box.put("lyn.json", try std.fmt.allocPrint(kit.a, "{{\"bootstrap\": \"app/boot.zig\", \"database\": \"database/app.sqlite\", \"cache\": \"{s}\"}}", .{cache}));
        const why = try std.fmt.allocPrint(kit.a, "lyn.json's \"cache\" is {s}, which holds {s}", .{ std.mem.trimEnd(u8, cache, "/"), c.holds });
        try said.expect(1, try cmdClear(t.allocator, t.io, &.{kit.dir}, &said.w.writer), &.{ why, ": nothing was deleted" });
        for (own) |f| try t.expectEqualStrings(f, try box.read(f));
    }
}

test "clear deletes what lynz made, and leaves what others have in the folder" {
    const t = std.testing;
    const made = [_][]const u8{ "app/build.zig", "app/main.zig", "app/build.zig.zon", "app/gen/pages/index.zig", "app/src/lyn.json", "app/status/build.txt", "app/zig-out/bin/app", "app/.zig-cache/x/y", "app.lock", "studio-compile.json", "remote-ui-0123456789abcdef.json", "studio-demos/0123456789abcdef.html", "demo-zig/runs", "studio/on.json", "studio/schedule.json", "studio/mail/1766580000000000-0a1b2c3d.json" };
    const others = [_][]const u8{ "mine.txt", "app/notes.txt", "studio/mail/letter.json", "studio-demos/index.html", "remote-ui-mine.json", "data/a.csv" };
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    var said: Said = .{ .w = .init(kit.a) };
    const w = &said.w.writer;
    const there = struct {
        fn f(k: uikit.Kit, dir: []const u8, name: []const u8) !bool {
            return files.kindOf(k.io, try k.path(try std.fs.path.join(k.a, &.{ dir, name }))) != null;
        }
    }.f;
    try box.put("outside/letter.txt", "mum");
    for ([_][]const u8{ "tmp/lyn", "to-shared", ".lyn-cache" }) |cache| {
        const folder = if (std.mem.eql(u8, cache, "to-shared")) "shared" else cache;
        try box.put("lyn.json", try std.fmt.allocPrint(kit.a, "{{\"cache\": \"{s}\"}}", .{cache}));
        try said.expect(0, try cmdClear(t.allocator, t.io, &.{kit.dir}, w), &.{"Cleared "}); // it isn't there yet
        for (made ++ others) |f| try box.put(try std.fs.path.join(kit.a, &.{ folder, f }), if (std.mem.eql(u8, f, "app/build.zig")) cache_folder.made_by else "x");
        if (folder.ptr != cache.ptr) try box.tmp.dir.symLink(t.io, folder, cache, .{ .is_directory = true });
        try box.tmp.dir.symLink(t.io, try kit.a.dupe(u8, if (std.mem.eql(u8, folder, "tmp/lyn")) "../../../../outside" else "../../../outside"), try std.fs.path.join(kit.a, &.{ folder, "app/gen/link" }), .{ .is_directory = true });
        try said.expect(0, try cmdClear(t.allocator, t.io, &.{kit.dir}, w), &.{"Cleared "});
        for (made) |f| try t.expect(!try there(kit, folder, f));
        const whole = std.mem.eql(u8, cache, ".lyn-cache");
        for (others) |f| try t.expectEqual(!whole, try there(kit, folder, f));
        try t.expectEqual(!whole, try there(kit, "", cache)); // (a link stays, too)
        try t.expectEqualStrings("mum", try box.read("outside/letter.txt"));
    }
    // A folder of Lyn's alone goes with what is in it; without lynz's build.zig, `app` is somebody else's
    try box.put("lyn.json", "{\"cache\": \"alone\"}");
    try box.put("alone/app.lock", "");
    try said.expect(0, try cmdClear(t.allocator, t.io, &.{kit.dir}, w), &.{});
    try t.expect(!try there(kit, "", "alone"));
    try box.put("alone/app/gen/theirs.zig", "x");
    try said.expect(0, try cmdClear(t.allocator, t.io, &.{kit.dir}, w), &.{});
    try t.expect(try there(kit, "alone", "app/gen/theirs.zig"));
    // A build doesn't empty it either, nor does --app-out
    try box.put("ui/pages/index.lynz", "const lyn = @import(\"lyn\");\npub fn Index() lyn.Node {\n    return (<main>Home</main>);\n}\n");
    var environ = std.process.Environ.Map.init(kit.a);
    try environ.put("LYN_ZIG_ROOT", ".");
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "cache", kit.dir }, w, &environ), &.{"alone/app has code that lynz didn't make"});
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "compile", kit.dir, "--app-out", try kit.path("alone/app") }, w, &environ), &.{"has code that lynz didn't make"});
    try t.expect(try there(kit, "alone", "app/gen/theirs.zig"));
    // What can't be deleted is named
    try box.put(".lyn-cache/app/gen/a.zig", "x");
    try box.put("lyn.json", "{}");
    var locked = try std.Io.Dir.cwd().openDir(t.io, try kit.path(".lyn-cache/app/gen"), .{ .iterate = true });
    defer locked.close(t.io);
    try locked.setPermissions(t.io, .fromMode(0o500));
    defer locked.setPermissions(t.io, .fromMode(0o700)) catch {};
    if (locked.createFile(t.io, "b", .{})) |f| f.close(t.io) else |_| // (root can)
    try said.expect(1, try cmdClear(t.allocator, t.io, &.{kit.dir}, w), &.{ "app/gen/a.zig", "can't be deleted" });
}

test "lynz serve that can't start says why, before it builds" {
    const t = std.testing;
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    var said: Said = .{ .w = .init(kit.a) };
    const w = &said.w.writer;
    var environ = std.process.Environ.Map.init(kit.a);
    try environ.put("LYN_ZIG_ROOT", ".");
    try box.put("lyn.json", "{\"name\": 7, \"port\": 0}");
    var server = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(t.io, .{});
    defer server.deinit(t.io);
    const port = try std.fmt.allocPrint(kit.a, "{d}", .{server.socket.address.getPort()});
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "serve", kit.dir, "--port", port }, w, &environ), &.{ "\"name\" has to be a text", "\"port\" has to be a number", "is in use by another program" });
    try environ.put("APP_PORT", port);
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "serve", kit.dir }, w, &environ), &.{"is in use by another program"});
    try environ.put("LYN_ENV", "production");
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "serve", kit.dir }, w, &environ), &.{"APP_KEY must be set to at least 32 random bytes"});
    // The commands behind Studio's demos, called by hand
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "demo:render" }, w, &environ), &.{});
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "demo:build", kit.dir, "--cache", "relative" }, w, &environ), &.{});
    try said.expect(1, try runWithEnv(t.allocator, t.io, &.{ "lynz", "demo:run", "relative" }, w, &environ), &.{});
}

test "an app of every kind of file is built, and what stops one is said" {
    const t = std.testing;
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    var said: Said = .{ .w = .init(kit.a) };
    const w = &said.w.writer;
    var environ = try t.environ.createMap(kit.a);
    try environ.put("LYN_ZIG_ROOT", ".");
    const args = [_][]const u8{ "lynz", "build", kit.dir, "--optimize", "Debug", "--out", "made here" };
    try box.put("lyn.json", "{\"bootstrap\": 7}");
    try said.expect(1, try runWithEnv(t.allocator, t.io, &args, w, &environ), &.{"\"bootstrap\" has to be the path of a Zig file"});
    try box.put("lyn.json", "{\"bootstrap\": \"app/boot.zig\"}");
    try box.put("ui/pages/index.lynz", "pub fn Index() lyn.Node { return (<main>Home</main>); }\n");
    try said.expect(1, try runWithEnv(t.allocator, t.io, &args, w, &environ), &.{"BootstrapNotFound"});
    try box.put("lyn.json", "{\"name\": \"Made\"}");
    // A file is where the cache folder should be
    std.Io.Dir.cwd().deleteTree(t.io, try kit.path(".lyn-cache")) catch {};
    try box.put(".lyn-cache", "");
    try said.expect(1, try runWithEnv(t.allocator, t.io, &args, w, &environ), &.{"could not write in the cache folder"});
    try std.Io.Dir.cwd().deleteFile(t.io, try kit.path(".lyn-cache"));

    try box.put("ui/pages/layout.lynz", "const lyn = @import(\"lyn\");\npub fn Layout(children: lyn.Node) lyn.Node {\n    return (<body>{children}</body>);\n}\n");
    try box.put("ui/pages/staff/layout.lzig", "const lyn = @import(\"lyn\");\npub fn Layout(children: lyn.Node) !lyn.Node {\n    return (<aside>{children}</aside>);\n}\n");
    try box.put("ui/pages/staff/index.lynz", "const lyn = @import(\"lyn\");\npub fn Staff() lyn.Node {\n    return (<main>Staff</main>);\n}\n");
    try box.put("ui/pages/index.lynz", "const lyn = @import(\"lyn\");\npub fn Index() lyn.Node {\n    return (<main>\n        <b>{wrong}</b>\n    </main>);\n}\n");
    try box.put("ui/admin/tools.lzig",
        \\const lyn = @import("lyn");
        \\//lyn:admin group=Tools type=action
        \\pub fn tidy() bool {
        \\    return true;
        \\}
        \\//lyn:admin group=Tools type=stats
        \\pub fn load() !struct { users: i64 } {
        \\    return .{ .users = 3 };
        \\}
        \\
    );
    try said.expect(1, try runWithEnv(t.allocator, t.io, &args, w, &environ), &.{ "ui/pages/index.lynz:4:13: error: ", "wrong", "\n    <b>{wrong}</b>\n" });
    try box.put("ui/pages/index.lynz", "const lyn = @import(\"lyn\");\npub fn Index() lyn.Node {\n    return (<main>Home</main>);\n}\n");
    try said.expect(0, try runWithEnv(t.allocator, t.io, &args, w, &environ), &.{ "Built ", "made here/app" });
    // The memory is full while Zig builds with debug information, or without it too
    for ([_][]const u8{ "case \"$*\" in *-Dstrip=true*) mkdir -p zig-out/bin; echo light > zig-out/bin/app; exit 0;; esac\n", "" }, 0..) |light, code| {
        const text = try std.fmt.allocPrint(kit.a, "#!/bin/sh\n{s}echo 'error: process terminated with signal KILL' >&2\nexit 1\n", .{light});
        try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try kit.path("zig.sh"), .data = text, .flags = .{ .permissions = .fromMode(0o755) } });
        const script = try std.Io.Dir.cwd().realPathFileAlloc(t.io, try kit.path("zig.sh"), kit.a);
        var other = try environ.clone(kit.a);
        try other.put("ZIG", script);
        const release = [_][]const u8{ "lynz", "build", kit.dir, "--out", "light" };
        try said.expect(@intCast(code), try runWithEnv(t.allocator, t.io, &release, w, &other), &.{if (code == 0) "light/app" else "because the memory was full: an app needs about 2 GB"});
        try t.expectEqualStrings("light\n", try box.read("light/app"));
    }
    // Studio's Overview reads what the build noted
    const last = try std.json.parseFromSliceLeaky(studio_mod.LastCompile, kit.a, try box.read(".lyn-cache/studio-compile.json"), .{});
    try t.expectEqual(@as(usize, 5), last.totalFiles);
    try t.expect(last.durationMs > 0 and last.time.len == 8 and last.timestamp > 1_700_000_000);
    const made = try std.process.run(kit.a, t.io, .{ .argv = &.{ try std.Io.Dir.cwd().realPathFileAlloc(t.io, try kit.path("made here/app"), kit.a), "schedule:list" }, .cwd = .{ .path = kit.dir } });
    errdefer std.debug.print("{s}{s}\n", .{ made.stdout, made.stderr });
    try t.expect(made.term == .exited and made.term.exited == 0);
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
    var access: serve_mod.Access = .{ .admin = &adm };
    app.rpc.setGuard(serve_mod.Access.guard, &access);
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
    try login.addHeader("X-Lyn-Admin", "1");
    login.body = "{\"username\":\"admin\",\"password\":\"correct horse battery staple\"}";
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
