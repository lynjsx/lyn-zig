//! Files that are written as a whole or not at all, so that whoever reads one while it changes never gets half of it.
const std = @import("std");

const cwd = std.Io.Dir.cwd;

/// Makes a folder and those above it. One that is there through a link is there: releases share a folder like that, and
/// `createDirPath` says `NotDir` to it.
pub fn makeFolder(io: std.Io, path: []const u8, rights: std.Io.File.Permissions) !void {
    if (isFolder(io, path)) return;
    if (std.fs.path.dirname(path)) |above| try makeFolder(io, above, rights);
    cwd().createDir(io, path, rights) catch |err| if (err != error.PathAlreadyExists or !isFolder(io, path)) return err;
}

fn isFolder(io: std.Io, path: []const u8) bool {
    const s = cwd().statFile(io, path, .{}) catch return false;
    return s.kind == .directory;
}

/// The folder that this file belongs in.
pub fn makeFolderOf(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try makeFolder(io, d, .default_dir);
}

/// Writes the file, over the one that is there. (What is there is replaced, also when it is a link: nothing is written
/// where it leads.)
pub fn replace(io: std.Io, path: []const u8, text: []const u8) !void {
    try makeFolderOf(io, path);
    var f = try cwd().createFileAtomic(io, path, .{ .replace = true });
    defer f.deinit(io);
    try f.file.writeStreamingAll(io, text);
    try f.replace(io);
}

/// Writes a file that isn't there yet. `error.PathAlreadyExists` when it is, also as a link to nothing.
pub fn create(io: std.Io, path: []const u8, text: []const u8) !void {
    try makeFolderOf(io, path);
    var f = try cwd().createFileAtomic(io, path, .{});
    defer f.deinit(io);
    try f.file.writeStreamingAll(io, text);
    try f.link(io);
}

/// What is at this path itself: null for nothing.
pub fn kindOf(io: std.Io, path: []const u8) ?std.Io.File.Kind {
    const s = cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return s.kind;
}

pub fn read(a: std.mem.Allocator, io: std.Io, path: []const u8, most: usize) ![]u8 {
    return cwd().readFileAlloc(io, path, a, .limited(most));
}

/// One program at a time does what this guards: `lynz serve` and `lynz build` both write the app's code. Waits for the
/// other one. The lock ends with the process that has it.
pub const Lock = struct {
    file: ?std.Io.File,

    pub fn take(io: std.Io, path: []const u8) !Lock {
        try makeFolderOf(io, path);
        const f = try cwd().createFile(io, path, .{ .truncate = false });
        errdefer f.close(io);
        f.lock(io, .exclusive) catch |err| switch (err) {
            // (a disk that knows no locks)
            error.FileLocksUnsupported => {},
            else => return err,
        };
        return .{ .file = f };
    }

    pub fn release(self: *Lock, io: std.Io) void {
        if (self.file) |f| f.close(io);
        self.file = null;
    }
};

const T = std.testing;

test "a folder that is a link to one is there already" {
    const io = T.io;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const dir = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDir(io, "shared", .default_dir);
    try tmp.dir.symLink(io, "shared", "cache", .{ .is_directory = true });
    try tmp.dir.symLink(io, "gone", "broken", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    const at = struct {
        fn f(a: std.mem.Allocator, d: []const u8, name: []const u8) ![]u8 {
            return std.fs.path.join(a, &.{ d, name });
        }
    }.f;
    const a = arena.allocator();
    for (0..2) |_| {
        var lock = try Lock.take(io, try at(a, dir, "cache/lock"));
        lock.release(io);
        try makeFolder(io, try at(a, dir, "cache"), .default_dir);
        try makeFolder(io, try at(a, dir, "cache/app/gen"), .default_dir);
        try replace(io, try at(a, dir, "cache/other/x.txt"), "x");
    }
    try create(io, try at(a, dir, "cache/new/y.txt"), "y");
    _ = try tmp.dir.statFile(io, "shared/app/gen", .{});
    _ = try tmp.dir.statFile(io, "shared/new/y.txt", .{});
    for ([_][]const u8{ "broken/x", "file", "file/x" }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        if (makeFolder(io, try at(a, dir, bad), .default_dir)) |_| return error.WasMade else |_| {}
    }
}

test "a file is written as a whole, and never through a link" {
    const io = T.io;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [200]u8 = undefined;
    const at = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/a b/x.txt", .{tmp.sub_path});
    try T.expectEqual(null, kindOf(io, at));
    try create(io, at, "one");
    try T.expectError(error.PathAlreadyExists, create(io, at, "two"));
    try replace(io, at, "three");
    const now = try read(T.allocator, io, at, 100);
    defer T.allocator.free(now);
    try T.expectEqualStrings("three", now);
    if (@import("builtin").os.tag == .windows) return;
    try tmp.dir.symLink(io, "elsewhere.txt", "link", .{});
    var buf2: [200]u8 = undefined;
    const link = try std.fmt.bufPrint(&buf2, ".zig-cache/tmp/{s}/link", .{tmp.sub_path});
    try T.expectEqual(std.Io.File.Kind.sym_link, kindOf(io, link).?);
    try T.expectError(error.PathAlreadyExists, create(io, link, "x"));
    try replace(io, link, "mine");
    try T.expectEqual(std.Io.File.Kind.file, kindOf(io, link).?);
    try T.expectError(error.FileNotFound, tmp.dir.statFile(io, "elsewhere.txt", .{}));
}

test "a lock is for one at a time" {
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [200]u8 = undefined;
    const at = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/cache/lock", .{tmp.sub_path});
    const Shared = struct {
        path: []const u8,
        inside: std.atomic.Value(u32) = .init(0),
        both: std.atomic.Value(bool) = .init(false),

        fn run(s: *@This()) void {
            for (0..20) |_| {
                var l = Lock.take(T.io, s.path) catch return s.both.store(true, .release);
                defer l.release(T.io);
                if (s.inside.fetchAdd(1, .acq_rel) != 0) s.both.store(true, .release);
                std.Thread.yield() catch {};
                _ = s.inside.fetchSub(1, .acq_rel);
            }
        }
    };
    var s: Shared = .{ .path = at };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.run, .{&s});
    for (threads) |t| t.join();
    try T.expect(!s.both.load(.acquire));

    // Given back once, however often it is said
    var again = try Lock.take(T.io, at);
    again.release(T.io);
    try T.expect(again.file == null);
    again.release(T.io);
}
