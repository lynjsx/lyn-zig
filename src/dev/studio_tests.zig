//! What Studio's API answers: as the contract says (`contract.zig`), and when something is missing, odd, broken, from
//! elsewhere or asked for twice.
const std = @import("std");
const studio_mod = @import("studio.zig");
const contract = @import("contract.zig");
const people_mod = @import("people.zig");
const pages = @import("pages.zig");
const remote_mod = @import("../ui/remote.zig");
const uikit = @import("../ui/uikit.zig");
const files = @import("../core/files.zig");
const env_mod = @import("../config/env.zig");
const db_mod = @import("../db/db.zig");
const queue_mod = @import("../queue/queue.zig");
const cache_mod = @import("../cache/cache.zig");
const split_mod = @import("../service/split.zig");
const project = @import("../compiler/project.zig");
const middleware = @import("../http/middleware.zig");
const App = @import("../http/app.zig").App;
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

const T = std.testing;
const Value = std.json.Value;
const Studio = studio_mod.Studio;
const key = "super-secret-signing-key-0123456789abcdef";

const empty: struct {} = .{};

pub const Header = [2][]const u8;
pub const Got = struct {
    status: u16,
    json: Value,
    text: []const u8,
    cookie: []const u8 = "",
    headers: []const Header = &.{},

    pub fn at(self: Got, path: []const u8) Value {
        var v = self.json;
        var it = std.mem.tokenizeScalar(u8, path, '.');
        while (it.next()) |p| v = switch (v) {
            .object => |o| o.get(p) orelse return .null,
            .array => |l| blk: {
                const i = std.fmt.parseInt(usize, p, 10) catch return .null;
                break :blk if (i < l.items.len) l.items[i] else return .null;
            },
            else => return .null,
        };
        return v;
    }

    pub fn say(self: Got) []const u8 {
        const e = self.at("error");
        return if (e == .string) e.string else self.text;
    }

    pub fn str(self: Got, path: []const u8) []const u8 {
        const v = self.at(path);
        return if (v == .string) v.string else "(no text)";
    }

    pub fn int(self: Got, path: []const u8) i64 {
        const v = self.at(path);
        return if (v == .integer) v.integer else -999;
    }

    pub fn len(self: Got, path: []const u8) usize {
        const v = self.at(path);
        return if (v == .array) v.array.items.len else 999;
    }

    pub fn is(self: Got, path: []const u8) bool {
        const v = self.at(path);
        return v == .bool and v.bool;
    }

    pub fn header(self: Got, name: []const u8) []const u8 {
        for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h[0], name)) return h[1];
        return "";
    }
};

/// An app with Studio, in a folder of its own.
pub const Bench = struct {
    box: uikit.Sandbox,
    app: App,
    profiler: studio_mod.Profiler,
    env: env_mod.Env,
    stu: Studio,
    conn: ?db_mod.Connection = null,
    queue: queue_mod.Queue,
    cache: cache_mod.Cache,
    cookie: []const u8 = "",

    pub fn init(self: *Bench) !void {
        self.* = .{ .box = undefined, .app = App.init(T.allocator), .profiler = .init(T.allocator), .env = .init(T.allocator), .stu = undefined, .queue = .init(T.allocator), .cache = .{ .allocator = T.allocator, .store = .{ .memory = .init(T.allocator) } } };
        _ = try self.box.init();
        self.stu = Studio.init(T.allocator, &self.app, &self.profiler);
        self.stu.io = T.io;
        self.stu.project_dir = self.box.dir;
        self.stu.env = &self.env;
        self.stu.secret = key;
        self.app.io = T.io;
        self.app.mountStudio(Studio.handleHttp, &self.stu);
        self.app.act_as = studio_mod.actAs;
        self.app.act_as_ctx = &self.stu;
    }

    pub fn deinit(self: *Bench) void {
        self.stu.deinit();
        self.queue.deinit();
        self.cache.deinit();
        self.env.deinit();
        self.profiler.deinit();
        self.app.deinit();
        if (self.conn) |*c| c.deinit();
        self.box.deinit();
    }

    pub fn a(self: *Bench) std.mem.Allocator {
        return self.box.arena.allocator();
    }

    pub fn open(self: *Bench, sql: []const u8) !void {
        if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
        self.conn = try db_mod.Connection.openSqlite(T.allocator, try std.fs.path.join(self.a(), &.{ self.box.dir, "app.sqlite" }), true);
        try self.conn.?.exec(sql);
        self.stu.db = &self.conn.?;
        self.stu.people.db = &self.conn.?;
    }

    pub fn send(self: *Bench, method: []const u8, action: []const u8, headers: []const Header, body: []const u8) !Got {
        var req = try Request.init(T.allocator, method, try std.fmt.allocPrint(self.a(), "/_lyn/studio{s}{s}", .{ if (action.len > 0) "/api/" else "", action }));
        defer req.deinit();
        req.remote_ip = "127.0.0.1";
        var own_host = true;
        for (headers) |h| {
            if (std.mem.eql(u8, h[0], "peer")) {
                req.remote_ip = h[1];
                continue;
            }
            if (std.ascii.eqlIgnoreCase(h[0], "Host")) own_host = false;
            if (h[1].len > 0) try req.addHeader(h[0], h[1]);
        }
        if (own_host) try req.addHeader("Host", "localhost:8080");
        if (self.cookie.len > 0) try req.addHeader("Cookie", self.cookie);
        req.body = body;
        var res = try self.app.handle(&req);
        defer res.deinit();
        const text = try self.a().dupe(u8, res.body);
        var kept: std.ArrayList(Header) = .empty;
        for (res.headers.items) |h| try kept.append(self.a(), .{ try self.a().dupe(u8, h.name), try self.a().dupe(u8, h.value) });
        var got: Got = .{ .status = res.status, .text = text, .json = std.json.parseFromSliceLeaky(Value, self.a(), text, .{}) catch .null, .headers = kept.items };
        got.cookie = got.header("Set-Cookie");
        return got;
    }

    pub fn get(self: *Bench, action: []const u8) !Got {
        return self.send("GET", action, &.{.{ "X-Lyn-Studio", "1" }}, "");
    }

    /// A read that has to be what the contract says.
    pub fn read(self: *Bench, action: []const u8) !Got {
        const got = try self.get(action);
        errdefer std.debug.print("{s}: {d} {s}\n", .{ action, got.status, got.text });
        try T.expectEqual(@as(u16, 200), got.status);
        try T.expectEqualStrings("no-store", got.header("Cache-Control"));
        const end = std.mem.indexOfScalar(u8, action, '?') orelse action.len;
        try contract.check(self.a(), action[0..end], got.json);
        return got;
    }

    pub fn post(self: *Bench, action: []const u8, body: []const u8) !Got {
        return self.send("POST", action, &.{.{ "X-Lyn-Studio", "1" }}, body);
    }

    pub fn done(self: *Bench, action: []const u8, value: anytype) !Got {
        const got = try self.post(action, try std.json.Stringify.valueAlloc(self.a(), value, .{}));
        errdefer std.debug.print("{s}: {d} {s}\n", .{ action, got.status, got.text });
        try T.expectEqual(@as(u16, 200), got.status);
        try contract.check(self.a(), action, got.json);
        return got;
    }

    pub fn refused(self: *Bench, status: u16, words: []const u8, action: []const u8, body: []const u8) !void {
        const got = try self.post(action, body);
        errdefer std.debug.print("{s} {s}: {d} {s}\n", .{ action, body, got.status, got.text });
        try T.expectEqual(status, got.status);
        try T.expectEqualStrings("no-store", got.header("Cache-Control"));
        try T.expect(got.at("error") == .string and std.mem.indexOf(u8, got.say(), words) != null);
    }
};

const changing = [_][]const u8{
    "impersonation/start", "impersonation/stop", "env/reveal",     "db/query",          "migrations/run", "migrations/rollback", "queue/work", "queue/retry", "queue/forget",
    "cache/forget",        "cache/flush",        "profiler/clear", "ui/remote/install", "ui/add",         "ui/crud",             "ui/export",  "ui/install",  "live/send",
    "schedules/run",       "mail/clear",
};

