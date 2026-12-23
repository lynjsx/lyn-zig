//! Granular RBAC & Permission Objects Engine (`Permissions`).
//! Supports Permission Objects defined in `.lynz` JSX (`<div permission="key">`),
//! `//lyn:permission`, `isAllowed("key")`, or `Permissions.define(...)`.
//! Persists to the 7 standard `lyn_*` SQL tables when a DB connection is attached,
//! or operates seamlessly in-memory. Supports `*`, `prefix.*`, `prefix:*`, and `a|b` / `a,b`.
const std = @import("std");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const trace = @import("../core/trace.zig");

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
///
/// With a database, a change is saved first, all of it or nothing, and only then counts here: when it can't be saved,
/// nothing changes. No lock is held while it is saved.
///
/// Several processes can have one database: what another one changed counts here at the next check (`refresh`).
pub const Permissions = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    db: ?*db_mod.Connection = null,
    tables_ready: bool = false,
    defs: std.StringArrayHashMapUnmanaged(PermissionDef) = .empty,
    roles: std.StringArrayHashMapUnmanaged(Role) = .empty,
    groups: std.StringArrayHashMapUnmanaged(UserGroup) = .empty,
    user_roles: std.StringArrayHashMapUnmanaged(std.ArrayList([]u8)) = .empty,
    /// What the app's code made before there was a database. The database doesn't have it, so it stays when the rest is
    /// read again.
    base: ?*Permissions = null,
    /// What the app's setup saved in the database: another file that is put in its place gets it too (`giveAgain`).
    given: ?*Permissions = null,
    recording: bool = false,
    /// The roles, groups and assignments are the database's: they are read again when they have changed there.
    follows: bool = false,
    seen: db_mod.Connection.Version = .{},
    seen_at: u64 = 0,
    /// When it was last said that they can't be read
    said_at: std.atomic.Value(u64) = .init(0),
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

        inline for (.{ self.base, self.given }) |other| if (other) |b| {
            b.deinit();
            self.allocator.destroy(b);
        };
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
        if (self.db == null) try self.keepBase();
        self.db = conn;
        try self.ensureTables();
    }

    fn keepBase(self: *Permissions) !void {
        if (self.base != null) return;
        const b = try self.allocator.create(Permissions);
        b.* = .init(self.allocator);
        errdefer {
            b.deinit();
            self.allocator.destroy(b);
        }
        try b.copyFrom(self);
        self.base = b;
    }

    fn copyFrom(self: *Permissions, other: *const Permissions) !void {
        other.lock();
        defer other.unlock();
        for (other.roles.values()) |*r| try self.keepRole(r.id, r.name, r.description, r.permissions.items);
        for (other.groups.values()) |*g| try self.keepGroup(g.id, g.name, g.description, g.role_ids.items, g.member_ids.items);
        for (other.user_roles.keys(), other.user_roles.values()) |uid, list| for (list.items) |rid| try self.keepUserRole(uid, rid);
    }

    /// How long a change by another process may not count here, when it can't be asked for because another thread is using
    /// the connection. (Otherwise it counts at once.)
    const most_behind_us = 2 * std.time.us_per_s;

    /// Reads the roles, groups and assignments again if they have changed in the database: another process took a role away,
    /// or a statement of the app's own did. Every check does this first. An error when they can't be read: nobody knows
    /// then who may do what, so the checks say no.
    pub fn refresh(self: *const Permissions) !void {
        const s = @constCast(self);
        s.lock();
        const following = if (s.follows) s.db else null;
        const seen = s.seen;
        const late = trace.microseconds() -| s.seen_at > most_behind_us;
        s.unlock();
        const conn = following orelse return;
        s.readAgain(conn, seen, late) catch |err| {
            const now = trace.microseconds();
            const said = s.said_at.load(.monotonic);
            if (said == 0 or now -| said > std.time.us_per_min) {
                s.said_at.store(@max(now, 1), .monotonic);
                std.log.warn("roles and permissions can't be read, so nobody has any: {f}", .{db_mod.named(err)});
            }
            return err;
        };
    }

    fn readAgain(self: *Permissions, conn: *db_mod.Connection, seen: db_mod.Connection.Version, wait: bool) !void {
        // (first, so that a change in between is found the next time)
        const version = try conn.accessVersion(wait) orelse return;
        if (std.meta.eql(version, seen)) {
            self.lock();
            defer self.unlock();
            self.seen_at = trace.microseconds();
            return;
        }
        // Not among the statements of the page that asks
        const traced = trace.current;
        trace.current = null;
        defer trace.current = traced;
        var next = Permissions.init(self.allocator);
        defer next.deinit(); // (what was here before)
        if (self.base) |b| try next.copyFrom(b);
        if (version.file != seen.file) self.tables_ready = false;
        if (try conn.tableExists(TABLE_ROLES)) {
            try self.ensureTables();
            try next.load(conn);
        }
        self.lock();
        defer self.unlock();
        try self.defs.ensureUnusedCapacity(self.allocator, next.defs.count());
        var i = self.defs.count();
        while (i > 0) {
            i -= 1;
            const d = self.defs.values()[i];
            if (!std.mem.eql(u8, d.source, "custom") or next.defs.contains(d.key)) continue;
            self.defs.orderedRemoveAt(i);
            self.freeDef(d);
        }
        while (next.defs.pop()) |kv| {
            if (self.defs.contains(kv.key)) next.freeDef(kv.value) else self.defs.putAssumeCapacity(kv.key, kv.value);
        }
        std.mem.swap(@TypeOf(self.roles), &self.roles, &next.roles);
        std.mem.swap(@TypeOf(self.groups), &self.groups, &next.groups);
        std.mem.swap(@TypeOf(self.user_roles), &self.user_roles, &next.user_roles);
        self.seen = version;
        self.seen_at = trace.microseconds();
    }

    /// From now on the database's word counts, as it is there now and whenever it changes.
    fn follow(self: *Permissions, conn: *db_mod.Connection) !void {
        self.seen = try conn.accessVersion(true) orelse .{};
        self.seen_at = trace.microseconds();
        self.follows = true;
    }

    /// Reads the roles, groups and assignments that the database has (after `attachDb`), so that what was set in the
    /// Admin Console is there after a restart. What was set in code before stays. A row for a role or a group that isn't
    /// there (of an earlier version, or written by hand) counts for nobody.
    pub fn loadDb(self: *Permissions) !void {
        const conn = self.db orelse return error.NoDatabase;
        try self.keepBase();
        try self.ensureTables();
        const before = try conn.accessVersion(true) orelse db_mod.Connection.Version{};
        try self.load(conn);
        try self.follow(conn);
        self.seen = before; // (what came while it was read is found at the next check)
    }

    fn load(self: *Permissions, conn: *db_mod.Connection) !void {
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
        for (roles.rows.items) |*r| {
            const role = text(r, "id");
            var keys: std.ArrayList([]const u8) = .empty;
            for (role_perms.rows.items) |*p| if (std.mem.eql(u8, text(p, "role_id"), role)) try keys.append(a, text(p, "perm_key"));
            try self.keepRole(role, text(r, "name"), text(r, "description"), keys.items);
        }
        for (groups.rows.items) |*g| try self.keepGroup(text(g, "id"), text(g, "name"), text(g, "description"), null, null);
        for (group_roles.rows.items) |*g| if (self.hasRole(text(g, "role_id"))) self.keepInGroup("role_ids", text(g, "group_id"), text(g, "role_id")) catch |err| if (err != error.GroupNotFound) return err;
        for (members.rows.items) |*m| self.keepInGroup("member_ids", text(m, "group_id"), text(m, "user_id")) catch |err| if (err != error.GroupNotFound) return err;
        for (user_roles.rows.items) |*u| if (self.hasRole(text(u, "role_id"))) try self.keepUserRole(text(u, "user_id"), text(u, "role_id"));
        for (customs.rows.items) |*c| if (!self.isDefined(text(c, "perm_key"))) try self.keepDef(text(c, "perm_key"), text(c, "label"), text(c, "category"), text(c, "description"), "custom");
    }

    /// From here on the app's setup says what must be in the database at each start, up to `endRecord`.
    pub fn record(self: *Permissions) !void {
        if (self.given == null) {
            const g = try self.allocator.create(Permissions);
            g.* = .init(self.allocator);
            self.given = g;
        }
        self.recording = true;
    }

    pub fn endRecord(self: *Permissions) void {
        self.recording = false;
    }

    fn noted(self: *Permissions) ?*Permissions {
        return if (self.recording) self.given else null;
    }

    /// The database is another file now: what the setup saved goes there too, as it would after a restart.
    pub fn giveAgain(self: *Permissions) !void {
        const g = self.given orelse return;
        if (g.roles.count() + g.groups.count() + g.user_roles.count() == 0) return;
        self.tables_ready = false;
        for (g.roles.values()) |*r| try self.saveRole(r.id, r.name, r.description, r.permissions.items);
        for (g.groups.values()) |*x| try self.saveUserGroup(x.id, x.name, x.description, x.role_ids.items, x.member_ids.items);
        for (g.user_roles.keys(), g.user_roles.values()) |uid, list| for (list.items) |rid| try self.assignRoleToUser(uid, rid);
    }

    /// How many roles and groups there are, in the order they were made.
    pub const Count = struct { roles: usize = 0, groups: usize = 0 };

    pub fn count(self: *const Permissions) Count {
        self.lock();
        defer self.unlock();
        return .{ .roles = self.roles.count(), .groups = self.groups.count() };
    }

    /// For a database that was away while the app's setup ran: does then what `attachDb` and `loadDb` would have done where
    /// the setup asked for it. The roles and groups that it made after that place, from `from` up to `to`, go to the
    /// database as they are here; for those before it the database has the last word.
    pub fn catchUp(self: *Permissions, conn: *db_mod.Connection, from: Count, to: Count) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var roles: std.ArrayList(Role) = .empty;
        var groups: std.ArrayList(UserGroup) = .empty;
        var given: std.ArrayList([2][]u8) = .empty;
        {
            self.lock();
            defer self.unlock();
            for (self.roles.values()[@min(from.roles, self.roles.count())..@min(to.roles, self.roles.count())]) |*r| {
                try roles.append(a, .{ .id = try a.dupe(u8, r.id), .name = try a.dupe(u8, r.name), .description = try a.dupe(u8, r.description), .permissions = try copyOf(a, r.permissions.items) });
            }
            for (self.groups.values()[@min(from.groups, self.groups.count())..@min(to.groups, self.groups.count())]) |*g| {
                try groups.append(a, .{ .id = try a.dupe(u8, g.id), .name = try a.dupe(u8, g.name), .description = try a.dupe(u8, g.description), .role_ids = try copyOf(a, g.role_ids.items), .member_ids = try copyOf(a, g.member_ids.items) });
            }
            for (self.user_roles.keys(), self.user_roles.values()) |uid, list| for (list.items) |rid| try given.append(a, .{ try a.dupe(u8, uid), try a.dupe(u8, rid) });
        }
        // What isn't saved here is all that stays without the database
        var rest = try self.allocator.create(Permissions);
        rest.* = .init(self.allocator);
        errdefer {
            rest.deinit();
            self.allocator.destroy(rest);
        }
        try rest.copyFrom(self);
        for (roles.items) |*r| try rest.deleteRole(r.id);
        for (groups.items) |*g| _ = try rest.deleteUserGroup(g.id);
        for (given.items) |x| try rest.removeRoleFromUser(x[0], x[1]);
        try makeTables(conn);
        try self.load(conn);
        try conn.begin(true);
        errdefer conn.rollback() catch {};
        for (roles.items) |*r| {
            try storeRole(conn, r.id, r.name, r.description, r.permissions.items);
            try self.keepRole(r.id, r.name, r.description, r.permissions.items);
        }
        for (groups.items) |*g| {
            try storeGroup(conn, g.id, g.name, g.description, g.role_ids.items, g.member_ids.items);
            try self.keepGroup(g.id, g.name, g.description, g.role_ids.items, g.member_ids.items);
        }
        for (given.items) |x| try storePair(conn, TABLE_USER_ROLES, "user_id, role_id", x[0], x[1]);
        try conn.commit();
        self.db = conn;
        self.tables_ready = true;
        if (self.base) |b| {
            b.deinit();
            self.allocator.destroy(b);
        }
        self.base = rest;
        self.follow(conn) catch self.followLater();
    }

    /// (What was committed counts, whatever comes after it.)
    fn followLater(self: *Permissions) void {
        self.seen = .{ .data = -1 };
        self.follows = true;
    }

    fn copyOf(a: std.mem.Allocator, items: []const []u8) !std.ArrayList([]u8) {
        var out: std.ArrayList([]u8) = .empty;
        for (items) |x| try appendCopy(a, &out, x);
        return out;
    }

    /// Keeps what changes from now on in this database, and reads what it has already. An app that gives nobody a role
    /// gets no tables for it: they are made with the first change.
    pub fn keepIn(self: *Permissions, conn: *db_mod.Connection) !void {
        if (self.db == null) try self.keepBase();
        self.db = conn;
        if (try conn.tableExists(TABLE_ROLES)) try self.loadDb() else try self.follow(conn);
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
        try makeTables(conn);
        // (in a transaction they may be gone again)
        self.tables_ready = !conn.inTransaction();
    }

    fn makeTables(conn: *db_mod.Connection) !void {
        const tables = .{
            .{ TABLE_PERMISSIONS, "perm_key TEXT PRIMARY KEY, label TEXT NOT NULL, category TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', source TEXT NOT NULL DEFAULT 'code'" },
            .{ TABLE_ROLES, "id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT ''" },
            .{ TABLE_ROLE_PERMISSIONS, "role_id TEXT NOT NULL, perm_key TEXT NOT NULL, PRIMARY KEY(role_id, perm_key)" },
            .{ TABLE_GROUPS, "id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT ''" },
            .{ TABLE_GROUP_MEMBERS, "group_id TEXT NOT NULL, user_id TEXT NOT NULL, PRIMARY KEY(group_id, user_id)" },
            .{ TABLE_GROUP_ROLES, "group_id TEXT NOT NULL, role_id TEXT NOT NULL, PRIMARY KEY(group_id, role_id)" },
            .{ TABLE_USER_ROLES, "user_id TEXT NOT NULL, role_id TEXT NOT NULL, PRIMARY KEY(user_id, role_id)" },
        };
        inline for (tables) |t| try conn.exec("CREATE TABLE IF NOT EXISTS " ++ t[0] ++ " (" ++ t[1] ++ ")");
    }

    /// The database, in a transaction for one change. Null without one. The caller commits, or rolls back.
    fn saving(self: *Permissions) !?*db_mod.Connection {
        const conn = self.db orelse return null;
        try self.ensureTables();
        try conn.begin(true);
        return conn;
    }

    pub fn define(self: *Permissions, key: []const u8, label: []const u8, category: []const u8, description: []const u8) !void {
        return self.defineWithSource(key, label, category, description, "code");
    }

    pub fn defineWithSource(self: *Permissions, key: []const u8, label: []const u8, category: []const u8, description: []const u8, source: []const u8) !void {
        const clean = std.mem.trim(u8, key, " \t\r\n");
        if (clean.len == 0) return error.EmptyPermissionKey;

        const lbl = if (label.len > 0) label else clean;
        const cat = if (category.len > 0) category else inferCategory(clean);

        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute(
                "INSERT INTO " ++ TABLE_PERMISSIONS ++ " (perm_key, label, category, description, source) VALUES (?, ?, ?, ?, ?) " ++
                    "ON CONFLICT(perm_key) DO UPDATE SET label=excluded.label, category=excluded.category, description=excluded.description, source=excluded.source",
                &.{ .{ .text = clean }, .{ .text = lbl }, .{ .text = cat }, .{ .text = description }, .{ .text = source } },
            );
        }
        try self.keepDef(clean, lbl, cat, description, source);
    }

    fn keepDef(self: *Permissions, key: []const u8, label: []const u8, category: []const u8, description: []const u8, source: []const u8) !void {
        var def: PermissionDef = .{ .key = &.{}, .label = &.{}, .category = &.{}, .description = &.{}, .source = &.{} };
        errdefer self.freeDef(def);
        def.key = try self.allocator.dupe(u8, key);
        def.label = try self.allocator.dupe(u8, label);
        def.category = try self.allocator.dupe(u8, category);
        def.description = try self.allocator.dupe(u8, description);
        def.source = try self.allocator.dupe(u8, source);
        self.lock();
        defer self.unlock();
        const existing = self.defs.getPtr(key) orelse return self.defs.put(self.allocator, def.key, def);
        const old = existing.*;
        existing.* = def;
        existing.key = old.key; // the map's key
        self.freeDef(.{ .key = def.key, .label = old.label, .category = old.category, .description = old.description, .source = old.source });
    }

    fn freeDef(self: *Permissions, d: PermissionDef) void {
        for ([_][]u8{ d.key, d.label, d.category, d.description, d.source }) |x| self.allocator.free(x);
    }

    /// Removes a permission from the catalog. Roles that grant the key keep it. Returns whether it was there.
    pub fn undefine(self: *Permissions, key: []const u8) !bool {
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_PERMISSIONS ++ " WHERE perm_key = ?", &.{.{ .text = key }});
        }
        self.lock();
        defer self.unlock();
        const kv = self.defs.fetchOrderedRemove(key) orelse return false;
        self.freeDef(kv.value);
        return true;
    }

    fn hasRole(self: *const Permissions, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        return self.roles.contains(id);
    }

    fn hasGroup(self: *const Permissions, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        return self.groups.contains(id);
    }

    /// Makes a role, or gives the one that has this id another name and description.
    pub fn createRole(self: *Permissions, id: []const u8, name: []const u8, description: []const u8) !void {
        return self.saveRole(id, name, description, null);
    }

    /// The same in one with the permissions that the role grants, unless `perm_keys` is null: those stay then.
    pub fn saveRole(self: *Permissions, id: []const u8, name: []const u8, description: []const u8, perm_keys: ?[]const []const u8) !void {
        if (try self.saving()) |conn| {
            errdefer conn.rollback() catch {};
            if (!try isStored(conn, TABLE_ROLES, id)) try self.dropLoose(conn, id);
            try storeRole(conn, id, name, description, perm_keys);
            try conn.commit();
        }
        if (self.base) |b| if (b.hasRole(id)) try b.keepRole(id, name, description, perm_keys);
        if (self.noted()) |g| try g.keepRole(id, name, description, perm_keys);
        try self.keepRole(id, name, description, perm_keys);
    }

    fn storeRole(conn: *db_mod.Connection, id: []const u8, name: []const u8, description: []const u8, perm_keys: ?[]const []const u8) !void {
        _ = try conn.execute(
            "INSERT INTO " ++ TABLE_ROLES ++ " (id, name, description) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, description=excluded.description",
            &.{ .{ .text = id }, .{ .text = name }, .{ .text = description } },
        );
        if (perm_keys) |keys| try storeList(conn, TABLE_ROLE_PERMISSIONS, "role_id", "perm_key", id, keys);
    }

    fn isStored(conn: *db_mod.Connection, comptime table: []const u8, id: []const u8) !bool {
        var res = try conn.query(conn.allocator, "SELECT 1 FROM " ++ table ++ " WHERE id = ?", &.{.{ .text = id }});
        defer res.deinit();
        return res.rows.items.len > 0;
    }

    /// Rows of a role that isn't there: a new one under this id must not come with them (H-45). What the app's code gave
    /// somebody before it made the role stays.
    fn dropLoose(self: *Permissions, conn: *db_mod.Connection, role_id: []const u8) !void {
        inline for (.{ TABLE_ROLE_PERMISSIONS, TABLE_GROUP_ROLES, TABLE_USER_ROLES }) |t| {
            _ = try conn.execute("DELETE FROM " ++ t ++ " WHERE role_id = ?", &.{.{ .text = role_id }});
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var groups: std.ArrayList([]u8) = .empty;
        var users: std.ArrayList([]u8) = .empty;
        {
            self.lock();
            defer self.unlock();
            for (self.groups.values()) |*g| if (containsStr(g.role_ids.items, role_id)) try appendCopy(a, &groups, g.id);
            for (self.user_roles.keys(), self.user_roles.values()) |uid, list| if (containsStr(list.items, role_id)) try appendCopy(a, &users, uid);
        }
        for (groups.items) |g| try storePair(conn, TABLE_GROUP_ROLES, "group_id, role_id", g, role_id);
        for (users.items) |u| try storePair(conn, TABLE_USER_ROLES, "user_id, role_id", u, role_id);
    }

    fn storePair(conn: *db_mod.Connection, comptime table: []const u8, comptime columns: []const u8, x: []const u8, y: []const u8) !void {
        _ = try conn.execute("INSERT OR IGNORE INTO " ++ table ++ " (" ++ columns ++ ") VALUES (?, ?)", &.{ .{ .text = x }, .{ .text = y } });
    }

    /// The rows of one role or group, instead of those it had.
    fn storeList(conn: *db_mod.Connection, comptime table: []const u8, comptime key: []const u8, comptime column: []const u8, id: []const u8, items: []const []const u8) !void {
        _ = try conn.execute("DELETE FROM " ++ table ++ " WHERE " ++ key ++ " = ?", &.{.{ .text = id }});
        for (items) |raw| {
            const x = if (comptime std.mem.eql(u8, column, "perm_key")) std.mem.trim(u8, raw, " \t\r\n") else raw;
            if (x.len > 0) try storePair(conn, table, key ++ ", " ++ column, id, x);
        }
    }

    fn keepRole(self: *Permissions, id: []const u8, name: []const u8, description: []const u8, perm_keys: ?[]const []const u8) !void {
        const a = self.allocator;
        var new: Role = .{ .id = &.{}, .name = &.{}, .description = &.{} };
        errdefer new.deinit(a);
        new.id = try a.dupe(u8, id);
        new.name = try a.dupe(u8, name);
        new.description = try a.dupe(u8, description);
        if (perm_keys) |keys| new.permissions = try keyList(a, keys);
        self.lock();
        defer self.unlock();
        const role = self.roles.getPtr(id) orelse return self.roles.put(a, new.id, new);
        std.mem.swap([]u8, &role.name, &new.name);
        std.mem.swap([]u8, &role.description, &new.description);
        if (perm_keys != null) std.mem.swap(std.ArrayList([]u8), &role.permissions, &new.permissions);
        new.deinit(a); // what it had before
    }

    fn keyList(a: std.mem.Allocator, keys: []const []const u8) !std.ArrayList([]u8) {
        var out: std.ArrayList([]u8) = .empty;
        errdefer freeList(a, &out);
        for (keys) |raw| {
            const key = std.mem.trim(u8, raw, " \t\r\n");
            if (key.len > 0 and !containsStr(out.items, key)) try appendCopy(a, &out, key);
        }
        return out;
    }

    pub fn deleteRole(self: *Permissions, id: []const u8) !void {
        if (try self.saving()) |conn| {
            errdefer conn.rollback() catch {};
            inline for (.{ TABLE_ROLE_PERMISSIONS, TABLE_GROUP_ROLES, TABLE_USER_ROLES }) |t| _ = try conn.execute("DELETE FROM " ++ t ++ " WHERE role_id = ?", &.{.{ .text = id }});
            _ = try conn.execute("DELETE FROM " ++ TABLE_ROLES ++ " WHERE id = ?", &.{.{ .text = id }});
            try conn.commit();
        }
        for ([_]?*Permissions{ self.base, self.noted() }) |other| if (other) |b| try b.deleteRole(id);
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

    pub fn setRolePermissions(self: *Permissions, role_id: []const u8, perm_keys: []const []const u8) !void {
        try self.refresh();
        if (!self.hasRole(role_id)) return error.RoleNotFound;
        var list = try keyList(self.allocator, perm_keys);
        errdefer freeList(self.allocator, &list);
        if (try self.saving()) |conn| {
            errdefer conn.rollback() catch {};
            try storeList(conn, TABLE_ROLE_PERMISSIONS, "role_id", "perm_key", role_id, perm_keys);
            try conn.commit();
        }
        for ([_]?*Permissions{ self.base, self.noted() }) |other| if (other) |b| if (b.hasRole(role_id)) try b.setRolePermissions(role_id, perm_keys);
        self.lock();
        defer self.unlock();
        const role = self.roles.getPtr(role_id) orelse return error.RoleNotFound;
        freeList(self.allocator, &role.permissions);
        role.permissions = list;
    }

    /// Makes a user group, or gives the one that has this id another name and description.
    pub fn createUserGroup(self: *Permissions, id: []const u8, name: []const u8, description: []const u8) !void {
        return self.saveUserGroup(id, name, description, null, null);
    }

    /// The same in one with the group's roles and members. Those that are null stay as they are.
    pub fn saveUserGroup(self: *Permissions, id: []const u8, name: []const u8, description: []const u8, role_ids: ?[]const []const u8, member_ids: ?[]const []const u8) !void {
        if (try self.saving()) |conn| {
            errdefer conn.rollback() catch {};
            // (rows of a group that isn't there: a new one must not come with them)
            if (!try isStored(conn, TABLE_GROUPS, id)) inline for (.{ TABLE_GROUP_ROLES, TABLE_GROUP_MEMBERS }) |t| {
                _ = try conn.execute("DELETE FROM " ++ t ++ " WHERE group_id = ?", &.{.{ .text = id }});
            };
            try storeGroup(conn, id, name, description, role_ids, member_ids);
            try conn.commit();
        }
        if (self.base) |b| if (b.hasGroup(id)) try b.keepGroup(id, name, description, role_ids, member_ids);
        if (self.noted()) |g| try g.keepGroup(id, name, description, role_ids, member_ids);
        try self.keepGroup(id, name, description, role_ids, member_ids);
    }

    fn storeGroup(conn: *db_mod.Connection, id: []const u8, name: []const u8, description: []const u8, role_ids: ?[]const []const u8, member_ids: ?[]const []const u8) !void {
        _ = try conn.execute(
            "INSERT INTO " ++ TABLE_GROUPS ++ " (id, name, description) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, description=excluded.description",
            &.{ .{ .text = id }, .{ .text = name }, .{ .text = description } },
        );
        if (role_ids) |list| try storeList(conn, TABLE_GROUP_ROLES, "group_id", "role_id", id, list);
        if (member_ids) |list| try storeList(conn, TABLE_GROUP_MEMBERS, "group_id", "user_id", id, list);
    }

    fn keepGroup(self: *Permissions, id: []const u8, name: []const u8, description: []const u8, role_ids: ?[]const []const u8, member_ids: ?[]const []const u8) !void {
        const a = self.allocator;
        var new: UserGroup = .{ .id = &.{}, .name = &.{}, .description = &.{} };
        errdefer new.deinit(a);
        new.id = try a.dupe(u8, id);
        new.name = try a.dupe(u8, name);
        new.description = try a.dupe(u8, description);
        if (role_ids) |list| new.role_ids = try idList(a, list);
        if (member_ids) |list| new.member_ids = try idList(a, list);
        self.lock();
        defer self.unlock();
        const grp = self.groups.getPtr(id) orelse return self.groups.put(a, new.id, new);
        std.mem.swap([]u8, &grp.name, &new.name);
        std.mem.swap([]u8, &grp.description, &new.description);
        if (role_ids != null) std.mem.swap(std.ArrayList([]u8), &grp.role_ids, &new.role_ids);
        if (member_ids != null) std.mem.swap(std.ArrayList([]u8), &grp.member_ids, &new.member_ids);
        new.deinit(a);
    }

    fn idList(a: std.mem.Allocator, ids: []const []const u8) !std.ArrayList([]u8) {
        var out: std.ArrayList([]u8) = .empty;
        errdefer freeList(a, &out);
        for (ids) |x| if (x.len > 0 and !containsStr(out.items, x)) try appendCopy(a, &out, x);
        return out;
    }

    /// Deletes a user group with its memberships and role assignments. Returns whether it was there.
    pub fn deleteUserGroup(self: *Permissions, id: []const u8) !bool {
        if (try self.saving()) |conn| {
            errdefer conn.rollback() catch {};
            inline for (.{ TABLE_GROUP_MEMBERS, TABLE_GROUP_ROLES }) |t| _ = try conn.execute("DELETE FROM " ++ t ++ " WHERE group_id = ?", &.{.{ .text = id }});
            _ = try conn.execute("DELETE FROM " ++ TABLE_GROUPS ++ " WHERE id = ?", &.{.{ .text = id }});
            try conn.commit();
        }
        for ([_]?*Permissions{ self.base, self.noted() }) |other| if (other) |b| {
            _ = try b.deleteUserGroup(id);
        };
        self.lock();
        defer self.unlock();
        const kv = self.groups.fetchOrderedRemove(id) orelse return false;
        var g = kv.value;
        g.deinit(self.allocator);
        return true;
    }

    /// Replaces the roles of a user group.
    pub fn setGroupRoles(self: *Permissions, group_id: []const u8, role_ids: []const []const u8) !void {
        return self.setGroupList("role_ids", group_id, role_ids);
    }

    /// Replaces the members of a user group.
    pub fn setGroupMembers(self: *Permissions, group_id: []const u8, user_ids: []const []const u8) !void {
        return self.setGroupList("member_ids", group_id, user_ids);
    }

    fn setGroupList(self: *Permissions, comptime which: []const u8, group_id: []const u8, ids: []const []const u8) !void {
        try self.refresh();
        if (!self.hasGroup(group_id)) return error.GroupNotFound;
        var list = try idList(self.allocator, ids);
        errdefer freeList(self.allocator, &list);
        if (try self.saving()) |conn| {
            errdefer conn.rollback() catch {};
            const table, const column = comptime of(which);
            try storeList(conn, table, "group_id", column, group_id, ids);
            try conn.commit();
        }
        for ([_]?*Permissions{ self.base, self.noted() }) |other| if (other) |b| if (b.hasGroup(group_id)) try b.setGroupList(which, group_id, ids);
        self.lock();
        defer self.unlock();
        const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
        freeList(self.allocator, &@field(grp, which));
        @field(grp, which) = list;
    }

    /// Where a list of a group is in the database.
    fn of(comptime which: []const u8) [2][]const u8 {
        return if (std.mem.eql(u8, which, "role_ids")) .{ TABLE_GROUP_ROLES, "role_id" } else .{ TABLE_GROUP_MEMBERS, "user_id" };
    }

    pub fn assignRoleToGroup(self: *Permissions, group_id: []const u8, role_id: []const u8) !void {
        return self.addToGroup("role_ids", group_id, role_id);
    }

    pub fn addUserToGroup(self: *Permissions, group_id: []const u8, user_id: []const u8) !void {
        return self.addToGroup("member_ids", group_id, user_id);
    }

    fn addToGroup(self: *Permissions, comptime which: []const u8, group_id: []const u8, id: []const u8) !void {
        try self.refresh();
        if (!self.hasGroup(group_id)) return error.GroupNotFound;
        if (self.db) |conn| {
            try self.ensureTables();
            const table, const column = comptime of(which);
            try storePair(conn, table, "group_id, " ++ column, group_id, id);
        }
        if (self.noted()) |g| if (g.hasGroup(group_id)) try g.keepInGroup(which, group_id, id);
        try self.keepInGroup(which, group_id, id);
    }

    fn keepInGroup(self: *Permissions, comptime which: []const u8, group_id: []const u8, id: []const u8) !void {
        self.lock();
        defer self.unlock();
        const grp = self.groups.getPtr(group_id) orelse return error.GroupNotFound;
        if (!containsStr(@field(grp, which).items, id)) try appendCopy(self.allocator, &@field(grp, which), id);
    }

    pub fn assignRoleToUser(self: *Permissions, user_id: []const u8, role_id: []const u8) !void {
        if (self.db) |conn| {
            try self.ensureTables();
            try storePair(conn, TABLE_USER_ROLES, "user_id, role_id", user_id, role_id);
        }
        if (self.noted()) |g| try g.keepUserRole(user_id, role_id);
        try self.keepUserRole(user_id, role_id);
    }

    fn keepUserRole(self: *Permissions, user_id: []const u8, role_id: []const u8) !void {
        self.lock();
        defer self.unlock();
        if (self.user_roles.getPtr(user_id)) |list| {
            if (!containsStr(list.items, role_id)) try appendCopy(self.allocator, list, role_id);
            return;
        }
        const ucopy = try self.allocator.dupe(u8, user_id);
        errdefer self.allocator.free(ucopy);
        var list: std.ArrayList([]u8) = .empty;
        errdefer freeList(self.allocator, &list);
        try appendCopy(self.allocator, &list, role_id);
        try self.user_roles.put(self.allocator, ucopy, list);
    }

    /// Takes a directly assigned role away from a user.
    pub fn removeRoleFromUser(self: *Permissions, user_id: []const u8, role_id: []const u8) !void {
        if (self.db) |conn| {
            try self.ensureTables();
            _ = try conn.execute("DELETE FROM " ++ TABLE_USER_ROLES ++ " WHERE user_id = ? AND role_id = ?", &.{ .{ .text = user_id }, .{ .text = role_id } });
        }
        for ([_]?*Permissions{ self.base, self.noted() }) |other| if (other) |b| try b.removeRoleFromUser(user_id, role_id);
        self.lock();
        defer self.unlock();
        if (self.user_roles.getPtr(user_id)) |list| removeStr(self.allocator, list, role_id);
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

    /// Computes effective permission keys for `user_id` across direct roles + user-group roles. An error when they are in a
    /// database that can't be read.
    pub fn effectivePermissions(self: *const Permissions, allocator: std.mem.Allocator, user_id: ?[]const u8) ![][]u8 {
        if (user_id != null) try self.refresh();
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

    /// The users who have a role that `named` says yes to, or one with the permission `*`, of their own or by a group.
    pub fn usersWithRole(self: *const Permissions, a: std.mem.Allocator, named: *const fn (role_id: []const u8) bool) ![]const []const u8 {
        self.lock();
        defer self.unlock();
        var those: std.StringHashMapUnmanaged(void) = .empty;
        for (self.roles.values()) |*r| {
            const all = for (r.permissions.items) |k| {
                if (std.mem.eql(u8, k, "*")) break true;
            } else false;
            if (all or named(r.id)) try those.put(a, r.id, {});
        }
        const has = struct {
            fn f(t: *const std.StringHashMapUnmanaged(void), ids: []const []u8) bool {
                return for (ids) |id| {
                    if (t.contains(id)) break true;
                } else false;
            }
        }.f;
        var out: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (self.user_roles.keys(), self.user_roles.values()) |id, list| if (has(&those, list.items) and !out.contains(id)) try out.put(a, try a.dupe(u8, id), {});
        for (self.groups.values()) |*g| if (has(&those, g.role_ids.items)) for (g.member_ids.items) |id| if (!out.contains(id)) try out.put(a, try a.dupe(u8, id), {});
        return out.keys();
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

test "a permission that is defined again has the newer words, and a role has each key once" {
    var perms = Permissions.init(std.testing.allocator); // (what is replaced is freed)
    defer perms.deinit();
    try perms.define("notes.view", "View", "Reading", "Read them");
    try perms.define(" notes.view\n", "See notes", "", "");
    try std.testing.expectEqual(@as(usize, 1), perms.defs.count());
    const def = perms.defs.get("notes.view").?;
    for ([_][2][]const u8{ .{ "See notes", def.label }, .{ inferCategory("notes.view"), def.category }, .{ "", def.description }, .{ "notes.view", def.key } }) |x| try std.testing.expectEqualStrings(x[0], x[1]);
    try perms.saveRole("reader", "Reader", "", &.{ "notes.view", "", " notes.view ", " \t", "notes.edit" });
    const keys = perms.roles.get("reader").?.permissions.items;
    try std.testing.expectEqual(@as(usize, 2), keys.len);
    for ([_][]const u8{ "notes.view", "notes.edit" }, keys) |want, key| try std.testing.expectEqualStrings(want, key);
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

/// Everything that `perms` and its database have, as text: to see whether a change left something behind.
fn everything(a: std.mem.Allocator, perms: *Permissions, conn: ?*db_mod.Connection) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    for (perms.defs.values()) |d| try w.print("def {s} {s} {s} {s} {s}\n", .{ d.key, d.label, d.category, d.description, d.source });
    for (perms.roles.values()) |r| {
        try w.print("role {s} {s} {s}:", .{ r.id, r.name, r.description });
        for (r.permissions.items) |k| try w.print(" {s}", .{k});
        try w.writeAll("\n");
    }
    for (perms.groups.values()) |g| {
        try w.print("group {s} {s} {s}:", .{ g.id, g.name, g.description });
        for (g.role_ids.items) |k| try w.print(" r={s}", .{k});
        for (g.member_ids.items) |k| try w.print(" m={s}", .{k});
        try w.writeAll("\n");
    }
    for (perms.user_roles.keys(), perms.user_roles.values()) |uid, list| {
        try w.print("user {s}:", .{uid});
        for (list.items) |k| try w.print(" {s}", .{k});
        try w.writeAll("\n");
    }
    const c = conn orelse return out.written();
    inline for (.{ TABLE_PERMISSIONS, TABLE_ROLES, TABLE_ROLE_PERMISSIONS, TABLE_GROUPS, TABLE_GROUP_MEMBERS, TABLE_GROUP_ROLES, TABLE_USER_ROLES }) |t| {
        const res = try c.query(a, "SELECT * FROM " ++ t ++ " ORDER BY 1, 2", &.{});
        try w.print("{s} {s}\n", .{ t, try res.toJson(a) });
    }
    return out.written();
}

test "a change that can't be saved changes nothing, here or in the database, and works once it can" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conn = try db_mod.Connection.openSqlite(std.testing.allocator, ":memory:", false);
    defer conn.deinit();
    var p = Permissions.init(std.testing.allocator);
    defer p.deinit();
    try p.attachDb(&conn);
    try p.define("notes.view", "See", "Notes", "");
    try p.saveRole("editor", "Editor", "", &.{ "notes.*", "tags.view" });
    try p.saveUserGroup("staff", "Staff", "", &.{"editor"}, &.{"8"});
    try p.assignRoleToUser("7", "editor");

    const Change = struct {
        name: []const u8,
        /// Where the last thing that it writes goes, and how
        table: []const u8,
        how: []const u8 = "INSERT",
        f: *const fn (*Permissions) anyerror!void,
    };
    const F = struct {
        fn role(x: *Permissions) !void {
            try x.saveRole("editor", "Chief", "new", &.{"*"});
        }
        fn newRole(x: *Permissions) !void {
            try x.saveRole("new", "New", "", &.{"*"});
        }
        fn named(x: *Permissions) !void {
            try x.createRole("editor", "Chief", "");
        }
        fn grants(x: *Permissions) !void {
            try x.setRolePermissions("editor", &.{"notes.*"});
        }
        fn gone(x: *Permissions) !void {
            try x.deleteRole("editor");
        }
        fn group(x: *Permissions) !void {
            try x.saveUserGroup("staff", "All", "", &.{ "editor", "other" }, &.{ "8", "9" });
        }
        fn newGroup(x: *Permissions) !void {
            try x.saveUserGroup("new", "New", "", &.{"editor"}, &.{"9"});
        }
        fn groupRoles(x: *Permissions) !void {
            try x.setGroupRoles("staff", &.{"other"});
        }
        fn members(x: *Permissions) !void {
            try x.setGroupMembers("staff", &.{"9"});
        }
        fn groupRole(x: *Permissions) !void {
            try x.assignRoleToGroup("staff", "other");
        }
        fn member(x: *Permissions) !void {
            try x.addUserToGroup("staff", "9");
        }
        fn groupGone(x: *Permissions) !void {
            _ = try x.deleteUserGroup("staff");
        }
        fn give(x: *Permissions) !void {
            try x.assignRoleToUser("9", "editor");
        }
        fn take(x: *Permissions) !void {
            try x.removeRoleFromUser("7", "editor");
        }
        fn define(x: *Permissions) !void {
            try x.define("notes.new", "", "", "");
        }
        fn undefine(x: *Permissions) !void {
            _ = try x.undefine("notes.view");
        }
    };
    // (those that take something away come last)
    for ([_]Change{
        .{ .name = "name a role", .table = TABLE_ROLES, .how = "UPDATE", .f = F.named },
        .{ .name = "save a role", .table = TABLE_ROLE_PERMISSIONS, .f = F.role },
        .{ .name = "a new role", .table = TABLE_ROLE_PERMISSIONS, .f = F.newRole },
        .{ .name = "its permissions", .table = TABLE_ROLE_PERMISSIONS, .how = "DELETE", .f = F.grants },
        .{ .name = "add a member", .table = TABLE_GROUP_MEMBERS, .f = F.member },
        .{ .name = "add a role to a group", .table = TABLE_GROUP_ROLES, .f = F.groupRole },
        .{ .name = "the roles of a group", .table = TABLE_GROUP_ROLES, .f = F.groupRoles },
        .{ .name = "the members of a group", .table = TABLE_GROUP_MEMBERS, .f = F.members },
        .{ .name = "save a group", .table = TABLE_GROUP_MEMBERS, .f = F.group },
        .{ .name = "a new group", .table = TABLE_GROUP_MEMBERS, .f = F.newGroup },
        .{ .name = "give a role", .table = TABLE_USER_ROLES, .f = F.give },
        .{ .name = "define", .table = TABLE_PERMISSIONS, .f = F.define },
        .{ .name = "undefine", .table = TABLE_PERMISSIONS, .how = "DELETE", .f = F.undefine },
        .{ .name = "take a role", .table = TABLE_USER_ROLES, .how = "DELETE", .f = F.take },
        .{ .name = "delete a group", .table = TABLE_GROUPS, .how = "DELETE", .f = F.groupGone },
        .{ .name = "delete a role", .table = TABLE_ROLES, .how = "DELETE", .f = F.gone },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.name});
        const before = try everything(a, &p, &conn);
        try conn.exec(try std.fmt.allocPrint(a, "CREATE TRIGGER full BEFORE {s} ON {s} BEGIN SELECT RAISE(ABORT, 'the disk is full'); END", .{ c.how, c.table }));
        try std.testing.expectError(error.SqlStepFailed, c.f(&p));
        try std.testing.expect(!conn.inTransaction());
        try std.testing.expectEqualStrings(before, try everything(a, &p, &conn));
        try conn.exec("DROP TRIGGER full");
        try c.f(&p);
        const after = try everything(a, &p, &conn);
        try std.testing.expect(!std.mem.eql(u8, before, after));
        // What is here now is what the next process reads
        var next = Permissions.init(std.testing.allocator);
        defer next.deinit();
        try next.attachDb(&conn);
        try next.loadDb();
        for (p.roles.values()) |r| for ([_][]const u8{ "7", "8", "9" }) |uid| for ([_][]const u8{ "notes.view", "tags.view", "x" }) |key| {
            errdefer std.debug.print("{s} {s} {s}\n", .{ r.id, uid, key });
            try std.testing.expectEqual(p.allowed(uid, key), next.allowed(uid, key));
        };
        try std.testing.expectEqual(p.roles.count(), next.roles.count());
        try std.testing.expectEqual(p.groups.count(), next.groups.count());
    }
    // A database that is away altogether
    var away = try db_mod.Connection.openLater(std.testing.allocator, "/nowhere/at/all.sqlite", false);
    defer away.deinit();
    p.db = &away;
    p.tables_ready = false;
    const before = try everything(a, &p, null);
    for ([_]*const fn (*Permissions) anyerror!void{ F.role, F.gone, F.newGroup, F.groupGone, F.give, F.take, F.define, F.undefine }) |f| try std.testing.expectError(error.SqliteOpenFailed, f(&p));
    try std.testing.expectEqualStrings(before, try everything(a, &p, null));
}

test "tables that a ROLLBACK took away are made again" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var conn = try db_mod.Connection.openSqlite(std.testing.allocator, ":memory:", false);
    defer conn.deinit();
    var p = Permissions.init(std.testing.allocator);
    defer p.deinit();
    try p.keepIn(&conn);
    try conn.begin(true);
    try p.ensureTables();
    try conn.rollback();
    try p.createUserGroup("staff", "Staff", "");
    try std.testing.expect(p.tables_ready);
}

test "rows of a role or a group that isn't there count for nobody, and a new one doesn't get them (H-45)" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var conn = try db_mod.Connection.openSqlite(std.testing.allocator, ":memory:", false);
    defer conn.deinit();
    var first = Permissions.init(std.testing.allocator);
    defer first.deinit();
    try first.attachDb(&conn);
    try first.createUserGroup("staff", "Staff", "");
    for ([_][]const u8{
        "INSERT INTO lyn_role_permissions VALUES ('ghost', '*')",
        "INSERT INTO lyn_user_roles VALUES ('mallory', 'ghost')",
        "INSERT INTO lyn_group_roles VALUES ('staff', 'ghost')",
        "INSERT INTO lyn_user_group_members VALUES ('staff', 'trent'), ('nobodys', 'mallory')",
        "INSERT INTO lyn_group_roles VALUES ('nobodys', 'ghost')",
    }) |sql| try conn.exec(sql);

    var p = Permissions.init(std.testing.allocator);
    defer p.deinit();
    try p.attachDb(&conn);
    try p.loadDb();
    try std.testing.expect(!p.allowed("mallory", "x") and !p.allowed("trent", "x"));
    try std.testing.expectEqual(@as(usize, 0), p.user_roles.count() + p.roles.count());
    // Given in code before the role was made: that stays
    try p.assignRoleToUser("ada", "ghost");
    try p.saveRole("ghost", "Ghost", "", &.{"x"});
    try p.saveUserGroup("nobodys", "Nobody's", "", &.{"ghost"}, null);
    for ([_]bool{ false, true }) |again| {
        var next = Permissions.init(std.testing.allocator);
        defer next.deinit();
        try next.attachDb(&conn);
        try next.loadDb();
        const q = if (again) &next else &p;
        try std.testing.expect(q.allowed("ada", "x") and !q.allowed("ada", "y"));
        try std.testing.expect(!q.allowed("mallory", "x") and !q.allowed("trent", "x"));
    }
    // The same role again keeps what it has
    try p.saveRole("ghost", "Ghost 2", "", null);
    try p.saveUserGroup("nobodys", "Nobody's 2", "", null, &.{"trent"});
    try std.testing.expect(p.allowed("ada", "x") and p.allowed("trent", "x"));
}

test "a database that comes back gets what the setup made after it, and has the last word about the rest" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var conn = try db_mod.Connection.openSqlite(std.testing.allocator, ":memory:", false);
    defer conn.deinit();
    {
        var earlier = Permissions.init(std.testing.allocator);
        defer earlier.deinit();
        try earlier.attachDb(&conn);
        try earlier.saveRole("editor", "Changed in the console", "", &.{"notes.edit"});
        try earlier.saveRole("own", "Own", "", &.{"own.key"});
        try earlier.assignRoleToUser("7", "own");
        try earlier.saveUserGroup("staff", "Staff", "", &.{"editor"}, &.{"8"});
    }
    // As an app's setup does it: two roles, then the database, then another role and a group
    var p = Permissions.init(std.testing.allocator);
    defer p.deinit();
    try p.saveRole("editor", "Editor", "", &.{"notes.*"});
    const from = p.count();
    try std.testing.expectEqual(Permissions.Count{ .roles = 1, .groups = 0 }, from);
    try p.saveRole("later", "Later", "", &.{"later.key"});
    try p.saveUserGroup("team", "Team", "", &.{"later"}, &.{"9"});
    try p.assignRoleToUser("5", "later");
    const to = p.count();
    try p.saveRole("console", "Made while it was away", "", &.{"x"});

    // It can fail halfway: nothing of it is there then, and the next try has it all
    const before = blk: {
        const res = try conn.query(arena.allocator(), "SELECT id FROM lyn_roles ORDER BY id", &.{});
        break :blk try res.toJson(arena.allocator());
    };
    try conn.exec("CREATE TRIGGER full BEFORE INSERT ON lyn_user_groups BEGIN SELECT RAISE(ABORT, 'full'); END");
    try std.testing.expectError(error.SqlStepFailed, p.catchUp(&conn, from, to));
    try std.testing.expect(p.db == null and !conn.inTransaction());
    const res = try conn.query(arena.allocator(), "SELECT id FROM lyn_roles ORDER BY id", &.{});
    try std.testing.expectEqualStrings(before, try res.toJson(arena.allocator()));
    try conn.exec("DROP TRIGGER full");

    try p.catchUp(&conn, from, to);
    try std.testing.expect(p.db == &conn);
    for ([_]bool{ false, true }) |again| {
        var next = Permissions.init(std.testing.allocator);
        defer next.deinit();
        try next.attachDb(&conn);
        try next.loadDb();
        const q = if (again) &next else &p;
        try std.testing.expect(q.allowed("8", "notes.edit") and !q.allowed("8", "notes.delete")); // the console's word
        try std.testing.expect(q.allowed("7", "own.key") and q.allowed("9", "later.key") and q.allowed("5", "later.key"));
        try std.testing.expectEqualStrings("Changed in the console", q.roles.get("editor").?.name);
        try std.testing.expectEqual(!again, q.roles.contains("console"));
    }
}

