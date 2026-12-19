//! Server/browser parity: the same data and the same operations, done by Zig on the server and by the browser
//! runtime (runtime/dist/lyn.js and the runtime/zig.js helpers, as a page gets them) in Node, must give the same
//! result. Results are compared as listings that keep what JSON hides: each value's type (int, float, string)
//! and each map's keys in their order.
//!
//! A case's server side sends JSON built by Zig (std.json.ObjectMap, std.json.ArrayHashMap, a struct...); the
//! browser reads it as it reads island state and RPC results (php.parseJson), as `D`, and runs the case's JS on
//! it. A `back` case's JS returns JSON text that goes back to the server (an RPC body), which the server parses
//! and lists. A `known` case is a documented difference (docs/limits.md): it must still differ, so the docs
//! stay true. Skipped when `node` isn't installed.
const std = @import("std");
const lyn = @import("lyn");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const Case = struct {
    name: []const u8,
    /// The JSON the server sends (the browser gets it parsed, as D)
    sends: ?*const fn (Allocator) anyerror![]const u8 = null,
    /// JS run in the browser on D (or a Zig expression lowered by the compiler, with `lowered`)
    js: []const u8,
    lowered: bool = false,
    /// What the server's Zig gives for the same data (d: the JSON it sent, as std.json parses it)
    server: *const fn (Allocator, Value) anyerror!Value,
    /// The JS returns JSON text that the server parses
    back: bool = false,
    /// A documented difference: where it is documented
    known: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------------------------------------
// Building values

const Pair = struct { []const u8, Value };

fn int(n: i64) Value {
    return .{ .integer = n };
}
fn flt(f: f64) Value {
    return .{ .float = f };
}
fn str(s: []const u8) Value {
    return .{ .string = s };
}
fn list(a: Allocator, items: []const Value) !Value {
    var arr = std.json.Array.init(a);
    try arr.appendSlice(items);
    return .{ .array = arr };
}
fn obj(a: Allocator, pairs: []const Pair) !Value {
    var m: std.json.ObjectMap = .empty;
    for (pairs) |p| try m.put(a, p[0], p[1]);
    return .{ .object = m };
}
fn json(a: Allocator, v: anytype) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(v, .{}, &w.writer);
    return w.toOwnedSlice();
}
fn print(a: Allocator, comptime f: []const u8, args: anytype) !Value {
    return str(try std.fmt.allocPrint(a, f, args));
}
fn same(_: Allocator, d: Value) !Value {
    return d;
}
fn keysOf(a: Allocator, d: Value) !Value {
    var arr = std.json.Array.init(a);
    for (d.object.keys()) |k| try arr.append(str(k));
    return .{ .array = arr };
}
fn valuesOf(a: Allocator, d: Value) !Value {
    var arr = std.json.Array.init(a);
    for (d.object.values()) |v| try arr.append(v);
    return .{ .array = arr };
}
/// Deep equality; maps: the same keys with equal values, in any order
fn eql(x: Value, y: Value) bool {
    switch (x) {
        .null => return y == .null,
        .bool => |b| return y == .bool and y.bool == b,
        .integer => |n| return (y == .integer and y.integer == n) or (y == .float and y.float == @as(f64, @floatFromInt(n))),
        .float => |f| return (y == .float and y.float == f) or (y == .integer and @as(f64, @floatFromInt(y.integer)) == f),
        .number_string => |s| return y == .number_string and std.mem.eql(u8, s, y.number_string),
        .string => |s| return y == .string and std.mem.eql(u8, s, y.string),
        .array => |arr| {
            if (y != .array or y.array.items.len != arr.items.len) return false;
            for (arr.items, y.array.items) |p, q| if (!eql(p, q)) return false;
            return true;
        },
        .object => |m| {
            if (y != .object or y.object.count() != m.count()) return false;
            var it = m.iterator();
            while (it.next()) |e| {
                const other = y.object.get(e.key_ptr.*) orelse return false;
                if (!eql(e.value_ptr.*, other)) return false;
            }
            return true;
        },
    }
}

// What the server sends

