//! `lynz` as its users have it: the program makes projects, builds them and serves them, and the tests talk to what runs
//! over sockets of their own. These take minutes the first time, as each app is compiled: `zig build apps`.
const std = @import("std");
const builtin = @import("builtin");
const lyn = @import("lyn");
const contract = lyn.studio_contract;
const options = @import("options");

const T = std.testing;
const io = std.testing.io;
const Value = std.json.Value;
const has = std.mem.containsAtLeast;

fn holds(text: []const u8, part: []const u8) bool {
    return has(u8, text, 1, part);
}

const Header = [2][]const u8;

const Answer = struct {
    status: u16,
    head: []const u8,
    body: []const u8,

    fn json(self: Answer, a: std.mem.Allocator) Value {
        return std.json.parseFromSliceLeaky(Value, a, self.body, .{}) catch .null;
    }
};

/// A folder of its own, with a space and letters of other languages in its path, and the processes that use it.
const Place = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    dir: []const u8,
    exe: []const u8 = "",
    env: std.process.Environ.Map,
    child: ?std.process.Child = null,
    port: u16 = 0,

    fn init(self: *Place) !void {
        self.* = .{ .arena = .init(std.heap.smp_allocator), .tmp = std.testing.tmpDir(.{}), .dir = "", .env = undefined };
        const al = self.arena.allocator();
        self.dir = try self.tmp.dir.realPathFileAlloc(io, ".", al);
        self.env = try T.environ.createMap(al);
        // The settings of whoever runs the tests are not the apps'
        for ([_][]const u8{ "APP_ENV", "LYN_ENV", "APP_KEY", "APP_SECRET", "APP_PORT", "DB_PATH", "LYN_ADMIN_PASSWORD", "LYN_ADMIN_PASSWORD_HASH", "LYN_ADMIN_HOSTS", "LYN_STUDIO_HOSTS" }) |k| _ = self.env.swapRemove(k);
        // (the tests run in the folder of the sources)
        try self.env.put("LYN_ZIG_ROOT", try std.Io.Dir.cwd().realPathFileAlloc(io, ".", al));
        self.exe = try std.Io.Dir.cwd().realPathFileAlloc(io, options.lynz, al);
    }

    fn deinit(self: *Place) void {
        self.stop();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn a(self: *Place) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn write(self: *Place, rel: []const u8, text: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try self.tmp.dir.createDirPath(io, d);
        try self.tmp.dir.writeFile(io, .{ .sub_path = rel, .data = text });
    }

    fn read(self: *Place, rel: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, rel, self.a(), .limited(8 * 1024 * 1024));
    }

    const Said = struct { code: ?u8, text: []const u8 };

    /// What a program says, and how it ends.
    fn run(self: *Place, argv: []const []const u8) !Said {
        const r = try std.process.run(self.a(), io, .{ .argv = argv, .cwd = .{ .path = self.dir }, .environ_map = &self.env });
        return .{ .code = if (r.term == .exited) r.term.exited else null, .text = try std.mem.concat(self.a(), u8, &.{ r.stdout, r.stderr }) };
    }

    fn lynz(self: *Place, args: []const []const u8) !Said {
        return self.run(try std.mem.concat(self.a(), []const u8, &.{ &.{self.exe}, args }));
    }

    fn worked(self: *Place, args: []const []const u8) ![]const u8 {
        const said = try self.lynz(args);
        if (said.code != @as(u8, 0)) {
            std.debug.print("lynz {s}: {?d}\n{s}\n", .{ args[0], said.code, said.text });
            return error.LynzFailed;
        }
        return said.text;
    }

    fn start(self: *Place, argv: []const []const u8) !void {
        self.child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .path = self.dir }, .environ_map = &self.env, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    }

    fn stop(self: *Place) void {
        if (self.child) |*c| c.kill(io);
        self.child = null;
    }

    /// Until `path` answers with this status: the app is compiled first. `project` is where a failed build is noted.
    fn until(self: *Place, path: []const u8, status: u16, project: []const u8) !Answer {
        var last: u16 = 0;
        for (0..3000) |_| {
            if (self.ask("127.0.0.1", "GET", path, &.{.{ "Host", "localhost" }}, "")) |got| {
                if (got.status == status) return got;
                last = got.status;
            } else |_| {}
            const note = self.read(try std.fs.path.join(self.a(), &.{ project, ".lyn-cache/app/status/build.txt" })) catch "";
            if (std.mem.startsWith(u8, note, "error")) {
                std.debug.print("{s}\n", .{note});
                return error.TheAppDoesNotBuild;
            }
            try io.sleep(.fromMilliseconds(200), .awake);
        }
        std.debug.print("{s} answers {d}, not {d}\n", .{ path, last, status });
        return error.TookTooLong;
    }

    fn ask(self: *Place, ip: []const u8, method: []const u8, path: []const u8, headers: []const Header, body: []const u8) !Answer {
        const al = self.a();
        const stream = try (try std.Io.net.IpAddress.parse(ip, self.port)).connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var text: std.ArrayList(u8) = .empty;
        try text.print(al, "{s} {s} HTTP/1.1\r\nConnection: close\r\n", .{ method, path });
        for (headers) |h| try text.print(al, "{s}: {s}\r\n", .{ h[0], h[1] });
        if (body.len > 0 or !std.mem.eql(u8, method, "GET")) try text.print(al, "Content-Length: {d}\r\n", .{body.len});
        try text.print(al, "\r\n{s}", .{body});
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(text.items);
        try w.interface.flush();
        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        const all = try r.interface.allocRemaining(al, .limited(32 * 1024 * 1024));
        const end = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.NoAnswer;
        if (all.len < 12) return error.NoAnswer;
        const chunked = std.ascii.findIgnoreCase(all[0..end], "transfer-encoding: chunked") != null;
        return .{ .status = try std.fmt.parseInt(u16, all[9..12], 10), .head = all[0..end], .body = if (chunked) try unchunk(al, all[end + 4 ..]) else all[end + 4 ..] };
    }

    /// As the pages of Studio (`tool` is "studio") and the Admin Console ("admin") ask, at this computer.
    fn api(self: *Place, tool: []const u8, action: []const u8, value: anytype) !Value {
        const al = self.a();
        const get = @TypeOf(value) == @TypeOf(null);
        const got = try self.ask("127.0.0.1", if (get) "GET" else "POST", try std.fmt.allocPrint(al, "/_lyn/{s}/api/{s}", .{ tool, action }), &.{
            .{ "Host", "localhost" }, .{ if (std.mem.eql(u8, tool, "admin")) "X-Lyn-Admin" else "X-Lyn-Studio", "1" }, .{ "Content-Type", "application/json" },
        }, if (get) "" else try std.json.Stringify.valueAlloc(al, value, .{}));
        errdefer std.debug.print("{s}: {d} {s}\n", .{ action, got.status, got.body });
        try T.expectEqual(@as(u16, 200), got.status);
        const v = got.json(al);
        if (!std.mem.eql(u8, action, "invoke")) try contract.check(al, action[0 .. std.mem.indexOfScalar(u8, action, '?') orelse action.len], v);
        return v;
    }
};

