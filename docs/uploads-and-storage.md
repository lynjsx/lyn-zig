# File Uploads & Local / S3 Storage

## What You'll Learn

Handling user file uploads safely is a classic source of web security bugs (path traversal `../../etc/passwd`, fake `.png` extensions hiding executable scripts, oversized payloads exhausting RAM, and leaked cloud storage keys). Lyn-Zig builds all of these defenses directly into `lyn.UploadedFile` (`src/http/request.zig`) and `lyn.storage` (`src/storage/storage.zig`) with zero external dependencies.

In this guide you will learn:

1. How to parse `multipart/form-data` uploads with `req.parseMultipart` and validate files with `UploadedFile.validate` (including **magic-byte image sniffing** and **SHA-256 hashing**).
2. How to store files safely on disk with `LocalDisk` (path-hardened via `validateStorageKey`) and generate **HMAC-signed temporary download URLs**.
3. How to use `MemoryDisk` in unit tests so tests never touch the filesystem.
4. How to sign requests and generate presigned URLs for **Amazon S3, Cloudflare R2, and MinIO** using pure-Zig **AWS Signature Version 4 (SigV4)** (`S3Disk`).
5. How to take an upload in a `lynz` project: a page with a form, and an endpoint that receives a `lyn.UploadedFile`.

### Plain-English Mental Model

1. **Never trust the filename or `Content-Type` header.** Anyone can rename `evil.html` to `photo.png` and claim `Content-Type: image/png`. Lyn looks at the actual first bytes of the file (magic bytes) instead: `allowed_mimes` is checked against that **sniffed** type, `.require_image = true` verifies a genuine PNG, JPEG, GIF, or WEBP image, and `sniffedExtension()` gives you a safe extension for the stored file.
2. **Never join raw user input onto a directory path.** `validateStorageKey` rejects `..`, `.`, leading `/` or `\`, backslashes, `?`, `#`, and control characters before any disk operation occurs.
3. **Never give browsers your AWS `secret_key`.** Your Zig server uses `S3Disk` to compute a short-lived SigV4 presigned URL and hands only that expiring URL to the browser.

---

## Step 1: Parsing & Validating Uploads (`lyn.UploadedFile`)

