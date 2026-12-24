//! Request-wide Context values and cross-island shared state with access policies.
//! Mirrors `phpeir/src/Context.php`: `serverOnly`, `allow`, `guard`, and `strict` policies.
const std = @import("std");
const Request = @import("../http/request.zig").Request;

pub const Policy = enum {
    server_only,
    allow,
    guard,
    strict,
};

pub const GuardFn = *const fn (ctx: ?*anyopaque, key: []const u8, value_json: []const u8) bool;

pub const ContextDef = struct {
    name: []const u8,
    policy: Policy = .server_only,
    default_json: []const u8 = "null",
    guard_fn: ?GuardFn = null,
    guard_ctx: ?*anyopaque = null,
    /// Gives the value for one request, as JSON (see `provide`)
    load: ?LoadFn = null,
};

pub const LoadFn = *const fn (allocator: std.mem.Allocator, req: *Request) anyerror![]const u8;

pub const ContextRegistry = struct {
    allocator: std.mem.Allocator,
    defs: std.StringHashMapUnmanaged(ContextDef) = .empty,
    values: std.StringHashMapUnmanaged([]u8) = .empty,
    strict_mode: bool = false,

    pub fn init(allocator: std.mem.Allocator) ContextRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ContextRegistry) void {
        var vit = self.values.iterator();
        while (vit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.values.deinit(self.allocator);

        var dit = self.defs.iterator();
        while (dit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
        }
        self.defs.deinit(self.allocator);
    }

    pub fn define(self: *ContextRegistry, def: ContextDef) !void {
        if (self.defs.getPtr(def.name)) |existing| {
            existing.* = def;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, def.name);
        errdefer self.allocator.free(key_copy);
        var stored = def;
        stored.name = key_copy;
        try self.defs.put(self.allocator, key_copy, stored);
    }

    /// The value of context `name` on every page, from `f(allocator, req)`, which runs when a page reads it. With
    /// `.allow`, `lyn.context(name, ...)` starts with it in the browser too; with `.server_only`, only server code
    /// gets it (`lyn.serverContext`).
    pub fn provide(self: *ContextRegistry, name: []const u8, policy: Policy, comptime f: anytype) !void {
        const Wrapped = struct {
            fn load(allocator: std.mem.Allocator, req: *Request) anyerror![]const u8 {
                const r = f(allocator, req);
                const v = if (comptime @typeInfo(@TypeOf(r)) == .error_union) try r else r;
                return @import("../http/rpc.zig").encodeValue(allocator, v);
            }
        };
        try self.define(.{ .name = name, .policy = policy, .load = Wrapped.load });
    }

    /// What `name` is for this request, for server code: JSON, or null when nothing defines it.
    pub fn valueFor(self: *const ContextRegistry, allocator: std.mem.Allocator, req: *Request, name: []const u8) !?[]const u8 {
        const v = if (self.defs.get(name)) |d| (if (d.load) |f| try f(allocator, req) else self.get(name)) else self.get(name);
        if (@import("trace.zig").current) |t| if (v) |json| t.addContext(name, json);
        return v;
    }

    /// `valueFor`, when its policy lets it go to the browser; `error.ContextIsPrivate` when it doesn't.
    pub fn clientValueFor(self: *const ContextRegistry, allocator: std.mem.Allocator, req: *Request, name: []const u8) !?[]const u8 {
        const def = self.defs.get(name) orelse {
            const v = self.values.get(name) orelse return null;
            return if (self.strict_mode) error.ContextIsPrivate else v;
        };
        switch (def.policy) {
            .server_only, .strict => return error.ContextIsPrivate,
            .allow => return self.valueFor(allocator, req, name),
            .guard => {
                const v = try self.valueFor(allocator, req, name) orelse return null;
                const f = def.guard_fn orelse return error.ContextIsPrivate;
                return if (f(def.guard_ctx, name, v)) v else error.ContextIsPrivate;
            },
        }
    }

    pub fn set(self: *ContextRegistry, name: []const u8, value_json: []const u8) !void {
        const val_copy = try self.allocator.dupe(u8, value_json);
        errdefer self.allocator.free(val_copy);

        if (self.values.getPtr(name)) |existing| {
            self.allocator.free(existing.*);
            existing.* = val_copy;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key_copy);
        try self.values.put(self.allocator, key_copy, val_copy);
    }

    pub fn get(self: *const ContextRegistry, name: []const u8) ?[]const u8 {
        if (self.values.get(name)) |v| return v;
        if (self.defs.get(name)) |d| return d.default_json;
        return null;
    }

    pub fn canExposeToClient(self: *const ContextRegistry, name: []const u8) bool {
        const def = self.defs.get(name) orelse return !self.strict_mode;
        return switch (def.policy) {
            .server_only => false,
            .allow => true,
            .strict => false,
            .guard => if (def.guard_fn) |f| f(def.guard_ctx, name, self.get(name) orelse "null") else false,
        };
    }

    /// Exports only client-permitted shared context entries as a JSON object for `window.__lyn_context`.
    pub fn exportClientJson(self: *const ContextRegistry, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.append(allocator, '{');
        var count: usize = 0;

        var dit = self.defs.iterator();
        while (dit.next()) |e| {
            const name = e.key_ptr.*;
            if (!self.canExposeToClient(name)) continue;
            const val = self.get(name) orelse "null";
            if (count > 0) try out.append(allocator, ',');
            try appendEntry(allocator, &out, name, val);
            count += 1;
        }

        // Also include ad-hoc values when not in strict mode
        if (!self.strict_mode) {
            var vit = self.values.iterator();
            while (vit.next()) |e| {
                const name = e.key_ptr.*;
                if (self.defs.contains(name)) continue;
                if (count > 0) try out.append(allocator, ',');
                try appendEntry(allocator, &out, name, e.value_ptr.*);
                count += 1;
            }
        }

        try out.append(allocator, '}');
        return out.toOwnedSlice(allocator);
    }
};

