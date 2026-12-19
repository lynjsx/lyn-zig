//! Scheduled tasks: 5-field cron expressions in UTC, and a loop that runs what is due (`Scheduler.work`). With a
//! database attached, each task runs once per due minute however many schedulers there are, and `noOverlap` holds
//! between processes.
const std = @import("std");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const running = @import("../core/running.zig");
const build_options = @import("lyn_build_options");

pub const DateTimeParts = struct {
    minute: u8, // 0..59
    hour: u8, // 0..23
    day: u8, // 1..31
    month: u8, // 1..12
    weekday: u8, // 0=Sun..6=Sat
};

pub const CronExpression = struct {
    expr: []const u8,

    /// False for an expression that can never be due because it isn't one.
    pub fn valid(self: CronExpression) bool {
        var fields = std.mem.tokenizeScalar(u8, self.expr, ' ');
        const bounds = [_][2]u8{ .{ 0, 59 }, .{ 0, 23 }, .{ 1, 31 }, .{ 1, 12 }, .{ 0, 6 } };
        for (bounds) |b| {
            var parts = std.mem.splitScalar(u8, fields.next() orelse return false, ',');
            while (parts.next()) |part| {
                var v = b[0];
                while (!partMatches(part, v, b[0], b[1])) {
                    if (v == b[1]) return false;
                    v += 1;
                }
            }
        }
        return fields.next() == null;
    }

    pub fn isDue(self: CronExpression, dt: DateTimeParts) bool {
        var fields = std.mem.tokenizeScalar(u8, self.expr, ' ');
        const f_min = fields.next() orelse return false;
        const f_hour = fields.next() orelse return false;
        const f_day = fields.next() orelse return false;
        const f_month = fields.next() orelse return false;
        const f_dow = fields.next() orelse return false;
        if (fields.next() != null) return false;

        return fieldMatches(f_min, dt.minute, 0, 59) and
            fieldMatches(f_hour, dt.hour, 0, 23) and
            fieldMatches(f_day, dt.day, 1, 31) and
            fieldMatches(f_month, dt.month, 1, 12) and
            fieldMatches(f_dow, dt.weekday, 0, 6);
    }

    pub fn fromEpochSec(epoch_sec: i64) DateTimeParts {
        const secs: u64 = if (epoch_sec < 0) 0 else @intCast(epoch_sec);
        const es = std.time.epoch.EpochSeconds{ .secs = secs };
        const ed = es.getEpochDay();
        const ds = es.getDaySeconds();
        const yd = ed.calculateYearDay();
        const md = yd.calculateMonthDay();
        // 1970-01-01 was Thursday (4)
        const dow: u8 = @intCast((ed.day + 4) % 7);
        return .{
            .minute = ds.getMinutesIntoHour(),
            .hour = ds.getHoursIntoDay(),
            .day = md.day_index + 1,
            .month = md.month.numeric(),
            .weekday = dow,
        };
    }
};

fn fieldMatches(field: []const u8, value: u8, min_v: u8, max_v: u8) bool {
    var list = std.mem.splitScalar(u8, field, ',');
    while (list.next()) |part| {
        if (partMatches(part, value, min_v, max_v)) return true;
    }
    return false;
}

fn partMatches(part: []const u8, value: u8, min_v: u8, max_v: u8) bool {
    var range_str = part;
    var step: u8 = 1;
    if (std.mem.indexOfScalar(u8, part, '/')) |slash| {
        range_str = part[0..slash];
        step = std.fmt.parseInt(u8, part[slash + 1 ..], 10) catch return false;
        if (step == 0) return false;
    }

    if (std.mem.eql(u8, range_str, "*")) {
        return ((value - min_v) % step) == 0;
    }

    if (std.mem.indexOfScalar(u8, range_str, '-')) |dash| {
        const lo = std.fmt.parseInt(u8, range_str[0..dash], 10) catch return false;
        const hi = std.fmt.parseInt(u8, range_str[dash + 1 ..], 10) catch return false;
        if (lo < min_v or hi > max_v or lo > hi) return false;
        return value >= lo and value <= hi and ((value - lo) % step) == 0;
    }

    const exact = std.fmt.parseInt(u8, range_str, 10) catch return false;
    return value == exact;
}

