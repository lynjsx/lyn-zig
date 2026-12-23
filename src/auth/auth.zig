//! Authentication, PBKDF2-HMAC-SHA256 Password Hashing, Signed Cookie Sessions, CSRF,
//! Stateless HMAC-SHA256 API Tokens, Gates (delegating to Granular RBAC), and OAuth 2.0 PKCE S256.
const std = @import("std");
const perms_mod = @import("permissions.zig");
const security = @import("../http/security.zig");
const sync_mod = @import("../core/sync.zig");
const db_mod = @import("../db/db.zig");
const middleware = @import("../http/middleware.zig");
const users_mod = @import("users.zig");

/// The running app's users: sign-in, sign-out, who is asking (see users.zig).
pub const UserTable = users_mod.UserTable;
pub const attempt = users_mod.attempt;
pub const login = users_mod.login;
pub const logout = users_mod.logout;
pub const id = users_mod.id;
pub const user = users_mod.user;
pub const check = users_mod.check;
pub const hash = users_mod.hash;
pub const session_cookie = users_mod.session_cookie;

const oauth_mod = @import("oauth.zig");
pub const OAuthUser = oauth_mod.OAuthUser;
pub const oauthStart = oauth_mod.start;
pub const oauthFinish = oauth_mod.finish;

/// PBKDF2-HMAC-SHA256 iterations for new hashes (OWASP 2023 minimum for SHA-256) (H-15).
pub const default_password_rounds: u32 = 600_000;
/// Iteration counts read from a stored hash are only accepted in this range, so a tampered or hostile hash
/// can't make verification run for minutes.
pub const min_password_rounds: u32 = 1_000;
pub const max_password_rounds: u32 = 10_000_000;

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const AuthUser = struct {
    id: []const u8,
    email: []const u8,
    name: []const u8 = "",
    role: []const u8 = "member",
};

pub const SessionData = struct {
    id: []u8,
    user_id: ?[]u8 = null,
    impersonating_user_id: ?[]u8 = null,
    csrf_token: []u8,
    expires_at_sec: i64,
    values: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    pub fn deinit(self: *SessionData, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        if (self.user_id) |u| allocator.free(u);
        if (self.impersonating_user_id) |iu| allocator.free(iu);
        allocator.free(self.csrf_token);
        var it = self.values.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.*);
        }
        self.values.deinit(allocator);
    }

    pub fn effectiveUserId(self: *const SessionData) ?[]const u8 {
        return self.impersonating_user_id orelse self.user_id;
    }
};

/// Hashes a password using PBKDF2-HMAC-SHA256 with a random 16-byte salt.
/// Output format: `pbkdf2_sha256$<rounds>$<salt_hex>$<dk_hex>`.
/// The salt comes from the OS CSPRNG with no fallback (H-16).
pub fn hashPassword(allocator: std.mem.Allocator, io: std.Io, password: []const u8, rounds: u32) ![]u8 {
    if (rounds < min_password_rounds or rounds > max_password_rounds) return error.WeakParameters;
    var salt: [16]u8 = undefined;
    try io.randomSecure(&salt);
    return hashPasswordWithSalt(allocator, password, &salt, rounds);
}

/// Hashes with `default_password_rounds`.
pub fn hashPasswordDefault(allocator: std.mem.Allocator, io: std.Io, password: []const u8) ![]u8 {
    return hashPassword(allocator, io, password, default_password_rounds);
}

/// True when `encoded` was made with other parameters than the current default: re-hash after a successful login.
pub fn needsRehash(encoded: []const u8) bool {
    var parts = std.mem.splitScalar(u8, encoded, '$');
    const algo = parts.next() orelse return true;
    if (!std.mem.eql(u8, algo, "pbkdf2_sha256")) return true;
    const rounds = std.fmt.parseInt(u32, parts.next() orelse return true, 10) catch return true;
    return rounds != default_password_rounds;
}

/// A fixed hash at the default cost: verify against it when the user does not exist, so a login for an unknown
/// account takes as long as one for a known account (no user enumeration by timing).
pub const dummy_password_hash = "pbkdf2_sha256$600000$6c796e2d64756d6d792d73616c742121$0000000000000000000000000000000000000000000000000000000000000000";

pub fn verifyDummy(password: []const u8) void {
    _ = verifyPassword(password, dummy_password_hash);
}

pub fn hashPasswordWithSalt(allocator: std.mem.Allocator, password: []const u8, salt: []const u8, rounds: u32) ![]u8 {
    var dk: [32]u8 = undefined;
    try std.crypto.pwhash.pbkdf2(&dk, password, salt, rounds, HmacSha256);
    var salt_hex_buf: [64]u8 = undefined;
    const salt_hex = bytesToLowerHex(&salt_hex_buf, salt);
    const dk_hex = std.fmt.bytesToHex(dk, .lower);
    return std.fmt.allocPrint(allocator, "pbkdf2_sha256${d}${s}${s}", .{ rounds, salt_hex, dk_hex });
}

/// Constant-time PBKDF2-HMAC-SHA256 password verification.
pub fn verifyPassword(password: []const u8, encoded: []const u8) bool {
    var parts = std.mem.splitScalar(u8, encoded, '$');
    const algo = parts.next() orelse return false;
    if (!std.mem.eql(u8, algo, "pbkdf2_sha256")) return false;
    const rounds_str = parts.next() orelse return false;
    const salt_hex = parts.next() orelse return false;
    const dk_hex = parts.next() orelse return false;

    const rounds = std.fmt.parseInt(u32, rounds_str, 10) catch return false;
    if (rounds < min_password_rounds or rounds > max_password_rounds) return false;
    if (salt_hex.len == 0 or salt_hex.len > 64 or salt_hex.len % 2 != 0 or dk_hex.len != 64) return false;

    var salt: [32]u8 = undefined;
    const salt_slice = std.fmt.hexToBytes(salt[0 .. salt_hex.len / 2], salt_hex) catch return false;
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, dk_hex) catch return false;

    var actual: [32]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&actual, password, salt_slice, rounds, HmacSha256) catch return false;
    return std.crypto.timing_safe.eql([32]u8, actual, expected);
}

