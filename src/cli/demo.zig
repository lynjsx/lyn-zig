//! The commands behind the demos of Studio's Online Explorer (`dev/demo.zig` starts the first one, that one the others):
//!
//! - `lynz demo:render <folder>`: the page of the component and its example that are in the folder, on the output. It turns
//!   both into Zig, and reads that Zig before a compiler does (`dev/demo_rules.zig`);
//! - `lynz demo:build <folder>`: becomes the compiler, in a sandbox. Its command line is always the same one: nothing in the
//!   folder can add to it, and there is no `build.zig`;
//! - `lynz demo:run <folder>`: becomes the program that came out, in a smaller one.
const std = @import("std");
const cli = @import("cli.zig");
const codegen = @import("../compiler/codegen.zig");
const project = @import("../compiler/project.zig");
const demo = @import("../dev/demo.zig");
const rules = @import("../dev/demo_rules.zig");
const sandbox = @import("../dev/sandbox.zig");
const files = @import("../core/files.zig");
const uikit = @import("../ui/uikit.zig");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ.Map;

/// The compiler ends before `demo.page` gives up on all of it.
const compile_ms = 240_000;
const compile_memory = 4 << 30;
/// (the largest page has 5 MB; this is what a program needs to make one, and to go wrong)
const render_memory = 512 << 20;

/// The Zig files of the demo's program that come from somebody else, or stand between them and the program.
const parts = [_][]const u8{ "component", "demo", "page" };

/// For tests: where `say` writes, instead of to this process's errors.
var listener: ?*std.Io.Writer = null;

fn say(comptime fmt: []const u8, args: anytype) u8 {
    if (listener) |w| w.print(fmt ++ "\n", args) catch {} else std.debug.print(fmt ++ "\n", args);
    return 1;
}

pub fn render(gpa: Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const Environ) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const given = cli.firstPositional(args, "");
    if (given.len == 0) return say("Usage: lynz demo:render <folder> --cache <folder> (Studio's Online Explorer uses it)", .{});
    const env = environ orelse return 1;
    const lyn_root = (try cli.findLynRoot(a, io, environ)) orelse return say("lynz can't find the lyn-zig sources: set LYN_ZIG_ROOT", .{});
    return renderWith(a, io, try std.process.executablePathAlloc(io, a), .{
        .dir = try cwd.realPathFileAlloc(io, given, a),
        .cache = try cwd.realPathFileAlloc(io, cli.flagValue(args, "--cache") orelse given, a),
        .lyn_root = lyn_root,
    }, env, out);
}

/// The folders of a demo, by their real paths, and the compiler.
const Place = struct {
    dir: []const u8,
    /// What the compiler keeps from one demo to the next
    cache: []const u8,
    lyn_root: []const u8,
    zig: []const u8 = "",
    zig_lib: []const u8 = "",
};

