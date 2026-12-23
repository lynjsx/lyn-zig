//! The requests that Studio's Profiler lists: the last ones, with their parameters, headers, payload, context, user, answer
//! and SQL. Only in development.
//!
//! Secrets are taken out before a request is kept (`redact.zig`): the headers that carry them, and values under keys such as
//! `password` or `token`, also in what can't be read as JSON. The arguments of a server function come by position, so they
//! are matched with its parameters' names first. What goes to such a column in the database is taken out too, and wherever
//! else a value is repeated that was taken out once: the address, a header, an error.
const std = @import("std");
const builtin = @import("builtin");
const placeholders = @import("placeholders.zig");
const redact = @import("redact.zig");
const mask = @import("../core/mask.zig");
const texts = @import("../core/texts.zig");
const trace = @import("../core/trace.zig");
const sync = @import("../core/sync.zig");
const rpc = @import("../http/rpc.zig");
const request = @import("../http/request.zig");
const RequestProfile = @import("../http/app.zig").RequestProfile;

const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Secrets = redact.Secrets;
const isSecret = redact.isSecret;

pub const max_entries = 80;
const max_body = 4096;
const max_read = 256 * 1024;
/// Characters of a statement that are kept
const max_sql = 100_000;
/// Statements of one request that are read for the columns of their values, in bytes: the request waits for its profile
const max_sql_read = 1024 * 1024;
const secret_headers = [_][]const u8{ "cookie", "set-cookie", "authorization", "x-csrf-token", "x-api-key", "proxy-authorization" };
/// Kinds of requests that say nothing about the app: Studio's own, its scripts, open connections
const left_out = [_][]const u8{ "studio", "admin", "runtime", "hmr", "live", "broadcast", "static" };