/// Signs arbitrary payload with domain-separated HMAC-SHA256 (`<payload>.<hex_sig>`).
pub fn signHmac(allocator: std.mem.Allocator, secret: []const u8, domain: []const u8, payload: []const u8) ![]u8 {
    var mac: [32]u8 = undefined;
    var h = HmacSha256.init(secret);
    h.update(domain);
    h.update(":");
    h.update(payload);
    h.final(&mac);
    const sig_hex = std.fmt.bytesToHex(mac, .lower);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ payload, sig_hex });
}

/// Constant-time verification of `<payload>.<hex_sig>`, returning `<payload>` on success.
pub fn verifyHmac(secret: []const u8, domain: []const u8, signed: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, signed, '.') orelse return null;
    const payload = signed[0..dot];
    const sig_hex = signed[dot + 1 ..];
    if (sig_hex.len != 64) return null;
    // One spelling per signature: "AB" and "ab" are the same bytes, and a revoked token with a letter in the other case
    // would be a token nobody revoked
    for (sig_hex) |c| if (std.ascii.isUpper(c)) return null;

    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, sig_hex) catch return null;

    var actual: [32]u8 = undefined;
    var h = HmacSha256.init(secret);
    h.update(domain);
    h.update(":");
    h.update(payload);
    h.final(&actual);
    if (!std.crypto.timing_safe.eql([32]u8, actual, expected)) return null;
    return payload;
}

pub const GateFn = *const fn (ctx: ?*anyopaque, user_id: []const u8, ability: []const u8) bool;

const Retired = union(enum) { session: *SessionData, text: []u8 };
const max_retired = 1024;
const prune_every: u32 = 1024;

