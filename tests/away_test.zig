//! An app whose database can't be used when it starts: it runs all the same, Studio says why, and everything works once
//! the file is back, without a restart and with the roles as the setup and the Admin Console left them.
const std = @import("std");
const lyn = @import("lyn");
const Site = @import("pages_test.zig").Site;

const serve = lyn.lynz.serve;
const T = std.testing;
const io = std.testing.io;
const none: struct {} = .{};

const spec: serve.Spec = .{ .lyn_json = "{\"name\":\"Away\",\"database\":\"data/app.sqlite\"}", .setup = setup };

fn setup(s: *serve.Setup) !void {
    try s.permissions.saveRole("editor", "Editor", "", &.{"notes.*"});
    try s.useUsers(.{});
    try s.permissions.saveRole("printer", "Printer", "", &.{"notes.print"});
    try s.queue.on("counts", counts);
    _ = (try s.scheduler.call("tidy", "0 0 31 2 *", tidy, null)).noOverlap();
}

fn counts(_: *lyn.queue.JobContext, _: struct { n: i64 }) !void {}

fn tidy(_: ?*anyopaque) !void {}

const Away = enum {
    /// A folder stands where the file was
    folder,
    /// So does a file that is no database
    text,
    /// The file is there, and the table for the jobs can't be made in it
    view,

    fn why(self: Away) []const u8 {
        return switch (self) {
            .folder => "unable to open database file",
            .text => "file is not a database",
            .view => "Cannot add a column to a view",
        };
    }

    fn begin(self: Away, x: *Site) !void {
        if (self == .view) return change(x, "ALTER TABLE \"_lyn_jobs\" RENAME TO kept; CREATE VIEW \"_lyn_jobs\" AS SELECT 1 AS id");
        try x.tmp.dir.rename("data/app.sqlite", x.tmp.dir, "data/kept.sqlite", io);
        if (self == .text) return x.write("data/app.sqlite", "A text, and longer than the hundred bytes that the header of a database's file has: it is no database.");
        try x.tmp.dir.createDirPath(io, "data/app.sqlite");
    }

    fn end(self: Away, x: *Site) !void {
        if (self == .view) return change(x, "DROP VIEW \"_lyn_jobs\"; ALTER TABLE kept RENAME TO \"_lyn_jobs\"");
        try if (self == .text) x.tmp.dir.deleteFile(io, "data/app.sqlite") else x.tmp.dir.deleteDir(io, "data/app.sqlite");
        try x.tmp.dir.rename("data/kept.sqlite", x.tmp.dir, "data/app.sqlite", io);
    }

    fn change(x: *Site, sql: []const u8) !void {
        var conn = try lyn.db.Connection.openSqlite(T.allocator, try std.fs.path.join(x.a(), &.{ x.dir, "data/app.sqlite" }), false);
        defer conn.deinit();
        try conn.exec(sql);
    }
};

/// What an action of the tools answers when it can't: the status, and what it says.
fn refused(x: *Site, status: u16, path: []const u8, body: []const u8, why: []const u8) !void {
    const got = try x.ask(if (body.len > 0) "POST" else "GET", try std.fmt.allocPrint(x.a(), "/_lyn/{s}", .{path}), &.{
        .{ "X-Lyn-Studio", "1" }, .{ "X-Lyn-Admin", "1" }, .{ "Sec-Fetch-Site", "same-origin" }, .{ "Content-Type", "application/json" },
    }, body);
    errdefer std.debug.print("{s}: {d} {s}\n", .{ path, got.status, got.body });
    try T.expectEqual(status, got.status);
    try T.expectEqualStrings(why, (try x.field(got, "error")).string);
}

/// The permissions that a role has, one after the other.
fn permissionsOf(x: *Site, role: []const u8) ![]const u8 {
    for ((try x.field(try x.api("admin", "rbac", null), "roles")).array.items) |r| {
        if (!std.mem.eql(u8, r.object.get("slug").?.string, role)) continue;
        var out: std.ArrayList(u8) = .empty;
        for (r.object.get("permissions").?.array.items) |p| try out.print(x.a(), "{s} ", .{p.string});
        return out.items;
    }
    return "no such role";
}

