//! Full `.lynz` (JSX-in-Zig) File Compiler.
//! Compiles a `.lynz` source file into:
//!   1. Idiomatic Zig SSR code (`zig_code`) returning `lyn.Node` (with `IslandNode` hydration wrappers for interactive components)
//!   2. Minimal reactive browser JavaScript (`js_code`) — **0 bytes** for static components!
//!   3. Discovered metadata: Components, Server RPC functions, Pages/Endpoints, Admin items,
//!      Granular RBAC Permission Objects, Microservice groups, FeatureFlags, tree-shaken Zig stdlib helpers, and Diagnostics.
const std = @import("std");
const jsx = @import("jsx_parser.zig");
const dir = @import("directives.zig");
const runtime_mod = @import("../runtime/embed.zig");

pub const StateVar = struct {
    name: []const u8,
    kind: enum { state, context, live, live_channel, call },
    init_expr: []const u8,
    channel_or_key: ?[]const u8 = null,
};

pub const DiscoveredPermission = struct {
    key: []const u8,
    label: ?[]const u8 = null,
    group: ?[]const u8 = null,
    description: ?[]const u8 = null,
    source_file: []const u8 = "",
    source_kind: []const u8 = "jsx", // "jsx", "directive", "call"
};

pub const FunctionMeta = struct {
    name: []const u8,
    is_component: bool,
    is_interactive: bool = false,
    has_upload_param: bool = false,
    has_params: bool = false,
    params_raw: []const u8 = "",
    return_type: []const u8 = "",
    line: usize = 1,
    directives: dir.FunctionDirectives = .{},
    states: std.ArrayList(StateVar) = .empty,
    called_rpcs: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *FunctionMeta, allocator: std.mem.Allocator) void {
        self.directives.deinit(allocator);
        self.states.deinit(allocator);
        self.called_rpcs.deinit(allocator);
    }
};

