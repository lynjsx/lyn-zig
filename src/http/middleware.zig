//! HTTP Middleware pipeline, SecurityHeaders, CORS, RateLimiter, and CSRF/Same-Origin guards.
const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const sync_mod = @import("../core/sync.zig");

pub const NextFn = *const fn (ctx: ?*anyopaque, req: *Request) anyerror!Response;
pub const MiddlewareFn = *const fn (mw_ctx: ?*anyopaque, req: *Request, next: NextFn, next_ctx: ?*anyopaque) anyerror!Response;

pub const MiddlewareEntry = struct {
    name: []const u8,
    func: MiddlewareFn,
    ctx: ?*anyopaque = null,
};

pub const Pipeline = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(MiddlewareEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Pipeline {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Pipeline) void {
        self.entries.deinit(self.allocator);
    }

    pub fn use(self: *Pipeline, name: []const u8, func: MiddlewareFn, ctx: ?*anyopaque) !void {
        try self.entries.append(self.allocator, .{ .name = name, .func = func, .ctx = ctx });
    }

    const ChainCtx = struct {
        entries: []const MiddlewareEntry,
        index: usize,
        final_fn: NextFn,
        final_ctx: ?*anyopaque,
    };

    fn step(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const c: *const ChainCtx = @ptrCast(@alignCast(raw_ctx.?));
        if (c.index >= c.entries.len) {
            return c.final_fn(c.final_ctx, req);
        }
        const entry = c.entries[c.index];
        var next_c: ChainCtx = .{
            .entries = c.entries,
            .index = c.index + 1,
            .final_fn = c.final_fn,
            .final_ctx = c.final_ctx,
        };
        return entry.func(entry.ctx, req, step, &next_c);
    }

    pub fn run(self: *const Pipeline, req: *Request, final_fn: NextFn, final_ctx: ?*anyopaque) anyerror!Response {
        var root_c: ChainCtx = .{
            .entries = self.entries.items,
            .index = 0,
            .final_fn = final_fn,
            .final_ctx = final_ctx,
        };
        return step(&root_c, req);
    }
};

pub const SecurityHeaders = struct {
    frame_options: []const u8 = "SAMEORIGIN",
    referrer_policy: []const u8 = "strict-origin-when-cross-origin",
    content_security_policy: ?[]const u8 = null,
    hsts_max_age: ?u64 = null,

    pub fn handle(mw_ctx: ?*anyopaque, req: *Request, next: NextFn, next_ctx: ?*anyopaque) anyerror!Response {
        const cfg: *const SecurityHeaders = if (mw_ctx) |p| @ptrCast(@alignCast(p)) else &SecurityHeaders{};
        var res = try next(next_ctx, req);
        errdefer res.deinit();
        if (res.getHeader("X-Content-Type-Options") == null) {
            try res.setHeader("X-Content-Type-Options", "nosniff");
        }
        if (res.getHeader("X-Frame-Options") == null) {
            try res.setHeader("X-Frame-Options", cfg.frame_options);
        }
        if (res.getHeader("Referrer-Policy") == null) {
            try res.setHeader("Referrer-Policy", cfg.referrer_policy);
        }
        if (cfg.content_security_policy) |csp| {
            if (res.getHeader("Content-Security-Policy") == null) {
                try res.setHeader("Content-Security-Policy", csp);
            }
        }
        if (cfg.hsts_max_age) |age| {
            var buf: [64]u8 = undefined;
            const val = std.fmt.bufPrint(&buf, "max-age={d}; includeSubDomains", .{age}) catch unreachable;
            try res.setHeader("Strict-Transport-Security", val);
        }
        return res;
    }
};

pub const Cors = struct {
    allowed_origins: []const []const u8 = &.{"*"},
    allowed_methods: []const u8 = "GET, POST, PUT, PATCH, DELETE, OPTIONS",
    allowed_headers: []const u8 = "Content-Type, Authorization, X-Lyn-Rpc, X-CSRF-Token",
    allow_credentials: bool = false,
    max_age: u32 = 86400,

    pub fn isOriginAllowed(self: *const Cors, origin: []const u8) bool {
        for (self.allowed_origins) |o| {
            if (std.mem.eql(u8, o, "*") or std.ascii.eqlIgnoreCase(o, origin)) return true;
        }
        return false;
    }

    pub fn handle(mw_ctx: ?*anyopaque, req: *Request, next: NextFn, next_ctx: ?*anyopaque) anyerror!Response {
        const cfg: *const Cors = if (mw_ctx) |p| @ptrCast(@alignCast(p)) else &Cors{};
        const origin = req.header("origin");

        if (std.ascii.eqlIgnoreCase(req.method, "OPTIONS") and origin != null) {
            var res = Response.noContent(req.allocator);
            errdefer res.deinit();
            if (cfg.isOriginAllowed(origin.?)) {
                try res.setHeader("Access-Control-Allow-Origin", if (cfg.allow_credentials) origin.? else "*");
                try res.setHeader("Access-Control-Allow-Methods", cfg.allowed_methods);
                try res.setHeader("Access-Control-Allow-Headers", cfg.allowed_headers);
                if (cfg.allow_credentials) try res.setHeader("Access-Control-Allow-Credentials", "true");
                var buf: [32]u8 = undefined;
                const age_s = std.fmt.bufPrint(&buf, "{d}", .{cfg.max_age}) catch "86400";
                try res.setHeader("Access-Control-Max-Age", age_s);
            }
            return res;
        }

        var res = try next(next_ctx, req);
        errdefer res.deinit();
        if (origin) |o| {
            if (cfg.isOriginAllowed(o)) {
                try res.setHeader("Access-Control-Allow-Origin", if (cfg.allow_credentials) o else "*");
                try res.setHeader("Vary", "Origin");
                if (cfg.allow_credentials) try res.setHeader("Access-Control-Allow-Credentials", "true");
            }
        }
        return res;
    }
};

