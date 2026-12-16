# Standalone Native Zig Binaries

## What You'll Learn

When it is time to deploy to a Linux VPS, Fly.io, Railway, Render, Docker scratch container, or bare-metal server, most web frameworks make you ship an entire runtime (Node.js, Python virtualenv, Ruby gems, JVM, or PHP-FPM + Nginx).

Because Lyn-Zig embeds every minified browser script (`runtime/dist/*`), Studio, and Admin HTML directly into your executable via Zig's comptime **`@embedFile`**, your entire full-stack application compiles into **one standalone native binary** with zero Node.js and zero external Zig packages.

In this guide you will learn:

1. How to wire `lyn.App`, `lyn.HttpServer`, SQLite WAL, `SecurityHeaders`, `Permissions`, `LiveHub`, and `AdminPanel` in a production `src/main.zig`.
2. How Zig's optimization modes (`Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`) and `-Dsqlite=false` affect your binary.
3. How to terminate HTTPS/TLS cleanly in front of `lyn.HttpServer` using Caddy or Nginx.
4. A complete pre-deployment production security checklist.

### Plain-English Mental Model: Inside Your Compiled Binary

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
    return lyn.Response.jsonValue(req.allocator, 200, .{
        .ok = true,
        .version = lyn.version,
    });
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

    const is_prod = std.ascii.eqlIgnoreCase(env.getOr("APP_ENV", "production"), "production");
    const host = env.getOr("APP_HOST", "0.0.0.0");
    const port: u16 = @intCast(env.getInt("APP_PORT", 8080));
    const db_path = env.getOr("DB_PATH", "app.db");
    const app_secret = try env.require("APP_SECRET");

    // 2. Open SQLite3 in WAL mode
    var conn = try lyn.db.Connection.openSqlite(gpa, db_path, true);
    defer conn.deinit();

    // 3. Auth + Persistent Granular RBAC
    var perms = lyn.permissions.Permissions.init(gpa);
    defer perms.deinit();
    try perms.attachDb(&conn);

    var auth_mgr = try lyn.auth.AuthManager.init(gpa, app_secret);
    defer auth_mgr.deinit();
    auth_mgr.attachPermissions(&perms);

    // 4. Configure App + SecurityHeaders
    var app = lyn.App.init(gpa);
    defer app.deinit();
    app.io = io;
    app.hot = !is_prod;
    app.debug = !is_prod;

    var sec = lyn.middleware.SecurityHeaders{
        .frame_options = "SAMEORIGIN",
        .referrer_policy = "strict-origin-when-cross-origin",
        .hsts_max_age = if (is_prod) 31536000 else null,
    };
    try app.use("SecurityHeaders", lyn.middleware.SecurityHeaders.handle, &sec);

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
    var srv = lyn.HttpServer.init(gpa, io, &app, .{ .host = host, .port = port });
    try srv.listenAndServe();
}
```

---

## Step 2: Building for Production (`ReleaseFast` vs. `ReleaseSafe`)

| Build Command | Safety Checks | Binary Size & Speed | Recommended For |
| --- | --- | --- | --- |
| `zig build` (`Debug`) | Full runtime safety + stack traces | Largest, slower | Local development & `zig build test` |
| `zig build -Doptimize=ReleaseSafe` | Keeps bounds/overflow safety checks | Very fast, safe | **Recommended first production deploy** (catches UB cleanly) |
| `zig build -Doptimize=ReleaseFast` | Maximum optimization | Fastest throughput | High-load production servers after thorough testing |
| `zig build -Doptimize=ReleaseSmall` | Optimizes for minimal size | Smallest footprint | Constrained edge containers & embedded targets |
| `zig build -Dsqlite=false` | Pure Zig (zero C linking) | No `libsqlite3` dependency | Static/freestanding API gateways without local SQLite |

Full release build workflow:

```bash
./bin/lynz check
./bin/lynz cache
zig build test
zig build -Doptimize=ReleaseSafe
```

---

## Step 3: HTTPS / TLS Termination Behind Caddy

Terminate TLS in front of your Zig binary with a 3-line `Caddyfile` (automatic Let's Encrypt certificates and HTTP/2 + HTTP/3):

```caddyfile
myapp.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

Or behind Nginx, make sure SSE streaming endpoints (`/_lyn/live?stream=1`, `/_lyn/events`) keep `proxy_buffering off;`.

---

## Production Security Checklist

1. `app.debug = false` and `app.hot = false` (do not mount `Studio` or `HmrHub`).
2. `APP_SECRET` is at least 32 random bytes stored outside Git.
3. `AdminPanel` runs with `.production = true`, a PBKDF2 `LYN_ADMIN_PASSWORD_HASH` (or `guard`/`ability`), and `.allowed_hosts` configured.
4. `SecurityHeaders.hsts_max_age = 31536000` is enabled behind HTTPS, and cookies use `.secure = true`.
5. `ContextRegistry.strict_mode = true` if you export shared context values.
6. Back up your SQLite WAL database cleanly (using SQLite `.backup` or `VACUUM INTO`, never raw `cp` while writing).

---

## Common Mistakes & Troubleshooting

### 1. Container unreachable when binding to `127.0.0.1`

Inside Docker or cloud VMs, binding to `127.0.0.1` only accepts traffic from inside the container. Set `APP_HOST=0.0.0.0` (when exposing a container port) or keep `127.0.0.1` when Caddy/Nginx runs on the same host.

### 2. Shipping `AdminPanel` in production without `LYN_ADMIN_PASSWORD_HASH`

`AdminPanel` intentionally fails closed with HTTP `403`. Generate a PBKDF2 hash via `lyn.auth.hashPassword` and inject it via environment variable.

### 3. Copying `zig-out/bin/my-app` without `public/`

`runtime/dist/*.js` and Admin HTML are embedded inside the binary via `@embedFile`, while your project's `public/` directory (CSS, images, logos) is read from disk at `app.base_dir/public/`. Deploy `public/` alongside your binary (and set `app.base_dir` if running from a different working directory).

---

## Try It Yourself

1. Build both `zig build -Doptimize=ReleaseSafe` and `zig build -Doptimize=ReleaseSmall -Dsqlite=false` and compare the binary sizes with `ls -lh zig-out/bin/lynz`.
2. Start the release binary with `./zig-out/bin/lynz serve examples/site --no-hot --port 8080` and verify `curl -I http://127.0.0.1:8080/_lyn/lyn.js` returns `Cache-Control: public, max-age=31536000, immutable`.

## Next Steps

- [Known Limits & Roadmap](limits.md) — understand current boundaries before a large production rollout.
- [Lyn-Zig for Large Teams](teams.md) — CI pipelines and multi-team workflows.
- [Microservices & `--split` Mode](microservices.md) — scale heavy services independently using the same compiled binary.