test "an app with nothing: every section answers" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const o = try b.read("overview");
    for ([_][]const u8{ "filesCount", "componentsCount", "pagesCount", "tablesCount", "recentRequests", "recentErrors" }) |k| try T.expectEqual(@as(i64, 0), o.int(k));
    try T.expect(o.at("lastCompile") == .null and o.at("dbDriver") == .null);
    try T.expectEqual(@as(usize, 28), o.len("features"));
    try T.expectEqualStrings("lyn-zig", o.str("framework.id"));
    for ([_][2][]const u8{
        .{ "routes", "{\"pages\":[],\"endpoints\":[],\"serverFunctions\":[]}" },
        .{ "graph", "{\"components\":[],\"contexts\":[],\"problems\":[]}" },
        .{ "services", "{\"self\":\"app\",\"services\":[]}" },
        .{ "impersonation", "{\"currentUser\":null,\"isImpersonating\":false,\"impersonatorId\":null,\"accounts\":[]}" },
        .{ "db/tables", "{\"connected\":false,\"tables\":[]}" },
        .{ "migrations", "{\"connected\":false,\"migrations\":[]}" },
        .{ "queue", "{\"connected\":false,\"initialized\":false,\"stats\":null,\"jobs\":[],\"failed\":[],\"progress\":[]}" },
        .{ "profiler", "{\"entries\":[]}" },
        .{ "diagnostics", "{\"files\":0,\"checked\":[],\"problems\":[]}" },
        .{ "live", "{\"transport\":\"memory\",\"scope\":\"process\",\"history\":\"latest\",\"payloads\":true,\"error\":null,\"channels\":[],\"events\":[]}" },
        .{ "schedules", "{\"scope\":\"process\",\"tasks\":[]}" },
        .{ "mail", "{\"scope\":\"process\",\"messages\":[]}" },
    }) |c| try T.expectEqualStrings(c[1], (try b.read(c[0])).text);
    try T.expectEqual(@as(usize, 6), (try b.read("middlewares")).len("builtin"));
    try T.expectEqualStrings("None", (try b.read("cache")).str("store"));
    try T.expectEqual(@as(usize, 0), (try b.read("ui/catalog")).len("files"));
    try T.expectEqual(@as(u16, 400), (try b.get("db/rows?table=x")).status);
    for ([_][]const u8{ "db/query", "migrations/run", "migrations/rollback" }) |action| try b.refused(400, "Database is not connected", action, "{\"sql\":\"SELECT 1\"}");
    for ([_][]const u8{ "queue/work", "queue/retry", "queue/forget" }) |action| try b.refused(400, "Database is not connected", action, "{\"id\":[]}");
    try b.refused(404, "no cache", "cache/forget", "{\"key\":\"a\"}");
    try b.refused(404, "no cache", "cache/flush", "");
    try b.refused(404, "Unknown .env variable", "env/reveal", "{\"key\":\"HOME\"}");
    const unknown = try b.get("nothing");
    try T.expectEqualStrings("{\"error\":\"Unknown studio endpoint\"}", unknown.text);
    try T.expectEqual(@as(u16, 404), unknown.status);
}

test "the page: the shared file, with its headers" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const page = try b.send("GET", "", &.{}, "");
    try T.expectEqual(@as(u16, 200), page.status);
    try T.expectEqualStrings(try pages.studioPage(b.a()), page.text);
    for ([_]Header{ .{ "Content-Type", "text/html; charset=utf-8" }, .{ "Cache-Control", "no-store" }, .{ "X-Content-Type-Options", "nosniff" }, .{ "X-Frame-Options", "DENY" }, .{ "Referrer-Policy", "no-referrer" } }) |h| try T.expectEqualStrings(h[1], page.header(h[0]));
    var req = try Request.init(T.allocator, "GET", "/_lyn/studio/../secret");
    defer req.deinit();
    req.remote_ip = "127.0.0.1";
    var res = try Studio.handleHttp(&b.stu, &req);
    defer res.deinit();
    try T.expectEqual(@as(u16, 404), res.status);
}

test "Studio is for this computer, its own page, and development (H-01, H-02)" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const Case = struct { []const Header, u16 };
    for ([_]Case{
        .{ &.{.{ "peer", "203.0.113.9" }}, 403 },
        .{ &.{.{ "peer", "192.168.1.20" }}, 403 },
        .{ &.{.{ "peer", "::1" }}, 200 },
        .{ &.{.{ "Host", "evil.example:18731" }}, 403 },
        .{ &.{.{ "Host", "[::1].evil.example" }}, 403 },
        .{ &.{.{ "Host", "localhost:80@evil.example" }}, 403 },
        .{ &.{.{ "Host", "\xff\xfe" }}, 403 },
        .{ &.{.{ "Host", "localhost\x00.evil.example" }}, 403 },
        .{ &.{.{ "Host", "app.localhost:3000" }}, 200 },
        // (the address of this computer in its network can't be rebound; the visitor is still at this computer)
        .{ &.{.{ "Host", "192.168.1.20:8080" }}, 200 },
        .{ &.{.{ "Host", "studio.test" }}, 200 },
        .{ &.{.{ "X-Forwarded-For", "203.0.113.5" }}, 403 },
        .{ &.{.{ "X-Forwarded-For", "127.0.0.1" }}, 200 },
        .{ &.{.{ "Forwarded", "for=127.0.0.1;host=evil.example" }}, 403 },
        .{ &.{.{ "X-Forwarded-Host", "tunnel.example" }}, 403 },
        .{ &.{.{ "Sec-Fetch-Site", "cross-site" }}, 403 },
        .{ &.{.{ "Sec-Fetch-Site", "\xff" }}, 403 },
        .{ &.{ .{ "Sec-Fetch-Site", "same-origin" }, .{ "Sec-Fetch-Site", "cross-site" } }, 403 },
        .{ &.{.{ "Sec-Fetch-Site", "same-site" }}, 200 },
        .{ &.{.{ "Origin", "http://localhost:8080" }}, 200 },
        .{ &.{.{ "Origin", "http://localhost:3000" }}, 403 },
        .{ &.{.{ "Origin", "https://evil.example" }}, 403 },
        .{ &.{.{ "Origin", "\x00" }}, 403 },
    }) |c| {
        b.stu.names.allowed = "studio.test, other.test";
        const got = try b.send("GET", "overview", c[0], "");
        errdefer std.debug.print("{s}: {s} -> {d}\n", .{ c[0][0][0], c[0][0][1], got.status });
        try T.expectEqual(c[1], got.status);
    }
    // A trusted proxy's word doesn't make a visitor the developer
    for ([_]struct { []const u8, []const u8, []const u8, u16 }{ .{ "192.168.", "192.168.1.20", "127.0.0.1", 403 }, .{ "127.0.0.1", "127.0.0.1", "203.0.113.9", 403 }, .{ "127.0.0.1", "127.0.0.1", "127.0.0.1", 200 } }) |c| {
        b.app.trusted_proxies = &.{c[0]};
        try T.expectEqual(c[3], (try b.send("GET", "", &.{ .{ "peer", c[1] }, .{ "X-Forwarded-For", c[2] } }, "")).status);
    }
    b.app.trusted_proxies = &.{};

    for (changing) |action| {
        for ([_][]const u8{ "GET", "HEAD", "PUT" }) |m| {
            const got = try b.send(m, action, &.{.{ "X-Lyn-Studio", "1" }}, "");
            errdefer std.debug.print("{s} {s} -> {d}\n", .{ m, action, got.status });
            try T.expectEqual(@as(u16, 405), got.status);
            try T.expectEqualStrings("POST", got.header("Allow"));
        }
        try T.expectEqual(@as(u16, 403), (try b.send("POST", action, &.{}, "{}")).status);
        for ([_]Header{ .{ "Sec-Fetch-Site", "same-site" }, .{ "Origin", "http://localhost:3000" } }) |h| try T.expectEqual(@as(u16, 403), (try b.send("POST", action, &.{ .{ "X-Lyn-Studio", "1" }, h }, "{}")).status);
    }
    for ([_][]const u8{ "ui/remote", "ui/remote/preview?file=a.lynz", "live", "mail", "mail/message?id=1" }) |action| {
        try T.expectEqual(@as(u16, 403), (try b.send("GET", action, &.{}, "")).status);
        for ([_]Header{ .{ "Sec-Fetch-Site", "same-site" }, .{ "Sec-Fetch-Site", "cross-site" }, .{ "Origin", "http://localhost:3000" } }) |h| {
            try T.expectEqual(@as(u16, 403), (try b.send("GET", action, &.{ .{ "X-Lyn-Studio", "1" }, h }, "")).status);
        }
    }
    try T.expectEqual(@as(u16, 200), (try b.send("GET", "schedules", &.{}, "")).status);
    for ([_][]const u8{ "", "none", "same-site", "cross-site" }) |site| {
        const got = try b.send("GET", "ui/remote/demo?file=a.lynz&demo=b.lynz", &.{ .{ "Sec-Fetch-Site", site }, .{ "X-Lyn-Studio", "1" } }, "");
        try T.expectEqual(@as(u16, 403), got.status);
    }
    b.app.production = true;
    try T.expect((try b.get("overview")).status != 200 and (try b.send("GET", "", &.{}, "")).status != 200);
    var req = try Request.init(T.allocator, "GET", "/_lyn/studio");
    defer req.deinit();
    req.remote_ip = "127.0.0.1";
    var res = try Studio.handleHttp(&b.stu, &req);
    defer res.deinit();
    try T.expectEqual(@as(u16, 403), res.status);
}

