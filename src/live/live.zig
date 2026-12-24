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
    /// Writes that were committed while their thread had a transaction open on `shared` (see `hold`).
    held: std.DoublyLinkedList = .{},
    /// The number of the newest event. A page asks for what has a higher one than what it has seen, so the numbers never
    /// start over, not when the app does either: each is the clock's (milliseconds), or the next one.
    global_seq: u64 = 0,
    /// A channel that isn't in `versions` had no event after this number: then the hub was made, or forgot older ones.
    known_from: u64 = 0,
    /// Every written row has a channel of its own. Past this many, the half that changed longest ago is forgotten;
    /// a browser that still follows one of those reloads its data once.
    max_channels: usize = 10_000,

    pub fn init(allocator: std.mem.Allocator) LiveHub {
        const now = clock();
        return .{ .allocator = allocator, .global_seq = now, .known_from = now };
    }

    fn clock() u64 {
        return @intCast(@max(0, running.milliseconds()));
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
        while (self.held.popFirst()) |node| @as(*Held, @alignCast(@fieldParentPtr("node", node))).free();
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
        conn.setWriteHooks(onDbWrite, onDbWrites, self);
    }

    fn onDbWrite(raw_ctx: ?*anyopaque, ev: db_mod.WriteEvent) void {
        onDbWrites(raw_ctx, &.{ev});
    }

    /// Writes that are committed: each of their channels hears once, however many there were.
    fn onDbWrites(raw_ctx: ?*anyopaque, evs: []const db_mod.WriteEvent) void {
        const self: *LiveHub = @ptrCast(@alignCast(raw_ctx.?));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const channels = self.channelsOf(arena.allocator(), evs) catch |err| return lost(evs[0].table, err);
        if (channels.len > 0) self.written(channels);
    }

    fn channelsOf(self: *LiveHub, a: std.mem.Allocator, evs: []const db_mod.WriteEvent) ![]const []const u8 {
        var out: std.StringArrayHashMapUnmanaged(void) = .empty;
        self.mu.lock();
        defer self.mu.unlock();
        for (evs) |ev| {
            if (!self.watched_tables.contains(ev.table)) continue;
            try out.put(a, ev.table, {});
            if (ev.row_id) |rid| try out.put(a, try std.fmt.allocPrint(a, "{s}:{d}", .{ ev.table, rid }), {});
        }
        return out.keys();
    }

    /// Nobody waits for an error of these events: it is one line in the log.
    fn written(self: *LiveHub, channels: []const []const u8) void {
        self.tellAll(channels) catch |err| lost(channels[0], err);
    }

    fn lost(ch_name: []const u8, err: anyerror) void {
        std.log.warn("live: an event of {s} is lost: {s}", .{ ch_name, @errorName(err) });
    }

    fn tellAll(self: *LiveHub, channels: []const []const u8) !void {
        const conn = self.shared orelse {
            for (channels) |ch| try self.notify(ch, "{}");
            return;
        };
        if (conn.inTransaction()) return self.hold(conn, channels);
        if (channels.len == 1) return self.notify(channels[0], "{}");
        // (each on its own would wait for the disk)
        try conn.begin(true);
        errdefer conn.rollback() catch {};
        for (channels) |ch| try self.notify(ch, "{}");
        try conn.commit();
    }

    /// The writes were made on another connection than the events', on which this thread has a transaction open: the
    /// events would be gone with its ROLLBACK, though the writes stay. They wait for the end, whichever way that goes.
    fn hold(self: *LiveHub, conn: *db_mod.Connection, channels: []const []const u8) !void {
        const held = try self.allocator.create(Held);
        held.* = .{ .arena = .init(self.allocator), .hub = self };
        errdefer held.free();
        const a = held.arena.allocator();
        const copy = try a.alloc([]const u8, channels.len);
        for (channels, copy) |ch, *c| c.* = try a.dupe(u8, ch);
        held.channels = copy;
        {
            self.mu.lock();
            defer self.mu.unlock();
            self.held.append(&held.node);
        }
        errdefer self.unhold(held);
        try conn.afterTransaction(Held.over, held, 0);
    }

    fn unhold(self: *LiveHub, held: *Held) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.held.remove(&held.node);
    }

    const Held = struct {
        arena: std.heap.ArenaAllocator,
        hub: *LiveHub,
        channels: []const []const u8 = &.{},
        node: std.DoublyLinkedList.Node = .{},

        fn over(ctx: ?*anyopaque, _: u64, _: bool) void {
            const self: *Held = @ptrCast(@alignCast(ctx.?));
            self.hub.unhold(self);
            defer self.free();
            self.hub.written(self.channels);
        }

        fn free(self: *Held) void {
            const allocator = self.hub.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }
    };

    /// Keeps the channels' versions in table `_lyn_live` of this database. Every process that does so with the same
    /// database shares them.
    pub fn useDb(self: *LiveHub, conn: *db_mod.Connection) !void {
        try conn.exec("CREATE TABLE IF NOT EXISTS \"_lyn_live\" (channel TEXT PRIMARY KEY, seq INTEGER NOT NULL, payload TEXT NOT NULL, at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS \"_lyn_live_seq\" ON \"_lyn_live\" (seq)");
        self.shared = conn;
    }

    fn notifyShared(self: *LiveHub, conn: *db_mod.Connection, ch_name: []const u8, payload_json: []const u8) !void {
        _ = try conn.execute(
            "INSERT INTO \"_lyn_live\" (channel, seq, payload, at) VALUES (?, (SELECT MAX(COALESCE(MAX(seq), 0) + 1, ?) FROM \"_lyn_live\"), ?, CAST(strftime('%s','now') AS INTEGER)) " ++
                "ON CONFLICT (channel) DO UPDATE SET seq = excluded.seq, payload = excluded.payload, at = excluded.at",
            &.{ .{ .text = ch_name }, .{ .int = @intCast(clock()) }, .{ .text = payload_json } },
        );
        // Those of yesterday, but never the newest: the numbers must not start again
        if (self.shared_writes.fetchAdd(1, .monotonic) % 1000 == 999)
            _ = conn.execute("DELETE FROM \"_lyn_live\" WHERE at < CAST(strftime('%s','now') AS INTEGER) - 86400 AND seq < (SELECT seq FROM \"_lyn_live\" ORDER BY seq DESC LIMIT 1 OFFSET ?)", &.{.{ .int = @intCast(self.max_channels) }}) catch |err| {
                // (the event is there: who told of it has nothing to do with this)
                std.log.warn("live: old events stay: {s}", .{@errorName(err)});
            };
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
        std.mem.sort(usize, order, Newer{ .seqs = self.versions.values() }, Newer.lessThan);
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

    const Change = struct { version: u64 = 0, payload: ?[]const u8 = null, known: bool = true };

    /// Channels as they are at one moment, and (in this process's memory) the number of the newest event then.
    const Moment = struct { changes: []Change, newest: u64 = 0, known_from: u64 = 0 };

    /// All of these channels at once: were they read one after the other, an event on the first could come after that and
    /// before one on the second, and a page that hears of the second would take the first for old. Use an arena.
    fn momentOf(self: *LiveHub, a: std.mem.Allocator, names: []const []const u8) !Moment {
        const changes = try a.alloc(Change, names.len);
        @memset(changes, .{});
        if (self.shared) |conn| {
            if (names.len == 0) return .{ .changes = changes };
            var sql: std.ArrayList(u8) = .empty;
            try sql.appendSlice(a, "SELECT channel, seq, payload FROM \"_lyn_live\" WHERE channel IN (?");
            for (names[1..]) |_| try sql.appendSlice(a, ", ?");
            try sql.append(a, ')');
            const args = try a.alloc(db_mod.Value, names.len);
            for (args, names) |*arg, name| arg.* = .{ .text = name };
            const res = try conn.query(a, sql.items, args);
            for (res.rows.items) |*row| for (names, changes) |name, *c| if (std.mem.eql(u8, name, row.getText("channel") orelse "")) {
                c.* = .{ .version = std.math.lossyCast(u64, row.getInt("seq") orelse 0), .payload = row.getText("payload") orelse "null" };
            };
            return .{ .changes = changes };
        }
        self.mu.lock();
        defer self.mu.unlock();
        for (names, changes) |name, *c| c.* = .{
            .version = self.versions.get(name) orelse continue,
            .payload = if (self.last_payloads.get(name)) |p| try a.dupe(u8, p) else null,
        };
        return .{ .changes = changes, .newest = self.global_seq, .known_from = self.known_from };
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
        self.global_seq = @max(self.global_seq + 1, clock());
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
        self.versions.sort(Newer{ .seqs = self.versions.values() });
        while (self.versions.count() > self.max_channels / 2) {
            const old = self.versions.pop().?;
            self.known_from = @max(self.known_from, old.value);
            if (self.last_payloads.fetchRemove(old.key)) |kv| {
                self.allocator.free(kv.key);
                self.allocator.free(kv.value);
            }
            self.allocator.free(old.key);
        }
        self.last_payloads.rehash(std.hash_map.StringContext{});
    }

    const Newer = struct {
        seqs: []const u64,

        pub fn lessThan(self: Newer, x: usize, y: usize) bool {
            return self.seqs[x] > self.seqs[y];
        }
    };

    pub fn versionOf(self: *LiveHub, ch_name: []const u8) u64 {
        if (self.shared != null) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            return (self.momentOf(arena.allocator(), &.{ch_name}) catch return 0).changes[0].version;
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
        var arena_state = std.heap.ArenaAllocator.init(req.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // What a page may have missed goes by `since`, the number that it has seen. In this process's memory there is
        // nothing from before the app was started, so a page from before that is told once that its channels changed.
        const since: u64 = std.fmt.parseInt(u64, req.query("since") orelse "0", 10) catch 0;
        const moment = try self.momentOf(arena, ch_list.items);
        const changes = moment.changes;
        for (ch_list.items, changes) |ch, *c| {
            if (c.version == 0) c.* = .{ .version = moment.known_from, .known = false };
            // What a job's page shows is read now, as this user, whatever the last notice said
            if (c.known) if (jobChannel(ch)) |ref| if (queue_mod.jobOfRef(ref) != null) {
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
        var w: std.Io.Writer.Allocating = .init(req.allocator);
        defer w.deinit();
        var jw: std.json.Stringify = .{ .writer = &w.writer };
        try jw.beginObject();
        try jw.objectField("versions");
        try jw.beginObject();
        var cursor: u64 = @max(since, moment.newest);
        for (ch_list.items, changes) |ch, c| {
            cursor = @max(cursor, c.version);
            try jw.objectField(ch);
            try jw.write(if (c.known) c.version else 0);
        }
        try jw.endObject();
        try jw.objectField("cursor");
        try jw.write(cursor);
        try jw.objectField("events");
        try jw.beginArray();
        for (ch_list.items, changes) |ch, c| {
            // (without a number, the page is new and has what it shows from now)
            if (c.version <= since or (!c.known and since == 0)) continue;
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(c.version);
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

    // The newer half stays, however long ago the events were
    var slow = LiveHub.init(allocator);
    defer slow.deinit();
    slow.max_channels = 10;
    for (0..11) |i| {
        slow.global_seq += 3_600_000;
        try slow.notify(try std.fmt.bufPrint(&buf, "orders:{d}", .{i}), "{}");
    }
    try std.testing.expectEqual(@as(usize, 6), slow.versions.count());
    try std.testing.expectEqual(@as(usize, 6), slow.last_payloads.count());
    try std.testing.expect(slow.versionOf("orders:4") == 0 and slow.versionOf("orders:5") > 0);
}

/// What a page gets that has seen the events up to `since`.
const Heard = struct { status: u16, cursor: u64 = 0, events: []const Event = &.{}, tag: []const u8 = "" };
const Event = struct { id: u64, channel: []const u8, payload: std.json.Value };

fn hears(a: std.mem.Allocator, hub: *LiveHub, channels: []const u8, since: u64, tag: []const u8) !Heard {
    var req = try Request.init(a, "GET", try std.fmt.allocPrint(a, "/_lyn/live?channels={s}&since={d}", .{ channels, since }));
    if (tag.len > 0) try req.addHeader("If-None-Match", tag);
    const res = try LiveHub.handleHttp(hub, &req);
    if (res.status != 200) return .{ .status = res.status };
    const said = try std.json.parseFromSliceLeaky(struct { cursor: u64, events: []const Event }, a, res.body, .{ .ignore_unknown_fields = true });
    return .{ .status = 200, .cursor = said.cursor, .events = said.events, .tag = res.getHeader("ETag").? };
}

/// The app is started again: this takes longer than the events before it did.
fn startsAgain(a: std.mem.Allocator, after: u64) !LiveHub {
    while (LiveHub.clock() <= after) sync_mod.sleepMs(1);
    var hub = LiveHub.init(a);
    try hub.channel("orders", null, null);
    try hub.channel("stock", null, null);
    return hub;
}

test "a page that is open while the app starts again hears of the next event, and once of what it may have missed" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var before = try startsAgain(T.allocator, 0);
    defer before.deinit();
    for (0..5) |_| try before.notify("orders", "{\"n\":5}");
    const seen = try hears(a, &before, "orders,stock", 0, "");
    try T.expectEqual(@as(usize, 1), seen.events.len);
    try T.expect(seen.cursor >= seen.events[0].id);
    // (the numbers are JavaScript's too)
    try T.expect(seen.cursor < 1 << 53);

    var after = try startsAgain(T.allocator, seen.cursor);
    defer after.deinit();
    const once = try hears(a, &after, "orders,stock", seen.cursor, seen.tag);
    try T.expectEqual(@as(usize, 2), once.events.len);
    for (once.events, [_][]const u8{ "orders", "stock" }) |e, name| {
        try T.expectEqualStrings(name, e.channel);
        try T.expect(e.id > seen.cursor and e.payload == .null);
    }
    try T.expect(once.cursor > seen.cursor);
    try T.expectEqual(@as(u16, 304), (try hears(a, &after, "orders,stock", once.cursor, once.tag)).status);
    try T.expectEqual(@as(usize, 0), (try hears(a, &after, "orders,stock", once.cursor, "")).events.len);

    try after.notify("orders", "{\"n\":6}");
    for ([_]u64{ once.cursor, seen.cursor }) |since| {
        const next = try hears(a, &after, "orders", since, once.tag);
        try T.expectEqual(@as(usize, 1), next.events.len);
        try T.expectEqual(@as(i64, 6), next.events[0].payload.object.get("n").?.integer);
        try T.expect(next.events[0].id > once.cursor and next.cursor > once.cursor);
    }

    // A new page has what it shows: nothing to tell it, but from now on it has a number to ask with
    var third = try startsAgain(T.allocator, after.global_seq);
    defer third.deinit();
    const new = try hears(a, &third, "orders", 0, "");
    try T.expectEqual(@as(usize, 0), new.events.len);
    try T.expect(new.cursor > after.global_seq);

    // What the hub forgot itself is told once too
    third.max_channels = 2;
    for ([_][]const u8{ "orders", "stock", "a", "b" }) |name| try third.notify(name, "{}");
    try T.expect(third.versionOf("orders") == 0);
    const late = try hears(a, &third, "orders", new.cursor, new.tag);
    try T.expectEqual(@as(usize, 1), late.events.len);
    try T.expectEqual(@as(usize, 0), (try hears(a, &third, "orders", late.cursor, late.tag)).events.len);
}

test "the numbers of events in the database go on when its table is emptied, and yesterday's channels are forgotten" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    var hub = try startsAgain(T.allocator, 0);
    defer hub.deinit();
    try hub.useDb(&conn);
    // The numbers that v0.7 gave
    try conn.exec("INSERT INTO \"_lyn_live\" VALUES ('orders', 57, '{}', 0)");
    const old = try hears(a, &hub, "orders,stock", 0, "");
    try T.expectEqual(@as(u64, 57), old.cursor);
    for (0..5) |_| try hub.notify("orders", "{}");
    const seen = try hears(a, &hub, "orders,stock", old.cursor, old.tag);
    try T.expect(seen.events.len == 1 and seen.cursor > 1_700_000_000_000);
    try T.expectEqual(@as(u16, 304), (try hears(a, &hub, "orders,stock", seen.cursor, seen.tag)).status);

    try conn.exec("DELETE FROM \"_lyn_live\"");
    var after = try startsAgain(T.allocator, seen.cursor);
    defer after.deinit();
    try after.useDb(&conn);
    try after.notify("orders", "{\"n\":6}");
    const next = try hears(a, &after, "orders,stock", seen.cursor, seen.tag);
    try T.expectEqual(@as(usize, 1), next.events.len);
    try T.expectEqual(@as(i64, 6), next.events[0].payload.object.get("n").?.integer);
    try T.expect(next.cursor > seen.cursor);

    // Every thousandth event: channels of yesterday go, but not the newest ones
    after.max_channels = 3;
    for (0..9) |i| try after.notify(try std.fmt.allocPrint(a, "c{d}", .{i}), "{}");
    after.shared_writes.store(999, .monotonic);
    try after.notify("c9", "{}");
    try T.expect(after.versionOf("c0") > 0);
    try conn.exec("UPDATE \"_lyn_live\" SET at = 0");
    after.shared_writes.store(999, .monotonic);
    try after.notify("c9", "{}");
    for ([_][]const u8{ "orders", "c0", "c5" }) |name| try T.expectEqual(@as(u64, 0), after.versionOf(name));
    for ([_][]const u8{ "c6", "c7", "c8", "c9" }) |name| try T.expect(after.versionOf(name) > next.cursor);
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

test "an event is kept where the pages read, after the COMMIT of the write and never after its ROLLBACK" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest; // -Dsqlite=false (B5)
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = std.testing;
    // Two databases: the events in the one that is written to, in the other one, and in memory
    for ([_]enum { same, other, memory }{ .same, .other, .memory }) |kept| {
        errdefer std.debug.print("{s}\n", .{@tagName(kept)});
        var written = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
        defer written.deinit();
        var other = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
        defer other.deinit();
        for ([_]*db_mod.Connection{ &written, &other }) |c| try c.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT)");
        var hub = LiveHub.init(T.allocator);
        defer hub.deinit();
        try hub.channel("orders", null, null);
        try hub.watch("orders");
        switch (kept) {
            .same => try hub.useDb(&written),
            .other => try hub.useDb(&other),
            .memory => {},
        }
        hub.bindDb(&written);
        const write = struct {
            fn f(c: *db_mod.Connection) !void {
                var qb = c.table("orders");
                defer qb.deinit();
                _ = try qb.insertGetId(&.{"item"}, &.{.{ .text = "tea" }});
            }
        }.f;
        var seen: u64 = 0;
        const Way = struct { begins: enum { not, by_lyn, by_itself } = .not, kept: bool = true, says: bool = false };
        for ([_]Way{
            .{},
            .{ .begins = .by_lyn },
            .{ .begins = .by_lyn, .kept = false },
            // A transaction that the app began with SQL of its own
            .{ .begins = .by_itself },
            .{ .begins = .by_itself, .kept = false },
            // ...and in which it says itself that something changed: that is an event of now, or of the transaction it is in
            .{ .begins = .by_itself, .says = true },
            .{ .begins = .by_lyn, .says = true },
        }) |way| {
            switch (way.begins) {
                .not => {},
                .by_lyn => try written.begin(false),
                .by_itself => try written.exec("BEGIN"),
            }
            if (way.says) try hub.notify("orders", "{}") else try write(&written);
            if (way.begins != .not) {
                if (!way.says) try T.expectEqual(0, (try hears(a, &hub, "orders", seen, "")).events.len);
                switch (way.begins) {
                    .not => unreachable,
                    .by_lyn => if (way.kept) try written.commit() else try written.rollback(),
                    .by_itself => try written.exec(if (way.kept) "COMMIT" else "ROLLBACK"),
                }
            }
            const now = try hears(a, &hub, "orders", seen, "");
            try T.expectEqual(@intFromBool(way.kept), now.events.len);
            if (way.kept) try T.expect(now.cursor > seen) else try T.expectEqual(seen, now.cursor);
            seen = now.cursor;
        }
    }
}

test "a write on one connection while a transaction is open on the events' own: its event outlives that one" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer app.deinit();
    var events = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer events.deinit();
    try app.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, item TEXT)");
    var hub = LiveHub.init(T.allocator);
    defer hub.deinit();
    for ([_][]const u8{ "orders", "said" }) |name| try hub.channel(name, null, null);
    try hub.watch("orders");
    try hub.useDb(&events);
    hub.bindDb(&app);
    const add = struct {
        fn f(c: *db_mod.Connection) !void {
            var qb = c.table("orders");
            defer qb.deinit();
            _ = try qb.insertGetId(&.{"item"}, &.{.{ .text = "tea" }});
        }
    }.f;
    var seen: u64 = 0;
    for ([_]enum { rolled_back, committed, by_itself }{ .rolled_back, .committed, .by_itself }) |end| {
        errdefer std.debug.print("{s}\n", .{@tagName(end)});
        if (end == .by_itself) try events.exec("BEGIN") else try events.begin(false);
        try add(&app);
        // What the app itself says in this transaction belongs to it
        try hub.notify("said", "{}");
        switch (end) {
            .rolled_back => try events.rollback(),
            .committed => try events.commit(),
            .by_itself => try events.exec("ROLLBACK"),
        }
        const now = try hears(a, &hub, "orders,said", seen, "");
        try T.expectEqual(@as(usize, if (end == .committed) 2 else 1), now.events.len);
        try T.expectEqual(0, hub.held.len());
        seen = now.cursor;
    }
    // One that never ends: nothing is left over with the hub
    try events.begin(false);
    try add(&app);
    try T.expectEqual(1, hub.held.len());
}