fn renderWith(a: Allocator, io: std.Io, lynz: []const u8, place: Place, env: *const Environ, out: *std.Io.Writer) !u8 {
    const cwd = std.Io.Dir.cwd();
    const dir = place.dir;
    var sources: [parts.len]project.Embedded = undefined;
    for (parts, &sources) |name, *s| {
        const file = try std.fmt.allocPrint(a, "{s}.lynz", .{name});
        s.* = .{ .rel = file, .content = if (std.mem.eql(u8, name, "page")) demo.page_source else try files.read(a, io, try std.fs.path.join(a, &.{ dir, file }), 8 << 20) };
    }
    // (a project without lyn.json, whose sources are right there)
    var config = try project.ProjectConfig.loadOrDefault(a, io, dir);
    config.sources_dir = "";
    const made = try project.ProjectScan.generated(a, "", config, &sources);
    if (made.hasErrors()) return say("{s}", .{try project.formatDiagnostics(a, made.diagnostics.items, .text)});
    for (made.gen.?.files, sources) |f, s| {
        if (try rules.problem(a, f.code, &.{ "component.zig", "demo.zig" })) |p| return say("{s}:{d}: a demo may compute and show, and nothing else. This isn't on the list of what it can use: {s}", .{ s.rel, p.line, p.what });
        try files.replace(io, try std.fs.path.join(a, &.{ dir, "app", f.rel_zig }), f.code);
    }
    const title = files.read(a, io, try std.fs.path.join(a, &.{ dir, "title" }), 64 << 10) catch "Demo";
    try files.replace(io, try std.fs.path.join(a, &.{ dir, "app", "main.zig" }), try mainOf(a, title));
    try files.replace(io, try std.fs.path.join(a, &.{ dir, "app", "options.zig" }), "pub const enable_sqlite: bool = false;\npub const version: []const u8 = \"" ++ @import("lyn_build_options").version ++ "\";\n");
    for ([_][]const u8{ "out", "cache" }) |d| try cwd.createDirPath(io, try std.fs.path.join(a, &.{ dir, d }));

    const zig = compilerOf(a, io, env) catch |err| return say("The Zig compiler doesn't say where it is: {s} (set ZIG to the zig executable)", .{@errorName(err)});
    // (nothing of the environment is for them)
    var clean: Environ = .init(a);
    for ([_][2][]const u8{ .{ "LANG", "C.UTF-8" }, .{ "HOME", dir }, .{ "TMPDIR", dir } }) |v| try clean.put(v[0], v[1]);
    const compiled = try sandbox.limited(a, io, .{
        .argv = &.{ lynz, "demo:build", dir, "--cache", place.cache, "--lyn-root", place.lyn_root, "--zig", zig.zig_exe, "--zig-lib", zig.lib_dir },
        .cwd = dir,
        .env = &clean,
        .ms = compile_ms,
        .bytes = 1 << 20,
        .memory = compile_memory,
        .group = false,
    });
    switch (compiled.end) {
        .ok => {},
        .time => return say("The demo took longer than {d} seconds to compile, so that was stopped", .{compile_ms / 1000}),
        .memory => return say("The compiler took more than {d} GB of memory for the demo, so it was stopped", .{compile_memory >> 30}),
        .bytes => return say("The compiler has more than 1 MB to say about the demo", .{}),
        .failed => return say("{s}", .{if (compiled.err.len > 0) try mapped(a, compiled.err, dir) else try crashed(a, "The compiler", compiled.signal)}),
    }
    const drawn = try sandbox.limited(a, io, .{
        .argv = &.{ lynz, "demo:run", dir },
        .cwd = "/",
        .env = &clean,
        .ms = demo.render_ms,
        .bytes = demo.max_page,
        .memory = render_memory,
        .group = false,
    });
    switch (drawn.end) {
        .ok => {
            if (std.mem.trim(u8, drawn.out, " \r\n").len == 0) return say("The demo ended without a page", .{});
            try out.writeAll(drawn.out);
            return 0;
        },
        .time => return say("The demo took longer than {d} seconds, so it was stopped", .{demo.render_ms / 1000}),
        .memory => return say("The demo took more than {d} MB of memory, so it was stopped", .{render_memory >> 20}),
        .bytes => return say("The demo wrote more than {d} MB, so it was stopped", .{demo.max_page >> 20}),
        .failed => return say("{s}", .{if (drawn.err.len > 0) drawn.err else try crashed(a, "The demo", drawn.signal)}),
    }
}

fn crashed(a: Allocator, who: []const u8, signal: ?u32) ![]const u8 {
    const n = signal orelse return std.fmt.allocPrint(a, "{s} ended without a word", .{who});
    // (what a stack that is too deep gives, on the systems that there are)
    return std.fmt.allocPrint(a, "{s} crashed (signal {d}{s})", .{ who, n, if (n == 11 or n == 10) ": memory that isn't its own, or components inside themselves without an end" else "" });
}

/// The demo's program.
fn mainOf(a: Allocator, title: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\//! Generated by lynz: a demo, as a program that writes one page.
        \\const lyn = @import("lyn");
        \\const once = lyn.lynz.once;
        \\
        \\pub const std_options = once.options;
        \\pub const std_options_debug_threaded_io = null;
        \\pub const std_options_debug_io = once.no_io;
        \\pub const panic = once.panic;
        \\
        \\pub fn main() u8 {
        \\    return once.main(@import("page.zig").LynStudioDemoPage,
    );
    try out.append(a, ' ');
    try codegen.appendZigString(a, &out, title);
    try out.appendSlice(a, ");\n}\n");
    return out.items;
}

/// The compiler's messages are about the `.lynz` files: a generated file keeps the lines of its own.
fn mapped(a: Allocator, text: []const u8, dir: []const u8) ![]const u8 {
    var said = try std.mem.replaceOwned(u8, a, text, try std.fmt.allocPrint(a, "{s}/", .{dir}), "");
    for (parts) |name| said = try std.mem.replaceOwned(u8, a, said, try std.fmt.allocPrint(a, "app/{s}.zig:", .{name}), try std.fmt.allocPrint(a, "{s}.lynz:", .{name}));
    return said;
}

const Compiler = struct { zig_exe: []const u8, lib_dir: []const u8 };

/// `zig` on the PATH may be a link, or a script that finds the real one: it says itself where it is.
fn compilerOf(a: Allocator, io: std.Io, env: *const Environ) !Compiler {
    const res = try std.process.run(a, io, .{ .argv = &.{ env.get("ZIG") orelse "zig", "env" }, .environ_map = env, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) });
    if (res.term != .exited or res.term.exited != 0) return error.ZigEnvFails;
    var wrong: std.zon.parse.Diagnostics = undefined;
    const said = std.zon.parse.fromSlice(Compiler, .{ .gpa = a, .arena = a, .source = try a.dupeSentinel(u8, res.stdout, 0), .diagnostics = &wrong, .ignore_unknown_fields = true }) catch return error.ZigEnvUnknown;
    const cwd = std.Io.Dir.cwd();
    return .{ .zig_exe = try cwd.realPathFileAlloc(io, said.zig_exe, a), .lib_dir = try cwd.realPathFileAlloc(io, said.lib_dir, a) };
}

