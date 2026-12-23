//! The component graph of a project, for Lyn Studio's Components tab (`GET /_lyn/studio/api/graph`): every component
//! with its props, the component tags it renders, the pages with their routes and layouts, and who reads or writes
//! each context. It is built from the compiler's own scan (project.zig, compiler.zig) and outline (codegen.zig):
//! the same functions, parameters, markup and `lyn.context` hooks `lynz check` sees. Every Lyn port answers this shape,
//! and Studio draws it with the same view (studio-graph.js).
const std = @import("std");
const jsx = @import("jsx_parser.zig");
const compiler = @import("compiler.zig");
const codegen = @import("codegen.zig");
const project = @import("project.zig");

pub const Prop = struct { name: []const u8, type: []const u8, required: bool, default: ?[]const u8 };
pub const Render = struct { component: ?[]const u8, tag: []const u8, props: []const []const u8, line: usize };
pub const Use = struct { id: []const u8, key: []const u8, kind: []const u8, access: []const u8, variable: ?[]const u8 = null };
pub const Component = struct {
    id: []const u8,
    name: []const u8,
    file: []const u8,
    line: usize,
    kind: []const u8,
    route: ?[]const u8,
    layouts: []const []const u8,
    props: []const Prop,
    renders: []const Render,
    contexts: []const Use,
};
pub const Context = struct {
    id: []const u8,
    key: []const u8,
    kind: []const u8,
    default: ?[]const u8,
    readers: []const []const u8,
    writers: []const []const u8,
};
pub const Problem = struct { file: []const u8, line: usize, message: []const u8 };
pub const Graph = struct { components: []const Component, contexts: []const Context, problems: []const Problem };

/// The app's setup file (lyn.json "bootstrap"): its path as Studio shows it, and its source.
pub const Bootstrap = struct { file: []const u8, source: []const u8 };

const CtxBuild = struct {
    id: []const u8,
    key: []const u8,
    kind: []const u8,
    default: ?[]const u8 = null,
    readers: std.ArrayList([]const u8) = .empty,
    writers: std.ArrayList([]const u8) = .empty,
};

const Builder = struct {
    a: std.mem.Allocator,
    scan: *const project.ProjectScan,
    decls: []const []const codegen.FnDecl,
    contexts: std.StringArrayHashMapUnmanaged(CtxBuild) = .empty,

    fn display(self: *const Builder, fi: usize) ![]const u8 {
        return std.fmt.allocPrint(self.a, "{s}/{s}", .{ self.scan.config.sources_dir, self.scan.rels.items[fi] });
    }

    /// A component's id: its file in the sources folder, without `.lynz`, and its name ("components/card.Card"), as
    /// the generated app imports it (two files may each have a component of the same name).
    fn idOf(self: *const Builder, fi: usize, name: []const u8) ![]const u8 {
        const rel = self.scan.rels.items[fi];
        const stem = if (std.mem.endsWith(u8, rel, ".lynz")) rel[0 .. rel.len - 5] else rel;
        return std.fmt.allocPrint(self.a, "{s}.{s}", .{ stem, name });
    }

    /// The component a tag is, as codegen's findComponent resolves it: this file's own first, then a pub one.
    fn resolve(self: *const Builder, from: usize, tag: []const u8) !?[]const u8 {
        const short = if (std.mem.lastIndexOfScalar(u8, tag, '.')) |d| tag[d + 1 ..] else tag;
        for (self.decls[from]) |d| if (std.mem.eql(u8, d.name, short) and d.returnsNode()) return try self.idOf(from, short);
        for (self.decls, 0..) |fns, i| for (fns) |d| {
            if (d.is_pub and d.returnsNode() and std.mem.eql(u8, d.name, short)) return try self.idOf(i, short);
        };
        return null;
    }

    fn use(self: *Builder, kind: []const u8, key: []const u8, who: []const u8, write: bool, default: ?[]const u8) !void {
        const id = try std.fmt.allocPrint(self.a, "{s}:{s}", .{ kind, key });
        const gop = try self.contexts.getOrPut(self.a, id);
        if (!gop.found_existing) gop.value_ptr.* = .{ .id = id, .key = key, .kind = kind };
        if (gop.value_ptr.default == null) gop.value_ptr.default = default;
        const list = if (write) &gop.value_ptr.writers else &gop.value_ptr.readers;
        for (list.items) |w| if (std.mem.eql(u8, w, who)) return;
        try list.append(self.a, who);
    }

    /// Every component tag of the markup in `it`, nested ones included (in `{...}` and attribute values). `codegen` has
    /// refused what is nested too deeply for this.
    fn renders(self: *const Builder, fi: usize, all: jsx.Markup, out: *std.ArrayList(Render)) !void {
        var it = all;
        while (try it.next()) |el| try self.element(fi, it, el, out);
    }

    fn element(self: *const Builder, fi: usize, in: jsx.Markup, el: *const jsx.JsxElement, out: *std.ArrayList(Render)) anyerror!void {
        if (el.is_component) {
            var props: std.ArrayList([]const u8) = .empty;
            for (el.attrs.items) |at| try addOnce(self.a, &props, at.name);
            if (el.children.items.len > 0) try addOnce(self.a, &props, "children");
            try out.append(self.a, .{ .component = try self.resolve(fi, el.tag), .tag = el.tag, .props = props.items, .line = el.start_loc.line });
        }
        for (el.attrs.items) |at| if (at.value == .expr) try self.renders(fi, in.in(at.value.expr), out);
        for (el.children.items) |ch| switch (ch) {
            .element => |e| try self.element(fi, in, e, out),
            .expr => |x| try self.renders(fi, in.in(x), out),
            .text => {},
        };
    }
};

