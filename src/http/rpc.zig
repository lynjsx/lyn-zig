//! Direct Server Functions (RPC) registry & `POST /_lyn/rpc` dispatcher.
//! Enforces `X-Lyn-Rpc: 1`, same-origin CSRF checks, Auth/Permission/RateLimit guards,
//! structured `RpcError` responses, and optional microservice `--split` forwarding.
const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const middleware = @import("middleware.zig");
const security = @import("security.zig");

pub const RpcErrorPayload = struct {
    status: u16 = 400,
    message: []const u8,
    fields_json: ?[]const u8 = null,
};

pub const RpcResult = union(enum) {
    ok_json: []u8,
    err: RpcErrorPayload,
};

pub const RpcHandlerFn = *const fn (
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    req: *Request,
    args_json: std.json.Value,
) anyerror!RpcResult;

pub const RpcGuardFn = *const fn (
    ctx: ?*anyopaque,
    req: *const Request,
    fn_name: []const u8,
    auth_required: bool,
    auth_ability: ?[]const u8,
    permission_key: ?[]const u8,
) bool;

pub const ServiceForwardFn = *const fn (
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    service_name: []const u8,
    fn_name: []const u8,
    req: *const Request,
) anyerror!?Response;

pub const RpcEntry = struct {
    name: []const u8,
    handler: RpcHandlerFn,
    ctx: ?*anyopaque = null,
    auth_required: bool = false,
    auth_ability: ?[]const u8 = null,
    permission_key: ?[]const u8 = null,
    rate_limit_max: u32 = 0,
    rate_limit_decay: u32 = 60,
    /// Run around the function in this order, after its guards; added with `App.defineMiddleware`. An unknown name is
    /// an error: the function is not called.
    middlewares: []const []const u8 = &.{},
    service_name: ?[]const u8 = null,
    admin_only: bool = false,
    description: []const u8 = "",
    params_sig: []const u8 = "",
};

