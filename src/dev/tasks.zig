//! Run now of Studio's Schedules page: one scheduled task, once, whatever the time is.
//!
//! The app's server has it done by the app's own program in a process of its own (`schedule:run --studio=<task>:<run>`), as
//! the scheduler's command would: no request and nobody signed in, the same environment and folder; and a task that calls
//! `exit` or crashes doesn't take the server with it. How it ended comes back as one line of JSON. A process that ends
//! without that line can't give anything back, so the lock that it may have in the database is released here, by the name of
//! this run, before the answer goes out. The locks of the system end with the process: no program that a task starts gets
//! a copy of them.
//!
//! An app that makes its server in a `main` of its own (docs/standalone.md) has no such command: there the task runs on a
//! thread of the server.
const std = @import("std");
const builtin = @import("builtin");
const activity = @import("activity.zig");
const schedule = @import("../schedule/schedule.zig");
const db_mod = @import("../db/db.zig");
const running = @import("../core/running.zig");
const sync = @import("../core/sync.zig");
const rpc = @import("../http/rpc.zig");

const Allocator = std.mem.Allocator;
const File = std.Io.File;
const Scheduler = schedule.Scheduler;
const ScheduledTask = schedule.ScheduledTask;

/// What Studio's page is told.
pub const Answer = struct {
    ok: bool,
    status: enum { ran, failed, skipped, running },
    durationMs: ?f64 = null,
    @"error": ?[]const u8 = null,

    pub fn failed(why: []const u8) Answer {
        return .{ .ok = false, .status = .failed, .@"error" = why };
    }
};

const busy: Answer = .{ .ok = false, .status = .skipped, .@"error" = "Not run: it is still running" };
/// The task goes on; how it ends will be in the list of the schedules
const goes_on: Answer = .{ .ok = true, .status = .running };

/// The command's flag, and what starts the line with the answer.
pub const flag = "--studio";
const mark = "lyn-task: ";

/// A task, and the run of it that somebody asked for.
pub const Asked = struct {
    key: activity.Key,
    owner: Scheduler.Owner,

    pub fn parse(text: []const u8) ?Asked {
        var out: Asked = undefined;
        if (text.len != out.key.len + 1 + out.owner.len or text[out.key.len] != ':') return null;
        for (text, 0..) |c, i| if (i != out.key.len and !std.ascii.isHex(c)) return null;
        @memcpy(&out.key, text[0..out.key.len]);
        @memcpy(&out.owner, text[out.key.len + 1 ..]);
        return out;
    }
};

/// The app's program, with what comes before the command.
pub const Program = struct { path: []const u8, args: []const []const u8 = &.{} };

