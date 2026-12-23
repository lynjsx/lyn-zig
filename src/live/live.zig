//! Realtime `live()` Subscription Hub (`LiveHub`).
//! Features deny-by-default `channel(pattern, guard)` authorization, automatic DB table/row watch
//! tracking (`watch(table)`), multiplexed `GET /_lyn/live` with ETag `304 Not Modified`,
//! and native SSE push (`/_lyn/live?stream=1`). With `useDb`, what changed is kept in the app's database, so changes
//! made by another process (a queue worker, a second server) reach the browsers too.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const queue_mod = @import("../queue/queue.zig");
const running = @import("../core/running.zig");
const texts = @import("../core/texts.zig");
const rpc = @import("../http/rpc.zig");

pub const ChannelGuardFn = *const fn (ctx: ?*anyopaque, req: *const Request, channel: []const u8) bool;

pub const ChannelRule = struct {
    pattern: []const u8, // e.g. "orders", "job:*", "board:*"
    guard: ?ChannelGuardFn = null,
    ctx: ?*anyopaque = null,
};

pub const LiveHub = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    /// Where channel versions are kept, when not in this process's memory (see `useDb`).
    shared: ?*db_mod.Connection = null,
    shared_writes: std.atomic.Value(u32) = .init(0),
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

    /// Keeps the channels' versions in table `_lyn_live` of this database. Every process that does so with the same
    /// database shares them.
    pub fn useDb(self: *LiveHub, conn: *db_mod.Connection) !void {
        try conn.exec("CREATE TABLE IF NOT EXISTS \"_lyn_live\" (channel TEXT PRIMARY KEY, seq INTEGER NOT NULL, payload TEXT NOT NULL, at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS \"_lyn_live_seq\" ON \"_lyn_live\" (seq)");
        self.shared = conn;
    }

    fn notifyShared(self: *LiveHub, conn: *db_mod.Connection, ch_name: []const u8, payload_json: []const u8) !void {
        _ = try conn.execute(
            "INSERT INTO \"_lyn_live\" (channel, seq, payload, at) VALUES (?, (SELECT COALESCE(MAX(seq), 1) + 1 FROM \"_lyn_live\"), ?, CAST(strftime('%s','now') AS INTEGER)) " ++
                "ON CONFLICT (channel) DO UPDATE SET seq = excluded.seq, payload = excluded.payload, at = excluded.at",
            &.{ .{ .text = ch_name }, .{ .text = payload_json } },
        );
        // Never the newest: the numbers must not start again
        if (self.shared_writes.fetchAdd(1, .monotonic) % 1000 == 999)
            _ = try conn.execute("DELETE FROM \"_lyn_live\" WHERE at < CAST(strftime('%s','now') AS INTEGER) - 86400 AND seq < (SELECT MAX(seq) FROM \"_lyn_live\") - ?", &.{.{ .int = @intCast(self.max_channels) }});
    }

    /// An event that is kept: the last one of its channel.
    pub const Kept = struct { channel: []const u8, seq: u64, payload: []const u8, at: ?i64 };

    /// The newest events, for Studio: at most `most`, each the last of its channel, the newest first. Payloads are cut
    /// after `bytes`. It makes no table. (Use an arena.)
    pub fn newest(self: *LiveHub, a: std.mem.Allocator, most: usize, bytes: usize) ![]const Kept {
        var out: std.ArrayList(Kept) = .empty;
        if (self.shared) |conn| {
            if (!try conn.tableExists("_lyn_live")) return &.{};
            // (more characters than bytes are asked for is enough to see that there is more)
            const res = try conn.query(a, "SELECT channel, seq, substr(payload, 1, ?) AS payload, at FROM \"_lyn_live\" ORDER BY seq DESC LIMIT ?", &.{ .{ .int = @intCast(bytes + 1) }, .{ .int = @intCast(most) } });
            for (res.rows.items) |*r| try out.append(a, .{
                .channel = r.getText("channel") orelse continue,
                .seq = std.math.cast(u64, r.getInt("seq") orelse 0) orelse 0,
                .payload = (try texts.start(a, r.getText("payload") orelse "null", bytes)).text,
                .at = r.getInt("at"),
            });
            return out.items;
        }
        self.mu.lock();
        defer self.mu.unlock();
        const order = try a.alloc(usize, self.versions.count());
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, order, self.versions.values(), struct {
            fn newer(seqs: []const u64, x: usize, y: usize) bool {
                return seqs[x] > seqs[y];
            }
        }.newer);
        for (order[0..@min(order.len, most)]) |i| {
            const name = self.versions.keys()[i];
            try out.append(a, .{
                .channel = try a.dupe(u8, name),
                .seq = self.versions.values()[i],
                .payload = try a.dupe(u8, (try texts.start(a, self.last_payloads.get(name) orelse "null", bytes)).text),
                .at = null,
            });
        }
        return out.items;
    }

    /// Whether the app registered a channel that `ch_name` is, so that a page can follow it. (One request names several,
    /// with commas between them.)
    pub fn isRegistered(self: *const LiveHub, ch_name: []const u8) bool {
        if (std.mem.indexOfScalar(u8, ch_name, ',') != null) return false;
        for (self.rules.items) |rule| if (patternMatches(rule.pattern, ch_name)) return true;
        return false;
    }

    const Change = struct { version: u64 = 0, payload: ?[]const u8 = null };

    /// The version and last payload of a channel; the payload is a copy made with `allocator`.
    fn changeOf(self: *LiveHub, allocator: std.mem.Allocator, ch_name: []const u8) !Change {
        if (self.shared) |conn| {
            var res = try conn.query(allocator, "SELECT seq, payload FROM \"_lyn_live\" WHERE channel = ?", &.{.{ .text = ch_name }});
            defer res.deinit();
            if (res.rows.items.len == 0) return .{};
            const row = &res.rows.items[0];
            return .{ .version = std.math.lossyCast(u64, row.getInt("seq") orelse 0), .payload = try allocator.dupe(u8, row.getText("payload") orelse "null") };
        }
        self.mu.lock();
        defer self.mu.unlock();
        const p = self.last_payloads.get(ch_name);
        return .{ .version = self.versions.get(ch_name) orelse 0, .payload = if (p) |x| try allocator.dupe(u8, x) else null };
    }

    /// Shows a job's progress to the pages that follow it: a `Queue.setProgressListener` callback.
    pub fn jobProgress(raw: ?*anyopaque, job_id: u64, _: u8, _: []const u8) void {
        const self: *LiveHub = @ptrCast(@alignCast(raw.?));
        const ref = queue_mod.jobRef(self.allocator, job_id) catch return;
        defer self.allocator.free(ref);
        const ch = std.fmt.allocPrint(self.allocator, "job:{s}", .{ref}) catch return;
        defer self.allocator.free(ch);
        // Nothing but the fact: the poll reads the job itself, as the user who asks
        self.notify(ch, "null") catch {};
    }

    /// The guard of the channels `job:<reference>`: only for who has the signed reference, and for a job with an owner
    /// only the owner.
    pub fn jobGuard(_: ?*anyopaque, req: *const Request, ch: []const u8) bool {
        const ref = jobChannel(ch) orelse return false;
        var arena_state = std.heap.ArenaAllocator.init(req.allocator);
        defer arena_state.deinit();
        return (queue_mod.view(arena_state.allocator(), ref, req.user_id) catch null) != null;
    }

    fn jobChannel(ch: []const u8) ?[]const u8 {
        return if (std.mem.startsWith(u8, ch, "job:")) ch[4..] else null;
    }

    pub fn notify(self: *LiveHub, ch_name: []const u8, payload_json: []const u8) !void {
        if (self.shared) |conn| return self.notifyShared(conn, ch_name, payload_json);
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
        if (self.shared != null) {
            const c = self.changeOf(self.allocator, ch_name) catch return 0;
            if (c.payload) |p| self.allocator.free(p);
            return c.version;
        }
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
            if (ch_list.items.len >= max_poll_channels) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Too many channels\"}");
            try ch_list.append(req.allocator, clean);
        }
        // Each channel read once: its version and its payload belong together
        var arena_state = std.heap.ArenaAllocator.init(req.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const changes = try arena.alloc(Change, ch_list.items.len);
        for (ch_list.items, changes) |ch, *c| {
            c.* = try self.changeOf(arena, ch);
            // What a job's page shows is read now, as this user, whatever the last notice said
            if (c.version > 0) if (jobChannel(ch)) |ref| if (queue_mod.jobOfRef(ref) != null) {
                if (try queue_mod.view(arena, ref, req.user_id)) |v| c.payload = try std.json.Stringify.valueAlloc(arena, v, .{});
            };
        }

        // Compute deterministic ETag across requested channel versions
        var etag_buf: std.ArrayList(u8) = .empty;
        defer etag_buf.deinit(req.allocator);
        try etag_buf.appendSlice(req.allocator, "\"lyn-live-");
        for (changes, 0..) |c, idx| {
            if (idx > 0) try etag_buf.append(req.allocator, '-');
            var nbuf: [32]u8 = undefined;
            const vs = std.fmt.bufPrint(&nbuf, "{d}", .{c.version}) catch "0";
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
        for (ch_list.items, changes) |ch, c| {
            const v = c.version;
            if (v > cursor) cursor = v;
            try jw.objectField(ch);
            try jw.write(v);
        }
        try jw.endObject();
        try jw.objectField("cursor");
        try jw.write(cursor);
        try jw.objectField("events");
        try jw.beginArray();
        for (ch_list.items, changes) |ch, c| {
            const v = c.version;
            if (v <= since) continue;
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(v);
            try jw.objectField("channel");
            try jw.write(ch);
            try jw.objectField("payload");
            if (c.payload) |p| {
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

/// A page follows a handful of channels; the limit keeps one request from asking for thousands.
const max_poll_channels = 100;

/// Tells the pages of the running app that follow `channel` that it changed: `try lyn.live.notify("orders", "{}");`.
/// The payload (JSON) becomes the value of a `lyn.liveChannel`; `lyn.live` calls its function again.
pub fn notify(channel: []const u8, payload_json: []const u8) !void {
    const hub = running.live() orelse return error.NoLiveHub;
    return hub.notify(channel, payload_json);
}

/// Whether this names many channels: only a `*` at the end does.
pub fn isPattern(channel: []const u8) bool {
    return std.mem.endsWith(u8, channel, "*");
}

/// Whether `text` can be an event's payload: JSON that pages can be sent.
pub fn isPayload(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    return rpc.isSendable(a, text, rpc.max_json_output_depth);
}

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

test "with useDb a change made by one process reaches the pages of another; job channels need the signed reference" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    var web = LiveHub.init(allocator);
    defer web.deinit();
    var worker = LiveHub.init(allocator);
    defer worker.deinit();
    try web.useDb(&conn);
    try worker.useDb(&conn);
    try web.channel("orders", null, null);
    try web.channel("job:*", LiveHub.jobGuard, null);
    try worker.notify("orders", "{\"n\":1}");
    const v = web.versionOf("orders");
    try std.testing.expect(v > 0);
    try worker.notify("stock", "{}");
    try worker.notify("orders", "{\"n\":2}");
    try std.testing.expect(web.versionOf("orders") > v + 1);

    var q = queue_mod.Queue.init(allocator);
    defer q.deinit();
    try q.attachDb(&conn);
    q.setProgressListener(LiveHub.jobProgress, &worker);
    running.secret = "0123456789abcdef0123456789abcdef";
    running.setQueue(&q);
    defer {
        running.secret = "";
        running.setQueue(null);
    }
    const ref = try queue_mod.dispatch(allocator, "nobody", .{ .secret = "payload" }, .{ .owner = "7" });
    defer allocator.free(ref);
    const poll = struct {
        fn f(hub: *LiveHub, ch: []const u8, user: ?[]const u8, expect: u16, has: []const u8) !void {
            const url = try std.fmt.allocPrint(std.testing.allocator, "/_lyn/live?channels=job:{s}", .{ch});
            defer std.testing.allocator.free(url);
            var req = try Request.init(std.testing.allocator, "GET", url);
            defer req.deinit();
            req.user_id = user;
            var res = try LiveHub.handleHttp(hub, &req);
            defer res.deinit();
            try std.testing.expectEqual(expect, res.status);
            try std.testing.expect(std.mem.indexOf(u8, res.body, has) != null);
            try std.testing.expect(std.mem.indexOf(u8, res.body, "secret") == null);
        }
    }.f;
    try poll(&web, ref, "7", 200, "\"message\":\"Queued\"");
    try poll(&web, ref, "8", 403, "Forbidden");
    try poll(&web, ref, null, 403, "Forbidden");
    try poll(&web, "1", "7", 403, "Forbidden");
    _ = try q.workNext("default", running.nowSec());
    try poll(&web, ref, "7", 200, "\"status\":\"failed\"");
}

test "the newest events, from memory and from the database, without making a table" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    for ([_]bool{ false, true }) |shared| {
        var hub = LiveHub.init(T.allocator);
        defer hub.deinit();
        if (shared) hub.shared = &conn; // (as after somebody dropped the table)
        try T.expectEqual(@as(usize, 0), (try hub.newest(a, 5, 10)).len);
        try T.expect(!conn.hasTable("_lyn_live"));
        if (shared) try hub.useDb(&conn);
        for (0..7) |i| try hub.notify(try std.fmt.allocPrint(a, "c{d}", .{i}), if (i == 6) "[123456789]" else "{\"n\":1234}");
        try hub.notify("c3", "\"\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\"");
        try hub.notify("c4", "\"abc\xff\"");
        const got = try hub.newest(a, 4, 10);
        try T.expectEqual(@as(usize, 4), got.len);
        for (got, [_][]const u8{ "c4", "c3", "c6", "c5" }, [_][]const u8{ "\"abc\u{fffd}\"", "\"\u{e9}\u{e9}\u{e9}\u{e9}\u{2026}", "[123456789\u{2026}", "{\"n\":1234}" }) |e, name, payload| {
            try T.expectEqualStrings(name, e.channel);
            try T.expectEqualStrings(payload, e.payload);
            try T.expect((e.at != null) == shared);
        }
        try T.expect(got[0].seq > got[1].seq and got[2].seq > got[3].seq);
    }
}

test "a payload for the pages is JSON that they can read" {
    const T = std.testing;
    const deepest: [256]u8 = @splat('[');
    const closed: [256]u8 = @splat(']');
    for ([_][]const u8{ "null", "1", "-1.5e300", "9007199254740993", "\"</script>\"", "{\"a\":[1,{\"b\":null}],\"a\":2}", " [ ] ", "\"\\ud83c\\udf75\"", "\"\\u0000\"", &(deepest ++ closed) }) |ok| {
        errdefer std.debug.print("{s}\n", .{ok});
        try T.expect(try isPayload(T.allocator, ok));
    }
    for ([_][]const u8{ "", " ", "nul", "{", "[1,]", "{a:1}", "1 2", "'x'", "1e400", "-1e400", "[1e999]", "\"a\x00b\"", "\"\\ud800\"", "\"\xff\"", "NaN", "01", "1" ++ @as([400]u8, @splat('0')), "[" ++ deepest ++ closed ++ "]" }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try T.expect(!try isPayload(T.allocator, bad));
    }
    var hub = LiveHub.init(T.allocator);
    defer hub.deinit();
    try hub.channel("orders:*", null, null);
    try T.expect(hub.isRegistered("orders:7") and !hub.isRegistered("orders") and !hub.isRegistered("orders:7,orders:8"));
    try T.expect(isPattern("orders:*") and isPattern("*") and !isPattern("a*b") and !isPattern("orders"));
}