pub const Profiler = struct {
    allocator: Allocator,
    mu: sync.Mutex = .{},
    /// JSON, the newest last
    entries: std.ArrayList(Entry) = .empty,
    /// Says what an account is, by its id: an object with `id`, `name` and `email`
    who: ?*const fn (ctx: ?*anyopaque, a: Allocator, id: []const u8) ?Value = null,
    who_ctx: ?*anyopaque = null,
    /// Knows the names of the parameters of server functions
    registry: ?*const rpc.ServerRegistry = null,
    count: u64 = 0,

    const Entry = struct { json: []u8, failed: bool };

    pub fn init(allocator: Allocator) Profiler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Profiler) void {
        self.clear();
        self.entries.deinit(self.allocator);
    }

    pub fn clear(self: *Profiler) void {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.entries.items) |e| self.allocator.free(e.json);
        self.entries.clearRetainingCapacity();
    }

    pub const Counts = struct { requests: usize, errors: usize };

    pub fn counts(self: *Profiler) Counts {
        self.mu.lock();
        defer self.mu.unlock();
        var out: Counts = .{ .requests = self.entries.items.len, .errors = 0 };
        for (self.entries.items) |e| out.errors += @intFromBool(e.failed);
        return out;
    }

    /// `{"entries": [...]}`, the newest first.
    pub fn toJson(self: *Profiler, a: Allocator) ![]u8 {
        self.mu.lock();
        defer self.mu.unlock();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, "{\"entries\":[");
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            try out.appendSlice(a, self.entries.items[i].json);
            if (i > 0) try out.append(a, ',');
        }
        try out.appendSlice(a, "]}");
        return out.toOwnedSlice(a);
    }

    /// `App.on_request`
    pub fn recordHook(raw: ?*anyopaque, r: RequestProfile) void {
        const self: *Profiler = @ptrCast(@alignCast(raw.?));
        for (left_out) |k| if (std.mem.eql(u8, k, r.kind)) return;
        // (a request that can't be kept is no reason to fail it)
        self.record(r) catch |err| std.log.warn("the profiler left out a request: {s}", .{@errorName(err)});
    }

    fn record(self: *Profiler, r: RequestProfile) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const json = try rpc.encodeValue(self.allocator, try self.entry(arena.allocator(), r));
        errdefer self.allocator.free(json);
        self.mu.lock();
        defer self.mu.unlock();
        if (self.entries.items.len >= max_entries) self.allocator.free(self.entries.orderedRemove(0).json);
        try self.entries.append(self.allocator, .{ .json = json, .failed = r.status >= 500 or r.err != null });
    }

    fn entry(self: *Profiler, a: Allocator, r: RequestProfile) !Value {
        const req = r.req;
        var secrets: Secrets = .{ .a = a };
        var query: std.json.ObjectMap = .empty;
        for (req.query_pairs.items) |p| try query.put(a, p[0], .{ .string = p[1] });
        var params: std.json.ObjectMap = .empty;
        var it = req.params.iterator();
        while (it.next()) |e| try params.put(a, e.key_ptr.*, .{ .string = e.value_ptr.* });
        try secrets.collect(.{ .object = query }, "");
        try secrets.collect(.{ .object = params }, "");
        var body = try bodyOf(a, req, &secrets);
        const is_rpc = std.mem.eql(u8, r.kind, "rpc") or (body == .object and body.object.contains("fn"));
        if (is_rpc) body = try self.redactCall(a, body, &secrets);

        const n = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            self.count += 1;
            break :blk self.count;
        };
        const notes = r.trace;
        const now = trace.now();
        const page_kind: ?[]const u8 = for ([_][]const u8{ "page", "endpoint", "rpc" }) |k| {
            if (std.mem.eql(u8, k, r.kind)) break k;
        } else null;
        const handler = if (notes) |t| t.handler else "";
        var out: Object = .{ .a = a };
        try out.put("id", try print(a, "{x:0>8}", .{((@as(u64, @trunc(now)) << 12) | (n & 0xfff)) & 0xffff_ffff}));
        try out.put("time", try print(a, "{s}", .{clockOf(@trunc(now))}));
        try out.put("timestamp", .{ .float = now });
        try out.put("method", str(r.method));
        try out.put("uri", str(try secrets.redact(req.target)));
        try out.put("path", str(try secrets.forget(r.path)));
        try out.put("ip", str(req.remote_ip));
        try out.put("status", int(r.status));
        try out.put("durationMs", .{ .float = hundredths(@as(f64, @floatFromInt(r.duration_us)) / 1000) });
        try out.put("memoryMb", .{ .float = hundredths(@as(f64, @floatFromInt(peakMemory())) / 1_048_576) });
        if (page_kind != null and handler.len > 0) {
            var route: Object = .{ .a = a };
            try route.put("kind", str(page_kind.?));
            if (notes.?.pattern.len > 0) try route.put("pattern", str(notes.?.pattern));
            try route.put("handler", str(handler));
            try route.put("params", try sanitize(a, .{ .object = params }, 0, &secrets));
            try out.put("route", route.value());
        } else try out.put("route", .null);

        var p: Object = .{ .a = a };
        try p.put("query", try sanitize(a, .{ .object = query }, 0, &secrets));
        try p.put("route", try sanitize(a, .{ .object = params }, 0, &secrets));
        try p.put("body", body);
        try p.put("rpc", if (is_rpc) body else .null);
        try out.put("params", p.value());
        try out.put("headers", try headersOf(a, req.headers.items, &secrets));

        var values: Object = .{ .a = a };
        if (notes) |t| for (t.contexts.items) |c| {
            const v = std.json.parseFromSliceLeaky(Value, a, c.json, .{}) catch str(c.json);
            try values.put(c.name, if (isSecret(c.name)) str(redact.mask) else try sanitize(a, v, 0, &secrets));
        };
        var context: Object = .{ .a = a };
        try context.put("user", if (req.user_id) |id| blk: {
            if (self.who) |f| if (f(self.who_ctx, a, id)) |v| break :blk v;
            var u: Object = .{ .a = a };
            try u.put("id", str(id));
            break :blk u.value();
        } else .null);
        try context.put("isImpersonating", .{ .bool = req.acting_as or req.impersonated_by != null });
        try context.put("values", values.value());
        try out.put("context", context.value());

        var response: Object = .{ .a = a };
        try response.put("status", int(r.status));
        try response.put("size", int(if (r.res) |x| x.body.len else 0));
        try response.put("headers", if (r.res) |x| try headersOf(a, x.headers.items, &secrets) else .{ .object = .empty });
        try response.put("preview", if (r.res) |x| try preview(a, x.body, x.getHeader("Content-Type") orelse "", &secrets) else .null);
        try out.put("response", response.value());

        const queries = if (notes) |t| t.queries.items else &.{};
        try out.put("queryCount", int(if (notes) |t| t.query_count else 0));
        try out.put("totalSqlMs", .{ .float = hundredths(if (notes) |t| @as(f64, @floatFromInt(t.sql_us)) / 1000 else 0) });
        var list = std.json.Array.init(a);
        var left: usize = max_sql_read;
        for (queries) |q| {
            // (one that isn't read has no columns: no text of its values stays)
            const places = if (q.sql.len > left) &.{} else try placeholders.columns(a, q.sql, q.bindings.len);
            left -|= q.sql.len;
            try list.append(try queryValue(a, q, places, &secrets));
        }
        try out.put("queries", .{ .array = list });
        try out.put("error", if (r.err) |e| str(try mask.message(a, .ofApp(), try secrets.redact(e))) else .null);
        return out.value();
    }

    /// Takes the secrets out of `{"fn": ..., "args": [...]}`, and of each call of a batch.
    fn redactCall(self: *const Profiler, a: Allocator, call: Value, secrets: *Secrets) !Value {
        if (call != .object) return call;
        var out = call;
        if (call.object.get("batch")) |b| if (b == .array) {
            for (b.array.items) |*c| c.* = try self.redactCall(a, c.*, secrets);
            return out;
        };
        const args = call.object.get("args") orelse return out;
        if (args != .array) {
            try out.object.put(a, "args", str(redact.mask));
            return out;
        }
        const name = call.object.get("fn") orelse Value.null;
        const known: ?[]const []const u8 = if (name == .string) (if (self.registry) |reg| (if (reg.get(name.string)) |e| e.param_names else null) else null) else null;
        for (args.array.items, 0..) |*v, i| {
            // (of a function that isn't there, nothing is kept that could be a secret)
            const hide = if (known) |names| (if (i < names.len) isSecret(names[i]) else v.* == .string) else v.* == .string;
            if (!hide) continue;
            try secrets.collect(v.*, "secret");
            v.* = str(redact.mask);
        }
        return out;
    }
};

