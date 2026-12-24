//! The page of a demo in Studio's Online Explorer. The component and its example come from a repository, so this is somebody
//! else's code, and nothing of it is compiled or run in this process, or becomes a part of the project:
//!
//! - `lynz demo:render` (`cli/demo.zig`) makes a program of the two, in a new folder of its own among the temporary ones, and
//!   runs it, once. It gets only what it needs of the environment (no `.env`, no keys, no tokens), a time limit and a limit
//!   on what it writes, and whatever it started ends with it;
//! - what a demo is made of is looked at before it is compiled: what it may use is a list (`demo_rules.zig`);
//! - the compiler and the program run in a sandbox (`sandbox.zig`). The compiler reads what it needs for this, and nothing
//!   else; the program reads nothing. Neither has a network, or another program;
//! - one is made at a time.
//!
//! It is a layer, not a container: Studio asks before it runs what isn't of the default repository, and the browser shows
//! the page in a frame of an origin of its own (`headers`).
const std = @import("std");
const builtin = @import("builtin");
const uikit = @import("../ui/uikit.zig");
const files = @import("../core/files.zig");
const runtime = @import("../runtime/embed.zig");
const sync = @import("../core/sync.zig");
const limited = @import("sandbox.zig").limited;

const Allocator = std.mem.Allocator;
const Kit = uikit.Kit;

/// Of whatever a demo answers. `sandbox` gives it an origin of its own, also when its address is opened outside the frame.
pub const headers = [_][2][]const u8{
    .{ "Cache-Control", "no-store" },
    .{ "Content-Security-Policy", "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'" },
    .{ "Referrer-Policy", "no-referrer" },
    .{ "X-Content-Type-Options", "nosniff" },
    .{ "X-Frame-Options", "SAMEORIGIN" },
};

/// All of it. The program itself gets `render_ms` of this; the rest is for the compiler.
const build_ms = 300_000;
pub const render_ms = 10_000;
pub const max_page = 5 * 1024 * 1024;
/// How many pages stay in the cache folder
const kept_pages = 20;

/// What the program shows: the third file, next to the component and the example.
pub const page_source = "const lyn = @import(\"lyn\");\n\npub fn LynStudioDemoPage() lyn.Node {\n    return (<Demo />);\n}\n";

/// What of the environment `lynz` and the compiler get, when it is there.
const passed_on = [_][]const u8{ "PATH", "ZIG", "ZIG_LIB_DIR", "LYN_ZIG_ROOT" };

var building: sync.Mutex = .{};

