//! A `.lynz` project as `lynz serve` and `lynz build` make it: tests/lynz/app, turned into an app by `lynz compile
//! --app-out` (build.zig), with its routes on an App as the app's server puts them. Its pages are rendered here, then
//! run in Node with the browser runtime (tests/js/lynz_scenarios.js; skipped without node).
const std = @import("std");
const lyn = @import("lyn");
const app = @import("lynz_app");

const serve = lyn.lynz.serve;

const Fixture = struct {
    scan: lyn.project.ProjectScan,
    app: lyn.App,
    setup: lyn.lynz.PageSetup,
    routes: serve.Routes,
    tester: lyn.testing.AppTester,

    fn init(self: *Fixture, allocator: std.mem.Allocator) !void {
        self.scan = try serve.scanOf(allocator, &app.spec);
        self.app = lyn.App.init(allocator);
        self.setup = .{ .spa = true, .hot = false, .layout = app.spec.layout };
        self.routes = try serve.mountRoutes(allocator, &self.app, &app.spec, &self.scan, &self.setup, "Fixture");
        self.tester = lyn.testing.AppTester.init(allocator, &self.app);
    }

    fn deinit(self: *Fixture) void {
        self.tester.deinit();
        self.routes.deinit();
        self.app.deinit();
        self.scan.deinit();
    }

    fn body(self: *Fixture, a: std.mem.Allocator, path: []const u8) ![]u8 {
        var res = try self.tester.get(path);
        defer res.deinit();
        try std.testing.expectEqual(@as(u16, 200), res.res.status);
        return a.dupe(u8, res.res.body);
    }

    fn rpc(self: *Fixture, a: std.mem.Allocator, name: []const u8, args: []const u8) !struct { status: u16, body: []u8 } {
        var res = try self.tester.rpc(name, args);
        defer res.deinit();
        return .{ .status = res.res.status, .body = try a.dupe(u8, res.res.body) };
    }
};

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// A page response for pages.json.
fn pageEntry(a: std.mem.Allocator, content_type: []const u8, body: []const u8) !std.json.Value {
    const headers = .{ .@"Content-Type" = content_type };
    return std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, .{ .status = 200, .headers = headers, .body = body }, .{}), .{});
}

/// An island's code as lynz writes it: a counter whose button adds 1, in lyn.guard().
fn counterScript(a: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "__lyn.guard(\"{s}\",()=>{{__lyn.register(\"{s}\",{{events:[{{el:0,event:\"click\",fn:async (__s, __p, $ev) => {{__s.n += 1;}}}}],texts:{{\"0\":(__s, __p) => (__s.n)}}}});}});", .{ name, name });
}

/// A page with the islands First, Broken and Third, each with a script of its own (as lynz writes them); broken is
/// Broken's code. spa and hot as `lynz serve` sets them.
fn trioPage(a: std.mem.Allocator, spa: bool, hot: bool, broken: []const u8) ![]u8 {
    var pg = lyn.Page.init(a);
    pg.spa = spa;
    pg.hot = hot;
    pg.has_islands = true;
    var body: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "First", "Broken", "Third" }, 0..) |name, i| {
        try body.print(a, "<div data-pe-id=\"isl-{d}\" data-pe-comp=\"{s}\"><button data-pe-e=\"0\"><!--pe:t:0-->0<!----></button></div><script type=\"application/json\" data-pe-state=\"isl-{d}\">{{\"state\":{{\"n\":0}},\"props\":{{}}}}</script>", .{ i, name, i });
        try pg.addIslandScript(if (std.mem.eql(u8, name, "Broken")) broken else try counterScript(a, name));
    }
    return pg.renderDocument(a, body.items);
}

test "a component without state or handlers is rendered on the server whole, with no JavaScript (DC-02)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();

    const html = try f.body(a, "/probe");
    errdefer std.debug.print("{s}\n", .{html});
    for ([_][]const u8{
        "<p id=\"a\">5</p>",
        "<p id=\"name\">World</p>",
        "<p id=\"cond\">yes</p>",
        "<p id=\"dbl\">42</p>",
        "<p id=\"t\">&lt;em&gt;hi&lt;/em&gt;</p>",
        "<p id=\"f\">0.30000000000000004</p>",
        // in the layout's slot, for SPA navigation
        "<lyn-slot data-pe-slot=\"Layout\"><main><p id=\"a\">",
    }) |want| try std.testing.expect(has(html, want));
    try std.testing.expect(!has(html, "data-pe-comp=\"Probe\""));
    try std.testing.expect(!has(html, "__lyn.register(\"Probe\""));
}

test "only the server functions browser code calls can be called, with their own Zig (DC-01)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();

    const saved = try f.rpc(a, "saveNote", "[\"<script>\"]");
    try std.testing.expectEqual(@as(u16, 200), saved.status);
    try std.testing.expect(has(saved.body, "\"result\":\"\\u003cscript\\u003e\"") or has(saved.body, "\"result\":\"<script>\""));
    // Not called by browser code: not reachable
    try std.testing.expectEqual(@as(u16, 404), (try f.rpc(a, "double", "[21]")).status);
    // Arguments that don't fit the parameters: 400, not a crash
    try std.testing.expectEqual(@as(u16, 400), (try f.rpc(a, "saveNote", "[1]")).status);
    try std.testing.expectEqual(@as(u16, 400), (try f.rpc(a, "saveNote", "[\"a\",\"b\"]")).status);
}

