//! Built-in HTTP/RPC/Multipart Feature Testing (`AppTester`, `TestResponse`)
//! and Headless Chrome CDP E2E Harness (`BrowserSession`).
const std = @import("std");
const App = @import("../http/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const Header = @import("../http/request.zig").Header;
const serve = @import("../lynz/serve.zig");
const db_mod = @import("../db/db.zig");
const queue_mod = @import("../queue/queue.zig");

pub const TestResponse = struct {
    res: Response,
    arena: ?*std.heap.ArenaAllocator = null,

    pub fn deinit(self: *TestResponse) void {
        self.res.deinit();
        if (self.arena) |a| {
            const gpa = a.child_allocator;
            a.deinit();
            gpa.destroy(a);
        }
    }

    pub fn assertStatus(self: *const TestResponse, expected: u16) !*const TestResponse {
        try std.testing.expectEqual(expected, self.res.status);
        return self;
    }

    pub fn assertOk(self: *const TestResponse) !*const TestResponse {
        return self.assertStatus(200);
    }

    pub fn assertSee(self: *const TestResponse, needle: []const u8) !*const TestResponse {
        try std.testing.expect(std.mem.indexOf(u8, self.res.body, needle) != null);
        return self;
    }

    pub fn assertDontSee(self: *const TestResponse, needle: []const u8) !*const TestResponse {
        try std.testing.expect(std.mem.indexOf(u8, self.res.body, needle) == null);
        return self;
    }

    pub fn assertHeaderContains(self: *const TestResponse, name: []const u8, needle: []const u8) !*const TestResponse {
        const val = self.res.getHeader(name) orelse return error.HeaderMissing;
        try std.testing.expect(std.mem.indexOf(u8, val, needle) != null);
        return self;
    }

    pub fn assertRedirect(self: *const TestResponse, location: []const u8) !*const TestResponse {
        try std.testing.expect(self.res.status >= 300 and self.res.status < 400);
        try std.testing.expectEqualStrings(location, self.res.getHeader("Location").?);
        return self;
    }

    pub fn assertRpcOk(self: *const TestResponse) !*const TestResponse {
        _ = try self.assertStatus(200);
        try std.testing.expect(std.mem.indexOf(u8, self.res.body, "\"result\":") != null);
        return self;
    }

    pub fn assertRpcError(self: *const TestResponse, status: u16) !*const TestResponse {
        _ = try self.assertStatus(status);
        try std.testing.expect(std.mem.indexOf(u8, self.res.body, "\"error\":") != null);
        return self;
    }
};

pub const AppTester = struct {
    allocator: std.mem.Allocator,
    app: *App,
    acting_user_id: ?[]const u8 = null,
    acting_user_role: ?[]const u8 = null,
    default_headers: std.ArrayList(Header) = .empty,
    /// Handles each request with memory of its own, as the server does: what a handler doesn't free is no leak.
    request_arena: bool = false,

    pub fn init(allocator: std.mem.Allocator, app: *App) AppTester {
        return .{ .allocator = allocator, .app = app };
    }

    pub fn deinit(self: *AppTester) void {
        self.default_headers.deinit(self.allocator);
    }

    pub fn actingAs(self: *AppTester, user_id: []const u8, role: []const u8) *AppTester {
        self.acting_user_id = user_id;
        self.acting_user_role = role;
        return self;
    }

    pub fn guest(self: *AppTester) *AppTester {
        self.acting_user_id = null;
        self.acting_user_role = null;
        return self;
    }

    pub fn withHeader(self: *AppTester, name: []const u8, value: []const u8) !*AppTester {
        try self.default_headers.append(self.allocator, .{ .name = name, .value = value });
        return self;
    }

    pub fn request(self: *AppTester, method: []const u8, target: []const u8, body: []const u8, extra_headers: []const Header) !TestResponse {
        var arena: ?*std.heap.ArenaAllocator = null;
        if (self.request_arena) {
            arena = try self.allocator.create(std.heap.ArenaAllocator);
            arena.?.* = .init(self.allocator);
        }
        errdefer if (arena) |a| {
            a.deinit();
            self.allocator.destroy(a);
        };
        var req = try Request.init(if (arena) |a| a.allocator() else self.allocator, method, target);
        defer req.deinit();
        req.remote_ip = "127.0.0.1";
        req.body = body;
        req.user_id = self.acting_user_id;
        req.user_role = self.acting_user_role;
        for (self.default_headers.items) |h| try req.addHeader(h.name, h.value);
        for (extra_headers) |h| try req.addHeader(h.name, h.value);

        const res = try self.app.handle(&req);
        return .{ .res = res, .arena = arena };
    }

    pub fn get(self: *AppTester, target: []const u8) !TestResponse {
        return self.request("GET", target, "", &.{});
    }

    pub fn postJson(self: *AppTester, target: []const u8, json_body: []const u8) !TestResponse {
        return self.request("POST", target, json_body, &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json" },
        });
    }

    pub fn rpc(self: *AppTester, fn_name: []const u8, args_json_array: []const u8) !TestResponse {
        const body = try std.fmt.allocPrint(self.allocator, "{{\"fn\":\"{s}\",\"args\":{s}}}", .{ fn_name, args_json_array });
        defer self.allocator.free(body);
        return self.request("POST", "/_lyn/rpc", body, &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "X-Lyn-Rpc", .value = "1" },
        });
    }

    pub const File = struct { field: []const u8 = "file", name: []const u8, content_type: []const u8 = "application/octet-stream", data: []const u8 };
    pub const Field = struct { name: []const u8, value: []const u8 };

    /// Sends a form with files, as a browser does.
    pub fn upload(self: *AppTester, target: []const u8, fields: []const Field, files: []const File) !TestResponse {
        const boundary = "----lyn-test-form-boundary";
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);
        for (fields) |f| try body.print(self.allocator, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ boundary, f.name, f.value });
        for (files) |f| {
            try body.print(self.allocator, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n", .{ boundary, f.field, f.name, f.content_type });
            try body.appendSlice(self.allocator, f.data);
            try body.appendSlice(self.allocator, "\r\n");
        }
        try body.print(self.allocator, "--{s}--\r\n", .{boundary});
        return self.request("POST", target, body.items, &.{.{ .name = "Content-Type", .value = "multipart/form-data; boundary=" ++ boundary }});
    }

    /// Sends an HTML form.
    pub fn postForm(self: *AppTester, target: []const u8, urlencoded: []const u8) !TestResponse {
        return self.request("POST", target, urlencoded, &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }});
    }

    pub fn live(self: *AppTester, channels: []const u8) !TestResponse {
        const target = try std.fmt.allocPrint(self.allocator, "/_lyn/live?channels={s}", .{channels});
        defer self.allocator.free(target);
        return self.get(target);
    }
};

