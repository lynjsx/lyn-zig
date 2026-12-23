//! Signing in with another site's account, from start to end: `start` sends the visitor there, `finish` checks what
//! comes back and asks who it is. The secrets of one sign-in (state, PKCE verifier) are in a signed cookie of ten
//! minutes, so any process of the app can finish what another started.
const std = @import("std");
const auth_mod = @import("auth.zig");
const client = @import("../http/client.zig");
const running = @import("../core/running.zig");
const outbound = @import("../core/outbound.zig");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

const cookie_name = "lyn_oauth";
const domain = "lyn.oauth.v1";
const ttl_sec = 600;

/// Who signed in, at the provider.
pub const OAuthUser = struct {
    /// The provider's own number or name for the account: keep this (with the provider's name), an address can change
    id: []const u8,
    email: []const u8 = "",
    /// Only a checked address may be matched to an account that your app already has
    email_verified: bool = false,
    name: []const u8 = "",
    avatar: []const u8 = "",
    access_token: []const u8,
    refresh_token: []const u8 = "",
};

/// The redirect to the provider: `return lyn.auth.oauthStart(req, google);` in a GET endpoint.
pub fn start(req: *Request, p: auth_mod.OAuthProvider) !Response {
    const io = running.io orelse return error.NoIo;
    if (running.secret.len == 0) return error.NoSecret;
    const a = req.allocator;
    const state = try auth_mod.randomSecretHex(io);
    const verifier = try auth_mod.randomSecretHex(io);
    const payload = try std.fmt.allocPrint(a, "{s}:{s}:{s}:{d}", .{ p.name, &state, &verifier, running.nowSec() + ttl_sec });
    defer a.free(payload);
    const signed = try auth_mod.signHmac(a, running.secret, domain, payload);
    defer a.free(signed);
    const url = try p.authorizationUrl(a, &state, &verifier);
    defer a.free(url);
    try req.setCookie(cookie_name, signed, .{ .max_age = ttl_sec, .secure = running.production or req.is_https });
    return Response.redirectExternal(a, url, 302);
}

/// In the endpoint of the provider's redirect address: who signed in. `error.OAuthStateMismatch` when this browser
/// didn't start it (or took longer than ten minutes), `error.OAuthDenied` when the visitor said no. Then find or make
/// your own user and `try lyn.auth.login(req, id)`.
pub fn finish(req: *Request, p: auth_mod.OAuthProvider) !OAuthUser {
    const io = running.io orelse return error.NoIo;
    const a = req.allocator;
    const cookie = req.cookie(cookie_name) orelse return error.OAuthStateMismatch;
    // Once: the same answer can't be used again from this browser
    try req.setCookie(cookie_name, "", .{ .max_age = 0, .secure = running.production or req.is_https });
    if (running.secret.len == 0) return error.NoSecret;
    const payload = auth_mod.verifyHmac(running.secret, domain, cookie) orelse return error.OAuthStateMismatch;
    var it = std.mem.splitScalar(u8, payload, ':');
    const name = it.next() orelse "";
    const state = it.next() orelse "";
    const verifier = it.next() orelse "";
    const until = std.fmt.parseInt(i64, it.next() orelse "", 10) catch return error.OAuthStateMismatch;
    if (!std.mem.eql(u8, name, p.name) or running.nowSec() > until) return error.OAuthStateMismatch;
    const given = req.query("state") orelse return error.OAuthStateMismatch;
    if (state.len != 64 or given.len != 64 or !std.crypto.timing_safe.eql([64]u8, state[0..64].*, given[0..64].*)) return error.OAuthStateMismatch;
    if (req.query("error") != null) return error.OAuthDenied;
    const code = req.query("code") orelse return error.OAuthDenied;
    const tokens = try exchange(a, io, p, code, verifier);
    return whoIs(a, io, p, tokens);
}

pub const Tokens = struct { access_token: []const u8, refresh_token: []const u8 = "" };

/// Tokens and personal data only travel over TLS, except to this machine (a fake in a test).
fn checkAddress(a: std.mem.Allocator, url: []const u8) !void {
    const u = try client.Url.parse(a, url);
    if (u.tls or std.ascii.eqlIgnoreCase(u.host, "localhost")) return;
    const addr = std.Io.net.IpAddress.parse(u.host, u.port) catch return error.InsecureProvider;
    if (!outbound.isLoopback(addr)) return error.InsecureProvider;
}

