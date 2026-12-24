//! Parser for Lyn-Zig doc-comment directives attached to `pub fn` declarations.
//! Supports both `//lyn:...` and `/// @...` syntax:
//!   - `//lyn:route [METHOD] /path/{param}`
//!   - `//lyn:auth [ability] [redirect=/login]`
//!   - `//lyn:permission <key> [label="..."] [group="..."] [description="..."] [enforce=false]`
//!   - `//lyn:admin group=<Tab> type=<stats|table|chart|log|detail|form|import|action|custom> ...`
//!   - `//lyn:ratelimit <max> <decay> [key=name]`
//!   - `//lyn:middleware Name1,Name2`
//!   - `//lyn:service <name>`
const std = @import("std");

pub const AdminPanelType = enum {
    stats,
    table,
    chart,
    log,
    detail,
    form,
    import_csv,
    action,
    custom,

    pub fn toString(self: AdminPanelType) []const u8 {
        return switch (self) {
            .stats => "stats",
            .table => "table",
            .chart => "chart",
            .log => "log",
            .detail => "detail",
            .form => "form",
            .import_csv => "import",
            .action => "action",
            .custom => "custom",
        };
    }

    pub fn fromString(s: []const u8) AdminPanelType {
        if (std.ascii.eqlIgnoreCase(s, "stats")) return .stats;
        if (std.ascii.eqlIgnoreCase(s, "table")) return .table;
        if (std.ascii.eqlIgnoreCase(s, "chart")) return .chart;
        if (std.ascii.eqlIgnoreCase(s, "log")) return .log;
        if (std.ascii.eqlIgnoreCase(s, "detail")) return .detail;
        if (std.ascii.eqlIgnoreCase(s, "form")) return .form;
        if (std.ascii.eqlIgnoreCase(s, "import")) return .import_csv;
        if (std.ascii.eqlIgnoreCase(s, "action")) return .action;
        if (std.ascii.eqlIgnoreCase(s, "custom")) return .custom;
        return .table;
    }
};

pub const RouteDirective = struct {
    method: []const u8 = "GET",
    path: []const u8 = "/",
};

pub const AuthDirective = struct {
    ability: ?[]const u8 = null,
    redirect: ?[]const u8 = null,
};

pub const PermissionDirective = struct {
    key: []const u8,
    label: ?[]const u8 = null,
    group: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// `enforce=false` only lists the key in the Admin Console; the function or page stays open.
    enforce: bool = true,
};

pub const AdminDirective = struct {
    group: []const u8 = "General",
    /// The place of the group's tab
    group_order: ?i32 = null,
    panel_type: ?AdminPanelType = null,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    order: i32 = 100,
    columns: ?[]const u8 = null,
    confirm: ?[]const u8 = null,
    danger: bool = false,
    hidden: bool = false,
    ability: ?[]const u8 = null,
    submit_label: ?[]const u8 = null,
    auto_load: ?bool = null,
};

/// `//lyn:field <parameter> ...`: how the Admin Console's form asks for a parameter of the function.
pub const FieldDirective = struct {
    param: []const u8 = "",
    /// text, number, checkbox, select, textarea, json, email, password, date, datetime-local, url, tel, color or file
    input: ?[]const u8 = null,
    label: ?[]const u8 = null,
    /// `admin, member`, or `admin: Administrator, member: Member`
    options: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    help: ?[]const u8 = null,
    default: ?[]const u8 = null,
    required: ?bool = null,
    min: ?[]const u8 = null,
    max: ?[]const u8 = null,
    step: ?[]const u8 = null,
    rows: ?u32 = null,
};

pub const field_inputs = [_][]const u8{ "text", "number", "checkbox", "select", "textarea", "json", "email", "password", "date", "datetime-local", "url", "tel", "color", "file" };

pub const RateLimitDirective = struct {
    max: u32 = 60,
    decay_seconds: u32 = 60,
    key: ?[]const u8 = null,
};

pub const FunctionDirectives = struct {
    route: ?RouteDirective = null,
    auth: ?AuthDirective = null,
    permissions: std.ArrayList(PermissionDirective) = .empty,
    admin: ?AdminDirective = null,
    fields: std.ArrayList(FieldDirective) = .empty,
    rate_limit: ?RateLimitDirective = null,
    middlewares: std.ArrayList([]const u8) = .empty,
    service: ?[]const u8 = null,
    doc_summary: ?[]const u8 = null,
    /// The values that aren't written as they are (`"Tea \"to go\""`); the others are slices of the comments
    texts: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *FunctionDirectives, allocator: std.mem.Allocator) void {
        self.permissions.deinit(allocator);
        self.fields.deinit(allocator);
        self.middlewares.deinit(allocator);
        for (self.texts.items) |t| allocator.free(t);
        self.texts.deinit(allocator);
    }

    /// The permission a visitor needs for this page or function.
    pub fn requiredPermission(self: *const FunctionDirectives) ?[]const u8 {
        for (self.permissions.items) |p| if (p.enforce) return p.key;
        return null;
    }
};

