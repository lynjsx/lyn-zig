//! The app's accounts, for Studio's Account Impersonation, its Profiler and the Admin Console's quick sign-in; and the
//! cookie that lets a developer act as one of them.
//!
//! The cookie counts in development only, for requests of this computer (`security.devRequestRefusal`), when this app
//! signed it and the account is still there. `App` then puts the account's id in the request before anything else asks
//! who it is from.
const std = @import("std");
const auth_mod = @import("../auth/auth.zig");
const perms_mod = @import("../auth/permissions.zig");
const db_mod = @import("../db/db.zig");
const inspect = @import("../db/inspect.zig");
const running = @import("../core/running.zig");
const security = @import("../http/security.zig");
const Request = @import("../http/request.zig").Request;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const cookie_name = "lyn_studio_as";
const domain = "lyn-studio-as";
const cookie_sec: i64 = 8 * 3600;

/// An account as an app without a table of users lists it (`s.accounts(...)`).
pub const Account = struct {
    id: []const u8,
    name: []const u8 = "",
    email: []const u8 = "",
    /// The names of the account's roles, with commas between them. Empty: those of `s.permissions`
    role: []const u8 = "",
};

pub const ListFn = *const fn (a: Allocator) anyerror![]const Account;

/// Roles of an administrator, for quick sign-in and for signing in with a user's own password.
pub fn isAdministrator(role: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, role, ", ");
    while (it.next()) |r| {
        for ([_][]const u8{ "admin", "super", "superadmin", "super_admin", "owner" }) |k| if (std.ascii.eqlIgnoreCase(r, k)) return true;
    }
    return false;
}

