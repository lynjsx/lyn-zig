//! Studio's Activity pages: what the Live Hub, Schedules and Mail pages get and send; the connection that a database action
//! names; and every action while the database is away.
const std = @import("std");
const studio_mod = @import("studio.zig");
const bench = @import("studio_tests.zig");
const activity = @import("activity.zig");
const db_mod = @import("../db/db.zig");
const queue_mod = @import("../queue/queue.zig");
const live_mod = @import("../live/live.zig");
const schedule = @import("../schedule/schedule.zig");
const mail_mod = @import("../mail/mail.zig");
const running = @import("../core/running.zig");

const T = std.testing;
const Value = std.json.Value;
const Bench = bench.Bench;
const Got = bench.Got;
const dots = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}";

/// A Bench with what the Activity pages are about.
const Activity = struct {
    b: Bench,
    hub: live_mod.LiveHub,
    scheduler: schedule.Scheduler,
    store: activity.Store,

    fn init(self: *Activity) !void {
        self.* = .{ .b = undefined, .hub = .init(T.allocator), .scheduler = .init(std.heap.smp_allocator), .store = undefined };
        try self.b.init();
        self.b.stu.tasks.allocator = std.heap.smp_allocator;
        self.b.stu.live = &self.hub;
        self.b.stu.scheduler = &self.scheduler;
        self.store = .{ .allocator = std.heap.smp_allocator, .io = T.io, .dir = try std.fs.path.join(self.b.a(), &.{ self.b.box.dir, ".lyn-cache", "studio" }), .settings = .{ .env = &self.b.env } };
    }

    /// From now on mails and runs are kept, as `lynz serve` does.
    fn keep(self: *Activity) void {
        self.b.stu.activity = &self.store;
        self.store.renew();
        running.setActivity(&self.store);
    }

    fn deinit(self: *Activity) void {
        self.b.deinit();
        running.setActivity(null);
        self.scheduler.deinit();
        self.hub.deinit();
    }

    fn body(self: *Activity, value: anytype) ![]const u8 {
        return std.json.Stringify.valueAlloc(self.b.a(), value, .{});
    }

    fn sent(self: *Activity, channel: []const u8, payload: []const u8) !Got {
        return self.b.done("live/send", .{ .channel = channel, .payload = payload });
    }
};

fn mailer() mail_mod.Mailer {
    var m = mail_mod.Mailer.init(T.allocator, .array);
    m.io = T.io;
    return m;
}

test "the app's one database is `default`, also when nobody names it, and nothing else" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const long: [120]u8 = @splat('x');
    // (what is asked for comes first: an app without a database says so of its own name only)
    for ([_]bool{ false, true }) |there| {
        if (there) try b.open("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT); INSERT INTO notes (title) VALUES ('a')");
        for ([_][]const u8{ "db/tables?", "db/rows?table=notes&", "migrations?" }) |action| {
            for ([_][2][]const u8{ .{ "other", "other" }, .{ "DEFAULT", "DEFAULT" }, .{ "%20default", " default" }, .{ "default%20", "default " }, .{ "%3Cb%3E", "<b>" }, .{ &long, long[0..100] ++ "\u{2026}" }, .{ "default%00", "default\x00" } }) |c| {
                const got = try b.get(try std.fmt.allocPrint(b.a(), "{s}connection={s}", .{ action, c[0] }));
                errdefer std.debug.print("{s} {s}: {d} {s}\n", .{ action, c[0], got.status, got.text });
                try T.expectEqual(@as(u16, 404), got.status);
                try T.expectEqualStrings(try std.fmt.allocPrint(b.a(), "No connection is called \"{s}\"", .{c[1]}), got.say());
            }
            for ([_][]const u8{ "connection[]=default", "connection[]=", "connection[a]=default", "connection=default&connection[]=x" }) |list| {
                const got = try b.get(try std.mem.concat(b.a(), u8, &.{ action, list }));
                try T.expectEqual(@as(u16, 422), got.status);
                try T.expectEqualStrings("\"connection\" must be text", got.say());
            }
            for ([_][]const u8{ "", "connection=", "connection=default", "connected=other" }) |fine| {
                const got = try b.get(try std.mem.concat(b.a(), u8, &.{ action, fine }));
                try T.expectEqual(@as(u16, if (there or std.mem.indexOf(u8, action, "rows") == null) 200 else 400), got.status);
            }
        }
        for ([_][]const u8{ "db/query", "migrations/run", "migrations/rollback" }) |action| {
            for ([_][2][]const u8{ .{ "\"other\"", "No connection is called \"other\"" }, .{ "\"DEFAULT\"", "No connection" }, .{ "\" default\"", "No connection is called \" default\"" }, .{ "7", "No connection is called \"7\"" } }) |c| {
                try b.refused(404, c[1], action, try std.fmt.allocPrint(b.a(), "{{\"sql\":\"SELECT 1\",\"connection\":{s}}}", .{c[0]}));
            }
            for ([_][]const u8{ "[]", "[\"default\"]", "{}", "{\"name\":\"default\"}", "true", "false" }) |other| try b.refused(422, "\"connection\" must be text", action, try std.fmt.allocPrint(b.a(), "{{\"sql\":\"SELECT 1\",\"connection\":{s}}}", .{other}));
            for ([_][]const u8{ "\"\"", "null", "\"default\"" }) |fine| {
                const got = try b.post(action, try std.fmt.allocPrint(b.a(), "{{\"sql\":\"SELECT 1\",\"connection\":{s}}}", .{fine}));
                try T.expectEqual(@as(u16, if (there) 200 else 400), got.status);
            }
            // The one in the address isn't the body's
            try T.expectEqual(@as(u16, if (there) 200 else 400), (try b.post(try std.mem.concat(b.a(), u8, &.{ action, "?connection=other" }), "{\"sql\":\"SELECT 1\"}")).status);
        }
        if (comptime !db_mod.sqlite_enabled) return;
    }
}

