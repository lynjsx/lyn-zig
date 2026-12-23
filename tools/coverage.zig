//! `zig build coverage` runs this on kcov's merged report: the lines of each file of src/ that the tests reached,
//! those that no test reached, and an error when all of src/ has fewer than the given percent.
//!   coverage-check <kcov-merged/coverage.json> <least percent> [<diff>]
//! With a diff (`git diff -U0 <commit> -- src`, see -Dcoverage-since) it says the same about the changed lines.
const std = @import("std");

/// kcov writes some numbers as strings ("12.34") and some as numbers
fn num(v: ?std.json.Value) f64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .string, .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

/// A file's name from src/ on, as in the reports ("/home/…/src/http/app.zig") and in a diff ("b/src/http/app.zig")
fn below(path: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOf(u8, path, "/src/") orelse return null;
    return path[at + "/src/".len ..];
}

/// The lines with code of one file, in their order: whether a test reached each
const Lines = std.array_hash_map.Auto(u32, bool);
/// Numbers of lines, by a file's name from src/ on
const Files = std.array_hash_map.String(Lines);

/// The text between `before` and the next quote: an attribute of the report's XML
fn attribute(line: []const u8, before: []const u8) ?[]const u8 {
    const at = (std.mem.find(u8, line, before) orelse return null) + before.len;
    const end = std.mem.findScalarPos(u8, line, at, '"') orelse return null;
    return line[at..end];
}

/// The lines of each file, from the cobertura.xml that kcov writes beside coverage.json
fn readLines(arena: std.mem.Allocator, xml: []const u8) !Files {
    var files: Files = .empty;
    var folder: []const u8 = "";
    var current: ?*Lines = null;
    var it = std.mem.splitScalar(u8, xml, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "<source>")) {
            const end = std.mem.find(u8, line, "</source>") orelse continue;
            folder = line["<source>".len..end];
        } else if (std.mem.startsWith(u8, line, "<class ")) {
            const name = try std.mem.concat(arena, u8, &.{ folder, attribute(line, " filename=\"") orelse "" });
            current = if (below(name)) |n| blk: {
                const found = try files.getOrPut(arena, n);
                if (!found.found_existing) found.value_ptr.* = .empty;
                break :blk found.value_ptr;
            } else null;
        } else if (std.mem.startsWith(u8, line, "<line ")) {
            const lines = current orelse continue;
            const n = std.fmt.parseInt(u32, attribute(line, " number=\"") orelse continue, 10) catch continue;
            try lines.put(arena, n, !std.mem.eql(u8, attribute(line, " hits=\"") orelse "0", "0"));
        }
    }
    return files;
}

/// The lines that a diff without context (`-U0`) added or changed
fn changedLines(arena: std.mem.Allocator, diff: []const u8) !Files {
    var files: Files = .empty;
    var current: ?*Lines = null;
    var left: usize = 0; // lines of the hunk's text that are still to come
    var it = std.mem.splitScalar(u8, diff, '\n');
    while (it.next()) |line| {
        if (left > 0) {
            if (!std.mem.startsWith(u8, line, "\\")) left -= 1;
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            current = if (below(std.mem.trimEnd(u8, line, "\t\r"))) |n| blk: {
                const found = try files.getOrPut(arena, n);
                if (!found.found_existing) found.value_ptr.* = .empty;
                break :blk found.value_ptr;
            } else null;
        } else if (std.mem.startsWith(u8, line, "@@ -")) {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            _ = words.next();
            const old = try span(words.next() orelse return error.InvalidDiff, '-');
            const new = try span(words.next() orelse return error.InvalidDiff, '+');
            left = old[1] + new[1];
            const lines = current orelse continue;
            for (0..new[1]) |i| try lines.put(arena, @intCast(new[0] + i), true);
        }
    }
    return files;
}

/// "+12,3" and "+12": where the lines of a hunk begin, and how many they are
fn span(word: []const u8, sign: u8) ![2]usize {
    if (word.len < 2 or word[0] != sign) return error.InvalidDiff;
    var parts = std.mem.splitScalar(u8, word[1..], ',');
    const first = std.fmt.parseInt(usize, parts.first(), 10) catch return error.InvalidDiff;
    const count = if (parts.next()) |c| std.fmt.parseInt(usize, c, 10) catch return error.InvalidDiff else 1;
    return .{ first, count };
}

