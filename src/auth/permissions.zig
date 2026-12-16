//! Granular RBAC & Permission Objects Engine (`Permissions`).
//! Supports Permission Objects defined in `.lynz` JSX (`<div permission="key">`),
//! `//lyn:permission`, `isAllowed("key")`, or `Permissions.define(...)`.
//! Persists to the 7 standard `lyn_*` SQL tables when a DB connection is attached,
//! or operates seamlessly in-memory. Supports `*`, `prefix.*`, `prefix:*`, and `a|b` / `a,b`.
const std = @import("std");
const db_mod = @import("../db/db.zig");

pub const TABLE_PERMISSIONS = "lyn_permission_objects";
pub const TABLE_ROLES = "lyn_roles";
pub const TABLE_ROLE_PERMISSIONS = "lyn_role_permissions";
pub const TABLE_GROUPS = "lyn_user_groups";
pub const TABLE_GROUP_MEMBERS = "lyn_user_group_members";
pub const TABLE_GROUP_ROLES = "lyn_group_roles";
pub const TABLE_USER_ROLES = "lyn_user_roles";

pub const PermissionDef = struct {
    key: []u8,
    label: []u8,
    category: []u8,
    description: []u8,
    source: []u8,
};

pub const Role = struct {
    id: []u8,
    name: []u8,
    description: []u8,
    permissions: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Role, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.description);
        for (self.permissions.items) |p| allocator.free(p);
        self.permissions.deinit(allocator);
    }
};

pub const UserGroup = struct {
    id: []u8,
    name: []u8,
    description: []u8,
    role_ids: std.ArrayList([]u8) = .empty,
    member_ids: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *UserGroup, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.description);
        for (self.role_ids.items) |r| allocator.free(r);
        self.role_ids.deinit(allocator);
        for (self.member_ids.items) |m| allocator.free(m);
        self.member_ids.deinit(allocator);
    }
};

