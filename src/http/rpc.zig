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
    args: std.json.Value,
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
    /// The names of what a call's `args` are, in their order (Studio's Profiler hides a `password` by it)
    param_names: ?[]const []const u8 = null,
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
        if (parsed.value.object.get("batch")) |batch| return self.handleBatch(req, batch, now_sec);
        return self.callOne(req, parsed.value, now_sec);
    }

    /// The most calls one `{"batch": [...]}` request may make (the browser's server module sends at most this many).
    pub const max_batch: usize = 100;

    /// `{"batch": [{"fn": ..., "args": [...]}, ...]}`: the values markup asks the server for in one request (the
    /// shared runtime's server module). Each call goes through the same checks, guards and rate limits as a call of its
    /// own; the answer is `{"ok": true, "results": [...]}`, each result the body that call would have had, with its
    /// `"status"` added when it failed.
    fn handleBatch(self: *ServerRegistry, req: *Request, batch: std.json.Value, now_sec: i64) !Response {
        if (batch != .array or batch.array.items.len == 0 or batch.array.items.len > max_batch) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"'batch' must be a list of 1 to 100 calls\"}");
        }
        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll("{\"ok\":true,\"results\":[");
        for (batch.array.items, 0..) |call, i| {
            if (i > 0) try w.writeByte(',');
            var res = try self.callOne(req, call, now_sec);
            defer res.deinit();
            const ok = res.status >= 200 and res.status < 300 and std.mem.startsWith(u8, res.body, "{\"ok\":true");
            if (ok) {
                try w.writeAll(res.body);
                continue;
            }
            // {"ok":false,"error":...,"status":N}, from the error body the call had (any shape)
            var jw: std.json.Stringify = .{ .writer = w };
            try jw.beginObject();
            try jw.objectField("ok");
            try jw.write(false);
            var message: []const u8 = Response.statusPhrase(res.status);
            var parsed_err: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, req.allocator, res.body, .{}) catch null;
            defer if (parsed_err) |*p| p.deinit();
            if (parsed_err) |p| if (p.value == .object) if (p.value.object.get("error")) |e| if (e == .string) {
                message = e.string;
            };
            try jw.objectField("error");
            try writeString(req.allocator, &jw, message, false);
            if (parsed_err) |p| if (p.value == .object) if (p.value.object.get("errors")) |errs| {
                try jw.objectField("errors");
                try writeJson(req.allocator, &jw, errs, 0);
            };
            try jw.objectField("status");
            try jw.write(res.status);
            try jw.endObject();
        }
        try w.writeAll("]}");
        var res = Response.init(req.allocator, 200);
        try res.setHeader("Content-Type", "application/json; charset=utf-8");
        res.setBodyOwned(try out.toOwnedSlice());
        return res;
    }

    /// One `{"fn": ..., "args": [...]}` call.
    fn callOne(self: *ServerRegistry, req: *Request, call: std.json.Value, now_sec: i64) !Response {
        if (call != .object) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"RPC call must be a JSON object\"}");
        }
        const fn_val = call.object.get("fn") orelse {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing 'fn' field\"}");
        };
        if (fn_val != .string or fn_val.string.len == 0) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid 'fn' field\"}");
        }
        const fn_name = fn_val.string;
        if (@import("../core/trace.zig").current) |t| t.handler = if (t.handler.len == 0) try t.allocator.dupe(u8, fn_name) else "(several)";
        var args_val: std.json.Value = call.object.get("args") orelse .{ .array = std.json.Array.init(req.allocator) };

        const entry = self.entries.get(fn_name) orelse {
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Unknown server function\"}");
        };
        if (entry.admin_only) {
            return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Unknown server function\"}");
        }

        // By name, as the forms of the Admin Console send them
        var ordered: ?std.json.Array = null;
        defer if (ordered) |*l| l.deinit();
        if (args_val == .object) if (entry.param_names) |names| {
            ordered = (try inOrder(req.allocator, args_val.object, names)) orelse
                return Response.jsonRaw(req.allocator, 400, "{\"error\":\"The function has no parameter of that name\"}");
            args_val = .{ .array = ordered.? };
        };
        if (args_val != .array) {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"'args' must be an array\"}");
        }

        return self.invokeEntry(entry, req, args_val, now_sec);
    }

    /// Named arguments in the order of the function's parameters, null for what isn't there. No list when there is one
    /// that the function doesn't have.
    pub fn inOrder(allocator: std.mem.Allocator, args: std.json.ObjectMap, names: []const []const u8) !?std.json.Array {
        var known: usize = 0;
        var list = std.json.Array.init(allocator);
        errdefer list.deinit();
        for (names) |n| {
            known += @intFromBool(args.contains(n));
            try list.append(args.get(n) orelse .null);
        }
        if (known == args.count()) return list;
        list.deinit();
        return null;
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

    /// Calls a function after its guards, its rate limit and its middlewares.
    pub fn invokeEntry(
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
                if (try fwd(self.forward_ctx, req.allocator, svc, entry.name, req, args_val)) |forwarded_res| {
                    return forwarded_res;
                }
            }
        }

        return runHere(entry, req, args_val);
    }

    /// Runs the function in this process, without its guards: for a call whose caller has passed them (a service's
    /// call from the app's main process).
    pub fn runHere(entry: RpcEntry, req: *Request, args_val: std.json.Value) !Response {
        const result = entry.handler(entry.ctx, req.allocator, req, args_val) catch |err| switch (err) {
            error.TooManyAttempts => return Response.tooManyAttempts(req.allocator),
            else => return err,
        };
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

// ---------------------------------------------------------------------------------------------------------
// JSON for the browser

/// The deepest JSON `encodeValue` writes: std.json.Stringify's own limit, past which it panics.
pub const max_json_output_depth: usize = 256;

/// Whether `text` is JSON that can be read and sent on: nested no deeper than `deepest`, and without a number that becomes
/// infinite on the way.
pub fn isSendable(allocator: std.mem.Allocator, text: []const u8, deepest: usize) error{OutOfMemory}!bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var tokens: std.json.Scanner = .initCompleteInput(arena.allocator(), text);
    var depth: usize = 0;
    while (true) switch (tokens.nextAlloc(arena.allocator(), .alloc_if_needed) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false) {
        .end_of_document => return true,
        .object_begin, .array_begin => {
            depth += 1;
            if (depth > deepest) return false;
        },
        .object_end, .array_end => depth -= 1,
        inline .number, .allocated_number => |n| if (!std.math.isFinite(std.fmt.parseFloat(f64, n) catch return false)) return false,
        else => {},
    };
}

