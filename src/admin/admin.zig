//! Built-in Application Admin Console served at `/_lyn/admin`.
//! Visual & API parity with Lyn PHP's Application Admin Console, embedded natively via
//! `@embedFile("admin.html")` and `@embedFile("login.html")`.
//! Works in both development and production (fail-closed in production unless guard,
//! ability, authenticate, or LYN_ADMIN_PASSWORD* is configured).
//! Features:
//!   - 9 typed renderers: stats, table, chart, log, detail, form, import (CSV), action, custom
//!   - Interactive CSV Export & RFC-4180 CSV Import (drag-and-drop, Paste CSV, Template download)
//!   - Rate-limited Login + Localhost Dev Quick Admin Picker
//!   - SVG-only iconography (zero emojis), Dark/Light theme, contextual Tab Docs, fixed 9-guide Docs dock
//!   - Full interactive Access Control (`#rbac`) tab for Granular RBAC Permission Objects, Roles & User Groups
const std = @import("std");
const builtin = @import("builtin");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const middleware = @import("../http/middleware.zig");
const directives = @import("../compiler/directives.zig");
const auth_mod = @import("../auth/auth.zig");
const perms_mod = @import("../auth/permissions.zig");
const sync_mod = @import("../core/sync.zig");
const security = @import("../http/security.zig");

/// Admin session lifetime (server-side; the cookie gets the same Max-Age).
pub const admin_session_ttl_sec: i64 = 8 * 3600;

pub const AdminSession = struct {
    identity: []u8,
    expires_at_sec: i64,
};

const ADMIN_HTML_TPL = @embedFile("admin.html");
const ADMIN_LOGIN_TPL = @embedFile("login.html");

pub const AdminInvokeFn = *const fn (
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    req: *Request,
    params_json: std.json.Value,
) anyerror![]u8;

pub const AdminGuardFn = *const fn (ctx: ?*anyopaque, req: *const Request) bool;

pub const AdminItem = struct {
    id: []const u8,
    group: []const u8 = "General",
    panel_type: directives.AdminPanelType = .table,
    title: []const u8,
    description: []const u8 = "",
    icon: []const u8 = "",
    order: i32 = 100,
    columns: []const []const u8 = &.{},
    columns_csv: ?[]const u8 = null,
    confirm: ?[]const u8 = null,
    danger: bool = false,
    ability: ?[]const u8 = null,
    submit_label: []const u8 = "",
    auto_load: bool = true,
    kind: []const u8 = "admin_rpc", // "endpoint", "rpc", or "admin_rpc"
    method: []const u8 = "POST",
    path: ?[]const u8 = null,
    fn_name: []const u8 = "",
    source: []const u8 = "",
    discovery: []const u8 = "directive",
    handler: AdminInvokeFn,
    ctx: ?*anyopaque = null,
};

pub const AdminGroupMeta = struct {
    name: []const u8,
    icon: []const u8 = "",
    order: i32 = 100,
    description: []const u8 = "",
};

pub const AdminOptions = struct {
    title: []const u8 = "Lyn Admin",
    prefix: []const u8 = "/_lyn/admin",
    production: bool = false,
    allow_loopback_dev: bool = true,
    admin_password: ?[]const u8 = null,
    admin_password_hash: ?[]const u8 = null,
    ability: ?[]const u8 = null,
    guard: ?AdminGuardFn = null,
    guard_ctx: ?*anyopaque = null,
    allowed_hosts: []const []const u8 = &.{},
    studio_url: ?[]const u8 = "/_lyn/studio",
};

