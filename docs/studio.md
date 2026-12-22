# Lyn Studio (`/_lyn/studio`) & Dev Error Page

## What You'll Learn

When you are building a full-stack app, bugs usually hide in the seams between layers: *Did my route actually register? What SQL rows are in SQLite right now? How many milliseconds did that RPC take? Why did `.env` load the wrong port?*

**Lyn Studio (`src/dev/studio.zig`)** is a zero-dependency, embedded (`@embedFile("studio.html")`) developer dashboard served automatically at `/_lyn/studio` whenever `lynz serve` runs.

In this guide you will learn:

1. How to open and navigate every tab in Lyn Studio (`Overview`, `Routes & RPC`, `Components`, `Services`, `Middlewares`, `Impersonation`, `Database & SQL`, `Migrations`, `Queue`, `Live`, `Profiler`, `UI Kit`, `Diagnostics`).
2. How Studio protects secrets with automatic `.env` redaction and **strict local-only + `X-Lyn-Studio: 1` guards** (and why it is switched off in production mode).
3. How to mount `Studio`, `Profiler`, and `renderDevErrorPage` inside your own custom Zig app.
4. When to use **Lyn Studio** vs. **Lyn Admin (`/_lyn/admin`)**.

### Plain-English Mental Model

Think of **Lyn Studio** as your flight-deck instrument panel during local development:

- Every HTTP request that passes through `lyn.App` is recorded in a thread-safe 200-entry ring buffer inside `lyn.studio.Profiler`.
- Every discovered route, server RPC, microservice group, middleware, SQLite table, queue stat, and live channel is inspectable in one browser tab — plus there is a built-in **Admin** link to jump straight to `/_lyn/admin`.
- Because Studio can inspect database tables and run SQL queries, it is **strictly development-only** and refuses every non-localhost request with HTTP `403`.

---

## Step 1: Opening Lyn Studio

Start any project or showcase app:

```bash
./bin/lynz serve examples/taskboard --port 8080
```

Open `http://127.0.0.1:8080/_lyn/studio` in your browser.

---

## Step 2: Every Lyn Studio Feature & API Endpoint

