//! Background jobs: named queues, priorities, delays, unique keys, retries with backoff, failed jobs, progress.
//! Without a database the jobs are in this process's memory. After `attachDb` the table `_lyn_jobs` is the only place
//! they are in: any number of processes (`lynz queue:work`) take jobs from it, each under a lease that its worker
//! renews while the handler runs, so the job of a worker that died is taken by another one.
const std = @import("std");
const db_mod = @import("../db/db.zig");
const build_options = @import("lyn_build_options");
const sync_mod = @import("../core/sync.zig");
const running = @import("../core/running.zig");
const whence = @import("../core/whence.zig");

pub const JobStatus = enum {
    pending,
    running,
    completed,
    failed,
};

pub const DispatchOptions = struct {
    queue: []const u8 = "default",
    priority: i32 = 0, // higher runs first
    delay_sec: i64 = 0,
    max_attempts: u32 = 3,
    unique_key: ?[]const u8 = null,
    /// The user the job belongs to: with one, only that user may follow its progress.
    owner: ?[]const u8 = null,
};

pub const JobProgress = struct {
    job_id: u64,
    percent: u8 = 0,
    message: []u8,
    status: JobStatus = .pending,
    result_json: ?[]u8 = null,
    updated_at: i64 = 0,

    pub fn deinit(self: *JobProgress, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        if (self.result_json) |r| allocator.free(r);
    }
};

pub const Job = struct {
    id: u64,
    queue: []u8,
    name: []u8,
    payload_json: []u8,
    unique_key: ?[]u8 = null,
    priority: i32 = 0,
    attempts: u32 = 0,
    max_attempts: u32 = 3,
    available_at_sec: i64 = 0,
    reserved_until_sec: i64 = 0,
    status: JobStatus = .pending,
    last_error: ?[]u8 = null,
    owner: ?[]u8 = null,
    created_at_sec: i64 = 0,
    reserved_at_sec: i64 = 0,
    /// Position among completed jobs, 0 until then.
    completed_seq: u64 = 0,

    pub fn deinit(self: *Job, allocator: std.mem.Allocator) void {
        allocator.free(self.queue);
        allocator.free(self.name);
        allocator.free(self.payload_json);
        if (self.unique_key) |u| allocator.free(u);
        if (self.last_error) |e| allocator.free(e);
        if (self.owner) |o| allocator.free(o);
    }
};

