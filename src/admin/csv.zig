//! Reads CSV text, for functions that import it.
const std = @import("std");

/// Limits of `parseCsv` (H-44): a small file of commas becomes many allocations.
pub const max_csv_rows: usize = 100_000;
pub const max_csv_cells: usize = 1_000_000;

/// RFC-4180 CSV parser supporting quoted fields and escaped `""` quotes (used by Admin CSV Import).
pub fn parseCsv(allocator: std.mem.Allocator, input: []const u8) !std.ArrayList(std.ArrayList([]u8)) {
    var rows: std.ArrayList(std.ArrayList([]u8)) = .empty;
    errdefer {
        for (rows.items) |*r| {
            for (r.items) |c| allocator.free(c);
            r.deinit(allocator);
        }
        rows.deinit(allocator);
    }

    // (Excel writes a mark in front of UTF-8)
    var pos: usize = if (std.mem.startsWith(u8, input, "\xEF\xBB\xBF")) 3 else 0;
    var cells: usize = 0;
    while (pos < input.len) {
        if (rows.items.len == max_csv_rows) return error.CsvTooLarge;
        var row: std.ArrayList([]u8) = .empty;
        errdefer {
            for (row.items) |c| allocator.free(c);
            row.deinit(allocator);
        }
        while (pos < input.len) {
            cells += 1;
            if (cells > max_csv_cells) return error.CsvTooLarge;
            var cell: std.ArrayList(u8) = .empty;
            defer cell.deinit(allocator);

            if (input[pos] == '"') {
                pos += 1;
                while (pos < input.len) {
                    if (input[pos] == '"') {
                        if (pos + 1 < input.len and input[pos + 1] == '"') {
                            try cell.append(allocator, '"');
                            pos += 2;
                        } else {
                            pos += 1;
                            break;
                        }
                    } else {
                        try cell.append(allocator, input[pos]);
                        pos += 1;
                    }
                }
                while (pos < input.len and input[pos] != ',' and input[pos] != '\n' and input[pos] != '\r') pos += 1;
            } else {
                while (pos < input.len and input[pos] != ',' and input[pos] != '\n' and input[pos] != '\r') {
                    try cell.append(allocator, input[pos]);
                    pos += 1;
                }
            }

            try row.append(allocator, try allocator.dupe(u8, std.mem.trim(u8, cell.items, " \t")));
            if (pos < input.len and input[pos] == ',') {
                pos += 1;
                if (pos == input.len) try row.append(allocator, try allocator.dupe(u8, ""));
                continue;
            }
            if (pos < input.len and input[pos] == '\r') pos += 1;
            if (pos < input.len and input[pos] == '\n') pos += 1;
            break;
        }
        if (row.items.len > 0) {
            try rows.append(allocator, row);
        } else {
            row.deinit(allocator);
        }
    }
    return rows;
}

pub fn freeCsv(allocator: std.mem.Allocator, rows: std.ArrayList(std.ArrayList([]u8))) void {
    var all = rows;
    for (all.items) |*r| {
        for (r.items) |c| allocator.free(c);
        r.deinit(allocator);
    }
    all.deinit(allocator);
}

const T = std.testing;

fn expectRows(input: []const u8, want: []const []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const got = try parseCsv(arena.allocator(), input);
    errdefer std.debug.print("{s}\n", .{input});
    try T.expectEqual(want.len, got.items.len);
    for (want, got.items) |w, g| {
        try T.expectEqual(w.len, g.items.len);
        for (w, g.items) |x, y| try T.expectEqualStrings(x, y);
    }
}

test "CSV: quotes, commas and lines in cells, Windows files, a mark in front and empty cells" {
    try expectRows("name,bio\n\"Ada, Countess\",\"Likes \"\"Zig\"\"\"\n", &.{ &.{ "name", "bio" }, &.{ "Ada, Countess", "Likes \"Zig\"" } });
    try expectRows("\xEF\xBB\xBFa,b\r\n1,\"two\r\nlines\"\r\n", &.{ &.{ "a", "b" }, &.{ "1", "two\r\nlines" } });
    try expectRows("a,,\n,b\nlast,", &.{ &.{ "a", "", "" }, &.{ "", "b" }, &.{ "last", "" } });
    try expectRows("caf\u{e9}, \u{1fad6} \n\"open", &.{ &.{ "caf\u{e9}", "\u{1fad6}" }, &.{"open"} });
    try expectRows("", &.{});
    const freed = try parseCsv(T.allocator, "a,b\n1,2");
    freeCsv(T.allocator, freed);
}

test "CSV input is bounded (H-44)" {
    const allocator = T.allocator;
    const commas = try allocator.alloc(u8, max_csv_cells + 10);
    defer allocator.free(commas);
    @memset(commas, ',');
    try T.expectError(error.CsvTooLarge, parseCsv(std.heap.smp_allocator, commas));
    @memset(commas, '\n');
    try T.expectError(error.CsvTooLarge, parseCsv(std.heap.smp_allocator, commas));
}