const Object = struct {
    a: Allocator,
    map: std.json.ObjectMap = .empty,

    fn put(self: *Object, key: []const u8, v: Value) !void {
        try self.map.put(self.a, key, v);
    }

    fn value(self: *const Object) Value {
        return .{ .object = self.map };
    }
};

fn str(s: []const u8) Value {
    return .{ .string = s };
}

fn int(n: anytype) Value {
    return .{ .integer = @intCast(n) };
}

fn print(a: Allocator, comptime fmt: []const u8, args: anytype) !Value {
    return str(try std.fmt.allocPrint(a, fmt, args));
}

fn hundredths(n: f64) f64 {
    return @round(n * 100) / 100;
}

/// The first `n` bytes of `s`, or a little less: not into a letter.
fn cut(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var i = n;
    while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    return s[0..i];
}

fn headersOf(a: Allocator, list: anytype, secrets: *const Secrets) !Value {
    var out: Object = .{ .a = a };
    for (list) |h| {
        const hide = isSecret(h.name) or for (secret_headers) |s| {
            if (std.ascii.eqlIgnoreCase(s, h.name)) break true;
        } else false;
        const v = if (hide) redact.mask else try secrets.redact(h.value); // (Referer and Location have addresses)
        const had = out.map.get(h.name);
        try out.put(h.name, if (had) |x| (if (hide) x else try print(a, "{s}, {s}", .{ x.string, v })) else str(v));
    }
    return out.value();
}

/// `v` without its secrets, and not longer than somebody reads.
fn sanitize(a: Allocator, v: Value, depth: usize, secrets: *const Secrets) Allocator.Error!Value {
    const most = 100;
    if (depth > 6) return str("\u{2026}");
    switch (v) {
        .object => |o| {
            var out: std.json.ObjectMap = .empty;
            for (o.keys(), o.values(), 0..) |k, x, i| {
                if (i == most) {
                    try out.put(a, "\u{2026}", try print(a, "({d} more)", .{o.count() - most}));
                    break;
                }
                try out.put(a, k, if (isSecret(k)) str(redact.mask) else try sanitize(a, x, depth + 1, secrets));
            }
            return .{ .object = out };
        },
        .array => |list| {
            var out = std.json.Array.init(a);
            for (list.items, 0..) |x, i| {
                if (i == most) {
                    try out.append(try print(a, "\u{2026} ({d} more)", .{list.items.len - most}));
                    break;
                }
                try out.append(try sanitize(a, x, depth + 1, secrets));
            }
            return .{ .array = out };
        },
        .string => |s| {
            const t = try secrets.shown(s);
            return if (t.len > 1024) try print(a, "{s}\u{2026}", .{cut(t, 1024)}) else str(t);
        },
        .integer => |n| return if (@abs(n) > (1 << 53) - 1) try print(a, "{d}", .{n}) else v,
        .number_string => |s| return str(s),
        else => return v,
    }
}

fn parseJson(a: Allocator, text: []const u8) ?Value {
    request.checkJsonShape(text) catch return null;
    const v = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return null;
    return if (v == .object or v == .array) v else null;
}

fn bodyOf(a: Allocator, req: *const request.Request, secrets: *Secrets) !Value {
    const kind = req.contentType();
    const has = struct {
        fn f(k: []const u8, part: []const u8) bool {
            return std.ascii.findIgnoreCase(k, part) != null;
        }
    }.f;
    if (has(kind, "multipart/")) {
        var out: Object = .{ .a = a };
        const form = req.parseMultipart(a) catch return print(a, "multipart, {d} bytes", .{req.body.len});
        var it = form.fields.iterator();
        while (it.next()) |e| try out.put(e.key_ptr.*, str(e.value_ptr.*));
        for (form.files.items) |f| try out.put(f.field_name, try print(a, "{s} ({d} bytes)", .{ f.filename, f.data.len }));
        if (out.map.count() == 0) return print(a, "multipart, {d} bytes", .{req.body.len});
        try secrets.collect(out.value(), "");
        return sanitize(a, out.value(), 0, secrets);
    }
    const text = std.mem.trim(u8, req.body, " \t\r\n");
    if (text.len == 0) return .null;
    const parsed: ?Value = if (text.len > max_read)
        null
    else if (has(kind, "json") or text[0] == '{' or text[0] == '[')
        parseJson(a, text)
    else if (has(kind, "application/x-www-form-urlencoded")) form: {
        var out: Object = .{ .a = a };
        var pairs = std.mem.splitScalar(u8, text, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            try out.put(request.urlDecode(a, pair[0..eq]) catch pair[0..eq], str(request.urlDecode(a, pair[@min(eq + 1, pair.len)..]) catch pair[@min(eq + 1, pair.len)..]));
        }
        break :form out.value();
    } else null;
    if (parsed) |j| {
        try secrets.collect(j, "");
        return sanitize(a, j, 0, secrets);
    }
    // (before the cut, which could leave half a secret)
    const shown = try secrets.redact(cut(text, max_read));
    return if (shown.len > max_body or text.len > max_read) print(a, "{s}\u{2026} (truncated)", .{cut(shown, max_body)}) else str(shown);
}