/// Where the app has its accounts: what `s.accounts()` lists, or else the table of `s.useUsers()`, or a table `users`.
/// When they can't be read (the database is away), that is an error: nobody is taken for a stranger, or let in, for that.
pub const People = struct {
    list: ?ListFn = null,
    auth: ?*auth_mod.AuthManager = null,
    db: ?*db_mod.Connection = null,
    permissions: ?*perms_mod.Permissions = null,

    /// Which accounts are asked for. (In the database, so that nobody is missed for being behind a thousand others.)
    const Which = union(enum) {
        all,
        id: []const u8,
        email: []const u8,
        /// Whose role may be an administrator's, by `role` alone
        administrators,

        fn fits(self: Which, p: *const Account) bool {
            return switch (self) {
                .all => true,
                .id => |id| std.mem.eql(u8, id, p.id),
                .email => |email| std.ascii.eqlIgnoreCase(email, p.email),
                .administrators => isAdministrator(p.role),
            };
        }
    };

    /// Up to `limit` accounts. (Use an arena.)
    pub fn accounts(self: *const People, a: Allocator, limit: usize) anyerror![]const Account {
        return self.read(a, .all, limit);
    }

    /// Up to `limit` accounts with the role of an administrator or, by a role or a group of `s.permissions`, the
    /// permission `*`.
    pub fn administrators(self: *const People, a: Allocator, limit: usize) anyerror![]const Account {
        var out: std.ArrayList(Account) = .empty;
        try out.appendSlice(a, try self.read(a, .administrators, limit));
        const p = self.permissions orelse return out.items;
        try p.refresh();
        for (try p.usersWithRole(a, isAdministrator)) |id| {
            if (out.items.len >= limit) break;
            for (out.items) |x| {
                if (std.mem.eql(u8, x.id, id)) break;
            } else if (try self.find(a, id)) |one| if (isAdministrator(one.role) or p.holds(id, "*")) try out.append(a, one);
        }
        return out.items;
    }

    pub fn find(self: *const People, a: Allocator, id: []const u8) anyerror!?Account {
        const found = try self.read(a, .{ .id = id }, 1);
        return if (found.len > 0) found[0] else null;
    }

    pub fn findByEmail(self: *const People, a: Allocator, email: []const u8) anyerror!?Account {
        const found = try self.read(a, .{ .email = email }, 1);
        return if (found.len > 0) found[0] else null;
    }

    /// Whether there is anybody to look an id up in.
    pub fn known(self: *const People, a: Allocator) anyerror!bool {
        return self.list != null or (try self.source(a)) != null;
    }

    /// Fails when the app has a database and it can't be reached. (Its roles and groups are in there.)
    pub fn reach(self: *const People) anyerror!void {
        // (which reads the file: `SELECT 1` doesn't)
        if (comptime db_mod.sqlite_enabled) if (self.db) |conn| {
            var res = try conn.query(conn.allocator, "SELECT count(*) FROM sqlite_master", &.{});
            res.deinit();
        };
    }

    /// `role`, or else the roles that `s.permissions` has for the account.
    fn rolesOf(self: *const People, a: Allocator, id: []const u8, own: []const u8) ![]const u8 {
        if (own.len > 0) return own;
        const p = self.permissions orelse return "";
        try p.refresh();
        p.lock();
        defer p.unlock();
        const roles = p.user_roles.get(id) orelse return "";
        return std.mem.join(a, ", ", roles.items);
    }

    const Source = struct { conn: *db_mod.Connection, table: inspect.Table, id: []const u8, email: []const u8, active: ?[]const u8 = null };

    fn source(self: *const People, a: Allocator) !?Source {
        if (comptime !db_mod.sqlite_enabled) return null;
        const users: ?auth_mod.UserTable = if (self.auth) |m| m.users else null;
        const conn = (if (users != null) self.auth.?.db else self.db) orelse return null;
        const t = try inspect.table(a, conn, if (users) |u| u.table else "users");
        if (t.broken) return error.SqlStepFailed;
        const id = if (users) |u| u.id else "id";
        if (t.columnNamed(id) == null) return null;
        return .{ .conn = conn, .table = t, .id = id, .email = if (users) |u| u.login else "email", .active = if (users) |u| u.active else null };
    }

    fn read(self: *const People, a: Allocator, which: Which, limit: usize) ![]const Account {
        var out: std.ArrayList(Account) = .empty;
        if (self.list) |f| {
            for (try f(a)) |p| {
                if (out.items.len >= limit) break;
                if (which != .administrators and !which.fits(&p)) continue;
                var copy = p;
                copy.role = try self.rolesOf(a, p.id, p.role);
                if (!which.fits(&copy)) continue;
                try out.append(a, copy);
            }
            return out.items;
        }
        const src = try self.source(a) orelse return &.{};
        var sql: std.ArrayList(u8) = .empty;
        try sql.print(a, "SELECT CAST({s} AS TEXT) AS id", .{try inspect.quoted(a, src.id)});
        for ([_][2][]const u8{ .{ "name", "name" }, .{ src.email, "email" }, .{ "role", "role" } }) |c| {
            if (src.table.columnNamed(c[0]) != null) try sql.print(a, ", CAST({s} AS TEXT) AS \"{s}\"", .{ try inspect.quoted(a, c[0]), c[1] });
        }
        try sql.print(a, " FROM {s} WHERE {s} IS NOT NULL", .{ try inspect.quoted(a, src.table.name), try inspect.quoted(a, src.id) });
        // (one that is switched off can't sign in either)
        if (src.active) |c| if (src.table.columnNamed(c) != null) try sql.print(a, " AND COALESCE({s}, 0) NOT IN (0, '', '0')", .{try inspect.quoted(a, c)});
        const column = switch (which) {
            .all, .id => src.id,
            .email => src.email,
            .administrators => "role",
        };
        if (src.table.columnNamed(column) == null) return &.{};
        const quoted = try inspect.quoted(a, column);
        switch (which) {
            .all => {},
            .id => try sql.print(a, " AND CAST({s} AS TEXT) = ?", .{quoted}),
            .email => try sql.print(a, " AND lower(CAST({s} AS TEXT)) = lower(?)", .{quoted}),
            // (more than those: "administrator2" too)
            .administrators => try sql.print(a, " AND (instr(lower({s}), 'admin') OR instr(lower({s}), 'super') OR instr(lower({s}), 'owner'))", .{ quoted, quoted, quoted }),
        }
        try sql.print(a, " ORDER BY {s} LIMIT {d}", .{ try inspect.quoted(a, src.id), if (which == .administrators) 100_000 else limit });
        const args: []const db_mod.Value = switch (which) {
            .id, .email => |want| &.{.{ .text = want }},
            else => &.{},
        };
        const rows = src.conn.query(a, sql.items, args) catch |err| switch (@as(anyerror, err)) {
            error.InvalidText => return &.{},
            else => return err,
        };
        for (rows.rows.items) |*r| {
            const own = r.getText("id") orelse continue;
            const one: Account = .{ .id = own, .name = r.getText("name") orelse "", .email = r.getText("email") orelse "", .role = try self.rolesOf(a, own, r.getText("role") orelse "") };
            if (which == .administrators and (!which.fits(&one) or out.items.len >= limit)) continue;
            try out.append(a, one);
        }
        return out.items;
    }
};