fn addOnce(a: std.mem.Allocator, list: *std.ArrayList([]const u8), s: []const u8) !void {
    for (list.items) |x| if (std.mem.eql(u8, x, s)) return;
    try list.append(a, s);
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Parameters the server fills in itself, not attributes of the tag.
fn injected(type_src: []const u8) bool {
    for ([_][]const u8{ "*lyn.Request", "*Request", "std.mem.Allocator", "Allocator" }) |t| if (std.mem.eql(u8, type_src, t)) return true;
    return false;
}

/// The arguments of a call, split at commas outside brackets and strings.
fn splitArgs(a: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '"' or c == '\'') {
            i += 1;
            while (i < raw.len and raw[i] != c) i += if (raw[i] == '\\') 2 else 1;
            continue;
        }
        switch (c) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => if (depth == 0) {
                try parts.append(a, std.mem.trim(u8, raw[start..i], " \t\r\n"));
                start = i + 1;
            },
            else => {},
        }
    }
    const last = std.mem.trim(u8, raw[@min(start, raw.len)..], " \t\r\n");
    if (last.len > 0) try parts.append(a, last);
    return parts.items;
}

/// The contents of a "..." literal at the start of `s` (after spaces), or null.
fn stringAt(s: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, s, " \t\r\n");
    if (t.len < 2 or t[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, t, 1, '"') orelse return null;
    return t[1..end];
}