pub const EncodeError = error{ OutOfMemory, WriteFailed, JsonTooDeep };

/// `value` as JSON for the browser (an RPC result, island state, an endpoint's body), as `std.json.Stringify` writes it
/// except where that wouldn't reach the browser intact:
///  - a `[]const u8` that isn't valid UTF-8 is a string with U+FFFD for each bad byte (std.json writes an array of
///    numbers), in values and in keys;
///  - NaN, inf and -inf are `null`, as `JSON.stringify` writes them (std.json writes `"nan"` and `inf`, which isn't
///    JSON);
///  - nesting deeper than `max_json_output_depth` is `error.JsonTooDeep` (std.json would panic).
/// Floats keep their shortest round-trip digits; integers stay integers at any size (past ±(2^53−1) the browser reads
/// the nearest double: see docs/limits.md). Types with a `jsonStringify` method write themselves.
pub fn encodeValue(allocator: std.mem.Allocator, value: anytype) EncodeError![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try writeValue(allocator, &jw, value);
    return out.toOwnedSlice();
}

/// `encodeValue` onto a `std.json.Stringify` you already have (`allocator` is for repaired strings only).
pub fn writeValue(allocator: std.mem.Allocator, jw: *std.json.Stringify, value: anytype) EncodeError!void {
    return writeAt(allocator, jw, value, 0);
}

/// `.{ .ok_json = encodeValue(value) }`: what a server function returns for a value.
pub fn okValue(allocator: std.mem.Allocator, value: anytype) EncodeError!RpcResult {
    return .{ .ok_json = try encodeValue(allocator, value) };
}

fn writeString(allocator: std.mem.Allocator, jw: *std.json.Stringify, s: []const u8, key: bool) EncodeError!void {
    if (std.unicode.utf8ValidateSlice(s)) {
        return if (key) jw.objectField(s) else jw.write(s);
    }
    const fixed = try wellFormedUtf8(allocator, s);
    defer allocator.free(fixed);
    return if (key) jw.objectField(fixed) else jw.write(fixed);
}