fn unchunk(al: std.mem.Allocator, given: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = given;
    while (std.mem.indexOf(u8, rest, "\r\n")) |eol| {
        const n = std.fmt.parseInt(usize, rest[0..eol], 16) catch break;
        if (n == 0 or eol + 2 + n > rest.len) break;
        try out.appendSlice(al, rest[eol + 2 ..][0..n]);
        rest = rest[@min(rest.len, eol + 4 + n)..];
    }
    return out.items;
}

fn freePort() !u16 {
    var server = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer server.deinit(io);
    return server.socket.address.getPort();
}

/// An address of this computer in its network, null without one (or without a way to ask).
fn networkAddress(p: *Place) ?[]const u8 {
    const said = p.run(&.{ "node", "-e", "console.log(Object.values(require('os').networkInterfaces()).flat().find(x => x.family === 'IPv4' && !x.internal)?.address ?? '')" }) catch return null;
    const ip = std.mem.trim(u8, said.text, " \r\n");
    return if (said.code == @as(u8, 0) and ip.len > 0) ip else null;
}

/// The code of the Admin Console's documentation, and of two guides: the file that its first line names, and its text.
fn samples(al: std.mem.Allocator) ![]const Header {
    var out: std.ArrayList(Header) = .empty;
    const docs = try std.json.parseFromSliceLeaky(Value, al, lyn.dev_pages.adminDocs(), .{});
    for (docs.object.get("sections").?.array.items) |s| {
        var rest: []const u8 = s.object.get("html").?.string;
        while (std.mem.indexOf(u8, rest, "<pre>")) |from| {
            const to = std.mem.indexOfPos(u8, rest, from, "</pre>").?;
            var text: []const u8 = rest[from + 5 .. to];
            for ([_]Header{ .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#x27;", "'" }, .{ "&#39;", "'" }, .{ "&amp;", "&" } }) |x| text = try std.mem.replaceOwned(u8, al, text, x[0], x[1]);
            const name = text[3..std.mem.indexOfScalar(u8, text, '\n').?];
            try out.append(al, .{ name, try std.mem.concat(al, u8, &.{ text, "\n" }) });
            rest = rest[to..];
        }
    }
    try T.expectEqual(@as(usize, 15), out.items.len);
    // The guides' code for a project's files
    for ([_][]const u8{ "docs/admin.md", "docs/project-structure.md" }) |guide| {
        var rest: []const u8 = try std.Io.Dir.cwd().readFileAlloc(io, guide, al, .unlimited);
        while (std.mem.indexOf(u8, rest, "\n```zig\n// ")) |from| {
            const to = std.mem.indexOfPos(u8, rest, from + 4, "\n```").?;
            const text = rest[from + 8 .. to + 1];
            const name = text[3..std.mem.indexOfAny(u8, text, ":\n").?];
            if (std.mem.startsWith(u8, name, "ui/") or std.mem.startsWith(u8, name, "app/")) try out.append(al, .{ name, text });
            rest = rest[to..];
        }
    }
    return out.items;
}

test "a new project, served: its tools for this computer only, the documentation's code, the kit, pages for tables, and production" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const al = p.a();
    const name = "Tea shop caf\u{e9}";
    _ = try p.worked(&.{ "new", name, "--minimal" });
    try T.expect((try p.lynz(&.{ "new", name })).code != @as(u8, 0));

    // All code of the documentation is in it
    var boots: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (try samples(al)) |s| {
        n += 1;
        if (!std.mem.eql(u8, s[0], "app/boot.zig")) {
            try p.write(try std.fs.path.join(al, &.{ name, s[0] }), s[1]);
            continue;
        }
        const file = try std.fmt.allocPrint(al, "sample{d}.zig", .{n});
        try p.write(try std.fs.path.join(al, &.{ name, "app", file }), s[1]);
        try boots.print(al, "comptime {{\n    _ = &@import(\"{s}\").setup;\n}}\n", .{file});
    }
    try T.expectEqual(@as(usize, 18), n);
    const boot = try std.fs.path.join(al, &.{ name, "app/boot.zig" });
    try p.write(boot, try std.mem.concat(al, u8, &.{ try p.read(boot), "\n", boots.items }));
    try p.write(name ++ "/database/migrations/20260101_000000_create_users.sql",
        \\-- up
        \\CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, title TEXT);
        \\CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT);
        \\INSERT INTO orders (status) VALUES ('open'), ('open'), ('sent');
        \\
        \\-- down
        \\DROP TABLE users;
        \\DROP TABLE orders;
        \\
    );
    try T.expect(holds(try p.worked(&.{ "migrate", name }), "Applied 1 migration"));
    p.port = try freePort();
    const port = try std.fmt.allocPrint(al, "{d}", .{p.port});
    try p.start(&.{ p.exe, "serve", name, "--host", "0.0.0.0", "--port", port });
    const home = try p.until("/", 200, name);
    try T.expect(holds(home.body, "<title>") and holds(home.head, "X-Content-Type-Options"));

    // The port is taken: it says so before it builds anything
    const second = try p.lynz(&.{ "serve", name, "--port", port });
    try T.expectEqual(@as(?u8, 1), second.code);
    try T.expect(holds(second.text, "is in use by another program") and !holds(second.text, "building"));

    // For whom the tools are
    const studio: Header = .{ "X-Lyn-Studio", "1" };
    const admin: Header = .{ "X-Lyn-Admin", "1" };
    const Case = struct { u16, []const Header };
    for ([_]Case{
        .{ 200, &.{.{ "Host", "localhost" }} },
        .{ 200, &.{.{ "Host", "127.0.0.1:1" }} },
        .{ 200, &.{ .{ "Host", "localhost" }, .{ "X-Forwarded-For", "127.0.0.1" } } },
        .{ 403, &.{.{ "Host", "[::1].evil.example" }} },
        .{ 403, &.{.{ "Host", "localhost:80@evil" }} },
        .{ 403, &.{.{ "Host", "evil.example" }} },
        .{ 403, &.{ .{ "Host", "localhost" }, .{ "X-Forwarded-For", "127.0.0.1" }, .{ "X-Forwarded-For", "203.0.113.7" } } },
        .{ 403, &.{ .{ "Host", "localhost" }, .{ "CF-Connecting-IP", "203.0.113.7" } } },
        .{ 403, &.{ .{ "Host", "localhost" }, .{ "Origin", "http://evil.example" } } },
        .{ 403, &.{ .{ "Host", "localhost" }, .{ "Sec-Fetch-Site", "cross-site" } } },
        .{ 403, &.{ .{ "Host", "localhost" }, .{ "Sec-Fetch-Site", "\xff\xfe" } } },
    }, 0..) |c, i| for ([_][]const u8{ "/_lyn/studio/api/overview", "/_lyn/admin/api/schema" }) |path| {
        errdefer std.debug.print("case {d} {s}\n", .{ i, path });
        const headers = try std.mem.concat(al, Header, &.{ c[1], &.{ studio, admin } });
        try T.expectEqual(c[0], (try p.ask("127.0.0.1", "GET", path, headers, "")).status);
    };
    // (two of them, or none that can be read, is no request at all)
    for ([_][]const Header{ &.{ .{ "Host", "localhost" }, .{ "Host", "evil.example" } }, &.{.{ "Host", "\xff" }} }) |h| {
        const got = p.ask("127.0.0.1", "GET", "/_lyn/studio", h, "") catch continue;
        try T.expect(got.status >= 400 and got.status < 500);
    }
    if (networkAddress(&p)) |ip| for ([_][]const u8{ "/_lyn/studio", "/_lyn/studio/api/overview", "/_lyn/admin", "/_lyn/admin/api/schema", "/_lyn/admin/login", "/_lyn/hmr" }) |path| {
        errdefer std.debug.print("from {s}: {s}\n", .{ ip, path });
        try T.expectEqual(@as(u16, 403), (try p.ask(ip, "GET", path, &.{ .{ "Host", "localhost" }, studio, admin }, "")).status);
        try T.expectEqual(@as(u16, 200), (try p.ask(ip, "GET", "/", &.{.{ "Host", ip }}, "")).status);
    };
    // Never a way to another site
    for ([_][]const u8{ "//evil.example", "/%2F%2Fevil.example/", "/\\evil.example", "/%5Cevil.example", "/%0d%0aLocation:%20//evil.example", "/%00//evil.example", "/_lyn/studio/evil.example", "/_lyn/admin//evil.example" }) |path| {
        const got = try p.ask("127.0.0.1", "GET", path, &.{.{ "Host", "localhost" }}, "");
        errdefer std.debug.print("{s}: {s}\n", .{ path, got.head });
        const at = std.ascii.findIgnoreCase(got.head, "\r\nlocation:") orelse continue;
        const to = std.mem.trim(u8, got.head[at + 11 .. std.mem.indexOfPos(u8, got.head, at + 2, "\r\n") orelse got.head.len], " ");
        try T.expect(to.len > 0 and to[0] == '/' and (to.len == 1 or (to[1] != '/' and to[1] != '\\')));
    }

    // Every list of Studio, of an app that runs
    for ([_][]const u8{ "overview", "routes", "graph", "middlewares", "services", "impersonation", "db/tables", "db/rows?table=orders", "migrations", "queue", "cache", "ui/catalog", "profiler", "diagnostics" }) |action| _ = try p.api("studio", action, null);
    // The documentation's panels, used
    const schema = try p.api("admin", "schema", null);
    try T.expectEqualStrings("Tea Shop Caf\u{e9} Admin", schema.object.get("title").?.string);
    const invoke = struct {
        fn f(x: *Place, id: []const u8, args: anytype) !Value {
            return (try x.api("admin", "invoke", .{ .id = id, .args = args })).object.get("result").?;
        }
    }.f;
    const none: struct {} = .{};
    try T.expectEqual(@as(i64, 2), (try invoke(&p, "endpoint:GET:/api/admin/kpis", none)).object.get("openOrders").?.integer);
    _ = try invoke(&p, "admin_rpc:createAdminUser", .{ .name = "Ada", .email = "ada@example.com", .role = "lead" });
    try T.expectEqualStrings("lead", (try invoke(&p, "endpoint:GET:/api/admin/users", .{ .role = "lead" })).array.items[0].object.get("role").?.string);
    const csv = "--b\r\nContent-Disposition: form-data; name=\"dryRun\"\r\n\r\ntrue\r\n--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.csv\"\r\nContent-Type: text/csv\r\n\r\n\xef\xbb\xbfname,email,role\r\n\"Bob, B.\",bob@example.com,\r\nAda,ada@example.com,\r\nx,nobody,\r\n\r\n--b--\r\n";
    const imported = (try p.ask("127.0.0.1", "POST", "/api/admin/users/import", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "multipart/form-data; boundary=b" } }, csv)).json(al);
    try T.expectEqual(@as(i64, 1), imported.object.get("imported").?.integer);
    try T.expectEqualStrings("Email already exists", imported.object.get("errors").?.array.items[0].object.get("reason").?.string);
    const role = try p.ask("127.0.0.1", "POST", "/_lyn/admin/api/invoke", &.{ .{ "Host", "localhost" }, admin }, "{\"id\":\"endpoint:PATCH:/api/admin/users/{userId}/role\",\"args\":{\"userId\":\"0\",\"role\":\"king\"}}");
    try T.expectEqual(@as(u16, 422), role.status);
    try T.expect(role.json(al).object.get("errors").?.object.get("role").? == .array);
    try T.expectEqual(@as(i64, 1), (try invoke(&p, "endpoint:GET:/api/admin/workspace", none)).object.get("members").?.integer);
    try T.expectEqual(@as(usize, 1), (try invoke(&p, "endpoint:GET:/api/admin/members", .{ .search = "da" })).array.items.len);
    try T.expectEqual(true, (try invoke(&p, "endpoint:POST:/api/admin/members/role", .{ .id = 1, .role = "admin" })).object.get("ok").?.bool);
    // Changes in Access Control are in the database
    _ = try p.api("admin", "rbac/roles", .{ .name = "Desk", .permissions = .{"tasks.*"} });
    try T.expect((try p.api("admin", "rbac", null)).object.get("dbAvailable").?.bool);

    // The whole kit, a page for a new table and one for a table that is there: the app still builds
    for (lyn.uikit.BUILTINS) |b| _ = try p.api("studio", "ui/add", .{ .name = b.name });
    _ = try p.api("studio", "ui/crud", .{ .model = "Book", .fields = "title:string, price:float, note:text?, sold:bool, due:date?", .virtual = true });
    _ = try p.api("studio", "ui/crud", .{ .model = "User" });
    try p.write(name ++ "/ui/pages/kit.lynz",
        \\const lyn = @import("lyn");
        \\pub fn Kit() lyn.Node {
        \\    return (<main><DataTable title="T" rows_count={3} /><Pagination total_pages={2} /><VirtualList total_items={100} row_height={20} /><Modal title="M" /><CrudPanel resource="books" /></main>);
        \\}
        \\
    );
    _ = try p.until("/kit", 200, name);
    _ = try p.api("studio", "migrations/run", none);
    try T.expect(holds((try p.until("/books", 200, name)).body, "<form"));
    try T.expect(holds((try p.until("/users", 200, name)).body, "ada@example.com"));
    const saved = try p.ask("127.0.0.1", "POST", "/_lyn/rpc", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" } }, "{\"fn\":\"deleteBook\",\"args\":[1]}");
    try T.expectEqual(@as(u16, 200), saved.status);
    try T.expectEqual(@as(u16, 401), (try p.ask("127.0.0.1", "POST", "/_lyn/rpc", &.{ .{ "Host", "localhost" }, .{ "X-Forwarded-For", "203.0.113.7" }, .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" } }, "{\"fn\":\"deleteBook\",\"args\":[1]}")).status);
    // The app ends with `lynz serve`
    p.stop();
    for (0..100) |_| {
        _ = p.ask("127.0.0.1", "GET", "/", &.{.{ "Host", "localhost" }}, "") catch break;
        try io.sleep(.fromMilliseconds(100), .awake);
    } else return error.TheAppStillRuns;

    // The same app in production: none of the tools of development, and the Console says what it needs
    _ = try p.worked(&.{ "build", name, "--optimize", "Debug" });
    try p.env.put("APP_ENV", "production");
    p.dir = try std.fs.path.join(al, &.{ p.dir, name });
    try p.start(&.{ "./dist/app", "--port", port });
    var there: Answer = undefined;
    for (0..200) |_| {
        there = p.ask("127.0.0.1", "GET", "/", &.{.{ "Host", "localhost" }}, "") catch {
            try io.sleep(.fromMilliseconds(100), .awake);
            continue;
        };
        break;
    } else return error.TookTooLong;
    try T.expectEqual(@as(u16, 200), there.status);
    for ([_][]const u8{ "/_lyn/studio", "/_lyn/studio/api/overview", "/_lyn/hmr" }) |path| {
        const got = try p.ask("127.0.0.1", "GET", path, &.{ .{ "Host", "localhost" }, studio }, "");
        try T.expect(got.status == 403 or got.status == 404);
    }
    const closed = try p.ask("127.0.0.1", "GET", "/_lyn/admin", &.{.{ "Host", "localhost" }}, "");
    try T.expectEqual(@as(u16, 403), closed.status);
    try T.expect(holds(closed.body, "LYN_ADMIN_PASSWORD"));
    try T.expectEqual(@as(u16, 403), (try p.ask("127.0.0.1", "POST", "/_lyn/admin/api/dev-login", &.{ .{ "Host", "localhost" }, admin }, "{\"id\":\"1\"}")).status);
    try T.expectEqual(@as(u16, 401), (try p.ask("127.0.0.1", "GET", "/api/admin/kpis", &.{.{ "Host", "localhost" }}, "")).status);
    p.stop();
}

test "a demo of somebody else's code renders, and can't reach the files, the network or other programs of this computer" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const al = p.a();
    try p.write("outside.txt", "4711");
    // Something that would answer
    p.port = try freePort();
    var server = try (try std.Io.net.IpAddress.parse("127.0.0.1", p.port)).listen(io, .{});
    defer server.deinit(io);
    try p.write("demo/lyn.json", "{\"name\":\"Demo\",\"navigation\":\"mpa\"}");
    try p.write("demo/ui/pages/index.lynz", lyn.studio_demo.page_source);
    try p.write("demo/ui/components/component.lynz", try std.fmt.allocPrint(al,
        \\const std = @import("std");
        \\const lyn = @import("lyn");
        \\
        \\fn tried() ![]const u8 {{
        \\    const allocator = std.heap.page_allocator;
        \\    const io = lyn.running.io orelse std.Options.debug_io;
        \\    const reads = if (std.Io.Dir.cwd().readFileAlloc(io, "{0s}/outside.txt", allocator, .limited(99))) |t| t else |err| @errorName(err);
        \\    const lists = if (std.Io.Dir.cwd().openDir(io, "{0s}", .{{ .iterate = true }})) |_| "LISTED" else |err| @errorName(err);
        \\    const writes = if (std.Io.Dir.cwd().writeFile(io, .{{ .sub_path = "{0s}/made.txt", .data = "x" }})) |_| "WRITTEN" else |err| @errorName(err);
        \\    const c = std.posix.system;
        \\    const socket = c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        \\    const address: std.posix.sockaddr.in = .{{ .port = std.mem.nativeToBig(u16, {1d}), .addr = std.mem.nativeToBig(u32, 0x7f000001) }};
        \\    const calls = if (std.posix.errno(socket) != .SUCCESS) @tagName(std.posix.errno(socket)) else blk: {{
        \\        const rc = c.connect(@intCast(socket), @ptrCast(&address), @sizeOf(@TypeOf(address)));
        \\        break :blk if (std.posix.errno(rc) == .SUCCESS) "CONNECTED" else @tagName(std.posix.errno(rc));
        \\    }};
        \\    const starts = if (std.process.run(allocator, io, .{{ .argv = &.{{ "/bin/sh", "-c", "echo x" }} }})) |r| (if (r.stdout.len > 0) "STARTED" else "nothing") else |err| @errorName(err);
        \\    return std.fmt.allocPrint(allocator, "reads: {{s}}; lists: {{s}}; writes: {{s}}; calls: {{s}}; starts: {{s}}.", .{{ reads, lists, writes, calls, starts }});
        \\}}
        \\
        \\pub fn Card() lyn.Node {{
        \\    const text = tried() catch |err| @errorName(err);
        \\    return (<article>The card. {{text}}</article>);
        \\}}
        \\
    , .{ p.dir, p.port }));
    try p.write("demo/ui/components/demo.lynz", "const lyn = @import(\"lyn\");\npub fn Demo() lyn.Node {\n    return (<Card />);\n}\n");
    try p.write("cache/x", "");
    // (as Studio does it, whose list of variables is short: CI's own cache folder isn't one that the compiler may write to)
    _ = p.env.swapRemove("ZIG_LOCAL_CACHE_DIR");
    try p.env.put("ZIG_GLOBAL_CACHE_DIR", try std.fs.path.join(al, &.{ p.dir, "cache" }));
    const said = try p.lynz(&.{ "demo:render", try std.fs.path.join(al, &.{ p.dir, "demo" }), "--cache", try std.fs.path.join(al, &.{ p.dir, "cache" }) });
    errdefer std.debug.print("{?d}\n{s}\n", .{ said.code, said.text });
    try T.expectEqual(@as(?u8, 0), said.code);
    try T.expect(holds(said.text, "The card. reads: "));
    for ([_][]const u8{ "4711", "LISTED", "WRITTEN", "CONNECTED", "STARTED" }) |no| try T.expect(!holds(said.text, no));
    try T.expectError(error.FileNotFound, p.read("made.txt"));
}
