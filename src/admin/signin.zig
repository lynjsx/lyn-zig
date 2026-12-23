//! Signing in to the Admin Console, and its sessions.
//!
//! - Ten attempts in a minute from one address, and twenty in five minutes for one account from all addresses that it
//!   hasn't signed in from lately, so that many addresses can't guess one password between them (H-14, H-45).
//! - A name that isn't there takes as long as a wrong password (H-15).
//! - A session is a random token, whose hash the server keeps (H-11). It remembers what it was made with: when the
//!   password or the account's role changes, it has ended.
//! - Without a password only the developer at this computer gets in (H-01), and only for as long as that is the way in.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const security = @import("../http/security.zig");
const auth_mod = @import("../auth/auth.zig");
const users_mod = @import("../auth/users.zig");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const running = @import("../core/running.zig");
const people_mod = @import("../dev/people.zig");
const admin_mod = @import("admin.zig");

const Allocator = std.mem.Allocator;
const AdminPanel = admin_mod.AdminPanel;
const Call = admin_mod.Call;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

pub const cookie_name = "_lyn_admin";
pub const ttl_sec: i64 = 8 * 3600;
const table = "_lyn_admin_sessions";

const address_attempts = 10;
const address_window = 60;
const account_attempts = 20;
const account_window = 300;
/// How long an address that signed in to an account isn't held up by what others try
const known_window: i64 = 30 * 24 * 3600;

pub const How = enum {
    /// With `LYN_ADMIN_PASSWORD`
    password,
    /// As the app's own `authenticate` says
    app,
    /// With an account of the app, by its password
    account,
    /// Picked in development, without a password
    picked,
};

pub const Session = struct {
    how: How,
    id: []const u8,
    name: []const u8 = "",
    email: []const u8 = "",
    role: []const u8 = "",
    /// What it was made with, to notice when that changes
    mark: []const u8 = "",
    expires_at: i64 = 0,

    pub fn account(self: Session) people_mod.Account {
        return .{ .id = self.id, .name = self.name, .email = self.email, .role = self.role };
    }
};

/// The sessions by the hash of their token, as JSON: in memory, or in a table of the app's database, where they last
/// through a restart and are there for every process.
pub const Sessions = struct {
    allocator: Allocator,
    mu: sync_mod.Mutex = .{},
    all: std.StringHashMapUnmanaged([]u8) = .empty,
    db: ?*db_mod.Connection = null,
    /// Signs the marks when the app has no secret
    own_secret: ?[32]u8 = null,

    pub fn deinit(self: *Sessions) void {
        var it = self.all.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.all.deinit(self.allocator);
    }

    pub fn put(self: *Sessions, a: Allocator, token: []const u8, s: Session, now: i64) !void {
        const id = hashOf(token);
        const data = try @import("../http/rpc.zig").encodeValue(a, s);
        if (self.db) |conn| {
            if (saveIn(conn, &id, data, s.expires_at, now)) return else |err| std.log.warn("admin: the session is in memory only: {s}", .{@errorName(err)});
        }
        self.mu.lock();
        defer self.mu.unlock();
        try self.prune(a, now);
        const key = try self.allocator.dupe(u8, &id);
        errdefer self.allocator.free(key);
        const kept = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(kept);
        try self.all.put(self.allocator, key, kept);
    }

    fn saveIn(conn: *db_mod.Connection, id: []const u8, data: []const u8, expires_at: i64, now: i64) !void {
        try conn.exec("CREATE TABLE IF NOT EXISTS \"" ++ table ++ "\" (id_hash TEXT PRIMARY KEY, data TEXT NOT NULL, expires_at INTEGER NOT NULL)");
        _ = try conn.execute("DELETE FROM \"" ++ table ++ "\" WHERE expires_at <= ?", &.{.{ .int = now }});
        _ = try conn.execute("INSERT INTO \"" ++ table ++ "\" (id_hash, data, expires_at) VALUES (?, ?, ?)", &.{ .{ .text = id }, .{ .text = data }, .{ .int = expires_at } });
    }

    /// Up to a session, so that they don't add up. With `mu` held.
    fn prune(self: *Sessions, a: Allocator, now: i64) !void {
        var over: std.ArrayList([]const u8) = .empty;
        var it = self.all.iterator();
        while (it.next()) |e| {
            const s = std.json.parseFromSliceLeaky(Session, a, e.value_ptr.*, .{}) catch null;
            if (s == null or s.?.expires_at <= now) try over.append(a, e.key_ptr.*);
        }
        for (over.items) |k| self.drop(k);
    }

    fn drop(self: *Sessions, id: []const u8) void {
        const kv = self.all.fetchRemove(id) orelse return;
        self.allocator.free(kv.key);
        self.allocator.free(kv.value);
    }

    pub fn get(self: *Sessions, a: Allocator, token: []const u8, now: i64) !?Session {
        const id = hashOf(token);
        var data: ?[]const u8 = null;
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.all.get(&id)) |d| data = try a.dupe(u8, d);
        }
        if (data == null) if (self.db) |conn| {
            // (no table before the first sign-in)
            if (!try conn.tableExists(table)) return null;
            const rows = try conn.query(a, "SELECT data FROM \"" ++ table ++ "\" WHERE id_hash = ?", &.{.{ .text = &id }});
            if (rows.rows.items.len > 0) data = rows.rows.items[0].getText("data");
        };
        const s = std.json.parseFromSliceLeaky(Session, a, data orelse return null, .{}) catch return null;
        return if (now < s.expires_at) s else null;
    }

    /// An error when the session may still be there.
    pub fn end(self: *Sessions, token: []const u8) !void {
        const id = hashOf(token);
        {
            self.mu.lock();
            defer self.mu.unlock();
            self.drop(&id);
        }
        if (self.db) |conn| {
            if (!try conn.tableExists(table)) return;
            _ = try conn.execute("DELETE FROM \"" ++ table ++ "\" WHERE id_hash = ?", &.{.{ .text = &id }});
        }
    }

    /// Ends one that lets nobody in any more, or that a new one takes the place of.
    fn endOld(self: *Sessions, token: []const u8) void {
        self.end(token) catch |err| std.log.warn("admin: an old session is still in the database: {s}", .{@errorName(err)});
    }
};