test "what isn't here isn't found: sections of other ports, and names that were only in drafts" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    x.keep();
    const o = try x.b.read("overview");
    for (o.at("features").array.items) |f| for ([_][]const u8{ "db.connections", "activity.workflows", "activity.traces" }) |none| try T.expect(!std.mem.eql(u8, f.string, none));
    for ([_][]const u8{ "live/notify", "schedule", "mails", "workflows", "traces", "traces/trace?id=1", "db/connections", "Live", "mail/messages", "liv" }) |action| {
        const got = try x.b.get(action);
        try T.expectEqual(@as(u16, 404), got.status);
        try T.expectEqualStrings("Unknown studio endpoint", got.say());
    }
    for ([_][]const u8{ "live/notify", "schedule/run", "mails/clear", "workflows/run", "traces/clear" }) |action| try x.b.refused(404, "Unknown studio endpoint", action, "{}");
    // The header that only Studio's own page can send
    for ([_][]const u8{ "live", "mail", "mail/message?id=1" }) |action| for ([_][]const u8{ "", "0", "true", "01", "1,1" }) |v| {
        const got = try x.b.send("GET", action, &.{.{ "X-Lyn-Studio", v }}, "");
        try T.expectEqual(@as(u16, 403), got.status);
        try T.expectEqualStrings("no-store", got.header("Cache-Control"));
    };
    for ([_][]const u8{ "mail/message?id[]=1", "mail/message?id=1&id[]=2" }) |action| {
        const got = try x.b.get(action);
        try T.expectEqual(@as(u16, 422), got.status);
        try T.expectEqualStrings("\"id\" must be text", got.say());
    }
    for ([_][]const u8{ "mail/message", "mail/message?id=" }) |action| {
        const got = try x.b.get(action);
        try T.expectEqual(@as(u16, 400), got.status);
        try T.expectEqualStrings("An id is required", got.say());
    }
}

test "live: the channels there are, and the last event of each, newest first" {
    for ([_]bool{ false, true }) |shared| {
        if (shared and comptime !db_mod.sqlite_enabled) continue;
        var x: Activity = undefined;
        try x.init();
        defer x.deinit();
        const b = &x.b;
        if (shared) {
            try b.open("");
            try x.hub.useDb(&b.conn.?);
        }
        try x.hub.channel("orders", null, null);
        try x.hub.channel("job:*", live_mod.LiveHub.jobGuard, null);
        try x.hub.channel("orders", null, null);
        var got = try b.read("live");
        try T.expectEqualStrings(if (shared) "database" else "memory", got.str("transport"));
        try T.expectEqualStrings(if (shared) "shared" else "process", got.str("scope"));
        try T.expectEqual(@as(usize, 0), got.len("events"));
        try T.expectEqual(@as(usize, 2), got.len("channels"));
        try T.expect(!got.is("channels.0.pattern") and got.is("channels.1.pattern") and got.at("channels.0.subscribers") == .null);

        for (0..260) |i| try x.hub.notify(try std.fmt.allocPrint(b.a(), "room:{d}", .{i}), "{\"n\":9007199254740993}");
        try x.hub.notify("orders", "{\"b\":1,\"a\":\"</script>\"}");
        try x.hub.notify("room:7", "null");
        got = try b.read("live");
        try T.expectEqual(@as(usize, 50), got.len("events"));
        try T.expectEqualStrings("room:7", got.str("events.0.channel"));
        try T.expectEqualStrings("null", got.str("events.0.payload"));
        try T.expectEqualStrings("{\"b\":1,\"a\":\"</script>\"}", got.str("events.1.payload"));
        try T.expectEqualStrings("room:259", got.str("events.2.channel"));
        try T.expectEqualStrings("{\"n\":9007199254740993}", got.str("events.2.payload"));
        try T.expect(got.int("events.0.id") > got.int("events.1.id") and got.at("events.0.event") == .null);
        try T.expect(if (shared) @abs(got.int("events.0.createdAt") - running.secondsOf(T.io)) < 60 else got.at("events.0.createdAt") == .null);
        // Those of the app first, then the ones that something was sent to, each once
        try T.expectEqual(@as(usize, 200), got.len("channels"));
        for ([_][]const u8{ "orders", "job:*", "room:7", "room:259" }, 0..) |name, i| try T.expectEqualStrings(name, got.str(try std.fmt.allocPrint(b.a(), "channels.{d}.name", .{i})));
        try T.expect(!got.is("channels.2.pattern"));
    }
}