pub const CompiledFile = struct {
    allocator: std.mem.Allocator,
    source_path: []const u8,
    zig_code: []u8,
    js_code: []u8,
    functions: std.ArrayList(FunctionMeta) = .empty,
    permissions: std.ArrayList(DiscoveredPermission) = .empty,
    diagnostics: std.ArrayList(jsx.Diagnostic) = .empty,
    used_helpers: std.ArrayList([]const u8) = .empty,
    server_rpcs: std.ArrayList([]const u8) = .empty,
    features: runtime_mod.FeatureFlags = .{},
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *CompiledFile) void {
        self.allocator.free(self.zig_code);
        self.allocator.free(self.js_code);
        for (self.functions.items) |*f| f.deinit(self.allocator);
        self.functions.deinit(self.allocator);
        self.permissions.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        self.used_helpers.deinit(self.allocator);
        self.server_rpcs.deinit(self.allocator);
        for (self.owned_strings.items) |s| self.allocator.free(s);
        self.owned_strings.deinit(self.allocator);
    }

    pub fn hasErrors(self: *const CompiledFile) bool {
        for (self.diagnostics.items) |d| {
            if (d.severity == .err) return true;
        }
        return false;
    }

    pub fn isStaticOnly(self: *const CompiledFile) bool {
        return self.js_code.len == 0;
    }

    fn recordHelper(self: *CompiledFile, name: []const u8) !void {
        for (self.used_helpers.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        try self.used_helpers.append(self.allocator, name);
    }

    fn recordRpc(self: *CompiledFile, name: []const u8) !void {
        for (self.server_rpcs.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        try self.server_rpcs.append(self.allocator, name);
        self.features.server = true;
    }

    fn recordPermission(self: *CompiledFile, perm: DiscoveredPermission) !void {
        if (perm.key.len == 0) return;
        for (self.permissions.items) |existing| {
            if (std.mem.eql(u8, existing.key, perm.key)) return;
        }
        try self.permissions.append(self.allocator, perm);
    }
};

pub fn compileSource(allocator: std.mem.Allocator, source: []const u8, path: []const u8) !CompiledFile {
    var result = CompiledFile{
        .allocator = allocator,
        .source_path = path,
        .zig_code = try allocator.dupe(u8, ""),
        .js_code = try allocator.dupe(u8, ""),
    };
    errdefer result.deinit();

    // 1. Scan top-level `pub fn` declarations + preceding doc-comment directives
    var local_non_components: std.StringHashMapUnmanaged(void) = .empty;
    defer local_non_components.deinit(allocator);

    const FnSpan = struct {
        meta_idx: usize,
        body_start: usize,
        body_end: usize,
    };
    var fn_spans: std.ArrayList(FnSpan) = .empty;
    defer fn_spans.deinit(allocator);

    // Offsets of the comment lines that belong to a function
    var attached: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer attached.deinit(allocator);

    var pos: usize = 0;
    while (pos < source.len) {
        // Collect consecutive comment lines
        var comment_lines: std.ArrayList([]const u8) = .empty;
        defer comment_lines.deinit(allocator);

        var scan = pos;
        while (scan < source.len) {
            while (scan < source.len and (source[scan] == ' ' or source[scan] == '\t' or source[scan] == '\r')) scan += 1;
            if (scan < source.len and source[scan] == '\n') {
                comment_lines.clearRetainingCapacity();
                scan += 1;
                continue;
            }
            if (scan + 1 < source.len and source[scan] == '/' and source[scan + 1] == '/') {
                const line_start = scan;
                while (scan < source.len and source[scan] != '\n') scan += 1;
                try comment_lines.append(allocator, source[line_start..scan]);
                if (scan < source.len) scan += 1;
                continue;
            }
            break;
        }

        if (scan >= source.len) break;

        // Check for `pub fn <name>(...) <ret> {`
        const is_pub_fn = std.mem.startsWith(u8, source[scan..], "pub fn ");
        const is_fn = !is_pub_fn and std.mem.startsWith(u8, source[scan..], "fn ");
        if (is_pub_fn or is_fn) {
            const fn_loc = jsx.JsxParser.locAt(source, scan);
            var p = scan + (if (is_pub_fn) @as(usize, 7) else @as(usize, 3));
            while (p < source.len and std.ascii.isWhitespace(source[p])) p += 1;
            const nstart = p;
            while (p < source.len and (std.ascii.isAlphanumeric(source[p]) or source[p] == '_')) p += 1;
            const fn_name = source[nstart..p];

            // Parse parameter list `(...)`
            while (p < source.len and source[p] != '(') p += 1;
            var params_raw: []const u8 = "";
            if (p < source.len and source[p] == '(') {
                const p_open = p + 1;
                var depth: usize = 1;
                p += 1;
                while (p < source.len and depth > 0) : (p += 1) {
                    if (source[p] == '(') depth += 1 else if (source[p] == ')') depth -= 1;
                }
                if (p > p_open) params_raw = std.mem.trim(u8, source[p_open .. p - 1], " \t\r\n");
            }

            // Parse return type up to `{`
            const ret_start = p;
            while (p < source.len and source[p] != '{') p += 1;
            const ret_type = std.mem.trim(u8, source[ret_start..p], " \t\r\n");

            // Match closing `}` of function body
            const body_start = p;
            var body_end = p;
            if (p < source.len and source[p] == '{') {
                body_end = findMatchingBrace(source, p);
            }

            const directives = try dir.parseCommentBlock(allocator, comment_lines.items);
            var auths: usize = 0;
            var limits: usize = 0;
            var reported_permissions = false;
            for (comment_lines.items) |line| {
                const off = @intFromPtr(line.ptr) - @intFromPtr(source.ptr);
                try attached.put(allocator, off, {});
                const d = dir.looksLikeDirective(line) orelse continue;
                if (d.exact and std.ascii.eqlIgnoreCase(d.kind, "auth")) auths += 1;
                if (d.exact and std.ascii.eqlIgnoreCase(d.kind, "ratelimit")) limits += 1;
                if (d.exact and std.ascii.eqlIgnoreCase(d.kind, "permission")) {
                    var required: usize = 0;
                    for (directives.permissions.items) |perm| required += @intFromBool(perm.enforce);
                    if (required > 1) {
                        // Once per function: on the first line
                        if (!reported_permissions) try reportDirective(&result, allocator, source, off, path, .err, "only one //lyn:permission is checked: add enforce=false to those that only list a key for the Admin Console");
                        reported_permissions = true;
                        continue;
                    }
                }
                const problem = if (auths > 1 or limits > 1) "only the last of several //lyn:auth or //lyn:ratelimit lines counts: keep one" else dir.directiveProblem(d) orelse continue;
                try reportDirective(&result, allocator, source, off, path, .err, problem);
            }
            const returns_node = std.mem.indexOf(u8, ret_type, "Node") != null;
            const is_comp = returns_node or (fn_name.len > 0 and std.ascii.isUpper(fn_name[0]) and ret_type.len == 0);

            var fmeta = FunctionMeta{
                .name = fn_name,
                .is_component = is_comp,
                .has_upload_param = std.mem.indexOf(u8, params_raw, "UploadedFile") != null,
                .has_params = params_raw.len > 0,
                .params_raw = params_raw,
                .return_type = ret_type,
                .line = fn_loc.line,
                .directives = directives,
            };

            // Register directive permissions
            for (fmeta.directives.permissions.items) |pd| {
                try result.recordPermission(.{
                    .key = pd.key,
                    .label = pd.label,
                    .group = pd.group,
                    .description = pd.description,
                    .source_file = path,
                    .source_kind = "directive",
                });
            }

            // Analyze component body for reactive primitives and `isAllowed(...)` calls
            if (body_end > body_start) {
                const body_slice = source[body_start..body_end];
                try analyzeFunctionBody(allocator, &result, &fmeta, body_slice, body_start, source, path);
            }

            if (!is_comp and fn_name.len > 0) {
                try local_non_components.put(allocator, fn_name, {});
            }

            const idx = result.functions.items.len;
            try result.functions.append(allocator, fmeta);
            try fn_spans.append(allocator, .{ .meta_idx = idx, .body_start = body_start, .body_end = body_end });

            pos = if (body_end > scan) body_end else scan + 1;
            continue;
        }

        // Advance to next line
        while (scan < source.len and source[scan] != '\n') scan += 1;
        pos = if (scan < source.len) scan + 1 else source.len;
    }

    var jsx_ranges: std.ArrayList([2]usize) = .empty;
    defer jsx_ranges.deinit(allocator);

    // 2. Transform JSX expressions into Zig SSR builders & extract interactive JS modules
    var zig_out: std.ArrayList(u8) = .empty;
    errdefer zig_out.deinit(allocator);
    var js_out: std.ArrayList(u8) = .empty;
    errdefer js_out.deinit(allocator);

    try zig_out.appendSlice(allocator, "// Auto-generated by lynz compiler from ");
    try zig_out.appendSlice(allocator, path);
    try zig_out.appendSlice(allocator, "\n");

    var cursor: usize = 0;
    var i: usize = 0;
    while (i < source.len) {
        // Skip comments and string literals outside JSX
        if (source[i] == '"' or source[i] == '\'') {
            const q = source[i];
            i += 1;
            while (i < source.len and source[i] != q) {
                if (source[i] == '\\' and i + 1 < source.len) {
                    i += 2;
                    continue;
                }
                i += 1;
            }
            if (i < source.len) i += 1;
            continue;
        }
        if (source[i] == '/' and i + 1 < source.len and source[i + 1] == '/') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }

        if (source[i] == '<' and jsx.looksLikeJsxStart(source, i)) {
            var parser = jsx.JsxParser.init(allocator, source, i, path);
            const elem = parser.parseElement() catch {
                try result.diagnostics.append(allocator, .{
                    .file = path,
                    .line = parser.last_error_loc.line,
                    .col = parser.last_error_loc.col,
                    .severity = .err,
                    .code = "LYNZ001",
                    .message = parser.last_error_msg orelse "Invalid JSX syntax",
                });
                i += 1;
                continue;
            };
            defer {
                elem.deinit(allocator);
                allocator.destroy(elem);
            }

            // Determine enclosing function (if any)
            var enclosing_fn: ?*FunctionMeta = null;
            for (fn_spans.items) |sp| {
                if (i >= sp.body_start and i < sp.body_end) {
                    enclosing_fn = &result.functions.items[sp.meta_idx];
                    break;
                }
            }

            // Copy preceding Zig source verbatim
            try zig_out.appendSlice(allocator, source[cursor..i]);

            // Walk JSX AST for validation, permissions, interactivity, RPCs, and helpers
            var jsx_has_events = false;
            try inspectJsxTree(
                allocator,
                &result,
                elem,
                enclosing_fn,
                &local_non_components,
                &jsx_has_events,
            );

            if (enclosing_fn) |ef| {
                if (jsx_has_events or ef.states.items.len > 0) {
                    ef.is_interactive = true;
                }
            }

            // Emit Zig SSR code for this JSX element
            try emitZigNode(allocator, &zig_out, elem);

            // Emit JS island registration ONLY for interactive components (0 bytes JS when static!)
            if (enclosing_fn) |ef| {
                if (ef.is_interactive) {
                    try emitIslandJs(allocator, &js_out, ef, elem, &local_non_components);
                }
            }

            try jsx_ranges.append(allocator, .{ i, elem.end_offset });
            cursor = elem.end_offset;
            i = elem.end_offset;
            continue;
        }

        i += 1;
    }

    if (cursor < source.len) {
        try zig_out.appendSlice(allocator, source[cursor..]);
    }

    try reportDetached(&result, allocator, source, path, &attached, jsx_ranges.items);

    allocator.free(result.zig_code);
    allocator.free(result.js_code);
    result.zig_code = try zig_out.toOwnedSlice(allocator);
    result.js_code = try js_out.toOwnedSlice(allocator);
    return result;
}