fn hashOf(token: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// What a session remembers of `text`, a password or its hash. Signed, as the session may be in a database: who reads
/// it there can't try out passwords on it.
fn markOf(p: *AdminPanel, a: Allocator, text: []const u8) ![]const u8 {
    const key: []const u8 = if (p.opts.secret.len > 0) p.opts.secret else if (p.sessions.own_secret != null) &p.sessions.own_secret.? else return "";
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, text, key);
    return a.dupe(u8, &std.fmt.bytesToHex(mac, .lower));
}

fn passwordMark(p: *AdminPanel, a: Allocator) ![]const u8 {
    const kept = admin_mod.given(p.opts.admin_password_hash) orelse p.opts.admin_password orelse "";
    return markOf(p, a, try std.fmt.allocPrint(a, "password|{s}|{s}", .{ adminName(p), kept }));
}

fn accountMark(p: *AdminPanel, a: Allocator, how: How, id: []const u8) !?[]const u8 {
    const stored: []const u8 = if (p.hasAccounts()) (try users_mod.storedPassword(p.auth.?, a, id)) orelse return null else "";
    return try markOf(p, a, try std.fmt.allocPrint(a, "{s}|{s}|{s}", .{ @tagName(how), id, stored }));
}

/// Whose password `LYN_ADMIN_PASSWORD` is.
fn adminName(p: *const AdminPanel) []const u8 {
    const name = std.mem.trim(u8, p.opts.admin_user orelse "", " \t\r\n");
    return if (name.len > 0) name else "admin";
}

/// The session of a request, if it still counts.
pub fn sessionOf(p: *AdminPanel, a: Allocator, req: *const Request) !?Session {
    const token = req.cookie(cookie_name) orelse return null;
    if (token.len == 0) return null;
    const s = try p.sessions.get(a, token, p.nowSec()) orelse return null;
    if (try stillCounts(p, a, req, s)) return s;
    // (a quick one is over at the first request from elsewhere: it may be a tunnel's visitor who has it)
    p.sessions.endOld(token);
    return null;
}