pub const AuthManager = struct {
    allocator: std.mem.Allocator,
    /// Guards `sessions` and the revocation maps: the HTTP server runs one thread per connection.
    mu: sync_mod.Mutex = .{},
    secret: []u8,
    permissions: ?*perms_mod.Permissions = null,
    sessions: std.StringHashMapUnmanaged(*SessionData) = .empty,
    /// Ended sessions and replaced strings, freed later: another request may still be reading one it looked up.
    retired: std.ArrayList(Retired) = .empty,
    created_since_prune: u32 = 0,
    /// token -> its expiry: after that the token is refused anyway, and the entry is dropped.
    revoked_tokens: std.StringHashMapUnmanaged(i64) = .empty,
    revoked_since_prune: u32 = 0,
    revoked_user_before: std.StringHashMapUnmanaged(i64) = .empty,
    gates: std.StringHashMapUnmanaged(struct { fn_ptr: GateFn, ctx: ?*anyopaque }) = .empty,
    /// With a database, sessions and revoked tokens outlive the process and are shared by all servers (`attachDb`).
    db: ?*db_mod.Connection = null,
    /// The app's own users (`Setup.useUsers`): who may sign in, and from then on who `//lyn:auth` is about.
    users: ?UserTable = null,
    session_ttl_sec: i64 = 7 * 24 * 3600,
    /// What a `Bearer` token must have been issued for, to sign a request in. Null: tokens without an audience.
    bearer_audience: ?[]const u8 = null,
    login_limiter: middleware.RateLimiter,

    /// `secret` must be at least 32 bytes (H-03): there is no default and no short key. In development generate
    /// one with `randomSecretHex`; in production set `APP_SECRET`.
    pub fn init(allocator: std.mem.Allocator, secret: []const u8) !AuthManager {
        try security.requireSecret(secret);
        return .{
            .allocator = allocator,
            .secret = try allocator.dupe(u8, secret),
            .login_limiter = middleware.RateLimiter.init(allocator),
        };
    }

    /// Keeps sessions and revoked tokens in this database (`_lyn_sessions`, `_lyn_revoked`). Only a hash of a session's
    /// id is stored: who reads the table can't sign in with it.
    pub fn attachDb(self: *AuthManager, conn: *db_mod.Connection) !void {
        try conn.exec("CREATE TABLE IF NOT EXISTS \"_lyn_sessions\" (id_hash TEXT PRIMARY KEY, user_id TEXT, acting_as TEXT, csrf TEXT NOT NULL, expires_at INTEGER NOT NULL);" ++
            "CREATE INDEX IF NOT EXISTS \"_lyn_sessions_user\" ON \"_lyn_sessions\" (user_id);" ++
            "CREATE TABLE IF NOT EXISTS \"_lyn_revoked\" (what TEXT PRIMARY KEY, until INTEGER NOT NULL)");
        self.db = conn;
    }

    fn hashHex(text: []const u8) [64]u8 {
        var digest: [32]u8 = undefined;
        Sha256.hash(text, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// The row of a session that is still valid, as a session in memory. Null when the database has none (any more).
    fn loadSession(self: *AuthManager, conn: *db_mod.Connection, sid: []const u8, now_sec: i64) !?*SessionData {
        const key = hashHex(sid);
        var res = try conn.query(self.allocator, "SELECT user_id, acting_as, csrf, expires_at FROM \"_lyn_sessions\" WHERE id_hash = ? AND expires_at >= ?", &.{ .{ .text = &key }, .{ .int = now_sec } });
        defer res.deinit();
        self.mu.lock();
        defer self.mu.unlock();
        const known = self.sessions.get(sid);
        if (res.rows.items.len == 0) {
            if (self.sessions.fetchRemove(sid)) |kv| self.retireLocked(.{ .session = kv.value });
            return null;
        }
        const row = &res.rows.items[0];
        const acting = row.getText("acting_as");
        if (known) |sess| {
            // Another server may have started or ended an impersonation
            const same = if (sess.impersonating_user_id) |a| (acting != null and std.mem.eql(u8, a, acting.?)) else acting == null;
            if (!same) {
                const next = if (acting) |a| try self.allocator.dupe(u8, a) else null;
                if (sess.impersonating_user_id) |old| self.retireLocked(.{ .text = old });
                sess.impersonating_user_id = next;
            }
            return sess;
        }
        const sess = try self.allocator.create(SessionData);
        errdefer self.allocator.destroy(sess);
        sess.* = .{ .id = &.{}, .csrf_token = &.{}, .expires_at_sec = row.getInt("expires_at") orelse 0 };
        errdefer sess.deinit(self.allocator);
        sess.id = try self.allocator.dupe(u8, sid);
        sess.csrf_token = try self.allocator.dupe(u8, row.getText("csrf") orelse "");
        if (row.getText("user_id")) |u| sess.user_id = try self.allocator.dupe(u8, u);
        if (acting) |a| sess.impersonating_user_id = try self.allocator.dupe(u8, a);
        try self.sessions.put(self.allocator, sess.id, sess);
        return sess;
    }

    fn saveImpersonation(self: *AuthManager, sess: *const SessionData, acting_as: ?[]const u8) void {
        const conn = self.db orelse return;
        const key = hashHex(sess.id);
        _ = conn.execute("UPDATE \"_lyn_sessions\" SET acting_as = ? WHERE id_hash = ?", &.{ if (acting_as) |a| .{ .text = a } else .{ .null_val = {} }, .{ .text = &key } }) catch |err|
            std.log.warn("auth: the session could not be saved: {s}", .{@errorName(err)});
    }

    pub fn deinit(self: *AuthManager) void {
        self.allocator.free(self.secret);
        var sit = self.sessions.iterator();
        while (sit.next()) |e| self.freeSession(e.value_ptr.*);
        self.sessions.deinit(self.allocator);
        for (self.retired.items) |r| self.freeRetired(r);
        self.retired.deinit(self.allocator);

        var rtit = self.revoked_tokens.keyIterator();
        while (rtit.next()) |k| self.allocator.free(k.*);
        self.revoked_tokens.deinit(self.allocator);

        var ruit = self.revoked_user_before.keyIterator();
        while (ruit.next()) |k| self.allocator.free(k.*);
        self.revoked_user_before.deinit(self.allocator);

        self.gates.deinit(self.allocator);
        self.login_limiter.deinit();
    }

    pub fn attachPermissions(self: *AuthManager, perms: *perms_mod.Permissions) void {
        self.permissions = perms;
    }

    pub fn defineGate(self: *AuthManager, ability: []const u8, fn_ptr: GateFn, ctx: ?*anyopaque) !void {
        try self.gates.put(self.allocator, ability, .{ .fn_ptr = fn_ptr, .ctx = ctx });
    }

    /// Checks custom gates first, then delegates to Granular RBAC `Permissions.allowed(...)`.
    pub fn can(self: *const AuthManager, user_id: ?[]const u8, ability: []const u8) bool {
        const uid = user_id orelse return false;
        if (self.gates.get(ability)) |g| {
            return g.fn_ptr(g.ctx, uid, ability);
        }
        if (self.permissions) |p| {
            return p.allowed(uid, ability);
        }
        return false;
    }

    /// Session ids and CSRF tokens come from the OS CSPRNG, no fallback (H-16).
    pub fn createSession(self: *AuthManager, io: std.Io, user_id: ?[]const u8, ttl_sec: i64, now_sec: i64) ![]u8 {
        var sid_raw: [32]u8 = undefined;
        try io.randomSecure(&sid_raw);
        const sid_hex = std.fmt.bytesToHex(sid_raw, .lower);

        var csrf_raw: [32]u8 = undefined;
        try io.randomSecure(&csrf_raw);
        const csrf_hex = std.fmt.bytesToHex(csrf_raw, .lower);

        const sid = try self.allocator.dupe(u8, &sid_hex);
        errdefer self.allocator.free(sid);
        const uid = if (user_id) |u| try self.allocator.dupe(u8, u) else null;
        errdefer if (uid) |u| self.allocator.free(u);
        const csrf = try self.allocator.dupe(u8, &csrf_hex);
        errdefer self.allocator.free(csrf);

        const signed = try signHmac(self.allocator, self.secret, "lyn.session.v1", sid);
        errdefer self.allocator.free(signed);
        const sess = try self.allocator.create(SessionData);
        errdefer self.allocator.destroy(sess);
        sess.* = .{ .id = sid, .user_id = uid, .csrf_token = csrf, .expires_at_sec = now_sec + ttl_sec };

        if (self.db) |conn| {
            const key = hashHex(sid);
            _ = try conn.execute("INSERT INTO \"_lyn_sessions\" (id_hash, user_id, csrf, expires_at) VALUES (?, ?, ?, ?)", &.{
                .{ .text = &key }, if (user_id) |u| .{ .text = u } else .{ .null_val = {} }, .{ .text = csrf }, .{ .int = now_sec + ttl_sec },
            });
        }
        self.mu.lock();
        self.created_since_prune += 1;
        const prune = self.created_since_prune >= prune_every;
        if (prune) {
            self.created_since_prune = 0;
            _ = self.removeSessionsLocked(.{ .expired_at = now_sec });
        }
        self.mu.unlock();
        if (prune) if (self.db) |conn| {
            _ = conn.execute("DELETE FROM \"_lyn_sessions\" WHERE expires_at < ?", &.{.{ .int = now_sec }}) catch {};
        };
        self.mu.lock();
        defer self.mu.unlock();
        try self.sessions.put(self.allocator, sid, sess);
        return signed;
    }

    fn freeSession(self: *AuthManager, sess: *SessionData) void {
        sess.deinit(self.allocator);
        self.allocator.destroy(sess);
    }

    fn freeRetired(self: *AuthManager, r: Retired) void {
        switch (r) {
            .session => |sess| self.freeSession(sess),
            .text => |t| self.allocator.free(t),
        }
    }

    fn retireLocked(self: *AuthManager, r: Retired) void {
        if (self.retired.items.len >= max_retired) self.freeRetired(self.retired.orderedRemove(0));
        self.retired.append(self.allocator, r) catch {}; // out of memory: not freed, rather than freed too early
    }

    const Which = struct { expired_at: ?i64 = null, user_id: ?[]const u8 = null, except: ?[]const u8 = null };

    fn removeSessionsLocked(self: *AuthManager, which: Which) usize {
        var removed: usize = 0;
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            const sess = e.value_ptr.*;
            if (which.expired_at) |now| if (now <= sess.expires_at_sec) continue;
            if (which.user_id) |u| if (sess.user_id == null or !std.mem.eql(u8, sess.user_id.?, u)) continue;
            if (which.except) |x| if (std.mem.eql(u8, sess.id, x)) continue;
            self.sessions.removeByPtr(e.key_ptr);
            self.retireLocked(.{ .session = sess });
            removed += 1;
        }
        if (removed > 0) self.sessions.rehash(std.hash_map.StringContext{});
        return removed;
    }

    /// The live session of a cookie. The pointer is shared by all requests of that session, and stays readable for the
    /// current request even when another one ends the session. `sessionUserId` gives a copy of just the user.
    pub fn lookupSession(self: *AuthManager, signed_cookie: []const u8, now_sec: i64) ?*SessionData {
        const sid = verifyHmac(self.secret, "lyn.session.v1", signed_cookie) orelse return null;
        if (self.db) |conn| return self.loadSession(conn, sid, now_sec) catch |err| {
            std.log.warn("auth: a session could not be read: {s}", .{@errorName(err)});
            return null;
        };
        self.mu.lock();
        defer self.mu.unlock();
        const sess = self.sessions.get(sid) orelse return null;
        if (now_sec > sess.expires_at_sec) return null;
        return sess;
    }

    /// The user a session acts as (the impersonated one while impersonating), copied with `allocator`.
    pub fn sessionUserId(self: *AuthManager, allocator: std.mem.Allocator, signed_cookie: []const u8, now_sec: i64) !?[]u8 {
        const sess = self.lookupSession(signed_cookie, now_sec) orelse return null;
        self.mu.lock();
        defer self.mu.unlock();
        return try allocator.dupe(u8, sess.effectiveUserId() orelse return null);
    }

    /// Ends a session on the server (logout) (H-11). Returns whether it existed. One that couldn't be ended in the
    /// database is a line in the log; `endSession` says so.
    pub fn destroySession(self: *AuthManager, signed_cookie: []const u8) bool {
        return self.endSession(signed_cookie) catch |err| {
            std.log.err("auth: a session could not be ended in the database: {s}", .{@errorName(err)});
            return false;
        };
    }

    /// `destroySession`, and an error when the session is still in the database.
    pub fn endSession(self: *AuthManager, signed_cookie: []const u8) !bool {
        const sid = verifyHmac(self.secret, "lyn.session.v1", signed_cookie) orelse return false;
        const key = hashHex(sid);
        const was_there = if (self.db) |conn| try conn.execute("DELETE FROM \"_lyn_sessions\" WHERE id_hash = ?", &.{.{ .text = &key }}) > 0 else false;
        self.mu.lock();
        defer self.mu.unlock();
        const kv = self.sessions.fetchRemove(sid) orelse return was_there;
        self.retireLocked(.{ .session = kv.value });
        return true;
    }

    /// Ends every session of a user: call it when the password changes or an account is disabled (H-53), next to
    /// `revokeUserTokens`. `except_cookie` keeps the session that made the change. Returns how many ended.
    pub fn destroyUserSessions(self: *AuthManager, user_id: []const u8, except_cookie: ?[]const u8) usize {
        const keep = if (except_cookie) |c| verifyHmac(self.secret, "lyn.session.v1", c) else null;
        var in_db: usize = 0;
        if (self.db) |conn| {
            const kept: [64]u8 = if (keep) |k| hashHex(k) else @splat('-');
            in_db = @intCast(conn.execute("DELETE FROM \"_lyn_sessions\" WHERE user_id = ? AND id_hash <> ?", &.{ .{ .text = user_id }, .{ .text = &kept } }) catch |err| blk: {
                std.log.err("auth: the sessions of a user could not be ended in the database: {s}", .{@errorName(err)});
                break :blk 0;
            });
        }
        self.mu.lock();
        defer self.mu.unlock();
        return @max(in_db, self.removeSessionsLocked(.{ .user_id = user_id, .except = keep }));
    }

    /// Rotates the session id on login or privilege change (H-11): a new id (and CSRF token) for the same session
    /// data, signed into a new cookie; the old cookie stops working. `user_id` replaces the session's user.
    pub fn regenerateSession(self: *AuthManager, io: std.Io, signed_cookie: ?[]const u8, user_id: ?[]const u8, ttl_sec: i64, now_sec: i64) ![]u8 {
        if (signed_cookie) |old| _ = self.destroySession(old);
        return self.createSession(io, user_id, ttl_sec, now_sec);
    }

    pub fn startImpersonation(self: *AuthManager, sess: *SessionData, target_user_id: []const u8) !void {
        const target = try self.allocator.dupe(u8, target_user_id);
        self.saveImpersonation(sess, target_user_id);
        self.mu.lock();
        defer self.mu.unlock();
        if (sess.impersonating_user_id) |old| self.retireLocked(.{ .text = old });
        sess.impersonating_user_id = target;
    }

    pub fn stopImpersonation(self: *AuthManager, sess: *SessionData) void {
        self.saveImpersonation(sess, null);
        self.mu.lock();
        defer self.mu.unlock();
        if (sess.impersonating_user_id) |old| self.retireLocked(.{ .text = old });
        sess.impersonating_user_id = null;
    }

    /// Removes expired sessions (`createSession` also does, now and then). Returns how many.
    pub fn pruneExpired(self: *AuthManager, now_sec: i64) usize {
        var in_db: usize = 0;
        if (self.db) |conn| {
            in_db = @intCast(conn.execute("DELETE FROM \"_lyn_sessions\" WHERE expires_at < ?", &.{.{ .int = now_sec }}) catch 0);
            _ = conn.execute("DELETE FROM \"_lyn_revoked\" WHERE until < ?", &.{.{ .int = now_sec }}) catch {};
        }
        self.mu.lock();
        defer self.mu.unlock();
        return @max(in_db, self.removeSessionsLocked(.{ .expired_at = now_sec }));
    }

    /// Issues a stateless HMAC-SHA256 Bearer API token (`api:<user_id>:<iat>:<exp>.<sig>`).
    pub fn issueToken(self: *AuthManager, user_id: []const u8, ttl_sec: i64, now_sec: i64) ![]u8 {
        const payload = try std.fmt.allocPrint(self.allocator, "api:{s}:{d}:{d}", .{
            user_id, now_sec, now_sec + ttl_sec,
        });
        defer self.allocator.free(payload);
        return signHmac(self.allocator, self.secret, "lyn.api.token.v1", payload);
    }

    pub const TokenOptions = struct {
        /// What the token is for: `"api"`, `"invite"`, `"download"`... It is refused where another type is asked for.
        type: []const u8 = "api",
        /// Which service it is for. A token with an audience is refused where none, or another one, is asked for.
        audience: ?[]const u8 = null,
        ttl_sec: i64 = 3600,
    };

    pub const TokenCheck = struct {
        type: []const u8 = "api",
        audience: ?[]const u8 = null,
        /// How far the clocks of two servers may be apart.
        leeway_sec: i64 = 0,
    };

    const Payload = struct { typ: []const u8, aud: ?[]const u8 = null, sub: []const u8, iat: i64, exp: i64, jti: []const u8 };
    const token2_domain = "lyn.token.v2";
    const b64 = std.base64.url_safe_no_pad;

    /// A signed token of a type, for a user: check it with `verifyTokenOf`. Not encrypted: put no secrets in it.
    pub fn issueTokenOf(self: *AuthManager, allocator: std.mem.Allocator, io: std.Io, user_id: []const u8, opts: TokenOptions, now_sec: i64) ![]u8 {
        var raw: [12]u8 = undefined;
        try io.randomSecure(&raw);
        const jti = std.fmt.bytesToHex(raw, .lower);
        const json = try std.json.Stringify.valueAlloc(allocator, Payload{ .typ = opts.type, .aud = opts.audience, .sub = user_id, .iat = now_sec, .exp = now_sec +| opts.ttl_sec, .jti = &jti }, .{});
        defer allocator.free(json);
        const text = try allocator.alloc(u8, b64.Encoder.calcSize(json.len));
        defer allocator.free(text);
        return signHmac(allocator, self.secret, token2_domain, b64.Encoder.encode(text, json));
    }

    /// The user of a token made by `issueTokenOf`, when its signature, type, audience and time are right and it wasn't
    /// revoked. The result is a copy.
    pub fn verifyTokenOf(self: *AuthManager, allocator: std.mem.Allocator, token: []const u8, want: TokenCheck, now_sec: i64) !?[]u8 {
        if (token.len > 8192) return null;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const c = (try self.payloadOf(arena_state.allocator(), token)) orelse return null;
        if (!std.mem.eql(u8, c.typ, want.type)) return null;
        if (want.audience) |a| {
            if (c.aud == null or !std.mem.eql(u8, c.aud.?, a)) return null;
        } else if (c.aud != null) return null;
        const leeway = std.math.clamp(want.leeway_sec, 0, 300);
        if (now_sec > c.exp +| leeway or now_sec < c.iat -| leeway) return null;
        if (try self.isRevoked(token, c.sub, c.iat)) return null;
        return try allocator.dupe(u8, c.sub);
    }

    fn payloadOf(self: *const AuthManager, arena: std.mem.Allocator, token: []const u8) !?Payload {
        const text = verifyHmac(self.secret, token2_domain, token) orelse return null;
        const json = try arena.alloc(u8, b64.Decoder.calcSizeForSlice(text) catch return null);
        b64.Decoder.decode(json, text) catch return null;
        return std.json.parseFromSliceLeaky(Payload, arena, json, .{ .ignore_unknown_fields = true }) catch null;
    }

    fn isRevoked(self: *AuthManager, token: []const u8, user_id: []const u8, iat: i64) !bool {
        if (self.db) |conn| {
            const t = hashHex(token);
            const u = try std.fmt.allocPrint(self.allocator, "user:{s}", .{user_id});
            defer self.allocator.free(u);
            var res = try conn.query(self.allocator, "SELECT what, until FROM \"_lyn_revoked\" WHERE what = ? OR what = ?", &.{ .{ .text = &t }, .{ .text = u } });
            defer res.deinit();
            for (res.rows.items) |*r| {
                const what = r.getText("what") orelse continue;
                // A user's row has the moment of the revocation, kept for `user_revocation_sec`
                if (!std.mem.startsWith(u8, what, "user:") or iat <= (r.getInt("until") orelse 0) - user_revocation_sec) return true;
            }
        }
        self.mu.lock();
        defer self.mu.unlock();
        if (self.revoked_tokens.contains(token)) return true;
        if (self.revoked_user_before.get(user_id)) |cut| if (iat <= cut) return true;
        return false;
    }

    /// Ten years: longer than any token should live.
    const user_revocation_sec: i64 = 3650 * 86400;

    const TokenClaims = struct { user_id: []const u8, iat: i64, exp: i64 };

    /// Checks the signature and reads `api:<user_id>:<iat>:<exp>`. The numbers are taken from the end: a user id may
    /// have colons of its own, and read from the front "eve:0:99999999999" would be user "eve" with a chosen expiry.
    fn tokenClaims(self: *const AuthManager, token: []const u8) ?TokenClaims {
        const payload = verifyHmac(self.secret, "lyn.api.token.v1", token) orelse return null;
        if (!std.mem.startsWith(u8, payload, "api:")) return null;
        const exp_at = std.mem.lastIndexOfScalar(u8, payload, ':') orelse return null;
        const iat_at = std.mem.lastIndexOfScalar(u8, payload[0..exp_at], ':') orelse return null;
        if (iat_at < 4) return null;
        return .{
            .user_id = payload[4..iat_at],
            .iat = std.fmt.parseInt(i64, payload[iat_at + 1 .. exp_at], 10) catch return null,
            .exp = std.fmt.parseInt(i64, payload[exp_at + 1 ..], 10) catch return null,
        };
    }

    /// Verifies a Bearer token's signature, expiration, and revocation status, returning `user_id`.
    pub fn verifyToken(self: *AuthManager, token: []const u8, now_sec: i64) ?[]const u8 {
        const claims = self.tokenClaims(token) orelse return null;
        if (now_sec > claims.exp) return null;
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.revoked_since_prune >= prune_every) self.pruneRevokedLocked(now_sec);
        }
        if (self.isRevoked(token, claims.user_id, claims.iat) catch true) return null;
        return claims.user_id;
    }

    fn pruneRevokedLocked(self: *AuthManager, now_sec: i64) void {
        self.revoked_since_prune = 0;
        var it = self.revoked_tokens.iterator();
        while (it.next()) |e| {
            if (now_sec <= e.value_ptr.*) continue;
            const k = e.key_ptr.*;
            self.revoked_tokens.removeByPtr(e.key_ptr);
            self.allocator.free(k);
        }
        if (self.revoked_tokens.capacity() > 0) self.revoked_tokens.rehash(std.hash_map.StringContext{});
    }

    /// Text that isn't one of our tokens is ignored: it is refused already, and would only fill memory.
    pub fn revokeToken(self: *AuthManager, token: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const exp = if (self.tokenClaims(token)) |c| c.exp else if (try self.payloadOf(arena_state.allocator(), token)) |c| c.exp else return;
        if (self.db) |conn| {
            const key = hashHex(token);
            // (300: the most leeway a check may give)
            _ = try conn.execute("INSERT INTO \"_lyn_revoked\" (what, until) VALUES (?, ?) ON CONFLICT DO NOTHING", &.{ .{ .text = &key }, .{ .int = exp +| 301 } });
        }
        self.mu.lock();
        defer self.mu.unlock();
        if (self.revoked_tokens.contains(token)) return;
        const k = try self.allocator.dupe(u8, token);
        errdefer self.allocator.free(k);
        try self.revoked_tokens.put(self.allocator, k, exp +| 301);
        self.revoked_since_prune += 1;
    }

    pub fn revokeUserTokens(self: *AuthManager, user_id: []const u8, now_sec: i64) !void {
        if (self.db) |conn| {
            const u = try std.fmt.allocPrint(self.allocator, "user:{s}", .{user_id});
            defer self.allocator.free(u);
            _ = try conn.execute("INSERT INTO \"_lyn_revoked\" (what, until) VALUES (?, ?) ON CONFLICT (what) DO UPDATE SET until = excluded.until", &.{ .{ .text = u }, .{ .int = now_sec + user_revocation_sec } });
        }
        self.mu.lock();
        defer self.mu.unlock();
        if (self.revoked_user_before.getPtr(user_id)) |v| {
            v.* = now_sec;
            return;
        }
        const k = try self.allocator.dupe(u8, user_id);
        errdefer self.allocator.free(k);
        try self.revoked_user_before.put(self.allocator, k, now_sec);
    }
};