pub const directive_code = "LYNZ011";

fn reportDirective(result: *CompiledFile, allocator: std.mem.Allocator, source: []const u8, off: usize, path: []const u8, severity: jsx.DiagnosticSeverity, message: []const u8) !void {
    const loc = jsx.JsxParser.locAt(source, off);
    try result.diagnostics.append(allocator, .{ .file = path, .line = loc.line, .col = loc.col, .severity = severity, .code = directive_code, .message = message });
}

/// Directives that no function has: after a blank line, above something else, or in a function's body (H-13).
fn reportDetached(result: *CompiledFile, allocator: std.mem.Allocator, source: []const u8, path: []const u8, attached: *const std.AutoHashMapUnmanaged(usize, void), jsx_ranges: []const [2]usize) !void {
    var off: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var range: usize = 0;
    while (lines.next()) |line| : (off += line.len + 1) {
        const start = off + (line.len - std.mem.trimStart(u8, line, " \t\r").len);
        // Text inside JSX is content
        while (range < jsx_ranges.len and jsx_ranges[range][1] <= start) range += 1;
        if (range < jsx_ranges.len and jsx_ranges[range][0] <= start) continue;
        if (attached.contains(start)) continue;
        const d = dir.looksLikeDirective(line) orelse continue;
        // Without the exact form it may be prose about a directive
        try reportDirective(result, allocator, source, start, path, if (d.exact) .err else .warning, "this directive has no effect: it must be directly above a function, without a blank line in between");
    }
}

