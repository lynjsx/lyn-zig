//! A project of .lynz and .lzig files, or of .lzig files only: the compiler, the generators and the command line take
//! both for the same. (Studio, the language server, the watcher and repositories have theirs in their own tests.)
const std = @import("std");
const T = std.testing;
const cli = @import("cli.zig");
const project = @import("../compiler/project.zig");
const codegen = @import("../compiler/codegen.zig");
const graph = @import("../compiler/graph.zig");
const source_file = @import("../compiler/source_file.zig");
const scaffold = @import("scaffold.zig");
const uikit = @import("../ui/uikit.zig");
const crud = @import("../ui/crud.zig");
const files = @import("../core/files.zig");
const db_mod = @import("../db/db.zig");

const head = "const lyn = @import(\"lyn\");\n";
const card = head ++ "pub fn Card(title: []const u8) lyn.Node {\n    return (<article>{title}</article>);\n}\n";

/// Runs `lynz` with these words, in the box's folder where they say `.`.
fn lynz(box: *uikit.Sandbox, code: u8, words: []const []const u8, says: []const []const u8) !void {
    const a = box.arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, "lynz");
    for (words) |w| try args.append(a, if (std.mem.eql(u8, w, ".")) box.dir else w);
    var w: std.Io.Writer.Allocating = .init(a);
    const got = try cli.run(T.allocator, T.io, args.items, &w.writer);
    errdefer std.debug.print("{d}: {s}\n", .{ got, w.written() });
    try T.expectEqual(code, got);
    for (says) |x| try T.expect(std.mem.indexOf(u8, w.written(), x) != null);
}

fn there(kit: uikit.Kit, rel: []const u8) !bool {
    return files.kindOf(T.io, try kit.path(rel)) != null;
}

/// Each source as "name without its extension", and what it is.
const shop = [_][2][]const u8{
    .{ "pages/layout", head ++ "pub fn Layout(children: lyn.Node) lyn.Node {\n    return (<body><Nav />{children}</body>);\n}\npub fn Nav() lyn.Node {\n    return (<nav>Menu</nav>);\n}\n" },
    .{ "pages/index", head ++ "const util = @import(\"../util.lynz\");\npub fn Index() lyn.Node {\n    return (<main><Card title={util.name} /></main>);\n}\n" },
    .{ "pages/blog/layout", head ++ "pub fn Layout(children: lyn.Node) lyn.Node {\n    return (<aside>{children}</aside>);\n}\n" },
    .{ "pages/blog/[slug]", head ++ "pub fn Post(slug: []const u8) lyn.Node {\n    return Layout((<Card title={slug} />));\n}\nfn Layout(children: lyn.Node) lyn.Node {\n    return (<main>{children}</main>);\n}\n" },
    .{ "pages/not_found", head ++ "pub fn NotFound() lyn.Node {\n    return (<main>Gone<Hint /></main>);\n}\npub fn Hint() lyn.Node {\n    return (<p>Look elsewhere</p>);\n}\n" },
    .{ "components/Card", card },
    .{ "api/health", "const lyn = @import(\"lyn\");\n//lyn:route GET /health\npub fn health(res: *lyn.Response) !void {\n    try res.text(\"ok\");\n}\n" },
    .{ "util", "pub const name = \"Shop\";\n" },
};

fn put(box: *uikit.Sandbox, comptime endings: []const []const u8) !void {
    for (shop, 0..) |s, i| try box.put(try std.fmt.allocPrint(box.arena.allocator(), "ui/{s}{s}", .{ s[0], endings[i % endings.len] }), s[1]);
}

fn noProblems(a: std.mem.Allocator, scan: *const project.ProjectScan) !void {
    errdefer std.debug.print("{s}\n", .{project.formatDiagnostics(a, scan.diagnostics.items, .text) catch ""});
    try T.expectEqual(@as(usize, 0), scan.diagnostics.items.len);
}

