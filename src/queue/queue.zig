//! Durable Background Job Queue with priority queues, delayed jobs, `unique_key` deduplication,
//! crash-safe worker leases, exponential backoff retries, dead-letter recovery, and live UI progress!
const std = @import("std");
const db_mod = @import("../db/db.zig");
const build_options = @import("lyn_build_options");
const sync_mod = @import("../core/sync.zig");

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
};

pub const JobProgress = struct {
    job_id: u64,
    percent: u8 = 0,
    message: []u8,
    status: JobStatus = .pending,
    result_json: ?[]u8 = null,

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
    /// Dispatched inside a database transaction that has not committed yet: not run until it does (B1).
    held: bool = false,
    /// Position among completed jobs, 0 until then.
    completed_seq: u64 = 0,

    pub fn deinit(self: *Job, allocator: std.mem.Allocator) void {
        allocator.free(self.queue);
        allocator.free(self.name);
        allocator.free(self.payload_json);
        if (self.unique_key) |u| allocator.free(u);
        if (self.last_error) |e| allocator.free(e);
    }
};

pub const JobContext = struct {
    queue_mgr: *Queue,
    job_id: u64,
    payload_json: []const u8,

    pub fn progress(self: *JobContext, pct: u8, message: []const u8, result_json: ?[]const u8) !void {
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
    }

    pub fn attachDb(self: *Queue, conn: *db_mod.Connection) !void {
        self.db = conn;
        try conn.exec(
            "CREATE TABLE IF NOT EXISTS \"_lyn_jobs\" (" ++
                "id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL, name TEXT NOT NULL, " ++
                "payload TEXT NOT NULL, unique_key TEXT, priority INTEGER NOT NULL DEFAULT 0, " ++
                "attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3, " ++
                "status TEXT NOT NULL DEFAULT 'pending', available_at INTEGER NOT NULL DEFAULT 0, " ++
                "last_error TEXT, progress_pct INTEGER NOT NULL DEFAULT 0, progress_msg TEXT NOT NULL DEFAULT '')",
        );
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
                .held = self.db != null, // until its row is written
            };
            errdefer job.deinit(self.allocator);
            job.queue = try self.allocator.dupe(u8, opts.queue);
            job.name = try self.allocator.dupe(u8, name);
            job.payload_json = try self.allocator.dupe(u8, payload_json);
            if (opts.unique_key) |u| job.unique_key = try self.allocator.dupe(u8, u);
            try self.jobs.append(self.allocator, job);
        }

        if (self.db) |conn| {
            // Without the lock: the statement may wait for another thread's transaction, which can dispatch jobs too
            self.mu.unlock();
            locked = false;
            errdefer self.forget(id); // no row, no job
            _ = try conn.execute(
                "INSERT INTO \"_lyn_jobs\" (queue, name, payload, unique_key, priority, max_attempts, available_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                &.{
                    .{ .text = opts.queue },
                    .{ .text = name },
                    .{ .text = payload_json },
                    if (opts.unique_key) |u| .{ .text = u } else .{ .null_val = {} },
                    .{ .int = opts.priority },
                    .{ .int = opts.max_attempts },
                    .{ .int = now_sec +| opts.delay_sec },
                },
            );
            // Releases the job when the transaction commits, or right away outside one; drops it on a rollback
            try conn.afterTransaction(onTransactionEnd, self, id);
            return id;
        }
        try self.setProgressLocked(id, 0, "Queued", .pending, null);
        self.mu.unlock();
        locked = false;
        self.notifyProgress(id, 0, "Queued");
        return id;
    }

    fn forget(self: *Queue, job_id: u64) void {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.jobs.items, 0..) |j, idx| {
            if (j.id != job_id) continue;
            var gone = self.jobs.orderedRemove(idx);
            gone.deinit(self.allocator);
            return;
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
        self.mu.lock();
        for (self.jobs.items, 0..) |*j, idx| {
            if (j.id != job_id) continue;
            if (committed) {
                j.held = false;
                self.setProgressLocked(job_id, 0, "Queued", .pending, null) catch {};
                self.mu.unlock();
                self.notifyProgress(job_id, 0, "Queued");
            } else {
                var gone = self.jobs.orderedRemove(idx);
                gone.deinit(self.allocator);
                self.mu.unlock();
            }
            return;
        }
        self.mu.unlock();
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
        {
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
        return .{ .job_id = job_id, .percent = pct, .message = msg, .status = status, .result_json = result };
    }

    /// The latest progress. `message` and `result_json` belong to the queue and are freed by the job's next update:
    /// where a worker can be running (any request handler), use `jobProgressAlloc`.
    pub fn jobProgress(self: *Queue, job_id: u64) ?JobProgress {
        self.mu.lock();
        defer self.mu.unlock();
        return self.progress_map.get(job_id);
    }

    /// A copy of the latest progress. Free it with `progress.deinit(allocator)`.
    pub fn jobProgressAlloc(self: *Queue, allocator: std.mem.Allocator, job_id: u64) !?JobProgress {
        self.mu.lock();
        defer self.mu.unlock();
        const p = self.progress_map.get(job_id) orelse return null;
        return try newProgress(allocator, job_id, p.percent, p.message, p.status, p.result_json);
    }

    /// Claims and executes the highest-priority ready job in `queue_name`. The handler runs without the lock.
    pub fn workNext(self: *Queue, queue_name: []const u8, now_sec: i64) !bool {
        self.mu.lock();
        var locked = true;
        defer if (locked) self.mu.unlock();
        var best_idx: ?usize = null;
        for (self.jobs.items, 0..) |j, idx| {
            if (!std.mem.eql(u8, j.queue, queue_name)) continue;
            if (j.held) continue;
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
        job.reserved_until_sec = now_sec + 300; // 5 min lease

        const job_id = job.id;
        const handler = self.handlers.get(job.name) orelse {
            job.status = .failed;
            if (job.last_error) |e| self.allocator.free(e);
            job.last_error = try self.allocator.dupe(u8, "No handler registered");
            self.mu.unlock();
            locked = false;
            try self.reportProgress(job_id, 0, "Failed: missing handler", .failed, null);
            return true;
        };

        // The jobs array can grow while the handler runs: work on a copy of the payload, find the job again after
        const payload = try self.allocator.dupe(u8, job.payload_json);
        defer self.allocator.free(payload);
        self.mu.unlock();
        locked = false;

        var jctx = JobContext{
            .queue_mgr = self,
            .job_id = job_id,
            .payload_json = payload,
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
                try self.reportProgress(job_id, 0, "Dead-lettered after max retries", .failed, null);
            }
        }
        return true;
    }

    fn findLocked(self: *Queue, job_id: u64) ?*Job {
        for (self.jobs.items) |*j| if (j.id == job_id) return j;
        return null;
    }

    pub fn retryFailed(self: *Queue, job_id: ?u64, now_sec: i64) usize {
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

    pub fn stats(self: *Queue, now_sec: i64) QueueStats {
        self.mu.lock();
        defer self.mu.unlock();
        var st = QueueStats{};
        for (self.jobs.items) |j| {
            if (j.held) continue;
            switch (j.status) {
                .pending => if (j.available_at_sec > now_sec) { st.delayed += 1; } else { st.pending += 1; },
                .running => st.running += 1,
                .completed => st.completed += 1,
                .failed => st.failed += 1,
            }
        }
        return st;
    }
};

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