/// An ObjectMap, keys put in this order (as std.json.parse and any handler building one keep them)
fn sendMixed(a: Allocator) ![]const u8 {
    return json(a, try obj(a, &.{ .{ "b", int(1) }, .{ "10", int(2) }, .{ "2", int(3) }, .{ "a", int(4) } }));
}
/// The same entries in another order
fn sendMixedReordered(a: Allocator) ![]const u8 {
    return json(a, try obj(a, &.{ .{ "a", int(4) }, .{ "2", int(3) }, .{ "10", int(2) }, .{ "b", int(1) } }));
}
fn sendArrayHashMap(a: Allocator) ![]const u8 {
    var m: std.json.ArrayHashMap(i64) = .{};
    try m.map.put(a, "zeta", 26);
    try m.map.put(a, "9", 9);
    try m.map.put(a, "1", 1);
    try m.map.put(a, "alpha", 1);
    return json(a, m);
}
fn sendStruct(a: Allocator) ![]const u8 {
    return json(a, .{ .name = "row", .@"10" = 10, .@"2" = 2, .@"0" = 0 });
}
fn sendNested(a: Allocator) ![]const u8 {
    return json(a, try obj(a, &.{
        .{ "x", try obj(a, &.{ .{ "5", str("five") }, .{ "1", str("one") } }) },
        .{ "list", try list(a, &.{ try obj(a, &.{ .{ "9", int(1) }, .{ "8", int(2) } }), int(7) }) },
        .{ "0", .null },
    }));
}
/// Keys that look like integers but aren't array indexes in JS ("010", "-1", 2^32 - 1...) and one that is
fn sendOddKeys(a: Allocator) ![]const u8 {
    return json(a, try obj(a, &.{
        .{ "z", int(0) },
        .{ "4294967295", int(1) },
        .{ "4294967294", int(2) },
        .{ "-1", int(3) },
        .{ "010", int(4) },
        .{ "7", int(5) },
        .{ "1.5", int(6) },
        .{ "9007199254740993", int(7) },
    }));
}
/// Keys the browser's reader marks (\u0000...), __proto__, and a string value that looks like a key
fn sendTrickyKeys(a: Allocator) ![]const u8 {
    return json(a, try obj(a, &.{
        .{ "\x001", int(1) },
        .{ "s", str("\"5\": x") },
        .{ "__proto__", int(3) },
        .{ "5", int(5) },
        .{ "", int(6) },
    }));
}
fn sendMany(a: Allocator) ![]const u8 {
    var m: std.json.ObjectMap = .empty;
    var i: usize = 40;
    while (i > 0) {
        i -= 1;
        try m.put(a, try std.fmt.allocPrint(a, "{d}", .{i}), int(@intCast(i)));
    }
    try m.put(a, "k", int(-1));
    return json(a, Value{ .object = m });
}
fn sendInts(a: Allocator) ![]const u8 {
    return json(a, .{ .min_safe = @as(i64, -9007199254740991), .max_safe = @as(i64, 9007199254740991), .u8_max = @as(u8, 255), .i32_min = @as(i32, std.math.minInt(i32)), .comptime_int = 1 << 52 });
}
fn sendBigInts(a: Allocator) ![]const u8 {
    return json(a, .{ .u64_max = @as(u64, std.math.maxInt(u64)), .i64_min = @as(i64, std.math.minInt(i64)), .past_2_53 = @as(i64, 9007199254740993), .comptime_int = 1 << 60 });
}
fn sendFloats(a: Allocator) ![]const u8 {
    return json(a, .{ .half = @as(f64, 2.5), .tenth = @as(f64, 0.1), .tiny = @as(f64, 1e-7), .f32_tenth = @as(f32, 0.1), .neg_zero = @as(f64, -0.0) });
}
fn sendWholeFloats(a: Allocator) ![]const u8 {
    return json(a, .{ .two = @as(f64, 2.0), .big = @as(f64, 1e21), .comptime_float = 3.0 });
}
fn sendUtf8(a: Allocator) ![]const u8 {
    return json(a, "h\u{e9}llo");
}

// ---------------------------------------------------------------------------------------------------------
// The cases

