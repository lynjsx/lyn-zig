# JSON & Multipart Endpoints

## What You'll Learn

While `.lynz` components handle HTML pages and interactive browser RPCs (`POST /_lyn/rpc`), real applications also need traditional HTTP APIs for mobile clients, webhooks, curl scripts, third-party partners, and multipart file uploads.

In this guide you will learn:

1. How to declare HTTP endpoints in `.lynz` files with `//lyn:route` (and `/// @route`) or register them directly on `app.routes`.
2. How to read path parameters, query parameters, headers, cookies, JSON bodies, and multipart files from `lyn.Request`.
3. How to construct HTML, JSON, plain-text, redirect, `204`, `304`, cookie, and SSE responses with `lyn.Response`.
4. How `lyn.validator.validate` protects endpoints against invalid data and mass-assignment attacks (HTTP `422`).
5. How Lyn-Zig's built-in same-origin CSRF defense and upload size limits protect unsafe endpoints (`POST`, `PUT`, `PATCH`, `DELETE`).

### Plain-English Mental Model: Pages vs. RPC vs. Endpoints

| Mechanism | URL | Best For |
| --- | --- | --- |
| **Page** (`pub fn Index() lyn.Node`) | File-based or `//lyn:route GET /...` | Browser HTML views with optional interactive islands. |
| **Server Function (RPC)** | `POST /_lyn/rpc` | Private UI actions triggered directly by a `.lynz` button or form handler. |
| **HTTP Endpoint** (`//lyn:route METHOD /api/...`) | Explicit REST URL (`/api/v1/tasks/{id}`) | Mobile apps, external webhooks, file uploads, curl/API integrations, and `//lyn:admin` panels. |

`POST /_lyn/rpc` also takes several calls at once: `{"batch": [{"fn": "a", "args": []}, {"fn": "b", "args": [1]}]}` (1 to 100 calls) answers `{"ok": true, "results": [...]}`, one entry per call in order. Each entry is that call's own answer; a failed call is `{"ok": false, "error": "...", "status": 403}` and doesn't stop the others. Each call is checked (auth, permission, validation, rate limit) as if it came alone.

---

## Step 1: Declaring Endpoints in `.lynz` Files

Place API files under `ui/api/` and attach `//lyn:route` (or `/// @route`) above any non-component `pub fn`:

```zig
// ui/api/tasks.lynz
const lyn = @import("lyn");

//lyn:route GET /api/v1/health
pub fn health() ![]const u8 {
    return "{\"ok\":true,\"engine\":\"lyn-zig\"}";
}

//lyn:route POST /api/v1/tasks
//lyn:auth
//lyn:permission tasks.create label="Create Tasks" group="Tasks"
//lyn:ratelimit 30 60
pub fn createTaskEndpoint() ![]const u8 {
    return "{\"created\":true}";
}

//lyn:route POST /api/v1/attachments
//lyn:auth
pub fn uploadAttachment(file: lyn.UploadedFile) ![]const u8 {
    _ = file;
    return "{\"uploaded\":true}";
}
```

### Parameters of an Endpoint

```zig
//lyn:route POST /api/notes
pub fn addNote(title: []const u8, done: ?bool) !struct { title: []const u8, done: bool } {
    if (title.len == 0) return error.TitleMissing;
    return .{ .title = title, .done = done orelse false };
}
```

A parameter gets the path parameter of its name, else the query value, else the field of that name in a JSON or form body. A missing or wrong value answers `400`; an optional one (`?bool`) is `null`.

Verify your routes from the terminal:

```bash
./bin/lynz check
./bin/lynz list
```

Expected output:

```text
Routes:
  GET    /api/v1/health               [endpoint] health (ui/api/tasks.lynz)
  POST   /api/v1/tasks                [endpoint] createTaskEndpoint (ui/api/tasks.lynz)
  POST   /api/v1/attachments          [endpoint] uploadAttachment (ui/api/tasks.lynz)
```

