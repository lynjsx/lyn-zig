//! A time limit for a whole exchange with another server (Redis, SMTP): std's blocking sockets have none of their own.
const std = @import("std");
const sync = @import("sync.zig");

/// Shuts `stream` down when `ms` have passed, which ends a blocked read or write with an error. `start` it right
/// after connecting and `stop` it before closing the stream. Keep it at one address in between.
pub const SocketDeadline = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    ms: u32,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    expired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn start(self: *SocketDeadline) !void {
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    /// Returns whether the time ran out.
    pub fn stop(self: *SocketDeadline) bool {
        self.done.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        return self.expired.load(.acquire);
    }

    fn watch(self: *SocketDeadline) void {
        var waited: u32 = 0;
        while (!self.done.load(.acquire)) {
            if (waited >= self.ms) {
                self.expired.store(true, .release);
                return shutdownSocket(self.io, self.stream, .both);
            }
            const step: u32 = if (waited < 50) 1 else 10;
            sync.sleepMs(step);
            waited += step;
        }
    }
};

/// Shutting down a socket that the peer already closed is not an error worth reporting (and std treats some of
/// the errno values it can give as bugs), so the result is ignored.
pub fn shutdownSocket(io: std.Io, stream: std.Io.net.Stream, how: std.Io.net.ShutdownHow) void {
    if (@import("builtin").os.tag == .windows) return stream.shutdown(io, how) catch {};
    _ = std.posix.system.shutdown(stream.socket.handle, switch (how) {
        .recv => std.posix.SHUT.RD,
        .send => std.posix.SHUT.WR,
        .both => std.posix.SHUT.RDWR,
    });
}

/// For tests: accepts one connection, sends `greeting` and then says nothing until the other side hangs up.
pub const SilentServer = struct {
    server: std.Io.net.Server,
    io: std.Io,
    greeting: []const u8,

    pub fn run(self: *SilentServer) void {
        const stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);
        var wbuf: [64]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        w.interface.writeAll(self.greeting) catch return;
        w.interface.flush() catch return;
        var rbuf: [1024]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        _ = r.interface.discardRemaining() catch return;
    }
};