/// Parses consecutive comment lines immediately preceding a `pub fn` declaration.
pub fn parseCommentBlock(allocator: std.mem.Allocator, comment_lines: []const []const u8) !FunctionDirectives {
    var result: FunctionDirectives = .{};
    errdefer result.deinit(allocator);

    for (comment_lines) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "//lyn:")) {
            try parseDirectiveLine(allocator, &result, std.mem.trim(u8, line[6..], " \t"));
        } else if (std.mem.startsWith(u8, line, "///")) {
            const inner = std.mem.trim(u8, line[3..], " \t");
            if (std.mem.startsWith(u8, inner, "@")) {
                try parseDirectiveLine(allocator, &result, std.mem.trim(u8, inner[1..], " \t"));
            } else if (inner.len > 0 and result.doc_summary == null) {
                result.doc_summary = inner;
            }
        }
    }

    return result;
}

/// A comment line that is, or looks like it was meant to be, a directive.
pub const LooseDirective = struct { kind: []const u8, args: []const u8, exact: bool };

pub fn looksLikeDirective(raw_line: []const u8) ?LooseDirective {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (!std.mem.startsWith(u8, line, "//")) return null;
    if (std.mem.startsWith(u8, line, "//lyn:")) return split(line[6..], true);
    const inner = std.mem.trimStart(u8, line, "/! \t");
    if (std.mem.startsWith(u8, line, "///") and std.mem.startsWith(u8, inner, "@")) {
        const d = split(inner[1..], true);
        if (isKnownKind(d.kind)) return d; // `/// @param` is documentation
    }
    // `// lyn:auth`, `//Lyn:auth`, `/// lyn:auth`: not read as directives
    if (inner.len > 4 and std.ascii.eqlIgnoreCase(inner[0..4], "lyn:")) {
        const d = split(inner[4..], false);
        return if (isKnownKind(d.kind)) d else null;
    }
    // `//lyn-auth`, `//lyn auth admin`, `// @lyn:auth`, `//@auth`: when the rest is what the directive takes. A sentence
    // about Lyn Admin or `@admin` isn't meant to be one
    const at = std.mem.startsWith(u8, inner, "@");
    var rest = inner[@intFromBool(at)..];
    if (rest.len > 4 and std.ascii.eqlIgnoreCase(rest[0..3], "lyn") and std.mem.indexOfScalar(u8, " \t:-_./@", rest[3]) != null) {
        rest = std.mem.trimStart(u8, rest[3..], " \t:-_./@");
    } else if (!at) return null;
    const d = split(rest, true);
    return if (isKnownKind(d.kind) and directiveProblem(d) == null) .{ .kind = d.kind, .args = d.args, .exact = false } else null;
}

fn split(rest_raw: []const u8, exact: bool) LooseDirective {
    const rest = std.mem.trim(u8, rest_raw, " \t");
    const sp = std.mem.indexOfAny(u8, rest, " \t(") orelse rest.len;
    return .{ .kind = rest[0..sp], .args = std.mem.trim(u8, rest[sp..], " \t()"), .exact = exact };
}

fn isKnownKind(kind: []const u8) bool {
    for ([_][]const u8{ "route", "auth", "permission", "admin", "field", "ratelimit", "middleware", "service" }) |k| {
        if (std.ascii.eqlIgnoreCase(k, kind)) return true;
    }
    return false;
}