/// This process becomes the compiler.
pub fn build(gpa: Allocator, io: std.Io, args: []const []const u8, environ: ?*const Environ) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const given = [_][]const u8{ cli.firstPositional(args, ""), cli.flagValue(args, "--cache") orelse "", cli.flagValue(args, "--lyn-root") orelse "", cli.flagValue(args, "--zig") orelse "", cli.flagValue(args, "--zig-lib") orelse "" };
    for (given) |p| if (!std.fs.path.isAbsolute(p)) return say("lynz demo:build is a part of lynz demo:render, which Studio's Online Explorer uses", .{});
    const place: Place = .{ .dir = given[0], .cache = given[1], .lyn_root = given[2], .zig = given[3], .zig_lib = given[4] };
    // (it looks at the folder that it is started in)
    std.process.setCurrentPath(io, place.dir) catch |err| return confined(err);
    return confined(sandbox.become(a, io, try compilerMay(a, place), try commandLine(a, place), environ orelse return 1));
}

/// It reads its own library, Lyn's source and the demo's folder, and writes in that folder and the cache.
fn compilerMay(a: Allocator, place: Place) !sandbox.May {
    const lyn = [_][]const u8{ place.zig_lib, try std.fmt.allocPrint(a, "{s}/src", .{place.lyn_root}), try std.fmt.allocPrint(a, "{s}/runtime", .{place.lyn_root}) };
    // (Homebrew's compiler has libraries of other packages. What packages keep is in other folders)
    const packages: []const []const u8 = if (builtin.os.tag == .macos) &.{ "/opt/homebrew/Cellar", "/usr/local/Cellar", "/nix/store" } else &.{};
    return .{
        .run = place.zig,
        .read = try std.mem.concat(a, []const u8, &.{ &lyn, packages }),
        .write = try a.dupe([]const u8, &.{ place.dir, place.cache }),
        .seconds = 2 * compile_ms / 1000,
        .file = 1 << 30,
        .compiler = true,
    };
}

/// What the compiler is told, but for its name. There is no library in it: a page needs none.
fn commandLine(a: Allocator, place: Place) ![]const []const u8 {
    const at = struct {
        fn f(al: Allocator, comptime fmt: []const u8, p: []const u8) ![]const u8 {
            return std.fmt.allocPrint(al, fmt, .{p});
        }
    }.f;
    return a.dupe([]const u8, &.{
        "build-exe",
        "--name",
        "demo",
        "--zig-lib-dir",
        place.zig_lib,
        // (named, or the compiler looks around on this computer)
        "-target",
        comptime @tagName(builtin.cpu.arch) ++ if (builtin.os.tag == .linux) "-linux-musl" else "-macos",
        "-mcpu=baseline",
        "-fsingle-threaded",
        "-fstrip",
        // (another linker would be another program)
        "-fno-lld",
        "--dep",
        "lyn",
        try at(a, "-Mroot={s}/app/main.zig", place.dir),
        "--dep",
        "lyn_runtime_assets",
        "--dep",
        "lyn_build_options",
        try at(a, "-Mlyn={s}/src/root.zig", place.lyn_root),
        try at(a, "-Mlyn_runtime_assets={s}/runtime/assets.zig", place.lyn_root),
        try at(a, "-Mlyn_build_options={s}/app/options.zig", place.dir),
        try at(a, "-femit-bin={s}/out/demo", place.dir),
        "--cache-dir",
        try at(a, "{s}/cache", place.dir),
        "--global-cache-dir",
        place.cache,
        "--color",
        "off",
        "-j2",
    });
}

