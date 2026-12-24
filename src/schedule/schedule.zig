//! Scheduled tasks: 5-field cron expressions in UTC, and a loop that runs what is due (`Scheduler.work`). With a
//! database attached, each task runs once per due minute however many schedulers there are, and `noOverlap` holds
//! between processes. A task that can't be started (its expression can't be read, its lock is in a database that is away)
//! doesn't keep the others from running.
const std = @import("std");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const running = @import("../core/running.zig");
const whence = @import("../core/whence.zig");
const activity = @import("../dev/activity.zig");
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

    /// Minute, hour, day, month and weekday (0 and 7 are Sunday)
    const bounds = [5][2]u8{ .{ 0, 59 }, .{ 0, 23 }, .{ 1, 31 }, .{ 1, 12 }, .{ 0, 7 } };

    fn fieldsOf(self: CronExpression) ?[5][]const u8 {
        var it = std.mem.tokenizeAny(u8, self.expr, " \t");
        var out: [5][]const u8 = undefined;
        for (&out) |*f| f.* = it.next() orelse return null;
        return if (it.next() == null) out else null;
    }

    /// False for an expression that can never be due because it isn't one.
    pub fn valid(self: CronExpression) bool {
        for (self.fieldsOf() orelse return false, bounds) |field, b| {
            var parts = std.mem.splitScalar(u8, field, ',');
            while (parts.next()) |part| {
                var v = b[0];
                while (!partMatches(part, v, b[0], b[1])) {
                    if (v == b[1]) return false;
                    v += 1;
                }
            }
        }
        return true;
    }

    pub fn isDue(self: CronExpression, dt: DateTimeParts) bool {
        const f = self.fieldsOf() orelse return false;
        return timeMatches(&f, dt) and dayMatches(&f, dt);
    }

    fn timeMatches(f: *const [5][]const u8, dt: DateTimeParts) bool {
        return fieldMatches(f[0], dt.minute, 0, 59) and fieldMatches(f[1], dt.hour, 0, 23);
    }

    /// With a day of the month and a weekday either is enough, as in cron: `0 0 1 * 1` is the first and every Monday.
    /// With one that begins with `*` both must hold.
    fn dayMatches(f: *const [5][]const u8, dt: DateTimeParts) bool {
        if (!fieldMatches(f[3], dt.month, 1, 12)) return false;
        const day = fieldMatches(f[2], dt.day, 1, 31);
        const weekday = fieldMatches(f[4], dt.weekday, 0, 7) or (dt.weekday == 0 and fieldMatches(f[4], 7, 0, 7));
        return if (f[2][0] == '*' or f[4][0] == '*') day and weekday else day or weekday;
    }

    /// The start of the next minute after `after` (seconds since 1970) in which it is due. Null when there is none within
    /// eight years (29 February 2096 is followed by the one of 2104), or it is no expression.
    pub fn next(self: CronExpression, after: i64) ?i64 {
        if (!self.valid()) return null;
        const f = self.fieldsOf().?;
        const from = @divFloor(after, 60) + 1;
        const today = @divFloor(from, 24 * 60);
        var day = today;
        while (day <= today + 8 * 366) : (day += 1) {
            if (!dayMatches(&f, fromEpochSec(day * 24 * 3600))) continue;
            var minute = if (day == today) @mod(from, 24 * 60) else 0;
            while (minute < 24 * 60) : (minute += 1) {
                const at = (day * 24 * 60 + minute) * 60;
                if (timeMatches(&f, fromEpochSec(at))) return at;
            }
        }
        return null;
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
        step = numberOf(part[slash + 1 ..]) orelse return false;
        if (step == 0) return false;
    }

    if (std.mem.eql(u8, range_str, "*")) {
        return ((value - min_v) % step) == 0;
    }

    if (std.mem.indexOfScalar(u8, range_str, '-')) |dash| {
        const lo = numberOf(range_str[0..dash]) orelse return false;
        const hi = numberOf(range_str[dash + 1 ..]) orelse return false;
        if (lo < min_v or hi > max_v or lo > hi) return false;
        return value >= lo and value <= hi and ((value - lo) % step) == 0;
    }

    const exact = numberOf(range_str) orelse return false;
    // `5/15` is from 5 to the end
    if (range_str.len < part.len) return value >= exact and exact >= min_v and value <= max_v and ((value - exact) % step) == 0;
    return value == exact;
}