/// Why a directive would not do what it says (H-13), or null. A guard that is silently weaker than written leaves the
/// page or function open.
pub fn directiveProblem(d: LooseDirective) ?[]const u8 {
    if (!d.exact) return "this is not read as a directive: write it as //lyn:name, without spaces and in lower case";
    if (!isKnownKind(d.kind)) return "unknown directive (known: route, auth, permission, admin, field, ratelimit, middleware, service)";
    if (std.ascii.eqlIgnoreCase(d.kind, "auth")) {
        var abilities: usize = 0;
        var it = TokenKvIter.init(d.args);
        while (it.next()) |tok| {
            if (tok.val.len == 0) return "//lyn:auth has an empty value";
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "ability")) {
                    abilities += 1;
                } else if (!std.ascii.eqlIgnoreCase(k, "redirect")) return "//lyn:auth takes one ability and redirect=/path, nothing else";
            } else abilities += 1;
        }
        if (abilities > 1) return "//lyn:auth takes one ability; the others would not be checked";
    } else if (std.ascii.eqlIgnoreCase(d.kind, "permission")) {
        var keys: usize = 0;
        var it = TokenKvIter.init(d.args);
        while (it.next()) |tok| {
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "enforce")) {
                    if (!std.ascii.eqlIgnoreCase(tok.val, "true") and !std.ascii.eqlIgnoreCase(tok.val, "false")) return "enforce= is true or false";
                } else if (!isOneOf(k, &.{ "key", "label", "group", "category", "description" })) return "unknown option for //lyn:permission (options: label, group, description, enforce)";
            }
            const is_key = if (tok.key) |k| std.ascii.eqlIgnoreCase(k, "key") else true;
            if (is_key and tok.val.len > 0) keys += 1;
        }
        if (keys != 1) return "//lyn:permission takes one permission key";
    } else if (std.ascii.eqlIgnoreCase(d.kind, "admin")) {
        // A misspelled `ability=` would leave the panel to everyone in the console
        var it = TokenKvIter.init(d.args);
        while (it.next()) |tok| {
            if (!isOneOf(tok.key orelse "", &.{ "group", "groupOrder", "group_order", "type", "title", "description", "icon", "order", "columns", "confirm", "danger", "hidden", "ability", "submitLabel", "submit_label", "autoLoad", "auto_load" })) return "unknown option for //lyn:admin (options are written name=value, with quotes around spaces)";
            const k = tok.key.?;
            if (std.ascii.eqlIgnoreCase(k, "type") and !isOneOf(tok.val, &.{ "stats", "table", "chart", "log", "detail", "form", "import", "action", "custom" })) return "type= is stats, table, chart, log, detail, form, import, action or custom";
            if (isOneOf(k, &.{ "order", "groupOrder", "group_order" })) _ = std.fmt.parseInt(i32, tok.val, 10) catch return "order= and groupOrder= are whole numbers";
            if (isOneOf(k, &.{ "danger", "hidden", "autoLoad", "auto_load" }) and !isOneOf(tok.val, &.{ "true", "false", "1", "0" })) return "danger=, hidden= and autoLoad= are true or false";
        }
    } else if (std.ascii.eqlIgnoreCase(d.kind, "field")) {
        var names: usize = 0;
        var it = TokenKvIter.init(d.args);
        while (it.next()) |tok| {
            const k = tok.key orelse {
                names += @intFromBool(tok.val.len > 0);
                continue;
            };
            if (!isOneOf(k, &.{ "input", "label", "options", "placeholder", "help", "default", "required", "min", "max", "step", "rows" })) return "unknown option for //lyn:field (options: input, label, options, placeholder, help, default, required, min, max, step, rows)";
            if (std.ascii.eqlIgnoreCase(k, "input") and !isOneOf(tok.val, &field_inputs)) return "//lyn:field has an input= that forms don't know";
            if (std.ascii.eqlIgnoreCase(k, "required") and !isOneOf(tok.val, &.{ "true", "false" })) return "required= is true or false";
        }
        if (names != 1) return "//lyn:field is written as: //lyn:field <parameter> label=\"...\" options=\"a, b\"";
    } else if (std.ascii.eqlIgnoreCase(d.kind, "ratelimit")) {
        var numbers: usize = 0;
        var it = TokenKvIter.init(d.args);
        while (it.next()) |tok| {
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "key")) continue;
                if (!std.ascii.eqlIgnoreCase(k, "max") and !std.ascii.eqlIgnoreCase(k, "decay") and !std.ascii.eqlIgnoreCase(k, "decaySeconds")) return ratelimit_usage;
            }
            if ((std.fmt.parseInt(u32, tok.val, 10) catch 0) == 0) return ratelimit_usage;
            numbers += 1;
        }
        if (numbers == 0 or numbers > 2) return ratelimit_usage;
    } else if (std.ascii.eqlIgnoreCase(d.kind, "route")) {
        var it = std.mem.tokenizeAny(u8, d.args, " \t");
        const first = it.next() orelse return "//lyn:route needs a path";
        const path = it.next() orelse first;
        if (path[0] != '/' or it.next() != null) return "//lyn:route is written as: //lyn:route GET /path (guards go on lines of their own)";
        if (path.ptr != first.ptr and !isOneOf(first, &.{ "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS" })) return "//lyn:route has a method that no request has: GET, HEAD, POST, PUT, PATCH, DELETE or OPTIONS";
    } else if (std.ascii.eqlIgnoreCase(d.kind, "middleware")) {
        if (d.args.len == 0) return "//lyn:middleware needs a name";
    } else if (std.ascii.eqlIgnoreCase(d.kind, "service")) {
        if (std.mem.trim(u8, d.args, " \t\"'").len == 0) return "//lyn:service needs the name of the service";
    }
    return null;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
    return false;
}

const ratelimit_usage = "//lyn:ratelimit is written as: //lyn:ratelimit <max> <seconds>, both at least 1";