pub const Permissions = struct {
    allocator: std.mem.Allocator,
    db: ?*db_mod.Connection = null,
    tables_ready: bool = false,
    defs: std.StringArrayHashMapUnmanaged(PermissionDef) = .empty,
    roles: std.StringArrayHashMapUnmanaged(Role) = .empty,
    groups: std.StringArrayHashMapUnmanaged(UserGroup) = .empty,
    user_roles: std.StringArrayHashMapUnmanaged(std.ArrayList([]u8)) = .empty,
    grant_override: ?std.ArrayList([]u8) = null,

    pub fn init(allocator: std.mem.Allocator) Permissions {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Permissions) void {
        var dit = self.defs.iterator();
        while (dit.next()) |e| {
            self.allocator.free(e.value_ptr.key);
            self.allocator.free(e.value_ptr.label);
            self.allocator.free(e.value_ptr.category);
            self.allocator.free(e.value_ptr.description);
            self.allocator.free(e.value_ptr.source);
        }
        self.defs.deinit(self.allocator);

        var rit = self.roles.iterator();
        while (rit.next()) |e| e.value_ptr.deinit(self.allocator);
        self.roles.deinit(self.allocator);

        var git = self.groups.iterator();
        while (git.next()) |e| e.value_ptr.deinit(self.allocator);
        self.groups.deinit(self.allocator);

        var uit = self.user_roles.iterator();
        while (uit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            for (e.value_ptr.items) |r| self.allocator.free(r);
            e.value_ptr.deinit(self.allocator);
        }
        self.user_roles.deinit(self.allocator);

        if (self.grant_override) |*ov| {
            for (ov.items) |k| self.allocator.free(k);
            ov.deinit(self.allocator);
        }
    }

    pub fn attachDb(self: *Permissions, conn: *db_mod.Connection) !void {
        self.db = conn;
        try self.ensureTables();
    }

    pub fn ensureTables(self: *Permissions) !void {
        const conn = self.db orelse return;
        if (self.tables_ready) return;
        try conn.exec("CREATE TABLE IF NOT EXISTS " ++ TABLE_PERMISSIONS ++ " (perm_key TEXT PRIMARY KEY, label TEXT NOT NULL, category TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', source TEXT NOT NULL DEFAULT 'code')");
        try conn.exec("CREATE TABLE IF NOT EXISTS " ++ TABLE_ROLES ++ " (id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '')");
        try conn.exec("CREATE TABLE IF NOT EXISTS " ++ TABLE_ROLE_PERMISSIONS ++ " (role_id TEXT NOT NULL, perm_key TEXT NOT NULL, PRIMARY KEY(role_id, perm_key))");
        try conn.exec("CREATE TABLE IF NOT EXISTS " ++ TABLE_GROUPS ++ " (id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '')");
        try conn.exec("CREATE TABLE IF NOT EXISTS " ++ TABLE_GROUP_MEMBERS ++ " (group_id TEXT NOT NULL, user_id TEXT NOT NULL, PRIMARY KEY(group_id, user_id))");
        try conn.exec("CREATE TABLE IF NOT EXISTS " ++ TABLE_GROUP_ROLES ++ " (group_id TEXT NOT NULL, role_id TEXT NOT NULL, PRIMARY KEY(group_id, role_id))");
        try conn.exec("CREATE TABLE IF NOT EXISTS " ++ TABLE_USER_ROLES ++ " (user_id TEXT NOT NULL, role_id TEXT NOT NULL, PRIMARY KEY(user_id, role_id))");
        self.tables_ready = true;
    }

    pub fn define(self: *Permissions, key: []const u8, label: []const u8, category: []const u8, description: []const u8) !void {
        return self.defineWithSource(key, label, category, description, "code");
    }

    pub fn defineWithSource(self: *Permissions, key: []const u8, label: []const u8, category: []const u8, description: []const u8, source: []const u8) !void {
        const clean = std.mem.trim(u8, key, " \t\r\n");
        if (clean.len == 0) return error.EmptyPermissionKey;

        const lbl = if (label.len > 0) label else clean;
        const cat = if (category.len > 0) category else inferCategory(clean);

        if (self.defs.getPtr(clean)) |existing| {
            self.allocator.free(existing.label);
            self.allocator.free(existing.category);
            self.allocator.free(existing.description);
            self.allocator.free(existing.source);
            existing.label = try self.allocator.dupe(u8, lbl);
            existing.category = try self.allocator.dupe(u8, cat);
            existing.description = try self.allocator.dupe(u8, description);
            existing.source = try self.allocator.dupe(u8, source);
        } else {
            const kcopy = try self.allocator.dupe(u8, clean);
            errdefer self.allocator.free(kcopy);
            try self.defs.put(self.allocator, kcopy, .{
                .key = kcopy,
                .label = try self.allocator.dupe(u8, lbl),
                .category = try self.allocator.dupe(u8, cat),
                .description = try self.allocator.dupe(u8, description),
                .source = try self.allocator.dupe(u8, source),
            });
        }

        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT INTO " ++ TABLE_PERMISSIONS ++ " (perm_key, label, category, description, source) VALUES (?, ?, ?, ?, ?) " ++
                    "ON CONFLICT(perm_key) DO UPDATE SET label=excluded.label, category=excluded.category, description=excluded.description",
                &.{ .{ .text = clean }, .{ .text = lbl }, .{ .text = cat }, .{ .text = description }, .{ .text = source } },
            );
        }
    }

    pub fn createRole(self: *Permissions, id: []const u8, name: []const u8, description: []const u8) !void {
        if (self.roles.getPtr(id)) |existing| {
            self.allocator.free(existing.name);
            self.allocator.free(existing.description);
            existing.name = try self.allocator.dupe(u8, name);
            existing.description = try self.allocator.dupe(u8, description);
        } else {
            const id_copy = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(id_copy);
            try self.roles.put(self.allocator, id_copy, .{
                .id = id_copy,
                .name = try self.allocator.dupe(u8, name),
                .description = try self.allocator.dupe(u8, description),
            });
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT INTO " ++ TABLE_ROLES ++ " (id, name, description) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, description=excluded.description",
                &.{ .{ .text = id }, .{ .text = name }, .{ .text = description } },
            );
        }
    }

    pub fn deleteRole(self: *Permissions, id: []const u8) !void {
        if (self.roles.fetchSwapRemove(id)) |kv| {
            var r = kv.value;
            r.deinit(self.allocator);
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_ROLE_PERMISSIONS ++ " WHERE role_id = ?", &.{.{ .text = id }});
            _ = try conn.execute("DELETE FROM " ++ TABLE_GROUP_ROLES ++ " WHERE role_id = ?", &.{.{ .text = id }});
            _ = try conn.execute("DELETE FROM " ++ TABLE_USER_ROLES ++ " WHERE role_id = ?", &.{.{ .text = id }});
            _ = try conn.execute("DELETE FROM " ++ TABLE_ROLES ++ " WHERE id = ?", &.{.{ .text = id }});
        }
    }

    pub fn setRolePermissions(self: *Permissions, role_id: []const u8, perm_keys: []const []const u8) !void {
        const role = self.roles.getPtr(role_id) orelse return error.RoleNotFound;
        for (role.permissions.items) |p| self.allocator.free(p);
        role.permissions.clearRetainingCapacity();

        for (perm_keys) |pk| {
            const clean = std.mem.trim(u8, pk, " \t\r\n");
            if (clean.len == 0) continue;
            try role.permissions.append(self.allocator, try self.allocator.dupe(u8, clean));
        }

        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_ROLE_PERMISSIONS ++ " WHERE role_id = ?", &.{.{ .text = role_id }});
            for (role.permissions.items) |pk| {
                _ = try conn.execute(
                    "INSERT OR IGNORE INTO " ++ TABLE_ROLE_PERMISSIONS ++ " (role_id, perm_key) VALUES (?, ?)",
                    &.{ .{ .text = role_id }, .{ .text = pk } },
                );
            }
        }
    }

    pub fn createUserGroup(self: *Permissions, id: []const u8, name: []const u8, description: []const u8) !void {
        if (self.groups.getPtr(id)) |existing| {
            self.allocator.free(existing.name);
            self.allocator.free(existing.description);
            existing.name = try self.allocator.dupe(u8, name);
            existing.description = try self.allocator.dupe(u8, description);
        } else {
            const id_copy = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(id_copy);
            try self.groups.put(self.allocator, id_copy, .{
                .id = id_copy,
                .name = try self.allocator.dupe(u8, name),
                .description = try self.allocator.dupe(u8, description),
            });
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT INTO " ++ TABLE_GROUPS ++ " (id, name, description) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, description=excluded.description",
                &.{ .{ .text = id }, .{ .text = name }, .{ .text = description } },
            );
        }
    }

    pub fn assignRoleToGroup(self: *Permissions, group_id: []const u8, role_id: []const u8) !void {
        const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
        if (!containsStr(grp.role_ids.items, role_id)) {
            try grp.role_ids.append(self.allocator, try self.allocator.dupe(u8, role_id));
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT OR IGNORE INTO " ++ TABLE_GROUP_ROLES ++ " (group_id, role_id) VALUES (?, ?)",
                &.{ .{ .text = group_id }, .{ .text = role_id } },
            );
        }
    }

    pub fn addUserToGroup(self: *Permissions, group_id: []const u8, user_id: []const u8) !void {
        const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
        if (!containsStr(grp.member_ids.items, user_id)) {
            try grp.member_ids.append(self.allocator, try self.allocator.dupe(u8, user_id));
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT OR IGNORE INTO " ++ TABLE_GROUP_MEMBERS ++ " (group_id, user_id) VALUES (?, ?)",
                &.{ .{ .text = group_id }, .{ .text = user_id } },
            );
        }
    }

    pub fn assignRoleToUser(self: *Permissions, user_id: []const u8, role_id: []const u8) !void {
        if (self.user_roles.getPtr(user_id)) |list| {
            if (!containsStr(list.items, role_id)) {
                try list.append(self.allocator, try self.allocator.dupe(u8, role_id));
            }
        } else {
            const ucopy = try self.allocator.dupe(u8, user_id);
            errdefer self.allocator.free(ucopy);
            var list: std.ArrayList([]u8) = .empty;
            try list.append(self.allocator, try self.allocator.dupe(u8, role_id));
            try self.user_roles.put(self.allocator, ucopy, list);
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT OR IGNORE INTO " ++ TABLE_USER_ROLES ++ " (user_id, role_id) VALUES (?, ?)",
                &.{ .{ .text = user_id }, .{ .text = role_id } },
            );
        }
    }

    pub fn setGrantOverride(self: *Permissions, perms: ?[]const []const u8) !void {
        if (self.grant_override) |*ov| {
            for (ov.items) |k| self.allocator.free(k);
            ov.deinit(self.allocator);
            self.grant_override = null;
        }
        if (perms) |slice| {
            var list: std.ArrayList([]u8) = .empty;
            for (slice) |p| try list.append(self.allocator, try self.allocator.dupe(u8, p));
            self.grant_override = list;
        }
    }

    /// Computes effective permission keys for `user_id` across direct roles + user-group roles.
    pub fn effectivePermissions(self: *const Permissions, allocator: std.mem.Allocator, user_id: ?[]const u8) ![][]u8 {
        var set: std.StringArrayHashMapUnmanaged(void) = .empty;
        defer set.deinit(allocator);

        if (self.grant_override) |ov| {
            for (ov.items) |k| try set.put(allocator, k, {});
        } else if (user_id) |uid| {
            // Direct user roles
            if (self.user_roles.get(uid)) |rids| {
                for (rids.items) |rid| {
                    if (self.roles.get(rid)) |role| {
                        for (role.permissions.items) |pk| try set.put(allocator, pk, {});
                    }
                }
            }
            // Group-inherited roles
            var git = self.groups.iterator();
            while (git.next()) |ge| {
                if (containsStr(ge.value_ptr.member_ids.items, uid)) {
                    for (ge.value_ptr.role_ids.items) |rid| {
                        if (self.roles.get(rid)) |role| {
                            for (role.permissions.items) |pk| try set.put(allocator, pk, {});
                        }
                    }
                }
            }
        }

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |k| allocator.free(k);
            out.deinit(allocator);
        }
        for (set.keys()) |k| {
            try out.append(allocator, try allocator.dupe(u8, k));
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn effectivePermissionsJson(self: *const Permissions, allocator: std.mem.Allocator, user_id: ?[]const u8) ![]u8 {
        const list = try self.effectivePermissions(allocator, user_id);
        defer {
            for (list) |k| allocator.free(k);
            allocator.free(list);
        }
        var w: std.Io.Writer.Allocating = .init(allocator);
        errdefer w.deinit();
        var jw: std.json.Stringify = .{ .writer = &w.writer };
        try jw.write(list);
        return w.toOwnedSlice();
    }

    /// Evaluates permission check with OR (`a|b`, `a,b`) and wildcards (`*`, `prefix.*`, `prefix:*`).
    pub fn allowed(self: *const Permissions, user_id: ?[]const u8, permission_expr: []const u8) bool {
        const eff = self.effectivePermissions(self.allocator, user_id) catch return false;
        defer {
            for (eff) |k| self.allocator.free(k);
            self.allocator.free(eff);
        }
        if (eff.len == 0) return false;

        var wanted = std.mem.tokenizeAny(u8, permission_expr, "|, ");
        while (wanted.next()) |needle| {
            for (eff) |grant| {
                if (matchesGrant(grant, needle)) return true;
            }
        }
        return false;
    }

    pub fn allowedAll(self: *const Permissions, user_id: ?[]const u8, required: []const []const u8) bool {
        if (required.len == 0) return false;
        for (required) |p| {
            if (!self.allowed(user_id, p)) return false;
        }
        return true;
    }
};

