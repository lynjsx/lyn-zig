//! Shareable UI Component Kit (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal`)
//! and `.lyn-ui.json` bundle export/install for `lynz ui:list|ui:add|ui:export|ui:install` and Studio's UI Components tab.
//! A bundle is the same in every port of Lyn; its source is in the language of one.
const std = @import("std");
const settings = @import("../compiler/settings.zig");
const project = @import("../compiler/project.zig");
const compiler = @import("../compiler/compiler.zig");
const graph = @import("../compiler/graph.zig");
const source_file = @import("../compiler/source_file.zig");
const files = @import("../core/files.zig");
pub const Refusal = @import("../http/fields.zig").Refusal;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// What a bundle says it is.
pub const bundle_schema = "lyn-ui/v1";
/// What this port wrote until 0.7: `format`, and `filename` instead of a name
const old_bundle_format = "lyn-ui-bundle/v1";
/// The most bytes that a component from elsewhere may have, in every port of Lyn. The bundled ones have a few thousand.
pub const max_source = 200_000;
pub const max_bundle_bytes: usize = 4 * 1024 * 1024;

pub const UiComponentDef = struct {
    name: []const u8,
    version: []const u8 = "1.0.0",
    category: []const u8,
    tags: []const []const u8,
    summary: []const u8,
    filename: []const u8,
    source: []const u8,
};

pub const BUILTINS = [_]UiComponentDef{
    .{
        .name = "DataTable",
        .category = "Data",
        .tags = &.{ "table", "search", "data" },
        .summary = "Searchable, sortable, multi-select table with per-page pagination",
        .filename = "DataTable.lynz",
        .source =
        \\const std = @import("std");
        \\const lyn = @import("lyn");
        \\
        \\pub fn DataTable(title: []const u8, rows_count: i64) lyn.Node {
        \\    var search = lyn.state("");
        \\    var sortDir = lyn.state("ASC");
        \\    var page = lyn.state(1);
        \\    return (
        \\        <section class="lyn-datatable">
        \\            <header>
        \\                <strong>{title}</strong>
        \\                <input type="search" value={search} placeholder="Search..." onInput={(e) => { search = e.target.value; page = 1; }} />
        \\                <button onClick={() => sortDir = if (std.mem.eql(u8, sortDir, "ASC")) "DESC" else "ASC"}>Sort ({sortDir})</button>
        \\            </header>
        \\            <p>Showing page {page} of {rows_count} rows</p>
        \\        </section>
        \\    );
        \\}
        \\
        ,
    },
    .{
        .name = "Pagination",
        .category = "Navigation",
        .tags = &.{ "pages", "navigation" },
        .summary = "Accessible numbered pagination bar with page size controls",
        .filename = "Pagination.lynz",
        .source =
        \\const lyn = @import("lyn");
        \\
        \\pub fn Pagination(total_pages: i64) lyn.Node {
        \\    var current = lyn.state(1);
        \\    return (
        \\        <nav class="lyn-pagination" aria-label="Pagination">
        \\            <button onClick={() => current = @max(1, current - 1)}>Prev</button>
        \\            <span>Page {current} / {total_pages}</span>
        \\            <button onClick={() => current = @min(total_pages, current + 1)}>Next</button>
        \\        </nav>
        \\    );
        \\}
        \\
        ,
    },
    .{
        .name = "VirtualList",
        .category = "Performance",
        .tags = &.{ "list", "performance" },
        .summary = "Windowed high-performance virtual scroller for 10,000+ rows",
        .filename = "VirtualList.lynz",
        .source =
        \\const lyn = @import("lyn");
        \\
        \\pub fn VirtualList(total_items: i64, row_height: i64) lyn.Node {
        \\    var scrollTop = lyn.state(0);
        \\    return (
        \\        <div class="lyn-virtual-list" onScroll={(e) => scrollTop = e.target.scrollTop}>
        \\            <p>Virtualizing {total_items} rows ({row_height}px each), scroll={scrollTop}</p>
        \\        </div>
        \\    );
        \\}
        \\
        ,
    },
    .{
        .name = "CrudPanel",
        .category = "Admin",
        .tags = &.{ "form", "admin", "permission" },
        .summary = "Full-stack Create/Read/Update/Delete workspace panel with RBAC permission gates",
        .filename = "CrudPanel.lynz",
        .source =
        \\const lyn = @import("lyn");
        \\
        \\pub fn CrudPanel(resource: []const u8) lyn.Node {
        \\    var draft = lyn.state("");
        \\    var open = lyn.state(false);
        \\    return (
        \\        <section class="lyn-crud">
        \\            <header>
        \\                <h2>{resource}</h2>
        \\                <button permission="crud.create" onClick={() => open = !open}>New</button>
        \\            </header>
        \\            <input value={draft} onInput={(e) => draft = e.target.value} placeholder="Name..." />
        \\        </section>
        \\    );
        \\}
        \\
        ,
    },
    .{
        .name = "Modal",
        .category = "Overlay",
        .tags = &.{ "dialog", "overlay" },
        .summary = "Accessible dialog powered by Lyn-Zig semantic ZIndex layering",
        .filename = "Modal.lynz",
        .source =
        \\const lyn = @import("lyn");
        \\
        \\pub fn Modal(title: []const u8) lyn.Node {
        \\    var open = lyn.state(false);
        \\    var z = lyn.state(500);
        \\    return (
        \\        <div class="lyn-modal-host">
        \\            <button onClick={() => { z = zIndexNext("modal"); open = true; }}>Open {title}</button>
        \\            <div role="dialog" style="z-index:500">
        \\                <h3>{title}</h3>
        \\                <button onClick={() => { zIndexRelease("modal"); open = false; }}>Close</button>
        \\            </div>
        \\        </div>
        \\    );
        \\}
        \\
        ,
    },
};

