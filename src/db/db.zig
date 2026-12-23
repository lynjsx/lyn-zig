//! Native SQLite3 Database Engine, Multi-Dialect SQL Builder (SQLite/Postgres/MySQL/SQL Server),
//! Fluent Query Builder, Schema DDL, Migrator, ModelRepo (relations loaded in one query each, soft deletes),
//! Nested Savepoint Transactions, Query Profiler, and Live Read/Write Tracking Hooks.
const std = @import("std");
const build_options = @import("lyn_build_options");
const sync_mod = @import("../core/sync.zig");

/// False when built with `-Dsqlite=false`: tests that need a database skip themselves.
pub const sqlite_enabled = build_options.enable_sqlite;

// Direct SQLite3 C ABI declarations (zero fragile @cImport header paths; works on macOS/Linux/BSD)
const sqlite3 = opaque {};
const sqlite3_stmt = opaque {};
const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_INTEGER: c_int = 1;
const SQLITE_FLOAT: c_int = 2;
const SQLITE_TEXT: c_int = 3;
const SQLITE_NULL: c_int = 5;
const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
const SQLITE_OPEN_CREATE: c_int = 0x00000004;
/// Serialized mode whatever the library's default is (the SQLite that ships with macOS defaults to multi-thread mode,
/// where two threads in one connection corrupt its memory). `Connection.mu` covers the rest of our state.
const SQLITE_OPEN_FULLMUTEX: c_int = 0x00010000;
const SQLITE_TRANSIENT: isize = -1;

extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
extern "c" fn sqlite3_close_v2(db: *sqlite3) c_int;
extern "c" fn sqlite3_busy_timeout(db: *sqlite3, ms: c_int) c_int;
extern "c" fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
extern "c" fn sqlite3_prepare_v2(db: *sqlite3, zSql: [*]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*[*]const u8) c_int;
extern "c" fn sqlite3_finalize(pStmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_step(pStmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_bind_null(pStmt: *sqlite3_stmt, idx: c_int) c_int;
extern "c" fn sqlite3_bind_int64(pStmt: *sqlite3_stmt, idx: c_int, val: i64) c_int;
extern "c" fn sqlite3_bind_double(pStmt: *sqlite3_stmt, idx: c_int, val: f64) c_int;
extern "c" fn sqlite3_bind_text(pStmt: *sqlite3_stmt, idx: c_int, val: [*]const u8, n: c_int, destructor: isize) c_int;
extern "c" fn sqlite3_column_count(pStmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_column_name(pStmt: *sqlite3_stmt, iCol: c_int) ?[*:0]const u8;
extern "c" fn sqlite3_column_type(pStmt: *sqlite3_stmt, iCol: c_int) c_int;
extern "c" fn sqlite3_column_int64(pStmt: *sqlite3_stmt, iCol: c_int) i64;
extern "c" fn sqlite3_column_double(pStmt: *sqlite3_stmt, iCol: c_int) f64;
extern "c" fn sqlite3_column_text(pStmt: *sqlite3_stmt, iCol: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(pStmt: *sqlite3_stmt, iCol: c_int) c_int;
extern "c" fn sqlite3_changes(db: *sqlite3) c_int;
extern "c" fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
extern "c" fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
extern "c" fn sqlite3_get_autocommit(db: *sqlite3) c_int;

pub const Dialect = enum {
    sqlite,
    postgres,
    mysql,
    sqlsrv,

    /// Quotes an identifier, doubling any closing quote character inside it (H-22), so a column name from
    /// user input stays one identifier. Empty names and NUL bytes are refused.
    pub fn quoteIdent(self: Dialect, allocator: std.mem.Allocator, ident: []const u8) ![]u8 {
        if (std.mem.eql(u8, ident, "*")) return try allocator.dupe(u8, "*");
        if (ident.len == 0 or std.mem.indexOfScalar(u8, ident, 0) != null) return error.InvalidIdentifier;
        const open: u8, const close: u8 = switch (self) {
            .sqlite, .postgres => .{ '"', '"' },
            .mysql => .{ '`', '`' },
            .sqlsrv => .{ '[', ']' },
        };
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.append(allocator, open);
        for (ident) |c| {
            if (c == close) try out.append(allocator, close);
            try out.append(allocator, c);
        }
        try out.append(allocator, close);
        return out.toOwnedSlice(allocator);
    }

    pub fn placeholder(self: Dialect, allocator: std.mem.Allocator, index_1based: usize) ![]u8 {
        return switch (self) {
            .sqlite, .mysql => allocator.dupe(u8, "?"),
            .postgres => std.fmt.allocPrint(allocator, "${d}", .{index_1based}),
            .sqlsrv => std.fmt.allocPrint(allocator, "@p{d}", .{index_1based}),
        };
    }
};

pub const Value = union(enum) {
    null_val: void,
    int: i64,
    float: f64,
    text: []const u8,
    bool_val: bool,

    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .int => |v| v,
            .bool_val => |b| if (b) 1 else 0,
            .text => |s| std.fmt.parseInt(i64, s, 10) catch null,
            else => null,
        };
    }

    pub fn asText(self: Value) ?[]const u8 {
        return switch (self) {
            .text => |s| s,
            else => null,
        };
    }

    pub fn toOwnedString(self: Value, allocator: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .null_val => allocator.dupe(u8, ""),
            .int => |v| std.fmt.allocPrint(allocator, "{d}", .{v}),
            .float => |v| std.fmt.allocPrint(allocator, "{d}", .{v}),
            .text => |s| allocator.dupe(u8, s),
            .bool_val => |b| allocator.dupe(u8, if (b) "true" else "false"),
        };
    }
};

pub const Row = struct {
    allocator: std.mem.Allocator,
    cols: std.StringArrayHashMapUnmanaged(Value) = .empty,
    /// What `ModelRepo.load` found for this row, by relation name.
    related: std.StringArrayHashMapUnmanaged(Related) = .empty,

    pub fn init(allocator: std.mem.Allocator) Row {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Row) void {
        var it = self.cols.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            if (e.value_ptr.* == .text) self.allocator.free(e.value_ptr.text);
        }
        self.cols.deinit(self.allocator);
        for (self.related.values()) |*r| r.rows.deinit();
        self.related.deinit(self.allocator);
    }

    /// The rows of a relation that was loaded with `ModelRepo.load`; null when it wasn't.
    pub fn relatedRows(self: *const Row, name: []const u8) ?[]Row {
        const r = self.related.getPtr(name) orelse return null;
        return r.rows.rows.items;
    }

    fn clone(self: *const Row, allocator: std.mem.Allocator) !Row {
        var out = Row.init(allocator);
        errdefer out.deinit();
        var it = self.cols.iterator();
        while (it.next()) |e| {
            const v: Value = if (e.value_ptr.* == .text) .{ .text = try allocator.dupe(u8, e.value_ptr.text) } else e.value_ptr.*;
            errdefer if (v == .text) allocator.free(v.text);
            const key = try allocator.dupe(u8, e.key_ptr.*);
            errdefer allocator.free(key);
            try out.cols.put(allocator, key, v);
        }
        for (self.related.keys(), self.related.values()) |name, r| {
            var rows = try r.rows.clone(allocator);
            errdefer rows.deinit();
            try out.related.put(allocator, name, .{ .rows = rows, .many = r.many });
        }
        return out;
    }

    pub fn get(self: *const Row, col: []const u8) ?Value {
        return self.cols.get(col);
    }

    pub fn getText(self: *const Row, col: []const u8) ?[]const u8 {
        const v = self.cols.get(col) orelse return null;
        return v.asText();
    }

    pub fn getInt(self: *const Row, col: []const u8) ?i64 {
        const v = self.cols.get(col) orelse return null;
        return v.asInt();
    }
};

pub const Related = struct {
    rows: QueryResult,
    /// A list in JSON (has many), or one object or null (has one, belongs to).
    many: bool,
};

pub const QueryResult = struct {
    allocator: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,
    /// Columns that JSON leaves out: a `ModelRepo` sets its own `hidden` here.
    hidden: []const []const u8 = &.{},

    pub fn deinit(self: *QueryResult) void {
        for (self.rows.items) |*r| r.deinit();
        self.rows.deinit(self.allocator);
    }

    /// A JSON array of the rows, without the `hidden` columns.
    pub fn toJson(self: *const QueryResult, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try self.jsonStringify(&jw);
        return out.toOwnedSlice();
    }

    /// A server function can return a `QueryResult`: the browser gets `toJson`.
    pub fn jsonStringify(self: *const QueryResult, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        try jw.beginArray();
        for (self.rows.items) |*row| try self.writeRow(jw, row);
        try jw.endArray();
    }

    fn writeRow(self: *const QueryResult, jw: *std.json.Stringify, row: *const Row) std.Io.Writer.Error!void {
        try jw.beginObject();
        var it = row.cols.iterator();
        cols: while (it.next()) |e| {
            for (self.hidden) |h| if (std.ascii.eqlIgnoreCase(h, e.key_ptr.*)) continue :cols;
            try jw.objectField(e.key_ptr.*);
            switch (e.value_ptr.*) {
                .null_val => try jw.write(null),
                .int => |v| try jw.write(v),
                .float => |v| if (std.math.isFinite(v)) try jw.write(v) else try jw.write(null),
                .text => |str| try jw.write(str),
                .bool_val => |v| try jw.write(v),
            }
        }
        for (row.related.keys(), row.related.values()) |name, *r| {
            try jw.objectField(name);
            if (r.many) {
                try r.rows.jsonStringify(jw);
            } else if (r.rows.rows.items.len > 0) {
                try r.rows.writeRow(jw, &r.rows.rows.items[0]);
            } else try jw.write(null);
        }
        try jw.endObject();
    }

    fn clone(self: *const QueryResult, allocator: std.mem.Allocator) std.mem.Allocator.Error!QueryResult {
        var out = QueryResult{ .allocator = allocator, .hidden = self.hidden };
        errdefer out.deinit();
        for (self.rows.items) |*r| {
            var row = try r.clone(allocator);
            errdefer row.deinit();
            try out.rows.append(allocator, row);
        }
        return out;
    }

    /// The rows as structs: each field takes the column (or loaded relation) of its name. A column that isn't there or
    /// is null needs an optional or a default. Text is copied, so the structs outlive the result: use an arena, such
    /// as the request's allocator.
    pub fn as(self: *const QueryResult, comptime T: type, allocator: std.mem.Allocator) ![]T {
        const out = try allocator.alloc(T, self.rows.items.len);
        for (self.rows.items, out) |*row, *item| item.* = try rowAs(T, allocator, row);
        return out;
    }

    /// The first row as a struct, or null.
    pub fn firstAs(self: *const QueryResult, comptime T: type, allocator: std.mem.Allocator) !?T {
        if (self.rows.items.len == 0) return null;
        return try rowAs(T, allocator, &self.rows.items[0]);
    }
};

pub const RowError = error{ MissingColumn, WrongColumnType, OutOfMemory };

fn rowAs(comptime T: type, allocator: std.mem.Allocator, row: *const Row) RowError!T {
    const info = @typeInfo(T).@"struct";
    var out: T = undefined;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        const base = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
        if (try fieldAs(base, allocator, row, name)) |v| {
            @field(out, name) = v;
        } else if (comptime attrs.defaultValue(F)) |d| {
            @field(out, name) = d;
        } else if (@typeInfo(F) == .optional) {
            @field(out, name) = null;
        } else return error.MissingColumn;
    }
    return out;
}

fn fieldAs(comptime T: type, allocator: std.mem.Allocator, row: *const Row, name: []const u8) RowError!?T {
    const info = @typeInfo(T);
    if (info == .@"struct") {
        const rel = row.relatedRows(name) orelse return null;
        return if (rel.len > 0) try rowAs(T, allocator, &rel[0]) else null;
    }
    if (info == .pointer and info.pointer.size == .slice and @typeInfo(info.pointer.child) == .@"struct") {
        const rel = row.relatedRows(name) orelse return null;
        const items = try allocator.alloc(info.pointer.child, rel.len);
        for (rel, items) |*r, *i| i.* = try rowAs(info.pointer.child, allocator, r);
        return items;
    }
    const v = row.get(name) orelse return null;
    return if (v == .null_val) null else try valueAs(T, allocator, v);
}

/// One column value as a Zig type; text is copied.
fn valueAs(comptime T: type, allocator: std.mem.Allocator, v: Value) RowError!T {
    switch (@typeInfo(T)) {
        .int => return std.math.cast(T, v.asInt() orelse return error.WrongColumnType) orelse error.WrongColumnType,
        .float => return switch (v) {
            .float => |f| @floatCast(f),
            .int => |n| @floatFromInt(n),
            .text => |t| std.fmt.parseFloat(T, t) catch error.WrongColumnType,
            else => error.WrongColumnType,
        },
        .bool => return (v.asInt() orelse return error.WrongColumnType) != 0,
        .@"enum" => return std.meta.stringToEnum(T, v.asText() orelse return error.WrongColumnType) orelse error.WrongColumnType,
        .pointer => {
            if (T != []const u8 and T != []u8) @compileError("a column can't become " ++ @typeName(T));
            return v.toOwnedString(allocator);
        },
        else => @compileError("a column can't become " ++ @typeName(T)),
    }
}

pub const ReadEvent = struct {
    table: []const u8,
    id_filter: ?[]const u8 = null,
};

pub const WriteEvent = struct {
    table: []const u8,
    action: []const u8, // "insert", "update", "delete", "upsert"
    row_id: ?i64 = null,
};

pub const ReadHookFn = *const fn (ctx: ?*anyopaque, ev: ReadEvent) void;
pub const WriteHookFn = *const fn (ctx: ?*anyopaque, ev: WriteEvent) void;
/// Called once the transaction an action was taken in ends: `committed` is false after a rollback.
pub const TxCallbackFn = *const fn (ctx: ?*anyopaque, token: u64, committed: bool) void;

