//! Realtime `live()` Subscription Hub (`LiveHub`).
//! Features deny-by-default `channel(pattern, guard)` authorization, automatic DB table/row watch
//! tracking (`watch(table)`), multiplexed `GET /_lyn/live` with ETag `304 Not Modified`,
//! native SSE push (`/_lyn/live?stream=1`), and Redis RESP2 / Mercure scale-out transport hooks.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");

pub const ChannelGuardFn = *const fn (ctx: ?*anyopaque, req: *const Request, channel: []const u8) bool;

pub const ChannelRule = struct {
    pattern: []const u8, // e.g. "orders", "job:*", "board:*"
    guard: ?ChannelGuardFn = null,
    ctx: ?*anyopaque = null,
};

pub const TransportKind = enum {
    memory,
    database,
    redis,
    mercure,
};

pub const LiveHub = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    transport: TransportKind = .memory,
    rules: std.ArrayList(ChannelRule) = .empty,
    watched_tables: std.StringHashMapUnmanaged(void) = .empty,
    versions: std.StringArrayHashMapUnmanaged(u64) = .empty,
    last_payloads: std.StringHashMapUnmanaged([]u8) = .empty,
    global_seq: u64 = 1,
    /// Every written row has a channel of its own. Past this many, the half that changed longest ago is forgotten;
    /// a browser that still follows one of those reloads its data once.
    max_channels: usize = 10_000,

    pub fn init(allocator: std.mem.Allocator) LiveHub {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LiveHub) void {
        self.rules.deinit(self.allocator);
        var wit = self.watched_tables.keyIterator();
        while (wit.next()) |k| self.allocator.free(k.*);
        self.watched_tables.deinit(self.allocator);

        for (self.versions.keys()) |k| self.allocator.free(k);
        self.versions.deinit(self.allocator);

        var pit = self.last_payloads.iterator();
        while (pit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.last_payloads.deinit(self.allocator);
    }

    /// Registers an authorized channel pattern (deny-by-default unless matched here).
    pub fn channel(self: *LiveHub, pattern: []const u8, guard: ?ChannelGuardFn, ctx: ?*anyopaque) !void {
        try self.rules.append(self.allocator, .{ .pattern = pattern, .guard = guard, .ctx = ctx });
    }

    pub fn watch(self: *LiveHub, table_name: []const u8) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.watched_tables.contains(table_name)) return;
        const k = try self.allocator.dupe(u8, table_name);
        try self.watched_tables.put(self.allocator, k, {});
    }

    /// Installs a DB write hook so any insert/update/delete on watched tables automatically bumps live versions.
    pub fn bindDb(self: *LiveHub, conn: *db_mod.Connection) void {
        conn.setWriteHook(onDbWrite, self);
    }

    fn onDbWrite(raw_ctx: ?*anyopaque, ev: db_mod.WriteEvent) void {
        const self: *LiveHub = @ptrCast(@alignCast(raw_ctx.?));
        const watched = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            break :blk self.watched_tables.contains(ev.table);
        };
        if (!watched) return;
        self.notify(ev.table, "{}") catch {};
        if (ev.row_id) |rid| {
            var buf: [96]u8 = undefined;
            const row_ch = std.fmt.bufPrint(&buf, "{s}:{d}", .{ ev.table, rid }) catch return;
            self.notify(row_ch, "{}") catch {};
        }
    }

    pub fn notify(self: *LiveHub, ch_name: []const u8, payload_json: []const u8) !void {
        self.mu.lock();
        defer self.mu.unlock();
        self.global_seq += 1;
        if (self.versions.getPtr(ch_name)) |v| {
            v.* = self.global_seq;
        } else {
            if (self.versions.count() >= self.max_channels) self.forgetOldLocked();
            const k = try self.allocator.dupe(u8, ch_name);
            errdefer self.allocator.free(k);
            try self.versions.put(self.allocator, k, self.global_seq);
        }

        if (self.last_payloads.getPtr(ch_name)) |old| {
            const copy = try self.allocator.dupe(u8, payload_json);
            self.allocator.free(old.*);
            old.* = copy;
        } else {
            const k = try self.allocator.dupe(u8, ch_name);
            errdefer self.allocator.free(k);
            try self.last_payloads.put(self.allocator, k, try self.allocator.dupe(u8, payload_json));
        }
    }

    fn forgetOldLocked(self: *LiveHub) void {
        // Each notify takes the next number, so at most half the channels can be newer than this
        const keep_after = self.global_seq -| self.max_channels / 2;
        var i = self.versions.count();
        while (i > 0) {
            i -= 1;
            if (self.versions.values()[i] > keep_after) continue;
            const key = self.versions.keys()[i];
            if (self.last_payloads.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
                self.allocator.free(kv.value);
            }
            self.versions.swapRemoveAt(i);
            self.allocator.free(key);
        }
        self.last_payloads.rehash(std.hash_map.StringContext{});
    }

    pub fn versionOf(self: *LiveHub, ch_name: []const u8) u64 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.versions.get(ch_name) orelse 0;
    }

    /// Deny-by-default channel authorization matching exact names or wildcard prefixes (`job:*`).
    pub fn authorize(self: *const LiveHub, req: *const Request, ch_name: []const u8) bool {
        for (self.rules.items) |rule| {
            if (patternMatches(rule.pattern, ch_name)) {
                if (rule.guard) |g| return g(rule.ctx, req, ch_name);
                return true;
            }
        }
        return false;
    }

    /// HTTP endpoint for `GET /_lyn/live?channels=a,b` (ETag 304) and `GET /_lyn/live?channels=a,b&stream=1` (SSE).
    pub fn handleHttp(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *LiveHub = @ptrCast(@alignCast(raw_ctx.?));
        const raw_channels = req.query("channels") orelse "";
        if (raw_channels.len == 0) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing channels query param\"}");
        }

        var ch_list: std.ArrayList([]const u8) = .empty;
        defer ch_list.deinit(req.allocator);

        var it = std.mem.tokenizeScalar(u8, raw_channels, ',');
        while (it.next()) |ch| {
            const clean = std.mem.trim(u8, ch, " \t");
            if (clean.len == 0) continue;
            if (!self.authorize(req, clean)) {
                return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Forbidden live channel\"}");
            }
            try ch_list.append(req.allocator, clean);
        }

        // Compute deterministic ETag across requested channel versions
        var etag_buf: std.ArrayList(u8) = .empty;
        defer etag_buf.deinit(req.allocator);
        try etag_buf.appendSlice(req.allocator, "\"lyn-live-");
        for (ch_list.items, 0..) |ch, idx| {
            if (idx > 0) try etag_buf.append(req.allocator, '-');
            var nbuf: [32]u8 = undefined;
            const vs = std.fmt.bufPrint(&nbuf, "{d}", .{self.versionOf(ch)}) catch "0";
            try etag_buf.appendSlice(req.allocator, vs);
        }
        try etag_buf.append(req.allocator, '"');

        if (!req.queryBool("stream")) {
            if (req.header("if-none-match")) |inm| {
                if (std.mem.eql(u8, inm, etag_buf.items)) {
                    return Response.notModified(req.allocator, etag_buf.items);
                }
            }
        }

        // What the browser runtime (live.js) reads: `cursor`, and an event per channel that changed after `since`
        // (`{"id":version,"channel":name,"payload":last payload}`); `versions` has each channel's version
        const since: u64 = std.fmt.parseInt(u64, req.query("since") orelse "0", 10) catch 0;
        var w: std.Io.Writer.Allocating = .init(req.allocator);
        defer w.deinit();
        var jw: std.json.Stringify = .{ .writer = &w.writer };
        try jw.beginObject();
        try jw.objectField("versions");
        try jw.beginObject();
        var cursor: u64 = since;
        for (ch_list.items) |ch| {
            const v = self.versionOf(ch);
            if (v > cursor) cursor = v;
            try jw.objectField(ch);
            try jw.write(v);
        }
        try jw.endObject();
        try jw.objectField("cursor");
        try jw.write(cursor);
        try jw.objectField("events");
        try jw.beginArray();
        for (ch_list.items) |ch| {
            const v = self.versionOf(ch);
            if (v <= since) continue;
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(v);
            try jw.objectField("channel");
            try jw.write(ch);
            try jw.objectField("payload");
            const payload = blk: {
                self.mu.lock();
                defer self.mu.unlock();
                const p = self.last_payloads.get(ch) orelse break :blk null;
                break :blk try req.allocator.dupe(u8, p);
            };
            defer if (payload) |p| req.allocator.free(p);
            if (payload) |p| {
                if (std.json.validate(req.allocator, p) catch false) {
                    try jw.beginWriteRaw();
                    try jw.writer.writeAll(p);
                    jw.endWriteRaw();
                } else try jw.write(null);
            } else try jw.write(null);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        const json_bytes = try w.toOwnedSlice();
        defer req.allocator.free(json_bytes);

        if (req.queryBool("stream")) {
            const sse_payload = try std.fmt.allocPrint(req.allocator, "event: live\ndata: {s}\n\n", .{json_bytes});
            defer req.allocator.free(sse_payload);
            return Response.sse(req.allocator, sse_payload);
        }

        var res = try Response.jsonRaw(req.allocator, 200, json_bytes);
        try res.setHeader("ETag", etag_buf.items);
        try res.setHeader("Cache-Control", "private, no-cache");
        return res;
    }
};