test "live: a long payload is cut between two characters, and one that isn't text is still sent" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    const whole = try b.a().alloc(u8, 8192);
    @memset(whole, 'x');
    whole[0] = '"';
    whole[8191] = '"';
    try x.hub.notify("whole", whole);
    const longer = try std.mem.concat(b.a(), u8, &.{ whole[0..8190], "\u{1f600}\"" });
    try x.hub.notify("longer", longer);
    try x.hub.notify("bytes", "\"caf\xe9\"");
    const got = try b.read("live");
    try T.expectEqualStrings("\"caf\u{fffd}\"", got.str("events.0.payload"));
    try T.expectEqualStrings(try std.mem.concat(b.a(), u8, &.{ whole[0..8190], "\u{2026}" }), got.str("events.1.payload"));
    try T.expectEqualStrings(whole, got.str("events.2.payload"));
}

test "live/send: an event as the app sends it, to one channel, with JSON that pages can read" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    try x.hub.channel("orders:*", null, null);
    try T.expect((try x.sent(" orders:7 ", "{\"a\":1}")).is("registered"));
    try T.expect(!(try x.sent("elsewhere", "1")).is("registered"));
    try T.expect(!(try x.sent("orders:1,orders:2", "1")).is("registered")); // (no page can follow such a one)
    try T.expect(x.hub.versionOf("orders:7") > 0);

    // Exactly what was written comes back
    for ([_][]const u8{
        "{\"n\":9007199254740993}",       "[1.50, 2e3 ,\"\\u003c\"]", "\"</script><script>alert(1)</script>\"", "{\"b\":1,\"a\":2,\"b\":3}", "{}", "[]", "\"\u{1f600} caf\u{e9}\"", "null", "false", "0", "1.5", "-0",
        "\"\\u0000 and \\ud83d\\ude00\"", " {\"a\" : 1}\n",
    }) |payload| {
        _ = try x.sent("orders:7", payload);
        try T.expectEqualStrings(payload, (try b.read("live")).str("events.0.payload"));
        var req = try @import("../http/request.zig").Request.init(T.allocator, "GET", "/_lyn/live?channels=orders:7");
        defer req.deinit();
        var res = try live_mod.LiveHub.handleHttp(&x.hub, &req);
        defer res.deinit();
        const answer = try std.json.parseFromSliceLeaky(Value, b.a(), res.body, .{ .duplicate_field_behavior = .use_last });
        try T.expect(answer.object.get("events").?.array.items.len == 1);
    }
    for ([_][]const u8{ "", "  ", "\n" }) |none| {
        _ = try x.sent("orders:7", none);
        try T.expectEqualStrings("null", (try b.read("live")).str("events.0.payload"));
    }
    try T.expectEqualStrings("{\"ok\":true,\"registered\":true}", (try b.post("live/send", "{\"channel\":\"orders:7\"}")).text);
    try T.expectEqualStrings("7", blk: {
        _ = try b.done("live/send", .{ .channel = 12, .payload = 7 });
        break :blk (try b.read("live")).str("events.0.payload");
    });
    const before = x.hub.versionOf("orders:7");

    const deep: [300]u8 = @splat('[');
    const closed: [300]u8 = @splat(']');
    for ([_][]const u8{ "{oops", "{\"a\":1", "'a'", "undefined", "{\"a\":1}x", "\x00", " \x00 ", "1e400", "{\"a\":[-1e999]}", "01", "+1", ".5", "NaN", "\"\n\"", "\"\\ud83d\"", "{\"a\":1,}", "\u{feff}1", &(deep ++ closed) }) |bad| {
        try b.refused(422, "\"payload\" isn't valid JSON", "live/send", try x.body(.{ .channel = "orders:7", .payload = bad }));
    }
    try b.refused(400, "Send a JSON object", "live/send", "{\"channel\":\"orders:7\",\"payload\":\"\xff\"}");
    // 64 KiB, and one byte more, whatever is in it
    const most = try b.a().alloc(u8, 64 * 1024);
    @memset(most, ' ');
    most[0] = '1';
    _ = try x.sent("elsewhere", most);
    try b.refused(422, "\"payload\" is longer than 64 KiB", "live/send", try x.body(.{ .channel = "c", .payload = try std.mem.concat(b.a(), u8, &.{ most, "x" }) }));

    for ([_][]const u8{ "", "  ", "\t" }) |none| try b.refused(400, "A channel is required", "live/send", try x.body(.{ .channel = none, .payload = "oops" }));
    for ([_][]const u8{ "*", "orders:*" }) |many| try b.refused(422, try std.fmt.allocPrint(b.a(), "\"{s}\" stands for many channels: write the name of one", .{many}), "live/send", try x.body(.{ .channel = many, .payload = "1" }));
    try b.refused(422, "NUL", "live/send", "{\"channel\":\"a\\u0000b\",\"payload\":\"1\"}");
    try T.expectEqual(before, x.hub.versionOf("orders:7"));
    try T.expectEqual(x.hub.global_seq, x.hub.versionOf("elsewhere")); // (the one of 64 KiB is the last)
    b.stu.live = null;
    try b.refused(409, "This app has no live channels", "live/send", "{\"channel\":\"orders\",\"payload\":\"1\"}");
    try b.refused(422, "\"payload\" isn't valid JSON", "live/send", "{\"channel\":\"orders\",\"payload\":\"{\"}");
}

