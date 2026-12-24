//! Studio's and the Admin Console's pages, used as a person does: the cases are in tests/js/pages, which run the pages with
//! what this port really answers, about an app with something in every section (tests/lynz/shop) and about two with nothing.
//! They run in the small DOM of dom.js, those of activity.js once more in jsdom (`npm ci`), which reads and writes HTML as
//! browsers do. Skipped without node.
const std = @import("std");
const lyn = @import("lyn");
const shop = @import("shop_app");

const serve = lyn.lynz.serve;
const T = std.testing;
const io = std.testing.io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const commit: *const [40]u8 = "a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4";
const library = "components/Feedback/StatusBadge/";
const explorer = "ui/remote?repo=lynjsx/zig-components&branch=main";

/// What GitHub has: a library with one component, its demo, docs and picture.
const github_pages = [_]lyn.ui_remote.FakeGitHub.Page{
    .{ "/commits/main", 200, "{\"sha\":\"" ++ commit ++ "\"}" },
    .{ "/commits/" ++ commit, 200, "{\"sha\":\"" ++ commit ++ "\"}" },
    .{
        "/registry.json", 200,
        "{\"components\":[{\"name\":\"StatusBadge\",\"version\":\"1.1.0\",\"category\":\"Feedback\",\"author\":\"Jane Dev\",\"website\":\"https://janedev.example\"," ++
            "\"contributedAt\":\"2026-12-10\",\"description\":\"A small pill\",\"tags\":[\"badge\",\"status\"],\"file\":\"" ++ library ++ "component/StatusBadge.lynz\"," ++
            "\"demo\":\"" ++ library ++ "demo/Demo.lynz\",\"docs\":\"" ++ library ++ "docs/README.md\",\"faq\":\"" ++ library ++ "faq/FAQ.md\",\"image\":\"" ++ library ++ "preview.png\"}]}",
    },
    .{ "/component/StatusBadge.lynz", 200, "const lyn = @import(\"lyn\");\n\npub fn StatusBadge(label: []const u8) lyn.Node {\n    return (<span>{label}</span>);\n}\n" },
    .{ "/demo/Demo.lynz", 200, "const lyn = @import(\"lyn\");\n\npub fn Demo() lyn.Node {\n    return (<StatusBadge label=\"Online\" />);\n}\n" },
    .{ "/docs/README.md", 200, "# StatusBadge\n\nA **pill**.\n" },
    .{ "/faq/FAQ.md", 200, "## Why?\n\nBecause.\n" },
};

const Header = [2][]const u8;
const Answer = struct { status: u16, body: []const u8, cookie: []const u8 };

