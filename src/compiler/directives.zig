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
    rate_limit: ?RateLimitDirective = null,
    middlewares: std.ArrayList([]const u8) = .empty,
    service: ?[]const u8 = null,
    doc_summary: ?[]const u8 = null,

    pub fn deinit(self: *FunctionDirectives, allocator: std.mem.Allocator) void {
        self.permissions.deinit(allocator);
        self.middlewares.deinit(allocator);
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
    const inner = std.mem.trim(u8, std.mem.trimStart(u8, line, "/"), " \t");
    if (std.mem.startsWith(u8, line, "///") and std.mem.startsWith(u8, inner, "@")) {
        const d = split(inner[1..], true);
        return if (isKnownKind(d.kind)) d else null; // `/// @param` is documentation
    }
    // `// lyn:auth`, `//Lyn:auth`, `/// lyn:auth`: not read as directives
    if (inner.len > 4 and std.ascii.eqlIgnoreCase(inner[0..4], "lyn:")) {
        const d = split(inner[4..], false);
        return if (isKnownKind(d.kind)) d else null;
    }
    return null;
}

fn split(rest_raw: []const u8, exact: bool) LooseDirective {
    const rest = std.mem.trim(u8, rest_raw, " \t");
    const sp = std.mem.indexOfAny(u8, rest, " \t(") orelse rest.len;
    return .{ .kind = rest[0..sp], .args = std.mem.trim(u8, rest[sp..], " \t()"), .exact = exact };
}

fn isKnownKind(kind: []const u8) bool {
    for ([_][]const u8{ "route", "auth", "permission", "admin", "ratelimit", "middleware", "service" }) |k| {
        if (std.ascii.eqlIgnoreCase(k, kind)) return true;
    }
    return false;
}

/// Why a directive would not do what it says (H-13), or null. A guard that is silently weaker than written leaves the
/// page or function open.
pub fn directiveProblem(d: LooseDirective) ?[]const u8 {
    if (!d.exact) return "this is not read as a directive: write it as //lyn:name, without spaces and in lower case";
    if (!isKnownKind(d.kind)) return "unknown directive (known: route, auth, permission, admin, ratelimit, middleware, service)";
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
            if (!isOneOf(tok.key orelse "", &.{ "group", "type", "title", "description", "icon", "order", "columns", "confirm", "danger", "hidden", "ability", "submitLabel", "submit_label", "autoLoad", "auto_load" })) return "unknown option for //lyn:admin (options are written name=value, with quotes around spaces)";
        }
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
        if (numbers > 2) return ratelimit_usage;
    } else if (std.ascii.eqlIgnoreCase(d.kind, "route")) {
        var it = std.mem.tokenizeAny(u8, d.args, " \t");
        const first = it.next() orelse return "//lyn:route needs a path";
        const path = it.next() orelse first;
        if (path[0] != '/' or it.next() != null) return "//lyn:route is written as: //lyn:route GET /path (guards go on lines of their own)";
    } else if (std.ascii.eqlIgnoreCase(d.kind, "middleware")) {
        if (d.args.len == 0) return "//lyn:middleware needs a name";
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
        var it = TokenKvIter.init(args_str);
        while (it.next()) |tok| {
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
        var it = TokenKvIter.init(args_str);
        while (it.next()) |tok| {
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
        var it = TokenKvIter.init(args_str);
        while (it.next()) |tok| {
            if (tok.key) |k| {
                if (std.ascii.eqlIgnoreCase(k, "group")) adm.group = tok.val;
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
    } else if (std.ascii.eqlIgnoreCase(kind, "ratelimit")) {
        var rl: RateLimitDirective = .{};
        var pos_idx: usize = 0;
        var it = TokenKvIter.init(args_str);
        while (it.next()) |tok| {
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

/// Smart panel-type inference matching `phpeir/docs/admin.md` section 2.
pub fn inferAdminType(fn_name: []const u8, method: []const u8, has_upload: bool, has_params: bool) AdminPanelType {
    var lower_buf: [128]u8 = undefined;
    const len = @min(fn_name.len, lower_buf.len);
    for (fn_name[0..len], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const low = lower_buf[0..len];

    if (has_upload and (containsAny(low, &.{ "import", "csv", "bulk" }))) return .import_csv;
    if (std.mem.startsWith(u8, low, "import_")) return .import_csv;
    if (containsAny(low, &.{ "stats", "metrics", "kpi", "summary", "overview", "counts" })) return .stats;
    if (containsAny(low, &.{ "audit", "log", "logs", "activity", "activities", "events", "feed", "history" })) return .log;
    if (containsAny(low, &.{ "chart", "breakdown", "series", "trend", "distribution" })) return .chart;
    if (containsAny(low, &.{ "health", "status", "info", "config", "detail", "inspect", "get_", "show_" })) return .detail;
    if (std.ascii.eqlIgnoreCase(method, "GET") or containsAny(low, &.{ "list_", "all_", "search_", "find_", "browse_", "fetch_" })) return .table;
    if (std.ascii.eqlIgnoreCase(method, "DELETE") or containsAny(low, &.{ "delete_", "remove_", "purge_", "prune_", "clear_", "reset_", "flush_", "run_", "trigger_", "dispatch_", "revoke_", "suspend_", "ban_" })) return .action;
    return if (has_params) .form else .action;
}

pub fn inferDanger(fn_name: []const u8, method: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(method, "DELETE")) return true;
    var lower_buf: [128]u8 = undefined;
    const len = @min(fn_name.len, lower_buf.len);
    for (fn_name[0..len], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const low = lower_buf[0..len];
    return containsAny(low, &.{ "delete", "remove", "purge", "prune", "flush", "revoke", "reset", "drop", "destroy", "ban", "suspend" });
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (std.mem.indexOf(u8, haystack, n) != null) return true;
    }
    return false;
}

const KvToken = struct {
    key: ?[]const u8,
    val: []const u8,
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
            const val = self.readQuoted();
            return .{ .key = null, .val = val };
        }

        const start = self.pos;
        while (self.pos < self.s.len and !std.ascii.isWhitespace(self.s[self.pos]) and self.s[self.pos] != '=' and self.s[self.pos] != ':') {
            self.pos += 1;
        }
        const first = self.s[start..self.pos];
        if (self.pos < self.s.len and (self.s[self.pos] == '=' or self.s[self.pos] == ':')) {
            self.pos += 1;
            while (self.pos < self.s.len and std.ascii.isWhitespace(self.s[self.pos])) self.pos += 1;
            const val = if (self.pos < self.s.len and (self.s[self.pos] == '"' or self.s[self.pos] == '\''))
                self.readQuoted()
            else blk: {
                const vstart = self.pos;
                while (self.pos < self.s.len and !std.ascii.isWhitespace(self.s[self.pos])) self.pos += 1;
                break :blk std.mem.trimEnd(u8, self.s[vstart..self.pos], ",");
            };
            return .{ .key = first, .val = val };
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