test "what another process changes counts here at the next check, and what the code gave stays" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(T.io, &buf);
    const path = try std.fmt.bufPrint(buf[n..], "{s}/app.sqlite", .{buf[0..n]});
    // Two processes of one app: each has its own connection, and what its setup says in code
    for ([_]bool{ false, true }) |with_users| {
        errdefer std.debug.print("with users: {}\n", .{with_users});
        var conns: [2]db_mod.Connection = undefined;
        for (&conns) |*c| c.* = try db_mod.Connection.openSqlite(T.allocator, path, true);
        defer for (&conns) |*c| c.deinit();
        var both: [2]Permissions = .{ .init(T.allocator), .init(T.allocator) };
        defer for (&both) |*p| p.deinit();
        for (&both, &conns) |*p, *c| {
            try p.saveRole("code", "Of the code", "", &.{"code.view"});
            try p.saveUserGroup("crew", "Crew", "", &.{"code"}, &.{"5"});
            try p.assignRoleToUser("6", "code");
            if (with_users) {
                try p.attachDb(c);
                try p.loadDb();
            } else try p.keepIn(c);
        }
        const a, const b = .{ &both[0], &both[1] };
        try T.expect(!b.allowed("7", "cards.view"));
        // Given there: here too
        try a.saveRole("editor", "Editor", "", &.{"cards.*"});
        try a.assignRoleToUser("7", "editor");
        try a.saveUserGroup("staff", "Staff", "", &.{"editor"}, &.{"8"});
        try a.defineWithSource("cards.own", "Own", "", "", "custom");
        for ([_][]const u8{ "7", "8" }) |id| try T.expect(b.allowed(id, "cards.view") and b.holds(id, "cards.edit"));
        try T.expect(b.isDefined("cards.own"));
        try b.define("cards.b", "Of b's code", "", "");
        // Taken away there: here too, one after the other
        try a.removeRoleFromUser("7", "editor");
        try T.expect(!b.allowed("7", "cards.view") and b.allowed("8", "cards.view"));
        try a.setGroupMembers("staff", &.{"9"});
        try T.expect(!b.allowed("8", "cards.view") and b.allowed("9", "cards.view"));
        try a.setRolePermissions("editor", &.{"cards.view"});
        try T.expect(b.allowed("9", "cards.view") and !b.allowed("9", "cards.edit"));
        _ = try a.deleteUserGroup("staff");
        _ = try a.undefine("cards.own");
        try T.expect(!b.allowed("9", "cards.view"));
        try T.expect(!b.isDefined("cards.own") and b.isDefined("cards.b"));
        // A change of a role that only the other one knew
        try a.saveRole("late", "Late", "", &.{});
        try b.setRolePermissions("late", &.{"late.key"});
        try a.assignRoleToUser("7", "late");
        try T.expect(a.allowed("7", "late.key") and b.allowed("7", "late.key"));
        try a.deleteRole("late");
        try T.expect(!b.allowed("7", "late.key"));
        // By a statement of the app's own, or in Studio
        try a.assignRoleToUser("7", "editor");
        try T.expect(b.allowed("7", "cards.view"));
        try conns[1].exec("DELETE FROM lyn_user_roles WHERE user_id = '7'");
        try T.expect(!b.allowed("7", "cards.view"));
        // One that is undone wasn't
        try conns[1].begin(true);
        try conns[1].exec("INSERT INTO lyn_user_roles VALUES ('7', 'editor')");
        try T.expect(b.allowed("7", "cards.view"));
        try conns[1].rollback();
        try T.expect(!b.allowed("7", "cards.view"));

        // What the code gave isn't in the database, and is still there; what was taken away here of it stays away
        for ([_][]const u8{ "5", "6" }) |id| try T.expect(b.allowed(id, "code.view"));
        try b.removeRoleFromUser("6", "code");
        try b.setGroupMembers("crew", &.{"4"});
        try a.saveRole("editor", "Editor 2", "", &.{});
        try T.expect(!b.allowed("6", "code.view") and !b.allowed("5", "code.view") and b.allowed("4", "code.view"));
        try b.setRolePermissions("code", &.{"code.edit"});
        try a.saveRole("editor", "Editor 3", "", &.{});
        try T.expect(!b.allowed("4", "code.view") and b.allowed("4", "code.edit"));
        try b.saveRole("code", "Code", "", &.{"code.x"});
        try b.saveUserGroup("crew", "Crew", "", null, &.{"3"});
        try a.saveRole("editor", "Editor 4", "", &.{});
        try T.expect(!b.allowed("4", "code.x") and b.allowed("3", "code.x"));
        _ = try b.deleteUserGroup("crew");
        try b.deleteRole("code");
        try a.saveRole("editor", "Editor 5", "", &.{});
        try T.expect(!b.allowed("3", "code.x"));
        try T.expect(!b.roles.contains("code") and !b.groups.contains("crew"));

        // Without a change nothing is read
        const at = conns[1].query_log.items.len;
        for (0..50) |_| _ = b.allowed("7", "x");
        try T.expectEqual(at, conns[1].query_log.items.len);
        for ([_][]const u8{ "DELETE FROM lyn_roles", "DELETE FROM lyn_user_groups" }) |sql| try conns[0].exec(sql);
    }
}