/// The code of the redirect for an access token. `a` should be an arena (a request's is).
pub fn exchange(a: std.mem.Allocator, io: std.Io, p: auth_mod.OAuthProvider, code: []const u8, verifier: []const u8) !Tokens {
    try checkAddress(a, p.token_url);
    const form = try client.formEncode(a, &.{
        .{ .name = "grant_type", .value = "authorization_code" },
        .{ .name = "code", .value = code },
        .{ .name = "redirect_uri", .value = p.redirect_uri },
        .{ .name = "client_id", .value = p.client_id },
        .{ .name = "client_secret", .value = p.client_secret },
        .{ .name = "code_verifier", .value = verifier },
    });
    var res = try client.request(a, io, p.token_url, .{
        .method = "POST",
        .body = form,
        .headers = &.{ .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }, .{ .name = "Accept", .value = "application/json" } },
        .max_response = 256 * 1024,
        .timeout_ms = 15_000,
        .allow_private = true,
    });
    const Answer = struct { access_token: ?[]const u8 = null, refresh_token: ?[]const u8 = null };
    const ans = res.json(Answer) catch return error.OAuthExchangeFailed;
    // (GitHub answers 200 with {"error": ...})
    if (!res.ok() or ans.access_token == null or ans.access_token.?.len == 0) {
        std.log.warn("oauth: {s} refused the code ({d})", .{ p.name, res.status });
        return error.OAuthExchangeFailed;
    }
    return .{ .access_token = ans.access_token.?, .refresh_token = ans.refresh_token orelse "" };
}

fn ask(a: std.mem.Allocator, io: std.Io, url: []const u8, token: []const u8) !std.json.Value {
    try checkAddress(a, url);
    var res = try client.get(a, io, url, .{
        .headers = &.{ .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}) }, .{ .name = "Accept", .value = "application/json" } },
        .max_response = 256 * 1024,
        .timeout_ms = 15_000,
        .allow_private = true,
    });
    if (!res.ok()) return error.OAuthUserFailed;
    return res.json(std.json.Value) catch error.OAuthUserFailed;
}

fn textOf(o: std.json.ObjectMap, names: []const []const u8) []const u8 {
    for (names) |n| if (o.get(n)) |v| if (v == .string and v.string.len > 0) return v.string;
    return "";
}

/// The account that `tokens` belongs to.
pub fn whoIs(a: std.mem.Allocator, io: std.Io, p: auth_mod.OAuthProvider, tokens: Tokens) !OAuthUser {
    const v = try ask(a, io, p.user_info_url, tokens.access_token);
    if (v != .object) return error.OAuthUserFailed;
    const o = v.object;
    var who: OAuthUser = .{ .id = textOf(o, &.{ "sub", "id" }), .access_token = tokens.access_token, .refresh_token = tokens.refresh_token };
    if (who.id.len == 0) if (o.get("id")) |n| if (n == .integer) {
        who.id = try std.fmt.allocPrint(a, "{d}", .{n.integer});
    };
    if (who.id.len == 0) return error.OAuthUserFailed;
    who.name = textOf(o, &.{ "name", "global_name", "login", "username" });
    who.avatar = textOf(o, &.{ "picture", "avatar_url" });
    who.email = textOf(o, &.{"email"});
    for ([_][]const u8{ "email_verified", "verified" }) |k| if (o.get(k)) |b| {
        if (b == .bool and b.bool) who.email_verified = true;
    };
    if (std.mem.eql(u8, p.name, "github")) {
        // The address on a GitHub profile is whatever its owner typed; this list says which one was checked
        who.email_verified = false;
        const url = try std.fmt.allocPrint(a, "{s}/emails", .{p.user_info_url});
        if (ask(a, io, url, tokens.access_token)) |list| {
            if (list == .array) for (list.array.items) |e| {
                if (e != .object) continue;
                const ok = if (e.object.get("verified")) |b| b == .bool and b.bool else false;
                const primary = if (e.object.get("primary")) |b| b == .bool and b.bool else false;
                if (ok and primary) {
                    who.email = textOf(e.object, &.{"email"});
                    who.email_verified = who.email.len > 0;
                }
            };
        } else |_| {}
    }
    return who;
}