test "the UI Kit's DataTable in the fixture is the one lynz ui:add writes" {
    try std.testing.expectEqualStrings(lyn.uikit.findBuiltin("DataTable").?.source, @embedFile("lynz/app/ui/components/DataTable.lynz"));
}

fn allowReports(_: ?*anyopaque, key: []const u8) bool {
    return std.mem.eql(u8, key, "reports.read");
}

test "what the server's conditions rule out is nowhere in the page: values, fields, states, operands of and/or, conditions in locals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();

    const guest = try f.body(a, "/if/secrets");
    errdefer std.debug.print("{s}\n", .{guest});
    try std.testing.expect(!has(guest, "SECRET-"));
    try std.testing.expect(!has(guest, "987654"));
    try std.testing.expect(has(guest, "data-pe-comp=\"AdminAndOpen\""));
    // Each is there for who may see it (or the test above would say nothing)
    f.setup.permission_check = allowReports;
    const admin = try f.body(a, "/if/secrets?admin=true");
    for ("abcdefghijklmnopqrstuv") |c| {
        errdefer std.debug.print("SECRET-{c} isn't in the admin's page\n{s}\n", .{ c, admin });
        try std.testing.expect(has(admin, &.{ 'S', 'E', 'C', 'R', 'E', 'T', '-', c }));
    }
    try std.testing.expect(has(admin, "987654"));
    // Conditions held in locals, whatever way they were given their value, and compared with true, false and null
    for ([_][2][]const u8{ .{ "held", "abcdefghijklmnopqrstuv" }, .{ "compared", "abcdefghijklmnopqrstuv" }, .{ "twice", "abcdefghijklmn" }, .{ "computed", "ab" } }) |page| {
        const for_guest = try f.body(a, try std.fmt.allocPrint(a, "/if/{s}", .{page[0]}));
        errdefer std.debug.print("{s}\n", .{for_guest});
        try std.testing.expect(!has(for_guest, "SECRET"));
        const for_admin = try f.body(a, try std.fmt.allocPrint(a, "/if/{s}?admin=true", .{page[0]}));
        for (page[1]) |c| {
            errdefer std.debug.print("SECRET-{c} isn't in the admin's page\n{s}\n", .{ c, for_admin });
            try std.testing.expect(has(for_admin, &.{ 'S', 'E', 'C', 'R', 'E', 'T', '-', c }));
        }
    }
    // State the body gives a value: drawn by the server as the local it is
    const drawn = try f.body(a, "/if/computed?start=3");
    for ([_][]const u8{ "a", "b" }) |id| {
        const from = std.mem.indexOf(u8, drawn, try std.fmt.allocPrint(a, "<p id=\"{s}-line\">", .{id})).?;
        const line = drawn[from..std.mem.indexOfPos(u8, drawn, from, "</p>").?];
        errdefer std.debug.print("{s}\n", .{line});
        for ([_][]const u8{ "high", "-->6<", "big", "1.5 10 ", "-->3<" }) |part| try std.testing.expect(has(line, part));
    }
    // permission="..." alone
    const reader = try f.body(a, "/if/secrets");
    try std.testing.expect(has(reader, "SECRET-l") and has(reader, "SECRET-m") and has(reader, "SECRET-n") and !has(reader, "SECRET-a"));
}