fn stillCounts(p: *AdminPanel, a: Allocator, req: *const Request, s: Session) !bool {
    if (s.mark.len == 0) return false;
    const mark = switch (s.how) {
        .password => if (p.hasPassword()) try passwordMark(p, a) else return false,
        .app => if (p.opts.authenticate != null) try markOf(p, a, "app") else return false,
        .account => blk: {
            if (p.opts.authenticate != null or p.hasPassword() or !p.hasAccounts() or !try maySignIn(p, a, s.id)) return false;
            break :blk try accountMark(p, a, .account, s.id) orelse return false;
        },
        .picked => blk: {
            if (!p.mayUseQuickLogin(req)) return false;
            const one = try p.people.find(a, s.id) orelse return false;
            if (!p.isAdministrator(one.id, one.role)) return false;
            break :blk try accountMark(p, a, .picked, s.id) orelse return false;
        },
    };
    return security.constantTimeEql(mark, s.mark);
}

/// Having an account of the app isn't being an admin of it.
fn maySignIn(p: *AdminPanel, a: Allocator, id: []const u8) !bool {
    if (p.opts.ability) |ab| return p.can(id, ab);
    const one = try p.people.find(a, id) orelse return false;
    return p.isAdministrator(id, one.role);
}

/// Up to 50 accounts whose role is an administrator's, for signing in with one click in development.
pub fn administrators(p: *AdminPanel, a: Allocator) ![]const people_mod.Account {
    var out: std.ArrayList(people_mod.Account) = .empty;
    for (try p.people.accounts(a, 5000)) |one| {
        if (out.items.len == 50) break;
        if (p.isAdministrator(one.id, one.role)) try out.append(a, one);
    }
    return out.items;
}

fn wait(c: *const Call, seconds: i64) error{ Refused, OutOfMemory } {
    c.refusal.retry_after = @max(1, seconds);
    return c.no(429, "Too many login attempts. Try again in {d}s.", .{@max(1, seconds)});
}

pub fn login(c: *Call) anyerror!Response {
    const p = c.p;
    const now = p.nowSec();
    // `remote_ip` is the peer, or what a trusted proxy reported (H-12). The header itself is the client's to choose.
    var ip_buf: [security.rate_key_len]u8 = undefined;
    const address = security.rateLimitAddress(&ip_buf, c.req.remote_ip);
    const by_address = try p.login_limiter.hit(try std.fmt.allocPrint(c.a, "address {s}", .{address}), address_attempts, address_window, now);
    if (!by_address.allowed) return wait(c, by_address.retry_after_sec);

    const fields = try c.body();
    const name = try fields.textOr("email", try fields.text("username"));
    const password = try fields.raw("password");
    if (name.len == 0 or password.len == 0) return c.no(422, "Email/username and password are required.", .{});

    // An address that has signed in to the account isn't held up by the others, so they can't lock its owner out
    const lower = try std.ascii.allocLowerString(c.a, name);
    const account = try std.fmt.allocPrint(c.a, "account {s}", .{&hashOf(lower)});
    const known = try std.fmt.allocPrint(c.a, "known {s} {s}", .{ &hashOf(lower), address });
    if (!p.login_limiter.isCounted(known, now)) {
        const by_account = try p.login_limiter.hit(account, account_attempts, account_window, now);
        if (!by_account.allowed) return wait(c, by_account.retry_after_sec);
    }

    const session = try check(c, name, password);
    // (the address's count stays: signing in to an account of your own must not buy more guesses at another)
    p.login_limiter.forget(account);
    _ = try p.login_limiter.hit(known, std.math.maxInt(u32), known_window, now);
    return begin(c, session);
}

/// Who that is. The first way in that the app has decides.
fn check(c: *Call, name: []const u8, password: []const u8) !Session {
    const p = c.p;
    if (p.opts.authenticate) |f| {
        const one = try f(c.a, c.req, name, password) orelse return wrong(c);
        return .{ .how = .app, .id = one.id, .name = if (one.name.len > 0) one.name else name, .email = one.email, .role = one.role };
    }
    if (p.hasPassword()) {
        // Constant time, length included (H-16)
        const right = if (admin_mod.given(p.opts.admin_password_hash)) |hash| auth_mod.verifyPassword(password, hash) else security.constantTimeEql(password, p.opts.admin_password orelse "");
        const who = adminName(p);
        const named = security.constantTimeEql(try std.ascii.allocLowerString(c.a, name), try std.ascii.allocLowerString(c.a, who));
        if (!right or !named) return wrong(c);
        return .{ .how = .password, .id = "env-admin", .name = who, .email = who, .role = "admin" };
    }
    if (p.hasAccounts()) {
        const id = try users_mod.passwordOwner(p.auth.?, c.a, name, password) orelse return wrong(c);
        if (!try maySignIn(p, c.a, id)) {
            if (p.opts.ability) |ab| return c.no(403, "Account does not have the required '{s}' permission.", .{ab});
            return c.no(403, "This account isn't an administrator's (a role admin, super, superadmin, super_admin or owner). To let others in, set s.admin.opts.ability to an ability of theirs.", .{});
        }
        const one = try p.people.find(c.a, id) orelse people_mod.Account{ .id = id };
        return .{ .how = .account, .id = id, .name = one.name, .email = one.email, .role = one.role };
    }
    auth_mod.verifyDummy(password);
    return c.no(400, "No authentication backend configured. Set LYN_ADMIN_PASSWORD in .env, call s.useUsers(...), or set s.admin.opts.authenticate in the app's setup.", .{});
}