fn preview(a: Allocator, body: []const u8, kind: []const u8, secrets: *const Secrets) !Value {
    if (body.len == 0) return .null;
    const start = std.mem.trimStart(u8, body[0..@min(body.len, 64)], " \t\r\n");
    if (body.len <= max_read and (std.ascii.findIgnoreCase(kind, "json") != null or std.mem.startsWith(u8, start, "{") or std.mem.startsWith(u8, start, "["))) {
        if (parseJson(a, body)) |j| return sanitize(a, j, 0, secrets);
    }
    const text = cut(body, max_read);
    if (!std.unicode.utf8ValidateSlice(text)) return print(a, "{d} bytes", .{body.len});
    const shown = try secrets.redact(text);
    return if (shown.len > 512) print(a, "{s}\u{2026}", .{cut(shown, 512)}) else str(shown);
}

/// `places`: the placeholders of its values, in the same order.
fn queryValue(a: Allocator, q: trace.Query, places: []const placeholders.Placeholder, secrets: *const Secrets) !Value {
    // Thousands of values can have the same columns, and these the same name
    var known: std.StringHashMapUnmanaged(bool) = .empty;
    var bindings = std.json.Array.init(a);
    for (q.bindings, 0..) |v, i| {
        var hide = v == .string and i >= places.len;
        if (i < places.len) {
            const p = places[i];
            if (p.name) |n| hide = isSecret(n);
            for (p.columns) |c| {
                if (hide) break;
                const e = try known.getOrPut(a, c);
                if (!e.found_existing) e.value_ptr.* = isSecret(c);
                // (a column that isn't known: nothing is kept that could be a secret)
                hide = e.value_ptr.* or (v == .string and std.mem.eql(u8, c, placeholders.unknown));
            }
        }
        try bindings.append(if (hide or try secrets.has(v)) str(redact.mask) else try sanitize(a, v, 0, secrets));
    }
    var out: Object = .{ .a = a };
    try out.put("connection", str("default")); // (an app has one database, and no name for it)
    try out.put("sql", str(try sqlOf(a, try secrets.forget(q.sql))));
    try out.put("bindings", .{ .array = bindings });
    try out.put("rows", int(q.rows));
    try out.put("durationMs", .{ .float = @as(f64, @floatFromInt(q.duration_us)) / 1000 });
    try out.put("time", .{ .float = q.at });
    return out.value();
}

/// A statement as it is shown: a long one is cut, and says so.
fn sqlOf(a: Allocator, sql: []const u8) ![]const u8 {
    const kept = (try texts.start(a, sql, 4 * max_sql + 4)).text; // (4 bytes at most for each, and one more: then it is cut here)
    const shown = try texts.cut(a, kept, max_sql);
    return if (shown.ptr == kept.ptr) shown else std.mem.concat(a, u8, &.{ shown, " (cut at 100,000 characters)" });
}

/// The time of day where this computer is, as 14:02:11.
fn clockOf(unix: i64) [8]u8 {
    var h: i64 = @divTrunc(@mod(unix, 86400), 3600);
    var m: i64 = @divTrunc(@mod(unix, 3600), 60);
    var s: i64 = @mod(unix, 60);
    if (comptime builtin.link_libc and builtin.os.tag != .windows and @sizeOf(usize) == 8) {
        // (struct tm: seconds, minutes and hours come first, and it is shorter than this everywhere)
        const c = struct {
            extern "c" fn localtime_r(t: *const i64, out: *align(8) [32]c_int) ?*anyopaque;
        };
        var tm: [32]c_int align(8) = @splat(0);
        if (c.localtime_r(&unix, &tm) != null) {
            s = tm[0];
            m = tm[1];
            h = tm[2];
        }
    }
    var out: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u8, @intCast(h)), @as(u8, @intCast(m)), @as(u8, @intCast(@min(s, 59))) }) catch unreachable;
    return out;
}

/// The most memory that this process has had, in bytes (0 where that isn't known).
fn peakMemory() usize {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return 0;
    var usage: std.posix.rusage = undefined;
    if (std.posix.errno(std.posix.system.getrusage(std.posix.rusage.SELF, &usage)) != .SUCCESS) return 0;
    return @as(usize, @intCast(usage.maxrss)) * @as(usize, if (builtin.os.tag == .linux) 1024 else 1);
}

const T = std.testing;
const Request = request.Request;
const Response = @import("../http/response.zig").Response;

