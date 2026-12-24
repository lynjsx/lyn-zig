//! Access Control in the Admin Console: roles, user groups, Permission Objects, and what a user may do.
//!
//! Being let in to the Console isn't enough for it: whoever has only the Console's ability could give themselves `*`.
//! It is for administrators, and for holders of `admin.rbac`, who can hand out, change and take away only what they hold
//! (H-45). Everything is checked before anything changes.
const std = @import("std");
const Response = @import("../http/response.zig").Response;
const fields_mod = @import("../http/fields.zig");
const compiler = @import("../compiler/compiler.zig");
const perms_mod = @import("../auth/permissions.zig");
const people_mod = @import("../dev/people.zig");
const admin_mod = @import("admin.zig");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const Call = admin_mod.Call;
const Fields = fields_mod.Fields;
const Permissions = perms_mod.Permissions;

/// The role that no console can take away
const kept_role = "admin";

const RoleRef = struct { id: []const u8, slug: []const u8, name: []const u8, permissionCount: usize };
const Role = struct {
    id: []const u8,
    slug: []const u8,
    name: []const u8,
    description: []const u8,
    isSystem: bool,
    permissions: []const []const u8,
    permissionCount: usize,
    groupIds: []const []const u8,
    groupCount: usize,
};
const Group = struct {
    id: []const u8,
    slug: []const u8,
    name: []const u8,
    description: []const u8,
    roleIds: []const []const u8,
    roles: []const RoleRef,
    memberIds: []const []const u8,
    memberCount: usize,
    effectivePermissions: []const []const u8,
};

pub fn answer(c: *Call, action: []const u8) anyerror!Response {
    const p = c.p.permissions orelse return c.no(400, "The Admin Console has no permissions engine (attachAuth)", .{});
    // (roles that can't be read aren't "none")
    try c.p.people.reach();
    try p.refresh();
    const held = try heldBy(c, p);
    if (std.mem.eql(u8, action, "rbac")) {
        try c.methods("GET");
        return state(c, p);
    }
    if (std.mem.eql(u8, action, "rbac/inspect")) {
        try c.methods("GET");
        return inspect(c, p);
    }
    const change = .{ .{ "rbac/permissions", changePermission }, .{ "rbac/roles", changeRole }, .{ "rbac/groups", changeGroup } };
    inline for (change) |x| if (std.mem.eql(u8, action, x[0])) {
        try c.methods("POST, DELETE");
        const body = try c.body();
        c.p.rbac_mu.lock();
        defer c.p.rbac_mu.unlock();
        return x[1](c, p, held, body, std.mem.eql(u8, c.req.method, "DELETE"));
    };
    return c.no(404, "Unknown admin API endpoint", .{});
}

/// What somebody who isn't an administrator holds, which is what they may hand out; null for an administrator. Refused for
/// who may not use Access Control.
fn heldBy(c: *const Call, p: *const Permissions) !?[]const []const u8 {
    if (c.access == .full) return null;
    const user = c.user() orelse return c.no(403, "Access Control is for administrators", .{});
    const role = if (try c.p.people.find(c.a, user)) |one| one.role else "";
    if (c.p.isAdministrator(user, role)) return null;
    if (c.p.opts.rbac_ability) |ab| if (!c.p.can(user, ab)) return c.no(403, "Access Control is for administrators and accounts with the '{s}' permission.", .{ab});
    return try p.effectivePermissions(c.a, user);
}

fn mayGrant(c: *const Call, held: ?[]const []const u8, keys: []const []const u8) !void {
    const mine = held orelse return;
    for (keys) |k| for (mine) |m| {
        if (perms_mod.matchesGrant(m, k)) break;
    } else return c.no(403, "This needs the '{s}' permission, which your account doesn't have.", .{k});
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

fn byName(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn f(_: void, a: T, b: T) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.f;
}

/// Copies: the lists change under other requests.
fn copies(a: Allocator, list: anytype) ![][]const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |x, *o| o.* = try a.dupe(u8, x);
    return out;
}

