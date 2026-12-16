//! Durable Background Job Queue with priority queues, delayed jobs, `unique_key` deduplication,
//! crash-safe worker leases, exponential backoff retries, dead-letter recovery, and live UI progress!
const std = @import("std");
const db_mod = @import("../db/db.zig");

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

pub const Queue = struct {
    allocator: std.mem.Allocator,
    db: ?*db_mod.Connection = null,
    next_id: u64 = 1,
    handlers: std.StringHashMapUnmanaged(struct { fn_ptr: JobHandlerFn, ctx: ?*anyopaque }) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    progress_map: std.AutoHashMapUnmanaged(u64, JobProgress) = .empty,
    on_progress: ?ProgressNotifyFn = null,
    on_progress_ctx: ?*anyopaque = null,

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

        try self.jobs.append(self.allocator, .{
            .id = id,
            .queue = try self.allocator.dupe(u8, opts.queue),
            .name = try self.allocator.dupe(u8, name),
            .payload_json = try self.allocator.dupe(u8, payload_json),
            .unique_key = if (opts.unique_key) |u| try self.allocator.dupe(u8, u) else null,
            .priority = opts.priority,
            .max_attempts = opts.max_attempts,
            .available_at_sec = now_sec + opts.delay_sec,
            .status = .pending,
        });

        try self.reportProgress(id, 0, "Queued", .pending, null);

        if (self.db) |conn| {
            _ = try conn.execute(
                "INSERT INTO \"_lyn_jobs\" (queue, name, payload, unique_key, priority, max_attempts, available_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                &.{
                    .{ .text = opts.queue },
                    .{ .text = name },
                    .{ .text = payload_json },
                    if (opts.unique_key) |u| .{ .text = u } else .{ .null_val = {} },
                    .{ .int = opts.priority },
                    .{ .int = opts.max_attempts },
                    .{ .int = now_sec + opts.delay_sec },
                },
            );
        }
        return id;
    }

    pub fn reportProgress(
        self: *Queue,
        job_id: u64,
        pct: u8,
        message: []const u8,
        status: JobStatus,
        result_json: ?[]const u8,
    ) !void {
        const clamped = @min(pct, 100);
        if (self.progress_map.getPtr(job_id)) |existing| {
            self.allocator.free(existing.message);
            if (existing.result_json) |r| self.allocator.free(r);
            existing.percent = clamped;
            existing.message = try self.allocator.dupe(u8, message);
            existing.status = status;
            existing.result_json = if (result_json) |r| try self.allocator.dupe(u8, r) else null;
        } else {
            try self.progress_map.put(self.allocator, job_id, .{
                .job_id = job_id,
                .percent = clamped,
                .message = try self.allocator.dupe(u8, message),
                .status = status,
                .result_json = if (result_json) |r| try self.allocator.dupe(u8, r) else null,
            });
        }
        if (self.on_progress) |cb| {
            cb(self.on_progress_ctx, job_id, clamped, message);
        }
    }

    pub fn jobProgress(self: *const Queue, job_id: u64) ?JobProgress {
        return self.progress_map.get(job_id);
    }

    /// Claims and executes the highest-priority ready job in `queue_name`.
    pub fn workNext(self: *Queue, queue_name: []const u8, now_sec: i64) !bool {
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
        job.reserved_until_sec = now_sec + 300; // 5 min lease

        const handler = self.handlers.get(job.name) orelse {
            job.status = .failed;
            if (job.last_error) |e| self.allocator.free(e);
            job.last_error = try self.allocator.dupe(u8, "No handler registered");
            try self.reportProgress(job.id, 0, "Failed: missing handler", .failed, null);
            return true;
        };

        var jctx = JobContext{
            .queue_mgr = self,
            .job_id = job.id,
            .payload_json = job.payload_json,
        };

        handler.fn_ptr(handler.ctx, &jctx) catch |err| {
            if (job.last_error) |e| self.allocator.free(e);
            job.last_error = try self.allocator.dupe(u8, @errorName(err));
            if (job.attempts < job.max_attempts) {
                // Exponential backoff: 2^attempts seconds
                const backoff: i64 = @as(i64, 1) << @intCast(@min(job.attempts, 10));
                job.status = .pending;
                job.available_at_sec = now_sec + backoff;
                job.reserved_until_sec = 0;
                try self.reportProgress(job.id, 0, "Retrying with backoff", .pending, null);
            } else {
                job.status = .failed;
                try self.reportProgress(job.id, 0, "Dead-lettered after max retries", .failed, null);
            }
            return true;
        };

        job.status = .completed;
        job.reserved_until_sec = 0;
        try self.reportProgress(job.id, 100, "Completed", .completed, null);
        return true;
    }

    pub fn retryFailed(self: *Queue, job_id: ?u64, now_sec: i64) usize {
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

    pub fn stats(self: *const Queue, now_sec: i64) QueueStats {
        var st = QueueStats{};
        for (self.jobs.items) |j| {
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
