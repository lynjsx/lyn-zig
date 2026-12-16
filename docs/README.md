# Lyn-Zig Documentation

Complete guide to building zero-dependency, full-stack reactive web applications in **Zig 0.17+** with `.lynz` templates.

## Start Here

- [Getting Started](getting-started.md) — Install Zig 0.17+, scaffold your first project, and run the showcase apps.
- [Common Snippets & Cookbook](snippets.md) — Copy-paste recipes for state, forms, validation, DB transactions, `live()`, queues, `--split`, RBAC, and Admin Console.
- [Components, State & Server Functions](components.md) — Writing `.lynz` components, reactivity rules, zero-`async`/`await` RPCs, `lyn.call()`, and HTML5 Drag-and-Drop.
- [Zig in the Browser (`__pe.zig.*`)](zig-in-the-browser.md) — The 60+ tree-shaken Zig stdlib helpers compiled to JavaScript and runtime bundle architecture.

## Building Apps

- [Pages, Layouts & SPA Navigation](pages.md) — File-based URLs (`ui/pages/`), `[param].lynz`, `//lyn:route`, `<lyn-slot>`, reactive `Page`, and shallow History API updates.
- [Shared Context & Access Policies](context.md) — Request-wide values and cross-island shared state with `server_only`, `allow`, `guard`, and `strict` policies.
- [UI Components & Z-Index](ui-components.md) — Built-in `DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal`, `.lyn-ui.json` bundles, and semantic `ZIndex` layers.
- [JSON & Multipart Endpoints](endpoints.md) — `//lyn:route` endpoints, `Request`, `Response`, `UploadedFile`, validation, and CSRF protection.
- [Database, Migrations & ORM](database.md) — Native SQLite3 C-ABI driver (WAL), multi-dialect SQL (`sqlite`/`postgres`/`mysql`/`sqlsrv`), `QueryBuilder`, `BEGIN IMMEDIATE` & nested `SAVEPOINT`s, `TableBuilder`, `Migrator`, and `ModelRepo`.
- [Cache & Redis RESP2](cache.md) — `MemoryCache` (TTL + tags), `DatabaseCache`, and pure-Zig TCP RESP2 `RedisResp2`.
- [File Uploads & Local / S3 Storage](uploads-and-storage.md) — Multipart `UploadedFile`, `LocalDisk` signed URLs, `MemoryDisk`, and pure-Zig AWS SigV4 `S3Disk` (S3, R2, MinIO).
- [Mail & Component HTML Emails](mail.md) — `Mailer`, `.lynz` Node HTML emails, MIME attachments, `ArrayTransport`, `SmtpTransport`, Resend/Postmark/Mailgun.
- [Durable Job Queue & Live Progress](queue.md) — Priority queues, delays, `unique_key` dedup, worker leases, exponential backoff, dead-letter recovery, and live UI progress.
- [Scheduled Tasks & Cron](schedule.md) — 5-field `CronExpression`, fluent `Scheduler`, `noOverlap()` atomic locks, and CLI runners.
- [Realtime `live()` Subscriptions, Broadcast & Events](live.md) — `LiveHub`, deny-by-default `channel()`, DB `watch()`, ETag `304`, native SSE, `BroadcastHub`, `EventBus`, Redis/Mercure.
- [Microservices & `--split` Mode](microservices.md) — `//lyn:service`, `ServiceAuth` HMAC tokens, `X-Lyn-Hops` (508), round-robin `Mesh`, and `lynz split:plan`.
- [Config, Validation, Auth, OAuth 2.0 & Middleware](auth-and-middleware.md) — `.env`, `validate()`, PBKDF2-HMAC-SHA256, signed sessions, Bearer tokens, OAuth 2.0 PKCE S256, `Pipeline`, `SecurityHeaders`, `Cors`, `RateLimiter`.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — 9 typed renderers, RFC-4180 CSV Import/Export, fail-closed production security, Login + Localhost Quick Sign-In, Permission Objects, Roles & User Groups.
- [Lyn Studio & Dev Error Page](studio.md) — `/_lyn/studio` dev dashboard (`.env` redaction, Routes/RPC, Middlewares, DB SQL runner, Queue/Live monitors, Profiler) and `.lynz`-mapped error pages.

## Tooling, Deployment & Reference

- [CLI & Scaffolding (`lynz`)](cli.md) — Every `lynz` subcommand, preset, generator, and CI flag.
- [Testing & Headless Browser E2E](testing.md) — `AppTester`, fluent `TestResponse` assertions, and `BrowserSession` CDP.
- [Editor Support & LSP 3.17 (`lynz lsp`)](editors.md) — Zero-dep stdio Language Server setup for VS Code, Neovim, Zed, and Helix.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — `HmrHub` SSE live reload and CSS hot swap.
- [Projects & `lyn.json`](projects.md) — Project configuration, cross-file checks, and `.lyn-cache/gen/`.
- [Lyn-Zig for Large Teams](teams.md) — Folder ownership, RPC surface reviews, RBAC governance, and CI gates.
- [Standalone Native Zig Binaries](standalone.md) — Embedding `lyn.App` and `lyn.HttpServer` into a single `ReleaseFast` executable.
- [Known Limits & Roadmap](limits.md) — Current boundaries and planned additions.
- [Contributing](contributing.md) — Building runtime assets, running tests, and submitting PRs.