---

## Step 2: Building a Full JSON Endpoint Handler in Zig

When writing standalone Zig binaries or registering typed HTTP handlers on `lyn.App`, every endpoint follows the `lyn.router.HandlerFn` signature:

```zig
*const fn (ctx: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response
```

Here is a complete, runnable example that reads a path parameter, parses JSON, validates every field (returning HTTP `422` on failure), writes to SQLite, and returns HTTP `201 Created`:

```zig
const std = @import("std");
const lyn = @import("lyn");

fn createOrderEndpoint(raw_ctx: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const conn: *lyn.db.Connection = @ptrCast(@alignCast(raw_ctx.?));

    // 1. Read route parameter /api/v1/stores/{store_id}/orders and query ?dry=true
    const store_id = req.param("store_id") orelse {
        return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing store_id\"}");
    };
    const dry_run = req.queryBool("dry");

    // 2. Parse JSON request body safely
    var parsed = req.parseJsonBody(req.allocator) catch {
        return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid JSON body\"}");
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"Expected JSON object\"}");
    }
    const obj = parsed.value.object;
    const sku_val = if (obj.get("sku")) |v| (if (v == .string) v.string else null) else null;
    const qty_val = if (obj.get("qty")) |v| (if (v == .string) v.string else null) else null;

    // 3. Validate input (fail-closed + mass-assignment safe)
    var outcome = try lyn.validator.validate(req.allocator, &.{
        .{ .name = "sku", .value = sku_val },
        .{ .name = "qty", .value = qty_val },
    }, &.{
        .{ .field = "sku", .rules = "required|string|min:2|max:40" },
        .{ .field = "qty", .rules = "required|int|min:1|max:99" },
    });
    defer outcome.deinit();

    if (!outcome.ok()) {
        const err_json = try outcome.toErrorJson(req.allocator);
        defer req.allocator.free(err_json);
        return lyn.Response.jsonRaw(req.allocator, 422, err_json);
    }

    const sku = outcome.validated.get("sku").?;
    const qty = try std.fmt.parseInt(i64, outcome.validated.get("qty").?, 10);

    if (dry_run) {
        return lyn.Response.jsonValue(req.allocator, 200, .{
            .dryRun = true,
            .store = store_id,
            .sku = sku,
            .qty = qty,
        });
    }

    var qb = conn.table("orders");
    defer qb.deinit();
    const order_id = try qb.insertGetId(
        &.{ "store_id", "sku", "qty" },
        &.{ .{ .text = store_id }, .{ .text = sku }, .{ .int = qty } },
    );

    return lyn.Response.jsonValue(req.allocator, 201, .{
        .ok = true,
        .id = order_id,
        .store = store_id,
        .sku = sku,
        .qty = qty,
    });
}
```

Register the endpoint on `lyn.App`:

```zig
try app.routes.add(.{
    .method = "POST",
    .pattern = "/api/v1/stores/{store_id}/orders",
    .kind = .endpoint,
    .name = "createOrderEndpoint",
    .handler = createOrderEndpoint,
    .ctx = &conn,
    .auth_required = true,
    .rate_limit_max = 60,
    .rate_limit_decay = 60,
});
```

---

## Complete `lyn.Request` & `lyn.Response` Reference

### `lyn.Request` (`src/http/request.zig`)