fn parseDirectiveLine(allocator: std.mem.Allocator, out: *FunctionDirectives, rest: []const u8) !void {
    if (rest.len == 0) return;
    const sp = std.mem.indexOfAny(u8, rest, " \t(");
    const kind = if (sp) |i| rest[0..i] else rest;
    const args_str = if (sp) |i| std.mem.trim(u8, rest[i..], " \t()") else "";

    if (std.ascii.eqlIgnoreCase(kind, "route")) {
        var it = std.mem.tokenizeAny(u8, args_str, " \t");
        const tok1 = it.next() orelse return;
        if (it.next()) |tok2| {
            out.route = .{ .method = tok1, .path = tok2 };
        } else {
            out.route = .{ .method = "GET", .path = tok1 };
        }
    } else if (std.ascii.eqlIgnoreCase(kind, "auth")) {
        var auth_d: AuthDirective = .{};
        var it: Values = .{ .of = .init(args_str), .allocator = allocator, .texts = &out.texts };
        while (try it.next()) |tok| {
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "redirect")) auth_d.redirect = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "ability")) auth_d.ability = tok.val;
            } else if (auth_d.ability == null) {
                auth_d.ability = tok.val;
            }
        }
        out.auth = auth_d;
    } else if (std.ascii.eqlIgnoreCase(kind, "permission")) {
        var key: ?[]const u8 = null;
        var label: ?[]const u8 = null;
        var group: ?[]const u8 = null;
        var desc: ?[]const u8 = null;
        var enforce = true;
        var it: Values = .{ .of = .init(args_str), .allocator = allocator, .texts = &out.texts };
        while (try it.next()) |tok| {
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "key")) key = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "label")) label = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "group") or std.ascii.eqlIgnoreCase(k, "category")) group = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "description")) desc = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "enforce") and std.ascii.eqlIgnoreCase(tok.val, "false")) enforce = false;
            } else if (key == null) {
                key = tok.val;
            }
        }
        if (key) |k| {
            try out.permissions.append(allocator, .{ .key = k, .label = label, .group = group, .description = desc, .enforce = enforce });
        }
    } else if (std.ascii.eqlIgnoreCase(kind, "admin")) {
        var adm: AdminDirective = out.admin orelse .{};
        var it: Values = .{ .of = .init(args_str), .allocator = allocator, .texts = &out.texts };
        while (try it.next()) |tok| {
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "group")) adm.group = tok.val;
                if (isOneOf(k, &.{ "groupOrder", "group_order" })) adm.group_order = std.fmt.parseInt(i32, tok.val, 10) catch null;
                if (std.ascii.eqlIgnoreCase(k, "type")) adm.panel_type = AdminPanelType.fromString(tok.val);
                if (std.ascii.eqlIgnoreCase(k, "title")) adm.title = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "description")) adm.description = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "icon")) adm.icon = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "order")) adm.order = std.fmt.parseInt(i32, tok.val, 10) catch 100;
                if (std.ascii.eqlIgnoreCase(k, "columns")) adm.columns = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "confirm")) adm.confirm = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "danger")) adm.danger = std.ascii.eqlIgnoreCase(tok.val, "true") or std.mem.eql(u8, tok.val, "1");
                if (std.ascii.eqlIgnoreCase(k, "hidden")) adm.hidden = std.ascii.eqlIgnoreCase(tok.val, "true") or std.mem.eql(u8, tok.val, "1");
                if (std.ascii.eqlIgnoreCase(k, "ability")) adm.ability = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "submitLabel") or std.ascii.eqlIgnoreCase(k, "submit_label")) adm.submit_label = tok.val;
                if (std.ascii.eqlIgnoreCase(k, "autoLoad") or std.ascii.eqlIgnoreCase(k, "auto_load")) {
                    adm.auto_load = std.ascii.eqlIgnoreCase(tok.val, "true") or std.mem.eql(u8, tok.val, "1");
                }
            }
        }
        out.admin = adm;
    } else if (std.ascii.eqlIgnoreCase(kind, "field")) {
        var f: FieldDirective = .{};
        var it: Values = .{ .of = .init(args_str), .allocator = allocator, .texts = &out.texts };
        while (try it.next()) |tok| {
            const k = tok.key orelse {
                if (f.param.len == 0) f.param = tok.val;
                continue;
            };
            inline for (.{ "input", "label", "options", "placeholder", "help", "default", "min", "max", "step" }) |n| if (std.ascii.eqlIgnoreCase(k, n)) {
                @field(f, n) = tok.val;
            };
            if (std.ascii.eqlIgnoreCase(k, "required")) f.required = std.ascii.eqlIgnoreCase(tok.val, "true");
            if (std.ascii.eqlIgnoreCase(k, "rows")) f.rows = std.fmt.parseInt(u32, tok.val, 10) catch null;
        }
        if (f.param.len > 0) try out.fields.append(allocator, f);
    } else if (std.ascii.eqlIgnoreCase(kind, "ratelimit")) {
        var rl: RateLimitDirective = .{};
        var pos_idx: usize = 0;
        var it: Values = .{ .of = .init(args_str), .allocator = allocator, .texts = &out.texts };
        while (try it.next()) |tok| {
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "max")) rl.max = std.fmt.parseInt(u32, tok.val, 10) catch 60;
                if (std.ascii.eqlIgnoreCase(k, "decay") or std.ascii.eqlIgnoreCase(k, "decaySeconds")) {
                    rl.decay_seconds = std.fmt.parseInt(u32, tok.val, 10) catch 60;
                }
                if (std.ascii.eqlIgnoreCase(k, "key")) rl.key = tok.val;
            } else {
                if (pos_idx == 0) rl.max = std.fmt.parseInt(u32, tok.val, 10) catch 60;
                if (pos_idx == 1) rl.decay_seconds = std.fmt.parseInt(u32, tok.val, 10) catch 60;
                pos_idx += 1;
            }
        }
        out.rate_limit = rl;
    } else if (std.ascii.eqlIgnoreCase(kind, "middleware")) {
        var parts = std.mem.splitAny(u8, args_str, ", \t");
        while (parts.next()) |p| {
            if (p.len > 0) try out.middlewares.append(allocator, p);
        }
    } else if (std.ascii.eqlIgnoreCase(kind, "service")) {
        const clean = std.mem.trim(u8, args_str, " \t\"'");
        if (clean.len > 0) out.service = clean;
    }
}