/// The HTML of the example's component `Demo`. `lynz` is the program that serves the project (null: nobody said).
pub fn page(k: Kit, lynz: ?[]const u8, environ: ?*const std.process.Environ.Map, component: []const u8, example: []const u8, title: []const u8) ![]const u8 {
    const a = k.a;
    const cfg = try k.config();
    const demos = try k.path(try std.fmt.allocPrint(a, "{s}/studio-demos", .{cfg.cache_dir}));
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ @import("lyn_build_options").version, component, example, title }) |part| {
        h.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, part.len)));
        h.update(part);
    }
    const key = std.fmt.bytesToHex(h.finalResult(), .lower);
    const kept = try std.fmt.allocPrint(a, "{s}/{s}.html", .{ demos, key[0..32] });
    if (files.kindOf(k.io, kept) == .file) if (files.read(a, k.io, kept, 2 * max_page)) |html| return html else |_| {};

    for (try uikit.componentsOf(a, example)) |c| {
        if (std.mem.eql(u8, c, "Demo")) break;
    } else return k.refusal.no(500, "The demo has no component Demo", .{});
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return k.refusal.no(500, "A demo is somebody else's program, and on this system lynz can't keep it from the network and your files: look at its source, or run it on macOS or Linux.", .{});
    const exe = lynz orelse return k.refusal.no(500, "Demos are made by lynz: start the app with lynz serve.", .{});
    if (!building.tryLock()) return k.refusal.no(500, "Another demo is being made. Try again in a moment.", .{});
    defer building.unlock();

    const cwd = std.Io.Dir.cwd();
    const dir = try newFolder(k, @import("../core/running.zig").setting("TMPDIR") orelse "/tmp");
    defer cwd.deleteTree(k.io, dir) catch {};
    for ([_][2][]const u8{ .{ "component.lynz", component }, .{ "demo.lynz", example }, .{ "title", title } }) |f| try files.replace(k.io, try std.fs.path.join(a, &.{ dir, f[0] }), f[1]);
    // (what the compiler keeps, so that the next demo takes seconds)
    const cache = try k.path(try std.fmt.allocPrint(a, "{s}/demo-zig", .{cfg.cache_dir}));
    try cwd.createDirPath(k.io, cache);
    const real_cache = try cwd.realPathFileAlloc(k.io, cache, a);

    var env = std.process.Environ.Map.init(a);
    if (environ) |given| for (passed_on) |key_| if (given.get(key_)) |v| try env.put(key_, v);
    for ([_][]const u8{ "HOME", "TMPDIR" }) |key_| try env.put(key_, dir);
    try env.put("LANG", "C.UTF-8");
    try env.put("ZIG_GLOBAL_CACHE_DIR", real_cache);
    const done = try limited(a, k.io, .{ .argv = &.{ exe, "demo:render", dir, "--cache", real_cache }, .cwd = dir, .env = &env, .ms = build_ms, .bytes = max_page });
    // (what a program says of itself names its folder)
    const said = try std.mem.replaceOwned(u8, a, std.mem.trim(u8, done.err, " \r\n"), dir, "");
    switch (done.end) {
        .time => return k.refusal.no(500, "The demo took longer than {d} seconds, so it was stopped", .{build_ms / 1000}),
        .bytes => return k.refusal.no(500, "The demo wrote more than {d} MB, so it was stopped", .{max_page / 1024 / 1024}),
        .memory, .failed => return k.refusal.no(500, "{s}", .{if (said.len > 0) said else "The demo doesn't work, and says nothing about it"}),
        .ok => {},
    }
    const html = try selfContained(a, done.out);
    files.replace(k.io, kept, html) catch {};
    forgetOld(k, demos);
    return html;
}

const folder_name = "lyn-demo-";

/// A folder that nobody else can look into, with a name that nobody else knows.
fn newFolder(k: Kit, tmp: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    forgetDead(k, tmp);
    var random: [12]u8 = undefined;
    try k.io.randomSecure(&random);
    const dir = try std.fmt.allocPrint(k.a, "{s}/" ++ folder_name ++ "{s}", .{ std.mem.trimEnd(u8, tmp, "/"), &std.fmt.bytesToHex(random, .lower) });
    cwd.createDir(k.io, dir, @fromBackingInt(0o700)) catch |err| return k.refusal.no(500, "There is no folder for the demo: {s}", .{@errorName(err)});
    // (macOS's /tmp is a link, and what limits the demo goes by real paths)
    return cwd.realPathFileAlloc(k.io, dir, k.a);
}

/// Takes away the folders of demos whose server ended before they did. (None takes an hour.)
fn forgetDead(k: Kit, tmp: []const u8) void {
    var d = std.Io.Dir.cwd().openDir(k.io, tmp, .{ .iterate = true }) catch return;
    defer d.close(k.io);
    const an_hour_ago = std.Io.Clock.real.now(k.io).nanoseconds - std.time.ns_per_hour;
    var dead: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(k.io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, folder_name)) continue;
        const s = d.statFile(k.io, e.name, .{ .follow_symlinks = false }) catch continue;
        if (s.kind == .directory and s.mtime.nanoseconds < an_hour_ago) dead.append(k.a, k.a.dupe(u8, e.name) catch return) catch return;
    }
    for (dead.items) |name| d.deleteTree(k.io, name) catch {};
}