/// This process becomes the demo, and can do next to nothing any more.
pub fn run(gpa: Allocator, io: std.Io, args: []const []const u8, environ: ?*const Environ) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = cli.firstPositional(args, "");
    if (!std.fs.path.isAbsolute(dir)) return say("lynz demo:run is a part of lynz demo:render, which Studio's Online Explorer uses", .{});
    return confined(sandbox.become(a, io, .{ .run = try std.fs.path.join(a, &.{ dir, "out", "demo" }), .seconds = demo.render_ms / 1000, .memory = 1 << 30 }, &.{}, environ orelse return 1));
}

fn confined(err: anyerror) u8 {
    return switch (err) {
        error.NoSandbox => say("A demo is somebody else's program, and this system can't keep it from the network and your files (that needs macOS, or Linux 5.19 or newer with Landlock; here it ends at {s}). Look at its source instead.", .{if (sandbox.failed_at.len > 0) sandbox.failed_at else @tagName(builtin.os.tag)}),
        else => say("The demo can't be started: {s}", .{@errorName(err)}),
    };
}

const T = std.testing;

/// A script that is a program for the test.
fn script(box: *uikit.Sandbox, name: []const u8, text: []const u8) ![]const u8 {
    const a = box.arena.allocator();
    try box.put(name, try std.mem.concat(a, u8, &.{ "#!/bin/sh\n", text }));
    const at = try std.Io.Dir.cwd().realPathFileAlloc(T.io, try std.fs.path.join(a, &.{ box.dir, name }), a);
    if (std.posix.system.chmod(try a.dupeSentinel(u8, at, 0), 0o755) != 0) return error.Chmod;
    return at;
}

test "what is wrong with a demo is said before anything is compiled, or by the compiler, or by the demo" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    const a = k.a;
    const dir = try std.Io.Dir.cwd().realPathFileAlloc(T.io, box.dir, a);
    const zig = try script(&box, "tools/zig", try std.fmt.allocPrint(a, "[ \"$1\" = env ] && printf '.{{ .zig_exe = \"{0s}/tools/zig\", .lib_dir = \"{0s}/tools\", .version = \"0.17.1\" }}'\n", .{dir}));
    var env: Environ = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("ZIG", zig);
    try env.put("APP_KEY", "4711");
    const place: Place = .{ .dir = dir, .cache = dir, .lyn_root = "/lyn" };

    const Case = struct { component: []const u8 = "", lynz: []const u8 = "", says: []const u8 = "", page: []const u8 = "" };
    const card = "const lyn = @import(\"lyn\");\npub fn Card() lyn.Node {\n    return (<b>x</b>);\n}\n";
    try box.put("demo.lynz", "const lyn = @import(\"lyn\");\npub fn Demo() lyn.Node {\n    return (<Card />);\n}\n");
    try box.put("title", "It \"is\" \\ here");
    var said: std.Io.Writer.Allocating = .init(a);
    listener = &said.writer;
    defer listener = null;
    for ([_]Case{
        // It isn't Lyn, it isn't allowed, it doesn't compile
        .{ .component = "const lyn = @import(\"lyn\");\npub fn Card() lyn.Node {\n    return (<b>x</i>);\n}\n", .lynz = "echo never > \"$2/ran\"\n", .says = "component.lynz:3:21: error[LYNZ001]: " },
        .{ .component = "const lyn = @import(\"lyn\");\nconst std = @import(\"std\");\npub fn Card() lyn.Node {\n    _ = std.posix;\n    return (<b>x</b>);\n}\n", .lynz = "echo never > \"$2/ran\"\n", .says = "component.lynz:4: a demo may compute and show, and nothing else. This isn't on the list of what it can use: std.posix\n" },
        .{ .component = card, .lynz = "echo \"$2/app/component.zig:3:1: error: no\" >&2; exit 1\n", .says = "component.lynz:3:1: error: no\n" },
        .{ .component = card, .lynz = "exit 3\n", .says = "The compiler ended without a word\n" },
        .{ .component = card, .lynz = "[ $1 = demo:build ] && kill -KILL $$; echo never\n", .says = "The compiler crashed (signal 9)\n" },
        .{ .component = card, .lynz = "exec yes 'the compiler says this'\n", .says = "The compiler has more than 1 MB to say about the demo\n" },
        // It compiles, and has no page, or too much of it, or doesn't end well
        .{ .component = card, .lynz = "[ $1 = demo:build ] || echo \n", .says = "The demo ended without a page\n" },
        .{ .component = card, .lynz = "[ $1 = demo:build ] || exec yes 'the demo shows this'\n", .says = "The demo wrote more than 5 MB, so it was stopped\n" },
        .{ .component = card, .lynz = "[ $1 = demo:build ] || kill -SEGV $$\n", .says = "The demo crashed (signal 11: memory that isn't its own, or components inside themselves without an end)\n" },
        .{ .component = card, .lynz = "[ $1 = demo:build ] || { echo 'The demo panics: no' >&2; exit 1; }\n", .says = "The demo panics: no\n" },
        // Both get their folders, and nothing of the environment
        .{ .component = card, .lynz = "if [ $1 = demo:build ]; then echo \"$*\" > \"$2/told\"; else echo \"<p>$1 $APP_KEY $HOME</p>\"; fi\n", .page = "<p>demo:run  " },
    }) |c| {
        try box.put("component.lynz", c.component);
        const lynz = try script(&box, "tools/lynz", c.lynz);
        var page: std.Io.Writer.Allocating = .init(a);
        said.clearRetainingCapacity();
        try T.expectEqual(@as(u8, if (c.says.len > 0) 1 else 0), try renderWith(a, T.io, lynz, place, &env, &page.writer));
        try T.expect(if (c.page.len > 0) std.mem.startsWith(u8, page.written(), c.page) else page.written().len == 0);
        try T.expectEqualStrings(c.says, said.written()[0..@min(c.says.len, said.written().len)]);
        try T.expectEqual(c.says.len == 0, said.written().len == 0);
        try T.expectError(error.FileNotFound, box.read("ran"));
    }
    try T.expectEqualStrings(try std.fmt.allocPrint(a, "demo:build {0s} --cache {0s} --lyn-root /lyn --zig {0s}/tools/zig --zig-lib {0s}/tools\n", .{dir}), try box.read("told"));
    const main = try box.read("app/main.zig");
    try T.expect(std.mem.indexOf(u8, main, "LynStudioDemoPage, \"It \\\"is\\\" \\\\ here\")") != null);
    try T.expect(std.mem.indexOf(u8, try box.read("app/options.zig"), "enable_sqlite: bool = false") != null);

    // A compiler that isn't one
    for ([_][2][]const u8{ .{ "exit 1\n", "ZigEnvFails" }, .{ "kill -KILL $$\n", "ZigEnvFails" }, .{ "echo '{}'\n", "ZigEnvUnknown" } }) |x| {
        try env.put("ZIG", try script(&box, "tools/other", x[0]));
        var page: std.Io.Writer.Allocating = .init(a);
        said.clearRetainingCapacity();
        try T.expectEqual(@as(u8, 1), try renderWith(a, T.io, "/nonexistent", place, &env, &page.writer));
        try T.expectEqualStrings(try std.fmt.allocPrint(a, "The Zig compiler doesn't say where it is: {s} (set ZIG to the zig executable)\n", .{x[1]}), said.written());
    }
}

