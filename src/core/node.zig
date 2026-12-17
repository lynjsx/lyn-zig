//! Core HTML5 & JSX Node tree, XSS-safe rendering, URL/CSS sanitization, and SSR permission gating.
const std = @import("std");

pub const PermissionCheckFn = *const fn (ctx: ?*anyopaque, key: []const u8) bool;

pub const PermissionContext = struct {
    ctx: ?*anyopaque = null,
    check_fn: ?PermissionCheckFn = null,

    pub fn isAllowed(self: PermissionContext, key: []const u8) bool {
        if (self.check_fn) |f| return f(self.ctx, key);
        return false;
    }
};

pub const StyleEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const TokenEntry = struct {
    name: []const u8,
    enabled: bool = true,
};

pub const AttrValue = union(enum) {
    string: []const u8,
    boolean: bool,
    int: i64,
    float: f64,
    null_val: void,
    token_list: []const TokenEntry,
    style_map: []const StyleEntry,
};

pub const Attr = struct {
    name: []const u8,
    value: AttrValue,

    pub fn str(name: []const u8, val: []const u8) Attr {
        return .{ .name = name, .value = .{ .string = val } };
    }

    pub fn boolean(name: []const u8, val: bool) Attr {
        return .{ .name = name, .value = .{ .boolean = val } };
    }

    pub fn int(name: []const u8, val: i64) Attr {
        return .{ .name = name, .value = .{ .int = val } };
    }

    pub fn float(name: []const u8, val: f64) Attr {
        return .{ .name = name, .value = .{ .float = val } };
    }

    pub fn tokens(name: []const u8, list: []const TokenEntry) Attr {
        return .{ .name = name, .value = .{ .token_list = list } };
    }

    pub fn styles(list: []const StyleEntry) Attr {
        return .{ .name = "style", .value = .{ .style_map = list } };
    }
};

pub const ElementNode = struct {
    tag: []const u8,
    attrs: []const Attr = &.{},
    children: []const Node = &.{},
};

pub const IslandNode = struct {
    name: []const u8,
    id: []const u8,
    props_json: []const u8 = "{}",
    state_json: []const u8 = "{}",
    inner: *const Node,
    permission: ?[]const u8 = null,
};

/// Content shown only when `permission` is allowed: what `<Card permission="key" />` compiles to.
pub const GatedNode = struct {
    permission: []const u8,
    children: []const Node,
};

pub const Node = union(enum) {
    empty: void,
    text: []const u8,
    raw_html: []const u8,
    fragment: []const Node,
    element: ElementNode,
    island: IslandNode,
    gated: GatedNode,

    pub fn isEmpty(self: Node) bool {
        return self == .empty;
    }
};

// A component is a function that returns a Node: `return lyn.node.el("li", &.{}, &.{lyn.node.text(name)})`. The slices
// in such a call are temporaries in the component's own stack frame, gone by the time the page is rendered. So the
// builders copy them, into the allocator of the request being handled (see `enterScope`).
threadlocal var scope_allocator: ?std.mem.Allocator = null;
threadlocal var unscoped_arena: ?std.heap.ArenaAllocator = null;

/// Makes this thread build nodes in `allocator`, which must free everything at once (an arena). Returns what to pass
/// to `leaveScope` before the arena goes away. `App.handle` does this for each request. Outside a scope nodes live until
/// the thread ends: a job or a command that renders many pages should enter one.
pub fn enterScope(allocator: std.mem.Allocator) ?std.mem.Allocator {
    const previous = scope_allocator;
    scope_allocator = allocator;
    return previous;
}

pub fn leaveScope(previous: ?std.mem.Allocator) void {
    scope_allocator = previous;
}

fn nodeAllocator() std.mem.Allocator {
    if (scope_allocator) |a| return a;
    if (unscoped_arena == null) unscoped_arena = .init(std.heap.page_allocator);
    return unscoped_arena.?.allocator();
}

fn keep(comptime T: type, items: []const T) ?[]const T {
    if (items.len == 0 or @inComptime()) return items;
    return nodeAllocator().dupe(T, items) catch null;
}

