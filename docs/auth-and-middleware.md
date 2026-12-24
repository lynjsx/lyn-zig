# Config, Validation, Auth, OAuth 2.0 & Middleware

## What You'll Learn

Security is not an afterthought you bolt on the night before launch. Lyn-Zig provides five integrated, zero-dependency security modules out of the box:

1. **`.env` & Hierarchical `Config` (`src/config/env.zig`)** — variable interpolation (`${VAR:-default}`), typed getters, and automatic secret redaction in Lyn Studio.
2. **Fail-Closed `Validator` (`src/validation/validator.zig`)** — 19+ declarative rules returning structured HTTP `422` JSON and stripping unvalidated keys.
3. **Authentication (`src/auth/auth.zig`)** — PBKDF2-HMAC-SHA256 password hashing, HMAC-signed cookie sessions + impersonation, revocable Bearer API tokens, and authorization gates delegating to Granular RBAC.
4. **OAuth 2.0 with PKCE S256 (`OAuthProvider`)** — built-in GitHub, Google, Discord, and Microsoft providers following RFC 7636.
5. **HTTP Middleware & Directives (`src/http/middleware.zig`)** — `Pipeline`, default `SecurityHeaders`, `Cors`, `verifySameOrigin` CSRF defense, thread-safe `RateLimiter`, and fail-closed `//lyn:auth` / `//lyn:permission` guards.

### Plain-English Mental Model: Defense in Depth

Think of your server as a building with several locked doors:

1. **Default security headers** go on every response (`X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy`, `Cross-Origin-Opener-Policy`, and HSTS if you turn it on), and the **Middleware Pipeline** adds CORS rules.
2. **CSRF / Same-Origin Guard** blocks malicious cross-site forms from invoking your RPCs or `POST` endpoints.
3. **Rate Limiter** stops brute-force login bots with HTTP `429 Too Many Requests` + `Retry-After`.
4. **Auth & Gates** verify *who* the caller is (via signed session cookie or Bearer token) and *what* they are allowed to do (via `AuthManager.can` + `Permissions`).
5. **Validator** verifies every incoming field before it ever reaches SQLite.

---

## Step 1: `.env` Loader & Automatic Secret Masking (`lyn.env`)

Create a `.env` file at your project root (and add `.env` to `.gitignore` so secrets never enter Git!):

```bash
# .env
export APP_NAME="SprintFlow"
APP_ENV=development # "production" turns on production mode (see standalone.md)
APP_PORT=8080 # inline comments supported when unquoted
APP_DEBUG=true
APP_URL="http://127.0.0.1:${APP_PORT:-3000}"
# At least 32 random bytes: `openssl rand -hex 32` (`lynz new` writes one for you)
APP_KEY=b163ec3148d6f8b9847fb5d5b7138d6eb6f3a4ec7d2d0c6569a6081398d839c8
DB_PASSWORD="super-secret-password"
```

