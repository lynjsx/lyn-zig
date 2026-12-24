//! The users of the running app: signing in with a password, the session cookie, and who a request is from. Turned on
//! with `try s.useUsers(.{});` in the app's setup; the functions are `lyn.auth.attempt`, `lyn.auth.user`...
const std = @import("std");
const auth_mod = @import("auth.zig");
const db_mod = @import("../db/db.zig");
const security = @import("../http/security.zig");
const running = @import("../core/running.zig");
const build_options = @import("lyn_build_options");
const Request = @import("../http/request.zig").Request;

/// The table with the app's users, and the names of its columns. They are names in SQL: never from a request.
pub const UserTable = struct {
    table: []const u8 = "users",
    id: []const u8 = "id",
    /// What people type to sign in. Give the column a unique index.
    login: []const u8 = "email",
    /// A hash made by `lyn.auth.hash`.
    password: []const u8 = "password",
    /// A column that must not be 0 or null for the user to be let in, if the table has one.
    active: ?[]const u8 = null,
};

pub const session_cookie = "lyn_session";
/// Wrong passwords (all tries, really) a minute: for one address and account, and for one address.
const tries_account = 10;
const tries_address = 50;

const On = struct { mgr: *auth_mod.AuthManager, table: UserTable, conn: *db_mod.Connection };

fn on() !On {
    const mgr = running.auth() orelse return error.NoUsers;
    return .{ .mgr = mgr, .table = mgr.users orelse return error.NoUsers, .conn = mgr.db orelse return error.NoDatabase };
}

/// Signs in the user with this login and password: the response gets the session cookie, and `req.user_id` is set.
/// False when they don't match. `error.TooManyAttempts` after ten tries in a minute.
pub fn attempt(req: *Request, login_text: []const u8, password: []const u8) !bool {
    const o = try on();
    const now = running.nowSec();
    var ip_buf: [security.rate_key_len]u8 = undefined;
    const ip = security.rateLimitAddress(&ip_buf, req.remote_ip);
    const name = std.mem.trim(u8, login_text, " \t\r\n");
    if (name.len == 0 or name.len > 320 or password.len == 0 or password.len > 1024) return false;
    const by_ip = try std.fmt.allocPrint(req.allocator, "ip:{s}", .{ip});
    defer req.allocator.free(by_ip);
    const by_both = try std.fmt.allocPrint(req.allocator, "login:{s}:{s}", .{ ip, name });
    defer req.allocator.free(by_both);
    _ = std.ascii.lowerString(by_both, by_both);
    if (!(try o.mgr.login_limiter.hit(by_ip, tries_address, 60, now)).allowed) return error.TooManyAttempts;
    if (!(try o.mgr.login_limiter.hit(by_both, tries_account, 60, now)).allowed) return error.TooManyAttempts;

    const uid = try passwordOwner(o.mgr, req.allocator, name, password) orelse return false;
    defer req.allocator.free(uid);
    try login(req, uid);
    return true;
}

/// The id of the user with this login and password, if there is one who may sign in. Counts no attempts: `attempt` and
/// the Admin Console do.
pub fn passwordOwner(mgr: *auth_mod.AuthManager, allocator: std.mem.Allocator, name: []const u8, password: []const u8) !?[]u8 {
    const table = mgr.users orelse return error.NoUsers;
    const conn = mgr.db orelse return error.NoDatabase;
    if (name.len == 0 or name.len > 320 or password.len == 0 or password.len > 1024) return null;
    var q = conn.table(table.table);
    defer q.deinit();
    _ = try q.where(table.login, .{ .text = name });
    var res = q.limit(2).get(allocator) catch |err| switch (@as(anyerror, err)) {
        error.InvalidText => return null,
        else => return err,
    };
    defer res.deinit();
    // Two accounts with one login: nobody can say whose password this is
    const row = if (res.rows.items.len == 1) &res.rows.items[0] else null;
    const stored = if (row) |r| r.getText(table.password) orelse "" else "";
    if (row == null or !std.mem.startsWith(u8, stored, "pbkdf2_")) {
        auth_mod.verifyDummy(password); // takes as long as a wrong password
        return null;
    }
    if (!auth_mod.verifyPassword(password, stored)) return null;
    if (!isActive(table, row.?)) return null;
    const uid = try (row.?.get(table.id) orelse return error.UserHasNoId).toOwnedString(allocator);
    errdefer allocator.free(uid);
    if (auth_mod.needsRehash(stored)) if (hash(allocator, password)) |fresh| {
        defer allocator.free(fresh);
        var up = conn.table(table.table);
        defer up.deinit();
        _ = try up.where(table.id, row.?.get(table.id).?);
        _ = up.update(&.{table.password}, &.{.{ .text = fresh }}) catch {};
    } else |_| {};
    return uid;
}