/// Whether `code` assigns to `name` other than where it is declared (`n = ...`, `n += 1`, `cart.items = ...`).
fn writesVariable(code: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, name)) |at| {
        from = at + name.len;
        if (at > 0 and (isIdent(code[at - 1]) or code[at - 1] == '.')) continue;
        var j = at + name.len;
        if (j < code.len and isIdent(code[j])) continue;
        // The declaration itself: `var name = lyn.context(...)`
        var b = at;
        while (b > 0 and std.ascii.isWhitespace(code[b - 1])) b -= 1;
        if ((b >= 3 and std.mem.eql(u8, code[b - 3 .. b], "var")) or (b >= 5 and std.mem.eql(u8, code[b - 5 .. b], "const"))) continue;
        // Fields and items: cart.items[0] = ...
        while (j < code.len) {
            if (code[j] == '.' and j + 1 < code.len and isIdent(code[j + 1])) {
                j += 1;
                while (j < code.len and isIdent(code[j])) j += 1;
            } else if (code[j] == '[') {
                const close = std.mem.indexOfScalarPos(u8, code, j, ']') orelse break;
                j = close + 1;
            } else break;
        }
        while (j < code.len and (code[j] == ' ' or code[j] == '\t')) j += 1;
        if (j + 1 < code.len and ((code[j] == '+' and code[j + 1] == '+') or (code[j] == '-' and code[j + 1] == '-'))) return true;
        var k = j;
        while (k < code.len and std.mem.indexOfScalar(u8, "+-*/%|&^<>", code[k]) != null and k - j < 3) k += 1;
        if (k < code.len and code[k] == '=' and !(k + 1 < code.len and (code[k + 1] == '=' or code[k + 1] == '>'))) {
            // not a comparison: <=, >=, !=
            if (k == j or !(k - j == 1 and (code[j] == '<' or code[j] == '>'))) return true;
        }
    }
    return false;
}

/// The keys of `lyn.serverContext(T, "key")` in `code` (reads of request values on the server).
fn serverReads(a: std.mem.Allocator, code: []const u8) ![]const []const u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "serverContext(")) |at| {
        from = at + "serverContext(".len;
        const close = std.mem.indexOfScalarPos(u8, code, from, ')') orelse break;
        const args = try splitArgs(a, code[from..close]);
        if (args.len >= 2) if (stringAt(args[1])) |k| try addOnce(a, &keys, k);
    }
    return keys.items;
}

/// What the setup file defines: `contexts.provide("key", .allow, f)`, `contexts.define(.{ .name = "key", ... })`
/// and `contexts.set("key", json)`. A key the browser may have (`.allow`, `.guard`) is the shared context
/// `lyn.context` starts with; any other stays on the server.
fn bootstrapWrites(b: *Builder, boot: Bootstrap) !void {
    const code = boot.source;
    for ([_][]const u8{ "contexts.provide(", "contexts.define(", "contexts.set(" }) |needle| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, needle)) |at| {
            from = at + needle.len;
            var depth: usize = 1;
            var close = from;
            while (close < code.len and depth > 0) : (close += 1) {
                if (code[close] == '(') depth += 1 else if (code[close] == ')') depth -= 1;
            }
            const inner = code[from..close -| 1];
            var key: ?[]const u8 = null;
            var policy: []const u8 = "";
            var default: ?[]const u8 = null;
            if (std.mem.eql(u8, needle, "contexts.define(")) {
                if (std.mem.indexOf(u8, inner, ".name")) |n| if (std.mem.indexOfScalarPos(u8, inner, n, '=')) |eq| {
                    key = stringAt(inner[eq + 1 ..]);
                };
                if (std.mem.indexOf(u8, inner, ".policy")) |n| if (std.mem.indexOfScalarPos(u8, inner, n, '=')) |eq| {
                    policy = std.mem.trim(u8, inner[eq + 1 ..], " \t\r\n");
                };
                if (std.mem.indexOf(u8, inner, ".default_json")) |n| if (std.mem.indexOfScalarPos(u8, inner, n, '=')) |eq| {
                    const v = try splitArgs(b.a, std.mem.trimEnd(u8, std.mem.trim(u8, inner[eq + 1 ..], " \t\r\n"), "}"));
                    if (v.len > 0) default = v[0];
                };
            } else {
                const args = try splitArgs(b.a, inner);
                if (args.len > 0) key = stringAt(args[0]);
                if (std.mem.eql(u8, needle, "contexts.provide(") and args.len > 1) policy = args[1];
            }
            const k = key orelse continue;
            const client = std.mem.startsWith(u8, policy, ".allow") or std.mem.startsWith(u8, policy, ".guard");
            try b.use(if (client) "client" else "server", k, boot.file, true, default);
        }
    }
}