| Studio Tab / Feature | Backing API Endpoint | What It Shows & Does |
| --- | --- | --- |
| **Overview & Masked `.env`** | `GET /_lyn/studio/api/overview` | Framework/Zig version, navigation mode (`spa`/`mpa`), file/component/island counts, route/RPC counts, DB connection & table count, recent requests/errors, and every `.env` variable as `{"key", "value", "masked"}`: a secret comes with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole). The page's **Unmask** and **Copy** fetch the full value from `POST .../env/reveal` (`{"key": "APP_SECRET"}`), which only gives values loaded from `.env` (else `404`). |
| **Routes & RPC Explorer** | `GET /_lyn/studio/api/routes` | Separate lists of Pages (with layout & directives), Endpoints (method, pattern, directives), and Server Functions (RPCs with `//lyn:auth` & `//lyn:service`). |
| **Components (component graph)** | `GET /_lyn/studio/api/graph` | Every component with its props, what it renders, the pages with their layouts, and who reads or writes each context ([below](#the-components-tab-the-component-graph)). |
| **Microservices** | `GET /_lyn/studio/api/services` | Lists every discovered `//lyn:service` group and its `lynz split:plan` status. |
| **Middleware Matrix** | `GET /_lyn/studio/api/middlewares` | Shows global `Pipeline` entries, built-in security directives, and per-route protection status. |
| **Dev Impersonation** | `GET /_lyn/studio/api/impersonation`, `POST .../start`, `POST .../stop` | Switch active test personas in development to verify RBAC views without logging out. |
| **SQLite Browser & SQL Runner** | `GET .../db/tables`, `GET .../db/rows`, `POST .../db/query` | Lists tables with row counts and column schemas (`PRAGMA table_info`), browses paginated rows, and runs `SELECT`/`PRAGMA`/`EXPLAIN` queries (`INSERT`/`UPDATE`/`DELETE` blocked unless `allowWrite: true` is explicitly toggled). The result shows as a table, one column per field (`NULL` marked, JSON values inline); **JSON** shows the raw response. |
| **Migrations** | `GET .../migrations`, `POST .../run`, `POST .../rollback` | Lists the migrations of `migrations/`, and runs them or rolls the last batch back, in the app's database. |
| **Queue Monitor** | `GET /_lyn/studio/api/queue`, `POST .../work`, `POST .../retry`, `POST .../forget` | The app's jobs with their progress and errors. Runs waiting jobs (up to 50), and retries or forgets failed ones. |
| **Live Hub Inspector** | `GET /_lyn/studio/api/live` | Lists active channel keys tracked in `LiveHub`. |
| **Request Profiler** | `GET /_lyn/studio/api/profiler`, `POST .../clear` | Newest-first timeline of the last 200 requests showing method, path, HTTP status, duration in milliseconds, and route kind (`page`, `endpoint`, `rpc`, `runtime`, `static`, `admin`). |
| **UI Component Catalog** | `GET /_lyn/studio/api/ui/catalog`, `POST /_lyn/studio/api/ui/add` | Browse the 5 built-in UI Kit components and install them into `ui/components/` with one click. |
| **Compiler Diagnostics** | `GET /_lyn/studio/api/diagnostics` | Live scan of all `.lynz` files showing any `LYNZ001`–`LYNZ011` problems with file, line, and column. |

### The Components tab: the component graph

- Every component of the project (a `fn` that returns `lyn.Node`) as a box: pages (with their route), layouts (`Layout` of `ui/pages/layout.lynz` and of the folders under it) and components, in columns from the pages to what they render.
- **Renders**: an arrow from a component to each component it uses, labelled with the attributes it passes (`title, count, children`). Tags inside `{...}` count too (`{lyn.map(&rows, (r) => <Row item={r} />)}`). A layout's dashed arrow points to the pages it wraps.
- **Props** are the component's parameters, with their Zig types as written: a `?T` parameter is optional (the tag may leave it out), every other one is required. Zig parameters have no default values, so `default` is always `null`. `*lyn.Request` and `std.mem.Allocator` parameters are filled in by the server and aren't props.
- **Contexts**: shared browser state (`var cartCount = lyn.context("cartCount", 0);`) and request values that stay on the server (`lyn.serverContext([]const u8, "plan")`) as round boxes. An orange arrow goes from each component that writes a context (a handler assigns to the variable: `cartCount += qty`), a dotted one to each component that only reads it. Any function that calls `lyn.serverContext` reads that key, server functions included. The setup file (lyn.json `"bootstrap"`) is a writer of what it defines: `contexts.provide("theme", .allow, f)` or `.guard` gives the shared context `lyn.context("theme", ...)` starts with; `.server_only` (and `contexts.define`/`contexts.set` without a policy for the browser) is server context.
- A component's `id` is its file in the sources folder without `.lynz`, and its name (`components/card.Card`): two files may each have a component of the same name.
- Click a box for its details: the props with their types, what it renders and with which props, who renders it (and a required prop they leave out), the layouts around it, and its contexts. Clicking a context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing renders, and files whose markup doesn't parse (`LYNZ001`), are listed when nothing is selected; the rest of the graph is still drawn.
- `GET /_lyn/studio/api/graph` answers the same data as JSON: `{components: [{id, name, file, line, kind, route, layouts, props: [{name, type, required, default}], renders: [{component, tag, props, line}], contexts: [{id, key, kind, access, variable}]}], contexts: [{id, key, kind, default, readers, writers}], problems: [{file, line, message}]}`. It is built from the same scan `lynz check` makes (`src/compiler/graph.zig`). Every Lyn port answers it in this shape and draws it with the same view (`src/dev/studio-graph.js`, inlined into the Studio page).

---

## Step 3: Mounting Studio, Profiler & Dev Error Page in Custom Zig Apps

If you embed `lyn.App` in your own `src/main.zig`, mount Studio **only** when `is_dev` is `true`:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn attachDevTools(
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *lyn.App,
    env: *const lyn.env.Env,
    conn: *lyn.db.Connection,
    hub: *lyn.live.LiveHub,
    q: *lyn.queue.Queue,
    profiler: *lyn.studio.Profiler,
    is_dev: bool,
) !?lyn.studio.Studio {
    if (!is_dev) return null; // and in production set app.production = true: Studio then never answers

    app.debug = true;
    app.on_request = lyn.studio.Profiler.recordHook;
    app.on_request_ctx = profiler;

    var stu = lyn.studio.Studio.init(allocator, app, profiler);
    stu.io = io;
    stu.project_dir = ".";
    stu.env = env;
    stu.db = conn;
    stu.live = hub;
    stu.queue = q;
    return stu;
}
```

Then mount `app.mountStudio(lyn.studio.Studio.handleHttp, &stu);` on a stable address (for example a local variable in `main` with `defer stu.deinit();`).

### `.lynz`-Mapped Dev Error Page

For custom error handlers during development, render a dark-themed diagnostic page showing the exact `.lynz` file and line number (the error name, file and message are HTML-escaped, so source snippets or request data in them can't inject markup):

```zig
const err_html = try lyn.studio.renderDevErrorPage(
    req.allocator,
    "SqlStepFailed",
    "ui/pages/tasks.lynz",
    42,
    "UNIQUE constraint failed: tasks.slug",
);
return lyn.Response.htmlOwned(req.allocator, 500, err_html);
```

---

## Where Does Each Line Run?

| Feature | Runs On | Notes |
| --- | --- | --- |
| `Profiler.recordHook` & `Studio.handleHttp` | Native Zig Dev Server | Thread-safe (`lyn.sync.Mutex`) recording across concurrent worker threads. |
| `studio.html` UI | Browser (localhost only) | Embedded in binary via `@embedFile("studio.html")`; zero external CDN dependencies. |

### What Reaches the Browser (Security)

- **Strict Local-Only Enforcement**: On every single request, `Studio.handleHttp` checks that Studio is enabled, that `app.production` is off, and that the request really comes from your own machine:
  1. the socket peer is a loopback address (`127.x.x.x`, `::1`);
  2. no header says that a tunnel or a proxy asks for somebody elsewhere (see [below](#tunnels-and-proxies-in-front-of-lynz-serve)): those run on your machine too, so all their visitors come from `127.0.0.1`;
  3. the `Host` header is `localhost`, `*.localhost`, `127.0.0.1` or `[::1]` (any port). This blocks **DNS rebinding**, where an evil web page makes its own domain point at `127.0.0.1` so your browser talks to Studio on its behalf;
  4. the browser does not report the request as cross-site (`Sec-Fetch-Site: cross-site`, or a foreign or `null` `Origin`).

  Anything else (such as a remote IP like `203.0.113.5`) immediately receives HTTP `403 {"error":"Lyn Studio is restricted to localhost in development mode"}`, with the name of the header that told, if one did. In production mode (`LYN_ENV=production` / `app.production = true`) the App does not route to Studio at all, even if it is mounted.
- **CSRF Header on Mutations**: Every non-`GET`/`HEAD`/`OPTIONS` call under `/_lyn/studio/api/*` requires header `X-Lyn-Studio: 1` and passes `middleware.verifySameOrigin`.
- **Automatic `.env` Redaction**: Any env key containing `SECRET`, `PASSWORD`, `PASS`, `TOKEN`, `KEY`, `PRIVATE`, `CREDENTIAL`, `DSN`, or `AUTH` has its middle hidden in `api/overview` (`sk_l••••••••3f9a`, or `••••••••` under 8 characters); the full value is never in it. Only `POST /_lyn/studio/api/env/reveal`, with the same `X-Lyn-Studio: 1` and same-origin checks as `db/query`, gives it (`GET` is `405`), and only for values loaded from `.env`, not the process environment.
- **Hardened Headers**: Studio sets `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, and `Cache-Control: no-store`.
- **Changes Need `POST`**: every action that changes something answers `405` to a `GET`, so a link or an image can't trigger it.
- **Read-Only SQL by Default**: `POST /_lyn/studio/api/db/query` rejects write queries (`INSERT`, `UPDATE`, `DELETE`, `DROP`) with HTTP `403` unless `allowWrite: true` is explicitly passed. So are `PRAGMA`s that set a value (`PRAGMA foreign_keys = OFF`), also behind `EXPLAIN`.
- **Bounded Paging**: `?page=` values are capped at 1,000,000, so a huge page number can't overflow and crash the server.

### Tunnels and proxies in front of `lynz serve`

One rule (`lyn.security.isDevRequestAllowed(req)`) decides who is the developer, for Studio, `/_lyn/hmr`, the Admin Console without a password, its dev quick login, and `//lyn:auth` routes of an app without users. Visitors of a tunnel or proxy get your pages, and `403` for these tools.

Every address in `X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`, `X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP`, `Forwarded` (`for=`) and headers whose names end like these (`X-Original-Forwarded-For`) has to be an address of your own machine, and every name in `X-Forwarded-Host` one of its names. What can't be read (`unknown`) counts as somebody elsewhere. `app.trusted_proxies` changes nothing here.

A proxy on your machine that only you use keeps working if it sends the `Host` you typed and addresses of your machine. nginx:

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

Apache sends `X-Forwarded-For` by itself, and needs `ProxyPreserveHost On`.

**What Lyn can't detect:** whatever passes on no address looks exactly like your own browser, and opens these tools to all its visitors. Never put one of these in front of a dev server that others can reach:

- raw TCP forwards: `ssh -R`, `ngrok tcp`, a port forwarded in your router;
- a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`.

To show somebody your app, use an HTTP tunnel such as ngrok or cloudflared, or run it in [production mode](standalone.md#step-4-production-mode-for-lynz-serve-lyn_envproduction). To use Studio on a remote machine yourself, `ssh -L` is fine: only you can connect to it.

---

## Common Mistakes & Troubleshooting

### 1. Getting `403` when accessing Studio from another machine or Docker container bridge IP

Studio intentionally refuses requests that don't come from your own machine (see the four checks above). In Docker dev containers, use port forwarding (`-p 127.0.0.1:8080:8080`) or SSH tunneling (`ssh -L 8080:127.0.0.1:8080 devbox`) so traffic arrives locally, and open it as `http://localhost:8080` or `http://127.0.0.1:8080`. A LAN IP (`http://192.168.1.20:8080`), a custom hostname, a public tunnel (ngrok, Cloudflare Tunnel) or a local reverse proxy will always get `403`. **Never** expose Studio publicly.

### 2. Profiler shows `0` requests in a custom Zig binary

Make sure you hooked up both `app.on_request = lyn.studio.Profiler.recordHook;` **and** `app.on_request_ctx = &profiler;`.

### 3. Confusing Studio with Admin Console for production operators

Never ship Studio to production. For production dashboards, KPIs, CSV imports, and user role management, use **Lyn Admin (`/_lyn/admin`)** — see [Admin Console & Granular RBAC](admin.md).

---

## Try It Yourself

1. Run `./bin/lynz serve examples/coop --port 8080`.
2. Click around the BayaniCoop app (`/savings`, `/loans`, `/approvals`), then open `http://127.0.0.1:8080/_lyn/studio`.
3. Open **Database**, inspect the SQLite tables, run `SELECT * FROM coop_loans LIMIT 10;`, and check the **Profiler** tab to see the microsecond timings of every request.

## Next Steps

- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — build production-safe dashboards for non-developer operators.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — understand the live dev server loop.
- [Testing & Headless Browser E2E](testing.md) — test Studio and Profiler programmatically in `zig build test`.
