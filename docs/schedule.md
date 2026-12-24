# Scheduled Tasks & Cron

## What You'll Learn

Every production web app needs recurring maintenance: pruning expired sessions every hour, sending weekday morning digests, syncing external inventory every 5 minutes, or archiving old records at midnight.

Instead of scattering fragile system `crontab` entries across servers, Lyn-Zig ships a zero-dependency **5-field Cron Evaluator & Scheduler (`src/schedule/schedule.zig`)** right inside your Zig binary. In this guide you will learn:

1. How to read and write standard 5-field cron expressions (`minute hour day month weekday`).
2. How `CronExpression.isDue` and `CronExpression.fromEpochSec` evaluate schedules in UTC.
3. How to register tasks on `Scheduler` using fluent helpers (`everyMinute`, `everyFiveMinutes`, `hourly`, `daily`, `weekdays`).
4. How `noOverlap()` prevents a slow task from colliding with itself on the next minute tick.
5. How to run and inspect schedules from the CLI (`schedule:list`, `schedule:run`, `schedule:work`).

### Plain-English Mental Model: Reading a 5-Field Cron Expression

A cron expression has **five space-separated fields**:

```text
┌───────────── minute (0–59)
│ ┌─────────── hour (0–23)
│ │ ┌───────── day of month (1–31)
│ │ │ ┌─────── month (1–12)
│ │ │ │ ┌───── day of week (0 = Sunday .. 6 = Saturday; 7 is Sunday too)
│ │ │ │ │
* * * * *
```

Supported field syntax in `src/schedule/schedule.zig`:

| Syntax | Example | Meaning |
| --- | --- | --- |
| `*` | `* * * * *` | Matches every valid value in that field (every minute). |
| Exact number | `30 8 * * *` | Runs at 08:30 every day. |
| Step `*/N` | `*/15 * * * *` | Runs every 15 minutes (`0, 15, 30, 45`). |
| Range `A-B` | `0 9 * * 1-5` | Runs at 09:00 Monday through Friday. |
| Stepped range `A-B/N` | `0 8-18/2 * * 1-5` | Runs at 08:00, 10:00, 12:00, 14:00, 16:00, 18:00 on weekdays. |
| From `A` to the end `A/N` | `5/15 * * * *` | Runs at `:05`, `:20`, `:35` and `:50`. |
| Comma list `A,B,C` | `0,30 * * * *` | Runs at `:00` and `:30` of every hour. |

With both a day of the month and a weekday, either is enough, as in cron: `0 0 1 * 1` runs on the first of the month and on every Monday. When one of them begins with `*`, both must hold.

---

## Scheduled Tasks in a `lynz` Project

Name the tasks in the setup file. Times are UTC.

```zig
// app/boot.zig
const std = @import("std");
const lyn = @import("lyn");

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    _ = (try s.scheduler.call("prune", "", prune, s.auth)).dailyAt("03:30").noOverlap();
    _ = (try s.scheduler.call("digest", "0 9 * * 1-5", digest, null)).noOverlap();
}

fn prune(raw: ?*anyopaque) !void {
    const auth: *lyn.auth.AuthManager = @ptrCast(@alignCast(raw.?));
    _ = auth.pruneExpired(lyn.running.nowSec());
}

fn digest(_: ?*anyopaque) !void {
    const a = std.heap.smp_allocator;
    a.free(try lyn.queue.dispatch(a, "export_invoices", .{ .month = "2026-12" }, .{ .unique_key = "digest" }));
}
```

```bash
lynz schedule:list             # the tasks and their rules
lynz schedule:work             # runs them every minute, until Ctrl-C
lynz schedule:run              # once: what is due this minute (for a system crontab); ends with 1 when a task fails
lynz schedule:run digest       # one task, now
```

With a `DB_PATH`, a task runs once for each minute it is due, however many processes run the schedule. `noOverlap()` is a lock in the database: a run is skipped while the one before it is still going, also on another process.

`lynz serve --work` runs the schedule inside the server; `./dist/app schedule:work` does it without `lynz`.