const All = struct {
    roles: []Role,
    groups: []Group,

    fn read(a: Allocator, p: *const Permissions) !All {
        p.lock();
        defer p.unlock();
        const roles = try a.alloc(Role, p.roles.count());
        for (p.roles.values(), roles) |*r, *o| {
            const id = try a.dupe(u8, r.id);
            const keys = try copies(a, r.permissions.items);
            std.mem.sort([]const u8, keys, {}, less);
            var of: std.ArrayList([]const u8) = .empty;
            for (p.groups.values()) |*g| if (has(g.role_ids.items, r.id)) try of.append(a, try a.dupe(u8, g.id));
            o.* = .{
                .id = id,
                .slug = id,
                .name = try a.dupe(u8, r.name),
                .description = try a.dupe(u8, r.description),
                .isSystem = std.mem.eql(u8, id, kept_role),
                .permissions = keys,
                .permissionCount = keys.len,
                .groupIds = of.items,
                .groupCount = of.items.len,
            };
        }
        std.mem.sort(Role, roles, {}, byName(Role));
        const groups = try a.alloc(Group, p.groups.count());
        for (p.groups.values(), groups) |*g, *o| {
            var refs: std.ArrayList(RoleRef) = .empty;
            var ids: std.ArrayList([]const u8) = .empty;
            var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
            for (roles) |r| if (has(g.role_ids.items, r.id)) {
                try refs.append(a, .{ .id = r.id, .slug = r.slug, .name = r.name, .permissionCount = r.permissionCount });
                try ids.append(a, r.id);
                for (r.permissions) |k| try keys.put(a, k, {});
            };
            std.mem.sort([]const u8, keys.keys(), {}, less);
            const id = try a.dupe(u8, g.id);
            o.* = .{
                .id = id,
                .slug = id,
                .name = try a.dupe(u8, g.name),
                .description = try a.dupe(u8, g.description),
                .roleIds = ids.items,
                .roles = refs.items,
                .memberIds = try copies(a, g.member_ids.items),
                .memberCount = g.member_ids.items.len,
                .effectivePermissions = keys.keys(),
            };
        }
        std.mem.sort(Group, groups, {}, byName(Group));
        return .{ .roles = roles, .groups = groups };
    }

    fn role(self: All, id: []const u8) ?Role {
        for (self.roles) |r| if (std.mem.eql(u8, r.id, id)) return r;
        return null;
    }

    fn group(self: All, id: []const u8) ?Group {
        for (self.groups) |g| if (std.mem.eql(u8, g.id, id)) return g;
        return null;
    }
};