fn keepAttrs(attrs: []const Attr) ?[]const Attr {
    if (attrs.len == 0 or @inComptime()) return attrs;
    const copy = nodeAllocator().dupe(Attr, attrs) catch return null;
    for (copy) |*a| switch (a.value) {
        .token_list => |l| a.value = .{ .token_list = keep(TokenEntry, l) orelse return null },
        .style_map => |l| a.value = .{ .style_map = keep(StyleEntry, l) orelse return null },
        else => {},
    };
    return copy;
}

pub fn empty() Node {
    return .{ .empty = {} };
}

pub fn text(s: []const u8) Node {
    if (s.len == 0) return .{ .empty = {} };
    return .{ .text = s };
}

/// HTML written as it is, as a part of this page: islands in it start, so it is for markup that Lyn rendered. For HTML
/// from others (even sanitized), use an element with `html`: it is marked, and Lyn's own attributes in it are ignored.
pub fn rawHtml(s: []const u8) Node {
    if (s.len == 0) return .{ .empty = {} };
    return .{ .raw_html = s };
}

pub fn fragment(children: []const Node) Node {
    return .{ .fragment = keep(Node, children) orelse return empty() };
}

/// `child`, shown only to users who have `permission`.
pub fn gated(permission: []const u8, child: Node) Node {
    return .{ .gated = .{ .permission = permission, .children = keep(Node, &.{child}) orelse return empty() } };
}

/// Out of memory gives an empty node, never an element without its attributes (`permission` is one of them).
pub fn el(tag: []const u8, attrs: []const Attr, children: []const Node) Node {
    return .{ .element = .{
        .tag = tag,
        .attrs = keepAttrs(attrs) orelse return empty(),
        .children = keep(Node, children) orelse return empty(),
    } };
}

pub fn isVoidElement(tag: []const u8) bool {
    const voids = [_][]const u8{
        "area", "base", "br",     "col",   "embed", "hr",    "img",
        "input", "link", "meta",   "param", "source", "track", "wbr",
    };
    for (voids) |v| {
        if (std.ascii.eqlIgnoreCase(tag, v)) return true;
    }
    return false;
}

pub fn isBoolAttr(name: []const u8) bool {
    const bools = [_][]const u8{
        "disabled", "checked", "selected", "readonly", "required",
        "multiple", "hidden",  "open",     "autofocus", "novalidate",
    };
    for (bools) |b| {
        if (std.ascii.eqlIgnoreCase(name, b)) return true;
    }
    return false;
}

pub fn isStringBoolAttr(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "draggable") or
        std.ascii.eqlIgnoreCase(name, "spellcheck") or
        std.ascii.eqlIgnoreCase(name, "contenteditable");
}

pub fn isUrlAttr(name: []const u8) bool {
    const urls = [_][]const u8{
        "href", "xlink:href", "src", "action", "formaction", "poster", "cite", "srcset", "data",
    };
    for (urls) |u| {
        if (std.ascii.eqlIgnoreCase(name, u)) return true;
    }
    return false;
}

/// Attributes that load an image: the only ones where `data:image/...` URLs are kept (H-25).
pub fn isImageAttr(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "src") or std.ascii.eqlIgnoreCase(name, "poster") or
        std.ascii.eqlIgnoreCase(name, "srcset");
}

/// Attribute names rendered from data: plain names only, and never inline handlers (`on*`) or `srcdoc`, which
/// run script or render markup (H-25). Same rule as `runtime/lyn.js` applyAttr.
pub fn isRenderableAttrName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':' or c == '.')) return false;
    }
    if (name.len >= 2 and std.ascii.eqlIgnoreCase(name[0..2], "on")) return false;
    if (std.ascii.eqlIgnoreCase(name, "srcdoc")) return false;
    return true;
}

/// Element names: a letter, then letters, digits, `-`, `_`, `.` or `:` (custom elements, SVG).
pub fn isTagName(tag: []const u8) bool {
    if (tag.len == 0 or tag.len > 128 or !std.ascii.isAlphabetic(tag[0])) return false;
    for (tag) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':' or c == '.')) return false;
    }
    return true;
}

/// CSS property names, custom properties (`--gap`) included. Anything else could start another declaration.
fn isStyleKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