/// The words of a function's name in lower case, with `_` around each: `_list_users_` for `listUsers` and `list_users`.
fn wordsOf(buf: *[256]u8, name: []const u8) []const u8 {
    var n: usize = 1;
    buf[0] = '_';
    for (name, 0..) |c, i| {
        if (n + 3 > buf.len) break;
        const next = if (i + 1 < name.len) name[i + 1] else 0;
        const starts = std.ascii.isUpper(c) and i > 0 and (!std.ascii.isUpper(name[i - 1]) or std.ascii.isLower(next));
        if ((starts or !std.ascii.isAlphanumeric(c)) and buf[n - 1] != '_') {
            buf[n] = '_';
            n += 1;
        }
        if (std.ascii.isAlphanumeric(c)) {
            buf[n] = std.ascii.toLower(c);
            n += 1;
        }
    }
    if (buf[n - 1] != '_') {
        buf[n] = '_';
        n += 1;
    }
    return buf[0..n];
}

fn hasWord(words: []const u8, any_of: []const []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, words, '_');
    while (it.next()) |w| for (any_of) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

/// The first word, after the `admin` that says whose function it is.
fn firstWord(words: []const u8, any_of: []const []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, words, '_');
    var w = it.next() orelse return false;
    if (std.mem.eql(u8, w, "admin")) w = it.next() orelse return false;
    return hasWord(w, any_of);
}

/// What the Admin Console shows for a function that doesn't say: `docs/admin.md` has the rules.
pub fn inferAdminType(fn_name: []const u8, method: []const u8, has_upload: bool, has_params: bool) AdminPanelType {
    var buf: [256]u8 = undefined;
    const w = wordsOf(&buf, fn_name);
    if (has_upload and hasWord(w, &.{ "import", "csv", "bulk" })) return .import_csv;
    if (firstWord(w, &.{"import"}) or std.mem.startsWith(u8, w, "_csv_import_") or std.mem.startsWith(u8, w, "_bulk_import_")) return .import_csv;
    // What changes something is not a panel that only shows: `updateStatus`, `clearLogs`
    if (inferDanger(fn_name, method) or firstWord(w, &.{ "clear", "run", "trigger", "dispatch" })) return .action;
    const changes = [_][]const u8{ "save", "store", "add", "create", "update", "set", "send", "change", "edit", "assign", "approve", "reject", "mark", "move", "start", "stop", "enable", "disable", "toggle", "retry", "sync", "rebuild", "make", "publish", "archive", "restore" };
    if (firstWord(w, &changes)) return if (has_params) .form else .action;
    if (hasWord(w, &.{ "stats", "metrics", "kpi", "kpis", "summary", "overview", "counts" })) return .stats;
    if (hasWord(w, &.{ "audit", "log", "logs", "activity", "activities", "events", "feed", "history" })) return .log;
    if (hasWord(w, &.{ "chart", "breakdown", "series", "trend", "trends", "distribution" })) return .chart;
    if (hasWord(w, &.{ "health", "status", "info", "config", "detail", "details", "inspect", "get", "show" })) return .detail;
    if (std.ascii.eqlIgnoreCase(method, "GET") or firstWord(w, &.{ "list", "all", "search", "find", "browse", "fetch" })) return .table;
    return if (has_params) .form else .action;
}

pub fn inferDanger(fn_name: []const u8, method: []const u8) bool {
    var buf: [256]u8 = undefined;
    return std.ascii.eqlIgnoreCase(method, "DELETE") or
        hasWord(wordsOf(&buf, fn_name), &.{ "delete", "remove", "purge", "prune", "flush", "revoke", "reset", "drop", "destroy", "ban", "suspend" });
}