/// Digits and nothing else: Zig's own reading takes `+5` and `1_0` too.
fn numberOf(text: []const u8) ?u8 {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u8, text, 10) catch null;
}

pub const TaskFn = *const fn (ctx: ?*anyopaque) anyerror!void;

pub const ScheduledTask = struct {
    name: []const u8,
    cron: []const u8 = "* * * * *",
    description: []const u8 = "",
    without_overlapping: bool = false,
    /// Whether it runs in this process. Without a database this is the lock of `noOverlap` too.
    running: bool = false,
    callback: TaskFn,
    ctx: ?*anyopaque = null,
    runs: usize = 0,
    /// Its runs in this process that haven't ended (without `noOverlap` there may be several)
    going: usize = 0,
    /// The minute (since 1970) that `tick` last started it for, without a database.
    last_slot: i64 = -1,
    /// How its last run in this process ended
    last: ?Ended = null,

    pub const Ended = struct { started_at: i64, duration_ms: f64, failed: bool, said: [1000]u8, len: usize };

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
    /// Tasks that failed or couldn't be started, since the start
    failures: std.atomic.Value(usize) = .init(0),

    /// Who runs a task: only that name gives its lock back.
    pub const Owner = [32]u8;

    /// How a run ended. `failed` is what the task said, null when it ran.
    pub const Result = struct { failed: ?[]const u8 = null, duration_ms: f64 = 0 };

    const Run = struct {
        task: *ScheduledTask,
        scheduler: *Scheduler,
        io: std.Io,
        owner: Owner,
        /// A lock of the caller's for this run, given back with the scheduler's own
        turn: ?*?std.Io.File = null,
        thread: ?std.Thread = null,
        ended: std.atomic.Value(bool) = .init(false),
        result: Result = .{},
        said: [1000]u8 = undefined,

        fn go(self: *Run) void {
            const s = self.scheduler;
            const t = self.task;
            var arena = std.heap.ArenaAllocator.init(s.allocator);
            defer arena.deinit();
            // For Studio: that it runs, and how it ended
            const store = running.activity();
            const all: []const activity.Key = if (store != null) s.keys(arena.allocator()) catch &.{} else &.{};
            const mark = if (all.len > 0) store.?.runStarted(&all[s.placeOf(t).?]) else null;

            const started_at = running.secondsOf(self.io);
            const start_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
            t.callback(t.ctx) catch |err| {
                const why = db_mod.explain(err);
                const n = @min(why.len, self.said.len);
                @memcpy(self.said[0..n], why[0..n]);
                self.result.failed = self.said[0..n];
                _ = s.failures.fetchAdd(1, .monotonic);
                std.log.warn("the scheduled task \"{s}\" failed: {s}{s}", .{ t.name, self.said[0..n], if (running.production) "" else whence.note(arena.allocator(), @errorReturnTrace()) });
            };
            self.result.duration_ms = @as(f64, @floatFromInt(std.Io.Clock.awake.now(self.io).nanoseconds - start_ns)) / std.time.ns_per_ms;
            if (s.undoOpen()) std.log.warn("the scheduled task \"{s}\" left a transaction open: what was in it is undone", .{t.name});
            {
                s.mu.lock();
                defer s.mu.unlock();
                t.last = .{ .started_at = started_at, .duration_ms = self.result.duration_ms, .failed = self.result.failed != null, .said = self.said, .len = if (self.result.failed) |x| x.len else 0 };
            }
            // (before anybody is told that it ended: they may start it again at once)
            s.unlockTask(t, &self.owner);
            if (self.turn) |turn| if (turn.*) |f| {
                f.close(self.io);
                turn.* = null;
            };
            if (store) |x| x.runEnded(mark, if (self.result.failed == null) .ran else .failed, self.result.duration_ms, self.result.failed, all);
            self.ended.store(true, .release);
        }
    };

    /// Keeps what ran and what is running in this database (`_lyn_schedule`), for all the app's schedulers together.
    pub fn attachDb(self: *Scheduler, conn: *db_mod.Connection) !void {
        try prepareDb(conn);
        self.db = conn;
    }

    pub fn prepareDb(conn: *db_mod.Connection) !void {
        try conn.exec("CREATE TABLE IF NOT EXISTS \"_lyn_schedule\" (name TEXT PRIMARY KEY, last_slot INTEGER NOT NULL DEFAULT -1, locked_until INTEGER NOT NULL DEFAULT 0, owner TEXT NOT NULL DEFAULT '')");
    }

    pub fn placeOf(self: *const Scheduler, t: *const ScheduledTask) ?usize {
        return for (self.tasks.items, 0..) |x, i| {
            if (x == t) break i;
        } else null;
    }

    /// Whether a task runs in this process, and how its last run here ended. (Use an arena.)
    pub fn stateOf(self: *Scheduler, a: std.mem.Allocator, t: *const ScheduledTask) !activity.Known {
        self.mu.lock();
        defer self.mu.unlock();
        const e = if (t.last) |*x| x else return .{ .running = t.running };
        return .{ .running = t.running, .last = .{
            .startedAt = e.started_at,
            .status = if (e.failed) .failed else .ran,
            .durationMs = @round(e.duration_ms * 100) / 100,
            .@"error" = if (e.failed) try a.dupe(u8, e.said[0..e.len]) else null,
        } };
    }

    /// Of each task, what Studio's store calls its runs. (Use an arena.)
    pub fn keys(self: *const Scheduler, a: std.mem.Allocator) ![]const activity.Key {
        const names = try a.alloc([]const u8, self.tasks.items.len);
        for (names, self.tasks.items) |*n, t| n.* = t.name;
        return activity.taskKeys(a, names);
    }

    /// What the row of a task has after its name: nothing, or which one of that name it is ("\n2").
    fn suffixOf(self: *const Scheduler, t: *const ScheduledTask, buf: *[24]u8) []const u8 {
        var n: usize = 1;
        for (self.tasks.items) |x| {
            if (x == t) break;
            if (std.mem.eql(u8, x.name, t.name)) n += 1;
        }
        return if (n == 1) "" else std.fmt.bufPrint(buf, "\n{d}", .{n}) catch unreachable;
    }

    /// Undoes what this thread left open in the app's database.
    fn undoOpen(self: *const Scheduler) bool {
        const own = if (self.db) |c| c.rollbackOpen() else false;
        const apps = if (running.db()) |c| c.rollbackOpen() else false;
        return own or apps;
    }

    /// Takes the task for this minute, and its overlap lock. False when another scheduler has it, or it still runs.
    /// `slot` null: whatever the minute.
    pub fn lockTask(self: *Scheduler, t: *ScheduledTask, owner: *const Owner, slot: ?i64, now_sec: i64) !bool {
        const conn = self.db orelse {
            self.mu.lock();
            defer self.mu.unlock();
            if (slot) |s| if (t.last_slot >= s) return false;
            if (t.without_overlapping and t.running) return false;
            if (slot) |s| t.last_slot = s;
            t.going += 1;
            t.running = true;
            return true;
        };
        var buf: [24]u8 = undefined;
        const suffix = self.suffixOf(t, &buf);
        _ = try conn.execute("INSERT INTO \"_lyn_schedule\" (name) VALUES (? || ?) ON CONFLICT DO NOTHING", &.{ .{ .text = t.name }, .{ .text = suffix } });
        const changed = try conn.execute(
            "UPDATE \"_lyn_schedule\" SET last_slot = MAX(last_slot, ?), locked_until = ?, owner = ? WHERE name = ? || ? AND last_slot < ? AND (? = 0 OR locked_until <= ?)",
            &.{
                .{ .int = slot orelse -1 },
                .{ .int = now_sec + self.lock_sec },
                .{ .text = owner },
                .{ .text = t.name },
                .{ .text = suffix },
                .{ .int = slot orelse std.math.maxInt(i64) },
                .{ .int = @intFromBool(t.without_overlapping) },
                .{ .int = now_sec },
            },
        );
        if (changed == 0) return false;
        self.mu.lock();
        defer self.mu.unlock();
        t.going += 1;
        t.running = true;
        return true;
    }

    /// Gives back what `lockTask` took for this owner.
    pub fn unlockTask(self: *Scheduler, t: *ScheduledTask, owner: *const Owner) void {
        self.releaseRow(t, owner);
        self.mu.lock();
        defer self.mu.unlock();
        t.going -|= 1;
        t.running = t.going > 0;
        t.runs += 1;
    }

    /// Ends the lock in the database that `owner` has, if it still has it: this process, or one that crashed.
    pub fn releaseRow(self: *Scheduler, t: *const ScheduledTask, owner: *const Owner) void {
        const conn = self.db orelse return;
        var buf: [24]u8 = undefined;
        const args = [_]db_mod.Value{ .{ .text = t.name }, .{ .text = self.suffixOf(t, &buf) }, .{ .text = owner } };
        for (0..3) |i| {
            _ = conn.execute("UPDATE \"_lyn_schedule\" SET locked_until = 0 WHERE name = ? || ? AND owner = ?", &args) catch |err| {
                // (a long transaction of another thread)
                if (err == error.DatabaseBusy and i < 2) continue;
                std.log.warn("schedule: the lock of \"{s}\" could not be released: {s}", .{ t.name, db_mod.explain(err) });
            };
            return;
        }
    }

    fn renewRow(self: *Scheduler, t: *const ScheduledTask, owner: *const Owner, now_sec: i64) void {
        const conn = self.db orelse return;
        var buf: [24]u8 = undefined;
        _ = conn.execute("UPDATE \"_lyn_schedule\" SET locked_until = ? WHERE name = ? || ? AND owner = ? AND locked_until > 0", &.{
            .{ .int = now_sec + self.lock_sec }, .{ .text = t.name }, .{ .text = self.suffixOf(t, &buf) }, .{ .text = owner },
        }) catch {};
    }

    /// Starts the tasks that are due at `now_sec`, each in a thread of its own: a slow one doesn't hold up the others.
    /// A task is started once for each minute. Returns how many were started.
    pub fn tick(self: *Scheduler, io: std.Io, now_sec: i64) !usize {
        const dt = CronExpression.fromEpochSec(now_sec);
        var n: usize = 0;
        for (self.tasks.items) |t| {
            const cron: CronExpression = .{ .expr = t.cron };
            if (!cron.isDue(dt)) {
                if (!cron.valid()) _ = self.failures.fetchAdd(1, .monotonic);
                continue;
            }
            if (self.start(io, t, @divFloor(now_sec, 60), now_sec) catch |err| blk: {
                _ = self.failures.fetchAdd(1, .monotonic);
                std.log.warn("the scheduled task \"{s}\" could not be started: {s}", .{ t.name, db_mod.explain(err) });
                break :blk false;
            }) n += 1;
        }
        return n;
    }

    /// Says which tasks will never run by themselves, because nobody can tell when.
    pub fn tellBroken(self: *const Scheduler, out: *std.Io.Writer) !void {
        for (self.tasks.items) |t| if (!(CronExpression{ .expr = t.cron }).valid()) {
            try out.print("warning: the scheduled task \"{s}\" doesn't run: \"{s}\" is no cron expression (minute hour day month weekday)\n", .{ t.name, t.cron });
        };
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
        r.* = .{ .task = t, .scheduler = self, .io = io, .owner = try newOwner(io) };
        try self.started.ensureUnusedCapacity(self.allocator, 1);
        if (!try self.lockTask(t, &r.owner, slot, now_sec)) {
            self.allocator.destroy(r);
            return false;
        }
        r.thread = std.Thread.spawn(.{}, Run.go, .{r}) catch |err| {
            self.unlockTask(t, &r.owner);
            return err;
        };
        self.started.appendAssumeCapacity(r);
        return true;
    }

    pub fn newOwner(io: std.Io) !Owner {
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        return std.fmt.bytesToHex(raw, .lower);
    }

    /// Runs a task once, now, and waits until it ended: Studio's Run now. It isn't asked whether it is due, and this
    /// doesn't count as the run of the minute. Of the scheduler's locks only the one of `noOverlap` is taken, in the name of
    /// `owner`. Null when it runs already. `failed` is of `a`. A file in `turn` is closed (and null) when the locks are given
    /// back.
    pub fn runOne(self: *Scheduler, a: std.mem.Allocator, io: std.Io, t: *ScheduledTask, owner: *const Owner, turn: ?*?std.Io.File) !?Result {
        if (!try self.lockTask(t, owner, null, running.secondsOf(io))) return null;
        var r: Run = .{ .task = t, .scheduler = self, .io = io, .owner = owner.*, .turn = turn };
        // (in a thread of its own, as from the scheduler, so that this one can renew the lock)
        const thread = std.Thread.spawn(.{}, Run.go, .{&r}) catch |err| {
            self.unlockTask(t, owner);
            return err;
        };
        var renewed = running.secondsOf(io);
        while (!r.ended.load(.acquire)) {
            sync_mod.sleepMs(2);
            const now = running.secondsOf(io);
            if (now - renewed < 60) continue;
            renewed = now;
            self.renewRow(t, owner, now);
        }
        thread.join();
        var out = r.result;
        if (out.failed) |why| out.failed = try a.dupe(u8, why);
        return out;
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
            self.renewRow(r.task, &r.owner, now_sec);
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

test "a run gives back its lock before it shows as ended" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const T = std.testing;
    const io = T.io;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try db_mod.Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    var sched = Scheduler.init(std.heap.smp_allocator);
    defer sched.deinit();
    try sched.attachDb(&conn);
    var flags = [2]std.atomic.Value(u32){ .init(0), .init(0) };
    const t = (try sched.call("slow", "* * * * *", slowTask, &flags)).noOverlap();
    try T.expect(try sched.runNow(io, "slow", 6000));
    while (flags[0].load(.acquire) == 0) sync_mod.sleepMs(1);
    // The database is somebody else's for a moment, just when the task ends
    try conn.begin(true);
    flags[1].store(1, .release);
    while ((try sched.stateOf(a, t)).last == null) sync_mod.sleepMs(1);
    for (0..20) |_| {
        try T.expect((try sched.stateOf(a, t)).running);
        sync_mod.sleepMs(1);
    }
    try conn.commit();
    while ((try sched.stateOf(a, t)).running) sync_mod.sleepMs(1);
    const next = try Scheduler.newOwner(io);
    try T.expect(try sched.lockTask(t, &next, null, 6001));
    sched.unlockTask(t, &next);
    sched.finish(io);
}

test "dailyAt and the check of cron expressions" {
    var sched = Scheduler.init(std.testing.allocator);
    defer sched.deinit();
    const t = (try sched.call("x", "* * * * *", failTask, null)).dailyAt("02:30");
    try std.testing.expectEqualStrings("30 2 * * *", t.cron);
    for ([_][]const u8{ "* * * * *", "*/15 9-17 1,15 * 1-5", "5/15 * * * *", "0\t05 * * 7" }) |ok| try std.testing.expect((CronExpression{ .expr = ok }).valid());
    for ([_][]const u8{ "", "* * * *", "0 * * * * *", "61 * * * *", "* 24 * * *", "x * * * *", "*/0 * * * *", "1,99 * * * *", "+5 * * * *", "1_0 * * * *", "0 0 -1 * *", "5/ * * * *", "5/+1 * * * *", "60/5 * * * *", "0 0 0/5 * *", "1- * * * *", "300 * * * *" }) |bad| try std.testing.expect(!(CronExpression{ .expr = bad }).valid());
}

test "the next time a task is due, as the scheduler itself reads its expression" {
    const T = std.testing;
    const noon: i64 = 1798027230; // Wednesday 2026-12-23 12:00:30
    for ([_]struct { []const u8, i64, ?i64 }{
        .{ "* * * * *", 0, 60 },
        .{ "* * * * *", 59, 60 },
        .{ "* * * * *", 60, 120 },
        .{ "0 12 * * *", noon, noon - 30 + 24 * 3600 },
        .{ "1 12 * * *", noon, noon + 30 },
        .{ "0 3 * * *", noon, 1798081200 },
        .{ "0 3 * * *", 1797994799, 1797994800 },
        .{ "0 0 1 * *", noon, 1798761600 },
        .{ "0 0 29 2 *", noon, 1835395200 }, // 2028
        .{ "0 0 29 2 *", 3981484800, 4233686400 }, // from March 2096: 2100 has none
        .{ "0 0 31 2 *", noon, null },
        .{ "0 0 * * 0", noon, 1798329600 },
        .{ "0 0 * * 7", noon, 1798329600 },
        .{ "0 0 * * 6-7", 1798329599 - 24 * 3600, 1798329600 - 24 * 3600 },
        .{ "0 0 * * 5-7/2", 1798329599 - 24 * 3600, 1798329600 },
        // The first of the month and every Monday; with a star both must hold, as in cron
        .{ "0 0 1 * 1", noon, 1798416000 },
        .{ "0 0 1 * 1", 1798416000 + 86400, 1798761600 },
        .{ "0 0 */2 * 1", noon, 1799625600 },
        .{ "0 0 25 12 */6", noon, 1829692800 },
        .{ "5/15 * * * *", noon, noon - 30 + 5 * 60 },
        .{ "5/15 * * * *", noon + 5 * 60, noon - 30 + 20 * 60 },
        .{ "50/15 * * * *", noon + 50 * 60, noon - 30 + 110 * 60 },
        .{ "not a cron", noon, null },
        .{ "* * * * MON", noon, null },
    }) |c| {
        errdefer std.debug.print("{s} after {d}\n", .{ c[0], c[1] });
        try T.expectEqual(c[2], (CronExpression{ .expr = c[0] }).next(c[1]));
    }
    // The same as asking minute by minute
    for ([_][]const u8{ "*/7 */5 * * *", "30 2 24,25 12 *", "59 23 31 12 *", "0-10/3 0 * * 1,3,7", "5 4 * 1 2" }) |expr| {
        const cron: CronExpression = .{ .expr = expr };
        for ([_]i64{ noon, noon + 11 * 3600 + 59 * 60, noon + 3 * 86400 }) |from| {
            var at = (@divFloor(from, 60) + 1) * 60;
            while (!cron.isDue(CronExpression.fromEpochSec(at))) at += 60;
            try T.expectEqual(at, cron.next(from).?);
        }
    }
    try T.expect((CronExpression{ .expr = "0 0 * * 1-7" }).valid() and !(CronExpression{ .expr = "0 0 * * 8" }).valid());
}

test "a task whose expression is none never keeps the others from running" {
    var sched = Scheduler.init(std.heap.smp_allocator);
    defer sched.deinit();
    var runs: usize = 0;
    _ = try sched.call("odd", "61 * * * *", bumpCounter, &runs);
    _ = try sched.call("even", "* * * * *", bumpCounter, &runs);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try sched.tellBroken(&out.writer);
    try std.testing.expectEqualStrings("warning: the scheduled task \"odd\" doesn't run: \"61 * * * *\" is no cron expression (minute hour day month weekday)\n", out.written());
    try std.testing.expectEqual(@as(usize, 1), try sched.tick(std.testing.io, 6000));
    sched.finish(std.testing.io);
    try std.testing.expectEqual(@as(usize, 1), runs);
    try std.testing.expectEqual(@as(usize, 1), sched.failures.load(.monotonic));
}

test "tasks of one name are two tasks, also with a database" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const io = std.testing.io;
    const T = std.testing;
    var conn = try db_mod.Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    var sched = Scheduler.init(std.heap.smp_allocator);
    defer sched.deinit();
    try sched.attachDb(&conn);
    var runs = [2]usize{ 0, 0 };
    for (&runs) |*n| _ = (try sched.call("clean-up", "* * * * *", bumpCounter, n)).noOverlap();
    try T.expectEqual(@as(usize, 2), try sched.tick(io, 6000));
    sched.finish(io);
    try T.expectEqual(@as(usize, 0), try sched.tick(io, 6000));
    try T.expect(runs[0] == 1 and runs[1] == 1);
    // The first has the row that every version of Lyn knows it by
    try T.expectEqual(1, try conn.execute("UPDATE \"_lyn_schedule\" SET owner = '' WHERE name = 'clean-up'", &.{}));
    try T.expectEqual(1, try conn.execute("UPDATE \"_lyn_schedule\" SET owner = '' WHERE name = 'clean-up' || char(10) || '2'", &.{}));
    // One that runs doesn't lock the other
    const owner = try Scheduler.newOwner(io);
    try T.expect(try sched.lockTask(sched.tasks.items[1], &owner, null, 6060));
    try T.expectEqual(@as(usize, 1), try sched.tick(io, 6060));
    sched.finish(io);
    try T.expect(runs[0] == 2 and runs[1] == 1);
    // Only the run that took a lock gives it back
    sched.releaseRow(sched.tasks.items[1], &try Scheduler.newOwner(io));
    try T.expect(!try sched.lockTask(sched.tasks.items[1], &owner, null, 6060));
    sched.releaseRow(sched.tasks.items[1], &owner);
    try T.expect(try sched.lockTask(sched.tasks.items[1], &owner, null, 6060));
}

