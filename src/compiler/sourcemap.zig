//! Where the browser code of a component comes from, for breakpoints in the `.lynz` file.
//!
//! The translation writes `\x01<offset>\x02` before each statement (the offset is its place in the source) and
//! `\x01\x02` before what has no statement of its own. `strip` takes them out again: that is what every page gets.
//! `debug` makes each one a new line and adds a source map, for the pages of `lynz serve` in development. The map
//! names the file and holds no source text: a development server is open to others sooner than its owner thinks.

const std = @import("std");

/// Before code that no statement of the source stands for.
pub const none = "\x01\x02";

pub fn strip(a: std.mem.Allocator, marked: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = marked;
    while (std.mem.indexOfScalar(u8, rest, 1)) |at| {
        try out.appendSlice(a, rest[0..at]);
        rest = rest[at + (std.mem.indexOfScalar(u8, rest[at..], 2) orelse (rest.len - at - 1)) + 1 ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

/// `path` is the file's own, absolute; `source` its text; `name` the component's.
pub fn debug(a: std.mem.Allocator, marked: []const u8, path: []const u8, source: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    const url = try urlPath(a, path);
    var out: std.ArrayList(u8) = .empty;
    var map: std.ArrayList(u8) = .empty;
    try map.print(a, "{{\"version\":3,\"sources\":[\"file://{s}\"],\"names\":[],\"mappings\":\"", .{url});
    var was: Place = .{};
    var i: usize = 0;
    while (i < marked.len) : (i += 1) {
        if (marked[i] != 1) {
            try out.append(a, marked[i]);
            if (marked[i] == '\n') try map.append(a, ';');
            continue;
        }
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(a, '\n');
            try map.append(a, ';');
        }
        const end = std.mem.indexOfScalarPos(u8, marked, i, 2) orelse break;
        if (std.fmt.parseInt(usize, marked[i + 1 .. end], 10)) |offset| {
            const now = placeOf(source, offset);
            try map.appendSlice(a, "AA");
            try vlq(a, &map, now.line - was.line);
            try vlq(a, &map, now.col - was.col);
            was = now;
        } else |_| {}
        i = end;
    }
    try map.appendSlice(a, "\"}");
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(map.items.len));
    try out.print(a, "//# sourceURL=lyn://{s}.{s}.js\n//# sourceMappingURL=data:application/json;base64,{s}\n", .{ url, try urlPath(a, name), encoder.encode(encoded, map.items) });
    return out.items;
}

/// From 0; a column is a UTF-16 unit, as browsers count.
const Place = struct { line: i64 = 0, col: i64 = 0 };

fn placeOf(source: []const u8, offset: usize) Place {
    var at: Place = .{};
    for (source[0..@min(offset, source.len)]) |c| {
        if (c == '\n') {
            at.line += 1;
            at.col = 0;
        } else if (c & 0xc0 != 0x80) at.col += if (c >= 0xf0) 2 else 1;
    }
    return at;
}

fn vlq(a: std.mem.Allocator, out: *std.ArrayList(u8), n: i64) !void {
    var v: u64 = (@as(u64, @abs(n)) << 1) | @intFromBool(n < 0);
    while (true) {
        const digit: u8 = @intCast(v & 31);
        v >>= 5;
        try out.append(a, std.base64.standard_alphabet_chars[if (v > 0) digit | 32 else digit]);
        if (v == 0) return;
    }
}

/// A path as it stands in a URL: also safe in a comment, in JSON and in a <script>.
fn urlPath(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (path.len > 1 and path[1] == ':') try out.append(a, '/');
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-._~", c) != null) {
            try out.append(a, c);
        } else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

test "marks become lines with a map, or nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const marked = "f(() => {\x017\x02n += 1;\x0112\x02g();\x01\x02});";
    try std.testing.expectEqualStrings("f(() => {n += 1;g();});", try strip(a, marked));
    try std.testing.expectEqualStrings("no marks", try strip(a, "no marks"));
    const js = try debug(a, marked, "/my apps/50%</script>.lynz", "a\n\u{1F600}b c\nxy z", "P");
    try std.testing.expect(std.mem.startsWith(u8, js, "f(() => {\nn += 1;\ng();\n});\n//# sourceURL=lyn:///my%20apps/50%25%3C/script%3E.lynz.P.js\n//# sourceMappingURL=data:application/json;base64,"));
    const encoded = std.mem.trimEnd(u8, js[std.mem.indexOf(u8, js, "base64,").? + 7 ..], "\n");
    const map = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
    try std.base64.standard.Decoder.decode(map, encoded);
    // Line 2 column 4 (the smiley counts as two), then line 3 column 3
    try std.testing.expectEqualStrings("{\"version\":3,\"sources\":[\"file:///my%20apps/50%25%3C/script%3E.lynz\"],\"names\":[],\"mappings\":\";AACG;AACD;\"}", map);
}
