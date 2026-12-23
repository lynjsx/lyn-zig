//! Files that are written as a whole or not at all, so that whoever reads one while it changes never gets half of it.
const std = @import("std");

const cwd = std.Io.Dir.cwd;

/// Writes the file, over the one that is there. (What is there is replaced, also when it is a link: nothing is written
/// where it leads.)
pub fn replace(io: std.Io, path: []const u8, text: []const u8) !void {
    var f = try cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
    defer f.deinit(io);
    try f.file.writeStreamingAll(io, text);
    try f.replace(io);
}

/// Writes a file that isn't there yet. `error.PathAlreadyExists` when it is, also as a link to nothing.
pub fn create(io: std.Io, path: []const u8, text: []const u8) !void {
    var f = try cwd().createFileAtomic(io, path, .{ .make_path = true });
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
        if (std.fs.path.dirname(path)) |d| try cwd().createDirPath(io, d);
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
