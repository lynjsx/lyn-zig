//! The panels of the Admin Console: which functions of the app are panels, how each is shown and what its form asks for,
//! and calling them. The rules are lyn-php's (`docs/admin.md`).
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const App = @import("../http/app.zig").App;
const RouteEntry = @import("../http/router.zig").RouteEntry;
const rpc_mod = @import("../http/rpc.zig");
const auth_mod = @import("../auth/auth.zig");
const codegen = @import("../compiler/codegen.zig");
const compiler = @import("../compiler/compiler.zig");
const directives = @import("../compiler/directives.zig");
const project = @import("../compiler/project.zig");
const db_mod = @import("../db/db.zig");
const inspect = @import("../db/inspect.zig");
const trace = @import("../core/trace.zig");
const whence = @import("../core/whence.zig");
const pages = @import("../dev/pages.zig");
const people_mod = @import("../dev/people.zig");
const admin_mod = @import("admin.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Call = admin_mod.Call;
const AdminPanel = admin_mod.AdminPanel;

/// What a form's value is.
pub const Kind = enum { int, float, bool, string, array, mixed };

/// A parameter as the page gets it.
const ParamInfo = struct {
    name: []const u8,
    label: []const u8,
    valueType: Kind,
    input: []const u8,
    source: enum { query, path, body, file, arg },
    required: bool,
    nullable: bool,
    default: Value,
    placeholder: []const u8,
    help: []const u8,
    options: []const Option,
    min: ?[]const u8,
    max: ?[]const u8,
    step: ?[]const u8,
    rows: u32,
};

const Option = struct { value: []const u8, label: []const u8 };

pub const Item = struct {
    id: []const u8,
    kind: enum { endpoint, rpc, admin_rpc },
    group: []const u8,
    group_order: ?i32,
    type: directives.AdminPanelType,
    title: []const u8,
    description: []const u8,
    icon: []const u8,
    order: i32,
    /// What the page shows, and who else than an administrator needs it
    ability: ?[]const u8,
    /// Its own `ability=`; the function's guards say the rest themselves
    own_ability: ?[]const u8,
    method: []const u8,
    path: ?[]const u8,
    name: []const u8,
    placeholders: []const []const u8,
    params: []const ParamInfo,
    columns: []const []const u8,
    attributes: []const []const u8,
    source: []const u8,
    confirm: ?[]const u8,
    danger: bool,
    auto_load: bool,
    submit_label: []const u8,
    discovery: enum { attribute, registered, convention },
    calls: union(enum) {
        /// The app's route of `method` and `path`
        route,
        /// The server function of `name`
        function,
        /// A function that only the Console calls, with its guards
        own: rpc_mod.RpcEntry,
        registered: *const admin_mod.AdminItem,
    },
};

/// A function with `//lyn:admin` that no browser calls: the app's program has it for the Console.
pub const OwnFn = struct { symbol: []const u8, file: []const u8, handler: rpc_mod.RpcHandlerFn };

// --- Which functions are panels -------------------------------------------------------------------------------------------

/// The panels that the project's functions are. `a` keeps them, and `app` has the project's routes and server functions.
pub fn itemsOf(a: Allocator, app: *const App, scan: *const project.ProjectScan, own: []const OwnFn) ![]const Item {
    var out: std.ArrayList(Item) = .empty;
    for (scan.files.items, 0..) |*f, i| for (f.functions.items) |*x| {
        if (x.is_component) continue;
        const d = &x.directives;
        if (d.admin) |ad| if (ad.hidden) continue;
        const text = scan.sources_owned.items[i];
        const route: ?*const RouteEntry = for (app.routes.routes.items) |*r| {
            if (r.kind == .endpoint and std.mem.eql(u8, r.name, x.name) and std.mem.eql(u8, r.source_file, f.source_path)) break r;
        } else null;
        if (route) |r| {
            if (d.admin == null and !looksAdmin(f, x, r.pattern)) continue;
            try out.append(a, try item(a, f, x, text, r, .route));
            continue;
        }
        if (d.route != null or !x.is_pub) continue;
        const fnm = for (own) |o| {
            if (std.mem.eql(u8, o.symbol, x.name) and std.mem.eql(u8, o.file, f.source_path)) break o;
        } else {
            const e = app.rpc.get(x.name) orelse continue;
            if (d.admin == null and !looksAdmin(f, x, null)) continue;
            var it = try item(a, f, x, text, null, .function);
            it.attributes = try directives.written(a, &e);
            try out.append(a, it);
            continue;
        };
        var entry: rpc_mod.RpcEntry = .{ .name = x.name, .handler = fnm.handler, .admin_only = true };
        guards(&entry, d);
        var it = try item(a, f, x, text, null, .{ .own = entry });
        it.attributes = try directives.written(a, &entry);
        try out.append(a, it);
    };
    return out.items;
}

fn guards(e: *rpc_mod.RpcEntry, d: *const directives.FunctionDirectives) void {
    if (d.auth) |x| {
        e.auth_required = true;
        e.auth_ability = x.ability;
    }
    e.permission_key = d.requiredPermission();
    if (d.rate_limit) |x| {
        e.rate_limit_max = x.max;
        e.rate_limit_decay = x.decay_seconds;
    }
    e.middlewares = d.middlewares.items;
}

/// A function without `//lyn:admin` that is one of an admin area all the same.
fn looksAdmin(f: *const compiler.CompiledFile, x: *const compiler.FunctionMeta, path: ?[]const u8) bool {
    if (path) |p| for ([_][]const u8{ "/admin", "/api/admin" }) |start| if (std.ascii.eqlIgnoreCase(p, start)) return true;
    if (path) |p| if (std.ascii.findIgnoreCase(p, "/admin/") != null) return true;
    if (std.ascii.startsWithIgnoreCase(x.name, "admin_") or (std.mem.startsWith(u8, x.name, "admin") and x.name.len > 5 and std.ascii.isUpper(x.name[5]))) return true;
    if (std.ascii.findIgnoreCase(f.source_path, "/admin/") != null) return true;
    const ability = if (x.directives.auth) |g| g.ability orelse "" else "";
    return std.ascii.findIgnoreCase(ability, "admin") != null;
}

/// The tab of a function that doesn't name one: the first part of its path, or its folder.
fn groupOf(a: Allocator, f: *const compiler.CompiledFile, path: ?[]const u8) ![]const u8 {
    if (path) |p| {
        var it = std.mem.tokenizeScalar(u8, p, '/');
        while (it.next()) |part| {
            if (part[0] == '{' or part[0] == '[' or std.ascii.eqlIgnoreCase(part, "api") or std.ascii.eqlIgnoreCase(part, "admin")) continue;
            return humanize(a, part);
        }
        return "General";
    }
    const folder = std.fs.path.basename(std.fs.path.dirname(f.source_path) orelse "");
    for ([_][]const u8{ "", "ui", "api", "actions", "admin", "app", "src" }) |k| if (std.ascii.eqlIgnoreCase(folder, k)) return "General";
    return humanize(a, folder);
}

fn item(a: Allocator, f: *const compiler.CompiledFile, x: *const compiler.FunctionMeta, text: []const u8, route: ?*const RouteEntry, calls: @FieldType(Item, "calls")) !Item {
    const d = &x.directives;
    const said = d.admin;
    const path: ?[]const u8 = if (route) |r| try braced(a, r.pattern) else null;
    const placeholders = try placeholdersOf(a, path orelse "");
    const method = if (route) |r| r.method else "POST";
    const params = try paramsOf(a, x.params_raw, text, d.fields.items, placeholders, if (route != null) method else null);
    var upload = false;
    for (params) |p| upload = upload or std.mem.eql(u8, p.input, "file");
    const kind = (if (said) |s| s.panel_type else null) orelse
        // (`POST /users/import` says it as well as a name does)
        if (upload and path != null and has(path.?, &.{ "import", "csv", "bulk" })) .import_csv else directives.inferAdminType(x.name, method, upload, params.len > 0);
    const danger = if (said) |s| s.danger else directives.inferDanger(x.name, method);
    const title = if (said) |s| s.title orelse "" else "";
    const shown = if (title.len > 0) title else try humanize(a, x.name);
    const ability = (if (said) |s| s.ability else null) orelse if (d.auth) |g| g.ability else null;
    return .{
        .id = if (path) |p| try std.fmt.allocPrint(a, "endpoint:{s}:{s}", .{ method, p }) else try std.fmt.allocPrint(a, "{s}:{s}", .{ if (calls == .own) "admin_rpc" else "rpc", x.name }),
        .kind = switch (calls) {
            .route => .endpoint,
            .function => .rpc,
            else => .admin_rpc,
        },
        .group = if (said) |s| s.group else try groupOf(a, f, path),
        .group_order = if (said) |s| s.group_order else null,
        .type = kind,
        .title = shown,
        .description = (if (said) |s| s.description else null) orelse d.doc_summary orelse "",
        .icon = (if (said) |s| s.icon else null) orelse "",
        .order = if (said) |s| s.order else 100,
        .ability = ability,
        .own_ability = if (said) |s| s.ability else null,
        .method = method,
        .path = path,
        .name = x.name,
        .placeholders = placeholders,
        .params = params,
        .columns = try split(a, if (said) |s| s.columns orelse "" else ""),
        .attributes = if (route) |r| try directives.written(a, r) else &.{},
        .source = try std.fmt.allocPrint(a, "{s}:{d}", .{ f.source_path, x.line }),
        .confirm = if (said) |s| s.confirm else if (danger) try std.fmt.allocPrint(a, "Are you sure you want to run {s}?", .{shown}) else null,
        .danger = danger,
        // (what nobody called a panel runs by itself only when it can't change anything)
        .auto_load = (if (said) |s| s.auto_load else null) orelse (!danger and loadsItself(kind, params) and (said != null or route == null or std.ascii.eqlIgnoreCase(method, "GET"))),
        .submit_label = labelOf(kind, if (said) |s| s.submit_label orelse "" else ""),
        .discovery = if (said != null) .attribute else .convention,
        .calls = calls,
    };
}

fn has(text: []const u8, any_of: []const []const u8) bool {
    for (any_of) |x| if (std.ascii.findIgnoreCase(text, x) != null) return true;
    return false;
}

fn loadsItself(kind: directives.AdminPanelType, params: []const ParamInfo) bool {
    for (params) |p| if (p.required and p.default == .null) return false;
    return switch (kind) {
        .table, .stats, .chart, .log, .detail => true,
        else => false,
    };
}

fn labelOf(kind: directives.AdminPanelType, own: []const u8) []const u8 {
    if (std.mem.trim(u8, own, " ").len > 0) return std.mem.trim(u8, own, " ");
    return switch (kind) {
        .table, .log => "Load",
        .stats, .chart, .detail => "Fetch",
        .form => "Submit",
        .action => "Run Action",
        .import_csv => "Import CSV",
        .custom => "Execute",
    };
}

fn registered(a: Allocator, r: *const admin_mod.AdminItem) !Item {
    var params: std.ArrayList(ParamInfo) = .empty;
    for (r.params) |p| try params.append(a, try param(a, p.name, p.kind, false, p.optional, .arg, &.{}, p.field));
    // The page puts the text of the file there
    if (r.panel_type == .import_csv and params.items.len == 0) try params.append(a, try param(a, "csv", .string, false, false, .arg, &.{}, .{ .label = "CSV", .input = "textarea" }));
    return .{
        .id = try std.fmt.allocPrint(a, "registered:{s}", .{r.id}),
        .kind = .admin_rpc,
        .group = r.group,
        .group_order = r.group_order,
        .type = r.panel_type,
        .title = if (r.title.len > 0) r.title else try humanize(a, r.id),
        .description = r.description,
        .icon = r.icon,
        .order = r.order,
        .ability = r.ability,
        .own_ability = r.ability,
        .method = "POST",
        .path = null,
        .name = if (r.fn_name.len > 0) r.fn_name else r.id,
        .placeholders = &.{},
        .params = params.items,
        .columns = if (r.columns.len > 0) r.columns else try split(a, r.columns_csv orelse ""),
        .attributes = &.{},
        .source = r.source,
        .confirm = r.confirm,
        .danger = r.danger,
        .auto_load = r.auto_load orelse loadsItself(r.panel_type, params.items),
        .submit_label = labelOf(r.panel_type, r.submit_label),
        .discovery = .registered,
        .calls = .{ .registered = r },
    };
}

/// `a, b,c` as a list.
fn split(a: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |one| {
        const t = std.mem.trim(u8, one, " \t");
        if (t.len > 0) try out.append(a, t);
    }
    return out.items;
}

/// `/users/[id]` as `/users/{id}`, which is how the page fills them in.
fn braced(a: Allocator, pattern: []const u8) ![]const u8 {
    const out = try a.dupe(u8, pattern);
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, out, i, '[')) |from| {
        const to = std.mem.indexOfScalarPos(u8, out, from, ']') orelse break;
        out[from] = '{';
        out[to] = '}';
        i = to;
    }
    return out;
}