pub const TaskFn = *const fn (ctx: ?*anyopaque) anyerror!void;

pub const ScheduledTask = struct {
    name: []const u8,
    cron: []const u8 = "* * * * *",
    description: []const u8 = "",
    without_overlapping: bool = false,
    running: bool = false,
    callback: TaskFn,
    ctx: ?*anyopaque = null,
    runs: usize = 0,
    /// The minute (since 1970) that `tick` last started it for, without a database.
    last_slot: i64 = -1,

    pub fn everyMinute(self: *ScheduledTask) *ScheduledTask {
        self.cron = "* * * * *";
        return self;
    }

    pub fn everyFiveMinutes(self: *ScheduledTask) *ScheduledTask {
        self.cron = "*/5 * * * *";
        return self;
    }

    pub fn hourly(self: *ScheduledTask) *ScheduledTask {
        self.cron = "0 * * * *";
        return self;
    }

    pub fn daily(self: *ScheduledTask) *ScheduledTask {
        self.cron = "0 0 * * *";
        return self;
    }

    /// Every day at this time (UTC): `dailyAt("02:30")`.
    pub fn dailyAt(self: *ScheduledTask, comptime hh_mm: []const u8) *ScheduledTask {
        const at = comptime blk: {
            const colon = std.mem.indexOfScalar(u8, hh_mm, ':') orelse @compileError("dailyAt takes a time like \"02:30\"");
            const h = std.fmt.parseInt(u8, hh_mm[0..colon], 10) catch 99;
            const m = std.fmt.parseInt(u8, hh_mm[colon + 1 ..], 10) catch 99;
            if (h > 23 or m > 59) @compileError("dailyAt takes a time like \"02:30\"");
            break :blk [2]u8{ h, m };
        };
        self.cron = std.fmt.comptimePrint("{d} {d} * * *", .{ at[1], at[0] });
        return self;
    }

    pub fn weekdays(self: *ScheduledTask) *ScheduledTask {
        self.cron = "0 9 * * 1-5";
        return self;
    }

    pub fn noOverlap(self: *ScheduledTask) *ScheduledTask {
        self.without_overlapping = true;
        return self;
    }
};

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    /// Each task is its own allocation, so the pointer `call` returns stays valid as more tasks are added
    /// (it used to point into a growing array and dangle after the next `call`).
    tasks: std.ArrayList(*ScheduledTask) = .empty,
    db: ?*db_mod.Connection = null,
    mu: sync_mod.Mutex = .{},
    /// The tasks that `tick` started and that haven't ended.
    started: std.ArrayList(*Run) = .empty,
    /// A process that died in a `noOverlap` task keeps others from running it this long at most. The scheduler that
    /// runs it renews this.
    lock_sec: i64 = 300,

    const Run = struct {
        task: *ScheduledTask,
        scheduler: *Scheduler,
        owner: [32]u8,
        thread: ?std.Thread = null,
        ended: std.atomic.Value(bool) = .init(false),

        fn go(self: *Run) void {
            self.task.callback(self.task.ctx) catch |err| std.log.warn("the scheduled task \"{s}\" failed: {s}", .{ self.task.name, @errorName(err) });
            self.scheduler.unlockTask(self);
            self.ended.store(true, .release);
        }
    };

    /// Keeps what ran and what is running in this database (`_lyn_schedule`), for all the app's schedulers together.
    pub fn attachDb(self: *Scheduler, conn: *db_mod.Connection) !void {
        try conn.exec("CREATE TABLE IF NOT EXISTS \"_lyn_schedule\" (name TEXT PRIMARY KEY, last_slot INTEGER NOT NULL DEFAULT -1, locked_until INTEGER NOT NULL DEFAULT 0, owner TEXT NOT NULL DEFAULT '')");
        self.db = conn;
    }

    /// Takes the task for this minute, and its overlap lock. False when another scheduler has it, or it still runs.
    /// `slot` null: whatever the minute.
    fn lockTask(self: *Scheduler, t: *ScheduledTask, owner: []const u8, slot: ?i64, now_sec: i64) !bool {
        const conn = self.db orelse {
            self.mu.lock();
            defer self.mu.unlock();
            if (slot) |s| if (t.last_slot >= s) return false;
            if (t.without_overlapping and t.running) return false;
            if (slot) |s| t.last_slot = s;
            t.running = true;
            return true;
        };
        _ = try conn.execute("INSERT INTO \"_lyn_schedule\" (name) VALUES (?) ON CONFLICT DO NOTHING", &.{.{ .text = t.name }});
        const changed = try conn.execute(
            "UPDATE \"_lyn_schedule\" SET last_slot = MAX(last_slot, ?), locked_until = ?, owner = ? WHERE name = ? AND last_slot < ? AND (? = 0 OR locked_until <= ?)",
            &.{
                .{ .int = slot orelse -1 },
                .{ .int = now_sec + self.lock_sec },
                .{ .text = owner },
                .{ .text = t.name },
                .{ .int = slot orelse std.math.maxInt(i64) },
                .{ .int = @intFromBool(t.without_overlapping) },
                .{ .int = now_sec },
            },
        );
        return changed > 0;
    }

    fn unlockTask(self: *Scheduler, r: *Run) void {
        self.mu.lock();
        r.task.running = false;
        r.task.runs += 1;
        self.mu.unlock();
        const conn = self.db orelse return;
        _ = conn.execute("UPDATE \"_lyn_schedule\" SET locked_until = 0 WHERE name = ? AND owner = ?", &.{ .{ .text = r.task.name }, .{ .text = &r.owner } }) catch |err|
            std.log.warn("schedule: the lock of \"{s}\" could not be released: {s}", .{ r.task.name, @errorName(err) });
    }

    /// Starts the tasks that are due at `now_sec`, each in a thread of its own: a slow one doesn't hold up the others.
    /// A task is started once for each minute. Returns how many were started.
    pub fn tick(self: *Scheduler, io: std.Io, now_sec: i64) !usize {
        const dt = CronExpression.fromEpochSec(now_sec);
        var n: usize = 0;
        for (self.tasks.items) |t| {
            if (!((CronExpression{ .expr = t.cron }).isDue(dt))) continue;
            if (self.start(io, t, @divFloor(now_sec, 60), now_sec) catch |err| blk: {
                std.log.warn("the scheduled task \"{s}\" could not be started: {s}", .{ t.name, @errorName(err) });
                break :blk false;
            }) n += 1;
        }
        return n;
    }

    /// Runs one task now, due or not (but not while it runs, with `noOverlap`). False when there is none of that name.
    pub fn runNow(self: *Scheduler, io: std.Io, name: []const u8, now_sec: i64) !bool {
        for (self.tasks.items) |t| if (std.mem.eql(u8, t.name, name)) {
            if (!try self.start(io, t, null, now_sec)) return error.StillRunning;
            return true;
        };
        return false;
    }

    fn start(self: *Scheduler, io: std.Io, t: *ScheduledTask, slot: ?i64, now_sec: i64) !bool {
        const r = try self.allocator.create(Run);
        errdefer self.allocator.destroy(r);
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        r.* = .{ .task = t, .scheduler = self, .owner = std.fmt.bytesToHex(raw, .lower) };
        try self.started.ensureUnusedCapacity(self.allocator, 1);
        if (!try self.lockTask(t, &r.owner, slot, now_sec)) {
            self.allocator.destroy(r);
            return false;
        }
        r.thread = std.Thread.spawn(.{}, Run.go, .{r}) catch |err| {
            self.unlockTask(r);
            return err;
        };
        self.started.appendAssumeCapacity(r);
        return true;
    }

    /// Forgets the tasks that ended, and renews the locks of those that still run.
    pub fn tend(self: *Scheduler, now_sec: i64) void {
        var i: usize = self.started.items.len;
        while (i > 0) {
            i -= 1;
            const r = self.started.items[i];
            if (r.ended.load(.acquire)) {
                if (r.thread) |t| t.join();
                _ = self.started.swapRemove(i);
                self.allocator.destroy(r);
                continue;
            }
            const conn = self.db orelse continue;
            _ = conn.execute("UPDATE \"_lyn_schedule\" SET locked_until = ? WHERE name = ? AND owner = ? AND locked_until > 0", &.{
                .{ .int = now_sec + self.lock_sec }, .{ .text = r.task.name }, .{ .text = &r.owner },
            }) catch {};
        }
    }

    /// Waits for the tasks that were started.
    pub fn finish(self: *Scheduler, io: std.Io) void {
        var tended: i64 = running.secondsOf(io);
        while (self.started.items.len > 0) {
            const all_ended = for (self.started.items) |r| {
                if (!r.ended.load(.acquire)) break false;
            } else true;
            const now = running.secondsOf(io);
            if (all_ended or now - tended >= 60) {
                tended = now;
                self.tend(now);
            }
            if (!all_ended) sync_mod.sleepMs(20);
        }
    }

    /// Looks every second for tasks to start, until `stop` is true; then waits for those that run.
    pub fn work(self: *Scheduler, io: std.Io, stop: ?*std.atomic.Value(bool)) !void {
        var minute: i64 = -1;
        while (if (stop) |s| !s.load(.acquire) else true) {
            const now = running.secondsOf(io);
            if (@divFloor(now, 60) != minute) {
                minute = @divFloor(now, 60);
                self.tend(now);
                _ = try self.tick(io, now);
            }
            sync_mod.sleepMs(if (stop != null) 100 else 1000);
        }
        self.finish(io);
    }

    pub fn init(allocator: std.mem.Allocator) Scheduler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scheduler) void {
        for (self.started.items) |r| {
            if (r.thread) |t| t.join();
            self.allocator.destroy(r);
        }
        self.started.deinit(self.allocator);
        for (self.tasks.items) |t| self.allocator.destroy(t);
        self.tasks.deinit(self.allocator);
    }

    pub fn call(self: *Scheduler, name: []const u8, cron_expr: []const u8, cb: TaskFn, ctx: ?*anyopaque) !*ScheduledTask {
        const t = try self.allocator.create(ScheduledTask);
        errdefer self.allocator.destroy(t);
        t.* = .{
            .name = name,
            .cron = cron_expr,
            .callback = cb,
            .ctx = ctx,
        };
        try self.tasks.append(self.allocator, t);
        return t;
    }

    /// Runs what is due one after the other, in this thread. An app's scheduler uses `tick`.
    pub fn runDue(self: *Scheduler, dt: DateTimeParts) !usize {
        var executed: usize = 0;
        for (self.tasks.items) |t| {
            if (!((CronExpression{ .expr = t.cron }).isDue(dt))) continue;
            if (t.without_overlapping and t.running) continue;
            t.running = true;
            defer t.running = false;
            t.callback(t.ctx) catch |err| {
                std.log.warn("the scheduled task \"{s}\" failed: {s}", .{ t.name, @errorName(err) });
                continue;
            };
            t.runs += 1;
            executed += 1;
        }
        return executed;
    }
};