/// `s` with each byte that doesn't start a valid UTF-8 sequence replaced by U+FFFD.
pub fn wellFormedUtf8(allocator: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + n])) |_| {
                try out.appendSlice(allocator, s[i .. i + n]);
                i += n;
                continue;
            } else |_| {}
        }
        try out.appendSlice(allocator, "\u{FFFD}");
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn writeJson(allocator: std.mem.Allocator, jw: *std.json.Stringify, v: std.json.Value, depth: usize) EncodeError!void {
    switch (v) {
        .null => try jw.write(null),
        .bool => |b| try jw.write(b),
        .integer => |n| try jw.write(n),
        .float => |f| if (std.math.isFinite(f)) try jw.write(f) else try jw.write(null),
        .number_string => |n| try jw.print("{s}", .{n}),
        .string => |str| try writeString(allocator, jw, str, false),
        .array => |arr| {
            if (depth >= max_json_output_depth) return error.JsonTooDeep;
            try jw.beginArray();
            for (arr.items) |item| try writeJson(allocator, jw, item, depth + 1);
            try jw.endArray();
        },
        .object => |m| {
            if (depth >= max_json_output_depth) return error.JsonTooDeep;
            try jw.beginObject();
            var it = m.iterator();
            while (it.next()) |e| {
                try writeString(allocator, jw, e.key_ptr.*, true);
                try writeJson(allocator, jw, e.value_ptr.*, depth + 1);
            }
            try jw.endObject();
        },
    }
}

fn writeAt(allocator: std.mem.Allocator, jw: *std.json.Stringify, v: anytype, depth: usize) EncodeError!void {
    const T = @TypeOf(v);
    if (T == std.json.Value) return writeJson(allocator, jw, v, depth);
    switch (@typeInfo(T)) {
        .float => return if (std.math.isFinite(v)) jw.write(v) else jw.write(null),
        .comptime_float => return writeAt(allocator, jw, @as(f64, v), depth),
        .int, .comptime_int, .bool, .null, .@"enum", .enum_literal => return jw.write(v),
        .error_set => return jw.write(@errorName(v)),
        .optional => return if (v) |payload| writeAt(allocator, jw, payload, depth) else jw.write(null),
        .pointer => |ptr| switch (ptr.size) {
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| {
                    if (arr.child == u8) return writeString(allocator, jw, v, false);
                    return writeAt(allocator, jw, @as([]const arr.child, v), depth);
                },
                else => return writeAt(allocator, jw, v.*, depth),
            },
            .slice => {
                if (ptr.child == u8) return writeString(allocator, jw, v, false);
                if (depth >= max_json_output_depth) return error.JsonTooDeep;
                try jw.beginArray();
                for (v) |item| try writeAt(allocator, jw, item, depth + 1);
                return jw.endArray();
            },
            else => @compileError("encodeValue: unsupported pointer type " ++ @typeName(T)),
        },
        .array => |arr| {
            if (arr.child == u8) return writeString(allocator, jw, &v, false);
            return writeAt(allocator, jw, @as([]const arr.child, &v), depth);
        },
        .vector => |vec| {
            const arr: [vec.len]vec.child = v;
            return writeAt(allocator, jw, arr, depth);
        },
        .@"struct" => |S| {
            if (@hasField(T, "map") and @hasDecl(T, "jsonStringify") and @hasDecl(@TypeOf(v.map), "iterator")) {
                // std.json.ArrayHashMap(V)
                if (depth >= max_json_output_depth) return error.JsonTooDeep;
                try jw.beginObject();
                var it = v.map.iterator();
                while (it.next()) |e| {
                    try writeString(allocator, jw, e.key_ptr.*, true);
                    try writeAt(allocator, jw, e.value_ptr.*, depth + 1);
                }
                return jw.endObject();
            }
            if (T == std.json.ObjectMap) return writeJson(allocator, jw, .{ .object = v }, depth);
            if (T == std.json.Array) return writeJson(allocator, jw, .{ .array = v }, depth);
            if (std.meta.hasFn(T, "jsonStringify")) return v.jsonStringify(jw);
            if (depth >= max_json_output_depth) return error.JsonTooDeep;
            if (S.is_tuple) {
                try jw.beginArray();
                inline for (S.field_names) |name| try writeAt(allocator, jw, @field(v, name), depth + 1);
                return jw.endArray();
            }
            try jw.beginObject();
            inline for (S.field_names, S.field_types) |name, FT| {
                if (FT == void) continue;
                try jw.objectField(name);
                try writeAt(allocator, jw, @field(v, name), depth + 1);
            }
            return jw.endObject();
        },
        .@"union" => |U| {
            if (std.meta.hasFn(T, "jsonStringify")) return v.jsonStringify(jw);
            if (U.tag_type == null) @compileError("encodeValue: untagged union " ++ @typeName(T));
            if (depth >= max_json_output_depth) return error.JsonTooDeep;
            try jw.beginObject();
            switch (v) {
                inline else => |payload, tag| {
                    try jw.objectField(@tagName(tag));
                    if (@TypeOf(payload) == void) {
                        try jw.beginObject();
                        try jw.endObject();
                    } else try writeAt(allocator, jw, payload, depth + 1);
                },
            }
            return jw.endObject();
        },
        else => @compileError("encodeValue: unsupported type " ++ @typeName(T)),
    }
}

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