Here is a complete multipart upload endpoint:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn handleAvatarUpload(
    req: *lyn.Request,
    disk: lyn.storage.LocalDisk,
    io: std.Io,
    now_sec: i64,
) !lyn.Response {
    var mp = try req.parseMultipart(req.allocator);
    defer mp.deinit();

    // Optional companion form fields
    const caption = mp.fields.get("caption") orelse "";

    const file = mp.file("avatar") orelse {
        return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing 'avatar' file field\"}");
    };

    // Enforce size, MIME, extension, AND real image magic bytes
    file.validate(.{
        .max_bytes = 5 * 1024 * 1024, // 5 MiB
        .allowed_mimes = &.{"image/*"},
        .allowed_extensions = &.{ "png", "jpg", "jpeg", "webp" },
        .require_image = true,
    }) catch |err| {
        const msg = switch (err) {
            error.EmptyFile => "{\"error\":\"Uploaded file is empty\"}",
            error.FileTooLarge => "{\"error\":\"File exceeds 5 MiB limit\"}",
            error.DisallowedMimeType => "{\"error\":\"Unsupported MIME type\"}",
            error.DisallowedExtension => "{\"error\":\"Unsupported file extension\"}",
            error.NotAnImage => "{\"error\":\"File bytes are not a valid PNG/JPEG/GIF/WEBP image\"}",
        };
        return lyn.Response.jsonRaw(req.allocator, 422, msg);
    };

    // Content-addressed key using SHA-256 prevents filename collisions and traversal.
    // The extension comes from the file's bytes, never from the client's file name.
    const digest = file.sha256Hex();
    const ext = file.sniffedExtension(); // "png", "jpg", "gif", "webp", ...
    const key = try std.fmt.allocPrint(req.allocator, "avatars/{s}.{s}", .{ digest[0..24], ext });
    defer req.allocator.free(key);

    try disk.put(io, key, file.data);

    // Issue a temporary HMAC-signed URL valid for 15 minutes
    const tmp_url = try disk.temporaryUrl(req.allocator, key, now_sec + 900);
    defer req.allocator.free(tmp_url);

    return lyn.Response.jsonValue(req.allocator, 201, .{
        .ok = true,
        .key = key,
        .size = file.size(),
        .sha256 = &digest,
        .caption = caption,
        .url = tmp_url,
    });
}
```

### Magic Bytes Checked by `looksLikeImage()` and `sniffedMime()`

| Format | Leading Magic Bytes Verified | `sniffedMime()` / `sniffedExtension()` |
| --- | --- | --- |
| PNG | `\x89PNG\r\n\x1a\n` (8 bytes) | `image/png` / `png` |
| JPEG | `0xFF 0xD8 0xFF` (3 bytes) | `image/jpeg` / `jpg` |
| GIF | `GIF87a` or `GIF89a` (6 bytes) | `image/gif` / `gif` |
| WEBP | `RIFF....WEBP` (12 bytes) | `image/webp` / `webp` |
| PDF | `%PDF-` | `application/pdf` / `pdf` |
| ZIP (also `.docx`, `.xlsx`) | `PK\x03\x04` | `application/zip` / `zip` |
| Valid UTF-8 text with no NUL bytes | – | `text/plain` / `txt` |
| Anything else | – | `application/octet-stream` / `bin` |

Because `allowed_mimes` is checked against the sniffed type, a CSV upload sniffs as `text/plain`: allow `"text/plain"` (not `"text/csv"`) for text files.

---

## Step 2: Path-Hardened `LocalDisk` & Signed Temporary URLs

`LocalDisk` stores files under `root_dir`, automatically creates parent directories, enforces `validateStorageKey`, and can sign and verify time-limited download links using domain-separated HMAC-SHA256 (`"lyn.storage.tmp.v1"`).

Files are written with mode `0600` (only your server's user can read them) and new directories with `0700`. If any part of the path under `root_dir` is a symlink, `LocalDisk` refuses it (`error.InvalidPath`), so a planted link can't redirect a write or read outside the storage folder.

`signing_secret` is **required** and must be at least 32 bytes. There is no built-in default: `temporaryUrl` returns `error.WeakSecret` and `verifyTemporaryUrl` returns `false` for a short or empty secret. Use `env.require`, never a fallback string:

```zig
const disk = lyn.storage.LocalDisk{
    .allocator = allocator,
    .root_dir = "storage/uploads",
    .base_url = "/storage",
    // At least 32 bytes (`openssl rand -hex 32`); missing -> error.MissingRequiredEnvVar
    .signing_secret = try env.require("APP_SECRET"),
};

try disk.put(io, "reports/q4.pdf", pdf_bytes);

if (disk.exists(io, "reports/q4.pdf")) {
    const bytes = try disk.get(io, allocator, "reports/q4.pdf"); // 64 MiB safety cap
    defer allocator.free(bytes);
}

// Generate expiring URL: /storage/reports/q4.pdf?expires=1700000900&sig=<64-hex>
const url = try disk.temporaryUrl(allocator, "reports/q4.pdf", now_sec + 900);
defer allocator.free(url);

// Verify inside your download route handler
const valid = disk.verifyTemporaryUrl(allocator, key, expires_at, sig_hex, now_sec);
if (!valid) return lyn.Response.text(req.allocator, 403, "Link expired or invalid");
```

### `MemoryDisk` for Fast Unit Tests

```zig
var mem_disk = lyn.storage.MemoryDisk.init(allocator);
defer mem_disk.deinit();