| Method / Field | Return Type | Purpose |
| --- | --- | --- |
| `req.method`, `req.path`, `req.target`, `req.body`, `req.remote_ip` | `[]const u8` | Core HTTP request metadata and body bytes. `remote_ip` is the real client address (IPv6 included); behind a proxy it comes from `X-Forwarded-For` only if the proxy is in `app.trusted_proxies`. A `Request` you make yourself has none (`""`) until you set it, and doesn't count as local. |
| `req.peer_ip` | `?[]const u8` | The socket peer, before any proxy header was applied. |
| `req.is_https` | `bool` | `true` when a trusted proxy sent `X-Forwarded-Proto: https`. |
| `req.user_id`, `req.user_email`, `req.user_role`, `req.session_id`, `req.impersonated_by` | `?[]const u8` | Populated by authentication middleware / `AppTester.actingAs`. |
| `req.param("id")` | `?[]const u8` | Matched URL path segment from `/api/tasks/{id}`. |
| `req.query("q")` | `?[]const u8` | URL-decoded query string parameter (`+` and `%XX` decoded; a `%` not followed by two hex digits is kept as it is). When a key repeats (`?tag=a&tag=b`), `query` gives the **last** value. |
| `req.queryAll(allocator, "tag")` | `![]const []const u8` | Every value of a repeated key, in URL order (`?tag=a&tag=b` gives `a`, `b`; none gives an empty slice). Free the outer slice; the strings belong to the request. `tag[]` is a different key from `tag`: ask for `"tag[]"` if the form sends that. |
| `req.queryInt("page", 1)` | `i64` | Parsed integer query parameter with safe fallback default. |
| `req.queryBool("dry")` | `bool` | Returns `true` for `"1"`, `"true"`, or `"yes"` (case-insensitive). |
| `req.header("Authorization")` | `?[]const u8` | Case-insensitive HTTP header lookup. |
| `req.cookie("lyn_session")` | `?[]const u8` | Parsed value from the `Cookie` header. |
| `req.host()` / `req.contentType()` | `[]const u8` | Convenience getters with safe defaults. |
| `req.isJsonRequest()` | `bool` | Checks `Content-Type` or `Accept` for `application/json`. |
| `req.isSafeMethod()` | `bool` | `true` for `GET`, `HEAD`, `OPTIONS`. |
| `req.isLoopback()` | `bool` | `true` when `remote_ip` is loopback: `127.x.x.x`, `::1` or `::ffff:127.x.x.x`. Visitors of a tunnel on your machine are too: to know the developer, use `lyn.security.isDevRequestAllowed(req)`. |
| `req.parseJsonBody(allocator)` | `!std.json.Parsed(std.json.Value)` | Parses `req.body` as JSON (empty body becomes `{}`). Always `defer parsed.deinit();`. A body that isn't JSON returns `error.InvalidJson`; one nested deeper than 128 levels, `error.JsonTooDeep`; an object with more than 10,000 keys, `error.JsonTooManyKeys`. If your handler just does `try req.parseJsonBody(...)`, `App` answers those with `400 {"error":"Invalid JSON body"}` (or `"JSON body nested too deeply"`, `"JSON body has too many keys"`), never a `500`. |
| `req.parseMultipart(allocator)` | `!MultipartData` | Parses `multipart/form-data` text fields and `UploadedFile` entries (at most 100 files and 1000 fields, else `error.TooManyParts`). Always `defer mp.deinit();`. |

### `lyn.Response` (`src/http/response.zig`)

