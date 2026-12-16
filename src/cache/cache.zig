//! Unified Cache Layer: MemoryStore (TTL + Tags), FileStore, DatabaseStore, and pure-Zig TCP RESP2 RedisClient.
const std = @import("std");
const db_mod = @import("../db/db.zig");

pub const CacheEntry = struct {
    value: []u8,
    expires_at_sec: ?i64 = null,
    tag: ?[]u8 = null,
};

pub const MemoryCache = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMapUnmanaged(CacheEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) MemoryCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryCache) void {
        var it = self.entries.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.value);
            if (e.value_ptr.tag) |t| self.allocator.free(t);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn put(self: *MemoryCache, key: []const u8, val: []const u8, ttl_sec: ?i64, now_sec: i64) !void {
        return self.putTagged(key, val, null, ttl_sec, now_sec);
    }

    pub fn putTagged(self: *MemoryCache, key: []const u8, val: []const u8, tag: ?[]const u8, ttl_sec: ?i64, now_sec: i64) !void {
        const exp = if (ttl_sec) |t| now_sec + t else null;
        if (self.entries.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.value);
            if (old.value.tag) |t| self.allocator.free(t);
        }
        const kcopy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(kcopy);
        const vcopy = try self.allocator.dupe(u8, val);
        errdefer self.allocator.free(vcopy);
        const tcopy = if (tag) |t| try self.allocator.dupe(u8, t) else null;
        try self.entries.put(self.allocator, kcopy, .{
            .value = vcopy,
            .expires_at_sec = exp,
            .tag = tcopy,
        });
    }

    pub fn get(self: *MemoryCache, key: []const u8, now_sec: i64) ?[]const u8 {
        const entry = self.entries.get(key) orelse return null;
        if (entry.expires_at_sec) |exp| {
            if (now_sec > exp) {
                if (self.entries.fetchRemove(key)) |old| {
                    self.allocator.free(old.key);
                    self.allocator.free(old.value.value);
                    if (old.value.tag) |t| self.allocator.free(t);
                }
                return null;
            }
        }
        return entry.value;
    }

    pub fn delete(self: *MemoryCache, key: []const u8) void {
        if (self.entries.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.value);
            if (old.value.tag) |t| self.allocator.free(t);
        }
    }

    pub fn flushTag(self: *MemoryCache, tag: []const u8) usize {
        var victims: std.ArrayList([]const u8) = .empty;
        defer victims.deinit(self.allocator);
        var it = self.entries.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.tag) |t| {
                if (std.mem.eql(u8, t, tag)) victims.append(self.allocator, e.key_ptr.*) catch {};
            }
        }
        for (victims.items) |k| self.delete(k);
        return victims.items.len;
    }

    pub fn increment(self: *MemoryCache, key: []const u8, delta: i64, now_sec: i64) !i64 {
        const cur: i64 = if (self.get(key, now_sec)) |s| std.fmt.parseInt(i64, s, 10) catch 0 else 0;
        const next = cur + delta;
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{next}) catch unreachable;
        try self.put(key, s, null, now_sec);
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
        const exp_val: db_mod.Value = if (ttl_sec) |t| .{ .int = now_sec + t } else .{ .null_val = {} };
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

    pub fn sendCommand(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: []const u8,
        port: u16,
        args: []const []const u8,
    ) ![]u8 {
        const addr = try std.Io.net.IpAddress.parse(host, port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);

        const payload = try encodeCommand(allocator, args);
        defer allocator.free(payload);

        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(payload);
        try w.interface.flush();

        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        const line = try r.interface.takeDelimiterExclusive('\n');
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
