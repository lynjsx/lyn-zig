//! The fields of a JSON body, as the pages of Studio and the Admin Console send them. One of another type is refused by
//! its name: a list isn't text, and nothing is switched on by what isn't `true`.
const std = @import("std");
const Request = @import("request.zig").Request;

/// Why an action isn't done: the status, and the text for whoever asked. Its functions return `error.Refused` after they
/// said why; an arena has the text.
pub const Refusal = struct {
    a: std.mem.Allocator,
    status: u16 = 500,
    message: []const u8 = "Internal Server Error",
    /// Seconds to wait, for a 429
    retry_after: ?i64 = null,
    /// The methods there are, for a 405
    allow: ?[]const u8 = null,

    pub const Error = error{ Refused, OutOfMemory };

    pub fn no(self: *Refusal, status: u16, comptime fmt: []const u8, args: anytype) Error {
        self.status = status;
        self.message = try std.fmt.allocPrint(self.a, fmt, args);
        return error.Refused;
    }

    /// `Allow: GET, HEAD` and the like
    pub fn only(self: *Refusal, methods: []const u8) Error {
        self.allow = methods;
        return self.no(405, "Method Not Allowed", .{});
    }
};

pub const Fields = struct {
    a: std.mem.Allocator,
    refusal: *Refusal,
    map: std.json.ObjectMap,

    /// An empty body has no fields. Anything else than an object is a 400.
    pub fn of(req: *const Request, refusal: *Refusal) Refusal.Error!Fields {
        const a = refusal.a;
        if (std.mem.trim(u8, req.body, " \t\r\n").len == 0) return .{ .a = a, .refusal = refusal, .map = .empty };
        const parsed = req.parseJsonBody(a) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return refusal.no(400, "Send a JSON object", .{});
        };
        if (parsed.value != .object) return refusal.no(400, "Send a JSON object", .{});
        return .{ .a = a, .refusal = refusal, .map = parsed.value.object };
    }

    fn wrong(self: Fields, name: []const u8, must: []const u8) Refusal.Error {
        return self.refusal.no(422, "\"{s}\" must {s}", .{ name, must });
    }

    fn get(self: Fields, name: []const u8) ?std.json.Value {
        const v = self.map.get(name) orelse return null;
        return if (v == .null) null else v;
    }

    /// The field as it was sent.
    pub fn sent(self: Fields, name: []const u8) std.json.Value {
        return self.map.get(name) orelse .null;
    }

    /// Text (or a number, as text), as it was sent; empty without one.
    pub fn raw(self: Fields, name: []const u8) Refusal.Error![]const u8 {
        return switch (self.get(name) orelse return "") {
            .string => |s| s,
            .number_string => |s| s,
            .integer => |n| try std.fmt.allocPrint(self.a, "{d}", .{n}),
            .float => |n| try std.fmt.allocPrint(self.a, "{d}", .{n}),
            else => self.wrong(name, "be text"),
        };
    }

    /// The same, without spaces around it.
    pub fn text(self: Fields, name: []const u8) Refusal.Error![]const u8 {
        return std.mem.trim(u8, try self.raw(name), " \t\r\n");
    }

    pub fn textOr(self: Fields, name: []const u8, default: []const u8) Refusal.Error![]const u8 {
        const t = try self.text(name);
        return if (t.len > 0) t else default;
    }

    /// An id, which is compared as text: `7` and `"7"` are the same one, `"7x"` is another. Null without one.
    pub fn id(self: Fields, name: []const u8) Refusal.Error!?[]const u8 {
        const v = self.get(name) orelse return null;
        const t = switch (v) {
            .string => |s| std.mem.trim(u8, s, " \t\r\n"),
            .number_string => |s| s,
            .integer => try self.raw(name),
            else => return self.wrong(name, "be an id: a whole number or text"),
        };
        return if (t.len > 0) t else null;
    }

    /// A whole number, brought between `least` and `most`.
    pub fn number(self: Fields, name: []const u8, default: i64, least: i64, most: i64) Refusal.Error!i64 {
        const v = self.get(name) orelse return default;
        const n: i64 = switch (v) {
            .integer => |n| n,
            .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " "), 10) catch return self.wrong(name, "be a whole number"),
            else => return self.wrong(name, "be a whole number"),
        };
        return std.math.clamp(n, least, most);
    }

    /// Only JSON's `true` switches something on.
    pub fn flag(self: Fields, name: []const u8) Refusal.Error!bool {
        const v = self.get(name) orelse return false;
        return if (v == .bool) v.bool else self.wrong(name, "be true or false");
    }

    /// An object of the app's own, as it is; an empty one without it.
    pub fn object(self: Fields, name: []const u8) Refusal.Error!std.json.ObjectMap {
        const v = self.get(name) orelse return .empty;
        // (PHP's empty map is [])
        if (v == .array and v.array.items.len == 0) return .empty;
        return if (v == .object) v.object else self.wrong(name, "be an object");
    }

    /// The texts of a list, whole numbers as text too, each once and without the empty ones.
    pub fn texts(self: Fields, name: []const u8) Refusal.Error![]const []const u8 {
        const v = self.get(name) orelse return &.{};
        if (v != .array) return self.wrong(name, "be a list");
        var out: std.ArrayList([]const u8) = .empty;
        for (v.array.items) |item| {
            const t: []const u8 = switch (item) {
                .string => |s| std.mem.trim(u8, s, " \t\r\n"),
                .integer => |n| try std.fmt.allocPrint(self.a, "{d}", .{n}),
                else => return self.wrong(name, "hold only texts and whole numbers"),
            };
            if (t.len == 0) continue;
            for (out.items) |have| {
                if (std.mem.eql(u8, have, t)) break;
            } else try out.append(self.a, t);
        }
        return out.items;
    }

    /// Ids of rows that count up from 1.
    pub fn rows(self: Fields, name: []const u8) Refusal.Error![]const i64 {
        const list = try self.texts(name);
        const out = try self.a.alloc(i64, list.len);
        for (list, out) |t, *n| n.* = rowId(t) orelse return self.wrong(name, "hold ids: whole numbers, 1 or more");
        return out;
    }

    /// The id of one such row. Null without one, and for 0.
    pub fn row(self: Fields, name: []const u8) Refusal.Error!?i64 {
        const t = try self.id(name) orelse return null;
        if (std.mem.eql(u8, t, "0")) return null;
        return rowId(t) orelse self.wrong(name, "be an id: a whole number, 1 or more");
    }
};