/// The runs that somebody at Studio asked this server for.
pub const Runs = struct {
    allocator: Allocator,
    /// Null: tasks run on a thread of this process
    program: ?Program = null,
    environ: ?*const std.process.Environ.Map = null,
    /// How long the page waits for the end of a task
    wait_ms: u32 = 30_000,
    mu: sync.Mutex = .{},
    all: std.ArrayList(*Run) = .empty,

    const Run = struct {
        of: *const Runs,
        io: std.Io,
        scheduler: *Scheduler,
        task: *ScheduledTask,
        asked: Asked,
        /// Has the text of `answer`
        arena: std.heap.ArenaAllocator,
        answer: Answer = undefined,
        ended: std.atomic.Value(bool) = .init(false),
        /// A page waits for it. Else whoever comes next clears it away
        awaited: bool = true,
        thread: ?std.Thread = null,

        fn go(self: *Run) void {
            self.answer = self.result(self.arena.allocator()) catch .failed("OutOfMemory");
            self.ended.store(true, .release);
        }

        fn result(self: *Run, a: Allocator) Allocator.Error!Answer {
            const s = self.scheduler;
            const p = self.of.program orelse return perform(a, self.io, s, &self.asked);
            const argv = try std.mem.concat(a, []const u8, &.{
                &.{p.path},
                p.args,
                &.{ "schedule:run", try std.fmt.allocPrint(a, flag ++ "={s}:{s}", .{ &self.asked.key, &self.asked.owner }) },
            });
            // Without a database the lock of `noOverlap` is in this process, where the other one doesn't see it
            const here = s.db == null and self.task.without_overlapping;
            if (here and !(s.lockTask(self.task, &self.asked.owner, null, running.secondsOf(self.io)) catch false)) return busy;
            defer if (here) s.unlockTask(self.task, &self.asked.owner);
            // (what it prints goes to the server's log: `takePipe`)
            var child = std.process.spawn(self.io, .{ .exe = .{ .explicit = .{ .dir = .cwd(), .path = p.path } }, .argv = argv, .environ_map = self.of.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit }) catch |err|
                return .failed(try std.fmt.allocPrint(a, "The task's process could not be started: {s}", .{@errorName(err)}));
            const told = self.read(a, child.stdout.?);
            const end = child.wait(self.io) catch null;
            if (told) |answer| return answer;
            s.releaseRow(self.task, &self.asked.owner);
            return .failed(if (end) |term| switch (term) {
                .exited => |code| try std.fmt.allocPrint(a, "The task ended its process (exit code {d})", .{code}),
                .signal => |sig| try std.fmt.allocPrint(a, "The task ended its process (signal {d})", .{@backingInt(sig)}),
                else => activity.died,
            } else activity.died);
        }

        /// The answer of the process, once it has ended. Other lines are what an app printed where they can't be kept apart
        /// from it (Windows).
        fn read(self: *Run, a: Allocator, from: File) ?Answer {
            var buf: [32 * 1024]u8 = undefined;
            var r = from.readerStreaming(self.io, &buf);
            var out: ?Answer = null;
            while (true) {
                const line = r.interface.takeDelimiterInclusive('\n') catch |err| {
                    if (err != error.StreamTooLong) return out;
                    r.interface.tossBuffered();
                    continue;
                };
                if (std.mem.startsWith(u8, line, mark)) {
                    out = std.json.parseFromSliceLeaky(Answer, a, line[mark.len..], .{ .allocate = .alloc_always }) catch out;
                } else std.debug.print("{s}", .{line});
            }
        }
    };

    /// Waits for the tasks that still run.
    pub fn deinit(self: *Runs) void {
        while (self.all.items.len > 0) self.drop(self.all.items[0]);
        self.all.deinit(self.allocator);
    }

    /// Runs the task and waits for its end, but no longer than `wait_ms`: then it goes on by itself. The answer is of `a`.
    pub fn now(self: *Runs, a: Allocator, io: std.Io, s: *Scheduler, t: *ScheduledTask) !Answer {
        const wait_ms = self.wait_ms;
        const r = try self.begin(a, io, s, t) orelse return busy;
        const start = std.Io.Clock.awake.now(io).nanoseconds;
        while (!r.ended.load(.acquire)) {
            if (@divFloor(std.Io.Clock.awake.now(io).nanoseconds - start, std.time.ns_per_ms) >= wait_ms) {
                self.mu.lock();
                defer self.mu.unlock();
                r.awaited = false;
                return goes_on;
            }
            sync.sleepMs(2);
        }
        self.mu.lock();
        defer self.mu.unlock();
        defer self.drop(r);
        var out = r.answer;
        if (out.@"error") |why| out.@"error" = try a.dupe(u8, why);
        return out;
    }

    /// Whether this server waits for a run of the task.
    pub fn isGoing(self: *Runs, t: *const ScheduledTask) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.goingLocked(t);
    }

    fn goingLocked(self: *const Runs, t: *const ScheduledTask) bool {
        for (self.all.items) |r| if (r.task == t and !r.ended.load(.acquire)) return true;
        return false;
    }

    fn begin(self: *Runs, a: Allocator, io: std.Io, s: *Scheduler, t: *ScheduledTask) !?*Run {
        const keys = try s.keys(a);
        const asked: Asked = .{ .key = keys[s.placeOf(t) orelse return error.NoSuchTask], .owner = try Scheduler.newOwner(io) };
        self.mu.lock();
        defer self.mu.unlock();
        var i = self.all.items.len;
        while (i > 0) {
            i -= 1;
            const old = self.all.items[i];
            if (!old.awaited and old.ended.load(.acquire)) self.drop(old);
        }
        if (self.goingLocked(t)) return null;
        try self.all.ensureUnusedCapacity(self.allocator, 1);
        const r = try self.allocator.create(Run);
        errdefer self.allocator.destroy(r);
        r.* = .{ .of = self, .io = io, .scheduler = s, .task = t, .asked = asked, .arena = .init(self.allocator) };
        r.thread = try std.Thread.spawn(.{}, Run.go, .{r});
        self.all.appendAssumeCapacity(r);
        return r;
    }

    /// Forgets a run, after waiting for its thread.
    fn drop(self: *Runs, r: *Run) void {
        for (self.all.items, 0..) |x, i| if (x == r) {
            _ = self.all.swapRemove(i);
            break;
        };
        if (r.thread) |t| t.join();
        r.arena.deinit();
        self.allocator.destroy(r);
    }
};