test "an OAuth sign-in that this browser didn't start is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    running.io = std.testing.io;
    running.secret = "super-secret-signing-key-0123456789abcdef";
    defer {
        running.io = null;
        running.secret = "";
    }
    var p = auth_mod.OAuthProvider.google("id", "secret", "https://app.example/cb");
    p.token_url = "http://127.0.0.1:1/token";
    var req = try Request.init(a, "GET", "/login");
    const res = try start(&req, p);
    const loc = res.getHeader("Location").?;
    const i = std.mem.indexOf(u8, loc, "&state=").? + 7;
    const state = loc[i .. i + 64];
    const cookie = req.out_cookies.items[0];
    const value = cookie[std.mem.indexOfScalar(u8, cookie, '=').? + 1 .. std.mem.indexOfScalar(u8, cookie, ';').?];
    const T = struct {
        fn back(al: std.mem.Allocator, prov: auth_mod.OAuthProvider, st: []const u8, ck: ?[]const u8) anyerror!OAuthUser {
            var r = try Request.init(al, "GET", try std.fmt.allocPrint(al, "/cb?code=x&state={s}", .{st}));
            if (ck) |c| try r.addHeader("Cookie", try std.fmt.allocPrint(al, "lyn_oauth={s}", .{c}));
            return finish(&r, prov);
        }
    };
    try std.testing.expectError(error.OAuthStateMismatch, T.back(a, p, state, null));
    try std.testing.expectError(error.OAuthStateMismatch, T.back(a, p, "x", value));
    const forged = try std.fmt.allocPrint(a, "google:{s}:{s}:99999999999.{s}", .{ state, state, state });
    try std.testing.expectError(error.OAuthStateMismatch, T.back(a, p, state, forged));
    try std.testing.expectError(error.OAuthStateMismatch, T.back(a, auth_mod.OAuthProvider.github("i", "s", "r"), state, value));
    // The right one goes on to ask the provider (nobody answers at that port)
    if (T.back(a, p, state, value)) |_| return error.TestUnexpectedResult else |err| try std.testing.expect(err != error.OAuthStateMismatch);
    p.token_url = "http://provider.example/token";
    try std.testing.expectError(error.InsecureProvider, T.back(a, p, state, value));
}

/// A provider for tests: it answers with what `token`, `profile` and `emails` hold, and keeps what it was asked.
const TestProvider = struct {
    const App = @import("../http/app.zig").App;

    app: App,
    server: @import("../http/server.zig").TestServer,
    token: []const u8 = "{\"access_token\":\"t1\",\"refresh_token\":\"r1\"}",
    profile: []const u8 = "{}",
    emails: []const u8 = "[]",
    /// The form that the token was asked with
    form: [1024]u8 = undefined,
    form_len: usize = 0,

    fn init(self: *TestProvider, p: *auth_mod.OAuthProvider, a: std.mem.Allocator) !void {
        self.* = .{ .app = .init(std.testing.allocator), .server = undefined };
        errdefer self.app.deinit();
        try self.app.routes.add(.{ .method = "POST", .pattern = "/token", .kind = .endpoint, .name = "token", .ctx = self, .handler = giveToken });
        try self.app.routes.add(.{ .method = "GET", .pattern = "/user", .kind = .endpoint, .name = "user", .ctx = self, .handler = giveProfile });
        try self.app.routes.add(.{ .method = "GET", .pattern = "/user/emails", .kind = .endpoint, .name = "emails", .ctx = self, .handler = giveEmails });
        const port = try self.server.start(&self.app, .{ .port = 0 });
        p.token_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/token", .{port});
        p.user_info_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/user", .{port});
    }

    fn deinit(self: *TestProvider) void {
        self.server.stop();
        self.app.deinit();
    }

    fn giveToken(ctx: ?*anyopaque, req: *Request) !Response {
        const self: *TestProvider = @ptrCast(@alignCast(ctx.?));
        self.form_len = @min(req.body.len, self.form.len);
        @memcpy(self.form[0..self.form_len], req.body[0..self.form_len]);
        return Response.jsonRaw(req.allocator, 200, self.token);
    }

    fn giveProfile(ctx: ?*anyopaque, req: *Request) !Response {
        return ifKnown(req, @as(*TestProvider, @ptrCast(@alignCast(ctx.?))).profile);
    }

    fn giveEmails(ctx: ?*anyopaque, req: *Request) !Response {
        return ifKnown(req, @as(*TestProvider, @ptrCast(@alignCast(ctx.?))).emails);
    }

    fn ifKnown(req: *Request, answer: []const u8) !Response {
        const known = std.mem.eql(u8, req.header("authorization") orelse "", "Bearer t1");
        return Response.jsonRaw(req.allocator, if (known) 200 else 401, answer);
    }
};

