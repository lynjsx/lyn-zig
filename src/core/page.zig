//! Page metadata, HTML5 document rendering, `<lyn-slot>` SPA layout composition,
//! and automatic zero-JS vs interactive island script injection.
const std = @import("std");
const node_mod = @import("node.zig");
const runtime_mod = @import("../runtime/embed.zig");
const security = @import("../http/security.zig");

pub const MetaTag = struct {
    name: []const u8,
    content: []const u8,
};

pub const Page = struct {
    allocator: std.mem.Allocator,
    title: []const u8 = "Lyn-Zig App",
    lang: []const u8 = "en",
    path: []const u8 = "/",
    status: u16 = 200,
    redirect_url: ?[]const u8 = null,
    redirect_status: u16 = 302,
    not_found: bool = false,
    csp_nonce: ?[]const u8 = null,
    rpc_url: []const u8 = "/_lyn/rpc",
    permissions_json: ?[]const u8 = null,
    spa: bool = true,
    hot: bool = false,
    has_islands: bool = false,
    version: []const u8 = "0.5.2",
    layout_name: ?[]const u8 = null,
    features: runtime_mod.FeatureFlags = .{},
    metas: std.ArrayList(MetaTag) = .empty,
    head_html: std.ArrayList([]const u8) = .empty,
    used_helpers: std.ArrayList([]const u8) = .empty,
    island_scripts: std.ArrayList([]u8) = .empty,
    shared_contexts_json: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator) Page {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Page) void {
        self.metas.deinit(self.allocator);
        self.head_html.deinit(self.allocator);
        self.used_helpers.deinit(self.allocator);
        for (self.island_scripts.items) |s| self.allocator.free(s);
        self.island_scripts.deinit(self.allocator);
    }

    pub fn setTitle(self: *Page, t: []const u8) void {
        self.title = t;
    }

    pub fn addMeta(self: *Page, name: []const u8, content: []const u8) !void {
        try self.metas.append(self.allocator, .{ .name = name, .content = content });
    }

    pub fn addHead(self: *Page, raw_head: []const u8) !void {
        try self.head_html.append(self.allocator, raw_head);
    }

    pub fn redirect(self: *Page, url: []const u8, code: u16) void {
        self.redirect_url = url;
        self.redirect_status = if (code == 0) 302 else code;
    }

    pub fn markNotFound(self: *Page) void {
        self.not_found = true;
        self.status = 404;
    }

    pub fn addIslandScript(self: *Page, js: []const u8) !void {
        self.has_islands = true;
        try self.island_scripts.append(self.allocator, try self.allocator.dupe(u8, js));
    }

    pub fn useHelper(self: *Page, helper_name: []const u8) !void {
        for (self.used_helpers.items) |existing| {
            if (std.mem.eql(u8, existing, helper_name)) return;
        }
        try self.used_helpers.append(self.allocator, helper_name);
    }

    /// Renders a complete HTML5 document.
    /// Static pages without islands (and with SPA/HMR disabled) emit ZERO bytes of JavaScript.
    pub fn renderDocument(self: *const Page, allocator: std.mem.Allocator, body_html: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try out.appendSlice(allocator, "<!DOCTYPE html>\n<html lang=\"");
        try node_mod.escapeHtml(allocator, &out, self.lang);
        try out.appendSlice(allocator, "\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
        try node_mod.escapeHtml(allocator, &out, self.title);
        try out.appendSlice(allocator, "</title>\n");

        if (self.has_islands or self.spa) {
            try out.appendSlice(allocator, "<meta name=\"lyn-rpc\" content=\"");
            try node_mod.escapeHtml(allocator, &out, self.rpc_url);
            try out.appendSlice(allocator, "\">\n");
        }

        if (self.spa) {
            try out.appendSlice(allocator, "<meta name=\"lyn-navigation\" content=\"spa\">\n");
            try out.appendSlice(allocator, "<meta name=\"lyn-version\" content=\"");
            try node_mod.escapeHtml(allocator, &out, self.version);
            try out.appendSlice(allocator, "\">\n");
            try out.appendSlice(allocator, "<meta name=\"lyn-layouts\" content=\"");
            if (self.layout_name) |ln| {
                try node_mod.escapeHtml(allocator, &out, ln);
            }
            try out.appendSlice(allocator, "\">\n");
        }

        if (self.permissions_json) |perms| {
            try out.appendSlice(allocator, "<meta name=\"lyn-permissions\" content=\"");
            try node_mod.escapeHtml(allocator, &out, perms);
            try out.appendSlice(allocator, "\">\n");
        }

        if (self.hot) {
            try out.appendSlice(allocator, "<meta name=\"lyn-hmr\" content=\"/_lyn/hmr\">\n");
        }

        for (self.metas.items) |m| {
            try out.appendSlice(allocator, "<meta name=\"");
            try node_mod.escapeHtml(allocator, &out, m.name);
            try out.appendSlice(allocator, "\" content=\"");
            try node_mod.escapeHtml(allocator, &out, m.content);
            try out.appendSlice(allocator, "\">\n");
        }

        for (self.head_html.items) |h| {
            try out.appendSlice(allocator, h);
            try out.append(allocator, '\n');
        }

        try out.appendSlice(allocator, "</head>\n<body>\n");
        if (self.spa) {
            try out.appendSlice(allocator, "<lyn-slot data-pe-slot=\"\">");
            try out.appendSlice(allocator, body_html);
            try out.appendSlice(allocator, "</lyn-slot>\n");
        } else {
            try out.appendSlice(allocator, body_html);
            try out.append(allocator, '\n');
        }

        const needs_runtime = self.has_islands or self.spa or self.hot;
        if (needs_runtime) {
            try appendScriptTag(allocator, &out, "/_lyn/lyn.js?v=" ++ runtime_mod.version, self.csp_nonce, true);
            // hmr.js depends on modules.nav, so always load nav.js before hmr.js when hot is enabled
            if (self.spa or self.hot) {
                try appendScriptTag(allocator, &out, "/_lyn/nav.js?v=" ++ runtime_mod.version, self.csp_nonce, true);
            }
            if (self.hot) {
                try appendScriptTag(allocator, &out, "/_lyn/hmr.js?v=" ++ runtime_mod.version, self.csp_nonce, true);
            }

            const ext_js = try runtime_mod.buildInlineExtensions(
                allocator,
                self.features,
                self.used_helpers.items,
            );
            defer allocator.free(ext_js);

            const has_inline = ext_js.len > 0 or self.island_scripts.items.len > 0 or self.shared_contexts_json != null;
            if (has_inline) {
                try out.appendSlice(allocator, "<script data-lyn-components");
                if (self.csp_nonce) |n| {
                    try out.appendSlice(allocator, " nonce=\"");
                    try node_mod.escapeHtml(allocator, &out, n);
                    try out.append(allocator, '"');
                }
                try out.appendSlice(allocator, ">\n");
                if (self.shared_contexts_json) |ctx_json| {
                    // Only valid JSON, escaped for a <script> element (H-27): a value can't end the script or
                    // run as code
                    try out.appendSlice(allocator, "window.__lyn_context=");
                    if (try std.json.validate(allocator, ctx_json)) {
                        try security.appendScriptJson(allocator, &out, ctx_json);
                    } else {
                        try out.appendSlice(allocator, "{}");
                    }
                    try out.appendSlice(allocator, ";\n");
                }
                if (ext_js.len > 0) {
                    try out.appendSlice(allocator, ext_js);
                }
                try out.appendSlice(allocator, "</script>\n");
                // Each component in a script of its own: one that fails to load can't stop the others
                for (self.island_scripts.items) |scr| {
                    try out.appendSlice(allocator, "<script data-lyn-components");
                    if (self.csp_nonce) |n| {
                        try out.appendSlice(allocator, " nonce=\"");
                        try node_mod.escapeHtml(allocator, &out, n);
                        try out.append(allocator, '"');
                    }
                    try out.appendSlice(allocator, ">\n");
                    try out.appendSlice(allocator, scr);
                    try out.appendSlice(allocator, "\n</script>\n");
                }
            }
        }

        try out.appendSlice(allocator, "</body>\n</html>\n");
        return out.toOwnedSlice(allocator);
    }
};