fn placeholdersOf(a: Allocator, path: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '{')) |from| {
        const to = std.mem.indexOfScalarPos(u8, path, from, '}') orelse break;
        try out.append(a, path[from + 1 .. to]);
        i = to;
    }
    return out.items;
}

// --- What a form asks for -------------------------------------------------------------------------------------------------

fn paramsOf(a: Allocator, raw: []const u8, text: []const u8, fields: []const directives.FieldDirective, placeholders: []const []const u8, method: ?[]const u8) ![]const ParamInfo {
    var out: std.ArrayList(ParamInfo) = .empty;
    for (try codegen.parseParams(a, raw)) |p| {
        var t = std.mem.trim(u8, p.type_src, " \t\r\n");
        // (these two the framework gives)
        if (std.mem.endsWith(u8, t, "Allocator") or std.mem.endsWith(u8, t, "Request")) continue;
        const optional = std.mem.startsWith(u8, t, "?");
        if (optional) t = std.mem.trim(u8, t[1..], " ");
        const upload = std.mem.endsWith(u8, t, "UploadedFile");
        const values = try enumValues(a, text, t);
        const in_path = for (placeholders) |ph| {
            if (std.mem.eql(u8, ph, p.name)) break true;
        } else false;
        const source: @FieldType(ParamInfo, "source") = if (method) |m| blk: {
            if (in_path) break :blk .path;
            if (upload) break :blk .file;
            break :blk if (std.ascii.eqlIgnoreCase(m, "GET") or std.ascii.eqlIgnoreCase(m, "DELETE")) .query else .body;
        } else .arg;
        const said = for (fields) |f| {
            if (std.mem.eql(u8, f.param, p.name)) break f;
        } else directives.FieldDirective{};
        try out.append(a, try param(a, p.name, if (values.len > 0) .string else kindOf(t), upload, optional, source, values, said));
    }
    return out.items;
}