test "live/send at the same moment: no event stands in for another" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const Sender = struct {
        fn run(hub: *live_mod.LiveHub, n: usize) void {
            var buf: [32]u8 = undefined;
            for (0..50) |i| hub.notify(std.fmt.bufPrint(&buf, "c{d}:{d}", .{ n, i }) catch unreachable, "1") catch {};
        }
    };
    x.hub.allocator = std.heap.smp_allocator;
    const before = x.hub.global_seq;
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, n| t.* = try std.Thread.spawn(.{}, Sender.run, .{ &x.hub, n });
    for (threads) |t| t.join();
    try T.expectEqual(@as(usize, 400), x.hub.versions.count());
    try T.expect(x.hub.global_seq >= before + 400);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (x.hub.versions.values()) |v| try T.expect(!(try seen.getOrPut(x.b.a(), v)).found_existing);
}

const Tasks = struct {
    b: *Bench,
    ran: usize = 0,

    fn fine(raw: ?*anyopaque) anyerror!void {
        const self: *Tasks = @ptrCast(@alignCast(raw.?));
        self.ran += 1;
    }

    fn fails(raw: ?*anyopaque) anyerror!void {
        const self: *Tasks = @ptrCast(@alignCast(raw.?));
        try self.b.conn.?.exec("INSERT INTO \"redis://app:S3cr/et@1@cache.internal\" VALUES (1)");
    }

    fn leaves(raw: ?*anyopaque) anyerror!void {
        const self: *Tasks = @ptrCast(@alignCast(raw.?));
        try self.b.conn.?.begin(true);
        try self.b.conn.?.exec("INSERT INTO notes (title) VALUES ('half')");
    }

    fn breaks(_: ?*anyopaque) anyerror!void {
        return error.NoPaper;
    }
};