const cases = [_]Case{
    // Maps arrive in the order the server wrote them
    .{ .name = "ObjectMap: integer-like keys keep their place", .sends = sendMixed, .js = "D", .server = same },
    .{ .name = "std.json.ArrayHashMap: insertion order", .sends = sendArrayHashMap, .js = "D", .server = same },
    .{ .name = "struct: field order, @\"10\" fields included", .sends = sendStruct, .js = "D", .server = same },
    .{ .name = "nested maps and maps in lists", .sends = sendNested, .js = "D", .server = same },
    .{ .name = "keys that only look like indexes", .sends = sendOddKeys, .js = "D", .server = same },
    .{ .name = "\\u0000 keys, __proto__, \"5\": inside a string, the empty key", .sends = sendTrickyKeys, .js = "D", .server = same },
    .{ .name = "40 keys in descending order", .sends = sendMany, .js = "Z.keys(D)", .server = keysOf },

    // Map helpers
    .{ .name = "keys(map): strings, in order", .sends = sendMixed, .js = "Z.keys(D)", .server = keysOf },
    .{ .name = "values(map)", .sends = sendMixed, .js = "Z.values(D)", .server = valuesOf },
    .{ .name = "entries(map)", .sends = sendMixed, .js = "Z.entries(D)", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            var arr = std.json.Array.init(a);
            var it = d.object.iterator();
            while (it.next()) |e| try arr.append(try list(a, &.{ str(e.key_ptr.*), e.value_ptr.* }));
            return .{ .array = arr };
        }
    }.f },
    .{ .name = "keys(list): indexes", .js = "Z.keys([5, 6])", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return list(a, &.{ int(0), int(1) });
        }
    }.f },
    .{ .name = "len(map)", .sends = sendMixed, .js = "Z.len(D)", .server = struct {
        fn f(_: Allocator, d: Value) !Value {
            return int(@intCast(d.object.count()));
        }
    }.f },
    .{ .name = "map(map, fn): in order", .sends = sendMixed, .js = "Z.map(D, (v) => v * 10)", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            var arr = std.json.Array.init(a);
            for (d.object.values()) |v| try arr.append(int(v.integer * 10));
            return .{ .array = arr };
        }
    }.f },
    .{ .name = "filter(map, fn)", .sends = sendMixed, .js = "Z.filter(D, (v) => v % 2 === 0)", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            var arr = std.json.Array.init(a);
            for (d.object.values()) |v| if (@mod(v.integer, 2) == 0) try arr.append(v);
            return .{ .array = arr };
        }
    }.f },
    .{ .name = "find(map, fn): the first in order", .sends = sendMixed, .js = "Z.find(D, (v) => v > 1)", .server = struct {
        fn f(_: Allocator, d: Value) !Value {
            for (d.object.values()) |v| if (v.integer > 1) return v;
            return .null;
        }
    }.f },
    .{ .name = "join(map, sep)", .sends = sendMixed, .js = "Z.join(D, ',')", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            var w: std.Io.Writer.Allocating = .init(a);
            for (d.object.values(), 0..) |v, i| try w.writer.print("{s}{d}", .{ if (i > 0) "," else "", v.integer });
            return str(try w.toOwnedSlice());
        }
    }.f },
    .{ .name = "jsonStringify(map): std.json's text", .sends = sendMixed, .js = "Z.jsonStringify(D)", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            return str(try json(a, d));
        }
    }.f },
    .{ .name = "jsonParse(text) keeps the order", .sends = sendMixed, .js = "Z.keys(Z.jsonParse(T))", .server = keysOf },
    .{ .name = "eql(map, same entries reordered)", .sends = sendMixed, .js = "[Z.eql(D, P(" ++ "'{\"a\":4,\"2\":3,\"10\":2,\"b\":1}'" ++ ")), Z.eql(D, P('{\"b\":1,\"10\":2,\"2\":3}')), Z.eql(D, P('{\"b\":1,\"10\":2,\"2\":3,\"a\":5}'))]", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            const other = try std.json.parseFromSliceLeaky(Value, a, try sendMixedReordered(a), .{});
            const fewer = try std.json.parseFromSliceLeaky(Value, a, "{\"b\":1,\"10\":2,\"2\":3}", .{});
            const changed = try std.json.parseFromSliceLeaky(Value, a, "{\"b\":1,\"10\":2,\"2\":3,\"a\":5}", .{});
            return list(a, &.{ .{ .bool = eql(d, other) }, .{ .bool = eql(d, fewer) }, .{ .bool = eql(d, changed) } });
        }
    }.f },
    .{ .name = "contains(list of maps, a map reordered)", .sends = sendMixed, .js = "Z.contains([1, D], P('{\"a\":4,\"2\":3,\"10\":2,\"b\":1}'))", .server = struct {
        fn f(_: Allocator, _: Value) !Value {
            return .{ .bool = true };
        }
    }.f },
    .{ .name = "unique(list of maps)", .sends = sendMixed, .js = "Z.unique([D, P('{\"a\":4,\"2\":3,\"10\":2,\"b\":1}'), P('{\"10\":1}')]).length", .server = struct {
        fn f(_: Allocator, _: Value) !Value {
            return int(2);
        }
    }.f },

    .{
        .name = "browser objects (DOM nodes, events, Dates) compare by identity",
        .js = "(() => { class El {} const a = new El(), b = new El(); return [Z.eql(a, b), Z.eql(a, a), Z.contains([a], b), Z.contains([a], a), Z.unique([a, b, a]).length, Z.eql(new Date(0), new Date(0)), Z.eql(a, {})]; })()",
        .server = struct {
            fn f(a: Allocator, _: Value) !Value {
                // Two elements are the same only when they are one element (e.target == e.currentTarget)
                return list(a, &.{ .{ .bool = false }, .{ .bool = true }, .{ .bool = false }, .{ .bool = true }, int(2), .{ .bool = false }, .{ .bool = false } });
            }
        }.f,
    },
    .{ .name = "a __proto__ key is a key: keys, eql, jsonStringify", .js = "(() => { const m = P('{\"__proto__\":{\"x\":1},\"2\":2}'); return [Z.keys(m), Z.eql(m, P('{\"2\":2,\"__proto__\":{\"x\":1}}')), Z.eql(m, P('{\"2\":2}')), Z.jsonStringify(m), Object.getPrototypeOf(m) === Object.prototype]; })()", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return list(a, &.{ try list(a, &.{ str("__proto__"), str("2") }), .{ .bool = true }, .{ .bool = false }, str("{\"__proto__\":{\"x\":1},\"2\":2}"), .{ .bool = true } });
        }
    }.f },

    // What goes back to the server
    .{ .name = "state sent back as it came", .sends = sendNested, .js = "J(D)", .back = true, .server = same },
    .{
        .name = "state edited through the reactive proxy, sent back",
        .sends = sendMixed,
        .back = true,
        .js = "(() => { const s = S(D); s['7'] = 5; s.b = 9; delete s.a; s.a = 6; s['10'] = 0; return J(s); })()",
        .server = struct {
            fn f(a: Allocator, d: Value) !Value {
                var m = d.object;
                try m.put(a, "7", int(5)); // a new key goes last
                try m.put(a, "b", int(9)); // a key put again keeps its place
                _ = m.orderedRemove("a");
                try m.put(a, "a", int(6)); // removed, then put again: last
                try m.put(a, "10", int(0));
                return .{ .object = m };
            }
        }.f,
    },
    .{ .name = "nested state edited, sent back", .sends = sendNested, .back = true, .js = "(() => { const s = S(D); s.x['3'] = 'three'; delete s.x['5']; s.x['5'] = 'again'; return J(s); })()", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            var root = d.object;
            var x = root.get("x").?.object;
            try x.put(a, "3", str("three"));
            _ = x.orderedRemove("5");
            try x.put(a, "5", str("again"));
            try root.put(a, "x", .{ .object = x });
            return .{ .object = root };
        }
    }.f },
    .{ .name = "RPC body with a map argument", .sends = sendMixed, .back = true, .js = "J({ fn: 'save', args: [D, Z.keys(D)] })", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            return obj(a, &.{ .{ "fn", str("save") }, .{ "args", try list(a, &.{ d, try keysOf(a, d) }) } });
        }
    }.f },
    .{ .name = "keys after delete through the proxy", .sends = sendMixed, .js = "(() => { const s = S(D); delete s['10']; s.c = 0; return Z.keys(s); })()", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            var m = d.object;
            _ = m.orderedRemove("10");
            try m.put(a, "c", int(0));
            return keysOf(a, .{ .object = m });
        }
    }.f },

    // Numbers
    .{ .name = "integers within 2^53, any width, comptime_int", .sends = sendInts, .js = "D", .server = same },
    .{ .name = "integers past 2^53 (u64, i64, comptime_int)", .sends = sendBigInts, .js = "D", .server = same, .known = "docs/limits.md: integers past 2^53" },
    .{ .name = "floats with a fraction, f32, -0.0", .sends = sendFloats, .js = "D", .server = same },
    .{
        .name = "whole floats arrive as integers",
        .sends = sendWholeFloats,
        .js = "D",
        .known = "docs/limits.md: a whole float is an integer in the browser",
        .server = struct {
            fn f(a: Allocator, _: Value) !Value {
                return obj(a, &.{ .{ "two", flt(2.0) }, .{ "big", flt(1e21) }, .{ "comptime_float", flt(3.0) } }); // (std.json reads them back as integers too)
            }
        }.f,
    },
    .{ .name = "@max/@min, lowered by the compiler", .js = ".{ @max(1, 2.5), @min(-3, 2) + @max(4, 9) }", .lowered = true, .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return list(a, &.{ flt(@max(1, 2.5)), int(@min(-3, 2) + @max(4, 9)) });
        }
    }.f },
    .{ .name = "round: @round, halves away from zero", .js = "[Z.round(-2.5), Z.round(2.5), Z.round(-0.5), Z.round(1.4)]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var xs = [_]f64{ -2.5, 2.5, -0.5, 1.4 };
            std.mem.doNotOptimizeAway(&xs);
            var out: [4]Value = undefined;
            for (xs, 0..) |x, i| out[i] = int(@intFromFloat(@round(x)));
            return list(a, &out);
        }
    }.f },
    .{ .name = "str(float): as {d}", .js = "[Z.str(1e-7), Z.str(1e21), Z.str(-0), Z.str(2.5)]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var xs = [_]f64{ 1e-7, 1e21, -0.0, 2.5 };
            std.mem.doNotOptimizeAway(&xs);
            var out: [4]Value = undefined;
            for (xs, 0..) |x, i| out[i] = try print(a, "{d}", .{x});
            return list(a, &out);
        }
    }.f },
    .{ .name = "numbers in markup: the browser's text is the server's {d} text (DC-16)", .js = "[__pe.php.strval(0.1 + 0.2), __pe.php.strval(1e21), __pe.php.strval(1.5e-7), __pe.php.strval(-0), __pe.php.strval(2), __pe.php.strval(123456789.125)]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var xs = [_]f64{ 0.1, 0.2, 1e21, 1.5e-7, -0.0, 2.0, 123456789.125 };
            std.mem.doNotOptimizeAway(&xs);
            const shown = [_]f64{ xs[0] + xs[1], xs[2], xs[3], xs[4], xs[5], xs[6] };
            var out: [shown.len]Value = undefined;
            for (shown, 0..) |x, i| out[i] = try print(a, "{d}", .{x});
            return list(a, &out);
        }
    }.f },
    .{ .name = "fmt {d}: floats keep their fraction", .js = "Z.fmt('{d} {d} {d}', 2.5, 7, -0.125)", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var x: f64 = 2.5;
            std.mem.doNotOptimizeAway(&x);
            return print(a, "{d} {d} {d}", .{ x, @as(i64, 7), -x / 20 });
        }
    }.f },
    .{ .name = "fmt {d:.N}: rounds the shortest digits half away from zero", .js = "Z.fmt('{d:.2}|{d:.0}|{d:.2}|{d:.1}|{d:.2}|{d:.3}', 2.675, 2.5, 0.125, 0.05, -0.001, 1)", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var xs = [_]f64{ 2.675, 2.5, 0.125, 0.05, -0.001, 1 };
            std.mem.doNotOptimizeAway(&xs);
            return print(a, "{d:.2}|{d:.0}|{d:.2}|{d:.1}|{d:.2}|{d:.3}", .{ xs[0], xs[1], xs[2], xs[3], xs[4], xs[5] });
        }
    }.f },
    .{ .name = "fmt {x} {X} {b} {o}: sign and 64 bits", .js = "Z.fmt('{x} {X} {x} {b} {o}', -255, 255, 1099511627776, 5, 9)", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return print(a, "{x} {X} {x} {b} {o}", .{ @as(i64, -255), @as(i64, 255), @as(u64, 1 << 40), @as(u8, 5), @as(u8, 9) });
        }
    }.f },
    .{ .name = "fmt fill, alignment, width (in bytes), {{ }}", .js = "Z.fmt('[{d:0>4}] [{s:<5}] [{d:^6}] [{s:*>3}] {{x}}', 42, 'ab', 3, '\\u00e9')", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return print(a, "[{d:0>4}] [{s:<5}] [{d:^6}] [{s:*>3}] {{x}}", .{ @as(u32, 42), "ab", @as(usize, 3), "\u{e9}" });
        }
    }.f },
    .{ .name = "fmt width on a signed integer: Zig writes +", .js = "Z.fmt('[{d:4}]', 42)", .known = "docs/zig-in-the-browser.md: fmt", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return print(a, "[{d:4}]", .{@as(i64, 42)});
        }
    }.f },
    .{ .name = "parseInt: std.fmt.parseInt(i64, s, radix) catch 0", .js = "[Z.parseInt('12abc'), Z.parseInt(' 42 '), Z.parseInt('1_000'), Z.parseInt('ff', 16), Z.parseInt('-7'), Z.parseInt('9223372036854775808'), Z.parseInt('')]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            const ins = [_]struct { []const u8, u8 }{ .{ "12abc", 10 }, .{ "42", 10 }, .{ "1_000", 10 }, .{ "ff", 16 }, .{ "-7", 10 }, .{ "9223372036854775808", 10 }, .{ "", 10 } };
            var out: [ins.len]Value = undefined;
            for (ins, 0..) |in, i| out[i] = int(std.fmt.parseInt(i64, in[0], in[1]) catch 0);
            return list(a, &out);
        }
    }.f },
    .{
        .name = "parseFloat: std.fmt.parseFloat(f64, s) catch 0",
        .js = "[Z.parseFloat('1.5x'), Z.parseFloat('2.5'), Z.parseFloat('1_000.5'), Z.parseFloat('.5'), Z.parseFloat('abc')]",
        .server = struct {
            fn f(a: Allocator, _: Value) !Value {
                const ins = [_][]const u8{ "1.5x", "2.5", "1_000.5", ".5", "abc" };
                var out: [ins.len]Value = undefined;
                for (ins, 0..) |in, i| {
                    const x = std.fmt.parseFloat(f64, in) catch 0;
                    // (a whole float lists as the integer it arrives as)
                    out[i] = if (x == @trunc(x)) int(@intFromFloat(x)) else flt(x);
                }
                return list(a, &out);
            }
        }.f,
    },

    // Strings: []const u8
    .{ .name = "len(string): UTF-8 bytes", .sends = sendUtf8, .js = "Z.len(D)", .server = struct {
        fn f(_: Allocator, d: Value) !Value {
            return int(@intCast(d.string.len));
        }
    }.f },
    .{ .name = "indexOf(string): a byte index (std.mem.indexOf)", .sends = sendUtf8, .js = "[Z.indexOf(D, 'l'), Z.indexOf(D, 'z')]", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            return list(a, &.{ int(@intCast(std.mem.indexOf(u8, d.string, "l").?)), .null });
        }
    }.f },
    .{ .name = "slice/substr(string): byte offsets", .sends = sendUtf8, .js = "[Z.slice(D, 0, 3), Z.substr(D, 1, 2), Z.slice(D, 3)]", .server = struct {
        fn f(a: Allocator, d: Value) !Value {
            return list(a, &.{ str(d.string[0..3]), str(d.string[1..3]), str(d.string[3..]) });
        }
    }.f },
    .{ .name = "toLower/toUpper: ASCII (std.ascii)", .js = "[Z.toLower('\\u00c9COLE \\u00c4'), Z.toUpper('stra\\u00dfe \\u00e9t\\u00e9')]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            const lower = try std.ascii.allocLowerString(a, "\u{c9}COLE \u{c4}");
            const upper = try std.ascii.allocUpperString(a, "stra\u{df}e \u{e9}t\u{e9}");
            return list(a, &.{ str(lower), str(upper) });
        }
    }.f },
    .{ .name = "trim: std.ascii.whitespace", .js = "[Z.trim('\\u00a0 hi \\u000b'), Z.trimLeft('\\f x '), Z.trimRight(' x \\u3000'), Z.trim('--a-', '-')]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            const ws = &std.ascii.whitespace;
            return list(a, &.{
                str(std.mem.trim(u8, "\u{a0} hi \x0b", ws)),
                str(std.mem.trimStart(u8, "\x0c x ", ws)),
                str(std.mem.trimEnd(u8, " x \u{3000}", ws)),
                str(std.mem.trim(u8, "--a-", "-")),
            });
        }
    }.f },
    .{ .name = "sort(strings): byte order (std.mem.order)", .js = "Z.sort(['b', 'B', 'a', '\\u00e9', 'Z', 'a\\ud83d\\ude00', 'a\\uffff'])", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var xs = [_][]const u8{ "b", "B", "a", "\u{e9}", "Z", "a\u{1f600}", "a\u{ffff}" };
            std.mem.sort([]const u8, &xs, {}, struct {
                fn lt(_: void, p: []const u8, q: []const u8) bool {
                    return std.mem.order(u8, p, q) == .lt;
                }
            }.lt);
            var out: [xs.len]Value = undefined;
            for (xs, 0..) |x, i| out[i] = str(x);
            return list(a, &out);
        }
    }.f },
    .{ .name = "split/join/replace/repeat", .js = "[Z.split('a,b,,c', ','), Z.replace('a.b.c', '.', '--'), Z.repeat('ab', 3)]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var parts = std.json.Array.init(a);
            var it = std.mem.splitSequence(u8, "a,b,,c", ",");
            while (it.next()) |p| try parts.append(str(p));
            const replaced = try std.mem.replaceOwned(u8, a, "a.b.c", ".", "--");
            const repeated = try std.mem.concat(a, u8, &.{ "ab", "ab", "ab" });
            return list(a, &.{ .{ .array = parts }, str(replaced), str(repeated) });
        }
    }.f },
    .{ .name = "append(slice, items...)", .js = "Z.append([1], 2, 3)", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return list(a, &.{ int(1), int(2), int(3) });
        }
    }.f },

    // DC-23: what std does with the same text
    .{ .name = "parseFloat: hexadecimal and underscores, as std.fmt.parseFloat", .js = "[Z.parseFloat('0x10'), Z.parseFloat('0x1.8p1'), Z.parseFloat('0x.8'), Z.parseFloat('-0x1p-2'), Z.parseFloat('0x'), Z.parseFloat('1__0'), Z.parseFloat('0xG'), Z.parseFloat('1e3'), Z.parseFloat('0x1_0')]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            const ins = [_][]const u8{ "0x10", "0x1.8p1", "0x.8", "-0x1p-2", "0x", "1__0", "0xG", "1e3", "0x1_0" };
            var out: [ins.len]Value = undefined;
            for (ins, 0..) |in, i| {
                const x = std.fmt.parseFloat(f64, in) catch 0;
                out[i] = if (x == @trunc(x)) int(@intFromFloat(x)) else flt(x);
            }
            return list(a, &out);
        }
    }.f },
    .{ .name = "jsonStringify: -0 as std.json writes it, NaN and inf as null", .js = "Z.jsonStringify([-0, 0, 1.5, { a: -0 }, NaN, -Infinity])", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            const text = try lyn.rpc.encodeValue(a, .{ -0.0, @as(i64, 0), 1.5, .{ .a = -0.0 }, std.math.nan(f64), -std.math.inf(f64) });
            return str(text);
        }
    }.f },
    .{ .name = "urlDecode: + and valid %XX, the rest kept, as the server reads a query", .js = "[Z.urlDecode('%E2%82%AC%zz'), Z.urlDecode('a+b%2'), Z.urlDecode('%41%4'), Z.urlDecode('%e2%82%ac')]", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var out: [4]Value = undefined;
            for ([_][]const u8{ "%E2%82%AC%zz", "a+b%2", "%41%4", "%e2%82%ac" }, 0..) |in, i| out[i] = str(try lyn.request.urlDecode(a, in));
            return list(a, &out);
        }
    }.f },
    // DC-24: a string cut in the middle of an emoji is still something the server can read
    .{ .name = "an RPC body with lone surrogates: U+FFFD, valid JSON", .back = true, .js = "J({ fn: 'inspect', args: ['a\\ud800b', '\\udc00', 'ok\\ud83d\\ude00', { ['k\\udbff']: 1 }] })", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            return obj(a, &.{ .{ "fn", str("inspect") }, .{ "args", try list(a, &.{ str("a\u{FFFD}b"), str("\u{FFFD}"), str("ok\u{1F600}"), try obj(a, &.{.{ "k\u{FFFD}", int(1) }}) }) } });
        }
    }.f },
    // DC-19: srcset candidates checked as the server checks them
    .{ .name = "srcset: a candidate split by whitespace is checked whole too", .js = "(() => { let A; __lyn.extend('srcsetCase', (c) => { A = c.applyAttr; return {}; }); return ['java\\tscript:alert(1)', '/a.png 1x, java\\nscript:x 2x', '/a.png 1x, https://cdn.example/b.png 2x'].map((v) => { const el = { attrs: {}, setAttribute(n, x) { this.attrs[n] = x; }, removeAttribute() {} }; A(el, 'srcset', v); return el.attrs.srcset; }); })()", .server = struct {
        fn f(a: Allocator, _: Value) !Value {
            var out: [3]Value = undefined;
            for ([_][]const u8{ "java\tscript:alert(1)", "/a.png 1x, java\nscript:x 2x", "/a.png 1x, https://cdn.example/b.png 2x" }, 0..) |in, i| out[i] = str(try lyn.node.safeUrlFor(a, in, "srcset"));
            return list(a, &out);
        }
    }.f },
};