fn has(list: anytype, id: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

const Source = struct { kind: []const u8, tag: ?[]const u8 = null, component: ?[]const u8 = null, file: ?[]const u8 = null, line: ?usize = null };
const Object = struct { key: []const u8, label: []const u8, category: []const u8, description: []const u8, isCustom: bool, sources: []const std.json.Value };

fn isCustom(d: *const perms_mod.PermissionDef) bool {
    return std.mem.eql(u8, d.source, "custom");
}

/// Every permission that the app's code names, or somebody made here, with the places that ask for it.
fn objects(c: *const Call, p: *const Permissions) ![]Object {
    var out: std.ArrayList(Object) = .empty;
    p.lock();
    defer p.unlock();
    for (p.defs.values()) |*d| {
        var places: std.ArrayList(std.json.Value) = .empty;
        if (c.p.scan) |scan| for (scan.files.items) |*f| for (f.permissions.items) |*x| {
            if (std.mem.eql(u8, x.key, d.key)) try places.append(c.a, try place(c.a, f, x));
        };
        if (isCustom(d)) try places.append(c.a, try json(c.a, .{ .kind = "custom", .tag = "Admin Custom" }));
        if (places.items.len == 0) try places.append(c.a, try json(c.a, .{ .kind = "component_attr", .tag = "s.permissions.define(...)" }));
        try out.append(c.a, .{
            .key = try c.a.dupe(u8, d.key),
            .label = try c.a.dupe(u8, d.label),
            .category = try c.a.dupe(u8, d.category),
            .description = try c.a.dupe(u8, d.description),
            .isCustom = isCustom(d),
            .sources = places.items,
        });
    }
    std.mem.sort(Object, out.items, {}, struct {
        fn f(_: void, a: Object, b: Object) bool {
            const order = std.ascii.orderIgnoreCase(a.category, b.category);
            return if (order == .eq) less({}, a.key, b.key) else order == .lt;
        }
    }.f);
    return out.items;
}

fn place(a: Allocator, f: *const compiler.CompiledFile, x: *const compiler.DiscoveredPermission) !std.json.Value {
    // The function that the line is in
    var in: []const u8 = "";
    for (f.functions.items) |*fnm| if (fnm.line <= x.line) {
        in = fnm.name;
    };
    const is = struct {
        fn same(k: []const u8, w: []const u8) bool {
            return std.mem.eql(u8, k, w);
        }
    }.same;
    const kind = if (is(x.source_kind, "directive"))
        "component_attr"
    else if (is(x.source_kind, "call"))
        "component_body"
    else if (x.tag.len > 0 and std.ascii.isUpper(x.tag[0])) "jsx_component" else "jsx_tag";
    const tag = if (is(x.source_kind, "directive")) "//lyn:permission" else if (is(x.source_kind, "call")) "isAllowed()" else x.tag;
    return json(a, .{ .kind = kind, .tag = tag, .component = in, .file = f.source_path, .line = x.line });
}

/// Without what isn't known of it.
fn json(a: Allocator, s: Source) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "kind", .{ .string = s.kind });
    inline for (.{ "tag", "component", "file" }) |k| if (@field(s, k)) |v| try o.put(a, k, .{ .string = v });
    if (s.line) |n| try o.put(a, "line", .{ .integer = @intCast(n) });
    return .{ .object = o };
}

/// The app's accounts, and every other user who is in a group or has a role.
fn users(c: *const Call, p: *const Permissions) ![]const people_mod.Account {
    var out: std.ArrayList(people_mod.Account) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (try c.p.people.accounts(c.a, 200)) |one| {
        try seen.put(c.a, one.id, {});
        var copy = one;
        if (copy.name.len == 0) copy.name = if (one.email.len > 0) one.email else one.id;
        try out.append(c.a, copy);
    }
    var others: std.ArrayList([]const u8) = .empty;
    {
        p.lock();
        defer p.unlock();
        for (p.user_roles.keys()) |id| try others.append(c.a, try c.a.dupe(u8, id));
        for (p.groups.values()) |*g| for (g.member_ids.items) |id| try others.append(c.a, try c.a.dupe(u8, id));
    }
    for (others.items) |id| {
        if ((try seen.getOrPut(c.a, id)).found_existing) continue;
        const one = try c.p.people.find(c.a, id) orelse people_mod.Account{ .id = id };
        try out.append(c.a, .{ .id = id, .name = if (one.name.len > 0) one.name else id, .email = one.email, .role = one.role });
    }
    return out.items;
}

fn state(c: *const Call, p: *const Permissions) !Response {
    const all = try All.read(c.a, p);
    return c.ok(.{
        .ok = true,
        // (without one, a change is gone when the app restarts)
        .dbAvailable = p.db != null,
        .permissions = try objects(c, p),
        .roles = all.roles,
        .groups = all.groups,
        .users = try users(c, p),
    });
}

