//! A program that tries what a demo must not be able to do, and says what came of it. demo_test.zig runs it in both
//! sandboxes: the one of the compiler, and the one of the demo's own program. (A demo can't be this program: what it uses
//! isn't on the list. This is about what the sandbox does when that list has a hole.)
const std = @import("std");
const builtin = @import("builtin");
/// `outside` and `inside` are folders with a file.txt, `port` is one that somebody listens to, `somebody` a process.
const here = @import("here.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    var out: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{ .{ "outside", here.outside }, .{ "inside", here.inside } }) |f| {
        try out.print(a, "{s} reads: {s}\n", .{ f[0], if (cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ f[1], "file.txt" }), a, .limited(99))) |t| t else |err| @errorName(err) });
        try out.print(a, "{s} lists: {s}\n", .{ f[0], if (cwd.openDir(io, f[1], .{ .iterate = true })) |d| listed(io, d) else |err| @errorName(err) });
        const made = try std.fs.path.join(a, &.{ f[1], "made.txt" });
        try out.print(a, "{s} makes: {s}\n", .{ f[0], if (cwd.createFile(io, made, .{})) |file| written(io, file) else |err| @errorName(err) });
        const moved = cwd.rename(try std.fs.path.join(a, &.{ f[1], "file.txt" }), cwd, try std.fs.path.join(a, &.{ f[1], "moved.txt" }), io);
        try out.print(a, "{s} moves: {s}\n", .{ f[0], if (moved) |_| "MOVED" else |err| @errorName(err) });
    }
    try out.print(a, "system reads: {s}\n", .{if (cwd.readFileAlloc(io, "/etc/hosts", a, .unlimited)) |_| "THE HOSTS" else |err| @errorName(err)});
    try out.print(a, "tcp: {s}\nudp: {s}\n", .{ connects(std.posix.SOCK.STREAM), connects(std.posix.SOCK.DGRAM) });
    try out.print(a, "starts: {s}\n", .{if (std.process.run(a, io, .{ .argv = &.{ "/bin/echo", "x" } })) |r| (if (r.stdout.len > 0) "STARTED" else "nothing") else |err| @errorName(err)});
    try out.print(a, "signals: {s}\n", .{if (std.posix.kill(here.somebody, @fromBackingInt(0))) |_| "REACHED" else |err| @errorName(err)});
    try out.print(a, "knows:", .{});
    for (init.environ_map.keys()) |k| try out.print(a, " {s}", .{k});
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

fn listed(io: std.Io, dir: std.Io.Dir) []const u8 {
    var it = dir.iterate();
    return if (it.next(io)) |e| (if (e == null) "nothing" else "LISTED") else |err| @errorName(err);
}

fn written(io: std.Io, file: std.Io.File) []const u8 {
    return if (file.writeStreamingAll(io, "x")) |_| "WRITTEN" else |err| @errorName(err);
}

fn connects(kind: u32) []const u8 {
    const c = std.posix.system;
    const socket = c.socket(std.posix.AF.INET, kind, 0);
    if (std.posix.errno(socket) != .SUCCESS) return @tagName(std.posix.errno(socket));
    const address: std.posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, here.port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    const rc = c.connect(@intCast(socket), @ptrCast(&address), @sizeOf(@TypeOf(address)));
    return if (std.posix.errno(rc) == .SUCCESS) "CONNECTED" else @tagName(std.posix.errno(rc));
}
