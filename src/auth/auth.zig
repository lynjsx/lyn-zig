//! Authentication, PBKDF2-HMAC-SHA256 Password Hashing, Signed Cookie Sessions, CSRF,
//! Stateless HMAC-SHA256 API Tokens, Gates (delegating to Granular RBAC), and OAuth 2.0 PKCE S256.
const std = @import("std");
const perms_mod = @import("permissions.zig");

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
pub fn hashPassword(allocator: std.mem.Allocator, io: std.Io, password: []const u8, rounds: u32) ![]u8 {
    var salt: [16]u8 = undefined;
    io.random(&salt);
    return hashPasswordWithSalt(allocator, password, &salt, rounds);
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

pub const AuthManager = struct {
    allocator: std.mem.Allocator,
    secret: []u8,
    permissions: ?*perms_mod.Permissions = null,
    sessions: std.StringHashMapUnmanaged(SessionData) = .empty,
    revoked_tokens: std.StringHashMapUnmanaged(void) = .empty,
    revoked_user_before: std.StringHashMapUnmanaged(i64) = .empty,
    gates: std.StringHashMapUnmanaged(struct { fn_ptr: GateFn, ctx: ?*anyopaque }) = .empty,

    pub fn init(allocator: std.mem.Allocator, secret: []const u8) !AuthManager {
        return .{
            .allocator = allocator,
            .secret = try allocator.dupe(u8, secret),
        };
    }

    pub fn deinit(self: *AuthManager) void {
        self.allocator.free(self.secret);
        var sit = self.sessions.iterator();
        while (sit.next()) |e| e.value_ptr.deinit(self.allocator);
        self.sessions.deinit(self.allocator);

        var rtit = self.revoked_tokens.keyIterator();
        while (rtit.next()) |k| self.allocator.free(k.*);
        self.revoked_tokens.deinit(self.allocator);

        var ruit = self.revoked_user_before.keyIterator();
        while (ruit.next()) |k| self.allocator.free(k.*);
        self.revoked_user_before.deinit(self.allocator);

        self.gates.deinit(self.allocator);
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

    pub fn createSession(self: *AuthManager, io: std.Io, user_id: ?[]const u8, ttl_sec: i64, now_sec: i64) ![]u8 {
        var sid_raw: [24]u8 = undefined;
        io.random(&sid_raw);
        const sid_hex = std.fmt.bytesToHex(sid_raw, .lower);

        var csrf_raw: [16]u8 = undefined;
        io.random(&csrf_raw);
        const csrf_hex = std.fmt.bytesToHex(csrf_raw, .lower);

        const sid = try self.allocator.dupe(u8, &sid_hex);
        errdefer self.allocator.free(sid);

        try self.sessions.put(self.allocator, sid, .{
            .id = sid,
            .user_id = if (user_id) |u| try self.allocator.dupe(u8, u) else null,
            .csrf_token = try self.allocator.dupe(u8, &csrf_hex),
            .expires_at_sec = now_sec + ttl_sec,
        });

        return signHmac(self.allocator, self.secret, "lyn.session.v1", sid);
    }

    pub fn lookupSession(self: *AuthManager, signed_cookie: []const u8, now_sec: i64) ?*SessionData {
        const sid = verifyHmac(self.secret, "lyn.session.v1", signed_cookie) orelse return null;
        const sess = self.sessions.getPtr(sid) orelse return null;
        if (now_sec > sess.expires_at_sec) return null;
        return sess;
    }

    pub fn startImpersonation(self: *AuthManager, sess: *SessionData, target_user_id: []const u8) !void {
        if (sess.impersonating_user_id) |old| self.allocator.free(old);
        sess.impersonating_user_id = try self.allocator.dupe(u8, target_user_id);
    }

    pub fn stopImpersonation(self: *AuthManager, sess: *SessionData) void {
        if (sess.impersonating_user_id) |old| {
            self.allocator.free(old);
            sess.impersonating_user_id = null;
        }
    }

    pub fn pruneExpired(self: *AuthManager, now_sec: i64) usize {
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            if (now_sec > e.value_ptr.expires_at_sec) {
                to_remove.append(self.allocator, e.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |k| {
            if (self.sessions.fetchRemove(k)) |kv| {
                var s = kv.value;
                s.deinit(self.allocator);
            }
        }
        return to_remove.items.len;
    }

    /// Issues a stateless HMAC-SHA256 Bearer API token (`api:<user_id>:<iat>:<exp>.<sig>`).
    pub fn issueToken(self: *AuthManager, user_id: []const u8, ttl_sec: i64, now_sec: i64) ![]u8 {
        const payload = try std.fmt.allocPrint(self.allocator, "api:{s}:{d}:{d}", .{
            user_id, now_sec, now_sec + ttl_sec,
        });
        defer self.allocator.free(payload);
        return signHmac(self.allocator, self.secret, "lyn.api.token.v1", payload);
    }

    /// Verifies a Bearer token's signature, expiration, and revocation status, returning `user_id`.
    pub fn verifyToken(self: *const AuthManager, token: []const u8, now_sec: i64) ?[]const u8 {
        if (self.revoked_tokens.contains(token)) return null;
        const payload = verifyHmac(self.secret, "lyn.api.token.v1", token) orelse return null;
        var it = std.mem.splitScalar(u8, payload, ':');
        const tag = it.next() orelse return null;
        if (!std.mem.eql(u8, tag, "api")) return null;
        const uid = it.next() orelse return null;
        const iat_s = it.next() orelse return null;
        const exp_s = it.next() orelse return null;
        const iat = std.fmt.parseInt(i64, iat_s, 10) catch return null;
        const exp = std.fmt.parseInt(i64, exp_s, 10) catch return null;
        if (now_sec > exp) return null;
        if (self.revoked_user_before.get(uid)) |cut| {
            if (iat <= cut) return null;
        }
        return uid;
    }

    pub fn revokeToken(self: *AuthManager, token: []const u8) !void {
        if (self.revoked_tokens.contains(token)) return;
        const k = try self.allocator.dupe(u8, token);
        try self.revoked_tokens.put(self.allocator, k, {});
    }

    pub fn revokeUserTokens(self: *AuthManager, user_id: []const u8, now_sec: i64) !void {
        if (self.revoked_user_before.getPtr(user_id)) |v| {
            v.* = now_sec;
            return;
        }
        const k = try self.allocator.dupe(u8, user_id);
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

    pub fn authorizationUrl(self: OAuthProvider, allocator: std.mem.Allocator, state_tok: []const u8, code_verifier: []const u8) ![]u8 {
        const challenge = try pkceChallengeS256(allocator, code_verifier);
        defer allocator.free(challenge);
        return std.fmt.allocPrint(
            allocator,
            "{s}?response_type=code&client_id={s}&redirect_uri={s}&scope={s}&state={s}&code_challenge={s}&code_challenge_method=S256",
            .{ self.auth_url, self.client_id, self.redirect_uri, self.default_scope, state_tok, challenge },
        );
    }
};

fn bytesToLowerHex(buf: []u8, bytes: []const u8) []const u8 {
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        buf[i * 2] = alphabet[b >> 4];
        buf[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return buf[0 .. bytes.len * 2];
}

test "pbkdf2 password hashing, signed sessions, token revocation, and OAuth PKCE S256" {
    const allocator = std.testing.allocator;

    const hash = try hashPassword(allocator, std.testing.io, "correct-horse-battery", 1000);
    defer allocator.free(hash);
    try std.testing.expect(verifyPassword("correct-horse-battery", hash));
    try std.testing.expect(!verifyPassword("wrong-password", hash));

    var mgr = try AuthManager.init(allocator, "super-secret-signing-key");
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