A task whose expression can't be read (`"0 25 * * *"`) is named when the app starts and never runs by itself; the others do. In development, **Activity → Schedules** in [Lyn Studio](studio.md#live-events-scheduled-tasks-and-mail) shows when each task runs next and how its last run went, and runs one when you ask.

Without a database, `noOverlap()` holds in one process only. The jobs that a task queues are in the memory of that process then: `lynz schedule:run` runs those that are due before it ends, and a job with a delay is lost with it.

---

## The Library: Registering Scheduled Tasks in Your Own Binary

Pair `Scheduler` with `lyn.auth.AuthManager` (session pruning) or `lyn.queue.Queue` (dispatching heavy work so each cron tick finishes in milliseconds):

```zig
const std = @import("std");
const lyn = @import("lyn");

fn pruneSessionsTask(raw_ctx: ?*anyopaque) anyerror!void {
    const auth_mgr: *lyn.auth.AuthManager = @ptrCast(@alignCast(raw_ctx.?));
    // Prune expired sessions using current epoch seconds
    _ = auth_mgr.pruneExpired(1700000000);
}

fn dispatchDigestTask(raw_ctx: ?*anyopaque) anyerror!void {
    const q: *lyn.queue.Queue = @ptrCast(@alignCast(raw_ctx.?));
    _ = try q.dispatch("weekday_digest", "{}", .{
        .queue = "mail",
        .unique_key = "weekday-digest",
    }, 1700000000);
}

pub fn runSchedulerTick(
    allocator: std.mem.Allocator,
    auth_mgr: *lyn.auth.AuthManager,
    q: *lyn.queue.Queue,
    now_epoch_sec: i64,
) !usize {
    var sched = lyn.schedule.Scheduler.init(allocator);
    defer sched.deinit();

    // 1. Fluent helper + overlap lock
    const prune = try sched.call("prune_sessions", "* * * * *", pruneSessionsTask, auth_mgr);
    _ = prune.hourly().noOverlap();

    // 2. Explicit 5-field cron expression
    const digest = try sched.call("weekday_digest", "0 9 * * 1-5", dispatchDigestTask, q);
    _ = digest.noOverlap();

    // Convert Unix epoch seconds to UTC DateTimeParts and run every due task
    const now_dt = lyn.schedule.CronExpression.fromEpochSec(now_epoch_sec);
    return sched.runDue(now_dt);
}
```

### How `noOverlap()` Works

A tick that comes while the task still runs skips it, instead of stacking up duplicate work. After `Scheduler.attachDb(conn)` the lock is a row of `_lyn_schedule` that the process renews while the task runs, so it holds between processes and ends if the process dies.

---

## A System Crontab Instead of `schedule:work`

```cron
* * * * * cd /srv/my-app && ./dist/app schedule:run >> /var/log/my-app-schedule.log 2>&1
```

Use one or the other. If both run, a task still runs once a minute, as long as the app has a `DB_PATH`.

---

## Complete API Reference (`src/schedule/schedule.zig`)

### `DateTimeParts` & `CronExpression`

| Symbol | Signature / Fields | Purpose |
| --- | --- | --- |
| `DateTimeParts` | `{ minute: u8, hour: u8, day: u8, month: u8, weekday: u8 }` | Breakdown of a UTC timestamp (`weekday`: `0` = Sun .. `6` = Sat). |
| `CronExpression.valid()` | `bool` | Whether it is an expression: 5 fields, with numbers, ranges and steps that fit. |
| `CronExpression.isDue(dt)` | `bool` | Evaluates a 5-field cron string against `DateTimeParts`. Returns `false` on malformed expressions (more/fewer than 5 fields, step `0`, or invalid ranges). |
| `CronExpression.next(after)` | `?i64` | The start of the next minute after `after` (Unix epoch seconds) in which it is due; `null` when there is none within eight years. |
| `CronExpression.fromEpochSec(epoch_sec)` | `DateTimeParts` | Converts Unix epoch seconds (`i64`) into UTC `DateTimeParts`. |

### `ScheduledTask` Fluent Helpers