pub const AdminPanel = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    opts: AdminOptions,
    auth: ?*auth_mod.AuthManager = null,
    permissions: ?*perms_mod.Permissions = null,
    groups: std.ArrayList(AdminGroupMeta) = .empty,
    items: std.ArrayList(AdminItem) = .empty,
    login_limiter: middleware.RateLimiter,
    /// token (64 hex chars from the CSPRNG) -> session. Deleted on logout and on expiry (H-11).
    sessions: std.StringHashMapUnmanaged(AdminSession) = .empty,
    /// Needed for CSPRNG session tokens and the clock; set by the server (`lynz serve` sets it).
    io: ?std.Io = null,
    now_sec_override: ?i64 = null,

    pub fn init(allocator: std.mem.Allocator, opts: AdminOptions) AdminPanel {
        return .{
            .allocator = allocator,
            .opts = opts,
            .login_limiter = middleware.RateLimiter.init(allocator),
        };
    }

    pub fn deinit(self: *AdminPanel) void {
        self.groups.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.login_limiter.deinit();
        var sit = self.sessions.iterator();
        while (sit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.identity);
        }
        self.sessions.deinit(self.allocator);
    }

    pub fn attachAuth(self: *AdminPanel, mgr: *auth_mod.AuthManager, perms: *perms_mod.Permissions) void {
        self.auth = mgr;
        self.permissions = perms;
    }

    pub fn registerGroup(self: *AdminPanel, g: AdminGroupMeta) !void {
        try self.groups.append(self.allocator, g);
    }

    pub fn register(self: *AdminPanel, item: AdminItem) !void {
        try self.items.append(self.allocator, item);
    }

    pub fn isConfiguredForProduction(self: *const AdminPanel) bool {
        return self.opts.guard != null or
            self.opts.ability != null or
            (self.opts.admin_password != null and self.opts.admin_password.?.len > 0) or
            (self.opts.admin_password_hash != null and self.opts.admin_password_hash.?.len > 0);
    }

    fn nowSec(self: *const AdminPanel) i64 {
        if (self.now_sec_override) |v| return v;
        if (self.io) |io| {
            const ts = std.Io.Clock.real.now(io);
            return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
        }
        return 0;
    }

    /// Dev mode (no credentials configured, not production): only local requests (H-01).
    fn devModeActive(self: *const AdminPanel) bool {
        return !self.opts.production and !self.isConfiguredForProduction() and self.opts.allow_loopback_dev;
    }

    pub fn handleHttp(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *AdminPanel = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        var res = try self.dispatch(req);
        // Hard security headers on every Admin Console response (strip CORS, prevent framing)
        res.removeHeader("Access-Control-Allow-Origin");
        res.removeHeader("Access-Control-Allow-Credentials");
        try res.setHeader("X-Content-Type-Options", "nosniff");
        try res.setHeader("X-Frame-Options", "DENY");
        try res.setHeader("Content-Security-Policy", "frame-ancestors 'none'");
        try res.setHeader("Referrer-Policy", "no-referrer");
        try res.setHeader("Cache-Control", "no-store");
        return res;
    }

    fn dispatch(self: *AdminPanel, req: *Request) !Response {
        // Fail-closed in production when no auth/guard/credentials configured
        if (self.opts.production and !self.isConfiguredForProduction()) {
            return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Lyn Admin is disabled in production until auth credentials or a guard are configured\"}");
        }

        // Host allowlist check
        if (self.opts.allowed_hosts.len > 0) {
            const h = req.host();
            const host_only = if (std.mem.indexOfScalar(u8, h, ':')) |c| h[0..c] else h;
            var ok = false;
            for (self.opts.allowed_hosts) |allowed| {
                if (std.ascii.eqlIgnoreCase(host_only, allowed)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Host not allowed for Lyn Admin\"}");
        }

        // Loopback enforcement when in dev-loopback mode with no explicit auth: loopback peer, loopback Host
        // (DNS rebinding), no proxy headers, not cross-site (H-01)
        if (!self.isConfiguredForProduction() and self.opts.allow_loopback_dev and !security.isDevRequestAllowed(req)) {
            return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Lyn Admin dev mode is restricted to localhost\"}");
        }

        const sub = if (req.path.len >= self.opts.prefix.len) req.path[self.opts.prefix.len..] else "";

        // Login page & Login/Logout endpoints
        if (std.mem.eql(u8, sub, "/login") and std.ascii.eqlIgnoreCase(req.method, "GET")) {
            const page_html = try renderLoginHtml(req.allocator, self.opts.title, self.opts.prefix, self.opts.studio_url);
            return Response.htmlOwned(req.allocator, 200, page_html);
        }
        if ((std.mem.eql(u8, sub, "/login") or std.mem.eql(u8, sub, "/api/login")) and std.ascii.eqlIgnoreCase(req.method, "POST")) {
            return self.handleLogin(req);
        }
        if ((std.mem.eql(u8, sub, "/logout") or std.mem.eql(u8, sub, "/api/logout")) and std.ascii.eqlIgnoreCase(req.method, "POST")) {
            if (!middleware.verifySameOrigin(req, &.{})) {
                return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Cross-origin admin request blocked\"}");
            }
            // Logout ends the session on the server, not only in the browser (H-11)
            if (req.cookie("_lyn_admin")) |tok| {
                if (self.sessions.fetchRemove(tok)) |kv| {
                    self.allocator.free(kv.key);
                    self.allocator.free(kv.value.identity);
                }
            }
            var res = try Response.jsonRaw(req.allocator, 200, "{\"ok\":true}");
            try res.setCookie("_lyn_admin", "", .{ .max_age = 0, .http_only = true, .same_site = "Strict", .secure = self.opts.production or req.is_https });
            return res;
        }
        if (std.mem.eql(u8, sub, "/api/dev-login") and std.ascii.eqlIgnoreCase(req.method, "POST")) {
            if (self.opts.production or !security.isDevRequestAllowed(req)) {
                return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Dev quick login is only available on localhost in development\"}");
            }
            return self.issueAdminSession(req, "dev-admin@localhost");
        }

        // Main HTML shell (exact Lyn PHP Admin UI via @embedFile)
        if (sub.len == 0 or std.mem.eql(u8, sub, "/")) {
            const page_html = try renderAdminHtml(req.allocator, self.opts.title, self.opts.prefix);
            return Response.htmlOwned(req.allocator, 200, page_html);
        }

        // All /api/* endpoints require X-Lyn-Admin: 1 + same-origin + authenticated session/guard
        if (std.mem.startsWith(u8, sub, "/api/")) {
            const has_hdr = if (req.header("x-lyn-admin")) |v| std.mem.eql(u8, v, "1") else false;
            if (!has_hdr) {
                return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Missing X-Lyn-Admin header\"}");
            }
            if (!middleware.verifySameOrigin(req, &.{})) {
                return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Cross-origin admin API request blocked\"}");
            }
            if (!self.isAuthorized(req)) {
                return Response.jsonRaw(req.allocator, 401, "{\"error\":\"Admin authentication required\"}");
            }

            const api_path = sub[5..];
            if (std.mem.eql(u8, api_path, "schema")) return self.apiSchema(req);
            if (std.mem.eql(u8, api_path, "invoke")) return self.apiInvoke(req);
            if (std.mem.eql(u8, api_path, "rbac")) return self.apiRbacState(req);
            if (std.mem.eql(u8, api_path, "rbac/permissions")) return self.apiRbacPermissions(req);
            if (std.mem.eql(u8, api_path, "rbac/roles")) return self.apiRbacRoles(req);
            if (std.mem.eql(u8, api_path, "rbac/groups")) return self.apiRbacGroups(req);
            if (std.mem.eql(u8, api_path, "rbac/inspect")) return self.apiRbacInspect(req);
            if (std.mem.eql(u8, api_path, "csv-preview")) return self.apiCsvPreview(req);
        }

        return Response.jsonRaw(req.allocator, 404, "{\"error\":\"Admin endpoint not found\"}");
    }

    fn isAuthorized(self: *const AdminPanel, req: *const Request) bool {
        if (self.opts.guard) |g| return g(self.opts.guard_ctx, req);
        if (self.opts.ability) |ab| {
            if (self.auth) |mgr| {
                if (mgr.can(req.user_id, ab)) return true;
            }
        }
        if (req.cookie("_lyn_admin")) |tok| {
            if (self.sessions.get(tok)) |sess| {
                if (self.nowSec() < sess.expires_at_sec) return true;
            }
        }
        if (self.devModeActive() and security.isDevRequestAllowed(req)) {
            return true;
        }
        return false;
    }

    fn handleLogin(self: *AdminPanel, req: *Request) !Response {
        const client_ip = req.header("x-forwarded-for") orelse req.remote_ip;
        const rl_key = try std.fmt.allocPrint(req.allocator, "admin-login:{s}", .{client_ip});
        defer req.allocator.free(rl_key);
        // Real clock, so a locked-out client is let in again after the window (H-14)
        const chk = try self.login_limiter.hit(rl_key, 10, 60, self.nowSec());
        if (!chk.allowed) {
            return Response.jsonRaw(req.allocator, 429, "{\"error\":\"Too many admin login attempts\"}");
        }

        var parsed = req.parseJsonBody(req.allocator) catch {
            return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid login JSON\"}");
        };
        defer parsed.deinit();
        if (parsed.value != .object) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Invalid login payload\"}");
        const pw_val = parsed.value.object.get("password") orelse return Response.jsonRaw(req.allocator, 401, "{\"error\":\"Invalid credentials\"}");
        if (pw_val != .string) return Response.jsonRaw(req.allocator, 401, "{\"error\":\"Invalid credentials\"}");

        var valid = false;
        if (self.opts.admin_password_hash) |hash| {
            valid = auth_mod.verifyPassword(pw_val.string, hash);
        } else if (self.opts.admin_password) |plain| {
            // Constant time, length included (H-16)
            valid = security.constantTimeEql(pw_val.string, plain);
        }

        if (!valid) {
            return Response.jsonRaw(req.allocator, 401, "{\"error\":\"Invalid admin credentials\"}");
        }
        const ident = if (parsed.value.object.get("identity")) |iv| (if (iv == .string and iv.string.len > 0) iv.string else "admin") else "admin";
        return self.issueAdminSession(req, ident);
    }

    /// New session with a 256-bit token from the OS CSPRNG (H-11/H-16). Expired sessions are pruned here.
    fn issueAdminSession(self: *AdminPanel, req: *Request, identity: []const u8) !Response {
        const io = self.io orelse return error.AdminPanelIoRequired;
        const now = self.nowSec();
        self.pruneExpiredSessions(now);

        var raw: [32]u8 = undefined;
        try io.randomSecure(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const tok_copy = try self.allocator.dupe(u8, &hex);
        errdefer self.allocator.free(tok_copy);
        const id_copy = try self.allocator.dupe(u8, identity);
        errdefer self.allocator.free(id_copy);
        try self.sessions.put(self.allocator, tok_copy, .{ .identity = id_copy, .expires_at_sec = now + admin_session_ttl_sec });

        var res = try Response.jsonValue(req.allocator, 200, .{ .ok = true, .identity = identity });
        try res.setCookie("_lyn_admin", tok_copy, .{
            .http_only = true,
            .same_site = "Strict",
            .max_age = admin_session_ttl_sec,
            .secure = self.opts.production or req.is_https,
        });
        return res;
    }

    fn pruneExpiredSessions(self: *AdminPanel, now: i64) void {
        while (true) {
            var it = self.sessions.iterator();
            const victim: ?[]const u8 = while (it.next()) |e| {
                if (now >= e.value_ptr.expires_at_sec) break e.key_ptr.*;
            } else null;
            const k = victim orelse return;
            const kv = self.sessions.fetchRemove(k).?;
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.identity);
        }
    }

    fn apiSchema(self: *const AdminPanel, req: *Request) !Response {
        // Aggregate unique groups in registration order
        const GroupAgg = struct {
            name: []const u8,
            slug: []u8,
            icon: []const u8,
            order: i32,
            description: []const u8,
            count: usize,
        };
        var group_list: std.ArrayList(GroupAgg) = .empty;
        defer {
            for (group_list.items) |g| req.allocator.free(g.slug);
            group_list.deinit(req.allocator);
        }

        var endpoints_cnt: usize = 0;
        var rpcs_cnt: usize = 0;
        var admin_rpcs_cnt: usize = 0;

        for (self.items.items) |it| {
            if (std.mem.eql(u8, it.kind, "endpoint")) {
                endpoints_cnt += 1;
            } else if (std.mem.eql(u8, it.kind, "rpc")) {
                rpcs_cnt += 1;
            } else {
                admin_rpcs_cnt += 1;
            }

            var found = false;
            for (group_list.items) |*g| {
                if (std.ascii.eqlIgnoreCase(g.name, it.group)) {
                    g.count += 1;
                    if (it.order < g.order) g.order = it.order;
                    found = true;
                    break;
                }
            }
            if (!found) {
                var icon: []const u8 = "";
                var desc: []const u8 = "";
                var ord: i32 = it.order;
                for (self.groups.items) |gm| {
                    if (std.ascii.eqlIgnoreCase(gm.name, it.group)) {
                        icon = gm.icon;
                        desc = gm.description;
                        ord = gm.order;
                        break;
                    }
                }
                try group_list.append(req.allocator, .{
                    .name = it.group,
                    .slug = try slugify(req.allocator, it.group),
                    .icon = icon,
                    .order = ord,
                    .description = desc,
                    .count = 1,
                });
            }
        }

        const perm_cnt: usize = if (self.permissions) |p| p.defs.count() else 0;
        const role_cnt: usize = if (self.permissions) |p| p.roles.count() else 0;
        const ugrp_cnt: usize = if (self.permissions) |p| p.groups.count() else 0;

        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("title");
        try jw.write(self.opts.title);
        try jw.objectField("prefix");
        try jw.write(self.opts.prefix);
        try jw.objectField("framework");
        try jw.write("lyn-zig");
        try jw.objectField("phpVersion");
        try jw.write("Zig " ++ builtin.zig_version_string);
        try jw.objectField("rpcPath");
        try jw.write("/_lyn/rpc");
        try jw.objectField("studioUrl");
        try jw.write(self.opts.studio_url);
        try jw.objectField("mode");
        try jw.write(if (self.isConfiguredForProduction()) "guarded" else "dev-loopback");
        try jw.objectField("loggedIn");
        try jw.write(true);
        try jw.objectField("loginAvailable");
        try jw.write(self.isConfiguredForProduction());
        try jw.objectField("user");
        try jw.write(.{ .name = "Dev Admin", .email = "dev-admin@localhost", .role = "admin" });
        try jw.objectField("rbacSummary");
        try jw.write(.{ .permissions = perm_cnt, .roles = role_cnt, .groups = ugrp_cnt });

        try jw.objectField("counts");
        try jw.beginObject();
        try jw.objectField("total");
        try jw.write(self.items.items.len);
        try jw.objectField("groups");
        try jw.write(group_list.items.len);
        try jw.objectField("endpoints");
        try jw.write(endpoints_cnt);
        try jw.objectField("rpcs");
        try jw.write(rpcs_cnt);
        try jw.objectField("adminRpcs");
        try jw.write(admin_rpcs_cnt);
        try jw.objectField("byType");
        try jw.beginObject();
        const type_names = [_]directives.AdminPanelType{ .stats, .table, .chart, .log, .detail, .form, .import_csv, .action, .custom };
        for (type_names) |tn| {
            var cnt: usize = 0;
            for (self.items.items) |it| if (it.panel_type == tn) {
                cnt += 1;
            };
            if (cnt > 0) {
                try jw.objectField(tn.toString());
                try jw.write(cnt);
            }
        }
        try jw.endObject();
        try jw.endObject();

        // Groups array
        try jw.objectField("groups");
        try jw.beginArray();
        for (group_list.items) |g| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(g.name);
            try jw.objectField("slug");
            try jw.write(g.slug);
            try jw.objectField("icon");
            try jw.write(g.icon);
            try jw.objectField("order");
            try jw.write(g.order);
            try jw.objectField("description");
            try jw.write(g.description);
            try jw.objectField("count");
            try jw.write(g.count);
            try jw.objectField("types");
            try jw.beginObject();
            for (type_names) |tn| {
                var cnt: usize = 0;
                for (self.items.items) |it| {
                    if (std.ascii.eqlIgnoreCase(it.group, g.name) and it.panel_type == tn) cnt += 1;
                }
                if (cnt > 0) {
                    try jw.objectField(tn.toString());
                    try jw.write(cnt);
                }
            }
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();

        // Items array (exact Lyn PHP AdminPanel item schema)
        try jw.objectField("items");
        try jw.beginArray();
        for (self.items.items) |it| {
            const gslug = try slugify(req.allocator, it.group);
            defer req.allocator.free(gslug);
            const default_submit: []const u8 = switch (it.panel_type) {
                .table, .log => "Load",
                .stats, .chart, .detail => "Fetch",
                .form => "Submit",
                .action => "Run Action",
                .import_csv => "Import CSV",
                .custom => "Execute",
            };
            const submit_lbl = if (it.submit_label.len > 0) it.submit_label else default_submit;
            const is_import = it.panel_type == .import_csv;

            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(it.id);
            try jw.objectField("kind");
            try jw.write(it.kind);
            try jw.objectField("group");
            try jw.write(it.group);
            try jw.objectField("groupSlug");
            try jw.write(gslug);
            try jw.objectField("groupOrder");
            try jw.write(null);
            try jw.objectField("type");
            try jw.write(it.panel_type.toString());
            try jw.objectField("title");
            try jw.write(it.title);
            try jw.objectField("description");
            try jw.write(it.description);
            try jw.objectField("icon");
            try jw.write(it.icon);
            try jw.objectField("order");
            try jw.write(it.order);
            try jw.objectField("ability");
            try jw.write(it.ability);
            try jw.objectField("method");
            try jw.write(it.method);
            try jw.objectField("path");
            try jw.write(it.path);
            try jw.objectField("fn");
            try jw.write(if (it.fn_name.len > 0) it.fn_name else it.id);
            try jw.objectField("placeholders");
            try jw.write(&[_][]const u8{});
            try jw.objectField("hasUpload");
            try jw.write(is_import);

            // Params (for CSV import, expose file param so Lyn PHP's full dropzone/paste/preview renderer activates!)
            try jw.objectField("params");
            try jw.beginArray();
            if (is_import) {
                try jw.write(.{
                    .name = "file",
                    .label = "CSV File",
                    .phpType = "UploadedFile",
                    .input = "file",
                    .source = "file",
                    .required = true,
                    .nullable = false,
                    .default = null,
                    .placeholder = "",
                    .help = "Drop a .csv file or paste CSV rows below",
                    .options = &[_]u8{},
                    .min = null,
                    .max = null,
                    .step = null,
                    .rows = 3,
                });
            }
            try jw.endArray();

            // Columns (from columns slice or columns_csv)
            try jw.objectField("columns");
            try jw.beginArray();
            if (it.columns.len > 0) {
                for (it.columns) |col| try jw.write(col);
            } else if (it.columns_csv) |csv_cols| {
                var cit = std.mem.splitScalar(u8, csv_cols, ',');
                while (cit.next()) |raw_c| {
                    const col = std.mem.trim(u8, raw_c, " \t\r\n");
                    if (col.len > 0) try jw.write(col);
                }
            }
            try jw.endArray();

            try jw.objectField("attributes");
            try jw.beginArray();
            const adm_attr = try std.fmt.allocPrint(req.allocator, "//lyn:admin group={s} type={s}", .{ it.group, it.panel_type.toString() });
            defer req.allocator.free(adm_attr);
            try jw.write(adm_attr);
            if (it.ability) |ab| {
                const ab_attr = try std.fmt.allocPrint(req.allocator, "//lyn:auth {s}", .{ab});
                defer req.allocator.free(ab_attr);
                try jw.write(ab_attr);
            }
            try jw.endArray();

            try jw.objectField("source");
            try jw.write(it.source);
            try jw.objectField("confirm");
            try jw.write(it.confirm);
            try jw.objectField("danger");
            try jw.write(it.danger);
            try jw.objectField("autoLoad");
            try jw.write(it.auto_load);
            try jw.objectField("submitLabel");
            try jw.write(submit_lbl);
            try jw.objectField("discovery");
            try jw.write(it.discovery);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();

        return jsonOwned(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiInvoke(self: *AdminPanel, req: *Request) !Response {
        var parsed = req.parseJsonBody(req.allocator) catch {
            return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Invalid JSON\"}");
        };
        defer parsed.deinit();
        if (parsed.value != .object) return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Expected JSON object\"}");
        const id_val = parsed.value.object.get("id") orelse return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Missing item id\"}");
        if (id_val != .string) return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Invalid item id\"}");
        const params_val: std.json.Value = parsed.value.object.get("args") orelse (parsed.value.object.get("params") orelse .null);

        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.id, id_val.string)) {
                // Fails closed (H-13): an item ability with no AuthManager attached to check it is denied
                if (item.ability) |ab| {
                    const allowed = if (self.auth) |mgr| mgr.can(req.user_id, ab) else false;
                    if (!allowed) {
                        return Response.jsonRaw(req.allocator, 403, "{\"ok\":false,\"error\":\"Missing required ability for admin item\"}");
                    }
                }
                const result_json = try item.handler(item.ctx, req.allocator, req, params_val);
                defer req.allocator.free(result_json);
                // Include both `result` (Lyn PHP AdminPanel UI) and `data` (backwards-compat)
                const envelope = try std.fmt.allocPrint(
                    req.allocator,
                    "{{\"ok\":true,\"status\":200,\"result\":{s},\"data\":{s},\"durationMs\":0.3}}",
                    .{ result_json, result_json },
                );
                return jsonOwned(req.allocator, 200, envelope);
            }
        }
        return Response.jsonRaw(req.allocator, 404, "{\"ok\":false,\"error\":\"Admin item not found\"}");
    }

    fn apiRbacState(self: *const AdminPanel, req: *Request) !Response {
        const p = self.permissions orelse return Response.jsonRaw(
            req.allocator,
            200,
            "{\"ok\":true,\"dbAvailable\":true,\"permissions\":[],\"roles\":[],\"groups\":[],\"users\":[]}",
        );

        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("dbAvailable");
        try jw.write(true);

        // Permissions catalog
        try jw.objectField("permissions");
        try jw.beginArray();
        for (p.defs.values()) |d| {
            try jw.beginObject();
            try jw.objectField("key");
            try jw.write(d.key);
            try jw.objectField("label");
            try jw.write(d.label);
            try jw.objectField("category");
            try jw.write(if (d.category.len > 0) d.category else "General");
            try jw.objectField("description");
            try jw.write(d.description);
            try jw.objectField("source");
            try jw.write(d.source);
            try jw.objectField("isCustom");
            try jw.write(std.mem.eql(u8, d.source, "custom"));
            try jw.objectField("sources");
            try jw.beginArray();
            try jw.write(.{
                .kind = if (std.mem.eql(u8, d.source, "custom")) "custom" else "directive",
                .tag = if (std.mem.eql(u8, d.source, "custom")) "Admin Custom" else "//lyn:permission",
                .component = d.category,
                .file = "ui/",
                .line = 1,
            });
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();

        // Roles (1-based numeric id + slug matching Lyn PHP RBAC UI)
        const role_vals = p.roles.values();
        const grp_vals = p.groups.values();

        try jw.objectField("roles");
        try jw.beginArray();
        for (role_vals, 0..) |r, ridx| {
            const rid_num: usize = ridx + 1;
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(rid_num);
            try jw.objectField("slug");
            try jw.write(r.id);
            try jw.objectField("name");
            try jw.write(r.name);
            try jw.objectField("description");
            try jw.write(r.description);
            try jw.objectField("isSystem");
            try jw.write(std.mem.eql(u8, r.id, "admin"));
            try jw.objectField("permissions");
            try jw.write(r.permissions.items);
            try jw.objectField("permissionCount");
            try jw.write(r.permissions.items.len);
            try jw.objectField("groupIds");
            try jw.beginArray();
            var gcount: usize = 0;
            for (grp_vals, 0..) |g, gidx| {
                for (g.role_ids.items) |gr| {
                    if (std.mem.eql(u8, gr, r.id)) {
                        try jw.write(gidx + 1);
                        gcount += 1;
                        break;
                    }
                }
            }
            try jw.endArray();
            try jw.objectField("groupCount");
            try jw.write(gcount);
            try jw.endObject();
        }
        try jw.endArray();

        // User Groups
        try jw.objectField("groups");
        try jw.beginArray();
        for (grp_vals, 0..) |g, gidx| {
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(gidx + 1);
            try jw.objectField("slug");
            try jw.write(g.id);
            try jw.objectField("name");
            try jw.write(g.name);
            try jw.objectField("description");
            try jw.write(g.description);

            try jw.objectField("roleIds");
            try jw.beginArray();
            for (g.role_ids.items) |gr_slug| {
                if (roleIndexBySlug(role_vals, gr_slug)) |ri| try jw.write(ri + 1);
            }
            try jw.endArray();

            try jw.objectField("roles");
            try jw.beginArray();
            for (g.role_ids.items) |gr_slug| {
                if (roleIndexBySlug(role_vals, gr_slug)) |ri| {
                    const rv = role_vals[ri];
                    try jw.write(.{
                        .id = ri + 1,
                        .slug = rv.id,
                        .name = rv.name,
                        .permissionCount = rv.permissions.items.len,
                    });
                }
            }
            try jw.endArray();

            try jw.objectField("memberIds");
            try jw.write(g.member_ids.items);
            try jw.objectField("memberCount");
            try jw.write(g.member_ids.items.len);

            try jw.objectField("effectivePermissions");
            try jw.beginArray();
            for (g.role_ids.items) |gr_slug| {
                if (roleIndexBySlug(role_vals, gr_slug)) |ri| {
                    for (role_vals[ri].permissions.items) |pk| try jw.write(pk);
                }
            }
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();

        // Known users for the User Inspector picker
        try jw.objectField("users");
        try jw.write(&[_]struct { id: []const u8, name: []const u8, email: []const u8, role: []const u8 }{
            .{ .id = "dev-admin@localhost", .name = "Dev Admin", .email = "dev-admin@localhost", .role = "admin" },
            .{ .id = "user-1", .name = "Demo Operator", .email = "operator@localhost", .role = "member" },
        });

        try jw.endObject();
        return jsonOwned(req.allocator, 200, try out.toOwnedSlice());
    }

    fn apiRbacPermissions(self: *AdminPanel, req: *Request) !Response {
        const p = self.permissions orelse return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Permissions engine not attached\"}");
        if (std.ascii.eqlIgnoreCase(req.method, "POST")) {
            var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Invalid JSON\"}");
            defer parsed.deinit();
            if (parsed.value != .object) return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"JSON object required\"}");
            const key = getJsonStr(parsed.value.object, "key") orelse return Response.jsonRaw(req.allocator, 422, "{\"ok\":false,\"error\":\"Permission key is required\"}");
            if (key.len == 0) return Response.jsonRaw(req.allocator, 422, "{\"ok\":false,\"error\":\"Permission key is required\"}");
            const label = getJsonStr(parsed.value.object, "label") orelse key;
            const cat = getJsonStr(parsed.value.object, "category") orelse "Custom";
            const desc = getJsonStr(parsed.value.object, "description") orelse "";
            try p.defineWithSource(key, label, cat, desc, "custom");
            return Response.jsonValue(req.allocator, 200, .{
                .ok = true,
                .permission = .{ .key = key, .label = label, .category = cat, .description = desc, .isCustom = true },
            });
        }
        if (std.ascii.eqlIgnoreCase(req.method, "DELETE")) {
            var key_str: []const u8 = req.query("key") orelse "";
            var parsed_opt = req.parseJsonBody(req.allocator) catch null;
            defer if (parsed_opt) |*po| po.deinit();
            if (key_str.len == 0) {
                if (parsed_opt) |po| {
                    if (po.value == .object) key_str = getJsonStr(po.value.object, "key") orelse "";
                }
            }
            const deleted = if (key_str.len > 0) blk: {
                if (p.defs.fetchSwapRemove(key_str)) |kv| {
                    p.allocator.free(kv.value.key);
                    p.allocator.free(kv.value.label);
                    p.allocator.free(kv.value.category);
                    p.allocator.free(kv.value.description);
                    p.allocator.free(kv.value.source);
                    break :blk true;
                }
                break :blk false;
            } else false;
            return Response.jsonValue(req.allocator, 200, .{ .ok = true, .deleted = deleted });
        }
        return Response.jsonRaw(req.allocator, 405, "{\"ok\":false,\"error\":\"Method Not Allowed\"}");
    }

    fn apiRbacRoles(self: *AdminPanel, req: *Request) !Response {
        const p = self.permissions orelse return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Permissions engine not attached\"}");
        if (std.ascii.eqlIgnoreCase(req.method, "DELETE")) {
            var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Invalid JSON\"}");
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("id")) |iv| {
                    const role_vals = p.roles.values();
                    if (iv == .integer and iv.integer >= 1 and @as(usize, @intCast(iv.integer)) <= role_vals.len) {
                        const slug_copy = try req.allocator.dupe(u8, role_vals[@intCast(iv.integer - 1)].id);
                        defer req.allocator.free(slug_copy);
                        try p.deleteRole(slug_copy);
                        return Response.jsonRaw(req.allocator, 200, "{\"ok\":true,\"deleted\":true}");
                    } else if (iv == .string) {
                        try p.deleteRole(iv.string);
                        return Response.jsonRaw(req.allocator, 200, "{\"ok\":true,\"deleted\":true}");
                    }
                }
            }
            return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Role id is required\"}");
        }

        var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Invalid JSON\"}");
        defer parsed.deinit();
        if (parsed.value != .object) return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"JSON object required\"}");
        const obj = parsed.value.object;
        const name = getJsonStr(obj, "name") orelse getJsonStr(obj, "id") orelse return Response.jsonRaw(req.allocator, 422, "{\"ok\":false,\"error\":\"Role name is required\"}");
        const desc = getJsonStr(obj, "description") orelse "";

        // Determine slug: existing role by numeric id, explicit slug, explicit string id, or slugified name
        var slug_owned: ?[]u8 = null;
        defer if (slug_owned) |so| req.allocator.free(so);
        const role_slug: []const u8 = blk: {
            if (obj.get("id")) |iv| {
                const role_vals = p.roles.values();
                if (iv == .integer and iv.integer >= 1 and @as(usize, @intCast(iv.integer)) <= role_vals.len) {
                    slug_owned = try req.allocator.dupe(u8, role_vals[@intCast(iv.integer - 1)].id);
                    break :blk slug_owned.?;
                }
                if (iv == .string and iv.string.len > 0) break :blk iv.string;
            }
            if (getJsonStr(obj, "slug")) |sl| {
                if (sl.len > 0) break :blk sl;
            }
            slug_owned = try slugify(req.allocator, name);
            break :blk slug_owned.?;
        };

        try p.createRole(role_slug, name, desc);
        if (obj.get("permissions")) |pv| {
            if (pv == .array) {
                var list: std.ArrayList([]const u8) = .empty;
                defer list.deinit(req.allocator);
                for (pv.array.items) |it| if (it == .string) try list.append(req.allocator, it.string);
                try p.setRolePermissions(role_slug, list.items);
            }
        }
        return Response.jsonValue(req.allocator, 200, .{ .ok = true, .role = .{ .slug = role_slug, .name = name } });
    }

    fn apiRbacGroups(self: *AdminPanel, req: *Request) !Response {
        const p = self.permissions orelse return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Permissions engine not attached\"}");
        if (std.ascii.eqlIgnoreCase(req.method, "DELETE")) {
            var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Invalid JSON\"}");
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("id")) |iv| {
                    const grp_vals = p.groups.values();
                    if (iv == .integer and iv.integer >= 1 and @as(usize, @intCast(iv.integer)) <= grp_vals.len) {
                        const slug = grp_vals[@intCast(iv.integer - 1)].id;
                        if (p.groups.fetchSwapRemove(slug)) |kv| {
                            var gv = kv.value;
                            gv.deinit(p.allocator);
                        }
                        return Response.jsonRaw(req.allocator, 200, "{\"ok\":true,\"deleted\":true}");
                    }
                }
            }
            return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Group id is required\"}");
        }

        var parsed = req.parseJsonBody(req.allocator) catch return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"Invalid JSON\"}");
        defer parsed.deinit();
        if (parsed.value != .object) return Response.jsonRaw(req.allocator, 400, "{\"ok\":false,\"error\":\"JSON object required\"}");
        const obj = parsed.value.object;
        const name = getJsonStr(obj, "name") orelse getJsonStr(obj, "id") orelse return Response.jsonRaw(req.allocator, 422, "{\"ok\":false,\"error\":\"Group name is required\"}");
        const desc = getJsonStr(obj, "description") orelse "";

        var slug_owned: ?[]u8 = null;
        defer if (slug_owned) |so| req.allocator.free(so);
        const grp_slug: []const u8 = blk: {
            if (obj.get("id")) |iv| {
                const grp_vals = p.groups.values();
                if (iv == .integer and iv.integer >= 1 and @as(usize, @intCast(iv.integer)) <= grp_vals.len) {
                    slug_owned = try req.allocator.dupe(u8, grp_vals[@intCast(iv.integer - 1)].id);
                    break :blk slug_owned.?;
                }
                if (iv == .string and iv.string.len > 0) break :blk iv.string;
            }
            if (getJsonStr(obj, "slug")) |sl| {
                if (sl.len > 0) break :blk sl;
            }
            slug_owned = try slugify(req.allocator, name);
            break :blk slug_owned.?;
        };

        try p.createUserGroup(grp_slug, name, desc);
        // Replace assigned roles/members cleanly if provided
        if (p.groups.getPtr(grp_slug)) |gptr| {
            if (obj.get("roleIds") orelse obj.get("roles")) |rv| {
                if (rv == .array) {
                    for (gptr.role_ids.items) |old| p.allocator.free(old);
                    gptr.role_ids.clearRetainingCapacity();
                    const role_vals = p.roles.values();
                    for (rv.array.items) |it| {
                        if (it == .integer and it.integer >= 1 and @as(usize, @intCast(it.integer)) <= role_vals.len) {
                            try p.assignRoleToGroup(grp_slug, role_vals[@intCast(it.integer - 1)].id);
                        } else if (it == .string) {
                            try p.assignRoleToGroup(grp_slug, it.string);
                        }
                    }
                }
            }
            if (obj.get("memberIds") orelse obj.get("members")) |mv| {
                if (mv == .array) {
                    for (gptr.member_ids.items) |old| p.allocator.free(old);
                    gptr.member_ids.clearRetainingCapacity();
                    for (mv.array.items) |it| {
                        if (it == .string and it.string.len > 0) try p.addUserToGroup(grp_slug, it.string);
                    }
                }
            }
        }
        return Response.jsonValue(req.allocator, 200, .{ .ok = true, .group = .{ .slug = grp_slug, .name = name } });
    }

    fn apiRbacInspect(self: *const AdminPanel, req: *Request) !Response {
        const p = self.permissions orelse return Response.jsonRaw(req.allocator, 200, "{\"ok\":true,\"user\":{},\"groups\":[],\"roles\":[],\"permissions\":[],\"effective\":[]}");
        const uid = req.query("userId") orelse req.query("user") orelse "";
        const check_key = req.query("check") orelse "";
        const eff_json = try p.effectivePermissionsJson(req.allocator, uid);
        defer req.allocator.free(eff_json);

        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("user");
        try jw.write(.{ .id = uid, .name = uid, .email = uid });
        try jw.objectField("groups");
        try jw.beginArray();
        for (p.groups.values(), 0..) |g, gi| {
            for (g.member_ids.items) |m| {
                if (std.mem.eql(u8, m, uid)) {
                    try jw.write(.{ .id = gi + 1, .slug = g.id, .name = g.name });
                    break;
                }
            }
        }
        try jw.endArray();
        try jw.objectField("roles");
        try jw.beginArray();
        if (p.user_roles.get(uid)) |ur| {
            for (ur.items) |rslug| {
                if (p.roles.get(rslug)) |rv| {
                    try jw.write(.{
                        .id = (roleIndexBySlug(p.roles.values(), rslug) orelse 0) + 1,
                        .slug = rv.id,
                        .name = rv.name,
                        .sources = &[_][]const u8{"direct assignment"},
                        .permissions = rv.permissions.items,
                    });
                }
            }
        }
        try jw.endArray();
        if (check_key.len > 0) {
            try jw.objectField("check");
            try jw.write(.{ .key = check_key, .allowed = p.allowed(uid, check_key) });
        }
        try jw.endObject();

        const base = try out.toOwnedSlice();
        defer req.allocator.free(base);
        // Append pre-serialized `permissions` and `effective` arrays cleanly before closing `}`
        const body = try std.fmt.allocPrint(
            req.allocator,
            "{s},\"permissions\":{s},\"effective\":{s}}}",
            .{ base[0 .. base.len - 1], eff_json, eff_json },
        );
        return jsonOwned(req.allocator, 200, body);
    }

    fn apiCsvPreview(self: *const AdminPanel, req: *Request) !Response {
        _ = self;
        var rows = try parseCsv(req.allocator, req.body);
        defer {
            for (rows.items) |*r| {
                for (r.items) |cell| req.allocator.free(cell);
                r.deinit(req.allocator);
            }
            rows.deinit(req.allocator);
        }
        var out: std.Io.Writer.Allocating = .init(req.allocator);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("rowCount");
        try jw.write(rows.items.len);
        try jw.objectField("rows");
        try jw.beginArray();
        for (rows.items) |r| try jw.write(r.items);
        try jw.endArray();
        try jw.endObject();
        return jsonOwned(req.allocator, 200, try out.toOwnedSlice());
    }
};