/// An app in a folder of its own, asked as the two pages ask: what it answered is kept for them.
pub const Site = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    dir: []const u8,
    spec: *const serve.Spec,
    github: lyn.ui_remote.FakeGitHub = .{ .pages = &github_pages },
    host: ?*serve.Host = null,
    /// What it said when it started
    said: []const u8 = "",
    cookie: []const u8 = "",
    studio: std.ArrayList(Header) = .empty,
    admin: std.ArrayList(Header) = .empty,

    pub fn init(self: *Site, spec: *const serve.Spec, files: []const Header) !void {
        self.* = .{ .arena = .init(T.allocator), .tmp = std.testing.tmpDir(.{}), .dir = "", .spec = spec };
        errdefer self.deinit();
        self.dir = try self.tmp.dir.realPathFileAlloc(io, ".", self.arena.allocator());
        try self.tmp.dir.createDirPath(io, "ui");
        if (spec.lyn_json) |text| try self.write("lyn.json", text);
        for (spec.sources) |s| try self.write(try std.fs.path.join(self.a(), &.{ "ui", s.rel }), s.content);
        for (files) |f| try self.write(f[0], f[1]);
        try self.start();
    }

    pub fn deinit(self: *Site) void {
        self.stop();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    pub fn a(self: *Site) Allocator {
        return self.arena.allocator();
    }

    pub fn write(self: *Site, path: []const u8, text: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try self.tmp.dir.createDirPath(io, d);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }

    pub fn start(self: *Site) !void {
        var out: std.Io.Writer.Allocating = .init(self.a());
        errdefer std.debug.print("{s}\n", .{out.written()});
        self.host = try serve.Host.create(T.allocator, io, self.spec, .{ .dir = self.dir, .hot = true, .keep = true, .status_path = "tests/lynz/no-build.txt" }, &out.writer) orelse return error.AppDidNotStart;
        self.said = out.written();
        self.github.attach(&self.host.?.stu.remote);
    }

    pub fn stop(self: *Site) void {
        if (self.host) |h| h.destroy();
        self.host = null;
    }

    pub fn ask(self: *Site, method: []const u8, path: []const u8, headers: []const Header, body: []const u8) !Answer {
        var arena: std.heap.ArenaAllocator = .init(T.allocator);
        defer arena.deinit();
        var req = try lyn.Request.init(arena.allocator(), method, path);
        req.remote_ip = "127.0.0.1";
        try req.addHeader("Host", "localhost:8080");
        for (headers) |h| try req.addHeader(h[0], h[1]);
        if (self.cookie.len > 0) try req.addHeader("Cookie", self.cookie);
        req.body = body;
        var res = try self.host.?.app.handle(&req);
        defer res.deinit();
        const given = res.getHeader("Set-Cookie") orelse "";
        return .{ .status = res.status, .body = try self.a().dupe(u8, res.body), .cookie = try self.a().dupe(u8, given[0 .. std.mem.indexOfScalar(u8, given, ';') orelse given.len]) };
    }

    /// One action of an API: a GET, or a POST with `value`. The answer is what the contract says.
    pub fn api(self: *Site, tool: []const u8, action: []const u8, value: anytype) !Answer {
        const get = @TypeOf(value) == @TypeOf(null);
        const got = try self.ask(if (get) "GET" else "POST", try std.fmt.allocPrint(self.a(), "/_lyn/{s}/api/{s}", .{ tool, action }), &.{
            .{ "X-Lyn-Studio", "1" }, .{ "X-Lyn-Admin", "1" }, .{ "Sec-Fetch-Site", "same-origin" }, .{ "Content-Type", "application/json" },
        }, if (get) "" else try std.json.Stringify.valueAlloc(self.a(), value, .{}));
        errdefer std.debug.print("{s} {s}: {d} {s}\n", .{ tool, action, got.status, got.body });
        try T.expectEqual(@as(u16, 200), got.status);
        const name = action[0 .. std.mem.indexOfScalar(u8, action, '?') orelse action.len];
        // (it has no shapes for these two)
        if (!std.mem.eql(u8, name, "docs") and !std.mem.eql(u8, name, "dev-login")) try lyn.studio_contract.check(self.a(), name, try std.json.parseFromSliceLeaky(Value, self.a(), got.body, .{}));
        return got;
    }

    fn read(self: *Site, tool: []const u8, actions: []const []const u8) !void {
        const to = if (std.mem.eql(u8, tool, "studio")) &self.studio else &self.admin;
        for (actions) |action| try to.append(self.a(), .{ action, (try self.api(tool, action, null)).body });
    }

    pub fn field(self: *Site, answer: Answer, path: []const u8) !Value {
        var v = try std.json.parseFromSliceLeaky(Value, self.a(), answer.body, .{});
        var it = std.mem.tokenizeScalar(u8, path, '.');
        while (it.next()) |key| v = if (std.fmt.parseInt(usize, key, 10)) |i| v.array.items[i] else |_| v.object.get(key).?;
        return v;
    }

    /// {"studio": {"<action>": answer}, "admin": ...}, as the server wrote each.
    fn save(self: *Site, name: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        for ([_]struct { []const u8, []const Header }{ .{ "{\"studio\":{", self.studio.items }, .{ "},\"admin\":{", self.admin.items } }) |side| {
            try out.appendSlice(self.a(), side[0]);
            for (side[1], 0..) |x, i| try out.print(self.a(), "{s}{f}:{s}", .{ if (i > 0) "," else "", std.json.fmt(x[0], .{}), x[1] });
        }
        try out.appendSlice(self.a(), "}}");
        try self.write(name, out.items);
    }

    /// The names of the database's tables, and how they were made.
    fn tables(self: *Site) ![]const u8 {
        const conn = self.host.?.db orelse return "";
        const rows = try conn.query(self.a(), "SELECT type || ' ' || name || ' ' || coalesce(sql, '') AS t FROM sqlite_master ORDER BY name", &.{});
        var out: std.ArrayList(u8) = .empty;
        for (rows.rows.items) |r| try out.print(self.a(), "{s}\n", .{r.getText("t").?});
        return out.items;
    }

    /// What a script of tests/js/pages says about this app's answers. `code` is how it ended.
    fn node(self: *Site, dom: []const u8, script: []const u8, args: []const []const u8) !struct { code: ?u8, text: []const u8 } {
        var env = try T.environ.createMap(self.a());
        try env.put("LYN_TEST_DOM", dom);
        const argv = try std.mem.concat(self.a(), []const u8, &.{ &.{ "node", script }, args });
        const run = std.process.run(self.a(), io, .{ .argv = argv, .environ_map = &env }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest, // no node
            else => return err,
        };
        return .{ .code = if (run.term == .exited) run.term.exited else null, .text = if (run.stderr.len > 0) try std.mem.concat(self.a(), u8, &.{ run.stdout, run.stderr }) else run.stdout };
    }

    /// Every view that the features allow, opened with the answers: nothing may be missing, wrong or empty.
    fn smoke(self: *Site, file: []const u8, least: usize) !void {
        const said = try self.node("./dom.js", "tests/js/pages/smoke.js", &.{ try std.fs.path.join(self.a(), &.{ self.dir, file }), "src/dev/ui" });
        errdefer std.debug.print("{s}\n", .{said.text});
        try T.expectEqual(@as(?u8, 0), said.code);
        const end = std.mem.indexOf(u8, said.text, " views, nothing wrong") orelse return error.NotEveryViewOpened;
        const views = try std.fmt.parseInt(usize, said.text[0..end], 10);
        if (views < least) return error.TooFewViews;
    }
};

