//! The code that the texts of Studio and the Admin Console show (src/dev/pages.zig), put where each text says, in an app
//! that is checked, compiled and used. A code that has no place here is an error, so that no text can show what doesn't
//! work.
const std = @import("std");
const builtin = @import("builtin");
const lyn = @import("lyn");
const apps = @import("apps_test.zig");

const T = std.testing;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Place = apps.Place;
const texts = lyn.dev_pages;

/// Lines of code, by where they stand.
const Code = struct {
    setup: std.ArrayList(u8) = .empty,
    /// In a function
    body: std.ArrayList(u8) = .empty,
    /// In the handler of a job
    job: std.ArrayList(u8) = .empty,
    /// Above a function, which the page calls
    above: std.ArrayList(u8) = .empty,
    /// At the start of a component, in its markup, and in a handler of its button
    first: std.ArrayList(u8) = .empty,
    markup: std.ArrayList(u8) = .empty,
    handler: std.ArrayList(u8) = .empty,
    commands: std.ArrayList([]const u8) = .empty,
    functions: usize = 0,

    /// Names of files and settings, and directives without what they need
    const names = [_][]const u8{ ".env", "app/boot.zig", ".lynz", "lyn.json", "users", "DB_PATH", "LYN_SPLIT_SERVICES", "/api/admin/*", "noOverlap()", "\"database\": \"database/app.sqlite\"", "//lyn:admin", "//lyn:route" };

    fn starts(code: []const u8, with: []const []const u8) bool {
        for (with) |w| if (std.mem.startsWith(u8, code, w)) return true;
        return false;
    }

    fn put(self: *Code, a: Allocator, code: []const u8) !void {
        for (names) |n| if (std.mem.eql(u8, code, n)) return;
        const whole = std.mem.endsWith(u8, code, ";");
        const line = if (whole) code else try std.fmt.allocPrint(a, "try done({s});", .{code});
        if (starts(code, &.{"lynz "})) {
            try self.commands.append(a, code);
        } else if (starts(code, &.{"//lyn:"})) {
            self.functions += 1;
            try self.above.print(a, "{s}\npub fn above{d}() bool {{\n    return true;\n}}\n\n", .{ code, self.functions });
            try self.handler.print(a, "above{d}(); ", .{self.functions});
        } else if (starts(code, &.{ "s.", "try s.", "_ = try s." })) {
            try self.setup.print(a, "    {s}\n", .{line});
        } else if (starts(code, &.{"job."})) {
            try self.job.print(a, "    {s}\n", .{line});
        } else if (starts(code, &.{"lyn.live("})) {
            try self.first.print(a, "    var orders = {s};\n", .{code});
        } else if (starts(code, &.{ "lyn.", "try lyn." })) {
            try self.body.print(a, "    {s}\n", .{line});
        } else if (starts(code, &.{"<div "})) {
            try self.markup.print(a, "        {s}For those who may</div>\n", .{code});
        } else if (starts(code, &.{"isAllowed("})) {
            try self.handler.print(a, "if ({s}) clicks += 1; ", .{code});
        } else {
            std.debug.print("a text shows {s}, and nothing checks it\n", .{code});
            return error.CodeWithoutAPlace;
        }
    }
};