/// What a value of this Zig type is in JSON.
fn kindOf(t: []const u8) Kind {
    if (std.mem.eql(u8, t, "bool")) return .bool;
    if (std.mem.eql(u8, t, "usize") or std.mem.eql(u8, t, "isize")) return .int;
    if (t.len > 1 and std.mem.indexOfScalar(u8, "iuf", t[0]) != null) {
        for (t[1..]) |c| {
            if (!std.ascii.isDigit(c)) break;
        } else return if (t[0] == 'f') .float else .int;
    }
    if (std.mem.eql(u8, t, "[]const u8") or std.mem.endsWith(u8, t, "UploadedFile")) return .string;
    // A list, or a struct of the app: the form takes JSON
    return if (std.mem.startsWith(u8, t, "[")) .array else .mixed;
}

/// The names of an enum of the same file, which are what a form can choose from.
fn enumValues(a: Allocator, text: []const u8, name: []const u8) ![]const []const u8 {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return &.{};
    const head = try std.fmt.allocPrint(a, "const {s} = enum", .{name});
    const at = std.mem.indexOf(u8, text, head) orelse return &.{};
    const from = (std.mem.indexOfScalarPos(u8, text, at, '{') orelse return &.{}) + 1;
    const to = std.mem.indexOfScalarPos(u8, text, from, '}') orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text[from..to], '\n');
    while (lines.next()) |line| {
        const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
        var it = std.mem.splitScalar(u8, code, ',');
        while (it.next()) |one| {
            const v = std.mem.trim(u8, one[0 .. std.mem.indexOfScalar(u8, one, '=') orelse one.len], " \t\r");
            if (v.len == 0) continue;
            // (its functions come after its names)
            if (std.mem.indexOfAny(u8, v, " (:;") != null) return out.items;
            try out.append(a, if (std.mem.startsWith(u8, v, "@\"")) std.mem.trim(u8, v[1..], "\"") else v);
        }
    }
    return out.items;
}

