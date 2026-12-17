//! The browser runtime (runtime/dist, as a page gets it) on pages and islands rendered by Zig, run in Node with the
//! scenarios of tests/js/runtime_security.js. Skipped when `node` isn't installed.
const std = @import("std");
const lyn = @import("lyn");

const Allocator = std.mem.Allocator;
const Attr = lyn.Attr;
const el = lyn.node.el;
const text = lyn.node.text;

/// As the compiler writes components: a counter, a list of notes whose rows have HTML from others and a button, and
/// (as no compiled markup does) elements whose tag names come from data.
const components =
    \\__lyn.register("Counter", {
    \\  events: [{ el: 0, event: "click", fn: (s, p, e) => { s.n++; } }],
    \\  texts: { 0: (s, p) => s.n }
    \\});
    \\__lyn.register("Notes", {
    \\  texts: { 0: (s, p) => s.log.join("|") },
    \\  blocks: {
    \\    0: (s, p) => __pe.l('{"tree":["li",{},0,["button",{},"Delete"]],"parts":[[[0],2,""]],"events":[[[1],"click"]]}', s.rows, (r) => r.id,
    \\      (r, v, o) => { v[o] = __pe.h("div", { "class": "body", "html": r.body }); },
    \\      [(s, p, e, r) => { s.log = s.log.concat(["deleted " + r.id]); }])
    \\  }
    \\});
    \\__lyn.register("Tags", {
    \\  blocks: { 0: (s, p) => s.tags.map((t) => __pe.h(t, { "class": "made" }, "x")) }
    \\});
;

fn island(a: Allocator, name: []const u8, state: []const u8, children: []const lyn.Node) ![]u8 {
    const html = try lyn.node.render(a, el("div", &.{ Attr.str("data-pe-id", "isl-0"), Attr.str("data-pe-comp", name) }, children));
    return std.fmt.allocPrint(a, "{s}<script type=\"application/json\" data-pe-state=\"isl-0\">{{\"state\":{s},\"props\":{{}}}}</script>", .{ html, state });
}

fn counter(a: Allocator, bio: []const u8) ![]u8 {
    return island(a, "Counter", "{\"n\":0}", &.{
        el("button", &.{ Attr.str("class", "inc"), Attr.str("data-pe-e", "0") }, &.{lyn.node.rawHtml("<!--pe:t:0-->0<!--/pe:t:0-->")}),
        el("section", &.{Attr.str("html", bio)}, &.{}),
    });
}

fn page(a: Allocator, title: []const u8) ![]u8 {
    var pg = lyn.Page.init(a);
    pg.setTitle(title);
    pg.csp_nonce = "here";
    return pg.renderDocument(a, try lyn.node.render(a, el("h1", &.{}, &.{text(title)})));
}

test "html={...} content reaches no handler or island, navigation swaps in only pages, __pe.h makes no script" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;

    const names = try lyn.runtime.listZigHelpers(a);
    const extensions = try lyn.runtime.buildInlineExtensions(a, .{ .blocks = true }, @ptrCast(names));
    const headers = .{ .@"Content-Type" = "text/html; charset=utf-8" };
    const pages = try std.json.Stringify.valueAlloc(a, .{
        .@"/" = .{ .status = 200, .headers = headers, .body = try page(a, "Home") },
        .@"/about" = .{ .status = 200, .headers = headers, .body = try page(a, "About") },
    }, .{});

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2][]const u8{
        .{ "package.json", "{\"type\":\"commonjs\"}" },
        .{ "fake-dom.js", @embedFile("js/fake-dom.js") },
        .{ "fake-browser.js", @embedFile("js/fake-browser.js") },
        .{ "runtime_security.js", @embedFile("js/runtime_security.js") },
        .{ "lyn.js", lyn.runtime.coreScript() },
        .{ "nav.js", lyn.runtime.navScript() },
        .{ "components.js", try std.mem.concat(a, u8, &.{ extensions, components }) },
        .{ "counter.html", try counter(a, "<i class=\"planted\" data-pe-e=\"0\">a</i><div data-pe-id=\"isl-0\" data-pe-comp=\"Counter\"><i class=\"planted\" data-pe-e=\"0\">b</i></div>") },
        .{ "forms.html", try counter(a, "<form data-pe-id=\"x\" data-pe-comp=\"y\"><input name=\"getAttribute\"><i data-pe-e=\"9\"></i><!--c--></form><form data-pe-e=\"8\"><input name=\"closest\"></form>") },
        .{ "notes.html", try island(a, "Notes", "{\"rows\":[],\"log\":[]}", &.{
            el("ul", &.{}, &.{lyn.node.rawHtml("<!--pe:b:0--><!--/pe:b:0-->")}),
            el("p", &.{}, &.{lyn.node.rawHtml("<!--pe:t:0--><!--/pe:t:0-->")}),
        }) },
        // Tag names from data, as no compiled markup has them: script and base are never made
        .{ "tags.html", try island(a, "Tags", "{\"tags\":[]}", &.{el("div", &.{Attr.str("class", "out")}, &.{lyn.node.rawHtml("<!--pe:b:0--><!--/pe:b:0-->")})}) },
        .{ "pages.json", pages },
    }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });

    const run = std.process.run(a, io, .{ .argv = &.{ "node", "runtime_security.js" }, .cwd = .{ .dir = tmp.dir } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest, // no node
        else => return err,
    };
    if (!run.term.success()) {
        std.debug.print("{s}{s}\n", .{ run.stdout, run.stderr });
        return error.NodeFailed;
    }
}