const Case = struct {
    arena: std.heap.ArenaAllocator,
    p: Profiler,
    registry: rpc.ServerRegistry,

    fn init(self: *Case) !void {
        self.* = .{ .arena = .init(T.allocator), .p = .init(T.allocator), .registry = .init(T.allocator) };
        try self.registry.register(.{ .name = "sign_in", .handler = undefined, .param_names = &.{ "email", "password", "more" } });
        self.p.registry = &self.registry;
    }

    fn deinit(self: *Case) void {
        self.registry.deinit();
        self.p.deinit();
        self.arena.deinit();
    }

    const Ask = struct {
        method: []const u8 = "POST",
        target: []const u8 = "/x",
        kind: []const u8 = "endpoint",
        headers: []const [2][]const u8 = &.{},
        params: []const [2][]const u8 = &.{},
        body: []const u8 = "",
        user: ?[]const u8 = null,
        response: []const u8 = "",
        response_headers: []const [2][]const u8 = &.{},
        notes: ?*const trace.Trace = null,
        err: ?[]const u8 = null,
    };

    fn keep(self: *Case, ask: Ask) !Value {
        const a = self.arena.allocator();
        var req = try Request.init(a, ask.method, ask.target);
        for (ask.headers) |h| try req.addHeader(h[0], h[1]);
        for (ask.params) |h| try req.params.put(a, h[0], h[1]);
        req.body = ask.body;
        req.user_id = ask.user;
        req.remote_ip = "127.0.0.1";
        var res = Response.init(a, 200);
        for (ask.response_headers) |h| try res.addHeader(h[0], h[1]);
        res.body = ask.response;
        Profiler.recordHook(&self.p, .{ .method = req.method, .path = req.path, .status = 200, .duration_us = 1234, .kind = ask.kind, .timestamp_sec = 0, .req = &req, .res = &res, .trace = ask.notes, .err = ask.err });
        const all = try self.p.toJson(a);
        const v = try std.json.parseFromSliceLeaky(Value, a, all, .{});
        return v.object.get("entries").?.array.items[0];
    }

    fn at(v: Value, path: []const u8) Value {
        var out = v;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |k| out = if (out == .array) out.array.items[std.fmt.parseInt(usize, k, 10) catch 0] else out.object.get(k) orelse return .null;
        return out;
    }

    fn json(self: *Case, v: Value) ![]const u8 {
        return rpc.encodeValue(self.arena.allocator(), v);
    }
};