/// What the user's password is stored as now, to notice when it changes. Null when there is no such user (any more).
pub fn storedPassword(mgr: *auth_mod.AuthManager, allocator: std.mem.Allocator, user_id: []const u8) !?[]u8 {
    const table = mgr.users orelse return null;
    const conn = mgr.db orelse return null;
    var q = conn.table(table.table);
    defer q.deinit();
    _ = try q.where(table.id, .{ .text = user_id });
    var res = try q.limit(1).get(allocator);
    defer res.deinit();
    if (res.rows.items.len == 0 or !isActive(table, &res.rows.items[0])) return null;
    return try allocator.dupe(u8, res.rows.items[0].getText(table.password) orelse "");
}

fn isActive(t: UserTable, row: *const db_mod.Row) bool {
    const col = t.active orelse return true;
    const v = row.get(col) orelse return false;
    return switch (v) {
        .null_val => false,
        .int => |n| n != 0,
        .bool_val => |b| b,
        .float => |f| f != 0,
        .text => |s| s.len > 0 and !std.mem.eql(u8, s, "0"),
    };
}

/// Signs in a user you have identified in another way (OAuth, a link in a mail). Always a new session: the one the
/// browser had before ends.
pub fn login(req: *Request, user_id: []const u8) !void {
    const mgr = running.auth() orelse return error.NoUsers;
    const io = running.io orelse return error.NoUsers;
    const cookie = try mgr.regenerateSession(io, req.cookie(session_cookie), user_id, mgr.session_ttl_sec, running.nowSec());
    defer mgr.allocator.free(cookie);
    try req.setCookie(session_cookie, cookie, .{ .max_age = mgr.session_ttl_sec, .secure = running.production or req.is_https });
    req.user_id = try keep(req, user_id);
}

/// Ends the session on the server and removes the cookie. An error when the database couldn't end it: the person is still
/// signed in then, and the cookie stays, so that they can try again.
pub fn logout(req: *Request) !void {
    const mgr = running.auth() orelse return error.NoUsers;
    if (req.cookie(session_cookie)) |c| _ = try mgr.endSession(c);
    try req.setCookie(session_cookie, "", .{ .max_age = 0, .secure = running.production or req.is_https });
    req.user_id = null;
}

/// The id of the signed-in user, or null.
pub fn id(req: *const Request) ?[]const u8 {
    return req.user_id;
}

/// The signed-in user's row as your struct, or null: `const me = try lyn.auth.user(User, req) orelse return error.SignedOut;`.
/// Leave the password out of the struct. The text lives as long as the request.
pub fn user(comptime T: type, req: *Request) !?T {
    const o = try on();
    const uid = req.user_id orelse return null;
    var q = o.conn.table(o.table.table);
    defer q.deinit();
    _ = try q.where(o.table.id, .{ .text = uid });
    var res = try q.limit(1).get(req.allocator);
    defer res.deinit();
    return res.firstAs(T, req.allocator);
}

/// Whether the signed-in user has this ability (a gate of your setup) or permission.
pub fn check(req: *const Request, ability: []const u8) bool {
    const mgr = running.auth() orelse return false;
    return mgr.can(req.user_id, ability);
}

/// The hash of a new password, for the password column.
pub fn hash(allocator: std.mem.Allocator, password: []const u8) ![]u8 {
    if (password.len > 1024) return error.PasswordTooLong;
    return auth_mod.hashPasswordDefault(allocator, running.io orelse return error.NoUsers, password);
}

fn keep(req: *Request, text: []const u8) ![]const u8 {
    const copy = try req.allocator.dupe(u8, text);
    errdefer req.allocator.free(copy);
    if (req.owned_user_id) |old| req.allocator.free(old);
    req.owned_user_id = copy;
    return copy;
}

/// `App.authenticate` of an app with users: the user of the request's `Bearer` token or session cookie. A request with
/// a token is never signed in by its cookie: the token is what exempts it from the cross-site check.
pub fn authenticate(raw: ?*anyopaque, req: *Request) void {
    const mgr: *auth_mod.AuthManager = @ptrCast(@alignCast(raw.?));
    identify(mgr, req) catch |err| {
        req.user_id = null;
        std.log.warn("auth: could not find out who asks: {s}", .{@errorName(err)});
    };
}