fn jsonOwned(allocator: std.mem.Allocator, status: u16, bytes: []u8) !Response {
    var res = Response.init(allocator, status);
    errdefer {
        allocator.free(bytes);
        res.deinit();
    }
    try res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setBodyOwned(bytes);
    return res;
}

fn getJsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn roleIndexBySlug(roles: []const perms_mod.Role, slug: []const u8) ?usize {
    for (roles, 0..) |r, idx| {
        if (std.mem.eql(u8, r.id, slug)) return idx;
    }
    return null;
}

fn slugify(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_dash = true;
    for (raw) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try out.append(allocator, std.ascii.toLower(c));
            prev_dash = false;
        } else if (!prev_dash) {
            try out.append(allocator, '-');
            prev_dash = true;
        }
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "general");
    return out.toOwnedSlice(allocator);
}

fn replaceAllAlloc(allocator: std.mem.Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const n = std.mem.replacementSize(u8, input, needle, replacement);
    const buf = try allocator.alloc(u8, n);
    _ = std.mem.replace(u8, input, needle, replacement, buf);
    return buf;
}

fn renderAdminHtml(allocator: std.mem.Allocator, title: []const u8, prefix: []const u8) ![]u8 {
    const base_json = try std.fmt.allocPrint(allocator, "\"{s}\"", .{prefix});
    defer allocator.free(base_json);
    const s1 = try replaceAllAlloc(allocator, ADMIN_HTML_TPL, "__BASE_JSON__", base_json);
    defer allocator.free(s1);
    const s2 = try replaceAllAlloc(allocator, s1, "__ADMIN_TITLE__", title);
    defer allocator.free(s2);
    return replaceAllAlloc(allocator, s2, "__ADMIN_PREFIX__", prefix);
}