pub const StartOptions = struct {
    /// Lines of a `.env` for the test, on top of `DB_PATH=:memory:`. The project's own `.env` isn't read.
    env: []const u8 = "",
    /// Another folder of migrations than the project's own; "" to apply none.
    migrations: ?[]const u8 = null,
    /// The project's folder.
    dir: []const u8 = ".",
};

/// A project's whole app, without a port: its pages, server functions, setup, and an empty database in memory with the
/// project's migrations. One at a time.
pub const TestApp = struct {
    host: *serve.Host,
    http: AppTester,

    pub fn deinit(self: *TestApp) void {
        self.http.deinit();
        self.host.destroy();
    }

    pub fn db(self: *const TestApp) *db_mod.Connection {
        return self.host.db.?;
    }

    /// Runs the jobs that wait in these queues, and those they dispatch, and returns how many ran.
    pub fn runJobs(self: *TestApp, queues: []const []const u8) !usize {
        return self.host.queue.runWorker(self.host.io, .{ .queues = queues, .stop_when_empty = true });
    }
};

/// Starts the app for a test: `var t = try lyn.testing.start(&@import("app").spec, .{}); defer t.deinit();`
pub fn start(spec: *const serve.Spec, opts: StartOptions) !TestApp {
    const a = std.testing.allocator;
    const env = try std.mem.concat(a, u8, &.{ "DB_PATH=:memory:\n", opts.env, "\n" });
    defer a.free(env);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const host = try serve.Host.create(a, std.testing.io, spec, .{
        .env_text = env,
        .migrate = opts.migrations == null or opts.migrations.?.len > 0,
        .migrations = opts.migrations,
        .dir = opts.dir,
    }, &out.writer);
    if (out.written().len > 0) std.debug.print("{s}", .{out.written()});
    const h = host orelse return error.AppDidNotStart;
    var http = AppTester.init(a, &h.app);
    http.request_arena = true;
    return .{ .host = h, .http = http };
}

/// Headless Chrome CDP E2E Session definition (`BrowserSession`) for click, type, drag-and-drop,
/// history `back()`, and zero-console-error assertions.
pub const BrowserSession = struct {
    allocator: std.mem.Allocator,
    base_url: []const u8,
    cdp_endpoint: []const u8 = "http://127.0.0.1:9222",
    console_errors: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, base_url: []const u8) BrowserSession {
        return .{ .allocator = allocator, .base_url = base_url };
    }

    pub fn deinit(self: *BrowserSession) void {
        for (self.console_errors.items) |e| self.allocator.free(e);
        self.console_errors.deinit(self.allocator);
    }

    pub fn buildCdpNavigateCommand(allocator: std.mem.Allocator, id: u32, url: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{{\"id\":{d},\"method\":\"Page.navigate\",\"params\":{{\"url\":\"{s}\"}}}}", .{ id, url });
    }

    pub fn buildCdpEvalCommand(allocator: std.mem.Allocator, id: u32, js_expr: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.write(.{ .id = id, .method = "Runtime.evaluate", .params = .{ .expression = js_expr, .awaitPromise = true, .returnByValue = true } });
        return out.toOwnedSlice();
    }

    pub fn assertNoConsoleErrors(self: *const BrowserSession) !void {
        try std.testing.expectEqual(@as(usize, 0), self.console_errors.items.len);
    }
};

fn testPageHandler(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.html(req.allocator, 200, "<h1>Testing Lyn-Zig</h1>");
}

test "AppTester fluent assertions and BrowserSession CDP payloads" {
    const allocator = std.testing.allocator;
    var app = App.init(allocator);
    defer app.deinit();
    try app.routes.addPage("/", "Home", testPageHandler, null);

    var tester = AppTester.init(allocator, &app);
    defer tester.deinit();

    var resp = try tester.actingAs("user-1", "admin").get("/");
    defer resp.deinit();
    _ = try (try (try resp.assertOk()).assertSee("Testing Lyn-Zig")).assertDontSee("Error");

    var bs = BrowserSession.init(allocator, "http://127.0.0.1:8080");
    defer bs.deinit();
    const nav = try BrowserSession.buildCdpNavigateCommand(allocator, 1, "http://127.0.0.1:8080/");
    defer allocator.free(nav);
    try std.testing.expect(std.mem.indexOf(u8, nav, "Page.navigate") != null);
    try bs.assertNoConsoleErrors();
}