/// `{id, name, email, role}`, with null for what isn't known.
pub fn toJson(a: Allocator, p: Account) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "id", .{ .string = p.id });
    for ([_][]const u8{ "name", "email", "role" }, [_][]const u8{ p.name, p.email, p.role }) |k, v| {
        try o.put(a, k, if (v.len == 0) .null else .{ .string = v });
    }
    return .{ .object = o };
}

const enc = std.base64.url_safe_no_pad;

/// The account that the developer of this computer acts as. (Use an arena.)
pub fn actingAs(a: Allocator, secret: []const u8, req: *const Request, now: i64) ?[]const u8 {
    if (secret.len == 0 or security.devRequestRefusal(req) != null) return null;
    const text = auth_mod.verifyHmac(secret, domain, req.cookie(cookie_name) orelse return null) orelse return null;
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse return null;
    if ((std.fmt.parseInt(i64, text[dot + 1 ..], 10) catch return null) <= now) return null;
    const id = a.alloc(u8, enc.Decoder.calcSizeForSlice(text[0..dot]) catch return null) catch return null;
    enc.Decoder.decode(id, text[0..dot]) catch return null;
    return id;
}

/// The value of the cookie that has the browser act as this account.
pub fn cookieFor(a: Allocator, secret: []const u8, id: []const u8, now: i64) ![]u8 {
    const name = try a.alloc(u8, enc.Encoder.calcSize(id.len));
    const text = try std.fmt.allocPrint(a, "{s}.{d}", .{ enc.Encoder.encode(name, id), now + cookie_sec });
    return auth_mod.signHmac(a, secret, domain, text);
}

pub const cookie_max_age = cookie_sec;

const T = std.testing;

test "only this app's cookie counts, for a while, at this computer" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = "super-secret-signing-key-0123456789abcdef";
    const value = try cookieFor(a, key, "7.x é", 1000);
    const of = struct {
        fn f(al: Allocator, secret: []const u8, cookie: []const u8, peer: []const u8, header: ?[2][]const u8, now: i64) !?[]const u8 {
            var req = try Request.init(al, "GET", "/");
            req.remote_ip = peer;
            try req.addHeader("Host", "localhost:8080");
            try req.addHeader("Cookie", try std.fmt.allocPrint(al, "{s}={s}", .{ cookie_name, cookie }));
            if (header) |h| try req.addHeader(h[0], h[1]);
            return actingAs(al, secret, &req, now);
        }
    }.f;
    try T.expectEqualStrings("7.x é", (try of(a, key, value, "127.0.0.1", null, 1001)).?);
    try T.expect(try of(a, "another-secret-signing-key-0123456789abc", value, "127.0.0.1", null, 1001) == null);
    try T.expect(try of(a, "", value, "127.0.0.1", null, 1001) == null);
    try T.expect(try of(a, key, value, "192.168.1.9", null, 1001) == null);
    try T.expect(try of(a, key, value, "127.0.0.1", .{ "X-Forwarded-For", "203.0.113.9" }, 1001) == null);
    try T.expect(try of(a, key, value, "127.0.0.1", null, 1000 + cookie_sec) == null);
    for ([_][]const u8{ "", ".", "Nw.99999999999.", "Nw.99999999999.AAAA" }) |bad| try T.expect(try of(a, key, bad, "127.0.0.1", null, 1001) == null);
    // Signed, but not what this wrote
    for ([_][]const u8{ "Nw", "Nw.x", "!!.99999999999" }) |bad| try T.expect(try of(a, key, try auth_mod.signHmac(a, key, domain, bad), "127.0.0.1", null, 1001) == null);
}