fn param(a: Allocator, name: []const u8, kind: Kind, upload: bool, optional: bool, source: @FieldType(ParamInfo, "source"), values: []const []const u8, said: directives.FieldDirective) !ParamInfo {
    var options: std.ArrayList(Option) = .empty;
    for (values) |v| try options.append(a, .{ .value = v, .label = try humanize(a, v) });
    if (said.options) |text| {
        options.clearRetainingCapacity();
        for (try split(a, text)) |one| {
            const colon = std.mem.indexOfScalar(u8, one, ':');
            const value = std.mem.trim(u8, one[0 .. colon orelse one.len], " ");
            const label = if (colon) |i| std.mem.trim(u8, one[i + 1 ..], " ") else value;
            try options.append(a, .{ .value = value, .label = if (label.len > 0) label else value });
        }
    }
    return .{
        .name = name,
        .label = said.label orelse try humanize(a, name),
        .valueType = kind,
        .input = said.input orelse if (options.items.len > 0) "select" else if (upload) "file" else inputOf(name, kind),
        .source = source,
        .required = said.required orelse !optional,
        .nullable = optional,
        .default = if (said.default) |d| defaultOf(kind, d) else .null,
        .placeholder = said.placeholder orelse "",
        .help = said.help orelse "",
        .options = options.items,
        .min = said.min,
        .max = said.max,
        .step = said.step orelse switch (kind) {
            .int => "1",
            .float => "any",
            else => null,
        },
        .rows = said.rows orelse 3,
    };
}

fn defaultOf(kind: Kind, text: []const u8) Value {
    return switch (kind) {
        .int => if (std.fmt.parseInt(i64, text, 10)) |n| .{ .integer = n } else |_| .{ .string = text },
        .float => if (std.fmt.parseFloat(f64, text)) |n| (if (std.math.isFinite(n)) .{ .float = n } else .null) else |_| .{ .string = text },
        .bool => .{ .bool = std.ascii.eqlIgnoreCase(text, "true") },
        else => .{ .string = text },
    };
}

