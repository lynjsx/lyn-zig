//! Microservices `--split` Mode & Zero-Dependency RPC Mesh (`Mesh`, `ServiceAuth`, `SplitPlan`).
//! Supports `//lyn:service <name>`, HMAC-SHA256 signed short-lived service JWT/tokens,
//! multi-replica round-robin load balancing & failover, `X-Lyn-Hops` HTTP 508 loop protection,
//! `LYN_SERVICE` + `LYN_SPLIT_SERVICES` boot wiring, and `lynz split:plan` topology output.
const std = @import("std");
const auth = @import("../auth/auth.zig");
const security = @import("../http/security.zig");
const sync_mod = @import("../core/sync.zig");

pub const MAX_HOPS: u8 = 8;

/// Service-to-service tokens (H-18). A token is bound to one request: it signs the HTTP method, the path and a
/// SHA-256 of the body, carries a random `jti` that a `ReplayCache` accepts once, and lives at most
/// `max_ttl_sec`. The key must be at least 32 bytes.
pub const ServiceAuth = struct {
    pub const max_ttl_sec: i64 = 300;
    const context = "lyn.service.mesh.v2";

    fn validField(s: []const u8) bool {
        if (s.len == 0 or s.len > 256) return false;
        for (s) |c| if (c == ':' or c < 0x21 or c == 0x7f) return false;
        return true;
    }

    fn requestHash(method: []const u8, path: []const u8, body: []const u8) [64]u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        var body_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body, &body_hash, .{});
        h.update(method);
        h.update("\n");
        h.update(path);
        h.update("\n");
        h.update(&body_hash);
        var out: [32]u8 = undefined;
        h.final(&out);
        return std.fmt.bytesToHex(out, .lower);
    }

    /// Signs `svc2:<service>:<user_id>:<exp>:<jti>:<request hash>`.
    pub fn issue(
        allocator: std.mem.Allocator,
        io: std.Io,
        secret: []const u8,
        service_name: []const u8,
        user_id: []const u8,
        method: []const u8,
        path: []const u8,
        body: []const u8,
        ttl_sec: i64,
        now_sec: i64,
    ) ![]u8 {
        try security.requireSecret(secret);
        if (!validField(service_name) or !validField(user_id)) return error.InvalidClaim;
        if (ttl_sec <= 0 or ttl_sec > max_ttl_sec) return error.InvalidTtl;
        var jti_raw: [16]u8 = undefined;
        try io.randomSecure(&jti_raw);
        const jti = std.fmt.bytesToHex(jti_raw, .lower);
        const rh = requestHash(method, path, body);
        const payload = try std.fmt.allocPrint(allocator, "svc2:{s}:{s}:{d}:{s}:{s}", .{
            service_name, user_id, now_sec + ttl_sec, jti, rh,
        });
        defer allocator.free(payload);
        return auth.signHmac(allocator, secret, context, payload);
    }

    pub const Claims = struct {
        service: []const u8,
        user_id: []const u8,
        exp: i64,
        jti: []const u8,
    };

    /// Verifies the signature, expiry, request binding and (when `replay` is given) that the `jti` is new.
    pub fn verify(
        secret: []const u8,
        token: []const u8,
        method: []const u8,
        path: []const u8,
        body: []const u8,
        now_sec: i64,
        replay: ?*ReplayCache,
    ) ?Claims {
        security.requireSecret(secret) catch return null;
        const payload = auth.verifyHmac(secret, context, token) orelse return null;
        var it = std.mem.splitScalar(u8, payload, ':');
        const tag = it.next() orelse return null;
        if (!std.mem.eql(u8, tag, "svc2")) return null;
        const svc = it.next() orelse return null;
        const uid = it.next() orelse return null;
        const exp_s = it.next() orelse return null;
        const jti = it.next() orelse return null;
        const rh = it.next() orelse return null;
        if (it.next() != null) return null;
        const exp = std.fmt.parseInt(i64, exp_s, 10) catch return null;
        if (now_sec > exp or exp - now_sec > max_ttl_sec) return null;
        const want = requestHash(method, path, body);
        if (!security.constantTimeEql(rh, &want)) return null;
        if (replay) |rc| {
            if (!rc.accept(jti, exp, now_sec)) return null;
        }
        return .{ .service = svc, .user_id = uid, .exp = exp, .jti = jti };
    }
};

/// Remembers token ids until they expire, so a captured mesh token can't be replayed. Bounded: when full it
/// refuses new tokens rather than forgetting live ones.
pub const ReplayCache = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    seen: std.StringHashMapUnmanaged(i64) = .empty,
    max_entries: usize = 100_000,

    pub fn init(allocator: std.mem.Allocator) ReplayCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ReplayCache) void {
        var it = self.seen.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.seen.deinit(self.allocator);
    }

    fn pruneLocked(self: *ReplayCache, now_sec: i64) void {
        var it = self.seen.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* < now_sec) {
                const k = e.key_ptr.*;
                self.seen.removeByPtr(e.key_ptr);
                self.allocator.free(k);
            }
        }
        if (self.seen.capacity() > 0) self.seen.rehash(std.hash_map.StringContext{}); // drop the tombstones
    }

    /// True the first time `jti` is seen (and remembered until `exp`); false for a replay or when full.
    pub fn accept(self: *ReplayCache, jti: []const u8, exp: i64, now_sec: i64) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.seen.contains(jti)) return false;
        if (self.seen.count() >= self.max_entries) {
            self.pruneLocked(now_sec);
            if (self.seen.count() >= self.max_entries) return false;
        }
        const k = self.allocator.dupe(u8, jti) catch return false;
        self.seen.put(self.allocator, k, exp) catch {
            self.allocator.free(k);
            return false;
        };
        return true;
    }
};