test "roles that can't be read are nobody's, until they can be read again" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    T.log_level = .err;
    defer T.log_level = .warn;
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    var p = Permissions.init(T.allocator);
    defer p.deinit();
    try p.assignRoleToUser("5", "code");
    try p.saveRole("code", "Code", "", &.{"*"});
    try p.keepIn(&conn);
    try p.saveRole("editor", "Editor", "", &.{"cards.view"});
    try p.assignRoleToUser("7", "editor");
    try T.expect(p.allowed("7", "cards.view") and p.holds("5", "x"));
    try conn.exec("ALTER TABLE lyn_user_roles RENAME COLUMN user_id TO other");
    for (0..2) |_| {
        try T.expect(!p.allowed("7", "cards.view") and !p.holds("5", "x"));
        try T.expectError(error.SqlPrepareFailed, p.effectivePermissions(T.allocator, "7"));
        try T.expectError(error.SqlPrepareFailed, p.refresh());
    }
    const said = p.said_at.load(.monotonic);
    try T.expect(said != 0);
    try T.expect(!p.allowed(null, "cards.view")); // (nobody is asked about)
    try conn.exec("ALTER TABLE lyn_user_roles RENAME COLUMN other TO user_id");
    try T.expect(p.allowed("7", "cards.view") and p.holds("5", "x"));
    try T.expectEqual(said, p.said_at.load(.monotonic));
}

