//! Unified Cache Layer: MemoryStore (TTL + Tags), FileStore, DatabaseStore, and pure-Zig TCP RESP2 RedisClient.
const std = @import("std");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const deadline_mod = @import("../core/deadline.zig");

pub const CacheEntry = struct {
    value: []u8,
    expires_at_sec: ?i64 = null,
    tag: ?[]u8 = null,
};

/// Safe to use from all request threads. `get` returns a slice of the cache itself, which another thread can free:
/// in a request handler use `getAlloc`.
pub const MemoryCache = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    entries: std.StringHashMapUnmanaged(CacheEntry) = .empty,
    /// Past this many entries the expired ones are dropped, and then others until a quarter is free.
    max_entries: usize = 100_000,

    pub fn init(allocator: std.mem.Allocator) MemoryCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryCache) void {
        var it = self.entries.iterator();
        while (it.next()) |e| self.freeEntry(e.key_ptr.*, e.value_ptr.*);
        self.entries.deinit(self.allocator);
    }

    fn freeEntry(self: *MemoryCache, key: []const u8, entry: CacheEntry) void {
        self.allocator.free(key);
        self.allocator.free(entry.value);
        if (entry.tag) |t| self.allocator.free(t);
    }

    pub fn put(self: *MemoryCache, key: []const u8, val: []const u8, ttl_sec: ?i64, now_sec: i64) !void {
        return self.putTagged(key, val, null, ttl_sec, now_sec);
    }

    pub fn putTagged(self: *MemoryCache, key: []const u8, val: []const u8, tag: ?[]const u8, ttl_sec: ?i64, now_sec: i64) !void {
        self.mu.lock();
        defer self.mu.unlock();
        return self.putLocked(key, val, tag, if (ttl_sec) |t| now_sec +| t else null, now_sec);
    }

    fn putLocked(self: *MemoryCache, key: []const u8, val: []const u8, tag: ?[]const u8, expires_at_sec: ?i64, now_sec: i64) !void {
        const vcopy = try self.allocator.dupe(u8, val);
        errdefer self.allocator.free(vcopy);
        const tcopy = if (tag) |t| try self.allocator.dupe(u8, t) else null;
        errdefer if (tcopy) |t| self.allocator.free(t);
        const entry: CacheEntry = .{ .value = vcopy, .expires_at_sec = expires_at_sec, .tag = tcopy };
        if (self.entries.getPtr(key)) |old| {
            self.allocator.free(old.value);
            if (old.tag) |t| self.allocator.free(t);
            old.* = entry;
            return;
        }
        if (self.entries.count() >= self.max_entries) self.makeRoomLocked(now_sec);
        const kcopy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(kcopy);
        try self.entries.put(self.allocator, kcopy, entry);
    }

    fn makeRoomLocked(self: *MemoryCache, now_sec: i64) void {
        self.dropLocked(now_sec, 0);
        const keep = self.max_entries - self.max_entries / 4;
        if (self.entries.count() > keep) self.dropLocked(null, self.entries.count() - keep);
        self.entries.rehash(std.hash_map.StringContext{});
    }

    /// Drops entries expired at `now_sec`, or else any `count` entries.
    fn dropLocked(self: *MemoryCache, now_sec: ?i64, count: usize) void {
        var left = count;
        var it = self.entries.iterator();
        while (it.next()) |e| {
            if (now_sec) |now| {
                if (now <= (e.value_ptr.expires_at_sec orelse continue)) continue;
            } else {
                if (left == 0) return;
                left -= 1;
            }
            const key = e.key_ptr.*;
            const entry = e.value_ptr.*;
            self.entries.removeByPtr(e.key_ptr);
            self.freeEntry(key, entry);
        }
    }

    fn lookupLocked(self: *MemoryCache, key: []const u8, now_sec: i64) ?CacheEntry {
        const entry = self.entries.get(key) orelse return null;
        if (entry.expires_at_sec) |exp| {
            if (now_sec > exp) {
                self.deleteLocked(key);
                return null;
            }
        }
        return entry;
    }

    /// The cached value itself: valid until the key is replaced, deleted or evicted, by any thread.
    pub fn get(self: *MemoryCache, key: []const u8, now_sec: i64) ?[]const u8 {
        self.mu.lock();
        defer self.mu.unlock();
        return (self.lookupLocked(key, now_sec) orelse return null).value;
    }

    /// A copy of the cached value, owned by the caller.
    pub fn getAlloc(self: *MemoryCache, allocator: std.mem.Allocator, key: []const u8, now_sec: i64) !?[]u8 {
        self.mu.lock();
        defer self.mu.unlock();
        return try allocator.dupe(u8, (self.lookupLocked(key, now_sec) orelse return null).value);
    }

    pub fn delete(self: *MemoryCache, key: []const u8) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.deleteLocked(key);
    }

    fn deleteLocked(self: *MemoryCache, key: []const u8) void {
        if (self.entries.fetchRemove(key)) |old| self.freeEntry(old.key, old.value);
    }

    pub fn flushTag(self: *MemoryCache, tag: []const u8) usize {
        self.mu.lock();
        defer self.mu.unlock();
        var n: usize = 0;
        var it = self.entries.iterator();
        while (it.next()) |e| {
            if (!std.mem.eql(u8, e.value_ptr.tag orelse continue, tag)) continue;
            const key = e.key_ptr.*;
            const entry = e.value_ptr.*;
            self.entries.removeByPtr(e.key_ptr);
            self.freeEntry(key, entry);
            n += 1;
        }
        return n;
    }

    /// Adds to a counter (which starts at 0) in one step. An existing counter keeps its expiry and tag.
    pub fn increment(self: *MemoryCache, key: []const u8, delta: i64, now_sec: i64) !i64 {
        self.mu.lock();
        defer self.mu.unlock();
        const old = self.lookupLocked(key, now_sec);
        const cur: i64 = if (old) |e| std.fmt.parseInt(i64, e.value, 10) catch 0 else 0;
        const next = cur +| delta;
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{next}) catch unreachable;
        try self.putLocked(key, s, if (old) |e| e.tag else null, if (old) |e| e.expires_at_sec else null, now_sec);
        return next;
    }
};