pub fn decodeOne(comptime F: type, v: std.json.Value) DecodeError!F {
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

test "arguments by name, as the Admin Console sends them" {
    const t = std.testing;
    const F = struct {
        fn echo(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, args: std.json.Value) anyerror!RpcResult {
            return .{ .ok_json = try std.json.Stringify.valueAlloc(allocator, args, .{}) };
        }
    };
    var reg = ServerRegistry.init(t.allocator);
    defer reg.deinit();
    try reg.register(.{ .name = "save", .handler = F.echo, .param_names = &.{ "title", "price", "note" } });
    try reg.register(.{ .name = "raw", .handler = F.echo });
    const cases = [_]struct { []const u8, u16, []const u8 }{
        .{ "{\"fn\":\"save\",\"args\":{\"price\":9007199254740993,\"title\":\"\u{1f375}\"}}", 200, "[\"\u{1f375}\",9007199254740993,null]" },
        .{ "{\"fn\":\"save\",\"args\":{}}", 200, "[null,null,null]" },
        .{ "{\"fn\":\"save\",\"args\":{\"title\":\"a\",\"owner\":1}}", 400, "no parameter of that name" },
        .{ "{\"fn\":\"raw\",\"args\":{\"title\":\"a\"}}", 400, "must be an array" },
        .{ "{\"fn\":\"save\",\"args\":\"a\"}", 400, "must be an array" },
    };
    for (cases) |c| {
        var req = try Request.init(t.allocator, "POST", "/_lyn/rpc");
        defer req.deinit();
        try req.addHeader("X-Lyn-Rpc", "1");
        req.body = c[0];
        var res = try reg.handleHttp(&req, &.{}, 100);
        defer res.deinit();
        errdefer std.debug.print("{s}: {d} {s}\n", .{ c[0], res.status, res.body });
        try t.expectEqual(c[1], res.status);
        try t.expect(std.mem.indexOf(u8, res.body, c[2]) != null);
    }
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

test "encodeValue: invalid UTF-8 as U+FFFD, NaN and inf as null, numbers kept (DC-25)" {
    const a = std.testing.allocator;
    const Row = struct { name: []const u8, score: f64, big: i64, tags: []const []const u8, note: ?[]const u8 = null };
    const text = try encodeValue(a, .{
        .badutf8 = @as([]const u8, "h\xc3"),
        .row = Row{ .name = "e\xcc\x81\xff.txt", .score = std.math.nan(f64), .big = 9007199254740993, .tags = &.{ "ok", "\xff" } },
        .inf = std.math.inf(f64),
        .neg = -std.math.inf(f32),
        .floats = [_]f64{ 0.1, 2.5, -0.0, 0.30000000000000004, 1e21, 5e-324 },
        .end = true,
    });
    defer a.free(text);
    // std.json used to write "badutf8":[104,195] and "nan" / inf (not JSON)
    try std.testing.expectEqualStrings(
        "{\"badutf8\":\"h\u{FFFD}\",\"row\":{\"name\":\"e\u{301}\u{FFFD}.txt\",\"score\":null,\"big\":9007199254740993,\"tags\":[\"ok\",\"\u{FFFD}\"],\"note\":null},\"inf\":null,\"neg\":null,\"floats\":[0.1,2.5,-0,0.30000000000000004,1000000000000000000000,0." ++ @as([323]u8, @splat(0x30)) ++ "5],\"end\":true}",
        text,
    );
    // Valid JSON, and the floats come back exactly
    var parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    const floats = parsed.value.object.get("floats").?.array.items;
    try std.testing.expectEqual(@as(f64, 0.30000000000000004), floats[3].float);
    try std.testing.expectEqual(@as(f64, 5e-324), floats[5].float);

    // std.json.Value and ArrayHashMap, keys too
    var m: std.json.ObjectMap = .empty;
    defer m.deinit(a);
    try m.put(a, "k\xfe", .{ .float = std.math.nan(f64) });
    try m.put(a, "n", .{ .number_string = "123456789012345678901234567890" });
    const vt = try encodeValue(a, std.json.Value{ .object = m });
    defer a.free(vt);
    try std.testing.expectEqualStrings("{\"k\u{FFFD}\":null,\"n\":123456789012345678901234567890}", vt);
    var hm: std.json.ArrayHashMap(f64) = .{};
    defer hm.deinit(a);
    try hm.map.put(a, "b", 1.5);
    try hm.map.put(a, "a", -std.math.inf(f64));
    const ht = try encodeValue(a, hm);
    defer a.free(ht);
    try std.testing.expectEqualStrings("{\"b\":1.5,\"a\":null}", ht);
}

test "encodeValue refuses nesting std.json can't write, instead of panicking" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var v: std.json.Value = .{ .integer = 1 };
    for (0..max_json_output_depth) |_| {
        var arr = std.json.Array.init(arena.allocator());
        try arr.append(v);
        v = .{ .array = arr };
    }
    const ok = try encodeValue(a, v);
    a.free(ok);
    var arr = std.json.Array.init(arena.allocator());
    try arr.append(v);
    try std.testing.expectError(error.JsonTooDeep, encodeValue(a, std.json.Value{ .array = arr }));
}

fn echoArgsRpc(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, args: std.json.Value) anyerror!RpcResult {
    if (args.array.items.len > 0 and args.array.items[0] == .string and std.mem.eql(u8, args.array.items[0].string, "fail")) {
        return .{ .err = .{ .status = 422, .message = "bad input", .fields_json = "{\"x\":[\"required\"]}" } };
    }
    return okValue(allocator, args);
}

test "a {\"batch\": [...]} request calls each function and lists each result (DC-26)" {
    const a = std.testing.allocator;
    var reg = ServerRegistry.init(a);
    defer reg.deinit();
    try reg.register(.{ .name = "echo", .handler = echoArgsRpc });
    try reg.register(.{ .name = "locked", .handler = echoArgsRpc, .auth_required = true });

    var req = try Request.init(a, "POST", "/_lyn/rpc");
    defer req.deinit();
    try req.addHeader("X-Lyn-Rpc", "1");
    // What the browser's server module sends for markup that calls server functions
    req.body = "{\"batch\":[{\"fn\":\"echo\",\"args\":[1]},{\"fn\":\"echo\",\"args\":[\"fail\"]},{\"fn\":\"nope\",\"args\":[]},{\"fn\":\"locked\",\"args\":[]},{\"fn\":\"echo\",\"args\":[\"\u{e9}\"]}]}";
    var res = try reg.handleHttp(&req, &.{}, 100);
    defer res.deinit();
    // It used to be refused: 400 Missing 'fn' field
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqualStrings(
        "{\"ok\":true,\"results\":[{\"ok\":true,\"result\":[1]},{\"ok\":false,\"error\":\"bad input\",\"errors\":{\"x\":[\"required\"]},\"status\":422},{\"ok\":false,\"error\":\"Unknown server function\",\"status\":404},{\"ok\":false,\"error\":\"Unauthorized\",\"status\":401},{\"ok\":true,\"result\":[\"\u{e9}\"]}]}",
        res.body,
    );

    for ([_][]const u8{ "{\"batch\":[]}", "{\"batch\":{}}", "{\"batch\":[1]}" }) |body| {
        var bad = try Request.init(a, "POST", "/_lyn/rpc");
        defer bad.deinit();
        try bad.addHeader("X-Lyn-Rpc", "1");
        bad.body = body;
        var bres = try reg.handleHttp(&bad, &.{}, 100);
        defer bres.deinit();
        if (std.mem.eql(u8, body, "{\"batch\":[1]}")) {
            try std.testing.expectEqualStrings("{\"ok\":true,\"results\":[{\"ok\":false,\"error\":\"RPC call must be a JSON object\",\"status\":400}]}", bres.body);
        } else try std.testing.expectEqual(@as(u16, 400), bres.status);
    }
    // 101 calls is one too many
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(a);
    try many.appendSlice(a, "{\"batch\":[");
    for (0..ServerRegistry.max_batch + 1) |i| try many.appendSlice(a, if (i > 0) ",{\"fn\":\"echo\"}" else "{\"fn\":\"echo\"}");
    try many.appendSlice(a, "]}");
    var big = try Request.init(a, "POST", "/_lyn/rpc");
    defer big.deinit();
    try big.addHeader("X-Lyn-Rpc", "1");
    big.body = many.items;
    var big_res = try reg.handleHttp(&big, &.{}, 100);
    defer big_res.deinit();
    try std.testing.expectEqual(@as(u16, 400), big_res.status);
}
