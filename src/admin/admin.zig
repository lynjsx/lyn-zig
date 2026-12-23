//! The Admin Console (`/_lyn/admin`): the page that every port of Lyn shares, and the API it asks. lyn-php's
//! `docs/studio-api.md` says what each action gets and gives.
//!
//! It is there in production too, but only once the app says who may use it: a password (`LYN_ADMIN_PASSWORD`), an
//! ability, a guard or a sign-in of its own. In development, without any of these, it is for this computer
//! (`security.devRequestRefusal`), and for administrators when the app has users of its own (`s.useUsers`).
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const App = @import("../http/app.zig").App;
const fields_mod = @import("../http/fields.zig");
const middleware = @import("../http/middleware.zig");
const security = @import("../http/security.zig");
const rpc_mod = @import("../http/rpc.zig");
const directives = @import("../compiler/directives.zig");
const auth_mod = @import("../auth/auth.zig");
const perms_mod = @import("../auth/permissions.zig");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const mask = @import("../core/mask.zig");
const whence = @import("../core/whence.zig");
const project = @import("../compiler/project.zig");
const pages = @import("../dev/pages.zig");
const people_mod = @import("../dev/people.zig");
const signin = @import("signin.zig");
const schema = @import("schema.zig");
const access_mod = @import("access.zig");
const csv = @import("csv.zig");

const Allocator = std.mem.Allocator;
const Refusal = fields_mod.Refusal;

pub const parseCsv = csv.parseCsv;
pub const freeCsv = csv.freeCsv;
pub const max_csv_rows = csv.max_csv_rows;
pub const max_csv_cells = csv.max_csv_cells;
/// How long a sign-in lasts
pub const admin_session_ttl_sec = signin.ttl_sec;

/// What runs when a panel of the app's code is used: gives JSON, which the Console frees.
pub const AdminInvokeFn = *const fn (
    ctx: ?*anyopaque,
    allocator: Allocator,
    req: *Request,
    params_json: std.json.Value,
) anyerror![]u8;

pub const AdminGuardFn = *const fn (ctx: ?*anyopaque, req: *const Request) bool;

/// A sign-in of the app's own: the account of this name and password if it may use the Console, or null.
/// `allocator` is an arena.
pub const AuthenticateFn = *const fn (allocator: Allocator, req: *Request, name: []const u8, password: []const u8) anyerror!?people_mod.Account;

/// A parameter of a panel that code registers: the form asks for it.
pub const Param = struct {
    name: []const u8,
    kind: schema.Kind = .string,
    optional: bool = false,
    /// What `//lyn:field` says of a function's parameter
    field: directives.FieldDirective = .{},
};

/// A panel that the app's code registers (`s.admin.register(...)`).
pub const AdminItem = struct {
    id: []const u8,
    group: []const u8 = "General",
    group_order: ?i32 = null,
    panel_type: directives.AdminPanelType = .table,
    title: []const u8 = "",
    description: []const u8 = "",
    icon: []const u8 = "",
    order: i32 = 100,
    columns: []const []const u8 = &.{},
    columns_csv: ?[]const u8 = null,
    params: []const Param = &.{},
    confirm: ?[]const u8 = null,
    danger: bool = false,
    ability: ?[]const u8 = null,
    submit_label: []const u8 = "",
    /// Null: a panel that only shows something, and needs nothing from a form
    auto_load: ?bool = null,
    /// The server function whose guards count for the panel too (H-13)
    fn_name: []const u8 = "",
    source: []const u8 = "",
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
    /// In development, without a password, a guard, an ability or a sign-in of the app: let this computer in
    allow_loopback_dev: bool = true,
    /// `LYN_ADMIN_USER` or `LYN_ADMIN_EMAIL`: whose password it is
    admin_user: ?[]const u8 = null,
    admin_password: ?[]const u8 = null,
    /// `pbkdf2_sha256$rounds$salt$key`, as `lyn.auth.hash` makes it
    admin_password_hash: ?[]const u8 = null,
    authenticate: ?AuthenticateFn = null,
    ability: ?[]const u8 = null,
    guard: ?AdminGuardFn = null,
    guard_ctx: ?*anyopaque = null,
    /// What a signed-in user admitted by `guard` or `ability` also needs to change roles, groups and permissions
    /// (H-45). They can then only hand out permissions they hold themselves. null leaves out the first check.
    /// The admin password, local dev mode, administrators, and a guard that admits a request without a user are not
    /// limited.
    rbac_ability: ?[]const u8 = "admin.rbac",
    /// Show functions of the app's that look like an administrator's (`/api/admin/...`, `adminX`), besides those with
    /// `//lyn:admin`
    auto_discover: bool = true,
    /// Under which names the Console answers, besides localhost: `LYN_ADMIN_HOSTS`, and the app's own list
    hosts: ?[]const u8 = null,
    allowed_hosts: []const []const u8 = &.{},
    studio_url: ?[]const u8 = "/_lyn/studio",
    /// Signs what a session remembers of its password. Without one, sessions end with the process.
    secret: []const u8 = "",
};

