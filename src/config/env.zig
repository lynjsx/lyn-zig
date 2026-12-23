//! Zero-dependency `.env` loader (quotes, `export`, `${VAR:-default}`, secret redaction)
//! and dot-notation hierarchical `Config` store.
const std = @import("std");

pub const Env = struct {
    allocator: std.mem.Allocator,
    vars: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    /// The file is there but can't be read: it may say that this is production, so it counts as production
    unreadable: bool = false,
    /// The first line that isn't UTF-8 text, or 0. The others are read, but such a file never means development
    odd_line: usize = 0,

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

    pub const max_file = 1024 * 1024;

    /// Reads a `.env` file; none is fine. One that is there and can't be read (no right to, a folder, over 1 MB, not
    /// text in UTF-8 such as UTF-16) is `error.EnvUnreadable`: nobody knows then whether this is production.
    pub fn loadFile(self: *Env, io: std.Io, path: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        const bytes = cwd.readFileAlloc(io, path, self.allocator, .limited(max_file)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // (a link to a file that is gone isn't "no file")
            if (err == error.FileNotFound or err == error.NotDir) if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |_| {} else |_| return;
            self.unreadable = true;
            return error.EnvUnreadable;
        };
        defer self.allocator.free(bytes);
        try self.parse(bytes);
    }

    /// `loadFile` for a command or a server: false when it can't go on, and `out` has the reason.
    pub fn loadOrTell(self: *Env, io: std.Io, path: []const u8, out: *std.Io.Writer) !bool {
        self.loadFile(io, path) catch |err| {
            if (err != error.EnvUnreadable) return err;
            try out.print("{s} is there but can't be read as text in UTF-8 of at most 1 MB. It may say that this is production, so nothing is started.\n", .{path});
            return false;
        };
        return true;
    }

    pub fn parse(self: *Env, text: []const u8) !void {
        const content = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
        if (std.mem.indexOfScalar(u8, content, 0) != null or std.mem.startsWith(u8, content, "\xFF\xFE") or std.mem.startsWith(u8, content, "\xFE\xFF")) {
            self.unreadable = true;
            return error.EnvUnreadable;
        }
        var lines = std.mem.splitScalar(u8, content, '\n');
        var number: usize = 0;
        while (lines.next()) |raw_line| {
            number += 1;
            if (self.odd_line == 0 and !std.unicode.utf8ValidateSlice(raw_line)) self.odd_line = number;
            var line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (std.mem.startsWith(u8, line, "export ") or std.mem.startsWith(u8, line, "export\t")) {
                line = std.mem.trimStart(u8, line[7..], " \t");
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0) continue;

            const raw_val = withoutComment(line[eq + 1 ..]);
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
                try val_buf.appendSlice(self.allocator, raw_val);
            }

            const expanded = try self.expandVars(val_buf.items);
            defer self.allocator.free(expanded);
            try self.set(key, expanded);
        }
    }

    /// The value of a line: up to the comment, which begins with a `#` after a space or a tab, or after the closing
    /// quote. In quotes a `#` is a character like any other.
    fn withoutComment(after: []const u8) []const u8 {
        const v = std.mem.trimStart(u8, after, " \t");
        if (v.len > 0 and (v[0] == '"' or v[0] == '\'')) if (closingQuote(v)) |end| {
            const rest = std.mem.trimStart(u8, v[end + 1 ..], " \t");
            if (rest.len == 0 or rest[0] == '#') return v[0 .. end + 1];
            // (`{"a": "b"}` in double quotes, say)
            if (v[v.len - 1] == v[0]) return v;
        };
        for (after, 0..) |c, i| if (c == '#' and i > 0 and (after[i - 1] == ' ' or after[i - 1] == '\t')) return std.mem.trim(u8, after[0..i], " \t");
        return std.mem.trim(u8, after, " \t");
    }

    fn closingQuote(v: []const u8) ?usize {
        var i: usize = 1;
        while (i < v.len) : (i += 1) {
            if (v[i] == '\\' and v[0] == '"') i += 1 else if (v[i] == v[0]) return i;
        }
        return null;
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

    /// Studio's view of a value: a secret's middle hidden (`sk_l••••••••3f9a`), anything else as is. The caller
    /// frees the result. `masked` says whether it was hidden; the full value is only sent when asked for.
    pub fn partlyMaskedValue(allocator: std.mem.Allocator, key: []const u8, val: []const u8) !struct { value: []u8, masked: bool } {
        if (isSecretKey(key) and val.len > 0) return .{ .value = try maskMiddle(allocator, val), .masked = true };
        return .{ .value = try allocator.dupe(u8, val), .masked = false };
    }

    /// Hides the middle of a value, keeping a few characters at each end so two values can be told apart. Values
    /// under 8 characters are hidden whole, so the ends never give most of them away. Counts UTF-8 characters, not
    /// bytes (bytes when the value isn't valid UTF-8). The caller frees the result.
    pub fn maskMiddle(allocator: std.mem.Allocator, val: []const u8) ![]u8 {
        const mark = "••••••••";
        const by_char = std.unicode.utf8ValidateSlice(val);
        const n = if (by_char) std.unicode.utf8CountCodepoints(val) catch val.len else val.len;
        if (n < 8) return allocator.dupe(u8, mark);
        const keep: usize = if (n >= 16) 4 else 2;
        const head = charOffset(val, keep, by_char);
        const tail = charOffset(val, n - keep, by_char);
        return std.mem.concat(allocator, u8, &.{ val[0..head], mark, val[tail..] });
    }

    fn charOffset(s: []const u8, k: usize, by_char: bool) usize {
        if (!by_char) return k;
        var i: usize = 0;
        var c: usize = 0;
        while (c < k) : (c += 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        return i;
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

test "a value of .env ends at its closing quote or before a comment, and a file that can't be read says so" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "V=\"production\" # live", "production" },
        .{ "V='production' # live", "production" },
        .{ "V=\"production\"# live", "production" },
        .{ "V=\"production\"\t# say \"hi\"", "production" },
        .{ "V=production\t# live", "production" },
        .{ "V=production # live\r", "production" },
        .{ "V=production\r", "production" },
        .{ "export\tV = production", "production" },
        .{ "\xEF\xBB\xBFV=production", "production" },
        .{ "V=production# live", "production# live" },
        .{ "V=#ff0000", "#ff0000" },
        .{ "V= # nothing", "" },
        .{ "V=", "" },
        .{ "V=\"a # b\"", "a # b" },
        .{ "V=\"a \\\" # b\" # c", "a \" # b" },
        .{ "V=\"{\"a\": \"b\"}\"", "{\"a\": \"b\"}" },
        .{ "V='it''s' # c", "it''s" },
        .{ "V=\"open # c", "\"open" },
    }) |case| {
        var env = Env.init(std.testing.allocator);
        defer env.deinit();
        try env.parse(case[0]);
        std.testing.expectEqualStrings(case[1], env.get("V") orelse "(none)") catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), env.odd_line);
    }

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir, ".env" });
    defer std.testing.allocator.free(path);
    var said: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer said.deinit();
    const Try = struct {
        fn load(file: []const u8, w: *std.Io.Writer) !struct { bool, bool, usize } {
            var env = Env.init(std.testing.allocator);
            defer env.deinit();
            const went = try env.loadOrTell(std.testing.io, file, w);
            return .{ went, env.unreadable, env.odd_line };
        }
    };
    // No file is fine, and Latin-1 letters are read as they are
    try std.testing.expectEqual(.{ true, false, 0 }, try Try.load(path, &said.writer));
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "A=1\nNAME=Caf\xe9\n" });
    try std.testing.expectEqual(.{ true, false, 2 }, try Try.load(path, &said.writer));
    try std.testing.expectEqualStrings("", said.written());
    for ([_][]const u8{ "\xFF\xFEA\x00P\x00=\x001\x00", "\xFE\xFF\x00A\x00=", "A\x00=\x001\x00", &@as([Env.max_file + 1]u8, @splat('#')) }) |bytes| {
        try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = bytes });
        try std.testing.expectEqual(.{ false, true, 0 }, try Try.load(path, &said.writer));
    }
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "can't be read") != null);
    // A folder of that name, and a link to nothing
    try tmp.dir.deleteFile(io, ".env");
    try tmp.dir.createDirPath(io, ".env");
    try std.testing.expectEqual(.{ false, true, 0 }, try Try.load(path, &said.writer));
    try tmp.dir.deleteDir(io, ".env");
    if (@import("builtin").os.tag == .windows) return;
    try tmp.dir.symLink(io, "gone", ".env", .{});
    try std.testing.expectEqual(.{ false, true, 0 }, try Try.load(path, &said.writer));
}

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

    // Studio's view hides only the middle of a secret, and short values whole
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "sk_live_0123456789abcdef3f9a", "sk_l••••••••3f9a" },
        .{ "abcdefxyyz", "ab••••••••yz" },
        .{ "short", "••••••••" },
        .{ "ééabcdefüü", "éé••••••••üü" }, // multibyte characters are not cut
        .{ "ééééééé", "••••••••" }, // 7 characters, 14 bytes: hidden whole
    }) |case| {
        const got = try Env.maskMiddle(allocator, case[0]);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
    const secret = try Env.partlyMaskedValue(allocator, "DB_PASSWORD", env.get("DB_PASSWORD").?);
    defer allocator.free(secret.value);
    try std.testing.expectEqualStrings("supe••••••••alue", secret.value);
    try std.testing.expect(secret.masked);
    const plain = try Env.partlyMaskedValue(allocator, "APP_NAME", env.get("APP_NAME").?);
    defer allocator.free(plain.value);
    try std.testing.expectEqualStrings("Lyn Zig", plain.value);
    try std.testing.expect(!plain.masked);
}