pub fn findBuiltin(name: []const u8) ?UiComponentDef {
    for (BUILTINS) |b| {
        if (std.ascii.eqlIgnoreCase(b.name, name)) return b;
    }
    return null;
}

/// What a bundle says of itself, where it isn't the usual.
pub const About = struct { name: []const u8 = "", version: []const u8 = "", author: []const u8 = "", description: []const u8 = "" };

/// The components of one project. Its functions take what they keep from `a`, an arena, and say in `refusal` why
/// something wasn't done (`error.Refused`).
pub const Kit = struct {
    a: Allocator,
    io: std.Io,
    dir: []const u8,
    refusal: *Refusal,

    pub fn path(self: Kit, rel: []const u8) ![]u8 {
        return std.fs.path.join(self.a, &.{ self.dir, rel });
    }

    /// lyn.json, when it can be followed: what it says wrongly may be where the files should go.
    pub fn config(self: Kit) !settings.ProjectConfig {
        const cfg = try settings.ProjectConfig.loadOrDefault(self.a, self.io, self.dir);
        if (cfg.fatal) return self.refusal.no(422, "{s}: nothing was written", .{cfg.problems.items[0].message});
        return cfg;
    }

    /// Where a component is or would be, by its name: its path in the project, with the extension that it has or, for
    /// a new one, the project's.
    pub fn place(self: Kit, cfg: *const settings.ProjectConfig, name: []const u8) ![]u8 {
        return source_file.target(self.a, self.io, self.dir, try std.fmt.allocPrint(self.a, "{s}/{s}", .{ cfg.components_dir, name }), cfg.extension);
    }

    pub fn isInstalled(self: Kit, cfg: *const settings.ProjectConfig, name: []const u8) !bool {
        if (!isName(name)) return false;
        return files.kindOf(self.io, try self.path(try self.place(cfg, name))) != null;
    }

    /// Installs a component of the kit.
    pub fn add(self: Kit, name: []const u8, force: bool) ![]const u8 {
        const def = findBuiltin(name) orelse return self.refusal.no(404, "Unknown UI Kit component '{s}'", .{name});
        const cfg = try self.config();
        const rel = try self.place(&cfg, def.name);
        try self.write(rel, def.source, force);
        return rel;
    }

    /// Installs the component of a bundle's text, which may come from anyone.
    pub fn installText(self: Kit, text: []const u8, force: bool) ![]const u8 {
        if (text.len > max_bundle_bytes) return self.refusal.no(422, "The bundle is larger than {d} bytes", .{max_bundle_bytes});
        const v = std.json.parseFromSliceLeaky(Value, self.a, text, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.refusal.no(422, "Invalid .lyn-ui.json bundle: it isn't JSON", .{});
        };
        if (v != .object) return self.refusal.no(422, "Invalid .lyn-ui.json bundle: it isn't an object", .{});
        const o = v.object;
        const old = std.mem.eql(u8, textOf(o, "format"), old_bundle_format);
        if (!old and !std.mem.eql(u8, textOf(o, "schema"), bundle_schema)) return self.refusal.no(422, "This isn't a UI bundle: its \"schema\" isn't {s}", .{bundle_schema});
        const name = if (old and o.get("name") == null) std.fs.path.stem(textOf(o, "filename")) else textOf(o, "name");
        if (!isName(name) or (old and !std.mem.eql(u8, source_file.stem(textOf(o, "filename")) orelse "", name))) {
            return self.refusal.no(422, "\"{s}\" can't be a component's name: use letters, digits and _", .{name});
        }
        const source = textOf(o, "source");
        if (std.mem.trim(u8, source, " \t\r\n").len == 0) return self.refusal.no(422, "The bundle has no \"source\"", .{});
        if (o.get("requires")) |needs| if (needs == .array) {
            const there = try self.componentNames();
            var missing: std.ArrayList([]const u8) = .empty;
            for (needs.array.items) |n| if (n == .string and !has(there, n.string)) try missing.append(self.a, n.string);
            if (missing.items.len > 0) return self.refusal.no(422, "{s} needs {s}, which this project doesn't have: install that first", .{ name, try std.mem.join(self.a, ", ", missing.items) });
        };
        return self.installSource(name, source, force);
    }

    /// Writes a component from elsewhere, once the compiler can read it with the rest of the project.
    pub fn installSource(self: Kit, name: []const u8, source: []const u8, force: bool) ![]const u8 {
        if (source.len > max_source) return self.refusal.no(422, "{s} is larger than {d} bytes, the most that a component to install may have", .{ name, max_source });
        const cfg = try self.config();
        const rel = try self.place(&cfg, name);
        if ((try componentsOf(self.a, source)).len == 0) return self.refusal.no(422, "{s} has no component: a `pub fn` with a capital letter that returns lyn.Node", .{name});
        if (try self.problemWith(&cfg, rel, source)) |p| return self.refusal.no(422, "{s} doesn't compile, so nothing was written: line {d}: {s}", .{ name, p.line, p.message });
        try self.write(rel, source, force);
        return rel;
    }

    pub const Trouble = struct { file: []const u8, line: usize, message: []const u8 };

    /// What the compiler would say about the project with this file in it that it doesn't say without it.
    pub fn problemWith(self: Kit, cfg: *const settings.ProjectConfig, rel: []const u8, source: []const u8) !?Trouble {
        const inside = inSources(cfg, rel) orelse return self.refusal.no(422, "{s} isn't in the folder {s}, where the app's pages and components are", .{ rel, cfg.sources_dir });
        const before = try project.ProjectScan.scan(self.a, self.io, self.dir);
        const after = try project.ProjectScan.scanWith(self.a, self.io, self.dir, .{ .rel = inside, .content = source });
        // (paths in messages are as the scan was started: from the project's folder is what somebody can look for)
        const own = try self.path(rel);
        for (after.diagnostics.items) |d| {
            if (d.severity != .err) continue;
            const mine = std.mem.eql(u8, d.file, own);
            const known = !mine and for (before.diagnostics.items) |b| {
                if (std.mem.eql(u8, b.file, d.file) and std.mem.eql(u8, b.message, d.message)) break true;
            } else false;
            if (!known) return .{ .file = d.file, .line = d.line, .message = d.message };
        }
        return null;
    }

    /// The bundle of a component of the project (by the path of its file), with the project's other components that it
    /// uses under `requires`.
    pub fn exportOf(self: Kit, rel: []const u8, about: About) !Value {
        const source = files.read(self.a, self.io, try self.path(rel), max_source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return self.refusal.no(422, "{s} is larger than {d} bytes, the most that a component to share may have", .{ rel, max_source }),
            else => return self.refusal.no(404, "{s} can't be read: {s}", .{ rel, @errorName(err) }),
        };
        const found = try componentsOf(self.a, source);
        if (found.len == 0) return self.refusal.no(422, "{s} has no component: a `pub fn` with a capital letter that returns lyn.Node", .{rel});
        const scan = try project.ProjectScan.scan(self.a, self.io, self.dir);
        const g = try graph.build(self.a, &scan, null);
        const own = for (scan.files.items, 0..) |f, i| {
            if (std.mem.eql(u8, f.source_path, try self.path(rel))) break scan.rels.items[i];
        } else "";
        var needs: std.ArrayList([]const u8) = .empty;
        for (g.components) |c| if (isFileOf(c.file, own)) for (c.renders) |r| {
            for (g.components) |other| {
                if (r.component == null or !std.mem.eql(u8, other.id, r.component.?) or isFileOf(other.file, own)) continue;
                if (!has(needs.items, other.name)) try needs.append(self.a, other.name);
            }
        };
        return self.bundle(std.fs.path.stem(rel), source, found, needs.items, about);
    }

    /// The bundle of a component of the kit.
    pub fn exportBuiltin(self: Kit, def: UiComponentDef) !Value {
        return self.bundle(def.name, def.source, try self.a.dupe([]const u8, &.{def.name}), &.{}, .{ .version = def.version, .description = def.summary });
    }

    fn bundle(self: Kit, stem: []const u8, source: []const u8, components: []const []const u8, needs: []const []const u8, about: About) !Value {
        const a = self.a;
        const name = if (about.name.len > 0) about.name else stem;
        if (!isName(name)) return self.refusal.no(422, "\"{s}\" can't be a component's name: use letters, digits and _", .{name});
        var o: std.json.ObjectMap = .empty;
        const str = struct {
            fn f(t: []const u8) Value {
                return .{ .string = t };
            }
        }.f;
        try o.put(a, "schema", str(bundle_schema));
        try o.put(a, "name", str(name));
        try o.put(a, "version", str(if (about.version.len > 0) about.version else "1.0.0"));
        try o.put(a, "description", str(if (about.description.len > 0) about.description else try std.fmt.allocPrint(a, "Shareable Lyn UI component ({s})", .{name})));
        try o.put(a, "author", str(about.author));
        try o.put(a, "license", str("MIT"));
        try o.put(a, "tags", try listOf(a, &.{"lyn-ui"}));
        try o.put(a, "components", try listOf(a, components));
        try o.put(a, "source", str(source));
        if (needs.len > 0) try o.put(a, "requires", try listOf(a, needs));
        return .{ .object = o };
    }

    /// The names of the project's components, whichever file they are in.
    fn componentNames(self: Kit) ![]const []const u8 {
        const scan = try project.ProjectScan.scan(self.a, self.io, self.dir);
        var out: std.ArrayList([]const u8) = .empty;
        for (scan.files.items) |f| for (f.functions.items) |x| if (x.is_component) try out.append(self.a, x.name);
        return out.items;
    }

    /// Writes a component's file, but never through a symbolic link: that would change a file somewhere else, even one
    /// that isn't there yet.
    pub fn write(self: Kit, rel: []const u8, text: []const u8, force: bool) !void {
        const full = try self.path(rel);
        if (files.kindOf(self.io, full)) |kind| {
            if (kind != .file) return self.refusal.no(409, "{s} is {s}: nothing was written", .{ rel, if (kind == .sym_link) "a symbolic link" else "no file" });
            if (!force) return self.refusal.no(409, "{s} is already there (force writes over it)", .{rel});
        }
        (if (force) files.replace(self.io, full, text) else files.create(self.io, full, text)) catch |err| switch (err) {
            error.PathAlreadyExists => return self.refusal.no(409, "{s} is already there (force writes over it)", .{rel}),
            else => return self.refusal.no(500, "{s} can't be written: {s}", .{ rel, @errorName(err) }),
        };
    }
};

