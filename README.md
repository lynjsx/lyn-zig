# Lyn-Zig (`.lynz`)

**Systems-grade speed meets full-stack JSX ergonomics.** A zero-dependency full-stack **Zig 0.17+** framework for interactive web apps — no JavaScript framework, no bundler, and **no Node.js required** at runtime.

Write reactive UI components as typed Zig functions with JSX-style markup (`.lynz`), zero `async`/`await` (server RPCs auto-await and `lyn.call()` tracks external requests & file upload `$progress`), realtime `lyn.live()` database subscriptions (SQLite write hooks, ETag `304`, native SSE `?stream=1`, Redis RESP2, Mercure), durable background job queues with live progress tracking, multipart uploads & pure-Zig AWS SigV4 S3/R2 storage, Mailer (`.lynz` HTML emails, SMTP, Resend/Postmark/Mailgun), 5-field Cron Scheduler, OAuth 2.0 PKCE S256, `--split` microservices mesh, native SQLite3 + multi-dialect Query Builder / Migrator / ORM, a built-in LSP 3.17 server (`lynz lsp`), HTTP & headless Chrome CDP E2E testing (`AppTester` & `BrowserSession`), an Application Admin Console (`/_lyn/admin`) with RFC-4180 CSV Import & Granular RBAC Permission Objects, and **Lyn Studio (`/_lyn/studio`)** — compiled into a **single native Zig binary** with the browser runtime embedded via `@embedFile`.

- **LynJSX Ecosystem Umbrella**: https://lynjsx.com (Lyn PHP, Lyn Rails, Lyn Go, Lyn Perl, Lyn Python, Lyn Java, **Lyn Zig**)
- **Docs**: [`docs/README.md`](docs/README.md) · [`docs/snippets.md`](docs/snippets.md) · [`llms.txt`](llms.txt)
- **Requirements**: **Zig 0.17.1+** (zero external Zig package dependencies; optional `-Dsqlite=false` for pure-Zig freestanding builds; Node.js not required)

```zig
const lyn = @import("lyn");

pub fn addToCart(sku: []const u8, qty: i64) !i64 {
    _ = sku;
    return qty;
}

//lyn:route GET /
//lyn:permission shop.view label="Browse Tea Catalog" group="Shop" enforce=false
pub fn ProductCard(sku: []const u8, name: []const u8) lyn.Node {
    var qty = lyn.state(1);
    var inCart = lyn.state(0);

    return (
        <article class="card" permission="shop.view">
            <h2>{name}</h2>
            <p>Qty: {qty}</p>
            <button onClick={() => qty = @max(1, qty - 1)}>-</button>
            <button onClick={() => qty += 1}>+</button>
            <button onClick={() => inCart = addToCart(sku, qty)}>Add to cart</button>
            <p>{inCart} in your cart</p>
        </article>
    );
}
```

That's the whole model:

- **Finished HTML on first paint.** `ProductCard` renders on the server in compiled native Zig with zero interpreter overhead.
- **Zero JS on static pages.** Static `.lynz` components ship **0 bytes** of JavaScript. Interactive islands load an embedded minified core runtime (`/_lyn/lyn.js`) and tree-shake only the `__pe.zig.*` helpers they actually call.
- **Direct Server Functions (RPC).** Calling a Zig server function from an event handler automatically emits `await __lyn.rpc("addToCart", [...])` over `POST /_lyn/rpc` with `X-Lyn-Rpc: 1`, same-origin CSRF checks, `//lyn:auth`, `//lyn:permission`, `//lyn:ratelimit`, and transparent `//lyn:service` microservice offload.

---

## Quickstart

```bash
# Build the lynz CLI binary and run the full test suite
zig build && zig build test

# Scaffold a new project (presets: default fullstack, --minimal, --api, --saas)
./bin/lynz new my-app
cd my-app

# Static-check templates & inspect routes/RPCs/permissions
../bin/lynz check
../bin/lynz list

# Start the live dev server + Lyn Studio (/_lyn/studio) + Lyn Admin (/_lyn/admin)
../bin/lynz serve --port 8080
```

