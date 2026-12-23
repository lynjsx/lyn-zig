//! Where an error came from, for the developer: the first statement in the app's own files on its way up, as
//! `ui/pages/orders.lynz:14`. Zig keeps that way in Debug builds, which `lynz serve` makes in development. Without it
//! there is only the error's name.
const std = @import("std");
const source_file = @import("../compiler/source_file.zig");

/// A `.lynz` file of an app: its path in the project (`ui/pages/index.lynz`), and below the folder of its pages and
/// components.
pub const Source = struct { path: []const u8, rel: []const u8, content: []const u8 = "" };

/// The files of the running app, as `lynz/serve.zig` knows them.
pub const App = struct {
    /// The project's folder, absolute
    root: []const u8,
    /// The folder in it for what `lynz` makes: nothing in there is the app's own...
    cache: []const u8,
    /// ...but the Zig made from these, which keeps their lines
    sources: []const Source,

    /// The app's own file that the compiler knows as `given`, as the developer knows it. Null for another one. The
    /// compiler names a file from the folder that it built in, `<cache>/app`, or in full.
    fn own(self: *const App, a: std.mem.Allocator, given: []const u8) ?[]const u8 {
        const name = if (std.fs.path.isAbsolute(given)) given else std.fs.path.resolve(a, &.{ self.root, self.cache, "app", given }) catch return null;
        const gen = "/app/gen/";
        if (std.mem.lastIndexOf(u8, name, gen)) |at| if (std.mem.endsWith(u8, name[0..at], self.cache)) {
            const made = name[at + gen.len ..];
            if (!std.mem.endsWith(u8, made, ".zig")) return null;
            const stem = made[0 .. made.len - ".zig".len];
            for (self.sources) |s| {
                if (std.mem.eql(u8, source_file.stem(s.rel) orelse continue, stem)) return s.path;
            }
            return null;
        };
        if (!std.mem.startsWith(u8, name, self.root) or name.len <= self.root.len + 1 or name[self.root.len] != '/') return null;
        const rel = name[self.root.len + 1 ..];
        // (what lynz made, or Zig's own folders)
        if (std.mem.startsWith(u8, rel, ".") or std.mem.startsWith(u8, rel, self.cache) or std.mem.startsWith(u8, rel, "zig-")) return null;
        return rel;
    }
};

/// The app that runs in this process; null outside of one.
var app: ?App = null;
/// `find`, once an app is there. Only so does the code that reads debug information get into a program: that of a demo,
/// which never has an app, opens no file and names nothing that could.
var finder: ?*const @TypeOf(find) = null;

/// Says which app runs here from now on, or that none does. Returns the one before.
pub fn use(files: ?App) ?App {
    defer {
        app = files;
        finder = if (files != null) &find else null;
    }
    return app;
}

pub const Place = struct {
    file: []const u8,
    line: u64,

    pub fn format(self: Place, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}:{d}", .{ self.file, self.line });
    }
};

/// The place from an error's return trace, `@errorReturnTrace()` where the error is caught. Use an arena.
pub fn of(a: std.mem.Allocator, trace: ?*const std.builtin.StackTrace) ?Place {
    const look = finder orelse return null;
    return look(a, if (app) |*files| files else return null, trace orelse return null);
}

fn find(a: std.mem.Allocator, files: *const App, way: *const std.builtin.StackTrace) ?Place {
    if (std.debug.SelfInfo == void) return null;
    const info = std.debug.getSelfDebugInfo() catch return null;
    // (none of the app's allocators: one that notes who asked it for memory would wait here for the lock that it is asked in)
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const own_memory = arena.allocator();
    // (the first ones are kept when there were too many)
    for (way.instruction_addresses[0..@min(way.index, way.instruction_addresses.len)]) |after_call| {
        var symbols: std.ArrayList(std.debug.Symbol) = .empty;
        info.getSymbols(std.Options.debug_io, own_memory, own_memory, after_call -| 1, false, &symbols) catch continue;
        for (symbols.items) |symbol| {
            const at = symbol.source_location orelse continue;
            const file = files.own(own_memory, at.file_name) orelse continue;
            return .{ .file = a.dupe(u8, file) catch return null, .line = at.line };
        }
    }
    return null;
}