fn bumpCounter(ctx: ?*anyopaque) anyerror!void {
    const p: *usize = @ptrCast(@alignCast(ctx.?));
    p.* += 1;
}

test "5-field cron evaluator and scheduler execution with overlap lock" {
    const allocator = std.testing.allocator;
    const dt = DateTimeParts{ .minute = 15, .hour = 9, .day = 16, .month = 12, .weekday = 3 };

    try std.testing.expect((CronExpression{ .expr = "*/15 9 * * 1-5" }).isDue(dt));
    try std.testing.expect(!(CronExpression{ .expr = "0 9 * * 1-5" }).isDue(dt));
    try std.testing.expect((CronExpression{ .expr = "15 9 16 12 3" }).isDue(dt));

    var sched = Scheduler.init(allocator);
    defer sched.deinit();
    var runs: usize = 0;
    const task = try sched.call("digest", "*/15 9 * * 1-5", bumpCounter, &runs);
    _ = task.noOverlap();

    try std.testing.expectEqual(@as(usize, 1), try sched.runDue(dt));
    try std.testing.expectEqual(@as(usize, 1), runs);

    // Simulate overlap lock held -> skipped
    sched.tasks.items[0].running = true;
    try std.testing.expectEqual(@as(usize, 0), try sched.runDue(dt));
    sched.tasks.items[0].running = false;
}