test "bodies of any kind" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    b.stu.queue = &b.queue;
    b.stu.cache = &b.cache;
    if (db_mod.sqlite_enabled) try b.open("CREATE TABLE t (id INTEGER)");
    for (changing) |action| for ([_][]const u8{ "{", "nope", "{\"a\":1,}", "\x00", "{\"a\":\"\\ud800\"", "[1,2", "[]", "null", "7", "\"text\"", "\"\xff\"" }) |junk| try b.refused(400, "Send a JSON object", action, junk);
    const deep = try b.a().alloc(u8, 200_000);
    @memset(deep, '[');
    try b.refused(400, "Send a JSON object", "ui/add", deep);

    const Case = struct { []const u8, u16, []const []const u8 };
    for ([_]Case{
        .{ "impersonation/start", 400, &.{ "id", "email" } },                            .{ "env/reveal", 404, &.{"key"} },
        .{ "db/query", 400, &.{ "sql", "allowWrite" } },                                 .{ "queue/work", 200, &.{ "queue", "maxJobs" } },
        .{ "queue/retry", 400, &.{ "id", "all" } },                                      .{ "queue/forget", 400, &.{ "id", "all" } },
        .{ "cache/forget", 422, &.{"key"} },                                             .{ "ui/remote/install", 400, &.{ "file", "commit", "force", "repo", "branch" } },
        .{ "ui/add", 400, &.{ "name", "force" } },                                       .{ "ui/crud", 400, &.{ "model", "fields", "force", "auth", "virtual" } },
        .{ "ui/export", 400, &.{ "file", "name", "version", "author", "description" } }, .{ "ui/install", 400, &.{ "bundle", "force" } },
        .{ "live/send", 400, &.{ "channel", "payload" } },                               .{ "schedules/run", 400, &.{"id"} },
    }) |c| {
        if (std.mem.eql(u8, c[0], "db/query") and !db_mod.sqlite_enabled) continue;
        for ([_][]const u8{ "", "{}", " \n" }) |body| {
            const got = try b.post(c[0], body);
            errdefer std.debug.print("{s} {s}: {d} {s}\n", .{ c[0], body, got.status, got.text });
            try T.expectEqual(c[1], got.status);
        }
        for (c[2]) |f| for ([_][]const u8{ "[]", "{}", "[1]", "{\"a\":1}" }) |v| {
            try b.refused(422, try std.fmt.allocPrint(b.a(), "\"{s}\" must ", .{f}), c[0], try std.fmt.allocPrint(b.a(), "{{\"{s}\":{s}}}", .{ f, v }));
        };
    }
    // Nothing is switched on by what isn't true
    for ([_][2][]const u8{ .{ "ui/crud", "auth" }, .{ "ui/crud", "virtual" }, .{ "ui/add", "force" }, .{ "db/query", "allowWrite" }, .{ "queue/retry", "all" } }) |c| for ([_][]const u8{ "\"true\"", "\"yes\"", "1", "\"1\"" }) |v| {
        if (std.mem.eql(u8, c[0], "db/query") and !db_mod.sqlite_enabled) continue;
        try b.refused(422, "must be true or false", c[0], try std.fmt.allocPrint(b.a(), "{{\"model\":\"tea\",\"name\":\"Modal\",\"sql\":\"DROP TABLE t\",\"{s}\":{s}}}", .{ c[1], v }));
    };
    for ([_][]const u8{ "main", "abc123", "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" }) |commit| try b.refused(422, "\"commit\"", "ui/remote/install", try std.fmt.allocPrint(b.a(), "{{\"file\":\"a.lynz\",\"commit\":\"{s}\"}}", .{commit}));
}

test "what .env has: secrets only when they are asked for, one at a time" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const odd = "T\u{e4} \"q\" 'x' </script> \u{1fad6} \\ $";
    try b.env.set("APP_KEY", "sk_live_0123456789abcdef3f9a");
    try b.env.set("SHOP_NAME", odd);
    try b.env.set("SHORT_SECRET", "abc");
    const o = try b.read("overview");
    try T.expect(std.mem.indexOf(u8, o.text, "{\"key\":\"APP_KEY\",\"value\":\"sk_l\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}3f9a\",\"masked\":true}") != null);
    try T.expectEqualStrings(odd, o.str("env.1.value"));
    try T.expect(std.mem.indexOf(u8, o.text, "0123456789") == null and std.mem.indexOf(u8, o.text, "\"abc\"") == null);
    try T.expectEqualStrings("sk_live_0123456789abcdef3f9a", (try b.done("env/reveal", .{ .key = "APP_KEY" })).str("value"));
    for ([_][]const u8{ "PATH", "", "APP_KEY\\u0000", " APP_KEY" }) |k| try b.refused(404, "Unknown", "env/reveal", try std.fmt.allocPrint(b.a(), "{{\"key\":\"{s}\"}}", .{k}));
}