// ---------------------------------------------------------------------------------------------------------
// Listing: a value with its types and its maps' key order

fn listing(w: *std.Io.Writer, v: Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("i:{d}", .{n}),
        .number_string => |s| try w.print("i:{s}", .{s}),
        .float => |f| try w.print("f:{d}", .{f}),
        .string => |s| {
            try w.writeAll("s:");
            try std.json.Stringify.value(s, .{}, w);
        },
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try listing(w, item);
            }
            try w.writeByte(']');
        },
        .object => |m| {
            try w.writeByte('{');
            var it = m.iterator();
            var i: usize = 0;
            while (it.next()) |e| : (i += 1) {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.value(e.key_ptr.*, .{}, w);
                try w.writeByte(':');
                try listing(w, e.value_ptr.*);
            }
            try w.writeByte('}');
        },
    }
}

fn listingAlloc(a: Allocator, v: Value) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try listing(&w.writer, v);
    return w.toOwnedSlice();
}

// The browser side: the same listing, from a JS value (numbers: integers as i:, others as f:, both as {d})
const driver_head =
    \\global.window = global;
    \\global.document = { readyState: 'complete', querySelectorAll: () => [], querySelector: () => null, addEventListener() {} };
    \\
;
const driver_tail =
    \\let R = null;
    \\__lyn.extend('parity', (ctx) => { R = ctx.reactive; return {}; });
    \\const Z = __pe.zig;
    \\const P = (t) => (__pe.php.parseJson ? __pe.php.parseJson(t) : JSON.parse(t));
    \\const J = (v) => (__pe.php.json ? __pe.php.json(v) : JSON.stringify(v));
    \\const S = (v) => R(v, () => {});
    \\const keysIn = (o) => (__pe.php.ownKeys ? __pe.php.ownKeys(o) : Object.keys(o));
    \\function num(n) {
    \\  if (Number.isNaN(n)) return 'nan';
    \\  if (!Number.isFinite(n)) return n > 0 ? 'inf' : '-inf';
    \\  if (Object.is(n, -0)) return '-0';
    \\  const [mant, e] = n.toExponential().split('e');
    \\  const neg = mant[0] === '-';
    \\  const digits = mant.replace(/^-/, '').replace('.', '');
    \\  const point = 1 + Number(e);
    \\  let out;
    \\  if (point <= 0) out = '0.' + '0'.repeat(-point) + digits;
    \\  else if (point >= digits.length) out = digits + '0'.repeat(point - digits.length);
    \\  else out = digits.slice(0, point) + '.' + digits.slice(point);
    \\  return (neg ? '-' : '') + out;
    \\}
    \\function L(v) {
    \\  if (v === null || v === undefined) return 'null';
    \\  if (typeof v === 'boolean') return String(v);
    \\  if (typeof v === 'number') return (Number.isInteger(v) && !Object.is(v, -0) ? 'i:' : 'f:') + num(v);
    \\  if (typeof v === 'string') return 's:' + JSON.stringify(v);
    \\  if (Array.isArray(v)) return '[' + v.map(L).join(',') + ']';
    \\  if (typeof v === 'object') return '{' + keysIn(v).map((k) => JSON.stringify(k) + ':' + L(v[k])).join(',') + '}';
    \\  return '?' + typeof v;
    \\}
    \\const out = [];
    \\for (let i = 0; i < CASES.length; i++) {
    \\  try {
    \\    const T = TEXTS[i];
    \\    const D = T === null ? null : P(T);
    \\    const v = CASES[i](T, D);
    \\    out.push({ ok: true, v: BACK[i] ? v : L(v) });
    \\  } catch (e) {
    \\    out.push({ ok: false, v: String(e && e.message) });
    \\  }
    \\}
    \\console.log(JSON.stringify(out));
    \\
