//! The app's cache: `lyn.cache.remember(T, a, "key", 60, load, .{})`, `get`, `put`, `forget`, `increment`, kept in
//! memory, in files, in the database or in Redis (`CACHE_STORE` in .env, see docs/cache.md), and those stores on their own.
const std = @import("std");
const files_mod = @import("../core/files.zig");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const outbound = @import("../core/outbound.zig");
const running = @import("../core/running.zig");
const deadline_mod = @import("../core/deadline.zig");

pub const CacheEntry = struct {
    value: []u8,
    expires_at_sec: ?i64 = null,
    tag: ?[]u8 = null,
};

/// An entry as Studio lists it: its key, and never its value, which may be what one visitor saw.
pub const Item = struct { key: []const u8, bytes: usize, expires_at: ?i64 };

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

    /// Up to `limit` entries that are still good, by key. (Use an arena.)
    pub fn items(self: *MemoryCache, arena: std.mem.Allocator, limit: usize, now_sec: i64) ![]Item {
        self.mu.lock();
        defer self.mu.unlock();
        var out: std.ArrayList(Item) = .empty;
        var it = self.entries.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.expires_at_sec) |t| if (now_sec > t) continue;
            try out.append(arena, .{ .key = e.key_ptr.*, .bytes = e.value_ptr.value.len, .expires_at = e.value_ptr.expires_at_sec });
        }
        std.mem.sort(Item, out.items, {}, byKey);
        const kept = out.items[0..@min(out.items.len, limit)];
        for (kept) |*i| i.key = try arena.dupe(u8, i.key);
        return kept;
    }

    pub fn flush(self: *MemoryCache) void {
        self.mu.lock();
        defer self.mu.unlock();
        var it = self.entries.iterator();
        while (it.next()) |e| self.freeEntry(e.key_ptr.*, e.value_ptr.*);
        self.entries.clearRetainingCapacity();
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
        return self.incrementFor(key, delta, null, now_sec);
    }

    /// The same; a new counter lives for `ttl_sec`.
    pub fn incrementFor(self: *MemoryCache, key: []const u8, delta: i64, ttl_sec: ?i64, now_sec: i64) !i64 {
        self.mu.lock();
        defer self.mu.unlock();
        const old = self.lookupLocked(key, now_sec);
        const cur: i64 = if (old) |e| std.fmt.parseInt(i64, e.value, 10) catch 0 else 0;
        const next = cur +| delta;
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{next}) catch unreachable;
        try self.putLocked(key, s, if (old) |e| e.tag else null, if (old) |e| e.expires_at_sec else if (ttl_sec) |t| now_sec +| t else null, now_sec);
        return next;
    }
};