/// Zero-dependency OAuth 2.0 + PKCE S256 provider definitions (GitHub, Google, Discord, Microsoft, OIDC).
pub const OAuthProvider = struct {
    name: []const u8,
    auth_url: []const u8,
    token_url: []const u8,
    user_info_url: []const u8,
    default_scope: []const u8,
    client_id: []const u8 = "",
    client_secret: []const u8 = "",
    redirect_uri: []const u8 = "",

    pub fn github(client_id: []const u8, client_secret: []const u8, redirect_uri: []const u8) OAuthProvider {
        return .{
            .name = "github",
            .auth_url = "https://github.com/login/oauth/authorize",
            .token_url = "https://github.com/login/oauth/access_token",
            .user_info_url = "https://api.github.com/user",
            .default_scope = "read:user user:email",
            .client_id = client_id,
            .client_secret = client_secret,
            .redirect_uri = redirect_uri,
        };
    }

    pub fn google(client_id: []const u8, client_secret: []const u8, redirect_uri: []const u8) OAuthProvider {
        return .{
            .name = "google",
            .auth_url = "https://accounts.google.com/o/oauth2/v2/auth",
            .token_url = "https://oauth2.googleapis.com/token",
            .user_info_url = "https://openidconnect.googleapis.com/v1/userinfo",
            .default_scope = "openid email profile",
            .client_id = client_id,
            .client_secret = client_secret,
            .redirect_uri = redirect_uri,
        };
    }

    pub fn discord(client_id: []const u8, client_secret: []const u8, redirect_uri: []const u8) OAuthProvider {
        return .{
            .name = "discord",
            .auth_url = "https://discord.com/api/oauth2/authorize",
            .token_url = "https://discord.com/api/oauth2/token",
            .user_info_url = "https://discord.com/api/users/@me",
            .default_scope = "identify email",
            .client_id = client_id,
            .client_secret = client_secret,
            .redirect_uri = redirect_uri,
        };
    }

    pub fn microsoft(client_id: []const u8, client_secret: []const u8, redirect_uri: []const u8) OAuthProvider {
        return .{
            .name = "microsoft",
            .auth_url = "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
            .token_url = "https://login.microsoftonline.com/common/oauth2/v2.0/token",
            .user_info_url = "https://graph.microsoft.com/oidc/userinfo",
            .default_scope = "openid email profile",
            .client_id = client_id,
            .client_secret = client_secret,
            .redirect_uri = redirect_uri,
        };
    }

    /// Generates an RFC 7636 PKCE S256 code challenge (`BASE64URL(SHA256(verifier))`).
    pub fn pkceChallengeS256(allocator: std.mem.Allocator, verifier: []const u8) ![]u8 {
        var digest: [32]u8 = undefined;
        Sha256.hash(verifier, &digest, .{});
        const enc = std.base64.url_safe_no_pad;
        const buf = try allocator.alloc(u8, enc.Encoder.calcSize(digest.len));
        _ = enc.Encoder.encode(buf, &digest);
        return buf;
    }

    /// Every query value is percent-encoded (H-31), so a state or redirect URI can't add parameters.
    pub fn authorizationUrl(self: OAuthProvider, allocator: std.mem.Allocator, state_tok: []const u8, code_verifier: []const u8) ![]u8 {
        const challenge = try pkceChallengeS256(allocator, code_verifier);
        defer allocator.free(challenge);
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        try w.writeAll(self.auth_url);
        try w.writeAll("?response_type=code&client_id=");
        try percentEncode(w, self.client_id);
        try w.writeAll("&redirect_uri=");
        try percentEncode(w, self.redirect_uri);
        try w.writeAll("&scope=");
        try percentEncode(w, self.default_scope);
        try w.writeAll("&state=");
        try percentEncode(w, state_tok);
        try w.writeAll("&code_challenge=");
        try percentEncode(w, challenge);
        try w.writeAll("&code_challenge_method=S256");
        return out.toOwnedSlice();
    }
};