Or run any of the 4 standard full-stack showcase apps immediately (all backed by live SQLite3, push SSE HMR, SPA `<lyn-slot>` layouts, Lyn Studio, and Admin Console):

```bash
./bin/lynz serve examples/site --port 8080       # Kumo Tea & Craft storefront
./bin/lynz serve examples/taskboard --port 8080  # Zig TaskBoard (DnD + CSV Import + --split)
./bin/lynz serve examples/roster --port 8080     # ShiftGrid Hospital Roster
./bin/lynz serve examples/coop --port 8080       # BayaniCoop Member Portal
```

---

## Key Features

### Frontend & Reactivity
- **Reactive `.lynz` Components & Zero `async`/`await`**: `lyn.state()`, shared `lyn.context()` across islands (with `server_only`/`allow`/`guard`/`strict` policies), HTML5 Drag-and-Drop events, `onMount`, trusted `html={...}`, and 60+ tree-shaken Zig stdlib helpers (`__pe.zig.*`).
- **Reactive `lyn.call()` Wrapper**: wraps external REST APIs, browser Promises, and multipart `File`/`Blob` uploads with live 0–100% `$progress`, race protection, and abort-on-unmount.
- **File-Based Pages & SPA Navigation**: `ui/pages/products/[slug].lynz` -> `/products/{slug}`, `//lyn:route`, nested `Layout` + `<lyn-slot>`, `NotFound`, reactive `Page`, shallow URL history updates (`lyn:popstate`), and seamless SPA swaps.
- **Semantic Z-Index Layer Manager**: `ZIndex` (`base: 0` through `tooltip: 800`, `next`, `current`, `release`) with exact SSR + browser parity (`src/ui/zindex.zig` & `runtime/zig.js`).
- **Shareable UI Component Kit**: built-in `DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal` (`lynz ui:list|ui:add|ui:export|ui:install` with `.lyn-ui.json` bundles).
- **Hot Reloading & Built-in LSP 3.17 (`lynz lsp`)**: SSE hot reloading (`/_lyn/hmr`) plus zero-dep stdio LSP 3.17 (diagnostics, hover, completions, document symbols) for VS Code, Neovim, Zed, and Helix.

### Realtime, Queues, Scheduler & Microservices
- **Scale-Out Realtime `lyn.live()` Subscriptions**: `LiveHub` with deny-by-default `channel(pattern, guard)`, automatic SQLite write hooks (`watch(table)`), multiplexed ETag `304`, native SSE (`/_lyn/live?stream=1`), deny-by-default `BroadcastHub` (`/_lyn/events`), `EventBus`, and Redis RESP2 / Mercure transports.
- **Durable Job Queue & Live UI Progress**: `Queue` (SQLite `_lyn_jobs` + Memory) with priority queues, delayed jobs, `unique_key` deduplication, crash-safe leases, exponential backoff retries, dead-letter recovery, live `job_ctx.progress()` -> `jobProgress()`, and `lynz queue:work|status|failed|retry`.
- **Scheduled Cron Runner**: 5-field `CronExpression` evaluator, fluent `Scheduler` (`everyMinute`, `hourly`, `daily`, `weekdays`), `noOverlap()` locks, and `lynz schedule:list|run|work`.
- **Microservices `--split` Mode**: annotate functions with `//lyn:service billing`, run `lynz split:plan --replicas=2 --port=8080`, HMAC-SHA256 `ServiceAuth` tokens bound to method/path/body with a replay cache, `X-Lyn-Hops` HTTP `508` loop protection, and multi-replica round-robin load balancing.

