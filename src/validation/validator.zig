//! Declarative Request & Payload Validator returning HTTP 422 structured field errors.
//! Fails closed on unknown validation rules (`error.UnknownValidationRule`) and returns
//! only explicitly validated keys (preventing mass-assignment vulnerabilities).
const std = @import("std");

pub const FieldSpec = struct {
    name: []const u8,
    value: ?[]const u8,
};

pub const RuleSpec = struct {
    field: []const u8,
    rules: []const u8, // pipe-delimited, e.g. "required|string|min:2|max:120"
};

pub const FieldError = struct {
    field: []const u8,
    message: []u8,
};

pub const ValidationOutcome = struct {
    allocator: std.mem.Allocator,
    validated: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    errors: std.ArrayList(FieldError) = .empty,

    pub fn deinit(self: *ValidationOutcome) void {
        self.validated.deinit(self.allocator);
        for (self.errors.items) |e| self.allocator.free(e.message);
        self.errors.deinit(self.allocator);
    }

    pub fn ok(self: *const ValidationOutcome) bool {
        return self.errors.items.len == 0;
    }

    pub fn toErrorJson(self: *const ValidationOutcome, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("error");
        try jw.write("Validation failed");
        try jw.objectField("errors");
        try jw.beginObject();
        for (self.errors.items) |e| {
            try jw.objectField(e.field);
            try jw.write(e.message);
        }
        try jw.endObject();
        try jw.endObject();
        return out.toOwnedSlice();
    }
};

pub const ValidateError = error{
    UnknownValidationRule,
    OutOfMemory,
};