/// ` (ui/pages/orders.lynz:14)` for the end of a message, or nothing. Use an arena.
pub fn note(a: std.mem.Allocator, trace: ?*const std.builtin.StackTrace) []const u8 {
    const place = of(a, trace) orelse return "";
    return std.fmt.allocPrint(a, " ({f})", .{place}) catch "";
}

test "the app's own file that the compiler names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files: App = .{ .root = "/home/ann/shop", .cache = ".lynz-cache", .sources = &.{
        .{ .path = "ui/pages/index.lynz", .rel = "pages/index.lynz" },
        .{ .path = "ui/pages/orders/[id].lynz", .rel = "pages/orders/[id].lynz" },
        .{ .path = "ui/pages/about.lzig", .rel = "pages/about.lzig" },
    } };
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "/home/ann/shop/.lynz-cache/app/gen/pages/index.zig", "ui/pages/index.lynz" },
        .{ "/home/ann/shop/.lynz-cache/app/gen/pages/orders/[id].zig", "ui/pages/orders/[id].lynz" },
        .{ "/home/ann/shop/.lynz-cache/app/gen/pages/about.zig", "ui/pages/about.lzig" },
        // (the folder of a link to it)
        .{ "/private/home/ann/shop/.lynz-cache/app/gen/pages/index.zig", "ui/pages/index.lynz" },
        .{ "/home/ann/shop/.lynz-cache/app/gen/pages/other.zig", null },
        .{ "/home/ann/shop/.lynz-cache/app/gen/pages/index.txt", null },
        .{ "/home/ann/shop/.lynz-cache/app/main.zig", null },
        .{ "/home/ann/shop/.zig-cache/o/1/x.zig", null },
        .{ "/home/ann/shop/zig-pkg/other/x.zig", null },
        .{ "/home/ann/shop/app/models/order.zig", "app/models/order.zig" },
        .{ "/home/ann/shop/app/gen/x.zig", "app/gen/x.zig" },
        .{ "/home/ann/shop", null },
        .{ "/home/ann/shop/", null },
        .{ "/home/ann/shopping/x.zig", null },
        .{ "/opt/zig/lib/std/fmt.zig", null },
        .{ "", null },
        // from the folder that it built in
        .{ "gen/pages/index.zig", "ui/pages/index.lynz" },
        .{ "main.zig", null },
        .{ "../../app/models/order.zig", "app/models/order.zig" },
        .{ "../../../lyn-zig/src/http/app.zig", null },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const got = files.own(arena.allocator(), c[0]);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, got orelse return error.NotFound) else try std.testing.expect(got == null);
    }
}

test "the statement that an error came from" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("", note(a, null));
    const F = struct {
        var line: u32 = 0;

        fn fails() !void {
            line = @src().line + 1;
            _ = try std.fmt.parseInt(u8, "not a number", 10);
        }

        fn passesOn() !void {
            try fails();
        }

        fn caught(al: std.mem.Allocator) struct { ?Place, []const u8 } {
            passesOn() catch return .{ of(al, @errorReturnTrace()), note(al, @errorReturnTrace()) };
            unreachable;
        }
    };
    const before = app;
    defer _ = use(before);
    _ = use(null);
    try T.expect(F.caught(a)[0] == null);
    // This folder as the app's, and Zig's library as somebody else's
    _ = use(.{ .root = try std.Io.Dir.cwd().realPathFileAlloc(T.io, "src", a), .cache = ".lynz-cache", .sources = &.{} });
    const got = F.caught(a);
    // (other builds may have no trace, or no names of files)
    const place = got[0] orelse return if (@import("builtin").mode == .debug) error.NotFound else {};
    try T.expectEqualStrings("core/whence.zig", place.file);
    try T.expectEqual(F.line, place.line);
    try T.expectEqualStrings(try std.fmt.allocPrint(a, " (core/whence.zig:{d})", .{F.line}), got[1]);
}
