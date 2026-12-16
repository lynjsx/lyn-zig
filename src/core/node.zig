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

pub const Node = union(enum) {
    empty: void,
    text: []const u8,
    raw_html: []const u8,
    fragment: []const Node,
    element: ElementNode,
    island: IslandNode,

    pub fn isEmpty(self: Node) bool {
        return self == .empty;
    }
};

pub fn empty() Node {
    return .{ .empty = {} };
}

pub fn text(s: []const u8) Node {
    if (s.len == 0) return .{ .empty = {} };
    return .{ .text = s };
}

pub fn rawHtml(s: []const u8) Node {
    if (s.len == 0) return .{ .empty = {} };
    return .{ .raw_html = s };
}

pub fn fragment(children: []const Node) Node {
    return .{ .fragment = children };
}

pub fn el(tag: []const u8, attrs: []const Attr, children: []const Node) Node {
    return .{ .element = .{
        .tag = tag,
        .attrs = attrs,
        .children = children,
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
        "href", "xlink:href", "src", "action", "formaction", "poster", "cite",
    };
    for (urls) |u| {
        if (std.ascii.eqlIgnoreCase(name, u)) return true;
    }
    return false;
}

/// Sanitizes URL attributes identically to `phpeir` Html::safeUrl() and `runtime/lyn.js`.
/// Blocks `javascript:`, `vbscript:`, and `data:` (except `data:image/*`), returning `"about:blank"`.
pub fn safeUrl(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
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
                if (std.ascii.eqlIgnoreCase(scheme, "data")) {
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
            for (elem.attrs) |attr| {
                if (std.mem.eql(u8, attr.name, "permission")) {
                    if (attr.value == .string) {
                        if (!perms.isAllowed(attr.value.string)) return;
                    }
                } else if (std.mem.eql(u8, attr.name, "html")) {
                    if (attr.value == .string) {
                        trusted_html = attr.value.string;
                    }
                }
            }

            try out.append(allocator, '<');
            try out.appendSlice(allocator, elem.tag);

            for (elem.attrs) |attr| {
                // Skip compiler/framework-only attributes and event handlers on SSR
                if (std.mem.eql(u8, attr.name, "permission") or
                    std.mem.eql(u8, attr.name, "html") or
                    std.mem.eql(u8, attr.name, "key"))
                {
                    continue;
                }
                if (attr.name.len >= 3 and std.mem.startsWith(u8, attr.name, "on") and std.ascii.isUpper(attr.name[2])) {
                    continue;
                }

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
                        var buf: [64]u8 = undefined;
                        const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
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
                            const safe = try safeUrl(allocator, s);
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
