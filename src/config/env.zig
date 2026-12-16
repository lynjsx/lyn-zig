//! Zero-dependency `.env` loader (quotes, `export`, `${VAR:-default}`, secret redaction)
//! and dot-notation hierarchical `Config` store.
const std = @import("std");

pub const Env = struct {
    allocator: std.mem.Allocator,
    vars: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Env {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Env) void {
        var it = self.vars.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.vars.deinit(self.allocator);
    }

    pub fn loadFile(self: *Env, io: std.Io, path: []const u8) !void {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(1024 * 1024)) catch return;
        defer self.allocator.free(bytes);
        try self.parse(bytes);
    }

    pub fn parse(self: *Env, content: []const u8) !void {
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            var line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (std.mem.startsWith(u8, line, "export ")) {
                line = std.mem.trimStart(u8, line[7..], " \t");
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0) continue;

            var raw_val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            var val_buf: std.ArrayList(u8) = .empty;
            defer val_buf.deinit(self.allocator);

            if (raw_val.len >= 2 and raw_val[0] == '"' and raw_val[raw_val.len - 1] == '"') {
                const inner = raw_val[1 .. raw_val.len - 1];
                var i: usize = 0;
                while (i < inner.len) : (i += 1) {
                    if (inner[i] == '\\' and i + 1 < inner.len) {
                        i += 1;
                        switch (inner[i]) {
                            'n' => try val_buf.append(self.allocator, '\n'),
                            'r' => try val_buf.append(self.allocator, '\r'),
                            't' => try val_buf.append(self.allocator, '\t'),
                            '"' => try val_buf.append(self.allocator, '"'),
                            '\\' => try val_buf.append(self.allocator, '\\'),
                            else => try val_buf.append(self.allocator, inner[i]),
                        }
                    } else {
                        try val_buf.append(self.allocator, inner[i]);
                    }
                }
            } else if (raw_val.len >= 2 and raw_val[0] == '\'' and raw_val[raw_val.len - 1] == '\'') {
                try val_buf.appendSlice(self.allocator, raw_val[1 .. raw_val.len - 1]);
            } else {
                // Strip unquoted trailing comment ` # ...`
                if (std.mem.indexOf(u8, raw_val, " #")) |cidx| {
                    raw_val = std.mem.trimEnd(u8, raw_val[0..cidx], " \t");
                }
                try val_buf.appendSlice(self.allocator, raw_val);
            }

            const expanded = try self.expandVars(val_buf.items);
            defer self.allocator.free(expanded);
            try self.set(key, expanded);
        }
    }

    fn expandVars(self: *const Env, input: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        var i: usize = 0;
        while (i < input.len) {
            if (input[i] == '$' and i + 1 < input.len and input[i + 1] == '{') {
                if (std.mem.indexOfScalarPos(u8, input, i + 2, '}')) |close| {
                    const expr = input[i + 2 .. close];
                    if (std.mem.indexOf(u8, expr, ":-")) |sep| {
                        const vname = expr[0..sep];
                        const def = expr[sep + 2 ..];
                        const resolved = self.get(vname) orelse "";
                        try out.appendSlice(self.allocator, if (resolved.len > 0) resolved else def);
                    } else {
                        if (self.get(expr)) |resolved| {
                            try out.appendSlice(self.allocator, resolved);
                        }
                    }
                    i = close + 1;
                    continue;
                }
            }
            try out.append(self.allocator, input[i]);
            i += 1;
        }
        return out.toOwnedSlice(self.allocator);
    }

    pub fn set(self: *Env, key: []const u8, val: []const u8) !void {
        const vcopy = try self.allocator.dupe(u8, val);
        errdefer self.allocator.free(vcopy);
        if (self.vars.getPtr(key)) |existing| {
            self.allocator.free(existing.*);
            existing.* = vcopy;
            return;
        }
        const kcopy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(kcopy);
        try self.vars.put(self.allocator, kcopy, vcopy);
    }

    pub fn get(self: *const Env, key: []const u8) ?[]const u8 {
        return self.vars.get(key);
    }

    pub fn getOr(self: *const Env, key: []const u8, default_val: []const u8) []const u8 {
        return self.get(key) orelse default_val;
    }

    pub fn getInt(self: *const Env, key: []const u8, default_val: i64) i64 {
        const v = self.get(key) orelse return default_val;
        return std.fmt.parseInt(i64, v, 10) catch default_val;
    }

    pub fn getFloat(self: *const Env, key: []const u8, default_val: f64) f64 {
        const v = self.get(key) orelse return default_val;
        return std.fmt.parseFloat(f64, v) catch default_val;
    }

    pub fn getBool(self: *const Env, key: []const u8, default_val: bool) bool {
        const v = self.get(key) orelse return default_val;
        if (std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "yes")) return true;
        if (std.ascii.eqlIgnoreCase(v, "false") or std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "no")) return false;
        return default_val;
    }

    pub fn require(self: *const Env, key: []const u8) ![]const u8 {
        const v = self.get(key) orelse return error.MissingRequiredEnvVar;
        if (v.len == 0) return error.MissingRequiredEnvVar;
        return v;
    }

    pub fn isSecretKey(key: []const u8) bool {
        var upper_buf: [128]u8 = undefined;
        const n = @min(key.len, upper_buf.len);
        for (key[0..n], 0..) |c, i| upper_buf[i] = std.ascii.toUpper(c);
        const up = upper_buf[0..n];
        const needles = [_][]const u8{ "SECRET", "PASSWORD", "PASS", "TOKEN", "KEY", "PRIVATE", "CREDENTIAL", "DSN", "AUTH" };
        for (needles) |needle| {
            if (std.mem.indexOf(u8, up, needle) != null) return true;
        }
        return false;
    }

    pub fn maskedValue(key: []const u8, val: []const u8) []const u8 {
        if (isSecretKey(key) and val.len > 0) return "••••••••";
        return val;
    }
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    entries: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Config {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Config) void {
        var it = self.entries.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn set(self: *Config, dot_key: []const u8, val: []const u8) !void {
        const vcopy = try self.allocator.dupe(u8, val);
        errdefer self.allocator.free(vcopy);
        if (self.entries.getPtr(dot_key)) |existing| {
            self.allocator.free(existing.*);
            existing.* = vcopy;
            return;
        }
        const kcopy = try self.allocator.dupe(u8, dot_key);
        errdefer self.allocator.free(kcopy);
        try self.entries.put(self.allocator, kcopy, vcopy);
    }

    pub fn get(self: *const Config, dot_key: []const u8) ?[]const u8 {
        return self.entries.get(dot_key);
    }

    pub fn getOr(self: *const Config, dot_key: []const u8, default_val: []const u8) []const u8 {
        return self.get(dot_key) orelse default_val;
    }
};

test "env parsing, interpolation, typed getters, and secret masking" {
    const allocator = std.testing.allocator;
    var env = Env.init(allocator);
    defer env.deinit();

    try env.parse(
        \\# App settings
        \\export APP_NAME="Lyn Zig"
        \\APP_PORT=8080 # default port
        \\APP_DEBUG=true
        \\APP_URL="http://127.0.0.1:${APP_PORT:-3000}"
        \\FALLBACK=${MISSING_VAR:-default_val}
        \\DB_PASSWORD=super-secret-value
    );

    try std.testing.expectEqualStrings("Lyn Zig", env.get("APP_NAME").?);
    try std.testing.expectEqual(@as(i64, 8080), env.getInt("APP_PORT", 3000));
    try std.testing.expect(env.getBool("APP_DEBUG", false));
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", env.get("APP_URL").?);
    try std.testing.expectEqualStrings("default_val", env.get("FALLBACK").?);
    try std.testing.expectEqualStrings("••••••••", Env.maskedValue("DB_PASSWORD", env.get("DB_PASSWORD").?));
    try std.testing.expectEqualStrings("Lyn Zig", Env.maskedValue("APP_NAME", env.get("APP_NAME").?));
}