fn previews(a: Allocator) ![]const []const u8 {
    const out = try a.alloc([]const u8, 4);
    for (out, [_][]const u8{ "component/StatusBadge.lynz", "demo/Demo.lynz", "docs/README.md", "faq/FAQ.md" }) |*x, file| x.* = try std.fmt.allocPrint(a, "ui/remote/preview?file={s}{s}&repo=lynjsx/zig-components&branch={s}", .{ library, file, commit });
    return out;
}

fn shopWithEverything(x: *Site) !void {
    const a = x.a();
    try x.init(&shop.spec, &.{
        .{ ".env", "APP_NAME=Shop\nAPP_KEY=0123456789abcdef0123456789abcdef\nMAIL_FROM=Shop <shop@example.com>\nINTERNAL_SERVICE_KEY=a secret of more than thirty-two characters\nLYN_SPLIT_SERVICES=billing=http://127.0.0.1:9\n" },
        .{ "app/boot.zig", @embedFile("lynz/shop/app/boot.zig") },
        .{ "database/migrations/20260101_000001_create_notes.sql", @embedFile("lynz/shop/database/migrations/20260101_000001_create_notes.sql") },
    });
    errdefer x.deinit();
    const none: struct {} = .{};
    // A job that failed, one that says how far it is, and one that waits
    _ = try lyn.queue.dispatch(a, "fails", .{ .n = 1 }, .{ .max_attempts = 1 });
    _ = try lyn.queue.dispatch(a, "counts", .{ .n = 2 }, .{});
    _ = try x.api("studio", "queue/work", none);
    _ = try lyn.queue.dispatch(a, "waits", .{ .n = 3 }, .{ .delay_sec = 3600 });
    // A role, a group and a permission of its own
    x.cookie = (try x.api("admin", "dev-login", .{ .id = "1" })).cookie;
    _ = try x.api("admin", "rbac/permissions", .{ .key = "cards.print", .label = "Print cards", .group = "Cards", .description = "On paper" });
    const role = try x.api("admin", "rbac/roles", .{ .name = "Editors", .description = "Who edit", .permissions = .{ "cards.view", "cards.print" } });
    _ = try x.api("admin", "rbac/groups", .{ .name = "Desk", .description = "The desk", .roleIds = .{try x.field(role, "role.id")}, .memberIds = .{"2"} });
    x.cookie = "";

    // The events of all this are gone, and the app starts again with what is in its database
    try x.host.?.db.?.exec("DELETE FROM _lyn_live");
    x.stop();
    try x.start();
    const h = x.host.?;
    try h.live_hub.notify("orders", "{\"id\":1,\"note\":\"</script>\"}");
    try h.live_hub.notify("job:17", "{\"status\":\"finished\"}");
    const tasks = (try x.field(try x.api("studio", "schedules", null), "tasks")).array.items;
    for (tasks[0..2]) |t| _ = try x.api("studio", "schedules/run", .{ .id = t.object.get("id").? });
    try lyn.mail.send(.{
        .to = "Ann <ann@example.com>",
        .reply_to = "Desk <desk@example.com>",
        .subject = "Your order",
        .text_body = "It is on its way",
        .html_body = "<h1>Hello</h1><p><a href=\"https://shop.example/reset?token=abc\">Choose a new password</a></p>",
        .attachments = &.{.{ .filename = "invoice.pdf", .content_type = "application/pdf", .data = "%PDF-1.7 secret content" }},
    });
    var away: lyn.mail.Mailer = .init(T.allocator, .smtp);
    defer away.deinit();
    away.smtp.port = 1;
    try T.expectError(error.ConnectionRefused, away.send(.{ .from = "shop@example.com", .to = "eve@example.com", .subject = "", .text_body = "Hi" }));

    // Requests for the profiler: a page, and two that are refused without a sign-in
    try T.expectEqual(@as(u16, 200), (try x.ask("GET", "/?q=1", &.{}, "")).status);
    try T.expectEqual(@as(u16, 401), (try x.ask("POST", "/_lyn/rpc", &.{ .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" } }, "{\"fn\":\"save_card\",\"args\":[\"x\",1]}")).status);
    try T.expectEqual(@as(u16, 401), (try x.ask("GET", "/api/cards", &.{}, "")).status);

    const before = try x.tables();
    try x.read("studio", &.{ "overview", "routes", "services", "middlewares", "impersonation", "db/tables", "db/rows?table=users&page=1", "migrations", "queue", "live", "schedules", "mail", "cache", "ui/catalog", explorer });
    for ((try x.field(try x.api("studio", "mail", null), "messages")).array.items) |m| try x.read("studio", &.{try std.fmt.allocPrint(a, "mail/message?id={s}", .{m.object.get("id").?.string})});
    try x.read("studio", try previews(a));
    // With a file that doesn't compile, and one that uses a component there isn't
    try x.write("ui/components/Broken.lynz", "const lyn = @import(\"lyn\");\n\npub fn Broken() lyn.Node {\n    return (<div>);\n}\n");
    try x.write("ui/components/Lost.lynz", "const lyn = @import(\"lyn\");\n\npub fn Lost() lyn.Node {\n    return (<Missing title=\"x\" />);\n}\n");
    try x.read("studio", &.{ "graph", "diagnostics" });
    // After the others: they are requests too
    try x.read("studio", &.{"profiler"});
    const signed = try x.api("admin", "dev-login", .{ .id = "1" });
    try x.admin.append(a, .{ "dev-login", signed.body });
    x.cookie = signed.cookie;
    try x.read("admin", &.{ "schema", "docs", "rbac", "rbac/inspect?userId=2&check=cards.view" });
    try T.expectEqualStrings(before, try x.tables());
    try x.save("answers.json");
}

/// The cases that a file of tests/js/pages has.
fn casesOf(a: Allocator, names: *std.StringArrayHashMapUnmanaged(void), file: []const u8) !void {
    const code = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ "tests/js/pages", file }), a, .unlimited);
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOfNone(u8, line, " ") orelse continue;
        if (at < 2 or at > 4 or !std.mem.startsWith(u8, line[at..], "async ") or !std.mem.endsWith(u8, line, "() {")) continue;
        try names.put(a, line[at + 6 .. line.len - 4], {});
    }
}

