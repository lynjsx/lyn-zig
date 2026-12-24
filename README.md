# Lyn-Zig (`.lynz`)

**Systems-grade speed meets full-stack JSX ergonomics.** A zero-dependency full-stack **Zig 0.17+** framework for interactive web apps — no JavaScript framework, no bundler, and **no Node.js required** at runtime.

**[Lyn Zig on lynjsx.com](https://lynjsx.com/zig)** · [Guides](https://lynjsx.com/zig/docs) · [Live demos](https://lynjsx.com/zig/demo)

Write reactive UI components as typed Zig functions with JSX-style markup (`.lynz`, or [`.lzig`](docs/project-structure.md#file-extensions)), zero `async`/`await` (server RPCs auto-await), realtime `lyn.live()` database subscriptions (SQLite write hooks, ETag `304`, native SSE `?stream=1`), durable background job queues with live progress tracking, multipart uploads & pure-Zig AWS SigV4 S3/R2 storage, Mailer (`.lynz` HTML emails, SMTP with TLS, Resend/Postmark/Mailgun), 5-field Cron Scheduler, OAuth 2.0 PKCE S256, a microservices mesh (`Mesh`, `ServiceAuth`), native SQLite3 + multi-dialect Query Builder / Migrator / ORM, a built-in LSP 3.17 server (`lynz lsp`), HTTP & headless Chrome CDP E2E testing (`AppTester` & `BrowserSession`), an Application Admin Console (`/_lyn/admin`) with RFC-4180 CSV Import & Granular RBAC Permission Objects, and **Lyn Studio (`/_lyn/studio`)** — compiled into a **single native Zig binary** with the browser runtime embedded via `@embedFile`. `lynz serve` turns your project into that program (one generated `.zig` file per `.lynz` file, built with `zig build`) and rebuilds it as you edit; `lynz build` writes it to `dist/app`.

- **LynJSX Ecosystem Umbrella**: https://lynjsx.com (Lyn PHP, Lyn Ruby, Lyn Go, Lyn Perl, Lyn Python, Lyn Java, **Lyn Zig**)
- **Docs**: [`docs/README.md`](docs/README.md) · [`docs/snippets.md`](docs/snippets.md) · [`llms.txt`](llms.txt)
- **Requirements**: **Zig 0.17.1+** and a lyn-zig checkout, which `lynz` builds your app against (zero external Zig package dependencies; optional `-Dsqlite=false` for pure-Zig freestanding builds; Node.js not required)

```zig
const lyn = @import("lyn");

pub fn addToCart(sku: []const u8, qty: i64) !i64 {
    _ = sku;
    return qty;
}

//lyn:route GET /products/{sku}
//lyn:permission shop.view label="Browse Tea Catalog" group="Shop" enforce=false
pub fn ProductCard(sku: []const u8) lyn.Node {
    var qty = lyn.state(1);
    var inCart = lyn.state(0);

    return (
        <article class="card" permission="shop.view">
            <h2>Tea {sku}</h2>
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

- **Finished HTML on first paint.** `ProductCard` renders on the server in compiled native Zig with zero interpreter overhead; `/products/sencha` passes `sku = "sencha"`.
- **Zero JS on static pages.** Static `.lynz` components ship **0 bytes** of JavaScript. Interactive islands load an embedded minified core runtime (`/_lyn/lyn.js`) and tree-shake only the `__pe.zig.*` helpers they actually call.
- **Direct Server Functions (RPC).** Calling a Zig server function from an event handler automatically emits `(await __lyn.callServer("addToCart", [...]))` over `POST /_lyn/rpc` with `X-Lyn-Rpc: 1`, same-origin CSRF checks, `//lyn:auth`, `//lyn:permission` and `//lyn:ratelimit`. Only functions that browser code calls are exposed.
- **Checked before it runs.** Browser code is translated from Zig by the compiler; what it can't translate is a `lynz check` error (`LYNZ012`), not broken JavaScript. See [Known Limits](docs/limits.md) for what `lynz` projects don't do yet.

---

## Quickstart

You need Zig 0.17.1 or newer and the development files of SQLite. On Ubuntu or Debian: `sudo apt install git xz-utils libsqlite3-dev`, and Zig 0.17.1 from [ziglang.org/download](https://ziglang.org/download/): the system's own packages have none, or an older one. On a Mac: `brew install zig`.

```bash
git clone https://github.com/lynjsx/lyn-zig
cd lyn-zig
export PATH="$PWD/bin:$PATH"   # for this terminal; without it, call ./bin/lynz

cd ..
lynz new my-app                # builds lynz first, once
cd my-app
lynz migrate
lynz serve
```

Then open http://127.0.0.1:8080, and sign up at `/register`. The first build compiles lyn-zig too, so it takes a while. Lyn Studio is at `/_lyn/studio` and Lyn Admin at `/_lyn/admin`.

`lynz new` has other starters: `--minimal` (pages only), `--api` (no pages) and `--saas` (projects and settings, too). And later:

```bash
lynz make:crud Tea --fields=name:string,price:float   # a page over a table, and its migration
lynz check                                            # mistakes in markup, browser code and routes
lynz list                                             # pages, server functions and permissions
lynz build                                            # one program for the server: dist/app
```

Or run any of the showcase apps, from the folder of lyn-zig (push SSE HMR, SPA `<lyn-slot>` layouts, Lyn Studio, and Admin Console; their data lives in memory or is fixed, and resets on restart):

```bash
./bin/lynz serve examples/site --port 8080       # Kumo Tea & Craft storefront
./bin/lynz serve examples/taskboard --port 8080  # Zig TaskBoard (DnD + CSV Import)
./bin/lynz serve examples/roster --port 8080     # ShiftGrid Hospital Roster
./bin/lynz serve examples/coop --port 8080       # BayaniCoop Member Portal
./bin/lynz serve examples/kanban --port 8080     # compact Kanban board
```

---

## Key Features

### Frontend & Reactivity
- **Reactive `.lynz` Components & Zero `async`/`await`**: `lyn.state()`, shared `lyn.context()` across islands (with `server_only`/`allow`/`guard`/`strict` policies), HTML5 Drag-and-Drop events, `onMount`, trusted `html={...}`, and 60+ tree-shaken Zig stdlib helpers (`__pe.zig.*`).
- **File-Based Pages & SPA Navigation**: `ui/pages/products/[slug].lynz` -> `/products/{slug}`, `//lyn:route`, a `Layout` + `<lyn-slot>`, `NotFound`, reactive `Page`, shallow URL history updates (`lyn:popstate`), and seamless SPA swaps.
- **Semantic Z-Index Layer Manager**: `ZIndex` (`base: 0` through `tooltip: 800`, `next`, `current`, `release`) with exact SSR + browser parity (`src/ui/zindex.zig` & `runtime/zig.js`).
- **Shareable UI Component Kit**: built-in `DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal` (`lynz ui:list|ui:add|ui:export|ui:install` with `.lyn-ui.json` bundles).
- **Hot Reloading & Built-in LSP 3.17 (`lynz lsp`)**: SSE hot reloading (`/_lyn/hmr`) plus zero-dep stdio LSP 3.17 (diagnostics, hover, completions, document symbols) for VS Code, Neovim, Zed, and Helix.

### Realtime, Queues, Scheduler & Microservices
- **Scale-Out Realtime `lyn.live()` Subscriptions**: `LiveHub` with deny-by-default `channel(pattern, guard)`, automatic SQLite write hooks (`watch(table)`), multiplexed ETag `304`, native SSE (`/_lyn/live?stream=1`), deny-by-default `BroadcastHub` (`/_lyn/events`), and `EventBus`. Channels are shared through the app's database by all its processes.
- **Durable Job Queue & Live UI Progress**: `Queue` (SQLite `_lyn_jobs` + Memory) with priority queues, delayed jobs, `unique_key` deduplication, renewed leases, exponential backoff retries, failed jobs, progress in a component with `lyn.liveJob(ref)`, and `lynz queue:work|status|failed|retry|forget`.
- **Scheduled Cron Runner**: 5-field `CronExpression` evaluator, fluent `Scheduler` (`everyMinute`, `hourly`, `daily`, `dailyAt`, `weekdays`), `noOverlap()` locks shared by all processes, and `lynz schedule:list|run|work`.
- **Microservices**: annotate functions with `//lyn:service billing`, run them in their own processes with `lynz serve --split`, plan a server with `lynz split:plan --replicas=2 --port=8080`, HMAC-SHA256 `ServiceAuth` tokens bound to method/path/body with a replay cache, `X-Lyn-Hops` HTTP `508` loop protection, and multi-replica round-robin load balancing.

### Full-Stack Backend, Admin Console & Testing (Zero Dependencies)
- **Database, Migrations & ORM**: native SQLite3 C-ABI driver (WAL mode, prepared statements, busy timeout), multi-dialect SQL (`sqlite`, `postgres`, `mysql`, `sqlsrv`), `QueryBuilder`, `BEGIN IMMEDIATE` + nested `SAVEPOINT` transactions, `lockForUpdate()`, `upsert()`, `Schema` & `TableBuilder`, `Migrator`, `ModelRepo` (`fillable`, `hidden`, `soft_deletes`, relations with eager loading), and SQL query profiler.
- **Cache**: `lyn.cache.remember(...)` over memory, files, the database or Redis (TLS, AUTH), chosen in `.env`; `MemoryCache` tags (`putTagged`/`flushTag`).
- **Outgoing HTTPS**: `lyn.http.get/postJson/request` with checked certificates, time and size limits, and no access to private networks unless you say so.
- **Multipart Uploads & Storage**: `UploadedFile` (`validate()`, `sha256Hex()`, magic-byte MIME sniffing, `safeStoredName()`, `saveTo()`), path- and symlink-hardened `LocalDisk` (HMAC temporary URLs, required 32+ byte key), `MemoryDisk`, and pure-Zig **AWS SigV4 `S3Disk`** (`put`/`get`/`delete` and presigned URLs on Amazon S3, Cloudflare R2, MinIO).
- **Mail & Notifications**: `Mailer` + `Message` (CRLF header-injection guard, MIME/attachments), `.lynz` Node HTML emails (`sendNode`), queued mail (`lyn.mail.queue`), SMTP with STARTTLS/TLS, Resend, Postmark and Mailgun, and a fake for tests (`assertSent`).
- **Auth, OAuth 2.0 PKCE, Granular RBAC, Validation & Middleware**: `.env` loader with secret masking, fail-closed `validate()` (HTTP 422), `PBKDF2-HMAC-SHA256`, the app's own users (`s.useUsers`, `lyn.auth.attempt`, `lyn.auth.user`), sessions in the database + CSRF + impersonation, revocable Bearer tokens with type and audience, OAuth 2.0 **PKCE S256** sign-in (GitHub, Google, Discord, Microsoft), `Pipeline`, default security headers, `Cors`, bounded `RateLimiter`, fail-closed `//lyn:auth`/`//lyn:permission` guards, plus **Granular RBAC Permission Objects** (`<div permission="key">`, `//lyn:permission`, `isAllowed`, 7 `lyn_*` SQL tables + in-memory fallback).
- **Application Admin Console (`/_lyn/admin`)**: works in both dev and production (fail-closed in production without guard/ability/credentials), **9 panel types** made of your functions (`stats`, `table`, `chart`, `log`, `detail`, `form`, `import` CSV, `action`, `custom`), CSV import and export, sign-in by password or with the app's own users, one-click sign-in at localhost in development, built-in documentation, and Access Control for roles, groups and permissions. The same page as in every Lyn port.
- **Lyn Studio (`/_lyn/studio`)**: development only, the same page as in every Lyn port: masked `.env`, cache, Routes & RPC playground, component graph (props, what renders what, layouts, and who reads or writes each context), acting as another account, tables & SQL, migrations, jobs, live events, scheduled tasks and sent mail, UI kit with an Online Explorer, CRUD generator, and Request Profiler.
- **Testing**: fluent `AppTester` & `TestResponse` (`actingAs`, `rpc`, `live`, `postJson`, assertions) plus `BrowserSession` headless Chrome CDP helpers.

---

## Full-Stack Showcase Apps

The standard Lyn showcase apps (matching `lyn-php`, `lyn-python`, `lyn-go`, `lyn-java`, `lyn-ruby`, `lyn-perl`) are included under `examples/` with in-memory or fixed data (no database: it resets when the app restarts), SPA `<lyn-slot>` layouts, 0-JS static pages, push SSE HMR, Lyn Studio (`/_lyn/studio`), and Admin Console (`/_lyn/admin`) + RBAC:

- **`examples/site` (Kumo Tea & Craft)**: Editorial storefront with `/`, `/products`, `/products/{slug}`, 0-JS `/about`, custom 404, cart RPC (`siteAddToCart`), and Store Admin KPIs/Catalog/Cache Flush panels.
- **`examples/taskboard` (Zig TaskBoard)**: Full-stack sprint Kanban with HTML5 Drag-and-Drop, live priority filtering, task CRUD RPCs, a `//lyn:service analytics` velocity calculation, RFC-4180 CSV Import Admin panel, `/api/health`, `/api/upload`, and 0-JS `/about` (plus compact `examples/kanban` board).
- **`examples/roster` (ShiftGrid Hospital Roster)**: Healthcare shift scheduler with ER/ICU/PEDS/SURG unit filters, open-shift claiming, shift publishing, swap/PTO approvals (`/requests`), 0-JS clinical staff directory (`/staff`), coverage forecast endpoint (`/api/roster/forecast`), and Admin Shifts panel.
- **`examples/coop` (BayaniCoop Member Portal)**: Credit & savings cooperative portal with persona switching, Share Capital (CBU) & liquid savings deposit/withdraw RPCs (`/savings`), loan calculator & applications (`/loans`), Credit Committee approvals (`/approvals`), sign-in (`/login`), `/api/v1/summary`, `/api/v1/members`, and Admin Loans panel.

---

## Security & Production Mode

- `lynz serve` runs your app in development mode by default, and the program that `lynz build` makes in production mode, unless `LYN_ENV` or `APP_ENV` says something else (the `.env` of a new app says `APP_ENV=development`). Set `LYN_ENV=production` (or `APP_ENV`) plus an `APP_KEY` of at least 32 random bytes (`openssl rand -hex 32`) to run in production mode (a `ReleaseSafe` build, as `lynz build` makes): Studio, HMR and debug output are off, and the Admin Console needs `LYN_ADMIN_PASSWORD_HASH`, users, or a rule of your own ([who can open it](docs/admin.md#step-3-who-can-open-it)).
- `lynz new` writes a random `APP_KEY` and a `.gitignore` that keeps `.env` out of Git.
- Studio, HMR and the admin dev login answer only you, at this computer, not visitors of a tunnel or proxy ([what Lyn can't detect](docs/studio.md#tunnels-and-proxies-in-front-of-lynz-serve)); guards, broadcast channels and admin abilities fail closed; bodies over the limit get `413`.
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
- [Project Structure and `lyn.json`](docs/project-structure.md)
- [Projects & `lyn.json`](docs/projects.md)
- [Lyn-Zig for Large Teams](docs/teams.md)
- [Standalone Native Zig Binaries](docs/standalone.md)
- [Known Limits & Roadmap](docs/limits.md)
- [Contributing](docs/contributing.md)

Lyn-Zig is MIT licensed.