/// Work held until the surrounding transaction ends (B1): write-hook events and after-commit callbacks.
const TxPending = union(enum) {
    write: struct { table: []u8, action: []const u8, row_id: ?i64 },
    callback: struct { cb: TxCallbackFn, ctx: ?*anyopaque, token: u64 },
};

pub const QueryLogEntry = struct {
    sql: []u8,
    arg_count: usize,
    duration_us: u64,
    err_msg: ?[]u8 = null,
};

/// Safe to share between request threads: `mu` is held for each statement. A transaction belongs to the thread that
/// began it (H-47): statements of other threads wait until it ends, up to `tx_wait_ms`, and then fail with
/// `error.DatabaseBusy`. Keep transactions short, always end them, and don't wait for other threads inside one. Hooks
/// and transaction callbacks run without the lock held, and may use the connection.
pub const Connection = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    name: []const u8 = "default",
    dsn: []u8,
    dialect: Dialect = .sqlite,
    handle: ?*sqlite3 = null,
    tx_depth: u32 = 0,
    /// The thread in a transaction, set as it releases `mu`.
    tx_owner: ?std.Thread.Id = null,
    tx_wait_ms: u32 = 5000,
    log_bindings: bool = false,
    query_log: std.ArrayList(QueryLogEntry) = .empty,
    read_hook: ?ReadHookFn = null,
    read_hook_ctx: ?*anyopaque = null,
    write_hook: ?WriteHookFn = null,
    write_hook_ctx: ?*anyopaque = null,
    /// Write events and callbacks from inside a transaction, run on the outermost COMMIT, dropped on ROLLBACK (B1).
    tx_pending: std.ArrayList(TxPending) = .empty,
    /// `tx_pending.items.len` at each SAVEPOINT, so ROLLBACK TO drops only what came after it.
    tx_marks: std.ArrayList(usize) = .empty,

    fn allocZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
        const buf = try allocator.allocSentinel(u8, s.len, 0);
        @memcpy(buf, s);
        return buf;
    }

    pub fn openSqlite(allocator: std.mem.Allocator, path: []const u8, wal: bool) !Connection {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        const zpath = try allocZ(allocator, path);
        defer allocator.free(zpath);

        var db_ptr: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(zpath.ptr, &db_ptr, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, null);
        if (rc != SQLITE_OK or db_ptr == null) {
            if (db_ptr) |p| _ = sqlite3_close_v2(p);
            return error.SqliteOpenFailed;
        }
        _ = sqlite3_busy_timeout(db_ptr.?, 5000);

        var conn = Connection{
            .allocator = allocator,
            .dsn = try allocator.dupe(u8, path),
            .dialect = .sqlite,
            .handle = db_ptr,
        };
        errdefer conn.deinit();

        try conn.exec("PRAGMA foreign_keys = ON;");
        if (wal and !std.mem.eql(u8, path, ":memory:")) {
            try conn.exec("PRAGMA journal_mode = WAL;");
            try conn.exec("PRAGMA synchronous = NORMAL;");
        }
        return conn;
    }

    pub fn deinit(self: *Connection) void {
        if (comptime build_options.enable_sqlite) {
            if (self.handle) |h| {
                _ = sqlite3_close_v2(h);
                self.handle = null;
            }
        }
        for (self.query_log.items) |entry| {
            self.allocator.free(entry.sql);
            if (entry.err_msg) |m| self.allocator.free(m);
        }
        self.query_log.deinit(self.allocator);
        // No callbacks from deinit: their owners may already be gone
        for (self.tx_pending.items) |item| if (item == .write) self.allocator.free(item.write.table);
        self.tx_pending.deinit(self.allocator);
        self.tx_marks.deinit(self.allocator);
        self.allocator.free(self.dsn);
    }

    /// Takes `mu` for a statement, once no other thread is in a transaction.
    fn acquire(self: *Connection) error{DatabaseBusy}!void {
        const me = std.Thread.getCurrentId();
        var waited: u32 = 0;
        while (true) {
            self.mu.lock();
            const owner = self.tx_owner orelse return;
            if (owner == me) return;
            self.mu.unlock();
            if (waited >= self.tx_wait_ms) return error.DatabaseBusy;
            sync_mod.sleepMs(1);
            waited += 1;
        }
    }

    fn release(self: *Connection) void {
        self.tx_owner = if (self.inTransactionLocked()) std.Thread.getCurrentId() else null;
        self.mu.unlock();
    }

    /// True when the calling thread is inside `begin()` or a raw `BEGIN` (SQLite autocommit off).
    pub fn inTransaction(self: *Connection) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.mineLocked();
    }

    fn mineLocked(self: *const Connection) bool {
        const owner = self.tx_owner orelse return false;
        return owner == std.Thread.getCurrentId();
    }

    fn inTransactionLocked(self: *const Connection) bool {
        if (self.tx_depth > 0) return true;
        if (comptime build_options.enable_sqlite) {
            if (self.handle) |h| return sqlite3_get_autocommit(h) == 0;
        }
        return false;
    }

    /// Reports a write to the write hook: now, or (inside a transaction) after it commits. A rolled-back write
    /// never reaches live subscribers (B1).
    pub fn notifyWrite(self: *Connection, ev: WriteEvent) void {
        const hook = self.write_hook orelse return;
        self.mu.lock();
        if (!self.mineLocked()) {
            self.mu.unlock();
            hook(self.write_hook_ctx, ev);
            return;
        }
        defer self.mu.unlock();
        const t = self.allocator.dupe(u8, ev.table) catch return;
        self.tx_pending.append(self.allocator, .{ .write = .{ .table = t, .action = ev.action, .row_id = ev.row_id } }) catch {
            self.allocator.free(t);
        };
    }

    /// Runs `cb(ctx, token, committed)` when the current transaction ends, or right away (committed) outside one.
    pub fn afterTransaction(self: *Connection, cb: TxCallbackFn, ctx: ?*anyopaque, token: u64) !void {
        self.mu.lock();
        if (!self.mineLocked()) {
            self.mu.unlock();
            cb(ctx, token, true);
            return;
        }
        defer self.mu.unlock();
        try self.tx_pending.append(self.allocator, .{ .callback = .{ .cb = cb, .ctx = ctx, .token = token } });
    }

    /// Held work from index `from` on, taken out of the connection so its callbacks can run without the lock.
    fn takePendingLocked(self: *Connection, from: usize) []TxPending {
        if (from >= self.tx_pending.items.len) return &.{};
        const items = self.allocator.dupe(TxPending, self.tx_pending.items[from..]) catch return &.{};
        self.tx_pending.shrinkRetainingCapacity(from);
        return items;
    }

    /// Runs taken work: after a commit in order; after a rollback writes are forgotten and callbacks hear
    /// `committed=false`.
    fn finishPending(self: *Connection, items: []TxPending, committed: bool) void {
        defer self.allocator.free(items);
        for (items) |item| switch (item) {
            .write => |w| {
                if (committed) if (self.write_hook) |hook| hook(self.write_hook_ctx, .{ .table = w.table, .action = w.action, .row_id = w.row_id });
                self.allocator.free(w.table);
            },
            .callback => |c| c.cb(c.ctx, c.token, committed),
        };
    }

    const Ended = struct { items: []TxPending = &.{}, committed: bool = true };

    /// After a raw statement outside `begin()`: a raw COMMIT/END releases held work, a raw ROLLBACK drops it.
    fn afterRawStatementLocked(self: *Connection, sql: []const u8) Ended {
        if (self.tx_depth > 0 or self.tx_pending.items.len == 0 or self.inTransactionLocked()) return .{};
        const t = std.mem.trimStart(u8, sql, " \t\r\n;");
        const rolled_back = t.len >= 8 and std.ascii.eqlIgnoreCase(t[0..8], "ROLLBACK");
        return .{ .items = self.takePendingLocked(0), .committed = !rolled_back };
    }

    pub fn setReadHook(self: *Connection, hook: ?ReadHookFn, ctx: ?*anyopaque) void {
        self.read_hook = hook;
        self.read_hook_ctx = ctx;
    }

    pub fn setWriteHook(self: *Connection, hook: ?WriteHookFn, ctx: ?*anyopaque) void {
        self.write_hook = hook;
        self.write_hook_ctx = ctx;
    }

    fn recordQuery(self: *Connection, sql: []const u8, arg_count: usize, err_opt: ?[]const u8) void {
        if (self.query_log.items.len >= 256) {
            const old = self.query_log.orderedRemove(0);
            self.allocator.free(old.sql);
            if (old.err_msg) |m| self.allocator.free(m);
        }
        const sql_copy = self.allocator.dupe(u8, sql) catch return;
        const err_copy = if (err_opt) |e| self.allocator.dupe(u8, e) catch null else null;
        self.query_log.append(self.allocator, .{
            .sql = sql_copy,
            .arg_count = arg_count,
            .duration_us = 1,
            .err_msg = err_copy,
        }) catch {
            self.allocator.free(sql_copy);
            if (err_copy) |m| self.allocator.free(m);
        };
    }

    pub fn exec(self: *Connection, sql: []const u8) !void {
        try self.acquire();
        const ended = self.execLocked(sql) catch |err| {
            self.release();
            return err;
        };
        self.release();
        self.finishPending(ended.items, ended.committed);
    }

    fn execLocked(self: *Connection, sql: []const u8) !Ended {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        const db = self.handle orelse return error.NotConnected;
        const zsql = try allocZ(self.allocator, sql);
        defer self.allocator.free(zsql);

        var errmsg: ?[*:0]u8 = null;
        const rc = sqlite3_exec(db, zsql.ptr, null, null, &errmsg);
        if (rc != SQLITE_OK) {
            const err_slice = if (errmsg) |m| std.mem.span(m) else "sqlite exec error";
            self.recordQuery(sql, 0, err_slice);
            if (errmsg) |m| sqlite3_free(m);
            return error.SqlExecFailed;
        }
        self.recordQuery(sql, 0, null);
        return self.afterRawStatementLocked(sql);
    }

    /// What the database said about the last statement that failed, or "".
    pub fn lastError(self: *const Connection) []const u8 {
        var i = self.query_log.items.len;
        while (i > 0) {
            i -= 1;
            if (self.query_log.items[i].err_msg) |m| return m;
        }
        return "";
    }

    /// Runs one statement and returns the number of rows it changed.
    pub fn execute(self: *Connection, sql: []const u8, args: []const Value) !i64 {
        return (try self.run(sql, args)).changes;
    }

    /// Runs an INSERT and returns the id of its row. Unlike `execute` followed by `lastInsertId`, the id can't be
    /// that of a row another request inserted in between.
    pub fn insert(self: *Connection, sql: []const u8, args: []const Value) !i64 {
        return (try self.run(sql, args)).row_id;
    }

    const RunResult = struct { changes: i64, row_id: i64 };

    fn run(self: *Connection, sql: []const u8, args: []const Value) !RunResult {
        var ended: Ended = .{};
        try self.acquire();
        const res = self.runLocked(sql, args, &ended) catch |err| {
            self.release();
            return err;
        };
        self.release();
        self.finishPending(ended.items, ended.committed);
        return res;
    }

    fn runLocked(self: *Connection, sql: []const u8, args: []const Value, ended: *Ended) !RunResult {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        const db = self.handle orelse return error.NotConnected;
        var stmt: ?*sqlite3_stmt = null;
        if (sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != SQLITE_OK or stmt == null) {
            self.recordQuery(sql, args.len, std.mem.span(sqlite3_errmsg(db)));
            return error.SqlPrepareFailed;
        }
        {
            defer _ = sqlite3_finalize(stmt.?);
            try bindValues(stmt.?, args);
            const rc = sqlite3_step(stmt.?);
            if (rc != SQLITE_DONE and rc != SQLITE_ROW) {
                self.recordQuery(sql, args.len, std.mem.span(sqlite3_errmsg(db)));
                return error.SqlStepFailed;
            }
        }
        self.recordQuery(sql, args.len, null);
        const res: RunResult = .{ .changes = sqlite3_changes(db), .row_id = sqlite3_last_insert_rowid(db) };
        ended.* = self.afterRawStatementLocked(sql);
        return res;
    }

    /// The id of the last row inserted through this connection, by any thread: see `insert`.
    pub fn lastInsertId(self: *const Connection) i64 {
        if (comptime !build_options.enable_sqlite) return 0;
        const db = self.handle orelse return 0;
        return sqlite3_last_insert_rowid(db);
    }

    pub fn query(self: *Connection, allocator: std.mem.Allocator, sql: []const u8, args: []const Value) !QueryResult {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        try self.acquire();
        defer self.release();
        const db = self.handle orelse return error.NotConnected;
        var stmt: ?*sqlite3_stmt = null;
        if (sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != SQLITE_OK or stmt == null) {
            self.recordQuery(sql, args.len, std.mem.span(sqlite3_errmsg(db)));
            return error.SqlPrepareFailed;
        }
        defer _ = sqlite3_finalize(stmt.?);

        try bindValues(stmt.?, args);
        var res = QueryResult{ .allocator = allocator };
        errdefer res.deinit();

        const col_count = sqlite3_column_count(stmt.?);
        while (true) {
            const rc = sqlite3_step(stmt.?);
            if (rc == SQLITE_ROW) {
                var row = Row.init(allocator);
                errdefer row.deinit();
                var c: c_int = 0;
                while (c < col_count) : (c += 1) {
                    const cname_ptr = sqlite3_column_name(stmt.?, c) orelse continue;
                    const cname = try allocator.dupe(u8, std.mem.span(cname_ptr));
                    errdefer allocator.free(cname);
                    const ctype = sqlite3_column_type(stmt.?, c);
                    const val: Value = switch (ctype) {
                        SQLITE_NULL => .{ .null_val = {} },
                        SQLITE_INTEGER => .{ .int = sqlite3_column_int64(stmt.?, c) },
                        SQLITE_FLOAT => .{ .float = sqlite3_column_double(stmt.?, c) },
                        SQLITE_TEXT => blk: {
                            const txt_ptr = sqlite3_column_text(stmt.?, c);
                            const n: usize = @intCast(sqlite3_column_bytes(stmt.?, c));
                            const slice = if (txt_ptr) |p| p[0..n] else "";
                            break :blk .{ .text = try allocator.dupe(u8, slice) };
                        },
                        else => .{ .null_val = {} },
                    };
                    errdefer if (val == .text) allocator.free(val.text);
                    const slot = try row.cols.getOrPut(allocator, cname);
                    if (slot.found_existing) {
                        // Two tables of a join with a column of the same name: the last one wins
                        allocator.free(cname);
                        if (slot.value_ptr.* == .text) allocator.free(slot.value_ptr.text);
                    }
                    slot.value_ptr.* = val;
                }
                try res.rows.append(allocator, row);
            } else if (rc == SQLITE_DONE) {
                break;
            } else {
                self.recordQuery(sql, args.len, std.mem.span(sqlite3_errmsg(db)));
                return error.SqlStepFailed;
            }
        }
        self.recordQuery(sql, args.len, null);
        return res;
    }

    pub fn begin(self: *Connection, immediate: bool) !void {
        try self.acquire();
        defer self.release();
        try self.tx_marks.append(self.allocator, self.tx_pending.items.len);
        errdefer _ = self.tx_marks.pop();
        if (self.tx_depth == 0) {
            _ = try self.execLocked(if (immediate and self.dialect == .sqlite) "BEGIN IMMEDIATE" else "BEGIN");
        } else {
            try self.savepointLocked("SAVEPOINT");
        }
        self.tx_depth += 1;
    }

    fn savepointLocked(self: *Connection, comptime verb: []const u8) !void {
        var buf: [64]u8 = undefined;
        const sql = std.fmt.bufPrint(&buf, verb ++ " lyn_sp_{d}", .{self.tx_depth}) catch unreachable;
        _ = try self.execLocked(sql);
    }

    pub fn commit(self: *Connection) !void {
        var ended: Ended = .{};
        // Runs last, when the lock is released, whether or not COMMIT worked
        defer self.finishPending(ended.items, ended.committed);
        try self.acquire();
        defer self.release();
        if (self.tx_depth == 0) return;
        self.tx_depth -= 1;
        _ = self.tx_marks.pop();
        if (self.tx_depth > 0) return self.savepointLocked("RELEASE SAVEPOINT");
        // `tx_depth` is 0 again, so execLocked itself hands back the held work of a COMMIT that went through
        ended = self.execLocked("COMMIT") catch |err| {
            // A failed COMMIT leaves SQLite to roll back; nothing held may be reported as committed
            if (!self.inTransactionLocked()) ended = .{ .items = self.takePendingLocked(0), .committed = false };
            return err;
        };
    }

    pub fn rollback(self: *Connection) !void {
        var ended: Ended = .{};
        defer self.finishPending(ended.items, ended.committed);
        try self.acquire();
        defer self.release();
        if (self.tx_depth == 0) return;
        self.tx_depth -= 1;
        ended = .{ .items = self.takePendingLocked(self.tx_marks.pop() orelse 0), .committed = false };
        if (self.tx_depth == 0) {
            _ = try self.execLocked("ROLLBACK");
        } else {
            try self.savepointLocked("ROLLBACK TO SAVEPOINT");
            // ROLLBACK TO keeps the savepoint open; release it so the nesting matches tx_depth
            try self.savepointLocked("RELEASE SAVEPOINT");
        }
    }

    pub fn hasTable(self: *Connection, table_name: []const u8) bool {
        var res = self.query(
            self.allocator,
            "SELECT name FROM sqlite_master WHERE type='table' AND name = ?",
            &.{.{ .text = table_name }},
        ) catch return false;
        defer res.deinit();
        return res.rows.items.len > 0;
    }

    pub fn listTables(self: *Connection, allocator: std.mem.Allocator) ![][]u8 {
        var res = try self.query(
            allocator,
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
            &.{},
        );
        defer res.deinit();
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |t| allocator.free(t);
            list.deinit(allocator);
        }
        for (res.rows.items) |*r| {
            if (r.getText("name")) |nm| {
                try list.append(allocator, try allocator.dupe(u8, nm));
            }
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn table(self: *Connection, table_name: []const u8) QueryBuilder {
        return QueryBuilder.init(self.allocator, self, table_name);
    }
};