fn analyzeFunctionBody(
    allocator: std.mem.Allocator,
    result: *CompiledFile,
    fmeta: *FunctionMeta,
    body: []const u8,
    body_offset: usize,
    full_source: []const u8,
    path: []const u8,
) !void {
    // Track brace nesting depth (depth 1 = top level of component body)
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            if (depth > 0) depth -= 1;
        }

        // Discover `isAllowed("perm.key")` / `is_allowed("perm.key")`
        if (matchCallPrefix(body, i, "isAllowed(") or matchCallPrefix(body, i, "is_allowed(")) {
            const paren = std.mem.indexOfScalarPos(u8, body, i, '(').?;
            if (extractFirstStringArg(body[paren + 1 ..])) |perm_key| {
                try result.recordPermission(.{
                    .key = perm_key,
                    .source_file = path,
                    .source_kind = "call",
                });
                try result.recordHelper("isAllowed");
            }
        }

        // Discover reactive hooks: lyn.state / lyn.context / lyn.live / lyn.liveChannel / lyn.call
        const hooks = [_]struct { needle: []const u8, kind: @FieldType(StateVar, "kind") }{
            .{ .needle = "lyn.state(", .kind = .state },
            .{ .needle = "lyn.context(", .kind = .context },
            .{ .needle = "lyn.liveChannel(", .kind = .live_channel },
            .{ .needle = "lyn.live(", .kind = .live },
            .{ .needle = "lyn.call(", .kind = .call },
        };
        for (hooks) |h| {
            if (std.mem.startsWith(u8, body[i..], h.needle)) {
                if (depth > 1) {
                    const loc = jsx.JsxParser.locAt(full_source, body_offset + i);
                    try result.diagnostics.append(allocator, .{
                        .file = path,
                        .line = loc.line,
                        .col = loc.col,
                        .severity = .err,
                        .code = "LYNZ003",
                        .message = "Reactive declarations (lyn.state/context/live/call) must be at the top level of a component",
                        .hint = "Move this declaration outside of if/for/while blocks to the top of the component function",
                    });
                }
                const var_name = findAssignedVarName(body, i) orelse "state_var";
                const arg_start = i + h.needle.len;
                const arg_end = findClosingParen(body, arg_start);
                const args_str = std.mem.trim(u8, body[arg_start..arg_end], " \t\r\n");

                var ch_key: ?[]const u8 = null;
                if (h.kind == .context or h.kind == .live_channel) {
                    ch_key = extractFirstStringArg(args_str);
                }

                try fmeta.states.append(allocator, .{
                    .name = var_name,
                    .kind = h.kind,
                    .init_expr = args_str,
                    .channel_or_key = ch_key,
                });
                fmeta.is_interactive = true;

                switch (h.kind) {
                    .context => result.features.context = true,
                    .live, .live_channel => {
                        result.features.live = true;
                        result.features.server = true;
                    },
                    .call => result.features.call = true,
                    .state => {},
                }
                break;
            }
        }
    }
}

fn inspectJsxTree(
    allocator: std.mem.Allocator,
    result: *CompiledFile,
    elem: *const jsx.JsxElement,
    enclosing_fn: ?*FunctionMeta,
    local_non_components: *const std.StringHashMapUnmanaged(void),
    has_events: *bool,
) !void {
    if (elem.is_component) {
        result.features.components = true;
    }

    for (elem.attrs.items) |attr| {
        if (std.mem.eql(u8, attr.name, "html")) {
            if (elem.children.items.len > 0) {
                try result.diagnostics.append(allocator, .{
                    .file = result.source_path,
                    .line = attr.loc.line,
                    .col = attr.loc.col,
                    .severity = .err,
                    .code = "LYNZ002",
                    .message = "Element with html={...} cannot also have children",
                    .hint = "Remove the inner children or render text normally",
                });
            }
        }
        if (std.mem.eql(u8, attr.name, "permission")) {
            if (attr.value == .string_lit) {
                if (attr.value.string_lit.len == 0) {
                    try result.diagnostics.append(allocator, .{
                        .file = result.source_path,
                        .line = attr.loc.line,
                        .col = attr.loc.col,
                        .severity = .err,
                        .code = "LYNZ004",
                        .message = "permission attribute cannot be empty",
                    });
                } else {
                    try result.recordPermission(.{
                        .key = attr.value.string_lit,
                        .source_file = result.source_path,
                        .source_kind = "jsx",
                    });
                    try result.recordHelper("isAllowed");
                }
            }
        }
        if (attr.isEventHandler()) {
            has_events.* = true;
            if (attr.value == .expr) {
                try scanExprForHelpersAndRpcs(allocator, result, attr.value.expr, enclosing_fn, local_non_components);
            }
        } else if (attr.value == .expr) {
            try scanExprForHelpersAndRpcs(allocator, result, attr.value.expr, enclosing_fn, local_non_components);
        }
    }

    for (elem.children.items) |child| {
        switch (child) {
            .text => {},
            .expr => |expr| {
                if (std.mem.indexOf(u8, expr, "lyn.map(") != null or std.mem.indexOf(u8, expr, " ? ") != null) {
                    result.features.blocks = true;
                }
                try scanExprForHelpersAndRpcs(allocator, result, expr, enclosing_fn, local_non_components);
            },
            .element => |child_el| {
                try inspectJsxTree(allocator, result, child_el, enclosing_fn, local_non_components, has_events);
            },
        }
    }
}

