//! For tests: compares an answer of Studio or the Admin Console with the contract of all Lyn ports (`shapes.txt`), its names
//! and its types.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const Field = struct { name: []const u8, optional: bool, of: Shape };

const Shape = union(enum) {
    any,
    text,
    number,
    boolean,
    yes,
    nothing,
    is: []const u8,
    list: *const Shape,
    /// The fields, and what those of any other name have
    object: struct { fields: []const Field, others: ?*const Shape },
    either: []const Shape,
};

/// The names, texts and signs of `shapes.txt`, without its comments.
fn words(a: Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, @embedFile("shapes.txt"), '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "#")) continue;
        var rest = std.mem.trimStart(u8, line, " ");
        while (rest.len > 0) {
            var n: usize = 1;
            switch (rest[0]) {
                '"' => n = std.mem.indexOfScalarPos(u8, rest, 1, '"').? + 1,
                '<' => n = std.mem.indexOfScalar(u8, rest, '>').? + 1,
                else => if (std.ascii.isAlphanumeric(rest[0])) while (n < rest.len and (std.ascii.isAlphanumeric(rest[n]) or rest[n] == '_' or rest[n] == '/')) {
                    n += 1;
                },
            }
            try out.append(a, rest[0..n]);
            rest = std.mem.trimStart(u8, rest[n..], " ");
        }
    }
    return out.items;
}

const Reader = struct {
    a: Allocator,
    words: []const []const u8,
    at: usize,

    fn next(self: *Reader) []const u8 {
        self.at += 1;
        return self.words[self.at - 1];
    }

    fn take(self: *Reader, word: []const u8) bool {
        const there = self.at < self.words.len and std.mem.eql(u8, self.words[self.at], word);
        self.at += @intFromBool(there);
        return there;
    }

    fn keep(self: *Reader, s: Shape) !*const Shape {
        const p = try self.a.create(Shape);
        p.* = s;
        return p;
    }

    fn shape(self: *Reader) Allocator.Error!Shape {
        var all: std.ArrayList(Shape) = .empty;
        try all.append(self.a, try self.one());
        while (self.take("|")) try all.append(self.a, try self.one());
        return if (all.items.len == 1) all.items[0] else .{ .either = all.items };
    }

    fn one(self: *Reader) Allocator.Error!Shape {
        const w = self.next();
        for ([_]struct { []const u8, Shape }{ .{ "any", .any }, .{ "string", .text }, .{ "number", .number }, .{ "bool", .boolean }, .{ "true", .yes }, .{ "null", .nothing } }) |x| if (std.mem.eql(u8, x[0], w)) return x[1];
        if (w[0] == '"') return .{ .is = w[1 .. w.len - 1] };
        if (w[0] == '[') {
            const of = try self.keep(try self.shape());
            std.debug.assert(self.take("]"));
            return .{ .list = of };
        }
        std.debug.assert(w[0] == '{');
        var fields: std.ArrayList(Field) = .empty;
        var others: ?*const Shape = null;
        while (!self.take("}")) {
            const name = self.next();
            const optional = self.take("?");
            std.debug.assert(self.take(":"));
            const of = try self.shape();
            if (name[0] == '<') others = try self.keep(of) else try fields.append(self.a, .{ .name = name, .optional = optional, .of = of });
            _ = self.take(",");
        }
        return .{ .object = .{ .fields = fields.items, .others = others } };
    }
};

