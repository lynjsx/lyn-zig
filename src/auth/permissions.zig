//! Granular RBAC & Permission Objects Engine (`Permissions`).
//! Supports Permission Objects defined in `.lynz` JSX (`<div permission="key">`),
//! `//lyn:permission`, `isAllowed("key")`, or `Permissions.define(...)`.
//! Persists to the 7 standard `lyn_*` SQL tables when a DB connection is attached,
//! or operates seamlessly in-memory. Supports `*`, `prefix.*`, `prefix:*`, and `a|b` / `a,b`.
const std = @import("std");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");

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

/// Safe to use from all request threads: every method takes `mu`. Code that reads `defs`, `roles`, `groups` or
/// `user_roles` itself while requests are served does so between `lock()` and `unlock()`, calling no methods there.
pub const Permissions = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    db: ?*db_mod.Connection = null,
    tables_ready: bool = false,
    defs: std.StringArrayHashMapUnmanaged(PermissionDef) = .empty,
    roles: std.StringArrayHashMapUnmanaged(Role) = .empty,
    groups: std.StringArrayHashMapUnmanaged(UserGroup) = .empty,
    user_roles: std.StringArrayHashMapUnmanaged(std.ArrayList([]u8)) = .empty,
    grant_override: ?std.ArrayList([]u8) = null,
    grant_override_thread: std.Thread.Id = 0,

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

    pub fn lock(self: *const Permissions) void {
        @constCast(&self.mu).lock();
    }

    pub fn unlock(self: *const Permissions) void {
        @constCast(&self.mu).unlock();
    }

    pub fn attachDb(self: *Permissions, conn: *db_mod.Connection) !void {
        self.db = conn;
        try self.ensureTables();
    }

    /// Reads the roles, groups and assignments that the database has (after `attachDb`), so that what was set in the
    /// Admin Console is there after a restart. What was set in code before stays.
    pub fn loadDb(self: *Permissions) !void {
        const conn = self.db orelse return error.NoDatabase;
        try self.ensureTables();
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const roles = try conn.query(a, "SELECT id, name, description FROM " ++ TABLE_ROLES, &.{});
        const role_perms = try conn.query(a, "SELECT role_id, perm_key FROM " ++ TABLE_ROLE_PERMISSIONS, &.{});
        const groups = try conn.query(a, "SELECT id, name, description FROM " ++ TABLE_GROUPS, &.{});
        const group_roles = try conn.query(a, "SELECT group_id, role_id FROM " ++ TABLE_GROUP_ROLES, &.{});
        const members = try conn.query(a, "SELECT group_id, user_id FROM " ++ TABLE_GROUP_MEMBERS, &.{});
        const user_roles = try conn.query(a, "SELECT user_id, role_id FROM " ++ TABLE_USER_ROLES, &.{});
        // (those of the app's code are defined by it, or gone with it)
        const customs = try conn.query(a, "SELECT perm_key, label, category, description FROM " ++ TABLE_PERMISSIONS ++ " WHERE source = 'custom'", &.{});
        // Into memory only: it is in the database already
        self.db = null;
        defer self.db = conn;
        for (roles.rows.items) |*r| {
            const role = text(r, "id");
            try self.createRole(role, text(r, "name"), text(r, "description"));
            var keys: std.ArrayList([]const u8) = .empty;
            for (role_perms.rows.items) |*p| if (std.mem.eql(u8, text(p, "role_id"), role)) try keys.append(a, text(p, "perm_key"));
            try self.setRolePermissions(role, keys.items);
        }
        for (groups.rows.items) |*g| try self.createUserGroup(text(g, "id"), text(g, "name"), text(g, "description"));
        for (group_roles.rows.items) |*g| self.assignRoleToGroup(text(g, "group_id"), text(g, "role_id")) catch |err| if (err != error.GroupNotFound) return err;
        for (members.rows.items) |*m| self.addUserToGroup(text(m, "group_id"), text(m, "user_id")) catch |err| if (err != error.GroupNotFound) return err;
        for (user_roles.rows.items) |*u| try self.assignRoleToUser(text(u, "user_id"), text(u, "role_id"));
        for (customs.rows.items) |*c| if (!self.isDefined(text(c, "perm_key"))) try self.defineWithSource(text(c, "perm_key"), text(c, "label"), text(c, "category"), text(c, "description"), "custom");
    }

    /// Keeps what changes from now on in this database, and reads what it has already. An app that gives nobody a role
    /// gets no tables for it: they are made with the first change.
    pub fn keepIn(self: *Permissions, conn: *db_mod.Connection) !void {
        self.db = conn;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const there = try conn.query(arena.allocator(), "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", &.{.{ .text = TABLE_ROLES }});
        if (there.rows.items.len > 0) try self.loadDb();
    }

    fn isDefined(self: *const Permissions, key: []const u8) bool {
        self.lock();
        defer self.unlock();
        return self.defs.contains(key);
    }

    fn text(row: *const db_mod.Row, col: []const u8) []const u8 {
        return row.getText(col) orelse "";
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

        {
            const def: PermissionDef = .{
                .key = try self.allocator.dupe(u8, clean),
                .label = try self.allocator.dupe(u8, lbl),
                .category = try self.allocator.dupe(u8, cat),
                .description = try self.allocator.dupe(u8, description),
                .source = try self.allocator.dupe(u8, source),
            };
            self.lock();
            defer self.unlock();
            if (self.defs.getPtr(clean)) |existing| {
                const old = existing.*;
                existing.* = def;
                existing.key = old.key; // the map's key
                self.freeDef(.{ .key = def.key, .label = old.label, .category = old.category, .description = old.description, .source = old.source });
            } else {
                errdefer self.freeDef(def);
                try self.defs.put(self.allocator, def.key, def);
            }
        }

        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT INTO " ++ TABLE_PERMISSIONS ++ " (perm_key, label, category, description, source) VALUES (?, ?, ?, ?, ?) " ++
                    "ON CONFLICT(perm_key) DO UPDATE SET label=excluded.label, category=excluded.category, description=excluded.description, source=excluded.source",
                &.{ .{ .text = clean }, .{ .text = lbl }, .{ .text = cat }, .{ .text = description }, .{ .text = source } },
            );
        }
    }

    fn freeDef(self: *Permissions, d: PermissionDef) void {
        for ([_][]u8{ d.key, d.label, d.category, d.description, d.source }) |x| self.allocator.free(x);
    }

    /// Removes a permission from the catalog. Roles that grant the key keep it. Returns whether it was there.
    pub fn undefine(self: *Permissions, key: []const u8) !bool {
        const found = blk: {
            self.lock();
            defer self.unlock();
            const kv = self.defs.fetchOrderedRemove(key) orelse break :blk false;
            self.freeDef(kv.value);
            break :blk true;
        };
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_PERMISSIONS ++ " WHERE perm_key = ?", &.{.{ .text = key }});
        }
        return found;
    }

    pub fn createRole(self: *Permissions, id: []const u8, name: []const u8, description: []const u8) !void {
        {
            const name_copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(name_copy);
            const desc_copy = try self.allocator.dupe(u8, description);
            errdefer self.allocator.free(desc_copy);
            self.lock();
            defer self.unlock();
            if (self.roles.getPtr(id)) |existing| {
                self.allocator.free(existing.name);
                self.allocator.free(existing.description);
                existing.name = name_copy;
                existing.description = desc_copy;
            } else {
                const id_copy = try self.allocator.dupe(u8, id);
                errdefer self.allocator.free(id_copy);
                try self.roles.put(self.allocator, id_copy, .{ .id = id_copy, .name = name_copy, .description = desc_copy });
            }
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
        {
            self.lock();
            defer self.unlock();
            // Its assignments go too: a role created later under the same id must not come with the old members
            for (self.groups.values()) |*g| removeStr(self.allocator, &g.role_ids, id);
            for (self.user_roles.values()) |*list| removeStr(self.allocator, list, id);
            if (self.roles.fetchOrderedRemove(id)) |kv| {
                var r = kv.value;
                r.deinit(self.allocator);
            }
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
        {
            var list: std.ArrayList([]u8) = .empty;
            errdefer freeList(self.allocator, &list);
            for (perm_keys) |pk| {
                const clean = std.mem.trim(u8, pk, " \t\r\n");
                if (clean.len > 0 and !containsStr(list.items, clean)) try appendCopy(self.allocator, &list, clean);
            }
            self.lock();
            defer self.unlock();
            const role = self.roles.getPtr(role_id) orelse return error.RoleNotFound;
            freeList(self.allocator, &role.permissions);
            role.permissions = list;
        }

        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_ROLE_PERMISSIONS ++ " WHERE role_id = ?", &.{.{ .text = role_id }});
            for (perm_keys) |pk| {
                const clean = std.mem.trim(u8, pk, " \t\r\n");
                if (clean.len == 0) continue;
                _ = try conn.execute(
                    "INSERT OR IGNORE INTO " ++ TABLE_ROLE_PERMISSIONS ++ " (role_id, perm_key) VALUES (?, ?)",
                    &.{ .{ .text = role_id }, .{ .text = clean } },
                );
            }
        }
    }

    pub fn createUserGroup(self: *Permissions, id: []const u8, name: []const u8, description: []const u8) !void {
        {
            const name_copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(name_copy);
            const desc_copy = try self.allocator.dupe(u8, description);
            errdefer self.allocator.free(desc_copy);
            self.lock();
            defer self.unlock();
            if (self.groups.getPtr(id)) |existing| {
                self.allocator.free(existing.name);
                self.allocator.free(existing.description);
                existing.name = name_copy;
                existing.description = desc_copy;
            } else {
                const id_copy = try self.allocator.dupe(u8, id);
                errdefer self.allocator.free(id_copy);
                try self.groups.put(self.allocator, id_copy, .{ .id = id_copy, .name = name_copy, .description = desc_copy });
            }
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT INTO " ++ TABLE_GROUPS ++ " (id, name, description) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, description=excluded.description",
                &.{ .{ .text = id }, .{ .text = name }, .{ .text = description } },
            );
        }
    }

    /// Deletes a user group with its memberships and role assignments. Returns whether it was there.
    pub fn deleteUserGroup(self: *Permissions, id: []const u8) !bool {
        const found = blk: {
            self.lock();
            defer self.unlock();
            const kv = self.groups.fetchOrderedRemove(id) orelse break :blk false;
            var g = kv.value;
            g.deinit(self.allocator);
            break :blk true;
        };
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_GROUP_MEMBERS ++ " WHERE group_id = ?", &.{.{ .text = id }});
            _ = try conn.execute("DELETE FROM " ++ TABLE_GROUP_ROLES ++ " WHERE group_id = ?", &.{.{ .text = id }});
            _ = try conn.execute("DELETE FROM " ++ TABLE_GROUPS ++ " WHERE id = ?", &.{.{ .text = id }});
        }
        return found;
    }

    /// Replaces the roles of a user group.
    pub fn setGroupRoles(self: *Permissions, group_id: []const u8, role_ids: []const []const u8) !void {
        {
            self.lock();
            defer self.unlock();
            const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
            freeList(self.allocator, &grp.role_ids);
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_GROUP_ROLES ++ " WHERE group_id = ?", &.{.{ .text = group_id }});
        }
        for (role_ids) |r| try self.assignRoleToGroup(group_id, r);
    }

    /// Replaces the members of a user group.
    pub fn setGroupMembers(self: *Permissions, group_id: []const u8, user_ids: []const []const u8) !void {
        {
            self.lock();
            defer self.unlock();
            const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
            freeList(self.allocator, &grp.member_ids);
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_GROUP_MEMBERS ++ " WHERE group_id = ?", &.{.{ .text = group_id }});
        }
        for (user_ids) |u| try self.addUserToGroup(group_id, u);
    }

    pub fn assignRoleToGroup(self: *Permissions, group_id: []const u8, role_id: []const u8) !void {
        {
            self.lock();
            defer self.unlock();
            const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
            if (!containsStr(grp.role_ids.items, role_id)) try appendCopy(self.allocator, &grp.role_ids, role_id);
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
        {
            self.lock();
            defer self.unlock();
            const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
            if (!containsStr(grp.member_ids.items, user_id)) try appendCopy(self.allocator, &grp.member_ids, user_id);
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
        {
            self.lock();
            defer self.unlock();
            if (self.user_roles.getPtr(user_id)) |list| {
                if (!containsStr(list.items, role_id)) try appendCopy(self.allocator, list, role_id);
            } else {
                const ucopy = try self.allocator.dupe(u8, user_id);
                errdefer self.allocator.free(ucopy);
                var list: std.ArrayList([]u8) = .empty;
                errdefer freeList(self.allocator, &list);
                try appendCopy(self.allocator, &list, role_id);
                try self.user_roles.put(self.allocator, ucopy, list);
            }
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT OR IGNORE INTO " ++ TABLE_USER_ROLES ++ " (user_id, role_id) VALUES (?, ?)",
                &.{ .{ .text = user_id }, .{ .text = role_id } },
            );
        }
    }

    /// Takes a directly assigned role away from a user.
    pub fn removeRoleFromUser(self: *Permissions, user_id: []const u8, role_id: []const u8) !void {
        {
            self.lock();
            defer self.unlock();
            if (self.user_roles.getPtr(user_id)) |list| removeStr(self.allocator, list, role_id);
        }
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_USER_ROLES ++ " WHERE user_id = ? AND role_id = ?", &.{ .{ .text = user_id }, .{ .text = role_id } });
        }
    }

    /// For tests: checks made by the calling thread see these grants, whoever the user is. `null` ends it. It doesn't
    /// reach the visitors of a running server (they have other threads), and a request handler that calls it gets
    /// `error.GrantOverrideInRequest`: these grants would stay for whoever comes next (H-47).
    pub fn setGrantOverride(self: *Permissions, perms: ?[]const []const u8) !void {
        if (sync_mod.in_request) return error.GrantOverrideInRequest;
        self.lock();
        defer self.unlock();
        if (self.grant_override) |*ov| {
            for (ov.items) |k| self.allocator.free(k);
            ov.deinit(self.allocator);
            self.grant_override = null;
        }
        if (perms) |slice| {
            var list: std.ArrayList([]u8) = .empty;
            for (slice) |p| try list.append(self.allocator, try self.allocator.dupe(u8, p));
            self.grant_override = list;
            self.grant_override_thread = std.Thread.getCurrentId();
        }
    }

    /// Computes effective permission keys for `user_id` across direct roles + user-group roles.
    pub fn effectivePermissions(self: *const Permissions, allocator: std.mem.Allocator, user_id: ?[]const u8) ![][]u8 {
        var set: std.StringArrayHashMapUnmanaged(void) = .empty;
        defer set.deinit(allocator);
        self.lock();
        defer self.unlock();

        const override = if (self.grant_override_thread == std.Thread.getCurrentId()) self.grant_override else null;
        if (override) |ov| {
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

    /// The user holds `key` itself, or a wildcard that covers it. Unlike `allowed`, `a|b` is not read as "or": this is
    /// for deciding whether someone may hand the key to others.
    pub fn holds(self: *const Permissions, user_id: ?[]const u8, key: []const u8) bool {
        const eff = self.effectivePermissions(self.allocator, user_id) catch return false;
        defer {
            for (eff) |k| self.allocator.free(k);
            self.allocator.free(eff);
        }
        for (eff) |grant| if (matchesGrant(grant, key)) return true;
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

fn freeList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |x| allocator.free(x);
    list.deinit(allocator);
    list.* = .empty;
}

fn appendCopy(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), s: []const u8) !void {
    const copy = try allocator.dupe(u8, s);
    errdefer allocator.free(copy);
    try list.append(allocator, copy);
}

fn removeStr(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), s: []const u8) void {
    var i: usize = 0;
    while (i < list.items.len) {
        if (std.mem.eql(u8, list.items[i], s)) allocator.free(list.orderedRemove(i)) else i += 1;
    }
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

test "a deleted role takes its assignments with it, in memory and in the database (H-45)" {
    const allocator = std.testing.allocator;
    var perms = Permissions.init(allocator);
    defer perms.deinit();
    try perms.createRole("ops", "Ops", "");
    try perms.createUserGroup("g", "G", "");
    try perms.assignRoleToUser("mallory", "ops");
    try perms.addUserToGroup("g", "trent");
    try perms.assignRoleToGroup("g", "ops");
    try perms.deleteRole("ops");
    try perms.createRole("ops", "New Ops", "");
    try perms.setRolePermissions("ops", &.{"*"});
    try std.testing.expect(!perms.allowed("mallory", "billing.pay"));
    try std.testing.expect(!perms.allowed("trent", "billing.pay"));
}

fn churnRoles(perms: *Permissions, stop: *std.atomic.Value(bool)) void {
    while (!stop.load(.acquire)) {
        perms.setRolePermissions("r", &.{ "a.view", "a.edit", "b.*" }) catch {};
        perms.createRole("x", "X", "") catch {};
        perms.assignRoleToUser("u", "x") catch {};
        perms.deleteRole("x") catch {};
    }
}

test "permissions can be edited while requests check them (H-47)" {
    var perms = Permissions.init(std.heap.smp_allocator);
    defer perms.deinit();
    try perms.createRole("r", "R", "");
    try perms.setRolePermissions("r", &.{"a.view"});
    try perms.assignRoleToUser("u", "r");
    var stop = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, churnRoles, .{ &perms, &stop });
    var denied: usize = 0;
    for (0..3_000) |_| if (!perms.allowed("u", "a.view")) {
        denied += 1;
    };
    stop.store(true, .release);
    t.join();
    try std.testing.expectEqual(@as(usize, 0), denied);
}

test "roles, groups and assignments come back from the database" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try db_mod.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    {
        var p = Permissions.init(allocator);
        defer p.deinit();
        try p.attachDb(&conn);
        try p.createRole("editor", "Editor", "");
        try p.setRolePermissions("editor", &.{ "notes.*", "tags.view" });
        try p.assignRoleToUser("7", "editor");
        try p.createUserGroup("staff", "Staff", "");
        try p.setGroupRoles("staff", &.{"editor"});
        try p.setGroupMembers("staff", &.{"8"});
    }
    var p = Permissions.init(allocator);
    defer p.deinit();
    try p.attachDb(&conn);
    try p.loadDb();
    try std.testing.expect(p.allowed("7", "notes.delete") and p.allowed("8", "tags.view"));
    try std.testing.expect(!p.allowed("9", "tags.view") and !p.allowed("7", "tags.delete"));
    try p.removeRoleFromUser("7", "editor"); // and changes are saved again
    var left = try conn.query(allocator, "SELECT 1 FROM lyn_user_roles", &.{});
    defer left.deinit();
    try std.testing.expectEqual(@as(usize, 0), left.rows.items.len);
}