fn scanExprForHelpersAndRpcs(
    allocator: std.mem.Allocator,
    result: *CompiledFile,
    expr: []const u8,
    enclosing_fn: ?*FunctionMeta,
    local_non_components: *const std.StringHashMapUnmanaged(void),
) !void {
    const helper_map = [_]struct { needle: []const u8, helper: []const u8 }{
        .{ .needle = "formatNumber(", .helper = "formatNumber" },
        .{ .needle = "zIndexNext(", .helper = "zIndexNext" },
        .{ .needle = "zIndexRelease(", .helper = "zIndexRelease" },
        .{ .needle = "zIndexCurrent(", .helper = "zIndexCurrent" },
        .{ .needle = "zIndex(", .helper = "zIndex" },
        .{ .needle = "isAllowed(", .helper = "isAllowed" },
        .{ .needle = "is_allowed(", .helper = "isAllowed" },
        .{ .needle = "std.fmt.", .helper = "fmt" },
        .{ .needle = "std.mem.eql(", .helper = "eql" },
        .{ .needle = "std.mem.trim(", .helper = "trim" },
        .{ .needle = "std.mem.startsWith(", .helper = "startsWith" },
        .{ .needle = "std.mem.endsWith(", .helper = "endsWith" },
        .{ .needle = "std.ascii.lowerString(", .helper = "toLower" },
        .{ .needle = "@min(", .helper = "min" },
        .{ .needle = "@max(", .helper = "max" },
        .{ .needle = "lyn.filter(", .helper = "filter" },
        .{ .needle = "lyn.map(", .helper = "map" },
        .{ .needle = "lyn.sum(", .helper = "sum" },
        .{ .needle = "lyn.count(", .helper = "count" },
        .{ .needle = "lyn.slugify(", .helper = "slugify" },
    };

    for (helper_map) |hm| {
        if (std.mem.indexOf(u8, expr, hm.needle) != null) {
            try result.recordHelper(hm.helper);
        }
    }

    // Detect calls to local server functions inside event handlers -> auto RPC!
    var it = local_non_components.keyIterator();
    while (it.next()) |fn_name_ptr| {
        const fname = fn_name_ptr.*;
        const call_needle = try std.fmt.allocPrint(allocator, "{s}(", .{fname});
        defer allocator.free(call_needle);
        if (std.mem.indexOf(u8, expr, call_needle) != null) {
            try result.recordRpc(fname);
            if (enclosing_fn) |ef| {
                var exists = false;
                for (ef.called_rpcs.items) |r| {
                    if (std.mem.eql(u8, r, fname)) {
                        exists = true;
                        break;
                    }
                }
                if (!exists) try ef.called_rpcs.append(allocator, fname);
            }
        }
    }
}

fn emitZigNode(allocator: std.mem.Allocator, out: *std.ArrayList(u8), elem: *const jsx.JsxElement) std.mem.Allocator.Error!void {
    if (elem.is_fragment) {
        try out.appendSlice(allocator, "lyn.node.fragment(&.{");
        for (elem.children.items, 0..) |ch, idx| {
            if (idx > 0) try out.appendSlice(allocator, ", ");
            try emitZigChild(allocator, out, ch);
        }
        try out.appendSlice(allocator, "})");
        return;
    }

    if (elem.is_component) {
        // <Card permission="key" />: the component's output is shown only to users who have the permission
        const permission: ?jsx.JsxAttrValue = for (elem.attrs.items) |attr| {
            if (std.mem.eql(u8, attr.name, "permission")) break attr.value;
        } else null;
        if (permission) |pv| {
            try out.appendSlice(allocator, "lyn.node.gated(");
            switch (pv) {
                .string_lit => |s| {
                    try out.append(allocator, '"');
                    try appendZigEscaped(allocator, out, s);
                    try out.append(allocator, '"');
                },
                .expr => |e| try out.appendSlice(allocator, e),
                .bool_true => try out.appendSlice(allocator, "\"\""), // no key: never allowed
            }
            try out.appendSlice(allocator, ", ");
        }
        // Component invocation with props struct
        try out.appendSlice(allocator, elem.tag);
        try out.appendSlice(allocator, "(.{");
        var pcount: usize = 0;
        for (elem.attrs.items) |attr| {
            if (std.mem.eql(u8, attr.name, "permission") or std.mem.eql(u8, attr.name, "key")) continue;
            if (pcount > 0) try out.appendSlice(allocator, ", ");
            try out.append(allocator, '.');
            try out.appendSlice(allocator, attr.name);
            try out.appendSlice(allocator, " = ");
            switch (attr.value) {
                .string_lit => |s| {
                    try out.append(allocator, '"');
                    try appendZigEscaped(allocator, out, s);
                    try out.append(allocator, '"');
                },
                .expr => |e| try out.appendSlice(allocator, e),
                .bool_true => try out.appendSlice(allocator, "true"),
            }
            pcount += 1;
        }
        try out.appendSlice(allocator, "})");
        if (permission != null) try out.append(allocator, ')');
        return;
    }

    try out.appendSlice(allocator, "lyn.node.el(\"");
    try out.appendSlice(allocator, elem.tag);
    try out.appendSlice(allocator, "\", &.{");
    var acount: usize = 0;
    for (elem.attrs.items) |attr| {
        if (attr.isEventHandler() or std.mem.eql(u8, attr.name, "key")) continue;
        if (acount > 0) try out.appendSlice(allocator, ", ");
        switch (attr.value) {
            .string_lit => |s| {
                try out.appendSlice(allocator, "lyn.Attr.str(\"");
                try out.appendSlice(allocator, attr.name);
                try out.appendSlice(allocator, "\", \"");
                try appendZigEscaped(allocator, out, s);
                try out.appendSlice(allocator, "\")");
            },
            .expr => |e| {
                try out.appendSlice(allocator, "lyn.Attr.str(\"");
                try out.appendSlice(allocator, attr.name);
                try out.appendSlice(allocator, "\", ");
                try out.appendSlice(allocator, e);
                try out.appendSlice(allocator, ")");
            },
            .bool_true => {
                try out.appendSlice(allocator, "lyn.Attr.boolean(\"");
                try out.appendSlice(allocator, attr.name);
                try out.appendSlice(allocator, "\", true)");
            },
        }
        acount += 1;
    }
    try out.appendSlice(allocator, "}, &.{");
    for (elem.children.items, 0..) |ch, idx| {
        if (idx > 0) try out.appendSlice(allocator, ", ");
        try emitZigChild(allocator, out, ch);
    }
    try out.appendSlice(allocator, "})");
}

