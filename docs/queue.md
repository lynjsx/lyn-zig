# Durable Job Queue & Live Progress

## What You'll Learn

Some work takes too long to finish inside an HTTP request: generating a 50,000-row CSV export, resizing uploaded images, sending 200 invitation emails, or calling a slow external billing API. If you run those directly in a web handler, users stare at a spinning browser tab and requests time out.

Lyn-Zig's built-in **Durable Job Queue (`src/queue/queue.zig`)** moves slow tasks off the HTTP thread with zero external brokers required. In this guide you will learn:

1. How `Queue` stores jobs in memory or durably in SQLite (`_lyn_jobs`).
2. How priority queues, delayed execution (`delay_sec`), and `unique_key` deduplication work.
3. How **crash-safe 5-minute worker leases**, **exponential backoff retries** (`2^attempts` seconds), and **dead-letter recovery** (`retryFailed`) keep jobs reliable.
4. How to report live `0`–`100%` job progress (`JobContext.progress`) and push updates to the browser via `LiveHub`.
5. How to operate queues from the CLI (`queue:status`, `queue:work`, `queue:failed`, `queue:retry`).

### Plain-English Mental Model: Why Leases & Backoff Matter

- **Worker Lease (`reserved_until_sec = now + 300`)**: When a worker starts processing a job, it claims a 5-minute lease. If the worker crashes or loses power halfway through, another worker sees the expired lease after 5 minutes and safely picks the job up again.
- **Exponential Backoff**: If a third-party email API is temporarily down, retrying 10 times in 1 millisecond just hammers a broken server. Instead, `Queue` waits `2^1 = 2s`, `2^2 = 4s`, `2^3 = 8s`, ... (capped at `2^10 = 1024s`) between attempts.
- **Dead-Letter Queue**: Once `job.attempts == job.max_attempts`, the job moves to `.failed` with `last_error` preserved so you can inspect the bug, deploy a fix, and re-queue it with `retryFailed`.
- **Jobs Wait for `COMMIT`**: If you `dispatch` while a database transaction is open on the attached connection (`conn.begin(...)` or a raw `BEGIN`), the job row is written in that transaction and the job is **held**: no worker runs it until the transaction commits, and it disappears if the transaction rolls back. So a "send receipt" job never runs for an order that was never saved.

---

## Step 1: Registering Handlers, Dispatching Jobs & Reporting Live Progress

Here is a complete, runnable example connecting `Queue` to SQLite (`_lyn_jobs`) and `LiveHub` for real-time browser progress updates:

```zig
const std = @import("std");
const lyn = @import("lyn");

fn exportInvoicesJob(_: ?*anyopaque, jctx: *lyn.queue.JobContext) anyerror!void {
    try jctx.progress(10, "Opening billing records...", null);
    // Parse jctx.payload_json and process rows...
    try jctx.progress(60, "Generating CSV...", null);
    try jctx.progress(100, "Export ready", "{\"download\":\"/storage/invoices.csv\",\"rows\":412}");
}

fn onProgressPushToLive(raw_ctx: ?*anyopaque, job_id: u64, pct: u8, message: []const u8) void {
    const hub: *lyn.live.LiveHub = @ptrCast(@alignCast(raw_ctx.?));
    var ch_buf: [48]u8 = undefined;
    const ch = std.fmt.bufPrint(&ch_buf, "job:{d}", .{job_id}) catch return;
    var msg_buf: [256]u8 = undefined;
    const payload = std.fmt.bufPrint(&msg_buf, "{{\"percent\":{d},\"message\":\"{s}\"}}", .{ pct, message }) catch return;
    hub.notify(ch, payload) catch {};
}

pub fn runQueueDemo(
    allocator: std.mem.Allocator,
    conn: *lyn.db.Connection,
    hub: *lyn.live.LiveHub,
    now_sec: i64,
) !void {
    var q = lyn.queue.Queue.init(allocator);
    defer q.deinit();

    // Persist jobs in SQLite `_lyn_jobs` table
    try q.attachDb(conn);
    try q.register("export_invoices", exportInvoicesJob, null);
    q.setProgressListener(onProgressPushToLive, hub);

    // Dispatch with priority (higher runs first) and deduplication via unique_key
    const job_id = try q.dispatch("export_invoices", "{\"month\":\"2026-12\"}", .{
        .queue = "exports",
        .priority = 10,
        .delay_sec = 0,
        .max_attempts = 4,
        .unique_key = "export:invoices:2026-12",
    }, now_sec);

    // A second click with the same unique_key returns the SAME job_id instead of duplicating work!
    const duplicate_id = try q.dispatch("export_invoices", "{\"month\":\"2026-12\"}", .{
        .queue = "exports",
        .priority = 10,
        .unique_key = "export:invoices:2026-12",
    }, now_sec);
    std.debug.assert(job_id == duplicate_id);

    // Claim and run highest-priority ready job on the "exports" queue
    const did_work = try q.workNext("exports", now_sec);
    std.debug.assert(did_work);

    // Inspect recorded progress and stats
    if (q.jobProgress(job_id)) |prog| {
        std.debug.print("Job #{d}: {d}% — {s}\n", .{ prog.job_id, prog.percent, prog.message });
    }
    const st = q.stats(now_sec);
    std.debug.print("Completed: {d}, Failed: {d}\n", .{ st.completed, st.failed });
}
```