/// The form's control for a parameter of this name and type.
fn inputOf(name: []const u8, kind: Kind) []const u8 {
    switch (kind) {
        .bool => return "checkbox",
        .int, .float => return "number",
        .array, .mixed => return "json",
        .string => {},
    }
    var buf: [128]u8 = undefined;
    const low = std.ascii.lowerString(&buf, name[0..@min(name.len, buf.len)]);
    if (has(low, &.{ "password", "passwd", "secret", "token" })) return "password";
    if (has(low, &.{"email"})) return "email";
    // (`dueDate` as well as `due_date`)
    if (std.mem.eql(u8, low, "date") or std.mem.endsWith(u8, low, "_date") or std.mem.endsWith(u8, name, "Date")) return "date";
    if (std.mem.eql(u8, low, "url") or std.mem.endsWith(u8, low, "_url") or std.mem.endsWith(u8, name, "Url") or has(low, &.{ "website", "endpoint", "webhook" })) return "url";
    if (has(low, &.{ "body", "content", "description", "note", "bio", "message", "reason", "sql", "json", "payload", "markdown", "html" })) return "textarea";
    return "text";
}

/// `dueDate`, `due_date` and `due-date` as `Due Date`.
pub fn humanize(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| {
        if (std.mem.indexOfScalar(u8, "_-. ", c) != null) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(a, ' ');
            continue;
        }
        if (std.ascii.isUpper(c) and i > 0 and std.ascii.isLower(text[i - 1])) try out.append(a, ' ');
        const first = out.items.len == 0 or out.items[out.items.len - 1] == ' ';
        try out.append(a, if (first) std.ascii.toUpper(c) else c);
    }
    return std.mem.trim(u8, out.items, " ");
}

/// `R&D team` as `r-d-team`; `group` when nothing of a name can be in an address.
pub fn slugOf(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try out.append(a, std.ascii.toLower(c));
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '-') try out.append(a, '-');
    }
    const slug = std.mem.trim(u8, out.items, "-");
    return if (slug.len > 0) slug else "group";
}

// --- The schema -------------------------------------------------------------------------------------------------------------

const Counts = std.json.ArrayHashMap(usize);

const GroupOut = struct { name: []const u8, slug: []const u8, icon: []const u8, order: i32, description: []const u8, count: usize, types: Counts };

const ItemOut = struct {
    id: []const u8,
    kind: []const u8,
    group: []const u8,
    groupSlug: []const u8,
    groupOrder: ?i32,
    type: []const u8,
    title: []const u8,
    description: []const u8,
    icon: []const u8,
    order: i32,
    ability: ?[]const u8,
    method: []const u8,
    path: ?[]const u8,
    @"fn": []const u8,
    placeholders: []const []const u8,
    hasUpload: bool,
    columns: []const []const u8,
    attributes: []const []const u8,
    source: []const u8,
    confirm: ?[]const u8,
    danger: bool,
    autoLoad: bool,
    submitLabel: []const u8,
    discovery: []const u8,
    params: []const ParamInfo,
};

fn count(a: Allocator, counts: *Counts, name: []const u8) !void {
    const e = try counts.map.getOrPut(a, name);
    e.value_ptr.* = if (e.found_existing) e.value_ptr.* + 1 else 1;
}

/// The panels of the app's functions and of its code, in the order of the page.
fn itemsFor(c: *const Call, all: bool) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    for (c.p.project_items) |it| {
        if (it.discovery == .convention and !c.p.opts.auto_discover) continue;
        if (all or mayUse(c, &it)) try out.append(c.a, it);
    }
    for (c.p.items.items) |*r| {
        const it = try registered(c.a, r);
        if (all or mayUse(c, &it)) try out.append(c.a, it);
    }
    std.mem.sort(Item, out.items, {}, struct {
        fn f(_: void, a: Item, b: Item) bool {
            if (a.order != b.order) return a.order < b.order;
            const by_title = std.ascii.orderIgnoreCase(a.title, b.title);
            return if (by_title == .eq) std.mem.lessThan(u8, a.id, b.id) else by_title == .lt;
        }
    }.f);
    return out.items;
}

fn groupsOf(c: *const Call, items: []const Item) ![]GroupOut {
    var out: std.ArrayList(GroupOut) = .empty;
    for (items) |it| {
        const meta: ?admin_mod.AdminGroupMeta = for (c.p.groups.items) |g| {
            if (std.ascii.eqlIgnoreCase(g.name, it.group)) break g;
        } else null;
        const g = for (out.items) |*g| {
            if (std.ascii.eqlIgnoreCase(g.name, it.group)) break g;
        } else blk: {
            const name = if (meta) |m| m.name else it.group;
            try out.append(c.a, .{
                .name = name,
                .slug = try slugOf(c.a, name),
                .icon = if (meta) |m| m.icon else "",
                .order = if (meta) |m| m.order else it.group_order orelse it.order,
                .description = if (meta) |m| m.description else "",
                .count = 0,
                .types = .{},
            });
            break :blk &out.items[out.items.len - 1];
        };
        if (meta == null) if (it.group_order) |n| {
            g.order = @min(g.order, n);
        };
        g.count += 1;
        try count(c.a, &g.types, it.type.toString());
    }
    std.mem.sort(GroupOut, out.items, {}, struct {
        fn f(_: void, a: GroupOut, b: GroupOut) bool {
            return if (a.order == b.order) std.ascii.lessThanIgnoreCase(a.name, b.name) else a.order < b.order;
        }
    }.f);
    // Two groups never share a tab, and none takes the place of the page's own
    for (out.items, 0..) |*g, i| {
        const base = g.slug;
        var n: usize = 2;
        while (isTaken(g.slug, out.items[0..i])) : (n += 1) g.slug = try std.fmt.allocPrint(c.a, "{s}-{d}", .{ base, n });
    }
    return out.items;
}