try mem_disk.put("avatars/u1.png", "\x89PNG\r\n\x1a\n...");
const stored = mem_disk.get("avatars/u1.png").?;
```

---

## Step 3: Amazon S3, Cloudflare R2 and MinIO (`S3Disk`)

```zig
//lyn:auth
pub fn storeAvatar(allocator: std.mem.Allocator, req: *lyn.Request, png: []const u8) ![]u8 {
    const disk = try lyn.storage.S3Disk.fromSettings();
    const key = try std.fmt.allocPrint(allocator, "avatars/{s}.png", .{req.user_id.?});
    try disk.put(allocator, lyn.running.io.?, key, png, "image/png");
    return disk.temporaryUrl(allocator, key, 600); // a link for ten minutes
}
```

`put`, `get`, `exists`, `delete` and `temporaryUrl` talk to the store over HTTPS. `fromSettings` reads these from `.env`:

```bash
S3_ENDPOINT=https://s3.eu-central-1.amazonaws.com   # R2: https://<account>.r2.cloudflarestorage.com
S3_REGION=eu-central-1                              # R2: auto
S3_BUCKET=uploads
S3_ACCESS_KEY_ID=...
S3_SECRET_ACCESS_KEY=...
```

### Signing Requests Yourself

`S3Disk` implements the full **AWS Signature Version 4 (`AWS4-HMAC-SHA256`)** signing algorithm in pure Zig (`std.crypto.hash.sha2.Sha256` + `HmacSha256`) — zero AWS SDKs, zero C libraries, and compatible with **Amazon S3**, **Cloudflare R2**, and **MinIO**:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn s3Example(allocator: std.mem.Allocator) !void {
    const s3 = lyn.storage.S3Disk{
        .endpoint = "https://s3.us-east-1.amazonaws.com",
        // For Cloudflare R2: "https://<account_id>.r2.cloudflarestorage.com" (region = "auto")
        // For local MinIO:   "http://127.0.0.1:9000" (region = "us-east-1")
        .region = "us-east-1",
        .bucket = "lyn-uploads",
        .access_key = "AKIAEXAMPLE",
        .secret_key = "SECRETKEYEXAMPLE",
    };

    // 1. Sign a server-to-S3 PUT request
    var signed = try s3.signRequest(
        allocator,
        "PUT",
        "avatars/user-1.png",
        "png-bytes-here",
        "20261216T093000Z".*,
    );
    defer signed.deinit(allocator);
    // Attach signed.authorization, signed.amz_date, and signed.payload_sha256 to signed.url

    // 2. Generate a 5-minute presigned GET (or PUT) URL for direct browser download/upload
    const presigned = try s3.presignedUrl(
        allocator,
        "GET",
        "avatars/user-1.png",
        300,
        "20261216T093000Z".*,
    );
    defer allocator.free(presigned);
}
```

---

## Step 4: An Upload Page and Endpoint in a `lynz` Project

An endpoint parameter of type `lyn.UploadedFile` receives the file of the form field with that name (or the only file); a request without one gets `400`. Make the disk in the app's setup, with the `std.Io` it receives ([Projects](projects.md#the-apps-setup-bootstrap)), together with the disk:

```zig
// app/setup.zig ("bootstrap": "app/setup.zig" in lyn.json)
const std = @import("std");
const lyn = @import("lyn");

pub var io: std.Io = undefined;
pub var uploads: lyn.storage.LocalDisk = undefined;

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    io = s.io;
    uploads = .{
        .allocator = s.allocator,
        .root_dir = "storage/uploads",
        .signing_secret = try s.env.require("APP_SECRET"),
    };
}
```

