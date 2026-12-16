# Durable Job Queue & Live UI Progress (`src/queue/queue.zig`)

Lyn-Zig provides a durable background job queue supporting SQLite (`_lyn_jobs`) or in-memory execution, priority queues, delayed execution, `unique_key` deduplication, crash-safe worker leases, exponential backoff retries, dead-letter recovery, and real-time progress reporting (`job_ctx.progress()` -> `jobProgress()`).

## Registering & Dispatching Jobs

```zig
fn exportCsv(_: ?*anyopaque, jctx: *lyn.queue.JobContext) !void {
    try jctx.progress(20, "Loading records...", null);
    try jctx.progress(75, "Writing RFC-4180 CSV...", null);
    try jctx.progress(100, "Done", "{\"url\":\"/downloads/export.csv\"}");
}

var q = lyn.queue.Queue.init(allocator);
defer q.deinit();
try q.attachDb(&conn);
try q.register("export_csv", exportCsv, null);

const job_id = try q.dispatch("export_csv", "{\"team\":1}", .{
    .queue = "exports",
    .priority = 10,
    .delay_sec = 0,
    .max_attempts = 3,
    .unique_key = "export:team:1",
}, now_sec);
```

## Live Progress Streaming into `LiveHub`

Attach `q.setProgressListener(...)` to notify `LiveHub` on `"job:<id>"` every time `jctx.progress(pct, msg, result)` is called — UI islands subscribing with `lyn.liveChannel("job:1", ...)` update progress bars live in the browser!

## Retries, Backoff & Dead-Letter Recovery

- Failed jobs automatically re-queue with exponential backoff (`2^attempts` seconds) until `attempts == max_attempts`.
- Permanently failed jobs enter `.failed` status and can be inspected via `q.stats(now_sec)` or re-queued via `q.retryFailed(job_id, now_sec)` (or `null` for all failed jobs).

## CLI Commands

```bash
./bin/lynz queue:status
./bin/lynz queue:work --queue=default --stop-when-empty
./bin/lynz queue:failed
./bin/lynz queue:retry --all
```