test "another file in the database's place gets what the setup saved, and not what came later" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var conn = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    var p = Permissions.init(T.allocator);
    defer p.deinit();
    try p.giveAgain(); // (nothing to give)
    try p.saveRole("first", "First", "", &.{"a"});
    try p.attachDb(&conn);
    try p.loadDb();
    try p.record();
    try p.saveRole("editor", "Editor", "", &.{"x"});
    try p.setRolePermissions("editor", &.{"cards.edit"});
    try p.saveRole("gone", "Gone", "", &.{"x"});
    try p.saveUserGroup("staff", "Staff", "", null, &.{"1"});
    try p.assignRoleToGroup("staff", "gone");
    try p.assignRoleToGroup("staff", "editor");
    try p.addUserToGroup("staff", "2");
    try p.saveUserGroup("old", "Old", "", null, null);
    try T.expect(try p.deleteUserGroup("old"));
    try p.deleteRole("gone");
    for ([_][]const u8{ "3", "4" }) |x| try p.assignRoleToUser(x, "editor");
    try p.removeRoleFromUser("4", "editor");
    p.endRecord();
    try p.saveRole("later", "Later", "", &.{"*"});
    try p.setRolePermissions("editor", &.{"*"});
    try p.assignRoleToUser("5", "later");

    var new = try db_mod.Connection.openSqlite(T.allocator, ":memory:", false);
    defer new.deinit();
    p.db = &new;
    try p.giveAgain();
    try p.giveAgain(); // (a second time changes nothing)
    var there = Permissions.init(T.allocator);
    defer there.deinit();
    try there.keepIn(&new);
    try T.expectEqual(Permissions.Count{ .roles = 1, .groups = 1 }, there.count());
    for ([_][]const u8{ "1", "2", "3" }) |x| try T.expect(there.holds(x, "cards.edit") and !there.holds(x, "cards.other"));
    for ([_][]const u8{ "4", "5" }) |x| try T.expect(!there.holds(x, "cards.edit"));
}