test "tables and values of any kind" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const name = "T\u{e4} \"x\" </script> \u{1fad6}\nnew";
    try b.open("CREATE TABLE empty (id INTEGER PRIMARY KEY); CREATE TABLE loose (a, b); CREATE TABLE sqlitex (id INTEGER); CREATE TABLE many (n INTEGER);" ++
        "CREATE TABLE \"T\u{e4} \"\"x\"\" </script> \u{1fad6}\nnew\" (\"gr\u{f6}\u{df}e's \u{1fad6}\" TEXT, big INTEGER, file BLOB, none TEXT, half REAL);" ++
        "INSERT INTO \"T\u{e4} \"\"x\"\" </script> \u{1fad6}\nnew\" VALUES (CAST(x'610062202771' AS TEXT), 9007199254740993, x'009f9296', NULL, 0.5);" ++
        "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 450) INSERT INTO many SELECT n FROM c;" ++
        "INSERT INTO loose VALUES (1, 'x'), (1, 'x'), (1, CAST(x'ff41' AS TEXT));" ++
        // (a view of a table that is gone can't be read)
        "CREATE TABLE gone (x); CREATE VIEW broken AS SELECT x FROM gone; DROP TABLE gone;");
    const t = try b.read("db/tables");
    try T.expectEqual(@as(usize, 6), t.len("tables"));
    try T.expectEqualStrings(name, t.str("tables.0.name"));
    try T.expectEqualStrings("broken", t.str("tables.1.name"));
    try T.expect(t.at("tables.1.rows") == .null and t.at("tables.1.error") == .string and t.len("tables.1.columns") == 0);
    try T.expect(t.is("tables.2.columns.0.pk"));

    var it = std.ArrayList(u8).empty;
    for (name) |c| try it.print(b.a(), "%{X:0>2}", .{c});
    const r = try b.read(try std.fmt.allocPrint(b.a(), "db/rows?table={s}", .{it.items}));
    try T.expectEqualStrings("a\x00b \"'q"[0..3], r.str("items.0.gr\u{f6}\u{df}e's \u{1fad6}")[0..3]);
    try T.expectEqualStrings("9007199254740993", r.str("items.0.big"));
    try T.expect(std.mem.indexOf(u8, r.str("items.0.file"), "4 bytes") != null and r.at("items.0.none") == .null and r.at("items.0.half").float == 0.5);

    const e = try b.read("db/rows?table=empty");
    try T.expect(e.len("items") == 0 and e.int("total") == 0 and e.int("lastPage") == 1 and !e.is("hasMore"));
    const loose = try b.read("db/rows?table=loose");
    try T.expectEqual(@as(usize, 3), loose.len("items"));
    try T.expectEqualStrings("\u{fffd}A", loose.str("items.2.b"));
    const m = try b.read("db/rows?table=many&page=5&perPage=100");
    try T.expect(m.len("items") == 50 and m.int("items.0.n") == 401 and m.int("lastPage") == 5 and !m.is("hasMore"));
    try T.expect((try b.read("db/rows?table=many&page=4&perPage=100")).is("hasMore"));
    try T.expectEqual(@as(usize, 100), (try b.read("db/rows?table=many&perPage=100000")).len("items"));
    try T.expectEqual(@as(usize, 1), (try b.read("db/rows?table=many&page=99999999999999999999&perPage=x")).len("items"));
    try T.expectEqual(@as(usize, 0), (try b.read("db/rows?table=many&page=1000000000")).len("items"));
    try T.expectEqual(@as(i64, 1), (try b.read("db/rows?table=many&page=-4&perPage=0")).int("page"));
    for ([_][]const u8{ "", "nothing", "many;--", "MANY%00", "sqlite_master" }) |x| try T.expectEqual(@as(u16, 404), (try b.get(try std.fmt.allocPrint(b.a(), "db/rows?table={s}", .{x}))).status);
    try T.expectEqual(@as(u16, 500), (try b.get("db/rows?table=broken")).status);
}

test "the SQL Runner: reads for everybody, writes when they are allowed, and the app's connection as it was" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.open("CREATE TABLE t (n INTEGER PRIMARY KEY); WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 450) INSERT INTO t SELECT n FROM c");
    const q = try b.done("db/query", .{ .sql = "SELECT n FROM t ORDER BY n" });
    try T.expectEqual(@as(usize, 200), q.len("rows"));
    for ([_][]const u8{ "EXPLAIN SELECT n FROM t", "pragma table_info(t);", "PRAGMA user_version", "  \n-- a\nSELECT 1" }) |sql| _ = try b.done("db/query", .{ .sql = sql });
    for ([_][]const u8{
        "SELECT 1; DROP TABLE t", "PRAGMA user_version = 7",   "PRAGMA main.user_version(7)", "PRAGMA/**/foreign_keys=OFF",         "EXPLAIN /* */ pragma foreign_keys = OFF", "PRAGMA writable_schema = 1",
        "PRAGMA wal_checkpoint",  "PRAGMA query_only = ON",    "BEGIN",                       "WITH x AS (SELECT 1) DELETE FROM t", "/* SELECT */ DROP TABLE t",               "ATTACH 'x.db' AS x",
        "EXPLAIN DELETE FROM t",  "DELETE FROM t RETURNING n",
    }) |sql| {
        const got = try b.post("db/query", try std.json.Stringify.valueAlloc(b.a(), .{ .sql = sql }, .{}));
        errdefer std.debug.print("{s}: {d} {s}\n", .{ sql, got.status, got.text });
        try T.expectEqual(@as(u16, 403), got.status);
        try T.expect(std.mem.startsWith(u8, got.say(), "Not run, because ") and std.mem.endsWith(u8, got.say(), ". To run it anyway, enable \"Allow write queries\""));
        // The connection is as it was: it can write
        try b.conn.?.exec("INSERT INTO t VALUES (1000); DELETE FROM t WHERE n = 1000");
    }
    try T.expectEqual(@as(i64, 1), (try b.done("db/query", .{ .sql = "SELECT foreign_keys AS n FROM pragma_foreign_keys" })).int("rows.0.n"));
    try b.refused(422, "nowhere", "db/query", "{\"sql\":\"SELECT * FROM nowhere\"}");
    try T.expectEqual(@as(i64, 2), (try b.done("db/query", .{ .sql = "INSERT INTO t VALUES (501); INSERT INTO t VALUES (502)", .allowWrite = true })).int("affected"));
    try b.refused(422, "UNIQUE", "db/query", "{\"sql\":\"INSERT INTO t VALUES (501)\",\"allowWrite\":true}");
    try b.refused(422, "COMMIT", "db/query", "{\"sql\":\"BEGIN; DELETE FROM t\",\"allowWrite\":true}");
    try T.expectEqual(@as(i64, 452), (try b.done("db/query", .{ .sql = "SELECT count(*) AS n FROM t" })).int("rows.0.n"));
}

test "migrations: run, one that fails, twice at once, and back" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.open("");
    const none = try b.read("migrations");
    try T.expect(none.is("connected") and none.len("migrations") == 0);
    try T.expectEqual(@as(usize, 0), (try b.done("migrations/run", empty)).len("applied"));
    // (Windows line ends too)
    try b.box.put("database/migrations/001_teas.sql", "CREATE TABLE teas (id INTEGER);\r\nINSERT INTO teas VALUES (1);\r\n\r\n-- down\r\nDROP TABLE teas;\r\n");
    try b.box.put("database/migrations/002_broken.sql", "CREATE TABLE half (id INTEGER);\nINSERT INTO nowhere VALUES (1);\n-- down\nDROP TABLE half;\n");
    try b.refused(500, "The migration 002_broken.sql failed: no such table: nowhere", "migrations/run", "");
    var now = try b.read("migrations");
    try T.expectEqualStrings("ran", now.str("migrations.0.status"));
    try T.expect(now.at("migrations.0.ran_at") == .string and now.int("migrations.0.batch") == 1);
    try T.expectEqualStrings("pending", now.str("migrations.1.status"));
    try T.expect(std.mem.indexOf(u8, (try b.read("db/tables")).text, "half") == null);
    try b.box.put("database/migrations/002_broken.sql", "CREATE TABLE half (id INTEGER);\n");

    const Worker = struct {
        fn run(bench: *Bench, applied: *std.atomic.Value(u32)) void {
            var req = Request.init(std.heap.smp_allocator, "POST", "/_lyn/studio/api/migrations/run") catch return;
            defer req.deinit();
            req.remote_ip = "127.0.0.1";
            req.addHeader("X-Lyn-Studio", "1") catch return;
            var res = bench.app.handle(&req) catch return;
            defer res.deinit();
            if (std.mem.indexOf(u8, res.body, "\"applied\":[]") == null and res.status == 200) _ = applied.fetchAdd(1, .monotonic);
        }
    };
    var applied: std.atomic.Value(u32) = .init(0);
    var threads: [3]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &b, &applied });
    for (threads) |t| t.join();
    try T.expectEqual(@as(u32, 1), applied.load(.monotonic));
    try b.refused(500, "The migration 002_broken.sql failed: it has no \"-- down\" part", "migrations/rollback", "");
    try b.box.put("database/migrations/002_broken.sql", "CREATE TABLE half (id INTEGER);\n-- down\nDROP TABLE half;\n");
    try T.expectEqualStrings("002_broken.sql", (try b.done("migrations/rollback", empty)).str("rolledBack.0"));
    try std.Io.Dir.cwd().deleteFile(T.io, try std.fs.path.join(b.a(), &.{ b.box.dir, "database/migrations/001_teas.sql" }));
    try b.refused(500, "The migration 001_teas.sql failed: its file isn't there any more", "migrations/rollback", "");
    now = try b.read("migrations");
    try T.expectEqual(@as(usize, 1), now.len("migrations"));
    // The database takes no migration at all: none of them is blamed
    try b.conn.?.exec("DROP TABLE _lyn_migrations; PRAGMA query_only = 1");
    for ([_][]const u8{ "migrations/run", "migrations/rollback" }) |action| try b.refused(500, "The migrations could not be run: attempt to write a readonly database", action, "");
    try b.conn.?.exec("PRAGMA query_only = 0");
}