pub fn validate(
    allocator: std.mem.Allocator,
    data: []const FieldSpec,
    rules: []const RuleSpec,
) ValidateError!ValidationOutcome {
    var outcome = ValidationOutcome{ .allocator = allocator };
    errdefer outcome.deinit();

    var data_map: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    defer data_map.deinit(allocator);
    for (data) |item| {
        try data_map.put(allocator, item.name, item.value);
    }

    for (rules) |rs| {
        const raw_opt = data_map.get(rs.field) orelse null;
        const val = if (raw_opt) |s| s else "";
        const is_missing = raw_opt == null or std.mem.trim(u8, val, " \t\r\n").len == 0;

        var is_nullable = false;
        var is_numeric_field = false;
        {
            var pre = std.mem.splitScalar(u8, rs.rules, '|');
            while (pre.next()) |r| {
                const tr = std.mem.trim(u8, r, " \t");
                if (std.mem.eql(u8, tr, "nullable")) is_nullable = true;
                if (std.mem.eql(u8, tr, "int") or std.mem.eql(u8, tr, "integer") or std.mem.eql(u8, tr, "numeric")) {
                    is_numeric_field = true;
                }
            }
        }

        var field_ok = true;
        var rit = std.mem.splitScalar(u8, rs.rules, '|');
        while (rit.next()) |raw_rule| {
            const rule = std.mem.trim(u8, raw_rule, " \t");
            if (rule.len == 0) continue;

            const colon = std.mem.indexOfScalar(u8, rule, ':');
            const rname = if (colon) |c| rule[0..c] else rule;
            const rarg = if (colon) |c| rule[c + 1 ..] else "";

            if (std.mem.eql(u8, rname, "nullable")) continue;
            if (std.mem.eql(u8, rname, "required")) {
                if (is_missing) {
                    try addErr(&outcome, rs.field, "{s} is required", .{rs.field});
                    field_ok = false;
                    break;
                }
                continue;
            }
            if (is_missing and is_nullable) continue;
            if (is_missing) continue;

            if (std.mem.eql(u8, rname, "string")) {
                // always string in FieldSpec
            } else if (std.mem.eql(u8, rname, "int") or std.mem.eql(u8, rname, "integer")) {
                if (!isInteger(val)) {
                    try addErr(&outcome, rs.field, "{s} must be an integer", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "numeric")) {
                if (parseDecimal(val) == null) {
                    try addErr(&outcome, rs.field, "{s} must be numeric", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "bool") or std.mem.eql(u8, rname, "boolean")) {
                const valid = std.ascii.eqlIgnoreCase(val, "true") or
                    std.ascii.eqlIgnoreCase(val, "false") or
                    std.mem.eql(u8, val, "1") or std.mem.eql(u8, val, "0");
                if (!valid) {
                    try addErr(&outcome, rs.field, "{s} must be a boolean", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "email")) {
                if (!isValidEmail(val)) {
                    try addErr(&outcome, rs.field, "{s} must be a valid email address", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "url")) {
                if (!isHttpUrl(val)) {
                    try addErr(&outcome, rs.field, "{s} must be a valid http(s) URL", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "alpha")) {
                var ok = true;
                for (val) |c| if (!std.ascii.isAlphabetic(c)) {
                    ok = false;
                    break;
                };
                if (!ok) {
                    try addErr(&outcome, rs.field, "{s} may only contain letters", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "alpha_num")) {
                var ok = true;
                for (val) |c| if (!std.ascii.isAlphanumeric(c)) {
                    ok = false;
                    break;
                };
                if (!ok) {
                    try addErr(&outcome, rs.field, "{s} may only contain letters and digits", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "uuid")) {
                if (!isValidUuid(val)) {
                    try addErr(&outcome, rs.field, "{s} must be a valid UUID", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "date")) {
                if (!isValidIsoDate(val)) {
                    try addErr(&outcome, rs.field, "{s} must be a valid YYYY-MM-DD date", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "min")) {
                const limit = std.fmt.parseFloat(f64, rarg) catch return error.UnknownValidationRule;
                if (is_numeric_field) {
                    // NaN, inf and non-decimal forms fail instead of passing every comparison (H-23)
                    const num = parseDecimal(val) orelse {
                        try addErr(&outcome, rs.field, "{s} must be numeric", .{rs.field});
                        field_ok = false;
                        break;
                    };
                    if (num < limit) {
                        try addErr(&outcome, rs.field, "{s} must be at least {s}", .{ rs.field, rarg });
                        field_ok = false;
                        break;
                    }
                } else if (@as(f64, @floatFromInt(val.len)) < limit) {
                    try addErr(&outcome, rs.field, "{s} must be at least {s} characters", .{ rs.field, rarg });
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "max")) {
                const limit = std.fmt.parseFloat(f64, rarg) catch return error.UnknownValidationRule;
                if (is_numeric_field) {
                    const num = parseDecimal(val) orelse {
                        try addErr(&outcome, rs.field, "{s} must be numeric", .{rs.field});
                        field_ok = false;
                        break;
                    };
                    if (num > limit) {
                        try addErr(&outcome, rs.field, "{s} must not exceed {s}", .{ rs.field, rarg });
                        field_ok = false;
                        break;
                    }
                } else if (@as(f64, @floatFromInt(val.len)) > limit) {
                    try addErr(&outcome, rs.field, "{s} must not exceed {s} characters", .{ rs.field, rarg });
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "between")) {
                const comma = std.mem.indexOfScalar(u8, rarg, ',') orelse return error.UnknownValidationRule;
                const lo = std.fmt.parseFloat(f64, rarg[0..comma]) catch return error.UnknownValidationRule;
                const hi = std.fmt.parseFloat(f64, rarg[comma + 1 ..]) catch return error.UnknownValidationRule;
                const measure = if (is_numeric_field) (parseDecimal(val) orelse {
                    try addErr(&outcome, rs.field, "{s} must be numeric", .{rs.field});
                    field_ok = false;
                    break;
                }) else @as(f64, @floatFromInt(val.len));
                if (measure < lo or measure > hi) {
                    try addErr(&outcome, rs.field, "{s} must be between {s}", .{ rs.field, rarg });
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "in")) {
                var matched = false;
                var opts = std.mem.splitScalar(u8, rarg, ',');
                while (opts.next()) |opt| {
                    if (std.mem.eql(u8, val, std.mem.trim(u8, opt, " \t"))) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) {
                    try addErr(&outcome, rs.field, "{s} must be one of: {s}", .{ rs.field, rarg });
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "not_in")) {
                var opts = std.mem.splitScalar(u8, rarg, ',');
                while (opts.next()) |opt| {
                    if (std.mem.eql(u8, val, std.mem.trim(u8, opt, " \t"))) {
                        try addErr(&outcome, rs.field, "{s} contains a disallowed value", .{rs.field});
                        field_ok = false;
                        break;
                    }
                }
                if (!field_ok) break;
            } else if (std.mem.eql(u8, rname, "confirmed")) {
                const conf_key = try std.fmt.allocPrint(allocator, "{s}_confirmation", .{rs.field});
                defer allocator.free(conf_key);
                const conf_val = (data_map.get(conf_key) orelse null) orelse "";
                if (!std.mem.eql(u8, val, conf_val)) {
                    try addErr(&outcome, rs.field, "{s} confirmation does not match", .{rs.field});
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "starts_with")) {
                if (!std.mem.startsWith(u8, val, rarg)) {
                    try addErr(&outcome, rs.field, "{s} must start with {s}", .{ rs.field, rarg });
                    field_ok = false;
                    break;
                }
            } else if (std.mem.eql(u8, rname, "ends_with")) {
                if (!std.mem.endsWith(u8, val, rarg)) {
                    try addErr(&outcome, rs.field, "{s} must end with {s}", .{ rs.field, rarg });
                    field_ok = false;
                    break;
                }
            } else {
                // Fail-closed: unknown rule name never silently passes
                return error.UnknownValidationRule;
            }
        }

        if (field_ok and raw_opt != null) {
            try outcome.validated.put(allocator, rs.field, val);
        }
    }

    return outcome;
}

fn addErr(outcome: *ValidationOutcome, field: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const msg = try std.fmt.allocPrint(outcome.allocator, fmt, args);
    try outcome.errors.append(outcome.allocator, .{ .field = field, .message = msg });
}

/// A whole number that an `i64` holds, in digits only (Zig's own parser takes `1_000` too).
fn isInteger(s: []const u8) bool {
    if (std.mem.indexOfScalar(u8, s, '_') != null) return false;
    _ = std.fmt.parseInt(i64, s, 10) catch return false;
    return true;
}

/// `http://` or `https://` with a host, and no space or control character: a line break that was pasted with an address
/// isn't part of it.
fn isHttpUrl(s: []const u8) bool {
    const rest = for ([_][]const u8{ "http://", "https://" }) |scheme| {
        if (std.mem.startsWith(u8, s, scheme)) break s[scheme.len..];
    } else return false;
    for (rest) |c| if (c <= ' ' or c == 0x7f) return false;
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/\\?#") orelse rest.len];
    const host = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
    return host.len > 0 and host[0] != ':';
}

/// One address as people type it: `local@domain`, nothing that could be another header line or a second address.
///  - local part: 1 to 64 bytes, no control characters (NUL, CR, LF, tab...), spaces or `"(),:;<>[\]`, and no `@`;
///  - domain: dot-separated labels of letters, digits, `-` (not first or last) or UTF-8 (international names), each 1
///    to 63 bytes, at least two of them;
///  - 254 bytes at most in all.
fn isValidEmail(s: []const u8) bool {
    if (s.len > 254) return false;
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    const local = s[0..at];
    const domain = s[at + 1 ..];
    if (local.len == 0 or local.len > 64) return false;
    for (local) |c| {
        if (c < 0x21 or c == 0x7f) return false;
        if (std.mem.indexOfScalar(u8, "\"(),:;<>@[\\]", c) != null) return false;
    }
    if (local[0] == '.' or local[local.len - 1] == '.' or std.mem.indexOf(u8, local, "..") != null) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    var count: usize = 0;
    while (labels.next()) |label| : (count += 1) {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c >= 0x80)) return false;
    }
    return count >= 2 and std.unicode.utf8ValidateSlice(s);
}

fn isValidUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) {
            if (c != '-') return false;
        } else if (!std.ascii.isHex(c)) {
            return false;
        }
    }
    return true;
}

/// A plain finite decimal (`-12`, `3.5`, `1e3`): no NaN, inf, hex or underscores.
pub fn parseDecimal(s: []const u8) ?f64 {
    if (s.len == 0 or s.len > 64) return null;
    var i: usize = 0;
    if (s[i] == '+' or s[i] == '-') i += 1;
    const int_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    var digits = i - int_start;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        digits += i - frac_start;
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == exp_start) return null;
    }
    if (i != s.len) return null;
    const f = std.fmt.parseFloat(f64, s) catch return null;
    if (std.math.isNan(f) or std.math.isInf(f)) return null;
    return f;
}

/// A real calendar date `YYYY-MM-DD` (year 1900 or later): `2000-02-30` and `2023-02-29` are not.
fn isValidIsoDate(s: []const u8) bool {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return false;
    for (s, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return false;
    const y = std.fmt.parseInt(u16, s[0..4], 10) catch return false;
    const m = std.fmt.parseInt(u8, s[5..7], 10) catch return false;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return false;
    if (y < 1900 or m < 1 or m > 12 or d < 1) return false;
    const leap = (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
    const days = [_]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return d <= days[m - 1];
}

test "validator enforces rules, returns only validated keys, and fails closed on unknown rule" {
    const allocator = std.testing.allocator;
    var ok_res = try validate(allocator, &.{
        .{ .name = "email", .value = "ada@lynjsx.com" },
        .{ .name = "age", .value = "28" },
        .{ .name = "role", .value = "admin" },
        .{ .name = "extra_untrusted", .value = "hack" },
    }, &.{
        .{ .field = "email", .rules = "required|email" },
        .{ .field = "age", .rules = "required|int|min:18|max:120" },
        .{ .field = "role", .rules = "required|in:member,lead,admin" },
    });
    defer ok_res.deinit();
    try std.testing.expect(ok_res.ok());
    try std.testing.expectEqualStrings("ada@lynjsx.com", ok_res.validated.get("email").?);
    try std.testing.expect(ok_res.validated.get("extra_untrusted") == null);

    var bad_res = try validate(allocator, &.{
        .{ .name = "email", .value = "not-an-email" },
        .{ .name = "age", .value = "12" },
    }, &.{
        .{ .field = "email", .rules = "required|email" },
        .{ .field = "age", .rules = "required|int|min:18" },
    });
    defer bad_res.deinit();
    try std.testing.expect(!bad_res.ok());
    const err_json = try bad_res.toErrorJson(allocator);
    defer allocator.free(err_json);
    try std.testing.expect(std.mem.indexOf(u8, err_json, "\"email\"") != null);

    try std.testing.expectError(error.UnknownValidationRule, validate(allocator, &.{
        .{ .name = "x", .value = "1" },
    }, &.{
        .{ .field = "x", .rules = "nonexistent_rule" },
    }));
}

test "numeric rules refuse NaN, inf and non-decimal forms (H-23)" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "nan", "NaN", "inf", "-inf", "1e999", "0x10", "1_000" }) |v| {
        var r = try validate(allocator, &.{.{ .name = "qty", .value = v }}, &.{.{ .field = "qty", .rules = "numeric|min:1|max:10" }});
        defer r.deinit();
        try std.testing.expect(!r.ok());
        var b = try validate(allocator, &.{.{ .name = "qty", .value = v }}, &.{.{ .field = "qty", .rules = "numeric|between:1,10" }});
        defer b.deinit();
        try std.testing.expect(!b.ok());
    }
    var ok = try validate(allocator, &.{.{ .name = "qty", .value = "2.5" }}, &.{.{ .field = "qty", .rules = "numeric|min:1|max:10" }});
    defer ok.deinit();
    try std.testing.expect(ok.ok());
}

test "email refuses control characters and odd shapes, date refuses days that don't exist (DC-27)" {
    for ([_][]const u8{ "\x00@y.io", "a\x00b@y.io", "a\r\nBcc: x@evil.io@y.io", "a b@y.io", "\t@y.io", "a@y\x00.io", "a@y.io\n", "a@b@y.io", "a@y", "a@.io", "a@y..io", "a@-y.io", "<a>@y.io", ".a@y.io", "a..b@y.io", "a@y.io\xff" }) |bad| {
        try std.testing.expect(!isValidEmail(bad));
    }
    for ([_][]const u8{ "ada@lynjsx.com", "first.last+tag@mail.example.co.uk", "o'brien@x-y.io", "user@b\xc3\xbccher.de" }) |good| {
        try std.testing.expect(isValidEmail(good));
    }
    for ([_][]const u8{ "2000-02-30", "2023-02-29", "1900-02-29", "2024-04-31", "2024-13-01", "2024-00-10", "2024-01-00", "+024-01-01", "2024-1-01", "1899-12-31" }) |bad| {
        try std.testing.expect(!isValidIsoDate(bad));
    }
    for ([_][]const u8{ "2000-02-29", "2024-02-29", "2023-12-31", "1900-01-01" }) |good| {
        try std.testing.expect(isValidIsoDate(good));
    }
}

test "no rule takes a value with a line break before or after it" {
    const a = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "email", "a@b.example" },
        .{ "url", "https://b.example/x" },
        .{ "alpha", "abc" },
        .{ "alpha_num", "a1" },
        .{ "uuid", "0f8fad5b-d9cb-469f-a165-70867728950e" },
        .{ "int", "12" },
        .{ "integer", "-12" },
        .{ "numeric", "1.5" },
        .{ "bool", "true" },
        .{ "boolean", "0" },
        .{ "date", "2026-12-23" },
        .{ "in:a,b", "b" },
    }) |case| {
        for ([_][2][]const u8{ .{ "", "" }, .{ "", "\n" }, .{ "", "\r\n" }, .{ "\n", "" }, .{ "", " " }, .{ "", "\x00" } }) |around| {
            const value = try std.mem.concat(a, u8, &.{ around[0], case[1], around[1] });
            defer a.free(value);
            errdefer std.debug.print("{s}: {f}\n", .{ case[0], std.json.fmt(value, .{}) });
            var got = try validate(a, &.{.{ .name = "x", .value = value }}, &.{.{ .field = "x", .rules = case[0] }});
            defer got.deinit();
            try std.testing.expectEqual(value.len == case[1].len, got.ok());
            // What isn't valid isn't handed on
            try std.testing.expectEqual(got.ok(), got.validated.contains("x"));
        }
    }
}

