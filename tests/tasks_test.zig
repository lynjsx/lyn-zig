//! Studio's Schedules and Mail over an app that really runs: `lynz serve`, the processes that Run now starts, and the
//! commands of a scheduler and a queue worker beside it.
const std = @import("std");
const builtin = @import("builtin");
const lyn = @import("lyn");
const apps = @import("apps_test.zig");

const T = std.testing;
const io = std.testing.io;
const Value = std.json.Value;
const Place = apps.Place;
const holds = apps.holds;

const none: struct {} = .{};

/// A task writes a line into notes.txt of the folder it runs in; `busy` and `still` go on until there is a file `go`.
const boot =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    \\    s.mailer.default_from = "shop@example.com";
    \\    _ = try s.scheduler.call("who", "* * * * *", who, null);
    \\    _ = try s.scheduler.call("exits", "0 0 31 2 *", exits, null);
    \\    _ = (try s.scheduler.call("crashes", "0 0 31 2 *", crashes, null)).noOverlap();
    \\    _ = (try s.scheduler.call("busy", "0 0 31 2 *", busy, null)).noOverlap();
    \\    _ = try s.scheduler.call("still", "0 0 31 2 *", busy, null);
    \\    _ = try s.scheduler.call("clears", "0 0 31 2 *", clears, null);
    \\}
    \\
    \\fn note(comptime text: []const u8, args: anytype) !void {
    \\    const io = lyn.running.io.?;
    \\    var buf: [500]u8 = undefined;
    \\    const f = try std.Io.Dir.cwd().createFile(io, "notes.txt", .{ .truncate = false });
    \\    defer f.close(io);
    \\    try f.writePositionalAll(io, try std.fmt.bufPrint(&buf, text ++ "\n", args), try f.length(io));
    \\}
    \\
    \\fn who(_: ?*anyopaque) !void {
    \\    // Which of the server's sockets this process has. A socket of another kind is from whoever started the tests
    \\    var sockets: usize = 0;
    \\    for (0..256) |fd| {
    \\        var address: std.posix.sockaddr.storage = undefined;
    \\        var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    \\        if (std.posix.system.getsockname(@intCast(fd), @ptrCast(&address), &len) != 0) continue;
    \\        if (address.family == std.posix.AF.INET or address.family == std.posix.AF.INET6) sockets += 1;
    \\    }
    \\    const visitor = if (lyn.currentRequest() == null) "nobody" else "somebody";
    \\    try note("who: {s} signed in, mark {s}, app {s}, {d} sockets", .{ visitor, lyn.running.setting("MARK") orelse "?", lyn.running.setting("APP_NAME") orelse "?", sockets });
    \\    std.debug.print("the task says something, and so does ", .{});
    \\    try std.Io.File.stdout().writeStreamingAll(lyn.running.io.?, "lyn-task: {\"ok\":false,\"status\":\"failed\",\"error\":\"not this\"}\n");
    \\}
    \\
    \\fn exits(_: ?*anyopaque) !void {
    \\    std.process.exit(4);
    \\}
    \\
    \\/// Leaves a program behind that goes on for a while.
    \\fn crashes(_: ?*anyopaque) !void {
    \\    _ = try std.process.spawn(lyn.running.io.?, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore });
    \\    try note("crashes", .{});
    \\    std.process.abort();
    \\}
    \\
    \\fn busy(_: ?*anyopaque) !void {
    \\    const io = lyn.running.io.?;
    \\    try note("starts", .{});
    \\    for (0..6000) |_| {
    \\        if (std.Io.Dir.cwd().access(io, "go", .{})) |_| break else |_| {}
    \\        try io.sleep(.fromMilliseconds(10), .awake);
    \\    }
    \\    try note("ends", .{});
    \\}
    \\
    \\fn clears(_: ?*anyopaque) !void {
    \\    try std.Io.Dir.cwd().deleteTree(lyn.running.io.?, ".lyn-cache/studio");
    \\}
    \\
;