fn renderLoginHtml(allocator: std.mem.Allocator, title: []const u8, prefix: []const u8, studio_url: ?[]const u8) ![]u8 {
    const base_json = try std.fmt.allocPrint(allocator, "\"{s}\"", .{prefix});
    defer allocator.free(base_json);
    const studio_link = if (studio_url) |su|
        try std.fmt.allocPrint(allocator, "<a class=\"pill\" href=\"{s}\"><span>Studio</span></a>", .{su})
    else
        try allocator.dupe(u8, "");
    defer allocator.free(studio_link);

    const s1 = try replaceAllAlloc(allocator, ADMIN_LOGIN_TPL, "__BASE_JSON__", base_json);
    defer allocator.free(s1);
    const s2 = try replaceAllAlloc(allocator, s1, "__ADMIN_TITLE__", title);
    defer allocator.free(s2);
    const s3 = try replaceAllAlloc(allocator, s2, "__ADMIN_PREFIX__", prefix);
    defer allocator.free(s3);
    const s4 = try replaceAllAlloc(allocator, s3, "__STUDIO_LINK__", studio_link);
    defer allocator.free(s4);
    return replaceAllAlloc(allocator, s4, "__DEV_PICKER__", "");
}

/// RFC-4180 CSV parser supporting quoted fields and escaped `""` quotes (used by Admin CSV Import).
pub fn parseCsv(allocator: std.mem.Allocator, input: []const u8) !std.ArrayList(std.ArrayList([]u8)) {
    var rows: std.ArrayList(std.ArrayList([]u8)) = .empty;
    errdefer {
        for (rows.items) |*r| {
            for (r.items) |c| allocator.free(c);
            r.deinit(allocator);
        }
        rows.deinit(allocator);
    }

    var pos: usize = 0;
    while (pos < input.len) {
        var row: std.ArrayList([]u8) = .empty;
        errdefer {
            for (row.items) |c| allocator.free(c);
            row.deinit(allocator);
        }
        while (pos < input.len) {
            var cell: std.ArrayList(u8) = .empty;
            defer cell.deinit(allocator);

            if (input[pos] == '"') {
                pos += 1;
                while (pos < input.len) {
                    if (input[pos] == '"') {
                        if (pos + 1 < input.len and input[pos + 1] == '"') {
                            try cell.append(allocator, '"');
                            pos += 2;
                        } else {
                            pos += 1;
                            break;
                        }
                    } else {
                        try cell.append(allocator, input[pos]);
                        pos += 1;
                    }
                }
                while (pos < input.len and input[pos] != ',' and input[pos] != '\n' and input[pos] != '\r') pos += 1;
            } else {
                while (pos < input.len and input[pos] != ',' and input[pos] != '\n' and input[pos] != '\r') {
                    try cell.append(allocator, input[pos]);
                    pos += 1;
                }
            }

            try row.append(allocator, try allocator.dupe(u8, std.mem.trim(u8, cell.items, " \t")));
            if (pos < input.len and input[pos] == ',') {
                pos += 1;
                continue;
            }
            if (pos < input.len and input[pos] == '\r') pos += 1;
            if (pos < input.len and input[pos] == '\n') pos += 1;
            break;
        }
        if (row.items.len > 0) {
            try rows.append(allocator, row);
        } else {
            row.deinit(allocator);
        }
    }
    return rows;
}