test "what a demo's error says" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("component.lynz:3:1: error: no\n    main.zig:9:5\n/lyn/src/root.zig:1:1", try mapped(a, "app/component.zig:3:1: error: no\n    /tmp/d/main.zig:9:5\n/lyn/src/root.zig:1:1", "/tmp/d"));
    try T.expectEqualStrings("demo.lynz:3:1", try mapped(a, "/tmp/d/app/demo.zig:3:1", "/tmp/d"));
    try T.expectEqualStrings("The demo ended without a word", try crashed(a, "The demo", null));
    try T.expectEqualStrings("The demo crashed (signal 4)", try crashed(a, "The demo", 4));
    try T.expect(std.mem.indexOf(u8, try crashed(a, "The demo", 11), "without an end") != null);
}

test "the compiler is told the same for every demo, and links nothing" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const place: Place = .{ .dir = "/tmp/d", .cache = "/p/cache", .lyn_root = "/lyn", .zig = "/z/zig", .zig_lib = "/z/lib" };
    const line = try commandLine(a, place);
    for (line) |word| {
        try T.expect(!std.mem.startsWith(u8, word, "-l") and !std.mem.startsWith(u8, word, "-I") and !std.mem.startsWith(u8, word, "--embed-dir"));
        // (each path is in a word of its own, or behind a name)
        if (std.mem.indexOf(u8, word, "/tmp/d")) |i| try T.expect(i == 0 or word[i - 1] == '=');
    }
    const may = try compilerMay(a, place);
    try T.expectEqualStrings("/z/zig", may.run);
    try T.expectEqualStrings("/lyn/src", may.read[1]);
    try T.expectEqual(@as(usize, 2), may.write.len);
    for (may.read) |p| try T.expect(!std.mem.eql(u8, p, "/lyn") and !std.mem.eql(u8, p, "/z"));
}