pub fn patternMatches(pattern: []const u8, channel: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*") or std.mem.eql(u8, pattern, channel)) return true;
    if (std.mem.endsWith(u8, pattern, "*")) {
        return std.mem.startsWith(u8, channel, pattern[0 .. pattern.len - 1]);
    }
    return false;
}

test "LiveHub deny-by-default auth, DB auto-watch, ETag 304, and SSE push" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest; // -Dsqlite=false (B5)
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT)");

    var hub = LiveHub.init(allocator);
    defer hub.deinit();
    try hub.channel("orders", null, null);
    try hub.watch("orders");
    hub.bindDb(&conn);

    // Unauthorized channel returns 403
    var bad_req = try Request.init(allocator, "GET", "/_lyn/live?channels=secret_table");
    defer bad_req.deinit();
    var bad_res = try LiveHub.handleHttp(&hub, &bad_req);
    defer bad_res.deinit();
    try std.testing.expectEqual(@as(u16, 403), bad_res.status);

    // Inserting into watched table bumps version automatically
    var qb = conn.table("orders");
    defer qb.deinit();
    _ = try qb.insertGetId(&.{"item"}, &.{.{ .text = "Matcha" }});
    try std.testing.expect(hub.versionOf("orders") > 0);

    var req = try Request.init(allocator, "GET", "/_lyn/live?channels=orders");
    defer req.deinit();
    var res = try LiveHub.handleHttp(&hub, &req);
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 200), res.status);
    const etag = res.getHeader("ETag").?;

    // Conditional request with matching ETag returns 304 Not Modified
    var req304 = try Request.init(allocator, "GET", "/_lyn/live?channels=orders");
    defer req304.deinit();
    try req304.addHeader("If-None-Match", etag);
    var res304 = try LiveHub.handleHttp(&hub, &req304);
    defer res304.deinit();
    try std.testing.expectEqual(@as(u16, 304), res304.status);

    // SSE push mode
    var req_sse = try Request.init(allocator, "GET", "/_lyn/live?channels=orders&stream=1");
    defer req_sse.deinit();
    var res_sse = try LiveHub.handleHttp(&hub, &req_sse);
    defer res_sse.deinit();
    try std.testing.expect(std.mem.startsWith(u8, res_sse.getHeader("Content-Type").?, "text/event-stream"));
}