/// The graph of a scanned project. Everything is allocated in `a` (an arena).
pub fn build(a: std.mem.Allocator, scan: *const project.ProjectScan, bootstrap: ?Bootstrap) !Graph {
    // The outline codegen works from (each function's parameters and body); `ProjectScan.scan` has made it already
    const gen = scan.gen orelse blk: {
        var sources: std.ArrayList(codegen.Source) = .empty;
        for (scan.files.items, 0..) |f, i| try sources.append(a, .{ .path = f.source_path, .rel = scan.rels.items[i], .src = scan.sources_owned.items[i] });
        break :blk try codegen.generate(a, sources.items);
    };
    const decls = try a.alloc([]const codegen.FnDecl, scan.files.items.len);
    for (decls, 0..) |*d, i| d.* = if (i < gen.files.len) gen.files[i].fns else &.{};

    var b: Builder = .{ .a = a, .scan = scan, .decls = decls };

    // The layouts: pages/layout.lynz around every page, pages/admin/layout.lynz around those in pages/admin/
    const FoundLayout = struct { dir: []const u8, id: []const u8 };
    var layouts: std.ArrayList(FoundLayout) = .empty;
    for (scan.rels.items, 0..) |rel, fi| {
        const page_rel = scan.config.inPages(rel) orelse continue;
        if (!std.mem.eql(u8, std.fs.path.basename(rel), "layout.lynz")) continue;
        for (decls[fi]) |d| if (std.mem.eql(u8, d.name, "Layout") and d.returnsNode()) {
            try layouts.append(a, .{ .dir = page_rel[0 .. page_rel.len - "layout.lynz".len], .id = try b.idOf(fi, "Layout") });
        };
    }
    std.mem.sort(FoundLayout, layouts.items, {}, struct {
        fn f(_: void, x: FoundLayout, y: FoundLayout) bool {
            return x.dir.len < y.dir.len;
        }
    }.f);

    var components: std.ArrayList(Component) = .empty;
    for (scan.files.items, 0..) |file, fi| {
        const src = scan.sources_owned.items[fi];
        const rel = scan.rels.items[fi];
        const page_rel = scan.config.inPages(rel);
        const shown = try b.display(fi);
        for (decls[fi]) |d| {
            const id = try b.idOf(fi, d.name);
            const body = src[@min(d.body_start, src.len)..@min(d.body_end, src.len)];
            // Request values on the server: any function may read them
            const reads = try serverReads(a, body);
            for (reads) |k| try b.use("server", k, id, false, null);
            if (!d.returnsNode()) continue;

            var route: ?[]const u8 = null;
            for (scan.routes.items) |r| {
                if (std.mem.eql(u8, r.kind, "page") and std.mem.eql(u8, r.symbol, d.name) and std.mem.eql(u8, r.source_file, file.source_path)) route = r.path;
            }
            var around: std.ArrayList([]const u8) = .empty;
            if (route != null) for (layouts.items) |l| {
                if (l.dir.len == 0 or (page_rel != null and std.mem.startsWith(u8, page_rel.?, l.dir))) try around.append(a, l.id);
            };
            const is_layout = std.mem.eql(u8, d.name, "Layout") and page_rel != null and std.mem.eql(u8, std.fs.path.basename(rel), "layout.lynz");

            var props: std.ArrayList(Prop) = .empty;
            for (d.params) |p| {
                if (injected(p.type_src)) continue;
                try props.append(a, .{ .name = p.name, .type = p.type_src, .required = !(p.type_src.len > 0 and p.type_src[0] == '?'), .default = null });
            }

            var rendered: std.ArrayList(Render) = .empty;
            try b.renders(fi, .{ .arena = a, .source = src, .pos = @min(d.body_start, src.len), .end = @min(d.body_end, src.len) }, &rendered);

            var uses: std.ArrayList(Use) = .empty;
            const meta: ?compiler.FunctionMeta = for (file.functions.items) |f| {
                if (std.mem.eql(u8, f.name, d.name) and f.line == d.line) break f;
            } else null;
            if (meta) |m| for (m.states.items) |st| {
                if (st.kind != .context) continue;
                const key = st.channel_or_key orelse continue;
                const args = try splitArgs(a, st.init_expr);
                const default: ?[]const u8 = if (args.len > 1) args[1] else null;
                const write = writesVariable(body, st.name);
                try b.use("client", key, id, false, default);
                if (write) try b.use("client", key, id, true, null);
                try uses.append(a, .{ .id = try std.fmt.allocPrint(a, "client:{s}", .{key}), .key = key, .kind = "client", .access = if (write) "write" else "read", .variable = st.name });
            };
            for (reads) |k| try uses.append(a, .{ .id = try std.fmt.allocPrint(a, "server:{s}", .{k}), .key = k, .kind = "server", .access = "read" });

            try components.append(a, .{
                .id = id,
                .name = d.name,
                .file = shown,
                .line = d.line,
                .kind = if (route != null) "page" else if (is_layout) "layout" else "component",
                .route = route,
                .layouts = around.items,
                .props = props.items,
                .renders = rendered.items,
                .contexts = uses.items,
            });
        }
    }
    if (bootstrap) |boot| try bootstrapWrites(&b, boot);

    // Files the parser couldn't read: the rest of the graph is still drawn
    var problems: std.ArrayList(Problem) = .empty;
    for (scan.diagnostics.items) |dg| {
        if (!std.mem.eql(u8, dg.code, "LYNZ001")) continue;
        const shown = for (scan.files.items, 0..) |f, fi| {
            if (std.mem.eql(u8, f.source_path, dg.file)) break try b.display(fi);
        } else dg.file;
        const dup = for (problems.items) |p| {
            if (p.line == dg.line and std.mem.eql(u8, p.file, shown)) break true;
        } else false;
        if (!dup) try problems.append(a, .{ .file = shown, .line = dg.line, .message = dg.message });
    }

    std.mem.sort(Component, components.items, {}, struct {
        fn f(_: void, x: Component, y: Component) bool {
            const o = std.mem.order(u8, x.file, y.file);
            return if (o == .eq) x.line < y.line else o == .lt;
        }
    }.f);
    var contexts: std.ArrayList(Context) = .empty;
    for (b.contexts.values()) |c| try contexts.append(a, .{ .id = c.id, .key = c.key, .kind = c.kind, .default = c.default, .readers = c.readers.items, .writers = c.writers.items });
    std.mem.sort(Context, contexts.items, {}, struct {
        fn f(_: void, x: Context, y: Context) bool {
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.f);
    return .{ .components = components.items, .contexts = contexts.items, .problems = problems.items };
}

/// The graph as JSON (`{components, contexts, problems}`), allocated in `a`.
pub fn toJson(a: std.mem.Allocator, g: Graph) ![]u8 {
    return std.json.Stringify.valueAlloc(a, g, .{});
}

test "the component graph: props, nested tags, layouts, contexts and a broken file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ui/pages");
    try tmp.dir.createDirPath(io, "ui/components");
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.writeFile(io, .{ .sub_path = "lyn.json", .data = "{\"bootstrap\": \"app/setup.zig\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/setup.zig", .data =
        \\pub fn setup(s: *lyn.lynz.serve.Setup) !void {
        \\    try s.app.contexts.provide("theme", .allow, theme);
        \\    try s.app.contexts.provide("plan", .server_only, plan);
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/components/card.lynz", .data =
        \\const lyn = @import("lyn");
        \\
        \\pub fn Card(title: []const u8, count: ?i64, children: lyn.Node) lyn.Node {
        \\    var cart = lyn.context("cart", 0);
        \\    return (<section><h2>{title}</h2><button onClick={() => cart += 1}>{cart}</button>{children}</section>);
        \\}
        \\
        \\pub fn Row(item: i64) lyn.Node {
        \\    return (<li>{item}</li>);
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/layout.lynz", .data =
        \\const lyn = @import("lyn");
        \\
        \\pub fn Layout(children: lyn.Node) lyn.Node {
        \\    var cart = lyn.context("cart", 0);
        \\    return (<div><header>Cart ({cart})</header>{children}</div>);
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/index.lynz", .data =
        \\const lyn = @import("lyn");
        \\
        \\pub fn myPlan() ![]const u8 {
        \\    return (try lyn.serverContext([]const u8, "plan")) orelse "free";
        \\}
        \\
        \\pub fn Index() lyn.Node {
        \\    const xs = [_]i64{ 1, 2 };
        \\    return (
        \\        <main>
        \\            <Card title="Hi" count={2}>
        \\                <ul>{lyn.map(&xs, (x) => <Row item={x} />)}</ul>
        \\            </Card>
        \\            <Missing />
        \\        </main>
        \\    );
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/broken.lynz", .data =
        \\const lyn = @import("lyn");
        \\
        \\pub fn Broken() lyn.Node {
        \\    return (<main><p>x</main>);
        \\}
        \\
    });
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var scan = try project.ProjectScan.scan(std.testing.allocator, io, root);
    defer scan.deinit();
    const boot = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ root, "app/setup.zig" }), a, .limited(1 << 20));
    const g = try build(a, &scan, .{ .file = "app/setup.zig", .source = boot });

    const find = struct {
        fn f(gr: Graph, id: []const u8) !Component {
            for (gr.components) |c| if (std.mem.eql(u8, c.id, id)) return c;
            return error.NotFound;
        }
    }.f;
    // Sorted by file, then line
    try std.testing.expectEqualStrings("ui/components/card.lynz", g.components[0].file);
    try std.testing.expectEqualStrings("Card", g.components[0].name);

    const card = try find(g, "components/card.Card");
    try std.testing.expectEqualStrings("component", card.kind);
    try std.testing.expectEqual(@as(usize, 3), card.line);
    try std.testing.expectEqual(@as(usize, 3), card.props.len);
    try std.testing.expectEqualStrings("title", card.props[0].name);
    try std.testing.expectEqualStrings("[]const u8", card.props[0].type);
    try std.testing.expect(card.props[0].required);
    try std.testing.expectEqualStrings("?i64", card.props[1].type);
    try std.testing.expect(!card.props[1].required);
    try std.testing.expectEqual(@as(?[]const u8, null), card.props[1].default);
    try std.testing.expectEqualStrings("write", card.contexts[0].access);
    try std.testing.expectEqualStrings("client:cart", card.contexts[0].id);
    try std.testing.expectEqualStrings("cart", card.contexts[0].variable.?);

    const index = try find(g, "pages/index.Index");
    try std.testing.expectEqualStrings("page", index.kind);
    try std.testing.expectEqualStrings("/", index.route.?);
    try std.testing.expectEqual(@as(usize, 1), index.layouts.len);
    try std.testing.expectEqualStrings("pages/layout.Layout", index.layouts[0]);
    try std.testing.expectEqual(@as(usize, 3), index.renders.len);
    try std.testing.expectEqualStrings("components/card.Card", index.renders[0].component.?);
    try std.testing.expectEqual(@as(usize, 3), index.renders[0].props.len);
    try std.testing.expectEqualStrings("children", index.renders[0].props[2]);
    try std.testing.expectEqual(@as(usize, 11), index.renders[0].line);
    // The tag inside lyn.map(...)
    try std.testing.expectEqualStrings("components/card.Row", index.renders[1].component.?);
    try std.testing.expectEqualStrings("item", index.renders[1].props[0]);
    try std.testing.expectEqual(@as(usize, 12), index.renders[1].line);
    try std.testing.expectEqual(@as(?[]const u8, null), index.renders[2].component);
    try std.testing.expectEqualStrings("Missing", index.renders[2].tag);

    const layout = try find(g, "pages/layout.Layout");
    try std.testing.expectEqualStrings("layout", layout.kind);
    try std.testing.expectEqualStrings("read", layout.contexts[0].access);

    // Contexts, by id: the cart Card writes and the layout reads; the setup's values
    try std.testing.expectEqual(@as(usize, 3), g.contexts.len);
    try std.testing.expectEqualStrings("client:cart", g.contexts[0].id);
    try std.testing.expectEqualStrings("0", g.contexts[0].default.?);
    try std.testing.expectEqual(@as(usize, 2), g.contexts[0].readers.len);
    try std.testing.expectEqual(@as(usize, 1), g.contexts[0].writers.len);
    try std.testing.expectEqualStrings("components/card.Card", g.contexts[0].writers[0]);
    try std.testing.expectEqualStrings("client:theme", g.contexts[1].id);
    try std.testing.expectEqualStrings("app/setup.zig", g.contexts[1].writers[0]);
    try std.testing.expectEqualStrings("server:plan", g.contexts[2].id);
    try std.testing.expectEqualStrings("pages/index.myPlan", g.contexts[2].readers[0]);
    try std.testing.expectEqualStrings("app/setup.zig", g.contexts[2].writers[0]);

    // The broken file is a problem, and the rest is still there
    try std.testing.expectEqual(@as(usize, 1), g.problems.len);
    try std.testing.expectEqualStrings("ui/pages/broken.lynz", g.problems[0].file);
    try std.testing.expectEqual(@as(usize, 4), g.problems[0].line);

    const json = try toJson(a, g);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"components\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"problems\":[{") != null);
}