pub fn matchesGrant(grant: []const u8, needle: []const u8) bool {
    if (std.mem.eql(u8, grant, "*") or std.mem.eql(u8, grant, needle)) return true;
    if (std.mem.endsWith(u8, grant, ".*")) {
        return std.mem.startsWith(u8, needle, grant[0 .. grant.len - 1]);
    }
    if (std.mem.endsWith(u8, grant, ":*")) {
        return std.mem.startsWith(u8, needle, grant[0 .. grant.len - 1]);
    }
    return false;
}

fn inferCategory(key: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, key, ".:")) |i| {
        if (i > 0) return key[0..i];
    }
    return "general";
}

fn containsStr(slice: []const []u8, needle: []const u8) bool {
    for (slice) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

test "granular RBAC roles, user groups, wildcards, OR expressions, and 7 SQL tables" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest; // -Dsqlite=false (B5)
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();

    var perms = Permissions.init(allocator);
    defer perms.deinit();
    try perms.attachDb(&conn);

    try perms.define("tasks.view", "View Tasks", "Tasks", "Read board tasks");
    try perms.define("tasks.delete", "Delete Tasks", "Tasks", "Remove board tasks");
    try perms.createRole("lead", "Team Lead", "Manages tasks");
    try perms.setRolePermissions("lead", &.{"tasks.*"});
    try perms.createUserGroup("eng", "Engineering", "Engineering org");
    try perms.assignRoleToGroup("eng", "lead");
    try perms.addUserToGroup("eng", "user-42");

    try std.testing.expect(perms.allowed("user-42", "tasks.view"));
    try std.testing.expect(perms.allowed("user-42", "tasks.delete"));
    try std.testing.expect(perms.allowed("user-42", "billing.pay|tasks.view"));
    try std.testing.expect(!perms.allowed("user-42", "billing.pay"));
    try std.testing.expect(!perms.allowed("guest-99", "tasks.view"));

    try std.testing.expect(conn.hasTable(TABLE_PERMISSIONS));
    try std.testing.expect(conn.hasTable(TABLE_ROLES));
    try std.testing.expect(conn.hasTable(TABLE_GROUPS));
}