fn isTaken(slug: []const u8, before: []const GroupOut) bool {
    for ([_][]const u8{ "overview", "rbac", "docs" }) |own| if (std.mem.eql(u8, slug, own)) return true;
    for (before) |g| if (std.mem.eql(u8, slug, g.slug)) return true;
    return false;
}

/// Whether who asks may use a panel: its own ability, and in a Console for users the function's guards too, which would
/// refuse them anyway.
fn mayUse(c: *const Call, it: *const Item) bool {
    const user = c.user();
    if (it.own_ability) |ab| {
        // Fails closed (H-13): with nobody to ask about, only the developer at this computer
        const local = user == null and c.p.devModeActive();
        if (!local and !c.p.can(user, ab)) return false;
    }
    if (c.access != .user) return true;
    const app = c.p.app;
    const none: rpc_mod.RpcEntry = .{ .name = it.name, .handler = undefined };
    switch (it.calls) {
        .route => {
            const x = app orelse return true;
            const r = routeOf(x, it) orelse return false;
            return x.rpc.guardAllows(c.req, .{ .name = r.name, .handler = undefined, .auth_required = r.auth_required, .auth_ability = r.auth_ability, .permission_key = r.permission_key });
        },
        .function => {
            const x = app orelse return true;
            return x.rpc.guardAllows(c.req, x.rpc.get(it.name) orelse return false);
        },
        .own => |e| return (app orelse return true).rpc.guardAllows(c.req, e),
        .registered => |r| {
            const reg = c.p.rpc orelse return true;
            return reg.guardAllows(c.req, reg.get(r.fn_name) orelse none);
        },
    }
}

fn routeOf(app: *const App, it: *const Item) ?*const RouteEntry {
    for (app.routes.routes.items) |*r| {
        if (r.kind == .endpoint and std.mem.eql(u8, r.name, it.name) and std.mem.eql(u8, r.method, it.method) and std.mem.startsWith(u8, it.source, r.source_file)) return r;
    }
    return null;
}

pub fn answer(c: *Call) anyerror!Response {
    try c.methods("GET");
    const p = c.p;
    const items = try itemsFor(c, false);
    const groups = try groupsOf(c, items);
    const out = try c.a.alloc(ItemOut, items.len);
    var by_type: Counts = .{};
    var kinds = [_]usize{ 0, 0, 0 };
    for (items, out) |it, *o| {
        try count(c.a, &by_type, it.type.toString());
        kinds[@backingInt(it.kind)] += 1;
        var upload = false;
        for (it.params) |x| upload = upload or std.mem.eql(u8, x.input, "file");
        o.* = .{
            .id = it.id,
            .kind = @tagName(it.kind),
            .group = it.group,
            .groupSlug = for (groups) |g| {
                if (std.ascii.eqlIgnoreCase(g.name, it.group)) break g.slug;
            } else "",
            .groupOrder = it.group_order,
            .type = it.type.toString(),
            .title = it.title,
            .description = it.description,
            .icon = it.icon,
            .order = it.order,
            .ability = it.ability,
            .method = it.method,
            .path = it.path,
            .@"fn" = it.name,
            .placeholders = it.placeholders,
            .hasUpload = upload,
            .columns = it.columns,
            .attributes = it.attributes,
            .source = it.source,
            .confirm = it.confirm,
            .danger = it.danger,
            .autoLoad = it.auto_load,
            .submitLabel = it.submit_label,
            .discovery = @tagName(it.discovery),
            .params = it.params,
        };
    }
    const who: Value = if (c.session) |s| try people_mod.toJson(c.a, s.account()) else if (c.req.user_id) |id| try people_mod.toJson(c.a, try p.people.find(c.a, id) orelse .{ .id = id }) else .null;
    var summary: struct { permissions: usize = 0, roles: usize = 0, groups: usize = 0 } = .{};
    if (p.permissions) |x| {
        x.lock();
        defer x.unlock();
        summary = .{ .permissions = x.defs.count(), .roles = x.roles.count(), .groups = x.groups.count() };
    }
    return c.ok(.{
        .ok = true,
        .title = p.opts.title,
        .prefix = p.opts.prefix,
        .rpcPath = "/_lyn/rpc",
        .studioUrl = if (p.opts.production) null else p.opts.studio_url,
        .mode = if (p.isConfiguredForProduction()) "guarded" else "dev-loopback",
        .loggedIn = who != .null,
        .loginAvailable = p.canSignIn(),
        .user = who,
        .framework = pages.Framework{ .fileExt = if (p.scan) |s| try std.fmt.allocPrint(c.a, ".{s}", .{s.config.extension}) else (pages.Framework{}).fileExt },
        .features = pages.admin_features,
        .text = pages.AdminText{},
        .rbacSummary = summary,
        .counts = .{ .total = items.len, .groups = groups.len, .endpoints = kinds[0], .rpcs = kinds[1], .adminRpcs = kinds[2], .byType = by_type },
        .groups = groups,
        .items = out,
    });
}