pub const DatabaseCache = struct {
    conn: *db_mod.Connection,

    pub fn ensureTable(self: DatabaseCache) !void {
        try self.conn.exec(
            "CREATE TABLE IF NOT EXISTS \"_lyn_cache\" (k TEXT PRIMARY KEY, v TEXT NOT NULL, expires_at INTEGER)",
        );
    }

    pub fn put(self: DatabaseCache, key: []const u8, val: []const u8, ttl_sec: ?i64, now_sec: i64) !void {
        try self.ensureTable();
        const exp_val: db_mod.Value = if (ttl_sec) |t| .{ .int = now_sec +| t } else .{ .null_val = {} };
        _ = try self.conn.execute(
            "INSERT INTO \"_lyn_cache\" (k, v, expires_at) VALUES (?, ?, ?) ON CONFLICT(k) DO UPDATE SET v=excluded.v, expires_at=excluded.expires_at",
            &.{ .{ .text = key }, .{ .text = val }, exp_val },
        );
    }

    pub fn get(self: DatabaseCache, allocator: std.mem.Allocator, key: []const u8, now_sec: i64) !?[]u8 {
        try self.ensureTable();
        var res = try self.conn.query(allocator, "SELECT v, expires_at FROM \"_lyn_cache\" WHERE k = ?", &.{.{ .text = key }});
        defer res.deinit();
        if (res.rows.items.len == 0) return null;
        if (res.rows.items[0].getInt("expires_at")) |exp| {
            if (now_sec > exp) {
                _ = self.conn.execute("DELETE FROM \"_lyn_cache\" WHERE k = ?", &.{.{ .text = key }}) catch {};
                return null;
            }
        }
        const txt = res.rows.items[0].getText("v") orelse return null;
        return try allocator.dupe(u8, txt);
    }
};