fn fails(_: *queue_mod.JobContext) !void {
    return error.Broken;
}

fn jobsOf(b: *Bench) !void {
    const running = @import("../core/running.zig");
    running.io = T.io;
    defer running.io = null;
    b.stu.queue = &b.queue;
    try b.queue.on("odd \u{1fad6}", fails);
    const now = b.app.currentEpochSec();
    _ = try b.queue.dispatch("odd \u{1fad6}", "{\"big\":9007199254740993,\"text\":\"</script>\\u0000\"}", .{ .max_attempts = 1, .unique_key = "once" }, now);
    const j = try b.read("queue");
    try T.expectEqualStrings("odd \u{1fad6}", j.str("jobs.0.name"));
    try T.expectEqualStrings("9007199254740993", j.str("jobs.0.payload.big"));
    try T.expectEqualStrings("once", j.str("jobs.0.uniqueKey"));
    try T.expect(j.int("jobs.0.createdAt") > 1_700_000_000 and j.at("jobs.0.reservedAt") == .null and j.int("stats.queues.default") == 1);
    try b.refused(422, "\"maxJobs\" must be a whole number", "queue/work", "{\"maxJobs\":\"many\"}");
    try T.expectEqual(@as(i64, 0), (try b.done("queue/work", .{ .queue = "other, ,", .maxJobs = "5" })).int("processed"));
    try T.expectEqual(@as(i64, 1), (try b.done("queue/work", .{ .maxJobs = -3 })).int("processed"));
    _ = try b.queue.dispatch("nobody", "{}", .{ .max_attempts = 1 }, now);
    try T.expectEqual(@as(i64, 1), (try b.done("queue/work", .{ .maxJobs = 100000 })).int("processed"));
    try T.expectEqual(@as(i64, 0), (try b.done("queue/work", empty)).int("processed"));
    const f = try b.read("queue");
    try T.expect(f.len("failed") == 2 and f.int("stats.failed") == 2 and f.int("failed.0.failed_at") > 1_700_000_000);
    try T.expectEqualStrings("Broken", f.str("failed.1.error_message"));
    try T.expectEqualStrings("failed", f.str("progress.0.status"));
    // An id is compared as text: "1x" and "01" aren't 1
    for ([_]struct { []const u8, u16 }{ .{ "\"99\"", 404 }, .{ "99", 404 }, .{ "9007199254740993", 404 }, .{ "\"99999999999999999999\"", 404 }, .{ "\"x\"", 404 }, .{ "-1", 404 }, .{ "0", 404 }, .{ "\"0x1\"", 404 }, .{ "\"1x\"", 404 }, .{ "\"01\"", 404 }, .{ "\"1.0\"", 404 }, .{ "1.5", 422 }, .{ "true", 422 }, .{ "{}", 422 }, .{ "\"\"", 400 }, .{ "null", 400 } }) |c| {
        for ([_][]const u8{ "queue/retry", "queue/forget" }) |action| try b.refused(c[1], "", action, try std.fmt.allocPrint(b.a(), "{{\"id\":{s}}}", .{c[0]}));
    }
    // What was sent comes back as it was, and a second click finds nothing to do
    const first = f.int("failed.1.id");
    const again = try b.done("queue/retry", .{ .id = try std.fmt.allocPrint(b.a(), "{d}", .{first}) });
    try T.expect(again.at("jobId") == .string and again.int("retried") == 1 and again.int("stats.pending") == 1);
    try b.refused(404, "no failed job", "queue/retry", try std.fmt.allocPrint(b.a(), "{{\"id\":{d}}}", .{first}));
    try T.expect((try b.done("queue/retry", .{ .id = f.int("failed.0.id") })).at("jobId") == .integer);
    _ = try b.done("queue/work", empty);
    try T.expectEqual(@as(i64, 1), (try b.done("queue/forget", .{ .id = first })).int("removed"));
    try T.expectEqual(@as(i64, 1), (try b.done("queue/forget", .{ .all = true })).int("removed"));
    try T.expectEqual(@as(i64, 0), (try b.done("queue/retry", .{ .all = true })).int("retried"));
}

test "jobs in memory" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try jobsOf(&b);
}

test "jobs in the database" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.open("");
    try b.queue.attachDb(&b.conn.?);
    try jobsOf(&b);
}

test "caches of any kind: keys, never values" {
    const running = @import("../core/running.zig");
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    b.stu.cache = &b.cache;
    running.io = T.io;
    defer running.io = null;
    const odd = "k \"\u{e9}\" </script>\n\x00\u{1fad6}";
    try b.cache.put(odd, "a secret value", 60);
    const c = try b.read("cache");
    try T.expectEqualStrings(odd, c.str("entries.0.key"));
    try T.expect(c.int("entries.0.bytes") == 14 and c.int("entries.0.expiresAt") > c.int("now") and std.mem.indexOf(u8, c.text, "secret value") == null);
    _ = try b.done("cache/forget", .{ .key = odd });
    try T.expect(try b.cache.get(b.a(), odd) == null);
    for (0..300) |i| try b.cache.put(try std.fmt.allocPrint(b.a(), "k{d}", .{i}), "v", null);
    try T.expectEqual(@as(usize, 200), (try b.read("cache")).len("entries"));
    _ = try b.done("cache/flush", empty);
    try T.expectEqual(@as(usize, 0), (try b.read("cache")).len("entries"));

    var file: cache_mod.Cache = .{ .allocator = T.allocator, .store = .{ .file = .{ .io = T.io, .dir = try std.fs.path.join(b.a(), &.{ b.box.dir, "kept" }) } } };
    b.stu.cache = &file;
    try file.put("a", "1", null);
    const listed = try b.read("cache");
    try T.expect(!listed.is("listed") and std.mem.eql(u8, "File", listed.str("store")));
    _ = try b.done("cache/flush", empty);
    try T.expect(try file.get(b.a(), "a") == null);
    // One without its database, and one that is shared with others
    var away: cache_mod.Cache = .{ .allocator = T.allocator, .store = .database };
    b.stu.cache = &away;
    const none = try b.read("cache");
    try T.expect(none.len("entries") == 0 and none.at("error") == .string);
    try T.expectEqual(@as(u16, 500), (try b.post("cache/flush", "")).status);
    var shared: cache_mod.Cache = .{ .allocator = T.allocator, .store = .{ .redis = .{ .io = T.io } } };
    b.stu.cache = &shared;
    try b.refused(409, "CACHE_PREFIX", "cache/flush", "");
}

