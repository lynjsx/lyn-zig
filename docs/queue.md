# Durable Job Queue & Live Progress

## What You'll Learn

Some work takes too long to finish inside an HTTP request: generating a 50,000-row CSV export, resizing uploaded images, sending 200 invitation emails, or calling a slow external billing API. If you run those directly in a web handler, users stare at a spinning browser tab and requests time out.

Lyn-Zig's built-in **Durable Job Queue (`src/queue/queue.zig`)** moves slow tasks off the HTTP thread with zero external brokers required. In this guide you will learn:

1. How `Queue` stores jobs in memory or durably in SQLite (`_lyn_jobs`).
2. How priority queues, delayed execution (`delay_sec`), and `unique_key` deduplication work.
3. How **crash-safe 5-minute worker leases**, **exponential backoff retries** (`2^attempts` seconds), and **dead-letter recovery** (`retryFailed`) keep jobs reliable.
4. How a component shows the live `0`–`100%` progress of a job (`lyn.liveJob`).
5. How to run and look after the jobs from the CLI (`queue:work`, `queue:status`, `queue:failed`, `queue:retry`, `queue:forget`).

### Plain-English Mental Model: Why Leases & Backoff Matter

- **Worker Lease**: A worker holds a job under a 5-minute lease, which it renews while the handler runs, so a long job stays its own. If the worker dies, the lease runs out and another worker takes the job: a job may run twice, so make its work safe to repeat. When the database refuses to write down how a job ended (it is busy, or its disk is full), the worker remembers it and tries again before each job, for as long as it lives: this job doesn't run again, and other jobs go on. A worker that stops tries for up to 30 seconds more (`Queue.keep_result_sec`), then the log names the job, which can run again.
- **Exponential Backoff**: If a third-party email API is temporarily down, retrying 10 times in 1 millisecond just hammers a broken server. Instead, `Queue` waits `2^1 = 2s`, `2^2 = 4s`, `2^3 = 8s`, ... (capped at `2^10 = 1024s`) between attempts.
- **Dead-Letter Queue**: Once `job.attempts == job.max_attempts`, the job moves to `.failed` with `last_error` preserved so you can inspect the bug, deploy a fix, and re-queue it with `retryFailed`. A page that follows the job reads only "The job failed": the reason is in Studio, in `lynz queue:failed` and in the log.
- **Jobs Wait for `COMMIT`**: If you `dispatch` while a database transaction is open on the attached connection (`conn.begin(...)` or a raw `BEGIN`), the job row is written in that transaction and the job is **held**: no worker runs it until the transaction commits, and it disappears if the transaction rolls back. So a "send receipt" job never runs for an order that was never saved.

---

## Jobs in a `lynz` Project

A job is a function that gets its arguments as a struct. `lynz make:job ExportInvoices` writes one and registers it.

```zig
// app/jobs/invoices.zig
const lyn = @import("lyn");

pub const Args = struct { month: []const u8 };

pub fn run(job: *lyn.queue.JobContext, args: Args) !void {
    try job.progress(10, "Reading invoices", null);
    // ... the slow work for args.month ...
    _ = args;
    try job.progress(100, "Ready", "{\"rows\":412}");
}
```

```zig
// app/boot.zig
const lyn = @import("lyn");
pub const invoices = @import("jobs/invoices.zig");

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    try s.queue.on("export_invoices", invoices.run);
}
```

`lyn.queue.dispatch` queues it and returns a signed reference. `lyn.liveJob(ref)` shows that job: `status` (`pending`, `running`, `completed`, `failed`), `percent`, `message`, `result` (JSON text) and `found`.

```zig
// ui/pages/export.lynz
const std = @import("std");
const lyn = @import("lyn");

//lyn:auth
pub fn startExport(allocator: std.mem.Allocator, req: *lyn.Request) ![]const u8 {
    return lyn.queue.dispatch(allocator, "export_invoices", .{ .month = "2026-12" }, .{
        .owner = req.user_id, // only this user may follow it
        .unique_key = "export:2026-12", // a second click gets the same job
    });
}

pub fn ExportPage() lyn.Node {
    var ref = lyn.state("");
    var job = lyn.liveJob(ref);
    return (
        <main>
            <button onClick={() => ref = startExport()}>Export</button>
            <p>{job.status} {job.percent}% {job.message}</p>
        </main>
    );
}
```

With an `.owner`, only that signed-in user can follow the job; without one, anybody who has the reference can.

Jobs run in a worker, which is the same app in another process. They are kept in the database at `DB_PATH`, so they survive a restart.

```bash
lynz queue:work                          # development: next to lynz serve
lynz serve --work                        # or in the server itself
./dist/app queue:work --threads 4        # production, with the program of lynz build
```

Without a `DB_PATH` jobs are in memory, and the server always runs them itself.

---

## The Library: Handlers, Dispatching & Progress in Your Own Binary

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