### Full-Stack Backend, Admin Console & Testing (Zero Dependencies)
- **Database, Migrations & ORM**: native SQLite3 C-ABI driver (WAL mode, prepared statements, busy timeout), multi-dialect SQL (`sqlite`, `postgres`, `mysql`, `sqlsrv`), `QueryBuilder`, `BEGIN IMMEDIATE` + nested `SAVEPOINT` transactions, `lockForUpdate()`, `upsert()`, `Schema` & `TableBuilder`, `Migrator`, `ModelRepo` (`fillable`, `hidden`, `soft_deletes`, batched eager loaders), and SQL query profiler.
- **Cache**: `MemoryCache` (TTL + tags `putTagged`/`flushTag`), `DatabaseCache`, and pure-Zig TCP RESP2 `RedisResp2`.
- **Multipart Uploads & Storage**: `UploadedFile` (`validate()`, `sha256Hex()`, magic-byte MIME sniffing, `safeStoredName()`, `saveTo()`), path- and symlink-hardened `LocalDisk` (HMAC temporary URLs, required 32+ byte key), `MemoryDisk`, and pure-Zig **AWS SigV4 `S3Disk`** (Amazon S3, Cloudflare R2, MinIO + presigned URLs).
- **Mail & Notifications**: `Mailer` + `Message` (CRLF header-injection guard, MIME/attachments), `.lynz` Node HTML emails (`sendNode`), `ArrayTransport` (`assertSent`), `LogTransport`, pure-Zig TCP `SmtpTransport` (`sendSmtp`; plaintext, so AUTH only to a loopback relay), and Resend/Postmark/Mailgun JSON payloads (`buildApiPayload`; the HTTP drivers themselves are not implemented yet).
- **Auth, OAuth 2.0 PKCE, Granular RBAC, Validation & Middleware**: `.env` loader with secret masking, fail-closed `validate()` (HTTP 422), `PBKDF2-HMAC-SHA256`, HMAC-signed `HttpOnly` sessions + CSRF + impersonation, revocable Bearer tokens, OAuth 2.0 **PKCE S256** (GitHub, Google, Discord, Microsoft, OIDC), `Pipeline`, default security headers, `Cors`, bounded `RateLimiter`, fail-closed `//lyn:auth`/`//lyn:permission` guards, plus **Granular RBAC Permission Objects** (`<div permission="key">`, `//lyn:permission`, `isAllowed`, 7 `lyn_*` SQL tables + in-memory fallback).
- **Application Admin Console (`/_lyn/admin`)**: works in both dev and production (fail-closed in production without guard/ability/credentials), **9 typed renderers** (`stats`, `table`, `chart`, `log`, `detail`, `form`, `import` CSV, `action`, `custom`), RFC-4180 CSV Import/Export, rate-limited Login + Localhost Dev Quick Picker, SVG-only icons, fixed 9-guide Documentation dock, and live Access Control (`#rbac`) tab.
- **Lyn Studio (`/_lyn/studio`)**: dev-only dashboard with masked `.env`, Routes & RPC explorer, Middlewares, DB browser & SQL runner, Queue & Live Hub monitors, Request Profiler, and `Admin ↗` link.
- **Testing**: fluent `AppTester` & `TestResponse` (`actingAs`, `rpc`, `live`, `postJson`, assertions) plus `BrowserSession` headless Chrome CDP helpers.

---

## Full-Stack Showcase Apps

All 4 standard Lyn showcase apps (matching `lyn-php`, `lyn-python`, `lyn-go`, `lyn-java`, `lyn-rails`, `lyn-perl`) are included under `examples/` with real SQLite3 persistence, SPA `<lyn-slot>` layouts, 0-JS static pages, push SSE HMR, Lyn Studio (`/_lyn/studio`), and Admin Console (`/_lyn/admin`) + RBAC:

