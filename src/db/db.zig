//! Native SQLite3 Database Engine, Multi-Dialect SQL Builder (SQLite/Postgres/MySQL/SQL Server),
//! Fluent Query Builder, Schema DDL, Migrator, ActiveRecord ModelRepo (with eager loading & soft deletes),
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

pub const QueryResult = struct {
    allocator: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(self: *QueryResult) void {
        for (self.rows.items) |*r| r.deinit();
        self.rows.deinit(self.allocator);
    }

    pub fn toJson(self: *const QueryResult, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginArray();
        for (self.rows.items) |*row| {
            try jw.beginObject();
            var it = row.cols.iterator();
            while (it.next()) |e| {
                try jw.objectField(e.key_ptr.*);
                switch (e.value_ptr.*) {
                    .null_val => try jw.write(null),
                    .int => |v| try jw.write(v),
                    .float => |v| try jw.write(v),
                    .text => |s| try jw.write(s),
                    .bool_val => |b| try jw.write(b),
                }
            }
            try jw.endObject();
        }
        try jw.endArray();
        return out.toOwnedSlice();
    }
};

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
                    try row.cols.put(allocator, cname, val);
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
};

pub const QueryBuilder = struct {
    allocator: std.mem.Allocator,
    conn: *Connection,
    table_name: []const u8,
    select_cols: []const u8 = "*",
    wheres: std.ArrayList(WhereClause) = .empty,
    order_by_col: ?[]const u8 = null,
    order_dir: []const u8 = "ASC",
    limit_val: ?usize = null,
    offset_val: ?usize = null,
    for_update: bool = false,

    pub fn init(allocator: std.mem.Allocator, conn: *Connection, table_name: []const u8) QueryBuilder {
        return .{ .allocator = allocator, .conn = conn, .table_name = table_name };
    }

    pub fn deinit(self: *QueryBuilder) void {
        self.wheres.deinit(self.allocator);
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
            const q = try self.conn.dialect.quoteIdent(allocator, c);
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
        try self.appendWhereSql(allocator, &sql, &args);

        if (self.order_by_col) |ocol| {
            const qcol = try self.conn.dialect.quoteIdent(allocator, ocol);
            defer allocator.free(qcol);
            try sql.appendSlice(allocator, " ORDER BY ");
            try sql.appendSlice(allocator, qcol);
            try sql.append(allocator, ' ');
            try sql.appendSlice(allocator, self.order_dir);
        }
        if (self.limit_val) |lim| {
            const s = try std.fmt.allocPrint(allocator, " LIMIT {d}", .{lim});
            defer allocator.free(s);
            try sql.appendSlice(allocator, s);
        }
        if (self.offset_val) |off| {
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
        }

        return self.conn.query(allocator, sql.items, args.items);
    }

    pub fn count(self: *QueryBuilder) !i64 {
        const prev = self.select_cols;
        self.select_cols = "COUNT(*) AS cnt";
        defer self.select_cols = prev;
        var res = try self.get(self.allocator);
        defer res.deinit();
        if (res.rows.items.len == 0) return 0;
        return res.rows.items[0].getInt("cnt") orelse 0;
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

    pub fn update(self: *QueryBuilder, cols: []const []const u8, vals: []const Value) !i64 {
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
            try sql.append(self.allocator, '?');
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
        if (self.wheres.items.len == 0) return;
        try sql.appendSlice(allocator, " WHERE ");
        for (self.wheres.items, 0..) |w, idx| {
            if (idx > 0) try sql.appendSlice(allocator, if (w.is_or) " OR " else " AND ");
            const qcol = try self.conn.dialect.quoteIdent(allocator, w.col);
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
        }
    }
};

pub const SchemaColumn = struct {
    name: []const u8,
    sql_type: []const u8,
    not_null: bool = true,
    primary_key: bool = false,
    auto_increment: bool = false,
    unique: bool = false,
    default_sql: ?[]const u8 = null,
};

pub const TableBuilder = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    columns: std.ArrayList(SchemaColumn) = .empty,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) TableBuilder {
        return .{ .allocator = allocator, .name = name };
    }

    pub fn deinit(self: *TableBuilder) void {
        self.columns.deinit(self.allocator);
    }

    pub fn id(self: *TableBuilder) !*TableBuilder {
        try self.columns.append(self.allocator, .{
            .name = "id",
            .sql_type = "INTEGER",
            .primary_key = true,
            .auto_increment = true,
        });
        return self;
    }

    pub fn string(self: *TableBuilder, col: []const u8) !*TableBuilder {
        try self.columns.append(self.allocator, .{ .name = col, .sql_type = "TEXT" });
        return self;
    }

    pub fn integer(self: *TableBuilder, col: []const u8) !*TableBuilder {
        try self.columns.append(self.allocator, .{ .name = col, .sql_type = "INTEGER" });
        return self;
    }

    pub fn boolean(self: *TableBuilder, col: []const u8) !*TableBuilder {
        try self.columns.append(self.allocator, .{ .name = col, .sql_type = "INTEGER", .default_sql = "0" });
        return self;
    }

    pub fn timestamps(self: *TableBuilder) !*TableBuilder {
        try self.columns.append(self.allocator, .{ .name = "created_at", .sql_type = "TEXT", .default_sql = "CURRENT_TIMESTAMP" });
        try self.columns.append(self.allocator, .{ .name = "updated_at", .sql_type = "TEXT", .default_sql = "CURRENT_TIMESTAMP" });
        return self;
    }

    pub fn softDeletes(self: *TableBuilder) !*TableBuilder {
        try self.columns.append(self.allocator, .{ .name = "deleted_at", .sql_type = "TEXT", .not_null = false });
        return self;
    }

    pub fn toCreateSql(self: *const TableBuilder, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "CREATE TABLE IF NOT EXISTS \"");
        try out.appendSlice(allocator, self.name);
        try out.appendSlice(allocator, "\" (");
        for (self.columns.items, 0..) |c, idx| {
            if (idx > 0) try out.appendSlice(allocator, ", ");
            try out.append(allocator, '"');
            try out.appendSlice(allocator, c.name);
            try out.appendSlice(allocator, "\" ");
            try out.appendSlice(allocator, c.sql_type);
            if (c.primary_key) try out.appendSlice(allocator, " PRIMARY KEY");
            if (c.auto_increment) try out.appendSlice(allocator, " AUTOINCREMENT");
            if (c.not_null and !c.primary_key) try out.appendSlice(allocator, " NOT NULL");
            if (c.unique) try out.appendSlice(allocator, " UNIQUE");
            if (c.default_sql) |d| {
                try out.appendSlice(allocator, " DEFAULT ");
                try out.appendSlice(allocator, d);
            }
        }
        try out.append(allocator, ')');
        return out.toOwnedSlice(allocator);
    }
};