fn emitZigChild(allocator: std.mem.Allocator, out: *std.ArrayList(u8), child: jsx.JsxChild) !void {
    switch (child) {
        .text => |t| {
            try out.appendSlice(allocator, "lyn.node.text(\"");
            try appendZigEscaped(allocator, out, t);
            try out.appendSlice(allocator, "\")");
        },
        .expr => |e| {
            try out.appendSlice(allocator, "lyn.node.text(");
            try out.appendSlice(allocator, e);
            try out.appendSlice(allocator, ")");
        },
        .element => |el| try emitZigNode(allocator, out, el),
    }
}

fn emitIslandJs(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    fmeta: *const FunctionMeta,
    elem: *const jsx.JsxElement,
    local_non_components: *const std.StringHashMapUnmanaged(void),
) !void {
    try out.appendSlice(allocator, "__lyn.register(\"");
    try out.appendSlice(allocator, fmeta.name);
    try out.appendSlice(allocator, "\",{state:[");
    for (fmeta.states.items, 0..) |st, idx| {
        if (idx > 0) try out.append(allocator, ',');
        try out.append(allocator, '"');
        try out.appendSlice(allocator, st.name);
        try out.append(allocator, '"');
    }
    try out.appendSlice(allocator, "],handlers:{");
    var hcount: usize = 0;
    try emitHandlersJs(allocator, out, elem, local_non_components, &hcount);
    try out.appendSlice(allocator, "}});\n");
}

fn emitHandlersJs(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    elem: *const jsx.JsxElement,
    local_non_components: *const std.StringHashMapUnmanaged(void),
    hcount: *usize,
) !void {
    for (elem.attrs.items) |attr| {
        if (attr.isEventHandler() and attr.value == .expr) {
            if (hcount.* > 0) try out.append(allocator, ',');
            var hbuf: [32]u8 = undefined;
            const hid = std.fmt.bufPrint(&hbuf, "h{d}", .{hcount.*}) catch unreachable;
            try out.appendSlice(allocator, hid);
            try out.appendSlice(allocator, ":async function(e,s){");
            const lowered = try lowerZigExprToJs(allocator, attr.value.expr, local_non_components);
            defer allocator.free(lowered);
            try out.appendSlice(allocator, lowered);
            try out.append(allocator, '}');
            hcount.* += 1;
        }
    }
    for (elem.children.items) |ch| {
        if (ch == .element) {
            try emitHandlersJs(allocator, out, ch.element, local_non_components, hcount);
        }
    }
}

