//! `zig build coverage` runs this on kcov's merged report: the lines of each file of src/ that the tests reached, and
//! an error when all of src/ has fewer than the given percent.
//!   coverage-check <kcov-merged/coverage.json> <least percent>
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

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: coverage-check <coverage.json> <least percent>\n", .{});
        std.process.exit(2);
    }
    const min = try std.fmt.parseFloat(f64, args[2]);
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(64 * 1024 * 1024));
    const report = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});

    const Row = struct { name: []const u8, covered: f64, total: f64 };
    var rows: std.ArrayList(Row) = .empty;
    var covered: f64 = 0;
    var total: f64 = 0;
    for (report.object.get("files").?.array.items) |f| {
        const name = f.object.get("file").?.string;
        const at = std.mem.lastIndexOf(u8, name, "/src/") orelse continue;
        const row: Row = .{ .name = name[at + 5 ..], .covered = num(f.object.get("covered_lines")), .total = num(f.object.get("total_lines")) };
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
    std.debug.print("all of src/: {d} of {d} lines, {d:.2}% (at least {d}%)\n", .{ covered, total, percent, min });
    if (percent < min) {
        std.debug.print("The tests reach fewer lines than before\n", .{});
        std.process.exit(1);
    }
}