test "schedules: what is due when, and what can't be read, side by side" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    var tasks: Tasks = .{ .b = b };
    _ = try x.scheduler.call("nightly", "30 2 * * *", Tasks.fine, &tasks);
    (try x.scheduler.call("", "* * * * *", Tasks.fine, &tasks)).description = "Has no name";
    _ = try x.scheduler.call("<b>\"it's\" \u{1f600}</b>", "not a cron", Tasks.fine, &tasks);
    _ = try x.scheduler.call("never", "0 0 31 2 *", Tasks.fine, &tasks);
    _ = try x.scheduler.call("nightly", "0 0 29 2 *", Tasks.breaks, null);
    _ = try x.scheduler.call("caf\xe9", "0 9 * * 7", Tasks.fine, &tasks);
    var got = try b.read("schedules");
    try T.expectEqualStrings("process", got.str("scope"));
    try T.expectEqual(@as(usize, 6), got.len("tasks"));
    for ([_][]const u8{ "0:nightly", "1:", "2:<b>\"it's\" \u{1f600}</b>", "3:never", "4:nightly", "5:caf\u{fffd}" }, 0..) |id, i| {
        const t = got.at(try std.fmt.allocPrint(b.a(), "tasks.{d}", .{i})).object;
        try T.expectEqualStrings(id, t.get("id").?.string);
        try T.expect(t.get("lastRun").? == .null and !t.get("running").?.bool);
        try T.expectEqualStrings("UTC", t.get("timezone").?.string);
        try T.expect((t.get("problem").? == .null) == (i != 2));
        const next = t.get("nextRun").?;
        try T.expect(if (i == 2 or i == 3) next == .null else next.integer > b.app.currentEpochSec() and @mod(next.integer, 60) == 0);
    }
    try T.expectEqualStrings("\"not a cron\" is no cron expression (minute hour day month weekday)", got.str("tasks.2.problem"));
    try T.expectEqualStrings("Has no name", got.str("tasks.1.description"));
    try T.expect(got.at("tasks.0.description") == .null);
    x.keep();
    try T.expectEqualStrings("shared", (try b.read("schedules")).str("scope"));

    // Run now, due or not; one whose expression can't be read too
    for ([_][]const u8{ "0:nightly", "1:", "2:<b>\"it's\" \u{1f600}</b>", "3:never", "5:caf\u{fffd}" }) |id| {
        const run = try b.done("schedules/run", .{ .id = id });
        try T.expect(run.is("ok") and run.at("durationMs") != .null and run.at("error") == .null);
        try T.expectEqualStrings("ran", run.str("status"));
    }
    try T.expectEqual(@as(usize, 5), tasks.ran);
    const failed = try b.done("schedules/run", .{ .id = "4:nightly" });
    try T.expect(!failed.is("ok"));
    try T.expectEqualStrings("failed", failed.str("status"));
    try T.expectEqualStrings("NoPaper", failed.str("error"));
    got = try b.read("schedules");
    // Two of one name keep their own
    try T.expectEqualStrings("ran", got.str("tasks.0.lastRun.status"));
    try T.expectEqualStrings("failed", got.str("tasks.4.lastRun.status"));
    try T.expectEqualStrings("NoPaper", got.str("tasks.4.lastRun.error"));
    try T.expect(@abs(got.int("tasks.4.lastRun.startedAt") - running.secondsOf(T.io)) < 60);

    for ([_][]const u8{ "null", "\"\"", "\"  \"" }) |none| try b.refused(400, "An id is required", "schedules/run", try std.fmt.allocPrint(b.a(), "{{\"id\":{s}}}", .{none}));
    for ([_][]const u8{ "0", "-1", "\"0\"", "\"9007199254740993\"", "9007199254740993", "\"0:nightly\\u0000\"", "\"0:nightl\"", "\"4:never\"", "\"nightly\"", "\"x\"", "\"../../.env\"", "\"</script>\"", "\"6:nightly\"", "\"00:nightly\"", "\"NIGHTLY\"" }) |other| {
        try b.refused(404, "No task has this id", "schedules/run", try std.fmt.allocPrint(b.a(), "{{\"id\":{s}}}", .{other}));
    }
    for ([_][]const u8{ "1.5", "true", "[]", "[0]", "{}" }) |other| try b.refused(422, "\"id\" must", "schedules/run", try std.fmt.allocPrint(b.a(), "{{\"id\":{s}}}", .{other}));
    b.stu.scheduler = null;
    try b.refused(404, "No task has this id", "schedules/run", "{\"id\":\"0:nightly\"}");
    try T.expectEqual(@as(usize, 5), tasks.ran);
}

test "Run now in the app's database: masked errors, and nothing that a task left open" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    try b.open("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT)");
    try x.scheduler.attachDb(&b.conn.?);
    x.keep();
    var tasks: Tasks = .{ .b = b };
    _ = (try x.scheduler.call("fails", "* * * * *", Tasks.fails, &tasks)).noOverlap();
    _ = try x.scheduler.call("leaves", "* * * * *", Tasks.leaves, &tasks);
    const why = "no such table: redis://" ++ dots ++ "@cache.internal";
    const failed = try b.done("schedules/run", .{ .id = "0:fails" });
    try T.expectEqualStrings(why, failed.str("error"));
    try T.expectEqualStrings("ran", (try b.done("schedules/run", .{ .id = "1:leaves" })).str("status"));
    try T.expect(!b.conn.?.inTransaction());
    const got = try b.read("schedules");
    try T.expectEqualStrings(why, got.str("tasks.0.lastRun.error"));
    try T.expectEqual(@as(i64, 0), (try b.done("db/query", .{ .sql = "SELECT COUNT(*) AS n FROM notes" })).int("rows.0.n"));
    // Neither of them is written down with the password
    var dir = try std.Io.Dir.cwd().openDir(T.io, x.store.dir, .{ .iterate = true });
    defer dir.close(T.io);
    try T.expect(std.mem.indexOf(u8, try dir.readFileAlloc(T.io, "schedule.json", b.a(), .limited(1 << 20)), "S3cr") == null);
    // The scheduler has its own lock for a minute, which Run now neither takes nor needs
    const owner = try schedule.Scheduler.newOwner(T.io);
    const now = running.secondsOf(T.io);
    try T.expect(try x.scheduler.lockTask(x.scheduler.tasks.items[0], &owner, @divFloor(now, 60), now));
    const busy = try b.done("schedules/run", .{ .id = "0:fails" });
    try T.expect(!busy.is("ok") and busy.at("durationMs") == .null);
    try T.expectEqualStrings("skipped", busy.str("status"));
    try T.expectEqualStrings("Not run: it is still running", busy.str("error"));
    try T.expect((try b.read("schedules")).is("tasks.0.running"));
    x.scheduler.unlockTask(x.scheduler.tasks.items[0], &owner);
}