test "the profiler keeps no secret, wherever a request has it (corrections 9, 25)" {
    var c: Case = undefined;
    try c.init();
    defer c.deinit();
    const a = c.arena.allocator();
    const secret = "hunter2-Zo\u{eb} \"x\"";
    const in_json = "\"hunter2-Zo\u{eb} \\\"x\\\"\"";
    const in_url = "hunter2-Zo%C3%AB%20%22x%22";
    var notes: trace.Trace = .{ .allocator = a, .handler = "Invite", .pattern = "/invite/{token}" };
    notes.addQuery(.{ .sql = "SELECT * FROM u WHERE x = ? /* " ++ secret ++ " */", .bindings = &.{str(secret)}, .duration_us = 100, .rows = 0, .at = 1.5 });
    notes.addQuery(.{ .sql = "INSERT INTO users (id, email, \"password_hash\", note) VALUES (1, ?, ?, lower(?)), (2, ?, ?, 'a?b')", .bindings = &.{ str("a@x"), str("h1"), str("n"), str("b@x"), str("h2") }, .duration_us = 100, .rows = 2, .at = 2 });
    notes.addContext("greeting", try rpc.encodeValue(a, "hello " ++ secret));
    notes.addContext("apiToken", "\"xyz\"");
    notes.addContext("odd", "not json");
    const call = "{\"batch\":[{\"fn\":\"sign_in\",\"args\":[\"a@x.test\"," ++ in_json ++ ",{\"apiKey\":" ++ in_json ++ ",\"city\":\"Oslo\"}]},{\"fn\":\"gone\",\"args\":[" ++ in_json ++ ",7]},{\"fn\":\"sign_in\",\"args\":\"x\"}]}";
    const e = try c.keep(.{
        .target = "/invite/" ++ in_url ++ "?token=" ++ in_url ++ "&page=2",
        .kind = "rpc",
        .params = &.{.{ "token", secret }},
        .headers = &.{ .{ "Referer", "http://localhost/reset?token=" ++ in_url ++ "&page=2" }, .{ "X-Session-Token", secret }, .{ "x-api-key", "k1" }, .{ "Accept", "text/html;q=0.9" }, .{ "Cookie", "lyn_session=s3" }, .{ "Content-Type", "application/json" } },
        .body = call,
        .user = "7",
        .response = "{\"ok\":true,\"token\":\"xyz\",\"echo\":" ++ in_json ++ "}",
        .response_headers = &.{ .{ "Content-Type", "application/json" }, .{ "Location", "/next?access_token=" ++ in_url }, .{ "Set-Cookie", secret }, .{ "Set-Cookie", "b=c" } },
        .notes = &notes,
        .err = "no account a with " ++ secret,
    });
    const all = try c.json(e);
    for ([_][]const u8{ "hunter2", "k1", "\"h1\"", "\"h2\"", "s3", "xyz", "b=c" }) |s| {
        errdefer std.debug.print("{s} in {s}\n", .{ s, all });
        try T.expect(std.mem.indexOf(u8, all, s) == null);
    }
    const m = redact.mask;
    for ([_][2][]const u8{
        .{ "uri", "/invite/" ++ m ++ "?token=" ++ m ++ "&page=2" },
        .{ "path", "/invite/" ++ m },
        .{ "error", "no account a with " ++ m },
        .{ "headers.Referer", "http://localhost/reset?token=" ++ m ++ "&page=2" },
        .{ "headers.Accept", "text/html;q=0.9" },
        .{ "response.headers.Location", "/next?access_token=" ++ m },
        .{ "response.headers.Set-Cookie", m },
        .{ "route.kind", "rpc" },
        .{ "route.pattern", "/invite/{token}" },
        .{ "route.params.token", m },
        .{ "params.route.token", m },
        .{ "params.query.token", m },
        .{ "params.query.page", "2" },
        .{ "context.values.greeting", "hello " ++ m },
        .{ "context.values.apiToken", m },
        .{ "context.values.odd", "not json" },
        .{ "context.user.id", "7" },
        .{ "queries.0.sql", "SELECT * FROM u WHERE x = ? /* " ++ m ++ " */" },
        .{ "queries.1.bindings.0", "a@x" },
        .{ "queries.1.bindings.1", m },
        .{ "queries.1.bindings.2", "n" },
        .{ "queries.1.bindings.4", m },
        .{ "queries.0.connection", "default" },
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        try T.expectEqualStrings(x[1], Case.at(e, x[0]).string);
    }
    try T.expectEqualStrings("[{\"fn\":\"sign_in\",\"args\":[\"a@x.test\",\"" ++ m ++ "\",{\"apiKey\":\"" ++ m ++ "\",\"city\":\"Oslo\"}]},{\"fn\":\"gone\",\"args\":[\"" ++ m ++ "\",7]},{\"fn\":\"sign_in\",\"args\":\"" ++ m ++ "\"}]", try c.json(Case.at(e, "params.rpc.batch")));
    try T.expectEqual(@as(i64, 2), Case.at(e, "queryCount").integer);
}

test "the profiler and a body that can't be read, or that is cut off" {
    var c: Case = undefined;
    try c.init();
    defer c.deinit();
    const a = c.arena.allocator();
    const body = struct {
        fn f(x: *Case, kind: []const u8, text: []const u8) !Value {
            const e = try x.keep(.{ .headers = &.{.{ "content-type", kind }}, .body = text });
            try T.expect(std.mem.indexOf(u8, try x.json(e), "hunter2") == null);
            return Case.at(e, "params.body");
        }
    }.f;
    const deep = try std.mem.concat(a, u8, &.{ "{\"email\":\"a@x.test\",\"deep\":", &@as([600]u8, @splat('[')), "{\"secret\":\"hunter2\"}", &@as([600]u8, @splat(']')), "}" });
    for ([_][]const u8{
        "{\"email\":\"a@x.test\",\"password\":\"hunter2\"",
        "{\"email\":\"a@x.test\",\"password\":\"hunter",
        "{\"email\":\"a@x.test\",\"password\" : \"hunter2\",}",
        "{\"email\":\"a@x.test\",\"tokens\":[\"one\",\"hunter2\"],\"x\":",
        "{\"email\":\"a@x.test\",\"fn\":\"sign_in\",\"args\":[\"me\",\"hunter2\"]",
        deep,
    }) |broken| for ([_][]const u8{ "application/json", "text/plain", "" }) |kind| {
        const got = try body(&c, kind, broken);
        try T.expect(got == .string and std.mem.indexOf(u8, got.string, "a@x.test") != null and std.mem.indexOf(u8, got.string, "hunter") == null);
    };
    for ([_]usize{ 4060, 4080, 4090, 4096, 5000 }) |n| {
        const fill = try a.alloc(u8, n - 26);
        @memset(fill, 'n');
        const got = try body(&c, "application/json", try std.fmt.allocPrint(a, "{{\"note\":\"{s}\",\"password\":\"hunter2\"", .{fill}));
        try T.expect(got.string.len < 4200);
    }
    try T.expectEqualStrings("email=a&api_key=" ++ redact.mask ++ "&page=2", (try body(&c, "", "email=a&api_key=hunter2&page=2")).string);
    try T.expectEqualStrings("{\"email\":\"a b\",\"user[password]\":\"" ++ redact.mask ++ "\"}", try c.json(try body(&c, "application/x-www-form-urlencoded", "email=a+b&user%5Bpassword%5D=hunter2")));
    try T.expect((try body(&c, "text/plain", " \n")) == .null);
    try T.expectEqualStrings("7", (try body(&c, "application/json", "7")).string);
    try T.expectEqualStrings("multipart, 3 bytes", (try body(&c, "multipart/form-data; boundary=x", "--x")).string);
    const form = "--x\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\nhunter2\r\n--x\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nabc\r\n--x--\r\n";
    try T.expectEqualStrings("{\"password\":\"" ++ redact.mask ++ "\",\"f\":\"a.txt (3 bytes)\"}", try c.json(try body(&c, "multipart/form-data; boundary=x", form)));
    const huge = try a.alloc(u8, max_read + 10);
    @memset(huge, 'a');
    try T.expect(std.mem.endsWith(u8, (try body(&c, "application/json", huge)).string, "\u{2026} (truncated)"));
}

test "the profiler leaves what is no secret, and cuts what is long" {
    var c: Case = undefined;
    try c.init();
    defer c.deinit();
    const a = c.arena.allocator();
    const e = try c.keep(.{ .headers = &.{.{ "content-type", "application/json" }}, .body = "{\"className\":\"Card\",\"page\":7,\"pwd\":1,\"note\":\"a password is needed\",\"big\":9007199254740993,\"huge\":123456789012345678901234567890}" });
    try T.expectEqualStrings("{\"className\":\"Card\",\"page\":7,\"pwd\":\"" ++ redact.mask ++ "\",\"note\":\"a password is needed\",\"big\":\"9007199254740993\",\"huge\":\"123456789012345678901234567890\"}", try c.json(Case.at(e, "params.body")));
    try T.expect(Case.at(e, "route") == .null and Case.at(e, "durationMs").float == 1.23 and Case.at(e, "time").string.len == 8);

    const none: Secrets = .{ .a = a };
    var many: std.json.ObjectMap = .empty;
    var list = std.json.Array.init(a);
    for (0..150) |i| {
        try many.put(a, try std.fmt.allocPrint(a, "k{d}", .{i}), int(i));
        try list.append(int(i));
    }
    try T.expectEqualStrings("(50 more)", (try sanitize(a, .{ .object = many }, 0, &none)).object.get("\u{2026}").?.string);
    try T.expectEqual(@as(usize, 101), (try sanitize(a, .{ .array = list }, 0, &none)).array.items.len);
    var nested: Value = .null;
    for (0..20) |_| {
        var one = std.json.Array.init(a);
        try one.append(nested);
        nested = .{ .array = one };
    }
    try T.expectEqualStrings("[[[[[[[\"\u{2026}\"]]]]]]]", try c.json(try sanitize(a, nested, 0, &none)));
    const long = try a.alloc(u8, 2001);
    @memset(long, '.');
    @memcpy(long[1023..1025], "\u{e9}");
    try T.expectEqual(@as(usize, 1023 + 3), (try sanitize(a, str(long), 0, &none)).string.len);

    try T.expectEqualStrings("4 bytes", (try preview(a, "\x89\xff\xfe\x01", "image/png", &none)).string);
    try T.expectEqualStrings("{\"a\":", (try preview(a, "{\"a\":", "application/json", &none)).string);
    // A field that has an address in it keeps no secret of it
    try T.expectEqualStrings("{\"next\":\"/reset?token=" ++ redact.mask ++ "\"}", try c.json(try preview(a, "{\"next\":\"/reset?token=abc\"}", "application/json", &none)));
    // An object or a list is one whatever its type says
    for ([_][3][]const u8{ .{ " {\"a\":1}", "text/plain", "{\"a\":1}" }, .{ "[1]", "", "[1]" }, .{ "7", "application/json", "\"7\"" } }) |x|
        try T.expectEqualStrings(x[2], try c.json(try preview(a, x[0], x[1], &none)));
    try T.expect(std.mem.endsWith(u8, (try preview(a, long, "text/html", &none)).string, "\u{2026}"));
}

test "the profiler keeps the last requests, and none of Studio's own" {
    var c: Case = undefined;
    try c.init();
    defer c.deinit();
    const Who = struct {
        fn f(_: ?*anyopaque, a: Allocator, id: []const u8) ?Value {
            var o: Object = .{ .a = a };
            o.put("id", str(id)) catch return null;
            o.put("name", str("Ann")) catch return null;
            return o.value();
        }
    };
    c.p.who = Who.f;
    for (0..85) |i| _ = try c.keep(.{ .target = try std.fmt.allocPrint(c.arena.allocator(), "/{d}", .{i}), .kind = "page", .user = "7", .err = if (i > 82) "Broken" else null });
    const last = try c.keep(.{ .kind = "studio" });
    try T.expectEqualStrings("/84", Case.at(last, "path").string);
    try T.expectEqualStrings("Ann", Case.at(last, "context.user.name").string);
    try T.expectEqual(Profiler.Counts{ .requests = 80, .errors = 2 }, c.p.counts());
    c.p.clear();
    try T.expectEqual(@as(usize, 0), c.p.counts().requests);
    try T.expectEqualStrings("{\"entries\":[]}", try c.p.toJson(c.arena.allocator()));
}

test "the values of a statement that Studio shows" {
    var c: Case = undefined;
    try c.init();
    defer c.deinit();
    const a = c.arena.allocator();
    const m = redact.mask;
    const secret = "hunter2-Zo\u{eb}";
    for ([_]struct { []const u8, []const Value, []const u8 }{
        .{ "INSERT INTO t (a, secret, b) VALUES (1, ?, ?)", &.{ str(secret), str("shown") }, "[\"" ++ m ++ "\",\"shown\"]" },
        .{ "INSERT INTO `t` (`a`, `password`, `b`) VALUES (?, ?, ?), (?, ?, 'x')", &.{ str("a"), str(secret), str("b"), str("c"), str(secret) }, "[\"a\",\"" ++ m ++ "\",\"b\",\"c\",\"" ++ m ++ "\"]" },
        // Without a list of columns nothing tells which is the password: no text stays
        .{ "INSERT INTO users VALUES (?, ?, ?, ?)", &.{ int(7), str("Ann"), str(secret), .null }, "[7,\"" ++ m ++ "\",\"" ++ m ++ "\",null]" },
        .{ "SELECT 1", &.{ str(secret), int(3) }, "[\"" ++ m ++ "\",3]" },
        .{ "SELECT * FROM t WHERE pin = 1 AND a = ? AND token = ?", &.{ str("shown"), int(4711) }, "[\"shown\",\"" ++ m ++ "\"]" },
        // By number and by name, whose own words count too
        .{ "INSERT INTO t (a, secret) VALUES (?2, ?1)", &.{ str(secret), str("shown") }, "[\"" ++ m ++ "\",\"shown\"]" },
        .{ "UPDATE t SET secret = :v, x = :password WHERE n = :n AND b = :n", &.{ str(secret), str(secret), str("shown") }, "[\"" ++ m ++ "\",\"" ++ m ++ "\",\"shown\"]" },
        // Both sides, all columns of a comparison, other names
        .{ "SELECT * FROM t WHERE COALESCE(token, '') = ? AND b = ?", &.{ str(secret), str("shown") }, "[\"" ++ m ++ "\",\"shown\"]" },
        .{ "SELECT * FROM t WHERE (a, secret) IN ((?, ?))", &.{ str("Ann"), str(secret) }, "[\"" ++ m ++ "\",\"" ++ m ++ "\"]" },
        .{ "WITH u AS (SELECT token AS k FROM t) SELECT * FROM u WHERE k = ?", &.{str(secret)}, "[\"" ++ m ++ "\"]" },
        // One that is wrong, one that can't be read
        .{ "SELECT CASE a ? THEN 1 SELECT 2 ; ELSE 3 END", &.{str(secret)}, "[\"" ++ m ++ "\"]" },
        .{ "INSERT INTO t (a, secret) VALUES (?, 'it", &.{str(secret)}, "[\"" ++ m ++ "\"]" },
        // A hash, wherever it goes
        .{ "SELECT * FROM t WHERE a = ?", &.{str("$2y$12$abcdefghijk")}, "[\"" ++ m ++ "\"]" },
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        var notes: trace.Trace = .{ .allocator = a };
        notes.addQuery(.{ .sql = x[0], .bindings = x[1], .duration_us = 100, .rows = 0, .at = 1 });
        const e = try c.keep(.{ .notes = &notes });
        try T.expectEqualStrings(x[2], try c.json(Case.at(e, "queries.0.bindings")));
    }

    // A long statement is kept in part, and says so. A secret in it is taken out before that
    const many = struct {
        fn f(p: Allocator, text: []const u8, n: usize) ![]const u8 {
            const out = try p.alloc(u8, text.len * n);
            for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
            return out;
        }
    }.f;
    const note = "\u{2026} (cut at 100,000 characters)";
    const cat = std.mem.concat;
    for ([_][2][]const u8{
        .{ try cat(a, u8, &.{ "\u{e9}", try many(a, "x", 99_999) }), try cat(a, u8, &.{ "\u{e9}", try many(a, "x", 99_999) }) },
        .{ try cat(a, u8, &.{ "\u{e9}", try many(a, "x", 100_000) }), try cat(a, u8, &.{ "\u{e9}", try many(a, "x", 99_999), note }) },
        .{ try many(a, "\u{1f600}", 300_000), try cat(a, u8, &.{ try many(a, "\u{1f600}", 100_000), note }) },
        .{ try cat(a, u8, &.{ try many(a, "x", 99_990), secret, "\xffyz" }), try cat(a, u8, &.{ try many(a, "x", 99_990), m, "\u{fffd}y", note }) },
    }) |x| {
        var notes: trace.Trace = .{ .allocator = a };
        notes.addQuery(.{ .sql = x[0], .duration_us = 100, .rows = 0, .at = 1 });
        const e = try c.keep(.{ .body = "{\"password\":\"" ++ secret ++ "\"}", .headers = &.{.{ "content-type", "application/json" }}, .notes = &notes });
        try T.expect(std.mem.eql(u8, x[1], Case.at(e, "queries.0.sql").string)); // (not as texts: it would print them)
        c.p.clear();
    }

    // Many long ones: the first are read, of the others no text is kept
    var notes: trace.Trace = .{ .allocator = a };
    const long = try cat(a, u8, &.{ "SELECT 1 WHERE a = ? -- ", try many(a, "x", 150_000) });
    for (0..10) |_| notes.addQuery(.{ .sql = long, .bindings = &.{str("Ann")}, .duration_us = 1, .rows = 0, .at = 1 });
    const e = try c.keep(.{ .notes = &notes });
    try T.expectEqualStrings("Ann", Case.at(e, "queries.5.bindings.0").string);
    try T.expectEqualStrings(m, Case.at(e, "queries.9.bindings.0").string);
    try T.expect(std.mem.endsWith(u8, &clockOf(1_797_000_059), ":59"));
    if (builtin.os.tag == .macos or builtin.os.tag == .linux) try T.expect(peakMemory() > 1 << 20);
}