// --- Calling one ------------------------------------------------------------------------------------------------------------

pub fn invoke(c: *Call) anyerror!Response {
    try c.methods("POST");
    const body = try c.body();
    const id = try body.text("id");
    if (id.len == 0) return c.no(400, "Specify an admin item id", .{});
    const args = try body.object("args");
    const it = for (try itemsFor(c, true)) |*x| {
        if (std.mem.eql(u8, x.id, id)) break x;
    } else return c.no(404, "Unknown admin action '{s}'", .{id});
    if (!mayUse(c, it)) return c.no(403, "Forbidden", .{});

    var missing: Missing = .{};
    for (it.params) |p| if (p.required and p.default == .null) {
        const v = args.get(p.name) orelse Value.null;
        if (v == .null) try missing.map.put(c.a, p.name, &.{"This field is required"});
    };
    var it_args = args.iterator();
    while (it_args.next()) |e| for (it.params) |p| {
        if (std.mem.eql(u8, p.name, e.key_ptr.*)) break;
    } else try missing.map.put(c.a, e.key_ptr.*, &.{"There is no such field"});
    if (missing.map.count() > 0) return Response.jsonValue(c.req.allocator, 422, .{ .ok = false, .status = 422, .@"error" = "Some fields are missing or not known", .errors = missing, .durationMs = 0 });

    // An account of the app that signed in to the Console: the function runs for them
    const before = c.req.user_id;
    if (before == null) c.req.user_id = c.user();
    defer if (before == null) {
        c.req.user_id = null;
    };
    const start = trace.microseconds();
    var res = run(c, it, args) catch |err| {
        if (err == error.OutOfMemory or err == error.Refused) return err;
        const status: u16 = if (err == error.InvalidArguments) 422 else 500;
        const at = if (c.p.opts.production) "" else whence.note(c.a, @errorReturnTrace());
        if (!@import("builtin").is_test) std.log.err("admin: {s} failed: {f}{s}", .{ it.id, db_mod.named(err), at });
        const message = if (err == error.InvalidArguments) "Invalid arguments" else if (!c.p.showsErrorsTo(c.req)) "Internal Server Error" else try c.shown(try std.mem.concat(c.a, u8, &.{ db_mod.explain(err), at }));
        return Response.jsonValue(c.req.allocator, status, .{ .ok = false, .status = status, .@"error" = message, .durationMs = msSince(start) });
    };
    defer res.deinit();
    return result(c, it, &res, msSince(start));
}

const Missing = std.json.ArrayHashMap([]const []const u8);

fn msSince(start: u64) f64 {
    return @round(@as(f64, @floatFromInt(trace.microseconds() -| start)) / 10) / 100;
}

fn run(c: *Call, it: *const Item, args: std.json.ObjectMap) !Response {
    const p = c.p;
    switch (it.calls) {
        .registered => |r| {
            p.handler_mu.lock();
            defer p.handler_mu.unlock();
            const json = try r.handler(r.ctx, c.req.allocator, c.req, .{ .object = args });
            defer c.req.allocator.free(json);
            return Response.jsonRaw(c.req.allocator, 200, json);
        },
        .own => |e| {
            const app = p.app orelse return error.NoApp;
            return app.rpc.invokeEntry(e, c.req, try inOrder(c, it, args), app.currentEpochSec());
        },
        .function => {
            const app = p.app orelse return error.NoApp;
            return app.rpc.invokeByName(it.name, c.req, try inOrder(c, it, args), app.currentEpochSec());
        },
        .route => return callEndpoint(c, it, args),
    }
}

fn inOrder(c: *const Call, it: *const Item, args: std.json.ObjectMap) !Value {
    var list = std.json.Array.init(c.a);
    for (it.params) |x| {
        const v = args.get(x.name) orelse Value.null;
        try list.append(if (v == .null) x.default else v);
    }
    return .{ .array = list };
}

