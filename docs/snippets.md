# Common Snippets & Cookbook

## What You'll Learn

This cookbook collects complete, copy-paste-ready patterns for the most common jobs in a Lyn-Zig application. Every snippet uses verified APIs from `src/` and follows Zig 0.17 memory-safety conventions (`allocator`, `defer`, `errdefer`) so you can paste them straight into your `.lynz` and `.zig` files without leaks or missing imports.

Use the jump list to find the recipe you need:

1. [Static vs. Interactive Component + Server RPC](#1-static-vs-interactive-component--server-rpc)
2. [Reactive Form + Fail-Closed HTTP 422 Validation](#2-reactive-form--fail-closed-http-422-validation)
3. [SQLite WAL + Race-Safe Nested Savepoint Transaction](#3-sqlite-wal--race-safe-nested-savepoint-transaction)
4. [Fluent Query Builder, Upsert & ActiveRecord ModelRepo](#4-fluent-query-builder-upsert--activerecord-modelrepo)
5. [Realtime `lyn.live()` with Automatic SQLite Table Watch](#5-realtime-lynlive-with-automatic-sqlite-table-watch)
6. [Multipart File Upload + LocalDisk Signed URL + S3 SigV4](#6-multipart-file-upload--localdisk-signed-url--s3-sigv4)
7. [Durable Background Job Queue + Live Progress Reporting](#7-durable-background-job-queue--live-progress-reporting)
8. [Component HTML Email with Mailer & Testing Fake](#8-component-html-email-with-mailer--testing-fake)
9. [Password Hashing, Signed Sessions & OAuth 2.0 PKCE](#9-password-hashing-signed-sessions--oauth-20-pkce)
10. [Granular RBAC Permission Objects + Admin Console](#10-granular-rbac-permission-objects--admin-console)
11. [Microservice Split (`//lyn:service`) & Topology Plan](#11-microservice-split-lynservice--topology-plan)
12. [Semantic Z-Index Stacking Layers](#12-semantic-z-index-stacking-layers)

---

## 1. Static vs. Interactive Component + Server RPC

Place static marketing markup in one component (0 bytes of JS) and interactive state in another:

```zig
// ui/pages/shop.lynz
const lyn = @import("lyn");

pub fn addToCart(sku: []const u8, qty: i64) !i64 {
    _ = sku;
    return qty;
}

// Static component: ships 0 bytes of JavaScript
pub fn ShippingBanner() lyn.Node {
    return (
        <aside class="banner">
            <p>Free carbon-neutral shipping on orders over $40.</p>
        </aside>
    );
}

//lyn:route GET /shop
pub fn ShopPage() lyn.Node {
    var qty = lyn.state(1);
    var inCart = lyn.state(0);

    return (
        <main class="page">
            <ShippingBanner />
            <section class="card">
                <h1>Uji Ceremonial Matcha</h1>
                <p>Selected quantity: {qty}</p>
                <button onClick={() => qty = @max(1, qty - 1)}>-</button>
                <button onClick={() => qty += 1}>+</button>
                <button onClick={() => inCart = addToCart("uji-matcha", qty)}>Add to Cart</button>
                <p>In cart: <strong>{inCart}</strong></p>
            </section>
        </main>
    );
}
```

---

## 2. Reactive Form + Fail-Closed HTTP 422 Validation

`lyn.validator.validate` checks every rule, fails closed with `error.UnknownValidationRule` if you mistype a rule name, and copies **only** validated keys into `outcome.validated` (blocking mass-assignment attacks):

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn createLead(
    allocator: std.mem.Allocator,
    email: []const u8,
    name: []const u8,
    role: []const u8,
) !lyn.Response {
    var outcome = try lyn.validator.validate(allocator, &.{
        .{ .name = "email", .value = email },
        .{ .name = "name", .value = name },
        .{ .name = "role", .value = role },
    }, &.{
        .{ .field = "email", .rules = "required|email" },
        .{ .field = "name", .rules = "required|string|min:2|max:80" },
        .{ .field = "role", .rules = "required|in:student,developer,lead" },
    });
    defer outcome.deinit();

    if (!outcome.ok()) {
        const err_json = try outcome.toErrorJson(allocator);
        defer allocator.free(err_json);
        return lyn.Response.jsonRaw(allocator, 422, err_json);
    }

    return lyn.Response.jsonValue(allocator, 201, .{
        .ok = true,
        .email = outcome.validated.get("email").?,
        .name = outcome.validated.get("name").?,
        .role = outcome.validated.get("role").?,
    });
}
```

---

## 3. SQLite WAL + Race-Safe Nested Savepoint Transaction

Pass `true` as the third argument to `openSqlite` to enable Write-Ahead Logging (`PRAGMA journal_mode = WAL`) and foreign key enforcement. `conn.begin(true)` starts a `BEGIN IMMEDIATE` write lock; nested `conn.begin(false)` calls automatically emit `SAVEPOINT lyn_sp_N`:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn transferFunds(allocator: std.mem.Allocator, db_path: []const u8) !void {
    var conn = try lyn.db.Connection.openSqlite(allocator, db_path, true);
    defer conn.deinit();

    try conn.begin(true); // BEGIN IMMEDIATE
    errdefer conn.rollback() catch {};

    var qb = conn.table("accounts");
    defer qb.deinit();
    _ = try qb.insertGetId(
        &.{ "owner", "balance" },
        &.{ .{ .text = "Ada" }, .{ .int = 500 } },
    );

    // Inner savepoint: if this fails, only the inner work rolls back
    try conn.begin(false); // SAVEPOINT lyn_sp_1
    var audit_qb = conn.table("audit_logs");
    defer audit_qb.deinit();
    _ = try audit_qb.insertGetId(
        &.{ "event" },
        &.{ .{ .text = "account_opened" } },
    );
    try conn.commit(); // RELEASE SAVEPOINT lyn_sp_1

    try conn.commit(); // COMMIT outer transaction
}
```

---

## 4. Fluent Query Builder, Upsert & ActiveRecord ModelRepo

Use `ModelRepo` when you want a strict `fillable` whitelist and automatic `soft_deletes` filtering:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn manageTasks(allocator: std.mem.Allocator, conn: *lyn.db.Connection) !void {
    const repo = lyn.db.ModelRepo{
        .conn = conn,
        .table_name = "tasks",
        .fillable = &.{ "title", "done" },
        .hidden = &.{"internal_notes"},
        .soft_deletes = true,
    };

    // Unlisted columns like "is_admin" are silently ignored by fillable
    const task_id = try repo.create(
        allocator,
        &.{ "title", "done", "is_admin" },
        &.{ .{ .text = "Ship docs" }, .{ .int = 0 }, .{ .int = 1 } },
    );

    var found = try repo.findOrFail(allocator, task_id);
    defer found.deinit();
    const title = found.rows.items[0].getText("title").?;
    _ = title;

    // Soft-delete sets deleted_at without removing the row
    _ = try repo.softDelete(task_id);
}
```

---

## 5. Realtime `lyn.live()` with Automatic SQLite Table Watch

Connect the app's `LiveHub` to your SQLite connection once, in the project's setup ([Projects](projects.md#the-apps-setup-bootstrap)). Whenever any `QueryBuilder` inserts, updates, or deletes a row in a watched table, `LiveHub` bumps the table and row version automatically:

```json
{
  "sources": "ui",
  "bootstrap": "app/setup.zig"
}
```

```zig
// app/setup.zig
const lyn = @import("lyn");

/// The app's database: .lynz files reach it with @import("bootstrap").db
pub var db: *lyn.db.Connection = undefined;

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    db = try s.allocator.create(lyn.db.Connection);
    db.* = try lyn.db.Connection.openSqlite(s.allocator, "app.db", true);
    try s.live.watch("orders");
    s.live.bindDb(db);
}
```

`lynz serve` has already created the hub, mounted it at `/_lyn/live` and allowed the `orders` channel, because a component names it. In your `.lynz` component:

```zig
// ui/pages/orders.lynz
const lyn = @import("lyn");
const app = @import("bootstrap");

pub fn listOrders() ![]const u8 {
    _ = app.db; // query the orders table here
    return "[]";
}

//lyn:route GET /orders
pub fn OrderFeed() lyn.Node {
    var orders = lyn.live("orders", listOrders());
    return (
        <section class="card">
            <h1>Live Orders</h1>
            <pre>{orders}</pre>
        </section>
    );
}
```

---

## 6. Multipart File Upload + LocalDisk Signed URL + S3 SigV4

Validate size, MIME type, file extension, and actual image magic bytes (`PNG`/`JPEG`/`GIF`/`WEBP`) before saving:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn uploadAvatar(
    req: *lyn.Request,
    disk: lyn.storage.LocalDisk,
    io: std.Io,
    now_sec: i64,
) !lyn.Response {
    var mp = try req.parseMultipart(req.allocator);
    defer mp.deinit();

    const file = mp.file("avatar") orelse {
        return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing avatar file\"}");
    };

    try file.validate(.{
        .max_bytes = 5 * 1024 * 1024,
        .allowed_mimes = &.{"image/*"},
        .allowed_extensions = &.{ "png", "jpg", "webp" },
        .require_image = true,
    });

    const hash = file.sha256Hex();
    // Extension from the file's bytes, never from the client's file name
    const key = try std.fmt.allocPrint(req.allocator, "avatars/{s}.{s}", .{ hash[0..16], file.sniffedExtension() });
    defer req.allocator.free(key);

    try disk.put(io, key, file.data);
    // disk.signing_secret must be at least 32 bytes (error.WeakSecret otherwise)
    const signed_url = try disk.temporaryUrl(req.allocator, key, now_sec + 3600);
    defer req.allocator.free(signed_url);

    return lyn.Response.jsonValue(req.allocator, 201, .{
        .key = key,
        .sha256 = &hash,
        .url = signed_url,
    });
}
```

For Amazon S3, Cloudflare R2, or MinIO, `S3Disk` has `put`, `get`, `delete` and presigned URLs ([Storage](uploads-and-storage.md)):

```zig
const s3 = lyn.storage.S3Disk{
    .endpoint = "https://s3.us-east-1.amazonaws.com",
    .region = "us-east-1",
    .bucket = "lyn-uploads",
    .access_key = env.getOr("S3_ACCESS_KEY_ID", ""),
    .secret_key = env.getOr("S3_SECRET_ACCESS_KEY", ""),
};
const download_url = try s3.presignedUrl(allocator, "GET", "avatars/pic.png", 300, "20261216T093000Z".*);
defer allocator.free(download_url);
```

---

## 7. Durable Background Job Queue + Live Progress Reporting

Move slow work (CSV exports, PDF generation, emails) off the HTTP request thread and report progress from `0` to `100`. This is a binary of your own; a `lynz` project needs less ([Queue](queue.md)):

```zig
const std = @import("std");
const lyn = @import("lyn");

fn generateReport(_: ?*anyopaque, jctx: *lyn.queue.JobContext) anyerror!void {
    try jctx.progress(25, "Querying metrics...", null);
    try jctx.progress(80, "Formatting CSV...", null);
    try jctx.progress(100, "Complete", "{\"file\":\"report.csv\"}");
}

pub fn enqueueReport(allocator: std.mem.Allocator, conn: *lyn.db.Connection, now_sec: i64) !u64 {
    var q = lyn.queue.Queue.init(allocator);
    defer q.deinit();
    try q.attachDb(conn);
    try q.register("daily_report", generateReport, null);

    const job_id = try q.dispatch(
        "daily_report",
        "{\"range\":\"7d\"}",
        .{ .queue = "reports", .priority = 5, .unique_key = "daily-report-2026-12-16" },
        now_sec,
    );
    _ = try q.workNext("reports", now_sec);
    return job_id;
}
```

---

## 8. Component HTML Email with Mailer & Testing Fake

Render any `lyn.Node` tree straight into an HTML email and assert delivery in tests with `Mailer.fake`:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn sendWelcomeEmail(allocator: std.mem.Allocator, recipient: []const u8) !void {
    var mailer = lyn.mail.Mailer.fake(allocator);
    defer mailer.deinit();
    mailer.default_from = "hello@example.com";

    const view = lyn.node.el("main", &.{}, &.{
        lyn.node.el("h1", &.{}, &.{lyn.node.text("Welcome to Lyn-Zig!")}),
        lyn.node.el("p", &.{}, &.{lyn.node.text("Your account is ready.")}),
    });

    try mailer.sendNode(recipient, "Welcome aboard", view);
    std.debug.assert(mailer.assertSent(recipient, "Welcome"));
}
```

---

## 9. Password Hashing, Signed Sessions & OAuth 2.0 PKCE

Use PBKDF2-HMAC-SHA256 for passwords, HMAC-signed cookies for sessions, and RFC 7636 PKCE S256 for OAuth logins:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn authDemo(allocator: std.mem.Allocator, io: std.Io, now_sec: i64) !void {
    const hash = try lyn.auth.hashPasswordDefault(allocator, io, "correct-horse-battery");
    defer allocator.free(hash);
    if (!lyn.auth.verifyPassword("correct-horse-battery", hash)) return error.InvalidCredentials;

    // At least 32 bytes, or error.WeakSecret. In real code: try env.require("APP_SECRET").
    const secret = try lyn.auth.randomSecretHex(io);
    var mgr = try lyn.auth.AuthManager.init(allocator, &secret);
    defer mgr.deinit();

    const signed_cookie = try mgr.createSession(io, "user-42", 86400, now_sec);
    defer allocator.free(signed_cookie);

    const gh = lyn.auth.OAuthProvider.github("client-id", "client-secret", "http://127.0.0.1:8080/auth/github/callback");
    const auth_url = try gh.authorizationUrl(allocator, "csrf-state-123", "pkce-random-verifier-string-at-least-43-chars");
    defer allocator.free(auth_url);
    // Send the browser there with lyn.Response.redirectExternal(...):
    // Response.redirect only accepts local paths and returns error.UnsafeRedirect for other sites.
}
```

---

## 10. Granular RBAC Permission Objects + Admin Console

Declare permissions directly on JSX buttons or via `//lyn:permission` directives, and manage Roles and User Groups live in `/_lyn/admin#rbac`:

```zig
// ui/pages/billing.lynz
const lyn = @import("lyn");

//lyn:route POST /api/billing/refund
//lyn:permission invoices.refund label="Issue Refunds" group="Billing"
//lyn:admin group=Billing type=action title="Refund Last Invoice" danger=true confirm="Issue refund now?"
pub fn refundLast() ![]const u8 {
    return "{\"refunded\":true}";
}

//lyn:route GET /billing
pub fn BillingPage() lyn.Node {
    var status = lyn.state("Ready");
    return (
        <main class="card">
            <h1>Billing</h1>
            <button permission="invoices.refund" onClick={() => status = refundLast()}>
                Refund Last Invoice
            </button>
            <p>{status}</p>
        </main>
    );
}
```

`lynz serve` has already defined `invoices.refund` from the directive. Store roles and grant them in the project's setup (`s.permissions` is the app's registry):

```zig
// app/setup.zig ("bootstrap" in lyn.json)
pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    db = try s.allocator.create(lyn.db.Connection);
    db.* = try lyn.db.Connection.openSqlite(s.allocator, "app.db", true);
    try s.permissions.attachDb(db);
    try s.permissions.createRole("finance", "Finance Lead", "Billing operations");
    try s.permissions.setRolePermissions("finance", &.{"invoices.*"});
    try s.permissions.assignRoleToUser("user-7", "finance");

    // Until you set your own guard, only people who may use Lyn Admin pass //lyn:permission.
    // rbacGuard and auth_mgr are from the Auth & Middleware guide (Step 5).
    s.app.rpc.setGuard(rbacGuard, &auth_mgr);
}
```

---

## 11. Microservice Split (`//lyn:service`) & Topology Plan

Mark CPU-heavy or sensitive server functions with `//lyn:service`:

```zig
//lyn:service billing
pub fn chargeSubscription(account_id: i64, cents: i64) ![]const u8 {
    _ = account_id;
    _ = cents;
    return "{\"charged\":true}";
}
```

Generate the exact worker commands and `LYN_SPLIT_SERVICES` string:

```bash
./bin/lynz split:plan --replicas=2 --port=8080
```

`lynz serve --split --replicas 2` runs all of them on this machine (see [Microservices](microservices.md)).

---

## 12. Semantic Z-Index Stacking Layers

Avoid random `z-index: 99999` wars using the 9 semantic layers (`base` 0 through `tooltip` 800), with identical behavior on server and browser:

```zig
var z = lyn.ZIndex.init();
const first_modal = z.next(.modal);     // 501
const nested_modal = z.next(.modal);    // 502
_ = z.release(.modal);                  // returns 501
const tooltip_z = lyn.ZIndex.value(.tooltip, 0); // 800
```

---

## Where Does Each Snippet Run?

| Recipe | Native Zig Server | Compiled Browser JS | Typed Server RPC |
| --- | --- | --- | --- |
| Static `ShippingBanner` | Yes | No (0 bytes) | No |
| `lyn.state` + `onClick` | Initial SSR value | Yes | Only when calling a non-component `pub fn` |
| `validator`, `db`, `storage`, `queue`, `mail`, `auth` | Yes | Never shipped | Invoked via RPC or `//lyn:route` endpoint |
| `permission="..."` & `isAllowed` | SSR omission via `renderWithPermissions` | Reactive checks via `<meta name="lyn-permissions">` | Enforced via `rpc.setGuard` |

### What Reaches the Browser (Security)

- None of the Zig backend code (`db`, `auth`, `storage`, `mail`, `queue`, `env`) is ever sent to the client.
- Only explicitly exported `ContextRegistry` keys (`.allow` or passing `.guard`), initial island state, and the signed-in user's effective permission keys (`<meta name="lyn-permissions">`) reach the page.

---

## Common Mistakes & Troubleshooting

- **Memory leaks in tests (`error: memory leak detected`)**: Every `init(...)` struct (`Page`, `QueryBuilder`, `QueryResult`, `ValidationOutcome`, `MultipartData`, `Mailer`, `Queue`, `Permissions`, `AdminPanel`) owns heap memory. Always pair creation with `defer x.deinit();` and allocated strings with `defer allocator.free(s);`.
- **Every `//lyn:permission` call returns `403` for your users**: the default guard only lets in people who may use Lyn Admin. Call `s.app.rpc.setGuard(...)` in the project's setup (Recipe 10).
- **`error.WeakSecret`**: `AuthManager`, `Mesh`, `ServiceAuth` and `LocalDisk` signed URLs need a secret of at least 32 bytes. Generate one with `openssl rand -hex 32`.
- **Forgetting `errdefer` on transactions**: Always put `errdefer conn.rollback() catch {};` immediately after `try conn.begin(true);` so an early error does not leave a SQLite transaction open.
- **Combining `html={...}` with child nodes (`LYNZ002`)**: Write `<div html={trusted}></div>`, never `<div html={trusted}><p>child</p></div>`.

---

## Try It Yourself

Pick two recipes from above — for example, Recipe 2 (Validation) and Recipe 3 (SQLite WAL) — and combine them in a small `test "..."` block run with `zig build test` so `std.testing.allocator` verifies zero leaks.

## Next Steps

- [Components, State & Server Functions](components.md)
- [Database, Migrations & ORM](database.md)
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md)
- [Testing & Headless Browser E2E](testing.md)