fn identify(mgr: *auth_mod.AuthManager, req: *Request) !void {
    const table = mgr.users orelse return;
    const conn = mgr.db orelse return;
    const now = running.nowSec();
    var uid: []u8 = undefined;
    if (req.header("authorization")) |h| {
        if (h.len < 8 or !std.ascii.eqlIgnoreCase(h[0..7], "bearer ")) return;
        const token = std.mem.trim(u8, h[7..], " ");
        uid = (try mgr.verifyTokenOf(req.allocator, token, .{ .audience = mgr.bearer_audience }, now)) orelse
            try req.allocator.dupe(u8, (if (mgr.bearer_audience == null) mgr.verifyToken(token, now) else null) orelse return);
    } else {
        const cookie = req.cookie(session_cookie) orelse return;
        uid = (try mgr.sessionUserId(req.allocator, cookie, now)) orelse return;
    }
    defer req.allocator.free(uid);
    // A deleted or disabled user is out at once, whatever sessions and tokens there are
    var q = conn.table(table.table);
    defer q.deinit();
    _ = try q.where(table.id, .{ .text = uid });
    var res = try q.limit(1).get(req.allocator);
    defer res.deinit();
    if (res.rows.items.len == 0 or !isActive(table, &res.rows.items[0])) return;
    req.user_id = try keep(req, uid);
}

test "sign in, who am I, sign out; sessions survive a restart; disabled users and wrong passwords are out" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT UNIQUE, name TEXT, password TEXT, active DEFAULT 1)"); // (without a type, so that it keeps a text)
    const key = "super-secret-signing-key-0123456789abcdef";
    var mgr = try auth_mod.AuthManager.init(allocator, key);
    defer mgr.deinit();
    try mgr.attachDb(&conn);
    mgr.users = .{ .active = "active" };
    running.io = std.testing.io;
    running.setAuth(&mgr);
    defer {
        running.io = null;
        running.setAuth(null);
    }
    const weak = try auth_mod.hashPassword(a, std.testing.io, "pass word 1", 1000);
    _ = try conn.execute("INSERT INTO users (id, email, name, password) VALUES (7, 'ada@x.test', 'Ada', ?)", &.{.{ .text = weak }});

    var req = try Request.init(a, "POST", "/");
    try std.testing.expect(!try attempt(&req, "ada@x.test", "wrong"));
    try std.testing.expect(!try attempt(&req, "nobody@x.test", "pass word 1"));
    try std.testing.expectEqual(@as(usize, 0), req.out_cookies.items.len);
    // What is no login or password isn't looked for, also when there is a row with it (hashing a long one takes long)
    const long: [1025]u8 = @splat('p');
    _ = try conn.execute("INSERT INTO users (id, email, password) VALUES (8, '', ?), (9, ?, ?), (10, 'long@x.test', ?)", &.{ .{ .text = weak }, .{ .text = long[0..321] }, .{ .text = weak }, .{ .text = try auth_mod.hashPassword(a, std.testing.io, &long, 1000) } });
    for ([_][2][]const u8{ .{ "", "pass word 1" }, .{ long[0..321], "pass word 1" }, .{ "long@x.test", &long }, .{ "ada@x.test", "" } }) |x| try std.testing.expectEqual(null, try passwordOwner(&mgr, a, x[0], x[1]));
    try conn.exec("DELETE FROM users WHERE id > 7");
    try std.testing.expect(try attempt(&req, " ada@x.test ", "pass word 1"));
    try std.testing.expectEqualStrings("7", id(&req).?);
    const set = req.out_cookies.items[0];
    try std.testing.expect(std.mem.indexOf(u8, set, "HttpOnly") != null and std.mem.indexOf(u8, set, "SameSite=Lax") != null);
    const cookie = set[0..std.mem.indexOfScalar(u8, set, ';').?];
    // The password was hashed again at today's cost, and the session id isn't in the database
    const rows = try conn.query(a, "SELECT password, (SELECT id_hash FROM _lyn_sessions) AS sid FROM users", &.{});
    try std.testing.expect(!auth_mod.needsRehash(rows.rows.items[0].getText("password").?));
    try std.testing.expect(std.mem.indexOf(u8, cookie, rows.rows.items[0].getText("sid").?) == null);

    // Another process with the same secret and database
    var other = try auth_mod.AuthManager.init(allocator, key);
    defer other.deinit();
    try other.attachDb(&conn);
    other.users = mgr.users;
    const whoIs = struct {
        fn f(m: *auth_mod.AuthManager, arena: std.mem.Allocator, name: []const u8, value: []const u8) !?[]const u8 {
            var r = try Request.init(arena, "GET", "/");
            try r.addHeader("Cookie", value);
            if (name.len > 0) try r.addHeader("Authorization", name);
            authenticate(m, &r);
            return r.user_id;
        }
    }.f;
    try std.testing.expectEqualStrings("7", (try whoIs(&other, a, "", cookie)).?);
    const User = struct { id: i64, name: []const u8 };
    req.user_id = "7";
    try std.testing.expectEqualStrings("Ada", (try user(User, &req)).?.name);

    // With an Authorization header the cookie doesn't count
    try std.testing.expect((try whoIs(&other, a, "Bearer aaaaaaaaaaaaaaaaaaaaaaa", cookie)) == null);
    try std.testing.expect((try whoIs(&other, a, "Basic YTpi", cookie)) == null);
    const token = try mgr.issueTokenOf(a, std.testing.io, "7", .{}, running.nowSec());
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{token});
    try std.testing.expectEqualStrings("7", (try whoIs(&other, a, bearer, "x=1")).?);
    try mgr.revokeToken(token);
    try std.testing.expect((try whoIs(&other, a, bearer, "x=1")) == null);

    try std.testing.expectEqualStrings(rows.rows.items[0].getText("password").?, (try storedPassword(&mgr, a, "7")).?);
    try std.testing.expectEqual(null, try storedPassword(&mgr, a, "8"));
    try std.testing.expectEqualStrings("7", (try passwordOwner(&mgr, a, "ada@x.test", "pass word 1")).?);
    for ([_][]const u8{ "0", "NULL", "'0'", "''", "0.0" }) |off| {
        errdefer std.debug.print("active = {s}\n", .{off});
        try conn.exec(try std.fmt.allocPrint(a, "UPDATE users SET active = {s}", .{off}));
        try std.testing.expectEqual(null, try storedPassword(&mgr, a, "7"));
        try std.testing.expectEqual(null, try passwordOwner(&mgr, a, "ada@x.test", "pass word 1"));
    }
    try std.testing.expect((try whoIs(&other, a, "", cookie)) == null);
    try conn.exec("UPDATE users SET active = 1");
    try std.testing.expect((try whoIs(&other, a, "", cookie)) != null);
    var out = try Request.init(a, "POST", "/");
    try out.addHeader("Cookie", cookie);
    out.user_id = "7";
    // When the database can't end the session, nobody is told that they are signed out
    try conn.exec("CREATE TRIGGER refuses BEFORE DELETE ON \"_lyn_sessions\" BEGIN SELECT RAISE(ABORT, 'not now'); END");
    try std.testing.expectError(error.SqlStepFailed, logout(&out));
    try std.testing.expectEqual(@as(usize, 0), out.out_cookies.items.len);
    try std.testing.expectEqualStrings("7", id(&out).?);
    try std.testing.expect((try whoIs(&other, a, "", cookie)) != null);
    try conn.exec("DROP TRIGGER refuses");
    try logout(&out);
    try std.testing.expect(std.mem.indexOf(u8, out.out_cookies.items[0], "Max-Age=0") != null);
    try std.testing.expect((try whoIs(&other, a, "", cookie)) == null);

    // Ten tries a minute for one account, however its name is written
    for (0..10) |_| _ = try mgr.login_limiter.hit("login::ada@x.test", tries_account, 60, running.nowSec());
    try std.testing.expectError(error.TooManyAttempts, attempt(&req, "ADA@x.test", "pass word 1"));
}