fn plain(a: Allocator, html: []const u8) ![]const u8 {
    var out = html;
    for ([_][2][]const u8{ .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&amp;", "&" } }) |x| out = try std.mem.replaceOwned(u8, a, out, x[0], x[1]);
    return out;
}

fn swap(a: Allocator, text: []const u8, pairs: []const [2][]const u8) ![]const u8 {
    var out = text;
    for (pairs) |p| {
        try T.expect(std.mem.indexOf(u8, out, p[0]) != null);
        out = try std.mem.replaceOwned(u8, a, out, p[0], p[1]);
    }
    return out;
}

fn codeOfTexts(a: Allocator) !Code {
    var out: Code = .{};
    inline for (.{ texts.StudioText{}, texts.AdminText{} }) |t| inline for (@typeInfo(@TypeOf(t)).@"struct".field_names) |f| {
        var rest: []const u8 = @field(t, f);
        while (std.mem.indexOf(u8, rest, "<code>")) |from| {
            const to = std.mem.indexOfPos(u8, rest, from, "</code>").?;
            errdefer std.debug.print("in {s}\n", .{f});
            try out.put(a, try plain(a, rest[from + "<code>".len .. to]));
            rest = rest[to..];
        }
    };
    for (texts.builtin_middlewares) |m| {
        var lines = std.mem.splitSequence(u8, m.usage, "  or  ");
        while (lines.next()) |line| try out.put(a, line);
    }
    return out;
}

const boot =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\var cors: lyn.middleware.Cors = .{};
    \\
    \\/// Also for what gives nothing, or no error.
    \\pub fn done(x: anytype) !void {
    \\    if (@typeInfo(@TypeOf(x)) == .error_union) _ = try x;
    \\}
    \\
    \\fn audit(_: ?*anyopaque, req: *lyn.Request, next: lyn.middleware.NextFn, next_ctx: ?*anyopaque) anyerror!lyn.Response {
    \\    return next(next_ctx, req);
    \\}
    \\
    \\fn list(a: std.mem.Allocator) anyerror![]const lyn.lynz.serve.Account {
    \\    return a.dupe(lyn.lynz.serve.Account, &.{.{ .id = "7", .name = "Ada", .role = "admin" }});
    \\}
    \\
    \\fn cleanUp(_: ?*anyopaque) !void {}
    \\
    \\fn sendEmail(job: *lyn.queue.JobContext, _: struct { to: []const u8 }) !void {
    \\JOB}
    \\
    \\pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    \\    const conn = s.db.?;
    \\    s.mailer.default_from = "shop@example.com";
    \\    try s.queue.on("send_email", sendEmail);
    \\    try s.app.defineMiddleware("AuditLog", audit, null);
    \\SETUP}
    \\
;

const page =
    \\const lyn = @import("lyn");
    \\
    \\pub fn load() i64 {
    \\    return 40 + 2;
    \\}
    \\
    \\ABOVEpub fn Index() lyn.Node {
    \\    var clicks = lyn.state(0);
    \\FIRST    return (<main>
    \\        <button onClick={() => { HANDLER}}>{clicks}</button>
    \\        <b>{orders}</b>
    \\MARKUP    </main>);
    \\}
    \\
;

const functions =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\const done = @import("bootstrap").done;
    \\
    \\fn load() !i64 {
    \\    return 42;
    \\}
    \\
    \\//lyn:route POST /api/texts
    \\pub fn use(allocator: std.mem.Allocator, email: []const u8) !struct { ok: bool } {
    \\    const T = i64;
    \\BODY    return .{ .ok = true };
    \\}
    \\
;

test "the code in the texts of Studio and the Admin Console, in an app that is compiled and used" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const a = p.a();
    const code = try codeOfTexts(a);
    // (with the database that the text for an app without one names)
    try p.write("texts/lyn.json", "{\"name\":\"Texts\",\"database\": \"database/app.sqlite\",\"bootstrap\":\"app/boot.zig\"}");
    try p.write("texts/database/migrations/20260101_000000_create_users.sql", "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT);\nINSERT INTO users VALUES (7, 'Ada', 'ada@example.com', 'admin', '');\n");
    // A group that somebody made up in the Console, and the code it shows for it
    const group = try swap(a, (texts.AdminText{}).groupSnippet, &.{
        .{ "{nameJson}", "\"Tea \\\"& cake\\\"\"" }, .{ "{name}", "Tea \"& cake\"" }, .{ "{iconJson}", "\"cup\"" },   .{ "{order}", "20" }, .{ "{descriptionJson}", "\"Hot \\\\ cold\"" },
        .{ "{nextOrder}", "30" },                    .{ "{slug}", "tea-cake" },       .{ "{slugIdent}", "tea_cake" },
    });
    const both = std.mem.indexOf(u8, group, "// Add another function").?;
    try p.write("texts/app/boot.zig", try swap(a, boot, &.{ .{ "JOB", code.job.items }, .{ "SETUP", try std.mem.concat(a, u8, &.{ code.setup.items, group[0..both] }) } }));
    try p.write("texts/ui/pages/index.lynz", try swap(a, page, &.{ .{ "FIRST", code.first.items }, .{ "HANDLER", code.handler.items }, .{ "MARKUP", code.markup.items }, .{ "ABOVE", code.above.items } }));
    try p.write("texts/ui/api/functions.lynz", try swap(a, functions, &.{.{ "BODY", code.body.items }}));
    try p.write("texts/ui/api/group.lynz", try std.mem.concat(a, u8, &.{ "const lyn = @import(\"lyn\");\n\n", group[both..] }));
    // What the Console shows an app without panels, with something in its two functions
    const empty = (texts.AdminText{}).emptyCode;
    try T.expectEqual(@as(usize, 2), std.mem.count(u8, empty, "{ ... }"));
    const second = std.mem.lastIndexOf(u8, empty, "{ ... }").?;
    const file = empty[3..std.mem.indexOfScalar(u8, empty, '\n').?];
    try p.write(try std.fs.path.join(a, &.{ "texts", file }), try std.mem.concat(a, u8, &.{
        try swap(a, empty[0..second], &.{.{ "{ ... }", "{\n    _ = search;\n    return &.{.{ .id = 1, .name = \"Ada\", .email = \"ada@example.com\" }};\n}" }}),
        "{\n    _ = file;\n    return .{ .ok = dryRun orelse false };\n}\n\nconst Imported = struct { ok: bool };\n",
    }));

    // The commands are there
    const help = try p.worked(&.{"help"});
    for (code.commands.items) |command| {
        var words = std.mem.tokenizeScalar(u8, command, ' ');
        _ = words.next();
        while (words.next()) |word| {
            errdefer std.debug.print("{s}: no {s} in the help\n", .{ command, word });
            const name = word[0 .. std.mem.indexOfScalar(u8, word, ':') orelse word.len];
            try T.expect(apps.holds(help, name));
            try T.expect(name.len == word.len or apps.holds(help, word) or apps.holds(help, try std.mem.concat(a, u8, &.{ "|", word[name.len + 1 ..] })));
        }
    }
    try T.expect(code.commands.items.len > 4 and code.functions > 5);

    const checked = try p.lynz(&.{ "check", "texts" });
    errdefer std.debug.print("{s}\n", .{checked.text});
    try T.expectEqual(@as(?u8, 0), checked.code);
    try T.expect(apps.holds(checked.text, "OK: 0 diagnostics found."));
    _ = try p.worked(&.{ "migrate", "texts" });
    p.port = try apps.freePort();
    try p.start(&.{ p.exe, "serve", "texts", "--port", try std.fmt.allocPrint(a, "{d}", .{p.port}) });
    const home = try p.until("/", 200, "texts");
    try T.expect(apps.holds(home.body, "42") and !apps.holds(home.body, "For those who may"));
    const used = try p.ask("127.0.0.1", "POST", "/api/texts", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "application/json" } }, "{\"email\":\"ann@example.com\"}");
    errdefer std.debug.print("{s}\n", .{used.body});
    try T.expectEqual(@as(u16, 200), used.status);

    // Each thing is where its text stands
    const at = struct {
        fn f(v: Value, path: []const u8) Value {
            var out = v;
            var it = std.mem.tokenizeScalar(u8, path, '.');
            while (it.next()) |key| out = if (std.fmt.parseInt(usize, key, 10)) |i| out.array.items[i] else |_| out.object.get(key).?;
            return out;
        }
    }.f;
    try T.expectEqualStrings("send_email", at(try p.api("studio", "queue", null), "jobs.0.name").string);
    _ = try p.api("studio", "queue/work", @as(struct {}, .{}));
    const worked = try p.api("studio", "queue", null);
    try T.expectEqual(@as(usize, 0), at(worked, "failed").array.items.len);
    try T.expectEqualStrings("send_email", at(worked, "progress.0.name").string);
    try T.expectEqualStrings("Hello", at(try p.api("studio", "mail", null), "messages.0.subject").string);
    // (the job has a channel of its own)
    for (at(try p.api("studio", "live", null), "events").array.items) |event| {
        if (std.mem.eql(u8, at(event, "channel").string, "orders")) break try T.expectEqualStrings("{\"id\":1}", at(event, "payload").string);
    } else return error.NoEvent;
    try T.expectEqualStrings("clean-up", at(try p.api("studio", "schedules", null), "tasks.0.name").string);
    try T.expectEqualStrings("Ada", at(try p.api("studio", "impersonation", null), "accounts.0.name").string);
    const plan = try p.worked(&.{ "split:plan", "texts" });
    try T.expect(apps.holds(plan, "--service billing") and apps.holds(plan, "LYN_SPLIT_SERVICES"));
    const running = try std.json.Stringify.valueAlloc(a, try p.api("studio", "middlewares", null), .{});
    for ([_][]const u8{ "\"audit\"", "\"Cors\"", "AuditLog" }) |name| try T.expect(apps.holds(running, name));
    try T.expect(apps.holds(try std.json.Stringify.valueAlloc(a, try p.api("studio", "cache", null), .{}), "\"key\""));
    // The account of `list` signs in at the Console
    const signed = try p.ask("127.0.0.1", "POST", "/_lyn/admin/api/dev-login", &.{ .{ "Host", "localhost" }, .{ "X-Lyn-Admin", "1" }, .{ "Content-Type", "application/json" } }, "{\"id\":\"7\"}");
    errdefer std.debug.print("{d} {s}\n", .{ signed.status, signed.body });
    const from = std.ascii.findIgnoreCase(signed.head, "\r\nset-cookie: ") orelse return error.NoCookie;
    const cookie = signed.head[from + 14 .. std.mem.indexOfScalarPos(u8, signed.head, from, ';').?];
    const schema = try p.ask("127.0.0.1", "GET", "/_lyn/admin/api/schema", &.{ .{ "Host", "localhost" }, .{ "X-Lyn-Admin", "1" }, .{ "Cookie", cookie } }, "");
    errdefer std.debug.print("{s}\n", .{schema.body});
    for ([_][]const u8{ "All Users", "Import Users CSV", "New Panel", "Tea \\\"& cake\\\"", "Hot \\\\ cold" }) |name| {
        errdefer std.debug.print("no {s}\n", .{name});
        try T.expect(apps.holds(schema.body, name));
    }
    // The bundle that the field for one shows is one, apart from what its dots stand for
    const bundle = try std.json.parseFromSliceLeaky(Value, a, (texts.StudioText{}).bundlePlaceholder, .{});
    const source = "const lyn = @import(\"lyn\");\n\npub fn MyCard() lyn.Node {\n    return (<p>Hi</p>);\n}\n";
    try T.expect(std.mem.startsWith(u8, source, at(bundle, "source").string[0.."const lyn = @import(\"lyn\");".len]));
    const whole = try std.json.Stringify.valueAlloc(a, .{ .schema = at(bundle, "schema"), .name = at(bundle, "name"), .source = @as([]const u8, source) }, .{});
    _ = try p.api("studio", "ui/install", .{ .bundle = whole });
}
