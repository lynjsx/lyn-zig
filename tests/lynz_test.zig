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
    for ([_][2][]const u8{ .{ "held", "abcdefghijklmnopqrstuv" }, .{ "compared", "abcdefghijklmnopqrstuv" }, .{ "twice", "abcdefghijklmn" } }) |page| {
        const for_guest = try f.body(a, try std.fmt.allocPrint(a, "/if/{s}", .{page[0]}));
        errdefer std.debug.print("{s}\n", .{for_guest});
        try std.testing.expect(!has(for_guest, "SECRET"));
        const for_admin = try f.body(a, try std.fmt.allocPrint(a, "/if/{s}?admin=true", .{page[0]}));
        for (page[1]) |c| {
            errdefer std.debug.print("SECRET-{c} isn't in the admin's page\n{s}\n", .{ c, for_admin });
            try std.testing.expect(has(for_admin, &.{ 'S', 'E', 'C', 'R', 'E', 'T', '-', c }));
        }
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
    for ([_][]const u8{ "/", "/counter", "/lists", "/items/abc", "/hostile", "/live", "/shop", "/focus", "/numbers", "/fields", "/if/forms", "/if/markup", "/if/returns", "/if/secrets", "/if/held", "/if/compared", "/if/twice", "/save", "/admin/users", "/admin/roles" }) |path| {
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

/// `html` with the runtime's scripts in it, instead of their addresses.
fn withScriptsInline(a: std.mem.Allocator, html: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = html;
    while (std.mem.indexOf(u8, rest, "<script src=\"")) |at| {
        const from = at + "<script src=\"".len;
        const to = std.mem.indexOfScalarPos(u8, rest, from, '"').?;
        const end = std.mem.indexOfPos(u8, rest, to, "</script>").? + "</script>".len;
        const name = std.fs.path.basename(rest[from .. std.mem.indexOfScalarPos(u8, rest[0..to], from, '?') orelse to]);
        const code = if (std.mem.eql(u8, name, "lyn.js")) lyn.runtime.coreScript() else if (std.mem.eql(u8, name, "nav.js")) lyn.runtime.navScript() else {
            std.debug.print("another script: {s}\n", .{rest[at..end]});
            return error.UnknownScript;
        };
        try out.print(a, "{s}<script>{s}</script>", .{ rest[0..at], try std.mem.replaceOwned(u8, a, code, "</script", "<\\/script") });
        rest = rest[end..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

test "what a visitor typed or chose before the page's scripts ran stays, when the server wrote the field for that value (runs node)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    f.setup.spa = false;
    const page = try withScriptsInline(a, try f.body(a, "/typed"));
    errdefer std.debug.print("{s}\n", .{page});
    try std.testing.expect(has(page, "<input id=\"keep-text\" value=\"saved\"") and has(page, "<input id=\"copy-text\" value=\"saved\""));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2][]const u8{
        .{ "package.json", "{\"type\":\"commonjs\"}" },
        .{ "fake-dom.js", @embedFile("js/fake-dom.js") },
        .{ "typed-before.js", @embedFile("js/typed-before.js") },
        .{ "page.html", page },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    // jsdom has a browser's own rules for fields; the small DOM is what lyn.testing's users have
    const modules = try std.fs.path.join(a, &.{ try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a), "node_modules" });
    const jsdom = if (std.Io.Dir.cwd().access(io, "node_modules/jsdom", .{})) true else |_| false;
    if (!jsdom and std.testing.environ.getPosix("CI") != null) return error.NoJsdom; // npm ci --ignore-scripts
    var env = try std.testing.environ.createMap(a);
    try env.put("NODE_PATH", modules);
    for ([_][]const u8{ "fake", "jsdom" }) |dom| {
        if (!jsdom and std.mem.eql(u8, dom, "jsdom")) continue;
        for ([_][]const u8{ "inputs", "untouched", "typed", "reported", "chosen", "anotherState", "anotherChoice", "chosenFile", "mixedText" }) |case| {
            const run = std.process.run(a, io, .{ .argv = &.{ "node", "typed-before.js", "page.html", case, dom }, .cwd = .{ .dir = tmp.dir }, .environ_map = &env }) catch |err| switch (err) {
                error.FileNotFound => return error.SkipZigTest, // no node
                else => return err,
            };
            if (run.term.success() and std.mem.eql(u8, std.mem.trim(u8, run.stdout, "\n"), try std.fmt.allocPrint(a, "{s}: ok", .{case}))) continue;
            std.debug.print("{s} in {s}: {s}{s}\n", .{ case, dom, run.stdout, run.stderr });
            return error.NodeFailed;
        }
    }
}

test "<textarea value> is the text and <select value> marks the option in a served page" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    const html = try f.body(arena_state.allocator(), "/fields");
    errdefer std.debug.print("{s}\n", .{html});
    for ([_][]const u8{
        "id=\"plain\" data-pe-e=\"2\">saved &lt;text&gt;</textarea>",
        "id=\"block\">saved &lt;text&gt;</textarea>",
        "id=\"inner\">saved &lt;text&gt;</textarea>",
        "id=\"both\">saved &lt;text&gt;</textarea>",
        "id=\"lines\">\n\nsecond</textarea>",
        "id=\"none\"></textarea>",
        "id=\"yes\">1</textarea>",
        "id=\"no\"></textarea>",
        "class=\"row\">two</textarea>",
    }) |want| {
        errdefer std.debug.print("{s} isn't in\n", .{want});
        try std.testing.expect(has(html, want));
    }
    const chosen = "<option>s</option><option selected>m</option><option value=\"l\">large</option>";
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, html, chosen));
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

/// What the server answers to `request` over a connection of its own, up to `room.len` bytes.
fn overTheWire(port: u16, request: []const u8, room: []u8) ![]const u8 {
    const io = std.testing.io;
    const stream = try (try std.Io.net.IpAddress.parse("127.0.0.1", port)).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(request);
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    return room[0..try r.interface.readSliceShort(room)];
}

const DevServer = struct {
    host: *serve.Host,
    srv: lyn.HttpServer,
    thread: std.Thread,

    /// The server of `lynz serve`, in development with hot reloading.
    fn start(self: *DevServer, env: []const u8) !u16 {
        const a = std.testing.allocator;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        self.host = (try serve.Host.create(a, std.testing.io, &app.spec, .{ .env_text = env, .hot = true, .status_path = "tests/lynz/no-build.txt" }, &out.writer)) orelse return error.AppDidNotStart;
        self.srv = lyn.HttpServer.init(std.heap.smp_allocator, std.testing.io, &self.host.app, .{ .port = 0 });
        self.thread = try std.Thread.spawn(.{}, struct {
            fn run(s: *lyn.HttpServer) void {
                s.listenAndServe() catch {};
            }
        }.run, .{&self.srv});
        for (0..500) |_| {
            if (self.srv.bound_port.load(.acquire) != 0) break;
            std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return self.srv.bound_port.load(.acquire);
    }

    fn stop(self: *DevServer) void {
        self.host.hmr_hub.stop_flag.store(true, .release); // ends the streams of /_lyn/hmr
        self.srv.stop();
        var buf: [64]u8 = undefined;
        _ = overTheWire(self.srv.bound_port.load(.acquire), "GET / HTTP/1.0\r\n\r\n", &buf) catch {};
        self.thread.join();
        self.host.destroy();
    }
};

test "the dev server's tools answer the developer at this computer, not the visitors of a tunnel to it (H-01)" {
    const get = [_]struct { []const u8, []const u8 }{
        .{ "GET /_lyn/studio", "" },
        .{ "GET /_lyn/studio/api/overview", "" },
        .{ "GET /_lyn/hmr", "" },
        .{ "GET /_lyn/hmr", "Accept: text/event-stream\r\n" },
        .{ "GET /_lyn/admin", "" },
        .{ "GET /_lyn/admin/api/schema", "X-Lyn-Admin: 1\r\n" },
        .{ "POST /_lyn/admin/api/dev-login", "X-Lyn-Admin: 1\r\nContent-Length: 0\r\n" },
    };
    const at_home = [_][]const u8{
        "Host: localhost:8080\r\n",
        "Host: 127.0.0.1\r\nX-Forwarded-For: 127.0.0.1\r\nX-Forwarded-Host: localhost\r\n",
    };
    const tunnels = [_][]const u8{
        "Host: localhost:8080\r\nX-Forwarded-For: 203.0.113.9\r\n",
        "Host: localhost:8080\r\nCF-Connecting-IP: 203.0.113.9\r\n",
        "Host: localhost:8080\r\nTrue-Client-IP: 203.0.113.9\r\n",
        "Host: localhost:8080\r\nX_Forwarded_For: 203.0.113.9\r\n",
        "Host: localhost:8080\r\nX-Forwarded-For: 127.0.0.1\r\nX-Forwarded-For: 203.0.113.9\r\n",
        "Host: abc.example-tunnel.dev\r\n",
    };
    var line: [1024]u8 = undefined;
    // (enough of each answer to know it by; the stream of /_lyn/hmr doesn't end)
    var room: [80]u8 = undefined;

    var dev: DevServer = undefined;
    var port = try dev.start("");
    {
        defer dev.stop();
        for (get) |g| {
            errdefer std.debug.print("{s}\n", .{g[0]});
            for (at_home) |headers| {
                const answer = try overTheWire(port, try std.fmt.bufPrint(&line, "{s} HTTP/1.1\r\n{s}{s}Connection: close\r\n\r\n", .{ g[0], headers, g[1] }), &room);
                // (the quick sign-in is asked for nobody in particular)
                try std.testing.expect(std.mem.startsWith(u8, answer, if (std.mem.startsWith(u8, g[0], "POST")) "HTTP/1.1 422" else "HTTP/1.1 200"));
            }
            for (tunnels) |headers| {
                errdefer std.debug.print("{s}\n", .{headers});
                const answer = try overTheWire(port, try std.fmt.bufPrint(&line, "{s} HTTP/1.1\r\n{s}{s}Connection: close\r\n\r\n", .{ g[0], headers, g[1] }), &room);
                try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 403"));
            }
        }
        // The app's pages are for everybody
        const page = try overTheWire(port, "GET /counter HTTP/1.1\r\nHost: abc.example-tunnel.dev\r\nX-Forwarded-For: 203.0.113.9\r\nConnection: close\r\n\r\n", &room);
        try std.testing.expect(std.mem.startsWith(u8, page, "HTTP/1.1 200"));
    }

    // What needs a sign-in (`//lyn:auth`), in an app without users: the developer passes, a tunnel's visitors don't
    port = try dev.start("DB_PATH=:memory:\n");
    {
        defer dev.stop();
        for ([_]?[]const u8{ null, "203.0.113.9" }) |visitor| {
            var req = try lyn.Request.init(std.testing.allocator, "POST", "/_lyn/rpc");
            defer req.deinit();
            req.remote_ip = "127.0.0.1";
            if (visitor) |v| try req.addHeader("CF-Connecting-IP", v);
            for ([_]struct { bool, ?[]const u8, ?[]const u8 }{ .{ true, null, null }, .{ true, "admin", null }, .{ false, null, "tasks.delete" } }) |needs| {
                try std.testing.expectEqual(visitor == null, serve.Access.guard(&dev.host.access, &req, "f", needs[0], needs[1], needs[2]));
            }
            try std.testing.expect(serve.Access.guard(&dev.host.access, &req, "f", false, null, null));
        }
    }

    // With a password there is no sign-in without it, for nobody
    port = try dev.start("ADMIN_PASSWORD=correct horse battery staple\n");
    {
        defer dev.stop();
        for (at_home ++ tunnels) |headers| {
            const answer = try overTheWire(port, try std.fmt.bufPrint(&line, "POST /_lyn/admin/api/dev-login HTTP/1.1\r\n{s}X-Lyn-Admin: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{headers}), &room);
            try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 403"));
        }
    }

    // In production none of them answers, at this computer neither
    port = try dev.start("LYN_ENV=production\nAPP_SECRET=0123456789abcdef0123456789abcdef\n");
    defer dev.stop();
    for (get) |g| {
        errdefer std.debug.print("{s}\n", .{g[0]});
        const answer = try overTheWire(port, try std.fmt.bufPrint(&line, "{s} HTTP/1.1\r\n{s}{s}Connection: close\r\n\r\n", .{ g[0], at_home[0], g[1] }), &room);
        try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 40"));
    }
}

test {
    _ = @import("pages_test.zig");
    _ = @import("away_test.zig");
    _ = @import("idle_test.zig");
}