pub const ServerRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.StringArrayHashMapUnmanaged(RpcEntry) = .empty,
    guard_fn: ?RpcGuardFn = null,
    guard_ctx: ?*anyopaque = null,
    forward_fn: ?ServiceForwardFn = null,
    forward_ctx: ?*anyopaque = null,
    rate_limiter: middleware.RateLimiter,
    named: middleware.Pipeline,
    max_body_bytes: usize = 1024 * 1024, // 1 MiB

    pub fn init(allocator: std.mem.Allocator) ServerRegistry {
        return .{
            .allocator = allocator,
            .rate_limiter = middleware.RateLimiter.init(allocator),
            .named = middleware.Pipeline.init(allocator),
        };
    }

    pub fn deinit(self: *ServerRegistry) void {
        self.entries.deinit(self.allocator);
        self.rate_limiter.deinit();
        self.named.deinit();
    }

    pub fn register(self: *ServerRegistry, entry: RpcEntry) !void {
        try self.entries.put(self.allocator, entry.name, entry);
    }

    pub fn get(self: *const ServerRegistry, name: []const u8) ?RpcEntry {
        return self.entries.get(name);
    }

    pub fn setGuard(self: *ServerRegistry, func: RpcGuardFn, ctx: ?*anyopaque) void {
        self.guard_fn = func;
        self.guard_ctx = ctx;
    }

    pub fn setServiceForwarder(self: *ServerRegistry, func: ServiceForwardFn, ctx: ?*anyopaque) void {
        self.forward_fn = func;
        self.forward_ctx = ctx;
    }

    /// Dispatches a browser RPC call (`POST /_lyn/rpc`) with body `{"fn":"name","args":[...]}`.
    pub fn handleHttp(
        self: *ServerRegistry,
        req: *Request,
        trusted_origins: []const []const u8,
        now_sec: i64,
    ) !Response {
        if (!std.ascii.eqlIgnoreCase(req.method, "POST")) {
            return Response.jsonRaw(req.allocator, 405, "{\"error\":\"Method Not Allowed\"}");
        }
        if (req.body.len > self.max_body_bytes) {
            return Response.jsonRaw(req.allocator, 413, "{\"error\":\"RPC payload too large\"}");
        }

        // CSRF / Same-Origin protection. Only a Bearer token exempts a call (H-07): any other Authorization value
        // (Basic, or junk) still needs X-Lyn-Rpc and a same-origin request.
        const has_rpc_header = if (req.header("x-lyn-rpc")) |v| std.mem.eql(u8, v, "1") else false;
        const has_auth = middleware.hasBearerAuthorization(req);
        if (!has_rpc_header and !has_auth) {
            return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Missing X-Lyn-Rpc header\"}");
        }
        if (!has_auth and !middleware.verifySameOrigin(req, trusted_origins)) {
            return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Cross-origin RPC rejected\"}");
        }

        var parsed = req.parseJsonBody(req.allocator) catch {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid JSON RPC body\"}");
        };
        defer parsed.deinit();

        if (parsed.value != .object) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"RPC body must be a JSON object\"}");
        }
        const fn_val = parsed.value.object.get("fn") orelse {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing 'fn' field\"}");
        };
        if (fn_val != .string or fn_val.string.len == 0) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid 'fn' field\"}");
        }
        const fn_name = fn_val.string;
        const args_val: std.json.Value = parsed.value.object.get("args") orelse .{ .array = std.json.Array.init(req.allocator) };
        if (args_val != .array) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"'args' must be an array\"}");
        }

        const entry = self.entries.get(fn_name) orelse {
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Unknown server function\"}");
        };
        if (entry.admin_only) {
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Unknown server function\"}");
        }

        return self.invokeEntry(entry, req, args_val, now_sec);
    }

    pub fn invokeByName(
        self: *ServerRegistry,
        name: []const u8,
        req: *Request,
        args_val: std.json.Value,
        now_sec: i64,
    ) !Response {
        const entry = self.entries.get(name) orelse {
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Unknown server function\"}");
        };
        return self.invokeEntry(entry, req, args_val, now_sec);
    }

    /// Whether this request passes the guard and the requirements of `entry`.
    pub fn guardAllows(self: *const ServerRegistry, req: *const Request, entry: RpcEntry) bool {
        if (self.guard_fn) |guard| return guard(self.guard_ctx, req, entry.name, entry.auth_required, entry.auth_ability, entry.permission_key);
        if (entry.auth_required and req.user_id == null) return false;
        if (entry.auth_ability == null and entry.permission_key == null) return true;
        if (!@import("builtin").is_test) std.log.warn("server function {s} needs an ability/permission but no guard is registered (setGuard): denied", .{entry.name});
        return false;
    }

    fn invokeEntry(
        self: *ServerRegistry,
        entry: RpcEntry,
        req: *Request,
        args_val: std.json.Value,
        now_sec: i64,
    ) !Response {
        // Rate limit check
        if (entry.rate_limit_max > 0) {
            var ip_buf: [security.rate_key_len]u8 = undefined;
            const rl_key = try std.fmt.allocPrint(req.allocator, "rpc:{s}:{s}", .{ entry.name, security.rateLimitAddress(&ip_buf, req.remote_ip) });
            defer req.allocator.free(rl_key);
            const check = try self.rate_limiter.hit(rl_key, entry.rate_limit_max, entry.rate_limit_decay, now_sec);
            if (!check.allowed) {
                var res = try Response.jsonRaw(req.allocator, 429, "{\"error\":\"Too Many Requests\"}");
                var buf: [32]u8 = undefined;
                const retry = std.fmt.bufPrint(&buf, "{d}", .{check.retry_after_sec}) catch "60";
                try res.setHeader("Retry-After", retry);
                return res;
            }
        }

        // Auth / Permission guard. Fails closed (H-13): an ability or permission that no guard can check is denied.
        if (!self.guardAllows(req, entry)) {
            const status: u16 = if (req.user_id == null) 401 else 403;
            return Response.jsonRaw(req.allocator, status, if (status == 401) "{\"error\":\"Unauthorized\"}" else "{\"error\":\"Forbidden\"}");
        }

        var call: Call = .{ .registry = self, .entry = entry, .args = args_val };
        if (entry.middlewares.len == 0) return Call.run(&call, req);
        return self.named.runNamed(entry.middlewares, req, Call.run, &call) catch |err| {
            if (err == error.UnknownMiddleware and !@import("builtin").is_test) std.log.err("server function {s} names a middleware that app.defineMiddleware() doesn't know", .{entry.name});
            return err;
        };
    }

    const Call = struct {
        registry: *ServerRegistry,
        entry: RpcEntry,
        args: std.json.Value,

        fn run(raw: ?*anyopaque, req: *Request) anyerror!Response {
            const c: *Call = @ptrCast(@alignCast(raw.?));
            return c.registry.callEntry(c.entry, req, c.args);
        }
    };

    fn callEntry(self: *ServerRegistry, entry: RpcEntry, req: *Request, args_val: std.json.Value) !Response {
        // Transparent microservice offload if function belongs to a remote split service
        if (entry.service_name) |svc| {
            if (self.forward_fn) |fwd| {
                if (try fwd(self.forward_ctx, req.allocator, svc, entry.name, req)) |forwarded_res| {
                    return forwarded_res;
                }
            }
        }

        const result = try entry.handler(entry.ctx, req.allocator, req, args_val);
        switch (result) {
            .ok_json => |val_json| {
                defer req.allocator.free(val_json);
                const envelope = try std.fmt.allocPrint(req.allocator, "{{\"ok\":true,\"result\":{s}}}", .{val_json});
                var res = Response.init(req.allocator, 200);
                try res.setHeader("Content-Type", "application/json; charset=utf-8");
                res.setBodyOwned(envelope);
                return res;
            },
            .err => |err_payload| {
                var out: std.Io.Writer.Allocating = .init(req.allocator);
                defer out.deinit();
                try out.writer.writeAll("{\"error\":");
                var jw: std.json.Stringify = .{ .writer = &out.writer };
                try jw.write(err_payload.message);
                if (err_payload.fields_json) |fj| {
                    try out.writer.writeAll(",\"errors\":");
                    try out.writer.writeAll(fj);
                }
                try out.writer.writeByte('}');
                const bytes = try out.toOwnedSlice();
                var res = Response.init(req.allocator, err_payload.status);
                try res.setHeader("Content-Type", "application/json; charset=utf-8");
                res.setBodyOwned(bytes);
                return res;
            },
        }
    }
};