fn runCases(x: *Site, dom: []const u8, only: []const []const u8, files: []const []const u8) !void {
    const a = x.a();
    var left: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (files) |f| try casesOf(a, &left, f);
    try T.expect(left.count() > 10);
    const said = try x.node(dom, "tests/js/pages/pages.js", try std.mem.concat(a, []const u8, &.{ &.{ "src/dev/ui", try std.fs.path.join(a, &.{ x.dir, "answers.json" }) }, only }));
    var wrong: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, said.text, '\n');
    while (lines.next()) |line| {
        const Case = struct { name: []const u8, ok: bool, message: []const u8 };
        const c = std.json.parseFromSliceLeaky(Case, a, line, .{ .ignore_unknown_fields = true }) catch {
            std.debug.print("{s}: {s}\n", .{ dom, line[0..@min(line.len, 1000)] });
            wrong += 1;
            continue;
        };
        _ = left.swapRemove(c.name);
        if (c.ok) continue;
        std.debug.print("{s} {s}: {s}\n", .{ dom, c.name, c.message[0..@min(c.message.len, 1500)] });
        wrong += 1;
    }
    for (left.keys()) |name| std.debug.print("{s}: {s} didn't run\n", .{ dom, name });
    if (wrong > 0 or left.count() > 0 or said.code != @as(u8, 0)) return error.CasesFailed;
}