/// The guards of a route or server function, as its directives are written.
pub fn written(a: std.mem.Allocator, e: anytype) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (e.auth_required) try out.append(a, try std.fmt.allocPrint(a, "//lyn:auth{s}{s}", .{ if (e.auth_ability != null) " " else "", e.auth_ability orelse "" }));
    if (e.permission_key) |k| try out.append(a, try std.fmt.allocPrint(a, "//lyn:permission {s}", .{k}));
    if (e.rate_limit_max > 0) try out.append(a, try std.fmt.allocPrint(a, "//lyn:ratelimit {d} {d}", .{ e.rate_limit_max, e.rate_limit_decay }));
    for (e.middlewares) |m| try out.append(a, try std.fmt.allocPrint(a, "//lyn:middleware {s}", .{m}));
    if (e.service_name) |n| try out.append(a, try std.fmt.allocPrint(a, "//lyn:service {s}", .{n}));
    return out.items;
}

const KvToken = struct {
    key: ?[]const u8,
    val: []const u8,
    quoted: bool = false,
};

/// The words of a directive with their values as they are meant: in quotes, `\"`, `\'` and `\\` are the character after
/// the backslash. Before anything else it is one itself.
const Values = struct {
    of: TokenKvIter,
    allocator: std.mem.Allocator,
    texts: *std.ArrayList([]u8),

    fn next(self: *Values) !?KvToken {
        var tok = self.of.next() orelse return null;
        if (!tok.quoted or std.mem.indexOfScalar(u8, tok.val, '\\') == null) return tok;
        try self.texts.ensureUnusedCapacity(self.allocator, 1);
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(self.allocator);
        var i: usize = 0;
        while (i < tok.val.len) : (i += 1) {
            if (tok.val[i] == '\\' and i + 1 < tok.val.len and std.mem.indexOfScalar(u8, "\"'\\", tok.val[i + 1]) != null) i += 1;
            try text.append(self.allocator, tok.val[i]);
        }
        tok.val = try text.toOwnedSlice(self.allocator);
        self.texts.appendAssumeCapacity(@constCast(tok.val));
        return tok;
    }
};

const TokenKvIter = struct {
    s: []const u8,
    pos: usize = 0,

    fn init(s: []const u8) TokenKvIter {
        return .{ .s = s };
    }

    fn next(self: *TokenKvIter) ?KvToken {
        while (self.pos < self.s.len and (std.ascii.isWhitespace(self.s[self.pos]) or self.s[self.pos] == ',')) {
            self.pos += 1;
        }
        if (self.pos >= self.s.len) return null;

        // Quoted standalone token
        if (self.s[self.pos] == '"' or self.s[self.pos] == '\'') {
            return .{ .key = null, .val = self.readQuoted(), .quoted = true };
        }

        const start = self.pos;
        while (self.pos < self.s.len and !std.ascii.isWhitespace(self.s[self.pos]) and self.s[self.pos] != '=' and self.s[self.pos] != ':') {
            self.pos += 1;
        }
        const first = self.s[start..self.pos];
        if (self.pos < self.s.len and (self.s[self.pos] == '=' or self.s[self.pos] == ':')) {
            self.pos += 1;
            while (self.pos < self.s.len and std.ascii.isWhitespace(self.s[self.pos])) self.pos += 1;
            const quoted = self.pos < self.s.len and (self.s[self.pos] == '"' or self.s[self.pos] == '\'');
            const val = if (quoted) self.readQuoted() else blk: {
                const vstart = self.pos;
                while (self.pos < self.s.len and !std.ascii.isWhitespace(self.s[self.pos])) self.pos += 1;
                break :blk std.mem.trimEnd(u8, self.s[vstart..self.pos], ",");
            };
            return .{ .key = first, .val = val, .quoted = quoted };
        }
        return .{ .key = null, .val = std.mem.trimEnd(u8, first, ",") };
    }

    fn readQuoted(self: *TokenKvIter) []const u8 {
        const q = self.s[self.pos];
        self.pos += 1;
        const vstart = self.pos;
        while (self.pos < self.s.len and self.s[self.pos] != q) {
            if (self.s[self.pos] == '\\' and self.pos + 1 < self.s.len) {
                self.pos += 2;
                continue;
            }
            self.pos += 1;
        }
        const val = self.s[vstart..self.pos];
        if (self.pos < self.s.len) self.pos += 1;
        return val;
    }
};

