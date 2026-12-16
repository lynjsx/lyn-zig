# Lyn-Zig: common hardening baseline (H-01 to H-35) and CI port checks (B1-B5)

- **Date:** 2026-12-17
- **Branch:** `common-hardening`
- **Baseline:** the union of the security fixes made in the Lyn ports (H-01 to H-35), plus the bug classes
  that Lyn PHP's CI found (B1-B5).
- **Starting point:** an audit of `main` (59d142d). Each gap was confirmed with a probe where possible:
  - IPv6 peers collapsing to `::1`;
  - forging an admin session token;
  - DNS rebinding to Studio SQL and the admin dev login;
  - an RPC argument of `1e300` crashing the server;
  - CRLF in response headers;
  - SMTP smuggling with a lone `.`;
  - `nan` passing `numeric|min|max`;
  - SSR of `srcset`/`onclick`/`srcdoc`;
  - live versions bumped inside an uncommitted transaction.

**Result before:** 2 Met, 3 N/A, 30 Gap. B1 had the bug, B2 and B3 N/A, B4 already correct, B5 a Low gap.
**Result after:** every gap is fixed, each with a regression test, except the parts listed under Left open.

## Verification

- `zig build test --summary all` (Zig 0.17.1, macOS): 8/8 steps, 73/73 tests pass.
- `zig build test -Dsqlite=false --summary all`: 8/8 steps; the tests that need SQLite skip (B5), all others pass.
- `zig build -Doptimize=ReleaseSafe` with `-Dsqlite=true` and with `-Dsqlite=false`: `lynz version` and
  `lynz check examples/site` (0 diagnostics) both pass.
- `npm ci && npm audit --audit-level=high`: 0 vulnerabilities.
- `node runtime/build.mjs` then `git diff --exit-code runtime/dist`: clean, so the committed dist matches the
  sources.
- Only Zig 0.17.1 is installed locally. That is also `minimum_zig_version`, and the std APIs used are
  0.17-only. CI adds a Zig `master` job that may fail without blocking a merge.

## Status by item

