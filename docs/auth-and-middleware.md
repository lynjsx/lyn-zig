# Config, Validation, Auth, OAuth 2.0 & Middleware

## `.env` & Configuration (`src/config/env.zig`)

```zig
var env = lyn.env.Env.init(allocator);
defer env.deinit();
try env.loadFile(io, ".env");

const port = env.getInt("APP_PORT", 8080);
const debug = env.getBool("APP_DEBUG", false);
const secret = try env.require("APP_SECRET");
```

Supports `export KEY=val`, single/double quotes, inline comments, `${VAR:-default}` expansion, and automatic secret masking (`Env.maskedValue`) for `SECRET`, `PASSWORD`, `TOKEN`, `KEY`, `PRIVATE`, `DSN`.

## Declarative Validation (`src/validation/validator.zig`)

Fail-closed validator returning only validated keys or structured HTTP 422 JSON errors:

Supported rules: `required`, `nullable`, `string`, `int`/`integer`, `numeric`, `bool`/`boolean`, `email`, `url`, `alpha`, `alpha_num`, `uuid`, `date`, `min:N`, `max:N`, `between:A,B`, `in:a,b,c`, `not_in:a,b`, `confirmed`, `starts_with:...`, `ends_with:...`. Any unknown rule returns `error.UnknownValidationRule` (fail-closed).

## Auth, PBKDF2, Signed Sessions, Impersonation & API Tokens (`src/auth/auth.zig`)

```zig
// Password hashing (PBKDF2-HMAC-SHA256 + constant-time verify)
const hash = try lyn.auth.hashPassword(allocator, io, "s3cret!", 100_000);
defer allocator.free(hash);
const ok = lyn.auth.verifyPassword("s3cret!", hash);

// Signed HttpOnly cookie sessions + impersonation + revocable Bearer tokens
var mgr = try lyn.auth.AuthManager.init(allocator, secret);
defer mgr.deinit();
mgr.attachPermissions(&perms);

const cookie = try mgr.createSession(io, "user-1", 86400, now_sec);
const token = try mgr.issueToken("user-1", 3600, now_sec);
try mgr.revokeUserTokens("user-1", now_sec);
```

## OAuth 2.0 + PKCE S256

Zero-dependency providers for **GitHub**, **Google**, **Discord**, **Microsoft**, and custom OIDC with RFC 7636 S256 PKCE challenges:

```zig
const gh = lyn.auth.OAuthProvider.github(client_id, client_secret, "http://127.0.0.1:8080/auth/github/callback");
const redirect_url = try gh.authorizationUrl(allocator, csrf_state, pkce_verifier);
defer allocator.free(redirect_url);
```

## Middleware Pipeline (`src/http/middleware.zig`)

```zig
var sec: lyn.middleware.SecurityHeaders = .{ .frame_options = "DENY" };
var cors: lyn.middleware.Cors = .{ .allowed_origins = &.{"https://app.example.com"} };
try app.use("SecurityHeaders", lyn.middleware.SecurityHeaders.handle, &sec);
try app.use("Cors", lyn.middleware.Cors.handle, &cors);
```

## Directives

- `//lyn:auth [ability] [redirect=/login]`
- `//lyn:permission <key> [label="..."] [group="..."]`
- `//lyn:ratelimit <max> <decaySeconds>`
- `//lyn:middleware Name1,Name2`
