//! Scheduled Cron Task Runner (`Schedule`) with 5-field cron evaluator, fluent helpers,
//! and atomic `withoutOverlapping` execution locks.
const std = @import("std");

pub const DateTimeParts = struct {
    minute: u8, // 0..59
    hour: u8, // 0..23
    day: u8, // 1..31
    month: u8, // 1..12
    weekday: u8, // 0=Sun..6=Sat
};

pub const CronExpression = struct {
    expr: []const u8,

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

    pub fn init(allocator: std.mem.Allocator) Scheduler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scheduler) void {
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