fn byKey(_: void, x: Item, y: Item) bool {
    return std.mem.lessThan(u8, x.key, y.key);
}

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

    pub fn forget(self: DatabaseCache, key: []const u8) !void {
        try self.ensureTable();
        _ = try self.conn.execute("DELETE FROM \"_lyn_cache\" WHERE k = ?", &.{.{ .text = key }});
    }

    pub fn items(self: DatabaseCache, arena: std.mem.Allocator, limit: usize, now_sec: i64) ![]Item {
        try self.ensureTable();
        const res = try self.conn.query(arena, "SELECT k, LENGTH(CAST(v AS BLOB)) AS n, expires_at FROM \"_lyn_cache\" WHERE expires_at IS NULL OR expires_at >= ? ORDER BY k LIMIT ?", &.{ .{ .int = now_sec }, .{ .int = @intCast(limit) } });
        const out = try arena.alloc(Item, res.rows.items.len);
        for (res.rows.items, out) |*r, *i| i.* = .{ .key = r.getText("k") orelse "", .bytes = @intCast(r.getInt("n") orelse 0), .expires_at = r.getInt("expires_at") };
        return out;
    }

    pub fn flush(self: DatabaseCache) !void {
        try self.ensureTable();
        _ = try self.conn.execute("DELETE FROM \"_lyn_cache\"", &.{});
    }

    /// Adds to a counter in one step, also between processes. An existing counter keeps its expiry.
    pub fn increment(self: DatabaseCache, key: []const u8, delta: i64, ttl_sec: ?i64, now_sec: i64) !i64 {
        try self.ensureTable();
        const exp_val: db_mod.Value = if (ttl_sec) |t| .{ .int = now_sec +| t } else .{ .null_val = {} };
        var res = try self.conn.query(self.conn.allocator, "INSERT INTO \"_lyn_cache\" (k, v, expires_at) VALUES (?, ?, ?) ON CONFLICT(k) DO UPDATE SET " ++
            "v = CASE WHEN expires_at < ? THEN excluded.v ELSE CAST(CAST(v AS INTEGER) + ? AS TEXT) END, " ++
            "expires_at = CASE WHEN expires_at < ? THEN excluded.expires_at ELSE expires_at END RETURNING CAST(v AS INTEGER) AS n", &.{ .{ .text = key }, .{ .int = delta }, exp_val, .{ .int = now_sec }, .{ .int = delta }, .{ .int = now_sec } });
        defer res.deinit();
        if (res.rows.items.len == 0) return error.CacheFailed;
        return res.rows.items[0].getInt("n") orelse error.CacheFailed;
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

/// One file per entry in `dir`, named by a hash of the key: shared by the processes of one machine, kept over restarts.
pub const FileCache = struct {
    io: std.Io,
    dir: []const u8,

    pub const max_bytes = 64 * 1024 * 1024;

    fn pathOf(self: FileCache, buf: []u8, key: []const u8, suffix: []const u8) ![]const u8 {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(key, &h, .{});
        return std.fmt.bufPrint(buf, "{s}/{s}{s}", .{ self.dir, std.fmt.bytesToHex(h, .lower), suffix });
    }

    pub fn put(self: FileCache, key: []const u8, val: []const u8, ttl_sec: ?i64, now_sec: i64) !void {
        try files_mod.makeFolder(self.io, self.dir, .fromMode(0o700));
        var raw: [8]u8 = undefined;
        self.io.random(&raw);
        var b1: [1024]u8 = undefined;
        var b2: [1024]u8 = undefined;
        var head: [32]u8 = undefined;
        var ext: [17]u8 = undefined;
        const tmp = try self.pathOf(&b1, key, try std.fmt.bufPrint(&ext, ".{s}", .{std.fmt.bytesToHex(raw, .lower)}));
        const cwd = std.Io.Dir.cwd();
        {
            // Written beside it and then moved: a reader gets the old entry or the new one, whole
            var f = try cwd.createFile(self.io, tmp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
            defer f.close(self.io);
            errdefer cwd.deleteFile(self.io, tmp) catch {};
            try f.writeStreamingAll(self.io, try std.fmt.bufPrint(&head, "{d}\n", .{if (ttl_sec) |t| now_sec +| t else std.math.maxInt(i64)}));
            try f.writeStreamingAll(self.io, val);
        }
        try cwd.rename(tmp, cwd, try self.pathOf(&b2, key, ""), self.io);
    }

    pub fn get(self: FileCache, allocator: std.mem.Allocator, key: []const u8, now_sec: i64) !?[]u8 {
        var buf: [1024]u8 = undefined;
        const path = try self.pathOf(&buf, key, "");
        const all = std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(max_bytes + 32)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer allocator.free(all);
        const nl = std.mem.indexOfScalar(u8, all, '\n') orelse return null;
        const until = std.fmt.parseInt(i64, all[0..nl], 10) catch return null;
        // (left for the next `put`: deleting it here could delete a fresh one another process just wrote)
        if (now_sec > until) return null;
        return try allocator.dupe(u8, all[nl + 1 ..]);
    }

    pub fn forget(self: FileCache, key: []const u8) !void {
        var buf: [1024]u8 = undefined;
        std.Io.Dir.cwd().deleteFile(self.io, try self.pathOf(&buf, key, "")) catch |err| if (err != error.FileNotFound) return err;
    }

    /// Every entry's file. What else is in the folder stays.
    pub fn flush(self: FileCache) !void {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch |err| if (err == error.FileNotFound) return else return err;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |e| {
            if (e.kind != .file or e.name.len != 64) continue;
            for (e.name) |c| {
                if (!std.ascii.isHex(c)) break;
            } else dir.deleteFile(self.io, e.name) catch |err| if (err != error.FileNotFound) return err;
        }
    }

    pub fn increment(self: FileCache, key: []const u8, delta: i64, ttl_sec: ?i64, now_sec: i64) !i64 {
        try files_mod.makeFolder(self.io, self.dir, .fromMode(0o700));
        var buf: [1024]u8 = undefined;
        var lock = try std.Io.Dir.cwd().createFile(self.io, try std.fmt.bufPrint(&buf, "{s}/.lock", .{self.dir}), .{ .truncate = false, .lock = .exclusive, .permissions = .fromMode(0o600) });
        defer lock.close(self.io);
        var until: ?i64 = if (ttl_sec) |t| now_sec +| t else null;
        var cur: i64 = 0;
        var small: [128]u8 = undefined;
        var b2: [1024]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(self.io, try self.pathOf(&b2, key, ""), &small)) |all| {
            const nl = std.mem.indexOfScalar(u8, all, '\n') orelse 0;
            const exp = std.fmt.parseInt(i64, all[0..nl], 10) catch 0;
            if (now_sec <= exp) {
                cur = std.fmt.parseInt(i64, all[@min(nl + 1, all.len)..], 10) catch 0;
                until = if (exp == std.math.maxInt(i64)) null else exp;
            }
        } else |_| {}
        const next = cur +| delta;
        var num: [24]u8 = undefined;
        try self.put(key, try std.fmt.bufPrint(&num, "{d}", .{next}), if (until) |u| u - now_sec else null, now_sec);
        return next;
    }
};

/// Redis or Valkey over TCP, with a password and TLS. Each command has its own connection.
pub const RedisCache = struct {
    io: std.Io,
    host: []const u8 = "127.0.0.1",
    port: u16 = 6379,
    username: []const u8 = "",
    password: []const u8 = "",
    db: u32 = 0,
    tls: bool = false,
    timeout_ms: u32 = 5_000,
    /// Before every key, so that apps can share a server
    prefix: []const u8 = "",

    pub const Reply = union(enum) {
        nil,
        text: []u8,
        int: i64,
    };

    /// Sends one command. A text reply belongs to the caller. `error.RedisError` for an error reply.
    pub fn command(self: RedisCache, allocator: std.mem.Allocator, args: []const []const u8) !Reply {
        const conn = try outbound.Conn.open(allocator, self.io, .{ .host = self.host, .port = self.port, .allow_private = true, .timeout_ms = self.timeout_ms });
        defer conn.close();
        return self.run(allocator, conn, args) catch |err| if (conn.timedOut()) error.Timeout else err;
    }

    fn run(self: RedisCache, allocator: std.mem.Allocator, conn: *outbound.Conn, args: []const []const u8) !Reply {
        if (self.tls) try conn.startTls(self.host);
        if (self.password.len > 0) {
            // (a password in the clear only on this machine)
            if (!self.tls and !outbound.isLoopback(conn.peer) and outbound.isPublic(conn.peer)) return error.RedisAuthRequiresTls;
            const with_user = [_][]const u8{ "AUTH", self.username, self.password };
            const alone = [_][]const u8{ "AUTH", self.password };
            try drop(allocator, try ask(allocator, conn, if (self.username.len > 0) &with_user else &alone));
        }
        if (self.db != 0) {
            var num: [12]u8 = undefined;
            try drop(allocator, try ask(allocator, conn, &.{ "SELECT", try std.fmt.bufPrint(&num, "{d}", .{self.db}) }));
        }
        return ask(allocator, conn, args);
    }

    fn drop(allocator: std.mem.Allocator, r: Reply) !void {
        if (r == .text) allocator.free(r.text);
    }

    fn ask(allocator: std.mem.Allocator, conn: *outbound.Conn, args: []const []const u8) !Reply {
        const w = conn.writer();
        try w.print("*{d}\r\n", .{args.len});
        for (args) |arg| {
            try w.print("${d}\r\n", .{arg.len});
            try w.writeAll(arg);
            try w.writeAll("\r\n");
        }
        try conn.flush();
        return readReply(allocator, conn.reader());
    }

    fn readReply(allocator: std.mem.Allocator, r: *std.Io.Reader) !Reply {
        const line = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) return error.RedisProtocolError;
        const rest = line[1..];
        switch (line[0]) {
            '+' => return .{ .text = try allocator.dupe(u8, rest) },
            ':' => return .{ .int = std.fmt.parseInt(i64, rest, 10) catch return error.RedisProtocolError },
            '-' => {
                // The first word only: the rest can quote the command, with the password
                std.log.warn("redis: {s}", .{rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len]});
                return error.RedisError;
            },
            '$' => {
                const n = std.fmt.parseInt(i64, rest, 10) catch return error.RedisProtocolError;
                if (n == -1) return .nil;
                if (n < 0 or n > FileCache.max_bytes) return error.RedisProtocolError;
                const out = try allocator.alloc(u8, @intCast(n));
                errdefer allocator.free(out);
                try r.readSliceAll(out);
                var crlf: [2]u8 = undefined;
                try r.readSliceAll(&crlf);
                if (!std.mem.eql(u8, &crlf, "\r\n")) return error.RedisProtocolError;
                return .{ .text = out };
            },
            '_' => return .nil,
            else => return error.RedisProtocolError, // (lists: no command here answers with one)
        }
    }

    fn name(self: RedisCache, allocator: std.mem.Allocator, key: []const u8) ![]u8 {
        return std.mem.concat(allocator, u8, &.{ self.prefix, key });
    }

    pub fn put(self: RedisCache, allocator: std.mem.Allocator, key: []const u8, val: []const u8, ttl_sec: ?i64) !void {
        const k = try self.name(allocator, key);
        defer allocator.free(k);
        var num: [24]u8 = undefined;
        const r = if (ttl_sec) |t| blk: {
            if (t <= 0) break :blk try self.command(allocator, &.{ "DEL", k });
            break :blk try self.command(allocator, &.{ "SET", k, val, "EX", try std.fmt.bufPrint(&num, "{d}", .{t}) });
        } else try self.command(allocator, &.{ "SET", k, val });
        try drop(allocator, r);
    }

    pub fn get(self: RedisCache, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        const k = try self.name(allocator, key);
        defer allocator.free(k);
        return switch (try self.command(allocator, &.{ "GET", k })) {
            .nil => null,
            .text => |t| t,
            .int => error.RedisProtocolError,
        };
    }

    pub fn forget(self: RedisCache, allocator: std.mem.Allocator, key: []const u8) !void {
        const k = try self.name(allocator, key);
        defer allocator.free(k);
        try drop(allocator, try self.command(allocator, &.{ "DEL", k }));
    }

    /// Forgets what is under `prefix`.
    pub fn flush(self: RedisCache, allocator: std.mem.Allocator) !void {
        if (self.prefix.len == 0) return error.SharedCache;
        // (the characters that a pattern gives a meaning)
        var pattern: std.ArrayList(u8) = .empty;
        defer pattern.deinit(allocator);
        for (self.prefix) |c| {
            if (std.mem.indexOfScalar(u8, "*?[]\\^-", c) != null) try pattern.append(allocator, '\\');
            try pattern.append(allocator, c);
        }
        try pattern.append(allocator, '*');
        const script = "local n = '0' repeat local r = redis.call('SCAN', n, 'MATCH', ARGV[1], 'COUNT', 1000) n = r[1] for _, k in ipairs(r[2]) do redis.call('DEL', k) end until n == '0' return 1";
        try drop(allocator, try self.command(allocator, &.{ "EVAL", script, "0", pattern.items }));
    }

    pub fn increment(self: RedisCache, allocator: std.mem.Allocator, key: []const u8, delta: i64, ttl_sec: ?i64) !i64 {
        const k = try self.name(allocator, key);
        defer allocator.free(k);
        var n1: [24]u8 = undefined;
        var n2: [24]u8 = undefined;
        const by = try std.fmt.bufPrint(&n1, "{d}", .{delta});
        // With a lifetime, both in one step: a counter that lost its EXPIRE would never end
        const script = "local n = redis.call('INCRBY', KEYS[1], ARGV[1]) if redis.call('TTL', KEYS[1]) < 0 then redis.call('EXPIRE', KEYS[1], ARGV[2]) end return n";
        const r = if (ttl_sec) |t| try self.command(allocator, &.{ "EVAL", script, "1", k, by, try std.fmt.bufPrint(&n2, "{d}", .{@max(1, t)}) }) else try self.command(allocator, &.{ "INCRBY", k, by });
        if (r == .int) return r.int;
        try drop(allocator, r);
        return error.RedisProtocolError;
    }
};