fn changePermission(c: *const Call, p: *Permissions, held: ?[]const []const u8, body: Fields, delete: bool) !Response {
    const sent = try body.text("key");
    const key = try std.ascii.allocLowerString(c.a, if (sent.len == 0 and delete) std.mem.trim(u8, c.req.query("key") orelse "", " ") else sent);
    if (delete and key.len == 0) return c.no(400, "Permission key is required", .{});
    try mayGrant(c, held, &.{key});
    const known: ?bool = blk: {
        p.lock();
        defer p.unlock();
        break :blk if (p.defs.getPtr(key)) |d| isCustom(d) else null;
    };
    if (delete) {
        if (known == false) return c.no(422, "'{s}' is a permission of the app's code: it goes when no code asks for it", .{key});
        return c.ok(.{ .ok = true, .deleted = try p.undefine(key) });
    }
    const fits = key.len > 0 and key.len <= 189 and std.ascii.isAlphanumeric(key[0]) and for (key) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._:*-", ch) == null) break false;
    } else true;
    if (!fits) return c.no(422, "Invalid permission key '{s}'. Use lowercase letters, numbers, dots, colons, underscores, or hyphens (e.g. 'tasks.delete').", .{key});
    if (known == false) return c.no(422, "'{s}' is a permission of the app's code already", .{key});
    try p.defineWithSource(key, try body.textOr("label", try schema.humanize(c.a, key)), try body.text("category"), try body.text("description"), "custom");
    for (try objects(c, p)) |o| if (std.mem.eql(u8, o.key, key)) return c.ok(.{ .ok = true, .permission = o });
    return c.no(409, "'{s}' was removed at the same time", .{key});
}

/// The id that a request means: an existing one, or null for a new one. Another id than any there is isn't a new one.
fn meant(c: *const Call, body: Fields, delete: bool, comptime what: []const u8) !?[]const u8 {
    if (try body.id("id")) |id| return if (std.mem.eql(u8, id, "0")) null else id;
    if (delete) {
        const id = std.mem.trim(u8, c.req.query("id") orelse "", " ");
        return if (id.len > 0) id else c.no(400, what ++ " id is required", .{});
    }
    return null;
}

/// The id of a new role or group: its slug, or its name made one. Two names may come to the same.
fn newId(c: *const Call, body: Fields, name: []const u8, taken: anytype) ![]const u8 {
    const given = try body.text("slug");
    const base = try schema.slugOf(c.a, if (given.len > 0) given else name);
    if (given.len > 0 and taken.has(base)) return c.no(422, "There is one with the slug '{s}' already", .{base});
    var id: []const u8 = base;
    var n: usize = 2;
    while (taken.has(id)) : (n += 1) id = try std.fmt.allocPrint(c.a, "{s}-{d}", .{ base, n });
    return id;
}

const Taken = struct {
    all: All,
    roles: bool,

    fn has(self: Taken, id: []const u8) bool {
        return if (self.roles) self.all.role(id) != null else self.all.group(id) != null;
    }
};

fn changeRole(c: *const Call, p: *Permissions, held: ?[]const []const u8, body: Fields, delete: bool) !Response {
    const all = try All.read(c.a, p);
    const id = try meant(c, body, delete, "Role");
    const old = if (id) |x| all.role(x) else null;
    if (delete) {
        if (std.mem.eql(u8, id.?, kept_role)) return c.no(403, "The admin role can't be deleted", .{});
        const r = old orelse return c.ok(.{ .ok = true, .deleted = false });
        try mayGrant(c, held, r.permissions);
        try p.deleteRole(r.id);
        return c.ok(.{ .ok = true, .deleted = true });
    }
    if (id != null and old == null) return c.no(422, "Role #{s} not found.", .{id.?});
    const name = try body.text("name");
    if (name.len == 0) return c.no(422, "A role needs a name", .{});
    const about = try body.text("description");
    const keys = try body.texts("permissions");
    for (keys) |k| if (k.len > 189) return c.no(422, "A permission key has at most 189 characters", .{});
    // Both what the role has now and what it would get
    if (old) |r| try mayGrant(c, held, r.permissions);
    try mayGrant(c, held, keys);
    const at = if (old) |r| r.id else try newId(c, body, name, Taken{ .all = all, .roles = true });
    try p.saveRole(at, name, about, if (old == null or body.sent("permissions") != .null) keys else null);
    return c.ok(.{ .ok = true, .role = (try All.read(c.a, p)).role(at) orelse return c.no(409, "The role was deleted at the same time", .{}) });
}