const Leaves = struct {
    var conn: *db_mod.Connection = undefined;

    fn open(_: ?*anyopaque) anyerror!void {
        try conn.begin(true);
        _ = try conn.execute("INSERT INTO notes VALUES ('half')", &.{});
    }

    fn mistake(_: ?*anyopaque) anyerror!void {
        _ = try conn.execute("INSERT INTO nowhere VALUES (1)", &.{});
    }
};

test "Run now: once, whatever the minute; what the task said, and nothing it left open stays" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const T = std.testing;
    const io = T.io;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |with_db| {
        var conn = try db_mod.Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
        defer conn.deinit();
        try conn.exec("CREATE TABLE notes (title TEXT)");
        Leaves.conn = &conn;
        var sched = Scheduler.init(std.heap.smp_allocator);
        defer sched.deinit();
        if (with_db) try sched.attachDb(&conn);
        var runs: usize = 0;
        var flags = [2]std.atomic.Value(u32){ .init(0), .init(0) };
        const count = try sched.call("count", "* * * * *", bumpCounter, &runs);
        const slow = (try sched.call("slow", "* * * * *", slowTask, &flags)).noOverlap();
        const broken = try sched.call("broken", "x", failTask, null);
        const owner = try Scheduler.newOwner(io);
        // Due and already run in this minute, or no expression at all: it runs all the same
        const now = running.secondsOf(io);
        flags[1].store(1, .release);
        try T.expectEqual(@as(usize, 2), try sched.tick(io, now));
        sched.finish(io);
        for (0..2) |_| try T.expect((try sched.runOne(a, io, count, &owner, null)).?.failed == null);
        try T.expectEqual(@as(usize, 3), runs);
        try T.expect(count.last_slot < now); // it is not the minute's run
        const said = (try sched.runOne(a, io, broken, &owner, null)).?;
        try T.expectEqualStrings("Broken", said.failed.?);
        try T.expect(said.duration_ms >= 0 and said.duration_ms < 10_000);

        // Not while it runs; and its own scheduler doesn't start it then either
        flags[1].store(0, .release);
        flags[0].store(0, .release);
        const Other = struct {
            fn f(s: *Scheduler, t: *ScheduledTask, o: *const Scheduler.Owner, ok: *bool) void {
                ok.* = (s.runOne(std.heap.smp_allocator, T.io, t, o, null) catch return) != null;
            }
        };
        var ok = false;
        const thread = try std.Thread.spawn(.{}, Other.f, .{ &sched, slow, &owner, &ok });
        while (flags[0].load(.acquire) == 0) sync_mod.sleepMs(1);
        try T.expect(slow.running and slow.going == 1);
        const second = try Scheduler.newOwner(io);
        try T.expect(try sched.runOne(a, io, slow, &second, null) == null);
        try T.expectEqual(@as(usize, 1), try sched.tick(io, now + 60)); // only "count"
        flags[1].store(1, .release);
        thread.join();
        sched.finish(io);
        try T.expect(ok and !slow.running and slow.going == 0);
        try T.expect((try sched.runOne(a, io, slow, &second, null)).?.failed == null);

        const leaves = try sched.call("leaves", "* * * * *", Leaves.open, null);
        try T.expect((try sched.runOne(a, io, leaves, &owner, null)).?.failed == null);
        if (with_db) { // (else nobody knows of this connection)
            var left = try conn.query(T.allocator, "SELECT * FROM notes", &.{});
            defer left.deinit();
            try T.expectEqual(@as(usize, 0), left.rows.items.len);
        }
        const mistake = try sched.call("mistake", "* * * * *", Leaves.mistake, null);
        if (with_db) try T.expectEqualStrings("no such table: nowhere", (try sched.runOne(a, io, mistake, &owner, null)).?.failed.?);
    }
}