fn mockKpis(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror![]u8 {
    return allocator.dupe(u8, "{\"users\":42,\"healthy\":true}");
}

test "AdminPanel fail-closed production, Lyn PHP parity UI/schema, CSRF, invoke, RBAC API, and CSV parser" {
    const allocator = std.testing.allocator;

    // 1. Production with no credentials fails closed (403)
    var prod_adm = AdminPanel.init(allocator, .{ .production = true });
    defer prod_adm.deinit();
    var req0 = try Request.init(allocator, "GET", "/_lyn/admin");
    defer req0.deinit();
    var res0 = try AdminPanel.handleHttp(&prod_adm, &req0);
    defer res0.deinit();
    try std.testing.expectEqual(@as(u16, 403), res0.status);
    try std.testing.expectEqualStrings("DENY", res0.getHeader("X-Frame-Options").?);

    // 2. Dev mode with registered KPI panel + RBAC permissions
    var perms = perms_mod.Permissions.init(allocator);
    defer perms.deinit();
    try perms.define("tasks.delete", "Delete Tasks", "Tasks", "");
    try perms.createRole("admin", "Admin", "All access");
    try perms.setRolePermissions("admin", &.{"*"});
    try perms.assignRoleToUser("u1", "admin");

    var adm = AdminPanel.init(allocator, .{ .production = false });
    defer adm.deinit();
    adm.permissions = &perms;
    try adm.register(.{ .id = "kpis", .group = "Dashboard", .panel_type = .stats, .title = "KPIs", .handler = mockKpis });

    // HTML shell matches Lyn PHP Admin Console (theme toggle, 9-guide docs dock, RBAC tab)
    var html_req = try Request.init(allocator, "GET", "/_lyn/admin");
    defer html_req.deinit();
    var html_res = try AdminPanel.handleHttp(&adm, &html_req);
    defer html_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), html_res.status);
    try std.testing.expect(std.mem.indexOf(u8, html_res.body, "lyn_studio_theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_res.body, "__BASE_JSON__") == null);

    // Missing X-Lyn-Admin -> 403
    var bad_api = try Request.init(allocator, "GET", "/_lyn/admin/api/schema");
    defer bad_api.deinit();
    var bad_res = try AdminPanel.handleHttp(&adm, &bad_api);
    defer bad_res.deinit();
    try std.testing.expectEqual(@as(u16, 403), bad_res.status);

    // Schema returns groups + counts + rbacSummary
    var sch_req = try Request.init(allocator, "GET", "/_lyn/admin/api/schema");
    defer sch_req.deinit();
    try sch_req.addHeader("X-Lyn-Admin", "1");
    var sch_res = try AdminPanel.handleHttp(&adm, &sch_req);
    defer sch_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), sch_res.status);
    try std.testing.expect(std.mem.indexOf(u8, sch_res.body, "\"groups\":[{\"name\":\"Dashboard\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sch_res.body, "\"rbacSummary\"") != null);

    // Valid invoke (accepts both `args` and `params`)
    var inv_req = try Request.init(allocator, "POST", "/_lyn/admin/api/invoke");
    defer inv_req.deinit();
    try inv_req.addHeader("X-Lyn-Admin", "1");
    inv_req.body = "{\"id\":\"kpis\",\"args\":{}}";
    var inv_res = try AdminPanel.handleHttp(&adm, &inv_req);
    defer inv_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), inv_res.status);
    try std.testing.expect(std.mem.indexOf(u8, inv_res.body, "\"users\":42") != null);
    try std.testing.expect(std.mem.indexOf(u8, inv_res.body, "\"result\":") != null);

    // RBAC Inspect
    var insp_req = try Request.init(allocator, "GET", "/_lyn/admin/api/rbac/inspect?userId=u1&check=tasks.delete");
    defer insp_req.deinit();
    try insp_req.addHeader("X-Lyn-Admin", "1");
    var insp_res = try AdminPanel.handleHttp(&adm, &insp_req);
    defer insp_res.deinit();
    try std.testing.expect(std.mem.indexOf(u8, insp_res.body, "\"*\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, insp_res.body, "\"allowed\":true") != null);

    // RFC-4180 CSV parser
    var csv = try parseCsv(allocator, "name,bio\n\"Ada, Countess\",\"Likes \"\"Zig\"\"\"\n");
    defer {
        for (csv.items) |*r| {
            for (r.items) |c| allocator.free(c);
            r.deinit(allocator);
        }
        csv.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), csv.items.len);
    try std.testing.expectEqualStrings("Ada, Countess", csv.items[1].items[0]);
    try std.testing.expectEqualStrings("Likes \"Zig\"", csv.items[1].items[1]);
}