| Method | Cron Expression Set | Meaning |
| --- | --- | --- |
| `everyMinute()` | `"* * * * *"` | Every minute |
| `everyFiveMinutes()` | `"*/5 * * * *"` | Minutes `0, 5, 10, ..., 55` |
| `hourly()` | `"0 * * * *"` | Top of every hour (`:00`) |
| `daily()` | `"0 0 * * *"` | Daily at `00:00` UTC |
| `dailyAt("03:30")` | `"30 3 * * *"` | Daily at that time, UTC |
| `weekdays()` | `"0 9 * * 1-5"` | Monday–Friday at `09:00` UTC |
| `noOverlap()` | sets `without_overlapping = true` | Skips a run while the one before it is still going |
| `description = "..."` | (a field) | What it is for, in `lynz schedule:list` and in Studio |

### `Scheduler` Methods

| Method | Signature | Purpose |
| --- | --- | --- |
| `Scheduler.init(allocator)` / `deinit()` | constructor / cleanup | Initializes and frees the task list. |
| `Scheduler.call(name, cron_expr, cb, ctx)` | `!*ScheduledTask` | Registers a `TaskFn` and returns a pointer for fluent chaining. |
| `Scheduler.attachDb(conn)` | `!void` | Shares the runs and the locks with every process that has this database. |
| `Scheduler.tick(io, now_sec)` | `!usize` | Starts what is due this minute, once among all processes. |
| `Scheduler.work(io, stop)` | `!void` | Ticks every minute until `stop` is set. |
| `Scheduler.runNow(io, name, now_sec)` | `!bool` | Starts one task now, due or not; `false` without a task of that name, `error.StillRunning` while `noOverlap()` keeps it. `finish(io)` waits for its end. |
| `Scheduler.failures` | atomic `usize` | How many runs failed since the start. The log says why. |
| `Scheduler.runDue(dt)` | `!usize` | Runs every due (and non-overlapping) task here and now, and returns how many executed. |

---

## Where Does Each Line Run?

| Feature | Runs On | Notes |
| --- | --- | --- |
| `CronExpression`, `Scheduler`, `runDue` | Native Zig Server / Background Daemon | Strictly server-side; never compiled to browser JS. |

### What Reaches the Browser (Security)

- Scheduled tasks never expose HTTP endpoints by themselves. If you want an operator to trigger a maintenance task manually from the browser, wrap it behind an authenticated `//lyn:admin type=action` panel protected by `//lyn:auth admin`.

---

## Common Mistakes & Troubleshooting

### 1. Using a 6-field cron expression (with seconds)

`CronExpression.isDue` strictly parses **5 fields** (`minute hour day month weekday`) and returns `false` if a 6th token is present.

```zig
// WRONG: 6 fields -> always returns false
const bad = lyn.schedule.CronExpression{ .expr = "0 */5 * * * *" };

// CORRECT: 5 fields -> every 5 minutes
const good = lyn.schedule.CronExpression{ .expr = "*/5 * * * *" };
```

### 2. Confusing UTC with local timezone

`CronExpression.fromEpochSec` computes UTC (`0 9 * * 1-5` runs at 09:00 UTC). Convert local business hours to UTC before writing your cron expression.

### 3. Nothing runs the tasks

`lynz serve` alone doesn't: start it with `--work`, keep `lynz schedule:work` running, or have cron call `schedule:run` every minute.

---

## Try It Yourself

1. Write a Zig `test "..."` that tests `CronExpression{ .expr = "0,30 9-17 * * 1-5" }` against three `DateTimeParts` structs: Monday 09:30 (`true`), Monday 09:15 (`false`), and Sunday 09:30 (`false`).
2. Register a task with `.noOverlap()`, set `sched.tasks.items[0].running = true`, call `runDue`, and confirm `0` tasks execute.
3. Run `zig build test`.

## Next Steps

- [Durable Job Queue & Live Progress](queue.md) — dispatch heavy scheduled work into durable background workers.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — expose manual operational triggers with danger confirmation prompts.
- [Microservices & `--split` Mode](microservices.md) — run dedicated workers alongside your web gateway.