/// The lines of a source file that belong to its tests: from `test …` at the start of a line to the `}` that closes it
fn testLines(arena: std.mem.Allocator, source: []const u8) !Lines {
    var lines: Lines = .empty;
    var inside = false;
    var it = std.mem.splitScalar(u8, source, '\n');
    var n: u32 = 1;
    while (it.next()) |line| : (n += 1) {
        if (!inside and (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "test {"))) {
            // (a test on one line is over at its end)
            inside = !std.mem.endsWith(u8, line, "}");
            try lines.put(arena, n, true);
        } else if (inside) {
            try lines.put(arena, n, true);
            if (std.mem.startsWith(u8, line, "}")) inside = false;
        }
    }
    return lines;
}

/// How many lines there are, how many of them a test reached, and which no test reached ("3, 10-12")
const Sum = struct {
    covered: usize = 0,
    total: usize = 0,
    missing: std.Io.Writer.Allocating,
    first: u32 = 0,
    last: u32 = 0,
    any: bool = false,

    fn init(arena: std.mem.Allocator) Sum {
        return .{ .missing = .init(arena) };
    }

    fn add(self: *Sum, n: u32, reached: bool) !void {
        self.total += 1;
        if (reached) {
            self.covered += 1;
            // lines without code between two that weren't reached don't part them, lines that were reached do
            try self.flush();
            return;
        }
        if (self.first == 0) self.first = n;
        self.last = n;
    }

    fn flush(self: *Sum) !void {
        if (self.first == 0) return;
        try self.missing.writer.print("{s}{d}", .{ if (self.any) ", " else "", self.first });
        if (self.last > self.first) try self.missing.writer.print("-{d}", .{self.last});
        self.any = true;
        self.first = 0;
    }

    fn percent(self: *const Sum) f64 {
        return if (self.total == 0) 100 else 100 * @as(f64, @floatFromInt(self.covered)) / @as(f64, @floatFromInt(self.total));
    }
};