fn bindValues(stmt: *sqlite3_stmt, args: []const Value) !void {
    for (args) |arg| {
        // NUL in text is refused: other drivers and C APIs truncate at it (H-22)
        if (arg == .text and std.mem.indexOfScalar(u8, arg.text, 0) != null) return error.InvalidText;
    }
    for (args, 0..) |arg, i| {
        const idx: c_int = @intCast(i + 1);
        const rc = switch (arg) {
            .null_val => sqlite3_bind_null(stmt, idx),
            .int => |v| sqlite3_bind_int64(stmt, idx, v),
            .float => |v| sqlite3_bind_double(stmt, idx, v),
            .bool_val => |b| sqlite3_bind_int64(stmt, idx, if (b) 1 else 0),
            .text => |s| sqlite3_bind_text(stmt, idx, s.ptr, @intCast(s.len), SQLITE_TRANSIENT),
        };
        if (rc != SQLITE_OK) return error.SqlBindFailed;
    }
}

/// Comparison operators `whereOp`/`orWhere` accept (H-22); anything else is `error.InvalidOperator`.
pub fn canonicalOp(op: []const u8) ![]const u8 {
    const ops = [_][]const u8{ "=", "!=", "<>", "<", "<=", ">", ">=", "LIKE", "NOT LIKE" };
    const t = std.mem.trim(u8, op, " ");
    for (ops) |o| if (std.ascii.eqlIgnoreCase(t, o)) return o;
    return error.InvalidOperator;
}

pub const WhereClause = struct {
    col: []const u8,
    op: []const u8,
    val: ?Value,
    is_or: bool = false,
    /// For `whereIn` and `whereNotIn`: the values, which must live until the query has run.
    list: ?[]const Value = null,
};

const JoinClause = struct {
    kind: []const u8,
    table: []const u8,
    left: []const u8,
    op: []const u8,
    right: []const u8,
};

pub const Pagination = struct {
    rows: QueryResult,
    total: i64,
    page: usize,
    per_page: usize,
    last_page: usize,

    pub fn deinit(self: *Pagination) void {
        self.rows.deinit();
    }
};