test "an administrator and an account's address are found behind any number of others" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec(
        \\CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 6000)
        \\INSERT INTO users SELECT i, 'C' || i, 'c' || i || '@x.test', iif(i % 2, 'customer', NULL) FROM n;
        \\INSERT INTO users VALUES (7001,'Ada','Ada@x.test','editor, Admin'), (7002,'Not','n@x.test','administrator2'), (7003,'By role','r@x.test',NULL),
        \\  (7004,'By group','g@x.test',NULL), (7005,'Named','m@x.test',NULL), (7006,'Own','o@x.test','customer'), (7007,'Mod','p@x.test','superowner');
    );
    var perms = perms_mod.Permissions.init(T.allocator);
    defer perms.deinit();
    for ([_][2][]const u8{ .{ "all", "*" }, .{ "some", "cards.*" }, .{ "owner", "x" } }) |r| try perms.saveRole(r[0], r[0], "", &.{r[1]});
    for ([_][2][]const u8{ .{ "7003", "all" }, .{ "1", "some" }, .{ "7005", "owner" }, .{ "7006", "owner" }, .{ "7001", "all" }, .{ "9999", "all" } }) |x| try perms.assignRoleToUser(x[0], x[1]);
    try perms.saveUserGroup("staff", "Staff", "", &.{"all"}, &.{ "7004", "7003" });
    const people: People = .{ .db = &conn, .permissions = &perms };
    const them = try people.administrators(a, 50);
    var ids: std.ArrayList([]const u8) = .empty;
    for (them) |x| try ids.append(a, x.id);
    try T.expectEqualStrings("7001 7003 7005 7004", try std.mem.join(a, " ", ids.items));
    try T.expectEqual(@as(usize, 2), (try people.administrators(a, 2)).len);
    for ([_][2][]const u8{ .{ "ada@X.test", "7001" }, .{ "P@x.test", "7007" }, .{ "c6000@x.test", "6000" } }) |x| try T.expectEqualStrings(x[1], (try people.findByEmail(a, x[0])).?.id);
    try T.expect(try people.findByEmail(a, "") == null);
    // An app that lists its accounts itself
    const listed: People = .{ .permissions = &perms, .list = struct {
        fn f(al: Allocator) ![]const Account {
            const all = try al.alloc(Account, 6001);
            for (all) |*x| x.* = .{ .id = "c", .email = "c@x.test" };
            all[6000] = .{ .id = "7005", .email = "last@x.test" };
            return all;
        }
    }.f };
    try T.expectEqualStrings("7005", (try listed.administrators(a, 50))[0].id);
    try T.expectEqualStrings("7005", (try listed.findByEmail(a, "Last@x.test")).?.id);
    // Accounts without a role or an address of their own
    try conn.exec("DROP TABLE users; CREATE TABLE users (id INTEGER PRIMARY KEY); INSERT INTO users VALUES (7003)");
    try T.expectEqual(@as(usize, 1), (try people.administrators(a, 50)).len);
    try T.expect(try people.findByEmail(a, "x") == null);
}

test "an administrator by role" {
    for ([_][]const u8{ "admin", "Owner", "member, super_admin", "superadmin" }) |r| try T.expect(isAdministrator(r));
    for ([_][]const u8{ "", "member", "administrator2", "not-admin" }) |r| try T.expect(!isAdministrator(r));
}