/// What the project is: its routes, its components and their layouts, and the app's main.zig, all without extensions.
fn shapeOf(kit: uikit.Kit) ![]const u8 {
    const a = kit.a;
    var scan = try project.ProjectScan.scan(a, T.io, kit.dir);
    try noProblems(a, &scan);
    var out: std.Io.Writer.Allocating = .init(a);
    for (scan.routes.items) |r| try out.writer.print("{s} {s} {s} {s}\n", .{ r.method, r.path, r.symbol, source_file.stem(r.source_file).? });
    for ((try graph.build(a, &scan, null)).components) |c| try out.writer.print("{s} {s} {f}\n", .{ c.id, c.route orelse "", std.json.fmt(c.layouts, .{}) });
    const app = try scan.emitApp(T.io, .{ .lyn_root = ".", .sqlite = false });
    var main = try files.read(a, T.io, try std.fs.path.join(a, &.{ app, "main.zig" }), 1 << 20);
    for (source_file.endings) |e| main = try std.mem.replaceOwned(u8, a, main, e, "");
    try out.writer.writeAll(main);
    for (scan.rels.items) |rel| {
        // the code of each file, and the file itself under its own name: what the app has in it
        try T.expect(files.kindOf(T.io, try std.fmt.allocPrint(a, "{s}/gen/{s}.zig", .{ app, source_file.stem(rel).? })) != null);
        try T.expect(files.kindOf(T.io, try std.fmt.allocPrint(a, "{s}/src/{s}", .{ app, rel })) != null);
    }
    return out.written();
}

test "a project of both is the same as one of either" {
    var shapes: [3][]const u8 = undefined;
    var boxes: [3]uikit.Sandbox = undefined;
    inline for ([_][]const []const u8{ &.{".lynz"}, &.{ ".lynz", ".lzig", ".lzig" }, &.{".lzig"} }, 0..) |endings, i| {
        const kit = try boxes[i].init();
        errdefer boxes[i].deinit();
        try put(&boxes[i], endings);
        shapes[i] = try std.mem.replaceOwned(u8, kit.a, try shapeOf(kit), kit.dir, "");
    }
    defer for (&boxes) |*b| b.deinit();
    try T.expectEqualStrings(shapes[0], shapes[1]);
    try T.expectEqualStrings(shapes[0], shapes[2]);
    for ([_][]const u8{
        "GET / Index /ui/pages/index\n",                                                                "GET /blog/{slug} Post /ui/pages/blog/[slug]\n",
        "GET /health health /ui/api/health\n",                                                          "components/Card.Card  []\n",
        "pages/index.Index / [\"pages/layout.Layout\"]\n",                                              ".not_found = notFound,",
        "pages/blog/[slug].Post /blog/{slug} [\"pages/layout.Layout\",\"pages/blog/layout.Layout\"]\n", ".layout = layout",
    }) |want| {
        errdefer std.debug.print("{s}\nnot in:\n{s}\n", .{ want, shapes[2] });
        try T.expect(std.mem.indexOf(u8, shapes[2], want) != null);
    }
    // No component of a layout or of the 404 page is a page, and no Layout of a page is one for others
    for ([_]struct { []const u8, usize }{ .{ "GET ", 3 }, .{ "\nfn layout", 2 }, .{ "    .layout = ", 1 }, .{ "    .not_found = ", 1 } }) |c| {
        errdefer std.debug.print("{s} in:\n{s}\n", .{ c[0], shapes[2] });
        try T.expectEqual(c[1], std.mem.count(u8, shapes[2], c[0]));
    }
}

test "a renamed file changes no address, and nothing of the old one stays" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    try put(&box, &.{".lynz"});
    const before = try shapeOf(kit);
    for ([_][]const u8{ "ui/pages/index", "ui/components/Card" }) |name| {
        try std.Io.Dir.cwd().rename(try kit.path(try std.fmt.allocPrint(kit.a, "{s}.lynz", .{name})), std.Io.Dir.cwd(), try kit.path(try std.fmt.allocPrint(kit.a, "{s}.lzig", .{name})), T.io);
    }
    try T.expectEqualStrings(before, try shapeOf(kit));
    for ([_][]const u8{ "pages/index", "components/Card" }) |name| {
        try T.expect(!try there(kit, try std.fmt.allocPrint(kit.a, ".lyn-cache/app/src/{s}.lynz", .{name})));
        try T.expect(try there(kit, try std.fmt.allocPrint(kit.a, ".lyn-cache/app/src/{s}.lzig", .{name})));
    }
}