| ID | Before | What changed | Test added |
|---|---|---|---|
| H-01 Dev tooling local-only | **Gap (Critical).**<br>• Studio and the admin dev login trusted `isLoopback()` alone.<br>• Every IPv6 peer was reported as `::1`.<br>• Nothing checked Host or Origin, so DNS rebinding reached Studio's SQL console.<br>• `/_lyn/hmr` had no check at all. | • New `src/http/security.zig` `devRequestRefusal`: needs a loopback socket peer, no proxy headers, a loopback Host, Origin not foreign or `null`, and not `Sec-Fetch-Site: cross-site`.<br>• Used by Studio, the admin dev login, `/_lyn/hmr` and the HMR SSE stream.<br>• `server.zig` `formatRemoteIp` keeps real IPv6 addresses. | `studio.zig` "Studio refuses DNS rebinding…"<br>`hmr.zig` "HMR endpoint is local-only"<br>`admin.zig` "admin sessions…"<br>`server.zig` "formatRemoteIp…" |
| H-02 Explicit production | **Gap.**<br>• `lynz serve` always set `app.debug = true` and had no production mode.<br>• 500 responses carried `@errorName`.<br>• The HMR error page was unescaped. | • `lynz serve` reads `LYN_ENV`/`APP_ENV` (`production`/`prod`) from the process environment, then the project `.env`.<br>• In production: `app.production`, no debug output, no Studio and no HMR. Admin runs in production mode with `ADMIN_PASSWORD`/`ADMIN_PASSWORD_HASH`.<br>• `App.showErrorDetails()` keeps error names out of production 500s; the error is logged instead.<br>• Studio is off in production even when mounted.<br>• `cli.runWithEnv` (called by `main`) passes the environment. | `cli.zig` "serve mode: production…"<br>`studio.zig` (production case) |
| H-03 No default secrets | **Gap.**<br>• `LocalDisk.signing_secret` defaulted to a fixed string.<br>• `AuthManager` and `Mesh` took keys of any length, including empty.<br>• The scaffold wrote `APP_SECRET=change-me-in-production`. | • `security.requireSecret`: at least 32 bytes.<br>• Required by `AuthManager.init`, `Mesh.init`, `ServiceAuth`, and `LocalDisk.temporaryUrl`/`verifyTemporaryUrl`. `LocalDisk.signing_secret` has no default.<br>• `lynz serve` in production refuses to start without a strong `APP_SECRET`.<br>• `lynz new` writes a random 32-byte `APP_SECRET` and a `.gitignore`. | `auth.zig` "secrets, session rotation…"<br>`storage.zig` "LocalDisk: required secret…"<br>`mesh.zig` "mesh tokens…"<br>`cli.zig` "serve mode…" |
| H-04 Health hides versions | N/A: there is no health endpoint. | – (pages still carry `<meta name="lyn-version">`) | – |
| H-05 Default security headers | **Gap.** Headers were opt-in middleware with no COOP, and `serve` registered none. | • `App.security_headers` is on by default: `X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: strict-origin-when-cross-origin`, `Cross-Origin-Opener-Policy: same-origin`.<br>• CSP and HSTS are opt-in. HSTS is only sent on HTTPS requests.<br>• A header the handler already set is kept. | `app.zig` "App fails closed…, sends default security headers…" |
| H-06 Request size limits | **Gap.**<br>• Up to 32 MiB was buffered per request, one thread per connection, with no connection cap.<br>• An over-limit body silently became `""` and the handler ran.<br>• Multipart had no part or field caps. | • `server.zig` answers 413 from Content-Length before reading the body. Chunked bodies are cut at the limit, then get 413.<br>• The per-path limit applies: `/_lyn/rpc` uses `rpc.max_body_bytes`.<br>• `max_connections = 512`; more connections get 503.<br>• Multipart: at most 100 parts and 1000 fields.<br>• `App.max_upload_bytes` default is 10 MiB (was 32). | `server.zig` "bodies over the limit get 413…"<br>`request.zig` "uploads… multipart caps" |
| H-07 CSRF | **Gap.**<br>• Any `Authorization` header (even `x`) skipped the RPC and endpoint CSRF checks.<br>• Cors reflected `*` with credentials. | • `middleware.hasBearerAuthorization`: only `Bearer <token of 16+ chars>` skips CSRF.<br>• `Cors.isOriginAllowed`: `*` never matches when `allow_credentials` is set. | `rpc.zig` "rpc fails closed… Bearer…"<br>`middleware.zig` "cors never reflects…" |
| H-08 CR/LF/NUL in headers | **Gap.** No validation. std.http asserts on CR/LF, which panics in Debug and splits the response in ReleaseFast. | • `Response.setHeader`/`addHeader` refuse a name that isn't a token and values with CR, LF or NUL.<br>• `setCookie` validates the name, value, path, domain and SameSite.<br>• The server also drops any unsafe header before writing. | `response.zig` "response refuses header splitting…" |
| H-09 Open redirects | **Gap.** `redirect` accepted `//evil.example` and absolute URLs. | • `Response.redirect` is local-only (`/path`, not `//` or `/\`) and returns `error.UnsafeRedirect` otherwise.<br>• `redirectExternal` is the explicit escape hatch and still checks for CR/LF. | `response.zig` (same test) |
| H-10 Static files | **Gap.** `..` was blocked, but dotfiles were served and symlinks out of `public/` were followed. | • Dot segments are refused (except a leading `.well-known`), and so are empty segments.<br>• The resolved real path must stay under the public root. | `app.zig` "static paths refuse dotfiles and traversal" |
| H-11 Sessions | **Gap (Critical).**<br>• The admin token was guessable (`adm_<n>_<n>`).<br>• Logout left the server session alive, and sessions had no expiry.<br>• `AuthManager` had no rotation or destroy.<br>• The Secure flag was never set. | • Admin: 32-byte CSPRNG token, server-side session with an 8 h expiry, deleted on logout (which must be same-origin), pruned on issue.<br>• The admin cookie is `Secure` in production or over HTTPS.<br>• `AuthManager.regenerateSession`/`destroySession`, behind a mutex. | `admin.zig` "admin sessions…"<br>`auth.zig` "secrets, session rotation…" |
| H-12 Trusted client IP | **Gap.** All IPv6 clients shared one IP (`::1`), and there was no trusted-proxy option. | • Real IPv6 peers (see H-01).<br>• `App.trusted_proxies` (exact IPs or prefixes ending in `.`/`:`): `X-Forwarded-For` is read right-to-left only when the peer is trusted, and `X-Forwarded-Proto: https` sets `Request.is_https`.<br>• `Request.peer_ip` keeps the socket peer. | `app.zig` "…honours trusted proxies"<br>`server.zig` "formatRemoteIp…" |
| H-13 Guards fail closed | **Gap.** An RPC, route or admin item with `ability`/`permission` and no guard was allowed. | It is now denied: 401 without a session, 403 otherwise. Routes and RPCs log a warning once per request. | `rpc.zig` "rpc fails closed…"<br>`app.zig` "App fails closed…"<br>`admin.zig` "admin sessions…" |
| H-14 Rate limiting | **Gap.**<br>• The limiter never evicted (50k keys kept).<br>• The admin login limiter used a fixed clock, so a lockout was permanent. | • `RateLimiter` sweeps expired buckets every 1024 hits and is capped at 100k buckets, evicting the oldest.<br>• Admin uses the real clock (`now_sec_override` for tests). | `middleware.zig` "rate limiter memory is bounded…"<br>`admin.zig` |
| H-15 Passwords | **Gap.** The caller chose the rounds, with no default, no rehash and no dummy verify. The admin password was compared with `std.mem.eql`. | • `default_password_rounds = 600_000`, `hashPasswordDefault`, `needsRehash`, `verifyDummy`/`dummy_password_hash`.<br>• Rounds must be in [1000, 10M] when hashing and when verifying a stored hash.<br>• The admin compare is constant-time. | `auth.zig` "secrets, session rotation, …password policy…" |
| H-16 Constant time, CSPRNG | **Gap.** Plain `eql` on the admin password; `io.random` (which can fall back) used for session ids, CSRF tokens and salts. | • `security.constantTimeEql` (SHA-256 both sides, then `timing_safe.eql`).<br>• `io.randomSecure` everywhere a secret is generated: sessions, CSRF tokens, salts, admin tokens, mesh jti, upload names. | `admin.zig`, `auth.zig` |
| H-17 Token purpose + expiry | Met. | – | – |
| H-18 Service mesh | **Gap.** The token covered only service, user and expiry: no method, path or body, no nonce, and an empty key was accepted. | • `ServiceAuth.issue`/`verify` (v2) sign method, path and the body's SHA-256, plus a random `jti`.<br>• TTL is at most 300 s. `:` and control characters in claims are refused.<br>• `ReplayCache` (bounded, mutex) accepts each `jti` once.<br>• 32-byte minimum key. | `mesh.zig` "mesh tokens: key length, request binding, single use" |
| H-19 Live/broadcast channels | **Gap.**<br>• `BroadcastHub` served any `?channel=` with no authorizer and no locking.<br>• `LiveHub.watched_tables` was read without its mutex. | • `BroadcastHub.channel(pattern, guard, ctx)` rules, deny by default (403, and 400 without `channel`), behind a mutex.<br>• Event names with CR/LF are refused; multi-line data becomes several `data:` lines.<br>• `LiveHub.watch`/`onDbWrite` take the lock. | `events.zig` "BroadcastHub channels are deny-by-default…" |
| H-20 OAuth verified email/state | N/A: there is no callback or account linking. | – | – |
| H-21 Mass assignment | N/A: there is no fillable model layer. | – | – |
| H-22 SQL identifiers, NUL | **Gap.** `quoteIdent` didn't double embedded quotes, `whereOp` took any operator, and NUL was accepted. | • `quoteIdent` doubles the closing quote (`"`, `` ` ``, `]`) and refuses NUL and empty names.<br>• `whereOp`/`orWhere` allow `= != <> < <= > >= LIKE` and `NOT LIKE` only.<br>• Bound text with NUL gets `error.InvalidText`.<br>• New `selectColumns` quotes names; `select` is documented as raw SQL. | `db.zig` "identifiers are quoted safely…" |
| H-23 Numeric validation | **Gap.** `nan`/`inf` passed `numeric\|min\|max`. | `parseDecimal` accepts plain finite decimals only, and is used by `numeric`, `min`, `max` and `between`. | `validator.zig` "numeric rules refuse NaN…" |
| H-24 RPC argument types | **Gap (crash).**<br>• `{"args":[1e300]}` panicked `@intFromFloat` and killed the server.<br>• Studio's `?page=18446744073709551615` overflowed. | • `rpc.decodeArgs(T, args)` gives typed decoding (handlers return 422 on `error.InvalidArguments`) and `rpc.floatToInt` is checked.<br>• `args` must be an array.<br>• The demo `argInt` no longer panics.<br>• The Studio page is clamped to 1,000,000. | `rpc.zig` "decodeArgs…"<br>`demo_runtime.zig` "demo RPC argument conversion never panics…" |
| H-25 URL attrs, on*, srcdoc | **Gap.** SSR rendered `srcset="javascript:…"`, `href="data:image/svg+xml,…"`, `onclick`, `srcdoc` and attribute names with quotes. The runtime lacked the Lyn PHP fixes. | • `node.zig`: `srcset` is checked per candidate, and `data:image/` is kept only on `src`/`poster`/`srcset`.<br>• `on*`, `srcdoc` and names outside `[A-Za-z0-9_:.-]` are never rendered.<br>• `runtime/lyn.js` and `nav.js` were ported from Lyn PHP main (`IMAGE_ATTRS`, `safeUrl(url, attr)`, the on*/srcdoc skip, same-origin `navigate`), and `runtime/dist` was rebuilt. | `node.zig` "SSR: srcset checked…" |
| H-26 Prototype pollution | Met. | – | – |
| H-27 JSON in HTML | **Gap.** `window.__lyn_context`, `exportClientJson` and the dev island state put raw JSON in `<script>`. | • `security.appendScriptJson` escapes `< > &` and U+2028/2029.<br>• Context values must be valid JSON (otherwise `{}`/`null`), and context names are JSON-escaped.<br>• The dev island state and the HMR error page are escaped. | `page.zig` "shared context JSON can't break out…"<br>`context.zig` "client context export…"<br>`cli.zig` "serve mode… escaped" |
| H-28 SMTP | **Gap (High).**<br>• No dot-stuffing (smuggling confirmed) and pipelined commands without reading replies.<br>• Credentials were silently ignored.<br>• Attachment headers were injectable.<br>• `send()` with `.smtp`/`.resend`/… recorded the mail and reported success. | • `smtpDialog` reads and checks every reply, dot-stuffs and CRLF-normalizes DATA, and validates envelope addresses (`envelopeAddress`).<br>• AUTH PLAIN only on loopback, otherwise `error.SmtpAuthRequiresTls`.<br>• Attachment name and type are validated; the boundary comes from the content hash; base64 is split into 76-character lines.<br>• `send()` returns `error.UseSendSmtp` / `error.TransportNotImplemented` instead of pretending. | `mail.zig` "SMTP: dot-stuffing, replies checked…" |
| H-29 Uploads | **Gap.** The extension and MIME came from the client, there was no filename sanitizer, and `saveTo` took any path. | • `UploadedFile.sniffedMime`/`sniffedExtension` use magic bytes; `allowed_mimes` checks the sniffed type.<br>• `safeStoredName` is random hex plus the sniffed extension; `safeFilename` is also available.<br>• `saveTo` refuses `..` and control characters and writes 0600. | `request.zig` "uploads: content sniffing…" |
| H-30 Storage root/perms | **Gap.** Symlinks under the root were followed, files and directories used default modes, and S3 keys weren't URI-encoded. | • `LocalDisk` refuses a symlink at any component under the root, and writes files 0600 in directories 0700.<br>• S3 SigV4 URI-encodes the bucket, key and credential, and caps presign expiry at 7 days. | `storage.zig` "LocalDisk: required secret, 0600 files, symlink refusal; S3 keys…" |
| H-31 Outbound connections | **Gap.** No timeouts or TLS for Redis and SMTP; OAuth URL parameters weren't encoded. | OAuth `authorizationUrl` percent-encodes every value. Timeouts and TLS: see Left open. | `auth.zig` (OAuth part) |
| H-32 SECURITY.md | Gap. | `SECURITY.md`: GitHub private vulnerability reporting, supported 0.1.x, scope. | – |
| H-33 Dependabot | Gap. | `.github/dependabot.yml`: npm and github-actions, weekly. | – |
| H-34 .gitignore | Gap. | Adds `.env.*` (keeping `.env.example`), keys (`*.pem`, `*.key`, `*.p12`, `*.pfx`), SQLite files, `/storage/`, `examples/*/storage/` and coverage output. | – |
| H-35 Dependency audit | **Gap.**<br>• No lockfile.<br>• `runtime/build.mjs` fell back to `../../phpeir/node_modules`. | • Own `package.json` with terser pinned exactly (5.51.4), plus `package-lock.json`.<br>• `build.mjs` fails with "run `npm ci`" instead of borrowing another repo's terser.<br>• CI runs `npm audit --audit-level=high` and the dist check. | CI `runtime` job |

| ID | Before | What changed | Test added |
|---|---|---|---|
| B1 Notifications wait for COMMIT | **Has bug.**<br>• Write hooks fired immediately, ignoring `begin()` depth and raw `BEGIN`, so live versions were bumped inside a transaction and stayed bumped after ROLLBACK.<br>• `Queue.dispatch` added the in-memory job before COMMIT. | • `Connection.notifyWrite` holds events while `tx_depth > 0` or SQLite autocommit is off (this catches a raw `BEGIN`).<br>• The outermost `commit()`, or a raw `COMMIT`/`END`, flushes them. `rollback()` drops them, and `ROLLBACK TO` a savepoint drops only what came after it.<br>• `Connection.afterTransaction(cb)` is a general after-commit hook.<br>• `Queue.dispatch` writes the row first. Inside a transaction the job is held, released on COMMIT and removed on ROLLBACK. | `db.zig` "write hooks fire only after the outermost COMMIT…"<br>`queue.zig` "a job dispatched inside a transaction…" |
| B2 Cron and DST | N/A: the scheduler evaluates cron in UTC only, with no time zones. A separate bug was fixed: `Scheduler.call` returned a pointer into a growing array, which dangled after the next `call`. | Tasks are individually allocated. | `schedule.zig` "the task pointer from call() stays valid…" |
| B3 Child binaries | N/A: no child processes are started. | – | – |
| B4 Process-wide caches | Already correct: there is no container-level mutable state; caches live on instances. | – | – |
| B5 Version-specific behaviour | **Low gap.**<br>• `-Dsqlite=false` failed 6 tests.<br>• The HMR test used a fixed `/tmp` path. | • SQLite-dependent tests skip (`error.SkipZigTest`) when built without SQLite; `db.sqlite_enabled` is exported for that.<br>• The HMR test uses `std.testing.tmpDir`.<br>• CI runs a `-Dsqlite=false` job. | (the skips themselves; CI job) |

## Data races fixed along the way

The server runs one thread per connection. `AuthManager` (sessions and revocations), `BroadcastHub`, `Queue` (jobs
and progress; handlers and the progress listener run outside the lock), `LiveHub.watch` and `ReplayCache` now
take a mutex. There is no stress test for these: a race test that reliably fails on the old code isn't practical.

## Upgrade notes

- **Secrets of at least 32 bytes are required.** This applies to `AuthManager.init`, `Mesh.init`,
  `ServiceAuth.issue`/`verify`, and `LocalDisk.temporaryUrl`/`verifyTemporaryUrl`, which return
  `error.WeakSecret`. `LocalDisk` has no default `signing_secret`, so code that relied on the default must pass one.
  Generate one with `openssl rand -hex 32` (or `auth.randomSecretHex(io)` in tests).
- **`lynz serve` production mode.** Set `LYN_ENV=production` (or `APP_ENV`) and a strong `APP_SECRET`, or the
  server exits with status 1. Production has no Studio, no HMR and no debug output. Admin answers 403 until
  `ADMIN_PASSWORD` or `ADMIN_PASSWORD_HASH` is set. The scaffold `.env` now contains a random `APP_SECRET`; an
  existing project still holding `change-me-in-production` fails to start in production, as intended.
- **Dev tools only answer local, unproxied requests.** Studio, `/_lyn/hmr` and the admin dev login refuse a
  non-loopback peer or Host, proxy headers, and cross-site requests. Reach them as `localhost`/`127.0.0.1`/`[::1]`,
  not through a LAN IP, a tunnel or a custom hostname.
- **`AdminPanel.io` must be set** for logins (`lynz serve` sets it); without it, login returns
  `error.AdminPanelIoRequired`. Admin sessions expire after 8 h.
- **Guards fail closed.** An RPC, route or admin item with `//lyn:auth ability=…` or `//lyn:permission` needs a
  guard (`app.rpc.setGuard`); without one it is denied.
- **CSRF skip needs a real Bearer token.** Clients that sent `Authorization: Basic …` or a bare token to skip the
  `X-Lyn-Rpc` header must now send that header, or `Authorization: Bearer <token>`.
- **`Response.redirect` is local-only** and returns `error.UnsafeRedirect` for other targets; use
  `redirectExternal` for a deliberate off-site redirect. `setHeader`/`addHeader`/`setCookie` return an error
  for CR/LF/NUL or a bad name.
- **Default response headers.** `nosniff`, `X-Frame-Options: SAMEORIGIN`,
  `Referrer-Policy: strict-origin-when-cross-origin` and `Cross-Origin-Opener-Policy: same-origin` are sent on
  every response. Set `app.security_headers = null` to turn them off, or change single fields. COOP `same-origin`
  can break OAuth or payment popups that use `window.opener`; use `same-origin-allow-popups` there.
- **Behind a proxy**, set `app.trusted_proxies` so `remote_ip` and `is_https` reflect the client. Rate-limit keys
  for IPv6 clients are now per address instead of one shared `::1` bucket.
- **Body limits.** Over-limit bodies get 413 (and the connection closes) instead of an empty body.
  `max_upload_bytes` defaults to 10 MiB. Multipart is capped at 100 parts and 1000 fields. The server caps
  connections at 512 (`ListenOptions.max_connections`).
- **`ServiceAuth` API changed.** `issue(allocator, io, secret, service, user, method, path, body, ttl, now)` and
  `verify(secret, token, method, path, body, now, ?*ReplayCache)`. Old v1 tokens no longer verify, so redeploy all
  services together.
- **`BroadcastHub` is deny by default.** Register channels with `hub.channel("public", null, null)` or a guard.
  `/_lyn/events` without `?channel=` is 400; `publish` refuses event names with newlines.
- **SQL.** `whereOp`/`orWhere` return `error.InvalidOperator` for operators outside the allow-list. `quoteIdent`
  returns `error.InvalidIdentifier` for NUL or empty names. Bound text with NUL gets `error.InvalidText`.
- **Write hooks and queued jobs wait for COMMIT.** Code that expected live notifications in the middle of a
  transaction now gets them after COMMIT, and never after ROLLBACK. A nested `rollback()` now also releases its
  savepoint.
- **Mail.** `Mailer.send` with `.smtp` returns `error.UseSendSmtp`; call `sendSmtp(io, msg)`. `.resend`,
  `.postmark` and `.mailgun` return `error.TransportNotImplemented` (they never sent anything). `sendSmtp` refuses
  AUTH to a non-loopback server (there is no TLS); use a local relay. Addresses with spaces, `<>`, `,` or `;` in the
  envelope part are refused.
- **Passwords.** Use `hashPasswordDefault` (600,000 PBKDF2-SHA256 rounds), check `needsRehash` after a successful
  login, and call `verifyDummy` for unknown users. Hashes below 1000 or above 10M rounds no longer verify.
- **Validation.** `numeric`, `min`, `max` and `between` accept plain decimals only (no `nan`, `inf`, hex or `_`).
- **SSR.** Lower-case `on*` attributes, `srcdoc` and odd attribute names are never rendered from data. `data:`
  URLs are kept only on `src`, `poster` and `srcset`. `node.safeUrl` keeps its image-source behaviour;
  `safeUrlFor(url, attr)` is the attribute-aware form.
- **Runtime build.** Run `npm ci` before `node runtime/build.mjs`. The sibling `../../phpeir` checkout is no
  longer used. Keep terser pinned exactly, or CI's dist check fails.

## Left open

- **TLS for SMTP and Redis, and network timeouts (H-31).** There is no STARTTLS or TLS client wiring. Zig
  0.17.1's `std.Io.Threaded` panics on `connect` with a timeout ("TODO implement netConnectIpPosix with timeout"),
  and stream readers have no read timeout, so Redis and SMTP connections can still hang on an unresponsive peer.
  SMTP AUTH is refused off loopback as a safe default.
- **HTTP mail APIs (Resend, Postmark, Mailgun).** These are not implemented; they now report that instead of
  pretending. `buildApiPayload` is still available.
- **HMR SSE threads.** Each `/_lyn/hmr` SSE client keeps its connection thread. This is limited by the dev gate
  (local only) and the connection cap, but there is no separate SSE cap.
- **`Queue.jobProgress`** returns a copy whose `message` slice can be freed by a later update from another thread;
  read it on the worker's thread, or copy it.
- **docs/.** These pages were not edited, because a concurrent rewrite is in progress:
  - `docs/standalone.md` (production mode, `ReleaseSafe` instead of `ReleaseFast`);
  - `docs/uploads-and-storage.md` (`getOr("APP_SECRET", "dev-secret")`, the required `signing_secret`, sniffed
    MIME);
  - the mesh, live/broadcast, mail and admin pages.

  They should pick up the upgrade notes above.
- **`<meta name="lyn-version">`** on SPA pages still discloses the framework version (H-04 is N/A, because there
  is no health endpoint).
- **The `lynz serve` demo runtime** registers `LiveHub.channel("*")`. Live payloads carry only version numbers,
  but an app built on it should register explicit channels.
