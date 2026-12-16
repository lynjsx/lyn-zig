# Scheduled Tasks & Cron (`src/schedule/schedule.zig`)

Lyn-Zig ships a zero-dependency 5-field cron expression evaluator (`minute hour day month weekday`) and `Scheduler` with overlap prevention.

## Defining Scheduled Tasks

```zig
fn sendDailyDigest(_: ?*anyopaque) !void {
    // dispatch mail or cleanup job
}

var sched = lyn.schedule.Scheduler.init(allocator);
defer sched.deinit();

const task = try sched.call("daily_digest", "0 9 * * 1-5", sendDailyDigest, null);
_ = task.noOverlap(); // skips overlapping ticks while running

// Fluent presets:
_ = task.everyMinute();
_ = task.everyFiveMinutes();
_ = task.hourly();
_ = task.daily();
_ = task.weekdays();
```

## Cron Syntax Supported

- Wildcards: `*`
- Steps: `*/5`, `*/15`, `0-30/10`
- Ranges: `1-5` (Mon–Fri)
- Lists: `0,15,30,45`

## Evaluating & Running

```zig
const dt = lyn.schedule.CronExpression.fromEpochSec(now_sec);
const executed = try sched.runDue(dt);
```

CLI commands:

```bash
./bin/lynz schedule:list
./bin/lynz schedule:run
./bin/lynz schedule:work
```