pub const QueryBuilder = struct {
    allocator: std.mem.Allocator,
    conn: *Connection,
    table_name: []const u8,
    select_cols: []const u8 = "*",
    /// The column that has to be null in every row, whatever `where` and `orWhere` say: a model's `deleted_at`
    always_null: ?[]const u8 = null,
    wheres: std.ArrayList(WhereClause) = .empty,
    joins: std.ArrayList(JoinClause) = .empty,
    group_cols: []const []const u8 = &.{},
    having: ?WhereClause = null,
    order_by_col: ?[]const u8 = null,
    order_dir: []const u8 = "ASC",
    then_by: std.ArrayList(struct { col: []const u8, dir: []const u8 }) = .empty,
    limit_val: ?usize = null,
    offset_val: ?usize = null,
    for_update: bool = false,

    pub fn init(allocator: std.mem.Allocator, conn: *Connection, table_name: []const u8) QueryBuilder {
        return .{ .allocator = allocator, .conn = conn, .table_name = table_name };
    }

    pub fn deinit(self: *QueryBuilder) void {
        self.wheres.deinit(self.allocator);
        self.joins.deinit(self.allocator);
        self.then_by.deinit(self.allocator);
    }

    /// Quotes a column name. Once the query joins another table, `"users.name"` is the column of that table.
    fn quoteCol(self: *const QueryBuilder, allocator: std.mem.Allocator, col: []const u8) ![]u8 {
        const d = self.conn.dialect;
        if (self.joins.items.len == 0) return d.quoteIdent(allocator, col);
        const dot = std.mem.indexOfScalar(u8, col, '.') orelse return d.quoteIdent(allocator, col);
        const t = try d.quoteIdent(allocator, col[0..dot]);
        defer allocator.free(t);
        const c = try d.quoteIdent(allocator, col[dot + 1 ..]);
        defer allocator.free(c);
        return std.mem.concat(allocator, u8, &.{ t, ".", c });
    }

    /// `join("users", "users.id", "=", "notes.user_id")`. Select the columns you need with `select`: two tables with a
    /// column of the same name give only one of them.
    pub fn join(self: *QueryBuilder, other: []const u8, left: []const u8, op: []const u8, right: []const u8) !*QueryBuilder {
        try self.joins.append(self.allocator, .{ .kind = " INNER JOIN ", .table = other, .left = left, .op = try canonicalOp(op), .right = right });
        return self;
    }

    /// As `join`, keeping the rows that have no match.
    pub fn leftJoin(self: *QueryBuilder, other: []const u8, left: []const u8, op: []const u8, right: []const u8) !*QueryBuilder {
        try self.joins.append(self.allocator, .{ .kind = " LEFT JOIN ", .table = other, .left = left, .op = try canonicalOp(op), .right = right });
        return self;
    }

    /// Raw SQL select list (`"id, name"`, `"COUNT(*) AS n"`): never pass user input here; use
    /// `selectColumns` for names that come from a request.
    pub fn select(self: *QueryBuilder, cols: []const u8) *QueryBuilder {
        self.select_cols = cols;
        return self;
    }

    /// Select list of quoted column names. The returned SQL fragment is owned by the caller and must
    /// outlive the builder.
    pub fn selectColumns(self: *QueryBuilder, allocator: std.mem.Allocator, cols: []const []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (cols, 0..) |c, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            const q = try self.quoteCol(allocator, c);
            defer allocator.free(q);
            try out.appendSlice(allocator, q);
        }
        const owned = try out.toOwnedSlice(allocator);
        self.select_cols = owned;
        return owned;
    }

    pub fn where(self: *QueryBuilder, col: []const u8, val: Value) !*QueryBuilder {
        try self.wheres.append(self.allocator, .{ .col = col, .op = "=", .val = val });
        return self;
    }

    pub fn whereOp(self: *QueryBuilder, col: []const u8, op: []const u8, val: Value) !*QueryBuilder {
        try self.wheres.append(self.allocator, .{ .col = col, .op = try canonicalOp(op), .val = val });
        return self;
    }

    pub fn orWhere(self: *QueryBuilder, col: []const u8, op: []const u8, val: Value) !*QueryBuilder {
        try self.wheres.append(self.allocator, .{ .col = col, .op = try canonicalOp(op), .val = val, .is_or = true });
        return self;
    }

    pub fn whereNull(self: *QueryBuilder, col: []const u8) !*QueryBuilder {
        try self.wheres.append(self.allocator, .{ .col = col, .op = "IS NULL", .val = null });
        return self;
    }

    pub fn whereNotNull(self: *QueryBuilder, col: []const u8) !*QueryBuilder {
        try self.wheres.append(self.allocator, .{ .col = col, .op = "IS NOT NULL", .val = null });
        return self;
    }

    /// `col` is one of `vals`; an empty list matches no row. `vals` must live until the query has run.
    pub fn whereIn(self: *QueryBuilder, col: []const u8, vals: []const Value) !*QueryBuilder {
        try self.wheres.append(self.allocator, .{ .col = col, .op = "IN", .val = null, .list = vals });
        return self;
    }

    /// `col` is none of `vals`; an empty list matches every row.
    pub fn whereNotIn(self: *QueryBuilder, col: []const u8, vals: []const Value) !*QueryBuilder {
        try self.wheres.append(self.allocator, .{ .col = col, .op = "NOT IN", .val = null, .list = vals });
        return self;
    }

    pub fn groupBy(self: *QueryBuilder, cols: []const []const u8) *QueryBuilder {
        self.group_cols = cols;
        return self;
    }

    /// For `groupBy`: `col` is a name from the select list, as `n` in `select("user_id, COUNT(*) AS n")`.
    pub fn havingOp(self: *QueryBuilder, col: []const u8, op: []const u8, val: Value) !*QueryBuilder {
        self.having = .{ .col = col, .op = try canonicalOp(op), .val = val };
        return self;
    }

    /// Sorts rows that `orderBy` leaves equal.
    pub fn thenBy(self: *QueryBuilder, col: []const u8, dir_str: []const u8) !*QueryBuilder {
        try self.then_by.append(self.allocator, .{ .col = col, .dir = if (std.ascii.eqlIgnoreCase(dir_str, "DESC")) "DESC" else "ASC" });
        return self;
    }

    pub fn orderBy(self: *QueryBuilder, col: []const u8, dir_str: []const u8) *QueryBuilder {
        self.order_by_col = col;
        self.order_dir = if (std.ascii.eqlIgnoreCase(dir_str, "DESC")) "DESC" else "ASC";
        return self;
    }

    pub fn limit(self: *QueryBuilder, n: usize) *QueryBuilder {
        self.limit_val = n;
        return self;
    }

    pub fn offset(self: *QueryBuilder, n: usize) *QueryBuilder {
        self.offset_val = n;
        return self;
    }

    pub fn lockForUpdate(self: *QueryBuilder) *QueryBuilder {
        self.for_update = true;
        return self;
    }

    pub fn get(self: *QueryBuilder, allocator: std.mem.Allocator) !QueryResult {
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(allocator);
        var args: std.ArrayList(Value) = .empty;
        defer args.deinit(allocator);

        const qtable = try self.conn.dialect.quoteIdent(allocator, self.table_name);
        defer allocator.free(qtable);

        try sql.appendSlice(allocator, "SELECT ");
        try sql.appendSlice(allocator, self.select_cols);
        try sql.appendSlice(allocator, " FROM ");
        try sql.appendSlice(allocator, qtable);
        for (self.joins.items) |j| {
            const t = try self.conn.dialect.quoteIdent(allocator, j.table);
            defer allocator.free(t);
            const l = try self.quoteCol(allocator, j.left);
            defer allocator.free(l);
            const r = try self.quoteCol(allocator, j.right);
            defer allocator.free(r);
            try sql.print(allocator, "{s}{s} ON {s} {s} {s}", .{ j.kind, t, l, j.op, r });
        }
        try self.appendWhereSql(allocator, &sql, &args);

        for (self.group_cols, 0..) |gcol, i| {
            const qcol = try self.quoteCol(allocator, gcol);
            defer allocator.free(qcol);
            try sql.appendSlice(allocator, if (i == 0) " GROUP BY " else ", ");
            try sql.appendSlice(allocator, qcol);
        }
        if (self.having) |h| {
            const qcol = try self.quoteCol(allocator, h.col);
            defer allocator.free(qcol);
            try args.append(allocator, h.val.?);
            const ph = try self.conn.dialect.placeholder(allocator, args.items.len);
            defer allocator.free(ph);
            try sql.print(allocator, " HAVING {s} {s} {s}", .{ qcol, h.op, ph });
        }
        if (self.order_by_col) |ocol| {
            const qcol = try self.quoteCol(allocator, ocol);
            defer allocator.free(qcol);
            try sql.appendSlice(allocator, " ORDER BY ");
            try sql.appendSlice(allocator, qcol);
            try sql.append(allocator, ' ');
            try sql.appendSlice(allocator, self.order_dir);
        }
        for (self.then_by.items, 0..) |o, i| {
            const qcol = try self.quoteCol(allocator, o.col);
            defer allocator.free(qcol);
            try sql.print(allocator, "{s}{s} {s}", .{ if (i == 0 and self.order_by_col == null) " ORDER BY " else ", ", qcol, o.dir });
        }
        if (self.limit_val) |lim| {
            const s = try std.fmt.allocPrint(allocator, " LIMIT {d}", .{lim});
            defer allocator.free(s);
            try sql.appendSlice(allocator, s);
        }
        if (self.offset_val) |off| {
            // SQLite and MySQL take an OFFSET only after a LIMIT
            if (self.limit_val == null) switch (self.conn.dialect) {
                .sqlite => try sql.appendSlice(allocator, " LIMIT -1"),
                .mysql => try sql.appendSlice(allocator, " LIMIT 18446744073709551615"),
                else => {},
            };
            const s = try std.fmt.allocPrint(allocator, " OFFSET {d}", .{off});
            defer allocator.free(s);
            try sql.appendSlice(allocator, s);
        }
        if (self.for_update and self.conn.dialect != .sqlite) {
            try sql.appendSlice(allocator, " FOR UPDATE");
        }

        if (self.conn.read_hook) |hook| {
            var id_val_buf: [32]u8 = undefined;
            var id_filter: ?[]const u8 = null;
            for (self.wheres.items) |w| {
                if (std.mem.eql(u8, w.col, "id") and w.val != null) {
                    id_filter = switch (w.val.?) {
                        .int => |v| std.fmt.bufPrint(&id_val_buf, "{d}", .{v}) catch null,
                        .text => |t| t,
                        else => null,
                    };
                }
            }
            hook(self.conn.read_hook_ctx, .{ .table = self.table_name, .id_filter = id_filter });
            for (self.joins.items) |j| hook(self.conn.read_hook_ctx, .{ .table = j.table });
        }

        return self.conn.query(allocator, sql.items, args.items);
    }

    /// The number of rows the query matches; `limit`, `offset` and `orderBy` don't count.
    pub fn count(self: *QueryBuilder) !i64 {
        if (self.group_cols.len > 0) {
            var all = try self.aggregate("1 AS cnt");
            defer all.deinit();
            return @intCast(all.rows.items.len);
        }
        var res = try self.aggregate("COUNT(*) AS cnt");
        defer res.deinit();
        if (res.rows.items.len == 0) return 0;
        return res.rows.items[0].getInt("cnt") orelse 0;
    }

    fn aggregate(self: *QueryBuilder, expr: []const u8) !QueryResult {
        var q = self.*;
        q.select_cols = expr;
        q.limit_val = null;
        q.offset_val = null;
        q.order_by_col = null;
        q.then_by = .empty;
        q.for_update = false;
        return q.get(self.allocator);
    }

    fn number(self: *QueryBuilder, comptime func: []const u8, col: []const u8) !?f64 {
        const qcol = try self.quoteCol(self.allocator, col);
        defer self.allocator.free(qcol);
        const expr = try std.fmt.allocPrint(self.allocator, func ++ "({s}) AS n", .{qcol});
        defer self.allocator.free(expr);
        var res = try self.aggregate(expr);
        defer res.deinit();
        if (res.rows.items.len == 0) return null;
        return switch (res.rows.items[0].get("n") orelse return null) {
            .int => |v| @floatFromInt(v),
            .float => |v| v,
            else => null,
        };
    }

    /// The sum of a column, 0 without rows. `min`, `max` and `avg` give null without rows.
    pub fn sum(self: *QueryBuilder, col: []const u8) !f64 {
        return try self.number("SUM", col) orelse 0;
    }

    pub fn avg(self: *QueryBuilder, col: []const u8) !?f64 {
        return self.number("AVG", col);
    }

    pub fn min(self: *QueryBuilder, col: []const u8) !?f64 {
        return self.number("MIN", col);
    }

    pub fn max(self: *QueryBuilder, col: []const u8) !?f64 {
        return self.number("MAX", col);
    }

    pub fn exists(self: *QueryBuilder) !bool {
        var q = self.*;
        q.select_cols = "1 AS x";
        q.limit_val = 1;
        q.order_by_col = null;
        q.then_by = .empty;
        var res = try q.get(self.allocator);
        defer res.deinit();
        return res.rows.items.len > 0;
    }

    /// The values of one column: `try q.pluck([]const u8, allocator, "title")`. Null values are left out.
    pub fn pluck(self: *QueryBuilder, comptime T: type, allocator: std.mem.Allocator, col: []const u8) ![]T {
        const qcol = try self.quoteCol(self.allocator, col);
        defer self.allocator.free(qcol);
        const expr = try std.fmt.allocPrint(self.allocator, "{s} AS v", .{qcol});
        defer self.allocator.free(expr);
        var q = self.*;
        q.select_cols = expr;
        var res = try q.get(self.allocator);
        defer res.deinit();
        var out: std.ArrayList(T) = .empty;
        errdefer {
            if (@typeInfo(T) == .pointer) for (out.items) |t| allocator.free(t);
            out.deinit(allocator);
        }
        try out.ensureTotalCapacity(allocator, res.rows.items.len);
        for (res.rows.items) |*row| {
            const v = row.get("v") orelse continue;
            if (v == .null_val) continue;
            out.appendAssumeCapacity(try valueAs(T, allocator, v));
        }
        return out.toOwnedSlice(allocator);
    }

    /// One page of the rows (the first page is 1) and how many there are in all. Give the query an `orderBy`.
    pub fn paginate(self: *QueryBuilder, allocator: std.mem.Allocator, page_number: usize, per_page: usize) !Pagination {
        const size = std.math.clamp(per_page, 1, 1000);
        const total = try self.count();
        const last = @max(1, std.math.divCeil(usize, @intCast(total), size) catch 1);
        const page = std.math.clamp(page_number, 1, last);
        var q = self.*;
        q.limit_val = size;
        q.offset_val = (page - 1) * size;
        return .{ .rows = try q.get(allocator), .total = total, .page = page, .per_page = size, .last_page = last };
    }

    /// Refuses what an UPDATE or DELETE would leave out of its SQL: it would change every row that the conditions match.
    fn onlyWheres(self: *const QueryBuilder) !void {
        if (self.joins.items.len > 0) return error.JoinNotSupported;
        if (self.group_cols.len > 0) return error.GroupByNotSupported;
        if (self.having != null) return error.HavingNotSupported;
        if (self.limit_val != null) return error.LimitNotSupported;
        if (self.offset_val != null) return error.OffsetNotSupported;
    }

    /// Adds `by` (negative to take away) to a number column, in the database.
    pub fn increment(self: *QueryBuilder, col: []const u8, by: i64) !i64 {
        const a = self.allocator;
        try self.onlyWheres();
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(a);
        var args: std.ArrayList(Value) = .empty;
        defer args.deinit(a);
        const t = try self.conn.dialect.quoteIdent(a, self.table_name);
        defer a.free(t);
        const c = try self.conn.dialect.quoteIdent(a, col);
        defer a.free(c);
        const ph = try self.conn.dialect.placeholder(a, 1);
        defer a.free(ph);
        try sql.print(a, "UPDATE {s} SET {s} = {s} + {s}", .{ t, c, c, ph });
        try args.append(a, .{ .int = by });
        try self.appendWhereSql(a, &sql, &args);
        const changed = try self.conn.execute(sql.items, args.items);
        self.conn.notifyWrite(.{ .table = self.table_name, .action = "update" });
        return changed;
    }

    pub fn insertGetId(self: *QueryBuilder, cols: []const []const u8, vals: []const Value) !i64 {
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);
        const qtable = try self.conn.dialect.quoteIdent(self.allocator, self.table_name);
        defer self.allocator.free(qtable);

        try sql.appendSlice(self.allocator, "INSERT INTO ");
        try sql.appendSlice(self.allocator, qtable);
        try sql.appendSlice(self.allocator, " (");
        for (cols, 0..) |col, i| {
            if (i > 0) try sql.appendSlice(self.allocator, ", ");
            const qcol = try self.conn.dialect.quoteIdent(self.allocator, col);
            defer self.allocator.free(qcol);
            try sql.appendSlice(self.allocator, qcol);
        }
        try sql.appendSlice(self.allocator, ") VALUES (");
        for (vals, 0..) |_, i| {
            if (i > 0) try sql.appendSlice(self.allocator, ", ");
            const ph = try self.conn.dialect.placeholder(self.allocator, i + 1);
            defer self.allocator.free(ph);
            try sql.appendSlice(self.allocator, ph);
        }
        try sql.append(self.allocator, ')');

        const row_id = try self.conn.insert(sql.items, vals);
        self.conn.notifyWrite(.{ .table = self.table_name, .action = "insert", .row_id = row_id });
        return row_id;
    }

    /// Changes the rows that the conditions match, and says how many. After `join`, `groupBy`, `havingOp`, `limit` or
    /// `offset` it is an error (`error.LimitNotSupported`, ...), as it is for `increment` and `delete`.
    pub fn update(self: *QueryBuilder, cols: []const []const u8, vals: []const Value) !i64 {
        try self.onlyWheres();
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);
        var args: std.ArrayList(Value) = .empty;
        defer args.deinit(self.allocator);

        const qtable = try self.conn.dialect.quoteIdent(self.allocator, self.table_name);
        defer self.allocator.free(qtable);

        try sql.appendSlice(self.allocator, "UPDATE ");
        try sql.appendSlice(self.allocator, qtable);
        try sql.appendSlice(self.allocator, " SET ");
        for (cols, 0..) |col, i| {
            if (i > 0) try sql.appendSlice(self.allocator, ", ");
            const qcol = try self.conn.dialect.quoteIdent(self.allocator, col);
            defer self.allocator.free(qcol);
            try sql.appendSlice(self.allocator, qcol);
            try sql.appendSlice(self.allocator, " = ");
            const ph = try self.conn.dialect.placeholder(self.allocator, args.items.len + 1);
            defer self.allocator.free(ph);
            try sql.appendSlice(self.allocator, ph);
            try args.append(self.allocator, vals[i]);
        }
        try self.appendWhereSql(self.allocator, &sql, &args);
        const changed = try self.conn.execute(sql.items, args.items);
        self.conn.notifyWrite(.{ .table = self.table_name, .action = "update" });
        return changed;
    }

    pub fn delete(self: *QueryBuilder) !i64 {
        try self.onlyWheres();
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);
        var args: std.ArrayList(Value) = .empty;
        defer args.deinit(self.allocator);

        const qtable = try self.conn.dialect.quoteIdent(self.allocator, self.table_name);
        defer self.allocator.free(qtable);

        try sql.appendSlice(self.allocator, "DELETE FROM ");
        try sql.appendSlice(self.allocator, qtable);
        try self.appendWhereSql(self.allocator, &sql, &args);
        const changed = try self.conn.execute(sql.items, args.items);
        self.conn.notifyWrite(.{ .table = self.table_name, .action = "delete" });
        return changed;
    }

    pub fn upsert(self: *QueryBuilder, cols: []const []const u8, vals: []const Value, conflict_col: []const u8) !i64 {
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);
        const qtable = try self.conn.dialect.quoteIdent(self.allocator, self.table_name);
        defer self.allocator.free(qtable);
        const qconf = try self.conn.dialect.quoteIdent(self.allocator, conflict_col);
        defer self.allocator.free(qconf);

        try sql.appendSlice(self.allocator, "INSERT INTO ");
        try sql.appendSlice(self.allocator, qtable);
        try sql.appendSlice(self.allocator, " (");
        for (cols, 0..) |col, i| {
            if (i > 0) try sql.appendSlice(self.allocator, ", ");
            const qcol = try self.conn.dialect.quoteIdent(self.allocator, col);
            defer self.allocator.free(qcol);
            try sql.appendSlice(self.allocator, qcol);
        }
        try sql.appendSlice(self.allocator, ") VALUES (");
        for (vals, 0..) |_, i| {
            if (i > 0) try sql.appendSlice(self.allocator, ", ");
            const ph = try self.conn.dialect.placeholder(self.allocator, i + 1);
            defer self.allocator.free(ph);
            try sql.appendSlice(self.allocator, ph);
        }
        try sql.appendSlice(self.allocator, ") ON CONFLICT(");
        try sql.appendSlice(self.allocator, qconf);
        try sql.appendSlice(self.allocator, ") DO UPDATE SET ");
        var ucount: usize = 0;
        for (cols) |col| {
            if (std.mem.eql(u8, col, conflict_col)) continue;
            if (ucount > 0) try sql.appendSlice(self.allocator, ", ");
            const qcol = try self.conn.dialect.quoteIdent(self.allocator, col);
            defer self.allocator.free(qcol);
            try sql.appendSlice(self.allocator, qcol);
            try sql.appendSlice(self.allocator, " = excluded.");
            try sql.appendSlice(self.allocator, qcol);
            ucount += 1;
        }
        const changed = try self.conn.execute(sql.items, vals);
        self.conn.notifyWrite(.{ .table = self.table_name, .action = "upsert" });
        return changed;
    }

    fn appendWhereSql(self: *const QueryBuilder, allocator: std.mem.Allocator, sql: *std.ArrayList(u8), args: *std.ArrayList(Value)) !void {
        if (self.wheres.items.len == 0 and self.always_null == null) return;
        try sql.appendSlice(allocator, " WHERE ");
        // (in brackets, or an `orWhere` would be beside what always holds)
        const brackets = self.always_null != null and self.wheres.items.len > 1;
        if (self.always_null) |col| {
            const qcol = try self.quoteCol(allocator, col);
            defer allocator.free(qcol);
            try sql.print(allocator, "{s} IS NULL", .{qcol});
            if (self.wheres.items.len > 0) try sql.appendSlice(allocator, " AND ");
        }
        if (brackets) try sql.append(allocator, '(');
        for (self.wheres.items, 0..) |w, idx| {
            if (idx > 0) try sql.appendSlice(allocator, if (w.is_or) " OR " else " AND ");
            if (w.list) |vals| if (vals.len == 0) {
                try sql.appendSlice(allocator, if (std.mem.eql(u8, w.op, "IN")) "1 = 0" else "1 = 1");
                continue;
            };
            const qcol = try self.quoteCol(allocator, w.col);
            defer allocator.free(qcol);
            try sql.appendSlice(allocator, qcol);
            try sql.append(allocator, ' ');
            try sql.appendSlice(allocator, w.op);
            if (w.val) |v| {
                try sql.append(allocator, ' ');
                const ph = try self.conn.dialect.placeholder(allocator, args.items.len + 1);
                defer allocator.free(ph);
                try sql.appendSlice(allocator, ph);
                try args.append(allocator, v);
            }
            if (w.list) |vals| {
                for (vals, 0..) |v, i| {
                    const ph = try self.conn.dialect.placeholder(allocator, args.items.len + 1);
                    defer allocator.free(ph);
                    try sql.appendSlice(allocator, if (i == 0) " (" else ", ");
                    try sql.appendSlice(allocator, ph);
                    try args.append(allocator, v);
                }
                try sql.append(allocator, ')');
            }
        }
        if (brackets) try sql.append(allocator, ')');
    }
};

