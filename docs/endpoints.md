# JSON & Multipart Endpoints

Attach `//lyn:route <METHOD> <PATH>` to any non-component `pub fn` to expose a JSON or `multipart/form-data` HTTP endpoint.

```zig
//lyn:route POST /api/tasks
//lyn:auth member
//lyn:ratelimit 30 60
//lyn:permission tasks.create label="Create Tasks" group="Tasks"
pub fn createTaskEndpoint(req: *lyn.Request) !lyn.Response {
    var parsed = try req.parseJsonBody(req.allocator);
    defer parsed.deinit();
    const title = parsed.value.object.get("title").?.string;
    return lyn.Response.jsonValue(req.allocator, 201, .{ .ok = true, .title = title });
}
```

## Request Helpers (`src/http/request.zig`)

- `req.param("id")` — Dynamic URL path parameters (`{id}` or `[id]`)
- `req.query("q")`, `req.queryInt("page", 1)`, `req.queryBool("dry")` — Decoded query string params
- `req.header("authorization")` — Case-insensitive HTTP header lookup
- `req.cookie("lyn_session")` — Parsed cookie value
- `req.parseJsonBody(allocator)` — RFC 8259 JSON body parser
- `req.parseMultipart(allocator)` — `multipart/form-data` fields and `UploadedFile` entries

## Response Helpers (`src/http/response.zig`)

- `Response.jsonValue(allocator, 200, struct_or_slice)` — Serializes any Zig value to JSON
- `Response.jsonRaw(allocator, 200, "{\"ok\":true}")` — Pre-formatted JSON response
- `Response.html(allocator, 200, "<h1>Hi</h1>")` / `Response.text(...)`
- `Response.redirect(allocator, "/login", 302)`
- `Response.noContent(allocator)` (204) / `Response.notModified(allocator, etag)` (304)
- `Response.sse(allocator, payload)` (`text/event-stream`)
- `res.setCookie(name, value, .{ .http_only = true, .same_site = "Strict", .max_age = 3600 })`

## Built-In Endpoint Security Defaults

- Unsafe methods (`POST`, `PUT`, `PATCH`, `DELETE`) enforce same-origin checks (`Origin` vs `Host` and `Sec-Fetch-Site != cross-site`) unless carrying an `Authorization` header or matching `app.trusted_origins` (403 on failure).
- Bodies exceeding `app.max_upload_bytes` (default 32 MiB) return HTTP `413 Payload Too Large`.
- Route-level `//lyn:ratelimit` returns HTTP `429 Too Many Requests` with `Retry-After`.