/// A request of the visitor's to an endpoint of the app, as the page itself would make it.
fn callEndpoint(c: *Call, it: *const Item, args: std.json.ObjectMap) !Response {
    const app = c.p.app orelse return error.NoApp;
    const a = c.a;
    var target: std.Io.Writer.Allocating = .init(a);
    const w = &target.writer;
    var rest = it.path.?;
    while (std.mem.indexOfScalar(u8, rest, '{')) |from| {
        const to = std.mem.indexOfScalarPos(u8, rest, from, '}') orelse break;
        const name = rest[from + 1 .. to];
        const value = try asText(a, args.get(name) orelse .null);
        if (value.len == 0 or std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return c.no(422, "\"{s}\" is part of the address: it can't be empty", .{name});
        try w.writeAll(rest[0..from]);
        try auth_mod.percentEncode(w, value);
        rest = rest[to + 1 ..];
    }
    try w.writeAll(rest);
    var fields: std.json.ObjectMap = .empty;
    var first = true;
    for (it.params) |x| {
        const v = args.get(x.name) orelse x.default;
        switch (x.source) {
            .path, .arg => {},
            .file => return c.no(422, "{s} takes a file: send the form to {s} {s} itself", .{ it.title, it.method, it.path.? }),
            .body => if (v != .null) try fields.put(a, x.name, v),
            .query => if (v != .null) {
                try w.writeByte(if (first) '?' else '&');
                first = false;
                try auth_mod.percentEncode(w, x.name);
                try w.writeByte('=');
                try auth_mod.percentEncode(w, try asText(a, v));
            },
        }
    }
    var req = try Request.init(c.req.allocator, it.method, target.written());
    defer req.deinit();
    for (c.req.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type") or std.ascii.eqlIgnoreCase(h.name, "content-length") or std.ascii.eqlIgnoreCase(h.name, "x-lyn-admin")) continue;
        try req.addHeader(h.name, h.value);
    }
    if (!req.isSafeMethod()) {
        try req.addHeader("Content-Type", "application/json");
        req.body = try rpc_mod.encodeValue(a, Value{ .object = fields });
    }
    inline for (.{ "remote_ip", "peer_ip", "is_https", "user_id", "user_email", "user_role", "session_id", "impersonated_by", "acting_as" }) |f| @field(req, f) = @field(c.req, f);
    var res = try app.callRoute(&req);
    errdefer res.deinit();
    for (req.out_cookies.items) |x| try res.addHeader("Set-Cookie", x);
    return res;
}

fn asText(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .null => "",
        .string, .number_string => |s| s,
        else => rpc_mod.encodeValue(a, v),
    };
}

/// What the function answered, as the page reads it.
fn result(c: *const Call, it: *const Item, res: *const Response, ms: f64) !Response {
    // (one that is nested deeper can't be a part of the answer: it is shown as a text)
    const parsed: ?Value = if (try rpc_mod.isSendable(c.a, res.body, 200)) std.json.parseFromSliceLeaky(Value, c.a, res.body, .{}) catch null else null;
    const good = res.status < 400;
    var out = blk: {
        if (good) {
            var value: Value = if (parsed) |v| v else if (res.body.len == 0) .null else .{ .string = res.body };
            // (a server function's answer is {"ok":true,"result":...})
            if ((it.calls == .function or it.calls == .own) and value == .object) value = value.object.get("result") orelse value;
            break :blk try c.ok(.{ .ok = true, .status = res.status, .result = try inspect.exact(c.a, value), .durationMs = ms });
        }
        const o: std.json.ObjectMap = if (parsed != null and parsed.? == .object) parsed.?.object else .empty;
        const message = try c.shown(if (o.get("error")) |e| (if (e == .string) e.string else Response.statusPhrase(res.status)) else Response.statusPhrase(res.status));
        var errors: Missing = .{};
        if (o.get("errors")) |e| if (e == .object) for (e.object.keys(), e.object.values()) |k, v| {
            var list: std.ArrayList([]const u8) = .empty;
            const some: []const Value = if (v == .array) v.array.items else &.{v};
            for (some) |one| try list.append(c.a, try asText(c.a, one));
            try errors.map.put(c.a, k, list.items);
        };
        break :blk if (errors.map.count() > 0)
            try Response.jsonValue(c.req.allocator, res.status, .{ .ok = false, .status = res.status, .@"error" = message, .errors = errors, .durationMs = ms })
        else
            try Response.jsonValue(c.req.allocator, res.status, .{ .ok = false, .status = res.status, .@"error" = message, .durationMs = ms });
    };
    errdefer out.deinit();
    for (res.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "set-cookie") or std.ascii.eqlIgnoreCase(h.name, "retry-after")) try out.addHeader(h.name, h.value);
    }
    return out;
}