pub const SchemaColumn = struct {
    name: []const u8,
    sql_type: []const u8,
    not_null: bool = true,
    primary_key: bool = false,
    auto_increment: bool = false,
    unique: bool = false,
    /// Raw SQL, as `CURRENT_TIMESTAMP`. `default_value` is written as a quoted literal.
    default_sql: ?[]const u8 = null,
    default_value: ?Value = null,
    max_length: ?u32 = null,
    references: ?struct { table: []const u8, col: []const u8 } = null,
    on_delete: ?OnDelete = null,
};

pub const OnDelete = enum { cascade, set_null, restrict };

/// Builds `CREATE TABLE` and `ALTER TABLE`. The column methods add a column; `nullable`, `unique`, `default`,
/// `references` and `onDelete` change the one added last.
pub const TableBuilder = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    columns: std.ArrayList(SchemaColumn) = .empty,
    indexes: std.ArrayList(struct { cols: []const []const u8, unique: bool }) = .empty,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) TableBuilder {
        return .{ .allocator = allocator, .name = name };
    }

    pub fn deinit(self: *TableBuilder) void {
        self.columns.deinit(self.allocator);
        self.indexes.deinit(self.allocator);
    }

    pub fn column(self: *TableBuilder, col: SchemaColumn) !*TableBuilder {
        try self.columns.append(self.allocator, col);
        return self;
    }

    pub fn id(self: *TableBuilder) !*TableBuilder {
        return self.column(.{ .name = "id", .sql_type = "INTEGER", .primary_key = true, .auto_increment = true });
    }

    pub fn string(self: *TableBuilder, col: []const u8) !*TableBuilder {
        return self.column(.{ .name = col, .sql_type = "TEXT" });
    }

    /// Text of at most `max_chars` characters: the database refuses longer ones.
    pub fn stringMax(self: *TableBuilder, col: []const u8, max_chars: u32) !*TableBuilder {
        return self.column(.{ .name = col, .sql_type = "TEXT", .max_length = max_chars });
    }

    pub fn integer(self: *TableBuilder, col: []const u8) !*TableBuilder {
        return self.column(.{ .name = col, .sql_type = "INTEGER" });
    }

    pub fn float(self: *TableBuilder, col: []const u8) !*TableBuilder {
        return self.column(.{ .name = col, .sql_type = "REAL" });
    }

    pub fn boolean(self: *TableBuilder, col: []const u8) !*TableBuilder {
        return self.column(.{ .name = col, .sql_type = "INTEGER", .default_sql = "0" });
    }

    /// `YYYY-MM-DD HH:MM:SS` in UTC, as `CURRENT_TIMESTAMP` gives it.
    pub fn dateTime(self: *TableBuilder, col: []const u8) !*TableBuilder {
        return self.column(.{ .name = col, .sql_type = "TEXT" });
    }

    /// `foreignId("user_id", "users")`: an integer that must be the `id` of a row of that table.
    pub fn foreignId(self: *TableBuilder, col: []const u8, table: []const u8) !*TableBuilder {
        return (try self.integer(col)).references(table, "id");
    }

    fn last(self: *TableBuilder) *SchemaColumn {
        std.debug.assert(self.columns.items.len > 0); // add a column first
        return &self.columns.items[self.columns.items.len - 1];
    }

    pub fn nullable(self: *TableBuilder) *TableBuilder {
        self.last().not_null = false;
        return self;
    }

    pub fn unique(self: *TableBuilder) *TableBuilder {
        self.last().unique = true;
        return self;
    }

    pub fn default(self: *TableBuilder, value: Value) *TableBuilder {
        self.last().default_value = value;
        return self;
    }

    pub fn references(self: *TableBuilder, table: []const u8, col: []const u8) *TableBuilder {
        self.last().references = .{ .table = table, .col = col };
        return self;
    }

    pub fn onDelete(self: *TableBuilder, what: OnDelete) *TableBuilder {
        self.last().on_delete = what;
        return self;
    }

    /// An index over these columns, so that looking rows up by them is fast.
    pub fn index(self: *TableBuilder, cols: []const []const u8) !*TableBuilder {
        try self.indexes.append(self.allocator, .{ .cols = cols, .unique = false });
        return self;
    }

    /// No two rows may have the same values in these columns together.
    pub fn uniqueIndex(self: *TableBuilder, cols: []const []const u8) !*TableBuilder {
        try self.indexes.append(self.allocator, .{ .cols = cols, .unique = true });
        return self;
    }

    pub fn timestamps(self: *TableBuilder) !*TableBuilder {
        _ = try self.column(.{ .name = "created_at", .sql_type = "TEXT", .default_sql = "CURRENT_TIMESTAMP" });
        return self.column(.{ .name = "updated_at", .sql_type = "TEXT", .default_sql = "CURRENT_TIMESTAMP" });
    }

    pub fn softDeletes(self: *TableBuilder) !*TableBuilder {
        return self.column(.{ .name = "deleted_at", .sql_type = "TEXT", .not_null = false });
    }

    fn ident(out: *std.ArrayList(u8), a: std.mem.Allocator, name: []const u8) !void {
        const q = try Dialect.sqlite.quoteIdent(a, name);
        defer a.free(q);
        try out.appendSlice(a, q);
    }

    fn literal(out: *std.ArrayList(u8), a: std.mem.Allocator, v: Value) !void {
        switch (v) {
            .null_val => try out.appendSlice(a, "NULL"),
            .int => |n| try out.print(a, "{d}", .{n}),
            .float => |n| if (std.math.isFinite(n)) try out.print(a, "{d}", .{n}) else return error.InvalidDefault,
            .bool_val => |b| try out.appendSlice(a, if (b) "1" else "0"),
            .text => |t| {
                if (std.mem.indexOfScalar(u8, t, 0) != null) return error.InvalidText;
                try out.append(a, '\'');
                for (t) |c| {
                    if (c == '\'') try out.append(a, '\'');
                    try out.append(a, c);
                }
                try out.append(a, '\'');
            },
        }
    }

    fn columnSql(out: *std.ArrayList(u8), a: std.mem.Allocator, c: SchemaColumn) !void {
        try ident(out, a, c.name);
        try out.print(a, " {s}", .{c.sql_type});
        if (c.primary_key) try out.appendSlice(a, " PRIMARY KEY");
        if (c.auto_increment) try out.appendSlice(a, " AUTOINCREMENT");
        if (c.not_null and !c.primary_key) try out.appendSlice(a, " NOT NULL");
        if (c.unique) try out.appendSlice(a, " UNIQUE");
        if (c.default_value) |v| {
            try out.appendSlice(a, " DEFAULT ");
            try literal(out, a, v);
        } else if (c.default_sql) |d| try out.print(a, " DEFAULT {s}", .{d});
        if (c.max_length) |n| {
            try out.appendSlice(a, " CHECK (length(");
            try ident(out, a, c.name);
            try out.print(a, ") <= {d})", .{n});
        }
        if (c.references) |r| {
            try out.appendSlice(a, " REFERENCES ");
            try ident(out, a, r.table);
            try out.appendSlice(a, " (");
            try ident(out, a, r.col);
            try out.append(a, ')');
            if (c.on_delete) |d| try out.appendSlice(a, switch (d) {
                .cascade => " ON DELETE CASCADE",
                .set_null => " ON DELETE SET NULL",
                .restrict => " ON DELETE RESTRICT",
            });
        }
    }

    fn indexSql(self: *const TableBuilder, out: *std.ArrayList(u8), a: std.mem.Allocator) !void {
        for (self.indexes.items) |ix| {
            try out.appendSlice(a, if (ix.unique) "; CREATE UNIQUE INDEX IF NOT EXISTS " else "; CREATE INDEX IF NOT EXISTS ");
            var name: std.ArrayList(u8) = .empty;
            defer name.deinit(a);
            try name.print(a, "{s}_{s}", .{ if (ix.unique) "ux" else "ix", self.name });
            for (ix.cols) |c| try name.print(a, "_{s}", .{c});
            try ident(out, a, name.items);
            try out.appendSlice(a, " ON ");
            try ident(out, a, self.name);
            for (ix.cols, 0..) |c, i| {
                try out.appendSlice(a, if (i == 0) " (" else ", ");
                try ident(out, a, c);
            }
            try out.append(a, ')');
        }
    }

    /// `CREATE TABLE`, and its indexes after a `;`. Run it with `conn.exec`.
    pub fn toCreateSql(self: *const TableBuilder, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "CREATE TABLE IF NOT EXISTS ");
        try ident(&out, allocator, self.name);
        try out.appendSlice(allocator, " (");
        for (self.columns.items, 0..) |c, idx| {
            if (idx > 0) try out.appendSlice(allocator, ", ");
            try columnSql(&out, allocator, c);
        }
        try out.append(allocator, ')');
        try self.indexSql(&out, allocator);
        return out.toOwnedSlice(allocator);
    }

    /// `ALTER TABLE ... ADD COLUMN` for each column, and the indexes. SQLite wants a default or `nullable()` here.
    pub fn toAlterSql(self: *const TableBuilder, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.columns.items, 0..) |c, idx| {
            if (idx > 0) try out.appendSlice(allocator, "; ");
            try out.appendSlice(allocator, "ALTER TABLE ");
            try ident(&out, allocator, self.name);
            try out.appendSlice(allocator, " ADD COLUMN ");
            try columnSql(&out, allocator, c);
        }
        try self.indexSql(&out, allocator);
        return out.toOwnedSlice(allocator);
    }
};

pub const Migration = struct {
    name: []const u8,
    up_sql: []const u8,
    /// Undoes `up_sql`. When it is empty, `rollback` refuses with `error.MigrationNotReversible`.
    down_sql: []const u8,

    /// Splits a migration file: the SQL after a line `-- up`, and the SQL after a line `-- down`. A file without
    /// these lines is all up.
    pub fn parse(name: []const u8, text: []const u8) Migration {
        var up_from: usize = 0;
        var up_to: usize = text.len;
        var down: []const u8 = "";
        var pos: usize = 0;
        while (pos < text.len) {
            const eol = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
            const line = std.mem.trim(u8, text[pos..eol], " \t\r");
            const next = @min(eol + 1, text.len);
            if (std.mem.startsWith(u8, line, "--")) {
                const word = std.mem.trim(u8, line[2..], " \t");
                if (std.ascii.eqlIgnoreCase(word, "up")) {
                    up_from = next;
                } else if (std.ascii.eqlIgnoreCase(word, "down")) {
                    up_to = pos;
                    down = text[next..];
                    break;
                }
            }
            pos = next;
        }
        return .{ .name = name, .up_sql = text[@min(up_from, up_to)..up_to], .down_sql = down };
    }
};