test "url wants a host, and int wants digits" {
    for ([_][]const u8{ "https://b.example", "http://localhost:8080/a?b=c#d", "https://ada:pw@b.example/", "http://[::1]/", "https://b\u{fc}cher.example/\u{fc}", "http://b.example?x" }) |good| try std.testing.expect(isHttpUrl(good));
    for ([_][]const u8{ "", "http://", "https:///x", "https://?x", "https://#x", "https://:80/", "https://ada@", "https://ada@:80", "https://\\\\b.example", "https:/b.example", "//b.example", "javascript:alert(1)//http://b.example", "https://b.example/a b", "https://b.example/\tx", "https://b.example\x7f" }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try std.testing.expect(!isHttpUrl(bad));
    }
    for ([_][]const u8{ "0", "-1", "+5", "9223372036854775807", "-9223372036854775808" }) |good| try std.testing.expect(isInteger(good));
    for ([_][]const u8{ "", "-", "1_000", "1.0", "1e3", "0x10", "9223372036854775808", "\u{661}" }) |bad| try std.testing.expect(!isInteger(bad));
}

test "each rule: what it takes, and what it says about the rest" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "required", "x", "" },
        .{ "required", null, "f is required" },
        .{ "required", " \t\r\n", "f is required" },
        .{ "nullable|int", null, "" },
        .{ "nullable|int", "", "" },
        .{ "nullable|int", "x", "f must be an integer" },
        .{ "int", null, "" }, // (only `required` asks for one)
        .{ "string| | min:2 ", "ab", "" },
        .{ "string|min:3", "ab", "f must be at least 3 characters" },
        .{ "max:2", "abc", "f must not exceed 2 characters" },
        .{ "between:2,3", "abcd", "f must be between 2,3" },
        .{ "between:2,3", "ab", "" },
        .{ "int|min:18", "17", "f must be at least 18" },
        .{ "int|min:18|max:18", "18", "" },
        .{ "int|max:18", "19", "f must not exceed 18" },
        .{ "integer|between:-1,1", "2", "f must be between -1,1" },
        .{ "integer|between:-1,1", "-1", "" },
        .{ "numeric", "1.5", "" },
        .{ "numeric", "abc", "f must be numeric" },
        .{ "min:1|numeric", "abc", "f must be numeric" },
        .{ "max:1|numeric", "abc", "f must be numeric" },
        .{ "between:1,2|numeric", "abc", "f must be numeric" },
        .{ "bool", "TRUE", "" },
        .{ "boolean", "yes", "f must be a boolean" },
        .{ "email", "ada@b.example", "" },
        .{ "email", "ada", "f must be a valid email address" },
        .{ "url", "http://b.example", "" },
        .{ "url", "b.example", "f must be a valid http(s) URL" },
        .{ "alpha", "ab", "" },
        .{ "alpha", "a1", "f may only contain letters" },
        .{ "alpha_num", "a1", "" },
        .{ "alpha_num", "a-1", "f may only contain letters and digits" },
        .{ "uuid", "0F8FAD5B-d9cb-469f-a165-70867728950e", "" },
        .{ "uuid", "0f8fad5b-d9cb-469f-a165-7086772895", "f must be a valid UUID" },
        .{ "uuid", "0f8fad5b_d9cb-469f-a165-70867728950e", "f must be a valid UUID" },
        .{ "uuid", "0f8fad5g-d9cb-469f-a165-70867728950e", "f must be a valid UUID" },
        .{ "date", "2024-02-29", "" },
        .{ "date", "2025-02-29", "f must be a valid YYYY-MM-DD date" },
        .{ "in:draft, live", "live", "" },
        .{ "in:draft, live", "Live", "f must be one of: draft, live" },
        .{ "not_in:admin, root", "ada", "" },
        .{ "not_in:admin, root", "root", "f contains a disallowed value" },
        .{ "confirmed", "same", "" },
        .{ "confirmed", "other", "f confirmation does not match" },
        .{ "starts_with:NL", "NL123", "" },
        .{ "starts_with:NL", "BE123", "f must start with NL" },
        .{ "ends_with:.pdf", "a.pdf", "" },
        .{ "ends_with:.pdf", "a.pdf.exe", "f must end with .pdf" },
        // The first rule that isn't met speaks, and only that one
        .{ "required|min:9|email", "x", "f must be at least 9 characters" },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] orelse "null" });
        var got = try validate(a, &.{ .{ .name = "f", .value = case[1] }, .{ .name = "f_confirmation", .value = "same" }, .{ .name = "other", .value = "x" } }, &.{.{ .field = "f", .rules = case[0] }});
        defer got.deinit();
        try std.testing.expectEqualStrings(case[2], if (got.ok()) "" else got.errors.items[0].message);
        try std.testing.expect(got.errors.items.len < 2);
        // Only what was asked for and is right is handed on
        try std.testing.expectEqual(got.ok() and case[1] != null, got.validated.contains("f"));
        try std.testing.expect(!got.validated.contains("other"));
    }
    // A rule that can't be read never passes
    for ([_][]const u8{ "min:x", "max:", "between:1", "between:a,2", "between:1,b", "emial" }) |rule| {
        try std.testing.expectError(error.UnknownValidationRule, validate(a, &.{.{ .name = "f", .value = "abc" }}, &.{.{ .field = "f", .rules = rule }}));
    }
}