/// Translates Zig expressions inside browser event handlers into JavaScript,
/// automatically turning calls to server RPC functions into `await __lyn.rpc("fn", [...])`.
pub fn lowerZigExprToJs(
    allocator: std.mem.Allocator,
    expr: []const u8,
    server_fns: *const std.StringHashMapUnmanaged(void),
) ![]u8 {
    var body = std.mem.trim(u8, expr, " \t\r\n");
    // Strip arrow header `() =>` or `(e) =>`
    if (std.mem.indexOf(u8, body, "=>")) |arrow| {
        body = std.mem.trim(u8, body[arrow + 2 ..], " \t\r\n");
    }
    if (body.len >= 2 and body[0] == '{' and body[body.len - 1] == '}') {
        body = std.mem.trim(u8, body[1 .. body.len - 1], " \t\r\n");
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < body.len) {
        if (std.mem.startsWith(u8, body[i..], "@max(")) {
            try out.appendSlice(allocator, "__pe.zig.max(");
            i += 5;
            continue;
        }
        if (std.mem.startsWith(u8, body[i..], "@min(")) {
            try out.appendSlice(allocator, "__pe.zig.min(");
            i += 5;
            continue;
        }
        if (std.mem.startsWith(u8, body[i..], "isAllowed(") or std.mem.startsWith(u8, body[i..], "is_allowed(")) {
            const p = std.mem.indexOfScalarPos(u8, body, i, '(').?;
            try out.appendSlice(allocator, "__pe.zig.isAllowed(");
            i = p + 1;
            continue;
        }

        // Check if identifier matches a server RPC function call `fnName(args...)`
        if (std.ascii.isAlphabetic(body[i]) or body[i] == '_') {
            const id_start = i;
            var id_end = i + 1;
            while (id_end < body.len and (std.ascii.isAlphanumeric(body[id_end]) or body[id_end] == '_')) id_end += 1;
            const ident = body[id_start..id_end];
            if (id_end < body.len and body[id_end] == '(' and server_fns.contains(ident)) {
                const close_p = findClosingParen(body, id_end + 1);
                const raw_args = std.mem.trim(u8, body[id_end + 1 .. close_p], " \t\r\n");
                try out.appendSlice(allocator, "(await __lyn.rpc(\"");
                try out.appendSlice(allocator, ident);
                try out.appendSlice(allocator, "\",[");
                try out.appendSlice(allocator, raw_args);
                try out.appendSlice(allocator, "]))");
                i = if (close_p < body.len) close_p + 1 else body.len;
                continue;
            }
            try out.appendSlice(allocator, ident);
            i = id_end;
            continue;
        }

        try out.append(allocator, body[i]);
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn appendZigEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, c),
        }
    }
}