test "who an account is at the provider: a profile without an id is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var p = auth_mod.OAuthProvider.google("id", "secret", "https://app.example/cb");
    var site: TestProvider = undefined;
    try site.init(&p, a);
    defer site.deinit();
    for ([_][2][]const u8{
        .{ "{\"sub\":\"a7\",\"id\":\"b\"}", "a7" },
        .{ "{\"id\":\"b8\"}", "b8" },
        .{ "{\"id\":7}", "7" },
        .{ "{\"sub\":\"\",\"id\":\"b9\"}", "b9" },
        .{ "{\"sub\":null,\"id\":12}", "12" },
    }) |case| {
        site.profile = case[0];
        try std.testing.expectEqualStrings(case[1], (try whoIs(a, io, p, .{ .access_token = "t1" })).id);
    }
    for ([_][]const u8{
        "{}",                         "{\"name\":\"Ada\",\"email\":\"ada@example.com\"}", "{\"id\":null}",      "{\"sub\":\"\"}", "{\"sub\":\"\",\"id\":\"\"}",
        "{\"id\":true}",              "{\"id\":[7]}",                                     "{\"id\":{\"a\":1}}", "{\"id\":1.5}",   "{\"id\":99999999999999999999999}",
        "[]",                         "[{\"id\":7}]",                                     "\"a7\"",             "null",           "",
        "<html>Not signed in</html>",
    }) |profile| {
        errdefer std.debug.print("{s}\n", .{profile});
        site.profile = profile;
        try std.testing.expectError(error.OAuthUserFailed, whoIs(a, io, p, .{ .access_token = "t1" }));
    }
    // A token that the provider doesn't know
    site.profile = "{\"id\":7}";
    try std.testing.expectError(error.OAuthUserFailed, whoIs(a, io, p, .{ .access_token = "t2" }));
}

test "a sign-in at a provider from start to end, with the address that GitHub has checked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    running.io = std.testing.io;
    running.secret = "super-secret-signing-key-0123456789abcdef";
    std.testing.log_level = .err;
    defer {
        running.io = null;
        running.secret = "";
        std.testing.log_level = .warn;
    }
    var p = auth_mod.OAuthProvider.github("the-id", "the secret", "https://app.example/cb");
    var site: TestProvider = undefined;
    try site.init(&p, a);
    defer site.deinit();
    const SignIn = struct {
        fn run(al: std.mem.Allocator, prov: auth_mod.OAuthProvider, answer: []const u8) anyerror!OAuthUser {
            var out = try Request.init(al, "GET", "/login");
            const to = (try start(&out, prov)).getHeader("Location").?;
            const at = std.mem.indexOf(u8, to, "&state=").? + 7;
            const cookie = out.out_cookies.items[0];
            var back = try Request.init(al, "GET", try std.fmt.allocPrint(al, "/cb?{s}&state={s}", .{ answer, to[at .. at + 64] }));
            try back.addHeader("Cookie", cookie[0..std.mem.indexOfScalar(u8, cookie, ';').?]);
            return finish(&back, prov);
        }
    };
    site.profile = "{\"id\":7,\"login\":\"ada\",\"name\":null,\"avatar_url\":\"https://x.example/a.png\",\"email\":\"typed@example.com\",\"email_verified\":true}";
    // Only an address of the list that is checked and the first one counts; the profile's is what its owner typed
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "[1,{\"email\":\"old@example.com\",\"verified\":true},{\"email\":\"ada@example.com\",\"primary\":true,\"verified\":true}]", "ada@example.com", true },
        .{ "[{\"email\":\"ada@example.com\",\"primary\":true,\"verified\":false},{\"email\":\"b@example.com\",\"primary\":1,\"verified\":\"true\"}]", "typed@example.com", false },
        .{ "[{\"primary\":true,\"verified\":true}]", "", false },
        .{ "{\"message\":\"Not Found\"}", "typed@example.com", false },
    }) |case| {
        site.emails = case[0];
        const who = try SignIn.run(a, p, "code=c%201");
        try std.testing.expectEqualStrings(case[1], who.email);
        try std.testing.expectEqual(case[2], who.email_verified);
        for ([_][2][]const u8{ .{ "7", who.id }, .{ "ada", who.name }, .{ "https://x.example/a.png", who.avatar }, .{ "t1", who.access_token }, .{ "r1", who.refresh_token } }) |x| try std.testing.expectEqualStrings(x[0], x[1]);
    }
    const form = site.form[0..site.form_len];
    for ([_][]const u8{ "grant_type=authorization_code", "code=c", "client_id=the-id", "client_secret=the", "code_verifier=" }) |x| try std.testing.expect(std.mem.indexOf(u8, form, x) != null);
    // The visitor said no, and a provider that refuses the code (with 200, as GitHub does)
    try std.testing.expectError(error.OAuthDenied, SignIn.run(a, p, "error=access_denied"));
    try std.testing.expectError(error.OAuthDenied, SignIn.run(a, p, "code_=x"));
    for ([_][]const u8{ "{\"error\":\"bad_verification_code\"}", "{\"access_token\":\"\"}", "{\"access_token\":null}", "no" }) |token| {
        site.token = token;
        try std.testing.expectError(error.OAuthExchangeFailed, SignIn.run(a, p, "code=x"));
    }
}
