//! File Storage Engine: Path-hardened `LocalDisk` (with HMAC temporary URLs),
//! `MemoryDisk` (testing), and pure-Zig AWS SigV4 `S3Disk` (Amazon S3, Cloudflare R2, MinIO).
const std = @import("std");
const auth = @import("../auth/auth.zig");
const security = @import("../http/security.zig");
const client = @import("../http/client.zig");
const running = @import("../core/running.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const StorageError = error{
    InvalidPath,
    NotFound,
    OutOfMemory,
};

/// Largest file `LocalDisk.get` reads into memory.
pub const max_read_bytes: usize = 64 * 1024 * 1024;

pub fn validateStorageKey(key: []const u8) StorageError!void {
    if (key.len == 0 or key[0] == '/' or key[0] == '\\') return error.InvalidPath;
    var segs = std.mem.splitScalar(u8, key, '/');
    while (segs.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.InvalidPath;
        }
        for (seg) |c| {
            if (c == '\\' or c == '?' or c == '#' or c < 0x20 or c == 0x7f) {
                return error.InvalidPath;
            }
        }
    }
}

/// Files are written 0600 and directories 0700, and no path component under `root_dir` may be a symlink (H-30):
/// a symlink planted in the storage tree can't redirect a write or a read outside it.
pub const LocalDisk = struct {
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    base_url: []const u8 = "/storage",
    /// Required, at least 32 bytes (H-03): there is no built-in default key.
    signing_secret: []const u8,

    /// Refuses the key when the root or any existing component below it is a symlink.
    fn checkNoSymlinks(self: LocalDisk, io: std.Io, key: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        if (cwd.statFile(io, self.root_dir, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return error.InvalidPath;
        } else |_| return;
        var end: usize = 0;
        while (end < key.len) {
            end = if (std.mem.indexOfScalarPos(u8, key, end, '/')) |i| i else key.len;
            const sub = try std.fs.path.join(self.allocator, &.{ self.root_dir, key[0..end] });
            defer self.allocator.free(sub);
            const st = cwd.statFile(io, sub, .{ .follow_symlinks = false }) catch return;
            if (st.kind == .sym_link) return error.InvalidPath;
            end += 1;
        }
    }

    pub fn put(self: LocalDisk, io: std.Io, key: []const u8, data: []const u8) !void {
        try validateStorageKey(key);
        try self.checkNoSymlinks(io, key);
        const full = try std.fs.path.join(self.allocator, &.{ self.root_dir, key });
        defer self.allocator.free(full);
        if (std.fs.path.dirname(full)) |parent| {
            _ = try std.Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o700));
        }
        // Check again after creating directories, then write a fresh 0600 file
        try self.checkNoSymlinks(io, key);
        var file = try std.Io.Dir.cwd().createFile(io, full, .{ .permissions = .fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, data);
    }

    pub fn get(self: LocalDisk, io: std.Io, allocator: std.mem.Allocator, key: []const u8) ![]u8 {
        try validateStorageKey(key);
        self.checkNoSymlinks(io, key) catch return error.NotFound;
        const full = try std.fs.path.join(self.allocator, &.{ self.root_dir, key });
        defer self.allocator.free(full);
        return std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(max_read_bytes)) catch error.NotFound;
    }

    pub fn exists(self: LocalDisk, io: std.Io, key: []const u8) bool {
        validateStorageKey(key) catch return false;
        self.checkNoSymlinks(io, key) catch return false;
        const full = std.fs.path.join(self.allocator, &.{ self.root_dir, key }) catch return false;
        defer self.allocator.free(full);
        std.Io.Dir.cwd().access(io, full, .{}) catch return false;
        return true;
    }

    pub fn delete(self: LocalDisk, io: std.Io, key: []const u8) !void {
        try validateStorageKey(key);
        try self.checkNoSymlinks(io, key);
        const full = try std.fs.path.join(self.allocator, &.{ self.root_dir, key });
        defer self.allocator.free(full);
        std.Io.Dir.cwd().deleteFile(io, full) catch {};
    }

    pub fn temporaryUrl(self: LocalDisk, allocator: std.mem.Allocator, key: []const u8, expires_at_sec: i64) ![]u8 {
        try security.requireSecret(self.signing_secret);
        try validateStorageKey(key);
        const payload = try std.fmt.allocPrint(allocator, "{s}:{d}", .{ key, expires_at_sec });
        defer allocator.free(payload);
        const signed = try auth.signHmac(allocator, self.signing_secret, "lyn.storage.tmp.v1", payload);
        defer allocator.free(signed);
        const dot = std.mem.lastIndexOfScalar(u8, signed, '.').?;
        const sig = signed[dot + 1 ..];
        return std.fmt.allocPrint(allocator, "{s}/{s}?expires={d}&sig={s}", .{
            std.mem.trimEnd(u8, self.base_url, "/"), key, expires_at_sec, sig,
        });
    }

    pub fn verifyTemporaryUrl(self: LocalDisk, allocator: std.mem.Allocator, key: []const u8, expires_at_sec: i64, sig_hex: []const u8, now_sec: i64) bool {
        if (now_sec > expires_at_sec) return false;
        security.requireSecret(self.signing_secret) catch return false;
        validateStorageKey(key) catch return false;
        const candidate = std.fmt.allocPrint(allocator, "{s}:{d}.{s}", .{ key, expires_at_sec, sig_hex }) catch return false;
        defer allocator.free(candidate);
        return auth.verifyHmac(self.signing_secret, "lyn.storage.tmp.v1", candidate) != null;
    }
};

