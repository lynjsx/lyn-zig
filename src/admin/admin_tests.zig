//! What the Admin Console answers: as the contract says (`contract.zig`), to whom, and when something is missing, odd,
//! from elsewhere, changed in the meantime or asked for twice.
const std = @import("std");
const admin_mod = @import("admin.zig");
const schema = @import("schema.zig");
const contract = @import("../dev/contract.zig");
const pages = @import("../dev/pages.zig");
const people_mod = @import("../dev/people.zig");
const auth_mod = @import("../auth/auth.zig");
const perms_mod = @import("../auth/permissions.zig");
const db_mod = @import("../db/db.zig");
const rpc_mod = @import("../http/rpc.zig");
const middleware = @import("../http/middleware.zig");
const running = @import("../core/running.zig");
const project = @import("../compiler/project.zig");
const lynz = @import("../lynz/lynz.zig");
const App = @import("../http/app.zig").App;
const Request = @import("../http/request.zig").Request;
const UploadedFile = @import("../http/request.zig").UploadedFile;
const Response = @import("../http/response.zig").Response;
const studio_tests = @import("../dev/studio_tests.zig");

const T = std.testing;
const Value = std.json.Value;
const Got = studio_tests.Got;
const Header = studio_tests.Header;
const AdminPanel = admin_mod.AdminPanel;
const AdminOptions = admin_mod.AdminOptions;

const secret = "super-secret-signing-key-0123456789abcdef";
const password = "correct horse battery staple";

/// Who asks, and how.
const Ask = struct {
    method: []const u8 = "GET",
    host: ?[]const u8 = "localhost:8080",
    ip: []const u8 = "127.0.0.1",
    user: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    /// Of the Console's own page
    own: bool = true,
    headers: []const Header = &.{},
    body: []const u8 = "",
};

/// An app with the Admin Console.
const Bench = struct {
    arena: std.heap.ArenaAllocator,
    app: App,
    adm: AdminPanel,
    perms: perms_mod.Permissions,
    mgr: auth_mod.AuthManager,
    conn: ?db_mod.Connection = null,
    scan: ?project.ProjectScan = null,
    cookie: []const u8 = "",

    fn init(self: *Bench, opts: AdminOptions) !void {
        self.* = .{ .arena = .init(T.allocator), .app = App.init(T.allocator), .adm = .init(T.allocator, opts), .perms = .init(T.allocator), .mgr = try .init(T.allocator, secret) };
        self.mgr.attachPermissions(&self.perms);
        self.adm.attachAuth(&self.mgr, &self.perms);
        self.adm.app = &self.app;
        self.adm.io = T.io;
        self.adm.now_sec_override = 1000;
        self.adm.opts.secret = secret;
        self.app.io = T.io;
        self.app.mountAdmin("/_lyn/admin", AdminPanel.handleHttp, &self.adm);
        running.io = T.io;
        running.setAuth(&self.mgr);
    }

    fn deinit(self: *Bench) void {
        running.setAuth(null);
        running.io = null;
        self.adm.deinit();
        self.app.deinit();
        self.mgr.deinit();
        self.perms.deinit();
        if (self.scan) |*s| s.deinit();
        if (self.conn) |*c| c.deinit();
        self.arena.deinit();
    }

    fn a(self: *Bench) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Users with this password, and the app's own sign-in for them.
    fn withUsers(self: *Bench, users: []const [4][]const u8) !void {
        if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
        self.conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", true);
        const conn = &self.conn.?;
        try conn.exec("CREATE TABLE users (id TEXT PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT)");
        const hash = try auth_mod.hashPasswordDefault(self.a(), T.io, password);
        for (users) |u| _ = try conn.execute("INSERT INTO users VALUES (?, ?, ?, ?, ?)", &.{ .{ .text = u[0] }, .{ .text = u[1] }, .{ .text = u[2] }, .{ .text = u[3] }, .{ .text = hash } });
        try self.mgr.attachDb(conn);
        self.mgr.users = .{};
        self.adm.sessions.db = conn;
        self.adm.people.db = conn;
    }

    /// The panels of these sources, with `handlers` for what an app's program would have.
    fn withProject(self: *Bench, sources: []const project.Embedded, own: []const schema.OwnFn) !void {
        self.scan = try project.ProjectScan.fromSources(T.allocator, "", try project.ProjectConfig.parse(T.allocator, "{\"extension\": \"lzig\"}"), sources);
        self.adm.scan = &self.scan.?;
        for (self.scan.?.routes.items) |r| if (!std.mem.eql(u8, r.kind, "page")) try self.app.routes.add(.{ .method = r.method, .pattern = r.path, .kind = .endpoint, .name = r.symbol, .source_file = r.source_file, .handler = echo });
        @import("../lynz/serve.zig").applyDirectives(&self.app, &self.scan.?);
        self.adm.project_items = try schema.itemsOf(self.adm.arena.allocator(), &self.app, &self.scan.?, own);
    }

    fn send(self: *Bench, sub: []const u8, ask: Ask) !Got {
        var req = try Request.init(T.allocator, ask.method, try std.fmt.allocPrint(self.a(), "/_lyn/admin{s}", .{sub}));
        defer req.deinit();
        req.remote_ip = ask.ip;
        req.user_id = ask.user;
        if (ask.host) |h| try req.addHeader("Host", h);
        if (ask.own) try req.addHeader("X-Lyn-Admin", "1");
        const cookie = ask.cookie orelse self.cookie;
        if (cookie.len > 0) try req.addHeader("Cookie", cookie);
        for (ask.headers) |h| try req.addHeader(h[0], h[1]);
        req.body = ask.body;
        var res = try self.app.handle(&req);
        defer res.deinit();
        const text = try self.a().dupe(u8, res.body);
        var headers: std.ArrayList(Header) = .empty;
        var cookies: []const u8 = "";
        for (res.headers.items) |h| {
            try headers.append(self.a(), .{ try self.a().dupe(u8, h.name), try self.a().dupe(u8, h.value) });
            if (std.ascii.eqlIgnoreCase(h.name, "set-cookie") and std.mem.startsWith(u8, h.value, "_lyn_admin=")) cookies = try self.a().dupe(u8, h.value[0 .. std.mem.indexOfScalar(u8, h.value, ';') orelse h.value.len]);
        }
        const got: Got = .{ .status = res.status, .json = std.json.parseFromSliceLeaky(Value, self.a(), text, .{}) catch .null, .text = text, .cookie = cookies, .headers = headers.items };
        for ([_]Header{ .{ "X-Frame-Options", "DENY" }, .{ "Cache-Control", "no-store" }, .{ "X-Content-Type-Options", "nosniff" }, .{ "Cross-Origin-Resource-Policy", "same-origin" } }) |h| try T.expectEqualStrings(h[1], got.header(h[0]));
        // Every refusal says that it is one, and why
        if (res.status >= 400 and got.json != .null) {
            try T.expect(got.at("ok") == .bool and !got.is("ok"));
            try T.expect(got.at("error") == .string and got.str("error").len > 0);
        }
        return got;
    }

    fn status(self: *Bench, sub: []const u8, ask: Ask) !u16 {
        return (try self.send(sub, ask)).status;
    }

    fn post(self: *Bench, action: []const u8, value: anytype) !Got {
        return self.send(try std.fmt.allocPrint(self.a(), "/api/{s}", .{action}), .{ .method = "POST", .body = try rpc_mod.encodeValue(self.a(), value) });
    }

    /// An answer that the contract knows.
    fn done(self: *Bench, action: []const u8, value: anytype) !Got {
        const got = try self.post(action, value);
        errdefer std.debug.print("{s}: {d} {s}\n", .{ action, got.status, got.text });
        try T.expectEqual(@as(u16, 200), got.status);
        try contract.check(self.a(), action, got.json);
        return got;
    }

    fn read(self: *Bench, action: []const u8) !Got {
        const got = try self.send(try std.fmt.allocPrint(self.a(), "/api/{s}", .{action}), .{});
        errdefer std.debug.print("{s}: {d} {s}\n", .{ action, got.status, got.text });
        try T.expectEqual(@as(u16, 200), got.status);
        try contract.check(self.a(), action[0 .. std.mem.indexOfScalar(u8, action, '?') orelse action.len], got.json);
        return got;
    }

    fn refused(self: *Bench, want: u16, why: []const u8, action: []const u8, value: anytype) !void {
        const got = try self.post(action, value);
        errdefer std.debug.print("{s}: {d} {s}\n", .{ action, got.status, got.text });
        try T.expectEqual(want, got.status);
        try T.expect(std.mem.indexOf(u8, got.say(), why) != null);
    }

    fn signIn(self: *Bench, name: []const u8, pass: []const u8) !Got {
        return self.post("login", .{ .username = name, .password = pass });
    }

    fn item(self: *Bench, id: []const u8) !Got {
        const got = try self.read("schema");
        for (got.at("items").array.items) |it| if (std.mem.eql(u8, it.object.get("id").?.string, id)) return .{ .status = 200, .json = it, .text = id };
        std.debug.print("no item {s} in {s}\n", .{ id, got.text });
        return error.NoSuchItem;
    }
};

/// Answers with what it was asked.
fn echo(_: ?*anyopaque, req: *Request) anyerror!Response {
    if (std.mem.startsWith(u8, req.path, "/api/admin/broken")) return error.TheDatabaseIsAway;
    if (std.mem.startsWith(u8, req.path, "/api/admin/checked")) return Response.jsonRaw(req.allocator, 422, "{\"error\":\"Validation failed\",\"errors\":{\"name\":\"is short\",\"tags\":[\"one\",\"two\"]}}");
    if (std.mem.startsWith(u8, req.path, "/api/admin/none")) return Response.noContent(req.allocator);
    if (std.mem.startsWith(u8, req.path, "/api/admin/words")) return Response.text(req.allocator, 200, "just words");
    try req.setCookie("seen", "1", .{});
    return Response.jsonValue(req.allocator, 200, .{ .path = req.path, .query = req.query_string, .body = req.body, .user = req.user_id, .type = req.contentType(), .own = req.header("x-lyn-admin") });
}

const empty: struct {} = .{};

test "the pages, their methods and what isn't there" {
    var b: Bench = undefined;
    try b.init(.{ .title = "Shop & Admin" });
    defer b.deinit();
    const page = try b.send("", .{ .own = false });
    try T.expectEqual(@as(u16, 200), page.status);
    try T.expectEqualStrings(try pages.adminPage(b.a(), "/_lyn/admin", "Shop & Admin"), page.text);
    try T.expectEqual(@as(u16, 200), try b.status("/", .{ .own = false }));
    const sign_in = try b.send("/login", .{ .own = false });
    try T.expectEqual(@as(u16, 200), sign_in.status);
    try T.expect(std.mem.indexOf(u8, sign_in.text, "\"devAccounts\":[]") != null);
    for ([_][]const u8{ "", "/login" }) |p| {
        const no = try b.send(p, .{ .method = "POST" });
        try T.expectEqual(@as(u16, 405), no.status);
        try T.expectEqualStrings("GET, HEAD", no.header("Allow"));
        try T.expectEqual(@as(u16, 200), try b.status(p, .{ .method = "HEAD" }));
    }
    try T.expectEqual(@as(u16, 404), try b.status("/other", .{}));
    try T.expectEqual(@as(u16, 404), try b.status("/api/other", .{}));
    try T.expectEqual(@as(u16, 404), try b.status("/api/rbac/other", .{}));
    try T.expectEqual(@as(u16, 404), try b.status("/api/csv-preview", .{ .method = "POST" }));
    for ([_]Header{ .{ "schema", "GET" }, .{ "docs", "GET" }, .{ "rbac", "GET" }, .{ "rbac/inspect", "GET" }, .{ "login", "POST" }, .{ "logout", "POST" }, .{ "dev-login", "POST" }, .{ "invoke", "POST" }, .{ "rbac/roles", "POST, DELETE" }, .{ "rbac/groups", "POST, DELETE" }, .{ "rbac/permissions", "POST, DELETE" } }) |x| {
        const got = try b.send(try std.fmt.allocPrint(b.a(), "/api/{s}", .{x[0]}), .{ .method = "PUT" });
        errdefer std.debug.print("{s} {s}\n", .{ x[0], got.text });
        try T.expectEqual(@as(u16, 405), got.status);
        try T.expectEqualStrings(x[1], got.header("Allow"));
    }
    const docs = try b.send("/api/docs", .{});
    try T.expectEqualStrings(pages.adminDocs(), docs.text);
    try T.expectEqual(@as(usize, 9), docs.len("sections"));
}