pub const MigrationState = struct { name: []const u8, batch: ?i64 };

pub const Migrator = struct {
    allocator: std.mem.Allocator,
    conn: *Connection,
    migrations: std.ArrayList(Migration) = .empty,
    /// The migration that `migrate` or `rollback` stopped at.
    failed: ?[]const u8 = null,
    owned: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, conn: *Connection) Migrator {
        return .{ .allocator = allocator, .conn = conn };
    }

    pub fn deinit(self: *Migrator) void {
        self.migrations.deinit(self.allocator);
        for (self.owned.items) |o| self.allocator.free(o);
        self.owned.deinit(self.allocator);
    }

    pub fn add(self: *Migrator, m: Migration) !void {
        try self.migrations.append(self.allocator, m);
    }

    /// Adds the `.sql` files of a folder, in the order of their names. Nothing when there is no such folder.
    pub fn addDir(self: *Migrator, io: std.Io, dir: []const u8) !void {
        var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer d.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var it = d.iterate();
        while (try it.next(io)) |entry| if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".sql")) {
            try names.append(self.allocator, try self.own(try self.allocator.dupe(u8, entry.name)));
        };
        // A folder lists its files in any order
        std.mem.sort([]const u8, names.items, {}, struct {
            fn f(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.f);
        for (names.items) |n| try self.add(.parse(n, try self.own(try d.readFileAlloc(io, n, self.allocator, .limited(2 * 1024 * 1024)))));
    }

    fn own(self: *Migrator, bytes: []u8) ![]u8 {
        errdefer self.allocator.free(bytes);
        try self.owned.append(self.allocator, bytes);
        return bytes;
    }

    fn ensureTable(self: *Migrator) !void {
        try self.conn.exec(
            "CREATE TABLE IF NOT EXISTS \"_lyn_migrations\" (" ++
                "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
                "name TEXT NOT NULL UNIQUE, " ++
                "batch INTEGER NOT NULL, " ++
                "applied_at TEXT DEFAULT CURRENT_TIMESTAMP)",
        );
    }

    fn lastBatch(self: *Migrator) !i64 {
        var res = try self.conn.query(self.allocator, "SELECT COALESCE(MAX(batch), 0) AS b FROM \"_lyn_migrations\"", &.{});
        defer res.deinit();
        return if (res.rows.items.len > 0) (res.rows.items[0].getInt("b") orelse 0) else 0;
    }

    fn batchOf(self: *Migrator, name: []const u8) !?i64 {
        var res = try self.conn.query(self.allocator, "SELECT batch FROM \"_lyn_migrations\" WHERE name = ?", &.{.{ .text = name }});
        defer res.deinit();
        return if (res.rows.items.len > 0) res.rows.items[0].getInt("batch") else null;
    }

    pub fn migrate(self: *Migrator) !usize {
        try self.ensureTable();
        const next_batch = try self.lastBatch() + 1;
        var applied: usize = 0;
        for (self.migrations.items) |m| {
            self.failed = m.name;
            try self.conn.begin(true);
            errdefer self.conn.rollback() catch {};
            // Inside the transaction: two servers that start together apply it once
            if (try self.batchOf(m.name) != null) {
                try self.conn.rollback();
                continue;
            }
            try self.conn.exec(m.up_sql);
            _ = try self.conn.execute(
                "INSERT INTO \"_lyn_migrations\" (name, batch) VALUES (?, ?)",
                &.{ .{ .text = m.name }, .{ .int = next_batch } },
            );
            try self.conn.commit();
            applied += 1;
        }
        self.failed = null;
        return applied;
    }

    /// Undoes the last `steps` batches (one batch is what one `migrate` applied), the newest migration first. Each
    /// migration is undone whole or not at all.
    pub fn rollback(self: *Migrator, steps: usize) !usize {
        try self.ensureTable();
        var rolled: usize = 0;
        for (0..steps) |_| {
            const batch = try self.lastBatch();
            if (batch == 0) break;
            var names = try self.conn.query(
                self.allocator,
                "SELECT name FROM \"_lyn_migrations\" WHERE batch = ? ORDER BY id DESC",
                &.{.{ .int = batch }},
            );
            defer names.deinit();
            for (names.rows.items) |*row| {
                const mname = row.getText("name") orelse continue;
                const m = for (self.migrations.items) |m| {
                    if (std.mem.eql(u8, m.name, mname)) break m;
                } else return error.MigrationMissing;
                self.failed = m.name;
                if (std.mem.trim(u8, m.down_sql, " \t\r\n;").len == 0) return error.MigrationNotReversible;
                try self.conn.begin(true);
                errdefer self.conn.rollback() catch {};
                try self.conn.exec(m.down_sql);
                _ = try self.conn.execute("DELETE FROM \"_lyn_migrations\" WHERE name = ?", &.{.{ .text = mname }});
                try self.conn.commit();
                rolled += 1;
            }
        }
        self.failed = null;
        return rolled;
    }

    /// Every migration with the batch it was applied in, or null. Free the list, not the names.
    pub fn status(self: *Migrator) ![]MigrationState {
        try self.ensureTable();
        const out = try self.allocator.alloc(MigrationState, self.migrations.items.len);
        errdefer self.allocator.free(out);
        for (self.migrations.items, out) |m, *st| st.* = .{ .name = m.name, .batch = try self.batchOf(m.name) };
        return out;
    }
};

/// The database of the running app: the one at `DB_PATH`, or the one its setup gave to `useDb`. For server functions,
/// job handlers and scheduled tasks.
pub fn default() error{NoDatabase}!*Connection {
    return @import("../core/running.zig").db() orelse error.NoDatabase;
}

/// How the rows of one table belong to those of another. Put them in `ModelRepo.relations` and load them with `load`.
pub const Relation = struct {
    name: []const u8,
    kind: enum { belongs_to, has_one, has_many, belongs_to_many },
    /// The other table.
    repo: *const ModelRepo,
    /// `belongs_to`: the column of this table with the other row's id. Otherwise the column that has this row's id, in
    /// the other table or in the pivot table.
    foreign_key: []const u8,
    /// `belongs_to_many`: the table between the two, and its column with the other row's id.
    pivot_table: []const u8 = "",
    pivot_other_key: []const u8 = "",
};

/// A table with the columns that may be written (`fillable`), those that never go to a browser (`hidden`), soft
/// deletes, and relations that are loaded with one query each.
pub const ModelRepo = struct {
    /// Null: the app's own database (`DB_PATH`, or the one given to `Setup.useDb`).
    conn: ?*Connection = null,
    table_name: []const u8,
    fillable: []const []const u8 = &.{},
    hidden: []const []const u8 = &.{},
    soft_deletes: bool = false,
    /// Sets `updated_at` in `update`.
    timestamps: bool = false,
    relations: []const Relation = &.{},

    fn connection(self: *const ModelRepo) error{NoDatabase}!*Connection {
        return self.conn orelse default();
    }

    pub fn isFillable(self: *const ModelRepo, col: []const u8) bool {
        if (self.fillable.len == 0) return false;
        for (self.fillable) |f| if (std.mem.eql(u8, f, col)) return true;
        return false;
    }

    const Filled = struct { cols: std.ArrayList([]const u8) = .empty, vals: std.ArrayList(Value) = .empty };

    fn fill(self: *const ModelRepo, allocator: std.mem.Allocator, cols: []const []const u8, vals: []const Value) !Filled {
        var out: Filled = .{};
        errdefer out.cols.deinit(allocator);
        errdefer out.vals.deinit(allocator);
        for (cols, vals) |c, v| if (self.isFillable(c)) {
            try out.cols.append(allocator, c);
            try out.vals.append(allocator, v);
        };
        return out;
    }

    pub fn create(self: *const ModelRepo, allocator: std.mem.Allocator, cols: []const []const u8, vals: []const Value) !i64 {
        var f = try self.fill(allocator, cols, vals);
        defer f.cols.deinit(allocator);
        defer f.vals.deinit(allocator);
        if (f.cols.items.len == 0) return error.NothingFillable;
        var qb = (try self.connection()).table(self.table_name);
        defer qb.deinit();
        return qb.insertGetId(f.cols.items, f.vals.items);
    }

    /// Changes the `fillable` columns of a row. False when there is no such row.
    pub fn update(self: *const ModelRepo, allocator: std.mem.Allocator, id_val: i64, cols: []const []const u8, vals: []const Value) !bool {
        var f = try self.fill(allocator, cols, vals);
        defer f.cols.deinit(allocator);
        defer f.vals.deinit(allocator);
        if (f.cols.items.len == 0) return error.NothingFillable;
        if (self.timestamps) {
            try f.cols.append(allocator, "updated_at");
            try f.vals.append(allocator, .{ .text = &(try self.utcNow()) });
        }
        var qb = try self.query();
        defer qb.deinit();
        _ = try qb.where("id", .{ .int = id_val });
        return try qb.update(f.cols.items, f.vals.items) > 0;
    }

    fn utcNow(self: *const ModelRepo) ![19]u8 {
        const conn = try self.connection();
        var res = try conn.query(conn.allocator, "SELECT CURRENT_TIMESTAMP AS t", &.{});
        defer res.deinit();
        const t = if (res.rows.items.len > 0) res.rows.items[0].getText("t") orelse "" else "";
        var out: [19]u8 = undefined;
        if (t.len < out.len) return error.UnexpectedTimestamp;
        @memcpy(&out, t[0..out.len]);
        return out;
    }

    /// A query over the rows that aren't soft deleted, whatever `orWhere` says; `get` it with the repo's `fetch` to keep `hidden` out of JSON.
    pub fn query(self: *const ModelRepo) !QueryBuilder {
        var qb = (try self.connection()).table(self.table_name);
        if (self.soft_deletes) qb.always_null = "deleted_at";
        return qb;
    }

    pub fn fetch(self: *const ModelRepo, allocator: std.mem.Allocator, qb: *QueryBuilder) !QueryResult {
        var res = try qb.get(allocator);
        res.hidden = self.hidden;
        return res;
    }

    /// Every row, by id.
    pub fn all(self: *const ModelRepo, allocator: std.mem.Allocator) !QueryResult {
        var qb = try self.query();
        defer qb.deinit();
        return self.fetch(allocator, qb.orderBy("id", "ASC"));
    }

    pub fn findOrFail(self: *const ModelRepo, allocator: std.mem.Allocator, id_val: i64) !QueryResult {
        var qb = try self.query();
        defer qb.deinit();
        _ = try qb.where("id", .{ .int = id_val });
        var res = try self.fetch(allocator, &qb);
        if (res.rows.items.len == 0) {
            res.deinit();
            return error.ModelNotFound;
        }
        return res;
    }

    /// Deletes a row; with `soft_deletes` the row stays, with the time in `deleted_at`.
    pub fn softDelete(self: *const ModelRepo, id_val: i64) !i64 {
        var qb = try self.query();
        defer qb.deinit();
        _ = try qb.where("id", .{ .int = id_val });
        if (self.soft_deletes) return qb.update(&.{"deleted_at"}, &.{.{ .text = &(try self.utcNow()) }});
        return qb.delete();
    }

    /// Brings a soft-deleted row back. False when there is none.
    pub fn restore(self: *const ModelRepo, id_val: i64) !bool {
        if (!self.soft_deletes) return error.NoSoftDeletes;
        var qb = (try self.connection()).table(self.table_name);
        defer qb.deinit();
        _ = try qb.where("id", .{ .int = id_val });
        _ = try qb.whereNotNull("deleted_at");
        return try qb.update(&.{"deleted_at"}, &.{.{ .null_val = {} }}) > 0;
    }

    /// Loads relations of these rows, one query for each name (two for a pivot table): `load(a, &res, &.{"author",
    /// "comments.author"})`. They show up in JSON, `row.relatedRows(name)` and `res.as(T, a)`.
    pub fn load(self: *const ModelRepo, allocator: std.mem.Allocator, res: *QueryResult, names: []const []const u8) LoadError!void {
        for (names) |path| {
            const dot = std.mem.indexOfScalar(u8, path, '.');
            const name = if (dot) |d| path[0..d] else path;
            const rel = for (self.relations) |*r| {
                if (std.mem.eql(u8, r.name, name)) break r;
            } else return error.UnknownRelation;
            // `comments` and then `comments.author`: the comments are already there
            const loaded = res.rows.items.len > 0 and res.rows.items[0].related.contains(rel.name);
            if (!loaded or dot != null) try loadOne(allocator, res, rel, if (dot) |d| path[d + 1 ..] else null);
        }
    }

    pub const LoadError = error{ UnknownRelation, RelationHasNoKey, NoDatabase, OutOfMemory, SqliteDisabled, NotConnected, DatabaseBusy, SqlPrepareFailed, SqlStepFailed, SqlBindFailed, InvalidText, InvalidIdentifier, NoSpaceLeft };

    fn loadOne(allocator: std.mem.Allocator, res: *QueryResult, rel: *const Relation, nested: ?[]const u8) LoadError!void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const own_key = if (rel.kind == .belongs_to) rel.foreign_key else "id";

        // Nested below a relation that is already loaded: its rows are copies, so load into each
        if (nested) |rest| if (res.rows.items.len > 0 and res.rows.items[0].related.contains(rel.name)) {
            for (res.rows.items) |*row| if (row.related.getPtr(rel.name)) |r| try rel.repo.load(allocator, &r.rows, &.{rest});
            return;
        };

        var keys: std.AutoArrayHashMapUnmanaged(i64, void) = .empty;
        for (res.rows.items) |*row| {
            const v = row.get(own_key) orelse return error.RelationHasNoKey;
            if (v.asInt()) |k| try keys.put(a, k, {});
        }
        // Which of the other rows go with which key
        var pairs: std.AutoArrayHashMapUnmanaged(i64, std.ArrayList(i64)) = .empty;
        var found = QueryResult{ .allocator = allocator, .hidden = rel.repo.hidden };
        defer found.deinit();
        const match_col: []const u8 = switch (rel.kind) {
            .belongs_to, .belongs_to_many => "id",
            .has_one, .has_many => rel.foreign_key,
        };
        var wanted = keys;
        if (rel.kind == .belongs_to_many) {
            wanted = .empty;
            var start: usize = 0;
            while (start < keys.count()) : (start += chunk) {
                var qb = (try rel.repo.connection()).table(rel.pivot_table);
                defer qb.deinit();
                _ = try qb.whereIn(rel.foreign_key, try ints(a, keys.keys()[start..@min(start + chunk, keys.count())]));
                const res2 = try qb.get(a);
                for (res2.rows.items) |*row| {
                    const mine = row.getInt(rel.foreign_key) orelse continue;
                    const other = row.getInt(rel.pivot_other_key) orelse continue;
                    const gop = try pairs.getOrPut(a, mine);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    try gop.value_ptr.append(a, other);
                    try wanted.put(a, other, {});
                }
            }
        }
        var start: usize = 0;
        while (start < wanted.count()) : (start += chunk) {
            var qb = try rel.repo.query();
            defer qb.deinit();
            _ = try qb.whereIn(match_col, try ints(a, wanted.keys()[start..@min(start + chunk, wanted.count())]));
            _ = qb.orderBy("id", "ASC");
            var part = try qb.get(allocator);
            defer part.rows.deinit(allocator);
            found.rows.appendSlice(allocator, part.rows.items) catch |err| {
                for (part.rows.items) |*r| r.deinit();
                return err;
            };
        }
        if (nested) |rest| try rel.repo.load(allocator, &found, &.{rest});

        var by_key: std.AutoArrayHashMapUnmanaged(i64, std.ArrayList(usize)) = .empty;
        for (found.rows.items, 0..) |*row, i| {
            const k = row.getInt(match_col) orelse continue;
            const gop = try by_key.getOrPut(a, k);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, i);
        }
        const many = rel.kind == .has_many or rel.kind == .belongs_to_many;
        for (res.rows.items) |*row| {
            var mine = QueryResult{ .allocator = row.allocator, .hidden = rel.repo.hidden };
            errdefer mine.deinit();
            if (row.getInt(own_key)) |k| {
                const single = [_]i64{k};
                const others: []const i64 = if (rel.kind == .belongs_to_many) (if (pairs.get(k)) |p| p.items else &.{}) else &single;
                for (others) |o| for (if (by_key.get(o)) |l| l.items else &.{}) |i| {
                    if (!many and mine.rows.items.len == 1) break;
                    var copy = try found.rows.items[i].clone(row.allocator);
                    errdefer copy.deinit();
                    try mine.rows.append(row.allocator, copy);
                };
            }
            try row.related.put(row.allocator, rel.name, .{ .rows = mine, .many = many });
        }
    }

    /// SQLite takes a limited number of values in one statement.
    const chunk = 500;

    fn ints(a: std.mem.Allocator, keys: []const i64) ![]const Value {
        const out = try a.alloc(Value, keys.len);
        for (keys, out) |k, *v| v.* = .{ .int = k };
        return out;
    }
};