pub const MemoryDisk = struct {
    allocator: std.mem.Allocator,
    files: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) MemoryDisk {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryDisk) void {
        var it = self.files.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.files.deinit(self.allocator);
    }

    pub fn put(self: *MemoryDisk, key: []const u8, data: []const u8) !void {
        try validateStorageKey(key);
        if (self.files.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        const kcopy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(kcopy);
        const dcopy = try self.allocator.dupe(u8, data);
        try self.files.put(self.allocator, kcopy, dcopy);
    }

    pub fn get(self: *const MemoryDisk, key: []const u8) ?[]const u8 {
        return self.files.get(key);
    }
};

/// Pure-Zig AWS Signature Version 4 (SigV4) signer & presigned URL generator for Amazon S3,
/// Cloudflare R2, and MinIO.
pub const S3Disk = struct {
    endpoint: []const u8, // e.g. "https://s3.us-east-1.amazonaws.com" or R2 endpoint
    region: []const u8 = "us-east-1",
    bucket: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
    timeout_ms: u32 = 60_000,
    /// Largest object `get` reads into memory
    max_bytes: usize = max_read_bytes,

    /// The disk of the app's settings: `S3_ENDPOINT`, `S3_BUCKET`, `S3_REGION`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`.
    pub fn fromSettings() !S3Disk {
        return .{
            .endpoint = running.setting("S3_ENDPOINT") orelse return error.MissingS3Endpoint,
            .bucket = running.setting("S3_BUCKET") orelse return error.MissingS3Bucket,
            .region = running.setting("S3_REGION") orelse "us-east-1",
            .access_key = running.setting("S3_ACCESS_KEY_ID") orelse return error.MissingS3Key,
            .secret_key = running.setting("S3_SECRET_ACCESS_KEY") orelse return error.MissingS3Key,
        };
    }

    /// Stores `data`, over what is there.
    pub fn put(self: S3Disk, allocator: std.mem.Allocator, io: std.Io, key: []const u8, data: []const u8, content_type: []const u8) !void {
        var res = try self.call(allocator, io, "PUT", key, data, content_type);
        res.deinit();
    }

    /// The object, owned by the caller. `error.NotFound` when there is none.
    pub fn get(self: S3Disk, allocator: std.mem.Allocator, io: std.Io, key: []const u8) ![]u8 {
        var res = try self.call(allocator, io, "GET", key, "", "");
        defer res.deinit();
        return allocator.dupe(u8, res.body);
    }

    pub fn exists(self: S3Disk, allocator: std.mem.Allocator, io: std.Io, key: []const u8) !bool {
        var res = self.call(allocator, io, "HEAD", key, "", "") catch |err| return if (err == error.NotFound) false else err;
        res.deinit();
        return true;
    }

    /// Deleting what isn't there is fine.
    pub fn delete(self: S3Disk, allocator: std.mem.Allocator, io: std.Io, key: []const u8) !void {
        var res = self.call(allocator, io, "DELETE", key, "", "") catch |err| return if (err == error.NotFound) {} else err;
        res.deinit();
    }

    /// A link to download the object without signing in, for `expires_sec` seconds (at most 7 days).
    pub fn temporaryUrl(self: S3Disk, allocator: std.mem.Allocator, key: []const u8, expires_sec: u32) ![]u8 {
        return self.presignedUrl(allocator, "GET", key, expires_sec, amzDate(running.nowSec()));
    }

    fn call(self: S3Disk, allocator: std.mem.Allocator, io: std.Io, method: []const u8, key: []const u8, data: []const u8, content_type: []const u8) !client.Response {
        var signed = try self.signRequest(allocator, method, key, data, amzDate(running.secondsOf(io)));
        defer signed.deinit(allocator);
        const headers = [_]client.Header{
            .{ .name = "Authorization", .value = signed.authorization },
            .{ .name = "x-amz-date", .value = &signed.amz_date },
            .{ .name = "x-amz-content-sha256", .value = &signed.payload_sha256 },
            .{ .name = "Content-Type", .value = content_type },
        };
        // (the endpoint is the app's own setting, so it may be a MinIO on this machine)
        var res = try client.request(allocator, io, signed.url, .{
            .method = method,
            .headers = headers[0..if (content_type.len > 0) 4 else 3],
            .body = data,
            .timeout_ms = self.timeout_ms,
            .max_response = self.max_bytes,
            .allow_private = true,
        });
        if (res.ok()) return res;
        defer res.deinit();
        if (res.status == 404) return error.NotFound;
        std.log.warn("S3 {s} answered {d}: {s}", .{ method, res.status, errorCode(res.body) });
        return if (res.status == 403) error.AccessDenied else error.S3Failed;
    }

    /// `<Code>NoSuchBucket</Code>` of an error answer.
    fn errorCode(xml: []const u8) []const u8 {
        const i = (std.mem.indexOf(u8, xml, "<Code>") orelse return "(no code)") + 6;
        const code = xml[i .. std.mem.indexOfScalarPos(u8, xml, i, '<') orelse return "(no code)"];
        for (code) |c| if (!std.ascii.isAlphanumeric(c)) return "(no code)";
        return code[0..@min(code.len, 60)];
    }

    /// The time as S3 signatures want it: `20261219T100000Z`.
    pub fn amzDate(sec: i64) [16]u8 {
        const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, sec)) };
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        const ds = es.getDaySeconds();
        var out: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ yd.year, md.month.numeric(), @as(u32, md.day_index) + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch unreachable;
        return out;
    }

    pub const SignedHeaders = struct {
        authorization: []u8,
        amz_date: [16]u8,
        payload_sha256: [64]u8,
        url: []u8,

        pub fn deinit(self: *SignedHeaders, allocator: std.mem.Allocator) void {
            allocator.free(self.authorization);
            allocator.free(self.url);
        }
    };

    /// Computes AWS SigV4 Authorization header for any S3 HTTP method (`PUT`, `GET`, `DELETE`).
    pub fn signRequest(
        self: S3Disk,
        allocator: std.mem.Allocator,
        method: []const u8,
        key: []const u8,
        payload: []const u8,
        amz_date: [16]u8, // e.g. "20261216T093000Z"
    ) !SignedHeaders {
        try validateStorageKey(key);
        const date_stamp = amz_date[0..8];

        var payload_hash: [32]u8 = undefined;
        Sha256.hash(payload, &payload_hash, .{});
        const payload_hex = std.fmt.bytesToHex(payload_hash, .lower);

        const host = extractHost(self.endpoint);
        const canonical_uri = try canonicalUri(allocator, self.bucket, key);
        defer allocator.free(canonical_uri);

        const canonical_headers = try std.fmt.allocPrint(
            allocator,
            "host:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\n",
            .{ host, payload_hex, amz_date },
        );
        defer allocator.free(canonical_headers);
        const signed_headers = "host;x-amz-content-sha256;x-amz-date";

        const canonical_req = try std.fmt.allocPrint(
            allocator,
            "{s}\n{s}\n\n{s}\n{s}\n{s}",
            .{ method, canonical_uri, canonical_headers, signed_headers, payload_hex },
        );
        defer allocator.free(canonical_req);

        var creq_hash: [32]u8 = undefined;
        Sha256.hash(canonical_req, &creq_hash, .{});
        const creq_hex = std.fmt.bytesToHex(creq_hash, .lower);

        const scope = try std.fmt.allocPrint(allocator, "{s}/{s}/s3/aws4_request", .{ date_stamp, self.region });
        defer allocator.free(scope);

        const string_to_sign = try std.fmt.allocPrint(
            allocator,
            "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}",
            .{ amz_date, scope, creq_hex },
        );
        defer allocator.free(string_to_sign);

        const signing_key = try deriveSigningKey(allocator, self.secret_key, date_stamp, self.region, "s3");
        var sig: [32]u8 = undefined;
        HmacSha256.create(&sig, string_to_sign, &signing_key);
        const sig_hex = std.fmt.bytesToHex(sig, .lower);

        const auth_header = try std.fmt.allocPrint(
            allocator,
            "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}",
            .{ self.access_key, scope, signed_headers, sig_hex },
        );
        errdefer allocator.free(auth_header);

        const url = try std.fmt.allocPrint(allocator, "{s}{s}", .{
            std.mem.trimEnd(u8, self.endpoint, "/"), canonical_uri,
        });

        return .{
            .authorization = auth_header,
            .amz_date = amz_date,
            .payload_sha256 = payload_hex,
            .url = url,
        };
    }

    pub fn presignedUrl(
        self: S3Disk,
        allocator: std.mem.Allocator,
        method: []const u8,
        key: []const u8,
        expires_sec: u32,
        amz_date: [16]u8,
    ) ![]u8 {
        try validateStorageKey(key);
        const date_stamp = amz_date[0..8];
        const host = extractHost(self.endpoint);
        const canonical_uri = try canonicalUri(allocator, self.bucket, key);
        defer allocator.free(canonical_uri);

        const scope = try std.fmt.allocPrint(allocator, "{s}/{s}/s3/aws4_request", .{ date_stamp, self.region });
        defer allocator.free(scope);

        const access_enc = try uriEncodeAlloc(allocator, self.access_key, true);
        defer allocator.free(access_enc);
        const region_enc = try uriEncodeAlloc(allocator, self.region, true);
        defer allocator.free(region_enc);
        const query = try std.fmt.allocPrint(
            allocator,
            "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}%2F{s}%2F{s}%2Fs3%2Faws4_request&X-Amz-Date={s}&X-Amz-Expires={d}&X-Amz-SignedHeaders=host",
            .{ access_enc, date_stamp, region_enc, amz_date, @min(expires_sec, 604_800) },
        );
        defer allocator.free(query);

        const canonical_req = try std.fmt.allocPrint(
            allocator,
            "{s}\n{s}\n{s}\nhost:{s}\n\nhost\nUNSIGNED-PAYLOAD",
            .{ method, canonical_uri, query, host },
        );
        defer allocator.free(canonical_req);

        var creq_hash: [32]u8 = undefined;
        Sha256.hash(canonical_req, &creq_hash, .{});
        const creq_hex = std.fmt.bytesToHex(creq_hash, .lower);

        const string_to_sign = try std.fmt.allocPrint(
            allocator,
            "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}",
            .{ amz_date, scope, creq_hex },
        );
        defer allocator.free(string_to_sign);

        const signing_key = try deriveSigningKey(allocator, self.secret_key, date_stamp, self.region, "s3");
        var sig: [32]u8 = undefined;
        HmacSha256.create(&sig, string_to_sign, &signing_key);
        const sig_hex = std.fmt.bytesToHex(sig, .lower);

        return std.fmt.allocPrint(allocator, "{s}{s}?{s}&X-Amz-Signature={s}", .{
            std.mem.trimEnd(u8, self.endpoint, "/"), canonical_uri, query, sig_hex,
        });
    }
};