test "directive parser extracts route, auth, permission, admin, ratelimit, middleware, and service" {
    const allocator = std.testing.allocator;
    const lines = [_][]const u8{
        "/// Bulk import users from CSV",
        "//lyn:route POST /api/admin/users/import",
        "//lyn:auth admin redirect=/login",
        "//lyn:permission users.import label=\"Import Users\" group=\"Users\"",
        "//lyn:admin group=Users type=import title=\"Import Users CSV\" order=3 columns=name,email,role",
        "//lyn:ratelimit 10 60",
        "//lyn:middleware AuditLog,Cors",
        "//lyn:service billing",
    };

    var d = try parseCommentBlock(allocator, &lines);
    defer d.deinit(allocator);

    try std.testing.expectEqualStrings("POST", d.route.?.method);
    try std.testing.expectEqualStrings("/api/admin/users/import", d.route.?.path);
    try std.testing.expectEqualStrings("admin", d.auth.?.ability.?);
    try std.testing.expectEqualStrings("/login", d.auth.?.redirect.?);
    try std.testing.expectEqual(@as(usize, 1), d.permissions.items.len);
    try std.testing.expectEqualStrings("users.import", d.permissions.items[0].key);
    try std.testing.expectEqualStrings("Users", d.admin.?.group);
    try std.testing.expectEqual(AdminPanelType.import_csv, d.admin.?.panel_type.?);
    try std.testing.expectEqual(@as(u32, 10), d.rate_limit.?.max);
    try std.testing.expectEqualStrings("billing", d.service.?);
    try std.testing.expectEqual(@as(usize, 2), d.middlewares.items.len);
    try std.testing.expectEqual(AdminPanelType.stats, inferAdminType("admin_workspace_kpis", "GET", false, false));
    try std.testing.expect(inferDanger("prune_expired_sessions", "POST"));
}

test "a value in quotes may have quotes and backslashes in it, written as in a Zig or JSON text" {
    const allocator = std.testing.allocator;
    const C = struct { []const u8, []const u8, []const u8 };
    for ([_]C{
        .{ "//lyn:admin group=\"Tea \\\"to go\\\"\" title=\"a \\\\ b\"", "Tea \"to go\"", "a \\ b" },
        .{ "//lyn:admin group='Ann\\'s' title='say \"hi\"'", "Ann's", "say \"hi\"" },
        .{ "//lyn:admin group=\"C:\\temp\" title=\"\\d+\\\\\"", "C:\\temp", "\\d+\\" },
        .{ "//lyn:admin title=\"\\\"\\\"\\\"\" group=\"\"", "", "\"\"\"" },
        // Without quotes around it: as it is
        .{ "//lyn:admin group=a\\\\b title=\\\"", "a\\\\b", "\\\"" },
        // Without an end: up to the end of the line
        .{ "//lyn:admin group=x title=\"open \\\"", "x", "open \"" },
        .{ "//lyn:admin group=x title=\"open\\", "x", "open\\" },
        .{ "//lyn:admin group=x title=\"", "x", "" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var d = try parseCommentBlock(allocator, &.{c[0]});
        defer d.deinit(allocator);
        try std.testing.expectEqualStrings(c[1], d.admin.?.group);
        try std.testing.expectEqualStrings(c[2], d.admin.?.title.?);
    }
    // Nothing is lost when there is no memory left
    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn f(a: std.mem.Allocator) !void {
            var d = try parseCommentBlock(a, &.{ "//lyn:permission a.b label=\"\\\"A\\\"\" group=\"\\\"G\\\"\"", "//lyn:field name label=\"\\\"N\\\"\"", "//lyn:middleware One,Two" });
            defer d.deinit(a);
            try std.testing.expectEqualStrings("\"A\"", d.permissions.items[0].label.?);
            try std.testing.expectEqualStrings("\"N\"", d.fields.items[0].label.?);
        }
    }.f, .{});
}