test "an app with nothing in it has an empty console" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    const got = try b.read("schema");
    try T.expectEqual(@as(usize, 0), got.len("items"));
    try T.expectEqual(@as(usize, 0), got.len("groups"));
    try T.expectEqualStrings("dev-loopback", got.str("mode"));
    try T.expect(got.at("user") == .null and !got.is("loggedIn") and !got.is("loginAvailable"));
    try T.expectEqual(@as(usize, pages.admin_features.len), got.len("features"));
    const rbac = try b.read("rbac");
    try T.expect(!rbac.is("dbAvailable"));
    for ([_][]const u8{ "permissions", "roles", "groups", "users" }) |k| try T.expectEqual(@as(usize, 0), rbac.len(k));
}

test "who gets to the console in development: this computer, under its own names, from its own page" {
    var b: Bench = undefined;
    try b.init(.{ .hosts = "shop.test, tunnel.example" });
    defer b.deinit();
    const C = struct { u16, Ask };
    for ([_]C{
        .{ 200, .{} },
        .{ 200, .{ .host = "127.0.0.1:8080", .ip = "::1" } },
        .{ 200, .{ .host = "[::1]:8080" } },
        .{ 200, .{ .host = "app.localhost" } },
        .{ 200, .{ .host = null } },
        .{ 200, .{ .host = "192.168.1.5:8080" } }, // this computer, by its address
        .{ 200, .{ .host = "shop.test:8080" } },
        .{ 200, .{ .headers = &.{.{ "X-Forwarded-For", "127.0.0.1" }} } },
        .{ 200, .{ .headers = &.{ .{ "Origin", "http://localhost:8080" }, .{ "Sec-Fetch-Site", "same-origin" } } } },
        // Somebody elsewhere, straight or through something on this computer
        .{ 403, .{ .ip = "192.168.1.9" } },
        .{ 403, .{ .ip = "192.168.1.9", .headers = &.{.{ "X-Forwarded-For", "127.0.0.1" }} } },
        .{ 403, .{ .headers = &.{.{ "X-Forwarded-For", "203.0.113.9" }} } },
        .{ 403, .{ .headers = &.{ .{ "X-Forwarded-For", "127.0.0.1" }, .{ "X-Forwarded-For", "203.0.113.9" } } } },
        .{ 403, .{ .headers = &.{.{ "CF-Connecting-IP", "203.0.113.9" }} } },
        .{ 403, .{ .headers = &.{.{ "Forwarded", "for=203.0.113.9" }} } },
        // Another site's name for this computer, and what only looks like one of its own
        .{ 403, .{ .host = "evil.example" } },
        .{ 403, .{ .host = "[::1].evil.example" } },
        .{ 403, .{ .host = "localhost:80@evil" } },
        .{ 403, .{ .host = "localhost.evil.example" } },
        .{ 403, .{ .host = "\xff\x00localhost" } },
        .{ 403, .{ .host = "" } },
        .{ 403, .{ .headers = &.{.{ "Host", "evil.example" }} } },
        // Another site's page
        .{ 403, .{ .headers = &.{.{ "Origin", "http://evil.example" }} } },
        .{ 403, .{ .headers = &.{.{ "Origin", "http://localhost:3000" }} } },
        .{ 403, .{ .headers = &.{.{ "Sec-Fetch-Site", "cross-site" }} } },
        .{ 403, .{ .headers = &.{.{ "Sec-Fetch-Site", "same-site" }} } },
        .{ 403, .{ .headers = &.{ .{ "Sec-Fetch-Site", "same-origin" }, .{ "Sec-Fetch-Site", "cross-site" } } } },
        .{ 403, .{ .headers = &.{.{ "Sec-Fetch-Site", "\xff" }} } },
        .{ 403, .{ .own = false } },
    }, 0..) |c, i| {
        const got = try b.send("/api/schema", c[1]);
        errdefer std.debug.print("case {d}: {d} {s}\n", .{ i, got.status, got.text });
        try T.expectEqual(c[0], got.status);
    }
    const say = (try b.send("", .{ .host = "evil.example:8080" })).say();
    try T.expectEqualStrings("Lyn Admin does not answer to Host 'evil.example'. Add LYN_ADMIN_HOSTS=evil.example to .env.", say);

    // At an allowed name the developer is let in, but isn't offered a sign-in without a password: a tunnel may have it
    const there = try b.send("/login", .{ .host = "shop.test" });
    try T.expect(std.mem.indexOf(u8, there.text, "\"openAtLocalhost\":true") != null);
    try T.expect(std.mem.indexOf(u8, (try b.send("/login", .{})).text, "\"openAtLocalhost\"") == null);
    try T.expectEqual(AdminPanel.Access.none, try accessOf(&b, .{ .host = "shop.test" }));
    try T.expectEqual(AdminPanel.Access.full, try accessOf(&b, .{}));
}

fn accessOf(b: *Bench, ask: Ask) !AdminPanel.Access {
    var req = try Request.init(T.allocator, "GET", "/report");
    defer req.deinit();
    req.remote_ip = ask.ip;
    req.user_id = ask.user;
    if (ask.host) |h| try req.addHeader("Host", h);
    if (ask.cookie) |c| try req.addHeader("Cookie", c);
    for (ask.headers) |h| try req.addHeader(h[0], h[1]);
    return b.adm.accessOf(&req);
}

test "the Host rule stays in development with a password, and is a list in production" {
    var b: Bench = undefined;
    try b.init(.{ .admin_password = password });
    defer b.deinit();
    try T.expectEqual(@as(u16, 403), try b.status("/login", .{ .host = "evil.example" }));
    try T.expectEqual(@as(u16, 200), try b.status("/login", .{ .host = "10.0.0.4" }));
    // (a password lets people elsewhere in)
    try T.expectEqual(@as(u16, 200), try b.status("/login", .{ .ip = "10.0.0.9", .host = "10.0.0.4" }));
    b.adm.opts.production = true;
    try T.expectEqual(@as(u16, 200), try b.status("/login", .{ .ip = "203.0.113.9", .host = "shop.example" }));
    b.adm.opts.allowed_hosts = &.{"admin.shop.example"};
    try T.expectEqual(@as(u16, 403), try b.status("/login", .{ .ip = "203.0.113.9", .host = "shop.example" }));
    try T.expectEqual(@as(u16, 403), try b.status("/login", .{ .ip = "203.0.113.9", .host = "localhost" }));
    try T.expectEqual(@as(u16, 200), try b.status("/login", .{ .ip = "203.0.113.9", .host = "admin.shop.example:443" }));
    try T.expectEqual(@as(u16, 200), try b.status("/login", .{ .ip = "203.0.113.9", .host = null }));
    // With a rule of the app's own, names are only asked for when there is a list
    b.adm.opts = .{ .ability = "admin.access" };
    try T.expectEqual(@as(u16, 200), try b.status("/login", .{ .host = "shop.example" }));
    b.adm.opts.hosts = "shop.test";
    try T.expectEqual(@as(u16, 403), try b.status("/login", .{ .host = "shop.example" }));
    try T.expectEqual(@as(u16, 200), try b.status("/login", .{ .host = "localhost" }));
}

test "in production nobody gets in until something says who may, and the answer says so" {
    var b: Bench = undefined;
    try b.init(.{ .production = true });
    defer b.deinit();
    for ([_][]const u8{ "", "/login", "/api/schema", "/api/dev-login" }) |p| {
        const got = try b.send(p, .{});
        try T.expectEqual(@as(u16, 403), got.status);
        try T.expect(std.mem.indexOf(u8, got.say(), "LYN_ADMIN_PASSWORD") != null);
    }
    b.adm.opts.admin_password = "";
    b.adm.opts.admin_password_hash = "";
    try T.expectEqual(@as(u16, 403), try b.status("/login", .{}));
    b.adm.opts.admin_password = password;
    const page = try b.send("", .{ .ip = "203.0.113.9" });
    try T.expectEqual(@as(u16, 200), page.status);
    try T.expect(std.mem.indexOf(u8, page.text, "{\"studioUrl\":null,\"devAccounts\":[]}") != null);
    // In development without a way in, and without this computer as one
    b.adm.opts = .{ .allow_loopback_dev = false };
    try T.expectEqual(@as(u16, 403), try b.status("", .{}));
    try T.expectEqual(@as(u16, 403), try b.status("/api/schema", .{}));
}

test "the admin password: who it is for, and what ends its sessions" {
    var b: Bench = undefined;
    try b.init(.{ .production = true, .admin_password = password });
    defer b.deinit();
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
    // A guest gets the page to sign in at, in place of the console
    try T.expect(std.mem.indexOf(u8, (try b.send("", .{})).text, "\"devAccounts\"") != null);
    try T.expectEqual(@as(u16, 401), try b.status("", .{ .headers = &.{.{ "Accept", "application/json" }} }));
    try T.expectEqual(@as(u16, 422), (try b.post("login", .{ .password = password })).status);
    try T.expectEqual(@as(u16, 422), (try b.signIn("admin", "")).status);
    try T.expectEqual(@as(u16, 422), (try b.post("login", .{ .email = @as([]const u8, "admin"), .password = @as([]const []const u8, &.{password}) })).status);
    try T.expectEqual(@as(u16, 401), (try b.signIn("admin", "guess")).status);
    try T.expectEqual(@as(u16, 401), (try b.signIn("somebody", password)).status);
    try T.expectEqual(@as(u16, 403), try b.status("/api/login", .{ .own = false, .method = "POST", .body = "{\"username\":\"admin\",\"password\":\"" ++ password ++ "\"}" }));

    const in = try b.signIn("Admin", password);
    try T.expectEqual(@as(u16, 200), in.status);
    try T.expectEqualStrings("env-admin", in.str("user.id"));
    try T.expectEqualStrings("admin", in.str("user.role"));
    const set = in.header("Set-Cookie");
    for ([_][]const u8{ "; Secure", "; HttpOnly", "; SameSite=Strict", "; Path=/" }) |w| try T.expect(std.mem.indexOf(u8, set, w) != null);
    try T.expectEqual(@as(usize, "_lyn_admin=".len + 64), in.cookie.len);
    b.cookie = in.cookie;
    const got = try b.read("schema");
    try T.expectEqualStrings("guarded", got.str("mode"));
    try T.expect(got.is("loggedIn") and got.is("loginAvailable") and got.at("studioUrl") == .null);
    try T.expectEqualStrings("admin", got.str("user.name"));
    // From anywhere, and only with the whole token (H-11)
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{ .ip = "203.0.113.9", .host = "shop.example" }));
    for ([_][]const u8{ "_lyn_admin=adm_1_5", "_lyn_admin=", in.cookie[0 .. in.cookie.len - 1] }) |c| try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{ .cookie = c }));

    // A new sign-in is a new session, and ends the old one of the browser
    const again = try b.signIn("admin", password);
    try T.expect(!std.mem.eql(u8, in.cookie, again.cookie));
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{ .cookie = in.cookie }));
    b.cookie = again.cookie;
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{}));
    // Another password ends it, for good
    b.adm.opts.admin_password = "another";
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
    b.adm.opts.admin_password = password;
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));

    b.adm.opts.admin_user = "ada@shop.example";
    try T.expectEqual(@as(u16, 401), (try b.signIn("admin", password)).status);
    const ada = try b.post("login", .{ .email = " ADA@shop.example ", .password = password });
    try T.expectEqual(@as(u16, 200), ada.status);
    b.cookie = ada.cookie;
    // Its time is up
    b.adm.now_sec_override = 1000 + admin_mod.admin_session_ttl_sec;
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));

    // Signing out ends it on the server
    b.cookie = (try b.signIn("ada@shop.example", password)).cookie;
    const out = try b.post("logout", empty);
    try T.expectEqual(@as(u16, 200), out.status);
    try T.expect(std.mem.indexOf(u8, out.header("Set-Cookie"), "Max-Age=0") != null);
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
}