test "sqlite3 connection, schema, migrator, query builder, transactions, upsert, and model repo" {
    if (comptime !sqlite_enabled) return error.SkipZigTest; // -Dsqlite=false (B5)
    const allocator = std.testing.allocator;
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();

    var tb = TableBuilder.init(allocator, "tasks");
    defer tb.deinit();
    _ = try tb.id();
    _ = try tb.string("title");
    _ = try tb.boolean("done");
    _ = try tb.softDeletes();
    const ddl = try tb.toCreateSql(allocator);
    defer allocator.free(ddl);

    var mig = Migrator.init(allocator, &conn);
    defer mig.deinit();
    try mig.add(.{ .name = "001_create_tasks", .up_sql = ddl, .down_sql = "DROP TABLE IF EXISTS tasks" });
    try std.testing.expectEqual(@as(usize, 1), try mig.migrate());
    try std.testing.expect(conn.hasTable("tasks"));

    // Nested savepoint transaction
    try conn.begin(true);
    var repo = ModelRepo{ .conn = &conn, .table_name = "tasks", .fillable = &.{ "title", "done" }, .soft_deletes = true };
    const id1 = try repo.create(allocator, &.{ "title", "done", "ignored" }, &.{ .{ .text = "Build Zig" }, .{ .int = 0 }, .{ .text = "x" } });
    try conn.begin(false);
    _ = try repo.create(allocator, &.{ "title", "done" }, &.{ .{ .text = "Rolled back" }, .{ .int = 0 } });
    try conn.rollback(); // rolls back inner savepoint only
    try conn.commit();

    var qb = conn.table("tasks");
    defer qb.deinit();
    try std.testing.expectEqual(@as(i64, 1), try qb.count());

    var found = try repo.findOrFail(allocator, id1);
    defer found.deinit();
    try std.testing.expectEqualStrings("Build Zig", found.rows.items[0].getText("title").?);

    _ = try repo.softDelete(id1);
    try std.testing.expectError(error.ModelNotFound, repo.findOrFail(allocator, id1));

    try std.testing.expectEqual(@as(usize, 1), try mig.rollback(1));
    try std.testing.expect(!conn.hasTable("tasks"));
}

const B1Counter = struct {
    hits: usize = 0,
    fn hook(ctx: ?*anyopaque, _: WriteEvent) void {
        const self: *B1Counter = @ptrCast(@alignCast(ctx.?));
        self.hits += 1;
    }
};

test "write hooks fire only after the outermost COMMIT, never for rolled-back writes (B1)" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)");
    var counter = B1Counter{};
    conn.setWriteHook(B1Counter.hook, &counter);

    var qb = conn.table("t");
    defer qb.deinit();

    try conn.begin(false);
    _ = try qb.insertGetId(&.{"v"}, &.{.{ .text = "a" }});
    try std.testing.expectEqual(@as(usize, 0), counter.hits);
    try conn.rollback();
    try std.testing.expectEqual(@as(usize, 0), counter.hits);

    // Nested: the inner savepoint's write is dropped, the outer one is reported at COMMIT
    try conn.begin(false);
    _ = try qb.insertGetId(&.{"v"}, &.{.{ .text = "b" }});
    try conn.begin(false);
    _ = try qb.insertGetId(&.{"v"}, &.{.{ .text = "c" }});
    try conn.rollback();
    try std.testing.expectEqual(@as(usize, 0), counter.hits);
    try conn.commit();
    try std.testing.expectEqual(@as(usize, 1), counter.hits);

    // Raw BEGIN/ROLLBACK and BEGIN/COMMIT
    try conn.exec("BEGIN");
    _ = try qb.insertGetId(&.{"v"}, &.{.{ .text = "d" }});
    try conn.exec("ROLLBACK");
    try std.testing.expectEqual(@as(usize, 1), counter.hits);
    try conn.exec("BEGIN");
    _ = try qb.insertGetId(&.{"v"}, &.{.{ .text = "e" }});
    try std.testing.expectEqual(@as(usize, 1), counter.hits);
    try conn.exec("COMMIT");
    try std.testing.expectEqual(@as(usize, 2), counter.hits);

    // Outside a transaction: immediately
    _ = try qb.insertGetId(&.{"v"}, &.{.{ .text = "f" }});
    try std.testing.expectEqual(@as(usize, 3), counter.hits);
}

test "identifiers are quoted safely, operators allow-listed, NUL refused (H-22)" {
    const allocator = std.testing.allocator;
    const q = try Dialect.sqlite.quoteIdent(allocator, "name\" DESC, (SELECT 1)--");
    defer allocator.free(q);
    try std.testing.expectEqualStrings("\"name\"\" DESC, (SELECT 1)--\"", q);
    const m = try Dialect.mysql.quoteIdent(allocator, "a`b");
    defer allocator.free(m);
    try std.testing.expectEqualStrings("`a``b`", m);
    const ms = try Dialect.sqlsrv.quoteIdent(allocator, "a]b");
    defer allocator.free(ms);
    try std.testing.expectEqualStrings("[a]]b]", ms);
    try std.testing.expectError(error.InvalidIdentifier, Dialect.sqlite.quoteIdent(allocator, "a\x00b"));

    try std.testing.expectEqualStrings("LIKE", try canonicalOp("like"));
    try std.testing.expectError(error.InvalidOperator, canonicalOp("= 1 OR 1=1 --"));

    if (comptime !build_options.enable_sqlite) return;
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)");
    try std.testing.expectError(error.InvalidText, conn.execute("INSERT INTO t (v) VALUES (?)", &.{.{ .text = "a\x00b" }}));
    var qb = conn.table("t");
    defer qb.deinit();
    try std.testing.expectError(error.InvalidOperator, qb.whereOp("id", "= 1 OR 1=1 --", .{ .int = 1 }));
}

fn hammerConnection(conn: *Connection, wrong_ids: *std.atomic.Value(u32), first: i64) void {
    const allocator = std.heap.smp_allocator;
    var n = first;
    while (n < first + 500) : (n += 1) {
        const id = conn.insert("INSERT INTO t (n) VALUES (?)", &.{.{ .int = n }}) catch 0;
        var r = conn.query(allocator, "SELECT n FROM t WHERE id = ?", &.{.{ .int = id }}) catch {
            _ = wrong_ids.fetchAdd(1, .monotonic);
            continue;
        };
        defer r.deinit();
        if (r.rows.items.len != 1 or r.rows.items[0].getInt("n") != n) _ = wrong_ids.fetchAdd(1, .monotonic);
    }
}

test "one connection can be used by many request threads (H-47)" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    var conn = try Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)");
    var wrong_ids = std.atomic.Value(u32).init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, hammerConnection, .{ &conn, &wrong_ids, @as(i64, @intCast(i)) * 1000 });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), wrong_ids.load(.monotonic));
}

fn rollingBack(conn: *Connection, started: *std.atomic.Value(bool), other_done: *std.atomic.Value(bool)) void {
    conn.begin(false) catch return;
    _ = conn.execute("INSERT INTO t (n) VALUES (1)", &.{}) catch {};
    started.store(true, .release);
    for (0..50) |_| {
        if (other_done.load(.acquire)) break;
        sync_mod.sleepMs(1);
    }
    conn.rollback() catch {};
}

test "a write from another thread doesn't join an open transaction (H-47)" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    var conn = try Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE t (n INTEGER)");
    var started = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, rollingBack, .{ &conn, &started, &done });
    while (!started.load(.acquire)) sync_mod.sleepMs(1);
    try std.testing.expect(!conn.inTransaction());
    _ = try conn.execute("INSERT INTO t (n) VALUES (2)", &.{});
    done.store(true, .release);
    thread.join();
    var res = try conn.query(std.testing.allocator, "SELECT n FROM t", &.{});
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 1), res.rows.items.len);
    try std.testing.expectEqual(@as(i64, 2), res.rows.items[0].getInt("n").?);

    // A transaction that isn't ended doesn't hold the others for ever
    conn.tx_wait_ms = 5;
    const holder = try std.Thread.spawn(.{}, struct {
        fn run(c: *Connection) void {
            c.begin(false) catch {};
        }
    }.run, .{&conn});
    holder.join();
    try std.testing.expectError(error.DatabaseBusy, conn.execute("INSERT INTO t (n) VALUES (3)", &.{}));
}

test "a rollback that fails changes nothing, and a migration without a way down says so" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    var mig = Migrator.init(allocator, &conn);
    defer mig.deinit();
    try mig.add(.{ .name = "001_a", .up_sql = "CREATE TABLE a (id INTEGER)", .down_sql = "DROP TABLE a; DROP TABLE missing" });
    _ = try mig.migrate();
    try std.testing.expectError(error.SqlExecFailed, mig.rollback(1));
    try std.testing.expect(conn.hasTable("a")); // the half that worked was undone
    try std.testing.expectEqual(@as(usize, 0), try mig.migrate()); // and it still counts as applied

    var one_way = Migrator.init(allocator, &conn);
    defer one_way.deinit();
    try one_way.add(.{ .name = "001_a", .up_sql = "", .down_sql = " \n" });
    try std.testing.expectError(error.MigrationNotReversible, one_way.rollback(1));
    try std.testing.expectEqual(@as(usize, 0), try mig.migrate());
}

test "soft deletes store the time, and hidden columns stay out of JSON" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password TEXT, deleted_at TEXT)");
    const users = ModelRepo{ .conn = &conn, .table_name = "users", .fillable = &.{ "email", "password" }, .hidden = &.{"password"}, .soft_deletes = true };
    const id = try users.create(allocator, &.{ "email", "password" }, &.{ .{ .text = "a@x.test" }, .{ .text = "hash" } });
    {
        var res = try users.findOrFail(allocator, id);
        defer res.deinit();
        const json = try res.toJson(allocator);
        defer allocator.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "a@x.test") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "password") == null);
        try std.testing.expectEqualStrings("hash", res.rows.items[0].getText("password").?); // the server still has it
    }
    _ = try users.softDelete(id);
    var row = try conn.query(allocator, "SELECT deleted_at FROM users", &.{});
    defer row.deinit();
    const at = row.rows.items[0].getText("deleted_at").?;
    try std.testing.expectEqual(@as(usize, 19), at.len); // 2026-12-19 09:30:00
    try std.testing.expect(std.mem.startsWith(u8, at, "20"));
}