test "writes to a context variable, and what isn't one" {
    try std.testing.expect(writesVariable("var n = lyn.context(\"k\", 0); () => n += 1", "n"));
    try std.testing.expect(writesVariable("var n = lyn.context(\"k\", 0); () => { n = 2; }", "n"));
    try std.testing.expect(writesVariable("var c = lyn.context(\"k\", .{}); () => c.items[0] = 1", "c"));
    try std.testing.expect(!writesVariable("var n = lyn.context(\"k\", 0); <p>{n == 1}{n >= 2}{an = 3}{x.n = 1}</p>", "n"));
    try std.testing.expect(!writesVariable("const n = lyn.context(\"k\", 0); <p>{n}</p>", "n"));
}

test "a file whose markup is nested too deeply is one problem, and the rest of the graph is there" {
    const T = std.testing;
    var arena: std.heap.ArenaAllocator = .init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ "<i>", "</i>" }, .{ "<i>{", "}</i>" } }) |k| {
        var tmp = T.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(T.io, "ui/pages");
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, "const lyn = @import(\"lyn\");\npub fn Deep() lyn.Node {\n    return (");
        for (0..5000) |_| try src.appendSlice(a, k[0]);
        try src.appendSlice(a, "1");
        for (0..5000) |_| try src.appendSlice(a, k[1]);
        try src.appendSlice(a, ");\n}\n");
        try tmp.dir.writeFile(T.io, .{ .sub_path = "ui/pages/deep.lynz", .data = src.items });
        try tmp.dir.writeFile(T.io, .{ .sub_path = "ui/pages/index.lynz", .data = "const lyn = @import(\"lyn\");\nfn Card() lyn.Node { return (<b>x</b>); }\npub fn Index() lyn.Node {\n    return (<p><Card /></p>);\n}\n" });
        var scan = try project.ProjectScan.scan(T.allocator, T.io, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
        defer scan.deinit();
        errdefer for (scan.diagnostics.items) |d| std.debug.print("{s}:{d}:{d} {s}\n", .{ d.file, d.line, d.col, d.message });
        try T.expectEqual(@as(usize, 1), scan.diagnostics.items.len);
        try T.expectEqualStrings(jsx.too_deep, scan.diagnostics.items[0].message);
        try T.expectEqual(@as(usize, 3), scan.diagnostics.items[0].line);
        const g = try build(a, &scan, null);
        try T.expectEqual(@as(usize, 2), g.components.len);
        try T.expectEqualStrings("pages/index.Card", g.components[1].renders[0].component.?);
    }
}