test "the admin password as a hash" {
    var b: Bench = undefined;
    try b.init(.{ .production = true, .admin_password = "not this one", .admin_password_hash = "junk" });
    defer b.deinit();
    try T.expectEqual(@as(u16, 401), (try b.signIn("admin", "junk")).status);
    b.adm.opts.admin_password_hash = try auth_mod.hashPassword(b.a(), T.io, password, 1000);
    try T.expectEqual(@as(u16, 401), (try b.signIn("admin", "not this one")).status);
    b.cookie = (try b.signIn("admin", password)).cookie;
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{}));
    b.adm.opts.admin_password_hash = try auth_mod.hashPassword(b.a(), T.io, password, 1000);
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
}

test "bodies that are no JSON object, and too many attempts from one address (H-14)" {
    var b: Bench = undefined;
    try b.init(.{ .admin_password = password });
    defer b.deinit();
    for ([_][]const u8{ "[]", "\"x\"", "{", "null", "\xff", "{\"username\":1}{", "7", "[1]", "true", "{'a':1}" }) |body| {
        try T.expectEqual(@as(u16, 400), try b.status("/api/login", .{ .method = "POST", .body = body }));
    }
    const no = try b.signIn("admin", password);
    try T.expectEqual(@as(u16, 429), no.status);
    try T.expectEqualStrings("60", no.header("Retry-After"));
    b.adm.now_sec_override = 1061;
    try T.expectEqual(@as(u16, 200), (try b.signIn("admin", password)).status);
}

test "admin logins are limited by the real address, by IPv6 network and for the account (H-45)" {
    var b: Bench = undefined;
    try b.init(.{ .production = true, .admin_password = password });
    defer b.deinit();
    const attempt = struct {
        fn f(x: *Bench, ip: []const u8, name: []const u8, pass: []const u8, forwarded: ?[]const u8) !u16 {
            const headers: []const Header = if (forwarded) |v| try x.a().dupe(Header, &.{.{ "X-Forwarded-For", v }}) else &.{};
            return x.status("/api/login", .{ .method = "POST", .ip = ip, .headers = headers, .body = try std.fmt.allocPrint(x.a(), "{{\"username\":\"{s}\",\"password\":\"{s}\"}}", .{ name, pass }) });
        }
    }.f;
    try T.expectEqual(@as(u16, 200), try attempt(&b, "198.51.100.7", "admin", password, null));
    // A new X-Forwarded-For for each attempt is still the same client
    for (0..10) |i| try T.expectEqual(@as(u16, 401), try attempt(&b, "203.0.113.9", "a", "no", try std.fmt.allocPrint(b.a(), "198.51.100.{d}", .{i})));
    try T.expectEqual(@as(u16, 429), try attempt(&b, "203.0.113.9", "a", "no", "198.51.100.99"));
    // So is another address of the same /64
    for (0..10) |i| _ = try attempt(&b, try std.fmt.allocPrint(b.a(), "2001:db8:1:2::{x}", .{i + 1}), "b", "no", null);
    try T.expectEqual(@as(u16, 429), try attempt(&b, "2001:db8:1:2:ffff::1", "b", "no", null));
    // Many addresses share the account's limit, however its name is written
    for (0..20) |i| try T.expectEqual(@as(u16, 401), try attempt(&b, try std.fmt.allocPrint(b.a(), "192.0.2.{d}", .{i}), if (i % 2 == 0) "admin" else "ADMIN", "no", null));
    try T.expectEqual(@as(u16, 429), try attempt(&b, "192.0.2.200", "admin", password, null));
    // They can't lock out who signed in from there before
    try T.expectEqual(@as(u16, 200), try attempt(&b, "198.51.100.7", "admin", password, null));
    b.adm.now_sec_override = 1400;
    try T.expectEqual(@as(u16, 401), try attempt(&b, "192.0.2.200", "admin", "no", null));
}

test "the app's own accounts: administrators, their password, their role, and a restart" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{})); // this computer, while the app has no users
    try b.withUsers(&.{ .{ "1", "Ada", "ada@example.com", "Admin" }, .{ "2", "Bob", "bob@example.com", "member" }, .{ "9007199254740993", "Zo\u{eb} \"</script>", "zoe@example.com", "owner" } });
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
    // The page offers the administrators, and nothing in their names ends its script
    const page = (try b.send("", .{})).text;
    try T.expect(std.mem.indexOf(u8, page, "ada@example.com") != null and std.mem.indexOf(u8, page, "bob@example.com") == null);
    try T.expect(std.mem.indexOf(u8, page, "Zo\u{eb} \\u0022\\u003C/script\\u003E") != null);

    try T.expectEqual(@as(u16, 401), (try b.signIn("nobody@example.com", password)).status);
    const bob = try b.signIn("bob@example.com", password);
    try T.expectEqual(@as(u16, 403), bob.status);
    try T.expect(std.mem.indexOf(u8, bob.say(), "isn't an administrator's") != null);
    const ada = try b.signIn("ada@example.com", password);
    try T.expectEqual(@as(u16, 200), ada.status);
    try T.expectEqualStrings("1", ada.str("user.id"));
    // She is signed in to the app too
    var app_too = false;
    for (ada.headers) |h| app_too = app_too or std.mem.startsWith(u8, h[1], auth_mod.session_cookie ++ "=");
    try T.expect(app_too);
    b.cookie = ada.cookie;
    try T.expectEqualStrings("Ada", (try b.read("schema")).str("user.name"));

    // The server starts again: the session is in the database, by its hash
    var second = AdminPanel.init(T.allocator, .{ .secret = secret });
    defer second.deinit();
    second.attachAuth(&b.mgr, &b.perms);
    second.people.db = &b.conn.?;
    second.sessions.db = &b.conn.?;
    second.now_sec_override = 1001;
    b.app.mountAdmin("/_lyn/admin", AdminPanel.handleHttp, &second);
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{}));
    // (with another APP_KEY nothing it says of the password can be checked)
    second.opts.secret = "another-secret-signing-key-0123456789abcd";
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
    b.app.mountAdmin("/_lyn/admin", AdminPanel.handleHttp, &b.adm);

    b.cookie = (try b.signIn("ada@example.com", password)).cookie;
    const conn = &b.conn.?;
    var kept = try conn.query(T.allocator, "SELECT id_hash FROM \"_lyn_admin_sessions\"", &.{});
    defer kept.deinit();
    for (kept.rows.items) |*r| try T.expect(std.mem.indexOf(u8, b.cookie, r.getText("id_hash").?) == null);
    // Demoted, she is out at once; so is a deleted account, and one whose password was changed
    try conn.exec("UPDATE users SET role = 'member' WHERE id = '1'");
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
    try conn.exec("UPDATE users SET role = 'admin' WHERE id = '1'");
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
    b.cookie = (try b.signIn("ada@example.com", password)).cookie;
    try conn.exec("UPDATE users SET password = 'pbkdf2_sha256$1$x$y' WHERE id = '1'");
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
    b.cookie = (try b.signIn("zoe@example.com", password)).cookie;
    try T.expectEqualStrings("9007199254740993", (try b.read("schema")).str("user.id"));
    try conn.exec("DELETE FROM users WHERE id = '9007199254740993'");
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
}

test "an ability decides among the app's users, and signs them in too" {
    var b: Bench = undefined;
    try b.init(.{ .production = true, .ability = "admin.access" });
    defer b.deinit();
    // Without the app's users there is nothing to sign in with
    try T.expectEqual(@as(u16, 400), (try b.signIn("ada@example.com", password)).status);
    try b.withUsers(&.{ .{ "1", "Ada", "ada@example.com", "" }, .{ "2", "Bob", "bob@example.com", "admin" } });
    try b.perms.createRole("staff", "Staff", "");
    try b.perms.setRolePermissions("staff", &.{"admin.access"});
    try b.perms.assignRoleToUser("1", "staff");
    // (a role's name isn't the ability)
    const bob = try b.signIn("bob@example.com", password);
    try T.expectEqual(@as(u16, 403), bob.status);
    try T.expect(std.mem.indexOf(u8, bob.say(), "'admin.access'") != null);
    b.cookie = (try b.signIn("ada@example.com", password)).cookie;
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{}));
    // The app's own session does as well
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{ .cookie = "", .user = "1" }));
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{ .cookie = "" }));
    try T.expectEqual(@as(u16, 403), try b.status("/api/schema", .{ .cookie = "", .user = "2" }));
    const page = try b.send("", .{ .cookie = "", .user = "2" });
    try T.expectEqual(@as(u16, 403), page.status);
    try T.expect(std.mem.indexOf(u8, page.text, "Signed-in account lacks the required") != null);
    try b.perms.removeRoleFromUser("1", "staff");
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));
}

test "a sign-in of the app's own, and a guard" {
    var b: Bench = undefined;
    try b.init(.{ .production = true, .authenticate = struct {
        fn f(_: std.mem.Allocator, _: *Request, name: []const u8, pass: []const u8) anyerror!?people_mod.Account {
            if (std.mem.eql(u8, name, "broken")) return error.DirectoryIsAway;
            return if (std.mem.eql(u8, pass, "ldap")) .{ .id = "u-7", .email = name, .role = "support" } else null;
        }
    }.f });
    defer b.deinit();
    try T.expectEqual(@as(u16, 401), (try b.signIn("ada", "x")).status);
    for ([_]struct { bool, []const u8, []const u8 }{ .{ true, "127.0.0.1", "Internal Server Error" }, .{ false, "192.0.2.7", "Internal Server Error" }, .{ false, "127.0.0.1", "DirectoryIsAway" } }) |c| {
        b.adm.opts.production = c[0];
        const away = try b.send("/api/login", .{ .method = "POST", .ip = c[1], .body = "{\"username\":\"broken\",\"password\":\"x\"}" });
        try T.expectEqual(@as(u16, 500), away.status);
        try T.expectEqualStrings(c[2], away.say());
    }
    b.adm.opts.production = true;
    const in = try b.signIn("ada", "ldap");
    try T.expectEqual(@as(u16, 200), in.status);
    try T.expectEqualStrings("ada", in.str("user.name"));
    b.cookie = in.cookie;
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{}));
    b.adm.opts.authenticate = null;
    b.adm.opts.admin_password = password;
    try T.expectEqual(@as(u16, 401), try b.status("/api/schema", .{}));

    // A guard decides alone, whoever is signed in
    b.cookie = (try b.signIn("admin", password)).cookie;
    b.adm.opts.guard = struct {
        fn f(_: ?*anyopaque, req: *const Request) bool {
            return req.header("x-vpn") != null;
        }
    }.f;
    try T.expectEqual(@as(u16, 403), try b.status("/api/schema", .{}));
    const page = try b.send("", .{});
    try T.expectEqual(@as(u16, 403), page.status);
    try T.expect(std.mem.indexOf(u8, page.text, "rejected by the configured admin guard") != null);
    try T.expectEqual(@as(u16, 200), try b.status("/api/schema", .{ .headers = &.{.{ "X-VPN", "1" }} }));
    try T.expectEqual(@as(u16, 200), try b.status("", .{ .headers = &.{.{ "X-VPN", "1" }} }));
}