pub const ServiceEndpoint = struct {
    name: []u8,
    urls: std.ArrayList([]u8) = .empty,
    rr_index: usize = 0,

    pub fn deinit(self: *ServiceEndpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.urls.items) |u| allocator.free(u);
        self.urls.deinit(allocator);
    }

    pub fn nextUrl(self: *ServiceEndpoint) ?[]const u8 {
        if (self.urls.items.len == 0) return null;
        const url = self.urls.items[self.rr_index % self.urls.items.len];
        self.rr_index +%= 1;
        return url;
    }
};

pub const Mesh = struct {
    allocator: std.mem.Allocator,
    self_service: ?[]u8 = null,
    internal_key: []u8,
    services: std.StringArrayHashMapUnmanaged(ServiceEndpoint) = .empty,

    /// `internal_key` (INTERNAL_SERVICE_KEY) must be at least 32 bytes.
    pub fn init(allocator: std.mem.Allocator, internal_key: []const u8) !Mesh {
        try security.requireSecret(internal_key);
        return .{
            .allocator = allocator,
            .internal_key = try allocator.dupe(u8, internal_key),
        };
    }

    pub fn deinit(self: *Mesh) void {
        if (self.self_service) |s| self.allocator.free(s);
        self.allocator.free(self.internal_key);
        var it = self.services.iterator();
        while (it.next()) |e| e.value_ptr.deinit(self.allocator);
        self.services.deinit(self.allocator);
    }

    pub fn setSelf(self: *Mesh, name: []const u8) !void {
        if (self.self_service) |old| self.allocator.free(old);
        self.self_service = try self.allocator.dupe(u8, name);
    }

    pub fn registerService(self: *Mesh, name: []const u8, urls: []const []const u8) !void {
        if (self.services.fetchSwapRemove(name)) |old| {
            var v = old.value;
            v.deinit(self.allocator);
        }
        const ncopy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(ncopy);
        var ep = ServiceEndpoint{ .name = ncopy };
        errdefer ep.deinit(self.allocator);
        for (urls) |u| {
            try ep.urls.append(self.allocator, try self.allocator.dupe(u8, u));
        }
        try self.services.put(self.allocator, ncopy, ep);
    }

    /// Parses `LYN_SPLIT_SERVICES` format: `billing=http://127.0.0.1:8081,http://127.0.0.1:8082;search=http://127.0.0.1:8083`.
    pub fn loadFromSplitSpec(self: *Mesh, spec: []const u8) !void {
        var groups = std.mem.tokenizeScalar(u8, spec, ';');
        while (groups.next()) |grp| {
            const eq = std.mem.indexOfScalar(u8, grp, '=') orelse continue;
            const svc_name = std.mem.trim(u8, grp[0..eq], " \t");
            const urls_str = std.mem.trim(u8, grp[eq + 1 ..], " \t");
            if (svc_name.len == 0 or urls_str.len == 0) continue;

            var url_list: std.ArrayList([]const u8) = .empty;
            defer url_list.deinit(self.allocator);
            var uit = std.mem.tokenizeScalar(u8, urls_str, ',');
            while (uit.next()) |u| {
                const clean = std.mem.trim(u8, u, " \t");
                if (clean.len > 0) try url_list.append(self.allocator, clean);
            }
            try self.registerService(svc_name, url_list.items);
        }
    }

    pub fn nextReplicaUrl(self: *Mesh, service_name: []const u8) ?[]const u8 {
        if (self.self_service) |self_nm| {
            if (std.mem.eql(u8, self_nm, service_name)) return null; // execute locally
        }
        const ep = self.services.getPtr(service_name) orelse return null;
        return ep.nextUrl();
    }

    /// Checks `X-Lyn-Hops` header against MAX_HOPS (returns error.LoopDetected -> HTTP 508; also for a value that
    /// isn't a number from 0 to 255).
    pub fn checkHopCount(hops_header: ?[]const u8) !u8 {
        const raw = hops_header orelse return 1;
        // A count that can't be read is a loop too: treating 999 (or junk) as the first hop let a call go round forever
        const current = std.fmt.parseInt(u8, raw, 10) catch return error.LoopDetected;
        if (current >= MAX_HOPS) return error.LoopDetected;
        return current + 1;
    }

    /// Builds a production `lynz split:plan` topology string (worker commands + `LYN_SPLIT_SERVICES`).
    pub fn generateSplitPlan(
        allocator: std.mem.Allocator,
        service_names: []const []const u8,
        base_port: u16,
        replicas: u16,
    ) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var env_spec: std.ArrayList(u8) = .empty;
        defer env_spec.deinit(allocator);

        var port: u16 = base_port + 1;
        for (service_names, 0..) |svc, sidx| {
            if (sidx > 0) try env_spec.append(allocator, ';');
            try env_spec.appendSlice(allocator, svc);
            try env_spec.append(allocator, '=');

            var r: u16 = 0;
            while (r < @max(replicas, 1)) : (r += 1) {
                if (r > 0) try env_spec.append(allocator, ',');
                const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{port});
                defer allocator.free(url);
                try env_spec.appendSlice(allocator, url);

                const cmd = try std.fmt.allocPrint(
                    allocator,
                    "LYN_SERVICE={s} INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --service {s} --port {d}\n",
                    .{ svc, svc, port },
                );
                defer allocator.free(cmd);
                try out.appendSlice(allocator, cmd);
                port += 1;
            }
        }

        const primary = try std.fmt.allocPrint(
            allocator,
            "\n# Primary gateway:\nLYN_SPLIT_SERVICES=\"{s}\" INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --port {d}\n",
            .{ env_spec.items, base_port },
        );
        defer allocator.free(primary);
        try out.appendSlice(allocator, primary);
        return out.toOwnedSlice(allocator);
    }
};