const page =
    \\const lyn = @import("lyn");
    \\
    \\pub fn Index() lyn.Node {
    \\    return (<h1>Works</h1>);
    \\}
    \\
;

const mail =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\//lyn:route POST /api/mail
    \\pub fn mail(allocator: std.mem.Allocator, how: []const u8) !struct { ok: bool } {
    \\    const m: lyn.mail.Message = .{ .to = "ann@example.com", .subject = how, .text_body = "Hi" };
    \\    if (std.mem.eql(u8, how, "queued")) try lyn.mail.queue(allocator, m, .{}) else try lyn.mail.send(m);
    \\    return .{ .ok = true };
    \\}
    \\
;

fn at(v: Value, path: []const u8) Value {
    var out = v;
    var it = std.mem.tokenizeScalar(u8, path, '.');
    while (it.next()) |key| out = if (std.fmt.parseInt(usize, key, 10)) |i| out.array.items[i] else |_| out.object.get(key).?;
    return out;
}

const Works = struct {
    p: Place,

    fn task(self: *Works, name: []const u8) !Value {
        for (at(try self.p.api("studio", "schedules", null), "tasks").array.items) |t| if (std.mem.eql(u8, at(t, "name").string, name)) return t;
        return error.NoSuchTask;
    }

    /// Run now.
    fn run(self: *Works, name: []const u8) !Value {
        return self.p.api("studio", "schedules/run", .{ .id = at(try self.task(name), "id") });
    }

    fn expectRun(self: *Works, name: []const u8, status: []const u8, says: ?[]const u8) !void {
        const got = try self.run(name);
        errdefer std.debug.print("{s}: {f}\n", .{ name, std.json.fmt(got, .{}) });
        try T.expectEqualStrings(status, at(got, "status").string);
        try T.expectEqual(std.mem.eql(u8, status, "ran"), at(got, "ok").bool);
        if (says) |text| try T.expectEqualStrings(text, at(got, "error").string) else try T.expect(at(got, "error") == .null);
    }

    /// How often a line stands in the notes of the tasks.
    fn noted(self: *Works, text: []const u8) !usize {
        return std.mem.count(u8, self.p.read("works/notes.txt") catch return 0, text);
    }

    fn untilNoted(self: *Works, text: []const u8, times: usize) !void {
        for (0..1000) |_| {
            if (try self.noted(text) >= times) return;
            try io.sleep(.fromMilliseconds(20), .awake);
        }
        std.debug.print("{s}: {d} of {d}\n", .{ text, try self.noted(text), times });
        return error.TookTooLong;
    }

    fn go(self: *Works, yes: bool) !void {
        if (yes) try self.p.write("works/go", "") else self.p.tmp.dir.deleteFile(io, "works/go") catch {};
    }

    fn serve(self: *Works) !void {
        try self.p.start(&.{ self.p.exe, "serve", "works", "--port", try std.fmt.allocPrint(self.p.a(), "{d}", .{self.p.port}) });
        _ = try self.p.until("/", 200, "works");
    }

    /// What there is to know when a command did something else than it should have.
    fn tell(self: *Works, said: *const Place.Said, ms: i64) void {
        std.debug.print("after {d} ms it ended with {?d} and said:\n{s}\nthe notes:\n{s}\n", .{ ms, said.code, said.text, self.p.read("works/notes.txt") catch "none" });
        const rows = self.p.api("studio", "db/query", .{ .sql = "SELECT name, last_slot, locked_until, owner, strftime('%s', 'now') AS now FROM _lyn_schedule" }) catch return;
        std.debug.print("the locks: {f}\n", .{std.json.fmt(rows, .{})});
    }

    /// The subjects of the mails in Studio's list, newest first.
    fn mails(self: *Works) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (at(try self.p.api("studio", "mail", null), "messages").array.items) |m| try out.print(self.p.a(), "{s} ", .{at(m, "subject").string});
        return out.items;
    }

    fn send(self: *Works, how: []const u8) !void {
        const got = try self.p.ask("127.0.0.1", "POST", "/api/mail", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "application/json" } }, try std.fmt.allocPrint(self.p.a(), "{{\"how\":\"{s}\"}}", .{how}));
        try T.expectEqual(@as(u16, 200), got.status);
    }
};