test "acting as an account, and no longer" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    b.stu.people.list = struct {
        fn f(_: std.mem.Allocator) ![]const people_mod.Account {
            return &.{ .{ .id = "7", .name = "Ada \"</script>\" \u{1fad6}", .email = "ada@x.test", .role = "admin" }, .{ .id = "abc", .email = "bo@x.test" } };
        }
    }.f;
    try T.expectEqual(@as(usize, 2), (try b.read("impersonation")).len("accounts"));
    // Nobody there: the session stays as it was
    for ([_][]const u8{ "{\"id\":\"7x\"}", "{\"id\":8}", "{\"email\":\"nobody@x.test\"}", "{\"id\":\"\\u0000\"}" }) |body| {
        const got = try b.post("impersonation/start", body);
        try T.expect(got.status == 404 and got.cookie.len == 0);
    }
    const s = try b.done("impersonation/start", .{ .id = 7 });
    try T.expect(s.is("isImpersonating") and std.mem.eql(u8, "7", s.str("currentUser.id")));
    try T.expect(std.mem.indexOf(u8, s.cookie, "HttpOnly") != null and std.mem.indexOf(u8, s.cookie, "SameSite=Strict") != null);
    b.cookie = s.cookie[0..std.mem.indexOfScalar(u8, s.cookie, ';').?];
    const now = try b.read("impersonation");
    try T.expect(now.is("isImpersonating") and std.mem.eql(u8, "7", now.str("currentUser.id")) and now.at("impersonatorId") == .null);
    // The app itself sees the account, and only here
    const who = struct {
        fn f(_: ?*anyopaque, req: *Request) anyerror!Response {
            return Response.text(req.allocator, 200, req.user_id orelse "nobody");
        }
    }.f;
    try b.app.routes.addEndpoint("GET", "/who", "who", who, null);
    const ask = struct {
        fn f(bench: *Bench, peer: []const u8, header: ?Header) ![]const u8 {
            var req = try Request.init(T.allocator, "GET", "/who");
            defer req.deinit();
            req.remote_ip = peer;
            try req.addHeader("Host", "localhost:8080");
            try req.addHeader("Cookie", bench.cookie);
            if (header) |h| try req.addHeader(h[0], h[1]);
            var res = try bench.app.handle(&req);
            defer res.deinit();
            return bench.a().dupe(u8, res.body);
        }
    }.f;
    try T.expectEqualStrings("7", try ask(&b, "127.0.0.1", null));
    try T.expectEqualStrings("nobody", try ask(&b, "192.168.1.5", null));
    try T.expectEqualStrings("nobody", try ask(&b, "127.0.0.1", .{ "X-Forwarded-For", "203.0.113.4" }));
    b.app.production = true;
    try T.expectEqualStrings("nobody", try ask(&b, "127.0.0.1", null));
    b.app.production = false;
    // An account that is gone is nobody any more
    b.stu.people.list = struct {
        fn f(_: std.mem.Allocator) ![]const people_mod.Account {
            return &.{.{ .id = "abc", .email = "bo@x.test" }};
        }
    }.f;
    try T.expectEqualStrings("nobody", try ask(&b, "127.0.0.1", null));
    try T.expectEqualStrings("abc", (try b.done("impersonation/start", .{ .email = "BO@x.test" })).str("currentUser.id"));
    const stopped = try b.done("impersonation/stop", empty);
    try T.expect(!stopped.is("isImpersonating") and stopped.at("currentUser") == .null and std.mem.indexOf(u8, stopped.cookie, "Max-Age=0") != null);

    // An app that lists nobody knows its ids itself; without a key there is nothing to sign with
    b.stu.people.list = null;
    b.cookie = "";
    try T.expectEqualStrings("any-id", (try b.done("impersonation/start", .{ .id = "any-id" })).str("currentUser.id"));
    b.stu.secret = "";
    try b.refused(409, "no key", "impersonation/start", "{\"id\":\"any-id\"}");
}

test "stopping signs the app's own user out" {
    const running = @import("../core/running.zig");
    const auth = @import("../auth/auth.zig");
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.open("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password TEXT); INSERT INTO users VALUES (1, 'Ada', 'ada@x.test', 'hidden-hash'), (2, 'Bo', 'bo@x.test', 'hidden-hash')");
    var mgr = try auth.AuthManager.init(T.allocator, key);
    defer mgr.deinit();
    try mgr.attachDb(&b.conn.?);
    mgr.users = .{};
    b.stu.people.auth = &mgr;
    b.app.authenticate = @import("../auth/users.zig").authenticate;
    b.app.authenticate_ctx = &mgr;
    running.io = T.io;
    running.setAuth(&mgr);
    defer {
        running.io = null;
        running.setAuth(null);
    }
    const session = try mgr.createSession(T.io, "1", 3600, running.nowSec());
    defer T.allocator.free(session);
    const own = try std.fmt.allocPrint(b.a(), "{s}={s}", .{ auth.session_cookie, session });
    b.cookie = own;
    const me = try b.read("impersonation");
    try T.expect(std.mem.eql(u8, "Ada", me.str("currentUser.name")) and !me.is("isImpersonating") and std.mem.indexOf(u8, me.text, "hidden-hash") == null);
    const s = try b.done("impersonation/start", .{ .id = "2" });
    try T.expectEqualStrings("1", s.str("impersonatorId"));
    b.cookie = try std.fmt.allocPrint(b.a(), "{s}; {s}", .{ own, s.cookie[0..std.mem.indexOfScalar(u8, s.cookie, ';').?] });
    const acting = try b.read("impersonation");
    try T.expect(acting.is("isImpersonating") and std.mem.eql(u8, "Bo", acting.str("currentUser.name")) and std.mem.eql(u8, "1", acting.str("impersonatorId")));
    try T.expectEqualStrings("Ada", (try b.done("impersonation/stop", empty)).str("currentUser.name"));
    b.cookie = own;
    // A sign-out the database refuses isn't told as done
    try b.conn.?.exec("CREATE TRIGGER keep BEFORE DELETE ON _lyn_sessions BEGIN SELECT RAISE(ABORT, 'kept'); END");
    const kept = try b.post("impersonation/stop", "{}");
    try T.expect(kept.status >= 500 and kept.at("error") == .string);
    try T.expectEqualStrings("Ada", (try b.read("impersonation")).str("currentUser.name"));
    try b.conn.?.exec("DROP TRIGGER keep");
    try T.expect((try b.done("impersonation/stop", empty)).at("currentUser") == .null);
    try T.expect((try b.read("impersonation")).at("currentUser") == .null);
}

fn nothing(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.text(req.allocator, 200, "");
}

fn passes(_: ?*anyopaque, req: *Request, next: middleware.NextFn, ctx: ?*anyopaque) anyerror!Response {
    return next(ctx, req);
}