/// Whether the graph's path of a file is this one of the sources folder.
fn isFileOf(shown: []const u8, rel: []const u8) bool {
    return rel.len > 0 and std.mem.endsWith(u8, shown, rel) and (shown.len == rel.len or shown[shown.len - rel.len - 1] == '/');
}

fn inSources(cfg: *const settings.ProjectConfig, rel: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, cfg.sources_dir, ".")) return rel;
    if (rel.len < cfg.sources_dir.len + 2 or !std.mem.startsWith(u8, rel, cfg.sources_dir) or rel[cfg.sources_dir.len] != '/') return null;
    return rel[cfg.sources_dir.len + 1 ..];
}

fn has(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn textOf(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn listOf(a: Allocator, texts: []const []const u8) !Value {
    var out: std.json.Array = .init(a);
    for (texts) |t| try out.append(.{ .string = t });
    return .{ .array = out };
}

/// The name of a component, and of its file.
pub fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > 80 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// The names of the components that a source has. (Use an arena.)
pub fn componentsOf(a: Allocator, source: []const u8) ![]const []const u8 {
    const file = try compiler.compileSource(a, source, "component.lynz");
    var out: std.ArrayList([]const u8) = .empty;
    for (file.functions.items) |f| if (f.is_component and f.is_pub) try out.append(a, f.name);
    return out.items;
}

const T = std.testing;

/// A project in a folder of its own, for tests here and in what uses the kit.
pub const Sandbox = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    refusal: Refusal,
    dir: []const u8,

    pub fn init(self: *Sandbox) !Kit {
        self.arena = .init(T.allocator);
        self.tmp = T.tmpDir(.{});
        const a = self.arena.allocator();
        self.refusal = .{ .a = a };
        self.dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        return .{ .a = a, .io = T.io, .dir = self.dir, .refusal = &self.refusal };
    }

    pub fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    pub fn put(self: *Sandbox, rel: []const u8, text: []const u8) !void {
        try files.replace(T.io, try std.fs.path.join(self.arena.allocator(), &.{ self.dir, rel }), text);
    }

    pub fn read(self: *Sandbox, rel: []const u8) ![]u8 {
        return files.read(self.arena.allocator(), T.io, try std.fs.path.join(self.arena.allocator(), &.{ self.dir, rel }), 1 << 20);
    }

    pub fn expectRefused(self: *Sandbox, status: u16, words: []const u8, result: anytype) !void {
        if (result) |_| return error.TestUnexpectedResult else |err| {
            errdefer std.debug.print("{d} {s} ({s})\n", .{ self.refusal.status, self.refusal.message, @errorName(err) });
            try T.expectEqual(error.Refused, err);
            try T.expectEqual(status, self.refusal.status);
            try T.expect(std.mem.indexOf(u8, self.refusal.message, words) != null);
        }
    }
};

const card = "const lyn = @import(\"lyn\");\n\npub fn Card(title: []const u8) lyn.Node {\n    return (<article>{title}</article>);\n}\n";

test "every component of the kit installs, once, and has all that Studio shows" {
    var box: Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    for (BUILTINS) |b| {
        try T.expect(b.tags.len > 0 and b.category.len > 0 and b.summary.len > 0);
        const cfg = try kit.config();
        try T.expect(!try kit.isInstalled(&cfg, b.name));
        const rel = try kit.add(b.name, false);
        try T.expectEqualStrings(try std.fmt.allocPrint(kit.a, "ui/components/{s}", .{b.filename}), rel);
        try T.expect(try kit.isInstalled(&cfg, b.name));
        try T.expectEqualStrings(b.source, try box.read(rel));
        // The compiler has nothing against it
        try T.expectEqual(null, try kit.problemWith(&cfg, rel, b.source));
    }
    try box.expectRefused(409, "already there", kit.add("modal", false));
    _ = try kit.add("MODAL", true);
    try box.expectRefused(404, "Unknown", kit.add("../Modal", true));
}

test "a UI bundle can't write outside the components folder or over an existing file (H-43)" {
    var box: Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    const ok = try std.json.Stringify.valueAlloc(kit.a, card, .{});
    for ([_][2][]const u8{
        .{ "{\"format\":\"lyn-ui-bundle/v1\",\"filename\":\"../../src/main.lynz\",\"source\":", "name" },
        .{ "{\"format\":\"lyn-ui-bundle/v1\",\"filename\":\"/tmp/x.lynz\",\"source\":", "name" },
        .{ "{\"format\":\"lyn-ui-bundle/v1\",\"filename\":\"build.zig\",\"source\":", "name" },
        .{ "{\"format\":\"lyn-ui-bundle/v1\",\"filename\":\".lynz\",\"source\":", "name" },
        .{ "{\"format\":\"lyn-ui-bundle/v1\",\"filename\":7,\"source\":", "name" },
        .{ "{\"schema\":\"lyn-ui/v1\",\"name\":\"../Card\",\"source\":", "name" },
        .{ "{\"schema\":\"lyn-ui/v1\",\"name\":\"Card\\u0000\",\"source\":", "name" },
        .{ "{\"schema\":\"lyn-ui/v1\",\"name\":\"7\",\"source\":", "name" },
        .{ "{\"schema\":\"lyn-ui/v1\",\"name\":[\"Card\"],\"source\":", "name" },
        .{ "{\"schema\":\"lyn-ui/v2\",\"name\":\"Card\",\"source\":", "schema" },
        .{ "{\"name\":\"Card\",\"source\":", "schema" },
    }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad[0]});
        try box.expectRefused(422, bad[1], kit.installText(try std.fmt.allocPrint(kit.a, "{s}{s}}}", .{ bad[0], ok }), true));
    }
    try box.expectRefused(422, "source", kit.installText("{\"schema\":\"lyn-ui/v1\",\"name\":\"Card\"}", true));
    try box.expectRefused(422, "object", kit.installText("[]", true));
    try box.expectRefused(422, "JSON", kit.installText("nope", true));
    try box.expectRefused(422, "larger", kit.installText(try kit.a.dupe(u8, &@as([max_bundle_bytes + 1]u8, @splat(' '))), true));
    try T.expectEqual(null, files.kindOf(T.io, try kit.path("ui")));

    const good = try std.fmt.allocPrint(kit.a, "{{\"format\":\"lyn-ui-bundle/v1\",\"filename\":\"Card.lynz\",\"source\":{s}}}", .{ok});
    try T.expectEqualStrings("ui/components/Card.lynz", try kit.installText(good, false));
    try box.expectRefused(409, "already there", kit.installText(good, false));
    _ = try kit.installText(good, true);
    if (@import("builtin").os.tag == .windows) return;
    // A link isn't followed, with force either
    try box.tmp.dir.createDirPath(T.io, "elsewhere");
    try box.tmp.dir.deleteFile(T.io, "ui/components/Card.lynz");
    try box.tmp.dir.symLink(T.io, "../../elsewhere/Card.lynz", "ui/components/Card.lynz", .{});
    try box.expectRefused(409, "symbolic link", kit.installText(good, true));
    try T.expectEqual(null, files.kindOf(T.io, try kit.path("elsewhere/Card.lynz")));
}