pub const JobContext = struct {
    queue_mgr: *Queue,
    job_id: u64,
    payload_json: []const u8,
    /// Freed when the handler returns.
    allocator: std.mem.Allocator,
    /// 1 for the first run of the job, 2 after its first retry...
    attempt: u32 = 1,
    max_attempts: u32 = 1,
    owner: ?[]const u8 = null,
    claim: i64 = 0,

    /// The payload as a struct. Fields that aren't in it need a default.
    pub fn payload(self: *const JobContext, comptime T: type) !T {
        return std.json.parseFromSliceLeaky(T, self.allocator, self.payload_json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    pub fn progress(self: *JobContext, pct: u8, message: []const u8, result_json: ?[]const u8) !void {
        if (self.queue_mgr.db) |conn| {
            const changed = try conn.execute(
                "UPDATE \"_lyn_jobs\" SET progress_pct = ?, progress_msg = ?, result = COALESCE(?, result), updated_at = unixepoch() WHERE id = ? AND claims = ? AND status = 'running'",
                &.{ .{ .int = @min(pct, 100) }, .{ .text = message }, optText(result_json), idParam(self.job_id), .{ .int = self.claim } },
            );
            // Another worker has the job by now: what this one says about it doesn't count
            if (changed == 0) return error.LeaseLost;
            return self.queue_mgr.notifyProgress(self.job_id, pct, message);
        }
        try self.queue_mgr.reportProgress(self.job_id, pct, message, .running, result_json);
    }
};

pub const JobHandlerFn = *const fn (ctx: ?*anyopaque, job_ctx: *JobContext) anyerror!void;
pub const ProgressNotifyFn = *const fn (ctx: ?*anyopaque, job_id: u64, pct: u8, message: []const u8) void;

pub const QueueStats = struct {
    pending: usize = 0,
    delayed: usize = 0,
    running: usize = 0,
    completed: usize = 0,
    failed: usize = 0,
};

pub const FailedJob = struct {
    id: u64,
    queue: []const u8,
    name: []const u8,
    attempts: u32,
    last_error: []const u8,
};

fn optText(t: ?[]const u8) db_mod.Value {
    return if (t) |v| .{ .text = v } else .{ .null_val = {} };
}

/// The id of a job in a statement. One that no row can have is no row's.
fn idParam(id: u64) db_mod.Value {
    return if (std.math.cast(i64, id)) |n| .{ .int = n } else .{ .null_val = {} };
}

/// A number of a row, as near as `N` has it: rows can be written by others too.
fn number(comptime N: type, row: *const db_mod.Row, column: []const u8) N {
    return std.math.lossyCast(N, row.getInt(column) orelse 0);
}

fn percentOf(row: *const db_mod.Row) u8 {
    return @min(100, number(u8, row, "progress_pct"));
}

/// What a page reads of a job that failed. Why is in Studio, in `queue:failed` and in the log.
const failed_msg = "The job failed";

/// A job that a handler of this process is working on now, so that its lease can be renewed.
const Active = struct { id: i64, claim: i64, until_sec: i64 };

/// How a job of this process ended.
const Ended = struct {
    id: i64,
    claim: i64,
    name: []const u8,
    at_sec: i64,
    /// Null when it did its work
    failed: ?struct { why: []const u8, again_at: ?i64 } = null,
    /// A thread is writing it down
    busy: bool = false,

    fn message(self: *const Ended) []const u8 {
        const f = self.failed orelse return "Completed";
        return if (f.again_at != null) "Retrying with backoff" else failed_msg;
    }
};

/// Thread-safe: `mu` guards jobs and progress; handlers and the progress listener run without it held.
pub const Queue = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    db: ?*db_mod.Connection = null,
    next_id: u64 = 1,
    handlers: std.StringHashMapUnmanaged(struct { fn_ptr: JobHandlerFn, ctx: ?*anyopaque }) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    progress_map: std.AutoHashMapUnmanaged(u64, JobProgress) = .empty,
    on_progress: ?ProgressNotifyFn = null,
    on_progress_ctx: ?*anyopaque = null,
    /// Completed jobs kept in memory with their progress; older ones are forgotten. Failed ones stay for `retryFailed`.
    keep_completed: usize = 1000,
    completions: u64 = 0,
    /// How long a worker may be silent before its job is taken by another one. The worker renews it while it runs.
    lease_sec: i64 = 300,
    /// A handler that runs longer than this loses its lease.
    max_runtime_sec: i64 = 3600,
    active: std.ArrayList(Active) = .empty,
    /// How jobs ended that the database hasn't taken yet: a job whose end isn't written down runs again. They are kept, and
    /// the leases of these jobs too, for as long as this queue is there.
    unwritten: std.ArrayList(Ended) = .empty,
    /// How long a worker that is to stop goes on trying to write those down.
    keep_result_sec: i64 = 30,

    pub fn init(allocator: std.mem.Allocator) Queue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Queue) void {
        self.handlers.deinit(self.allocator);
        for (self.jobs.items) |*j| j.deinit(self.allocator);
        self.jobs.deinit(self.allocator);
        var pit = self.progress_map.valueIterator();
        while (pit.next()) |p| p.deinit(self.allocator);
        self.progress_map.deinit(self.allocator);
        self.active.deinit(self.allocator);
        for (self.unwritten.items) |e| self.allocator.free(e.name);
        self.unwritten.deinit(self.allocator);
    }

    const added_columns = [_][2][]const u8{
        .{ "reserved_until", "INTEGER NOT NULL DEFAULT 0" },
        .{ "claims", "INTEGER NOT NULL DEFAULT 0" },
        .{ "owner", "TEXT" },
        .{ "result", "TEXT" },
        .{ "finished_at", "INTEGER NOT NULL DEFAULT 0" },
    };

    /// What Studio shows of a job. (Jobs of an earlier version stay as they are: these say nothing about whether one ran.)
    const later_columns = [_][2][]const u8{
        .{ "created_at", "INTEGER NOT NULL DEFAULT 0" },
        .{ "reserved_at", "INTEGER NOT NULL DEFAULT 0" },
        .{ "reserved_by", "TEXT" },
        .{ "updated_at", "INTEGER NOT NULL DEFAULT 0" },
    };

    /// Keeps the jobs in this database's `_lyn_jobs` table from now on.
    pub fn attachDb(self: *Queue, conn: *db_mod.Connection) !void {
        try conn.begin(true);
        errdefer conn.rollback() catch {};
        try conn.exec(
            "CREATE TABLE IF NOT EXISTS \"_lyn_jobs\" (" ++
                "id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL, name TEXT NOT NULL, " ++
                "payload TEXT NOT NULL, unique_key TEXT, priority INTEGER NOT NULL DEFAULT 0, " ++
                "attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3, " ++
                "status TEXT NOT NULL DEFAULT 'pending', available_at INTEGER NOT NULL DEFAULT 0, " ++
                "last_error TEXT, progress_pct INTEGER NOT NULL DEFAULT 0, progress_msg TEXT NOT NULL DEFAULT '')",
        );
        var cols = try conn.query(self.allocator, "PRAGMA table_info(\"_lyn_jobs\")", &.{});
        defer cols.deinit();
        var old_layout = false;
        inline for (added_columns ++ later_columns, 0..) |c, i| {
            const there = for (cols.rows.items) |*row| {
                if (std.mem.eql(u8, row.getText("name") orelse "", c[0])) break true;
            } else false;
            if (!there) {
                if (i < added_columns.len) old_layout = true;
                try conn.exec("ALTER TABLE \"_lyn_jobs\" ADD COLUMN " ++ c[0] ++ " " ++ c[1]);
            }
        }
        // Up to 0.4 the table was only written: its rows say "pending" whether or not the job ran. Don't run them again
        // on our own judgement; `queue:failed` lists them and `queue:retry <id>` runs one
        if (old_layout) _ = try conn.execute("UPDATE \"_lyn_jobs\" SET status = 'failed', last_error = 'Queued by an older lyn-zig: it may have run already' WHERE status IN ('pending', 'running')", &.{});
        try conn.exec("CREATE UNIQUE INDEX IF NOT EXISTS \"_lyn_jobs_unique\" ON \"_lyn_jobs\" (unique_key) WHERE unique_key IS NOT NULL AND status IN ('pending', 'running')");
        try conn.exec("CREATE INDEX IF NOT EXISTS \"_lyn_jobs_ready\" ON \"_lyn_jobs\" (status, queue, available_at)");
        try conn.commit();
        self.db = conn;
    }

    /// Registers `f` for the jobs called `name`: `fn (job: *lyn.queue.JobContext, args: T) !void`, where `T` is the
    /// struct that the payload is read into, or just `fn (job: *lyn.queue.JobContext) !void`.
    pub fn on(self: *Queue, name: []const u8, comptime f: anytype) !void {
        const types = @typeInfo(@TypeOf(f)).@"fn".param_types;
        const Wrapped = struct {
            fn run(_: ?*anyopaque, job: *JobContext) anyerror!void {
                if (types.len == 1) return f(job);
                return f(job, try job.payload(types[1].?));
            }
        };
        try self.register(name, Wrapped.run, null);
    }

    pub fn register(self: *Queue, name: []const u8, fn_ptr: JobHandlerFn, ctx: ?*anyopaque) !void {
        try self.handlers.put(self.allocator, name, .{ .fn_ptr = fn_ptr, .ctx = ctx });
    }

    pub fn setProgressListener(self: *Queue, fn_ptr: ProgressNotifyFn, ctx: ?*anyopaque) void {
        self.on_progress = fn_ptr;
        self.on_progress_ctx = ctx;
    }

    pub fn dispatch(
        self: *Queue,
        name: []const u8,
        payload_json: []const u8,
        opts: DispatchOptions,
        now_sec: i64,
    ) !u64 {
        if (self.db) |conn| return self.dispatchDb(conn, name, payload_json, opts, now_sec);
        self.mu.lock();
        var locked = true;
        defer if (locked) self.mu.unlock();
        // Deduplicate active jobs sharing the same unique_key
        if (opts.unique_key) |uk| {
            for (self.jobs.items) |j| {
                if (j.status == .pending or j.status == .running) {
                    if (j.unique_key) |existing| {
                        if (std.mem.eql(u8, existing, uk)) return j.id;
                    }
                }
            }
        }

        const id = self.next_id;
        self.next_id += 1;
        {
            var job: Job = .{
                .id = id,
                .queue = &.{},
                .name = &.{},
                .payload_json = &.{},
                .priority = opts.priority,
                .max_attempts = opts.max_attempts,
                .available_at_sec = now_sec +| opts.delay_sec,
                .created_at_sec = now_sec,
            };
            errdefer job.deinit(self.allocator);
            job.queue = try self.allocator.dupe(u8, opts.queue);
            job.name = try self.allocator.dupe(u8, name);
            job.payload_json = try self.allocator.dupe(u8, payload_json);
            if (opts.unique_key) |u| job.unique_key = try self.allocator.dupe(u8, u);
            if (opts.owner) |o| job.owner = try self.allocator.dupe(u8, o);
            try self.jobs.append(self.allocator, job);
        }

        try self.setProgressLocked(id, 0, "Queued", .pending, null);
        self.mu.unlock();
        locked = false;
        self.notifyProgress(id, 0, "Queued");
        return id;
    }

    fn dispatchDb(self: *Queue, conn: *db_mod.Connection, name: []const u8, payload_json: []const u8, opts: DispatchOptions, now_sec: i64) !u64 {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            var res = try conn.query(
                self.allocator,
                "INSERT INTO \"_lyn_jobs\" (queue, name, payload, unique_key, priority, max_attempts, available_at, owner, created_at, updated_at, progress_msg) " ++
                    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?9, ?9, 'Queued') ON CONFLICT DO NOTHING RETURNING id",
                &.{
                    .{ .text = opts.queue },
                    .{ .text = name },
                    .{ .text = payload_json },
                    optText(opts.unique_key),
                    .{ .int = opts.priority },
                    .{ .int = @max(1, opts.max_attempts) },
                    .{ .int = now_sec +| opts.delay_sec },
                    optText(opts.owner),
                    .{ .int = now_sec },
                },
            );
            defer res.deinit();
            if (res.rows.items.len > 0) {
                const id = std.math.cast(u64, res.rows.items[0].getInt("id") orelse -1) orelse return error.SqlStepFailed;
                // Tells the listener once the transaction has committed (right away outside one)
                try conn.afterTransaction(onTransactionEnd, self, id);
                return id;
            }
            // A job with this key is waiting or running
            var dup = try conn.query(self.allocator, "SELECT id FROM \"_lyn_jobs\" WHERE unique_key = ? AND status IN ('pending', 'running')", &.{optText(opts.unique_key)});
            defer dup.deinit();
            if (dup.rows.items.len > 0) return std.math.cast(u64, dup.rows.items[0].getInt("id") orelse -1) orelse error.SqlStepFailed;
            // It ended in between
            if (tries > 10) return error.DatabaseBusy;
        }
    }

    fn pruneCompletedLocked(self: *Queue) void {
        var completed: usize = 0;
        for (self.jobs.items) |j| {
            if (j.status == .completed) completed += 1;
        }
        if (completed <= self.keep_completed) return;
        // A tenth more than needed, so that this isn't done for every job
        const drop_to = self.completions - (self.keep_completed - self.keep_completed / 10);
        var kept: usize = 0;
        for (self.jobs.items) |*j| {
            if (j.status == .completed and j.completed_seq <= drop_to) {
                if (self.progress_map.fetchRemove(j.id)) |kv| {
                    var p = kv.value;
                    p.deinit(self.allocator);
                }
                j.deinit(self.allocator);
                continue;
            }
            self.jobs.items[kept] = j.*;
            kept += 1;
        }
        self.jobs.shrinkRetainingCapacity(kept);
    }

    fn onTransactionEnd(raw: ?*anyopaque, job_id: u64, committed: bool) void {
        const self: *Queue = @ptrCast(@alignCast(raw.?));
        if (committed) self.notifyProgress(job_id, 0, "Queued");
    }

    fn notifyProgress(self: *Queue, job_id: u64, pct: u8, message: []const u8) void {
        if (self.on_progress) |cb| cb(self.on_progress_ctx, job_id, @min(pct, 100), message);
    }

    pub fn reportProgress(
        self: *Queue,
        job_id: u64,
        pct: u8,
        message: []const u8,
        status: JobStatus,
        result_json: ?[]const u8,
    ) !void {
        if (self.db) |conn| {
            _ = try conn.execute("UPDATE \"_lyn_jobs\" SET progress_pct = ?, progress_msg = ?, result = COALESCE(?, result), updated_at = unixepoch() WHERE id = ?", &.{
                .{ .int = @min(pct, 100) }, .{ .text = message }, optText(result_json), idParam(job_id),
            });
        } else {
            self.mu.lock();
            defer self.mu.unlock();
            try self.setProgressLocked(job_id, pct, message, status, result_json);
        }
        self.notifyProgress(job_id, pct, message);
    }

    fn setProgressLocked(
        self: *Queue,
        job_id: u64,
        pct: u8,
        message: []const u8,
        status: JobStatus,
        result_json: ?[]const u8,
    ) !void {
        const clamped = @min(pct, 100);
        if (self.progress_map.getPtr(job_id)) |existing| {
            var old = existing.*;
            existing.* = try newProgress(self.allocator, job_id, clamped, message, status, result_json);
            old.deinit(self.allocator);
        } else {
            var p = try newProgress(self.allocator, job_id, clamped, message, status, result_json);
            errdefer p.deinit(self.allocator);
            try self.progress_map.put(self.allocator, job_id, p);
        }
    }

    fn newProgress(allocator: std.mem.Allocator, job_id: u64, pct: u8, message: []const u8, status: JobStatus, result_json: ?[]const u8) !JobProgress {
        const msg = try allocator.dupe(u8, message);
        errdefer allocator.free(msg);
        const result = if (result_json) |r| try allocator.dupe(u8, r) else null;
        return .{ .job_id = job_id, .percent = pct, .message = msg, .status = status, .result_json = result, .updated_at = if (running.io) |io| running.secondsOf(io) else 0 };
    }

    /// The latest progress. `message` and `result_json` belong to the queue and are freed by the job's next update:
    /// where a worker can be running (any request handler), use `jobProgressAlloc`.
    pub fn jobProgress(self: *Queue, job_id: u64) ?JobProgress {
        if (self.db != null) {
            var p = (self.jobProgressAlloc(self.allocator, job_id) catch return null) orelse return null;
            defer p.deinit(self.allocator);
            self.mu.lock();
            defer self.mu.unlock();
            self.setProgressLocked(job_id, p.percent, p.message, p.status, p.result_json) catch return null;
            return self.progress_map.get(job_id);
        }
        self.mu.lock();
        defer self.mu.unlock();
        return self.progress_map.get(job_id);
    }

    /// A copy of the latest progress. Free it with `progress.deinit(allocator)`.
    pub fn jobProgressAlloc(self: *Queue, allocator: std.mem.Allocator, job_id: u64) !?JobProgress {
        if (self.db) |conn| {
            var res = try conn.query(self.allocator, "SELECT status, progress_pct, progress_msg, result FROM \"_lyn_jobs\" WHERE id = ?", &.{idParam(job_id)});
            defer res.deinit();
            if (res.rows.items.len == 0) return null;
            const row = &res.rows.items[0];
            const status = std.meta.stringToEnum(JobStatus, row.getText("status") orelse "") orelse .pending;
            return try newProgress(allocator, job_id, percentOf(row), row.getText("progress_msg") orelse "", status, row.getText("result"));
        }
        self.mu.lock();
        defer self.mu.unlock();
        const p = self.progress_map.get(job_id) orelse return null;
        return try newProgress(allocator, job_id, p.percent, p.message, p.status, p.result_json);
    }

    fn finishActive(self: *Queue, id: i64, claim: i64) void {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.active.items, 0..) |a, i| if (a.id == id and a.claim == claim) {
            _ = self.active.swapRemove(i);
            return;
        };
    }

    /// Renews the leases of the jobs that this process is working on. `runWorker` calls it.
    pub fn renewLeases(self: *Queue, now_sec: i64) void {
        const conn = self.db orelse return;
        var i: usize = 0;
        while (true) : (i += 1) {
            self.mu.lock();
            const a = if (i < self.active.items.len) self.active.items[i] else {
                self.mu.unlock();
                return;
            };
            self.mu.unlock();
            if (now_sec > a.until_sec) continue;
            _ = conn.execute("UPDATE \"_lyn_jobs\" SET reserved_until = ? WHERE id = ? AND claims = ? AND status = 'running'", &.{
                .{ .int = now_sec + self.lease_sec }, .{ .int = a.id }, .{ .int = a.claim },
            }) catch |err| std.log.warn("queue: the lease of job {d} could not be renewed: {s}", .{ a.id, @errorName(err) });
        }
    }

    fn workNextDb(self: *Queue, conn: *db_mod.Connection, queue_name: []const u8, now_sec: i64) !bool {
        // Jobs of this thread's own open transaction aren't there yet for anybody (B1)
        if (conn.inTransaction()) return false;
        const now: db_mod.Value = .{ .int = now_sec };
        const q: db_mod.Value = .{ .text = queue_name };
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        self.writeEnds(conn);
        // (they are done, whatever the database says)
        const not_done = try std.fmt.allocPrint(a, "(id, claims) NOT IN (VALUES {s})", .{try self.unwrittenIds(a)});
        // The worker died on its last attempt each time: another run would take the next worker down too
        _ = try conn.execute(
            try std.fmt.allocPrint(a, "UPDATE \"_lyn_jobs\" SET status = 'failed', last_error = 'The worker stopped while it ran', progress_msg = '" ++ failed_msg ++ "', finished_at = ? " ++
                "WHERE queue = ? AND status = 'running' AND reserved_until <= ? AND attempts >= max_attempts AND {s}", .{not_done}),
            &.{ now, q, now },
        );
        const worker = try std.fmt.allocPrint(a, "process {d}", .{running.processId()});
        // `claims` goes up with every claim and never back: it tells this worker's hold on the job from any later one
        const res = try conn.query(
            a,
            try std.fmt.allocPrint(a, "UPDATE \"_lyn_jobs\" SET status = 'running', attempts = attempts + 1, claims = claims + 1, reserved_until = ?1, reserved_at = ?3, reserved_by = ?4, updated_at = ?3 WHERE id = (" ++
                "SELECT id FROM \"_lyn_jobs\" WHERE queue = ?2 AND ((status = 'pending' AND available_at <= ?3) OR (status = 'running' AND reserved_until <= ?3 AND {s})) " ++
                "ORDER BY priority DESC, id ASC LIMIT 1) RETURNING id, name, payload, attempts, max_attempts, claims, owner", .{not_done}),
            &.{ .{ .int = now_sec + self.lease_sec }, q, now, .{ .text = worker } },
        );
        if (res.rows.items.len == 0) return false;
        const row = &res.rows.items[0];
        const id = row.getInt("id") orelse return error.SqlStepFailed;
        const claim = row.getInt("claims") orelse 0;
        const attempts = number(u32, row, "attempts");
        const max_attempts = number(u32, row, "max_attempts");
        const name = row.getText("name") orelse "";
        const job_id = number(u64, row, "id");

        self.mu.lock();
        const handler = self.handlers.get(name);
        self.active.append(self.allocator, .{ .id = id, .claim = claim, .until_sec = now_sec +| self.max_runtime_sec }) catch {};
        self.mu.unlock();
        var written = true;
        defer if (written) self.finishActive(id, claim);

        const outcome: anyerror!void = if (handler) |h| blk: {
            var jctx = JobContext{
                .queue_mgr = self,
                .job_id = job_id,
                .payload_json = row.getText("payload") orelse "",
                .allocator = a,
                .attempt = attempts,
                .max_attempts = max_attempts,
                .owner = row.getText("owner"),
                .claim = claim,
            };
            h.fn_ptr(h.ctx, &jctx) catch |err| {
                if (!running.production and !@import("builtin").is_test) std.log.warn("queue: job {d} ({s}) failed: {f}{s}", .{ id, name, db_mod.named(err), whence.note(a, @errorReturnTrace()) });
                break :blk err;
            };
        } else error.NoHandlerRegistered;
        // A transaction that the handler left open would swallow what comes next
        while (conn.inTransaction()) {
            std.log.warn("queue: the handler of \"{s}\" left a transaction open: rolled back", .{name});
            conn.rollback() catch break;
            if (conn.tx_depth == 0 and conn.inTransaction()) conn.exec("ROLLBACK") catch break;
        }

        var ended: Ended = .{ .id = id, .claim = claim, .name = name, .at_sec = if (running.io) |io| running.secondsOf(io) else now_sec };
        if (outcome) |_| {} else |err| {
            const missing = err == error.NoHandlerRegistered and handler == null;
            const again = !missing and attempts < max_attempts;
            const backoff: i64 = @as(i64, 1) << @intCast(@min(attempts, 10));
            ended.failed = .{ .why = if (missing) "No handler registered" else @errorName(err), .again_at = if (again) ended.at_sec + backoff else null };
        }
        self.writeEnd(conn, &ended) catch |err| {
            written = !self.keepEnd(ended);
            std.log.warn("queue: job {d} ({s}) has ended, and that can't be written to the database yet: {f}. {s}", .{ id, name, db_mod.named(err), if (written) "It runs again when its lease is over" else "It is tried again until it can be" });
            return error.ResultNotKept;
        };
        return true;
    }

    /// Writes down how a job ended, unless another worker has the job by now.
    fn writeEnd(self: *Queue, conn: *db_mod.Connection, e: *const Ended) !void {
        // (by its name too: another file can be in the database's place, with a job of its own under this number)
        const whose = " WHERE id = ?1 AND claims = ?2 AND name = ?3 AND status = 'running'";
        const id: db_mod.Value = .{ .int = e.id };
        const claim: db_mod.Value = .{ .int = e.claim };
        const name: db_mod.Value = .{ .text = e.name };
        const at: db_mod.Value = .{ .int = e.at_sec };
        const changed = if (e.failed) |f| try conn.execute(
            "UPDATE \"_lyn_jobs\" SET status = ?4, reserved_until = 0, available_at = ?5, last_error = ?6, finished_at = ?7, progress_pct = 0, progress_msg = ?8, updated_at = ?9" ++ whose,
            &.{ id, claim, name, .{ .text = if (f.again_at != null) "pending" else "failed" }, .{ .int = f.again_at orelse e.at_sec }, .{ .text = f.why }, .{ .int = if (f.again_at != null) 0 else e.at_sec }, .{ .text = e.message() }, at },
        ) else try conn.execute(
            "UPDATE \"_lyn_jobs\" SET status = 'completed', reserved_until = 0, last_error = NULL, finished_at = ?4, updated_at = ?4, progress_pct = 100, progress_msg = 'Completed'" ++ whose,
            &.{ id, claim, name, at },
        );
        if (changed == 0) {
            std.log.warn("queue: job {d} ({s}) ended after its lease had run out and another worker had taken it: the late result doesn't count", .{ e.id, e.name });
            return;
        }
        if (e.failed == null) {
            self.mu.lock();
            self.completions += 1;
            const prune = self.completions % 100 == 1;
            self.mu.unlock();
            if (prune) _ = conn.execute("DELETE FROM \"_lyn_jobs\" WHERE status = 'completed' AND id <= (SELECT id FROM \"_lyn_jobs\" WHERE status = 'completed' ORDER BY id DESC LIMIT 1 OFFSET ?)", &.{.{ .int = std.math.lossyCast(i64, self.keep_completed) }}) catch {};
        }
        self.notifyProgress(@intCast(e.id), if (e.failed == null) 100 else 0, e.message());
    }

    /// Keeps what couldn't be written, and the job's lease with it. False when there is no memory for that.
    fn keepEnd(self: *Queue, e: Ended) bool {
        var mine = e;
        mine.name = self.allocator.dupe(u8, e.name) catch return false;
        self.mu.lock();
        defer self.mu.unlock();
        self.unwritten.append(self.allocator, mine) catch {
            self.allocator.free(mine.name);
            return false;
        };
        for (self.active.items) |*x| if (x.id == e.id and x.claim == e.claim) {
            x.until_sec = std.math.maxInt(i64);
        };
        return true;
    }

    /// Tries once more to write down what couldn't be.
    fn writeEnds(self: *Queue, conn: *db_mod.Connection) void {
        var i: usize = 0;
        while (true) {
            self.mu.lock();
            while (i < self.unwritten.items.len and self.unwritten.items[i].busy) i += 1;
            if (i >= self.unwritten.items.len) return self.mu.unlock();
            self.unwritten.items[i].busy = true;
            const e = self.unwritten.items[i];
            self.mu.unlock();

            const done = if (self.writeEnd(conn, &e)) |_| true else |_| false;
            if (done) std.log.info("queue: how job {d} ({s}) ended is written down now", .{ e.id, e.name });
            self.mu.lock();
            // (others may have gone in the meantime)
            for (self.unwritten.items, 0..) |*x, n| if (x.id == e.id and x.claim == e.claim) {
                i = n;
                if (done) _ = self.unwritten.orderedRemove(n) else {
                    x.busy = false;
                    i += 1;
                }
                break;
            };
            self.mu.unlock();
            if (done) {
                self.allocator.free(e.name);
                self.finishActive(e.id, e.claim);
            }
        }
    }

    /// `(id, claim), ...` of the jobs whose end isn't written down, for a statement; `(0, 0)` for none.
    fn unwrittenIds(self: *Queue, a: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "(0, 0)");
        self.mu.lock();
        defer self.mu.unlock();
        for (self.unwritten.items) |e| try out.print(a, ", ({d}, {d})", .{ e.id, e.claim });
        return out.items;
    }

    /// Before a worker stops: waits until the database has taken how its jobs ended, for `keep_result_sec`.
    fn settle(self: *Queue, io: std.Io) error{ResultNotKept}!void {
        const conn = self.db orelse return;
        const from = std.Io.Clock.awake.now(io).nanoseconds;
        while (true) {
            self.writeEnds(conn);
            {
                self.mu.lock();
                defer self.mu.unlock();
                if (self.unwritten.items.len == 0) return;
                if (std.Io.Clock.awake.now(io).nanoseconds - from >= self.keep_result_sec * std.time.ns_per_s) {
                    for (self.unwritten.items) |e| std.log.warn("queue: job {d} ({s}) has ended, and that couldn't be written to the database. It runs again when its lease is over", .{ e.id, e.name });
                    return error.ResultNotKept;
                }
            }
            sync_mod.sleepMs(100);
        }
    }

    pub const WorkerOptions = struct {
        /// In this order: a job of the second queue runs when the first one is empty.
        queues: []const []const u8 = &.{"default"},
        stop_when_empty: bool = false,
        /// How often to look for a job when there is none.
        poll_ms: u32 = 500,
        /// Jobs at the same time, each in its own thread.
        threads: u16 = 1,
        /// Set it to true to end the worker after the jobs it is running.
        stop: ?*std.atomic.Value(bool) = null,
    };

    const WorkerState = struct {
        queue: *Queue,
        io: std.Io,
        opts: *const WorkerOptions,
        done: std.atomic.Value(usize) = .init(0),
        ran: std.atomic.Value(usize) = .init(0),
        /// With `stop_when_empty`: what kept a thread from knowing whether a queue is empty, or from keeping a result
        trouble: std.atomic.Value(u16) = .init(0),

        fn stopping(self: *const WorkerState) bool {
            return if (self.opts.stop) |s| s.load(.acquire) else false;
        }

        fn work(self: *WorkerState) void {
            defer _ = self.done.fetchAdd(1, .acq_rel);
            while (!self.stopping()) {
                var did = false;
                for (self.opts.queues) |name| {
                    did = self.queue.workNext(name, running.secondsOf(self.io)) catch |err| blk: {
                        if (err == error.ResultNotKept) {
                            if (!self.opts.stop_when_empty) break :blk true;
                            self.queue.settle(self.io) catch {
                                self.trouble.store(@intFromError(err), .monotonic);
                                return;
                            };
                            break :blk true;
                        }
                        self.trouble.store(@intFromError(err), .monotonic);
                        std.log.warn("queue: looking for a job failed: {f}", .{db_mod.named(err)});
                        break :blk false;
                    };
                    if (did) break;
                }
                if (did) {
                    _ = self.ran.fetchAdd(1, .monotonic);
                    continue;
                }
                if (self.opts.stop_when_empty) return;
                sync_mod.sleepMs(self.opts.poll_ms);
            }
        }
    };

    /// Runs jobs until told to stop, or until there are none with `stop_when_empty`. Returns how many it ran. An error with
    /// `stop_when_empty` when the database couldn't be asked, or couldn't be told how a job ended.
    pub fn runWorker(self: *Queue, io: std.Io, opts: WorkerOptions) !usize {
        var st = WorkerState{ .queue = self, .io = io, .opts = &opts };
        const n = @max(1, opts.threads);
        const threads = try self.allocator.alloc(std.Thread, n);
        defer self.allocator.free(threads);
        var started: usize = 0;
        for (threads) |*t| {
            t.* = std.Thread.spawn(.{}, WorkerState.work, .{&st}) catch |err| if (started == 0) return err else break;
            started += 1;
        }
        // This thread keeps the leases
        const every: i64 = @max(1, @divTrunc(self.lease_sec, 3));
        var renewed = running.secondsOf(io);
        while (st.done.load(.acquire) < started) {
            sync_mod.sleepMs(20);
            const now = running.secondsOf(io);
            if (now - renewed >= every) {
                renewed = now;
                self.renewLeases(now);
            }
        }
        for (threads[0..started]) |t| t.join();
        const trouble = st.trouble.load(.monotonic);
        if (trouble != @intFromError(error.ResultNotKept)) self.settle(io) catch |err| if (opts.stop_when_empty) return err;
        if (opts.stop_when_empty and trouble != 0) return @errorCast(@errorFromInt(trouble));
        return st.ran.load(.monotonic);
    }

    /// Claims and executes the highest-priority ready job in `queue_name`. The handler runs without the lock.
    pub fn workNext(self: *Queue, queue_name: []const u8, now_sec: i64) !bool {
        if (self.db) |conn| return self.workNextDb(conn, queue_name, now_sec);
        self.mu.lock();
        var locked = true;
        defer if (locked) self.mu.unlock();
        var best_idx: ?usize = null;
        for (self.jobs.items, 0..) |j, idx| {
            if (!std.mem.eql(u8, j.queue, queue_name)) continue;
            const ready_pending = j.status == .pending and j.available_at_sec <= now_sec;
            const expired_lease = j.status == .running and j.reserved_until_sec > 0 and j.reserved_until_sec <= now_sec;
            if (!ready_pending and !expired_lease) continue;
            if (best_idx == null or j.priority > self.jobs.items[best_idx.?].priority) {
                best_idx = idx;
            }
        }

        const idx = best_idx orelse return false;
        const job = &self.jobs.items[idx];
        job.status = .running;
        job.attempts += 1;
        job.reserved_at_sec = now_sec;
        job.reserved_until_sec = now_sec +| self.max_runtime_sec; // a thread of this process has it, or nobody

        const job_id = job.id;
        const handler = self.handlers.get(job.name) orelse {
            job.status = .failed;
            if (job.last_error) |e| self.allocator.free(e);
            job.last_error = try self.allocator.dupe(u8, "No handler registered");
            self.mu.unlock();
            locked = false;
            try self.reportProgress(job_id, 0, failed_msg, .failed, null);
            return true;
        };

        // The jobs array can grow while the handler runs: work on a copy of the payload, find the job again after
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const payload = try arena_state.allocator().dupe(u8, job.payload_json);
        const attempts = job.attempts;
        const max_attempts = job.max_attempts;
        const owner = if (job.owner) |o| try arena_state.allocator().dupe(u8, o) else null;
        self.mu.unlock();
        locked = false;

        var jctx = JobContext{
            .queue_mgr = self,
            .job_id = job_id,
            .payload_json = payload,
            .allocator = arena_state.allocator(),
            .attempt = attempts,
            .max_attempts = max_attempts,
            .owner = owner,
        };
        const outcome = handler.fn_ptr(handler.ctx, &jctx);

        self.mu.lock();
        const j = self.findLocked(job_id) orelse {
            self.mu.unlock();
            return true;
        };
        if (outcome) |_| {
            j.status = .completed;
            j.reserved_until_sec = 0;
            self.completions += 1;
            j.completed_seq = self.completions;
            self.pruneCompletedLocked();
            self.mu.unlock();
            if (self.keep_completed > 0) try self.reportProgress(job_id, 100, "Completed", .completed, null);
        } else |err| {
            if (j.last_error) |e| self.allocator.free(e);
            j.last_error = self.allocator.dupe(u8, @errorName(err)) catch null;
            if (j.attempts < j.max_attempts) {
                // Exponential backoff: 2^attempts seconds
                const backoff: i64 = @as(i64, 1) << @intCast(@min(j.attempts, 10));
                j.status = .pending;
                j.available_at_sec = now_sec + backoff;
                j.reserved_until_sec = 0;
                self.mu.unlock();
                try self.reportProgress(job_id, 0, "Retrying with backoff", .pending, null);
            } else {
                j.status = .failed;
                self.mu.unlock();
                try self.reportProgress(job_id, 0, failed_msg, .failed, null);
            }
        }
        return true;
    }

    /// A copy of the job's `owner`; null when it has none.
    pub fn ownerOf(self: *Queue, allocator: std.mem.Allocator, job_id: u64) !?[]u8 {
        if (self.db) |conn| {
            var res = try conn.query(self.allocator, "SELECT owner FROM \"_lyn_jobs\" WHERE id = ?", &.{idParam(job_id)});
            defer res.deinit();
            if (res.rows.items.len == 0) return null;
            return try allocator.dupe(u8, res.rows.items[0].getText("owner") orelse return null);
        }
        self.mu.lock();
        defer self.mu.unlock();
        const j = self.findLocked(job_id) orelse return null;
        return try allocator.dupe(u8, j.owner orelse return null);
    }

    fn findLocked(self: *Queue, job_id: u64) ?*Job {
        for (self.jobs.items) |*j| if (j.id == job_id) return j;
        return null;
    }

    /// Failed jobs run again, from their first attempt: one of them, or all. 0 also when the database can't be reached:
    /// `runAgain` says so.
    pub fn retryFailed(self: *Queue, job_id: ?u64, now_sec: i64) usize {
        return self.runAgain(job_id, now_sec) catch 0;
    }

    /// `retryFailed` with the database's error.
    pub fn runAgain(self: *Queue, job_id: ?u64, now_sec: i64) !usize {
        if (self.db) |conn| {
            // OR IGNORE: a job with the same unique key was queued since, so this one stays as it is
            const base = "UPDATE OR IGNORE \"_lyn_jobs\" SET status = 'pending', attempts = 0, available_at = ?, finished_at = 0, progress_pct = 0, progress_msg = 'Queued' WHERE status = 'failed'";
            return @intCast(if (job_id) |id|
                try conn.execute(base ++ " AND id = ?", &.{ .{ .int = now_sec }, idParam(id) })
            else
                try conn.execute(base, &.{.{ .int = now_sec }}));
        }
        self.mu.lock();
        defer self.mu.unlock();
        var count: usize = 0;
        for (self.jobs.items) |*j| {
            if (j.status != .failed) continue;
            if (job_id != null and j.id != job_id.?) continue;
            j.status = .pending;
            j.attempts = 0;
            j.available_at_sec = now_sec;
            count += 1;
        }
        return count;
    }

    pub const ListedJob = struct {
        id: u64,
        queue: []const u8,
        name: []const u8,
        status: JobStatus,
        priority: i32,
        attempts: u32,
        max_attempts: u32,
        available_at: i64,
        created_at: i64,
        reserved_at: ?i64,
        reserved_by: ?[]const u8,
        unique_key: ?[]const u8,
        payload_json: []const u8,
        last_error: []const u8,
        percent: u8,
        message: []const u8,
        result_json: ?[]const u8,
        updated_at: i64,
    };

    /// Which jobs to list: all, those that wait or run, those that failed, or those that a worker has said something about
    /// (the last it was about first).
    pub const Which = enum { any, waiting, failed, progress };

    /// The newest jobs of any status. Use an arena: the strings are copies.
    pub fn recentJobs(self: *Queue, arena: std.mem.Allocator, limit: usize) ![]ListedJob {
        return self.listJobs(arena, .any, limit);
    }

    pub fn listJobs(self: *Queue, arena: std.mem.Allocator, which: Which, limit: usize) ![]ListedJob {
        var out: std.ArrayList(ListedJob) = .empty;
        if (self.db) |conn| {
            const from = "SELECT * FROM \"_lyn_jobs\" ";
            const args: []const db_mod.Value = &.{.{ .int = std.math.lossyCast(i64, limit) }};
            const res = try switch (which) {
                .any => conn.query(arena, from ++ "ORDER BY id DESC LIMIT ?", args),
                .waiting => conn.query(arena, from ++ "WHERE status IN ('pending', 'running') ORDER BY id DESC LIMIT ?", args),
                .failed => conn.query(arena, from ++ "WHERE status = 'failed' ORDER BY id DESC LIMIT ?", args),
                .progress => conn.query(arena, from ++ "WHERE status <> 'pending' OR attempts > 0 ORDER BY updated_at DESC, id DESC LIMIT ?", args),
            };
            for (res.rows.items) |*r| {
                const reserved = r.getInt("reserved_at") orelse 0;
                const is_running = std.mem.eql(u8, r.getText("status") orelse "", "running");
                try out.append(arena, .{
                    .id = number(u64, r, "id"),
                    .queue = r.getText("queue") orelse "",
                    .name = r.getText("name") orelse "",
                    .status = std.meta.stringToEnum(JobStatus, r.getText("status") orelse "") orelse .failed,
                    .priority = number(i32, r, "priority"),
                    .attempts = number(u32, r, "attempts"),
                    .max_attempts = number(u32, r, "max_attempts"),
                    .available_at = r.getInt("available_at") orelse 0,
                    .created_at = r.getInt("created_at") orelse 0,
                    .reserved_at = if (is_running and reserved > 0) reserved else null,
                    .reserved_by = if (is_running) r.getText("reserved_by") else null,
                    .unique_key = r.getText("unique_key"),
                    .payload_json = r.getText("payload") orelse "",
                    .last_error = r.getText("last_error") orelse "",
                    .percent = percentOf(r),
                    .message = r.getText("progress_msg") orelse "",
                    .result_json = r.getText("result"),
                    .updated_at = r.getInt("updated_at") orelse 0,
                });
            }
            return out.items;
        }
        self.mu.lock();
        defer self.mu.unlock();
        var i = self.jobs.items.len;
        while (i > 0 and (out.items.len < limit or which == .progress)) {
            i -= 1;
            const j = &self.jobs.items[i];
            switch (which) {
                .any => {},
                .waiting => if (j.status != .pending and j.status != .running) continue,
                .failed => if (j.status != .failed) continue,
                .progress => if (j.status == .pending and j.attempts == 0) continue,
            }
            const p = self.progress_map.get(j.id);
            try out.append(arena, .{
                .id = j.id,
                .queue = try arena.dupe(u8, j.queue),
                .name = try arena.dupe(u8, j.name),
                .status = j.status,
                .priority = j.priority,
                .attempts = j.attempts,
                .max_attempts = j.max_attempts,
                .available_at = j.available_at_sec,
                .created_at = j.created_at_sec,
                .reserved_at = if (j.status == .running) j.reserved_at_sec else null,
                .reserved_by = if (j.status == .running) "this process" else null,
                .unique_key = if (j.unique_key) |k| try arena.dupe(u8, k) else null,
                .payload_json = try arena.dupe(u8, j.payload_json),
                .last_error = try arena.dupe(u8, j.last_error orelse ""),
                .percent = if (p) |x| x.percent else 0,
                .message = if (p) |x| try arena.dupe(u8, x.message) else "",
                .result_json = if (p) |x| (if (x.result_json) |t| try arena.dupe(u8, t) else null) else null,
                .updated_at = if (p) |x| x.updated_at else j.created_at_sec,
            });
        }
        if (which == .progress) {
            std.mem.sort(ListedJob, out.items, {}, struct {
                fn f(_: void, x: ListedJob, y: ListedJob) bool {
                    return if (x.updated_at != y.updated_at) x.updated_at > y.updated_at else x.id > y.id;
                }
            }.f);
            out.shrinkRetainingCapacity(@min(out.items.len, limit));
        }
        return out.items;
    }

    pub const QueueCount = struct { name: []const u8, jobs: usize };

    /// How many jobs wait or run in each queue that has any, by name.
    pub fn queueCounts(self: *Queue, arena: std.mem.Allocator) ![]QueueCount {
        var out: std.ArrayList(QueueCount) = .empty;
        if (self.db) |conn| {
            const res = try conn.query(arena, "SELECT queue, COUNT(*) AS n FROM \"_lyn_jobs\" WHERE status IN ('pending', 'running') GROUP BY queue ORDER BY queue", &.{});
            for (res.rows.items) |*r| try out.append(arena, .{ .name = r.getText("queue") orelse "", .jobs = number(usize, r, "n") });
            return out.items;
        }
        self.mu.lock();
        defer self.mu.unlock();
        for (self.jobs.items) |j| {
            if (j.status != .pending and j.status != .running) continue;
            for (out.items) |*c| {
                if (std.mem.eql(u8, c.name, j.queue)) {
                    c.jobs += 1;
                    break;
                }
            } else try out.append(arena, .{ .name = try arena.dupe(u8, j.queue), .jobs = 1 });
        }
        std.mem.sort(QueueCount, out.items, {}, struct {
            fn f(_: void, x: QueueCount, y: QueueCount) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.f);
        return out.items;
    }

    /// The failed jobs, newest first. Use an arena: the strings are copies.
    pub fn failedJobs(self: *Queue, arena: std.mem.Allocator, limit: usize) ![]FailedJob {
        var out: std.ArrayList(FailedJob) = .empty;
        if (self.db) |conn| {
            const res = try conn.query(arena, "SELECT id, queue, name, attempts, COALESCE(last_error, '') AS e FROM \"_lyn_jobs\" WHERE status = 'failed' ORDER BY id DESC LIMIT ?", &.{.{ .int = std.math.lossyCast(i64, limit) }});
            for (res.rows.items) |*r| try out.append(arena, .{
                .id = number(u64, r, "id"),
                .queue = r.getText("queue") orelse "",
                .name = r.getText("name") orelse "",
                .attempts = number(u32, r, "attempts"),
                .last_error = r.getText("e") orelse "",
            });
            return out.items;
        }
        self.mu.lock();
        defer self.mu.unlock();
        var i = self.jobs.items.len;
        while (i > 0 and out.items.len < limit) {
            i -= 1;
            const j = &self.jobs.items[i];
            if (j.status != .failed) continue;
            try out.append(arena, .{ .id = j.id, .queue = try arena.dupe(u8, j.queue), .name = try arena.dupe(u8, j.name), .attempts = j.attempts, .last_error = try arena.dupe(u8, j.last_error orelse "") });
        }
        return out.items;
    }

    /// Deletes failed jobs: one of them, or all.
    pub fn forgetFailed(self: *Queue, job_id: ?u64) !usize {
        if (self.db) |conn| {
            const base = "DELETE FROM \"_lyn_jobs\" WHERE status = 'failed'";
            return @intCast(if (job_id) |id| try conn.execute(base ++ " AND id = ?", &.{idParam(id)}) else try conn.execute(base, &.{}));
        }
        self.mu.lock();
        defer self.mu.unlock();
        var kept: usize = 0;
        const before = self.jobs.items.len;
        for (self.jobs.items) |*j| {
            if (j.status == .failed and (job_id == null or job_id.? == j.id)) {
                if (self.progress_map.fetchRemove(j.id)) |kv| {
                    var p = kv.value;
                    p.deinit(self.allocator);
                }
                j.deinit(self.allocator);
                continue;
            }
            self.jobs.items[kept] = j.*;
            kept += 1;
        }
        self.jobs.shrinkRetainingCapacity(kept);
        return before - kept;
    }

    pub fn stats(self: *Queue, now_sec: i64) QueueStats {
        return self.statsOf(null, now_sec);
    }

    /// The counts of one queue, or of all of them. Zeros also when the database can't be reached: `countsOf` says so.
    pub fn statsOf(self: *Queue, queue_name: ?[]const u8, now_sec: i64) QueueStats {
        return self.countsOf(queue_name, now_sec) catch .{};
    }

    /// `statsOf` with the database's error.
    pub fn countsOf(self: *Queue, queue_name: ?[]const u8, now_sec: i64) !QueueStats {
        if (self.db) |conn| {
            var out = QueueStats{};
            var res = try conn.query(self.allocator, "SELECT status, available_at > ? AS later, COUNT(*) AS n FROM \"_lyn_jobs\" WHERE ? IS NULL OR queue = ? GROUP BY 1, 2", &.{ .{ .int = now_sec }, optText(queue_name), optText(queue_name) });
            defer res.deinit();
            for (res.rows.items) |*r| {
                const n = number(usize, r, "n");
                switch (std.meta.stringToEnum(JobStatus, r.getText("status") orelse "") orelse continue) {
                    .pending => if ((r.getInt("later") orelse 0) != 0) {
                        out.delayed += n;
                    } else {
                        out.pending += n;
                    },
                    .running => out.running += n,
                    .completed => out.completed += n,
                    .failed => out.failed += n,
                }
            }
            return out;
        }
        self.mu.lock();
        defer self.mu.unlock();
        var st = QueueStats{};
        for (self.jobs.items) |j| {
            if (queue_name) |qn| if (!std.mem.eql(u8, qn, j.queue)) continue;
            switch (j.status) {
                .pending => if (j.available_at_sec > now_sec) {
                    st.delayed += 1;
                } else {
                    st.pending += 1;
                },
                .running => st.running += 1,
                .completed => st.completed += 1,
                .failed => st.failed += 1,
            }
        }
        return st;
    }
};