/// `safeUrl` for a given attribute, as `runtime/lyn.js` safeUrl(url, attr): `data:image/` only on image
/// attributes, and for `srcset` every candidate URL is checked (one unsafe candidate blanks the list).
pub fn safeUrlFor(allocator: std.mem.Allocator, url: []const u8, attr: []const u8) ![]u8 {
    if (std.ascii.eqlIgnoreCase(attr, "srcset")) {
        var it = std.mem.splitScalar(u8, url, ',');
        while (it.next()) |cand| {
            const t = std.mem.trim(u8, cand, " \t\n\r\x0c");
            const end = std.mem.indexOfAny(u8, t, " \t\n\r\x0c") orelse t.len;
            const u = t[0..end];
            const checked = try safeUrlImpl(allocator, u, true);
            defer allocator.free(checked);
            if (!std.mem.eql(u8, checked, u)) return allocator.dupe(u8, "about:blank");
        }
        return allocator.dupe(u8, url);
    }
    return safeUrlImpl(allocator, url, isImageAttr(attr));
}

/// Sanitizes a URL for an image source, identically to `phpeir` Html::safeUrl() and `runtime/lyn.js`.
/// Blocks `javascript:`, `vbscript:`, and `data:` (except `data:image/*`), returning `"about:blank"`.
/// For links and forms use `safeUrlFor(url, "href")`, which refuses `data:` entirely.
pub fn safeUrl(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    return safeUrlImpl(allocator, url, true);
}

fn safeUrlImpl(allocator: std.mem.Allocator, url: []const u8, allow_data_image: bool) ![]u8 {
    // Strip leading control chars / whitespace and embedded tabs/newlines when inspecting scheme
    var cleaned: std.ArrayList(u8) = .empty;
    defer cleaned.deinit(allocator);
    var leading = true;
    for (url) |c| {
        if (leading and c <= 0x20) continue;
        leading = false;
        if (c == '\t' or c == '\n' or c == '\r') continue;
        try cleaned.append(allocator, c);
    }
    const bare = cleaned.items;
    if (bare.len == 0) return try allocator.dupe(u8, url);

    // Detect scheme: [a-zA-Z][a-zA-Z0-9+.-]*:
    if (std.ascii.isAlphabetic(bare[0])) {
        var i: usize = 1;
        while (i < bare.len) : (i += 1) {
            const c = bare[i];
            if (c == ':') {
                const scheme = bare[0..i];
                const safe_schemes = [_][]const u8{ "http", "https", "mailto", "tel", "sms", "blob" };
                for (safe_schemes) |s| {
                    if (std.ascii.eqlIgnoreCase(scheme, s)) return try allocator.dupe(u8, url);
                }
                if (allow_data_image and std.ascii.eqlIgnoreCase(scheme, "data")) {
                    const rest = bare[i + 1 ..];
                    if (rest.len >= 6 and std.ascii.eqlIgnoreCase(rest[0..6], "image/")) {
                        return try allocator.dupe(u8, url);
                    }
                }
                return try allocator.dupe(u8, "about:blank");
            }
            if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '.' or c == '-')) {
                break;
            }
        }
    }
    return try allocator.dupe(u8, url);
}

pub fn escapeHtml(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !void {
    for (input) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            else => try out.append(allocator, c),
        }
    }
}

pub fn escapeCssValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !void {
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (c == '\\' and i + 1 < input.len) {
            try out.append(allocator, c);
            try out.append(allocator, input[i + 1]);
            i += 1;
        } else if (c == '\\') {
            // A last backslash would escape the `;` that ends this declaration
        } else if (c == ';' or c == '{' or c == '}') {
            try out.append(allocator, '\\');
            try out.append(allocator, c);
        } else {
            try out.append(allocator, c);
        }
    }
}

pub fn render(allocator: std.mem.Allocator, node: Node) ![]u8 {
    return renderWithPermissions(allocator, node, .{});
}

pub fn renderWithPermissions(
    allocator: std.mem.Allocator,
    node: Node,
    perms: PermissionContext,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try renderInto(allocator, &out, node, perms);
    return out.toOwnedSlice(allocator);
}