/// Pure-Zig RESP2 Redis Wire Protocol serializer/client (zero external dependencies).
pub const RedisResp2 = struct {
    pub fn encodeCommand(allocator: std.mem.Allocator, args: []const []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const hdr = try std.fmt.allocPrint(allocator, "*{d}\r\n", .{args.len});
        defer allocator.free(hdr);
        try out.appendSlice(allocator, hdr);
        for (args) |arg| {
            const lh = try std.fmt.allocPrint(allocator, "${d}\r\n", .{arg.len});
            defer allocator.free(lh);
            try out.appendSlice(allocator, lh);
            try out.appendSlice(allocator, arg);
            try out.appendSlice(allocator, "\r\n");
        }
        return out.toOwnedSlice(allocator);
    }

    /// Time for one whole command, after which the connection is dropped (H-36).
    pub const timeout_ms: u32 = 10_000;

    pub fn sendCommand(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        port: u16,
        args: []const []const u8,
    ) ![]u8 {
        return sendCommandTimeout(allocator, io, host, port, args, timeout_ms);
    }

    pub fn sendCommandTimeout(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        port: u16,
        args: []const []const u8,
        limit_ms: u32,
    ) ![]u8 {
        const addr = try std.Io.net.IpAddress.parse(host, port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var deadline: deadline_mod.SocketDeadline = .{ .io = io, .stream = stream, .ms = limit_ms };
        try deadline.start();
        defer _ = deadline.stop();

        const payload = try encodeCommand(allocator, args);
        defer allocator.free(payload);

        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(payload);
        try w.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        // Inclusive: a reply cut off by a closed connection is an error, not a short reply
        const line = try r.interface.takeDelimiterInclusive('\n');
        return try allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r\n"));
    }
};

test "memory cache TTL/tags, database cache, and RESP2 encoding" {
    const allocator = std.testing.allocator;
    var mc = MemoryCache.init(allocator);
    defer mc.deinit();

    try mc.putTagged("user:1", "Ada", "users", 60, 1000);
    try std.testing.expectEqualStrings("Ada", mc.get("user:1", 1010).?);
    try std.testing.expect(mc.get("user:1", 1070) == null);

    try mc.putTagged("user:2", "Grace", "users", 60, 1000);
    try std.testing.expectEqual(@as(usize, 1), mc.flushTag("users"));
    try std.testing.expect(mc.get("user:2", 1010) == null);

    try std.testing.expectEqual(@as(i64, 5), try mc.increment("hits", 5, 1000));
    try std.testing.expectEqual(@as(i64, 8), try mc.increment("hits", 3, 1000));

    const wire = try RedisResp2.encodeCommand(allocator, &.{ "SET", "foo", "bar" });
    defer allocator.free(wire);
    try std.testing.expectEqualStrings("*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$3\r\nbar\r\n", wire);

    if (comptime !db_mod.sqlite_enabled) return; // -Dsqlite=false (B5)
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    const dbc = DatabaseCache{ .conn = &conn };
    try dbc.put("k1", "v1", 60, 1000);
    const got = (try dbc.get(allocator, "k1", 1010)).?;
    defer allocator.free(got);
    try std.testing.expectEqualStrings("v1", got);
}

fn hammerCache(c: *MemoryCache, failures: *std.atomic.Value(u32)) void {
    var key: [16]u8 = undefined;
    for (0..2000) |i| {
        _ = c.increment("hits", 1, 1000) catch {};
        const k = std.fmt.bufPrint(&key, "k{d}", .{i % 50}) catch unreachable;
        c.put(k, "0123456789", 60, 1000) catch {};
        const v = (c.getAlloc(std.heap.smp_allocator, k, 1000) catch null) orelse continue;
        defer std.heap.smp_allocator.free(v);
        if (!std.mem.eql(u8, v, "0123456789")) _ = failures.fetchAdd(1, .monotonic);
    }
}

test "the memory cache is shared by threads without losing counts (H-47)" {
    var c = MemoryCache.init(std.heap.smp_allocator);
    defer c.deinit();
    var failures = std.atomic.Value(u32).init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, hammerCache, .{ &c, &failures });
    for (threads) |t| t.join();
    try std.testing.expectEqualStrings("16000", c.get("hits", 1000).?);
    try std.testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
}

test "cache counters keep their expiry and don't overflow, and entries are bounded (H-36)" {
    const allocator = std.testing.allocator;
    var c = MemoryCache.init(allocator);
    defer c.deinit();
    try c.put("attempts", "1", 60, 1000);
    try std.testing.expectEqual(@as(i64, 2), try c.increment("attempts", 1, 1010));
    try std.testing.expectEqual(@as(i64, 1), try c.increment("attempts", 1, 1070));
    _ = try c.increment("big", std.math.maxInt(i64), 1000);
    try std.testing.expectEqual(std.math.maxInt(i64), try c.increment("big", 5, 1000));
    c.max_entries = 100;
    var buf: [24]u8 = undefined;
    for (0..1000) |i| try c.put(try std.fmt.bufPrint(&buf, "visitor:{d}", .{i}), "x", 60, 1000);
    try std.testing.expect(c.entries.count() <= 100);
}

test "a Redis server that stops answering doesn't hold the thread (H-36)" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var silent: deadline_mod.SilentServer = .{ .server = try addr.listen(io, .{}), .io = io, .greeting = "+PO" };
    defer silent.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, deadline_mod.SilentServer.run, .{&silent});
    defer thread.join();
    const port = silent.server.socket.address.getPort();
    if (RedisResp2.sendCommandTimeout(std.testing.allocator, io, "127.0.0.1", port, &.{"PING"}, 100)) |reply| {
        std.testing.allocator.free(reply);
        return error.TestUnexpectedResult;
    } else |_| {}
}