fn noopPanel(_: ?*anyopaque, allocator: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror![]u8 {
    return allocator.dupe(u8, "{}");
}

test "admin sessions: random tokens, server-side logout, expiry, dev gate, fail-closed abilities (H-01/H-11/H-13)" {
    const allocator = std.testing.allocator;
    var adm = AdminPanel.init(allocator, .{ .production = true, .admin_password = "correct horse battery staple" });
    defer adm.deinit();
    adm.io = std.testing.io;
    adm.now_sec_override = 1000;
    try adm.register(.{ .id = "secret_action", .group = "Ops", .panel_type = .action, .title = "Danger", .ability = "ops.run", .handler = noopPanel });

    var login = try Request.init(allocator, "POST", "/_lyn/admin/api/login");
    defer login.deinit();
    login.remote_ip = "203.0.113.9";
    login.body = "{\"password\":\"correct horse battery staple\"}";
    var lres = try AdminPanel.handleHttp(&adm, &login);
    defer lres.deinit();
    try std.testing.expectEqual(@as(u16, 200), lres.status);
    const set_cookie = lres.getHeader("Set-Cookie").?;
    try std.testing.expect(std.mem.indexOf(u8, set_cookie, "; Secure") != null);
    const tok = set_cookie["_lyn_admin=".len..std.mem.indexOfScalar(u8, set_cookie, ';').?];
    try std.testing.expectEqual(@as(usize, 64), tok.len);

    // The old guessable token no longer works
    var forged = try Request.init(allocator, "GET", "/_lyn/admin/api/schema");
    defer forged.deinit();
    forged.remote_ip = "198.51.100.7";
    try forged.addHeader("X-Lyn-Admin", "1");
    try forged.addHeader("Cookie", "_lyn_admin=adm_1_5");
    var fres = try AdminPanel.handleHttp(&adm, &forged);
    defer fres.deinit();
    try std.testing.expectEqual(@as(u16, 401), fres.status);

    const cookie_hdr = try std.fmt.allocPrint(allocator, "_lyn_admin={s}", .{tok});
    defer allocator.free(cookie_hdr);

    // An item ability with no AuthManager attached is denied, not skipped
    var inv = try Request.init(allocator, "POST", "/_lyn/admin/api/invoke");
    defer inv.deinit();
    try inv.addHeader("X-Lyn-Admin", "1");
    try inv.addHeader("Cookie", cookie_hdr);
    inv.body = "{\"id\":\"secret_action\",\"args\":{}}";
    var ires = try AdminPanel.handleHttp(&adm, &inv);
    defer ires.deinit();
    try std.testing.expectEqual(@as(u16, 403), ires.status);

    // Logout deletes the server-side session
    var lo = try Request.init(allocator, "POST", "/_lyn/admin/api/logout");
    defer lo.deinit();
    try lo.addHeader("Cookie", cookie_hdr);
    var lores = try AdminPanel.handleHttp(&adm, &lo);
    defer lores.deinit();
    var after = try Request.init(allocator, "GET", "/_lyn/admin/api/schema");
    defer after.deinit();
    try after.addHeader("X-Lyn-Admin", "1");
    try after.addHeader("Cookie", cookie_hdr);
    var ares = try AdminPanel.handleHttp(&adm, &after);
    defer ares.deinit();
    try std.testing.expectEqual(@as(u16, 401), ares.status);

    // Dev mode: DNS-rebinding Host and proxied requests are refused even from the loopback peer
    var dev = AdminPanel.init(allocator, .{ .production = false });
    defer dev.deinit();
    dev.io = std.testing.io;
    var rebind = try Request.init(allocator, "POST", "/_lyn/admin/api/dev-login");
    defer rebind.deinit();
    try rebind.addHeader("Host", "evil.example:8080");
    try rebind.addHeader("Origin", "http://evil.example:8080");
    var rres = try AdminPanel.handleHttp(&dev, &rebind);
    defer rres.deinit();
    try std.testing.expectEqual(@as(u16, 403), rres.status);
    var proxied = try Request.init(allocator, "GET", "/_lyn/admin/api/schema");
    defer proxied.deinit();
    try proxied.addHeader("Host", "localhost:8080");
    try proxied.addHeader("X-Forwarded-For", "203.0.113.9");
    try proxied.addHeader("X-Lyn-Admin", "1");
    var pres = try AdminPanel.handleHttp(&dev, &proxied);
    defer pres.deinit();
    try std.testing.expectEqual(@as(u16, 403), pres.status);

    // Login lockout uses the real clock: after the window it resets
    var i: usize = 0;
    while (i < 11) : (i += 1) {
        var bad = try Request.init(allocator, "POST", "/_lyn/admin/api/login");
        defer bad.deinit();
        bad.remote_ip = "192.0.2.1";
        bad.body = "{\"password\":\"nope\"}";
        var bres = try AdminPanel.handleHttp(&adm, &bad);
        bres.deinit();
    }
    adm.now_sec_override = 1000 + 120;
    var again = try Request.init(allocator, "POST", "/_lyn/admin/api/login");
    defer again.deinit();
    again.remote_ip = "192.0.2.1";
    again.body = "{\"password\":\"nope\"}";
    var agres = try AdminPanel.handleHttp(&adm, &again);
    defer agres.deinit();
    try std.testing.expectEqual(@as(u16, 401), agres.status);
}
