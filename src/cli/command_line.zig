//! What the commands of `lynz` share: the options that each one has, the folder it works in, and commands to copy.
const std = @import("std");
const source_file = @import("../compiler/source_file.zig");

const Allocator = std.mem.Allocator;
const Environ = ?*const std.process.Environ.Map;

const Command = struct {
    name: []const u8,
    /// Those with a value end in `=`
    options: []const []const u8 = &.{},
};

/// Every command, as `lynz help` names it, with its options. Another option is refused before anything is done.
pub const commands = [_]Command{
    .{ .name = "new", .options = &.{ "--minimal", "--api", "--saas", "--default", "--fullstack", "--ext=", "--force" } },
    .{ .name = "serve", .options = &.{ "--host=", "--port=", "--poll", "--no-hot", "--work", "--split", "--replicas=", "--service=" } },
    .{ .name = "check", .options = &.{"--format="} },
    .{ .name = "build", .options = &.{ "--out=", "--optimize=", "--static" } },
    .{ .name = "test", .options = &.{ "--filter=", "--format=" } },
    .{ .name = "clear" },
    .{ .name = "list", .options = &.{"--json"} },
    .{ .name = "compile", .options = &.{ "--out-zig=", "--app-out=", "--lyn-root=" } },
    .{ .name = "migrate" },
    .{ .name = "migrate:rollback", .options = &.{"--steps="} },
    .{ .name = "migrate:status" },
    .{ .name = "make:page", .options = &.{ "--island", "--force" } },
    .{ .name = "make:component", .options = &.{ "--island", "--force" } },
    .{ .name = "make:migration", .options = &.{ "--fields=", "--force" } },
    .{ .name = "make:crud", .options = &.{ "--fields=", "--public", "--auth", "--virtual", "--force" } },
    .{ .name = "make:model", .options = &.{ "--fields=", "--force" } },
    .{ .name = "make:job", .options = &.{"--force"} },
    .{ .name = "make:mail", .options = &.{"--force"} },
    .{ .name = "ui:list" },
    .{ .name = "ui:add", .options = &.{ "--all", "--force" } },
    .{ .name = "ui:export" },
    .{ .name = "ui:install", .options = &.{"--force"} },
    .{ .name = "schedule:list" },
    .{ .name = "schedule:run", .options = &.{"--studio="} },
    .{ .name = "schedule:work" },
    .{ .name = "queue:work", .options = &.{ "--queue=", "--threads=", "--stop-when-empty" } },
    .{ .name = "queue:status", .options = &.{"--queue="} },
    .{ .name = "queue:failed" },
    .{ .name = "queue:retry", .options = &.{"--all"} },
    .{ .name = "queue:forget", .options = &.{"--all"} },
    .{ .name = "split:plan", .options = &.{ "--port=", "--replicas=", "--json" } },
    .{ .name = "version" },
    .{ .name = "help" },
};

/// Other names of commands.
const aliases = [_][2][]const u8{ .{ "dev", "serve" }, .{ "make", "make:component" }, .{ "cache", "compile" } };

/// The command by the name that `lynz help` has for it.
pub fn commandOf(given: []const u8) []const u8 {
    for (aliases) |x| if (std.mem.eql(u8, x[0], given)) return x[1];
    return given;
}

pub fn takesValue(option: []const u8) bool {
    for (commands) |c| for (c.options) |o| if (o[o.len - 1] == '=' and std.mem.eql(u8, o[0 .. o.len - 1], option)) return true;
    return false;
}

/// What is wrong with the options, or null.
pub fn problemWith(a: Allocator, given: []const u8, args: []const []const u8) !?[]const u8 {
    const own = for (commands) |c| {
        if (std.mem.eql(u8, c.name, commandOf(given))) break c.options;
    } else return null;
    var i: usize = 0;
    next: while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') continue;
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const option = arg[0 .. eq orelse arg.len];
        for (own) |o| {
            const valued = o[o.len - 1] == '=';
            if (!std.mem.eql(u8, if (valued) o[0 .. o.len - 1] else o, option)) continue;
            if (!valued) if (eq == null) continue :next else break;
            if (eq != null) continue :next;
            i += 1;
            if (i < args.len and !std.mem.startsWith(u8, args[i], "--")) continue :next;
            return try std.fmt.allocPrint(a, "{s} needs a value: {s}=...", .{ option, option });
        }
        const has = try std.mem.join(a, ", ", own);
        return try std.fmt.allocPrint(a, "Unknown option {s} for lynz {s}. {s}{s} (see lynz help)", .{ arg, given, switch (own.len) {
            0 => "It has none",
            1 => "There is ",
            else => "There are ",
        }, has });
    }
    return null;
}