// The running app's cache -------------------------------------------------------------------------------------------

/// One cache over any of the stores. The app's own is at `lyn.cache.get`, `put`, `remember`...; make others for more.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    store: union(enum) { memory: MemoryCache, file: FileCache, database, redis: RedisCache },

    /// The store that `CACHE_STORE` names: `memory` (the default), `file` (`CACHE_PATH`), `database` or `redis`
    /// (`REDIS_ADDR`, `REDIS_USERNAME`, `REDIS_PASSWORD`, `REDIS_DB`, `REDIS_TLS`, `CACHE_PREFIX`).
    pub fn fromSettings(allocator: std.mem.Allocator, io: std.Io) !Cache {
        const which = running.setting("CACHE_STORE") orelse "memory";
        if (std.mem.eql(u8, which, "memory")) return .{ .allocator = allocator, .store = .{ .memory = .init(allocator) } };
        if (std.mem.eql(u8, which, "database")) return .{ .allocator = allocator, .store = .database };
        if (std.mem.eql(u8, which, "file")) return .{ .allocator = allocator, .store = .{ .file = .{ .io = io, .dir = running.setting("CACHE_PATH") orelse "storage/cache" } } };
        if (!std.mem.eql(u8, which, "redis")) return error.UnknownCacheStore;
        var r: RedisCache = .{ .io = io };
        if (running.setting("REDIS_ADDR")) |addr| {
            const colon = std.mem.lastIndexOfScalar(u8, addr, ':');
            r.host = addr[0 .. colon orelse addr.len];
            if (colon) |c| r.port = std.fmt.parseInt(u16, addr[c + 1 ..], 10) catch return error.InvalidRedisAddress;
        }
        if (running.setting("REDIS_USERNAME")) |v| r.username = v;
        if (running.setting("REDIS_PASSWORD")) |v| r.password = v;
        if (running.setting("REDIS_DB")) |v| r.db = std.fmt.parseInt(u32, v, 10) catch return error.InvalidRedisDb;
        if (running.setting("REDIS_TLS")) |v| r.tls = std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1");
        if (running.setting("CACHE_PREFIX")) |v| r.prefix = v;
        return .{ .allocator = allocator, .store = .{ .redis = r } };
    }

    pub fn deinit(self: *Cache) void {
        if (self.store == .memory) self.store.memory.deinit();
    }

    fn database() !DatabaseCache {
        return .{ .conn = try db_mod.default() };
    }

    /// Keeps `val` for `ttl_sec` seconds, or until it is forgotten (null).
    pub fn put(self: *Cache, key: []const u8, val: []const u8, ttl_sec: ?i64) !void {
        const now = running.nowSec();
        switch (self.store) {
            .memory => |*m| try m.put(key, val, ttl_sec, now),
            .file => |f| try f.put(key, val, ttl_sec, now),
            .database => try (try database()).put(key, val, ttl_sec, now),
            .redis => |r| try r.put(self.allocator, key, val, ttl_sec),
        }
    }

    /// A copy in `allocator`, or null when there is none (any more).
    pub fn get(self: *Cache, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        const now = running.nowSec();
        return switch (self.store) {
            .memory => |*m| m.getAlloc(allocator, key, now),
            .file => |f| f.get(allocator, key, now),
            .database => (try database()).get(allocator, key, now),
            .redis => |r| r.get(allocator, key),
        };
    }

    pub fn forget(self: *Cache, key: []const u8) !void {
        switch (self.store) {
            .memory => |*m| m.delete(key),
            .file => |f| try f.forget(key),
            .database => try (try database()).forget(key),
            .redis => |r| try r.forget(self.allocator, key),
        }
    }

    /// Which kind of store it is.
    pub fn storeName(self: *const Cache) []const u8 {
        return switch (self.store) {
            .memory => "Memory",
            .file => "File",
            .database => "Database",
            .redis => "Redis",
        };
    }

    /// Up to `limit` entries, without their values. Null for a store that can't list them: files are named by a hash of the
    /// key, and a Redis server may hold millions of keys that aren't the app's. (Use an arena.)
    pub fn items(self: *Cache, arena: std.mem.Allocator, limit: usize) !?[]Item {
        const now = running.nowSec();
        return switch (self.store) {
            .memory => |*m| try m.items(arena, limit, now),
            .database => try (try database()).items(arena, limit, now),
            .file, .redis => null,
        };
    }

    /// Forgets everything. `error.SharedCache` for Redis without a `CACHE_PREFIX`: nobody can say which keys are the app's.
    pub fn flush(self: *Cache) !void {
        switch (self.store) {
            .memory => |*m| m.flush(),
            .file => |f| try f.flush(),
            .database => try (try database()).flush(),
            .redis => |r| try r.flush(self.allocator),
        }
    }

    /// Adds to a counter, which starts at 0 and lives for `ttl_sec` from then.
    pub fn increment(self: *Cache, key: []const u8, delta: i64, ttl_sec: ?i64) !i64 {
        const now = running.nowSec();
        return switch (self.store) {
            .memory => |*m| m.incrementFor(key, delta, ttl_sec, now),
            .file => |f| f.increment(key, delta, ttl_sec, now),
            .database => (try database()).increment(key, delta, ttl_sec, now),
            .redis => |r| r.increment(self.allocator, key, delta, ttl_sec),
        };
    }

    /// The cached `T`, else what `load(args...)` gives, kept for `ttl_sec`. Cached as JSON; text in it lives in
    /// `allocator`. When the cache itself fails, the value is loaded as if there were none.
    pub fn remember(self: *Cache, comptime T: type, allocator: std.mem.Allocator, key: []const u8, ttl_sec: ?i64, load: anytype, args: anytype) !T {
        const hit: ?[]u8 = self.get(allocator, key) catch |err| blk: {
            std.log.warn("cache: reading failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (hit) |text| {
            defer allocator.free(text);
            // (an entry of an older version of the app may not fit T any more)
            if (std.json.parseFromSliceLeaky(T, allocator, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |v| return v else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        const r = @call(.auto, load, args);
        const v: T = if (comptime @typeInfo(@TypeOf(r)) == .error_union) try r else r;
        const text = try std.json.Stringify.valueAlloc(allocator, v, .{});
        defer allocator.free(text);
        self.put(key, text, ttl_sec) catch |err| std.log.warn("cache: writing failed: {s}", .{@errorName(err)});
        return v;
    }
};

fn app() !*Cache {
    return running.cache() orelse error.NoCache;
}

pub fn put(key: []const u8, val: []const u8, ttl_sec: ?i64) !void {
    return (try app()).put(key, val, ttl_sec);
}

pub fn get(allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
    return (try app()).get(allocator, key);
}

pub fn forget(key: []const u8) !void {
    return (try app()).forget(key);
}

pub fn increment(key: []const u8, delta: i64, ttl_sec: ?i64) !i64 {
    return (try app()).increment(key, delta, ttl_sec);
}

pub fn remember(comptime T: type, allocator: std.mem.Allocator, key: []const u8, ttl_sec: ?i64, load: anytype, args: anytype) !T {
    return (try app()).remember(T, allocator, key, ttl_sec, load, args);
}

fn exerciseStore(c: *Cache, a: std.mem.Allocator) !void {
    const t = std.testing;
    try t.expect(try c.get(a, "a/../b") == null);
    try c.put("a/../b", "line\nline", 60);
    try t.expectEqualStrings("line\nline", (try c.get(a, "a/../b")).?);
    try c.put("a/../b", "new", null);
    try t.expectEqualStrings("new", (try c.get(a, "a/../b")).?);
    try c.forget("a/../b");
    try c.forget("a/../b");
    try t.expect(try c.get(a, "a/../b") == null);
    try c.put("old", "x", -5);
    try t.expect(try c.get(a, "old") == null);
    try t.expectEqual(@as(i64, 2), try c.increment("n", 2, 60));
    try t.expectEqual(@as(i64, 1), try c.increment("n", -1, 60));
    try c.put("n2", "7", -5);
    try t.expectEqual(@as(i64, 1), try c.increment("n2", 1, 60));
    const Rate = struct { code: []const u8, value: f64 };
    const load = struct {
        var calls: u32 = 0;
        fn f(code: []const u8) !Rate {
            calls += 1;
            return .{ .code = code, .value = 1.5 };
        }
    };
    load.calls = 0;
    _ = try c.remember(Rate, a, "rate", 60, load.f, .{"EUR"});
    const r = try c.remember(Rate, a, "rate", 60, load.f, .{"USD"});
    try t.expectEqualStrings("EUR", r.code);
    try t.expectEqual(@as(u32, 1), load.calls);
    try c.put("rate", "[not this]", 60);
    try t.expectEqualStrings("USD", (try c.remember(Rate, a, "rate", 60, load.f, .{"USD"})).code);

    // What Studio shows: keys and sizes, not what is over
    try c.put("a <b> \u{1fad6}", "12345", null);
    try c.put("over", "x", -5);
    if (try c.items(a, 200)) |list| {
        try t.expectEqual(@as(usize, 4), list.len);
        try t.expectEqualStrings("a <b> \u{1fad6}", list[0].key);
        try t.expect(list[0].bytes == 5 and list[0].expires_at == null and list[1].expires_at != null);
        try t.expectEqual(@as(usize, 1), (try c.items(a, 1)).?.len);
    } else try t.expectEqualStrings("File", c.storeName());
    try c.flush();
    try c.flush();
    try t.expect(try c.get(a, "rate") == null and try c.get(a, "a <b> \u{1fad6}") == null);
}

test "one cache over memory, files and the database" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem: Cache = .{ .allocator = std.testing.allocator, .store = .{ .memory = .init(std.testing.allocator) } };
    defer mem.deinit();
    try exerciseStore(&mem, a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // (a file of somebody else stays, also when the store is emptied)
    try tmp.dir.createDirPath(std.testing.io, "c");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c/notes.txt", .data = "mine" });
    defer tmp.dir.access(std.testing.io, "c/notes.txt", .{}) catch @panic("the file is gone");
    var file: Cache = .{ .allocator = a, .store = .{ .file = .{ .io = std.testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/c", .{tmp.sub_path}) } } };
    try exerciseStore(&file, a);
    if (comptime !db_mod.sqlite_enabled) return;
    var conn = try db_mod.Connection.openSqlite(std.testing.allocator, ":memory:", false);
    defer conn.deinit();
    running.setDb(&conn);
    defer running.setDb(null);
    var db: Cache = .{ .allocator = a, .store = .database };
    try exerciseStore(&db, a);
}

test "Redis answers" {
    const a = std.testing.allocator;
    const T = struct {
        fn read(text: []const u8) !RedisCache.Reply {
            var r: std.Io.Reader = .fixed(text);
            return RedisCache.readReply(std.testing.allocator, &r);
        }
    };
    const v = try T.read("$5\r\na\r\nbc\r\n");
    defer a.free(v.text);
    try std.testing.expectEqualStrings("a\r\nbc", v.text);
    try std.testing.expectEqual(RedisCache.Reply.nil, try T.read("$-1\r\n"));
    try std.testing.expectEqual(@as(i64, 4), (try T.read(":4\r\n")).int);
    for ([_][]const u8{ "$99999999999\r\n", "$-7\r\n", "*1\r\n", "$2\r\nabcd", "\r\n" }) |bad| if (T.read(bad)) |_| return error.TestUnexpectedResult else |_| {};
}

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