fn twoAccounts(_: std.mem.Allocator) anyerror![]const people_mod.Account {
    return &.{ .{ .id = "7", .name = "Ada", .role = "admin" }, .{ .id = "8", .name = "Bob", .role = "member" } };
}

fn admits(_: ?*anyopaque, _: *const Request) bool {
    return true;
}

fn nobody(_: std.mem.Allocator, _: *Request, _: []const u8, _: []const u8) anyerror!?people_mod.Account {
    return null;
}

test "the quick sign-in is for the developer at this computer, and only without another way in (H-01)" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    b.adm.people.list = twoAccounts;
    const quick = struct {
        fn f(x: *Bench, ask: Ask) !u16 {
            var one = ask;
            one.method = "POST";
            one.body = "{\"id\":\"7\"}";
            return x.status("/api/dev-login", one);
        }
    }.f;
    const tunnel: Ask = .{ .headers = &.{.{ "CF-Connecting-IP", "203.0.113.9" }} };
    try T.expectEqual(@as(u16, 200), try quick(&b, .{}));
    try T.expectEqual(@as(u16, 200), try quick(&b, .{ .host = "127.0.0.1", .headers = &.{.{ "X-Forwarded-For", "127.0.0.1" }} }));
    try T.expectEqual(@as(u16, 403), try quick(&b, tunnel));
    try T.expectEqual(@as(u16, 403), try quick(&b, .{ .ip = "192.168.1.9" }));
    try T.expectEqual(@as(u16, 403), try quick(&b, .{ .host = null }));
    try T.expectEqual(@as(u16, 403), try quick(&b, .{ .own = false }));
    try T.expectEqual(@as(u16, 403), try quick(&b, .{ .headers = &.{.{ "Origin", "http://localhost:3000" }} }));
    // A name that the app allows, or this computer's address in the network, may be a tunnel's too
    b.adm.opts.hosts = "myapp.example";
    try T.expectEqual(@as(u16, 403), try quick(&b, .{ .host = "myapp.example" }));
    try T.expectEqual(@as(u16, 403), try quick(&b, .{ .host = "192.168.1.5" }));
    try T.expect(std.mem.indexOf(u8, (try b.send("/login", .{ .host = "myapp.example" })).text, "\"devAccounts\":[]") != null);
    try T.expect(std.mem.indexOf(u8, (try b.send("/login", .{})).text, "\"name\":\"Ada\"") != null);
    b.adm.opts.hosts = null;
    // Only an administrator, and only one that there is
    for ([_][]const u8{ "{\"id\":\"8\"}", "{\"id\":9}", "{\"id\":\"7x\"}" }) |body| try T.expectEqual(@as(u16, 403), try b.status("/api/dev-login", .{ .method = "POST", .body = body }));
    for ([_][]const u8{ "", "{}", "{\"id\":\"\"}", "{\"id\":[7]}", "{\"id\":true}", "{\"id\":7.5}" }) |body| try T.expectEqual(@as(u16, 422), try b.status("/api/dev-login", .{ .method = "POST", .body = body }));

    // Its session is good at this computer only, also for the app's own `//lyn:auth` routes (`accessOf`)
    const session = (try b.post("dev-login", .{ .id = 7 })).cookie;
    try T.expectEqual(AdminPanel.Access.full, try accessOf(&b, .{ .cookie = session }));
    try T.expectEqualStrings("Ada", (try b.send("/api/schema", .{ .cookie = session })).str("user.name"));
    try T.expectEqual(AdminPanel.Access.none, try accessOf(&b, .{ .cookie = session, .headers = tunnel.headers }));
    // (and is over from then on, here too: it was somebody else who had it)
    try T.expect((try b.send("/api/schema", .{ .cookie = session })).at("user") == .null);

    // Each other way in turns it off, and ends its sessions
    for ([_]AdminOptions{
        .{ .admin_password = password },
        .{ .admin_password_hash = "pbkdf2_sha256$1$x$x" },
        .{ .ability = "admin.access" },
        .{ .guard = admits },
        .{ .authenticate = nobody },
        .{ .production = true },
        .{ .allow_loopback_dev = false },
        // as `lynz serve` sets it with LYN_ADMIN_PASSWORD
        .{ .admin_password = password, .allow_loopback_dev = false },
    }, 0..) |opts, i| {
        errdefer std.debug.print("options {d}\n", .{i});
        b.adm.opts = .{ .secret = secret };
        const one = (try b.post("dev-login", .{ .id = 7 })).cookie;
        b.adm.opts = opts;
        b.adm.opts.secret = secret;
        try T.expectEqual(@as(u16, 403), try quick(&b, .{}));
        try T.expectEqual(if (opts.guard == null) AdminPanel.Access.none else .full, try accessOf(&b, .{ .cookie = one }));
        if (!opts.production and opts.guard == null) try T.expect(std.mem.indexOf(u8, (try b.send("/login", .{})).text, "\"devAccounts\":[]") != null);
    }
    // A session from before there were marks, and one of an account that is no administrator's any more
    b.adm.opts = .{ .secret = secret };
    try b.adm.sessions.put(b.a(), "old", .{ .how = .picked, .id = "7", .expires_at = 9000 }, 1000);
    try T.expectEqual(@as(?@import("signin.zig").Session, null), try sessionOf(&b, "_lyn_admin=old"));
    const last = (try b.post("dev-login", .{ .id = 7 })).cookie;
    b.adm.people.list = struct {
        fn f(_: std.mem.Allocator) anyerror![]const people_mod.Account {
            return &.{.{ .id = "7", .name = "Ada", .role = "member" }};
        }
    }.f;
    try T.expectEqual(@as(?@import("signin.zig").Session, null), try sessionOf(&b, last));
}

fn sessionOf(b: *Bench, cookie: []const u8) !?@import("signin.zig").Session {
    var req = try Request.init(T.allocator, "GET", "/");
    defer req.deinit();
    req.remote_ip = "127.0.0.1";
    try req.addHeader("Host", "localhost");
    try req.addHeader("Cookie", cookie);
    return @import("signin.zig").sessionOf(&b.adm, b.a(), &req);
}

// --- The panels -------------------------------------------------------------------------------------------------------------

const users_source =
    \\const lyn = @import("lyn");
    \\const Role = enum {
    \\    admin, // everything
    \\    @"read-only" = 4,
    \\    member,
    \\    pub fn name(self: Role) []const u8 {
    \\        return @tagName(self);
    \\    }
    \\};
    \\const Address = struct { city: []const u8 };
    \\
    \\/// All accounts, newest first
    \\//lyn:route GET /api/admin/users
    \\//lyn:admin group=Users order=2 columns="id, name,,email"
    \\pub fn listUsers(req: *lyn.Request, search: ?[]const u8, page: u32) ![]const u8 {
    \\    return "[]";
    \\}
    \\
    \\//lyn:route POST /api/admin/users/{id}/role
    \\//lyn:admin group=users title="Change Role" groupOrder=-5 order=2
    \\//lyn:permission users.role label="Change roles"
    \\//lyn:field note label="Why?" input=textarea rows=9 required=true help="Kept in the log" placeholder=...
    \\pub fn changeRole(id: i64, role: Role, note: ?[]const u8) !void {}
    \\
    \\//lyn:route POST /api/admin/users/import
    \\//lyn:admin group=Users type=import
    \\pub fn importUsers(file: lyn.UploadedFile, dryRun: ?bool) !void {}
    \\
    \\//lyn:route DELETE /api/admin/sessions/[token]
    \\pub fn endSession(token: []const u8) !void {}
    \\
    \\//lyn:route GET /api/public
    \\pub fn publicOne() !void {}
    \\
    \\//lyn:route GET /api/admin/hidden
    \\//lyn:admin hidden=true
    \\pub fn hiddenOne() !void {}
    \\
;
const jobs_source =
    \\const lyn = @import("lyn");
    \\//lyn:admin group="R&D" type=form danger=true confirm="Sure?" icon=bolt submitLabel=" Go " ability=jobs.run
    \\//lyn:field days default=30 min=1 max=90
    \\//lyn:field queue options="mail: E-mail, image"
    \\//lyn:auth jobs.admin
    \\//lyn:ratelimit 3 60
    \\pub fn pruneJobs(gpa: std.mem.Allocator, days: i64, queue: []const u8, ratio: f64, deep: bool, tags: []const []const u8, to: Address, apiToken: []const u8, email: []const u8, dueDate: []const u8, siteUrl: []const u8, message: []const u8) ![]const u8 {
    \\    return "{}";
    \\}
    \\//lyn:admin group="R D"
    \\pub fn salesTrend() ![]const u8 {
    \\    return "[]";
    \\}
    \\//lyn:admin group="レポート"
    \\pub fn kpiSummary() ![]const u8 {
    \\    return "{}";
    \\}
    \\//lyn:admin group=Docs
    \\pub fn auditLog() ![]const u8 {
    \\    return "[]";
    \\}
    \\pub fn helper() void {}
    \\//lyn:admin
    \\fn private() void {}
    \\pub fn adminPing() void {}
    \\//lyn:auth superadmin
    \\pub fn flushAll(n: i64) void {}
    \\
;

const Own = struct {
    fn prune(_: std.mem.Allocator, days: i64, queue: []const u8, _: f64, deep: bool, tags: []const []const u8, _: Value, _: []const u8, _: []const u8, _: []const u8, _: []const u8, _: []const u8) ![]const u8 {
        if (days == 13) return error.UnluckyNumber;
        return std.fmt.allocPrint(T.allocator, "{{\"days\":{d},\"queue\":\"{s}\",\"deep\":{},\"tags\":{d},\"big\":9007199254740993}}", .{ days, queue, deep, tags.len });
    }
    fn pruneJobs(_: ?*anyopaque, al: std.mem.Allocator, req: *Request, args: Value) anyerror!rpc_mod.RpcResult {
        var arena = std.heap.ArenaAllocator.init(al);
        defer arena.deinit();
        const got = try lynz.callAdmin(struct {
            fn f(x: std.mem.Allocator, a1: i64, a2: []const u8, a3: f64, a4: bool, a5: []const []const u8, a6: Value, a7: []const u8, a8: []const u8, a9: []const u8, a10: []const u8, a11: []const u8) ![]const u8 {
                const text = try prune(x, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11);
                defer T.allocator.free(text);
                return x.dupe(u8, text);
            }
        }.f, arena.allocator(), req, args);
        return if (got == .ok_json) .{ .ok_json = try al.dupe(u8, got.ok_json) } else got;
    }
    fn words(_: ?*anyopaque, al: std.mem.Allocator, req: *Request, args: Value) anyerror!rpc_mod.RpcResult {
        return lynz.callAdmin(struct {
            fn f() []const u8 {
                return "not {json";
            }
        }.f, al, req, args);
    }
    fn number(_: ?*anyopaque, al: std.mem.Allocator, req: *Request, args: Value) anyerror!rpc_mod.RpcResult {
        return lynz.callAdmin(struct {
            fn f(who: *Request) !i64 {
                return if (who.user_id == null) 1 else 2;
            }
        }.f, al, req, args);
    }
    fn refuses(_: ?*anyopaque, al: std.mem.Allocator, _: *Request, args: Value) anyerror!rpc_mod.RpcResult {
        if (args.array.items[0] == .integer) return .{ .ok_json = try al.dupe(u8, "null") };
        return .{ .err = .{ .status = 409, .message = "Somebody was first", .fields_json = "{\"n\":[\"must be a number\"]}" } };
    }
};

const jobs_file = "ui/api/jobs.lynz";
const own_functions = [_]schema.OwnFn{
    .{ .symbol = "pruneJobs", .file = jobs_file, .handler = Own.pruneJobs },
    .{ .symbol = "salesTrend", .file = jobs_file, .handler = Own.words },
    .{ .symbol = "kpiSummary", .file = jobs_file, .handler = Own.number },
    .{ .symbol = "auditLog", .file = jobs_file, .handler = Own.number },
};