test "mail: what was sent, whole, and none by another name" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    var m = mailer();
    defer m.deinit();
    try m.send(.{ .to = "ann@x.example", .subject = "before anybody looked" });
    x.keep();
    try T.expectEqual(@as(usize, 0), (try b.read("mail")).len("messages"));
    try m.send(.{ .to = "ann@x.example", .subject = "First" });
    try m.send(.{
        .from = "Shop <shop@x.example>",
        .to = "Bob <bob@x.example>",
        .subject = "<b>\"Zo\u{eb}\" & \u{1f600}</b>",
        .reply_to = "desk@x.example",
        .text_body = "Hi",
        .html_body = "<p>Hi</p>",
        .attachments = &.{.{ .filename = "p\u{e4}per.pdf", .content_type = "application/pdf", .data = "secret content of the file" }},
    });
    const list = try b.read("mail");
    try T.expectEqualStrings("shared", list.str("scope"));
    try T.expectEqual(@as(usize, 2), list.len("messages"));
    try T.expectEqualStrings("First", list.str("messages.1.subject"));
    const id = list.str("messages.0.id");
    const got = try b.read(try std.fmt.allocPrint(b.a(), "mail/message?id={s}", .{id}));
    try T.expectEqualStrings(id, got.str("id"));
    try T.expectEqualStrings("id", got.json.object.keys()[0]);
    for ([_][2][]const u8{ .{ "from", "Shop <shop@x.example>" }, .{ "replyTo", "desk@x.example" }, .{ "to.0", "Bob <bob@x.example>" }, .{ "subject", "<b>\"Zo\u{eb}\" & \u{1f600}</b>" }, .{ "transport", "memory" }, .{ "status", "logged" }, .{ "text", "Hi" }, .{ "html", "<p>Hi</p>" }, .{ "attachments.0.name", "p\u{e4}per.pdf" }, .{ "attachments.0.type", "application/pdf" } }) |c| try T.expectEqualStrings(c[1], got.str(c[0]));
    try T.expect(!got.is("cut") and got.int("attachments.0.bytes") == 26 and got.int("recipients") == 1 and got.len("cc") == 0 and got.len("bcc") == 0 and got.at("error") == .null);
    try T.expect(std.mem.indexOf(u8, got.text, "secret content") == null);

    for ([_][]const u8{ "..%2Fother", "..%2F..%2F..%2F.env", "%2Fetc%2Fpasswd", "ID.json", "ID%00", ".%2FID", "%20ID", "ID%20", "*", "0", "%3C%2Fscript%3E", "%FF", "x" }) |other| {
        const at = try std.mem.replaceOwned(u8, b.a(), other, "ID", id);
        const no = try b.get(try std.mem.concat(b.a(), u8, &.{ "mail/message?id=", at }));
        try T.expectEqual(@as(u16, 404), no.status);
        try T.expectEqualStrings("This mail is no longer kept", no.say());
    }
    for (0..2) |_| try T.expectEqualStrings("{\"ok\":true}", (try b.done("mail/clear", empty)).text);
    try T.expectEqual(@as(usize, 0), (try b.read("mail")).len("messages"));
    try T.expectEqual(@as(u16, 404), (try b.get(try std.fmt.allocPrint(b.a(), "mail/message?id={s}", .{id}))).status);
    // Without a store there is none, and nothing to clear
    b.stu.activity = null;
    try T.expectEqual(@as(u16, 404), (try b.get("mail/message?id=1")).status);
    _ = try b.done("mail/clear", empty);
}

const empty: struct {} = .{};