/// SigV4 URI-encoding (H-30): every byte except A-Z a-z 0-9 - . _ ~ is percent-encoded; `/` too unless
/// `encode_slash` is false. Without it a key with a space, `+`, `%` or `?` signs one path and requests another.
pub fn uriEncodeAlloc(allocator: std.mem.Allocator, s: []const u8, encode_slash: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or (c == '/' and !encode_slash)) {
            try out.append(allocator, c);
        } else {
            var buf: [3]u8 = undefined;
            _ = std.fmt.bufPrint(&buf, "%{X:0>2}", .{c}) catch unreachable;
            try out.appendSlice(allocator, &buf);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn canonicalUri(allocator: std.mem.Allocator, bucket: []const u8, key: []const u8) ![]u8 {
    const b = try uriEncodeAlloc(allocator, bucket, true);
    defer allocator.free(b);
    const k = try uriEncodeAlloc(allocator, key, false);
    defer allocator.free(k);
    return std.fmt.allocPrint(allocator, "/{s}/{s}", .{ b, k });
}

fn deriveSigningKey(allocator: std.mem.Allocator, secret: []const u8, date_stamp: []const u8, region: []const u8, service: []const u8) ![32]u8 {
    const k_secret = try std.fmt.allocPrint(allocator, "AWS4{s}", .{secret});
    defer allocator.free(k_secret);
    var k_date: [32]u8 = undefined;
    HmacSha256.create(&k_date, date_stamp, k_secret);
    var k_region: [32]u8 = undefined;
    HmacSha256.create(&k_region, region, &k_date);
    var k_service: [32]u8 = undefined;
    HmacSha256.create(&k_service, service, &k_region);
    var k_signing: [32]u8 = undefined;
    HmacSha256.create(&k_signing, "aws4_request", &k_service);
    return k_signing;
}

fn extractHost(endpoint: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, endpoint, "://")) |i| endpoint[i + 3 ..] else endpoint;
    const end = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    return after[0..end];
}