fn everything(b: *Bench) !void {
    try b.app.rpc.register(.{ .name = "adminPing", .handler = Own.number, .param_names = &.{} });
    try b.app.rpc.register(.{ .name = "flushAll", .handler = Own.refuses, .param_names = &.{"n"} });
    try b.app.rpc.register(.{ .name = "helper", .handler = Own.number });
    try b.withProject(&.{ .{ .rel = "api/users.lynz", .content = users_source }, .{ .rel = "api/jobs.lynz", .content = jobs_source } }, &own_functions);
}

test "the panels of the app's functions, their tabs and what their forms ask for" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try everything(&b);
    try b.adm.registerGroup(.{ .name = "Users", .icon = "users", .order = 1, .description = "Who is who" });
    try b.adm.register(.{ .id = "cache", .group = "Users", .panel_type = .stats, .title = "Cache", .handler = panel });
    try b.adm.register(.{ .id = "importCsv", .group = "Ops", .group_order = 3, .panel_type = .import_csv, .columns_csv = "a,b", .handler = panel });
    try b.adm.register(.{ .id = "daysFor", .group = "Ops", .group_order = 2, .panel_type = .chart, .params = &.{.{ .name = "days", .kind = .int }}, .handler = panel });

    const got = try b.read("schema");
    try T.expectEqual(@as(i64, 13), got.int("counts.total"));
    try T.expectEqual(@as(i64, 4), got.int("counts.endpoints"));
    try T.expectEqual(@as(i64, 2), got.int("counts.rpcs"));
    try T.expectEqual(@as(i64, 7), got.int("counts.adminRpcs"));
    try T.expectEqual(@as(i64, 2), got.int("counts.byType.import"));
    // Each tab has an address of its own, and none takes the page's
    const groups = got.at("groups").array.items;
    const want = [_][2][]const u8{ .{ "Users", "users" }, .{ "Ops", "ops" }, .{ "Docs", "docs-2" }, .{ "General", "general" }, .{ "R D", "r-d" }, .{ "R&D", "r-d-2" }, .{ "Sessions", "sessions" }, .{ "\u{30ec}\u{30dd}\u{30fc}\u{30c8}", "group" } };
    try T.expectEqual(want.len, groups.len);
    for (want, groups) |w, g| {
        try T.expectEqualStrings(w[0], g.object.get("name").?.string);
        try T.expectEqualStrings(w[1], g.object.get("slug").?.string);
    }
    try T.expectEqualStrings("Who is who", got.str("groups.0.description"));
    try T.expectEqualStrings(".lzig", got.str("framework.fileExt"));
    try T.expectEqual(@as(i64, 4), got.int("groups.0.count"));
    try T.expectEqual(@as(i64, 2), got.int("groups.1.order"));

    const list = try b.item("endpoint:GET:/api/admin/users");
    try T.expectEqualStrings("table", list.str("type"));
    try T.expectEqualStrings("List Users", list.str("title"));
    try T.expectEqualStrings("All accounts, newest first", list.str("description"));
    try T.expectEqualStrings("attribute", list.str("discovery"));
    try T.expectEqual(@as(usize, 3), list.len("columns"));
    try T.expectEqual(@as(usize, 2), list.len("params"));
    try T.expectEqualStrings("query", list.str("params.0.source"));
    try T.expect(!list.is("params.0.required") and list.is("params.0.nullable") and list.is("params.1.required"));
    try T.expect(!list.is("autoLoad")); // it needs a page

    // Without discovery there is only what says that it is a panel, and nothing else can be called
    b.adm.opts.auto_discover = false;
    try T.expectEqual(@as(i64, 10), (try b.read("schema")).int("counts.total"));
    try b.refused(404, "", "invoke", .{ .id = "rpc:adminPing" });
    b.adm.opts.auto_discover = true;

    const role = try b.item("endpoint:POST:/api/admin/users/{id}/role");
    try T.expectEqualStrings("users", role.str("groupSlug"));
    try T.expectEqualStrings("id", role.str("placeholders.0"));
    try T.expectEqualStrings("path", role.str("params.0.source"));
    try T.expectEqualStrings("number", role.str("params.0.input"));
    try T.expectEqualStrings("select", role.str("params.1.input"));
    try T.expectEqual(@as(usize, 3), role.len("params.1.options"));
    try T.expectEqualStrings("read-only", role.str("params.1.options.1.value"));
    try T.expectEqualStrings("Read Only", role.str("params.1.options.1.label"));
    try T.expectEqualStrings("Why?", role.str("params.2.label"));
    try T.expect(role.is("params.2.required") and role.is("params.2.nullable"));
    try T.expectEqual(@as(i64, 9), role.int("params.2.rows"));
    try T.expectEqualStrings("//lyn:permission users.role", role.str("attributes.0"));

    const import = try b.item("endpoint:POST:/api/admin/users/import");
    try T.expect(import.is("hasUpload"));
    try T.expectEqualStrings("file", import.str("params.0.source"));
    try T.expectEqualStrings("checkbox", import.str("params.1.input"));

    const end = try b.item("endpoint:DELETE:/api/admin/sessions/{token}");
    try T.expectEqualStrings("convention", end.str("discovery"));
    try T.expectEqualStrings("action", end.str("type"));
    try T.expect(end.is("danger"));
    try T.expectEqualStrings("Are you sure you want to run End Session?", end.str("confirm"));

    const prune = try b.item("admin_rpc:pruneJobs");
    try T.expectEqualStrings("jobs.run", prune.str("ability"));
    try T.expectEqualStrings("Go", prune.str("submitLabel"));
    try T.expectEqualStrings(jobs_file ++ ":7", prune.str("source"));
    try T.expectEqual(@as(usize, 11), prune.len("params")); // the allocator is the framework's
    try T.expectEqual(@as(i64, 30), prune.int("params.0.default"));
    try T.expectEqualStrings("90", prune.str("params.0.max"));
    try T.expectEqualStrings("1", prune.str("params.0.step"));
    try T.expectEqualStrings("E-mail", prune.str("params.1.options.0.label"));
    try T.expectEqualStrings("image", prune.str("params.1.options.1.label"));
    for ([_][2][]const u8{ .{ "2", "number" }, .{ "3", "checkbox" }, .{ "4", "json" }, .{ "5", "json" }, .{ "6", "password" }, .{ "7", "email" }, .{ "8", "date" }, .{ "9", "url" }, .{ "10", "textarea" } }) |x| {
        errdefer std.debug.print("params.{s}\n", .{x[0]});
        try T.expectEqualStrings(x[1], prune.str(try std.fmt.allocPrint(b.a(), "params.{s}.input", .{x[0]})));
        try T.expectEqualStrings("arg", prune.str(try std.fmt.allocPrint(b.a(), "params.{s}.source", .{x[0]})));
    }
    try T.expectEqualStrings("chart", (try b.item("admin_rpc:salesTrend")).str("type"));
    try T.expect((try b.item("admin_rpc:kpiSummary")).is("autoLoad"));
    try T.expectEqualStrings("convention", (try b.item("rpc:adminPing")).str("discovery"));
    try T.expectEqualStrings("superadmin", (try b.item("rpc:flushAll")).str("ability"));

    const csv = try b.item("registered:importCsv");
    try T.expectEqualStrings("admin_rpc", csv.str("kind"));
    try T.expectEqualStrings("registered", csv.str("discovery"));
    try T.expectEqualStrings("Import Csv", csv.str("title"));
    try T.expectEqualStrings("csv", csv.str("params.0.name"));
    try T.expect((try b.item("registered:cache")).is("autoLoad"));
    try T.expect(!(try b.item("registered:daysFor")).is("autoLoad"));
}

fn panel(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, params: Value) anyerror![]u8 {
    if (params.object.get("fail") != null) return error.OutOfPaper;
    return rpc_mod.encodeValue(allocator, .{ .got = params, .id = @as(i64, 9007199254740993), .share = @as(f64, 0.5) });
}

test "calling a panel: arguments by name, the answer, and what the function refuses" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try everything(&b);
    try b.adm.register(.{ .id = "cache", .params = &.{ .{ .name = "a", .optional = true }, .{ .name = "fail", .optional = true } }, .handler = panel });
    const call = struct {
        fn f(x: *Bench, id: []const u8, args: anytype) !Got {
            const got = try x.post("invoke", .{ .id = id, .args = args });
            if (got.status == 200) {
                try T.expect(got.is("ok") and got.at("status") == .integer and got.at("durationMs") != .null);
                try T.expect(got.json.object.contains("result"));
            }
            return got;
        }
    }.f;

    // A panel of the app's code. Numbers that JavaScript would round are texts
    // The functions' own guards decide about them here too: without one, nobody passes `//lyn:auth`
    try T.expectEqual(@as(u16, 401), (try call(&b, "rpc:flushAll", .{ .n = 1 })).status);
    b.app.rpc.setGuard(struct {
        fn f(_: ?*anyopaque, _: *const Request, _: []const u8, _: bool, _: ?[]const u8, _: ?[]const u8) bool {
            return true;
        }
    }.f, null);
    const cache = try call(&b, "registered:cache", .{ .a = "x" });
    try T.expectEqual(@as(u16, 200), cache.status);
    try T.expectEqualStrings("x", cache.str("result.got.a"));
    try T.expectEqualStrings("9007199254740993", cache.str("result.id"));
    const paper = try call(&b, "registered:cache", .{ .fail = true });
    try T.expectEqual(@as(u16, 500), paper.status);
    try T.expectEqualStrings("OutOfPaper", paper.say());

    // A function that only the Console has
    const args = .{ .queue = "mail", .ratio = 1.5, .deep = true, .tags = [_][]const u8{ "a", "b" }, .to = .{ .city = "Oslo" }, .apiToken = "", .email = "", .dueDate = "", .siteUrl = "", .message = "\u{1fad6}\"</script>" };
    const prune = try call(&b, "admin_rpc:pruneJobs", args);
    errdefer std.debug.print("{s}\n", .{prune.text});
    try T.expectEqual(@as(u16, 200), prune.status);
    try T.expectEqual(@as(i64, 30), prune.int("result.days")); // what the field starts with
    try T.expectEqualStrings("9007199254740993", prune.str("result.big"));
    try T.expectEqual(@as(i64, 2), prune.int("result.tags"));
    try T.expectEqual(@as(u16, 400), (try call(&b, "admin_rpc:pruneJobs", .{ .queue = "mail", .ratio = "x", .deep = true, .tags = [_][]const u8{}, .to = 1, .apiToken = "", .email = "", .dueDate = "", .siteUrl = "", .message = "" })).status);
    // (its rate limit counts here too: three a minute)
    const none = .{ .days = 13, .queue = "mail", .ratio = 1, .deep = false, .tags = [_][]const u8{}, .to = 1, .apiToken = "", .email = "", .dueDate = "", .siteUrl = "", .message = "" };
    try T.expectEqualStrings("UnluckyNumber", (try call(&b, "admin_rpc:pruneJobs", none)).say());
    const often = try call(&b, "admin_rpc:pruneJobs", none);
    try T.expectEqual(@as(u16, 429), often.status);
    try T.expect(often.header("Retry-After").len > 0);
    try T.expectEqualStrings("not {json", (try call(&b, "admin_rpc:salesTrend", empty)).str("result"));

    // A server function of the browser's
    try T.expect((try call(&b, "rpc:flushAll", .{ .n = 1 })).at("result") == .null);
    const first = try call(&b, "rpc:flushAll", .{ .n = "x" });
    try T.expectEqual(@as(u16, 409), first.status);
    try T.expectEqualStrings("Somebody was first", first.say());
    try T.expectEqualStrings("must be a number", first.str("errors.n.0"));
    const missing = try call(&b, "rpc:flushAll", .{ .n = @as(Value, .null), .m = 1 });
    try T.expectEqual(@as(u16, 422), missing.status);
    try T.expectEqualStrings("This field is required", missing.str("errors.n.0"));
    try T.expectEqualStrings("There is no such field", missing.str("errors.m.0"));

    // Endpoints, as the page itself would call them
    const list = try call(&b, "endpoint:GET:/api/admin/users", .{ .search = "a&b=c \u{e9}", .page = 2 });
    try T.expectEqualStrings("search=a%26b%3Dc%20%C3%A9&page=2", list.str("result.query"));
    try T.expect(list.at("result.own") == .null);
    try T.expect(std.mem.startsWith(u8, list.header("Set-Cookie"), "seen=1"));
    const role = try call(&b, "endpoint:POST:/api/admin/users/{id}/role", .{ .id = 7, .role = "member", .note = "n" });
    try T.expectEqualStrings("/api/admin/users/7/role", role.str("result.path"));
    try T.expectEqualStrings("{\"role\":\"member\",\"note\":\"n\"}", role.str("result.body"));
    // What is put into the address stays one part of it
    const other = try call(&b, "endpoint:DELETE:/api/admin/sessions/{token}", .{ .token = "../users?x=1#y" });
    try T.expectEqual(@as(u16, 200), other.status);
    try T.expect(std.mem.indexOf(u8, other.str("result.path"), "sessions/") != null);
    try T.expectEqualStrings("", other.str("result.query"));
    for ([_][]const u8{ "", ".", ".." }) |bad| try T.expectEqual(@as(u16, 422), (try call(&b, "endpoint:DELETE:/api/admin/sessions/{token}", .{ .token = bad })).status);
    try T.expectEqual(@as(u16, 422), (try call(&b, "endpoint:POST:/api/admin/users/import", .{ .file = "x" })).status);

    // What isn't a panel
    try T.expectEqual(@as(u16, 404), (try call(&b, "rpc:helper", empty)).status);
    try T.expectEqual(@as(u16, 404), (try call(&b, "endpoint:GET:/api/admin/hidden", empty)).status);
    for ([_][]const u8{ "", "[]", "{", "{}", "{\"id\":\"\"}", "{\"id\":\" \"}", "{\"id\":null}" }) |body| try T.expectEqual(@as(u16, 400), try b.status("/api/invoke", .{ .method = "POST", .body = body }));
    for ([_][]const u8{ "{\"id\":[]}", "{\"id\":\"registered:cache\",\"args\":\"x\"}", "{\"id\":\"registered:cache\",\"args\":[1]}" }) |body| try T.expectEqual(@as(u16, 422), try b.status("/api/invoke", .{ .method = "POST", .body = body }));
    // Who isn't at this computer isn't told the reason, whoever that is, and in production nobody is: it stays in the log
    b.adm.opts.guard = admits;
    const fail = "{\"id\":\"registered:cache\",\"args\":{\"fail\":true}}";
    try T.expectEqualStrings("OutOfPaper", (try b.send("/api/invoke", .{ .method = "POST", .body = fail })).say());
    for ([_]Ask{ .{ .ip = "192.0.2.7" }, .{ .headers = &.{.{ "X-Forwarded-For", "192.0.2.7" }} } }) |from| {
        var ask = from;
        ask.method = "POST";
        ask.body = fail;
        const got = try b.send("/api/invoke", ask);
        try T.expectEqual(@as(u16, 500), got.status);
        try T.expectEqualStrings("Internal Server Error", got.say());
    }
    b.adm.opts.production = true;
    try T.expectEqualStrings("Internal Server Error", (try call(&b, "registered:cache", .{ .fail = true })).say());
}