test "routes, middlewares and services, as the sources have them" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const source =
        \\const lyn = @import("lyn");
        \\const std = @import("std");
        \\
        \\//lyn:auth admin
        \\pub fn save(allocator: std.mem.Allocator, title: []const u8, note: ?[]const u8) ![]const u8 {
        \\    _ = .{ allocator, note };
        \\    return title;
        \\}
        \\
        \\//lyn:route GET /api/teas
        \\pub fn teas(req: *lyn.Request, limit: i64) ![]const u8 {
        \\    _ = .{ req, limit };
        \\    return "[]";
        \\}
        \\
        \\//lyn:route GET /
        \\pub fn Index() lyn.Node {
        \\    var t = lyn.state("");
        \\    return (<button onClick={() => t = save("a", null)}>{t}</button>);
        \\}
        \\
        \\pub fn Other() lyn.Node { return (<p>saved</p>); }
        \\
    ;
    try b.box.put("ui/pages/index.lynz", source);
    try b.box.put("ui/pages/bad.lynz", "const lyn = @import(\"lyn\");\npub fn Bad() lyn.Node {\n    return (<p>x</b>);\n}\n");
    var scan = try project.ProjectScan.fromSources(T.allocator, "", try project.ProjectConfig.parse(T.allocator, null), &.{.{ .rel = "pages/index.lynz", .content = source }});
    defer scan.deinit();
    b.stu.scan = &scan;
    try b.app.routes.add(.{ .method = "GET", .pattern = "/", .kind = .page, .name = "Index", .source_file = "ui/pages/index.lynz", .handler = nothing, .layouts = &.{ "Layout", "Shop" }, .permission_key = "shop.view" });
    try b.app.routes.add(.{ .method = "GET", .pattern = "/api/teas", .kind = .endpoint, .name = "teas", .source_file = "ui/pages/index.lynz", .handler = nothing, .rate_limit_max = 60 });
    try b.app.routes.addEndpoint("POST", "/hook", "hook", nothing, null);
    const answer = struct {
        fn f(_: ?*anyopaque, a: std.mem.Allocator, _: *Request, _: Value) anyerror!@import("../http/rpc.zig").RpcResult {
            return .{ .ok_json = try a.dupe(u8, "1") };
        }
    }.f;
    try b.app.rpc.register(.{ .name = "save", .handler = answer, .auth_required = true, .auth_ability = "admin", .middlewares = &.{"Audit"}, .service_name = "billing" });
    try b.app.rpc.register(.{ .name = "own", .handler = answer, .params_sig = "n: i64" });
    try b.app.use("Audit", passes, null);

    const r = try b.read("routes");
    try T.expectEqualStrings("[\"Layout\",\"Shop\"]", try std.json.Stringify.valueAlloc(b.a(), r.at("pages.0.layouts"), .{}));
    try T.expectEqualStrings("//lyn:permission shop.view", r.str("pages.0.attributes.0"));
    try T.expect(r.len("endpoints.0.params") == 1 and std.mem.eql(u8, "limit", r.str("endpoints.0.params.0.name")) and r.len("endpoints.1.params") == 0);
    try T.expectEqualStrings("//lyn:ratelimit 60 60", r.str("endpoints.0.attributes.0"));
    try T.expectEqualStrings("save(title: []const u8, note: ?[]const u8) ![]const u8", r.str("serverFunctions.0.signature"));
    try T.expect(r.int("serverFunctions.0.line") == 5 and !r.is("serverFunctions.0.params.0.optional") and r.is("serverFunctions.0.params.1.optional"));
    try T.expectEqualStrings("[\"Index\"]", try std.json.Stringify.valueAlloc(b.a(), r.at("serverFunctions.0.callers"), .{}));
    try T.expectEqualStrings("[\"//lyn:auth admin\",\"//lyn:middleware Audit\",\"//lyn:service billing\"]", try std.json.Stringify.valueAlloc(b.a(), r.at("serverFunctions.0.attributes"), .{}));
    try T.expectEqualStrings("own(n: i64)", r.str("serverFunctions.1.signature"));

    const m = try b.read("middlewares");
    try T.expect(m.len("routes") == 5 and m.is("routes.0.protected") and !m.is("routes.1.protected") and m.is("routes.3.protected"));
    try T.expect(std.mem.indexOf(u8, m.text, "\"Audit\"") != null);

    var split = try split_mod.Split.init(T.allocator, &b.app, "internal-service-key-0123456789abcdef-x");
    defer split.deinit();
    try split.attach(null, "billing=http://127.0.0.1:8081,http://127.0.0.1:8082/;search=http://127.0.0.1:8083");
    b.stu.split = &split;
    const s = try b.read("services");
    try T.expect(s.len("services") == 2 and s.int("services.0.replicas") == 2 and s.int("services.0.retries") == 1);
    try T.expectEqualStrings("http://127.0.0.1:8082/_lyn/rpc", s.str("services.0.urls.1"));
    try T.expectEqualStrings("save", s.str("services.0.prefixes.0"));

    const o = try b.read("overview");
    try T.expect(o.int("pagesCount") == 1 and o.int("endpointsCount") == 2 and o.int("serverFunctionsCount") == 2 and o.int("filesCount") == 2 and o.int("interactiveComponentsCount") == 1);
    const g = try b.read("graph");
    try T.expect(g.len("components") >= 2);
    const d = try b.read("diagnostics");
    try T.expect(d.int("files") == 2 and d.len("problems") > 0 and d.int("problems.0.line") == 3);
    // Every file that was looked at, the worst first, in the project's folder as the other lists have them
    try T.expect(d.len("checked") == 2);
    for ([_][2][]const u8{ .{ "problems.0.file", "ui/pages/bad.lynz" }, .{ "checked.0.file", "ui/pages/bad.lynz" }, .{ "checked.1.file", "ui/pages/index.lynz" } }) |x| try T.expectEqualStrings(x[1], d.str(x[0]));
    b.stu.project_dir = try std.mem.concat(b.a(), u8, &.{ b.box.dir, "/." });
    try T.expectEqualStrings("ui/pages/bad.lynz", (try b.read("diagnostics")).str("checked.0.file"));
    try T.expect(d.int("checked.0.errors") == @as(i64, @intCast(d.len("problems"))) and d.int("checked.0.warnings") == 0 and d.int("checked.1.errors") == 0);
}

test "the last build, and a broken lyn.json" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const path = ".lyn-cache/" ++ studio_mod.compile_file;
    try b.box.put(path, "{\"durationMs\":12.5,\"compiledFiles\":3,\"totalFiles\":3,\"time\":\"10:11:12\",\"timestamp\":1766400000.5}");
    try T.expectEqual(@as(i64, 3), (try b.read("overview")).int("lastCompile.totalFiles"));
    for ([_][]const u8{ "{", "[]", "{\"durationMs\":\"x\"}", "" }) |junk| {
        try b.box.put(path, junk);
        try T.expect((try b.read("overview")).at("lastCompile") == .null);
    }
    // A typo is told by its name, and Studio still opens
    try b.box.put("lyn.json", "{\"pages\": 7, \"navigation\": \"mpa\"}");
    try T.expectEqualStrings("mpa", (try b.read("overview")).str("navigation"));
    const d = try b.read("diagnostics");
    try T.expectEqualStrings("lyn.json", d.str("problems.0.file"));
    try T.expect(std.mem.indexOf(u8, d.str("problems.0.message"), "\"pages\"") != null);
    try T.expect(d.int("files") == 0 and d.len("checked") == 1 and std.mem.eql(u8, "lyn.json", d.str("checked.0.file")) and d.int("checked.0.errors") == 1);
    try b.box.put("lyn.json", "{nope");
    try T.expect((try b.read("diagnostics")).len("problems") == 1);
    try b.refused(422, "nothing was written", "ui/add", "{\"name\":\"Modal\"}");
}

test "components are added once, shared, and installed" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.refused(404, "Unknown UI Kit component", "ui/add", "{\"name\":\"../Modal\"}");
    const add = try b.done("ui/add", .{ .name = "Modal" });
    try T.expectEqualStrings("ui/components/Modal.lynz", add.str("path"));
    try b.box.put("ui/components/Modal.lynz", "const lyn = @import(\"lyn\");\npub fn Modal() lyn.Node { return (<b>mine</b>); }\n");
    try b.refused(409, "already there", "ui/add", "{\"name\":\"Modal\"}");
    const c = try b.read("ui/catalog");
    try T.expectEqualStrings("ui/components/Modal.lynz", c.str("files.0"));
    try T.expect(c.len("catalog") == uikit.BUILTINS.len and std.mem.indexOf(u8, c.text, "\"installed\":true") != null);
    const e = try b.done("ui/export", .{ .file = "/ui/components/Modal.lynz", .author = "Zo\u{eb} \"</script>\"" });
    try T.expectEqualStrings("Zo\u{eb} \"</script>\"", e.str("bundle.author"));
    for ([_]struct { []const u8, u16 }{ .{ "../secret.lynz", 400 }, .{ "ui/components/Nobody.lynz", 404 }, .{ "lyn.json", 404 }, .{ "/etc/passwd", 404 }, .{ "ui/components/Modal.lynz\\u0000", 404 } }) |x| try b.refused(x[1], "", "ui/export", try std.fmt.allocPrint(b.a(), "{{\"file\":\"{s}\"}}", .{x[0]}));
    const text = try std.json.Stringify.valueAlloc(b.a(), e.at("bundle"), .{});
    const again = try std.json.Stringify.valueAlloc(b.a(), .{ .bundle = text }, .{});
    try b.refused(409, "already there", "ui/install", again);
    try std.Io.Dir.cwd().deleteFile(T.io, try std.fs.path.join(b.a(), &.{ b.box.dir, "ui/components/Modal.lynz" }));
    _ = try b.done("ui/install", .{ .bundle = text });
    _ = try b.done("ui/add", .{ .name = "Modal", .force = true });
    try b.refused(422, "isn't JSON", "ui/install", "{\"bundle\":\"nope\"}");
    // A file that links to one outside of the project isn't shared
    if (@import("builtin").os.tag != .windows) {
        try b.box.tmp.dir.symLink(T.io, "/etc/hosts", "ui/components/Out.lynz", .{});
        try T.expect((try b.post("ui/export", "{\"file\":\"ui/components/Out.lynz\"}")).status == 404);
    }
}

