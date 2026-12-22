//! Lightweight, zero-dependency cross-thread Mutex for shared HTTP server state
//! (`Profiler`, `RateLimiter`, `LiveHub`, `AdminPanel`, `DevRpcState`).
const std = @import("std");

pub const Mutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn lock(self: *Mutex) void {
        var spins: usize = 0;
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            if (spins < 32) {
                std.atomic.spinLoopHint();
                spins += 1;
            } else if (spins < 256 or @import("builtin").os.tag == .windows) {
                std.Thread.yield() catch std.atomic.spinLoopHint();
                spins += 1;
            } else {
                // Held for long (a slow query): wait without using up a processor
                const pause: std.posix.timespec = .{ .sec = 0, .nsec = 100_000 };
                _ = std.posix.system.nanosleep(&pause, null);
            }
        }
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }

    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }
};

/// Set by `App.handle`: this thread is answering a request.
pub threadlocal var in_request: bool = false;

/// Blocks the calling thread for about `ms` milliseconds.
pub fn sleepMs(ms: u32) void {
    if (@import("builtin").os.tag == .windows) {
        const windows = std.os.windows;
        const interval: windows.LARGE_INTEGER = -@as(windows.LARGE_INTEGER, ms) * 10_000; // 100 ns units, relative
        _ = windows.ntdll.NtDelayExecution(.FALSE, &interval);
        return;
    }
    const pause: std.posix.timespec = .{ .sec = ms / 1000, .nsec = @as(i64, ms % 1000) * 1_000_000 };
    _ = std.posix.system.nanosleep(&pause, null);
}

test "Mutex protects concurrent ArrayList mutations across 8 threads" {
    const allocator = std.testing.allocator;
    const Shared = struct {
        mu: Mutex = .{},
        items: std.ArrayList(usize) = .empty,
        alloc: std.mem.Allocator,
    };
    var shared = Shared{ .alloc = allocator };
    defer shared.items.deinit(allocator);

    const Worker = struct {
        fn run(s: *Shared, id: usize) void {
            var i: usize = 0;
            while (i < 250) : (i += 1) {
                s.mu.lock();
                defer s.mu.unlock();
                s.items.append(s.alloc, id * 1000 + i) catch unreachable;
            }
        }
    };

    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, idx| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ &shared, idx });
    }
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 8 * 250), shared.items.items.len);
}