| Constructor / Method | Status / Content-Type | Notes |
| --- | --- | --- |
| `Response.html(allocator, status, slice)` | `text/html; charset=utf-8` | Copies `slice` onto the heap. |
| `Response.htmlOwned(allocator, status, owned)` | `text/html; charset=utf-8` | Takes ownership of `owned` without copying. |
| `Response.text(allocator, status, slice)` | `text/plain; charset=utf-8` | Copies plain text body. |
| `Response.jsonRaw(allocator, status, raw_json)` | `application/json; charset=utf-8` | Sends a pre-formatted JSON string. |
| `Response.jsonValue(allocator, status, value)` | `application/json; charset=utf-8` | Serializes any Zig struct, tuple, slice, map, `std.json.Value` or primitive with `lyn.rpc.encodeValue`: always valid JSON. NaN and ±inf become `null`, bytes that aren't UTF-8 become U+FFFD, numbers keep `std.json`'s shortest round-trip form. Nesting deeper than 256 returns `error.JsonTooDeep`. |
| `Response.redirect(allocator, location, status)` | `302` (if `0`) + `Location` | Redirects to a path **on your own site** (`/dashboard?tab=2`). Anything else (`https://…`, `//evil.example`, `/\evil.example`) returns `error.UnsafeRedirect`, so a `?next=` value from a URL can't send users to another site. A letter outside ASCII is written percent-encoded, in every `Location`: `/café` goes out as `/caf%C3%A9`. |
| `Response.redirectExternal(allocator, location, status)` | `302` (if `0`) + `Location` | Deliberate off-site redirect (OAuth provider, payment page). Still refuses control characters (`error.InvalidHeaderValue`). Never feed it user input. |
| `Response.noContent(allocator)` | `204 No Content` | Empty body response (great for `DELETE` or `OPTIONS`). |
| `Response.notModified(allocator, etag)` | `304 Not Modified` | Sets `ETag` header with empty body. |
| `Response.sse(allocator, payload)` | `text/event-stream; charset=utf-8` | Sets `Cache-Control: no-cache` and `Connection: keep-alive`. |
| `res.setHeader(name, val)` / `addHeader` / `removeHeader` | updates response headers | Case-insensitive header management. A value with CR, LF or NUL returns `error.InvalidHeaderValue`; a name that isn't a plain token returns `error.InvalidHeaderName`. |
| `res.setCookie(name, val, opts)` | appends `Set-Cookie` | Defaults: `path = "/"`, `http_only = true`, `secure = false`, `same_site = "Lax"`. Name, value, path, domain and SameSite are checked (no spaces, `;`, `,`, quotes or control characters in the value). |

---

## Built-In Security on Unsafe Endpoints (`src/http/app.zig`)

Whenever an endpoint matches a non-safe HTTP method (`POST`, `PUT`, `PATCH`, `DELETE`), `lyn.App` automatically enforces four protections **before** your handler runs:

1. **Payload Size Cap**: Bodies larger than `app.max_upload_bytes` (default **10 MiB**) return HTTP `413 Payload Too Large`. The HTTP server checks `Content-Length` before reading the body and closes the connection afterwards.
2. **Same-Origin / CSRF Protection**: Unless the request carries `Authorization: Bearer <token>` (a token of at least 16 characters, e.g. from a mobile app) or matches `app.trusted_origins`, cross-site requests (`Sec-Fetch-Site: cross-site` or mismatched `Origin` vs `Host`) are rejected with HTTP `403`. Other `Authorization` values (`Basic …`, a bare token) do **not** skip this check.
3. **Route-Level Rate Limiting**: When `//lyn:ratelimit <max> <decay>` (or `route.rate_limit_max > 0`) is set, excess requests return HTTP `429 Too Many Requests` with a `Retry-After` header.
4. **Auth & Permission Guards**: When `//lyn:auth` or `//lyn:permission` is set, unauthenticated calls get HTTP `401 Unauthorized` JSON and unauthorized calls get HTTP `403 Forbidden` JSON. An ability (`//lyn:auth admin`) or permission needs a guard registered with `app.rpc.setGuard(...)`; **without one the call is always denied** (see [Auth & Middleware](auth-and-middleware.md)).

---

## Where Does Each Line Run?

| Layer | Runs On | Purpose |
| --- | --- | --- |
| `//lyn:route` + `RouteTable.match` | Native Zig Server | Matches method + static-first path + `{param}` segments. |
| `App.dispatchCore` CSRF / Size / RateLimit / Auth | Native Zig Server | Protects every endpoint before your handler executes. |
| `req.parseJsonBody` / `req.parseMultipart` / `validator.validate` | Native Zig Server | Parses and validates untrusted client input. |
| Calling endpoints from browser UI | Browser (a `<form>`, or `fetch` in a hand-written script) | External or upload endpoints called from the client (see [File Uploads](uploads-and-storage.md)). |