test "a task that several runs go on of is running until the last one ended" {
    const io = std.testing.io;
    var sched = Scheduler.init(std.heap.smp_allocator);
    defer sched.deinit();
    var runs: usize = 0;
    const t = try sched.call("often", "* * * * *", bumpCounter, &runs);
    const owner = try Scheduler.newOwner(io);
    try std.testing.expect(try sched.lockTask(t, &owner, 1, 60) and try sched.lockTask(t, &owner, 2, 120));
    try std.testing.expect(!try sched.lockTask(t, &owner, 2, 120));
    sched.unlockTask(t, &owner);
    try std.testing.expect(t.running);
    sched.unlockTask(t, &owner);
    try std.testing.expect(!t.running and t.going == 0 and t.runs == 2);
}

test "Studio's store is told of each run while it goes on, and how it ended" {
    const T = std.testing;
    var tmp = T.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const store: activity.Store = .{ .allocator = std.heap.smp_allocator, .io = T.io, .dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(T.io, ".", a), "studio" }) };
    store.renew();
    running.setActivity(&store);
    defer running.setActivity(null);
    var sched = Scheduler.init(std.heap.smp_allocator);
    defer sched.deinit();
    var flags = [2]std.atomic.Value(u32){ .init(0), .init(0) };
    _ = try sched.call("slow", "* * * * *", slowTask, &flags);
    _ = try sched.call("broken", "* * * * *", failTask, null);
    const keys = try sched.keys(a);
    try T.expectEqual(@as(usize, 2), try sched.tick(T.io, 6000));
    while (flags[0].load(.acquire) == 0) sync_mod.sleepMs(1);
    var known = try store.runs(a);
    try T.expect(known.get(&keys[0]).?.running and known.get(&keys[0]).?.last == null);
    flags[1].store(1, .release);
    sched.finish(T.io);
    known = try store.runs(a);
    const slow = known.get(&keys[0]).?;
    try T.expect(!slow.running and slow.last.?.status == .ran and slow.last.?.@"error" == null and slow.last.?.durationMs.? >= 0);
    try T.expectEqualStrings("Broken", known.get(&keys[1]).?.last.?.@"error".?);
}