// ---------------------------------------------------------------------------------------------------------------------
// The running app's queue, for the functions of .lynz files

/// Queues a job in the running app: `const job = try lyn.queue.dispatch(a, "send_report", .{ .week = 51 }, .{});`. The
/// result is the job's reference: its number with a signature. Give it to the browser to follow the job with
/// `lyn.liveJob(job)`; without the signature nobody can read another job's progress by counting.
pub fn dispatch(allocator: std.mem.Allocator, name: []const u8, payload: anytype, opts: DispatchOptions) ![]u8 {
    const q = running.queue() orelse return error.NoQueue;
    const json = if (@TypeOf(payload) == void) try allocator.dupe(u8, "{}") else try std.json.Stringify.valueAlloc(allocator, payload, .{});
    defer allocator.free(json);
    return jobRef(allocator, try q.dispatch(name, json, opts, running.nowSec()));
}

const ref_domain = "lyn.job.v1";

pub fn jobRef(allocator: std.mem.Allocator, job_id: u64) ![]u8 {
    if (running.secret.len == 0) return error.NoSecret;
    var mac: [32]u8 = undefined;
    refMac(&mac, job_id);
    return std.fmt.allocPrint(allocator, "{d}-{s}", .{ job_id, std.fmt.bytesToHex(mac[0..16].*, .lower) });
}