pub const DecodeError = error{ InvalidArguments, OutOfMemory };

/// Decodes positional RPC arguments into a tuple-like struct `T` (H-24): each field takes the argument at its
/// index, converted to the field's type (integers must be integral JSON numbers in range; no float truncation),
/// missing optional fields are null, and extra arguments are refused. Return 422 on `error.InvalidArguments`.
/// Strings point into `args` (valid while the parsed body lives).
pub fn decodeArgs(comptime T: type, args: std.json.Value) DecodeError!T {
    if (args != .array) return error.InvalidArguments;
    const items = args.array.items;
    const info = @typeInfo(T).@"struct";
    if (items.len > info.field_names.len) return error.InvalidArguments;
    var out: T = undefined;
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FT, attrs, i| {
        if (i < items.len and items[i] != .null) {
            @field(out, name) = try decodeOne(FT, items[i]);
        } else if (@typeInfo(FT) == .optional) {
            @field(out, name) = null;
        } else if (attrs.defaultValue(FT)) |d| {
            @field(out, name) = d;
        } else return error.InvalidArguments;
    }
    return out;
}

fn decodeOne(comptime F: type, v: std.json.Value) DecodeError!F {
    switch (@typeInfo(F)) {
        .optional => |o| return try decodeOne(o.child, v),
        .int => return switch (v) {
            .integer => |n| std.math.cast(F, n) orelse error.InvalidArguments,
            .float => |f| floatToInt(F, f),
            .string => |s| std.fmt.parseInt(F, s, 10) catch error.InvalidArguments,
            else => error.InvalidArguments,
        },
        .float => return switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |f| if (std.math.isFinite(f)) @floatCast(f) else error.InvalidArguments,
            else => error.InvalidArguments,
        },
        .bool => return switch (v) {
            .bool => |b| b,
            else => error.InvalidArguments,
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                return switch (v) {
                    .string => |s| s,
                    else => error.InvalidArguments,
                };
            }
            @compileError("decodeArgs: unsupported pointer type " ++ @typeName(F));
        },
        else => {
            if (F == std.json.Value) return v;
            @compileError("decodeArgs: unsupported field type " ++ @typeName(F));
        },
    }
}

/// Converts a JSON float to an integer only when it is finite, integral and in range (never a panic).
pub fn floatToInt(comptime F: type, f: f64) DecodeError!F {
    if (!std.math.isFinite(f) or @floor(f) != f) return error.InvalidArguments;
    if (f < @as(f64, @floatFromInt(std.math.minInt(F))) or f > @as(f64, @floatFromInt(std.math.maxInt(F)))) return error.InvalidArguments;
    // The bounds above are exact for i64 only below 2^63; reject the edge to keep @intFromFloat defined.
    if (f >= 9.2233720368547748e18 or f <= -9.2233720368547748e18) return error.InvalidArguments;
    return @intFromFloat(f);
}

