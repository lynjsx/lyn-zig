//! Microservices `--split` Mode & Zero-Dependency RPC Mesh (`Mesh`, `ServiceAuth`, `SplitPlan`).
//! Supports `//lyn:service <name>`, HMAC-SHA256 signed short-lived service JWT/tokens,
//! multi-replica round-robin load balancing & failover, `X-Lyn-Hops` HTTP 508 loop protection,
//! `LYN_SERVICE` + `LYN_SPLIT_SERVICES` boot wiring, and `lynz split:plan` topology output.
const std = @import("std");
const auth = @import("../auth/auth.zig");

pub const MAX_HOPS: u8 = 8;

pub const ServiceAuth = struct {
    /// Signs a short-lived service-to-service token (`svc:<service>:<user_id>:<exp>.<sig>`).
    pub fn issue(
        allocator: std.mem.Allocator,
        secret: []const u8,
        service_name: []const u8,
        user_id: []const u8,
        ttl_sec: i64,
        now_sec: i64,
    ) ![]u8 {
        const payload = try std.fmt.allocPrint(allocator, "svc:{s}:{s}:{d}", .{
            service_name, user_id, now_sec + ttl_sec,
        });
        defer allocator.free(payload);
        return auth.signHmac(allocator, secret, "lyn.service.mesh.v1", payload);
    }

    pub const Claims = struct {
        service: []const u8,
        user_id: []const u8,
        exp: i64,
    };

    pub fn verify(secret: []const u8, token: []const u8, now_sec: i64) ?Claims {
        const payload = auth.verifyHmac(secret, "lyn.service.mesh.v1", token) orelse return null;
        var it = std.mem.splitScalar(u8, payload, ':');
        const tag = it.next() orelse return null;
        if (!std.mem.eql(u8, tag, "svc")) return null;
        const svc = it.next() orelse return null;
        const uid = it.next() orelse return null;
        const exp_s = it.next() orelse return null;
        const exp = std.fmt.parseInt(i64, exp_s, 10) catch return null;
        if (now_sec > exp) return null;
        return .{ .service = svc, .user_id = uid, .exp = exp };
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

    pub fn init(allocator: std.mem.Allocator, internal_key: []const u8) !Mesh {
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

    /// Checks `X-Lyn-Hops` header against MAX_HOPS (returns error.LoopDetected -> HTTP 508).
    pub fn checkHopCount(hops_header: ?[]const u8) !u8 {
        const raw = hops_header orelse return 1;
        const current = std.fmt.parseInt(u8, raw, 10) catch return 1;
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
    const tok = try ServiceAuth.issue(allocator, "mesh-secret", "billing", "user-7", 60, 1000);
    defer allocator.free(tok);
    const claims = ServiceAuth.verify("mesh-secret", tok, 1010).?;
    try std.testing.expectEqualStrings("billing", claims.service);
    try std.testing.expectEqualStrings("user-7", claims.user_id);
    try std.testing.expect(ServiceAuth.verify("mesh-secret", tok, 1090) == null);

    try std.testing.expectError(error.LoopDetected, Mesh.checkHopCount("8"));
    try std.testing.expectEqual(@as(u8, 3), try Mesh.checkHopCount("2"));

    var mesh = try Mesh.init(allocator, "mesh-secret");
    defer mesh.deinit();
    try mesh.loadFromSplitSpec("billing=http://127.0.0.1:8081,http://127.0.0.1:8082");
    try std.testing.expectEqualStrings("http://127.0.0.1:8081", mesh.nextReplicaUrl("billing").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8082", mesh.nextReplicaUrl("billing").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8081", mesh.nextReplicaUrl("billing").?);

    const plan = try Mesh.generateSplitPlan(allocator, &.{ "billing", "search" }, 8080, 2);
    defer allocator.free(plan);
    try std.testing.expect(std.mem.indexOf(u8, plan, "LYN_SPLIT_SERVICES=\"billing=http://127.0.0.1:8081,http://127.0.0.1:8082;search=http://127.0.0.1:8083,http://127.0.0.1:8084\"") != null);
}