test "looking at Studio keeps the mails of the next day, and only a look that is allowed does" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    b.stu.activity = &x.store;
    running.setActivity(&x.store);
    var m = mailer();
    defer m.deinit();
    for ([_]bench.Header{ .{ "peer", "203.0.113.9" }, .{ "Host", "evil.example" }, .{ "Origin", "https://evil.example" } }) |h| {
        try T.expectEqual(@as(u16, 403), (try b.send("GET", "overview", &.{h}, "")).status);
        try m.send(.{ .to = "ann@x.example", .subject = "nobody looks" });
    }
    try T.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(T.io, x.store.dir, .{}));
    _ = try b.send("GET", "", &.{}, "");
    try m.send(.{ .to = "ann@x.example", .subject = "somebody does" });
    try T.expectEqual(@as(usize, 1), (try b.read("mail")).len("messages"));
}

/// What a database shows that something was written to it.
fn stateOf(b: *Bench) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "SELECT type, name, sql FROM sqlite_master ORDER BY name", "PRAGMA journal_mode", "PRAGMA user_version", "PRAGMA data_version", "SELECT total_changes() AS n" }) |sql| {
        var res = try b.conn.?.query(T.allocator, sql, &.{});
        defer res.deinit();
        const json = try res.toJson(T.allocator);
        defer T.allocator.free(json);
        try out.appendSlice(b.a(), json);
    }
    return out.items;
}

const reads = [_][]const u8{
    "overview", "routes", "graph", "services", "middlewares", "impersonation", "db/tables", "db/rows?table=notes", "migrations", "queue", "cache", "profiler", "ui/catalog", "diagnostics", "live", "schedules", "mail",
};

test "reading makes no table and changes no row" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    try b.open("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT)");
    // (the server makes these when it starts; nobody has made those of the live channels, migrations and roles)
    try b.queue.attachDb(&b.conn.?);
    b.stu.queue = &b.queue;
    try x.scheduler.attachDb(&b.conn.?);
    x.hub.shared = &b.conn.?;
    x.keep();
    var tasks: Tasks = .{ .b = b };
    _ = try x.scheduler.call("fine", "* * * * *", Tasks.fine, &tasks);
    const before = try stateOf(b);
    for (reads) |action| _ = try b.read(action);
    try T.expectEqualStrings(before, try stateOf(b));
    for ([_][]const u8{ "_lyn_live", "_lyn_migrations", "role" }) |none| try T.expect(std.mem.indexOf(u8, before, none) == null);
}

test "the database is away: every section says so in its own way, and all is well once it is back" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    const name = "app.sqlite";
    var top = try std.Io.Dir.cwd().openDir(T.io, b.box.dir, .{});
    defer top.close(T.io);
    try top.createDir(T.io, name, .default_dir);
    b.conn = try db_mod.Connection.openLater(T.allocator, try std.fs.path.join(b.a(), &.{ b.box.dir, name }), true);
    const conn = &b.conn.?;
    b.stu.db = conn;
    b.stu.people.db = conn;
    b.queue.db = conn;
    b.stu.queue = &b.queue;
    x.scheduler.db = conn;
    x.hub.shared = conn;
    b.cache.deinit();
    b.cache = .{ .allocator = T.allocator, .store = .database };
    b.stu.cache = &b.cache;
    running.setDb(conn);
    defer running.setDb(null);
    x.keep();
    var tasks: Tasks = .{ .b = b };
    _ = try x.scheduler.call("fine", "* * * * *", Tasks.fine, &tasks);
    const why = "unable to open database file";

    for (0..2) |_| {
        const o = try b.read("overview");
        try T.expect(!o.is("dbConnected") and o.int("tablesCount") == 0);
        try T.expectEqualStrings("sqlite", o.str("dbDriver"));
        const live = try b.read("live");
        try T.expectEqualStrings(why, live.str("error"));
        try T.expect(live.at("events") == .null and live.len("channels") == 0);
        try T.expectEqualStrings(why, (try b.read("cache")).str("error"));
        for ([_][]const u8{ "routes", "graph", "services", "middlewares", "profiler", "ui/catalog", "diagnostics", "schedules", "mail" }) |action| _ = try b.read(action);
        for ([_][]const u8{ "db/tables", "db/rows?table=notes", "migrations", "queue", "impersonation" }) |action| {
            const got = try b.get(action);
            errdefer std.debug.print("{s}: {d} {s}\n", .{ action, got.status, got.text });
            try T.expectEqual(@as(u16, 500), got.status);
            try T.expectEqualStrings(why, got.say());
        }
        for ([_][2][]const u8{
            .{ "db/query", "{\"sql\":\"SELECT 1\"}" },    .{ "migrations/run", "" },
            .{ "migrations/rollback", "" },               .{ "queue/work", "" },
            .{ "queue/work", "{\"queue\":\"default\"}" }, .{ "queue/retry", "{\"id\":1}" },
            .{ "queue/retry", "{\"all\":true}" },         .{ "queue/forget", "{\"id\":1}" },
            .{ "queue/forget", "{\"all\":true}" },        .{ "cache/forget", "{\"key\":\"a\"}" },
            .{ "cache/flush", "" },                       .{ "live/send", "{\"channel\":\"a\",\"payload\":\"1\"}" },
            .{ "impersonation/start", "{\"id\":\"1\"}" },
        }) |c| try b.refused(500, why, c[0], c[1]);
        const run = try b.done("schedules/run", .{ .id = "0:fine" });
        try T.expectEqualStrings("failed", run.str("status"));
        try T.expectEqualStrings(why, run.str("error"));
    }
    try T.expectEqual(@as(usize, 0), tasks.ran);

    // It is back, without a restart
    try top.deleteDir(T.io, name);
    conn.whenOpen(struct {
        fn f(raw: ?*anyopaque, c: *db_mod.Connection) anyerror!void {
            const act: *Activity = @ptrCast(@alignCast(raw.?));
            try act.b.queue.attachDb(c);
            try act.scheduler.attachDb(c);
            try act.hub.useDb(c);
            try c.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT)");
        }
    }.f, &x);
    try T.expect((try b.read("overview")).is("dbConnected"));
    for (reads) |action| _ = try b.read(action);
    _ = try b.done("live/send", .{ .channel = "a", .payload = "1" });
    try T.expectEqualStrings("ran", (try b.done("schedules/run", .{ .id = "0:fine" })).str("status"));
}