pub fn unknown(a: Allocator, given: []const u8) ![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (commands, 0..) |c, i| try names.print(a, "{s}{s}", .{ if (i > 0) ", " else "", c.name });
    return std.fmt.allocPrint(a, "Unknown command: {s}. There are {s} (see lynz help)", .{ given, names.items });
}

/// The app in `given`, or the one that this folder is in: where lyn.json is. Null when there is none. A folder with
/// source files that no app is around is one of its own, and so is one with a folder ui.
pub fn appFolder(a: Allocator, io: std.Io, given: []const u8) !?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(io, try std.fs.path.join(a, &.{ given, "lyn.json" }), .{})) |_| return given else |_| {}
    var dir = cwd.openDir(io, given, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    for ([_][]const u8{ "ui", "database/migrations" }) |own| if (dir.access(io, own, .{})) |_| return given else |_| {};
    var at: []const u8 = cwd.realPathFileAlloc(io, given, a) catch return null;
    while (std.fs.path.dirname(at)) |up| : (at = up) {
        if (cwd.access(io, try std.fs.path.join(a, &.{ up, "lyn.json" }), .{})) |_| return up else |_| {}
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |e| if (source_file.is(e.name)) return given;
    return null;
}

pub fn noApp(a: Allocator, io: std.Io, given: []const u8, environ: Environ) ![]const u8 {
    const whole = std.Io.Dir.cwd().realPathFileAlloc(io, given, a) catch given;
    return std.fmt.allocPrint(a, "There is no lyn.json in {s} or above: {s} new my-app makes an app", .{ whole, try program(a, io, environ) });
}

/// A word as a shell reads it: in quotes when it has a space in it, or another special character.
pub fn quoted(a: Allocator, word: []const u8) ![]const u8 {
    for (word) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-/", c) == null) break;
    } else if (word.len > 0) return word;
    return std.fmt.allocPrint(a, "'{s}'", .{try std.mem.replaceOwned(u8, a, word, "'", "'\\''")});
}

/// How this program is called from any folder: `lynz` when that name on the PATH is this program, otherwise its whole path.
/// `bin/lynz`, which starts it, says in LYNZ_COMMAND where it is itself.
pub fn program(a: Allocator, io: std.Io, environ: Environ) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const own = std.process.executablePathAlloc(io, a) catch return "lynz";
    const given = blk: {
        const said = (if (environ) |e| e.get("LYNZ_COMMAND") else null) orelse break :blk own;
        cwd.access(io, said, .{}) catch break :blk own;
        break :blk if (std.fs.path.isAbsolute(said)) said else own;
    };
    const real = cwd.realPathFileAlloc(io, given, a) catch return quoted(a, given);
    var folders = std.mem.tokenizeScalar(u8, if (environ) |e| e.get("PATH") orelse "" else "", ':');
    while (folders.next()) |f| {
        // (a folder like ./bin on the PATH is another one after `cd`)
        if (!std.fs.path.isAbsolute(f)) continue;
        const there = try std.fs.path.join(a, &.{ f, "lynz" });
        cwd.access(io, there, .{ .execute = true }) catch continue;
        const it = cwd.realPathFileAlloc(io, there, a) catch continue;
        if (std.mem.eql(u8, it, real)) return "lynz";
        break; // (the shell would run this one)
    }
    return quoted(a, given);
}

const T = std.testing;