test "the date of S3 signatures" {
    try std.testing.expectEqualStrings("20261219T100000Z", &S3Disk.amzDate(1_797_674_400));
}

test "storage path hardening, signed temporary URLs, and AWS SigV4 signing" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidPath, validateStorageKey("../etc/passwd"));
    try std.testing.expectError(error.InvalidPath, validateStorageKey("a\\b.txt"));
    try validateStorageKey("avatars/user-1.png");

    const disk = LocalDisk{ .allocator = allocator, .root_dir = "/tmp/lyn-test", .signing_secret = "storage-signing-secret-0123456789abcdef" };
    const url = try disk.temporaryUrl(allocator, "docs/report.pdf", 2000);
    defer allocator.free(url);
    const sig_idx = std.mem.indexOf(u8, url, "&sig=").?;
    const sig = url[sig_idx + 5 ..];
    try std.testing.expect(disk.verifyTemporaryUrl(allocator, "docs/report.pdf", 2000, sig, 1500));
    try std.testing.expect(!disk.verifyTemporaryUrl(allocator, "docs/report.pdf", 2000, sig, 2500));

    const s3 = S3Disk{
        .endpoint = "https://s3.us-east-1.amazonaws.com",
        .region = "us-east-1",
        .bucket = "lyn-uploads",
        .access_key = "AKIAEXAMPLE",
        .secret_key = "SECRETKEYEXAMPLE",
    };
    var signed = try s3.signRequest(allocator, "PUT", "hello.txt", "hello world", "20261216T093000Z".*);
    defer signed.deinit(allocator);
    try std.testing.expect(std.mem.startsWith(u8, signed.authorization, "AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/20261216/us-east-1/s3/aws4_request"));

    const pre = try s3.presignedUrl(allocator, "GET", "hello.txt", 300, "20261216T093000Z".*);
    defer allocator.free(pre);
    try std.testing.expect(std.mem.indexOf(u8, pre, "X-Amz-Signature=") != null);
}

