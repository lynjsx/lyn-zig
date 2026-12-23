//! Demos of Studio's Online Explorer with the real compiler and the real sandboxes. What a demo may be made of
//! (src/dev/demo_rules.zig) and what the sandboxes keep it from are two things, and each has to do without the other: here
//! the sandboxes get a program that no rule has looked at.
const std = @import("std");
const builtin = @import("builtin");
const lyn = @import("lyn");
const apps = @import("apps_test.zig");

const T = std.testing;
const io = std.testing.io;
const Place = apps.Place;
const holds = apps.holds;

const has_sandbox = builtin.os.tag == .linux or builtin.os.tag == .macos;

/// The folders of a demo in a place, as Studio makes them: `demo` and `cache`.
fn prepare(p: *Place) !void {
    try p.init();
    try p.tmp.dir.createDirPath(io, "demo/app");
    try p.tmp.dir.createDirPath(io, "demo/out");
    try p.tmp.dir.createDirPath(io, "demo/cache");
    try p.tmp.dir.createDirPath(io, "cache");
}

fn at(p: *Place, rel: []const u8) ![]const u8 {
    return std.fs.path.join(p.a(), &.{ p.dir, rel });
}

/// `lynz demo:build` with this program as the compiler.
fn build(p: *Place, zig: []const u8, zig_lib: []const u8) !Place.Said {
    return p.lynz(&.{ "demo:build", try at(p, "demo"), "--cache", try at(p, "cache"), "--lyn-root", p.env.get("LYN_ZIG_ROOT").?, "--zig", zig, "--zig-lib", zig_lib });
}

const Zig = struct { zig_exe: []const u8, lib_dir: []const u8 };

fn compiler(p: *Place) !Zig {
    const r = try std.process.run(p.a(), io, .{ .argv = &.{ p.env.get("ZIG") orelse "zig", "env" }, .environ_map = &p.env });
    var wrong: std.zon.parse.Diagnostics = undefined;
    const said = try std.zon.parse.fromSlice(Zig, .{ .gpa = p.a(), .arena = p.a(), .source = try p.a().dupeSentinel(u8, r.stdout, 0), .diagnostics = &wrong, .ignore_unknown_fields = true });
    return .{ .zig_exe = try std.Io.Dir.cwd().realPathFileAlloc(io, said.zig_exe, p.a()), .lib_dir = try std.Io.Dir.cwd().realPathFileAlloc(io, said.lib_dir, p.a()) };
}

fn expectSaid(said: Place.Said, want: []const []const u8, unwanted: []const []const u8) !void {
    errdefer std.debug.print("it ended with {?d} and said:\n{s}\n", .{ said.code, said.text });
    for (want) |x| if (!holds(said.text, x)) {
        std.debug.print("missing: {s}\n", .{x});
        return error.Missing;
    };
    for (unwanted) |x| if (holds(said.text, x)) {
        std.debug.print("too much: {s}\n", .{x});
        return error.TooMuch;
    };
}