fn refMac(out: *[32]u8, job_id: u64) void {
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, ref_domain ++ ":{d}", .{job_id}) catch unreachable;
    Hmac.create(out, text, running.secret);
}

/// The job of a reference made by `dispatch` or `jobRef`; null when it was changed or made up.
pub fn jobOfRef(ref: []const u8) ?u64 {
    if (running.secret.len == 0) return null;
    const dash = std.mem.indexOfScalar(u8, ref, '-') orelse return null;
    if (dash == 0 or dash > 19 or ref.len != dash + 33) return null;
    const id = std.fmt.parseInt(u64, ref[0..dash], 10) catch return null;
    var given: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&given, ref[dash + 1 ..]) catch return null;
    var mac: [32]u8 = undefined;
    refMac(&mac, id);
    return if (std.crypto.timing_safe.eql([16]u8, given, mac[0..16].*)) id else null;
}

/// What a page shows of a job.
pub const JobView = struct {
    status: JobStatus = .pending,
    percent: u8 = 0,
    message: []const u8 = "",
    /// What the handler gave `progress` as its result, as JSON text ("" without one).
    result: []const u8 = "",
    /// False for a job that is gone, or isn't this user's.
    found: bool = true,
};

/// The progress of the job of `ref`, for `user_id` (the signed-in user, if any). Null when the reference is wrong, the
/// job is gone, or it belongs to another user.
pub fn view(allocator: std.mem.Allocator, ref: []const u8, user_id: ?[]const u8) !?JobView {
    const q = running.queue() orelse return null;
    const id = jobOfRef(ref) orelse return null;
    if (try q.ownerOf(allocator, id)) |owner| {
        defer allocator.free(owner);
        if (!std.mem.eql(u8, owner, user_id orelse return null)) return null;
    }
    const p = (try q.jobProgressAlloc(allocator, id)) orelse return null;
    return .{ .status = p.status, .percent = p.percent, .message = p.message, .result = p.result_json orelse "" };
}