/// Same-origin / CSRF verifier used by RPC, unsafe endpoints, Studio, and Admin API.
pub fn verifySameOrigin(req: *const Request, trusted_origins: []const []const u8) bool {
    if (req.header("sec-fetch-site")) |sfs| {
        if (std.ascii.eqlIgnoreCase(sfs, "cross-site")) {
            // Check trusted origins if Origin header is present
            if (req.header("origin")) |origin| {
                for (trusted_origins) |t| {
                    if (std.mem.eql(u8, t, "*") or std.ascii.eqlIgnoreCase(t, origin)) return true;
                }
            }
            return false;
        }
    }

    if (req.header("origin")) |origin| {
        if (origin.len == 0 or std.mem.eql(u8, origin, "null")) return false;
        for (trusted_origins) |t| {
            if (std.mem.eql(u8, t, "*") or std.ascii.eqlIgnoreCase(t, origin)) return true;
        }
        const host = req.host();
        // Extract host[:port] from origin "http(s)://host[:port]"
        const scheme_end = std.mem.indexOf(u8, origin, "://") orelse return false;
        const after_scheme = origin[scheme_end + 3 ..];
        const origin_host = if (std.mem.indexOfScalar(u8, after_scheme, '/')) |s| after_scheme[0..s] else after_scheme;
        return std.ascii.eqlIgnoreCase(origin_host, host);
    }

    return true;
}

pub const RateLimitBucket = struct {
    count: u32,
    reset_at_sec: i64,
};

pub const RateLimiter = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    buckets: std.StringHashMapUnmanaged(RateLimitBucket) = .empty,

    pub fn init(allocator: std.mem.Allocator) RateLimiter {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *RateLimiter) void {
        var it = self.buckets.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
        }
        self.buckets.deinit(self.allocator);
    }

    pub const CheckResult = struct {
        allowed: bool,
        remaining: u32,
        retry_after_sec: i64,
    };

    pub fn hit(self: *RateLimiter, key: []const u8, max_requests: u32, decay_seconds: i64, now_sec: i64) !CheckResult {
        if (max_requests == 0) return .{ .allowed = true, .remaining = 0, .retry_after_sec = 0 };
        self.mu.lock();
        defer self.mu.unlock();

        if (self.buckets.getPtr(key)) |bucket| {
            if (now_sec >= bucket.reset_at_sec) {
                bucket.count = 1;
                bucket.reset_at_sec = now_sec + decay_seconds;
                return .{ .allowed = true, .remaining = max_requests - 1, .retry_after_sec = 0 };
            }
            if (bucket.count >= max_requests) {
                return .{
                    .allowed = false,
                    .remaining = 0,
                    .retry_after_sec = @max(1, bucket.reset_at_sec - now_sec),
                };
            }
            bucket.count += 1;
            return .{ .allowed = true, .remaining = max_requests - bucket.count, .retry_after_sec = 0 };
        }

        const kcopy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(kcopy);
        try self.buckets.put(self.allocator, kcopy, .{
            .count = 1,
            .reset_at_sec = now_sec + decay_seconds,
        });
        return .{ .allowed = true, .remaining = max_requests - 1, .retry_after_sec = 0 };
    }

    pub fn reset(self: *RateLimiter) void {
        self.mu.lock();
        defer self.mu.unlock();
        var it = self.buckets.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
        }
        self.buckets.clearRetainingCapacity();
    }
};

fn okEndpoint(_: ?*anyopaque, req: *Request) anyerror!Response {
    return Response.text(req.allocator, 200, "hello");
}

test "middleware pipeline, security headers, cors, same-origin, and rate limiter" {
    const allocator = std.testing.allocator;
    var pipe = Pipeline.init(allocator);
    defer pipe.deinit();

    var sec: SecurityHeaders = .{};
    var cors: Cors = .{ .allowed_origins = &.{"https://app.example.com"} };
    try pipe.use("SecurityHeaders", SecurityHeaders.handle, &sec);
    try pipe.use("Cors", Cors.handle, &cors);

    var req = try Request.init(allocator, "GET", "/");
    defer req.deinit();
    try req.addHeader("Host", "127.0.0.1:8080");
    try req.addHeader("Origin", "https://app.example.com");

    var res = try pipe.run(&req, okEndpoint, null);
    defer res.deinit();
    try std.testing.expectEqualStrings("nosniff", res.getHeader("X-Content-Type-Options").?);
    try std.testing.expectEqualStrings("*", res.getHeader("Access-Control-Allow-Origin").?);

    try std.testing.expect(!verifySameOrigin(&req, &.{}));
    try std.testing.expect(verifySameOrigin(&req, &.{"https://app.example.com"}));

    var rl = RateLimiter.init(allocator);
    defer rl.deinit();
    try std.testing.expect((try rl.hit("ip:1", 2, 60, 1000)).allowed);
    try std.testing.expect((try rl.hit("ip:1", 2, 60, 1005)).allowed);
    try std.testing.expect(!(try rl.hit("ip:1", 2, 60, 1010)).allowed);
    try std.testing.expect((try rl.hit("ip:1", 2, 60, 1061)).allowed);
}