test "options that a command has, and others" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const []const u8{
        &.{ "serve", "app", "--port", "80", "--host=x", "--no-hot" }, &.{ "dev", "--port=80" }, &.{ "make", "Card", "--island" },
        &.{ "make:crud", "Note", "--fields=a:int", "--public" },      &.{"migrate"},            &.{ "nothing", "--at-all" },
        &.{ "queue:retry", "12" },
    }) |ok| try T.expectEqual(null, try problemWith(a, ok[0], ok[1..]));
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "serve", "--prot=80" }, "Unknown option --prot=80 for lynz serve. There are --host=, --port=, " },
        .{ &.{ "migrate", "--fresh" }, "Unknown option --fresh for lynz migrate. It has none (see lynz help)" },
        .{ &.{ "check", "-x" }, "There is --format= (see lynz help)" },
        .{ &.{ "serve", "--port" }, "--port needs a value: --port=..." },
        .{ &.{ "serve", "--port", "--work" }, "--port needs a value" },
        .{ &.{ "make:crud", "Note", "--public=yes" }, "Unknown option --public=yes" },
    }) |c| {
        const said = (try problemWith(a, c[0][0], c[0][1..])).?;
        errdefer std.debug.print("{s}\n", .{said});
        try T.expect(std.mem.indexOf(u8, said, c[1]) != null);
    }
}

test "a word as a shell reads it" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expectEqualStrings("my-shop/v1.2", try quoted(arena.allocator(), "my-shop/v1.2"));
    try T.expectEqualStrings("'it'\\''s; $here'", try quoted(arena.allocator(), "it's; $here"));
    try T.expectEqualStrings("''", try quoted(arena.allocator(), ""));
}

test "the program's name, when the PATH has it, or its path" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(T.io, ".", a);
    const own = try std.fmt.allocPrint(a, "{s}/my tools/lynz", .{dir});
    try tmp.dir.createDirPath(T.io, "my tools");
    try tmp.dir.createDirPath(T.io, "links");
    try tmp.dir.createDirPath(T.io, "others");
    for ([_][]const u8{ "my tools/lynz", "others/lynz" }) |f| try tmp.dir.writeFile(T.io, .{ .sub_path = f, .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.symLink(T.io, own, "links/lynz", .{});
    var env = std.process.Environ.Map.init(a);
    try env.put("LYNZ_COMMAND", own);
    const whole = try std.fmt.allocPrint(a, "'{s}'", .{own});
    for ([_][2][]const u8{ .{ "", whole }, .{ "links", "lynz" }, .{ "others:{0}/links", whole } }) |c| {
        try env.put("PATH", if (c[0].len == 0) "/nowhere:bin" else try std.fmt.allocPrint(a, "/nowhere:{s}/{s}", .{ dir, try std.mem.replaceOwned(u8, a, c[0], "{0}", dir) }));
        try T.expectEqualStrings(c[1], try program(a, T.io, &env));
    }
    try env.put("LYNZ_COMMAND", "bin/lynz");
    try T.expect(std.fs.path.isAbsolute(std.mem.trim(u8, try program(a, T.io, &env), "'")));
    try T.expect(std.fs.path.isAbsolute(std.mem.trim(u8, try program(a, T.io, null), "'")));
}

test "the folder of an app" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // (outside this checkout, whose folders may have a lyn.json above them)
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(T.io, ".", a);
    try tmp.dir.createDirPath(T.io, "app/ui/pages");
    try tmp.dir.createDirPath(T.io, "loose");
    try tmp.dir.createDirPath(T.io, "empty");
    try tmp.dir.writeFile(T.io, .{ .sub_path = "app/lyn.json", .data = "{}" });
    try tmp.dir.writeFile(T.io, .{ .sub_path = "loose/x.lynz", .data = "" });
    const app = try std.fmt.allocPrint(a, "{s}/app", .{dir});
    try T.expectEqualStrings(app, (try appFolder(a, T.io, app)).?);
    try T.expectEqualStrings(app, (try appFolder(a, T.io, try std.fmt.allocPrint(a, "{s}/ui/pages", .{app}))).?);
    const loose = try std.fmt.allocPrint(a, "{s}/loose", .{dir});
    try T.expectEqualStrings(loose, (try appFolder(a, T.io, loose)).?);
    try T.expectEqual(null, try appFolder(a, T.io, try std.fmt.allocPrint(a, "{s}/empty", .{dir})));
    try T.expectEqual(null, try appFolder(a, T.io, "/no/such/folder"));
    const said = try noApp(a, T.io, try std.fmt.allocPrint(a, "{s}/empty", .{dir}), null);
    try T.expect(std.mem.startsWith(u8, said, "There is no lyn.json in /") and std.mem.endsWith(u8, said, "new my-app makes an app"));
}