fn exportCsvJob(_: ?*anyopaque, jctx: *JobContext) anyerror!void {
    try jctx.progress(50, "Exporting rows...", null);
    try jctx.progress(100, "Done", "{\"rows\":12}");
}

fn failingJob(_: ?*anyopaque, _: *JobContext) anyerror!void {
    return error.SimulatedFailure;
}

test "queue priority, deduplication, live progress, exponential backoff, and dead-letter retry" {
    const allocator = std.testing.allocator;
    var q = Queue.init(allocator);
    defer q.deinit();

    try q.register("export_csv", exportCsvJob, null);
    try q.register("boom", failingJob, null);

    const id1 = try q.dispatch("export_csv", "{}", .{ .unique_key = "exp:1", .priority = 10 }, 1000);
    const dup = try q.dispatch("export_csv", "{}", .{ .unique_key = "exp:1", .priority = 10 }, 1000);
    try std.testing.expectEqual(id1, dup);

    try std.testing.expect(try q.workNext("default", 1000));
    try std.testing.expectEqual(@as(u8, 100), q.jobProgress(id1).?.percent);

    const fid = try q.dispatch("boom", "{}", .{ .max_attempts = 2 }, 1000);
    try std.testing.expect(try q.workNext("default", 1000)); // attempt 1 -> backoff 2s
    try std.testing.expectEqual(@as(usize, 1), q.stats(1001).delayed);
    try std.testing.expect(try q.workNext("default", 1005)); // attempt 2 -> dead-lettered
    try std.testing.expectEqual(@as(usize, 1), q.stats(1005).failed);
    try std.testing.expectEqual(@as(usize, 1), q.retryFailed(fid, 1010));
    try std.testing.expectEqual(@as(usize, 1), q.stats(1010).pending);
}