fn renderInto(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    node: Node,
    perms: PermissionContext,
) std.mem.Allocator.Error!void {
    switch (node) {
        .empty => {},
        .text => |s| try escapeHtml(allocator, out, s),
        .raw_html => |s| try out.appendSlice(allocator, s),
        .fragment => |children| {
            for (children) |child| {
                try renderInto(allocator, out, child, perms);
            }
        },
        .gated => |g| {
            if (!perms.isAllowed(g.permission)) return;
            for (g.children) |child| try renderInto(allocator, out, child, perms);
        },
        .island => |isl| {
            if (isl.permission) |perm_key| {
                if (!perms.isAllowed(perm_key)) return;
            }
            try out.appendSlice(allocator, "<div data-lyn=\"");
            try escapeHtml(allocator, out, isl.name);
            try out.appendSlice(allocator, "\" data-lyn-id=\"");
            try escapeHtml(allocator, out, isl.id);
            try out.appendSlice(allocator, "\" data-lyn-props=\"");
            try escapeHtml(allocator, out, isl.props_json);
            try out.appendSlice(allocator, "\" data-lyn-state=\"");
            try escapeHtml(allocator, out, isl.state_json);
            try out.appendSlice(allocator, "\">");
            try renderInto(allocator, out, isl.inner.*, perms);
            try out.appendSlice(allocator, "</div>");
        },
        .element => |elem| {
            // Check permission attribute first; NEVER leak `permission=` into rendered HTML!
            var trusted_html: ?[]const u8 = null;
            var has_html = false;
            for (elem.attrs) |attr| {
                if (std.mem.eql(u8, attr.name, "permission")) {
                    // A permission that isn't a string (null from a missing setting, a boolean) can't be checked: hidden
                    if (attr.value != .string or !perms.isAllowed(attr.value.string)) return;
                } else if (std.mem.eql(u8, attr.name, "html")) {
                    has_html = true;
                    if (attr.value == .string) {
                        trusted_html = attr.value.string;
                    }
                }
            }

            // A tag name from data ("img src=x onerror=...") would write its own attributes (H-48)
            if (!isTagName(elem.tag)) return;
            try out.append(allocator, '<');
            try out.appendSlice(allocator, elem.tag);
            // Tells the browser runtime (inHtml) that island markers in here are not Lyn's
            if (has_html) try out.appendSlice(allocator, " data-pe-html");

            for (elem.attrs) |attr| {
                // Skip compiler/framework-only attributes and event handlers on SSR
                if (std.mem.eql(u8, attr.name, "permission") or
                    std.mem.eql(u8, attr.name, "html") or
                    std.mem.eql(u8, attr.name, "key"))
                {
                    continue;
                }
                // Event props (onClick) are client listeners; any other on*, srcdoc or odd name is never rendered
                if (!isRenderableAttrName(attr.name)) continue;

                const html_name = if (std.mem.eql(u8, attr.name, "className"))
                    "class"
                else if (std.mem.eql(u8, attr.name, "htmlFor"))
                    "for"
                else
                    attr.name;

                switch (attr.value) {
                    .null_val => continue,
                    .boolean => |b| {
                        if (isStringBoolAttr(html_name)) {
                            try out.append(allocator, ' ');
                            try out.appendSlice(allocator, html_name);
                            try out.appendSlice(allocator, if (b) "=\"true\"" else "=\"false\"");
                        } else if (isBoolAttr(html_name)) {
                            if (b) {
                                try out.append(allocator, ' ');
                                try out.appendSlice(allocator, html_name);
                            }
                        } else if (b) {
                            try out.append(allocator, ' ');
                            try out.appendSlice(allocator, html_name);
                            try out.appendSlice(allocator, "=\"true\"");
                        }
                    },
                    .int => |v| {
                        var buf: [32]u8 = undefined;
                        const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
                        try out.append(allocator, ' ');
                        try out.appendSlice(allocator, html_name);
                        try out.appendSlice(allocator, "=\"");
                        try out.appendSlice(allocator, s);
                        try out.append(allocator, '"');
                    },
                    .float => |v| {
                        // Written without an exponent: 1e300 takes 301 characters
                        const s = try std.fmt.allocPrint(allocator, "{d}", .{v});
                        defer allocator.free(s);
                        try out.append(allocator, ' ');
                        try out.appendSlice(allocator, html_name);
                        try out.appendSlice(allocator, "=\"");
                        try out.appendSlice(allocator, s);
                        try out.append(allocator, '"');
                    },
                    .string => |s| {
                        try out.append(allocator, ' ');
                        try out.appendSlice(allocator, html_name);
                        try out.appendSlice(allocator, "=\"");
                        if (isUrlAttr(html_name)) {
                            const safe = try safeUrlFor(allocator, s, html_name);
                            defer allocator.free(safe);
                            try escapeHtml(allocator, out, safe);
                        } else {
                            try escapeHtml(allocator, out, s);
                        }
                        try out.append(allocator, '"');
                    },
                    .token_list => |list| {
                        var joined: std.ArrayList(u8) = .empty;
                        defer joined.deinit(allocator);
                        for (list) |tok| {
                            if (!tok.enabled or tok.name.len == 0) continue;
                            if (joined.items.len > 0) try joined.append(allocator, ' ');
                            try joined.appendSlice(allocator, tok.name);
                        }
                        if (joined.items.len > 0) {
                            try out.append(allocator, ' ');
                            try out.appendSlice(allocator, html_name);
                            try out.appendSlice(allocator, "=\"");
                            try escapeHtml(allocator, out, joined.items);
                            try out.append(allocator, '"');
                        }
                    },
                    .style_map => |entries| {
                        var css: std.ArrayList(u8) = .empty;
                        defer css.deinit(allocator);
                        for (entries) |st| {
                            if (!isStyleKey(st.key)) continue;
                            if (css.items.len > 0) try css.append(allocator, ';');
                            try css.appendSlice(allocator, st.key);
                            try css.append(allocator, ':');
                            try escapeCssValue(allocator, &css, st.value);
                        }
                        if (css.items.len > 0) {
                            try out.append(allocator, ' ');
                            try out.appendSlice(allocator, html_name);
                            try out.appendSlice(allocator, "=\"");
                            try escapeHtml(allocator, out, css.items);
                            try out.append(allocator, '"');
                        }
                    },
                }
            }

            try out.append(allocator, '>');
            if (isVoidElement(elem.tag)) return;

            if (trusted_html) |raw| {
                try out.appendSlice(allocator, raw);
            } else {
                for (elem.children) |child| {
                    try renderInto(allocator, out, child, perms);
                }
            }

            try out.appendSlice(allocator, "</");
            try out.appendSlice(allocator, elem.tag);
            try out.append(allocator, '>');
        },
    }
}