## Retrying Failed Jobs & Handling Delays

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
const requeued_one = try q.runAgain(42, now_sec); // retry specific job #42
const requeued_all = try q.runAgain(null, now_sec); // retry ALL failed jobs
_ = .{ requeued_one, requeued_all };
```

---

## CLI Queue Operations

These commands build the app and run it on its own database, so they see its real jobs:

```bash
lynz queue:work --queue default,mail --threads 2   # Ctrl-C: the jobs at work end first
lynz queue:work --stop-when-empty                  # for a cron job or CI; ends with 1 when the database can't be used
lynz queue:status
lynz queue:failed                                  # number, name, tries and last error
lynz queue:retry 42                                # or --all
lynz queue:forget 42                               # or --all
```

On a server without `lynz`, `./dist/app` takes the same commands. The Database tab of [Lyn Studio](studio.md) shows the jobs, and runs, retries and forgets them.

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
| `owner` | `?[]const u8 = null` | The user the job belongs to. Only that user may follow it with `lyn.liveJob`. |

### `Queue` & `JobContext` Methods

| Method | Signature | Purpose |
| --- | --- | --- |
| `Queue.init(allocator)` / `deinit()` | constructor / cleanup | Allocates and cleans up jobs, handlers, and progress records. |
| `Queue.attachDb(conn)` | `!void` | Keeps the jobs in the `"_lyn_jobs"` table from now on: every process with this database sees them. |
| `Queue.on(name, f)` | `!void` | Maps a job name to `fn (job: *JobContext, args: Args) !void`; the payload is parsed as `Args`. |
| `Queue.register(name, fn_ptr, ctx)` | `!void` | Maps a job name to a `JobHandlerFn`. |
| `Queue.setProgressListener(fn_ptr, ctx)` | `void` | Registers a callback fired on every `reportProgress` / `jctx.progress` update. |
| `Queue.dispatch(name, payload_json, opts, now_sec)` | `!u64` | Enqueues (or deduplicates) a job and returns its `job_id`. Writes the `_lyn_jobs` row first; inside an open transaction the job is held until `COMMIT` and dropped on `ROLLBACK`. |
| `Queue.workNext(queue_name, now_sec)` | `!bool` | Claims highest-priority ready or lease-expired job, executes it, handles backoff/dead-letter, returns `true` if a job ran. `error.ResultNotKept` when the job ran and the database didn't take how it ended: the queue tries that again at the next call. |
| `Queue.reportProgress(job_id, pct, msg, status, result_json)` | `!void` | Updates clamped `0..100` progress entry and invokes progress listener. |
| `Queue.jobProgress(job_id)` | `?JobProgress` | Reads latest progress snapshot (`percent`, `message`, `status`, `result_json`). The `message` slice can be freed by a later progress update from another thread: use it on the worker's thread only. |
| `Queue.jobProgressAlloc(allocator, job_id)` | `!?JobProgress` | The same, with copies of the strings that you own. Use this one in request handlers. |
| `Queue.runAgain(job_id: ?u64, now_sec)` | `!usize` | Resets failed job(s) back to `.pending` with `attempts = 0`. `retryFailed` is the same without an error: `0` also when the database can't be reached. |
| `Queue.forgetFailed(job_id: ?u64)` | `!usize` | Deletes failed job(s). |
| `Queue.runWorker(io, opts)` | `!usize` | Works until it is told to stop (or, with `.stop_when_empty`, until nothing is ready), renewing leases. With `.stop_when_empty` an error when the database couldn't be asked, or didn't take how a job ended. |
| `Queue.keep_completed` | `usize = 1000` | How many completed jobs (and their progress) are kept. Failed jobs stay until you retry or forget them. |
| `Queue.countsOf(queue: ?[]const u8, now_sec)` | `!QueueStats` | Counts `pending`, `delayed`, `running`, `completed`, and `failed` of one queue, or of all with `null`. `stats(now_sec)` counts all without an error: zeros also when the database can't be reached. |
| `JobContext.progress(pct, msg, result_json)` | `!void` | Convenience helper inside a `JobHandlerFn` to report progress. |

---

## Where Does Each Line Run?

| Piece | Runs On | Purpose |
| --- | --- | --- |
| `Queue`, `workNext`, `_lyn_jobs` | Native Zig Server / Worker | Executes jobs safely off the HTTP request path. |
| `lyn.liveJob(ref)` | Browser JS (`live.js`) | Follows one job; the server checks the reference and the owner on every poll. |

### What Reaches the Browser (Security)

- Job payloads (which may contain user emails, billing IDs, or file keys) stay inside `_lyn_jobs` on the server.
- A component that follows a job gets its status and the `percent`, `message` and result you give to `progress(...)`: put no secrets there. The text of an error is never sent.

---

## Common Mistakes & Troubleshooting

### 1. Job fails immediately with `"No handler registered"`

The string passed to `dispatch("send_mail", ...)` must exactly match the name given to `s.queue.on("send_mail", ...)`. Register every job in the setup file: the worker runs the same setup.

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