/// `"name":value` with the name JSON-escaped and a value that isn't valid JSON exported as `null` (H-27).
fn appendEntry(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, val: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(allocator);
    defer w.deinit();
    try std.json.Stringify.value(name, .{}, &w.writer);
    try out.appendSlice(allocator, w.written());
    try out.append(allocator, ':');
    if (try std.json.validate(allocator, val)) {
        try out.appendSlice(allocator, val);
    } else {
        try out.appendSlice(allocator, "null");
    }
}

fn guardNonEmpty(_: ?*anyopaque, _: []const u8, val: []const u8) bool {
    return !std.mem.eql(u8, val, "null") and val.len > 2;
}

test "context policies protect server-only values from client export" {
    const allocator = std.testing.allocator;
    var reg = ContextRegistry.init(allocator);
    defer reg.deinit();

    try reg.define(.{ .name = "db_secret", .policy = .server_only, .default_json = "\"top-secret\"" });
    try reg.define(.{ .name = "theme", .policy = .allow, .default_json = "\"dark\"" });
    try reg.define(.{ .name = "cart", .policy = .guard, .guard_fn = guardNonEmpty });
    try reg.set("cart", "[1,2]");

    const exported = try reg.exportClientJson(allocator);
    defer allocator.free(exported);
    try std.testing.expect(std.mem.indexOf(u8, exported, "db_secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"theme\":\"dark\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"cart\":[1,2]") != null);
}

test "client context export escapes names and drops values that aren't JSON (H-27)" {
    const allocator = std.testing.allocator;
    var reg = ContextRegistry.init(allocator);
    defer reg.deinit();
    try reg.set("a\":1,\"admin", "true");
    try reg.set("b", "1};alert(1);{");
    const json = try reg.exportClientJson(allocator);
    defer allocator.free(json);
    try std.testing.expect(try std.json.validate(allocator, json));
    try std.testing.expect(std.mem.indexOf(u8, json, "alert") == null);
}