fn mockAllowTasks(_: ?*anyopaque, key: []const u8) bool {
    return std.mem.eql(u8, key, "tasks.view");
}

test "node rendering, escaping, safeUrl, and permission gating" {
    const allocator = std.testing.allocator;

    const bad_link = el("a", &.{
        Attr.str("href", "javascript:alert(1)"),
        Attr.str("className", "btn"),
        Attr.boolean("disabled", true),
    }, &.{text("<Click & Run>")});
    const html = try render(allocator, bad_link);
    defer allocator.free(html);
    try std.testing.expectEqualStrings(
        "<a href=\"about:blank\" class=\"btn\" disabled>&lt;Click &amp; Run&gt;</a>",
        html,
    );

    const gated_secret = el("button", &.{Attr.str("permission", "tasks.delete")}, &.{text("Delete")});
    const gated_ok = el("button", &.{Attr.str("permission", "tasks.view")}, &.{text("View")});
    const perms: PermissionContext = .{ .check_fn = mockAllowTasks };

    const denied_html = try renderWithPermissions(allocator, gated_secret, perms);
    defer allocator.free(denied_html);
    try std.testing.expectEqualStrings("", denied_html);

    const allowed_html = try renderWithPermissions(allocator, gated_ok, perms);
    defer allocator.free(allowed_html);
    try std.testing.expectEqualStrings("<button>View</button>", allowed_html);
}

test "SSR: srcset checked, data: only on image attributes, on*/srcdoc and bad names dropped (H-25)" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { tag: []const u8, name: []const u8, value: []const u8, bad: []const u8 }{
        .{ .tag = "img", .name = "srcset", .value = "/a.png 1x, javascript:alert(1) 2x", .bad = "javascript:" },
        .{ .tag = "object", .name = "data", .value = "java\tscript:alert(1)", .bad = "script:" },
        .{ .tag = "object", .name = "data", .value = "data:text/html,x", .bad = "text/html" },
        .{ .tag = "a", .name = "href", .value = "data:image/svg+xml,<svg onload=alert(1)>", .bad = "data:" },
        .{ .tag = "a", .name = "onclick", .value = "alert(1)", .bad = "onclick" },
        .{ .tag = "iframe", .name = "srcdoc", .value = "<script>alert(1)</script>", .bad = "srcdoc" },
        .{ .tag = "div", .name = "x\" onmouseover=\"alert(1)", .value = "1", .bad = "onmouseover" },
    };
    for (cases) |c| {
        const n = el(c.tag, &.{.{ .name = c.name, .value = .{ .string = c.value } }}, &.{});
        const html = try render(allocator, n);
        defer allocator.free(html);
        try std.testing.expect(std.mem.indexOf(u8, html, c.bad) == null);
    }
    const ok = el("img", &.{.{ .name = "src", .value = .{ .string = "data:image/png;base64,AAAA" } }}, &.{});
    const html = try render(allocator, ok);
    defer allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "data:image/png") != null);
}