test "the pages of a lynz project work in a browser: getting-started, Counter, lists, layouts, components, one broken island, focus, numbers (runs node)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();

    const headers = .{ .@"Content-Type" = "text/html; charset=utf-8" };
    var pages: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "/", "/counter", "/lists", "/items/abc", "/hostile", "/live", "/shop", "/focus", "/numbers", "/if/forms", "/if/markup", "/if/returns", "/if/secrets", "/if/held", "/if/compared", "/if/twice", "/if/computed", "/save", "/admin/users", "/admin/roles" }) |path| {
        const html = try f.body(a, path);
        try pages.put(a, path, try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, .{ .status = 200, .headers = headers, .body = html }, .{}), .{}));
    }
    f.setup.permission_check = allowReports;
    try pages.put(a, "/if/admin", try pageEntry(a, "text/html; charset=utf-8", try f.body(a, "/if/secrets?admin=true")));
    try pages.put(a, "/if/held-admin", try pageEntry(a, "text/html; charset=utf-8", try f.body(a, "/if/held?admin=true")));
    try pages.put(a, "/if/twice-admin", try pageEntry(a, "text/html; charset=utf-8", try f.body(a, "/if/twice?admin=true")));
    try pages.put(a, "/if/compared-admin", try pageEntry(a, "text/html; charset=utf-8", try f.body(a, "/if/compared?admin=true")));
    f.setup.permission_check = null;
    // A component whose script doesn't load, before one that does: each is a script of its own
    {
        var pg = lyn.Page.init(a);
        pg.spa = false;
        pg.has_islands = true;
        try pg.addIslandScript("__lyn.register(\"Broken\", {events: [;");
        try pg.addIslandScript("__lyn.register(\"Tally\",{events:[{el:0,event:\"click\",fn:async (__s, __p, $ev) => {__s.n += 1;}}],texts:{\"0\":(__s, __p) => (__s.n)}});");
        const html = try pg.renderDocument(a, "<div data-pe-id=\"isl-0\" data-pe-comp=\"Tally\"><button id=\"tally\" data-pe-e=\"0\"><!--pe:t:0-->0<!----></button></div><script type=\"application/json\" data-pe-state=\"isl-0\">{\"state\":{\"n\":0},\"props\":{}}</script>");
        try pages.put(a, "/isolated", try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, .{ .status = 200, .headers = headers, .body = html }, .{}), .{}));
    }
    // One island in three that fails: on its first render, in code that doesn't parse after a navigation (twice: run
    // by lyn.evalScript and as a browser runs an added <script>), and after a hot reload
    {
        const html = "text/html; charset=utf-8";
        const throws = "__lyn.guard(\"Broken\",()=>{__lyn.register(\"Broken\",{get events() { throw new Error(\"broken on first render\"); }});});";
        const unparsable = "__lyn.guard(\"Broken\",()=>{__lyn.register(\"Broken\",{events:[;});});";
        var home = lyn.Page.init(a);
        home.spa = true;
        try pages.put(a, "/first-render", try pageEntry(a, html, try trioPage(a, false, false, throws)));
        try pages.put(a, "/trio-home", try pageEntry(a, html, try home.renderDocument(a, "<p id=\"home\">home</p>")));
        try pages.put(a, "/trio", try pageEntry(a, html, try trioPage(a, true, false, unparsable)));
        try pages.put(a, "/trio-browser", try pageEntry(a, html, try trioPage(a, true, false, unparsable)));
        try pages.put(a, "/hot", try pageEntry(a, html, try trioPage(a, true, true, try counterScript(a, "Broken"))));
        try pages.put(a, "/hot-edited", try pageEntry(a, html, try trioPage(a, true, true, unparsable)));
        try pages.put(a, "/_lyn/hmr", try pageEntry(a, "application/json", "{\"code\":\"a\",\"css\":\"a\"}"));
    }
    // The server functions' answers, from the app, for the calls the scenarios make
    var answers: std.json.ObjectMap = .empty;
    for ([_][2][]const u8{ .{ "saveNote", "[\"hello\"]" }, .{ "saveDraft", "[\"Trip\"]" }, .{ "visits", "[]" } }) |c| {
        const r = try f.rpc(a, c[0], c[1]);
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try answers.put(a, try std.fmt.allocPrint(a, "{s} {s}", .{ c[0], c[1] }), .{ .string = r.body });
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2][]const u8{
        .{ "package.json", "{\"type\":\"commonjs\"}" },
        .{ "fake-dom.js", @embedFile("js/fake-dom.js") },
        .{ "fake-browser.js", @embedFile("js/fake-browser.js") },
        .{ "lynz_scenarios.js", @embedFile("js/lynz_scenarios.js") },
        .{ "lyn.js", lyn.runtime.coreScript() },
        .{ "nav.js", lyn.runtime.navScript() },
        .{ "hmr.js", lyn.runtime.hmrScript() },
        .{ "pages.json", try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = pages }, .{}) },
        .{ "rpc.json", try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = answers }, .{}) },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

    const run = std.process.run(a, io, .{ .argv = &.{ "node", "lynz_scenarios.js" }, .cwd = .{ .dir = tmp.dir } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest, // no node
        else => return err,
    };
    if (!run.term.success()) {
        std.debug.print("{s}{s}\n", .{ run.stdout, run.stderr });
        return error.NodeFailed;
    }
}

test "nested layouts, the page's title and meta, and what lyn.call starts with" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();

    const users = try f.body(a, "/admin/users");
    try std.testing.expect(has(users, "<title>Admin</title>")); // the layout's, as the page has none
    try std.testing.expect(has(users, "name=\"lyn-layouts\" content=\"Layout,admin/Layout\""));
    const outer = std.mem.indexOf(u8, users, "data-pe-slot=\"Layout\"").?;
    const inner = std.mem.indexOf(u8, users, "data-pe-slot=\"admin/Layout\"").?;
    try std.testing.expect(outer < inner and inner < std.mem.indexOf(u8, users, "id=\"users\"").?);
    try std.testing.expect(has(try f.body(a, "/admin/roles"), "<title>Roles</title>"));
    try std.testing.expect(has(try f.body(a, "/counter"), "content=\"Layout\""));

    const save = try f.body(a, "/save");
    try std.testing.expect(has(save, "<title>Plan</title>"));
    try std.testing.expect(has(save, "<meta name=\"description\" content=\"Saves &quot;a&quot; draft\">"));
    try std.testing.expect(has(save, "\"saved$status\":\"idle\"") and has(save, "\"count$status\":\"loading\""));
}
