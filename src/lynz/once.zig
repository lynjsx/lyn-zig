//! A program that is one page: what a demo of Studio's Online Explorer becomes (`lynz demo:render` writes its `main.zig`).
//! There is nothing in it but what draws a page: no server, no database, no files, and none of `std.Io`. It writes the page
//! to its output and ends. A component that fails, and a panic, are no page: they are said on the error output.
const std = @import("std");
const lynz = @import("lynz.zig");
const Request = @import("../http/request.zig").Request;
const node = @import("../core/node.zig");

/// The declarations of a `main.zig` that keep `std`'s own ways out of the program: `std.debug` and `std.log` have an `Io`
/// of their own, with everything that one can do.
pub const options: std.Options = .{ .enable_segfault_handler = false, .logFn = quiet };
pub const no_io: std.Io = .failing;
pub const panic = std.debug.FullPanic(panicked);

/// `render` is a page's function without parameters.
pub fn main(comptime render: anytype, title: []const u8) u8 {
    const a = std.heap.page_allocator;
    var failure: lynz.Failure = .{};
    var req = Request.init(a, "GET", "/") catch return says("out of memory", .{});
    const page = struct {
        fn f(_: *Request) anyerror!node.Node {
            return render();
        }
    }.f;
    var arena = std.heap.ArenaAllocator.init(a);
    req.allocator = arena.allocator();
    const res = lynz.renderPage(&.{ .spa = false, .failure = &failure }, title, 200, page, &req) catch |err| return says("The page gives an error: {s}", .{@errorName(err)});
    if (failure.err) |err| return says("<{s}> gives an error: {s}", .{ failure.component, @errorName(err) });
    if (res.status != 200) return says("The page nests too deep", .{});
    return if (write(1, res.body)) 0 else 1;
}

fn says(comptime fmt: []const u8, args: anytype) u8 {
    var buf: [2000]u8 = undefined;
    _ = write(2, std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch "the demo fails\n");
    return 1;
}

fn write(fd: std.posix.fd_t, text: []const u8) bool {
    var left = text;
    while (left.len > 0) {
        const n = std.posix.system.write(fd, left.ptr, left.len);
        switch (std.posix.errno(n)) {
            .SUCCESS => left = left[@intCast(n)..],
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

fn panicked(msg: []const u8, _: ?usize) noreturn {
    _ = says("The demo panics: {s}", .{msg[0..@min(msg.len, 1000)]});
    std.posix.system.exit(1);
}

fn quiet(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}