test "the pages of Studio and the Admin Console, used with what an app with something everywhere answers (runs node)" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    // (one of its tasks fails, and that is logged)
    T.log_level = .err;
    defer T.log_level = .warn;
    var x: Site = undefined;
    try shopWithEverything(&x);
    defer x.deinit();
    try x.smoke("answers.json", 80);
    try runCases(&x, "./dom.js", &.{}, &.{ "pages.js", "access.js", "activity.js" });
    if (std.Io.Dir.cwd().access(io, "node_modules/jsdom", .{})) |_| {
        try runCases(&x, "./jsdom.js", &.{"activity"}, &.{"activity.js"});
    } else |_| if (T.environ.getPosix("CI") != null) return error.NoJsdom; // npm ci --ignore-scripts
}

test "an app with nothing, without a database and with an empty one: every section answers and has a view (runs node)" {
    const Bare = struct { []const u8, bool };
    for ([_]Bare{ .{ "{\"name\":\"Empty\"}", false }, .{ "{\"name\":\"Empty\",\"database\":\"app.sqlite\"}", true } }) |bare| {
        if (bare[1] and !lyn.db.sqlite_enabled) continue;
        errdefer std.debug.print("{s}\n", .{bare[0]});
        var x: Site = undefined;
        try x.init(&.{ .lyn_json = bare[0] }, &.{});
        defer x.deinit();
        const before = try x.tables();
        try x.read("studio", &.{ "overview", "routes", "graph", "services", "middlewares", "impersonation", "db/tables", "migrations", "queue", "live", "schedules", "mail", "cache", "ui/catalog", explorer, "diagnostics", "profiler" });
        try x.read("studio", try previews(x.a()));
        for ((try x.field(try x.api("studio", "db/tables", null), "tables")).array.items) |t| try x.read("studio", &.{try std.fmt.allocPrint(x.a(), "db/rows?table={s}&page=1", .{t.object.get("name").?.string})});
        try x.read("admin", &.{ "schema", "docs", "rbac" });
        try T.expectEqualStrings(before, try x.tables());
        const tools = [_]Header{ .{ "X-Lyn-Studio", "1" }, .{ "X-Lyn-Admin", "1" } };
        for ([_]struct { []const u8, u16 }{
            .{ "studio/api/db/rows?table=users", if (bare[1]) 404 else 400 }, .{ "studio/api/mail/message?id=1", 404 },
            .{ "admin/api/rbac/inspect?userId=1&check=a.b", 404 },            .{ "admin/login", 200 },
            .{ "admin", 200 },                                                .{ "studio", 200 },
        }) |c| {
            const got = try x.ask("GET", try std.fmt.allocPrint(x.a(), "/_lyn/{s}", .{c[0]}), &tools, "");
            errdefer std.debug.print("{s}: {s}\n", .{ c[0], got.body[0..@min(got.body.len, 300)] });
            try T.expectEqual(c[1], got.status);
        }
        try x.save("nothing.json");
        try x.smoke("nothing.json", 30);
    }
}
