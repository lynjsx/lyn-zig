//! What a request doesn't do when nobody asks for it: in production a page, an endpoint or a server function that needs
//! nothing from the database sends it no statement, not even to look whether the roles have changed.
const std = @import("std");
const lyn = @import("lyn");
const app = @import("lynz_app");
const Site = @import("pages_test.zig").Site;

const serve = lyn.lynz.serve;
const T = std.testing;
const io = std.testing.io;

extern "c" fn sqlite3_trace_v2(db: *anyopaque, mask: c_uint, callback: ?*const fn (kind: c_uint, ctx: ?*anyopaque, p: ?*anyopaque, x: ?*anyopaque) callconv(.c) c_int, ctx: ?*anyopaque) c_int;

/// What SQLite is asked for, whoever asks: the framework's own statements too, which no log of the framework has.
const Asked = struct {
    var statements: usize = 0;

    fn count(_: c_uint, _: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        statements += 1;
        return 0;
    }

    fn listen(conn: *lyn.db.Connection) !void {
        const each_statement = 1; // SQLITE_TRACE_STMT
        try T.expectEqual(@as(c_int, 0), sqlite3_trace_v2(@ptrCast(conn.handle.?), each_statement, count, null));
    }
};

fn setup(s: *serve.Setup) !void {
    try s.db.?.exec("CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, email TEXT, password TEXT); INSERT OR IGNORE INTO users VALUES (1, 'ada@example.com', 'x')");
    try s.useUsers(.{});
    try s.permissions.saveRole("reader", "Reader", "", &.{"reports.read"});
    try s.permissions.assignRoleToUser("1", "reader");
    try s.app.routes.addPage("/plain", "Plain", plain, s.host);
    try s.app.routes.add(.{ .method = "GET", .pattern = "/api/ping", .kind = .endpoint, .name = "ping", .handler = ping });
    try s.app.routes.add(.{ .method = "GET", .pattern = "/api/sign-in", .kind = .endpoint, .name = "signIn", .handler = signIn });
}

/// (the pages of the fixture have a layout that works in the browser)
fn plain(host: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const h: *serve.Host = @ptrCast(@alignCast(host.?));
    return lyn.lynz.renderPageIn(&h.pages, "Plain", 200, &.{}, struct {
        fn page(_: *lyn.Request) anyerror!lyn.Node {
            return lyn.node.el("p", &.{}, &.{lyn.node.text("Plain")});
        }
    }.page, req);
}

fn ping(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    return lyn.Response.jsonRaw(req.allocator, 200, "{\"pong\":true}");
}

fn signIn(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    try lyn.auth.login(req, "1");
    return lyn.Response.jsonRaw(req.allocator, 200, "{}");
}

const list = "<meta name=\"lyn-permissions\" content=\"";

test "in production a request that needs nothing from the database sends it nothing, and nothing is kept of it" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    const spec: serve.Spec = .{
        .lyn_json = "{\"sources\":{\"ui\":\"\"},\"database\":\"data/app.sqlite\"}",
        .sources = app.spec.sources,
        .pages = app.spec.pages,
        .rpcs = app.spec.rpcs,
        .layout = app.spec.layout,
        .setup = setup,
    };
    var x: Site = undefined;
    try x.init(&spec, &.{});
    defer x.deinit();
    x.stop();
    var out: std.Io.Writer.Allocating = .init(x.a());
    x.host = try serve.Host.create(T.allocator, io, &spec, .{ .dir = x.dir, .env_text = "LYN_ENV=production\nAPP_KEY=0123456789abcdef0123456789abcdef\n" }, &out.writer);
    errdefer std.debug.print("{s}\n", .{out.written()});
    const host = x.host orelse return error.AppDidNotStart;
    try T.expect(host.production);
    try Asked.listen(host.db.?);

    for ([_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "GET", "/plain", "", "<p>Plain</p>" },
        .{ "GET", "/counter", "", "data-pe-id" },
        .{ "GET", "/api/ping", "", "{\"pong\":true}" },
        .{ "POST", "/_lyn/rpc", "{\"fn\":\"saveNote\",\"args\":[\"hi\"]}", "\"hi\"" },
        .{ "GET", "/nowhere", "", "Not Found" },
    }) |ask| for (0..2) |_| {
        errdefer std.debug.print("{s} {s}: {d} statement(s)\n", .{ ask[0], ask[1], Asked.statements });
        Asked.statements = 0;
        const got = try x.ask(ask[0], ask[1], &.{ .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" }, .{ "Accept", "text/html" } }, ask[2]);
        try T.expect(std.mem.indexOf(u8, got.body, ask[3]) != null);
        try T.expectEqual(@as(usize, 0), Asked.statements);
        try T.expect(std.mem.indexOf(u8, got.body, list) == null);
        try T.expectEqualStrings("", got.cookie);
    };

    // A page whose browser code asks what the visitor may do carries the list, and it is this visitor's
    const secrets = "/if/secrets";
    try T.expect(std.mem.indexOf(u8, (try x.ask("GET", secrets, &.{}, "")).body, list ++ "[]\"") != null);
    x.cookie = (try x.ask("GET", "/api/sign-in", &.{}, "")).cookie;
    // Who is signed in is read for every request with a session, and for a page like the counter no more than that
    var asked: [4]usize = undefined;
    for ([_][]const u8{ "/api/ping", "/plain", "/counter", secrets }, &asked) |path, *n| {
        Asked.statements = 0;
        const got = try x.ask("GET", path, &.{}, "");
        n.* = Asked.statements;
        const has_list = std.mem.indexOf(u8, got.body, list ++ "[&quot;reports.read&quot;]\"") != null;
        try T.expectEqual(path.ptr == secrets.ptr, has_list);
    }
    errdefer std.debug.print("statements: {any}\n", .{asked});
    try T.expect(asked[0] > 0 and asked[3] > asked[0]);
    try T.expectEqualSlices(usize, &.{ asked[0], asked[0] }, asked[1..3]);

    // Studio's list of requests: there is no Studio in production
    try T.expectEqual(@as(usize, 0), host.profiler.counts().requests);
}
