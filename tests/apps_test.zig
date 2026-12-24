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

pub fn holds(text: []const u8, part: []const u8) bool {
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
pub const Place = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    dir: []const u8,
    exe: []const u8 = "",
    env: std.process.Environ.Map,
    child: ?std.process.Child = null,
    port: u16 = 0,

    pub fn init(self: *Place) !void {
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

    pub fn deinit(self: *Place) void {
        self.stop();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    pub fn a(self: *Place) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn write(self: *Place, rel: []const u8, text: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try self.tmp.dir.createDirPath(io, d);
        try self.tmp.dir.writeFile(io, .{ .sub_path = rel, .data = text });
    }

    pub fn read(self: *Place, rel: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, rel, self.a(), .limited(8 * 1024 * 1024));
    }

    pub const Said = struct { code: ?u8, text: []const u8 };

    /// What a program says, and how it ends.
    pub fn run(self: *Place, argv: []const []const u8) !Said {
        const r = try std.process.run(self.a(), io, .{ .argv = argv, .cwd = .{ .path = self.dir }, .environ_map = &self.env });
        return .{ .code = if (r.term == .exited) r.term.exited else null, .text = try std.mem.concat(self.a(), u8, &.{ r.stdout, r.stderr }) };
    }

    pub fn lynz(self: *Place, args: []const []const u8) !Said {
        return self.run(try std.mem.concat(self.a(), []const u8, &.{ &.{self.exe}, args }));
    }

    pub fn worked(self: *Place, args: []const []const u8) ![]const u8 {
        const said = try self.lynz(args);
        if (said.code != @as(u8, 0)) {
            std.debug.print("lynz {s}: {?d}\n{s}\n", .{ args[0], said.code, said.text });
            return error.LynzFailed;
        }
        return said.text;
    }

    pub fn start(self: *Place, argv: []const []const u8) !void {
        self.child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .path = self.dir }, .environ_map = &self.env, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    }

    pub fn stop(self: *Place) void {
        if (self.child) |*c| c.kill(io);
        self.child = null;
    }

    /// Until `path` answers with this status: the app is compiled first. `project` is where a failed build is noted.
    pub fn until(self: *Place, path: []const u8, status: u16, project: []const u8) !Answer {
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

    pub fn ask(self: *Place, ip: []const u8, method: []const u8, path: []const u8, headers: []const Header, body: []const u8) !Answer {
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
    pub fn api(self: *Place, tool: []const u8, action: []const u8, value: anytype) !Value {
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

pub fn freePort() !u16 {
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
    for ([_][]const u8{ "overview", "routes", "graph", "middlewares", "services", "impersonation", "db/tables", "db/rows?table=orders", "migrations", "queue", "live", "schedules", "mail", "cache", "ui/catalog", "profiler", "diagnostics" }) |action| _ = try p.api("studio", action, null);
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
    try p.write(name ++ "/database/migrations/900_crew.sql", "CREATE TABLE crew (id INTEGER PRIMARY KEY, name TEXT, email TEXT NOT NULL, password_hash TEXT NOT NULL, remember_token TEXT, role TEXT NOT NULL DEFAULT 'member', is_admin INTEGER, age INTEGER, height REAL, fit BOOLEAN, note TEXT, nights INTEGER NOT NULL DEFAULT 0);\nINSERT INTO crew (name, email, password_hash, remember_token) VALUES ('Cy', 'cy@example.com', 'pbkdf2_THEHASH', 'REMEMBERME');\n");
    _ = try p.api("studio", "ui/crud", .{ .model = "crew" });
    // A table with the name of a word of SQL, numbers that a browser rounds, and rules of its own
    try p.write(name ++ "/database/migrations/901_group.sql", "CREATE TABLE \"big things\" (id INTEGER PRIMARY KEY, first_name TEXT);\nINSERT INTO \"big things\" VALUES (7, 'one');\nCREATE TABLE \"group\" (id INTEGER PRIMARY KEY, title TEXT NOT NULL, \"order\" INTEGER, code VARCHAR(400), any);\nINSERT INTO \"group\" VALUES (9007199254740993, '  as it was ', 9007199254740995, NULL, 5), (9007199254740992, 'its neighbour', 1, '', NULL), (1, 'stays', 2, NULL, NULL);\nUPDATE \"group\" SET code = printf('%.300c', 'x') WHERE id = 1;\nCREATE TRIGGER no_insert BEFORE INSERT ON \"group\" WHEN NEW.title = 'no' BEGIN SELECT RAISE(IGNORE); END;\nCREATE TRIGGER no_update BEFORE UPDATE ON \"group\" WHEN NEW.title = 'no' BEGIN SELECT RAISE(IGNORE); END;\nCREATE TRIGGER no_delete BEFORE DELETE ON \"group\" WHEN OLD.id = 1 BEGIN SELECT RAISE(IGNORE); END;\n");
    _ = try p.api("studio", "ui/crud", .{ .model = "group" });
    _ = try p.api("studio", "ui/crud", .{ .model = "big things" });
    try p.write(name ++ "/ui/pages/kit.lzig",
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
    // Of a table with secrets and rights the page has the other columns, and what wasn't known stays unknown
    const crew = (try p.until("/crew", 200, name)).body;
    const save = struct {
        fn f(x: *Place, form: []const u8) !Answer {
            return x.ask("127.0.0.1", "POST", "/_lyn/rpc", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" } }, try std.fmt.allocPrint(x.a(), "{{\"fn\":\"saveCrew\",\"args\":[\"1\",{s}]}}", .{form}));
        }
    }.f;
    const renamed = try save(&p, "{\"name\":\"Cyra\",\"email\":\"cy@example.com\",\"age\":\"\",\"height\":\"\",\"fit\":false,\"note\":\"\",\"nights\":\"2\"}");
    _ = try save(&p, "{\"name\":\"Eve\",\"email\":\"cy@example.com\",\"age\":\"\",\"height\":\"\",\"fit\":false,\"note\":\"\",\"nights\":\"2\",\"password_hash\":\"mine\",\"role\":\"admin\",\"is_admin\":1}");
    for ([_][]const u8{ "1_0", "0x10", "1.5", "", "ten" }) |nights| {
        const refused = try save(&p, try std.fmt.allocPrint(al, "{{\"name\":\"Cyra\",\"email\":\"cy@example.com\",\"age\":\"\",\"height\":\"\",\"fit\":false,\"note\":\"\",\"nights\":\"{s}\"}}", .{nights}));
        errdefer std.debug.print("{s}: {s}\n", .{ nights, refused.body });
        try T.expect(holds(refused.body, "Nights is a whole number"));
    }
    for ([_][]const u8{ "0x10", "1_0", "nan", "inf" }) |height| try T.expect(holds((try save(&p, try std.fmt.allocPrint(al, "{{\"name\":\"Cyra\",\"email\":\"cy@example.com\",\"age\":\"\",\"height\":\"{s}\",\"fit\":false,\"note\":\"\",\"nights\":\"1\"}}", .{height}))).body, "Height is a number"));
    try T.expect(holds(crew, "cy@example.com") and holds(renamed.body, "Cyra"));
    for ([_][]const u8{ crew, renamed.body }) |answer| for ([_][]const u8{ "THEHASH", "REMEMBERME", "password_hash", "is_admin" }) |secret| {
        errdefer std.debug.print("{s} in {s}\n", .{ secret, answer });
        try T.expect(!holds(answer, secret));
    };
    {
        var conn = try lyn.db.Connection.openSqlite(T.allocator, try std.fs.path.join(al, &.{ p.dir, name, "database/app.sqlite" }), false);
        defer conn.deinit();
        const kept = try conn.query(al, "SELECT password_hash || ' ' || role || ' ' || (is_admin IS NULL) || (age IS NULL) || (height IS NULL) || (fit IS NULL) || (note IS NULL) || ' ' || nights AS it FROM crew", &.{});
        try T.expectEqualStrings("pbkdf2_THEHASH member 11111 2", kept.rows.items[0].getText("it").?);
    }
    {
        const page = (try p.until("/group", 200, name)).body;
        const rpc = struct {
            fn f(x: *Place, call: []const u8) ![]const u8 {
                return (try x.ask("127.0.0.1", "POST", "/_lyn/rpc", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" } }, call)).body;
            }
        }.f;
        try T.expect(holds(page, "\"id\":\"9007199254740993\",\"title\":\"  as it was \",\"order\":\"9007199254740995\",\"code\":\"\",\"any\":\"5\""));
        // What comes back as it was sent is kept to the last digit and space, in this row and no other
        try T.expect(holds(try rpc(&p, "{\"fn\":\"saveGroup\",\"args\":[\"9007199254740993\",{\"title\":\"  as it was \",\"order\":\"9007199254740995\",\"code\":\" typed \",\"any\":\"5\"}]}"), "\"problem\":\"\""));
        try T.expect(holds(try rpc(&p, try std.fmt.allocPrint(al, "{{\"fn\":\"saveGroup\",\"args\":[\"1\",{{\"title\":\"stays\",\"order\":\"3\",\"code\":\"{s}\",\"any\":\"\"}}]}}", .{&@as([300]u8, @splat('x'))})), "\"problem\":\"\""));
        // What the database leaves out without an error isn't "saved", and what it keeps isn't "deleted"
        for ([_][2][]const u8{ .{ "", "doesn't take this" }, .{ "1", "Nothing was changed" }, .{ "77", "Nothing was changed" }, .{ "x", "isn't there any more" } }) |c| {
            const got = try rpc(&p, try std.fmt.allocPrint(al, "{{\"fn\":\"saveGroup\",\"args\":[\"{s}\",{{\"title\":\"no\",\"order\":\"\",\"code\":\"\",\"any\":\"\"}}]}}", .{c[0]}));
            errdefer std.debug.print("{s}: {s}\n", .{ c[0], got });
            try T.expect(holds(got, c[1]));
        }
        try T.expect(holds(try rpc(&p, "{\"fn\":\"deleteGroup\",\"args\":[\"1\"]}"), "doesn't let it go"));
        try T.expect(holds(try rpc(&p, "{\"fn\":\"deleteGroup\",\"args\":[\"9007199254740992\"]}"), "\"problem\":\"\""));
        // Once more: nothing was deleted, and the row beside it is still there
        const gone = try rpc(&p, "{\"fn\":\"deleteGroup\",\"args\":[\"9007199254740992\"]}");
        try T.expect(holds(gone, "isn't there any more") and holds(gone, "\"id\":\"9007199254740993\""));
        var conn = try lyn.db.Connection.openSqlite(T.allocator, try std.fs.path.join(al, &.{ p.dir, name, "database/app.sqlite" }), false);
        defer conn.deinit();
        const kept = try conn.query(al, "SELECT group_concat(id || ' ' || quote(title) || ' ' || \"order\" || ' ' || quote(iif(length(code) > 99, length(code), code)) || ' ' || quote(\"any\"), '; ' ORDER BY id) AS it FROM \"group\"", &.{});
        try T.expectEqualStrings("1 'stays' 3 300 NULL; 9007199254740993 '  as it was ' 9007199254740995 'typed' 5", kept.rows.items[0].getText("it").?);
    }
    {
        // A name with a space in it, and the page written again while the app has it
        try T.expect(holds((try p.until("/big_things", 200, name)).body, "\"id\":\"7\",\"first_name\":\"one\""));
        const again = try p.api("studio", "ui/crud", .{ .model = "group", .force = true });
        try T.expectEqualStrings("ui/pages/group.lynz", again.object.get("path").?.string);
        try T.expect(holds((try p.until("/group", 200, name)).body, "\"id\":\"9007199254740993\""));
    }
    // A file with the other extension is watched too, and its new name is another address
    try p.tmp.dir.rename(name ++ "/ui/pages/kit.lzig", p.tmp.dir, name ++ "/ui/pages/shelf.lzig", io);
    try T.expect(holds((try p.until("/shelf", 200, name)).body, "books"));
    try T.expectEqual(@as(u16, 404), (try p.ask("127.0.0.1", "GET", "/kit", &.{.{ "Host", "localhost" }}, "")).status);
    const saved = try p.ask("127.0.0.1", "POST", "/_lyn/rpc", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" } }, "{\"fn\":\"deleteBook\",\"args\":[\"1\"]}");
    try T.expectEqual(@as(u16, 200), saved.status);
    try T.expectEqual(@as(u16, 401), (try p.ask("127.0.0.1", "POST", "/_lyn/rpc", &.{ .{ "Host", "localhost" }, .{ "X-Forwarded-For", "203.0.113.7" }, .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" } }, "{\"fn\":\"deleteBook\",\"args\":[\"1\"]}")).status);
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

/// A visitor with a browser's cookies.
const Visitor = struct {
    p: *Place,
    cookie: []const u8 = "",

    fn keep(self: *Visitor, got: Answer) !Answer {
        var at: usize = 0;
        while (std.ascii.findIgnoreCasePos(got.head, at, "\r\nset-cookie: ")) |from| {
            const value = got.head[from + 14 ..];
            at = from + 14;
            self.cookie = try std.fmt.allocPrint(self.p.a(), "{s}{s}; ", .{ self.cookie, value[0 .. std.mem.indexOfAny(u8, value, ";\r") orelse value.len] });
        }
        return got;
    }

    fn page(self: *Visitor, path: []const u8) !Answer {
        return self.keep(try self.p.ask("127.0.0.1", "GET", path, &.{ .{ "Host", "localhost" }, .{ "Accept", "text/html" }, .{ "Cookie", self.cookie } }, ""));
    }

    fn call(self: *Visitor, function: []const u8, args: anytype) !Answer {
        const body = try std.json.Stringify.valueAlloc(self.p.a(), .{ .@"fn" = function, .args = args }, .{});
        return self.keep(try self.p.ask("127.0.0.1", "POST", "/_lyn/rpc", &.{ .{ "Host", "localhost" }, .{ "Content-Type", "application/json" }, .{ "X-Lyn-Rpc", "1" }, .{ "Cookie", self.cookie } }, body));
    }
};

/// The commands that `lynz new` and `lynz make:crud` print, as they are printed.
fn nextSteps(al: std.mem.Allocator, said: []const u8, last: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, said[std.mem.indexOf(u8, said, "\nNext:\n").? + 7 ..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ")) break;
        if (std.mem.endsWith(u8, line, last)) break;
        try out.print(al, "{s}\n", .{line[2..]});
    }
    return out.items;
}

test "the first app: the printed steps work as they are, and an account signs up and opens a page for a table" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    const al = p.a();
    const name = "it's my shop";
    const said = try p.worked(&.{ "new", name });
    const steps = try nextSteps(al, said, " serve");
    const did = try p.run(&.{ "/bin/sh", "-ec", steps });
    errdefer std.debug.print("{s}\n{s}\n", .{ steps, did.text });
    try T.expectEqual(@as(?u8, 0), did.code);
    try T.expect(holds(steps, "cd ") and holds(did.text, "Applied 1 migration"));

    // A page for a table that isn't there yet, and what it prints
    const made = try p.run(&.{ "/bin/sh", "-ec", try std.fmt.allocPrint(al, "cd 'it'\\''s my shop'; '{s}' make:crud Tea --fields=name:string,price:float; '{s}' make:crud Note text:string --public; '{s}' migrate", .{ p.exe, p.exe, p.exe }) });
    errdefer std.debug.print("{s}\n", .{made.text});
    try T.expectEqual(@as(?u8, 0), made.code);
    try T.expect(holds(made.text, "Applied 2 migration") and holds(made.text, "/register"));
    const start = std.mem.indexOf(u8, made.text, "INSERT INTO lyn_user_roles").?;
    const sql = made.text[start..std.mem.indexOfScalarPos(u8, made.text, start, '\n').?];

    p.port = try freePort();
    try p.start(&.{ p.exe, "serve", name, "--port", try std.fmt.allocPrint(al, "{d}", .{p.port}) });
    const home = try p.until("/", 200, name);
    try T.expect(holds(home.body, "It S My Shop"));

    // Signed out: to the sign-in page, and a function says 401
    var v: Visitor = .{ .p = &p };
    for ([_][]const u8{ "/dashboard", "/teas" }) |path| {
        const got = try v.page(path);
        errdefer std.debug.print("{s}: {d} {s}\n", .{ path, got.status, got.head });
        try T.expect(got.status == 302 and holds(got.head, "/login"));
    }
    try T.expectEqual(@as(u16, 200), (try v.page("/notes")).status);
    for ([_][]const u8{ "/login", "/register" }) |path| try T.expect(holds((try v.page(path)).body, "autocomplete=\"username\""));
    try T.expectEqual(@as(u16, 401), (try v.call("deleteTea", .{"1"})).status);

    // Signing up
    try T.expect(holds((try v.call("signUp", .{ "Ann", "ann@example.com", "short" })).body, "at least 8"));
    try T.expect(holds((try v.call("signUp", .{ "Ann", "nobody", "long enough" })).body, "email address"));
    try T.expectEqual(@as(u16, 302), (try v.page("/dashboard")).status);
    const up = try v.call("signUp", .{ "Ann", " Ann@Example.com ", "long enough" });
    errdefer std.debug.print("{s}\n{s}\n", .{ up.head, up.body });
    try T.expectEqual(@as(u16, 200), up.status);
    try T.expect(holds((try v.page("/dashboard")).body, "Hello, "));
    var other: Visitor = .{ .p = &p };
    try T.expect(holds((try other.call("signUp", .{ "Eve", "ann@example.com", "another one" })).body, "can't be used"));
    try T.expectEqual(@as(u16, 302), (try other.page("/dashboard")).status);
    try T.expect(holds((try other.call("signIn", .{ "ann@example.com", "another one" })).body, "Wrong email or password"));
    try T.expect(holds((try other.call("signIn", .{ "nobody@example.com", "another one" })).body, "Wrong email or password"));
    _ = try other.call("signIn", .{ "ann@example.com", "long enough" });
    try T.expectEqual(@as(u16, 200), (try other.page("/dashboard")).status);
    _ = try other.call("signOut", .{});
    try T.expectEqual(@as(u16, 302), (try other.page("/dashboard")).status);

    // The account isn't let in before it has the role that make:crud names, and is with it
    const shut = try v.page("/teas");
    try T.expect(shut.status == 403 and holds(shut.body, "teas.view"));
    try T.expectEqual(@as(u16, 403), (try v.call("deleteTea", .{"1"})).status);
    _ = try p.api("studio", "db/query", .{ .sql = try std.mem.replaceOwned(u8, al, sql, "you@example.com", "ann@example.com"), .allowWrite = true });
    try T.expectEqual(@as(u16, 200), (try v.page("/teas")).status);
    try T.expectEqual(@as(u16, 200), (try v.call("deleteTea", .{"1"})).status);
    p.stop();
}

test "the saas starter: every page and function wants a sign-in, and keeps to the account's own projects" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var p: Place = undefined;
    try p.init();
    defer p.deinit();
    _ = try p.worked(&.{ "new", "saas", "--saas" });
    _ = try p.worked(&.{ "migrate", "saas" });
    p.port = try freePort();
    try p.start(&.{ p.exe, "serve", "saas", "--port", try std.fmt.allocPrint(p.a(), "{d}", .{p.port}) });
    _ = try p.until("/", 200, "saas");
    var ann: Visitor = .{ .p = &p };
    var bob: Visitor = .{ .p = &p };
    for ([_][]const u8{ "/dashboard", "/projects", "/settings" }) |path| {
        const got = try ann.page(path);
        try T.expect(got.status == 302 and holds(got.head, "/login"));
    }
    try T.expectEqual(@as(u16, 401), (try ann.call("addProject", .{"x"})).status);
    try T.expectEqual(@as(u16, 401), (try ann.call("removeProject", .{1})).status);
    try T.expectEqual(@as(u16, 401), (try ann.call("saveName", .{"x"})).status);
    _ = try ann.call("signUp", .{ "Ann", "ann@example.com", "long enough" });
    _ = try bob.call("signUp", .{ "Bob", "bob@example.com", "long enough" });
    try T.expect(holds((try ann.call("addProject", .{"Teapots"})).body, "Teapots"));
    try T.expect(!holds((try bob.call("removeProject", .{1})).body, "Teapots"));
    try T.expect(!holds((try bob.page("/projects")).body, "Teapots"));
    try T.expect(holds((try ann.page("/projects")).body, "Teapots"));
    try T.expect(holds((try ann.call("saveName", .{"Anna"})).body, "Saved"));
    try T.expect(holds((try ann.page("/settings")).body, "Anna"));
    try T.expect(holds((try bob.page("/settings")).body, "Bob"));
    p.stop();
}

test {
    _ = @import("demo_test.zig");
    _ = @import("tasks_test.zig");
    _ = @import("texts_test.zig");
}