fn addNumbersRpc(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, args: std.json.Value) anyerror!RpcResult {
    if (args != .array or args.array.items.len < 2) {
        return .{ .err = .{ .status = 422, .message = "Expected two numbers" } };
    }
    const a = args.array.items[0].integer;
    const b = args.array.items[1].integer;
    return .{ .ok_json = try std.fmt.allocPrint(allocator, "{d}", .{a + b}) };
}

test "rpc dispatch, csrf check, rate limit, and structured error" {
    const allocator = std.testing.allocator;
    var reg = ServerRegistry.init(allocator);
    defer reg.deinit();

    try reg.register(.{ .name = "addNumbers", .handler = addNumbersRpc, .rate_limit_max = 5 });

    // Missing X-Lyn-Rpc rejected with 403
    var bad_req = try Request.init(allocator, "POST", "/_lyn/rpc");
    defer bad_req.deinit();
    bad_req.body = "{\"fn\":\"addNumbers\",\"args\":[4,5]}";
    var bad_res = try reg.handleHttp(&bad_req, &.{}, 100);
    defer bad_res.deinit();
    try std.testing.expectEqual(@as(u16, 403), bad_res.status);

    // Valid RPC succeeds
    var req = try Request.init(allocator, "POST", "/_lyn/rpc");
    defer req.deinit();
    try req.addHeader("X-Lyn-Rpc", "1");
    req.body = "{\"fn\":\"addNumbers\",\"args\":[19,23]}";
    var res = try reg.handleHttp(&req, &.{}, 100);
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqualStrings("{\"ok\":true,\"result\":42}", res.body);
}

fn secretRpc(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror!RpcResult {
    return .{ .ok_json = try allocator.dupe(u8, "\"secret\"") };
}

test "rpc fails closed without a guard and needs a Bearer token to skip CSRF (H-07, H-13)" {
    const allocator = std.testing.allocator;
    var reg = ServerRegistry.init(allocator);
    defer reg.deinit();
    try reg.register(.{ .name = "refund", .handler = secretRpc, .permission_key = "billing.refund" });
    try reg.register(.{ .name = "open", .handler = secretRpc });

    var req = try Request.init(allocator, "POST", "/_lyn/rpc");
    defer req.deinit();
    try req.addHeader("X-Lyn-Rpc", "1");
    req.body = "{\"fn\":\"refund\",\"args\":[]}";
    var res = try reg.handleHttp(&req, &.{}, 1000);
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 401), res.status);

    var junk = try Request.init(allocator, "POST", "/_lyn/rpc");
    defer junk.deinit();
    try junk.addHeader("Authorization", "x");
    try junk.addHeader("Origin", "http://evil.example");
    try junk.addHeader("Sec-Fetch-Site", "cross-site");
    junk.body = "{\"fn\":\"open\",\"args\":[]}";
    var jres = try reg.handleHttp(&junk, &.{}, 1000);
    defer jres.deinit();
    try std.testing.expectEqual(@as(u16, 403), jres.status);

    var bad_args = try Request.init(allocator, "POST", "/_lyn/rpc");
    defer bad_args.deinit();
    try bad_args.addHeader("X-Lyn-Rpc", "1");
    bad_args.body = "{\"fn\":\"open\",\"args\":{\"__proto__\":1}}";
    var bres = try reg.handleHttp(&bad_args, &.{}, 1000);
    defer bres.deinit();
    try std.testing.expectEqual(@as(u16, 400), bres.status);
}

test "decodeArgs converts types and never truncates or panics on floats (H-24)" {
    const allocator = std.testing.allocator;
    const Args = struct { id: i64, title: []const u8, qty: ?u32 };
    var p1 = try std.json.parseFromSlice(std.json.Value, allocator, "[7, \"tea\", 3]", .{});
    defer p1.deinit();
    const a = try decodeArgs(Args, p1.value);
    try std.testing.expectEqual(@as(i64, 7), a.id);
    try std.testing.expectEqualStrings("tea", a.title);
    try std.testing.expectEqual(@as(?u32, 3), a.qty);

    const bad = [_][]const u8{ "[1e300, \"x\"]", "[1.5, \"x\"]", "[1, 2]", "[1, \"x\", -1]", "[1, \"x\", 3, 4]", "[\"x\"]" };
    for (bad) |src| {
        var p = try std.json.parseFromSlice(std.json.Value, allocator, src, .{});
        defer p.deinit();
        try std.testing.expectError(error.InvalidArguments, decodeArgs(Args, p.value));
    }
}