Load and read typed values in Zig (`src/config/env.zig`):

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn loadSettings(allocator: std.mem.Allocator, io: std.Io) !void {
    var env = lyn.env.Env.init(allocator);
    defer env.deinit();
    try env.loadFile(io, ".env");

    const app_name = env.getOr("APP_NAME", "Lyn-Zig App");
    const port = env.getInt("APP_PORT", 8080);
    const debug = env.getBool("APP_DEBUG", false);
    const secret = try env.require("APP_KEY"); // returns error.MissingRequiredEnvVar if unset/empty

    // Secret redaction: keys containing SECRET, PASSWORD, PASS, TOKEN, KEY, PRIVATE, CREDENTIAL, DSN, or AUTH
    // automatically mask to "••••••••" in Lyn Studio!
    const safe_display = lyn.env.Env.maskedValue("DB_PASSWORD", env.getOr("DB_PASSWORD", ""));
    _ = .{ app_name, port, debug, secret, safe_display };

    // Optional dot-notation hierarchical Config store
    var cfg = lyn.env.Config.init(allocator);
    defer cfg.deinit();
    try cfg.set("app.name", app_name);
    const name_from_cfg = cfg.getOr("app.name", "Default");
    _ = name_from_cfg;
}
```

---

## Step 2: Fail-Closed Request Validation (`lyn.validator`)

Every rule string is pipe-delimited (for example `"required|int|min:18|max:120"`). `validate()` returns a `ValidationOutcome` containing:

- `outcome.ok()` — `true` if `outcome.errors.items.len == 0`.
- `outcome.validated` — map containing **only** fields listed in `rules` that passed (blocking mass-assignment!).
- `outcome.toErrorJson(allocator)` — produces `{"error":"Validation failed","errors":{"email":"email must be a valid email address"}}` for HTTP `422`.

```zig
var outcome = try lyn.validator.validate(allocator, &.{
    .{ .name = "email", .value = email },
    .{ .name = "password", .value = password },
    .{ .name = "password_confirmation", .value = password_confirm },
    .{ .name = "age", .value = age_str },
    .{ .name = "role", .value = role },
}, &.{
    .{ .field = "email", .rules = "required|email" },
    .{ .field = "password", .rules = "required|string|min:10|confirmed" },
    .{ .field = "age", .rules = "required|int|between:13,120" },
    .{ .field = "role", .rules = "required|in:member,lead,admin" },
});
defer outcome.deinit();

if (!outcome.ok()) {
    const json = try outcome.toErrorJson(allocator);
    defer allocator.free(json);
    return lyn.Response.jsonRaw(allocator, 422, json);
}
```

### All Supported Validation Rules (`src/validation/validator.zig`)

| Rule | Behavior |
| --- | --- |
| `required` | Rejects `null`, empty, or whitespace-only values. |
| `nullable` | Allows missing/empty values and skips remaining rules when empty. |
| `string` | Validates string field presence. |
| `int` / `integer` | A whole number in digits that an `i64` holds; switches `min`/`max`/`between` to numeric comparison. |
| `numeric` | Plain finite decimal (`-12`, `3.5`, `1e3`); `nan`, `inf`, hex and `_` are refused. Switches `min`/`max`/`between` to numeric comparison. |
| `bool` / `boolean` | Accepts `true`, `false`, `1`, `0` (case-insensitive). |
| `email` | At most 254 bytes, valid UTF-8. Local part 1-64 bytes with no spaces, control characters (NUL, CR, LF, tab), `"(),:;<>@[\]`, or leading, trailing or double dots; then one `@` and a domain of at least two labels, each 1-63 letters, digits or hyphens (not at either end; non-ASCII letters allowed). |
| `url` | `http://` or `https://` with a host, and no space or line break. |
| `alpha` / `alpha_num` | ASCII letters only, or ASCII letters and digits only. |
| `uuid` | Validates 36-character canonical hex UUID (`8-4-4-4-12`). |
| `date` | ISO `YYYY-MM-DD` that exists on the calendar: `year >= 1900`, month `1..12`, and a day that month has (`2025-02-30` and `2025-02-29` are refused, `2024-02-29` passes). |
| `min:N` / `max:N` | Minimum or maximum numeric value (for `int`/`numeric`) or character length (for strings). |
| `between:lo,hi` | Numeric value or string length must lie within `[lo, hi]`. |
| `in:a,b,c` / `not_in:a,b` | Whitelist or blacklist of exact comma-separated values. |
| `confirmed` | Must match companion field `<field>_confirmation`. |
| `starts_with:p` / `ends_with:s` | Required prefix or suffix match. |
| Any unknown rule | **Fails closed** by returning `error.UnknownValidationRule` (never silently passes!). |

---

## Users in a `lynz` Project

