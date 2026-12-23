//! The names of Lyn's source files. Card.lynz and Card.lzig are the same kind of file: a project may use either
//! extension, or both side by side. `"extension"` in lyn.json says which one the generators write.
const std = @import("std");
const files = @import("../core/files.zig");

/// The extensions a source file may have, without the dot, the default first.
pub const extensions = [_][]const u8{ "lynz", "lzig" };

/// The same with their dots, for lists of what to look for.
pub const endings = [_][]const u8{ ".lynz", ".lzig" };

/// The path without its extension ("pages/index.lzig" is "pages/index"); null for a file that is no source.
pub fn stem(path: []const u8) ?[]const u8 {
    for (endings) |ending| if (std.mem.endsWith(u8, path, ending)) {
        const rest = path[0 .. path.len - ending.len];
        // (".lynz" alone is a hidden file without a name)
        return if (rest.len == 0 or std.fs.path.isSep(rest[rest.len - 1])) null else rest;
    };
    return null;
}

pub fn is(path: []const u8) bool {
    return stem(path) != null;
}

/// Whether the file at `path` is the source `name`, whichever extension it has: `named("a/layout.lzig", "layout")`.
pub fn named(path: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(stem(path) orelse return false), name);
}

/// One of `extensions` that a setting or an option names; null for anything else.
pub fn known(extension: []const u8) ?[]const u8 {
    for (extensions) |x| if (std.mem.eql(u8, x, extension)) return x;
    return null;
}

/// Where a generator writes the source `rel` (its path in the project's folder `dir`, without an extension): the file
/// that is there with either extension, so that a component never gets a second file beside its first, else a new one
/// with `extension`. Use an arena.
pub fn target(a: std.mem.Allocator, io: std.Io, dir: []const u8, rel: []const u8, extension: []const u8) ![]u8 {
    for (endings) |ending| {
        const there = try std.fmt.allocPrint(a, "{s}{s}", .{ rel, ending });
        if (files.kindOf(io, try std.fs.path.join(a, &.{ dir, there })) != null) return there;
    }
    return std.fmt.allocPrint(a, "{s}.{s}", .{ rel, extension });
}

const T = std.testing;

test "which files are sources, and their names" {
    for (extensions, endings) |x, ending| try T.expectEqualStrings(x, ending[1..]);
    for ([_][2][]const u8{
        .{ "ui/pages/index.lynz", "ui/pages/index" }, .{ "Card.lzig", "Card" },
        .{ "a.b/C.d.lzig", "a.b/C.d" },               .{ "[id].lynz", "[id]" },
        .{ "Card.lynz.lzig", "Card.lynz" },
    }) |c| try T.expectEqualStrings(c[1], stem(c[0]).?);
    for ([_][]const u8{
        "",          ".lynz",      ".lzig",    "ui/.lzig", "Card",     "Card.zig", "Card.lzig.txt", "Card.lzig~",
        "Card.LZIG", "Card.lzig/", "Card.lzi", "lzig",     "Card.lyn", "Cardlzig", "Card.lynz.bak", "Card.lynzx",
    }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try T.expect(!is(path));
    }
    try T.expect(named("pages/admin/layout.lzig", "layout") and named("layout.lynz", "layout"));
    try T.expect(!named("pages/my_layout.lzig", "layout") and !named("pages/layout.zig", "layout") and !named("layout/x.lzig", "layout"));
    try T.expectEqualStrings("lzig", known("lzig").?);
    for ([_][]const u8{ "", ".lzig", "LZIG", "zig", "../lynz" }) |x| try T.expect(known(x) == null);
}

test "a generator writes the file that is there, whichever extension it has" {
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try T.expectEqualStrings("ui/Card.lynz", try target(a, T.io, dir, "ui/Card", "lynz"));
    try T.expectEqualStrings("ui/Card.lzig", try target(a, T.io, dir, "ui/Card", "lzig"));
    try tmp.dir.createDirPath(T.io, "ui");
    try tmp.dir.writeFile(T.io, .{ .sub_path = "ui/Card.lzig", .data = "x" });
    try T.expectEqualStrings("ui/Card.lzig", try target(a, T.io, dir, "ui/Card", "lynz"));
    // (a link that leads nowhere is a file too: written beside it, there would be two once it leads somewhere)
    try tmp.dir.symLink(T.io, "../nowhere.lynz", "ui/Tile.lynz", .{});
    try T.expectEqualStrings("ui/Tile.lynz", try target(a, T.io, dir, "ui/Tile", "lzig"));
}