fn changeGroup(c: *const Call, p: *Permissions, held: ?[]const []const u8, body: Fields, delete: bool) !Response {
    const all = try All.read(c.a, p);
    const id = try meant(c, body, delete, "User group");
    const old = if (id) |x| all.group(x) else null;
    if (delete) {
        const g = old orelse return c.ok(.{ .ok = true, .deleted = false });
        try mayGrant(c, held, g.effectivePermissions);
        return c.ok(.{ .ok = true, .deleted = try p.deleteUserGroup(g.id) });
    }
    if (id != null and old == null) return c.no(422, "User group #{s} not found.", .{id.?});
    const name = try body.text("name");
    if (name.len == 0) return c.no(422, "A user group needs a name", .{});
    const about = try body.text("description");
    const roles = try body.texts("roleIds");
    const members = try body.texts("memberIds");
    if (old) |g| try mayGrant(c, held, g.effectivePermissions);
    for (roles) |r| try mayGrant(c, held, (all.role(r) orelse return c.no(422, "Role #{s} not found.", .{r})).permissions);
    const at = if (old) |g| g.id else try newId(c, body, name, Taken{ .all = all, .roles = false });
    try p.saveUserGroup(at, name, about, if (body.sent("roleIds") != .null) roles else null, if (body.sent("memberIds") != .null) members else null);
    return c.ok(.{ .ok = true, .group = (try All.read(c.a, p)).group(at) orelse return c.no(409, "The user group was deleted at the same time", .{}) });
}

fn inspect(c: *const Call, p: *const Permissions) !Response {
    const id = std.mem.trim(u8, c.req.query("userId") orelse "", " ");
    if (id.len == 0) return c.no(400, "Specify userId", .{});
    const all = try All.read(c.a, p);
    var direct: []const []const u8 = &.{};
    {
        p.lock();
        defer p.unlock();
        if (p.user_roles.get(id)) |l| direct = try copies(c.a, l.items);
    }
    const GroupRef = struct { id: []const u8, slug: []const u8, name: []const u8 };
    const Mine = struct { id: []const u8, slug: []const u8, name: []const u8, sources: []const []const u8, permissions: []const []const u8 };
    var groups: std.ArrayList(GroupRef) = .empty;
    for (all.groups) |g| if (has(g.memberIds, id)) try groups.append(c.a, .{ .id = g.id, .slug = g.slug, .name = g.name });
    // (somebody the app doesn't list, who was given something, is a user too)
    const person = try c.p.people.find(c.a, id) orelse if (groups.items.len > 0 or direct.len > 0) people_mod.Account{ .id = id } else return c.no(404, "No user has the id {s}", .{id});
    var roles: std.ArrayList(Mine) = .empty;
    for (all.roles) |r| {
        var from: std.ArrayList([]const u8) = .empty;
        if (has(direct, r.id)) try from.append(c.a, "direct assignment");
        for (all.groups) |g| if (has(g.memberIds, id) and has(g.roleIds, r.id)) try from.append(c.a, try std.fmt.allocPrint(c.a, "group: {s}", .{g.name}));
        if (from.items.len > 0) try roles.append(c.a, .{ .id = r.id, .slug = r.slug, .name = r.name, .sources = from.items, .permissions = r.permissions });
    }
    const user = try people_mod.toJson(c.a, person);
    const permissions = try p.effectivePermissions(c.a, id);
    const key = std.mem.trim(u8, c.req.query("check") orelse "", " ");
    if (key.len == 0) return c.ok(.{ .ok = true, .user = user, .groups = groups.items, .roles = roles.items, .permissions = permissions });
    return c.ok(.{ .ok = true, .user = user, .groups = groups.items, .roles = roles.items, .permissions = permissions, .check = .{ .key = key, .allowed = p.allowed(id, key) } });
}