/// The page with its script in it: the frame has another origin, and needs nothing of the app.
fn selfContained(a: Allocator, given: []const u8) ![]const u8 {
    var html = given;
    if (std.mem.indexOf(u8, html, " data-lyn-runtime")) |mark| if (std.mem.lastIndexOf(u8, html[0..mark], "<script")) |start| {
        if (std.mem.indexOfPos(u8, html, mark, "</script>")) |end| {
            const js = try std.mem.replaceOwned(u8, a, runtime.coreScript(), "</script", "<\\/script");
            html = try std.mem.concat(a, u8, &.{ html[0..start], "<script data-lyn-runtime>", js, html[end..] });
        }
    };
    const at = std.mem.indexOf(u8, html, "<body>") orelse return html;
    return std.mem.concat(a, u8, &.{ html[0..at], "<body style=\"margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif\">", html[at + "<body>".len ..] });
}

/// Keeps the pages that were made last. Another one is made again when somebody looks at it.
fn forgetOld(k: Kit, demos: []const u8) void {
    const Made = struct { name: []const u8, at: i96 };
    var all: std.ArrayList(Made) = .empty;
    var d = std.Io.Dir.cwd().openDir(k.io, demos, .{ .iterate = true }) catch return;
    defer d.close(k.io);
    var it = d.iterate();
    while (it.next(k.io) catch return) |e| {
        if (e.name.len != 32 + ".html".len or !std.mem.endsWith(u8, e.name, ".html")) continue; // not a page of ours
        const s = d.statFile(k.io, e.name, .{ .follow_symlinks = false }) catch continue;
        all.append(k.a, .{ .name = k.a.dupe(u8, e.name) catch return, .at = s.mtime.nanoseconds }) catch return;
    }
    std.mem.sort(Made, all.items, {}, struct {
        fn f(_: void, x: Made, y: Made) bool {
            return x.at > y.at;
        }
    }.f);
    for (all.items, 0..) |m, i| if (i >= kept_pages) d.deleteFile(k.io, m.name) catch {};
}

const T = std.testing;

/// `lynz`, as a script that does what the test wants to see handled.
fn fake(box: *uikit.Sandbox, script: []const u8) ![]const u8 {
    const a = box.arena.allocator();
    try box.put("lynz", try std.mem.concat(a, u8, &.{ "#!/bin/sh\n", script }));
    const at = try std.Io.Dir.cwd().realPathFileAlloc(T.io, try std.fs.path.join(a, &.{ box.dir, "lynz" }), a);
    if (std.posix.system.chmod(try a.dupeSentinel(u8, at, 0), 0o755) != 0) return error.Chmod;
    return at;
}

const demo_source = "const lyn = @import(\"lyn\");\npub fn Demo() lyn.Node {\n    return (<b>x</b>);\n}\n";