- **`examples/site` (Kumo Tea & Craft)**: Editorial storefront with `/`, `/products`, `/products/{slug}`, 0-JS `/about`, custom 404, SQLite cart RPC (`siteAddToCart`), and Store Admin KPIs/Catalog/Cache Flush panels.
- **`examples/taskboard` (Zig TaskBoard)**: Full-stack sprint Kanban with HTML5 Drag-and-Drop, live priority filtering, SQLite task CRUD RPCs, `//lyn:service analytics` velocity calculation, RFC-4180 CSV Import Admin panel, `/api/health`, `/api/upload`, and 0-JS `/about` (plus compact `examples/kanban` board).
- **`examples/roster` (ShiftGrid Hospital Roster)**: Healthcare shift scheduler with ER/ICU/PEDS/SURG unit filters, open-shift claiming, shift publishing, swap/PTO approvals (`/requests`), 0-JS clinical staff directory (`/staff`), coverage forecast endpoint (`/api/roster/forecast`), and Admin Shifts panel.
- **`examples/coop` (BayaniCoop Member Portal)**: Credit & savings cooperative portal with persona switching, Share Capital (CBU) & liquid savings deposit/withdraw RPCs (`/savings`), loan calculator & applications (`/loans`), Credit Committee approvals (`/approvals`), sign-in (`/login`), `/api/v1/summary`, `/api/v1/members`, and Admin Loans panel.

---

## Security & Production Mode

- `lynz serve` is a development server by default. Set `LYN_ENV=production` (or `APP_ENV`) plus an `APP_SECRET` of at least 32 random bytes (`openssl rand -hex 32`) to run in production mode: Studio, HMR and debug output are off, and Admin needs `ADMIN_PASSWORD` or `ADMIN_PASSWORD_HASH`.
- `lynz new` writes a random `APP_SECRET` and a `.gitignore` that keeps `.env` out of Git.
- Studio, HMR and the admin dev login only answer local, unproxied requests; guards, broadcast channels and admin abilities fail closed; bodies over the limit get `413`.
- Upgrading an existing app? Read [Upgrading an Existing App (Security Hardening)](docs/standalone.md#upgrading-an-existing-app-security-hardening).
- Report vulnerabilities privately as described in [`SECURITY.md`](SECURITY.md).

---

## Documentation

Read all 29 guides directly in [`docs/`](docs/README.md) (or [`llms.txt`](llms.txt) for AI assistants):

- [Documentation Index](docs/README.md)
- [Getting Started](docs/getting-started.md)
- [Common Snippets & Cookbook](docs/snippets.md)
- [CLI & Scaffolding (`lynz`)](docs/cli.md)
- [Components, State & Server Functions](docs/components.md)
- [Zig in the Browser (`__pe.zig.*`)](docs/zig-in-the-browser.md)
- [Pages, Layouts & SPA Navigation](docs/pages.md)
- [Shared Context & Access Policies](docs/context.md)
- [UI Components & Z-Index](docs/ui-components.md)
- [JSON & Multipart Endpoints](docs/endpoints.md)
- [Database, Migrations & ORM](docs/database.md)
- [Cache & Redis RESP2](docs/cache.md)
- [File Uploads & Local / S3 Storage](docs/uploads-and-storage.md)
- [Mail & Component HTML Emails](docs/mail.md)
- [Durable Job Queue & Live Progress](docs/queue.md)
- [Scheduled Tasks & Cron](docs/schedule.md)
- [Realtime `live()` Subscriptions, Broadcast & Events](docs/live.md)
- [Microservices & `--split` Mode](docs/microservices.md)
- [Config, Validation, Auth, OAuth 2.0 & Middleware](docs/auth-and-middleware.md)
- [Admin Console (`/_lyn/admin`) & Granular RBAC](docs/admin.md)
- [Lyn Studio & Dev Error Page](docs/studio.md)
- [Testing & Headless Browser E2E](docs/testing.md)
- [Editor Support & LSP 3.17 (`lynz lsp`)](docs/editors.md)
- [Hot Reloading (`/_lyn/hmr`)](docs/hot-reloading.md)
- [Projects & `lyn.json`](docs/projects.md)
- [Lyn-Zig for Large Teams](docs/teams.md)
- [Standalone Native Zig Binaries](docs/standalone.md)
- [Known Limits & Roadmap](docs/limits.md)
- [Contributing](docs/contributing.md)

Lyn-Zig is MIT licensed.