test "attribute numbers, tag names, style keys and permissions from data (H-48)" {
    const a = std.testing.allocator;
    const cases = [_]struct { Node, []const u8 }{
        .{ el("p", &.{Attr.styles(&.{ .{ .key = "color:red;x", .value = "1" }, .{ .key = "--gap", .value = "2px\\" }, .{ .key = "top", .value = "1px" } })}, &.{}), "<p style=\"--gap:2px;top:1px\"></p>" },
        .{ el("img src=x onerror=alert(1)", &.{}, &.{}), "" },
        .{ el("p", &.{.{ .name = "permission", .value = .{ .null_val = {} } }}, &.{text("secret")}), "" },
        .{ el("my-card", &.{Attr.float("data-n", 2.5)}, &.{}), "<my-card data-n=\"2.5\"></my-card>" },
    };
    for (cases) |c| {
        const html = try render(a, c[0]);
        defer a.free(html);
        try std.testing.expectEqualStrings(c[1], html);
    }
    // Used to reach `unreachable` (a 64-byte buffer) and stop the server
    const big = try render(a, el("progress", &.{Attr.float("value", -1.7976931348623157e308)}, &.{}));
    defer a.free(big);
    try std.testing.expect(big.len > 300);
}

fn testRow(name: []const u8, n: i64) Node {
    return el("li", &.{ Attr.str("title", name), Attr.int("data-n", n), Attr.tokens("class", &.{.{ .name = name }}) }, &.{ text(name), text("!") });
}

fn testList(a: []const u8, b: []const u8) Node {
    return el("ul", &.{}, &.{ testRow(a, 1), testRow(b, 2) });
}

test "nodes returned by components stay valid after the component returns" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const previous = enterScope(arena.allocator());
    defer leaveScope(previous);
    const one = try arena.allocator().dupe(u8, "ada");
    const two = try arena.allocator().dupe(u8, "bob");
    // Used to render whatever was on the stack by then, or crash
    const html = try render(a, testList(one, two));
    defer a.free(html);
    try std.testing.expectEqualStrings("<ul><li title=\"ada\" data-n=\"1\" class=\"ada\">ada!</li><li title=\"bob\" data-n=\"2\" class=\"bob\">bob!</li></ul>", html);
}

test "gated content needs its permission" {
    const a = std.testing.allocator;
    const denied = try render(a, gated("billing.view", text("secret")));
    defer a.free(denied);
    try std.testing.expectEqualStrings("", denied);
    const allowed = try renderWithPermissions(a, gated("tasks.view", text("shown")), .{ .check_fn = mockAllowTasks });
    defer a.free(allowed);
    try std.testing.expectEqualStrings("shown", allowed);
}

test "elements with html={...} are marked for the browser, whatever their value" {
    const a = std.testing.allocator;
    const marked = try render(a, el("div", &.{ Attr.str("class", "bio"), Attr.str("html", "<i data-pe-e=\"0\">x</i>") }, &.{}));
    defer a.free(marked);
    try std.testing.expectEqualStrings("<div data-pe-html class=\"bio\"><i data-pe-e=\"0\">x</i></div>", marked);
    const none = try render(a, el("div", &.{.{ .name = "html", .value = .null_val }}, &.{}));
    defer a.free(none);
    try std.testing.expectEqualStrings("<div data-pe-html></div>", none);
    const object = try render(a, el("object", &.{Attr.str("data", "/files/a.pdf")}, &.{}));
    defer a.free(object);
    try std.testing.expectEqualStrings("<object data=\"/files/a.pdf\"></object>", object);
}
