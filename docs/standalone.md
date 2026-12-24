# Standalone Native Zig Binaries

## What You'll Learn

When it is time to deploy to a Linux VPS, Fly.io, Railway, Render, Docker scratch container, or bare-metal server, most web frameworks make you ship an entire runtime (Node.js, Python virtualenv, Ruby gems, JVM, or PHP-FPM + Nginx).

Because Lyn-Zig embeds every minified browser script (`runtime/dist/*`), Studio, and Admin HTML directly into your executable via Zig's comptime **`@embedFile`**, your entire full-stack application compiles into **one standalone native binary** with zero Node.js and zero external Zig packages.

In this guide you will learn:

1. How to add Lyn to your own Zig project as a `build.zig.zon` dependency.
2. How to wire `lyn.App`, `lyn.HttpServer`, SQLite WAL, security headers, `Permissions`, `LiveHub`, and `AdminPanel` in a production `src/main.zig`.
3. How Zig's optimization modes (`Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`) and `-Dsqlite=false` affect your binary.
4. How to turn on **production mode** (`LYN_ENV=production`) for `lynz serve` and for your own binary.
5. How to terminate HTTPS/TLS cleanly in front of `lyn.HttpServer` using Caddy or Nginx (and tell Lyn to trust the proxy).
6. A complete pre-deployment production security checklist.
7. What to change when you **upgrade an existing app** to the security-hardened release.

### Plain-English Mental Model: Inside Your Compiled Binary

The quickest way to get that binary for a `lynz` project is `lynz build`: it checks the project, writes its app (your pages, endpoints and server functions plus `lyn.lynz.serve.main`) into `.lyn-cache/app/`, builds it `ReleaseSafe` and copies it to `dist/app`:

```bash
./bin/lynz build my-app            # my-app/dist/app
cd my-app && LYN_ENV=production ./dist/app --port 8080
```

Run it in the project folder (it reads `.env` and serves `public/`). It follows the same production rules as `lynz serve` (Step 4). Write your own `main.zig` (Steps 0 and 1) only when you want to wire the server yourself; a `lynz` project's extra wiring goes in its setup ([Projects](projects.md#the-apps-setup-bootstrap)).

```text
./zig-out/bin/my-app   (single native executable)
├── Zig 0.17 std.http.Server multi-threaded TCP server (per-request ArenaAllocator)
├── Your compiled .lynz SSR functions & JSON/RPC handlers
├── @embedFile("runtime/dist/*.js")  (lyn.js, nav.js, live.js, zig.json, ...)
├── @embedFile("admin.html") & @embedFile("login.html")
└── Direct C-ABI link to libsqlite3 (or pure Zig with -Dsqlite=false)
```

Notice how `HttpServer` (`src/http/server.zig`) manages memory: each connection worker thread reuses a fast `std.heap.ArenaAllocator` that resets (`arena_inst.reset(.retain_capacity)`) after every HTTP response — giving you predictable, garbage-collector-free latency and zero per-request memory fragmentation.

---

## Step 0: Add Lyn to Your Own Zig Project (`build.zig.zon`)

`lynz new` makes an app that `lynz serve` runs and `lynz build` turns into `dist/app`, with no `build.zig` of its own. To write your own binary (or add Lyn to an existing Zig project), add Lyn as a package dependency. `zig fetch` writes the entry (URL and hash) into your `build.zig.zon`:

```bash
zig fetch --save=lyn git+https://github.com/lynjsx/lyn-zig#v0.8.0   # use the release tag you want
```

Your `build.zig.zon` then looks like this. The `.fingerprint` belongs to *your* package name: if it is missing or wrong, `zig build` stops and prints the value to use. For a local checkout, use `.path` instead of `.url` and `.hash`:

```zig
.{
    .name = .my_app,
    .version = "0.1.0",
    .fingerprint = 0x542b89b0369aa47b, // the value zig prints for .my_app
    .minimum_zig_version = "0.17.1",
    .dependencies = .{
        .lyn = .{ .url = "git+https://github.com/lynjsx/lyn-zig#v0.8.0", .hash = "..." },
        // or: .lyn = .{ .path = "../lyn-zig" },
    },
    .paths = .{""},
}
```

In `build.zig`, take the `lyn` module from the dependency and import it into your executable. Lyn's build options pass through: `.sqlite = false` builds Lyn without SQLite.

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite = b.option(bool, "sqlite", "Link libsqlite3 (default: true)") orelse true;
    const lyn_dep = b.dependency("lyn", .{ .target = target, .optimize = optimize, .sqlite = sqlite });
    const exe = b.addExecutable(.{
        .name = "my-app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "lyn", .module = lyn_dep.module("lyn") }},
        }),
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the app").dependOn(&run.step);
}
```

Now `const lyn = @import("lyn");` works in `src/main.zig`, and `zig build run` starts your app.

---

## Step 1: Complete Production `src/main.zig` Example

```zig
const std = @import("std");
const lyn = @import("lyn");

fn homePage(ctx: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const perms: *const lyn.permissions.Permissions = @ptrCast(@alignCast(ctx.?));

    var pg = lyn.Page.init(req.allocator);
    defer pg.deinit();
    pg.setTitle("Lyn-Zig Production App");
    pg.spa = true;
    pg.hot = false; // ALWAYS false in production
    try pg.addHead("<link rel=\"stylesheet\" href=\"/app.css\">");

    const eff_json = try perms.effectivePermissionsJson(req.allocator, req.user_id);
    defer req.allocator.free(eff_json);
    pg.permissions_json = eff_json;

    const tree = lyn.node.el("main", &.{lyn.Attr.str("class", "card")}, &.{
        lyn.node.el("h1", &.{}, &.{lyn.node.text("Running natively in Zig!")}),
        lyn.node.el("p", &.{}, &.{lyn.node.text("Single binary, zero Node.js, zero GC pauses.")}),
    });
    const body = try lyn.node.render(req.allocator, tree);
    defer req.allocator.free(body);

    const html = try pg.renderDocument(req.allocator, body);
    return lyn.Response.htmlOwned(req.allocator, 200, html);
}

fn healthEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    // Say "I'm up" and nothing more: a public health check should not tell attackers your framework version
    return lyn.Response.jsonValue(req.allocator, 200, .{ .ok = true });
}