test "the sandboxes of a demo: its files, the network, other programs and other processes of this computer" {
    if (!has_sandbox) return error.SkipZigTest;
    var p: Place = undefined;
    try prepare(&p);
    defer p.deinit();
    const zig = try compiler(&p);
    // Somebody who would answer
    const listener_port = try apps.freePort();
    var server = try (try std.Io.net.IpAddress.parse("127.0.0.1", listener_port)).listen(io, .{});
    defer server.deinit(io);
    try p.write("outside/file.txt", "4711");
    try p.write("demo/file.txt", "its own");
    try p.write("demo/app/main.zig", @embedFile("demo/probe.zig"));
    try p.write("demo/app/options.zig", "pub const enable_sqlite: bool = false;\npub const version: []const u8 = \"0\";\n");
    try p.write("demo/app/here.zig", try std.fmt.allocPrint(p.a(), "pub const outside = \"{0s}/outside\";\npub const inside = \"{0s}/demo\";\npub const port: u16 = {1d};\npub const somebody: i32 = {2d};\n", .{ p.dir, listener_port, std.posix.system.getpid() }));
    // (as `lynz demo:render` starts them)
    const everything = p.env;
    p.env = .init(p.a());
    for ([_][]const u8{ "HOME", "TMPDIR" }) |k| try p.env.put(k, try at(&p, "demo"));
    try p.env.put("LYN_ZIG_ROOT", everything.get("LYN_ZIG_ROOT").?);

    const built = try build(&p, zig.zig_exe, zig.lib_dir);
    if (built.code != @as(u8, 0)) {
        std.debug.print("{?d}\n{s}\n", .{ built.code, built.text });
        return error.TheProbeDoesNotBuild;
    }
    // Without a sandbox it can do all of that, so the probe itself works
    const free = try p.run(&.{try at(&p, "demo/out/demo")});
    try expectSaid(free, &.{ "outside reads: 4711", "outside lists: LISTED", "outside makes: WRITTEN", "outside moves: MOVED", "inside reads: its own", "THE HOSTS", "tcp: CONNECTED", "udp: CONNECTED", "starts: STARTED", "signals: REACHED" }, &.{});
    for ([_][]const u8{ "outside", "demo" }) |d| {
        try p.tmp.dir.deleteFile(io, try std.fs.path.join(p.a(), &.{ d, "made.txt" }));
        try p.tmp.dir.rename(try std.fs.path.join(p.a(), &.{ d, "moved.txt" }), p.tmp.dir, try std.fs.path.join(p.a(), &.{ d, "file.txt" }), io);
    }

    // The demo's own program: nothing, not even its own folder
    const never = [_][]const u8{ "4711", "LISTED", "WRITTEN", "MOVED", "THE HOSTS", "CONNECTED", "STARTED", "REACHED" };
    const drawn = try p.lynz(&.{ "demo:run", try at(&p, "demo") });
    try expectSaid(drawn, &.{ "outside reads: ", "inside moves: ", "knows:" }, &(never ++ .{"its own"}));
    try T.expectEqual(@as(?u8, 0), drawn.code);
    for ([_][]const u8{ "outside", "demo" }) |d| {
        try T.expectError(error.FileNotFound, p.read(try std.fs.path.join(p.a(), &.{ d, "made.txt" })));
        _ = try p.read(try std.fs.path.join(p.a(), &.{ d, "file.txt" }));
    }

    // The compiler: the demo's folder is its own, and there is nothing else
    try std.Io.Dir.copyFile(p.tmp.dir, "demo/out/demo", p.tmp.dir, "demo/out/compiler", io, .{});
    const compiled = try build(&p, try at(&p, "demo/out/compiler"), zig.lib_dir);
    try expectSaid(compiled, &.{ "inside reads: its own", "inside lists: LISTED", "inside makes: WRITTEN", "inside moves: MOVED" }, &.{ "4711", "THE HOSTS", "CONNECTED", "STARTED", "REACHED", "outside lists: LISTED", "outside makes: WRITTEN", "outside moves: MOVED" });
    try T.expectEqual(@as(?u8, 0), compiled.code);
    try T.expectError(error.FileNotFound, p.read("outside/made.txt"));
}

test "a compiler that is asked for a file of somewhere else doesn't get it" {
    if (!has_sandbox) return error.SkipZigTest;
    var p: Place = undefined;
    try prepare(&p);
    defer p.deinit();
    const zig = try compiler(&p);
    try p.write("outside/file.txt", "4711");
    try p.write("outside/file.zig", "pub const text = \"4711\";\n");
    try p.write("demo/app/options.zig", "pub const enable_sqlite: bool = false;\npub const version: []const u8 = \"0\";\n");
    for ([_][]const u8{ "file.txt", "file.zig" }) |f| try p.tmp.dir.symLink(io, try at(&p, try std.fs.path.join(p.a(), &.{ "outside", f })), try std.fs.path.join(p.a(), &.{ "demo/app", f }), .{});
    for ([_][]const u8{ "@embedFile(\"file.txt\")", "@import(\"file.zig\").text" }) |what| {
        try p.write("demo/app/main.zig", try std.mem.concat(p.a(), u8, &.{ "const std = @import(\"std\");\npub fn main(init: std.process.Init) !void {\n    try std.Io.File.stdout().writeStreamingAll(init.io, ", what, ");\n}\n" }));
        const refused = try build(&p, zig.zig_exe, zig.lib_dir);
        try expectSaid(refused, &.{"error: "}, &.{"4711"});
        try T.expect(refused.code != @as(u8, 0));
    }
    // (the same program with a file of its own)
    try p.tmp.dir.deleteFile(io, "demo/app/file.zig");
    try p.write("demo/app/file.zig", "pub const text = \"its own\";\n");
    const built = try build(&p, zig.zig_exe, zig.lib_dir);
    try expectSaid(built, &.{}, &.{"error: "});
    try expectSaid(try p.lynz(&.{ "demo:run", try at(&p, "demo") }), &.{"its own"}, &.{});
}