test "a transaction of many writes tells each channel once, and an event is there though the old ones can't go" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    var hub = LiveHub.init(T.allocator);
    defer hub.deinit();
    for ([_][]const u8{ "orders", "stock", "orders:*", "notes" }) |name| try hub.channel(name, null, null);
    for ([_][]const u8{ "orders", "stock" }) |name| try hub.watch(name);
    try hub.useDb(&conn);
    hub.bindDb(&conn);
    try conn.begin(false);
    // Nobody watches this table
    conn.notifyWrite(.{ .table = "notes", .action = "update", .row_id = 1 });
    // (three rows, a hundred times each, and one of another table)
    for (0..300) |i| conn.notifyWrite(.{ .table = if (i == 7) "stock" else "orders", .action = "update", .row_id = @intCast(i % 3) });
    try T.expectEqual(0, hub.shared_writes.load(.monotonic));
    try conn.commit();
    try T.expectEqual(5, (try hears(a, &hub, "orders,stock,orders:0,orders:1,orders:2,notes", 0, "")).events.len);
    try T.expectEqual(2 + 3 + 1, hub.shared_writes.load(.monotonic));
    // Yesterday's events can't be deleted: this one is there all the same
    try conn.exec("CREATE TRIGGER no_way BEFORE DELETE ON _lyn_live BEGIN SELECT RAISE(ABORT, 'no'); END; UPDATE _lyn_live SET at = 0");
    hub.max_channels = 0;
    hub.shared_writes.store(999, .monotonic);
    try hub.notify("stock", "{\"n\":1}");
    try T.expect(std.mem.indexOf(u8, (try hub.newest(a, 1, 100))[0].payload, "1") != null);
    try T.expectEqual(1000, hub.shared_writes.load(.monotonic));
}