Say in the setup which table has the users. From then on `//lyn:auth`, `//lyn:permission`, `permission="..."` and `isAllowed(...)` in browser code are about the signed-in user. In development, Studio lets you [act as one of them](studio.md#acting-as-another-account).

```zig
pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    try s.useUsers(.{}); // table `users`, with the columns id, email and password
    try s.permissions.createRole("editor", "Editor", "");
    try s.permissions.setRolePermissions("editor", &.{"notes.*"});
}
```

Other names are options: `.{ .table = "members", .login = "username", .password = "password_hash", .active = "enabled" }`. The password column holds `try lyn.auth.hash(allocator, password)`. Give a user a role with `s.permissions.assignRoleToUser(user_id, "editor")` or on the Access Control tab of Lyn Admin.

### Sign in and out

```zig
// ui/pages/login.lynz
const lyn = @import("lyn");

pub fn signIn(req: *lyn.Request, email: []const u8, password: []const u8) !bool {
    return lyn.auth.attempt(req, email, password);
}

pub fn signOut(req: *lyn.Request) !void {
    try lyn.auth.logout(req);
}

pub fn LoginPage() lyn.Node {
    var email = lyn.state("");
    var password = lyn.state("");
    var wrong = lyn.state(false);
    return (
        <form onSubmit={(e) => { e.preventDefault(); if (signIn(email, password)) lyn.navigate("/account") else wrong = true; }}>
            <input type="email" value={email} onInput={(e) => email = e.target.value} />
            <input type="password" value={password} onInput={(e) => password = e.target.value} />
            <button>Sign in</button>
            {if (wrong) <p>Wrong email or password</p> else null}
        </form>
    );
}
```

`attempt` checks the password, starts a new session and sets its cookie. It allows ten tries a minute for an address and account (then `error.TooManyAttempts`, which the visitor gets as a `429`), and takes as long for an unknown account as for a wrong password. To sign in a user you identified in another way, call `lyn.auth.login(req, user_id)`.

### The current user

```zig
// ui/pages/account.lynz
const lyn = @import("lyn");

const User = struct { id: i64, email: []const u8 };

//lyn:auth redirect=/login
pub fn AccountPage(req: *lyn.Request) !lyn.Node {
    const me = try lyn.auth.user(User, req) orelse return error.SignedOut;
    return (
        <main>
            <h1>{me.email}</h1>
            <a href="/notes" permission="notes.edit">Notes</a>
        </main>
    );
}
```

`lyn.auth.user(T, req)` reads the user's row into your struct: leave the password out of it. `req.user_id` is the id alone, and `lyn.auth.check(req, "notes.edit")` asks for a permission in server code.

Sessions are in the database: they survive a restart and work in every process of the app.

### Tokens for an API

```zig
//lyn:auth
pub fn apiToken(allocator: std.mem.Allocator, req: *lyn.Request) ![]u8 {
    const auth = lyn.running.auth() orelse return error.NoUsers;
    return auth.issueTokenOf(allocator, lyn.running.io.?, req.user_id.?, .{ .type = "api", .ttl_sec = 30 * 86400 }, lyn.running.nowSec());
}
```

A request with `Authorization: Bearer <token>` of type `"api"` is signed in as that user. A token of another type (`"invite"`, `"download"`) or for an `.audience` is not; check it yourself with `auth.verifyTokenOf(allocator, token, .{ .type = "invite", .leeway_sec = 30 }, now)`.

### Sign in with GitHub, Google, Discord or Microsoft

```zig
// ui/api/oauth.lynz
const lyn = @import("lyn");

fn github() lyn.auth.OAuthProvider {
    return .github(
        lyn.running.setting("GITHUB_CLIENT_ID") orelse "",
        lyn.running.setting("GITHUB_CLIENT_SECRET") orelse "",
        "https://myapp.example/auth/github/callback",
    );
}

//lyn:route GET /auth/github
pub fn githubStart(req: *lyn.Request) !lyn.Response {
    return lyn.auth.oauthStart(req, github());
}

//lyn:route GET /auth/github/callback
pub fn githubBack(req: *lyn.Request) !lyn.Response {
    const who = try lyn.auth.oauthFinish(req, github());
    if (!who.email_verified) return error.EmailNotVerified;
    const conn = try lyn.db.default();
    const found = try conn.query(req.allocator, "SELECT id FROM users WHERE email = ?", &.{.{ .text = who.email }});
    const User = struct { id: i64 };
    const user = try found.firstAs(User, req.allocator) orelse return error.NoAccount;
    try lyn.auth.login(req, try @import("std").fmt.allocPrint(req.allocator, "{d}", .{user.id}));
    return lyn.Response.redirect(req.allocator, "/account", 303);
}
```

`oauthStart` sends the visitor to the provider, with PKCE and a state that only this browser can answer. `oauthFinish` checks it, exchanges the code and reads who it is. Match an account by `who.email` only when `who.email_verified`; better, store `who.id`.

---

## Step 3: Password Hashing, Signed Sessions, Bearer Tokens & Gates (`lyn.auth`)

The parts below are what the sections above use. Use them directly in a binary of your own.

Never store plaintext passwords or use fast hashes like MD5/SHA-256 directly. Lyn-Zig uses **PBKDF2-HMAC-SHA256** with a random 16-byte salt and constant-time comparison (`std.crypto.timing_safe.eql`). `hashPasswordDefault` uses 600,000 rounds (`lyn.auth.default_password_rounds`); a stored hash with fewer than 1,000 or more than 10,000,000 rounds never verifies, so a tampered hash can't make a login run for minutes.

```zig
const std = @import("std");
const lyn = @import("lyn");

fn isOwnerGate(_: ?*anyopaque, user_id: []const u8, _: []const u8) bool {
    return std.mem.eql(u8, user_id, "founder-1");
}

pub fn authWalkthrough(
    allocator: std.mem.Allocator,
    io: std.Io,
    perms: *lyn.permissions.Permissions,
    now_sec: i64,
) !void {
    // 1. Hash & verify passwords (format: pbkdf2_sha256$<rounds>$<salt_hex>$<dk_hex>)
    const hash = try lyn.auth.hashPasswordDefault(allocator, io, "s3cure-student-pass!");
    defer allocator.free(hash);
    if (!lyn.auth.verifyPassword("s3cure-student-pass!", hash)) return error.BadPassword;
    // After a successful login: if the hash used other settings, store a fresh hashPasswordDefault(...)
    if (lyn.auth.needsRehash(hash)) {
        // save a new hash for this user here
    }
    // Login for an email that doesn't exist? Still spend the same time, so attackers
    // can't find out which emails have accounts by timing the response:
    //   lyn.auth.verifyDummy(password); return error.BadPassword;

    // 2. Initialize AuthManager and connect Granular RBAC Permissions.
    //    The secret must be at least 32 bytes (error.WeakSecret otherwise): use APP_KEY.
    var mgr = try lyn.auth.AuthManager.init(allocator, "app-secret-at-least-32-bytes-long");
    defer mgr.deinit();
    mgr.attachPermissions(perms);

    // 3. Register a custom Gate (checked first; falls back to Permissions.allowed)
    try mgr.defineGate("billing.close_account", isOwnerGate, null);
    const allowed_close = mgr.can("founder-1", "billing.close_account"); // true
    const allowed_task = mgr.can("user-42", "tasks.view");               // delegates to RBAC
    _ = .{ allowed_close, allowed_task };

    // 4. Signed cookie sessions + dev/support impersonation
    const signed_cookie = try mgr.createSession(io, "user-42", 86400, now_sec);
    defer allocator.free(signed_cookie);

    // `sess` stays valid for the rest of this request, even if another request logs the user out
    if (mgr.lookupSession(signed_cookie, now_sec + 60)) |sess| {
        // effectiveUserId() returns impersonating_user_id orelse user_id
        try mgr.startImpersonation(sess, "user-99");
        std.debug.assert(std.mem.eql(u8, sess.effectiveUserId().?, "user-99"));
        mgr.stopImpersonation(sess);
    }

    // On login or any privilege change, rotate the session id: the old cookie stops working
    const rotated_cookie = try mgr.regenerateSession(io, signed_cookie, "user-42", 86400, now_sec);
    defer allocator.free(rotated_cookie);
    // On logout, end the session on the server (not only by clearing the browser cookie)
    _ = mgr.destroySession(rotated_cookie);
    // After a password change, end all of the user's sessions except this one (null: all of them)
    _ = mgr.destroyUserSessions("user-42", rotated_cookie);
    _ = mgr.pruneExpired(now_sec + 90000);

    // 5. Stateless HMAC-SHA256 Bearer API tokens with instant revocation
    const api_token = try mgr.issueToken("user-42", 3600, now_sec);
    defer allocator.free(api_token);

    const uid = mgr.verifyToken(api_token, now_sec + 100); // ?"user-42"
    _ = uid;

    // Revoke a single token or every token issued for a user before now_sec
    try mgr.revokeToken(api_token);
    try mgr.revokeUserTokens("user-42", now_sec + 200);
}
```

---

## Step 4: The OAuth Redirect by Hand (`OAuthProvider`)

In a `lynz` project, `oauthStart` and `oauthFinish` (above) do all of this.

PKCE (Proof Key for Code Exchange, RFC 7636) prevents authorization-code interception attacks even on public or mobile clients. Lyn-Zig includes built-in constructors for **GitHub**, **Google**, **Discord**, and **Microsoft** (and you can fill in an `OAuthProvider` for another one; there is no OpenID Connect discovery):

```zig
const gh = lyn.auth.OAuthProvider.github(
    env.getOr("GITHUB_CLIENT_ID", ""),
    env.getOr("GITHUB_CLIENT_SECRET", ""),
    "https://myapp.example/auth/github/callback",
);
// Also available:
// lyn.auth.OAuthProvider.google(id, secret, redirect_uri)
// lyn.auth.OAuthProvider.discord(id, secret, redirect_uri)
// lyn.auth.OAuthProvider.microsoft(id, secret, redirect_uri)

// Generate PKCE S256 challenge = BASE64URL(SHA256(verifier)) and redirect URL
// (every query value is percent-encoded, so a strange state can't add parameters)
const url = try gh.authorizationUrl(allocator, state_csrf_token, code_verifier);
defer allocator.free(url);
// The provider lives on another site, so use redirectExternal:
// Response.redirect only accepts local paths like "/dashboard" and returns error.UnsafeRedirect otherwise
return lyn.Response.redirectExternal(req.allocator, url, 302);
```

Store `state_csrf_token` and `code_verifier` in the user's `HttpOnly` session before redirecting, and verify `state` on callback before exchanging the code.

If the login opens in a **popup** that talks back through `window.opener`, relax the default `Cross-Origin-Opener-Policy` header (see Step 5): `app.security_headers.?.cross_origin_opener_policy = "same-origin-allow-popups";`.

---

## Step 5: Security Headers, Middleware Pipeline, CORS & Rate Limiting

`lyn.App` sends four security headers on **every** response without any setup (`app.security_headers`, on by default):

| Header | Default | Why |
| --- | --- | --- |
| `X-Content-Type-Options` | `nosniff` | The browser must trust your `Content-Type` instead of guessing. |
| `X-Frame-Options` | `SAMEORIGIN` | Other sites can't put your pages in an `<iframe>` (clickjacking). |
| `Referrer-Policy` | `strict-origin-when-cross-origin` | Full URLs (with tokens in them) don't leak to other sites. |
| `Cross-Origin-Opener-Policy` | `same-origin` | A page you open in a popup can't script your window. |

If your handler already set one of these headers, Lyn keeps yours. Content-Security-Policy and HSTS are opt-in:

```zig
app.security_headers = .{
    .content_security_policy = "default-src 'self'",
    .hsts_max_age = 31536000, // only sent on HTTPS requests (see app.trusted_proxies in standalone.md)
};
// Drop a single header by setting its field to null, or turn all of them off:
// app.security_headers = null;
```

Attach other global middleware to `lyn.App` using `app.use(...)`:

```zig
var cors = lyn.middleware.Cors{
    .allowed_origins = &.{"https://app.example.com"},
    .allow_credentials = true,
    .max_age = 86400,
};
try app.use("Cors", lyn.middleware.Cors.handle, &cors);
```

A middleware is a plain function, `lyn.middleware.MiddlewareFn`:

```zig
fn (ctx: ?*anyopaque, req: *lyn.Request, next: lyn.middleware.NextFn, next_ctx: ?*anyopaque) anyerror!lyn.Response
```

`ctx` is the pointer you gave `app.use` (keep what it points to alive as long as the app). Call `next(next_ctx, req)` to go on to the next middleware and then the route, or return a response of your own to stop there. Middleware runs on every request, in the order you added it, before routing.

#### A session middleware that sets `req.user_id`

`.auth_required` routes, `//lyn:auth`, and RPC guards check `req.user_id`. In a `lynz` project `s.useUsers` sets it. In a binary of your own, a middleware reads your session cookie and sets it. This example is compiled and tested in `src/http/docs_examples.zig` (a request without the cookie gets `401`, `POST /login` sets it, and then `/secret` answers `secret for ada`):

```zig
/// What the session middleware needs: the AuthManager that made the cookies, and the Io for the clock.
const Sessions = struct {
    mgr: *lyn.auth.AuthManager,
    io: std.Io,
};

/// A middleware: `fn (ctx, req, next, next_ctx) anyerror!lyn.Response` (`lyn.middleware.MiddlewareFn`).
/// Call `next(next_ctx, req)` to go on to the route, or return a response of your own to stop there.
/// This one reads the session cookie and sets `req.user_id`, which `.auth_required`, `//lyn:auth` and guards check.
fn sessionMiddleware(ctx: ?*anyopaque, req: *lyn.Request, next: lyn.middleware.NextFn, next_ctx: ?*anyopaque) anyerror!lyn.Response {
    const s: *Sessions = @ptrCast(@alignCast(ctx.?));
    if (req.cookie("session")) |cookie| {
        const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
        // A copy in the request's arena: it lives as long as the request
        req.user_id = try s.mgr.sessionUserId(req.allocator, cookie, now);
    }
    return next(next_ctx, req);
}

fn login(ctx: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const s: *Sessions = @ptrCast(@alignCast(ctx.?));
    // ... check the password first (lyn.auth.verifyPassword) ...
    const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
    const cookie = try s.mgr.createSession(s.io, "ada", 8 * 3600, now);
    defer s.mgr.allocator.free(cookie);
    var res = try lyn.Response.redirect(req.allocator, "/secret", 303);
    try res.setCookie("session", cookie, .{ .max_age = 8 * 3600 }); // HttpOnly, SameSite=Lax; add .secure = true on HTTPS
    return res;
}

fn secret(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const body = try std.fmt.allocPrint(req.allocator, "secret for {s}", .{req.user_id.?});
    return lyn.Response.text(req.allocator, 200, body);
}

fn wireSessions(app: *lyn.App, sessions: *Sessions) !void {
    try app.use("Sessions", sessionMiddleware, sessions); // every request, before routing
    try app.routes.addEndpoint("POST", "/login", "login", login, sessions);
    try app.routes.add(.{ .method = "GET", .pattern = "/secret", .kind = .page, .name = "secret", .handler = secret, .auth_required = true });
}
```

`sessionUserId` returns `null` for a missing, tampered, expired or revoked cookie, so `req.user_id` stays `null` and protected routes answer `401`.

The answer names the caller's own origin when it is on the list, and always carries `Vary: Origin`, so a shared cache can't give one site's answer to another.

With `.allow_credentials = true`, a `"*"` entry in `allowed_origins` never matches: list your real origins. (Otherwise every website could make logged-in requests and read the answers.)

`RateLimiter` keeps its memory bounded: expired buckets are swept every 1,024 hits and at most 100,000 buckets are kept (the oldest are dropped first). Route, server function and admin login limits count an IPv6 /64 network as one address, because one customer usually has a whole /64.

Responses for one user (a `Cookie` or `Authorization` header on the request, `req.user_id`, or a new cookie) get `Cache-Control: private, no-cache` unless your handler sets its own, so a CDN does not keep them.

Note that `lyn.App.handle` runs **Admin Console (`/_lyn/admin`)** and **Lyn Studio (`/_lyn/studio`)** outside global CORS middleware so Admin can enforce its own stricter `X-Frame-Options: DENY` and zero-CORS rules.

### Route & RPC Directives in `.lynz` (`src/compiler/directives.zig`)

Attach any combination of security directives directly above a `pub fn` (both `//lyn:...` and `/// @...` syntax work):

| Directive | Example | Effect |
| --- | --- | --- |
| `//lyn:auth` | `//lyn:auth admin redirect=/login` | Requires signed-in user (and optional ability). Redirects pages (`302`) or returns `401`/`403` JSON on APIs and RPCs. `redirect=` must be a local path such as `/login`. |
| `//lyn:permission` | `//lyn:permission tasks.delete label="Delete Tasks" group="Tasks"` | The page, endpoint or server function needs this permission (one per function; `a\|b` means either). With `enforce=false` it only lists the key in the Admin Console. |
| `//lyn:ratelimit` | `//lyn:ratelimit 10 60 key=login` | Limits calls to `max` requests per `decay` seconds per IP, returning HTTP `429` + `Retry-After`. |
| `//lyn:middleware` | `//lyn:middleware AuditLog,Cors` | Runs named middlewares around a page, endpoint or server function. Register each with `app.defineMiddleware("AuditLog", handler, ctx)`; a name nobody registered fails the request, and the app's start names it. |

In your own binary the directives become fields of `RouteEntry` and `RpcEntry` (`auth_required`, `auth_ability`, `permission_key`, `rate_limit_max`, `middlewares`). `lynz serve` sets them itself.

**A guard that could not run is a compile error (`LYNZ011`)**: a misspelled directive (`//lyn:auht`), a line that only looks like one (`//lyn-auth admin`, `// @lyn:auth`), a blank line between it and the function, a second `//lyn:auth`, an option or constant it can't read (`//lyn:ratelimit LOGIN_LIMIT 60`), or a guard on a layout, a `NotFound` page or a component that isn't a page. For those, put the guard on the page, or `permission="key"` on the element.

### Guards Fail Closed: Register One with `app.rpc.setGuard`

Lyn can check "is someone signed in?" by itself. But to check an **ability** (`//lyn:auth admin`) or a **permission** (`//lyn:permission tasks.delete`) it needs your code: a guard. If a route or RPC asks for an ability or permission and **no guard is registered**, Lyn denies the call (`401` without a user, `403` with one) and logs `needs an ability/permission but no guard is registered`. It never quietly lets the call through. A guard on a page protects the page, not the server functions in the same file: give those their own.

**Guards check calls from outside** (a browser request to a page, endpoint or server function). When your own Zig code calls a guarded function, for example a page that calls `listOrders()` while it renders, the function simply runs: check the permission in the page, or in the function. `lynz check` warns about a guarded function that no page calls from the browser and that has no route.

One guard covers both RPCs and routes. It is called for every RPC, so return `true` when nothing is required:

```zig
fn rbacGuard(
    ctx: ?*anyopaque,
    req: *const lyn.Request,
    _: []const u8, // function or route name
    auth_required: bool,
    ability: ?[]const u8,
    permission: ?[]const u8,
) bool {
    const mgr: *const lyn.auth.AuthManager = @ptrCast(@alignCast(ctx.?));
    const uid = req.user_id orelse return !auth_required and ability == null and permission == null;
    if (ability) |a| if (!mgr.can(uid, a)) return false;
    if (permission) |p| if (!mgr.can(uid, p)) return false;
    return true;
}

// In the project's setup (projects.md#the-apps-setup-bootstrap), or in a hand-written app's main,
// after AuthManager and Permissions are ready:
s.app.rpc.setGuard(rbacGuard, &auth_mgr);
```

### CSRF: Only a Real Bearer Token Skips the Check

Browser RPCs send `X-Lyn-Rpc: 1` and pass the same-origin check. A non-browser client (a mobile app, a script) may skip both by sending `Authorization: Bearer <token>`, where the token is at least 16 characters. Any other `Authorization` value (`Basic …`, a bare token, `x`) no longer skips anything, because browsers can attach Basic credentials to cross-site requests on their own.

---

## Where Does Each Line Run?

| Security Layer | Runs On | Notes |
| --- | --- | --- |
| `Env`, `Validator`, `AuthManager`, `OAuthProvider`, `Pipeline`, `RateLimiter` | Native Zig Server ONLY | All secrets, hashes, HMAC signing keys, and rate buckets live strictly in server RAM. |
| `permission="..."` / `isAllowed("perm")` | On the server / in browser event handlers | The browser receives only the user's granted permission names (`<meta name="lyn-permissions">`) for UI visibility; server enforces authorization independently on every RPC and endpoint. |

### What Reaches the Browser (Security)

- Cookies issued by `Response.setCookie` default to `HttpOnly` and `SameSite=Lax` (and Admin cookies set `SameSite=Strict`, plus `Secure` in production or over HTTPS). Set `.secure = true` on your own cookies whenever serving behind HTTPS.
- `setHeader`, `addHeader` and `setCookie` refuse values containing CR, LF or NUL and names that aren't plain tokens (`error.InvalidHeaderValue` / `error.InvalidHeaderName`), so user input can't split a response into two.
- `verifyHmac` and `verifyPassword` both use constant-time `std.crypto.timing_safe.eql` to resist timing side-channel attacks.
- Never disable same-origin checks (`verifySameOrigin`) for cookie-authenticated endpoints.

---

## Common Mistakes & Troubleshooting

### 1. Committing `.env` to Git

Always keep `.env` in `.gitignore` and commit a `.env.example` with placeholder values instead.

### 2. Using a weak or hardcoded `APP_KEY` in production

Generate at least 32 random bytes (e.g., `openssl rand -hex 32`) for `APP_KEY` so session cookies and API tokens cannot be forged. Shorter secrets are refused: `AuthManager.init` returns `error.WeakSecret`, and `lynz serve` in production mode will not start. In tests, use `lyn.auth.randomSecretHex(io)`.

### 3. Passing stack-local `Cors` (or other middleware config) that goes out of scope

`app.use("Cors", Cors.handle, &cors)` stores a pointer to `cors`. Declare `cors` in the same scope as `app` (e.g. inside `main`), never inside a helper function that returns before `srv.listenAndServe()`.

### 4. Every protected RPC returns `403` (log: `no guard is registered`)

You used `//lyn:auth <ability>` or `//lyn:permission` in a binary of your own but never called `app.rpc.setGuard(...)`. Register the guard shown in Step 5. In a `lynz` project, call `s.useUsers(.{})`.

### 5. `error.UnsafeRedirect` from `Response.redirect`

`Response.redirect` only accepts paths on your own site (`/dashboard`). For a deliberate jump to another site (an OAuth provider, a payment page) use `Response.redirectExternal`. Never pass a `?next=` value from the URL to `redirectExternal`.

### 6. Mistyping a validation rule name

`"required|emial"` returns `error.UnknownValidationRule` instead of silently ignoring `"emial"`. That fail-closed behavior catches typos immediately in `zig build test`.

---

## Try It Yourself

1. Write a `test "..."` block that hashes a password with `hashPassword`, verifies both a right and wrong guess, creates a session, impersonates a second user, and stops impersonation.
2. Add a `RateLimiter` test allowing `3` hits per `60` seconds and verify the 4th hit returns `allowed == false` with `retry_after_sec > 0`.
3. Run `zig build test` to confirm zero memory leaks.

## Next Steps

- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — manage Permission Objects, Roles, and User Groups visually.
- [Endpoints](endpoints.md) — pair validation and auth with JSON/multipart APIs.
- [Standalone Native Zig Binaries](standalone.md) — deploy behind HTTPS with HSTS enabled.