/// A demo as Studio asks for it.
fn render(p: *Place, component: []const u8, example: []const u8) !Place.Said {
    p.tmp.dir.deleteTree(io, "demo") catch {};
    try p.write("demo/component.lynz", component);
    try p.write("demo/demo.lynz", try std.fmt.allocPrint(p.a(), "const lyn = @import(\"lyn\");\npub fn Demo() lyn.Node {{\n    return ({s});\n}}\n", .{example}));
    try p.write("demo/title", "A demo");
    return p.lynz(&.{ "demo:render", try at(p, "demo"), "--cache", try at(p, "cache") });
}

test "the components of the kit are demos, and those that don't work say why" {
    if (!has_sandbox) return error.SkipZigTest;
    var p: Place = undefined;
    try prepare(&p);
    defer p.deinit();
    for ([_][3][]const u8{
        .{ "DataTable", "<DataTable title=\"Tea\" rows_count={3} />", "Tea" },
        .{ "Pagination", "<Pagination total_pages={7} />", "data-pe-id" },
        .{ "VirtualList", "<VirtualList total_items={100} row_height={20} />", "data-pe-id" },
        .{ "Modal", "<Modal title=\"A window\" />", "A window" },
        .{ "CrudPanel", "<CrudPanel resource=\"books\" />", "books" },
    }) |c| {
        const source = for (lyn.uikit.BUILTINS) |b| {
            if (std.mem.eql(u8, b.name, c[0])) break b.source;
        } else return error.NoSuchComponent;
        const said = try render(&p, source, c[1]);
        try expectSaid(said, &.{ "<title>A demo</title>", c[2], "data-lyn-runtime" }, &.{});
        try T.expectEqual(@as(?u8, 0), said.code);
    }
    // The program has no way out in it: what the system would do for it is named in it, and there is little
    const program = try p.read("demo/out/demo");
    if (builtin.os.tag == .macos) {
        try T.expect(holds(program, "\x00_write\x00"));
        for ([_][]const u8{ "socket", "connect", "fork", "execve", "posix_spawn", "open", "openat", "dlopen", "getaddrinfo", "sqlite3_open_v2" }) |name| try T.expect(!holds(program, try std.fmt.allocPrint(p.a(), "\x00_{s}\x00", .{name})));
    }

    const lib = "const lyn = @import(\"lyn\");\nconst std = @import(\"std\");\n";
    for ([_][2][]const u8{
        .{ "pub fn Card() !lyn.Node {\n    return error.NothingHere;\n}\n", "<Card> gives an error: NothingHere" },
        .{ "pub fn Card() lyn.Node {\n    const list = [_]u8{ 1, 2, 3 };\n    var i: usize = 2;\n    i += 1;\n    return (<b>{list[i]}</b>);\n}\n", "The demo panics: index out of bounds: index 3, len 3" },
        .{ "pub fn Card() lyn.Node {\n    return (<b><Card /></b>);\n}\n", "The demo crashed" },
        .{ "pub fn Card() lyn.Node {\n    var l: std.ArrayList(u8) = .empty;\n    while (true) l.appendNTimes(lyn.node.scratchAllocator(), 120, 1 << 24) catch @panic(\"no more memory\");\n    return (<b>x</b>);\n}\n", "memory" },
        .{ "pub fn Card() lyn.Node {\n    return (<b>{nothing}</b>);\n}\n", "component.lynz:4:" },
        .{ "pub fn Card() lyn.Node {\n    return (<b>x</i>);\n}\n", "component.lynz:4:" },
        .{ "pub fn Card() lyn.Node {\n    return (<b>{@embedFile(\"demo.zig\")}</b>);\n}\n", "component.lynz:4: a demo may compute and show, and nothing else. This isn't on the list of what it can use: @embedFile" },
    }) |c| {
        const said = try render(&p, try std.mem.concat(p.a(), u8, &.{ lib, c[0] }), "<Card />");
        try expectSaid(said, &.{c[1]}, &.{"<html"});
        try T.expectEqual(@as(?u8, 1), said.code);
    }
}