/// `7`, and not `07`, `+7` or `7x`.
pub fn rowId(text: []const u8) ?i64 {
    if (text.len == 0 or text[0] == '0') return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

const T = std.testing;

fn fieldsOf(body: []const u8, refusal: *Refusal) !Fields {
    var req = try Request.init(refusal.a, "POST", "/");
    req.body = body;
    return Fields.of(&req, refusal);
}

test "a body is an object of fields, each of its own type" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var r: Refusal = .{ .a = arena.allocator() };
    for ([_][]const u8{ "[]", "\"x\"", "7", "null", "{", "{\"a\":1}{", "\xff", "{\"a\":\"\\ud800\"}" ++ "x" }) |bad| {
        try T.expectError(error.Refused, fieldsOf(bad, &r));
        try T.expectEqual(@as(u16, 400), r.status);
        try T.expectEqualStrings("Send a JSON object", r.message);
    }
    try T.expectEqualStrings("", try (try fieldsOf(" \n", &r)).text("name"));

    const f = try fieldsOf(
        \\{"t":" caf\u00e9 \u0000<b> ","n":7,"big":9007199254740993,"huge":123456789012345678901234567890,"half":1.5,"list":["a",1,"a",""],
        \\ "o":{"k":1},"on":true,"off":false,"one":1,"yes":"true","none":null,"ids":[1,"2"],"badids":["7x"],"mixed":[[]],"zero":0,"ea":[]}
    , &r);
    try T.expectEqualStrings("café \x00<b>", try f.text("t"));
    try T.expectEqualStrings("7", try f.text("n"));
    try T.expectEqualStrings("1.5", try f.text("half"));
    try T.expectEqualStrings("9007199254740993", (try f.id("big")).?);
    try T.expectEqualStrings("123456789012345678901234567890", (try f.id("huge")).?);
    try T.expectEqual(@as(?[]const u8, null), try f.id("none"));
    try T.expect(try f.flag("on") and !try f.flag("off") and !try f.flag("none") and !try f.flag("missing"));
    for ([_][]const u8{ "one", "yes", "list", "o" }) |k| {
        try T.expectError(error.Refused, f.flag(k));
        try T.expectEqual(@as(u16, 422), r.status);
        try T.expect(std.mem.indexOf(u8, r.message, k) != null);
    }
    for ([_][]const u8{ "list", "o", "on" }) |k| {
        try T.expectError(error.Refused, f.text(k));
        try T.expectError(error.Refused, f.id(k));
        try T.expectError(error.Refused, f.number(k, 1, 1, 9));
    }
    try T.expectError(error.Refused, f.id("half"));
    try T.expectEqual(@as(i64, 5), try f.number("n", 1, 1, 5));
    try T.expectEqual(@as(i64, 3), try f.number("missing", 3, 1, 5));
    try T.expectError(error.Refused, f.number("t", 3, 1, 5));
    try T.expectEqual(@as(usize, 2), (try f.texts("list")).len);
    try T.expectError(error.Refused, f.texts("mixed"));
    try T.expectError(error.Refused, f.texts("n"));
    try T.expectEqualSlices(i64, &.{ 1, 2 }, try f.rows("ids"));
    try T.expectError(error.Refused, f.rows("badids"));
    try T.expectEqual(@as(?i64, 7), try f.row("n"));
    try T.expectEqual(@as(?i64, null), try f.row("zero"));
    try T.expectError(error.Refused, f.row("t"));
    try T.expectEqual(@as(usize, 1), (try f.object("o")).count());
    try T.expectEqual(@as(usize, 0), (try f.object("ea")).count());
    try T.expectEqual(@as(usize, 0), (try f.object("missing")).count());
    try T.expectError(error.Refused, f.object("list"));
    try T.expect(f.sent("n") == .integer and f.sent("missing") == .null);
    try T.expectEqual(@as(?i64, null), rowId("07"));
    try T.expectEqual(@as(?i64, null), rowId("99999999999999999999"));
}
