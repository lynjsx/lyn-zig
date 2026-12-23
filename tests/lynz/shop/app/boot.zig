//! The setup of an app with something in every section of Studio and of the Admin Console: `tests/pages_test.zig` runs
//! their pages with what this app answers.
const std = @import("std");
const lyn = @import("lyn");

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    try s.db.?.exec(
        \\CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT);
        \\INSERT OR IGNORE INTO users VALUES (1, 'Ada', 'ada@example.com', 'admin', 'x'), (2, 'Bob', 'bob@example.com', 'editor', 'x'), (3, 'Cy', 'cy@example.com', 'viewer', 'x');
    );
    try s.useUsers(.{});
    try s.app.use("timing", passOn, null);
    try s.cache.put("cards.all", "[1,2]", 60);
    try s.cache.put("cards.kept", "[1]", null);

    try s.queue.on("fails", fails);
    try s.queue.on("counts", counts);

    const clean = try s.scheduler.call("clean-up", "", nothing, null);
    clean.description = "Old <files> go";
    _ = clean.dailyAt("03:00");
    _ = try s.scheduler.call("report", "0 0 31 2 *", report, null);
    _ = try s.scheduler.call("odd", "not a cron", nothing, null);

    try s.live.channel("orders", null, null);
    try s.live.channel("orders:*", null, null);

    try s.admin.registerGroup(.{ .name = "Cards", .icon = "tasks", .order = 1, .description = "Every card" });
    try s.admin.register(.{ .id = "rebuild", .group = "Maintenance", .title = "Rebuild the index", .panel_type = .action, .handler = rebuild });
}

fn passOn(_: ?*anyopaque, req: *lyn.Request, next: lyn.middleware.NextFn, next_ctx: ?*anyopaque) anyerror!lyn.Response {
    return next(next_ctx, req);
}

const Numbered = struct { n: i64 };

fn fails(_: *lyn.queue.JobContext, _: Numbered) !void {
    return error.NoPaper;
}

fn counts(job: *lyn.queue.JobContext, _: Numbered) !void {
    try job.progress(50, "Half", null);
}

fn nothing(_: ?*anyopaque) !void {}

fn report(_: ?*anyopaque) !void {
    return error.NoSpaceLeft;
}

fn rebuild(_: ?*anyopaque, a: std.mem.Allocator, _: *lyn.Request, _: std.json.Value) anyerror![]u8 {
    return a.dupe(u8, "{\"ok\":true}");
}