test "a table that can't be read isn't an empty one, and says so without a password" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    try b.open("CREATE TABLE notes (id INTEGER PRIMARY KEY); CREATE VIEW \"broken\" AS SELECT * FROM \"redis://app:S3cr/et@1@cache.internal\"; INSERT INTO notes VALUES (1)");
    const why = "no such table: main.redis://" ++ dots ++ "@cache.internal";
    const tables = try b.read("db/tables");
    for (tables.at("tables").array.items) |t| {
        const broken = std.mem.eql(u8, t.object.get("name").?.string, "broken");
        try T.expect((t.object.get("rows").? == .null) == broken);
        if (broken) try T.expectEqualStrings(why, t.object.get("error").?.string);
    }
    for ([_][]const u8{ "db/rows?table=broken", "db/rows?table=broken&page=9" }) |action| {
        const got = try b.get(action);
        try T.expectEqual(@as(u16, 500), got.status);
        try T.expectEqualStrings(why, got.say());
    }
    for ([_][]const u8{ "db/rows?table=nope", "db/rows?table=", "db/rows", "db/rows?table=NOTES", "db/rows?table=notes%00" }) |action| {
        const got = try b.get(action);
        try T.expectEqual(@as(u16, 404), got.status);
        try T.expectEqualStrings("Unknown table", got.say());
    }
    try b.refused(422, why[0..15], "db/query", "{\"sql\":\"SELECT * FROM broken\"}");
}

/// A job that looks at Studio while it runs.
const Reads = struct {
    var b: *Bench = undefined;
    var said: []const u8 = "";

    fn f(job: *queue_mod.JobContext) !void {
        try job.progress(50, "Reading from redis://app:S3cr/et@1@cache.internal", null);
        said = (try b.read("queue")).str("progress.0.message");
    }
};

test "no message of Studio has a password in it" {
    var x: Activity = undefined;
    try x.init();
    defer x.deinit();
    const b = &x.b;
    try b.env.parse("CACHE_URL=redis://app:S3cr/et@1@cache.internal\nMAIL_KEY=k-4711-0815\n");
    x.keep();
    b.stu.queue = &b.queue;
    try b.queue.on("reads", Reads.f);
    Reads.b = b;
    _ = try b.queue.dispatch("reads", "{}", .{ .max_attempts = 1 }, b.app.currentEpochSec());
    _ = try b.done("queue/work", empty);
    try T.expectEqualStrings("Reading from redis://" ++ dots ++ "@cache.internal", Reads.said);
    // A refusal repeats what was sent
    try b.refused(404, "There is no failed job redis://" ++ dots ++ "@cache.internal", "queue/retry", "{\"id\":\"redis://app:S3cr/et@1@cache.internal\"}");
    try b.refused(404, "There is no failed job " ++ dots, "queue/retry", "{\"id\":\"k-4711-0815\"}");
    try b.refused(422, "\"" ++ dots ++ "@cache.internal:*\" stands for many", "live/send", "{\"channel\":\"app:S3cr/et@1@cache.internal:*\",\"payload\":\"1\"}");
    const got = try b.get("db/tables?connection=redis://app:S3cr/et@1@cache.internal");
    try T.expect(got.status == 404 and std.mem.indexOf(u8, got.text, "S3cr") == null and std.mem.indexOf(u8, got.text, "cache.internal") != null);
}