test "one component's file with both extensions is an error that names the two" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    try box.put("ui/components/Card.lynz", card);
    try box.put("ui/components/Card.lzig", card);
    try lynz(&box, 1, &.{ "check", "." }, &.{ "error[LYNZ013]", "ui/components/Card.lynz and ", "ui/components/Card.lzig are the same" });
    // Also when the two have nothing in common but their name, and where only a disk that ignores case takes them for one
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, []const u8, usize };
    for ([_]Case{ .{ "a/x.lynz", "a/x.lzig", 2 }, .{ "a/x.lzig", "a/X.lynz", 2 }, .{ "ui/pages/layout.lynz", "ui/pages/layout.lzig", 2 }, .{ "ui/pages/not_found.lzig", "ui/pages/not_found.lynz", 2 }, .{ "ui/pages/[slug].lynz", "ui/pages/[slug].lzig", 2 }, .{ "a/x.lynz", "b/x.lzig", 0 }, .{ "a/x.lynz", "a/x.lynz.lzig", 0 }, .{ "a/x.lynz", "a/X.lynz", 0 } }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        const made = try codegen.generate(arena.allocator(), &.{ .{ .path = c[0], .rel = c[0], .src = "const a = 1;\n" }, .{ .path = c[1], .rel = c[1], .src = "const b = 1;\n" } });
        try T.expectEqual(c[2], made.diagnostics.len);
        for (made.diagnostics, 0..) |d, i| {
            try T.expectEqualStrings(if (i == 0) c[0] else c[1], d.file);
            for ([_][]const u8{ c[0], c[1] }) |name| try T.expect(std.mem.indexOf(u8, d.message, name) != null);
        }
    }
    // A generator writes into neither of them
    try box.expectRefused(422, "with either extension", kit.installSource("Card", card, true));
}

test "names that only look like a source are none" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    for ([_][]const u8{ "Card.lzig.txt", "Card.lzig~", "Card.zig", "Card.LZIG", ".lzig" }) |name| try box.put(try std.fmt.allocPrint(kit.a, "ui/components/{s}", .{name}), "nothing for a compiler <<<");
    const scan = try project.ProjectScan.scan(kit.a, T.io, kit.dir);
    try T.expectEqual(@as(usize, 0), scan.files.items.len + scan.diagnostics.items.len);
}

test "the generators write the project's extension, and never a second file" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    const a = kit.a;
    try box.put("lyn.json", "{\"extension\": \"lzig\", \"database\": \"app.sqlite\"}");
    const cfg = try kit.config();
    try T.expectEqualStrings("ui/components/Modal.lzig", try kit.add("Modal", false));
    try box.expectRefused(409, "Modal.lzig is already there", kit.add("Modal", false));
    try T.expect(try kit.isInstalled(&cfg, "Modal"));
    // One that is there with the other extension is refused, or replaced where it is
    try box.put("ui/components/Card.lynz", head ++ "pub fn Card() lyn.Node { return (<b>mine</b>); }\n");
    try box.expectRefused(409, "ui/components/Card.lynz is already there", kit.installSource("Card", card, false));
    try T.expectEqualStrings("ui/components/Card.lynz", try kit.installSource("Card", card, true));
    try T.expectEqualStrings(card, try box.read("ui/components/Card.lynz"));
    try T.expect(!try there(kit, "ui/components/Card.lzig"));
    // A bundle, also an old one that names its file
    const bundle = try std.json.Stringify.valueAlloc(a, try kit.exportOf("ui/components/Modal.lzig", .{}), .{});
    try std.Io.Dir.cwd().deleteFile(T.io, try kit.path("ui/components/Modal.lzig"));
    try T.expectEqualStrings("ui/components/Modal.lzig", try kit.installText(bundle, false));
    const old = try std.json.Stringify.valueAlloc(a, .{ .format = "lyn-ui-bundle/v1", .filename = "Tile.lynz", .source = head ++ "pub fn Tile() lyn.Node { return (<b>x</b>); }\n" }, .{});
    try T.expectEqualStrings("ui/components/Tile.lzig", try kit.installText(old, false));
    if (db_mod.sqlite_enabled) {
        try T.expectEqualStrings("ui/pages/notes.lzig", (try crud.generate(kit, "note", &.{"title"}, .{})).page);
        try std.Io.Dir.cwd().rename(try kit.path("ui/pages/notes.lzig"), std.Io.Dir.cwd(), try kit.path("ui/pages/notes.lynz"), T.io);
        try box.expectRefused(409, "ui/pages/notes.lynz is already there", crud.generate(kit, "note", &.{}, .{}));
        try T.expectEqualStrings("ui/pages/notes.lynz", (try crud.generate(kit, "note", &.{}, .{ .force = true })).page);
        try T.expect(!try there(kit, "ui/pages/notes.lzig"));
    }
    const scan = try project.ProjectScan.scan(a, T.io, kit.dir);
    try noProblems(a, &scan);
}