test "the accounts of a list, a table of the app's own, and a table users" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    var people: People = .{ .db = &conn };
    try T.expect(!try people.known(a) and (try people.accounts(a, 50)).len == 0);
    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT)");
    try T.expect(try people.known(a) and (try people.accounts(a, 50)).len == 0);
    try conn.exec("INSERT INTO users VALUES (1,'Ada','ada@x.test','admin','secret'), (2,NULL,'bo@x.test',NULL,'s'), (3,'\u{1fad6} \"q\"','c@x.test','x','s')");
    try T.expectEqual(@as(usize, 2), (try people.accounts(a, 2)).len);
    try T.expectEqualStrings("Ada", (try people.find(a, "1")).?.name);
    try T.expect(try people.find(a, "1x") == null and try people.find(a, "01") == null and try people.find(a, "9") == null and try people.find(a, "a\x00b") == null);
    try T.expectEqualStrings("3", (try people.findByEmail(a, "C@X.test")).?.id);
    try T.expect(try people.findByEmail(a, "nobody") == null);
    const j = try toJson(a, (try people.find(a, "2")).?);
    try T.expect(j.object.get("name").? == .null and j.object.get("role").? == .null and j.object.get("password") == null);

    var perms = perms_mod.Permissions.init(T.allocator);
    defer perms.deinit();
    try perms.createRole("editor", "Editor", "");
    try perms.assignRoleToUser("2", "editor");
    people.permissions = &perms;
    try T.expectEqualStrings("editor", (try people.find(a, "2")).?.role);

    // The app's own names, and one that is switched off
    try conn.exec("CREATE TABLE members (nr TEXT PRIMARY KEY, username TEXT, enabled)");
    try conn.exec("INSERT INTO members VALUES ('a-1','ada',1), ('b-2','bo',0), ('c-3','cy','0'), ('d-4','di',''), ('e-5','ed',NULL), (NULL,'nobody',1)");
    var mgr = try auth_mod.AuthManager.init(T.allocator, "super-secret-signing-key-0123456789abcdef");
    defer mgr.deinit();
    mgr.db = &conn;
    mgr.users = .{ .table = "members", .id = "nr", .login = "username", .active = "enabled" };
    people.auth = &mgr;
    const all = try people.accounts(a, 50);
    try T.expectEqual(@as(usize, 1), all.len);
    try T.expectEqualStrings("ada", all[0].email);
    mgr.users.?.table = "gone";
    try T.expect(!try people.known(a) and (try people.accounts(a, 50)).len == 0);

    people.list = struct {
        fn f(_: Allocator) ![]const Account {
            return &.{ .{ .id = "u1", .name = "One" }, .{ .id = "2", .role = "owner" } };
        }
    }.f;
    try T.expect(try people.known(a));
    try T.expectEqual(@as(usize, 2), (try people.accounts(a, 50)).len);
    try T.expectEqualStrings("owner", (try people.find(a, "2")).?.role);
    try T.expect(try people.find(a, "3") == null);
    people.list = struct {
        fn f(_: Allocator) ![]const Account {
            return error.Away;
        }
    }.f;
    // Not "nobody": it can't be told
    try T.expectError(error.Away, people.accounts(a, 50));
    try T.expectError(error.Away, people.find(a, "2"));
    try T.expectError(error.Away, people.findByEmail(a, "x"));
    people.list = null;
    var away = try db_mod.Connection.openLater(T.allocator, "/nowhere/at/all.sqlite", true);
    defer away.deinit();
    mgr.db = &away;
    people.db = &away;
    try T.expectError(error.SqliteOpenFailed, people.known(a));
    try T.expectError(error.SqliteOpenFailed, people.find(a, "2"));
    try T.expectError(error.SqliteOpenFailed, people.reach());
    people.db = &conn;
    try people.reach();
}