pub const AdminPanel = struct {
    allocator: Allocator,
    /// The panels of the project's functions, and what they were made of
    arena: std.heap.ArenaAllocator,
    /// Handlers of registered panels run one at a time.
    handler_mu: sync_mod.Mutex = .{},
    /// One access-control change at a time, so that what was checked is what gets changed.
    rbac_mu: sync_mod.Mutex = .{},
    opts: AdminOptions,
    auth: ?*auth_mod.AuthManager = null,
    permissions: ?*perms_mod.Permissions = null,
    people: people_mod.People = .{},
    app: ?*App = null,
    /// Set by `attachRpc`.
    rpc: ?*const rpc_mod.ServerRegistry = null,
    /// The project as the app was built from it, for the places that ask for a permission
    scan: ?*const project.ProjectScan = null,
    groups: std.ArrayList(AdminGroupMeta) = .empty,
    items: std.ArrayList(AdminItem) = .empty,
    project_items: []const schema.Item = &.{},
    login_limiter: middleware.RateLimiter,
    sessions: signin.Sessions,
    /// Needed for session tokens and the clock; set by the server (`lynz serve` sets it).
    io: ?std.Io = null,
    now_sec_override: ?i64 = null,

    pub const Access = enum {
        none,
        /// A signed-in user let in by `guard` or `ability`: bound by their own permissions.
        user,
        /// The admin password, an administrator, local dev mode, or a guard that identified no user.
        full,
    };

    pub fn init(allocator: Allocator, opts: AdminOptions) AdminPanel {
        return .{
            .allocator = allocator,
            .arena = .init(allocator),
            .opts = opts,
            .login_limiter = middleware.RateLimiter.init(allocator),
            .sessions = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *AdminPanel) void {
        self.groups.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.login_limiter.deinit();
        self.sessions.deinit();
        self.arena.deinit();
    }

    pub fn attachAuth(self: *AdminPanel, mgr: *auth_mod.AuthManager, perms: *perms_mod.Permissions) void {
        self.auth = mgr;
        self.permissions = perms;
        self.people.auth = mgr;
        self.people.permissions = perms;
    }

    /// Panels then also ask the guard of the server functions (`app.rpc.setGuard`) about the signed-in user: with the
    /// requirements of the server function named by `fn_name`, if there is one (H-13). The admin password and local
    /// dev mode have no user to ask about and are not limited. `registry` must outlive the panel.
    pub fn attachRpc(self: *AdminPanel, registry: *const rpc_mod.ServerRegistry) void {
        self.rpc = registry;
    }

    /// The icon, the place and the description of a tab. What it is given has to stay.
    pub fn registerGroup(self: *AdminPanel, g: AdminGroupMeta) !void {
        try self.groups.append(self.allocator, g);
    }

    /// A panel that no function of a `.lynz` file has. What it is given has to stay.
    pub fn register(self: *AdminPanel, item: AdminItem) !void {
        try self.items.append(self.allocator, item);
    }

    /// Something besides being at this computer decides who gets in.
    pub fn isConfiguredForProduction(self: *const AdminPanel) bool {
        return self.hasOwnRule() or self.hasPassword();
    }

    /// The app says who may come in.
    fn hasOwnRule(self: *const AdminPanel) bool {
        return self.opts.guard != null or self.opts.ability != null or self.opts.authenticate != null;
    }

    pub fn hasPassword(self: *const AdminPanel) bool {
        return given(self.opts.admin_password) != null or given(self.opts.admin_password_hash) != null;
    }

    /// Users of the app can sign in with their own password.
    pub fn hasAccounts(self: *const AdminPanel) bool {
        return if (self.auth) |m| m.users != null and m.db != null else false;
    }

    /// A password of the setup's or the app's own sign-in decides, and not the accounts in the database.
    fn signsInWithoutAccounts(self: *const AdminPanel) bool {
        return self.hasPassword() or self.opts.authenticate != null;
    }

    pub fn canSignIn(self: *const AdminPanel) bool {
        return self.hasPassword() or self.opts.authenticate != null or self.hasAccounts();
    }

    pub fn nowSec(self: *const AdminPanel) i64 {
        if (self.now_sec_override) |v| return v;
        const io = self.io orelse return 0;
        return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    }

    /// Dev mode (no credentials configured, not production): only local requests (H-01).
    pub fn devModeActive(self: *const AdminPanel) bool {
        return !self.opts.production and !self.isConfiguredForProduction() and self.opts.allow_loopback_dev;
    }

    /// Whether an answer may say what went wrong: in development, to the developer at this computer.
    pub fn showsErrorsTo(self: *const AdminPanel, req: *const Request) bool {
        return !self.opts.production and security.mayReadErrors(req);
    }

    /// The developer, at this computer and at its own name, in an app that has no other way in.
    pub fn mayUseQuickLogin(self: *const AdminPanel, req: *const Request) bool {
        return self.devModeActive() and security.isDevRequestAllowed(req);
    }

    /// Under which names the Console may be opened.
    fn names(self: *const AdminPanel) security.Names {
        return .{ .any_address = true, .allowed = self.opts.hosts, .also = self.opts.allowed_hosts };
    }

    pub fn can(self: *const AdminPanel, user: ?[]const u8, ability: []const u8) bool {
        if (self.auth) |mgr| return mgr.can(user, ability);
        return if (self.permissions) |p| p.allowed(user, ability) else false;
    }

    /// Whether an account is an administrator's: by its role, or by the permission `*`.
    pub fn isAdministrator(self: *const AdminPanel, id: []const u8, role: []const u8) bool {
        if (people_mod.isAdministrator(role)) return true;
        return if (self.permissions) |p| p.holds(id, "*") else false;
    }

    /// Who is asking. Also what `lynz serve` uses to protect `//lyn:auth` routes and functions.
    pub fn accessOf(self: *AdminPanel, req: *const Request) Access {
        var arena = std.heap.ArenaAllocator.init(req.allocator);
        defer arena.deinit();
        const e = self.enter(arena.allocator(), req, .{}) catch return .none;
        return if (e.result == .in) e.result.in else .none;
    }

    pub const Entry = struct {
        result: union(enum) { in: Access, guard, sign_in, nothing, ability: []const u8 },
        session: ?signin.Session = null,
    };

    /// Whether a request is let in, and if not, why. `at` is where the developer of this computer may be.
    fn enter(self: *AdminPanel, a: Allocator, req: *const Request, at: security.Names) !Entry {
        const own = self.opts.ability;
        if (self.opts.guard) |g| {
            if (!g(self.opts.guard_ctx, req)) return .{ .result = .guard };
            return .{ .result = .{ .in = if (req.user_id == null) .full else .user } };
        }
        const session = signin.sessionOf(self, a, req) catch |err| blk: {
            // (the setup's password and the app's own sign-in need no database, so they can still be asked for)
            if (!db_mod.isDatabaseError(err) or !self.signsInWithoutAccounts()) return err;
            break :blk null;
        };
        if (session) |s| {
            const limited = own != null and s.how == .account;
            return .{ .result = .{ .in = if (limited) .user else .full }, .session = s };
        }
        if (own) |ab| if (req.user_id) |uid| {
            return .{ .result = if (self.can(uid, ab)) .{ .in = .user } else .{ .ability = ab } };
        };
        if (self.devModeActive() and !self.hasAccounts() and security.devRequestRefusalAs(req, at) == null) return .{ .result = .{ .in = .full } };
        return .{ .result = if (self.canSignIn() or own != null) .sign_in else .nothing };
    }

    pub fn handleHttp(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *AdminPanel = @ptrCast(@alignCast(raw_ctx.?));
        var arena = std.heap.ArenaAllocator.init(req.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var refusal: Refusal = .{ .a = a };
        var call: Call = .{ .p = self, .a = a, .req = req, .refusal = &refusal };
        var res = call.answer() catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            if (err != error.Refused) {
                const at = if (self.opts.production) "" else whence.note(a, @errorReturnTrace());
                if (!@import("builtin").is_test) std.log.err("admin: {s} {s}: {f}{s}", .{ security.logSafe(a, req.method), security.logSafe(a, req.path), db_mod.named(err), at });
                if (self.showsErrorsTo(req)) refusal.message = try std.mem.concat(a, u8, &.{ db_mod.explain(err), at });
            }
            var out = try Response.jsonValue(req.allocator, refusal.status, .{ .ok = false, .@"error" = try call.shown(refusal.message) });
            errdefer out.deinit();
            if (refusal.allow) |m| try out.setHeader("Allow", m);
            if (refusal.retry_after) |s| try out.setHeader("Retry-After", try std.fmt.allocPrint(a, "{d}", .{s}));
            break :blk out;
        };
        errdefer res.deinit();
        // Nobody else's page may frame it, read it or keep it
        res.removeHeader("Access-Control-Allow-Origin");
        res.removeHeader("Access-Control-Allow-Credentials");
        for ([_][2][]const u8{
            .{ "X-Content-Type-Options", "nosniff" },
            .{ "X-Frame-Options", "DENY" },
            .{ "Content-Security-Policy", "frame-ancestors 'none'" },
            .{ "Referrer-Policy", "no-referrer" },
            .{ "Cross-Origin-Resource-Policy", "same-origin" },
            .{ "Cache-Control", "no-store" },
        }) |h| try res.setHeader(h[0], h[1]);
        return res;
    }
};

const accounts_away = "The app's accounts can't be read from its database, so nobody can come in. The app's log says why.";

/// A setting that says something.
pub fn given(text: ?[]const u8) ?[]const u8 {
    const t = text orelse return null;
    return if (t.len > 0) t else null;
}

/// One request. What it takes from `a` is gone afterwards.
pub const Call = struct {
    p: *AdminPanel,
    a: Allocator,
    req: *Request,
    refusal: *Refusal,
    access: AdminPanel.Access = .none,
    session: ?signin.Session = null,

    pub fn no(self: *const Call, status: u16, comptime fmt: []const u8, args: anytype) Refusal.Error {
        return self.refusal.no(status, fmt, args);
    }

    pub fn ok(self: *const Call, value: anytype) !Response {
        return Response.jsonValue(self.req.allocator, 200, value);
    }

    pub fn body(self: *const Call) !fields_mod.Fields {
        return fields_mod.Fields.of(self.req, self.refusal);
    }

    /// A message as the Console shows it: without secrets.
    pub fn shown(self: *const Call, said: []const u8) ![]const u8 {
        return mask.message(self.a, .ofApp(), said);
    }

    /// The user of the app who uses the Console: who is signed in to the app, or to the Console with an account of it.
    pub fn user(self: *const Call) ?[]const u8 {
        if (self.session) |s| if (s.how == .account or s.how == .picked) return s.id;
        return self.req.user_id;
    }

    /// The methods that an action has.
    pub fn methods(self: *const Call, comptime them: []const u8) !void {
        var it = std.mem.tokenizeAny(u8, them, ", ");
        while (it.next()) |m| if (std.mem.eql(u8, m, self.req.method)) return;
        return self.refusal.only(them);
    }

    fn answer(self: *Call) anyerror!Response {
        const p = self.p;
        const req = self.req;
        try self.isAtItsName();
        if (p.opts.production and !p.isConfiguredForProduction()) return self.no(403, "Lyn Admin is disabled in production until something says who may use it: LYN_ADMIN_PASSWORD (or LYN_ADMIN_PASSWORD_HASH) in .env, or s.admin.opts.ability, guard or authenticate in the app's setup", .{});
        if (p.devModeActive() and security.devRequestRefusalAs(req, p.names()) != null) {
            const text = try security.devRefusalText(self.a, req, p.names(), "Lyn Admin is restricted to localhost in development, until a password, an ability, a guard or a sign-in of the app is configured");
            return self.no(403, "{s}", .{text});
        }

        const sub = if (std.mem.startsWith(u8, req.path, p.opts.prefix)) req.path[p.opts.prefix.len..] else "";
        if (std.mem.eql(u8, sub, "/login")) {
            try self.methods("GET, HEAD");
            return self.loginPage() catch |err| self.away(err, false, accounts_away);
        }
        const api: ?[]const u8 = if (std.mem.startsWith(u8, sub, "/api/")) sub["/api/".len..] else null;
        if (api) |action| {
            const ways = .{ .{ "login", signin.login }, .{ "logout", signin.logout }, .{ "dev-login", signin.quickLogin } };
            inline for (ways) |w| if (std.mem.eql(u8, action, w[0])) {
                try self.isTheConsoles();
                try self.methods("POST");
                const ending = comptime std.mem.eql(u8, w[0], "logout");
                return w[1](self) catch |err| self.away(err, true, if (ending) "You are still signed in: the session could not be ended in the app's database. Try again." else accounts_away);
            };
        }

        const e = p.enter(self.a, req, p.names()) catch |err| return self.away(err, api != null, accounts_away);
        self.session = e.session;
        switch (e.result) {
            .in => |x| self.access = x,
            .sign_in => {
                if (api != null or req.isJsonRequest()) {
                    self.accountsAnswer() catch |err| return self.away(err, true, accounts_away);
                    return self.no(401, "Unauthenticated", .{});
                }
                return self.loginPage() catch |err| self.away(err, false, accounts_away);
            },
            .guard => return self.forbidden(api != null, "Your request was rejected by the configured admin guard."),
            .nothing => return self.forbidden(api != null, "Nothing says who may use the Admin Console: set LYN_ADMIN_PASSWORD in .env, or an ability, a guard or a sign-in of the app."),
            .ability => |ab| return self.forbidden(api != null, try std.fmt.allocPrint(self.a, "Signed-in account lacks the required '{s}' permission.", .{ab})),
        }
        const action = api orelse {
            if (sub.len > 0 and !std.mem.eql(u8, sub, "/")) return self.no(404, "Not Found", .{});
            try self.methods("GET, HEAD");
            return Response.html(req.allocator, 200, try pages.adminPage(self.a, p.opts.prefix, p.opts.title));
        };
        try self.isTheConsoles();
        if (std.mem.eql(u8, action, "schema")) return schema.answer(self);
        if (std.mem.eql(u8, action, "invoke")) return schema.invoke(self);
        if (std.mem.eql(u8, action, "docs")) {
            try self.methods("GET");
            return Response.jsonRaw(req.allocator, 200, pages.adminDocs());
        }
        if (std.mem.eql(u8, action, "rbac") or std.mem.startsWith(u8, action, "rbac/")) return access_mod.answer(self, action);
        return self.no(404, "Unknown admin API endpoint", .{});
    }

    fn forbidden(self: *const Call, api: bool, reason: []const u8) !Response {
        if (api or self.req.isJsonRequest()) return self.no(403, "Forbidden", .{});
        return Response.html(self.req.allocator, 403, try pages.forbiddenPage(self.a, self.p.opts.prefix, self.p.opts.title, reason));
    }

    /// The Host rule. Another site's name can lead to this computer too (DNS rebinding), and in development a password
    /// doesn't change what the app is here for. Where the app itself says who may come in, and on a server, only a list
    /// of names is asked for.
    fn isAtItsName(self: *const Call) !void {
        const p = self.p;
        const list = p.names();
        if ((p.opts.production or p.hasOwnRule()) and !list.any()) return;
        for (self.req.headers.items) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "host")) continue;
            if (if (p.opts.production) list.lists(h.value) else list.accept(h.value)) continue;
            const name = std.mem.trim(u8, security.hostWithoutPort(h.value[0..@min(h.value.len, 253)]), " \t");
            return self.no(403, "Lyn Admin does not answer to Host '{s}'. Add LYN_ADMIN_HOSTS={s} to .env.", .{ name, name });
        }
    }

    /// A call of the Console's own page (H-07): another site can't send the header without asking first.
    fn isTheConsoles(self: *const Call) !void {
        if (!std.mem.eql(u8, self.req.header("x-lyn-admin") orelse "", "1")) return self.no(403, "Missing X-Lyn-Admin header", .{});
        if (!security.isOwnPage(self.req)) return self.no(403, "Cross-origin requests to Lyn Admin are not allowed", .{});
    }

    /// Fails when only an account of the app can sign in, and the accounts can't be read.
    fn accountsAnswer(self: *const Call) !void {
        if (self.p.hasAccounts() and !self.p.signsInWithoutAccounts()) try self.p.people.reach();
    }

    /// Nobody comes in, the developer of this computer included, while the database can't say who somebody is. What the
    /// database says about it is for the log.
    fn away(self: *const Call, err: anyerror, api: bool, reason: []const u8) anyerror!Response {
        if (!db_mod.isDatabaseError(err)) return err;
        if (!@import("builtin").is_test) std.log.err("admin: {s} {s}: {f}", .{ security.logSafe(self.a, self.req.method), security.logSafe(self.a, self.req.path), db_mod.named(err) });
        if (api or self.req.isJsonRequest()) return self.no(503, "{s}", .{reason});
        return Response.html(self.req.allocator, 403, try pages.forbiddenPage(self.a, self.p.opts.prefix, self.p.opts.title, reason));
    }

    fn loginPage(self: *const Call) !Response {
        const p = self.p;
        try self.accountsAnswer();
        const quick = p.mayUseQuickLogin(self.req) and self.req.header("host") != null;
        var accounts = std.json.Array.init(self.a);
        const them = if (quick) try signin.administrators(p, self.a) else &.{};
        for (them) |one| try accounts.append(try people_mod.toJson(self.a, one));
        return Response.html(self.req.allocator, 200, try pages.loginPage(self.a, p.opts.prefix, p.opts.title, .{
            .studioUrl = if (p.opts.production) null else p.opts.studio_url,
            .devAccounts = .{ .array = accounts },
            // This computer, but under a name that a tunnel could have too
            .openAtLocalhost = p.devModeActive() and !quick and security.devRequestRefusalAs(self.req, p.names()) == null,
        }));
    }
};

test {
    _ = signin;
    _ = schema;
    _ = access_mod;
    _ = csv;
    _ = @import("admin_tests.zig");
}