fn kpiPanel(ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *lyn.Request, _: std.json.Value) anyerror![]u8 {
    const conn: *lyn.db.Connection = @ptrCast(@alignCast(ctx.?));
    const tables = try conn.listTables(allocator);
    defer {
        for (tables) |t| allocator.free(t);
        allocator.free(tables);
    }
    return std.fmt.allocPrint(allocator, "{{\"tables\":{d},\"healthy\":true}}", .{tables.len});
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    // 1. Load .env configuration
    var env = lyn.env.Env.init(gpa);
    defer env.deinit();
    try env.loadFile(io, ".env");

    // Production is explicit: LYN_ENV or APP_ENV set to "production" (or "prod"), read from the
    // process environment first, then from .env. Without either, or with `local`, `development` or `test`, it is
    // development; any other name counts as production.
    const mode = lyn.cli.ServeMode.resolve(init.environ_map, &env);
    // In production, refuse to start without an APP_KEY of at least 32 bytes
    mode.check() catch {
        std.log.err("APP_KEY must be at least 32 random bytes (try `openssl rand -hex 32`)", .{});
        std.process.exit(1);
    };
    const is_prod = mode.production;
    const host = env.getOr("APP_HOST", "0.0.0.0");
    const port: u16 = @intCast(env.getInt("APP_PORT", 8080));
    const db_path = env.getOr("DB_PATH", "app.db");
    const app_secret = try env.require("APP_KEY");

    // 2. Open SQLite3 in WAL mode
    var conn = try lyn.db.Connection.openSqlite(gpa, db_path, true);
    defer conn.deinit();

    // 3. Auth + Persistent Granular RBAC
    var perms = lyn.permissions.Permissions.init(gpa);
    defer perms.deinit();
    try perms.attachDb(&conn);

    // Returns error.WeakSecret if APP_KEY is shorter than 32 bytes
    var auth_mgr = try lyn.auth.AuthManager.init(gpa, app_secret);
    defer auth_mgr.deinit();
    auth_mgr.attachPermissions(&perms);

    // 4. Configure App + security headers
    var app = lyn.App.init(gpa);
    defer app.deinit();
    app.io = io;
    app.production = is_prod; // no Studio, no HMR, no error names in 500 responses
    app.hot = !is_prod;
    app.debug = !is_prod;

    // Caddy/Nginx runs on this machine: believe its X-Forwarded-For and X-Forwarded-Proto
    app.trusted_proxies = &.{"127.0.0.1"};

    // nosniff, X-Frame-Options, Referrer-Policy and Cross-Origin-Opener-Policy are on by default.
    // HSTS is opt-in, and Lyn only sends it on requests that arrived over HTTPS.
    app.security_headers = .{ .hsts_max_age = if (is_prod) 31536000 else null };

    try app.routes.addPage("/", "Home", homePage, &perms);
    try app.routes.addEndpoint("GET", "/api/health", "healthEndpoint", healthEndpoint, null);

    // 5. Mount fail-closed Admin Console (works in production when credentials/guard are set)
    var adm = lyn.admin.AdminPanel.init(gpa, .{
        .title = env.getOr("APP_NAME", "Lyn-Zig Admin"),
        .production = is_prod,
        .admin_password_hash = env.get("LYN_ADMIN_PASSWORD_HASH"),
        .studio_url = null, // Never link Studio in production
    });
    defer adm.deinit();
    adm.io = io; // required for logins (random session tokens and the 8-hour session clock)
    adm.attachAuth(&auth_mgr, &perms);
    try adm.register(.{
        .id = "kpis",
        .group = "System",
        .panel_type = .stats,
        .title = "System KPIs",
        .handler = kpiPanel,
        .ctx = &conn,
    });
    app.mountAdmin("/_lyn/admin", lyn.admin.AdminPanel.handleHttp, &adm);

    // 6. Start native multi-threaded HTTP/1.1 server
    std.log.info("Listening on http://{s}:{d} (production={})", .{ host, port, is_prod });
    // At most 512 connections at once (one thread each); extra ones get 503 Service Unavailable
    var srv = lyn.HttpServer.init(gpa, io, &app, .{ .host = host, .port = port, .max_connections = 512 });
    try srv.listenAndServe();
}
```

What the server already does for you, before your handlers run:

- A body bigger than the limit gets **`413 Payload Too Large`** and the connection is closed. The limit is `app.max_upload_bytes` (default **10 MiB**) for endpoints and uploads, and `app.rpc.max_body_bytes` (**1 MiB**) for `POST /_lyn/rpc`. `ListenOptions.max_body_bytes` (32 MiB) is a hard cap on top of both.
- Multipart bodies are capped at **100 files and 1000 fields**.
- Requests that two servers could read differently are refused and the connection is closed: both `Content-Length` and `Transfer-Encoding`, repeated or odd lengths, spaces before the `:` of a header (`400`), headers that are too large (`431`).
- A connection that does not finish its headers in 30 seconds (`header_timeout_ms`), or its body or response in 30 seconds plus 1 second per 1,000 bytes (`transfer_timeout_ms`), is closed, so slow clients can't use up the 512 connections. At most 32 streaming connections (`max_streams`) are open at once.
- JSON bodies may nest 128 levels and have 10,000 keys.
- When a handler returns an error, the error's name is written to the server log, with what SQLite said when it is the database's. The browser only sees `Internal Server Error`. In development (`app.debug` or `app.hot`, and not `app.production`) you see the name too, in a browser at `localhost` on the computer that runs the server. Visitors from elsewhere, those of a tunnel or proxy included, don't: they see what production shows, and one sentence about where the developer finds the rest.

---

## Step 2: Building for Production (`ReleaseSafe` First)

| Build Command | Safety Checks | Binary Size & Speed | Recommended For |
| --- | --- | --- | --- |
| `zig build` (`Debug`) | Full runtime safety + stack traces | Largest, slower | Local development & `zig build test` |
| `zig build -Doptimize=ReleaseSafe` | Keeps bounds/overflow safety checks | Very fast, safe | **Recommended for production.** A bug crashes cleanly instead of corrupting memory. |
| `zig build -Doptimize=ReleaseFast` | Safety checks removed | Fastest throughput | Only when you have measured that you need the extra speed. A bug that `ReleaseSafe` would stop becomes undefined behaviour. |
| `zig build -Doptimize=ReleaseSmall` | Optimizes for minimal size | Smallest footprint | Constrained edge containers & embedded targets |
| `zig build -Dsqlite=false` | Pure Zig (zero C linking) | No `libsqlite3` dependency | Static/freestanding API gateways without local SQLite |

Full release build workflow:

```bash
./bin/lynz check
zig build test
zig build -Doptimize=ReleaseSafe
```

For a `lynz` project, `./bin/lynz build` does the check and the `ReleaseSafe` build in one step (`--optimize ReleaseFast` or `ReleaseSmall` to choose another mode).

---

## Step 3: HTTPS / TLS Termination Behind Caddy

Terminate TLS in front of your Zig binary with a 3-line `Caddyfile` (automatic Let's Encrypt certificates and HTTP/2 + HTTP/3):

```caddyfile
myapp.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