test "an endpoint's answers: none, words, errors by field, and one that breaks" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    try b.withProject(&.{.{ .rel = "api/x.lynz", .content =
        \\//lyn:route GET /api/admin/none
        \\pub fn none() void {}
        \\//lyn:route GET /api/admin/words
        \\pub fn words() void {}
        \\//lyn:route GET /api/admin/checked
        \\pub fn checked() void {}
        \\//lyn:route GET /api/admin/broken
        \\pub fn broken() void {}
        \\//lyn:route GET /api/admin/guarded
        \\//lyn:auth reports.view
        \\pub fn guarded() void {}
        \\
    }}, &.{});
    const none = try b.post("invoke", .{ .id = "endpoint:GET:/api/admin/none" });
    try T.expectEqual(@as(u16, 200), none.status);
    try T.expect(none.at("result") == .null and none.int("status") == 204);
    try T.expectEqualStrings("just words", (try b.post("invoke", .{ .id = "endpoint:GET:/api/admin/words" })).str("result"));
    const checked = try b.post("invoke", .{ .id = "endpoint:GET:/api/admin/checked" });
    try T.expectEqual(@as(u16, 422), checked.status);
    try T.expectEqualStrings("is short", checked.str("errors.name.0"));
    try T.expectEqualStrings("two", checked.str("errors.tags.1"));
    try b.refused(500, "TheDatabaseIsAway", "invoke", .{ .id = "endpoint:GET:/api/admin/broken" });
    // Its own guard stands in front of it here too
    try b.refused(401, "Unauthorized", "invoke", .{ .id = "endpoint:GET:/api/admin/guarded" });
}

test "a panel's ability, and the guards of its function (H-13)" {
    var b: Bench = undefined;
    try b.init(.{ .production = true, .ability = "reports.view" });
    defer b.deinit();
    try b.perms.createRole("viewer", "Viewer", "");
    try b.perms.setRolePermissions("viewer", &.{"reports.view"});
    try b.perms.assignRoleToUser("vera", "viewer");
    try b.perms.assignRoleToUser("suspended", "viewer");
    b.app.rpc.setGuard(struct {
        /// Suspended users pass nothing; everyone else needs the permission.
        fn f(ctx: ?*anyopaque, req: *const Request, _: []const u8, _: bool, ability: ?[]const u8, permission: ?[]const u8) bool {
            const perms: *perms_mod.Permissions = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, req.user_id orelse return false, "suspended")) return false;
            for ([_]?[]const u8{ ability, permission }) |x| if (x) |k| if (!perms.allowed(req.user_id, k)) return false;
            return true;
        }
    }.f, &b.perms);
    try everything(&b);
    b.adm.attachRpc(&b.app.rpc);
    try b.adm.register(.{ .id = "flush", .panel_type = .action, .fn_name = "flushAll", .handler = panel });
    try b.adm.register(.{ .id = "count", .panel_type = .stats, .handler = panel });
    try b.adm.register(.{ .id = "ops", .panel_type = .stats, .ability = "ops.run", .handler = panel });
    const call = struct {
        fn f(x: *Bench, user: []const u8, id: []const u8) !u16 {
            return x.status("/api/invoke", .{ .method = "POST", .user = user, .body = try std.fmt.allocPrint(x.a(), "{{\"id\":\"{s}\"}}", .{id}) });
        }
    }.f;
    try T.expectEqual(@as(u16, 200), try call(&b, "vera", "registered:count"));
    try T.expectEqual(@as(u16, 403), try call(&b, "vera", "registered:flush"));
    try T.expectEqual(@as(u16, 403), try call(&b, "vera", "registered:ops"));
    try T.expectEqual(@as(u16, 403), try call(&b, "vera", "admin_rpc:pruneJobs"));
    try T.expectEqual(@as(u16, 403), try call(&b, "suspended", "registered:count"));
    // What somebody may not use isn't shown to them
    const shown = try b.send("/api/schema", .{ .user = "vera" });
    for ([_][]const u8{ "registered:flush", "registered:ops", "pruneJobs", "/role", "rpc:flushAll" }) |id| {
        errdefer std.debug.print("{s} is shown\n", .{id});
        try T.expect(std.mem.indexOf(u8, shown.text, id) == null);
    }
    try T.expect(std.mem.indexOf(u8, shown.text, "registered:count") != null);
    try T.expectEqualStrings("vera", shown.str("user.id"));
    try b.perms.setRolePermissions("viewer", &.{ "reports.view", "ops.run", "superadmin", "users.role" });
    try T.expectEqual(@as(u16, 200), try call(&b, "vera", "registered:flush"));
    try T.expectEqual(@as(u16, 200), try call(&b, "vera", "registered:ops"));
    try T.expect(std.mem.indexOf(u8, (try b.send("/api/schema", .{ .user = "vera" })).text, "/role") != null);

    // The admin password has nobody to ask about: an ability of a panel's own is denied, not skipped
    b.adm.opts.ability = null;
    b.adm.opts.admin_password = password;
    b.cookie = (try b.signIn("admin", password)).cookie;
    try b.refused(403, "Forbidden", "invoke", .{ .id = "registered:ops" });
    try T.expectEqual(@as(u16, 200), (try b.post("invoke", .{ .id = "registered:flush" })).status);
}

test "a panel's middlewares run, and the function knows who signed in to the Console" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    b.adm.people.list = twoAccounts;
    const own = [_]schema.OwnFn{.{ .symbol = "whoAmI", .file = "ui/x.lynz", .handler = Own.number }};
    try b.withProject(&.{.{ .rel = "x.lynz", .content = "//lyn:admin type=stats\n//lyn:middleware Audit\npub fn whoAmI() i64 {\n    return 1;\n}\n" }}, &own);
    // (one that isn't defined may be what protects it)
    try b.refused(500, "UnknownMiddleware", "invoke", .{ .id = "admin_rpc:whoAmI" });
    var seen: usize = 0;
    try b.app.defineMiddleware("Audit", struct {
        fn f(ctx: ?*anyopaque, req: *Request, next: middleware.NextFn, next_ctx: ?*anyopaque) anyerror!Response {
            const n: *usize = @ptrCast(@alignCast(ctx.?));
            n.* += 1;
            return next(next_ctx, req);
        }
    }.f, &seen);
    try T.expectEqual(@as(i64, 1), (try b.post("invoke", .{ .id = "admin_rpc:whoAmI" })).int("result"));
    b.cookie = (try b.post("dev-login", .{ .id = "7" })).cookie;
    try T.expectEqual(@as(i64, 2), (try b.post("invoke", .{ .id = "admin_rpc:whoAmI" })).int("result"));
    try T.expectEqual(@as(usize, 2), seen);
}

// --- Access Control -----------------------------------------------------------------------------------------------------------