/// Runs the task that was asked for, unless another Run now of it or, with `noOverlap`, any run of it goes on.
pub fn perform(a: Allocator, io: std.Io, s: *Scheduler, asked: *const Asked) Allocator.Error!Answer {
    const t = for (try s.keys(a), s.tasks.items) |*key, t| {
        if (std.mem.eql(u8, key, &asked.key)) break t;
    } else return .failed("The command schedule:run doesn't know this task: register it in the setup function (\"bootstrap\" in lyn.json), which runs in every process of the app");
    const taken: activity.Store.Turn = if (running.activity()) |store| store.takeTurn(&asked.key) else .{ .mine = null };
    if (taken == .taken) return busy;
    var turn = taken.mine;
    defer if (turn) |f| f.close(io);
    const ended = s.runOne(a, io, t, &asked.owner, &turn) catch |err| return .failed(try a.dupe(u8, db_mod.explain(err)));
    const done = ended orelse return busy;
    return .{
        .ok = done.failed == null,
        .status = if (done.failed == null) .ran else .failed,
        .durationMs = @round(done.duration_ms * 100) / 100,
        .@"error" = done.failed,
    };
}

/// In the task's process, before anything else: keeps the pipe to the server for the answer alone. What the app prints
/// goes to the server's log from then on, and a program that the task starts and leaves behind can't hold up the server,
/// which waits until nobody has the pipe any more.
pub fn takePipe() File {
    if (builtin.os.tag == .windows) return .stdout();
    const c = std.posix.system;
    const own = c.fcntl(std.posix.STDOUT_FILENO, std.posix.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (std.posix.errno(own) != .SUCCESS) return .stdout();
    _ = c.dup2(std.posix.STDERR_FILENO, std.posix.STDOUT_FILENO);
    return .{ .handle = @intCast(own), .flags = .{ .nonblocking = false } };
}

/// Tells the server how it ended.
pub fn report(a: Allocator, io: std.Io, to: File, answer: Answer) !void {
    try to.writeStreamingAll(io, try std.mem.concat(a, u8, &.{ mark, try rpc.encodeValue(a, answer), "\n" }));
}

const T = std.testing;

const Fixture = struct {
    s: Scheduler,
    runs: Runs,
    arena: std.heap.ArenaAllocator,
    /// How often the task began, and whether it may end
    began: std.atomic.Value(u32) = .init(0),
    may_end: std.atomic.Value(u32) = .init(1),

    fn init(f: *Fixture) void {
        const a = std.heap.smp_allocator;
        f.* = .{ .s = .init(a), .runs = .{ .allocator = a }, .arena = .init(T.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.may_end.store(1, .release);
        f.runs.deinit();
        f.s.deinit();
        f.arena.deinit();
    }

    fn slow(raw: ?*anyopaque) anyerror!void {
        const f: *Fixture = @ptrCast(@alignCast(raw.?));
        _ = f.began.fetchAdd(1, .acq_rel);
        while (f.may_end.load(.acquire) == 0) sync.sleepMs(1);
    }

    fn breaks(_: ?*anyopaque) anyerror!void {
        return error.NoPaper;
    }

    fn now(f: *Fixture, t: *ScheduledTask) !Answer {
        return f.runs.now(f.arena.allocator(), T.io, &f.s, t);
    }

    const Other = struct {
        f: *Fixture,
        t: *ScheduledTask,
        answer: Answer = undefined,
        thread: std.Thread = undefined,

        fn start(self: *Other) !void {
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }

        fn run(self: *Other) void {
            self.answer = self.f.runs.now(std.heap.smp_allocator, T.io, &self.f.s, self.t) catch .failed("?");
        }
    };

    /// A program that is a line of the shell, which gets the command's words after it.
    fn shell(f: *Fixture, line: []const u8) !void {
        f.runs.program = .{ .path = "/bin/sh", .args = try f.arena.allocator().dupe([]const u8, &.{ "-c", line, "app" }) };
    }
};

test "Run now on a thread: one run of a task at a time, and others beside it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const slow = try f.s.call("slow", "0 0 31 2 *", Fixture.slow, &f);
    const same = try f.s.call("slow", "0 0 31 2 *", Fixture.slow, &f);
    const breaks = try f.s.call("breaks", "* * * * *", Fixture.breaks, null);
    const ran = try f.now(slow);
    try T.expect(ran.ok and ran.status == .ran and ran.@"error" == null and ran.durationMs.? >= 0);
    const failed = try f.now(breaks);
    try T.expect(!failed.ok and failed.status == .failed and failed.durationMs != null);
    try T.expectEqualStrings("NoPaper", failed.@"error".?);
    try T.expectEqual(@as(usize, 0), f.runs.all.items.len);

    f.may_end.store(0, .release);
    f.began.store(0, .release);
    var other: Fixture.Other = .{ .f = &f, .t = slow };
    try other.start();
    while (f.began.load(.acquire) == 0) sync.sleepMs(1);
    try T.expect(f.runs.isGoing(slow) and !f.runs.isGoing(same));
    const second = try f.now(slow);
    try T.expect(!second.ok and second.status == .skipped and second.durationMs == null);
    try T.expectEqualStrings("Not run: it is still running", second.@"error".?);
    try T.expectEqualStrings("NoPaper", (try f.now(breaks)).@"error".?);

    // A page that waited long enough: the task goes on, and is still there for the next one who asks
    f.runs.wait_ms = 20;
    const late = try f.now(same);
    try T.expect(late.ok and late.status == .running and late.durationMs == null and late.@"error" == null);
    try T.expect(f.runs.isGoing(same));
    try T.expectEqual(.skipped, (try f.now(same)).status);
    f.may_end.store(1, .release);
    other.thread.join();
    try T.expectEqual(.ran, other.answer.status);
    try T.expectEqual(@as(u32, 2), f.began.load(.acquire));
    while (f.runs.isGoing(same)) sync.sleepMs(1);
    f.runs.wait_ms = 30_000;
    try T.expectEqual(.ran, (try f.now(same)).status);
    try T.expectEqual(@as(usize, 0), f.runs.all.items.len); // (cleared away too)
    try T.expectError(error.NoSuchTask, f.runs.now(f.arena.allocator(), T.io, &f.s, @constCast(&ScheduledTask{ .name = "x", .callback = Fixture.breaks })));
}

test "Run now in a process: its answer, or how it ended without one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const t = (try f.s.call("task", "* * * * *", Fixture.breaks, null)).noOverlap();
    const a = f.arena.allocator();
    // It gets the command, the task and a name for this run
    try f.shell("[ \"$1\" = schedule:run ] && echo \"lyn-task: {\\\"ok\\\":true,\\\"status\\\":\\\"ran\\\",\\\"durationMs\\\":1.5,\\\"error\\\":\\\"$2\\\"}\"");
    const first = try f.now(t);
    try T.expect(first.ok and first.status == .ran and first.durationMs.? == 1.5);
    const asked = Asked.parse(first.@"error".?["--studio=".len..]).?;
    try T.expectEqualStrings(&(try f.s.keys(a))[0], &asked.key);
    try T.expect(!std.mem.eql(u8, &asked.owner, &Asked.parse((try f.now(t)).@"error".?["--studio=".len..]).?.owner));

    for ([_][2][]const u8{
        .{ "exit 4", "The task ended its process (exit code 4)" },
        .{ "exit 0", "The task ended its process (exit code 0)" },
        .{ "kill -9 $$", "The task ended its process (signal 9)" },
        .{ "echo 'lyn-task: {\"ok\":'; exit 1", "The task ended its process (exit code 1)" },
        .{ "echo 'lyn-task: {\"ok\":false,\"status\":\"failed\",\"error\":\"NoPaper\"}'; exit 1", "NoPaper" },
        // (more than is read at once, twice)
        .{ "head -c 65536 /dev/zero; echo 'lyn-task: {\"ok\":false,\"status\":\"skipped\",\"error\":\"busy\"}'", "busy" },
    }) |c| {
        try f.shell(c[0]);
        const got = try f.now(t);
        try T.expect(!got.ok);
        try T.expectEqualStrings(c[1], got.@"error".?);
        try T.expect(!t.running and t.going == 0); // the lock that this server held for it is free
    }
    f.runs.program = .{ .path = "/no/such/program" };
    try T.expectEqualStrings("The task's process could not be started: FileNotFound", (try f.now(t)).@"error".?);

    // Without a database the server's own scheduler and Run now keep out of each other's way
    const owner = try Scheduler.newOwner(T.io);
    try T.expect(try f.s.lockTask(t, &owner, null, 60));
    try f.shell("echo started");
    try T.expectEqual(.skipped, (try f.now(t)).status);
    f.s.unlockTask(t, &owner);
}

test "a task whose process goes on for longer than the page waits" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const a = f.arena.allocator();
    const t = (try f.s.call("task", "* * * * *", Fixture.breaks, null)).noOverlap();
    try tmp.dir.writeFile(T.io, .{ .sub_path = "wait", .data = "" });
    try f.shell(try std.fmt.allocPrint(a, "cd '{s}'; while [ -e wait ]; do sleep 0.01; done; echo done >> notes; echo 'lyn-task: {{\"ok\":true,\"status\":\"ran\",\"durationMs\":1}}'", .{try tmp.dir.realPathFileAlloc(T.io, ".", a)}));
    f.runs.wait_ms = 20;
    const late = try f.now(t);
    try T.expect(late.ok and late.status == .running and late.durationMs == null and late.@"error" == null);
    for (0..2) |_| try T.expectEqual(.skipped, (try f.now(t)).status);
    try T.expect(f.runs.isGoing(t) and t.running);
    try T.expectError(error.FileNotFound, tmp.dir.access(T.io, "notes", .{}));
    try tmp.dir.deleteFile(T.io, "wait");
    while (f.runs.isGoing(t)) sync.sleepMs(1);
    try T.expect(!t.running); // the lock that this server held for it
    f.runs.wait_ms = 30_000;
    try T.expectEqual(.ran, (try f.now(t)).status);
    try T.expectEqualStrings("done\ndone\n", try tmp.dir.readFileAlloc(T.io, "notes", a, .limited(100)));
    try T.expectEqual(@as(usize, 0), f.runs.all.items.len);
}

