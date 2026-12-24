# Lyn-Zig Documentation

Welcome to the official documentation for **Lyn-Zig (`.lynz`)** — a zero-dependency, full-stack reactive web framework built for **Zig 0.17.1+**.

If you are a computer science student learning systems programming, a junior developer exploring full-stack web apps, or a Zig developer who wants to ship interactive HTML without adopting Node.js, npm, or a JavaScript bundler, these guides are written for you. Every guide starts from first principles, explains both the Zig concepts (slices, error unions, allocators, `defer`) and the web concepts (SSR, hydration, RPC, CSRF, SQLite WAL, RBAC), and gives you complete, runnable examples.

## How Lyn-Zig Works in 30 Seconds

You write typed Zig functions with inline JSX markup inside `.lynz` files:

```zig
const lyn = @import("lyn");

pub fn addToCart(sku: []const u8, qty: i64) !i64 {
    _ = sku;
    return qty;
}

//lyn:route GET /
pub fn Index() lyn.Node {
    var qty = lyn.state(1);
    var inCart = lyn.state(0);

    return (
        <main class="card">
            <h1>Ceremonial Uji Matcha</h1>
            <p>Quantity: {qty}</p>
            <button onClick={() => qty = @max(1, qty - 1)}>-</button>
            <button onClick={() => qty += 1}>+</button>
            <button onClick={() => inCart = addToCart("uji-matcha", qty)}>Add to cart</button>
            <p>{inCart} item(s) in your cart</p>
        </main>
    );
}
```

1. **First paint is compiled native Zig HTML.** There is no template interpreter and no client-side blank-screen loading spinner.
2. **Static components ship 0 bytes of JavaScript.** Only interactive islands that use `lyn.state()`, `lyn.context()`, `lyn.live()`, `lyn.liveChannel()`, or event handlers send small browser scripts, translated from your Zig by the compiler.
3. **Server calls look like normal function calls.** Calling `addToCart(...)` inside `onClick` automatically compiles to a CSRF-protected `POST /_lyn/rpc` call — no `fetch()`, no `async`/`await`, and no hand-written API glue.
4. **One self-contained binary.** `lynz serve` turns the project into one Zig program (a generated `.zig` file per `.lynz` file) and rebuilds it as you edit; `lynz build` writes it to `dist/app`. The minified browser runtime lives inside it via `@embedFile`, so production deployments need zero Node.js and zero external Zig packages.

## Suggested Learning Path

If you are brand new to Lyn-Zig, read the guides in this order:

1. [Getting Started](getting-started.md) — install Zig 0.17.1+, scaffold your first app, run the 4 showcase apps.
2. [Components, State & Server Functions](components.md) — learn `.lynz` syntax, islands, RPCs, and compiler diagnostics (`LYNZ001`–`LYNZ014`).
3. [Pages, Layouts & SPA Navigation](pages.md) — add multi-page routing, shared layouts, and instant navigation.
4. [Database, Migrations & ORM](database.md) — persist data in native SQLite3 with migrations and transactions.
5. [Config, Validation, Auth, OAuth 2.0 & Middleware](auth-and-middleware.md) — secure logins, sessions, validation, and rate limits.
6. [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — build operator dashboards and role-based permissions.
7. [Standalone Native Zig Binaries](standalone.md) — compile your app into a single `ReleaseSafe` executable and run it in production mode.

Upgrading an app written for an earlier Lyn-Zig? Read [Upgrading an Existing App (Security Hardening)](standalone.md#upgrading-an-existing-app-security-hardening) first: secrets must be 32+ bytes, production mode is explicit, and several checks now fail closed.

---

## Getting Started

- [Getting Started](getting-started.md) — Install Zig 0.17.1+, build `lynz`, scaffold a project, write your first interactive page, and run all 4 showcase apps.
- [Common Snippets & Cookbook](snippets.md) — Copy-paste recipes for reactive forms, HTTP 422 validation, SQLite transactions, `lyn.live()`, uploads, S3 SigV4, queues, mail, RBAC, Admin panels, and `//lyn:service` functions.
- [Project Structure and `lyn.json`](project-structure.md) — The folders and settings that every Lyn port shares, and how to move an older project to them.
- [CLI & Scaffolding (`lynz`)](cli.md) — Complete walkthrough of every `lynz` subcommand, preset, generator, migration runner, and CI output format.

## Frontend & UI

- [Components, State & Server Functions](components.md) — Writing `.lynz` components, zero-JS static rendering, reactive primitives (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`, `lyn.call`, `lyn.fetch`), zero-`async`/`await` RPCs, components from other files, drag-and-drop, XSS escaping, and `LYNZ001`–`LYNZ013`.
- [Pages, Layouts & SPA Navigation](pages.md) — File-based routing (`ui/pages/`), `[slug].lynz`, `//lyn:route`, nested `Layout` + `<lyn-slot>`, reactive `lyn.Page`, and shallow History API navigation.
- [Shared Context & Access Policies](context.md) — Sharing reactive state across islands with `lyn.context()` and protecting server-only secrets via `server_only`, `allow`, `guard`, and `strict` policies.
- [Zig in the Browser (`__pe.zig.*`)](zig-in-the-browser.md) — How Zig expressions compile to JavaScript, `@embedFile` runtime assets, per-page tree-shaking, and all 60+ browser stdlib helpers.
- [UI Components & Z-Index](ui-components.md) — Built-in UI Kit (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal`), `.lyn-ui.json` bundles, and the semantic `ZIndex` layer manager.

## Backend & Data

- [JSON & Multipart Endpoints](endpoints.md) — Building REST APIs with `//lyn:route`, `lyn.Request`, `lyn.Response`, `UploadedFile`, HTTP 422 validation, and same-origin CSRF defenses.
- [Database, Migrations & ORM](database.md) — Native SQLite3 C-ABI (WAL mode), multi-dialect SQL (`sqlite`, `postgres`, `mysql`, `sqlsrv`), `QueryBuilder`, `BEGIN IMMEDIATE` + nested `SAVEPOINT`s, `TableBuilder`, `Migrator`, and `ModelRepo`.
- [Cache & Redis RESP2](cache.md) — `lyn.cache.remember` over memory, files, the database or Redis, and `MemoryCache` with tags.
- [File Uploads & Local / S3 Storage](uploads-and-storage.md) — `UploadedFile` validation and magic-byte image sniffing, path-hardened `LocalDisk` signed URLs, `MemoryDisk`, and pure-Zig AWS SigV4 `S3Disk` (S3, R2, MinIO).
- [Mail & Component HTML Emails](mail.md) — Component emails, queued mail, SMTP over TLS, Resend/Postmark/Mailgun, attachments, header-injection guards, and a fake for tests.
- [Config, Validation, Auth, OAuth 2.0 & Middleware](auth-and-middleware.md) — `.env` secret masking, fail-closed `validate()`, PBKDF2-HMAC-SHA256, signed cookie sessions, Bearer tokens, OAuth 2.0 PKCE S256, `Pipeline`, `SecurityHeaders`, `Cors`, and `RateLimiter`.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — The `/_lyn/admin` console for development and production: nine panel types made of your functions, CSV import and export, sign-in, Permission Objects (`permission="..."`, `//lyn:permission`, `isAllowed` / `is_allowed`), Roles, and User Groups.

## Realtime & Scale

- [Realtime `live()` Subscriptions, Broadcast & Events](live.md) — `LiveHub` deny-by-default channels, automatic SQLite table/row `watch()`, ETag `304`, native SSE (`?stream=1`), `EventBus`, and `BroadcastHub` (`/_lyn/events`).
- [Durable Job Queue & Live Progress](queue.md) — Jobs in the database, workers, priorities, delays, `unique_key`, renewed leases, retries with backoff, failed jobs, and progress in a component with `lyn.liveJob`.
- [Scheduled Tasks & Cron](schedule.md) — 5-field `CronExpression`, fluent `Scheduler` helpers, `noOverlap()` locks shared by all processes, and `lynz schedule:*` commands.
- [Microservices & `--split` Mode](microservices.md) — Splitting heavy functions with `//lyn:service`, `lynz split:plan`, HMAC-SHA256 `ServiceAuth`, `X-Lyn-Hops` HTTP `508` loop protection, and multi-replica round-robin `Mesh`.

## Developer Experience

- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — Built-in SHA-256 watcher, push SSE + `--poll` fallback, CSS-only hot reload, state-preserving `.lynz` swaps, and live compile error overlays.
- [Lyn Studio & Dev Error Page](studio.md) — Development-only `/_lyn/studio`: component graph, routes and RPC playground, acting as another account, tables and SQL, migrations, jobs, live events, scheduled tasks and sent mail, cache, UI kit and generators, Request Profiler, and `.lynz`-mapped error pages.
- [Editor Support & LSP 3.17 (`lynz lsp`)](editors.md) — Unified VS Code / Cursor / Antigravity extension plus zero-dependency stdio LSP 3.17 setup for Neovim, Helix, and Zed.
- [Testing & Headless Browser E2E](testing.md) — Leak-checked `zig build test`, fluent `AppTester` and `TestResponse` assertions, test fakes, and `BrowserSession` headless Chrome CDP helpers.

## Reference

- [Projects & `lyn.json`](projects.md) — Project configuration, standard folder layout, the app in `.lyn-cache/app/`, the app's setup (`bootstrap`), and cross-file validation.
- [Standalone Native Zig Binaries](standalone.md) — Embedding `lyn.App`, `lyn.HttpServer`, and `@embedFile` assets into a single `ReleaseSafe` executable, production mode (`LYN_ENV=production`), trusted proxies, the production security checklist, and the security upgrade notes.
- [Known Limits & Roadmap](limits.md) — Current architectural boundaries, Zig 0.17.1+ requirements, and planned features.
- [Lyn-Zig for Large Teams](teams.md) — Domain folder ownership, RPC surface audits, RBAC governance, and GitHub Actions CI gates.
- [Contributing](contributing.md) — Repository layout, running the leak-checked test suite, rebuilding embedded runtime scripts, and PR guidelines.

## Quick Zig Cheat Sheet for Web Developers

If you are coming from JavaScript, Python, PHP, or Ruby, these five Zig patterns appear throughout the docs:

| Zig Syntax | Plain-English Meaning |
| --- | --- |
| `[]const u8` | A read-only string slice (a pointer plus a length — no null terminator needed). |
| `![]const u8` | An error union: the function either returns a string slice or an error (like `error.OutOfMemory`). |
| `try expr` | Unwrap an error union and return early if it failed (similar to letting an exception bubble up). |
| `allocator` | Explicit memory manager passed to functions that allocate on the heap (no hidden garbage collector). |
| `defer x.deinit();` | Schedule cleanup to run automatically when the current scope exits, preventing memory leaks. |

Ready to build? Start with [Getting Started](getting-started.md).