test "roles, groups and permissions: saved, shown, changed and taken away" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    b.adm.people.list = twoAccounts;
    try b.withProject(&.{.{ .rel = "pages/index.lynz", .content =
        \\const lyn = @import("lyn");
        \\//lyn:permission tasks.view label="See tasks" group=Tasks description="All of them" enforce=false
        \\pub fn Index() lyn.Node {
        \\    const more = lyn.isAllowed("tasks.delete");
        \\    return (<main><b permission="tasks.delete">x</b><Card permission="tasks.delete">y</Card></main>);
        \\}
        \\
    }}, &.{});
    try b.perms.define("tasks.view", "See tasks", "Tasks", "All of them");
    try b.perms.define("tasks.delete", "", "", "");
    try b.perms.define("in.code", "In code", "", "");

    const role = try b.done("rbac/roles", .{ .name = " Desk \"</script>\" caf\u{e9} ", .description = "d", .permissions = [_][]const u8{ "tasks.view", "tasks.view", " tasks.delete " } });
    try T.expectEqualStrings("desk-script-caf", role.str("role.id"));
    try T.expectEqual(@as(i64, 2), role.int("role.permissionCount"));
    // The same name twice is another role; the same slug twice is a mistake
    try T.expectEqualStrings("desk-script-caf-2", (try b.done("rbac/roles", .{ .id = @as(Value, .null), .name = "Desk Script caf", .permissions = [_][]const u8{} })).str("role.id"));
    try b.refused(422, "already", "rbac/roles", .{ .name = "x", .slug = "Desk Script Caf" });
    try b.refused(422, "needs a name", "rbac/roles", .{ .name = "  " });
    try b.refused(422, "\"permissions\"", "rbac/roles", .{ .name = "x", .permissions = "tasks.view" });
    try b.refused(422, "\"permissions\"", "rbac/roles", .{ .name = "x", .permissions = [_]Value{.{ .bool = true }} });
    try b.refused(422, "Role #nope not found.", "rbac/roles", .{ .id = "nope", .name = "x" });
    try b.refused(422, "189", "rbac/roles", .{ .name = "x", .permissions = [_][]const u8{&@as([190]u8, @splat('a'))} });
    // Saving it again changes it; what isn't sent stays
    const again = try b.done("rbac/roles", .{ .id = "desk-script-caf", .name = "Desk" });
    try T.expectEqualStrings("Desk", again.str("role.name"));
    try T.expectEqual(@as(i64, 2), again.int("role.permissionCount"));

    const group = try b.done("rbac/groups", .{ .name = "\u{8b66}\u{5099}", .roleIds = [_][]const u8{ "desk-script-caf", "desk-script-caf" }, .memberIds = [_]Value{ .{ .integer = 7 }, .{ .string = "7" }, .{ .string = "ghost \u{1fad6}" } } });
    try T.expectEqualStrings("group", group.str("group.id"));
    try T.expectEqual(@as(i64, 2), group.int("group.memberCount"));
    try T.expectEqual(@as(usize, 1), group.len("group.roleIds"));
    try T.expectEqualStrings("tasks.delete", group.str("group.effectivePermissions.0"));
    // Nothing changes when one of the roles isn't there
    try b.refused(422, "Role #nope not found.", "rbac/groups", .{ .id = "group", .name = "Renamed", .roleIds = [_][]const u8{ "desk-script-caf", "nope" }, .memberIds = [_][]const u8{} });
    try b.refused(422, "User group #nope not found.", "rbac/groups", .{ .id = "nope", .name = "x" });
    try b.refused(422, "needs a name", "rbac/groups", .{ .id = "group" });
    try b.refused(422, "\"memberIds\"", "rbac/groups", .{ .id = "group", .name = "x", .memberIds = 7 });

    const custom = try b.done("rbac/permissions", .{ .key = " Orders.Refund ", .description = "\"</script>" });
    try T.expectEqualStrings("orders.refund", custom.str("permission.key"));
    try T.expectEqualStrings("Orders Refund", custom.str("permission.label"));
    try b.refused(422, "of the app's code already", "rbac/permissions", .{ .key = "in.code", .label = "x" });
    for ([_][]const u8{ "", " ", ".x", "a b", "a|b", "caf\u{e9}", "a\x00b", &@as([190]u8, @splat('a')) }) |bad| try b.refused(422, "Invalid permission key", "rbac/permissions", .{ .key = bad });

    const all = try b.read("rbac");
    try T.expectEqual(@as(usize, 4), all.len("permissions"));
    try T.expectEqual(@as(usize, 2), all.len("roles"));
    try T.expectEqual(@as(usize, 3), all.len("users")); // two accounts, and one that the app doesn't list
    try T.expectEqualStrings("ghost \u{1fad6}", all.str("users.2.name"));
    try T.expectEqual(@as(i64, 1), all.int("roles.0.groupCount"));
    for (all.at("permissions").array.items) |x| {
        const p: Got = .{ .status = 0, .json = x, .text = "" };
        const k = p.str("key");
        if (std.mem.eql(u8, k, "tasks.view")) {
            try T.expectEqualStrings("component_attr", p.str("sources.0.kind"));
            try T.expectEqualStrings("ui/pages/index.lynz", p.str("sources.0.file"));
            try T.expectEqual(@as(i64, 3), p.int("sources.0.line"));
        } else if (std.mem.eql(u8, k, "tasks.delete")) {
            try T.expectEqual(@as(usize, 3), p.len("sources"));
            var kinds: std.ArrayList(u8) = .empty;
            for (p.at("sources").array.items) |s| try kinds.print(b.a(), "{s} {s} {s};", .{ s.object.get("kind").?.string, s.object.get("tag").?.string, s.object.get("component").?.string });
            for ([_][]const u8{ "component_body isAllowed() Index;", "jsx_tag b Index;", "jsx_component Card Index;" }) |w| {
                errdefer std.debug.print("{s}\n", .{kinds.items});
                try T.expect(std.mem.indexOf(u8, kinds.items, w) != null);
            }
        } else if (std.mem.eql(u8, k, "orders.refund")) {
            try T.expect(p.is("isCustom"));
            try T.expectEqualStrings("custom", p.str("sources.0.kind"));
        } else try T.expectEqualStrings("s.permissions.define(...)", p.str("sources.0.tag"));
    }

    // Who may do what, and why
    try b.perms.assignRoleToUser("7", "desk-script-caf");
    const seven = try b.read("rbac/inspect?userId=7&check=tasks.delete");
    try T.expectEqualStrings("Ada", seven.str("user.name"));
    try T.expect(seven.is("check.allowed"));
    try T.expectEqualStrings("direct assignment", seven.str("roles.0.sources.0"));
    try T.expectEqualStrings("group: \u{8b66}\u{5099}", seven.str("roles.0.sources.1"));
    try T.expect(!(try b.read("rbac/inspect?userId=8&check=tasks.delete")).is("check.allowed"));
    try T.expect((try b.read("rbac/inspect?userId=8")).at("check") == .null);
    _ = try b.read("rbac/inspect?userId=ghost%20%F0%9F%AB%96");
    for ([_]struct { []const u8, u16 }{ .{ "", 400 }, .{ "?userId=", 400 }, .{ "?userId=9", 404 }, .{ "?userId=7x", 404 } }) |x| {
        try T.expectEqual(x[1], try b.status(try std.fmt.allocPrint(b.a(), "/api/rbac/inspect{s}", .{x[0]}), .{}));
    }

    const delete = struct {
        fn f(x: *Bench, what: []const u8, body: []const u8) !Got {
            return x.send(try std.fmt.allocPrint(x.a(), "/api/rbac/{s}", .{what}), .{ .method = "DELETE", .body = body });
        }
    }.f;
    for ([_][]const u8{ "roles", "groups", "permissions" }) |w| try T.expectEqual(@as(u16, 400), (try delete(&b, w, "{}")).status);
    try T.expectEqual(@as(u16, 422), (try delete(&b, "permissions", "{\"key\":\"in.code\"}")).status);
    try T.expect((try delete(&b, "permissions", "{\"key\":\"orders.refund\"}")).is("deleted"));
    try T.expect((try delete(&b, "groups?id=group", "")).is("deleted"));
    try T.expect((try delete(&b, "roles", "{\"id\":\"desk-script-caf\"}")).is("deleted"));
    // Twice
    try T.expect(!(try delete(&b, "permissions?key=orders.refund", "")).is("deleted"));
    try T.expect(!(try delete(&b, "groups", "{\"id\":\"group\"}")).is("deleted"));
    try T.expect(!(try delete(&b, "roles", "{\"id\":\"desk-script-caf\"}")).is("deleted"));
    // Its assignments went with it
    try T.expectEqual(@as(usize, 0), (try b.read("rbac/inspect?userId=7")).len("permissions"));
    _ = try b.done("rbac/roles", .{ .name = "Long", .permissions = [_][]const u8{&@as([189]u8, @splat('a'))} });
}

test "a limited admin can't grant, change or hand out more than they hold (H-45)" {
    var b: Bench = undefined;
    try b.init(.{ .production = true, .ability = "reports.view" });
    defer b.deinit();
    const p = &b.perms;
    try p.createRole("admin", "Admin", "");
    try p.setRolePermissions("admin", &.{"*"});
    try p.createRole("viewer", "Viewer", "");
    try p.setRolePermissions("viewer", &.{"reports.view"});
    try p.assignRoleToUser("vera", "viewer");
    try p.createRole("manager", "Manager", "");
    try p.setRolePermissions("manager", &.{ "reports.view", "admin.rbac", "tasks.*" });
    try p.assignRoleToUser("max", "manager");
    try p.createUserGroup("bosses", "Bosses", "");
    try p.assignRoleToGroup("bosses", "admin");
    try p.assignRoleToUser("root", "admin");
    const call = struct {
        fn f(x: *Bench, user: []const u8, method: []const u8, what: []const u8, body: []const u8) !u16 {
            return x.status(try std.fmt.allocPrint(x.a(), "/api/{s}", .{what}), .{ .method = method, .user = user, .body = body, .ip = "203.0.113.50" });
        }
    }.f;
    // Getting into the console isn't enough for Access Control
    try T.expectEqual(@as(u16, 200), try call(&b, "vera", "GET", "schema", ""));
    try T.expectEqual(@as(u16, 403), try call(&b, "vera", "GET", "rbac", ""));
    try T.expectEqual(@as(u16, 403), try call(&b, "vera", "POST", "rbac/roles", "{\"id\":\"viewer\",\"name\":\"Viewer\",\"permissions\":[\"*\"]}"));
    try T.expectEqual(@as(u16, 403), try call(&b, "mallory", "POST", "rbac/roles", "{\"name\":\"x\"}"));
    // `admin.rbac`: not their own role to "*", not the admin role, not by a group
    for ([_][2][]const u8{
        .{ "rbac/roles", "{\"id\":\"manager\",\"name\":\"Manager\",\"permissions\":[\"*\"]}" },
        .{ "rbac/roles", "{\"id\":\"admin\",\"name\":\"Admin\",\"permissions\":[]}" },
        .{ "rbac/roles", "{\"name\":\"New\",\"permissions\":[\"users.delete\"]}" },
        .{ "rbac/groups", "{\"name\":\"mine\",\"roleIds\":[\"admin\"],\"memberIds\":[\"max\"]}" },
        .{ "rbac/groups", "{\"id\":\"bosses\",\"name\":\"Bosses\",\"memberIds\":[\"max\"]}" },
        .{ "rbac/permissions", "{\"key\":\"users.delete\"}" },
    }) |x| try T.expectEqual(@as(u16, 403), try call(&b, "max", "POST", x[0], x[1]));
    try T.expectEqual(@as(u16, 403), try call(&b, "max", "DELETE", "rbac/groups", "{\"id\":\"bosses\"}"));
    try T.expect(!p.allowed("max", "users.delete") and p.allowed("root", "users.delete"));
    try T.expectEqual(@as(usize, 3), p.roles.count());
    // What they hold, they can hand out
    try T.expectEqual(@as(u16, 200), try call(&b, "max", "GET", "rbac", ""));
    try T.expectEqual(@as(u16, 200), try call(&b, "max", "POST", "rbac/roles", "{\"name\":\"Helper\",\"permissions\":[\"tasks.edit\"]}"));
    try T.expectEqual(@as(u16, 200), try call(&b, "max", "POST", "rbac/groups", "{\"name\":\"Helpers\",\"roleIds\":[\"helper\"],\"memberIds\":[\"vera\"]}"));
    try T.expectEqual(@as(u16, 200), try call(&b, "max", "POST", "rbac/permissions", "{\"key\":\"tasks.close\"}"));
    try T.expect(p.allowed("vera", "tasks.edit"));
    // An administrator is not limited, but the admin role stays
    try T.expectEqual(@as(u16, 200), try call(&b, "root", "POST", "rbac/roles", "{\"name\":\"All\",\"permissions\":[\"*\"]}"));
    try T.expectEqual(@as(u16, 403), try call(&b, "root", "DELETE", "rbac/roles", "{\"id\":\"admin\"}"));
    // A guard that lets somebody in without saying who it is: like a password
    b.adm.opts = .{ .production = true, .guard = admits };
    try T.expectEqual(@as(u16, 200), try b.status("/api/rbac", .{}));
    try T.expectEqual(@as(u16, 403), try b.status("/api/rbac", .{ .user = "vera" }));
    b.adm.opts.rbac_ability = null;
    try T.expectEqual(@as(u16, 200), try b.status("/api/rbac", .{ .user = "vera" }));

    // With only a password configured, being signed in to the app opens nothing
    b.adm.opts = .{ .production = true, .admin_password = password };
    try T.expectEqual(@as(u16, 401), try call(&b, "vera", "GET", "schema", ""));
    b.adm.opts = .{};
    b.adm.permissions = null;
    try T.expectEqual(@as(u16, 400), try b.status("/api/rbac", .{}));
}

