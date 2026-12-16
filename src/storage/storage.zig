//! File Storage Engine: Path-hardened `LocalDisk` (with HMAC temporary URLs),
//! `MemoryDisk` (testing), and pure-Zig AWS SigV4 `S3Disk` (Amazon S3, Cloudflare R2, MinIO).
const std = @import("std");
const auth = @import("../auth/auth.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const StorageError = error{
    InvalidPath,
    NotFound,
    OutOfMemory,
};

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

pub const LocalDisk = struct {
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    base_url: []const u8 = "/storage",
    signing_secret: []const u8 = "lyn-local-storage-secret",

    pub fn put(self: LocalDisk, io: std.Io, key: []const u8, data: []const u8) !void {
        try validateStorageKey(key);
        const full = try std.fs.path.join(self.allocator, &.{ self.root_dir, key });
        defer self.allocator.free(full);
        if (std.fs.path.dirname(full)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
    }

    pub fn get(self: LocalDisk, io: std.Io, allocator: std.mem.Allocator, key: []const u8) ![]u8 {
        try validateStorageKey(key);
        const full = try std.fs.path.join(self.allocator, &.{ self.root_dir, key });
        defer self.allocator.free(full);
        return std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(64 * 1024 * 1024)) catch error.NotFound;
    }

    pub fn exists(self: LocalDisk, io: std.Io, key: []const u8) bool {
        validateStorageKey(key) catch return false;
        const full = std.fs.path.join(self.allocator, &.{ self.root_dir, key }) catch return false;
        defer self.allocator.free(full);
        std.Io.Dir.cwd().access(io, full, .{}) catch return false;
        return true;
    }

    pub fn delete(self: LocalDisk, io: std.Io, key: []const u8) !void {
        try validateStorageKey(key);
        const full = try std.fs.path.join(self.allocator, &.{ self.root_dir, key });
        defer self.allocator.free(full);
        std.Io.Dir.cwd().deleteFile(io, full) catch {};
    }

    pub fn temporaryUrl(self: LocalDisk, allocator: std.mem.Allocator, key: []const u8, expires_at_sec: i64) ![]u8 {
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
        const canonical_uri = try std.fmt.allocPrint(allocator, "/{s}/{s}", .{ self.bucket, key });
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
        const canonical_uri = try std.fmt.allocPrint(allocator, "/{s}/{s}", .{ self.bucket, key });
        defer allocator.free(canonical_uri);

        const scope = try std.fmt.allocPrint(allocator, "{s}/{s}/s3/aws4_request", .{ date_stamp, self.region });
        defer allocator.free(scope);

        const query = try std.fmt.allocPrint(
            allocator,
            "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}%2F{s}%2F{s}%2Fs3%2Faws4_request&X-Amz-Date={s}&X-Amz-Expires={d}&X-Amz-SignedHeaders=host",
            .{ self.access_key, date_stamp, self.region, amz_date, expires_sec },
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

test "storage path hardening, signed temporary URLs, and AWS SigV4 signing" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidPath, validateStorageKey("../etc/passwd"));
    try std.testing.expectError(error.InvalidPath, validateStorageKey("a\\b.txt"));
    try validateStorageKey("avatars/user-1.png");

    const disk = LocalDisk{ .allocator = allocator, .root_dir = "/tmp/lyn-test", .signing_secret = "sec123" };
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