test "joins, whereIn, groups, pluck, pages and rows as structs" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT); CREATE TABLE notes (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT, stars INTEGER, done INTEGER);" ++
        "INSERT INTO users VALUES (1,'Ada'),(2,'Bo'),(3,'Cy'); INSERT INTO notes VALUES (1,1,'a',3,0),(2,1,'b',5,1),(3,2,'c',1,0),(4,NULL,'d',2,0);");

    var q = conn.table("notes");
    defer q.deinit();
    _ = try q.join("users", "users.id", "=", "notes.user_id");
    _ = try q.where("users.name", .{ .text = "Ada" });
    _ = q.select("notes.title, users.name AS author").orderBy("notes.id", "DESC");
    const Item = struct { title: []const u8, author: ?[]const u8, missing: u8 = 7 };
    var res = try q.get(allocator);
    defer res.deinit();
    const items = try res.as(Item, a);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("b", items[0].title);
    try std.testing.expectEqualStrings("Ada", items[0].author.?);
    try std.testing.expectEqual(@as(u8, 7), items[0].missing);
    try std.testing.expectError(error.MissingColumn, res.as(struct { nope: i64 }, a));
    try std.testing.expectError(error.JoinNotSupported, q.delete());

    // `SELECT *` of a join has two columns called id: no leak, the last one
    var star = conn.table("notes");
    defer star.deinit();
    _ = try star.leftJoin("users", "users.id", "=", "notes.user_id");
    var all = try star.get(allocator);
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 4), all.rows.items.len);

    var in = conn.table("notes");
    defer in.deinit();
    _ = try in.whereIn("id", &.{ .{ .int = 2 }, .{ .int = 3 }, .{ .int = 99 } });
    _ = in.orderBy("stars", "ASC");
    try std.testing.expectEqualSlices(i64, &.{ 3, 2 }, try in.pluck(i64, a, "id"));
    try std.testing.expectEqualStrings("c", (try in.pluck([]const u8, a, "title"))[0]);
    try std.testing.expectEqual(@as(f64, 6), try in.sum("stars"));
    try std.testing.expectEqual(@as(?f64, 5), try in.max("stars"));
    try std.testing.expect(try in.exists());
    var none = conn.table("notes");
    defer none.deinit();
    _ = try none.whereIn("id", &.{});
    try std.testing.expectEqual(@as(i64, 0), try none.count());
    try std.testing.expectEqual(@as(?f64, null), try none.min("stars"));
    var not = conn.table("notes");
    defer not.deinit();
    _ = try not.whereNotIn("id", &.{.{ .int = 1 }});
    _ = try not.whereNotNull("user_id");
    try std.testing.expectEqual(@as(i64, 2), try not.count());

    var g = conn.table("notes");
    defer g.deinit();
    _ = g.select("user_id, COUNT(*) AS n").groupBy(&.{"user_id"});
    _ = try g.havingOp("n", ">", .{ .int = 1 });
    var groups = try g.get(allocator);
    defer groups.deinit();
    try std.testing.expectEqual(@as(usize, 1), groups.rows.items.len);
    try std.testing.expectEqual(@as(i64, 2), groups.rows.items[0].getInt("n").?);

    var pq = conn.table("notes");
    defer pq.deinit();
    _ = pq.orderBy("id", "ASC");
    var page = try pq.paginate(allocator, 2, 3);
    defer page.deinit();
    try std.testing.expectEqual(@as(i64, 4), page.total);
    try std.testing.expectEqual(@as(usize, 2), page.last_page);
    try std.testing.expectEqual(@as(usize, 1), page.rows.rows.items.len);

    var inc = conn.table("notes");
    defer inc.deinit();
    _ = try inc.where("id", .{ .int = 1 });
    try std.testing.expectEqual(@as(i64, 1), try inc.increment("stars", 4));
    try std.testing.expectEqual(@as(?f64, 7), try inc.max("stars"));
}

test "soft-deleted rows stay away from every query of a model, also after orWhere" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var conn = try Connection.openSqlite(a, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE cups (id INTEGER PRIMARY KEY, a INT, b INT, deleted_at TEXT);" ++
        "INSERT INTO cups VALUES (1, 1, 0, NULL), (2, 0, 2, NULL), (3, 0, 2, 'x'), (4, 1, 0, 'x'), (5, 9, 9, NULL);");
    const cups = ModelRepo{ .conn = &conn, .table_name = "cups", .soft_deletes = true };
    var all = try cups.query();
    defer all.deinit();
    try std.testing.expectEqual(@as(i64, 3), try all.count());
    var first = try cups.query();
    defer first.deinit();
    _ = try first.orWhere("b", "=", .{ .int = 2 });
    try std.testing.expectEqual(@as(i64, 1), try first.count());
    var q = try cups.query();
    defer q.deinit();
    _ = try (try q.where("a", .{ .int = 1 })).orWhere("b", "=", .{ .int = 2 });
    const ids = try q.orderBy("id", "ASC").pluck(i64, a, "id");
    defer a.free(ids);
    try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, ids);
    try std.testing.expectEqual(@as(i64, 2), try q.increment("a", 0));
    try std.testing.expectEqual(@as(i64, 2), try q.update(&.{"b"}, &.{.{ .int = 2 }}));
    try std.testing.expectEqual(@as(i64, 2), try q.delete());
    var left = conn.table("cups");
    defer left.deinit();
    try std.testing.expectEqual(@as(i64, 3), try left.count());
}

test "update, delete and increment refuse what they would leave out of the SQL" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var conn = try Connection.openSqlite(a, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, n INTEGER); INSERT INTO notes (n) VALUES (1), (1), (1);");
    const Part = enum { limit, offset, join, group, having };
    const refused = [_]anyerror{ error.LimitNotSupported, error.OffsetNotSupported, error.JoinNotSupported, error.GroupByNotSupported, error.HavingNotSupported };
    for (std.enums.values(Part), refused) |part, err| {
        var q = conn.table("notes");
        defer q.deinit();
        _ = try q.where("n", .{ .int = 1 });
        switch (part) {
            .limit => _ = q.limit(1),
            .offset => _ = q.offset(1),
            .join => _ = try q.join("notes", "notes.id", "=", "notes.id"),
            .group => _ = q.groupBy(&.{"n"}),
            .having => _ = try q.havingOp("n", ">", .{ .int = 0 }),
        }
        try std.testing.expectError(err, q.update(&.{"n"}, &.{.{ .int = 9 }}));
        try std.testing.expectError(err, q.increment("n", 1));
        try std.testing.expectError(err, q.delete());
    }
    var q = conn.table("notes");
    defer q.deinit();
    _ = (try q.where("n", .{ .int = 1 })).orderBy("id", "ASC");
    var page = try q.paginate(a, 1, 1);
    page.deinit();
    try std.testing.expectEqual(@as(i64, 3), try q.count());
    try std.testing.expectEqual(@as(i64, 3), try q.increment("n", 0));
    try std.testing.expectEqual(@as(i64, 3), try q.delete());
}

test "column options are enforced by the database, and migration files have an up and a down" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY)");
    try conn.exec("INSERT INTO users VALUES (1)");
    var tb = TableBuilder.init(allocator, "we\"ird");
    defer tb.deinit();
    _ = try tb.id();
    _ = (try tb.stringMax("code", 3)).unique();
    _ = (try tb.string("label")).default(.{ .text = "it's" });
    _ = (try tb.float("score")).nullable();
    _ = (try tb.foreignId("user_id", "users")).onDelete(.cascade);
    _ = try tb.index(&.{"label"});
    const ddl = try tb.toCreateSql(allocator);
    defer allocator.free(ddl);
    try conn.exec(ddl);
    var t = conn.table("we\"ird");
    defer t.deinit();
    _ = try t.insertGetId(&.{ "code", "user_id" }, &.{ .{ .text = "abc" }, .{ .int = 1 } });
    const labels = try t.pluck([]const u8, allocator, "label");
    defer allocator.free(labels);
    defer for (labels) |l| allocator.free(l);
    try std.testing.expectEqualStrings("it's", labels[0]);
    for ([_][2]Value{ .{ .{ .text = "abc" }, .{ .int = 1 } }, .{ .{ .text = "abcd" }, .{ .int = 1 } }, .{ .{ .text = "x" }, .{ .int = 9 } } }) |bad| {
        try std.testing.expectError(error.SqlStepFailed, t.insertGetId(&.{ "code", "user_id" }, &bad));
    }
    var alter = TableBuilder.init(allocator, "we\"ird");
    defer alter.deinit();
    _ = (try alter.string("extra")).nullable();
    const alter_sql = try alter.toAlterSql(allocator);
    defer allocator.free(alter_sql);
    try conn.exec(alter_sql);
    try conn.exec("DELETE FROM users");
    try std.testing.expectEqual(@as(i64, 0), try t.count());

    const m = Migration.parse("002_x", "-- adds x\n-- up\nCREATE TABLE x (id INTEGER);\n-- down\nDROP TABLE x;\n");
    try std.testing.expectEqualStrings("CREATE TABLE x (id INTEGER);\n", m.up_sql);
    try std.testing.expectEqualStrings("DROP TABLE x;\n", m.down_sql);
    const plain = Migration.parse("003", "CREATE TABLE y (id INTEGER);");
    try std.testing.expectEqualStrings("CREATE TABLE y (id INTEGER);", plain.up_sql);
    var mig = Migrator.init(allocator, &conn);
    defer mig.deinit();
    try mig.add(m);
    try mig.add(plain);
    try std.testing.expectEqual(@as(usize, 2), try mig.migrate());
    const st = try mig.status();
    defer allocator.free(st);
    try std.testing.expectEqual(@as(?i64, 1), st[0].batch);
    try std.testing.expectError(error.MigrationNotReversible, mig.rollback(1));
    try std.testing.expectEqualStrings("003", mig.failed.?);
}

const ReadCounter = struct {
    reads: usize = 0,
    fn hook(ctx: ?*anyopaque, _: ReadEvent) void {
        const self: *ReadCounter = @ptrCast(@alignCast(ctx.?));
        self.reads += 1;
    }
};

test "relations are loaded with one query each, nested too, without hidden columns or soft-deleted rows" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var conn = try Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, password TEXT); CREATE TABLE notes (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT, deleted_at TEXT);" ++
        "CREATE TABLE tags (id INTEGER PRIMARY KEY, label TEXT); CREATE TABLE note_tag (note_id INTEGER, tag_id INTEGER);" ++
        "INSERT INTO users VALUES (1,'Ada','pw1'),(2,'Bo','pw2'); INSERT INTO notes VALUES (1,1,'a',NULL),(2,1,'b',NULL),(3,2,'c',NULL),(4,NULL,'d',NULL),(5,1,'gone','2026-01-01 00:00:00');" ++
        "INSERT INTO tags VALUES (1,'red'),(2,'blue'); INSERT INTO note_tag VALUES (1,1),(1,2),(3,2);");
    const users_plain = ModelRepo{ .conn = &conn, .table_name = "users", .hidden = &.{"password"} };
    const tags = ModelRepo{ .conn = &conn, .table_name = "tags" };
    const notes = ModelRepo{ .conn = &conn, .table_name = "notes", .fillable = &.{"title"}, .soft_deletes = true, .relations = &.{
        .{ .name = "user", .kind = .belongs_to, .repo = &users_plain, .foreign_key = "user_id" },
        .{ .name = "tags", .kind = .belongs_to_many, .repo = &tags, .foreign_key = "note_id", .pivot_table = "note_tag", .pivot_other_key = "tag_id" },
    } };
    const users = ModelRepo{ .conn = &conn, .table_name = "users", .hidden = &.{"password"}, .relations = &.{
        .{ .name = "notes", .kind = .has_many, .repo = &notes, .foreign_key = "user_id" },
    } };

    var counter = ReadCounter{};
    var res = try notes.all(allocator);
    defer res.deinit();
    conn.setReadHook(ReadCounter.hook, &counter);
    try notes.load(allocator, &res, &.{ "user", "tags" });
    try std.testing.expectEqual(@as(usize, 3), counter.reads); // users, note_tag, tags
    const User = struct { id: i64, name: []const u8 };
    const Tag = struct { label: []const u8 };
    const Note = struct { id: i64, title: []const u8, user: ?User = null, tags: []const Tag = &.{} };
    const list = try res.as(Note, a);
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("Ada", list[1].user.?.name);
    try std.testing.expect(list[3].user == null);
    try std.testing.expectEqual(@as(usize, 2), list[0].tags.len);
    const json = try res.toJson(a);
    try std.testing.expect(std.mem.indexOf(u8, json, "pw1") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"user\":{\"id\":1,\"name\":\"Ada\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"user\":null") != null);

    counter.reads = 0;
    var people = try users.all(allocator);
    defer people.deinit();
    try users.load(allocator, &people, &.{"notes.tags"});
    try std.testing.expectEqual(@as(usize, 4), counter.reads);
    try std.testing.expectEqual(@as(usize, 2), people.rows.items[0].relatedRows("notes").?.len); // not the deleted one
    try std.testing.expectEqualStrings("red", people.rows.items[0].relatedRows("notes").?[0].relatedRows("tags").?[0].getText("label").?);
    try std.testing.expectError(error.UnknownRelation, users.load(allocator, &people, &.{"nope"}));

    try std.testing.expect(try notes.update(allocator, 1, &.{ "title", "user_id" }, &.{ .{ .text = "new" }, .{ .int = 2 } }));
    var one = try notes.findOrFail(allocator, 1);
    defer one.deinit();
    try std.testing.expectEqualStrings("new", one.rows.items[0].getText("title").?);
    try std.testing.expectEqual(@as(i64, 1), one.rows.items[0].getInt("user_id").?); // not fillable
    try std.testing.expect(!try notes.update(allocator, 5, &.{"title"}, &.{.{ .text = "x" }}));
    try std.testing.expect(try notes.restore(5));
    try std.testing.expect(!try notes.restore(5));
}