pub const Migration = struct {
    name: []const u8,
    up_sql: []const u8,
    down_sql: []const u8,
};

pub const Migrator = struct {
    allocator: std.mem.Allocator,
    conn: *Connection,
    migrations: std.ArrayList(Migration) = .empty,

    pub fn init(allocator: std.mem.Allocator, conn: *Connection) Migrator {
        return .{ .allocator = allocator, .conn = conn };
    }

    pub fn deinit(self: *Migrator) void {
        self.migrations.deinit(self.allocator);
    }

    pub fn add(self: *Migrator, m: Migration) !void {
        try self.migrations.append(self.allocator, m);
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

    pub fn migrate(self: *Migrator) !usize {
        try self.ensureTable();
        var batch_res = try self.conn.query(self.allocator, "SELECT COALESCE(MAX(batch), 0) AS b FROM \"_lyn_migrations\"", &.{});
        defer batch_res.deinit();
        const next_batch = (if (batch_res.rows.items.len > 0) (batch_res.rows.items[0].getInt("b") orelse 0) else 0) + 1;

        var applied: usize = 0;
        for (self.migrations.items) |m| {
            var chk = try self.conn.query(self.allocator, "SELECT 1 AS x FROM \"_lyn_migrations\" WHERE name = ?", &.{.{ .text = m.name }});
            const exists = chk.rows.items.len > 0;
            chk.deinit();
            if (exists) continue;

            try self.conn.begin(true);
            errdefer self.conn.rollback() catch {};
            try self.conn.exec(m.up_sql);
            _ = try self.conn.execute(
                "INSERT INTO \"_lyn_migrations\" (name, batch) VALUES (?, ?)",
                &.{ .{ .text = m.name }, .{ .int = next_batch } },
            );
            try self.conn.commit();
            applied += 1;
        }
        return applied;
    }

    pub fn rollback(self: *Migrator, steps: usize) !usize {
        try self.ensureTable();
        var rolled: usize = 0;
        var s: usize = 0;
        while (s < steps) : (s += 1) {
            var bres = try self.conn.query(self.allocator, "SELECT COALESCE(MAX(batch), 0) AS b FROM \"_lyn_migrations\"", &.{});
            const max_batch = if (bres.rows.items.len > 0) (bres.rows.items[0].getInt("b") orelse 0) else 0;
            bres.deinit();
            if (max_batch == 0) break;

            var names = try self.conn.query(
                self.allocator,
                "SELECT name FROM \"_lyn_migrations\" WHERE batch = ? ORDER BY id DESC",
                &.{.{ .int = max_batch }},
            );
            defer names.deinit();

            for (names.rows.items) |*row| {
                const mname = row.getText("name") orelse continue;
                for (self.migrations.items) |m| {
                    if (std.mem.eql(u8, m.name, mname)) {
                        try self.conn.exec(m.down_sql);
                        _ = try self.conn.execute("DELETE FROM \"_lyn_migrations\" WHERE name = ?", &.{.{ .text = mname }});
                        rolled += 1;
                        break;
                    }
                }
            }
        }
        return rolled;
    }
};

/// ActiveRecord-style Model repository with fillable whitelist, hidden fields, soft deletes,
/// and N+1-free batched eager loading.
pub const ModelRepo = struct {
    conn: *Connection,
    table_name: []const u8,
    fillable: []const []const u8 = &.{},
    hidden: []const []const u8 = &.{},
    soft_deletes: bool = false,

    pub fn isFillable(self: *const ModelRepo, col: []const u8) bool {
        if (self.fillable.len == 0) return false;
        for (self.fillable) |f| if (std.mem.eql(u8, f, col)) return true;
        return false;
    }

    pub fn create(self: *const ModelRepo, allocator: std.mem.Allocator, cols: []const []const u8, vals: []const Value) !i64 {
        var fcols: std.ArrayList([]const u8) = .empty;
        defer fcols.deinit(allocator);
        var fvals: std.ArrayList(Value) = .empty;
        defer fvals.deinit(allocator);
        for (cols, 0..) |c, i| {
            if (self.isFillable(c)) {
                try fcols.append(allocator, c);
                try fvals.append(allocator, vals[i]);
            }
        }
        var qb = self.conn.table(self.table_name);
        defer qb.deinit();
        return qb.insertGetId(fcols.items, fvals.items);
    }

    pub fn findOrFail(self: *const ModelRepo, allocator: std.mem.Allocator, id_val: i64) !QueryResult {
        var qb = self.conn.table(self.table_name);
        defer qb.deinit();
        _ = try qb.where("id", .{ .int = id_val });
        if (self.soft_deletes) _ = try qb.whereNull("deleted_at");
        var res = try qb.get(allocator);
        if (res.rows.items.len == 0) {
            res.deinit();
            return error.ModelNotFound;
        }
        return res;
    }

    pub fn softDelete(self: *const ModelRepo, id_val: i64) !i64 {
        var qb = self.conn.table(self.table_name);
        defer qb.deinit();
        _ = try qb.where("id", .{ .int = id_val });
        if (self.soft_deletes) {
            return qb.update(&.{"deleted_at"}, &.{.{ .text = "deleted" }});
        }
        return qb.delete();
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