test "the Admin Console reads what a function does from its name" {
    const T = std.testing;
    const C = struct { []const u8, []const u8, bool, bool, AdminPanelType, bool };
    for ([_]C{
        .{ "listUsers", "GET", false, true, .table, false },
        .{ "searchCatalog", "POST", false, true, .table, false }, // "log" is in it, and it isn't one
        .{ "importUsersCsv", "POST", true, true, .import_csv, false },
        .{ "import_users", "POST", false, true, .import_csv, false },
        .{ "bulkImport", "POST", false, true, .import_csv, false },
        .{ "HTTPLogs", "GET", false, false, .log, false },
        .{ "auditLog", "GET", false, false, .log, false },
        .{ "salesTrend", "GET", false, false, .chart, false },
        .{ "getUser", "GET", false, true, .detail, false },
        .{ "deleteUser", "POST", false, true, .action, true },
        .{ "removeAll", "DELETE", false, false, .action, true },
        .{ "bandUpdate", "POST", false, true, .form, false },
        .{ "syncNow", "POST", false, false, .action, false },
        .{ "user", "DELETE", false, true, .action, true },
        .{ "updateStatus", "POST", false, true, .form, false },
        .{ "adminClearLogs", "POST", false, false, .action, false },
        .{ "purgeHistory", "POST", false, false, .action, true },
        .{ "adminStats", "POST", false, false, .stats, false },
        .{ "admin", "GET", false, false, .table, false },
        .{ "", "POST", false, false, .action, false },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try T.expectEqual(c[4], inferAdminType(c[0], c[1], c[2], c[3]));
        try T.expectEqual(c[5], inferDanger(c[0], c[1]));
    }
    try T.expectEqual(AdminPanelType.table, inferAdminType(&@as([400]u8, @splat('q')), "GET", false, false));
}

test "a field of a form, and what is wrong with one" {
    const T = std.testing;
    var d = try parseCommentBlock(T.allocator, &.{
        "//lyn:admin group=Users groupOrder=3",
        "//lyn:field role label=\"The role\" options=\"admin: Administrator, member\" required=false default=member help=\"What for?\"",
        "//lyn:field note input=textarea rows=9 placeholder=...",
        "//lyn:field label=x",
    });
    defer d.deinit(T.allocator);
    try T.expectEqual(@as(?i32, 3), d.admin.?.group_order);
    try T.expectEqual(@as(usize, 2), d.fields.items.len);
    const f = d.fields.items[0];
    try T.expectEqualStrings("role", f.param);
    try T.expectEqualStrings("The role", f.label.?);
    try T.expectEqualStrings("admin: Administrator, member", f.options.?);
    try T.expectEqualStrings("member", f.default.?);
    try T.expectEqual(@as(?bool, false), f.required);
    try T.expectEqual(@as(?u32, 9), d.fields.items[1].rows);
    for ([_][]const u8{ "//lyn:field", "//lyn:field label=x", "//lyn:field a b", "//lyn:field a inptu=text", "//lyn:field a input=txt", "//lyn:field a required=yes" }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try T.expect(directiveProblem(looksLikeDirective(bad).?) != null);
    }
    try T.expect(directiveProblem(looksLikeDirective("//lyn:field a input=email label='E-mail'").?) == null);
}

test "what was meant to be a guard is one or an error, and a sentence is neither" {
    const T = std.testing;
    for ([_][]const u8{
        "//lyn-auth admin",               "//lyn auth admin",        "//lyn auth",             "// @lyn:auth",           "//@auth admin",
        "/// //lyn:auth admin",           "// //lyn:auth",           "//! lyn:auth",           "//lyn.permission a.b",   "/// @lyn/auth",
        "// @permission orders.edit",     "//@ratelimit 5 60",       "//Lyn_Middleware Audit", "//lyn:admin type=tabel", "//lyn:admin order=abc",
        "//lyn:admin group=A danger=yes", "//lyn:admin autoLoad=no", "//lyn:route GTE /x",     "//lyn:ratelimit",        "//lyn:ratelimit key=login",
        "//lyn:service",                  "//lyn:service \"\"",      "//lyn:route",            "//lyn:middleware",
    }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try T.expect(directiveProblem(looksLikeDirective(bad) orelse return error.NotSeen) != null);
    }
    for ([_][]const u8{
        "//lyn:auth", "//lyn: auth admin", "/// @auth admin", "//lyn:route post /x", "//lyn:route /x", "//lyn:ratelimit 5", "//lyn:admin type=Import danger=1 order=-3", "//lyn:service billing",
    }) |good| {
        errdefer std.debug.print("{s}\n", .{good});
        try T.expectEqual(null, directiveProblem(looksLikeDirective(good) orelse return error.NotSeen));
    }
    for ([_][]const u8{
        "// lyn auth is checked by the server", "// Lyn Admin shows this as a table", "// @admin please look at this", "// @auth see RFC 7519",      "// lyn-admin has this in its first tab",
        "/// @param id the row",                "// @cat",                            "// lynx auth",                  "// https://lynjsx.com/auth", "// lyn: the framework",
        "// @authors Ada",                      "// permission orders.edit",          "// lyn",                        "//",                         "// @",
        "// @route handlers are below",         "// lyn route table, by path",
    }) |fine| {
        errdefer std.debug.print("{s}\n", .{fine});
        try T.expect(looksLikeDirective(fine) == null);
    }
}

test "guards are shown as they are written" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const Guards = struct { auth_required: bool = true, auth_ability: ?[]const u8 = null, permission_key: ?[]const u8 = null, rate_limit_max: u32 = 0, rate_limit_decay: u32 = 0, middlewares: []const []const u8 = &.{}, service_name: ?[]const u8 = null };
    for ([_]struct { Guards, []const u8 }{
        .{ .{}, "//lyn:auth" },
        .{ .{ .auth_ability = "admin" }, "//lyn:auth admin" },
        .{ .{ .auth_required = false }, "" },
        .{ .{ .auth_required = false, .permission_key = "a.b", .rate_limit_max = 5, .rate_limit_decay = 60, .middlewares = &.{ "A", "B" }, .service_name = "x" }, "//lyn:permission a.b|//lyn:ratelimit 5 60|//lyn:middleware A|//lyn:middleware B|//lyn:service x" },
    }) |c| try T.expectEqualStrings(c[1], try std.mem.join(arena.allocator(), "|", try written(arena.allocator(), c[0])));
}