test "a demo is made in a folder of its own, without the app's environment, once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    const a = box.arena.allocator();
    var env = std.process.Environ.Map.init(T.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("APP_KEY", "4711-app-key");
    try env.put("AWS_SECRET_ACCESS_KEY", "4711-aws");
    const lynz = try fake(&box,
        \\echo "<html><body><p>`env | sort | tr '\n' ' '`</p><p>$*</p><p>`cat component.lynz demo.lynz title | tr '<' '['`</p>"
        \\echo '<script src="/_lyn/lyn.js?v=1" data-lyn-runtime></script></body></html>'
        \\ls -ld . | cut -c1-10
        \\date +%N >> "$4/runs"
        \\
    );
    const html = try page(k, lynz, &env, "// the component\n", demo_source, "Card \"</script>\"");
    try T.expect(std.mem.indexOf(u8, html, "4711") == null);
    for ([_][]const u8{ "PATH=/usr/bin:/bin", "LANG=C.UTF-8", "HOME=", "ZIG_GLOBAL_CACHE_DIR=", "demo:render ", "// the component", "drwx------", "<body style=\"margin:0;" }) |x| try T.expect(std.mem.indexOf(u8, html, x) != null);
    try T.expect(std.mem.indexOf(u8, html, "src=\"/_lyn") == null and std.mem.indexOf(u8, html, "<script data-lyn-runtime>") != null);
    // Made already: nothing runs for it (and another title is another page)
    try T.expectEqualStrings(html, try page(k, null, null, "// the component\n", demo_source, "Card \"</script>\""));
    // And so is every other part, wherever one ends and the next begins
    for ([_][3][]const u8{ .{ "// the component\n", demo_source, "Another" }, .{ "// The component\n", demo_source, "Another" }, .{ "", demo_source ++ "//x", "y" }, .{ "", demo_source ++ "//", "xy" } }) |x| _ = try page(k, lynz, &env, x[0], x[1], x[2]);
    try T.expectEqual(@as(usize, 5), std.mem.count(u8, try box.read(".lyn-cache/demo-zig/runs"), "\n"));
    // Nothing of it stays in the temporary folder
    const start = std.mem.indexOf(u8, html, "HOME=").? + 5;
    const dir = html[start..std.mem.indexOfScalarPos(u8, html, start, ' ').?];
    try T.expectEqual(null, files.kindOf(T.io, dir));

    // The newest pages are kept
    for (0..kept_pages + 4) |i| try box.put(try std.fmt.allocPrint(a, ".lyn-cache/studio-demos/{d:0>32}.html", .{i}), "x");
    _ = try page(k, lynz, &env, "// a third one\n", demo_source, "Third");
    var d = try std.Io.Dir.cwd().openDir(T.io, try std.fs.path.join(a, &.{ box.dir, ".lyn-cache/studio-demos" }), .{ .iterate = true });
    defer d.close(T.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(T.io)) |_| n += 1;
    try T.expectEqual(@as(usize, kept_pages), n);
}

test "the folder of a demo whose server ended is taken away by a later one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    for ([_][]const u8{ "lyn-demo-1/zig-out/demo", "lyn-demo-2/component.lynz", "lyn-dem-3/x", "elsewhere/kept.txt" }) |file| try box.put(file, "x");
    var d = try std.Io.Dir.cwd().openDir(T.io, box.dir, .{});
    defer d.close(T.io);
    try d.symLink(T.io, "elsewhere", "lyn-demo-link", .{ .is_directory = true });
    const old: std.Io.Dir.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = std.Io.Clock.real.now(T.io).nanoseconds - 61 * std.time.ns_per_min } } };
    for ([_][]const u8{ "lyn-demo-1", "lyn-dem-3", "elsewhere" }) |name| try d.setTimestamps(T.io, name, old);
    const new = try newFolder(k, box.dir);
    try T.expect(files.kindOf(T.io, new) == .directory);
    for ([_][]const u8{ "lyn-demo-2/component.lynz", "lyn-dem-3/x", "elsewhere/kept.txt", "lyn-demo-link/kept.txt" }) |file| try T.expect(files.kindOf(T.io, try k.path(file)) == .file);
    try T.expectEqual(null, files.kindOf(T.io, try k.path("lyn-demo-1")));
    forgetDead(k, "/no/such/folder");
}

test "a demo that doesn't work says why, and one is made at a time" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    try box.expectRefused(500, "no component Demo", page(k, null, null, "", "pub fn Other() void {}\n", ""));
    try box.expectRefused(500, "lynz serve", page(k, null, null, "", demo_source, ""));
    try box.expectRefused(500, "/demo.lynz:3: it's broken", page(k, try fake(&box, "echo \"$2/demo.lynz:3: it's broken\" >&2; exit 1\n"), null, "", demo_source, ""));
    try box.expectRefused(500, "says nothing", page(k, try fake(&box, "exit 3\n"), null, "", demo_source, ""));
    try box.expectRefused(500, "more than 5 MB", page(k, try fake(&box, "exec yes 'a long line of text that comes again and again'\n"), null, "", demo_source, ""));
    building.lock();
    defer building.unlock();
    try box.expectRefused(500, "Another demo", page(k, "/nonexistent/lynz", null, "", demo_source, ""));
}