fn wrong(c: *Call) error{ Refused, OutOfMemory } {
    return c.no(401, "Invalid email/username or password.", .{});
}

pub fn quickLogin(c: *Call) anyerror!Response {
    // Off as soon as there is another way in: a password, a guard, an ability or a sign-in of the app
    if (!c.p.mayUseQuickLogin(c.req) or c.req.header("host") == null) {
        return c.no(403, "{s}", .{try security.devRefusalText(c.a, c.req, .{}, "Quick sign-in is only available at localhost in development, without an admin password, guard, ability or sign-in of the app")});
    }
    const fields = try c.body();
    const id = try fields.id("id") orelse return c.no(422, "Specify an admin account id", .{});
    const one = try c.p.people.find(c.a, id) orelse return c.no(403, "Admin account not found or does not have an admin role", .{});
    if (!c.p.isAdministrator(one.id, one.role)) return c.no(403, "Admin account not found or does not have an admin role", .{});
    return begin(c, .{ .how = .picked, .id = one.id, .name = one.name, .email = one.email, .role = one.role });
}

/// A new session, instead of the one there was: a 256-bit token of the system's CSPRNG (H-11, H-16).
fn begin(c: *Call, made: Session) !Response {
    const p = c.p;
    const io = p.io orelse return error.AdminPanelIoRequired;
    {
        p.sessions.mu.lock();
        defer p.sessions.mu.unlock();
        if (p.sessions.own_secret == null) {
            var key: [32]u8 = undefined;
            try io.randomSecure(&key);
            p.sessions.own_secret = key;
        }
    }
    var raw: [32]u8 = undefined;
    try io.randomSecure(&raw);
    const token = std.fmt.bytesToHex(raw, .lower);
    if (c.req.cookie(cookie_name)) |old| p.sessions.endOld(old);

    var s = made;
    s.expires_at = p.nowSec() + ttl_sec;
    s.mark = switch (s.how) {
        .password => try passwordMark(p, c.a),
        .app => try markOf(p, c.a, "app"),
        .account, .picked => try accountMark(p, c.a, s.how, s.id) orelse return wrong(c),
    };
    try p.sessions.put(c.a, &token, s, p.nowSec());
    // They are signed in to the app too: its own endpoints and server functions ask for that
    if ((s.how == .account or s.how == .picked) and p.hasAccounts() and running.auth() == p.auth) try users_mod.login(c.req, s.id);
    var res = try c.ok(.{ .ok = true, .user = try people_mod.toJson(c.a, s.account()) });
    errdefer res.deinit();
    try setCookie(c, &res, &token, ttl_sec);
    return res;
}

fn setCookie(c: *const Call, res: *Response, value: []const u8, max_age: i64) !void {
    try res.setCookie(cookie_name, value, .{ .http_only = true, .same_site = "Strict", .max_age = max_age, .secure = c.p.opts.production or c.req.is_https });
}

/// Ends the session on the server, not only in the browser (H-11), and the one of the app. When that can't be done, it
/// isn't said to be: the cookies stay, and whoever has them can try again.
pub fn logout(c: *Call) anyerror!Response {
    if (c.req.cookie(cookie_name)) |token| try c.p.sessions.end(token);
    if (c.p.hasAccounts() and running.auth() == c.p.auth) try users_mod.logout(c.req);
    var res = try c.ok(.{ .ok = true });
    errdefer res.deinit();
    try setCookie(c, &res, "", 0);
    return res;
}