test "an app whose database can't be used when it starts, and what it does once the file is back" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    T.log_level = .err;
    defer T.log_level = .warn;
    for (std.enums.values(Away)) |away| {
        errdefer std.debug.print("{s}\n", .{@tagName(away)});
        var x: Site = undefined;
        try x.init(&spec, &.{ .{ "data/keep.txt", "" }, .{ ".env", "APP_KEY=0123456789abcdef0123456789abcdef\n" } });
        defer x.deinit();
        try T.expectEqualStrings("", x.said);
        // Somebody at the console takes a permission away from the setup's first role, and a job waits
        try x.host.?.db.?.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT); INSERT INTO users VALUES (1, 'Ada', 'ada@example.com', 'admin', 'x')");
        x.cookie = (try x.api("admin", "dev-login", .{ .id = "1" })).cookie;
        _ = try x.api("admin", "rbac/roles", .{ .id = "editor", .name = "Editor", .description = "", .permissions = .{"notes.view"} });
        try T.expectEqualStrings("notes.view ", try permissionsOf(&x, "editor"));
        _ = try lyn.queue.dispatch(x.a(), "counts", .{ .n = 1 }, .{});
        const cookie = x.cookie;
        x.stop();
        x.cookie = "";

        try away.begin(&x);
        try x.start();
        const why = away.why();
        try T.expectEqualStrings(try std.fmt.allocPrint(x.a(), "warning: the database {s}/data/app.sqlite {s}: {s}\n", .{ x.dir, if (away == .view) "can't be used" else "could not be opened", why }), x.said);
        // Twice: nothing of the first try is left
        for (0..2) |_| {
            const overview = try x.api("studio", "overview", null);
            try T.expect(!(try x.field(overview, "dbConnected")).bool);
            for ([_][]const u8{ "routes", "graph", "live", "schedules", "mail", "diagnostics", "profiler" }) |action| _ = try x.api("studio", action, null);
            for ([_][]const u8{ "studio/api/db/tables", "studio/api/queue", "studio/api/impersonation" }) |path| try refused(&x, 500, path, "", why);
            try refused(&x, 500, "studio/api/queue/work", "{}", why);
            // The console asks the accounts, which are away unless it is only the jobs' table
            if (away != .view) {
                const closed = "The app's accounts can't be read from its database, so nobody can come in. The app's log says why.";
                for ([_][]const u8{ "dev-login", "login" }) |way| try refused(&x, 503, try std.fmt.allocPrint(x.a(), "admin/api/{s}", .{way}), "{\"id\":\"1\",\"username\":\"ada@example.com\",\"password\":\"x\"}", closed);
                try refused(&x, 503, "admin/api/schema", "", closed);
                for ([_][]const u8{ "", "/login" }) |at| for ([_][]const u8{ "", cookie }) |c| {
                    const page = try x.ask("GET", try std.fmt.allocPrint(x.a(), "/_lyn/admin{s}", .{at}), &.{.{ "Cookie", c }}, "");
                    errdefer std.debug.print("{s}: {d} {s}\n", .{ at, page.status, page.body });
                    try T.expectEqual(@as(u16, 403), page.status);
                    try T.expect(std.mem.indexOf(u8, page.body, "read from its database") != null);
                    try T.expect(std.mem.indexOf(u8, page.body, why) == null);
                };
            }
            const run = try x.api("studio", "schedules/run", .{ .id = (try x.field(try x.api("studio", "schedules", null), "tasks.0.id")) });
            try T.expectEqualStrings(why, (try x.field(run, "error")).string);
            try T.expectEqual(@as(u16, 404), (try x.ask("GET", "/nothing", &.{}, "")).status);
        }
        // A role that somebody would change now is an error, and not one that is forgotten later
        const h = x.host.?;
        try T.expectError(error.SqliteOpenFailed, h.perms.saveRole("later", "Later", "", &.{"x"}));
        try T.expect(!h.perms.roles.contains("later"));

        try away.end(&x);
        const overview = try x.api("studio", "overview", null);
        try T.expect((try x.field(overview, "dbConnected")).bool);
        try T.expectEqual(@as(i64, 1), (try x.field(try x.api("studio", "queue", null), "stats.pending")).integer);
        _ = try x.api("studio", "queue/work", none);
        try T.expectEqual(@as(i64, 0), (try x.field(try x.api("studio", "queue", null), "stats.pending")).integer);
        const run = try x.api("studio", "schedules/run", .{ .id = (try x.field(try x.api("studio", "schedules", null), "tasks.0.id")) });
        try T.expectEqualStrings("ran", (try x.field(run, "status")).string);
        // Who was signed in still is; the console's word about the first role counts, and the second one is saved
        x.cookie = cookie;
        try T.expectEqualStrings("notes.view ", try permissionsOf(&x, "editor"));
        try T.expectEqualStrings("notes.print ", try permissionsOf(&x, "printer"));
        _ = try x.api("admin", "rbac/roles", .{ .name = "New", .description = "", .permissions = .{"notes.view"} });
        const roles = try h.db.?.query(x.a(), "SELECT group_concat(id, ' ') AS ids FROM (SELECT id FROM lyn_roles ORDER BY id)", &.{});
        try T.expectEqualStrings("editor new printer", roles.rows.items[0].getText("ids").?);
    }
}

test "an app that is started with its migrations says which one fails, and doesn't start" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(T.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer T.allocator.free(dir);
    const plain: serve.Spec = .{ .lyn_json = "{}" };
    for ([_]struct { []const u8, []const u8 }{
        .{ "CREATE TABLE b (id INTEGER)", "" },
        .{ "INSERT INTO nowhere VALUES (1)", "the migration 002_b.sql failed: no such table: nowhere (SqlExecFailed)\n" },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "001_a.sql", .data = "CREATE TABLE a (id INTEGER);" });
        try tmp.dir.writeFile(io, .{ .sub_path = "002_b.sql", .data = case[0] });
        var out: std.Io.Writer.Allocating = .init(T.allocator);
        defer out.deinit();
        const host = try serve.Host.create(T.allocator, io, &plain, .{ .env_text = "DB_PATH=:memory:\n", .migrate = true, .migrations = dir }, &out.writer);
        defer if (host) |h| h.destroy();
        try T.expectEqualStrings(case[1], out.written());
        try T.expectEqual(case[1].len == 0, host != null);
    }
}
