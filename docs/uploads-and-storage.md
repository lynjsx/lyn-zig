# Multipart File Uploads & Local / S3 Storage

## Multipart `UploadedFile` Validation (`src/http/request.zig`)

Parse `multipart/form-data` bodies and enforce size, MIME, extension, and magic-byte image checks:

```zig
var mp = try req.parseMultipart(req.allocator);
defer mp.deinit();

const file = mp.file("avatar") orelse return error.MissingFile;
try file.validate(.{
    .max_bytes = 5 * 1024 * 1024,
    .allowed_mimes = &.{"image/*"},
    .allowed_extensions = &.{ "png", "jpg", "webp" },
    .require_image = true, // verifies PNG/JPEG/GIF/WebP magic bytes
});

const digest = file.sha256Hex();
try file.saveTo(io, "storage/avatars/pic.png");
```

## Reactive Upload Progress in `.lynz`

Use `lyn.call("/api/upload", .{ .method = "POST", .lazy = true })` in `.lynz` components — the embedded `call.js` runtime automatically uses `XMLHttpRequest` to stream `0`–`100%` upload `$progress` and aborts cleanly if the island unmounts.

## Path-Hardened `LocalDisk` & HMAC Signed Temporary URLs (`src/storage/storage.zig`)

Every key passes `validateStorageKey()` (rejecting `..`, `.`, leading `/`, `\`, `?`, `#`, and control bytes with `error.InvalidPath`):

```zig
const disk = lyn.storage.LocalDisk{
    .allocator = allocator,
    .root_dir = "storage/app",
    .base_url = "/files",
    .signing_secret = env.getOr("APP_SECRET", "dev-secret"),
};

try disk.put(io, "invoices/2026-01.pdf", pdf_bytes);
const temp_url = try disk.temporaryUrl(allocator, "invoices/2026-01.pdf", now_sec + 300);
defer allocator.free(temp_url);
```

## Pure-Zig AWS SigV4 `S3Disk` (Amazon S3, Cloudflare R2, MinIO)

Computes canonical requests, SHA-256 payload hashes, `AWS4-HMAC-SHA256` signing keys, Authorization headers, and presigned `GET`/`PUT` URLs with zero external SDKs:

```zig
const s3 = lyn.storage.S3Disk{
    .endpoint = "https://s3.us-east-1.amazonaws.com",
    .region = "us-east-1",
    .bucket = "my-bucket",
    .access_key = env.get("AWS_ACCESS_KEY_ID").?,
    .secret_key = env.get("AWS_SECRET_ACCESS_KEY").?,
};

var signed = try s3.signRequest(allocator, "PUT", "uploads/hello.txt", "hello", "20261216T093000Z".*);
defer signed.deinit(allocator);

const presigned = try s3.presignedUrl(allocator, "GET", "uploads/hello.txt", 900, "20261216T093000Z".*);
defer allocator.free(presigned);
```