fn findMatchingBrace(source: []const u8, open_idx: usize) usize {
    var depth: usize = 0;
    var i = open_idx;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (c == '"' or c == '\'') {
            i += 1;
            while (i < source.len and source[i] != c) {
                if (source[i] == '\\' and i + 1 < source.len) {
                    i += 2;
                    continue;
                }
                i += 1;
            }
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            while (i < source.len and source[i] != '\n') i += 1;
            continue;
        }
        if (c == '{') depth += 1 else if (c == '}') {
            if (depth > 0) depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return source.len;
}

fn findClosingParen(source: []const u8, start: usize) usize {
    var depth: usize = 1;
    var i = start;
    while (i < source.len and depth > 0) : (i += 1) {
        if (source[i] == '(') depth += 1 else if (source[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return source.len;
}

fn matchCallPrefix(s: []const u8, pos: usize, needle: []const u8) bool {
    if (!std.mem.startsWith(u8, s[pos..], needle)) return false;
    if (pos > 0 and (std.ascii.isAlphanumeric(s[pos - 1]) or s[pos - 1] == '_')) return false;
    return true;
}

fn extractFirstStringArg(args: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, args, " \t\r\n");
    if (t.len < 2 or (t[0] != '"' and t[0] != '\'')) return null;
    const q = t[0];
    var i: usize = 1;
    while (i < t.len and t[i] != q) : (i += 1) {
        if (t[i] == '\\' and i + 1 < t.len) i += 1;
    }
    if (i >= t.len) return null;
    return t[1..i];
}

fn findAssignedVarName(body: []const u8, hook_pos: usize) ?[]const u8 {
    // Look backward on the same line for `var <name> = ` or `const <name> = `
    var line_start = hook_pos;
    while (line_start > 0 and body[line_start - 1] != '\n') line_start -= 1;
    const prefix = std.mem.trim(u8, body[line_start..hook_pos], " \t");
    const eq = std.mem.lastIndexOfScalar(u8, prefix, '=') orelse return null;
    const lhs = std.mem.trim(u8, prefix[0..eq], " \t");
    // Strip optional `: Type`
    const before_colon = if (std.mem.indexOfScalar(u8, lhs, ':')) |c| std.mem.trim(u8, lhs[0..c], " \t") else lhs;
    const last_space = std.mem.lastIndexOfAny(u8, before_colon, " \t");
    const name = if (last_space) |s| before_colon[s + 1 ..] else before_colon;
    return if (name.len > 0) name else null;
}

test "static component ships 0 bytes JS while interactive component compiles RPC, state, and permissions" {
    const allocator = std.testing.allocator;

    const static_src =
        \\const lyn = @import("lyn");
        \\pub fn Hero() lyn.Node {
        \\    return (<header><h1>Hello Lyn-Zig</h1></header>);
        \\}
    ;
    var static_res = try compileSource(allocator, static_src, "ui/Hero.lynz");
    defer static_res.deinit();
    try std.testing.expect(!static_res.hasErrors());
    try std.testing.expect(static_res.isStaticOnly());
    try std.testing.expect(std.mem.indexOf(u8, static_res.zig_code, "lyn.node.el(\"header\"") != null);

    const interactive_src =
        \\const lyn = @import("lyn");
        \\//lyn:service billing
        \\pub fn addToCart(sku: []const u8, qty: i64) !i64 {
        \\    _ = sku;
        \\    return qty;
        \\}
        \\//lyn:permission cart.manage label="Manage Cart" group="Shop"
        \\pub fn ProductCard(sku: []const u8) lyn.Node {
        \\    var qty = lyn.state(1);
        \\    var inCart = lyn.state(0);
        \\    return (
        \\        <article permission="cart.view">
        \\            <button onClick={() => qty = @max(1, qty - 1)}>-</button>
        \\            <button onClick={() => inCart = addToCart(sku, qty)}>Add</button>
        \\        </article>
        \\    );
        \\}
    ;
    var dyn_res = try compileSource(allocator, interactive_src, "ui/ProductCard.lynz");
    defer dyn_res.deinit();
    try std.testing.expect(!dyn_res.hasErrors());
    try std.testing.expect(!dyn_res.isStaticOnly());
    try std.testing.expect(dyn_res.features.server);
    try std.testing.expect(std.mem.indexOf(u8, dyn_res.js_code, "await __lyn.rpc(\"addToCart\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dyn_res.js_code, "__pe.zig.max(") != null);
    try std.testing.expectEqual(@as(usize, 2), dyn_res.permissions.items.len);
    try std.testing.expectEqual(@as(usize, 1), dyn_res.server_rpcs.items.len);
}

test "permission on a component tag is compiled into a check (H-13)" {
    const a = std.testing.allocator;
    var c = try compileSource(a, "pub fn Page() lyn.Node {\n    return (<main><Billing permission=\"billing.view\" plan=\"pro\" /></main>);\n}\n", "p.lynz");
    defer c.deinit();
    // It used to be dropped without a word, and the component shown to everyone
    try std.testing.expect(std.mem.indexOf(u8, c.zig_code, "lyn.node.gated(\"billing.view\", Billing(.{.plan = \"pro\"}))") != null);
}

test "guards that would be ignored are errors (H-13)" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "//lyn:auht admin\npub fn f() void {}\n", // misspelled
        "//lyn:auth admin\n\npub fn f() void {}\n", // a blank line in between
        "//lyn:auth admin\nconst x = 1;\npub fn f() void {}\n", // above something else
        "pub fn f() void {\n    //lyn:auth admin\n}\n", // inside the function
        "pub fn f() void {}\n//lyn:auth admin\n", // below it
        "// lyn:auth admin\npub fn f() void {}\n", // a space
        "//Lyn:auth admin\npub fn f() void {}\n",
        "//lyn:auth role=admin\npub fn f() void {}\n", // would only ask for a sign-in
        "//lyn:auth admin editor\npub fn f() void {}\n",
        "//lyn:auth admin\n//lyn:auth\npub fn f() void {}\n", // would drop the ability
        "//lyn:permission label=\"Delete\"\npub fn f() void {}\n",
        "//lyn:ratelimit 5/min\npub fn f() void {}\n", // would be 60 per minute
        "//lyn:ratelimit 0 60\npub fn f() void {}\n", // would be no limit
        "/// @auth admin\n\npub fn f() void {}\n",
        "//lyn:auth admin\nexport fn f() void {}\n", // not a function the compiler reads
        "//lyn:permission a.view\n//lyn:permission a.edit\npub fn f() void {}\n", // only the first would be checked
        "//lyn:permission a.view ability=admin\npub fn f() void {}\n", // the ability would not be checked
        "//lyn:permission a.view enforce=no\npub fn f() void {}\n",
        "//lyn:route GET /x auth=admin\npub fn f() void {}\n",
        "//lyn:ratelimit LOGIN_LIMIT 60\npub fn f() void {}\n", // a constant: would be the default limit
        "//lyn:ratelimit 5 60 burst=2\npub fn f() void {}\n",
        "//lyn:admin group=A abilty=a.run\npub fn f() void {}\n", // would be open to everyone in the console
    }) |source| {
        var c = try compileSource(a, source, "api.lynz");
        defer c.deinit();
        errdefer std.debug.print("no error for: {s}\n", .{source});
        try std.testing.expectEqual(@as(usize, 1), c.diagnostics.items.len);
        try std.testing.expectEqualStrings(directive_code, c.diagnostics.items[0].code);
        try std.testing.expectEqual(jsx.DiagnosticSeverity.err, c.diagnostics.items[0].severity);
    }
    for ([_][]const u8{
        "//lyn:route GET /x\n//lyn:auth admin redirect=/login\n//lyn:ratelimit 10 60 key=login\n//lyn:permission a.b label=\"A, b\" group=\"G\"\n/// @param x what\npub fn f() void {}\n",
        "//lyn:auth\npub fn f() void {}\n",
        "//lyn:permission a.view\n//lyn:permission a.edit label=\"Edit\" enforce=false\npub fn f() void {}\n",
        "pub fn P() lyn.Node {\n    return (<pre>\n//lyn:auth admin\n</pre>);\n}\n",
    }) |source| {
        var c = try compileSource(a, source, "api.lynz");
        defer c.deinit();
        try std.testing.expectEqual(@as(usize, 0), c.diagnostics.items.len);
    }
}