;

test "server and browser agree on maps, key order, JSON, numbers and strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;

    // The page's runtime: the core and every Zig helper, as bundleZigHelpers gives them
    const names = try lyn.runtime.listZigHelpers(a);
    const helpers = try lyn.runtime.bundleZigHelpers(a, @ptrCast(names));

    var texts: [cases.len]?[]const u8 = undefined;
    var script: std.Io.Writer.Allocating = .init(a);
    const w = &script.writer;
    try w.writeAll(driver_head);
    try w.writeAll(lyn.runtime.coreScript());
    try w.writeAll("\n");
    try w.writeAll(helpers);
    try w.writeAll("const CASES = [\n");
    for (cases, 0..) |c, i| {
        texts[i] = if (c.sends) |send| try send(a) else null;
        const js = if (c.lowered) try lyn.codegen.exprToJs(a, c.js) else c.js;
        try w.print("  (T, D) => ({s}),\n", .{js});
    }
    try w.writeAll("];\nconst TEXTS = ");
    try std.json.Stringify.value(texts, .{}, w);
    try w.writeAll(";\nconst BACK = [");
    for (cases, 0..) |c, i| try w.print("{s}{}", .{ if (i > 0) "," else "", c.back });
    try w.writeAll("];\n");
    try w.writeAll(driver_tail);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "parity.js", .data = script.written() });
    const run = std.process.run(a, io, .{ .argv = &.{ "node", "parity.js" }, .cwd = .{ .dir = tmp.dir } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest, // no node
        else => return err,
    };
    if (!run.term.success()) {
        std.debug.print("node failed:\n{s}\n{s}\n", .{ run.stdout, run.stderr });
        return error.NodeFailed;
    }
    const results = try std.json.parseFromSliceLeaky(Value, a, run.stdout, .{});

    var failures: usize = 0;
    var known: usize = 0;
    for (cases, 0..) |c, i| {
        const d: Value = if (texts[i]) |t| try std.json.parseFromSliceLeaky(Value, a, t, .{}) else .null;
        const expected = try listingAlloc(a, try c.server(a, d));
        const r = results.array.items[i].object;
        const ok = r.get("ok").?.bool;
        const browser_raw = r.get("v").?.string;
        const browser = if (!ok) browser_raw else if (c.back) blk: {
            // The server reads what the browser sent back
            const parsed = std.json.parseFromSliceLeaky(Value, a, browser_raw, .{}) catch break :blk browser_raw;
            break :blk try listingAlloc(a, parsed);
        } else browser_raw;
        const agree = ok and std.mem.eql(u8, expected, browser);
        if (c.known) |where| {
            known += 1;
            if (agree) {
                failures += 1;
                std.debug.print("\n  - {s}: now agrees; update {s}\n", .{ c.name, where });
            }
            continue;
        }
        if (!agree) {
            failures += 1;
            std.debug.print("\n  - {s}\n      Zig: {s}\n      JS{s} {s}\n", .{ c.name, expected, if (ok) ": " else " threw:", browser });
        }
    }
    if (failures > 0) {
        std.debug.print("\n{d} of {d} parity cases differ between the server and the browser\n", .{ failures, cases.len });
        return error.ParityMismatch;
    }
    try std.testing.expect(known > 0);
}