test "what the console changes is there after a restart, on top of what the app's code says" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    b.conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", true);
    const conn = &b.conn.?;
    const code = struct {
        fn f(p: *perms_mod.Permissions) !void {
            try p.define("in.code", "In code", "", "");
            try p.createRole("editor", "Editor", "");
            try p.setRolePermissions("editor", &.{"in.code"});
        }
    }.f;
    try code(&b.perms);
    try b.perms.keepIn(conn);
    // Nothing is written for an app that uses none of it
    var none = try conn.query(T.allocator, "SELECT name FROM sqlite_master", &.{});
    defer none.deinit();
    try T.expectEqual(@as(usize, 0), none.rows.items.len);

    try T.expect((try b.read("rbac")).is("dbAvailable"));
    _ = try b.done("rbac/roles", .{ .id = "editor", .name = "Editor-in-chief", .permissions = [_][]const u8{ "in.code", "own.key" } });
    _ = try b.done("rbac/permissions", .{ .key = "own.key", .label = "Own" });
    _ = try b.done("rbac/groups", .{ .name = "Desk", .roleIds = [_][]const u8{"editor"}, .memberIds = [_][]const u8{"7"} });

    var second = perms_mod.Permissions.init(T.allocator);
    defer second.deinit();
    try code(&second);
    try second.keepIn(conn);
    b.adm.permissions = &second;
    const got = try b.read("rbac");
    try T.expectEqualStrings("Editor-in-chief", got.str("roles.0.name"));
    try T.expectEqual(@as(usize, 2), got.len("permissions"));
    try T.expect(second.allowed("7", "own.key"));
    _ = try b.send("/api/rbac/roles", .{ .method = "DELETE", .body = "{\"id\":\"editor\"}" });
    var third = perms_mod.Permissions.init(T.allocator);
    defer third.deinit();
    try third.keepIn(conn);
    try T.expect(!third.allowed("7", "own.key"));
    try T.expectEqual(@as(usize, 0), third.roles.count());
}

test "the same change at once, by many" {
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var threads: [8]std.Thread = undefined;
    const Many = struct {
        fn run(p: *AdminPanel) void {
            for (0..5) |_| {
                var req = Request.init(std.heap.smp_allocator, "POST", "/_lyn/admin/api/rbac/roles") catch return;
                defer req.deinit();
                req.remote_ip = "127.0.0.1";
                req.addHeader("Host", "localhost") catch return;
                req.addHeader("X-Lyn-Admin", "1") catch return;
                req.body = "{\"name\":\"Desk\",\"permissions\":[\"a\",\"b\"]}";
                var res = AdminPanel.handleHttp(p, &req) catch return;
                res.deinit();
            }
        }
    };
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Many.run, .{&b.adm});
    for (threads) |t| t.join();
    const got = try b.read("rbac");
    try T.expectEqual(@as(usize, 40), got.len("roles"));
    for (got.at("roles").array.items) |r| try T.expectEqual(@as(i64, 2), r.object.get("permissionCount").?.integer);
}

test "the database is away: nobody gets in for that, everything says why, and all is well once it is back" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init(.{});
    defer b.deinit();
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const name = "app.sqlite";
    try tmp.dir.createDir(T.io, name, .default_dir); // a folder can't be opened as a database
    b.conn = try db_mod.Connection.openLater(T.allocator, try std.fs.path.join(b.a(), &.{ try tmp.dir.realPathFileAlloc(T.io, ".", b.a()), name }), false);
    const conn = &b.conn.?;
    b.mgr.db = conn;
    b.mgr.users = .{};
    b.adm.sessions.db = conn;
    b.adm.people.db = conn;
    b.perms.db = conn;
    try b.withProject(&.{.{ .rel = "pages/index.lynz", .content =
        \\const lyn = @import("lyn");
        \\//lyn:admin
        \\//lyn:get /api/admin/plain
        \\pub fn Plain() lyn.Node {
        \\    return (<p>x</p>);
        \\}
        \\
    }}, &.{});
    const why = "unable to open database file";
    const closed = "The app's accounts can't be read from its database, so nobody can come in. The app's log says why.";
    const stale = "_lyn_admin=" ++ @as([64]u8, @splat('a'));

    // Whether anybody needs to sign in is a question to the database, so the developer of this computer is no exception
    for ([_]?[]const u8{ null, stale }) |cookie| {
        for ([_][2][]const u8{
            .{ "schema", "GET" },      .{ "docs", "GET" },         .{ "rbac", "GET" },              .{ "rbac/inspect?userId=7", "GET" },
            .{ "rbac/roles", "POST" }, .{ "rbac/groups", "POST" }, .{ "rbac/permissions", "POST" }, .{ "rbac/roles", "DELETE" },
            .{ "invoke", "POST" },
        }) |x| {
            const got = try b.send(try std.fmt.allocPrint(b.a(), "/api/{s}", .{x[0]}), .{ .method = x[1], .cookie = cookie, .body = "{\"id\":\"x\",\"name\":\"x\",\"key\":\"x\"}" });
            errdefer std.debug.print("{s} {s}: {d} {s}\n", .{ x[1], x[0], got.status, got.text });
            try T.expectEqual(@as(u16, 503), got.status);
            try T.expectEqualStrings(closed, got.say());
        }
    }
    for ([_][]const u8{ "/login", "" }) |at| for ([_]?[]const u8{ null, stale }) |cookie| {
        const shown = try b.send(at, .{ .cookie = cookie });
        errdefer std.debug.print("{s}: {d} {s}\n", .{ at, shown.status, shown.text });
        try T.expectEqual(@as(u16, 403), shown.status);
        try T.expect(std.mem.indexOf(u8, shown.text, "read from its database") != null);
        try T.expect(std.mem.indexOf(u8, shown.text, why) == null);
    };
    for ([_]Got{ try b.signIn("ada@x.test", password), try b.post("dev-login", .{ .id = "7" }) }) |got| {
        try T.expectEqual(@as(u16, 503), got.status);
        try T.expectEqualStrings(closed, got.say());
        try T.expectEqualStrings("", got.cookie);
    }
    // Who can't be signed out isn't told that they are
    const out = try b.send("/api/logout", .{ .method = "POST", .cookie = stale });
    try T.expectEqual(@as(u16, 503), out.status);
    try T.expect(std.mem.startsWith(u8, out.say(), "You are still signed in: "));
    try T.expectEqualStrings("", out.cookie);
    try T.expectEqual(@as(usize, 0), b.perms.roles.count() + b.perms.groups.count() + b.perms.defs.count());

    // A password lets its owner in all the same. What is in the database can't be shown or changed
    b.adm.opts.admin_password = password;
    for ([_][]const u8{ "/login", "" }) |at| try T.expectEqual(@as(u16, 200), (try b.send(at, .{ .cookie = stale })).status);
    try T.expectEqual(@as(u16, 401), (try b.send("/api/schema", .{ .cookie = stale })).status);
    b.cookie = (try b.signIn("admin", password)).cookie;
    try T.expect(b.cookie.len > 0);
    const overview = try b.read("schema");
    for ([_][]const u8{ "roleCount", "groupCount", "permissionCount" }) |x| _ = x;
    _ = overview;
    for ([_][]const u8{ "/api/docs", "" }) |x| try T.expectEqual(@as(u16, 200), try b.status(x, .{}));
    for ([_][2][]const u8{ .{ "rbac", "GET" }, .{ "rbac/inspect?userId=7", "GET" }, .{ "rbac/roles", "POST" }, .{ "rbac/groups", "POST" }, .{ "rbac/permissions", "POST" }, .{ "rbac/roles", "DELETE" }, .{ "rbac/groups", "DELETE" }, .{ "rbac/permissions", "DELETE" } }) |x| {
        const got = try b.send(try std.fmt.allocPrint(b.a(), "/api/{s}", .{x[0]}), .{ .method = x[1], .body = "{\"id\":\"x\",\"name\":\"x\",\"key\":\"x\"}" });
        errdefer std.debug.print("{s} {s}: {d} {s}\n", .{ x[1], x[0], got.status, got.text });
        try T.expectEqual(@as(u16, 500), got.status);
        try T.expectEqualStrings(why, got.say());
    }
    try T.expectEqual(@as(usize, 0), b.perms.roles.count() + b.perms.groups.count() + b.perms.defs.count());
    // In production it doesn't say what the database said
    b.adm.opts.production = true;
    const quiet = try b.send("/api/rbac", .{});
    try T.expectEqual(@as(u16, 500), quiet.status);
    try T.expect(std.mem.indexOf(u8, quiet.text, "database") == null);
    b.adm.opts.production = false;

    // Back, without a restart
    try tmp.dir.deleteDir(T.io, name);
    try T.expect((try b.read("rbac")).is("dbAvailable"));
    try T.expectEqualStrings("x", (try b.done("rbac/roles", .{ .name = "x" })).str("role.id"));
    b.adm.opts.admin_password = null;
    b.cookie = "";
    try T.expectEqual(@as(u16, 401), (try b.send("/api/schema", .{})).status);
    try conn.exec("CREATE TABLE users (id TEXT PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT)");
    _ = try conn.execute("INSERT INTO users VALUES ('7', 'Ada', 'ada@x.test', 'owner', ?)", &.{.{ .text = try auth_mod.hashPasswordDefault(b.a(), T.io, password) }});
    try b.mgr.attachDb(conn); // (the server does this when the database is back)
    b.cookie = (try b.signIn("ada@x.test", password)).cookie;
    _ = try b.read("schema");
    try T.expect(std.mem.indexOf(u8, (try b.send("/login", .{ .cookie = "" })).text, "\"devAccounts\":[{\"id\":\"7\"") != null);
}

test "sessions that ended go when another one begins, in memory and in the database" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: @import("signin.zig").Sessions = .{ .allocator = T.allocator };
    defer s.deinit();
    var conn: if (db_mod.sqlite_enabled) db_mod.Connection else void = if (comptime db_mod.sqlite_enabled) try .openSqlite(T.allocator, ":memory:", false) else {};
    defer if (comptime db_mod.sqlite_enabled) conn.deinit();
    for ([_]bool{ false, true }) |in_db| {
        if (in_db) if (comptime db_mod.sqlite_enabled) {
            s.db = &conn;
        } else break;
        try s.put(a, "one", .{ .how = .password, .id = "1", .expires_at = 100 }, 0);
        try s.put(a, "two", .{ .how = .password, .id = "2", .expires_at = 200 }, 0);
        try T.expectEqualStrings("1", (try s.get(a, "one", 99)).?.id);
        try T.expectEqual(null, try s.get(a, "one", 100));
        try s.put(a, "three", .{ .how = .picked, .id = "3", .expires_at = 200 }, 100);
        for ([_]?[]const u8{ null, "2", "3" }, [_][]const u8{ "one", "two", "three" }) |id, token| {
            // (as early as before it ended: it isn't there any more)
            const got = try s.get(a, token, 99);
            if (id) |want| try T.expectEqualStrings(want, got.?.id) else try T.expectEqual(null, got);
        }
        for ([_][]const u8{ "two", "three", "never" }) |token| try s.end(token);
        try T.expectEqual(null, try s.get(a, "two", 99));
        try T.expectEqual(@as(usize, 0), s.all.count());
    }
}