test "a job dispatched inside a transaction runs only after COMMIT and is dropped on ROLLBACK (B1)" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    var q = Queue.init(allocator);
    defer q.deinit();
    try q.attachDb(&conn);
    try q.register("export_csv", exportCsvJob, null);

    try conn.begin(false);
    _ = try q.dispatch("export_csv", "{}", .{}, 1000);
    try std.testing.expect(!try q.workNext("default", 1000)); // held until COMMIT
    try conn.rollback();
    try std.testing.expect(!try q.workNext("default", 1000)); // rolled back: gone
    try std.testing.expectEqual(@as(usize, 0), q.jobs.items.len);

    try conn.begin(false);
    _ = try q.dispatch("export_csv", "{}", .{}, 1000);
    try conn.commit();
    try std.testing.expect(try q.workNext("default", 1000));
}

fn chattyJob(_: ?*anyopaque, jctx: *JobContext) anyerror!void {
    var buf: [64]u8 = undefined;
    for (0..3000) |i| try jctx.progress(50, try std.fmt.bufPrint(&buf, "Exporting row {d} of many, please wait", .{i}), "{\"rows\":12}");
}

fn runOne(q: *Queue) void {
    _ = q.workNext("default", 1000) catch {};
}

test "progress can be read while the job reports it (H-47)" {
    const allocator = std.testing.allocator;
    var q = Queue.init(allocator);
    defer q.deinit();
    try q.register("chatty", chattyJob, null);
    const id = try q.dispatch("chatty", "{}", .{}, 1000);
    const thread = try std.Thread.spawn(.{}, runOne, .{&q});
    defer thread.join();
    while (true) {
        var p = (try q.jobProgressAlloc(allocator, id)).?;
        defer p.deinit(allocator);
        try std.testing.expect(std.mem.startsWith(u8, p.message, "Exporting row") or std.mem.eql(u8, p.message, "Queued") or std.mem.eql(u8, p.message, "Completed"));
        if (p.status == .completed) break;
    }
}

test "completed jobs are forgotten after a while (H-36)" {
    const allocator = std.testing.allocator;
    var q = Queue.init(allocator);
    defer q.deinit();
    q.keep_completed = 20;
    try q.register("export_csv", exportCsvJob, null);
    try q.register("boom", failingJob, null);
    const failed = try q.dispatch("boom", "{}", .{ .max_attempts = 1 }, 1000);
    _ = try q.workNext("default", 1000);
    var last: u64 = 0;
    for (0..200) |_| {
        last = try q.dispatch("export_csv", "{}", .{}, 1000);
        _ = try q.workNext("default", 1000);
    }
    try std.testing.expect(q.jobs.items.len <= 21);
    try std.testing.expect(q.progress_map.count() <= 21);
    try std.testing.expectEqual(JobStatus.completed, q.jobProgress(last).?.status);
    try std.testing.expectEqual(@as(usize, 1), q.retryFailed(failed, 1000));
}

const Report = struct { week: i64, title: []const u8 = "untitled" };
var last_report: i64 = 0;

fn reportJob(job: *JobContext, args: Report) !void {
    last_report = args.week;
    try job.progress(40, args.title, "{\"rows\":1}");
    if (args.week == 13 and job.attempt < 2) return error.TryAgain;
}

test "jobs in a database: shared by two queues, unique, retried, failed, retried by hand, and no old rows run again" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    // The table as 0.4 made it, with a job whose outcome nobody recorded
    try conn.exec("CREATE TABLE \"_lyn_jobs\" (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL, name TEXT NOT NULL, payload TEXT NOT NULL, unique_key TEXT, priority INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3, status TEXT NOT NULL DEFAULT 'pending', available_at INTEGER NOT NULL DEFAULT 0, last_error TEXT, progress_pct INTEGER NOT NULL DEFAULT 0, progress_msg TEXT NOT NULL DEFAULT '')");
    try conn.exec("INSERT INTO \"_lyn_jobs\" (queue, name, payload) VALUES ('default', 'report', '{\"week\":1}')");

    var web = Queue.init(allocator);
    defer web.deinit();
    try web.attachDb(&conn);
    var worker = Queue.init(allocator);
    defer worker.deinit();
    try worker.attachDb(&conn);
    try worker.on("report", reportJob);
    try std.testing.expect(!try worker.workNext("default", 1000));
    try std.testing.expectEqual(@as(usize, 1), web.stats(1000).failed);
    try std.testing.expectEqual(@as(usize, 1), try web.forgetFailed(null));

    const id = try web.dispatch("report", "{\"week\":13,\"title\":\"Sales\"}", .{ .unique_key = "r", .max_attempts = 2, .owner = "7" }, 1000);
    try std.testing.expectEqual(id, try worker.dispatch("report", "{\"week\":13}", .{ .unique_key = "r" }, 1000));
    try std.testing.expect(try worker.workNext("default", 1000));
    try std.testing.expectEqual(@as(i64, 13), last_report);
    try std.testing.expectEqual(@as(usize, 1), web.stats(1001).delayed);
    try std.testing.expect(!try worker.workNext("default", 1001));
    try std.testing.expect(try worker.workNext("default", 1002));
    const done = (try web.jobProgressAlloc(arena, id)).?;
    try std.testing.expectEqual(JobStatus.completed, done.status);
    try std.testing.expectEqualStrings("{\"rows\":1}", done.result_json.?);
    try std.testing.expectEqualStrings("7", (try web.ownerOf(arena, id)).?);

    // The key is free again; a job nobody has a handler for fails at once
    const again = try web.dispatch("nobody", "{}", .{ .unique_key = "r" }, 1003);
    try std.testing.expect(again != id);
    try std.testing.expect(try worker.workNext("default", 1003));
    const failed = try web.failedJobs(arena, 10);
    try std.testing.expectEqual(@as(usize, 1), failed.len);
    try std.testing.expectEqualStrings("No handler registered", failed[0].last_error);
    // Retrying it while a job with its key waits leaves it alone
    _ = try web.dispatch("report", "{\"week\":2}", .{ .unique_key = "r" }, 1004);
    try std.testing.expectEqual(@as(usize, 0), web.retryFailed(again, 1004));
    try std.testing.expect(try worker.workNext("default", 1004));
    try std.testing.expectEqual(@as(usize, 1), web.retryFailed(again, 1004));
    try std.testing.expectEqual(@as(usize, 0), web.retryFailed(id, 1004)); // completed, not failed
}