test "the task pointer from call() stays valid after more tasks are added" {
    const allocator = std.testing.allocator;
    var sched = Scheduler.init(allocator);
    defer sched.deinit();
    var runs: usize = 0;
    const first = try sched.call("first", "0 0 1 1 *", bumpCounter, &runs);
    var i: usize = 0;
    while (i < 64) : (i += 1) _ = try sched.call("filler", "0 0 1 1 *", bumpCounter, &runs);
    _ = first.everyMinute();
    try std.testing.expectEqualStrings("* * * * *", sched.tasks.items[0].cron);
}

fn failTask(_: ?*anyopaque) anyerror!void {
    return error.Broken;
}

test "a task that fails doesn't keep the others from running" {
    var sched = Scheduler.init(std.testing.allocator);
    defer sched.deinit();
    var runs: usize = 0;
    _ = try sched.call("broken", "* * * * *", failTask, null);
    _ = try sched.call("fine", "* * * * *", bumpCounter, &runs);
    try std.testing.expectEqual(@as(usize, 1), try sched.runDue(.{ .minute = 0, .hour = 0, .day = 1, .month = 1, .weekday = 0 }));
    try std.testing.expectEqual(@as(usize, 1), runs);
}

fn slowTask(raw: ?*anyopaque) anyerror!void {
    const p: *[2]std.atomic.Value(u32) = @ptrCast(@alignCast(raw.?));
    _ = p[0].fetchAdd(1, .acq_rel);
    while (p[1].load(.acquire) == 0) sync_mod.sleepMs(1);
}

