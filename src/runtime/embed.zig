//! Browser runtime asset registry and per-page tree-shaking bundler.
//! Serves embedded minified runtime scripts (`/_lyn/lyn.js`, `/_lyn/nav.js`, `/_lyn/hmr.js`)
//! and synthesizes minimal inline bundles for optional features and Zig browser helpers (`__pe.zig.*`).

const std = @import("std");
const assets = @import("lyn_runtime_assets");

pub const Asset = struct {
    name: []const u8,
    content_type: []const u8,
    body: []const u8,
    etag: []const u8,
};

pub const FeatureFlags = struct {
    blocks: bool = false,
    components: bool = false,
    context: bool = false,
    server: bool = false,
    call: bool = false,
    live: bool = false,
    nav: bool = false,
    hmr: bool = false,
};

/// The version of the embedded runtime: a hash of manifest.json, which has the hash of every runtime file. Pages link the
/// scripts as `/_lyn/lyn.js?v=<version>`, so that a browser never runs an older script it kept with a newer page.
pub const version: []const u8 = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk std.fmt.comptimePrint("{x:0>16}", .{std.hash.Wyhash.hash(0, assets.manifest_json)});
};

pub fn coreScript() []const u8 {
    return assets.lyn_js;
}

pub fn navScript() []const u8 {
    return assets.nav_js;
}

pub fn hmrScript() []const u8 {
    return assets.hmr_js;
}

pub fn moduleScript(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "lyn") or std.mem.eql(u8, name, "lyn.js")) return assets.lyn_js;
    if (std.mem.eql(u8, name, "nav") or std.mem.eql(u8, name, "nav.js")) return assets.nav_js;
    if (std.mem.eql(u8, name, "hmr") or std.mem.eql(u8, name, "hmr.js")) return assets.hmr_js;
    if (std.mem.eql(u8, name, "blocks") or std.mem.eql(u8, name, "blocks.js")) return assets.blocks_js;
    if (std.mem.eql(u8, name, "components") or std.mem.eql(u8, name, "components.js")) return assets.components_js;
    if (std.mem.eql(u8, name, "context") or std.mem.eql(u8, name, "context.js")) return assets.context_js;
    if (std.mem.eql(u8, name, "server") or std.mem.eql(u8, name, "server.js")) return assets.server_js;
    if (std.mem.eql(u8, name, "call") or std.mem.eql(u8, name, "call.js")) return assets.call_js;
    if (std.mem.eql(u8, name, "live") or std.mem.eql(u8, name, "live.js")) return assets.live_js;
    if (std.mem.eql(u8, name, "zig.json")) return assets.zig_json;
    if (std.mem.eql(u8, name, "manifest.json")) return assets.manifest_json;
    return null;
}

/// Tree-shakes `runtime/dist/zig.json` to emit only the `__pe.zig` helpers actually referenced
/// by interactive components on a page (plus their transitive dependencies).
pub fn bundleZigHelpers(allocator: std.mem.Allocator, used_names: []const []const u8) ![]u8 {
    if (used_names.len == 0) return try allocator.dupe(u8, "");

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, assets.zig_json, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    const params = if (root.get("params")) |p| p.string else "{php,global,raw,isPlainObject,isArrayLike,valuesOf,entriesOf,keysOf,utf8Length,ownKeys,toJson,parseJson}";
    const helpers_obj = root.get("helpers").?.object;
    const funcs_obj = root.get("functions").?.object;
    const needs_obj = root.get("needs").?.object;

    var wanted_funcs: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer wanted_funcs.deinit(allocator);
    var wanted_helpers: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer wanted_helpers.deinit(allocator);
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(allocator);

    for (used_names) |name| {
        if (funcs_obj.contains(name) and !wanted_funcs.contains(name)) {
            try wanted_funcs.put(allocator, name, {});
            try queue.append(allocator, name);
        }
    }

    var idx: usize = 0;
    while (idx < queue.items.len) : (idx += 1) {
        const cur = queue.items[idx];
        if (needs_obj.get(cur)) |deps_val| {
            if (deps_val == .array) {
                for (deps_val.array.items) |dep_item| {
                    const dep = dep_item.string;
                    if (helpers_obj.contains(dep)) {
                        if (!wanted_helpers.contains(dep)) {
                            try wanted_helpers.put(allocator, dep, {});
                            try queue.append(allocator, dep);
                        }
                    } else if (funcs_obj.contains(dep)) {
                        if (!wanted_funcs.contains(dep)) {
                            try wanted_funcs.put(allocator, dep, {});
                            try queue.append(allocator, dep);
                        }
                    }
                }
            }
        }
    }

    if (wanted_funcs.count() == 0) return try allocator.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    // Onto __pe.zig (whose prototype is __pe.php): a Zig helper named as a PHP one (keys, append...) wins there
    try out.appendSlice(allocator, "__pe.zig.extend((");
    try out.appendSlice(allocator, params);
    try out.appendSlice(allocator, ")=>{");
    for (wanted_helpers.keys()) |hname| {
        try out.appendSlice(allocator, helpers_obj.get(hname).?.string);
        try out.append(allocator, ';');
    }
    try out.appendSlice(allocator, "return{");
    for (wanted_funcs.keys(), 0..) |fname, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, funcs_obj.get(fname).?.string);
    }
    try out.appendSlice(allocator, "};});\n");

    return out.toOwnedSlice(allocator);
}

/// Builds the combined inline extension script (optional modules + tree-shaken Zig stdlib helpers)
/// for a page that contains interactive islands.
pub fn buildInlineExtensions(
    allocator: std.mem.Allocator,
    flags: FeatureFlags,
    used_helpers: []const []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (flags.blocks) try out.appendSlice(allocator, assets.blocks_js);
    if (flags.components) try out.appendSlice(allocator, assets.components_js);
    if (flags.context) try out.appendSlice(allocator, assets.context_js);
    if (flags.server) try out.appendSlice(allocator, assets.server_js);
    if (flags.call) try out.appendSlice(allocator, assets.call_js);
    if (flags.live) try out.appendSlice(allocator, assets.live_js);

    const helpers_js = try bundleZigHelpers(allocator, used_helpers);
    defer allocator.free(helpers_js);
    if (helpers_js.len > 0) {
        try out.appendSlice(allocator, helpers_js);
    }

    return out.toOwnedSlice(allocator);
}

/// Lists all available Zig browser helper function names embedded in `zig.json`.
pub fn listZigHelpers(allocator: std.mem.Allocator) ![][]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, assets.zig_json, .{});
    defer parsed.deinit();

    const funcs_obj = parsed.value.object.get("functions").?.object;
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }

    var it = funcs_obj.iterator();
    while (it.next()) |entry| {
        try names.append(allocator, try allocator.dupe(u8, entry.key_ptr.*));
    }
    return names.toOwnedSlice(allocator);
}

test "embedded runtime assets and tree-shaking" {
    const allocator = std.testing.allocator;
    try std.testing.expect(coreScript().len > 1000);
    try std.testing.expect(moduleScript("nav.js") != null);
    try std.testing.expect(moduleScript("hmr.js") != null);
    try std.testing.expect(moduleScript("does-not-exist") == null);

    // Tree-shaking isAllowed should pull in permList and permMatch helpers automatically
    const js = try bundleZigHelpers(allocator, &.{ "isAllowed", "zIndexNext", "formatNumber" });
    defer allocator.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "__pe.zig.extend(") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "isAllowed") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "permList") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "zState") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "formatNumber") != null);
    // Unused helper like slugify must NOT be included
    try std.testing.expect(std.mem.indexOf(u8, js, "slugify") == null);
}