test "events on two channels at the same moment: a page that follows both hears of both" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var conn = try db_mod.Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    for ([_]bool{ false, true }) |shared| {
        var hub = LiveHub.init(std.heap.smp_allocator);
        defer hub.deinit();
        for ([_][]const u8{ "orders", "stock" }) |name| try hub.channel(name, null, null);
        if (shared) try hub.useDb(&conn);
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        var since: u64 = 0;
        for (0..if (shared) 300 else 3000) |round| {
            errdefer std.debug.print("round {d}, shared {}\n", .{ round, shared });
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const writer = try std.Thread.spawn(.{}, struct {
                fn run(h: *LiveHub) void {
                    for ([_][]const u8{ "orders", "stock" }) |name| h.notify(name, "{}") catch {};
                }
            }.run, .{&hub});
            var orders: u64 = 0;
            var stock: u64 = 0;
            var over = false;
            while (true) {
                const got = try hears(a, &hub, "orders,stock", since, "");
                since = got.cursor;
                for (got.events) |e| if (e.channel[0] == 'o') {
                    orders = e.id;
                } else {
                    stock = e.id;
                };
                if (over) break;
                if (stock != 0) {
                    writer.join();
                    over = true;
                }
            }
            try T.expectEqual(hub.versionOf("orders"), orders);
            try T.expectEqual(hub.versionOf("stock"), stock);
        }
        // Commas alone are no channels
        try T.expectEqual(0, (try hears(arena.allocator(), &hub, ",,", 0, "")).events.len);
    }
}