test "service mesh round-robin, hop loop guard, HMAC auth, and split plan" {
    const allocator = std.testing.allocator;
    const key = "mesh-secret-0123456789abcdef0123456789";
    const tok = try ServiceAuth.issue(allocator, std.testing.io, key, "billing", "user-7", "POST", "/_lyn/rpc", "{}", 60, 1000);
    defer allocator.free(tok);
    const claims = ServiceAuth.verify(key, tok, "POST", "/_lyn/rpc", "{}", 1010, null).?;
    try std.testing.expectEqualStrings("billing", claims.service);
    try std.testing.expectEqualStrings("user-7", claims.user_id);
    try std.testing.expect(ServiceAuth.verify(key, tok, "POST", "/_lyn/rpc", "{}", 1090, null) == null);

    try std.testing.expectError(error.LoopDetected, Mesh.checkHopCount("8"));
    try std.testing.expectEqual(@as(u8, 3), try Mesh.checkHopCount("2"));
    // A count that can't be read is not a fresh request (H-38)
    for ([_][]const u8{ "999", "-1", "x", "" }) |bad| try std.testing.expectError(error.LoopDetected, Mesh.checkHopCount(bad));

    var mesh = try Mesh.init(allocator, key);
    defer mesh.deinit();
    try mesh.loadFromSplitSpec("billing=http://127.0.0.1:8081,http://127.0.0.1:8082");
    try std.testing.expectEqualStrings("http://127.0.0.1:8081", mesh.nextReplicaUrl("billing").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8082", mesh.nextReplicaUrl("billing").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8081", mesh.nextReplicaUrl("billing").?);

    const plan = try Mesh.generateSplitPlan(allocator, &.{ "billing", "search" }, 8080, 2);
    defer allocator.free(plan);
    try std.testing.expect(std.mem.indexOf(u8, plan, "LYN_SPLIT_SERVICES=\"billing=http://127.0.0.1:8081,http://127.0.0.1:8082;search=http://127.0.0.1:8083,http://127.0.0.1:8084\"") != null);
}

test "mesh tokens: key length, request binding, single use (H-18)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.WeakSecret, Mesh.init(allocator, "mesh-secret"));
    try std.testing.expectError(error.WeakSecret, ServiceAuth.issue(allocator, io, "mesh-secret", "a", "u", "GET", "/", "", 60, 0));

    const key = "mesh-secret-0123456789abcdef0123456789";
    try std.testing.expectError(error.InvalidClaim, ServiceAuth.issue(allocator, io, key, "a:b", "u", "GET", "/", "", 60, 0));
    try std.testing.expectError(error.InvalidTtl, ServiceAuth.issue(allocator, io, key, "a", "u", "GET", "/", "", 86400, 0));

    const tok = try ServiceAuth.issue(allocator, io, key, "billing", "u1", "POST", "/charge", "{\"amount\":5}", 60, 1000);
    defer allocator.free(tok);
    // Bound to method, path and body
    try std.testing.expect(ServiceAuth.verify(key, tok, "POST", "/charge", "{\"amount\":500}", 1001, null) == null);
    try std.testing.expect(ServiceAuth.verify(key, tok, "POST", "/refund", "{\"amount\":5}", 1001, null) == null);
    try std.testing.expect(ServiceAuth.verify(key, tok, "GET", "/charge", "{\"amount\":5}", 1001, null) == null);
    // Single use
    var cache = ReplayCache.init(allocator);
    defer cache.deinit();
    try std.testing.expect(ServiceAuth.verify(key, tok, "POST", "/charge", "{\"amount\":5}", 1001, &cache) != null);
    try std.testing.expect(ServiceAuth.verify(key, tok, "POST", "/charge", "{\"amount\":5}", 1002, &cache) == null);
}