const Stolen = struct {
    other: *Queue,
    progress_err: ?anyerror = null,
    fn run(raw: ?*anyopaque, job: *JobContext) anyerror!void {
        const self: *Stolen = @ptrCast(@alignCast(raw.?));
        if (job.attempt > 1) return;
        // This worker hangs past its lease and another one takes the job
        _ = try self.other.workNext("default", 5000);
        job.progress(90, "late", null) catch |err| {
            self.progress_err = err;
        };
    }
};

test "a worker that lost its lease can't change the job, and a job that kills its workers ends as failed" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    var one = Queue.init(allocator);
    defer one.deinit();
    var two = Queue.init(allocator);
    defer two.deinit();
    try one.attachDb(&conn);
    try two.attachDb(&conn);
    var st = Stolen{ .other = &two };
    try one.register("slow", Stolen.run, &st);
    try two.register("slow", Stolen.run, &st);
    const id = try one.dispatch("slow", "{}", .{}, 1000);
    try std.testing.expect(try one.workNext("default", 1000));
    try std.testing.expectEqual(@as(?anyerror, error.LeaseLost), st.progress_err);
    var p = (try one.jobProgressAlloc(allocator, id)).?;
    defer p.deinit(allocator);
    try std.testing.expectEqual(JobStatus.completed, p.status);
    try std.testing.expectEqualStrings("Completed", p.message);

    // A renewed lease holds; one that runs out on the last attempt is the end of the job
    const last = try one.dispatch("slow", "{}", .{ .max_attempts = 1 }, 1000);
    _ = try conn.execute("UPDATE \"_lyn_jobs\" SET status = 'running', attempts = 1, claims = 1, reserved_until = 1300 WHERE id = ?", &.{.{ .int = @intCast(last) }});
    try one.active.append(allocator, .{ .id = @intCast(last), .claim = 1, .until_sec = 2000 });
    one.renewLeases(1250);
    try std.testing.expect(!try two.workNext("default", 1400));
    try std.testing.expectEqual(@as(usize, 1), two.stats(1400).running);
    try std.testing.expect(!try two.workNext("default", 1600));
    try std.testing.expectEqual(@as(usize, 1), two.stats(1600).failed);

    // A job that hangs keeps its lease up to `max_runtime_sec` and not longer, so that another worker gets to it
    const hangs = try one.dispatch("slow", "{}", .{ .priority = 9 }, 3000);
    _ = try conn.execute("UPDATE \"_lyn_jobs\" SET status = 'running', attempts = 1, claims = 1, reserved_until = 3300 WHERE id = ?", &.{.{ .int = @intCast(hangs) }});
    try one.active.append(allocator, .{ .id = @intCast(hangs), .claim = 1, .until_sec = 3200 });
    const until = struct {
        fn f(c: *db_mod.Connection, job: u64) !i64 {
            var res = try c.query(allocator, "SELECT reserved_until FROM \"_lyn_jobs\" WHERE id = ?", &.{.{ .int = @intCast(job) }});
            defer res.deinit();
            return res.rows.items[0].getInt("reserved_until").?;
        }
    }.f;
    one.renewLeases(3200);
    try std.testing.expectEqual(@as(i64, 3500), try until(&conn, hangs));
    one.renewLeases(3201);
    try std.testing.expectEqual(@as(i64, 3500), try until(&conn, hangs));
}

test "how a job ended is written down when the database takes it again, however long that takes" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const T = std.testing;
    T.log_level = .err;
    defer T.log_level = .warn;
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    var q = Queue.init(T.allocator);
    defer q.deinit();
    var other = Queue.init(T.allocator); // (another worker)
    defer other.deinit();
    const Jobs = struct {
        var ran: usize = 0;
        var seen: usize = 0;
        fn fine(_: *JobContext) !void {
            ran += 1;
        }
        fn bad(_: *JobContext) !void {
            ran += 1;
            return error.Broken;
        }
        fn heard(_: ?*anyopaque, _: u64, _: u8, _: []const u8) void {
            seen += 1;
        }
        fn row(c: *db_mod.Connection, al: std.mem.Allocator, id: u64) ![]const u8 {
            const r = try c.query(al, "SELECT status || ' ' || attempts || ' ' || available_at || ' ' || finished_at || ' ' || COALESCE(last_error, '-') || ' ' || progress_msg AS it FROM \"_lyn_jobs\" WHERE id = ?", &.{idParam(id)});
            return r.rows.items[0].getText("it").?;
        }
    };
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]*Queue{ &q, &other }) |x| {
        try x.attachDb(&conn);
        try x.on("fine", Jobs.fine);
        try x.on("bad", Jobs.bad);
    }
    q.setProgressListener(Jobs.heard, null);
    const refuse = "CREATE TRIGGER refuses BEFORE UPDATE ON \"_lyn_jobs\" WHEN NEW.status <> 'running' AND OLD.priority > 0 BEGIN SELECT RAISE(ABORT, 'not now'); END";
    try conn.exec(refuse);
    const ids = [_]u64{
        try q.dispatch("fine", "{}", .{ .priority = 9 }, 1000),
        try q.dispatch("bad", "{}", .{ .priority = 8, .max_attempts = 1 }, 1000),
        try q.dispatch("bad", "{}", .{ .priority = 7 }, 1000),
        try q.dispatch("fine", "{}", .{ .priority = 6 }, 1000),
        try q.dispatch("none", "{}", .{ .priority = 5 }, 1000),
    };
    for (ids, 1..) |_, n| {
        try T.expectError(error.ResultNotKept, q.workNext("default", 1000));
        try T.expectEqual(n, q.unwritten.items.len);
    }
    try T.expect(std.mem.indexOf(u8, db_mod.explain(error.ResultNotKept), "how a job ended") != null);
    try T.expectEqual(@as(usize, 4), Jobs.ran);
    // The others go on. These don't run again when their leases are over, and those are renewed all the same
    _ = try q.dispatch("fine", "{}", .{}, 1000);
    try T.expect(try q.workNext("default", 5000));
    for (0..3) |_| try T.expect(!try q.workNext("default", 5000));
    try T.expectEqual(@as(usize, 5), Jobs.ran);
    q.renewLeases(900_000);
    try T.expect(!try other.workNext("default", 900_200));
    // Somebody else has one of them by now, and one is gone: they are nobody's here
    try T.expectEqual(@as(i64, 1), try conn.execute("UPDATE \"_lyn_jobs\" SET claims = 2 WHERE id = ?", &.{idParam(ids[3])}));
    try conn.exec("DROP TRIGGER refuses");
    const before = Jobs.seen;
    try T.expect(!try q.workNext("default", 1000));
    try T.expectEqual(@as(usize, 0), q.unwritten.items.len + q.active.items.len);
    try T.expectEqual(before + 4, Jobs.seen);
    try T.expectEqualStrings("completed 1 1000 1000 - Completed", try Jobs.row(&conn, a, ids[0]));
    try T.expectEqualStrings("failed 1 1000 1000 Broken The job failed", try Jobs.row(&conn, a, ids[1]));
    try T.expectEqualStrings("pending 1 1002 0 Broken Retrying with backoff", try Jobs.row(&conn, a, ids[2]));
    try T.expectEqualStrings("running 1 1000 0 - Queued", try Jobs.row(&conn, a, ids[3]));
    try T.expectEqualStrings("failed 1 1000 1000 No handler registered The job failed", try Jobs.row(&conn, a, ids[4]));
    try T.expectEqual(@as(usize, 5), Jobs.ran);
    // Another file is in the database's place, and its job with this number and this claim is another one
    try conn.exec("DELETE FROM \"_lyn_jobs\"; " ++ refuse);
    const mine = try q.dispatch("fine", "{}", .{ .priority = 1 }, 1000);
    try T.expectError(error.ResultNotKept, q.workNext("default", 1000));
    _ = try conn.execute("UPDATE \"_lyn_jobs\" SET name = 'another', reserved_until = 9999 WHERE id = ?", &.{idParam(mine)});
    try conn.exec("DROP TRIGGER refuses");
    try T.expect(!try q.workNext("default", 1000));
    try T.expectEqual(@as(usize, 0), q.unwritten.items.len);
    try T.expectEqual(@as(usize, 1), q.stats(1000).running);
}

test "a worker that is to stop waits for the database to take how its jobs ended, and says when it didn't" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const T = std.testing;
    T.log_level = .err;
    defer T.log_level = .warn;
    var conn = try db_mod.Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    var q = Queue.init(std.heap.smp_allocator);
    defer q.deinit();
    try q.attachDb(&conn);
    const Counts = struct {
        var ran: std.atomic.Value(usize) = .init(0);
        fn run(_: *JobContext) !void {
            _ = ran.fetchAdd(1, .monotonic);
        }
        fn later(c: *db_mod.Connection, stop: ?*std.atomic.Value(bool)) void {
            sync_mod.sleepMs(300);
            if (stop) |s| s.store(true, .release);
            sync_mod.sleepMs(300);
            c.exec("DROP TRIGGER refuses") catch unreachable;
        }
    };
    try q.on("counts", Counts.run);
    running.io = T.io;
    defer running.io = null;
    const refuse = "CREATE TRIGGER refuses BEFORE UPDATE ON \"_lyn_jobs\" WHEN NEW.status = 'completed' BEGIN SELECT RAISE(ABORT, 'not now'); END";
    var stop: std.atomic.Value(bool) = .init(false);
    // One that runs until there is nothing more, and one that is stopped
    for ([_]?*std.atomic.Value(bool){ null, &stop }) |s| {
        errdefer std.debug.print("stopped: {}\n", .{s != null});
        const from = Counts.ran.load(.monotonic);
        for (0..3) |_| _ = try q.dispatch("counts", "{}", .{}, 1000);
        try conn.exec(refuse);
        const again = try std.Thread.spawn(.{}, Counts.later, .{ &conn, s });
        const ran = q.runWorker(T.io, .{ .stop_when_empty = s == null, .stop = s, .poll_ms = 10, .threads = 2 });
        again.join();
        try T.expectEqual(@as(usize, 3), try ran);
        try T.expectEqual(from + 3, Counts.ran.load(.monotonic));
        try T.expectEqual(@as(usize, 0), q.stats(1000).running);
    }
    try T.expectEqual(@as(usize, 6), q.stats(1000).completed);
    // For longer than it waits. The next one writes it down, without running the job again
    q.keep_result_sec = 0;
    _ = try q.dispatch("counts", "{}", .{}, 1000);
    try conn.exec(refuse);
    try T.expectError(error.ResultNotKept, q.runWorker(T.io, .{ .stop_when_empty = true }));
    try T.expectError(error.ResultNotKept, q.runWorker(T.io, .{ .stop_when_empty = true }));
    try T.expectEqual(@as(usize, 1), q.stats(1000).running);
    try conn.exec("DROP TRIGGER refuses");
    try T.expectEqual(@as(usize, 0), try q.runWorker(T.io, .{ .stop_when_empty = true }));
    try T.expectEqual(@as(usize, 7), Counts.ran.load(.monotonic));
    try T.expectEqual(@as(usize, 7), q.stats(1000).completed);
    try conn.exec("DROP TABLE \"_lyn_jobs\"");
    try T.expectError(error.SqlPrepareFailed, q.runWorker(T.io, .{ .stop_when_empty = true, .threads = 2 }));
}