/// RFC 3986 percent-encoding of everything but unreserved characters.
pub fn percentEncode(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try w.writeByte(c);
        } else {
            try w.print("%{X:0>2}", .{c});
        }
    }
}

/// A random 32-byte secret as 64 hex characters, from the OS CSPRNG (for development keys and tests).
pub fn randomSecretHex(io: std.Io) ![64]u8 {
    var raw: [32]u8 = undefined;
    try io.randomSecure(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn bytesToLowerHex(buf: []u8, bytes: []const u8) []const u8 {
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        buf[i * 2] = alphabet[b >> 4];
        buf[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return buf[0 .. bytes.len * 2];
}

test {
    _ = oauth_mod;
}

test "pbkdf2 password hashing, signed sessions, token revocation, and OAuth PKCE S256" {
    const allocator = std.testing.allocator;

    const hashed = try hashPassword(allocator, std.testing.io, "correct-horse-battery", 1000);
    defer allocator.free(hashed);
    try std.testing.expect(verifyPassword("correct-horse-battery", hashed));
    try std.testing.expect(!verifyPassword("wrong-password", hashed));

    var mgr = try AuthManager.init(allocator, "super-secret-signing-key-0123456789abcdef");
    defer mgr.deinit();

    const cookie = try mgr.createSession(std.testing.io, "u1", 3600, 1000);
    defer allocator.free(cookie);
    const sess = mgr.lookupSession(cookie, 1500).?;
    try std.testing.expectEqualStrings("u1", sess.effectiveUserId().?);

    try mgr.startImpersonation(sess, "u2");
    try std.testing.expectEqualStrings("u2", sess.effectiveUserId().?);
    mgr.stopImpersonation(sess);
    try std.testing.expectEqualStrings("u1", sess.effectiveUserId().?);

    const tok = try mgr.issueToken("u1", 3600, 1000);
    defer allocator.free(tok);
    try std.testing.expectEqualStrings("u1", mgr.verifyToken(tok, 1200).?);
    try mgr.revokeUserTokens("u1", 1000);
    try std.testing.expect(mgr.verifyToken(tok, 1200) == null);

    // RFC 7636 Appendix B test vector for PKCE S256
    const challenge = try OAuthProvider.pkceChallengeS256(allocator, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");
    defer allocator.free(challenge);
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", challenge);
}

test "secrets, session rotation and logout, password policy, OAuth encoding (H-03/H-11/H-15/H-31)" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.WeakSecret, AuthManager.init(allocator, "super-secret-signing-key"));
    try std.testing.expectError(error.WeakSecret, AuthManager.init(allocator, ""));

    const key = try randomSecretHex(std.testing.io);
    var mgr = try AuthManager.init(allocator, &key);
    defer mgr.deinit();
    const c1 = try mgr.createSession(std.testing.io, null, 3600, 1000);
    defer allocator.free(c1);
    const c2 = try mgr.regenerateSession(std.testing.io, c1, "u1", 3600, 1000);
    defer allocator.free(c2);
    try std.testing.expect(mgr.lookupSession(c1, 1001) == null);
    try std.testing.expectEqualStrings("u1", mgr.lookupSession(c2, 1001).?.user_id.?);
    try std.testing.expect(mgr.destroySession(c2));
    try std.testing.expect(mgr.lookupSession(c2, 1001) == null);

    try std.testing.expect(needsRehash("pbkdf2_sha256$1000$00$00"));
    try std.testing.expect(!needsRehash("pbkdf2_sha256$600000$00$00"));
    try std.testing.expectError(error.WeakParameters, hashPassword(allocator, std.testing.io, "pw", 1));
    // A stored hash asking for 4 billion rounds is refused instead of running for hours
    try std.testing.expect(!verifyPassword("pw", "pbkdf2_sha256$4000000000$00$0000000000000000000000000000000000000000000000000000000000000000"));

    const gh = OAuthProvider.github("id", "secret", "https://app.example/cb?x=1&y=2");
    const url = try gh.authorizationUrl(allocator, "st&evil=1", "verifier-verifier-verifier-verifier-verifier");
    defer allocator.free(url);
    try std.testing.expect(std.mem.indexOf(u8, url, "&evil=1") == null);
    try std.testing.expect(std.mem.indexOf(u8, url, "state=st%26evil%3D1") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "redirect_uri=https%3A%2F%2Fapp.example%2Fcb%3Fx%3D1%26y%3D2") != null);
}

test "a revoked token can't come back in another spelling, and a user id can't carry its own expiry (H-53)" {
    const allocator = std.testing.allocator;
    var mgr = try AuthManager.init(allocator, "super-secret-signing-key-0123456789abcdef");
    defer mgr.deinit();

    const tok = try mgr.issueToken("u1", 3600, 1000);
    defer allocator.free(tok);
    try mgr.revokeToken(tok);
    const upper = try allocator.dupe(u8, tok);
    defer allocator.free(upper);
    const dot = std.mem.lastIndexOfScalar(u8, upper, '.').?;
    _ = std.ascii.upperString(upper[dot..], upper[dot..]);
    try std.testing.expect(mgr.verifyToken(upper, 1200) == null);
    try mgr.revokeToken("not a token");
    try std.testing.expectEqual(@as(usize, 1), mgr.revoked_tokens.count());

    // Registered as "admin:0:99999999999", this user's token used to be one for "admin" that never expired
    const forged = try mgr.issueToken("admin:0:99999999999", 60, 1000);
    defer allocator.free(forged);
    try std.testing.expectEqualStrings("admin:0:99999999999", mgr.verifyToken(forged, 1010).?);
    try std.testing.expect(mgr.verifyToken(forged, 1_000_000) == null);
}

test "a password change ends the user's other sessions; expired ones are pruned (H-53)" {
    const allocator = std.testing.allocator;
    var mgr = try AuthManager.init(allocator, "super-secret-signing-key-0123456789abcdef");
    defer mgr.deinit();
    var cookies: [4][]u8 = undefined;
    for (&cookies, [_][]const u8{ "u1", "u1", "u1", "u2" }) |*c, u| c.* = try mgr.createSession(std.testing.io, u, 3600, 1000);
    defer for (cookies) |c| allocator.free(c);
    const held = mgr.lookupSession(cookies[1], 1001).?;
    try std.testing.expectEqual(@as(usize, 2), mgr.destroyUserSessions("u1", cookies[0]));
    try std.testing.expectEqualStrings("u1", held.user_id.?); // a request that has it open can still read it
    try std.testing.expect(mgr.lookupSession(cookies[0], 1001) != null);
    try std.testing.expect(mgr.lookupSession(cookies[1], 1001) == null);
    const u = (try mgr.sessionUserId(allocator, cookies[3], 1001)).?;
    defer allocator.free(u);
    try std.testing.expectEqualStrings("u2", u);
    mgr.created_since_prune = prune_every - 1;
    const late = try mgr.createSession(std.testing.io, "u3", 60, 999_999);
    defer allocator.free(late);
    try std.testing.expectEqual(@as(u32, 1), mgr.sessions.count());
}

fn loginLogout(mgr: *AuthManager) void {
    for (0..300) |_| {
        const c = mgr.createSession(std.testing.io, "other", 60, 1000) catch continue;
        _ = mgr.destroySession(c);
        mgr.allocator.free(c);
    }
}

test "a session looked up by one request survives logins and logouts of others (H-47)" {
    var mgr = try AuthManager.init(std.heap.smp_allocator, "super-secret-signing-key-0123456789abcdef");
    defer mgr.deinit();
    const cookie = try mgr.createSession(std.testing.io, "user-under-test", 3600, 1000);
    const sess = mgr.lookupSession(cookie, 1000).?;
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, loginLogout, .{&mgr});
    // A map that grows moves its values: this pointer used to point into freed memory
    var extra: std.ArrayList([]u8) = .empty;
    for (0..200) |_| try extra.append(std.heap.smp_allocator, try mgr.createSession(std.testing.io, "x", 60, 1000));
    for (threads) |t| t.join();
    try std.testing.expectEqualStrings("user-under-test", sess.user_id.?);
    try std.testing.expect(mgr.sessions.get(sess.id).? == sess);
}