fn wrong(a: Allocator, v: Value, shape: Shape, at: []const u8) Allocator.Error!?[]const u8 {
    const fits = switch (shape) {
        .any => true,
        .text => v == .string,
        .boolean => v == .bool,
        .yes => v == .bool and v.bool,
        .nothing => v == .null,
        // (JavaScript would round one past 2^53: those are texts)
        .number => (v == .integer and @abs(v.integer) <= 1 << 53) or (v == .float and std.math.isFinite(v.float)),
        .is => |t| v == .string and std.mem.eql(u8, v.string, t),
        .list => |of| {
            if (v != .array) return try std.fmt.allocPrint(a, "{s} is no list", .{at});
            for (v.array.items, 0..) |x, i| if (try wrong(a, x, of.*, try std.fmt.allocPrint(a, "{s}[{d}]", .{ at, i }))) |why| return why;
            return null;
        },
        .object => |o| {
            if (v != .object) return try std.fmt.allocPrint(a, "{s} is no object", .{at});
            for (o.fields) |f| if (!f.optional and !v.object.contains(f.name)) return try std.fmt.allocPrint(a, "{s} has no {s}", .{ at, f.name });
            for (v.object.keys(), v.object.values()) |k, x| {
                const here = try std.fmt.allocPrint(a, "{s}.{s}", .{ at, k });
                const of = for (o.fields) |f| {
                    if (std.mem.eql(u8, f.name, k)) break f.of;
                } else (o.others orelse return try std.fmt.allocPrint(a, "{s} isn't in the contract", .{here})).*;
                if (try wrong(a, x, of, here)) |why| return why;
            }
            return null;
        },
        .either => |all| {
            var most: []const u8 = "";
            for (all) |s| {
                const why = try wrong(a, v, s, at) orelse return null;
                // (the one that says most: of the shape that it is almost)
                if (why.len > most.len) most = why;
            }
            return most;
        },
    };
    return if (fits) null else try std.fmt.allocPrint(a, "{s} is {s}, not {s}", .{ at, try std.json.Stringify.valueAlloc(a, v, .{}), @tagName(shape) });
}

/// Why the answer of an action is not what the contract says. Null: it is.
pub fn problem(a: Allocator, action: []const u8, answer: Value) !?[]const u8 {
    const all = try words(a);
    for (all, 0..) |w, i| if (std.mem.eql(u8, w, action) and i + 1 < all.len and std.mem.eql(u8, all[i + 1], "=")) {
        var r: Reader = .{ .a = a, .words = all, .at = i + 2 };
        return wrong(a, answer, try r.shape(), action);
    };
    return try std.fmt.allocPrint(a, "the contract has no {s}", .{action});
}

pub fn check(a: Allocator, action: []const u8, answer: Value) !void {
    const why = try problem(a, action, answer) orelse return;
    std.debug.print("{s}\n", .{why});
    return error.NotAsTheContractSays;
}

/// The names of all actions.
pub fn actions(a: Allocator) ![]const []const u8 {
    const all = try words(a);
    var out: std.ArrayList([]const u8) = .empty;
    for (all[1..], 0..) |w, i| if (std.mem.eql(u8, w, "=")) try out.append(a, all[i]);
    return out.items;
}

test "an answer that is almost right is wrong" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqual(@as(usize, 39), (try actions(a)).len);
    for ([_][3][]const u8{
        .{ "cache/forget", "{\"ok\":true}", "" },
        .{ "profiler/clear", "{\"ok\":false}", "profiler/clear.ok is false, not yes" },
        .{ "cache/forget", "{}", "cache/forget has no ok" },
        .{ "cache/forget", "[]", "cache/forget is no object" },
        .{ "cache/forget", "{\"ok\":true,\"more\":1}", "cache/forget.more isn't in the contract" },
        .{ "cache", "{\"store\":\"x\",\"listed\":true,\"entries\":[{\"key\":\"a\",\"bytes\":\"5\",\"expiresAt\":null}],\"now\":1,\"error\":null}", "cache.entries[0].bytes is \"5\", not number" },
        .{ "cache", "{\"store\":\"x\",\"listed\":true,\"entries\":{},\"now\":1,\"error\":null}", "cache.entries is no list" },
        .{ "db/query", "{\"type\":\"statement\",\"affected\":9007199254740993,\"durationMs\":0.5}", "db/query.affected is 9007199254740993, not number" },
        .{ "db/query", "{\"type\":\"select\",\"rows\":[{\"n\":\"9007199254740993\"}],\"count\":1,\"durationMs\":0.5}", "" },
        .{ "nothing", "{}", "the contract has no nothing" },
    }) |c| try T.expectEqualStrings(c[2], try problem(a, c[0], try std.json.parseFromSliceLeaky(Value, a, c[1], .{})) orelse "");
}