---

## Step 2: Retrying Dead-Lettered Jobs & Handling Delays

```zig
// Dispatch a delayed reminder to run 1 hour from now
const reminder_id = try q.dispatch("send_reminder", "{\"userId\":7}", .{
    .queue = "mail",
    .delay_sec = 3600,
    .max_attempts = 3,
}, now_sec);

// Inspect stats: job appears under `delayed` until `now_sec + 3600`
const st = q.stats(now_sec);
_ = .{ reminder_id, st.delayed };

// After fixing a bug that caused a job to exhaust max_attempts:
const requeued_one = q.retryFailed(42, now_sec); // retry specific job #42
const requeued_all = q.retryFailed(null, now_sec); // retry ALL failed jobs
_ = .{ requeued_one, requeued_all };
```

---

## Step 3: CLI Queue Operations

Inspect and run queues from your terminal:

```bash
./bin/lynz queue:status --queue default
./bin/lynz queue:work --queue default --stop-when-empty
./bin/lynz queue:failed --queue default
./bin/lynz queue:retry --queue default
```

Expected output from `queue:status`:

```text
Queue 'default': pending=0 delayed=0 running=0 completed=0 failed=0
```

You can also inspect queue counts visually inside **Lyn Studio (`/_lyn/studio`)** on the Queue tab (`GET /_lyn/studio/api/queue`).

---

## Complete API Reference (`src/queue/queue.zig`)

### `DispatchOptions`

| Field | Type / Default | Purpose |
| --- | --- | --- |
| `queue` | `[]const u8 = "default"` | Logical queue name (separate slow `"exports"` from fast `"mail"`). |
| `priority` | `i32 = 0` | Higher numbers run before lower numbers on the same queue. |
| `delay_sec` | `i64 = 0` | Seconds to wait before the job becomes eligible (`available_at_sec = now_sec + delay_sec`). |
| `max_attempts` | `u32 = 3` | Maximum executions before dead-lettering to `.failed`. |
| `unique_key` | `?[]const u8 = null` | If a `.pending` or `.running` job shares this key, `dispatch` returns its existing `job_id`. |

### `Queue` & `JobContext` Methods