```zig
// ui/pages/upload.lynz
const std = @import("std");
const lyn = @import("lyn");
const app = @import("bootstrap");

//lyn:route POST /api/upload
pub fn uploadAttachment(req: *lyn.Request, attachment: lyn.UploadedFile) !lyn.Response {
    attachment.validate(.{ .max_bytes = 5 * 1024 * 1024, .allowed_mimes = &.{ "image/*", "application/pdf" } }) catch {
        return lyn.Response.redirect(req.allocator, "/upload?saved=rejected", 303);
    };
    const key = try attachment.safeStoredName(req.allocator, app.io);
    try app.uploads.put(app.io, key, attachment.data);
    const back = try std.mem.concat(req.allocator, u8, &.{ "/upload?saved=", key });
    return lyn.Response.redirect(req.allocator, back, 303);
}

//lyn:route GET /upload
pub fn UploadPage(saved: ?[]const u8) lyn.Node {
    return (
        <main class="card">
            <h1>Upload Attachment</h1>
            <form method="post" action="/api/upload" enctype="multipart/form-data">
                <input type="file" name="attachment" required />
                <button type="submit">Upload</button>
            </form>
            <p>Last upload: {saved orelse "none yet"}</p>
        </main>
    );
}
```

The browser posts the form from the same origin, so the endpoint's cross-site check passes. To show the progress of the upload, send the file with `lyn.fetch` instead:

```zig
var sent = lyn.fetch(usize, "/api/upload", .{ .method = "POST", .lazy = true });
// ...
<input type="file" onChange={(e) => sent.run(e.target.files[0])} />
<p>{sent.progress}%</p>
```

The file arrives as the field `file`. The endpoint answers with JSON of the type you gave (here a `usize`).

---

## Complete API Reference

### `lyn.UploadedFile` (`src/http/request.zig`)