test "lynz new --ext names every source, and lyn.json remembers it" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    for ([_][]const u8{ "fullstack", "minimal", "api", "saas" }) |preset| for (source_file.extensions) |x| {
        const name = try std.fmt.allocPrint(kit.a, "{s}-{s}", .{ preset, x });
        const dir = try kit.path(name);
        errdefer std.debug.print("{s}\n", .{name});
        try lynz(&box, 0, &.{ "new", dir, try std.fmt.allocPrint(kit.a, "--{s}", .{preset}), try std.fmt.allocPrint(kit.a, "--ext={s}", .{x}) }, &.{"  + lyn.json\n"});
        const cfg = try project.ProjectConfig.loadOrDefault(kit.a, T.io, dir);
        try T.expectEqualStrings(x, cfg.extension);
        const scan = try project.ProjectScan.scan(kit.a, T.io, dir);
        try T.expect(scan.rels.items.len > 0 and !scan.hasErrors());
        for (scan.rels.items) |rel| try T.expect(std.mem.endsWith(u8, rel, x));
        for (scaffold.filesOf(std.meta.stringToEnum(scaffold.Preset, preset).?)) |f| {
            const stem = source_file.stem(f.path) orelse continue;
            try T.expect(try there(kit, try std.fmt.allocPrint(kit.a, "{s}/{s}.{s}", .{ name, stem, x })));
        }
    };
    try T.expect(std.mem.indexOf(u8, try box.read("minimal-lzig/lyn.json"), "\"components\": \"ui/components\",\n  \"extension\": \"lzig\",\n") != null);
    const made = try kit.path("other");
    // (the value may be a word of its own; without --ext it is .lynz)
    try lynz(&box, 0, &.{ "new", "--ext", "lzig", try kit.path("words") }, &.{"  + ui/pages/index.lzig\n"});
    try lynz(&box, 0, &.{ "new", try kit.path("plain") }, &.{"  + ui/pages/index.lynz\n"});
    try T.expect(std.mem.indexOf(u8, try box.read("plain/lyn.json"), "\"extension\": \"lynz\"") != null);
    for ([_][]const u8{ "--ext=zig", "--ext=.lzig", "--ext=LZIG", "--ext=", "--ext=../lzig" }) |wrong| {
        try lynz(&box, 1, &.{ "new", made, wrong }, &.{ "Unknown extension '", ".lynz or .lzig" });
        try T.expect(!try there(kit, "other"));
    }
    try lynz(&box, 1, &.{ "new", made, "--ext" }, &.{"--ext needs a value: --ext=..."});
    try T.expect(!try there(kit, "other"));
    // Written again with the other extension: over the files that are there
    try lynz(&box, 0, &.{ "new", try kit.path("plain"), "--force", "--ext=lzig" }, &.{"  + ui/pages/index.lynz\n"});
    try T.expect(!try there(kit, "plain/ui/pages/index.lzig"));
}

test "the command line takes files of both, and says their real names" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    try put(&box, &.{ ".lzig", ".lynz" });
    try lynz(&box, 0, &.{ "list", "." }, &.{ "8 source file(s)", "ui/api/health.lzig" });
    try lynz(&box, 0, &.{ "compile", ".", "--lyn-root", "." }, &.{"Compiled 8 source file(s) into "});
    const one = try kit.path("ui/pages/blog/layout.lzig");
    try lynz(&box, 0, &.{ "compile", one }, &.{ "=== Zig (", "blog/layout.lzig) ===", "Generated by lynz from layout.lzig" });
    try box.put("ui/pages/blog/broken.lzig", head ++ "pub fn Broken() lyn.Node {\n    return (<p>x</b>);\n}\n");
    try lynz(&box, 1, &.{ "check", "." }, &.{"ui/pages/blog/broken.lzig:3:"});
}
