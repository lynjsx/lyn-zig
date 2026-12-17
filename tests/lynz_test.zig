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

test "the pages of a lynz project work in a browser: getting-started, Counter, lists, layouts, components (runs node)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();

    const headers = .{ .@"Content-Type" = "text/html; charset=utf-8" };
    var pages: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "/", "/counter", "/lists", "/items/abc", "/hostile", "/live", "/shop" }) |path| {
        const html = try f.body(a, path);
        try pages.put(a, path, try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, .{ .status = 200, .headers = headers, .body = html }, .{}), .{}));
    }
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
    // The server functions' answers, from the app, for the calls the scenarios make
    var answers: std.json.ObjectMap = .empty;
    for ([_][2][]const u8{.{ "saveNote", "[\"hello\"]" }}) |c| {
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