test "LocalDisk: required secret, 0600 files, symlink refusal; S3 keys are URI-encoded (H-03/H-30)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const weak = LocalDisk{ .allocator = allocator, .root_dir = "unused", .signing_secret = "sec123" };
    try std.testing.expectError(error.WeakSecret, weak.temporaryUrl(allocator, "a.txt", 10));
    try std.testing.expect(!weak.verifyTemporaryUrl(allocator, "a.txt", 10, "00", 1));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);

    const disk = LocalDisk{ .allocator = allocator, .root_dir = root, .signing_secret = "storage-signing-secret-0123456789abcdef" };
    try disk.put(io, "docs/a.txt", "hello");
    const full = try std.fs.path.join(allocator, &.{ root, "docs/a.txt" });
    defer allocator.free(full);
    const st = try std.Io.Dir.cwd().statFile(io, full, .{});
    if (@import("builtin").os.tag != .windows) {
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }

    // A symlink planted inside the storage tree pointing elsewhere is refused for reads and writes
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(io, "/etc", "evil", .{ .is_directory = true });
        try std.testing.expectError(error.InvalidPath, disk.put(io, "evil/owned.txt", "x"));
        try std.testing.expectError(error.NotFound, disk.get(io, allocator, "evil/hosts"));
        try std.testing.expect(!disk.exists(io, "evil/hosts"));
    }

    const s3 = S3Disk{ .endpoint = "https://s3.example", .bucket = "b", .access_key = "AK", .secret_key = "SK" };
    const pre = try s3.presignedUrl(allocator, "GET", "dir/my file+v1.txt", 300, "20261216T093000Z".*);
    defer allocator.free(pre);
    try std.testing.expect(std.mem.indexOf(u8, pre, "/b/dir/my%20file%2Bv1.txt?") != null);
}