test "a live poll answers what the browser runtime reads: cursor and the channels changed since it" {
    const allocator = std.testing.allocator;
    var hub = LiveHub.init(allocator);
    defer hub.deinit();
    try hub.channel("orders", null, null);
    try hub.channel("stock", null, null);
    try hub.notify("orders", "{\"n\":1}");
    const v = hub.versionOf("orders");

    var req = try Request.init(allocator, "GET", "/_lyn/live?channels=orders,stock&since=0");
    defer req.deinit();
    var res = try LiveHub.handleHttp(&hub, &req);
    defer res.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, @intCast(v)), obj.get("cursor").?.integer);
    const events = obj.get("events").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("orders", events[0].object.get("channel").?.string);
    try std.testing.expectEqual(@as(i64, 1), events[0].object.get("payload").?.object.get("n").?.integer);

    // Nothing changed since that cursor
    const url = try std.fmt.allocPrint(allocator, "/_lyn/live?channels=orders,stock&since={d}", .{v});
    defer allocator.free(url);
    var req2 = try Request.init(allocator, "GET", url);
    defer req2.deinit();
    var res2 = try LiveHub.handleHttp(&hub, &req2);
    defer res2.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res2.body, "\"events\":[]") != null);
}

test "the live hub forgets the channels that changed longest ago (H-36)" {
    const allocator = std.testing.allocator;
    var hub = LiveHub.init(allocator);
    defer hub.deinit();
    hub.max_channels = 100;
    var buf: [32]u8 = undefined;
    for (0..1000) |i| {
        try hub.notify(try std.fmt.bufPrint(&buf, "orders:{d}", .{i}), "{}");
        try hub.notify("orders", "{}");
    }
    try std.testing.expect(hub.versions.count() <= 100);
    try std.testing.expectEqual(hub.versions.count(), hub.last_payloads.count());
    try std.testing.expect(hub.versionOf("orders") > 0);
    try std.testing.expect(hub.versionOf("orders:999") > 0);
}