test "a process that crashed gives back its own lock in the database, and nobody else's" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var conn = try db_mod.Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.s.attachDb(&conn);
    const t = (try f.s.call("task", "* * * * *", Fixture.breaks, null)).noOverlap();
    const sec = running.secondsOf(T.io);
    // Somebody else's
    const owner = try Scheduler.newOwner(T.io);
    try T.expect(try f.s.lockTask(t, &owner, null, sec));
    try f.shell("exit 3");
    try T.expectEqual(.failed, (try f.now(t)).status);
    try T.expect(!try f.s.lockTask(t, &try Scheduler.newOwner(T.io), null, sec));
    f.s.unlockTask(t, &owner);
    // Its own: taken here in its name while it runs
    var other: Fixture.Other = .{ .f = &f, .t = t };
    try f.shell("sleep 0.3; kill -9 $$");
    try other.start();
    while (!f.runs.isGoing(t)) sync.sleepMs(1);
    try T.expect(try f.s.lockTask(t, &f.runs.all.items[0].asked.owner, null, sec));
    other.thread.join();
    try T.expectEqualStrings("The task ended its process (signal 9)", other.answer.@"error".?);
    try T.expect(try f.s.lockTask(t, &owner, null, sec));
}

test "a task that another process runs for Studio isn't run twice" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const t = try f.s.call("slow", "* * * * *", Fixture.slow, &f);
    const a = f.arena.allocator();
    var tmp = T.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const store: activity.Store = .{ .allocator = std.heap.smp_allocator, .io = T.io, .dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(T.io, ".", a), "studio" }) };
    store.renew();
    running.setActivity(&store);
    defer running.setActivity(null);
    const key = (try f.s.keys(a))[0];
    const theirs = store.takeTurn(&key).mine.?;
    try T.expectEqual(.skipped, (try f.now(t)).status);
    theirs.close(T.io);
    try T.expectEqual(.ran, (try f.now(t)).status);
    try T.expectEqual(.ran, (try f.now(t)).status);
    try T.expect((try store.runs(a)).get(&key).?.last.?.status == .ran);

    // Whoever sees that it ended can start it again: its turn is over before that. Here noting the end takes a while (but
    // not for ever: on a busy computer this may look too late)
    const slow_disk = try tmp.dir.openFile(T.io, "studio/schedule.lock", .{ .mode = .read_write });
    defer slow_disk.close(T.io);
    const before_the_end = for (0..20) |_| {
        try slow_disk.lock(T.io, .exclusive);
        f.began.store(0, .release);
        var other: Fixture.Other = .{ .f = &f, .t = t };
        try other.start();
        while (f.began.load(.acquire) == 0) sync.sleepMs(1);
        const again = while (true) switch (store.takeTurn(&key)) {
            .mine => |x| break x.?,
            .taken => sync.sleepMs(1),
        };
        const shown = store.runs(a);
        slow_disk.unlock(T.io);
        again.close(T.io);
        other.thread.join();
        try T.expectEqual(.ran, other.answer.status);
        try T.expect(!(try store.runs(a)).get(&key).?.running);
        if ((try shown).get(&key).?.running) break true;
    } else false;
    try T.expect(before_the_end);
    var unknown: Asked = .{ .key = key, .owner = @splat('0') };
    unknown.key[0] = if (key[0] == '0') '1' else '0';
    const got = try perform(a, T.io, &f.s, &unknown);
    try T.expect(got.status == .failed and std.mem.indexOf(u8, got.@"error".?, "doesn't know this task") != null);
}

test "what the command is asked for has one form" {
    const key: activity.Key = @splat('a');
    const owner: Scheduler.Owner = @splat('1');
    const good = key ++ ":" ++ owner;
    try T.expectEqualStrings(&owner, &Asked.parse(good).?.owner);
    for ([_][]const u8{ "", ":", good[1..], good ++ "0", key ++ "-" ++ owner, "../" ++ good[3..], good[0..40] ++ "::" ++ good[42..] }) |bad| try T.expect(Asked.parse(bad) == null);
}