fn appendScriptTag(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    src: []const u8,
    nonce: ?[]const u8,
    is_runtime: bool,
) !void {
    try out.appendSlice(allocator, "<script src=\"");
    try out.appendSlice(allocator, src);
    try out.append(allocator, '"');
    if (is_runtime) {
        try out.appendSlice(allocator, " data-lyn-runtime");
    }
    if (nonce) |n| {
        try out.appendSlice(allocator, " nonce=\"");
        try node_mod.escapeHtml(allocator, out, n);
        try out.append(allocator, '"');
    }
    try out.appendSlice(allocator, "></script>\n");
}

test "static page ships zero javascript, interactive page injects runtime and permissions" {
    const allocator = std.testing.allocator;

    var static_page = Page.init(allocator);
    defer static_page.deinit();
    static_page.spa = false;
    static_page.setTitle("Static Blog");
    const static_html = try static_page.renderDocument(allocator, "<main>Hello</main>");
    defer allocator.free(static_html);
    try std.testing.expect(std.mem.indexOf(u8, static_html, "<script") == null);
    try std.testing.expect(std.mem.indexOf(u8, static_html, "<title>Static Blog</title>") != null);

    var dyn_page = Page.init(allocator);
    defer dyn_page.deinit();
    dyn_page.permissions_json = "[\"tasks.view\"]";
    dyn_page.features.server = true;
    try dyn_page.useHelper("isAllowed");
    try dyn_page.addIslandScript("__lyn.register('Counter',{});");
    const dyn_html = try dyn_page.renderDocument(allocator, "<div data-lyn=\"Counter\"></div>");
    defer allocator.free(dyn_html);
    try std.testing.expect(std.mem.indexOf(u8, dyn_html, "<script src=\"/_lyn/lyn.js?v=" ++ runtime_mod.version ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dyn_html, "lyn-permissions") != null);
    try std.testing.expect(std.mem.indexOf(u8, dyn_html, "__lyn.register('Counter'") != null);
}

test "shared context JSON can't break out of the inline script (H-27)" {
    const allocator = std.testing.allocator;
    var pg = Page.init(allocator);
    defer pg.deinit();
    pg.shared_contexts_json = "{\"user\":\"</script><script>alert(1)</script>\"}";
    const doc = try pg.renderDocument(allocator, "<main></main>");
    defer allocator.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "alert(1)</script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "\\u003c/script") != null);

    var pg2 = Page.init(allocator);
    defer pg2.deinit();
    pg2.shared_contexts_json = "1;alert(document.cookie)";
    const doc2 = try pg2.renderDocument(allocator, "<main></main>");
    defer allocator.free(doc2);
    try std.testing.expect(std.mem.indexOf(u8, doc2, "alert(document.cookie)") == null);
}