test "a project whose files end in .lzig" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try T.expectEqualStrings(".lynz", (try b.read("overview")).str("framework.fileExt"));
    try b.box.put("lyn.json", "{\"extension\":\"lzig\",\"database\":\"app.sqlite\"}");
    try T.expectEqualStrings(".lzig", (try b.read("overview")).str("framework.fileExt"));
    try T.expectEqualStrings("ui/components/Modal.lzig", (try b.done("ui/add", .{ .name = "Modal" })).str("path"));
    // The one that is there stays the one, whatever the project calls its new files
    try b.box.put("ui/components/Pagination.lynz", "const lyn = @import(\"lyn\");\npub fn Pagination() lyn.Node { return (<b>mine</b>); }\n");
    try b.refused(409, "Pagination.lynz is already there", "ui/add", "{\"name\":\"Pagination\"}");
    try T.expectEqualStrings("ui/components/Pagination.lynz", (try b.done("ui/add", .{ .name = "Pagination", .force = true })).str("path"));
    const c = try b.read("ui/catalog");
    try T.expectEqual(@as(usize, 2), std.mem.count(u8, c.text, "\"installed\":true"));
    try T.expectEqual(@as(usize, 2), c.len("files"));
    const e = try b.done("ui/export", .{ .file = "ui/components/Modal.lzig" });
    try T.expectEqualStrings("Modal", e.str("bundle.name"));
    try b.refused(404, "", "ui/export", "{\"file\":\"ui/components/Modal.lynz\"}");
    if (db_mod.sqlite_enabled) try T.expectEqualStrings("ui/pages/notes.lzig", (try b.done("ui/crud", .{ .model = "note" })).str("path"));
    var hub: remote_mod.FakeGitHub = .{ .pages = &shop };
    hub.attach(&b.stu.remote);
    const card = try b.done("ui/remote/install", .{ .file = "Card.lynz", .commit = sha });
    try T.expectEqualStrings("ui/components/Card.lzig", card.str("path"));
    try T.expectEqual(@as(usize, 0), (try b.read("diagnostics")).len("problems"));
}

test "pages for tables" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    try b.open("CREATE TABLE person (id INTEGER PRIMARY KEY, name TEXT)");
    try b.box.put("lyn.json", "{\"pages\":\"ui/site\",\"database\":\"app.sqlite\",\"migrations\":\"db/changes\"}");
    const c = try b.done("ui/crud", .{ .model = "People", .auth = true, .virtual = true });
    try T.expectEqualStrings("person", c.str("table"));
    try T.expectEqualStrings("ui/site/person.lynz", c.str("path"));
    try T.expectEqualStrings("VirtualList", c.str("mode"));
    const n = try b.done("ui/crud", .{ .model = "note", .fields = "title:string, body:text:nullable" });
    try T.expectEqualStrings("/notes", n.str("route"));
    try T.expectEqualStrings("Table", n.str("mode"));
    try T.expectEqual(@as(usize, 1), (try b.read("migrations")).len("migrations"));
    try T.expectEqual(@as(usize, 1), (try b.done("migrations/run", empty)).len("applied"));
    try b.refused(409, "already there", "ui/crud", "{\"model\":\"note\"}");
    try b.refused(422, "is there already", "ui/crud", "{\"model\":\"note\",\"fields\":\"x\",\"force\":true}");
    try T.expect((try b.read("diagnostics")).len("problems") == 0);
}

test "a project folder that can't be written" {
    if (@import("builtin").os.tag == .windows or std.posix.system.getuid() == 0) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.box.put("ui/pages/x.lynz", "const lyn = @import(\"lyn\");\npub fn X() lyn.Node { return (<p>x</p>); }\n");
    const dir = try b.a().dupeSentinel(u8, b.box.dir, 0);
    const ui = try std.fmt.allocPrintSentinel(b.a(), "{s}/ui", .{b.box.dir}, 0);
    for ([_][:0]const u8{ dir, ui }) |d| try T.expectEqual(@as(c_int, 0), @as(c_int, @intCast(std.posix.system.chmod(d, 0o555))));
    defer for ([_][:0]const u8{ dir, ui }) |d| {
        _ = std.posix.system.chmod(d, 0o755);
    };
    try b.refused(500, "can't be written", "ui/add", "{\"name\":\"Modal\"}");
    if (db_mod.sqlite_enabled) try b.refused(500, "can't be written", "ui/crud", "{\"model\":\"note\"}");
    _ = try b.read("overview");
    _ = try b.read("ui/catalog");
}

const sha = remote_mod.test_sha;
const shop = [_]remote_mod.FakeGitHub.Page{
    .{ "/commits/main", 200, "{\"sha\":\"" ++ sha ++ "\"}" },
    .{ "/registry.json", 200, "{\"components\":[{\"name\":\"Card\",\"file\":\"Card.lynz\",\"demo\":\"Demo.lynz\",\"category\":\"Cards\",\"website\":\"javascript:alert(1)\"}]}" },
    .{ sha ++ "/Card.lynz", 200, "const lyn = @import(\"lyn\");\npub fn Card(title: []const u8) lyn.Node { return (<b>{title}</b>); }\n" },
    .{ sha ++ "/Demo.lynz", 200, "const lyn = @import(\"lyn\");\npub fn Demo() lyn.Node { return (<Card title=\"a\" />); }\n" },
    .{ sha ++ "/Other.lynz", 200, "const lyn = @import(\"lyn\");\npub fn Other() lyn.Node { return (<b>x</b>); }\n" },
};

test "components of a repository" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var hub: remote_mod.FakeGitHub = .{ .pages = &shop };
    hub.attach(&b.stu.remote);
    const l = try b.read("ui/remote");
    try T.expectEqualStrings(pages.default_repo, l.str("repo"));
    try T.expect(l.at("items.0.website") == .null and !l.is("items.0.installed"));
    try T.expect((try b.read("ui/remote")).is("cached") and !(try b.read("ui/remote?refresh=1")).is("cached"));
    try T.expectEqual(@as(u16, 400), (try b.get("ui/remote/preview")).status);
    const p = try b.read("ui/remote/preview?file=Card.lynz");
    try T.expectEqualStrings(sha, p.str("commit"));
    const i = try b.done("ui/remote/install", .{ .file = "Card.lynz", .commit = sha });
    try T.expectEqualStrings(p.str("sha256"), i.str("sha256"));
    try T.expect((try b.read("ui/remote")).is("items.0.installed"));
    try b.refused(409, "already there", "ui/remote/install", "{\"file\":\"Card.lynz\"}");
    const Site = struct { []const u8, u16, []const u8 };
    for ([_]Site{ .{ "ui/remote/demo", 400, "Both file and demo" }, .{ "ui/remote/demo?file=Card.lynz", 400, "Both file and demo" }, .{ "ui/remote/demo?file=Card.lynz&demo=Other.lynz", 500, "no component Demo" }, .{ "ui/remote/demo?file=Card.lynz&demo=Demo.lynz", 500, "lynz serve" } }) |c| {
        const got = try b.send("GET", c[0], &.{.{ "Sec-Fetch-Site", "same-origin" }}, "");
        errdefer std.debug.print("{s}: {d} {s}\n", .{ c[0], got.status, got.text });
        try T.expectEqual(c[1], got.status);
        try T.expect(std.mem.indexOf(u8, got.text, c[2]) != null and std.mem.startsWith(u8, got.header("Content-Type"), "text/plain"));
        for (@import("demo.zig").headers) |h| try T.expectEqualStrings(h[1], got.header(h[0]));
    }
    // GitHub is away, has had enough, or says something else
    for ([_]struct { u16, []const u8, u16 }{ .{ 0, "", 502 }, .{ 403, "", 502 }, .{ 200, "<html>", 502 }, .{ 500, "", 502 } }) |c| {
        var other: remote_mod.FakeGitHub = .{ .pages = &.{.{ "/commits/other", c[0], c[1] }} };
        other.attach(&b.stu.remote);
        const got = try b.get("ui/remote?branch=other");
        try T.expectEqual(c[2], got.status);
        try T.expect(got.at("error") == .string);
    }
}

test "the development error page shows text, whatever it is" {
    const page = try studio_mod.renderDevErrorPage(T.allocator, "ParseError", "ui/<x>.lynz", 3, "<script>alert(1)</script> at redis://ada:hunter2@cache.example");
    defer T.allocator.free(page);
    for ([_][]const u8{ "<script>alert", "<x>", "hunter2" }) |no| try T.expect(std.mem.indexOf(u8, page, no) == null);
    for ([_][]const u8{ "ParseError", "ui/&lt;x&gt;.lynz:3", "&lt;script&gt;alert(1)", "cache.example" }) |yes| try T.expect(std.mem.indexOf(u8, page, yes) != null);
}