/// Somebody else who presses Run now, on a thread.
const Other = struct {
    w: Works,
    name: []const u8,
    status: []const u8 = "nothing",
    thread: ?std.Thread = null,

    fn start(self: *Other, w: *const Works, name: []const u8) !void {
        self.* = .{ .w = w.*, .name = name };
        self.w.p.arena = .init(std.heap.smp_allocator);
        self.thread = try std.Thread.spawn(.{}, press, .{self});
    }

    fn join(self: *Other) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    /// The task ends when the test has failed, so that this thread does.
    fn end(self: *Other) void {
        if (self.thread != null) self.w.go(true) catch {};
        self.join();
        self.w.p.arena.deinit();
    }

    fn press(self: *Other) void {
        const got = self.w.run(self.name) catch |err| {
            self.status = @errorName(err);
            return;
        };
        self.status = at(got, "status").string;
    }

    fn expect(self: *Other, status: []const u8) !void {
        self.join();
        try T.expectEqualStrings(status, self.status);
    }
};

test "Run now and mail of an app that runs: its processes, a scheduler and a worker beside it, and a restart" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var w: Works = .{ .p = undefined };
    const p = &w.p;
    try p.init();
    defer p.deinit();
    try p.write("works/lyn.json", "{\"name\":\"Works\",\"database\":\"database/app.sqlite\",\"bootstrap\":\"app/boot.zig\"}");
    try p.write("works/.env", "APP_NAME=Works\n");
    try p.write("works/app/boot.zig", boot);
    try p.write("works/ui/pages/index.lynz", page);
    try p.write("works/ui/api/mail.lynz", mail);
    try p.env.put("MARK", "of the server");
    p.port = try apps.freePort();
    try w.serve();

    // A process of its own, with the server's folder and environment and none of its sockets, and nobody signed in. What it
    // prints is no answer, whatever it says
    try w.expectRun("who", "ran", null);
    errdefer std.debug.print("the notes:\n{s}\n", .{p.read("works/notes.txt") catch "none"});
    try T.expectEqual(@as(usize, 1), try w.noted("who: nobody signed in, mark of the server, app Works, 0 sockets\n"));
    // One that ends its process takes nothing with it
    try w.expectRun("exits", "failed", "The task ended its process (exit code 4)");
    const last = try w.task("exits");
    try T.expect(at(last, "running") == .bool and !at(last, "running").bool);
    try T.expectEqualStrings("The task's process ended before it finished", at(last, "lastRun.error").string);
    try T.expectEqualStrings("failed", at(last, "lastRun.status").string);
    // A crash gives its lock back, though the program that the task had started goes on
    for (0..2) |_| try w.expectRun("crashes", "failed", "The task ended its process (signal 6)");
    try T.expectEqual(@as(usize, 2), try w.noted("crashes"));
    // It may clear the folder that Studio keeps its runs in
    try w.expectRun("clears", "ran", null);
    try w.expectRun("who", "ran", null);
    try T.expectEqualStrings("ran", at(try w.task("who"), "lastRun.status").string);

    // Twice at once: one runs. The scheduler's own command keeps off too, with noOverlap and without
    var starts: usize = 0;
    for ([_][]const u8{ "busy", "still" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try w.go(false);
        var other: Other = undefined;
        try other.start(&w, name);
        defer other.end();
        starts += 1;
        try w.untilNoted("starts", starts);
        try w.expectRun(name, "skipped", "Not run: it is still running");
        try T.expect(at(try w.task(name), "running").bool);
        if (std.mem.eql(u8, name, "busy")) {
            const from = std.Io.Clock.awake.now(io);
            const said = try p.lynz(&.{ "schedule:run", "works", "busy" });
            errdefer w.tell(&said, from.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds());
            try T.expectEqual(@as(?u8, 1), said.code);
            try T.expectEqualStrings("busy is still running.\n", said.text);
        }
        try w.expectRun("who", "ran", null); // another task beside it
        try w.go(true);
        try other.expect("ran");
        try T.expectEqual(starts, try w.noted("starts"));
        try T.expectEqual(starts, try w.noted("ends"));
    }
    // The other way round: the command runs it, and Run now keeps off
    try w.go(false);
    var command = try std.process.spawn(io, .{ .argv = &.{ p.exe, "schedule:run", "works", "busy" }, .cwd = .{ .path = p.dir }, .environ_map = &p.env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer command.kill(io);
    starts += 1;
    try w.untilNoted("starts", starts);
    try w.expectRun("busy", "skipped", "Not run: it is still running");
    try w.go(true);
    try T.expect((try command.wait(io)).success());
    try w.expectRun("busy", "ran", null);
    starts += 1;
    try T.expectEqual(starts, try w.noted("ends"));

    // In the minute that the scheduler ran it in, and the scheduler in a minute that it was run in
    const before = try w.noted("who: ");
    const due = try p.worked(&.{ "schedule:run", "works" });
    try T.expect(holds(due, "Ran 1 task(s) due this minute."));
    try w.expectRun("who", "ran", null);
    try T.expectEqual(before + 2, try w.noted("who: "));

    // Mail of a page, and of a worker, which is another process than the server
    try w.send("direct");
    try w.send("queued");
    try T.expectEqualStrings("direct ", try w.mails());
    try T.expect(holds(try p.worked(&.{ "queue:work", "works", "--stop-when-empty" }), "Ran 1 job(s)."));
    try T.expectEqualStrings("queued direct ", try w.mails());

    // The server stops while a task goes on, and nobody waits for it. The next one knows of all that there was
    try w.go(false);
    var other: Other = undefined;
    try other.start(&w, "busy");
    defer other.end();
    starts += 1;
    try w.untilNoted("starts", starts);
    const from = std.Io.Clock.awake.now(io);
    p.stop();
    other.join();
    try T.expect(!std.mem.eql(u8, other.status, "ran"));
    try w.serve();
    try T.expect(from.durationTo(std.Io.Clock.awake.now(io)).toSeconds() < 60);
    try T.expectEqualStrings("queued direct ", try w.mails());
    try T.expectEqualStrings("ran", at(try w.task("who"), "lastRun.status").string);
    try T.expect(at(try w.task("busy"), "running").bool);
    try w.expectRun("busy", "skipped", "Not run: it is still running");
    try w.go(true);
    try w.untilNoted("ends", starts);
    for (0..500) |_| {
        if (!at(try w.task("busy"), "running").bool) break;
        try io.sleep(.fromMilliseconds(20), .awake);
    } else return error.StillRunning;
    try w.expectRun("busy", "ran", null);
    p.stop();

    // The same program in production keeps no mail
    const kept = try filesIn(p, "works/.lyn-cache/studio");
    try T.expect(kept > 2);
    try p.env.put("APP_ENV", "production");
    try p.env.put("APP_KEY", "0123456789abcdef0123456789abcdef");
    const dir = p.dir;
    p.dir = try std.fs.path.join(p.a(), &.{ dir, "works" });
    defer p.dir = dir;
    try p.start(&.{ ".lyn-cache/app/zig-out/bin/app", "--port", try std.fmt.allocPrint(p.a(), "{d}", .{p.port}) });
    _ = try p.until("/", 200, "works");
    try w.send("direct");
    try T.expectEqual(kept, try filesIn(p, "works/.lyn-cache/studio"));
}

fn filesIn(p: *Place, rel: []const u8) !usize {
    var dir = try p.tmp.dir.openDir(io, rel, .{ .iterate = true });
    defer dir.close(io);
    var it = try dir.walk(p.a());
    defer it.deinit();
    var n: usize = 0;
    while (try it.next(io)) |e| n += @intFromBool(e.kind == .file);
    return n;
}