test "two schedulers with one database run a task once a minute, and never at the same time with noOverlap" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const io = std.testing.io;
    var conn = try db_mod.Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    var one = Scheduler.init(std.heap.smp_allocator);
    defer one.deinit();
    var two = Scheduler.init(std.heap.smp_allocator);
    defer two.deinit();
    var flags = [2]std.atomic.Value(u32){ .init(0), .init(0) };
    for ([_]*Scheduler{ &one, &two }) |s| {
        try s.attachDb(&conn);
        _ = (try s.call("slow", "* * * * *", slowTask, &flags)).noOverlap();
    }
    try std.testing.expectEqual(@as(usize, 1), try one.tick(io, 6000));
    try std.testing.expectEqual(@as(usize, 0), try two.tick(io, 6030)); // the same minute
    try std.testing.expectEqual(@as(usize, 0), try one.tick(io, 6060)); // still running
    one.tend(6200); // the lock is kept while it runs
    try std.testing.expectEqual(@as(usize, 0), try two.tick(io, 6420));
    try std.testing.expectError(error.StillRunning, two.runNow(io, "slow", 6420));
    flags[1].store(1, .release);
    one.finish(io);
    try std.testing.expectEqual(@as(usize, 1), try two.tick(io, 6480));
    two.finish(io);
    try std.testing.expectEqual(@as(u32, 2), flags[0].load(.acquire));
    try std.testing.expect(try one.runNow(io, "slow", 6480));
    try std.testing.expect(!try one.runNow(io, "nope", 6480));
    one.finish(io);
    // A scheduler that died holding the lock: free once it ran out
    _ = try conn.execute("UPDATE \"_lyn_schedule\" SET locked_until = 7000", &.{});
    try std.testing.expectEqual(@as(usize, 0), try one.tick(io, 6960));
    try std.testing.expectEqual(@as(usize, 1), try one.tick(io, 7020));
    one.finish(io);
}

test "dailyAt and the check of cron expressions" {
    var sched = Scheduler.init(std.testing.allocator);
    defer sched.deinit();
    const t = (try sched.call("x", "* * * * *", failTask, null)).dailyAt("02:30");
    try std.testing.expectEqualStrings("30 2 * * *", t.cron);
    for ([_][]const u8{ "* * * * *", "*/15 9-17 1,15 * 1-5" }) |ok| try std.testing.expect((CronExpression{ .expr = ok }).valid());
    for ([_][]const u8{ "", "* * * *", "0 * * * * *", "61 * * * *", "* 24 * * *", "x * * * *", "*/0 * * * *", "1,99 * * * *" }) |bad| try std.testing.expect(!(CronExpression{ .expr = bad }).valid());
}