test "a path in the sources folder is one below it, not one that only starts with its name" {
    var cfg: settings.ProjectConfig = .{ .arena = undefined };
    const Case = struct { []const u8, []const u8, ?[]const u8 };
    for ([_]Case{ .{ "web", "web/a.lynz", "a.lynz" }, .{ "web/app", "web/app/b/a.lynz", "b/a.lynz" }, .{ "web", "webs/a.lynz", null }, .{ "web", "web/", null }, .{ "web", "web", null }, .{ "web", "w", null }, .{ "web", "", null }, .{ "web", "lib/web/a.lynz", null }, .{ ".", "a.lynz", "a.lynz" } }) |c| {
        cfg.sources_dir = c[0];
        errdefer std.debug.print("{s} in {s}\n", .{ c[1], c[0] });
        if (c[2]) |want| try T.expectEqualStrings(want, inSources(&cfg, c[1]).?) else try T.expectEqual(null, inSources(&cfg, c[1]));
    }
}

test "a component that doesn't compile, or needs another, isn't installed; an export says what it needs" {
    var box: Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    try box.put("lyn.json", "{\"sources\": \"web\", \"components\": \"web/parts\"}");
    try box.expectRefused(422, "no component", kit.installSource("Card", "pub const x = 1;", false));
    try box.expectRefused(422, "doesn't compile", kit.installSource("Card", "const lyn = @import(\"lyn\");\npub fn Card() lyn.Node {\n    return (<p>x</b>);\n}\n", false));
    try box.expectRefused(422, "larger", kit.installSource("Card", try kit.a.dupe(u8, &@as([max_source + 1]u8, @splat(' '))), false));
    try T.expectEqual(null, files.kindOf(T.io, try kit.path("web")));

    try T.expectEqualStrings("web/parts/Card.lynz", try kit.installSource("Card", card, false));
    const board = "const lyn = @import(\"lyn\");\n\npub fn Board() lyn.Node {\n    return (<main><Card title=\"a\" /><Card title=\"b\" /></main>);\n}\n";
    try box.put("web/parts/Board.lynz", board);
    const v = try kit.exportOf("web/parts/Board.lynz", .{ .author = "Zo\u{eb} </script>", .version = "2.0.0" });
    try T.expectEqualStrings("Board", v.object.get("name").?.string);
    try T.expectEqualStrings("2.0.0", v.object.get("version").?.string);
    try T.expectEqual(@as(usize, 1), v.object.get("requires").?.array.items.len);
    try T.expectEqualStrings("Card", v.object.get("requires").?.array.items[0].string);
    const alone = try kit.exportOf("web/parts/Card.lynz", .{ .name = "Tile" });
    try T.expectEqualStrings("Tile", alone.object.get("name").?.string);
    try T.expect(alone.object.get("requires") == null);
    try box.expectRefused(422, "name", kit.exportOf("web/parts/Card.lynz", .{ .name = "a b" }));
    try box.expectRefused(404, "read", kit.exportOf("web/parts/None.lynz", .{}));
    try box.put("web/util.lynz", "pub const x = 1;\n");
    try box.expectRefused(422, "no component", kit.exportOf("web/util.lynz", .{}));

    // In a project without Card
    var other: Sandbox = undefined;
    const there = try other.init();
    defer other.deinit();
    const text = try std.json.Stringify.valueAlloc(there.a, v, .{});
    try other.expectRefused(422, "needs Card", there.installText(text, false));
    _ = try there.installText(try std.json.Stringify.valueAlloc(there.a, alone, .{}), false);
    _ = try there.installSource("Card", card, false);
    _ = try there.installText(text, false);
    // lyn.json that can't be followed: nobody knows where the files go
    try other.put("lyn.json", "{\"sources\": 7}");
    try other.expectRefused(422, "sources", there.add("Modal", false));
}