/// The lines with code (of `only`, when it is given; those of the tests in src/ left out), and those not reached
fn sumUp(arena: std.mem.Allocator, title: []const u8, files: Files, only: ?Files, tests: Files) !Sum {
    var all: Sum = .init(arena);
    std.debug.print("\n{s} that no test reached:\n", .{title});
    for (files.keys(), files.values()) |name, lines| {
        const wanted: ?Lines = if (only) |o| o.get(name) orelse continue else null;
        const own_tests = tests.get(name) orelse Lines.empty;
        var one: Sum = .init(arena);
        for (lines.keys(), lines.values()) |n, reached| {
            if (own_tests.contains(n)) continue;
            if (wanted) |w| if (!w.contains(n)) continue;
            try one.add(n, reached);
        }
        try one.flush();
        all.covered += one.covered;
        all.total += one.total;
        if (one.any) std.debug.print("  {s}: {s}\n", .{ name, one.missing.written() });
    }
    return all;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) {
        std.debug.print("usage: coverage-check <coverage.json> <least percent> [<diff>]\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const min = try std.fmt.parseFloat(f64, args[2]);
    const raw = try cwd.readFileAlloc(init.io, args[1], arena, .limited(64 * 1024 * 1024));
    const report = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});

    const Row = struct { name: []const u8, covered: f64, total: f64 };
    var rows: std.ArrayList(Row) = .empty;
    var covered: f64 = 0;
    var total: f64 = 0;
    for (report.object.get("files").?.array.items) |f| {
        const row: Row = .{
            .name = below(f.object.get("file").?.string) orelse continue,
            .covered = num(f.object.get("covered_lines")),
            .total = num(f.object.get("total_lines")),
        };
        if (row.total == 0) continue;
        try rows.append(arena, row);
        covered += row.covered;
        total += row.total;
    }
    std.mem.sort(Row, rows.items, {}, struct {
        fn lt(_: void, a: Row, b: Row) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    for (rows.items) |r| std.debug.print("{s:<36} {d:>6} of {d:>6}  {d:>6.2}%\n", .{ r.name, r.covered, r.total, 100 * r.covered / r.total });
    const percent = if (total > 0) 100 * covered / total else 0;

    // The single lines are in a report of their own
    const xml = try std.fs.path.join(arena, &.{ std.fs.path.dirname(args[1]) orelse ".", "cobertura.xml" });
    var code: ?Sum = null;
    var changed: ?Sum = null;
    if (cwd.readFileAlloc(init.io, xml, arena, .limited(64 * 1024 * 1024))) |text| {
        const files = try readLines(arena, text);
        var tests: Files = .empty;
        for (files.keys()) |name| {
            const path = try std.fs.path.join(arena, &.{ "src", name });
            const source = cwd.readFileAlloc(init.io, path, arena, .limited(16 * 1024 * 1024)) catch continue;
            try tests.put(arena, name, try testLines(arena, source));
        }
        code = try sumUp(arena, "Lines of src/", files, null, tests);
        if (args.len == 4) {
            const diff = try cwd.readFileAlloc(init.io, args[3], arena, .limited(64 * 1024 * 1024));
            changed = try sumUp(arena, "Changed lines of src/", files, try changedLines(arena, diff), tests);
        }
    } else |err| std.debug.print("{s}: {s}\n", .{ xml, @errorName(err) });

    std.debug.print("\n", .{});
    if (changed) |c| std.debug.print("changed lines, without tests: {d} of {d} lines, {d:.2}%\n", .{ c.covered, c.total, c.percent() });
    if (code) |c| std.debug.print("src/ without the tests in it: {d} of {d} lines, {d:.2}%\n", .{ c.covered, c.total, c.percent() });
    std.debug.print("all of src/: {d} of {d} lines, {d:.2}% (at least {d}%)\n", .{ covered, total, percent, min });
    if (percent < min) {
        std.debug.print("The tests reach fewer lines than before\n", .{});
        std.process.exit(1);
    }
}

test "the lines of a report, those of a diff and those of a file's tests" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const files = try readLines(arena,
        \\<coverage>
        \\    <sources>
        \\        <source>/home/me/app/src/</source>
        \\    </sources>
        \\                <class name="app_zig__0" filename="http/app.zig" branch-rate="1.0" line-rate="0.5">
        \\                    <lines>
        \\                        <line number="3" hits="1"/>
        \\                        <line number="5" hits="0"/>
        \\                        <line number="8" hits="0"/>
        \\                        <line number="9" hits="12"/>
        \\                        <line number="20" hits="0"/>
        \\                    </lines>
        \\                </class>
    );
    const lines = files.get("http/app.zig").?;
    try std.testing.expectEqual(5, lines.count());
    try std.testing.expect(lines.get(3).? and lines.get(9).?);
    try std.testing.expect(!lines.get(5).? and !lines.get(20).?);

    const changed = try changedLines(arena,
        \\diff --git a/src/http/app.zig b/src/http/app.zig
        \\--- a/src/http/app.zig
        \\+++ b/src/http/app.zig
        \\@@ -4,0 +5 @@ fn a() void {
        \\+    one();
        \\@@ -9,2 +8,2 @@ fn b() void {
        \\--- a comment that was taken away
        \\-    two();
        \\+++ b/src/no.zig
        \\+    three();
        \\\ No newline at end of file
        \\@@ -30 +29,0 @@ fn c() void {
        \\-    four();
        \\diff --git a/docs/a.md b/docs/a.md
        \\--- a/docs/a.md
        \\+++ b/docs/a.md
        \\@@ -1 +1 @@
        \\-a
        \\+b
    );
    try std.testing.expectEqual(1, changed.count());
    try std.testing.expectEqualSlices(u32, &.{ 5, 8, 9 }, changed.get("http/app.zig").?.keys());
    try std.testing.expectError(error.InvalidDiff, changedLines(arena, "@@ -a +1 @@"));

    const tests = try testLines(arena, "fn a() void {}\ntest \"a\" {\n    a();\n}\nfn b() void {\n}\ntest {}\n");
    try std.testing.expectEqualSlices(u32, &.{ 2, 3, 4, 7 }, tests.keys());

    var sum: Sum = .init(arena);
    for (lines.keys(), lines.values()) |n, reached| try sum.add(n, reached);
    try sum.flush();
    try std.testing.expectEqualStrings("5-8, 20", sum.missing.written());
    try std.testing.expectEqual(2, sum.covered);
    try std.testing.expectEqual(40, sum.percent());
}