test "a job's reference can't be made up, and an owner's job is the owner's" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var q = Queue.init(allocator);
    defer q.deinit();
    running.secret = "0123456789abcdef0123456789abcdef";
    running.setQueue(&q);
    defer {
        running.secret = "";
        running.setQueue(null);
    }
    const open = try dispatch(a, "report", .{ .week = 1 }, .{});
    const owned = try dispatch(a, "report", .{ .week = 2 }, .{ .owner = "7" });
    try std.testing.expectEqualStrings("Queued", (try view(a, open, null)).?.message);
    try std.testing.expect((try view(a, owned, null)) == null);
    try std.testing.expect((try view(a, owned, "8")) == null);
    try std.testing.expect((try view(a, owned, "7")) != null);
    for ([_][]const u8{ "1", "2", "1-", "-1", "1-00000000000000000000000000000000", "" }) |bad| try std.testing.expect(jobOfRef(bad) == null);
    // The signature of job 1 is not that of job 2
    const swapped = try std.fmt.allocPrint(a, "2{s}", .{open[1..]});
    try std.testing.expect(jobOfRef(swapped) == null);
}

test "a worker runs every job with several threads and stops when there are none" {
    const allocator = std.testing.allocator;
    var q = Queue.init(std.heap.smp_allocator);
    defer q.deinit();
    try q.register("export_csv", exportCsvJob, null);
    const now = running.secondsOf(std.testing.io);
    for (0..20) |i| _ = try q.dispatch("export_csv", "{}", .{ .queue = if (i % 2 == 0) "high" else "default" }, now);
    try std.testing.expectEqual(@as(usize, 20), try q.runWorker(std.testing.io, .{ .queues = &.{ "high", "default" }, .stop_when_empty = true, .threads = 4 }));
    try std.testing.expectEqual(@as(usize, 20), q.stats(now).completed);
    _ = allocator;
}

test "jobs that got somewhere: the one that said something last is first, and none that hasn't begun" {
    const T = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(T.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var conn: ?db_mod.Connection = if (comptime build_options.enable_sqlite) try .openSqlite(T.allocator, ":memory:", false) else null;
    defer if (conn) |*c| c.deinit();
    for ([_]bool{ false, true }) |in_db| {
        if (in_db and conn == null) continue;
        errdefer std.debug.print("in a database: {}\n", .{in_db});
        var q = Queue.init(T.allocator);
        defer q.deinit();
        if (in_db) try q.attachDb(&conn.?);
        try q.on("report", reportJob);
        var ids: [4]u64 = undefined;
        for (&ids) |*id| {
            id.* = try q.dispatch("report", "{\"week\":2}", .{}, 1000);
            if (id != &ids[3]) try T.expect(try q.workNext("default", 1000));
        }
        try q.reportProgress(ids[0], 10, "Again", .running, null);
        if (in_db) {
            for ([_][2]i64{ .{ 0, 9000 }, .{ 1, 8000 }, .{ 2, 8000 } }) |x| _ = try conn.?.execute("UPDATE \"_lyn_jobs\" SET updated_at = ? WHERE id = ?", &.{ .{ .int = x[1] }, .{ .int = @intCast(ids[@intCast(x[0])]) } });
        } else for (ids[0..3], [_]i64{ 9000, 8000, 8000 }) |id, at| {
            q.progress_map.getPtr(id).?.updated_at = at;
        }
        const all = try q.listJobs(a, .progress, 10);
        try T.expectEqual(3, all.len);
        for (all, [_]u64{ ids[0], ids[2], ids[1] }) |j, id| try T.expectEqual(id, j.id);
        const two = try q.listJobs(a, .progress, 2);
        try T.expectEqual(2, two.len);
        try T.expectEqual(ids[0], two[0].id);
    }
}

test "a job number that no job can have, and rows with odd numbers, are answered" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var conn: ?db_mod.Connection = if (comptime build_options.enable_sqlite) try .openSqlite(allocator, ":memory:", false) else null;
    defer if (conn) |*c| c.deinit();
    for ([_]bool{ false, true }) |in_db| {
        if (in_db and conn == null) continue;
        errdefer std.debug.print("in a database: {}\n", .{in_db});
        var q = Queue.init(allocator);
        defer q.deinit();
        if (in_db) try q.attachDb(&conn.?);
        try q.on("report", reportJob);
        const one = try q.dispatch("nobody", "{}", .{ .owner = "7" }, 1000);
        try std.testing.expect(try q.workNext("default", 1000));
        for ([_]u64{ 0, one + 1, std.math.maxInt(i64), std.math.maxInt(i64) + 1, std.math.maxInt(u64) }) |id| {
            errdefer std.debug.print("{d}\n", .{id});
            try std.testing.expectEqual(@as(usize, 0), try q.runAgain(id, 1001));
            try std.testing.expectEqual(@as(usize, 0), q.retryFailed(id, 1001));
            try std.testing.expectEqual(@as(usize, 0), try q.forgetFailed(id));
            try std.testing.expectEqual(@as(?JobProgress, null), try q.jobProgressAlloc(allocator, id));
            try std.testing.expectEqual(@as(?JobProgress, null), q.jobProgress(id));
            try std.testing.expectEqual(@as(?[]u8, null), try q.ownerOf(allocator, id));
        }
        for ([_]usize{ 1, std.math.maxInt(usize) }) |limit| {
            try std.testing.expectEqual(@as(usize, 1), (try q.failedJobs(a, limit)).len);
            for ([_]Queue.Which{ .any, .failed, .progress }) |w| try std.testing.expectEqual(@as(usize, 1), (try q.listJobs(a, w, limit)).len);
            try std.testing.expectEqual(@as(usize, 0), (try q.listJobs(a, .waiting, limit)).len);
        }
        try std.testing.expectEqual(@as(usize, 0), (try q.recentJobs(a, 0)).len + (try q.failedJobs(a, 0)).len);
        try std.testing.expectEqual(@as(usize, 1), try q.runAgain(one, 1001));
        // As late as a number goes
        const far = try q.dispatch("report", "{\"week\":2}", .{ .delay_sec = std.math.maxInt(i64), .priority = std.math.minInt(i32), .max_attempts = 0 }, 1001);
        try std.testing.expectEqual(@as(usize, 1), (try q.countsOf("default", 1001)).delayed);
        if (!in_db) continue;
        // Written by hand, or by another program
        _ = try conn.?.execute("UPDATE \"_lyn_jobs\" SET attempts = -5, max_attempts = 99999999999, priority = 99999999999, progress_pct = 900, status = 'odd', reserved_at = -1, updated_at = 'x' WHERE id = ?", &.{.{ .int = @intCast(far) }});
        const listed = (try q.recentJobs(a, 1))[0];
        try std.testing.expectEqual(far, listed.id);
        try std.testing.expectEqual(JobStatus.failed, listed.status);
        try std.testing.expectEqual(@as(u32, 0), listed.attempts);
        try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), listed.max_attempts);
        try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), listed.priority);
        try std.testing.expectEqual(@as(u8, 100), listed.percent);
        try std.testing.expectEqual(@as(u8, 100), (try q.jobProgressAlloc(a, far)).?.percent);
        _ = try conn.?.execute("UPDATE \"_lyn_jobs\" SET attempts = -5, max_attempts = -5, available_at = -1, status = 'pending', payload = 'no JSON' WHERE id = ?", &.{.{ .int = @intCast(far) }});
        try std.testing.expect(try q.workNext("default", 1001));
        try std.testing.expect(try q.workNext("default", 1001));
        try std.testing.expect(!try q.workNext("default", 1001));
        try std.testing.expectEqual(@as(usize, 2), (try q.countsOf(null, 1001)).failed);
    }
}

test "a queue whose database is away says so, or counts nothing" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openLater(allocator, "/nowhere/at/all.sqlite", false);
    defer conn.deinit();
    var q = Queue.init(allocator);
    defer q.deinit();
    try std.testing.expectError(error.SqliteOpenFailed, q.attachDb(&conn));
    try std.testing.expect(q.db == null);
    q.db = &conn;
    try std.testing.expectError(error.SqliteOpenFailed, q.dispatch("report", "{}", .{}, 1000));
    try std.testing.expectError(error.SqliteOpenFailed, q.workNext("default", 1000));
    try std.testing.expectError(error.SqliteOpenFailed, q.runAgain(null, 1000));
    try std.testing.expectError(error.SqliteOpenFailed, q.forgetFailed(1));
    try std.testing.expectError(error.SqliteOpenFailed, q.countsOf(null, 1000));
    try std.testing.expectError(error.SqliteOpenFailed, q.queueCounts(allocator));
    try std.testing.expectError(error.SqliteOpenFailed, q.listJobs(allocator, .any, 5));
    try std.testing.expectError(error.SqliteOpenFailed, q.failedJobs(allocator, 5));
    try std.testing.expectError(error.SqliteOpenFailed, q.jobProgressAlloc(allocator, 1));
    try std.testing.expectError(error.SqliteOpenFailed, q.ownerOf(allocator, 1));
    try std.testing.expectError(error.SqliteOpenFailed, q.reportProgress(1, 5, "x", .running, null));
    try std.testing.expectEqual(@as(usize, 0), q.retryFailed(null, 1000));
    try std.testing.expectEqual(QueueStats{}, q.stats(1000));
    try std.testing.expectEqual(@as(?JobProgress, null), q.jobProgress(1));
}