| Method | Signature | Purpose |
| --- | --- | --- |
| `Queue.init(allocator)` / `deinit()` | constructor / cleanup | Allocates and cleans up jobs, handlers, and progress records. |
| `Queue.attachDb(conn)` | `!void` | Creates `"_lyn_jobs"` table in SQLite and persists dispatched jobs. |
| `Queue.register(name, fn_ptr, ctx)` | `!void` | Maps a job name to a `JobHandlerFn`. |
| `Queue.setProgressListener(fn_ptr, ctx)` | `void` | Registers a callback fired on every `reportProgress` / `jctx.progress` update. |
| `Queue.dispatch(name, payload_json, opts, now_sec)` | `!u64` | Enqueues (or deduplicates) a job and returns its `job_id`. Writes the `_lyn_jobs` row first; inside an open transaction the job is held until `COMMIT` and dropped on `ROLLBACK`. |
| `Queue.workNext(queue_name, now_sec)` | `!bool` | Claims highest-priority ready or lease-expired job, executes it, handles backoff/dead-letter, returns `true` if a job ran. |
| `Queue.reportProgress(job_id, pct, msg, status, result_json)` | `!void` | Updates clamped `0..100` progress entry and invokes progress listener. |
| `Queue.jobProgress(job_id)` | `?JobProgress` | Reads latest progress snapshot (`percent`, `message`, `status`, `result_json`). The `message` slice can be freed by a later progress update from another thread: use it on the worker's thread only. |
| `Queue.jobProgressAlloc(allocator, job_id)` | `!?JobProgress` | The same, with copies of the strings that you own. Use this one in request handlers. |
| `Queue.retryFailed(job_id: ?u64, now_sec)` | `usize` | Resets failed job(s) back to `.pending` with `attempts = 0`. |
| `Queue.keep_completed` | `usize = 1000` | How many completed jobs (and their progress) stay in memory. Failed jobs stay until you retry them. |
| `Queue.stats(now_sec)` | `QueueStats` | Counts `pending`, `delayed`, `running`, `completed`, and `failed`. |
| `JobContext.progress(pct, msg, result_json)` | `!void` | Convenience helper inside a `JobHandlerFn` to report progress. |

---

## Where Does Each Line Run?

| Piece | Runs On | Purpose |
| --- | --- | --- |
| `Queue`, `workNext`, `_lyn_jobs` | Native Zig Server / Worker | Executes jobs safely off the HTTP request path. |
| `lyn.liveChannel("job:42", ...)` | Browser JS (`live.js`) | Subscribes to progress notifications pushed by `onProgressPushToLive`. |

### What Reaches the Browser (Security)

- Job payloads (which may contain user emails, billing IDs, or file keys) stay inside `_lyn_jobs` on the server.
- Only the explicit `message` and `percent` you pass into `jctx.progress(...)` and push to `LiveHub` reach the browser — never embed stack traces or secrets in `progress` messages.

---

## Common Mistakes & Troubleshooting

### 1. Job fails immediately with `"No handler registered"`

The string passed to `q.dispatch("send_mail", ...)` must exactly match `q.register("send_mail", ...)`. Register all job handlers during app bootstrap before starting workers.

### 2. Double-clicked UI button creates duplicate exports

Always pass a deterministic `.unique_key` (for example `"export:user:42"`) in `DispatchOptions` so duplicate clicks reuse the active job ID cleanly.

### 3. A job dispatched in a transaction never runs

The transaction was rolled back (or is still open). Held jobs only become runnable after the outermost `commit()`. This is on purpose; see "Jobs Wait for `COMMIT`" above.

### 4. Passing `pct > 100` to `jctx.progress`

`reportProgress` clamps values with `@min(pct, 100)`, and `workNext` automatically marks `100%` (`"Completed"`) when your handler returns without error.

---

## Try It Yourself

1. Register a job handler that intentionally returns `error.TemporaryOutage` on its first call and succeeds on its second call (using a counter passed through `ctx`).
2. Dispatch it with `.max_attempts = 3` at `now_sec = 1000`, run `workNext` at `1000` (verify it becomes `delayed` due to the 2-second backoff), then run `workNext` at `1003` and verify `stats(1003).completed == 1`.

## Next Steps

- [Scheduled Tasks & Cron](schedule.md) — automatically dispatch recurring jobs on a 5-field cron schedule.
- [Realtime `live()` Subscriptions, Broadcast & Events](live.md) — stream `job:<id>` progress straight to `.lynz` components.
- [Mail & Component HTML Emails](mail.md) — move transactional emails onto your `"mail"` queue.