test "tokens are refused for another type, audience, time or user (F30)" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var mgr = try auth_mod.AuthManager.init(allocator, "super-secret-signing-key-0123456789abcdef");
    defer mgr.deinit();
    const io = std.testing.io;
    const t = try mgr.issueTokenOf(a, io, "u:1", .{ .type = "invite", .audience = "shop", .ttl_sec = 60 }, 1000);
    const ok: auth_mod.AuthManager.TokenCheck = .{ .type = "invite", .audience = "shop" };
    try std.testing.expectEqualStrings("u:1", (try mgr.verifyTokenOf(a, t, ok, 1060)).?);
    try std.testing.expect((try mgr.verifyTokenOf(a, t, ok, 1061)) == null);
    try std.testing.expect((try mgr.verifyTokenOf(a, t, .{ .type = "invite", .audience = "shop", .leeway_sec = 5 }, 1064)) != null);
    try std.testing.expect((try mgr.verifyTokenOf(a, t, ok, 990)) == null); // from the future
    try std.testing.expect((try mgr.verifyTokenOf(a, t, .{ .audience = "shop" }, 1010)) == null);
    try std.testing.expect((try mgr.verifyTokenOf(a, t, .{ .type = "invite" }, 1010)) == null);
    try std.testing.expect((try mgr.verifyTokenOf(a, t, .{ .type = "invite", .audience = "bank" }, 1010)) == null);
    try std.testing.expect(mgr.verifyToken(t, 1010) == null); // not an API token
    const api = try mgr.issueToken("u:1", 60, 1000);
    defer allocator.free(api);
    try std.testing.expect((try mgr.verifyTokenOf(a, api, .{}, 1010)) == null); // another kind of signature
    try mgr.revokeUserTokens("u:1", 1005);
    try std.testing.expect((try mgr.verifyTokenOf(a, t, ok, 1010)) == null);
    try std.testing.expect((try mgr.verifyTokenOf(a, try mgr.issueTokenOf(a, io, "u:1", .{ .type = "invite", .audience = "shop" }, 1006), ok, 1010)) != null);
}