Or behind Nginx, make sure SSE streaming endpoints (`/_lyn/live?stream=1`, `/_lyn/events`) keep `proxy_buffering off;`.

### Tell Lyn to trust the proxy (`app.trusted_proxies`)

Behind a proxy, every request reaches your binary from the proxy's address (here `127.0.0.1`). The real client address is in the `X-Forwarded-For` header, and `X-Forwarded-Proto: https` says the browser used HTTPS. Anyone can send those headers, so Lyn ignores them unless the request comes from a proxy you listed:

```zig
app.trusted_proxies = &.{"127.0.0.1"};  // exact addresses...
// app.trusted_proxies = &.{ "10.0.", "fd00:" }; // ...or prefixes ending in "." or ":"
```

With that set:

- `req.remote_ip` is the real client (Lyn reads `X-Forwarded-For` from right to left and stops at the first address that is not a trusted proxy). `req.peer_ip` still holds the socket peer.
- `req.is_https` is `true` when the proxy says `X-Forwarded-Proto: https`, so HSTS is sent and the admin cookie gets `Secure`.
- Rate limits (`//lyn:ratelimit`, the admin login limit) count per real client instead of putting every visitor in one bucket.

Studio, `/_lyn/hmr` and the admin dev login are local development tools: in development they refuse every visitor that a proxy says is elsewhere, whatever `trusted_proxies` is, and in production they are off. A proxy that passes on no address hides its visitors from this check, so never put one in front of a development server that others can reach ([what a proxy must send](studio.md#tunnels-and-proxies-in-front-of-lynz-serve)).

---

## Step 4: Production Mode for `lynz serve` (`LYN_ENV=production`)

`lynz serve` runs in **development mode** unless you say otherwise. To switch it to **production mode**, set `LYN_ENV` (or `APP_ENV`) to `production` (or `prod`), either in the process environment or in the project's `.env` file. A value in the process environment wins over `.env`. `local`, `development`, `dev`, `test` and `testing` are development, and so is nothing at all. Any other name (`staging`, or a typing error) counts as production, and the start says so. When both names are set, one that means production is enough.

An `.env` that is there and can't be read (no right to it, a folder, more than 1 MB, UTF-16) ends the start: it may be what says `production`. A line of it that isn't UTF-8 text makes the app run as in production, and the start names the line.

```bash
export LYN_ENV=production
export APP_KEY="$(openssl rand -hex 32)"          # in real deployments: from your secret manager
export LYN_ADMIN_PASSWORD_HASH='pbkdf2_sha256$600000$...'  # see "Admin password" below
./zig-out/bin/lynz serve examples/site --port 8080
```

In production `lynz serve` builds the app `ReleaseSafe` once and runs it, without watching files; `dist/app` from `lynz build` behaves the same, and it does so too when neither `LYN_ENV` nor `APP_ENV` is set. Expected output:

```text
Lyn-Zig server listening on http://127.0.0.1:8080 (production: Studio and HMR off)
  App:    http://127.0.0.1:8080/
  Admin:  http://127.0.0.1:8080/_lyn/admin
```

What changes in production mode:

| | Development (default) | Production (`LYN_ENV=production`) |
| --- | --- | --- |
| `APP_KEY` | Optional | **Required**, at least 32 bytes. Without it the server prints `APP_KEY must be set to at least 32 random bytes in production` and exits with status `1`. |
| Lyn Studio (`/_lyn/studio`) | On (local requests only) | Off, even if mounted |
| HMR (`/_lyn/hmr`) | On (local requests only) | Off |
| `500` responses | Include the Zig error name, for local requests only | Plain `Internal Server Error` (the error name goes to the log) |
| `//lyn:auth`, `//lyn:permission` | Local requests pass | Need a login to Lyn Admin, `401` otherwise |
| `LYNZ011` (a guard that would not run) | Printed | The server does not start |
| Lyn Admin (`/_lyn/admin`) | You, at this computer; with users, a click on an administrator's account | `403` that says why, until something says [who may come in](admin.md#step-3-who-can-open-it); cookie gets `Secure` |

**Admin password.** `LYN_ADMIN_USER` or `LYN_ADMIN_EMAIL` is the user name that goes with it (`admin` without them). Prefer `LYN_ADMIN_PASSWORD_HASH` over a plain `LYN_ADMIN_PASSWORD`. Make the hash once with `lyn.auth.hashPasswordDefault` (600,000 PBKDF2-SHA256 rounds), for example from a tiny Zig test, and print it:

```zig
test "print an admin password hash" {
    const hash = try lyn.auth.hashPasswordDefault(std.testing.allocator, std.testing.io, "my long admin passphrase");
    defer std.testing.allocator.free(hash);
    std.debug.print("{s}\n", .{hash});
}
```

**Scaffolded projects.** `lynz new` writes a fresh random 64-hex-character `APP_KEY` into `.env` and adds a `.gitignore` that keeps `.env` out of Git. An older project whose `.env` still says `APP_KEY=change-me-in-production` refuses to start in production, as intended: replace it with `openssl rand -hex 32`.

**Binding to other machines.** If you run the dev server with `--host 0.0.0.0`, it prints a warning: Studio, HMR and the Admin Console without a password still only answer requests from the machine itself. A port that another program uses is told before anything is built.

---

## Production Security Checklist

1. `LYN_ENV=production` (or `app.production = true` in your own binary), so Studio, HMR and error details are off.
2. `APP_KEY` is at least 32 random bytes (`openssl rand -hex 32`) stored outside Git. Every other signing key (`INTERNAL_SERVICE_KEY`, `LocalDisk.signing_secret`) is also at least 32 bytes.
3. `AdminPanel` runs with `.production = true`, `adm.io` set, a PBKDF2 `LYN_ADMIN_PASSWORD_HASH` (or `guard`/`ability`), `.secret` set to the `APP_KEY`, and `.allowed_hosts` configured.
4. `app.trusted_proxies` lists your reverse proxy, and `app.security_headers = .{ .hsts_max_age = 31536000 }` is set behind HTTPS. Cookies you set yourself use `.secure = true`.
5. Every `//lyn:auth <ability>` and `//lyn:permission` has a guard registered with `app.rpc.setGuard(...)`, or those routes and RPCs are denied (see [Auth & Middleware](auth-and-middleware.md)).
6. `ContextRegistry.strict_mode = true` if you export shared context values.
7. Built with `-Doptimize=ReleaseSafe`.
8. Back up your SQLite WAL database cleanly (using SQLite `.backup` or `VACUUM INTO`, never raw `cp` while writing). To restore one, stop the server and remove the old `-wal` and `-shm` files beside the database before you put the backup there.
9. Read the repository's `SECURITY.md` to learn how to report a vulnerability privately.

---

## Upgrading an Existing App (Security Hardening)

The security-hardening release tightened many defaults. Most apps only need the first four items; the rest apply if you use that feature. Each item links to the guide that explains it.

| What changed | What you do |
| --- | --- |
| **Secrets must be at least 32 bytes.** `AuthManager.init`, `Mesh.init`, `ServiceAuth.issue`/`verify`, and `LocalDisk.temporaryUrl`/`verifyTemporaryUrl` return `error.WeakSecret` for shorter keys. `LocalDisk.signing_secret` has no default any more. | Generate keys with `openssl rand -hex 32` (in tests: `lyn.auth.randomSecretHex(io)`). Pass `.signing_secret` to every `LocalDisk`. ([Uploads & Storage](uploads-and-storage.md)) |
| **Production mode is explicit.** | Set `LYN_ENV=production` (or `APP_ENV`) and a strong `APP_KEY`, or `lynz serve` exits with status `1`. Set `LYN_ADMIN_PASSWORD` or `LYN_ADMIN_PASSWORD_HASH` or Admin answers `403`. (Step 4 above) |
| **Dev tools only answer local, unproxied requests.** Studio, `/_lyn/hmr` and the admin dev login check the socket peer, the `Host` header, the headers in which tunnels and proxies name the visitor, and `Origin`/`Sec-Fetch-Site`. | Open them as `localhost`, `127.0.0.1` or `[::1]`, not through a LAN IP, a tunnel or a custom hostname. ([Studio](studio.md)) |
| **Guards fail closed.** An RPC, route or admin item with `//lyn:auth <ability>` or `//lyn:permission` and no guard is denied (`401` without a user, `403` otherwise). | Register a guard with `app.rpc.setGuard(...)`; for admin items, `adm.attachAuth(...)`. ([Auth & Middleware](auth-and-middleware.md)) |
| **`AdminPanel.io` must be set** for logins, or login fails with `error.AdminPanelIoRequired`. Admin sessions expire after 8 hours and logout ends them on the server. | `adm.io = io;` (`lynz serve` does this). ([Admin](admin.md)) |
| **CSRF skip needs a real Bearer token.** Only `Authorization: Bearer <token of 16+ characters>` skips the `X-Lyn-Rpc` / same-origin check. | Clients that sent `Basic …` or a bare token must send `X-Lyn-Rpc: 1` or a Bearer token. ([Endpoints](endpoints.md)) |
| **`Response.redirect` is local-only** and returns `error.UnsafeRedirect` for `https://…`, `//host` or `/\host`. `setHeader`/`addHeader`/`setCookie` return an error for CR, LF, NUL or a bad name. | Use `Response.redirectExternal` for a deliberate off-site redirect (OAuth, payment pages). `//lyn:auth redirect=` must be a local path. ([Endpoints](endpoints.md)) |
| **Default security headers** on every response: `X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: strict-origin-when-cross-origin`, `Cross-Origin-Opener-Policy: same-origin`. | Nothing, usually. Change one with `app.security_headers.?.cross_origin_opener_policy = "same-origin-allow-popups";` (needed for OAuth or payment popups that use `window.opener`), or turn them all off with `app.security_headers = null`. ([Auth & Middleware](auth-and-middleware.md)) |
| **Behind a proxy**, `X-Forwarded-*` headers are ignored unless the peer is trusted. IPv6 clients now each get their own address (and rate-limit bucket). | Set `app.trusted_proxies`. (Step 3 above) |
| **Body limits.** Over-limit bodies get `413` instead of an empty body. `max_upload_bytes` is now 10 MiB (was 32 MiB). Multipart: 100 files, 1000 fields. At most 512 connections. | Raise `app.max_upload_bytes` if you accept larger uploads. ([Uploads & Storage](uploads-and-storage.md)) |
| **RPC arguments are checked.** `args` must be a JSON array (`400` otherwise). A float like `1e300` no longer crashes an integer parameter. | Hand-written RPC handlers can use `lyn.rpc.decodeArgs(T, args)` and answer `422` on `error.InvalidArguments`. ([Components](components.md)) |
| **`ServiceAuth` API changed** (tokens are bound to method, path and body, live at most 300 s, and can be single-use). Old tokens no longer verify. | Update `issue`/`verify` calls and redeploy all services together. ([Microservices](microservices.md)) |
| **`BroadcastHub` is deny by default.** `/_lyn/events` without `?channel=` is `400`; an unregistered channel is `403`. | `try hub.channel("public", null, null);` or register a guard. ([Live](live.md)) |
| **SQL.** `whereOp`/`orWhere` accept only `= != <> < <= > >= LIKE NOT LIKE` (`error.InvalidOperator`). `quoteIdent` refuses empty names and NUL (`error.InvalidIdentifier`). Bound text with NUL gets `error.InvalidText`. | Use the allowed operators; use `selectColumns` for column names that come from a request. ([Database](database.md)) |
| **Write hooks and queued jobs wait for COMMIT.** Live notifications and in-memory jobs from inside a transaction arrive after COMMIT, never after ROLLBACK. A nested `rollback()` also releases its savepoint. | Nothing, unless a test expected a notification in the middle of a transaction. ([Database](database.md), [Queue](queue.md)) |
| **Mail.** `.resend`, `.postmark` and `.mailgun` no longer pretend to send, and a password is never sent to another machine without TLS. | They send since [the version below](#jobs-users-mail-and-split-apps-december-2026). ([Mail](mail.md)) |
| **Passwords.** New hashes should use 600,000 rounds. Stored hashes below 1,000 or above 10,000,000 rounds no longer verify. | Use `hashPasswordDefault`, check `needsRehash` after a successful login, and call `verifyDummy` for unknown users. ([Auth & Middleware](auth-and-middleware.md)) |
| **Validation.** `numeric`, `min`, `max` and `between` accept plain decimals only (no `nan`, `inf`, hex or `_`). | Nothing, unless you relied on those forms. ([Auth & Middleware](auth-and-middleware.md)) |
| **SSR.** `on*` attributes, `srcdoc` and odd attribute names are never rendered from data. `data:` URLs are kept only on `src`, `poster` and `srcset`. | Use `lyn.node.safeUrlFor(allocator, url, attr)` for your own attribute-aware URL checks. ([Components](components.md)) |
| **Runtime build.** `node runtime/build.mjs` needs `npm ci` first (terser is pinned in `package-lock.json`). | Only for contributors. ([Contributing](contributing.md)) |

### Second Hardening Round

| What changed | What you do |
| --- | --- |
| **Directives are enforced by `lynz serve`.** Before, it ignored `//lyn:auth`, `//lyn:permission` and `//lyn:ratelimit`. | Sign in to Lyn Admin to use guarded pages and endpoints in production. |
| **`//lyn:permission` on a page guards the page**, and only one per function can be checked. | Add `enforce=false` to keys that a page only lists. |
| **New error `LYNZ011`** for directives that would not run. | Run `lynz check` and follow the messages. |
| **Named middlewares run.** `RouteEntry.middlewares` was ignored before. | Register each with `app.defineMiddleware(name, handler, ctx)`, or requests fail with `error.UnknownMiddleware`. |
| **`permission="..."` on a component tag is checked**, and `lyn.node.render` leaves gated content out. `lyn.Node` has a new variant `.gated`. | Use `renderWithPermissions`; add the variant to your own `switch`. |
| **Admin: access control needs `admin.rbac`** for users let in by `.guard` or `.ability`, and they can only hand out what they hold. The role `admin` can't be deleted; unknown roles are refused. Logins: same-origin, 60 per minute for everyone together. | Give your admins the permission, or change `AdminOptions.rbac_ability`. |
| **Strict HTTP.** Ambiguous framing gets `400`, `Expect` values other than `100-continue` `417`, more than 100 headers or more than 16 KiB of headers `431`; slow connections are closed. | Raise the timeouts in `ListenOptions` for very slow uploads. |
| **Paths.** `req.path` has no slash at the end, and `//admin` no longer reaches `/admin`. | Use `req.target` for the original. |
| **Responses for one user** get `Cache-Control: private, no-cache`. CORS answers name the caller's origin and send `Vary: Origin`. | Set your own `Cache-Control` if a CDN may keep the page. |
| **Transactions belong to their thread.** Others wait up to 5 seconds, then get `error.DatabaseBusy`. `inTransaction` takes `*Connection` and answers for the calling thread. | Begin and end a transaction on one thread. |
| **Sessions.** `AuthManager.sessions` holds pointers, `revoked_tokens` stores expiry times, and tokens with an upper-case signature are refused. New `destroyUserSessions`. | Use the methods, not the maps. Call `destroyUserSessions` when a password changes. |
| **Permissions.** Deleting a role removes it from users and groups. `setGrantOverride` is for tests only. | Reading the maps while requests run needs `perms.lock()`. |
| **Bounded memory.** 1,000 completed jobs, 10,000 live channels, 100,000 `MemoryCache` entries, 256 recorded events, CSV up to 100,000 rows. | Change the fields if you need more. `assertDispatched` now needs a `*EventBus`. |
| **Redis and SMTP time out** after 10 and 30 seconds; one mail field holds one address. | Send one message per recipient. |
| **Rate limits** count an IPv6 /64 as one address. | Nothing. |
| **`ui:install` keeps existing files**, and Studio changes things only on `POST`. | Pass `--force` to replace a component. |
| **`html={...}` content is inert**: islands inside it don't start. Navigation leaves downloads and sandboxed pages to the browser, and runs only scripts that the new page's CSP nonces allow. | Render islands as components, not inside an HTML string. |
| **CSV export** puts `'` before formulas. | Strip it if another program reads the file. |

### Third Hardening Round

| What changed | What you do |
| --- | --- |
| **Depth limits.** A `lyn.node` tree deeper than 1,000 levels fails that render with `error.RenderTooDeep` (a `500` for that request; the server keeps serving). `render` and `renderWithPermissions` return `lyn.node.RenderError`. | Nothing, unless you `switch` on the error set. ([Limits](limits.md#8-depth-and-size-limits)) |
| **Raw-text elements.** Text from data inside `<script>` is no longer written (it would run). Inside `<script type="application/json">` (or any non-JS type) `<`, `>` and `&` are written as `\u003c` and so on; inside `<style>`, `<` is written as `\3c `. `<plaintext>` is never rendered. | Put code you wrote yourself in `lyn.node.rawHtml`. Pass data to scripts in a `type="application/json"` tag. ([Components](components.md)) |
| **`srcset`** candidates split by tabs or newlines (`java\tscript:`) are checked whole too. | Nothing. |
| **JSON bodies.** `req.parseJsonBody` returns `error.InvalidJson` for a body that isn't JSON. `App` answers it, and the depth and key limits, with `400 {"error": ...}`, never a `500`. | Match `error.InvalidJson` instead of `std.json`'s errors. ([Endpoints](endpoints.md)) |
| **JSON 404.** An API client (`Accept` or `Content-Type: application/json`) gets `{"error":"Not Found"}` even when the app has its own `NotFound` page. | Nothing. |
| **`Response.jsonValue`** writes NaN and ±inf as `null` and bytes that aren't UTF-8 as U+FFFD (it uses `lyn.rpc.encodeValue`). | Use `lyn.rpc.encodeValue` wherever you wrote JSON with `std.json` yourself. ([Limits](limits.md#7-numbers-and-maps-crossing-into-the-browser)) |
| **Repeated query keys.** `req.query` gives the last value; the new `req.queryAll` gives all of them. | Use `queryAll` for `?tag=a&tag=b`. |
| **Validation.** `email` refuses control characters, spaces and odd shapes (`a..b@x.com`, `a@-x.com`); `date` refuses days that don't exist (`2025-02-30`). | Nothing, unless you stored such values. |
| **Batch RPC.** `POST /_lyn/rpc` also takes `{"batch": [...]}` (up to 100 calls). | Nothing. |

### Browser Runtime: Island Isolation (December 2026)

| What changed | What you do |
| --- | --- |
| **One island's error no longer stops the others.** An island that throws while it registers or on its first render, or whose script fails after SPA navigation or a hot reload, is reported as a `lyn:error` event (`component`, `where`). The other islands keep working. `lynz` wraps each island's code in `__lyn.guard("Name", ...)`, and the runtime has `__lyn.report`. | Nothing. For islands you write by hand with `Page.addIslandScript`, wrap the code in `__lyn.guard("Name", () => { ... })` so a report names the component. ([Components](components.md#when-browser-code-fails)) |
| **SPA navigation loads the new page's `<script src>` files** in its `<body>`, once each and with the nonce, before its components run. | Nothing. Tests that run `nav.js` in a fake DOM that never fires a script's `onload` must set `__lyn.loadScript = async (src) => {}`. ([Pages](pages.md)) |
| **A keyed row that moves keeps the focus** and the caret of its input. | Give reorderable `lyn.map` rows a `key={...}`. |
| **On the first load, numbers keep the server's text** when the browser would write them another way, for example an `i64` past 2^53. The text changes when the value does. A browser setting, `__lyn.keepServerText = true` (set before the components' code), keeps all of the server's text until it changes. | Nothing. |
| **`__pe.h` never makes a `<script>` or `<base>`** (any case, SVG too), nor an element whose tag isn't a tag name. Such an element renders nothing and is reported once. Compiled `.lynz` markup always names its tags, so it isn't affected. The server's `lyn.node` writer already refuses tag names that aren't names. | Nothing. |
| **`call()` in the shared runtime** exposes `errorData` and the HTTP status `code`. | Nothing. |

### Conditions and Computed Locals (December 2026)

| What changed | What you do |
| --- | --- |
| **Locals computed from state, and returns that depend on it, change in the browser.** Before, both stayed as the server rendered them. | Nothing. ([Components](components.md#conditions-if)) |
| **New error `LYNZ014`** where the browser can't follow such a local or return, and `LYNZ013` for a component tag or `{children}` in a return that depends on state. The page was wrong after a state change before. | Run `lynz check` and follow the messages. |
| **The page carries less.** Values that only a branch the server ruled out reads (or markup with a `permission` the visitor doesn't have) aren't sent, and of a struct (not of a list's items) only the fields browser code reads. | Nothing, unless your own JavaScript read the `data-pe-state` JSON. |
| **A state-dependent component is in a `<div style="display:contents">`** when its state decides what it returns. | Check CSS that selects it as a direct child (`main > article`). |

### Jobs, Users, Mail and Split Apps (December 2026)

| What changed | What you do |
| --- | --- |
| **`DB_PATH` opens the app's database** in a `lynz` project, and Lyn makes its tables (`_lyn_...`) there. | Nothing. A setup that opens its own connection can use `s.db` instead, or pass its own to `s.useDb(conn)`. |
| **Jobs run from the `_lyn_jobs` table.** Rows that an older version left waiting are marked failed, because they may have run already. | Look at `lynz queue:failed`, then `queue:retry` or `queue:forget`. |
| **`lynz queue:*`, `schedule:*` and `test` build and run the app.** They did nothing real before. | A CI step with `lynz test` now needs Zig, and runs `tests/*.zig`. |
| **A `layout.lynz` in a subfolder of `pages/` is a layout** of that folder. It was ignored before. | Rename the file if it isn't one. |
| **Endpoint parameters also come from a JSON or form body**, after the path and the query. | Nothing, unless you relied on a `400` for a value that was only in the body. |
| **Mail is really sent** with `.smtp`, `.resend`, `.postmark` and `.mailgun` in `Mailer.send`. A mail server on another machine without TLS is refused. | Use a TLS port, or `SMTP_TLS=none` for a private relay. |
| **`LYN_SERVICE` and `LYN_SPLIT_SERVICES` take effect**, and need `INTERNAL_SERVICE_KEY` (32+ bytes). | Remove them if the app should not be split. A hand-written `ServiceForwardFn` has one more parameter, the parsed arguments. |
| **Migrations run in the order of their names**, in the database at `DB_PATH`. A rollback of a file without a `-- down` part is refused. | Add `-- down` parts. |
| **`count()` ignores `limit` and `offset`**, JSON of a `QueryResult` leaves out `hidden` columns, and `ModelRepo.create` without a fillable column is an error. | Check code that counted a page of rows. |
| **`make:model`, `make:crud`, `make:job` and `make:mail` write to `app/` and `ui/pages/`**, not `src/`. Migrations are named by time. | Nothing. |
| **`lyn.live.TransportKind` is gone.** It had no effect. | Remove `hub.transport = ...`. |

### Studio, Admin Console and Project Layout (December 2026)

Studio and the Admin Console now have the pages and the API of every Lyn port, and `lynz new` writes [the layout of every port](project-structure.md). Existing projects keep working; a line at the start names what has a new name. [Upgrading an existing project](project-structure.md#upgrading-an-existing-project) says how to move.

| What changed | What you do |
| --- | --- |
| **Names.** `APP_SECRET` is `APP_KEY`, `ADMIN_PASSWORD(_HASH)` is `LYN_ADMIN_PASSWORD(_HASH)`, `migrations/` is `database/migrations/`, the navigation `"ssr"` is `"mpa"`. | Nothing: both work. Code of yours that reads `APP_SECRET` keeps the name that your `.env` has. |
| **`lyn.json` counts.** `pages`, which was read but not used, now names the pages folder; `name`, `components`, `database`, `migrations` and `port` are new. A wrong value is named, and `lynz check` and `build` fail. `name` is the title of pages without one. | Correct a `"pages"` that named another folder than the one with your pages. |
| **Signing in to the Admin Console asks for a user name too**: `LYN_ADMIN_USER`, `LYN_ADMIN_EMAIL` or `admin`. `POST /_lyn/admin/api/login` needs the header `X-Lyn-Admin: 1` and takes `{"email", "password"}`; `POST /_lyn/admin/login` is gone. | Update scripts that sign in. |
| **Users of the app can sign in to the Console** by their own password, when their role is an administrator's and no password, guard, ability or `authenticate` is set. | Set `s.admin.opts.ability`, or `LYN_ADMIN_PASSWORD_HASH`, if that isn't what you want. |
| **In production, any way in counts**, and without one the Console says what is missing. `/_lyn/admin/api/schema` and the like answer in the shape of every port: ids of panels are `endpoint:GET:/path`, `rpc:name`, `admin_rpc:name` and `registered:id`; `invoke` takes `args` and answers `result`. `/api/csv-preview` is gone: the page reads the file itself. | Update scripts that call the API. |
| **In development, the Console and Studio check the `Host` header** with a password too. | Open them at `localhost`, or name yours in `LYN_ADMIN_HOSTS` and `LYN_STUDIO_HOSTS`. |
| **`lyn.admin.AdminItem` has no `kind`, `method`, `path` and `discovery` any more**, `AdminOptions` no `login_attempts_per_minute`; new are `admin_user`, `authenticate`, `auto_discover`, `hosts` and `secret`. | Remove them from hand-written registrations. Set `.secret`, or sessions end with the process. |
| **Functions that look like an administrator's are panels** (`/api/admin/...`, `admin...`), and the type of a panel without `type=` follows the rules of every port. | Write `type=`, `//lyn:admin hidden=true`, or `s.admin.opts.auto_discover = false`. |
| **`make:crud` makes a page only** (with its migration), as Studio's generator does, and each of its functions needs a permission. It no longer writes `app/models/`. | `lynz make:model` makes the model. Give the permissions to a role in Access Control. |
| **`ui:export` writes `lyn-ui/v1`**, the bundle format of every port. | Nothing: older bundles can be installed. |
| **`lynz serve` ends when its port is taken**, before it builds. | Use `--port` or `"port"`. |
| **An app that starts without its database gets it back.** When the file can't be opened, `s.db` is the connection all the same: what needs it is an error until the file is back, and works then without a restart. Before, `s.db` was `null` and the app went on without a database, with its jobs and sessions in memory. | A setup that uses `s.db` when it isn't `null` ends the app now when the file is away: ask `s.db.?.isOpen()` if it should start without it. |
| **A scheduled task with an expression that can't be read** is a warning, and the other tasks run. The app didn't start before. `7` is Sunday too. | Look at the start's output, or at Studio's Schedules. |
| **Prefilled text boxes and selects.** The server writes the `value` of a `<textarea>` as its text and marks the option that `<select value={...}>` names. What a visitor typed before the page's JavaScript ran stays in markup that the browser re-renders. | Nothing. |
| **`Response.redirectExternal` refuses every control character**, not only CR, LF and NUL. | Nothing, for an address without them. |
| **A `Location` header is ASCII**: `/café` goes out as `/caf%C3%A9`. | A test that compares the header expects the encoded address. |
| **A value in quotes in a directive** may have `\"` and `\\` in it, for a quote and a backslash. They were shown as written before. | Nothing, unless a title counted on the backslash. |
| **`Queue.countsOf` and `Queue.runAgain`** are `stats` and `retryFailed` with the database's error, where those answer `0`. | Use them where `0` and "can't tell" differ. |
| **What went wrong is shown at this computer only.** In development, the error's name on a failed page, in the answer of a server function or an endpoint and in the Admin Console, and the page with the errors of a build that failed, are for local requests, as Studio is. Everybody else gets what production answers. Passwords in it are hidden. What is told now includes what the database said and the statement (`ui/pages/orders.lynz:14`); a server function answers it as JSON, where it was text. | Open the app at `localhost`, or read the terminal. An error page of your own asks `app.showsErrorsTo(req)`. |
| **The rule `url`** wants a host and refuses spaces and line breaks, where `http://` at the start was enough. The rule `int` refuses `1_000`. | Trim what is pasted before you validate it. |
| **A page over its `//lyn:ratelimit`** answers `429` in words. It was JSON before. Endpoints and requests that ask for JSON get JSON as before. | Nothing. |
| **A second file extension.** Source files may end in `.lzig` as well as `.lynz`, and [mean the same](project-structure.md#file-extensions). | Nothing. A `.lzig` file that lay in the source folder without being read is part of the app now. |
| **An unknown name in `LYN_ENV` or `APP_ENV` is production**, where it was development: `staging`, `live`, `prodution`. So is `APP_ENV=production` beside a `LYN_ENV` that says something else. A warning names it. | Where you develop, write `local`, `development` or `test`, or nothing. |
| **`.env` is read as other tools read it.** `APP_ENV="production" # live`, a comment after a tab and a byte order mark at the start gave a wrong value, so the app could start in development. One that is there and can't be read ends the start; `Env.loadFile` returns `error.EnvUnreadable`. A line that isn't UTF-8 text makes the app run as in production. | A value with ` #` in it needs quotes, as before. |
| **`DB_PATH` may be `sqlite:database/app.sqlite`**, as other tools write it. Another database's address (`postgres://...`) ends the start; the app went on without a database before. | Open another database in the setup, with `s.useDb`. |
| **Roles, groups and permissions that another process changes** count at the next check, at most about two seconds later. A process read them once, when it started. What the setup gives in code stays. | Nothing. |
| **A database file that is replaced while the app runs** (`mv new.sqlite database/app.sqlite`) is opened at the next use. The app went on with the file that was gone, and what it wrote was lost. While the file is away, each use is an error. | Nothing. |
| **After SQLite has ended a transaction by itself**, each statement up to `commit` or `rollback` is `error.TransactionEnded`. They were kept one by one before. | Nothing, if you roll back on an error. |
| **A day of the month and a weekday in one schedule**: either is enough, as in cron. `0 0 1 * 1` is the first and every Monday; it was a first that is a Monday. `5/15` is from 5 to the end; it was minute 5 only. Numbers are digits only. | Look at schedules that name both days. For a first that is a Monday, let the task look at the date. |
| **A job that is done is written down when the database takes it again**, however long that takes, as long as the worker lives. It ran twice when the database refused once. A worker that stops tries for up to 30 seconds more (`Queue.keep_result_sec`). | If you call `Queue.workNext` yourself: `error.ResultNotKept` says that the job ran and its end isn't written yet. Go on calling it. |
| **Of a job that failed, a page reads "The job failed"**, in development too. The reason is in Studio, in `lynz queue:failed` and in the log. | Code that compares the text (`Failed`, `Dead-lettered after max retries`) should look at `.status`. |
| **`lynz schedule:run` ends with 1 when a task failed**, and `lynz queue:work --stop-when-empty` when the database couldn't be asked. `--threads` refuses what isn't a number. | A crontab or a deploy script sees the failure now. |
| **While the app's accounts can't be read, nobody comes in to the Admin Console** by them, the developer at this computer included: a `403` page, and `503` from its API. `LYN_ADMIN_PASSWORD`, `guard` and `authenticate` go on. | Nothing. |
| **`lyn.auth.logout` is an error when the session couldn't be ended**, and the visitor stays signed in. It said nothing before. `AuthManager.endSession` is `destroySession` with that error. | Nothing, if you call it with `try`. |
| **`LYNZ011` finds more**: guards that only look like one (`//lyn-auth admin`, `// @lyn:auth`), a `type=`, `order=` or `danger=` of `//lyn:admin` with a wrong value, a method that doesn't exist, `//lyn:ratelimit` without numbers and `//lyn:service` without a name. | Run `lynz check` and follow the messages. |
| **`make:crud` for a table that is there** leaves out columns that hold secrets (`password_hash`, `remember_token`, `api_key`) or rights (`role`, `is_admin`, `permissions`), and a field that is empty stays `NULL`. A comment in the page names what is left out. Name columns to have them on the page: `lynz make:crud users name email role`. | Make pages of Studio's or `make:crud`'s again (`--force`) if they show a table with such columns. |
| **Pages of `make:crud` keep whole numbers and ids as texts** (`"id":"7"`). A browser rounds those past 9007199254740991, and the page changed another row. A text that nobody touched keeps its spaces, and a row that the database leaves out isn't told as saved or deleted. | Pages that are there go on as they are. Make them again (`--force`) if a table has such numbers. |
| **`<meta name="lyn-permissions">` is only on pages whose browser code asks**: with `isAllowed`, or a `permission` in markup that the browser renders again. It was on every page of an app with permissions. | Nothing, unless a script of your own reads it. |
| **`lyn.uikit.addComponent`, `installBundle` and `exportBundle` are gone.** | Use `lynz ui:add`, `ui:install` and `ui:export`. |
| **`lynz build --out` takes a full path** as it is. It was put below the project's folder. | Nothing. |
| **On Linux, `lynz queue:work my-app`** and the other commands of an app run it in the folder that they are given. They ran it where they were typed, without its `.env` and its database. | Nothing. `cd my-app` and `lynz queue:work` works as before. |

### First Steps (December 2026)

| What changed | What you do |
| --- | --- |
| **A program of `lynz build` runs in production mode** when neither `LYN_ENV` nor `APP_ENV` is set, there or in `.env`, and so needs an `APP_KEY`. It ran in development mode. | Set `APP_KEY` and `LYN_ENV=production`, or `APP_ENV=development` where you develop. |
| **Unknown commands and options are refused**, by `lynz` and by the app's own program. They were ignored. | Correct the ones that a script gives. |
| **A folder without an app is refused**: no `lyn.json` in it or above, no `ui/` and no `.lynz` file. In a folder inside an app, a command is about that app. | Nothing. |
| **A page that needs a user sends signed-out visitors to `/login`**, when the app has such a page and the directive names no other with `redirect=`. It answered `401`. Server functions and endpoints still do. | A test that expects `401` from such a page expects `302` now. |
| **`lynz new` makes an app with accounts** (`/register`, `/login`, `/dashboard`). | `--minimal` makes one without. |
| **`make:crud` says who may open the page.** `--public` opens it to everybody. | Nothing: pages that are there stay as they are. |
| **New migrations are named `2026_12_24_231527_create_notes.sql`.** The older names, `20261224_231527_...` and `001_...`, go on working and run before the new ones. | Nothing. |
| **A page without a title of its own, in an app without a name**, has the name of the app's folder. It was "Lyn-Zig App". | Set `"name"` in `lyn.json`. |

---

## Common Mistakes & Troubleshooting

### 1. Container unreachable when binding to `127.0.0.1`

Inside Docker or cloud VMs, binding to `127.0.0.1` only accepts traffic from inside the container. Set `APP_HOST=0.0.0.0` (when exposing a container port) or keep `127.0.0.1` when Caddy/Nginx runs on the same host.

### 2. Shipping `AdminPanel` in production without `LYN_ADMIN_PASSWORD_HASH`

`AdminPanel` intentionally fails closed with HTTP `403`. Generate a PBKDF2 hash with `lyn.auth.hashPasswordDefault` (see Step 4) and inject it via environment variable.

### 3. The server exits at startup with `APP_KEY must be set to at least 32 random bytes`

You are in production mode (`LYN_ENV` or `APP_ENV` is `production`, or a name that Lyn doesn't know) and `APP_KEY` is missing or shorter than 32 bytes, for example the old `change-me-in-production` placeholder. Set it to the output of `openssl rand -hex 32`. In your own binary, a short secret shows up as `error.WeakSecret` from `AuthManager.init`.

### 4. Studio or `/_lyn/hmr` answers `403` on a remote dev box

Dev tools only answer requests from the same machine, with a loopback `Host` (`localhost`, `127.0.0.1`, `[::1]`) and no header that names a visitor elsewhere. Use an SSH tunnel (`ssh -L 8080:127.0.0.1:8080 devbox`) and open `http://localhost:8080`, instead of the LAN IP or a public tunnel URL.

### 5. Copying `zig-out/bin/my-app` without `public/`

`runtime/dist/*.js` and Admin HTML are embedded inside the binary via `@embedFile`, while your project's `public/` directory (CSS, images, logos) is read from disk at `app.base_dir/public/`. Deploy `public/` alongside your binary (and set `app.base_dir` if running from a different working directory). Lyn never serves dotfiles from `public/` (only `/.well-known/` is allowed) and never follows a symlink that points outside `public/`.

---

## Try It Yourself

1. Build both `zig build -Doptimize=ReleaseSafe` and `zig build -Doptimize=ReleaseSmall -Dsqlite=false` and compare the binary sizes with `ls -lh zig-out/bin/lynz`.
2. Start the release binary with `./zig-out/bin/lynz serve examples/site --no-hot --port 8080` and open the page's source: it links `/_lyn/lyn.js?v=...`. Verify that `curl -I` of that address returns `Cache-Control: public, max-age=31536000, immutable`, and without `?v=...` `no-cache` (plus the default `X-Content-Type-Options: nosniff` and `Cross-Origin-Opener-Policy: same-origin` headers).
3. Run `LYN_ENV=production ./zig-out/bin/lynz serve examples/site --port 8080` without `APP_KEY` and watch it refuse to start. Then add `APP_KEY="$(openssl rand -hex 32)"` and confirm `curl -i http://127.0.0.1:8080/_lyn/studio` no longer reaches Studio.

## Next Steps

- [Known Limits & Roadmap](limits.md) — understand current boundaries before a large production rollout.
- [Lyn-Zig for Large Teams](teams.md) — CI pipelines and multi-team workflows.
- [Microservices & `--split` Mode](microservices.md) — scale heavy services independently using the same compiled binary.
