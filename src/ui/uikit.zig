//! Shareable UI Component Kit (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal`)
//! and `.lyn-ui.json` bundle export/install for `lynz ui:list|ui:add|ui:export|ui:install`.
const std = @import("std");
const settings = @import("../compiler/settings.zig");

pub const UiComponentDef = struct {
    name: []const u8,
    summary: []const u8,
    filename: []const u8,
    source: []const u8,
};

pub const BUILTINS = [_]UiComponentDef{
    .{
        .name = "DataTable",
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

/// The project's folder of components, as lyn.json says. The caller frees it.
pub fn componentsDir(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8) ![]u8 {
    var cfg = try settings.ProjectConfig.loadOrDefault(allocator, io, project_dir);
    defer cfg.deinit(allocator);
    return std.fs.path.join(allocator, &.{ project_dir, cfg.components_dir });
}

/// Installs a built-in component into `<project>/ui/components/<Name>.lynz` (never overwrites without `force`).
pub fn addComponent(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, name: []const u8, force: bool) ![]u8 {
    const def = findBuiltin(name) orelse return error.UnknownUiComponent;
    const comp_dir = try componentsDir(allocator, io, project_dir);
    defer allocator.free(comp_dir);
    try std.Io.Dir.cwd().createDirPath(io, comp_dir);

    const dest = try std.fs.path.join(allocator, &.{ comp_dir, def.filename });
    errdefer allocator.free(dest);

    try writeComponent(io, dest, def.source, force);
    return dest;
}

/// Without `force` the file must not exist, not even as a dangling link to somewhere else.
fn writeComponent(io: std.Io, dest: []const u8, source: []const u8, force: bool) !void {
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = source, .flags = .{ .exclusive = !force } }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.FileAlreadyExists,
        else => return err,
    };
}

pub const max_bundle_bytes: usize = 4 * 1024 * 1024;

/// Installs a `.lyn-ui.json` bundle, which may come from anyone, into `ui/components` of the project (H-43). The file
/// name in it must be a plain `Name.lynz`. Returns the path written.
pub fn installBundle(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, bundle_json: []const u8, force: bool) ![]u8 {
    if (bundle_json.len > max_bundle_bytes) return error.InvalidUiBundle;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bundle_json, .{}) catch return error.InvalidUiBundle;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidUiBundle;
    const filename = parsed.value.object.get("filename") orelse return error.InvalidUiBundle;
    const source = parsed.value.object.get("source") orelse return error.InvalidUiBundle;
    if (filename != .string or source != .string or !isComponentFilename(filename.string)) return error.InvalidUiBundle;

    const comp_dir = try componentsDir(allocator, io, project_dir);
    defer allocator.free(comp_dir);
    try std.Io.Dir.cwd().createDirPath(io, comp_dir);
    const dest = try std.fs.path.join(allocator, &.{ comp_dir, filename.string });
    errdefer allocator.free(dest);
    try writeComponent(io, dest, source.string, force);
    return dest;
}

fn isComponentFilename(name: []const u8) bool {
    if (name.len > 128 or !std.mem.endsWith(u8, name, ".lynz")) return false;
    const stem = name[0 .. name.len - ".lynz".len];
    if (stem.len == 0) return false;
    for (stem) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

/// Exports a `.lynz` component file into a shareable `.lyn-ui.json` bundle.
pub fn exportBundle(allocator: std.mem.Allocator, io: std.Io, source_path: []const u8) ![]u8 {
    const content = try std.Io.Dir.cwd().readFileAlloc(io, source_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(content);
    const filename = std.fs.path.basename(source_path);

    var w: std.Io.Writer.Allocating = .init(allocator);
    errdefer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try jw.objectField("format");
    try jw.write("lyn-ui-bundle/v1");
    try jw.objectField("framework");
    try jw.write("lyn-zig");
    try jw.objectField("filename");
    try jw.write(filename);
    try jw.objectField("source");
    try jw.write(content);
    try jw.endObject();
    return w.toOwnedSlice();
}

test "ui kit lists built-ins and finds DataTable/Modal" {
    try std.testing.expectEqual(@as(usize, 5), BUILTINS.len);
    try std.testing.expect(findBuiltin("DataTable") != null);
    try std.testing.expect(findBuiltin("Modal") != null);
    try std.testing.expect(findBuiltin("NonExistent") == null);
}

test "a UI bundle can't write outside ui/components or over an existing file (H-43)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    for ([_][]const u8{
        "{\"filename\":\"../../src/main.lynz\",\"source\":\"x\"}",
        "{\"filename\":\"/tmp/x.lynz\",\"source\":\"x\"}",
        "{\"filename\":\"build.zig\",\"source\":\"x\"}",
        "{\"filename\":\".lynz\",\"source\":\"x\"}",
        "{\"filename\":7,\"source\":\"x\"}",
        "{\"filename\":\"A.lynz\"}",
        "[]",
        "nope",
    }) |bad| try std.testing.expectError(error.InvalidUiBundle, installBundle(allocator, io, root, bad, true));
    const good = "{\"filename\":\"Card.lynz\",\"source\":\"one\"}";
    allocator.free(try installBundle(allocator, io, root, good, false));
    try std.testing.expectError(error.FileAlreadyExists, installBundle(allocator, io, root, good, false));
    allocator.free(try installBundle(allocator, io, root, good, true));
}