| Method / Field | Signature / Default | Purpose |
| --- | --- | --- |
| `field_name`, `filename`, `content_type`, `data` | `[]const u8` | Parsed multipart part metadata and raw payload bytes. |
| `size()` | `usize` | Byte length of `data`. |
| `extension()` | `[]const u8` | Text after the final `.` in the **client's** `filename` (or `""`). Don't use it to name stored files. |
| `sniffedMime()` / `sniffedExtension()` | `[]const u8` | Type and extension detected from the file's bytes (see the table above). |
| `safeStoredName(allocator, io)` | `![]u8` | Random 32-hex-character name plus the sniffed extension, e.g. `9f2c…e1.png`. |
| `safeFilename(allocator)` | `![]u8` | The client's file name cleaned for display or `Content-Disposition`: directories, control characters, quotes and `:` removed (falls back to `"file"`). |
| `sha256Hex()` | `[64]u8` | Lowercase hex SHA-256 digest of `data`. |
| `looksLikeImage()` | `bool` | Checks PNG, JPEG, GIF, and WEBP magic bytes. |
| `validate(rules: UploadRules)` | `UploadValidationError!void` | Validates non-empty, `max_bytes` (default 10 MiB), `allowed_mimes` (checked against the **sniffed** type; supports `image/*`), `allowed_extensions` (the client's name), and `require_image`. |
| `saveTo(io, dest_path)` | `!void` | Creates parent folders and writes `data` to `dest_path` with mode `0600`. Refuses `..` segments and control characters (`error.InvalidPath`). Pass a path you built (e.g. with `safeStoredName`), never `file.filename`. |

### `lyn.storage` (`src/storage/storage.zig`)

| Symbol | Purpose |
| --- | --- |
| `validateStorageKey(key)` | Rejects empty keys, leading `/` or `\`, `.`, `..`, `\`, `?`, `#`, and ASCII control bytes with `error.InvalidPath`. |
| `LocalDisk` (`put`, `get`, `exists`, `delete`, `temporaryUrl`, `verifyTemporaryUrl`) | Local filesystem disk with HMAC temporary URLs (required 32+ byte `signing_secret`), `0600` files, symlink refusal, and a 64 MiB read cap (`lyn.storage.max_read_bytes`). |
| `MemoryDisk` (`init`, `deinit`, `put`, `get`) | In-memory map enforcing `validateStorageKey` for tests. |
| `S3Disk` (`fromSettings`, `put`, `get`, `exists`, `delete`, `temporaryUrl`, `signRequest`, `presignedUrl`) | Objects in S3, R2 and MinIO, with AWS SigV4 in pure Zig. `get` reads at most `max_bytes` (64 MiB). Bucket and key are URI-encoded, and presigned URLs last at most 7 days (604,800 s). |

---

## Where Does Each Line Run?

| Operation | Runs On | Purpose |
| --- | --- | --- |
| `<form enctype="multipart/form-data">` | Browser | Sends the file to the endpoint (no JavaScript). |
| `req.parseMultipart` + `file.validate` | Native Zig Server | Enforces `app.max_upload_bytes` (10 MiB), at most 100 files and 1000 fields per body, MIME/extension rules, and magic bytes. |
| `LocalDisk` / `S3Disk` | Native Zig Server | Persists bytes and signs temporary/presigned URLs using server secrets. |

### What Reaches the Browser (Security)

- Store uploaded files **outside** `public/` (for example in `storage/uploads/`) and serve downloads through a route that verifies `disk.verifyTemporaryUrl(...)` or checks permissions. Never allow arbitrary user uploads into a folder served with raw HTML execution.
- Keep `LocalDisk.signing_secret` and `S3Disk.secret_key` in `.env` (never in `.lynz` state or public files). `.env` is in the `.gitignore` that `lynz new` writes.

---

## Common Mistakes & Troubleshooting

### 1. `error.InvalidPath` when storing a file using the user's raw filename

Users can send filenames containing `../` or query characters (`?`, `#`).

**Fix:** Always generate your own storage key (such as `avatars/<sha256>.<sniffed ext>`, or `try file.safeStoredName(allocator, io)`) instead of passing `file.filename` straight to `disk.put`.

### 2. Forgetting `defer signed.deinit(allocator);` on `S3Disk.signRequest`

`SignedHeaders` allocates `authorization` and `url`. Always call `defer signed.deinit(allocator);`.

### 3. Passing an upload larger than 10 MiB

`lyn.App.max_upload_bytes` defaults to `10 * 1024 * 1024` (10 MiB), and `HttpServer.ListenOptions.max_body_bytes` is a hard cap of 32 MiB on top of it. A bigger body gets HTTP `413 Payload Too Large` and the connection is closed. The server answers from the `Content-Length` header **before** reading the body, so a huge upload never fills your RAM. Raise `app.max_upload_bytes` (and `max_body_bytes`, if you go past 32 MiB) if your app accepts larger media uploads.

A multipart body with more than 100 files or 1000 fields makes `req.parseMultipart` return `error.TooManyParts`.

### 3b. `error.WeakSecret` from `disk.temporaryUrl`

`LocalDisk.signing_secret` is missing, empty or shorter than 32 bytes. Set it from `APP_SECRET` (`try env.require("APP_SECRET")`), which must hold at least 32 random bytes.

### 4. `error.MissingS3Endpoint`, `error.MissingS3Bucket` or `error.MissingS3Key`

The setting is neither in the environment nor in `.env` (Step 3).

---

## Try It Yourself

1. Write a Zig test that creates a fake `lyn.UploadedFile` with `filename = "fake.png"`, `content_type = "image/png"`, and `data = "<script>alert(1)</script>"`.
2. Call `file.validate(.{ .require_image = true })` and verify with `std.testing.expectError(error.NotAnImage, ...)` that the fake image is rejected.
3. Pass `"../secret.txt"` to `lyn.storage.validateStorageKey` and verify it returns `error.InvalidPath`.
4. Check that the same fake file has `file.sniffedMime()` equal to `"text/plain"` even though its `content_type` says `image/png`, and that `file.validate(.{ .allowed_mimes = &.{"image/*"} })` returns `error.DisallowedMimeType`.

## Next Steps

- [JSON & Multipart Endpoints](endpoints.md) — learn how `App` handles `POST` multipart requests and CSRF checks.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — accept CSV file uploads directly inside `/_lyn/admin` with `type=import`.
- [Durable Job Queue & Live Progress](queue.md) — process uploaded images or CSVs asynchronously in the background.