### What Reaches the Browser (Security)

- Only the `lyn.Response` status, headers, and body you return leave the server.
- Because `HttpServer` (`src/http/server.zig`) wraps each request in a per-request `ArenaAllocator` and catches handler errors, production (`app.production = true`, or `app.debug` and `app.hot` both off) returns a generic `"Internal Server Error"` text body instead of leaking internal Zig error names. So does a development server for a visitor who isn't at its computer. The error name is written to the server log in every case.
- Every response also carries the default security headers (`X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy`, `Cross-Origin-Opener-Policy`) unless your handler set its own.

---

## Common Mistakes & Troubleshooting

### 1. Cross-site `POST` rejected with `403 {"error":"Cross-site request blocked"}`

If a separate frontend domain (for example `https://partner.example.com`) posts to your API without an `Authorization: Bearer ...` header, `verifySameOrigin` blocks it by default.

**Fix:** Either send an `Authorization: Bearer <token>` header with a token of at least 16 characters (recommended for APIs) or explicitly allow that origin via `app.trusted_origins = &.{"https://partner.example.com"};` and configure `lyn.middleware.Cors`.

### 2. A handler fails with `error.UnsafeRedirect`

You passed an absolute URL (or `//host`) to `Response.redirect`. Use a local path, or `Response.redirectExternal` if leaving your site is really intended.

### 3. Memory leak from `parseJsonBody` or `parseMultipart`

```zig
// WRONG: leaks JSON parse tree on every request in unit tests
const parsed = try req.parseJsonBody(req.allocator);

// CORRECT: always defer deinit()
var parsed = try req.parseJsonBody(req.allocator);
defer parsed.deinit();
```

### 4. Returning `404` HTML instead of JSON for unknown API routes

`App` checks `req.isJsonRequest()` when formatting a `404`. Send `Accept: application/json` (or `Content-Type: application/json`) from API clients so `404` responses return `{"error":"Not Found"}`. This holds even when the app has its own `NotFound` page (`app.not_found`): an API client always gets the JSON 404, and browsers get your page.

### 6. Writing JSON by hand for an RPC or an endpoint

Use `lyn.rpc.encodeValue(allocator, value)` (or `Response.jsonValue`) instead of `std.json.Stringify` directly. Raw `std.json` writes NaN as `"nan"` and infinity as a bare `inf` (not JSON), writes a `[]const u8` that isn't UTF-8 as an array of numbers, and panics past 256 levels of nesting. For a hand-written server function, return `lyn.rpc.okValue(allocator, value)`: it is `.{ .ok_json = try lyn.rpc.encodeValue(allocator, value) }`. See [limits](limits.md#7-numbers-and-maps-crossing-into-the-browser).

### 5. Unknown validation rule causes a `500` error (`error.UnknownValidationRule`)

`lyn.validator.validate` **fails closed** on typos like `"requried"` instead of silently skipping validation. Check your rule string spelling against the full list in [Auth & Middleware](auth-and-middleware.md).

---

## Try It Yourself

1. Register a `POST /api/v1/echo/{room}` endpoint in a Zig test using `lyn.App` and `lyn.testing.AppTester`.
2. Send a valid JSON payload and assert HTTP `201` with `assertStatus(201)` and `assertSee(...)`.
3. Send an invalid email field and assert HTTP `422` with `assertSee("\"errors\":")`.
4. Send a cross-site request with header `Origin: https://evil.example` and assert HTTP `403`.

## Next Steps

- [Database, Migrations & ORM](database.md) — persist endpoint data in native SQLite3.
- [File Uploads & Local / S3 Storage](uploads-and-storage.md) — handle `multipart/form-data` uploads safely.
- [Config, Validation, Auth, OAuth 2.0 & Middleware](auth-and-middleware.md) — protect endpoints with Bearer tokens, OAuth, CORS, and rate limiting.
