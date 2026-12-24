//! What one request did, for Studio's Profiler: the database notes its statements here, and the app the route that
//! answered. Only there while a request is answered and somebody listens (`App.on_request`), so it costs nothing in production.
const std = @import("std");

const Value = std.json.Value;

pub const Query = struct {
    sql: []const u8,
    bindings: []const Value = &.{},
    duration_us: u64,
    /// The rows that it read, or changed
    rows: i64,
    /// Seconds since 1970
    at: f64,
};

pub const Trace = struct {
    /// Of the request
    allocator: std.mem.Allocator,
    queries: std.ArrayList(Query) = .empty,
    query_count: usize = 0,
    sql_us: u64 = 0,
    /// The name of the page, endpoint or server function that answered, and the route's pattern
    handler: []const u8 = "",
    pattern: []const u8 = "",
    /// Contexts that the page read, with their values as JSON
    contexts: std.ArrayList(struct { name: []const u8, json: []const u8 }) = .empty,

    /// Statements of one request that are kept
    pub const max_queries = 50;

    pub fn isFull(self: *const Trace) bool {
        return self.queries.items.len >= max_queries;
    }

    pub fn addQuery(self: *Trace, q: Query) void {
        self.query_count += 1;
        self.sql_us += q.duration_us;
        if (self.isFull()) return;
        self.queries.append(self.allocator, q) catch {};
    }

    pub fn addContext(self: *Trace, name: []const u8, json: []const u8) void {
        for (self.contexts.items) |c| if (std.mem.eql(u8, c.name, name)) return;
        // (their owners may free them before the request is over)
        const kept = self.allocator.dupe(u8, json) catch return;
        self.contexts.append(self.allocator, .{ .name = self.allocator.dupe(u8, name) catch return, .json = kept }) catch {};
    }
};

pub threadlocal var current: ?*Trace = null;

fn clock(comptime id: anytype) i128 {
    if (@import("builtin").os.tag == .windows) return 0;
    var ts: std.posix.timespec = undefined;
    if (std.posix.errno(std.posix.system.clock_gettime(id, &ts)) != .SUCCESS) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Microseconds of a clock that only goes forward, for how long something takes. (0 on Windows, where only `std.Io` has one.)
pub fn microseconds() u64 {
    return @intCast(@divTrunc(clock(std.posix.CLOCK.MONOTONIC), 1000));
}

/// Seconds since 1970, with their fraction.
pub fn now() f64 {
    return @as(f64, @floatFromInt(@divTrunc(clock(std.posix.CLOCK.REALTIME), 1_000_000))) / 1000.0;
}

test "a request's statements: the first fifty are kept, all are counted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var t: Trace = .{ .allocator = arena.allocator() };
    for (0..60) |i| t.addQuery(.{ .sql = "SELECT 1", .duration_us = 2, .rows = 1, .at = @floatFromInt(i) });
    try std.testing.expectEqual(@as(usize, 50), t.queries.items.len);
    try std.testing.expectEqual(@as(usize, 60), t.query_count);
    try std.testing.expectEqual(@as(u64, 120), t.sql_us);
    t.addContext("user", "1");
    t.addContext("user", "1");
    try std.testing.expectEqual(@as(usize, 1), t.contexts.items.len);
    if (@import("builtin").os.tag == .windows) return;
    const start = microseconds();
    try std.testing.expect(now() > 1_700_000_000 and microseconds() >= start);
}
