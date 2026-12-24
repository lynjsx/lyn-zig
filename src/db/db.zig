//! Native SQLite3 Database Engine, Multi-Dialect SQL Builder (SQLite/Postgres/MySQL/SQL Server),
//! Fluent Query Builder, Schema DDL, Migrator, ModelRepo (relations loaded in one query each, soft deletes),
//! Nested Savepoint Transactions, Query Profiler, and Live Read/Write Tracking Hooks.
const std = @import("std");
const build_options = @import("lyn_build_options");
const sync_mod = @import("../core/sync.zig");
const trace = @import("../core/trace.zig");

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
extern "c" fn sqlite3_errcode(db: *sqlite3) c_int;
extern "c" fn sqlite3_file_control(db: *sqlite3, name: ?[*:0]const u8, op: c_int, arg: ?*anyopaque) c_int;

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
    /// Set when the query reads this one row at most (`where("id", …)`, with nothing after an `orWhere`)
    id_filter: ?[]const u8 = null,
};

pub const WriteEvent = struct {
    table: []const u8,
    action: []const u8, // "insert", "update", "delete", "upsert"
    row_id: ?i64 = null,
};

pub const ReadHookFn = *const fn (ctx: ?*anyopaque, ev: ReadEvent) void;
pub const WriteHookFn = *const fn (ctx: ?*anyopaque, ev: WriteEvent) void;
/// The writes of a transaction that was committed, all at once and in their order.
pub const WritesHookFn = *const fn (ctx: ?*anyopaque, evs: []const WriteEvent) void;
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

/// What SQLite said about the last statement of this thread that failed, or the last file it couldn't open.
const Failure = struct {
    /// `Connection.serial`: a later connection can be at the address of one that was closed
    of: u64 = 0,
    code: c_int = 0,
    /// The transaction that it was in (`Connection.tx_count`)
    tx: u64 = 0,
    len: usize = 0,
    text: [1000]u8 = undefined,

    fn note(self: *Failure, of: ?*const Connection, tx: u64, code: c_int, text: []const u8) void {
        self.* = .{ .of = if (of) |c| c.serial else 0, .code = code & 0xff, .tx = tx, .len = @min(text.len, self.text.len) };
        @memcpy(self.text[0..self.len], text[0..self.len]);
    }

    fn said(self: *const Failure) []const u8 {
        return self.text[0..self.len];
    }
};

threadlocal var failure: Failure = .{};
var serials: std.atomic.Value(u64) = .init(0);

const ids_first = ": read the ids of the rows first, then use whereIn(\"id\", ids)";

/// What an error of the database means, for people: SQLite's own words where it had any, else the error's name. For the
/// thread that got the error, before its next statement; copy it to keep it.
pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.SqlPrepareFailed, error.SqlStepFailed, error.SqlExecFailed, error.SqlBindFailed, error.SqliteOpenFailed => if (failure.len > 0) failure.said() else @errorName(err),
        error.DatabaseBusy => "The database is busy: another thread is in a transaction",
        error.JoinNotSupported => "update, delete and increment can't follow join, which they would ignore" ++ ids_first,
        error.GroupByNotSupported => "update, delete and increment can't follow groupBy, which they would ignore" ++ ids_first,
        error.HavingNotSupported => "update, delete and increment can't follow havingOp, which they would ignore" ++ ids_first,
        error.LimitNotSupported => "update, delete and increment can't follow limit, which they would ignore" ++ ids_first,
        error.OffsetNotSupported => "update, delete and increment can't follow offset, which they would ignore" ++ ids_first,
        error.NotConnected => "The database is closed",
        error.TransactionEnded => "The database has undone this transaction because of an error before: roll it back, and begin again",
        error.ResultNotKept => "The database didn't take how a job ended. The log says which one, and it is tried again",
        else => @errorName(err),
    };
}

/// An error in a line of the log (`{f}`): its name, and what SQLite said.
pub fn named(err: anyerror) std.fmt.Alt(anyerror, writeNamed) {
    return .{ .data = err };
}

fn writeNamed(err: anyerror, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(@errorName(err));
    const why = explain(err);
    if (!std.mem.eql(u8, why, @errorName(err))) try w.print(": {s}", .{why});
}

/// Whether an error is one that a connection gives (`explain` has its text).
pub fn isDatabaseError(err: anyerror) bool {
    return switch (err) {
        error.SqlPrepareFailed, error.SqlStepFailed, error.SqlExecFailed, error.SqlBindFailed, error.SqliteOpenFailed, error.DatabaseBusy, error.NotConnected, error.TransactionEnded => true,
        else => false,
    };
}

/// Whether what `code` says is about the database, and not about the statement: it can't be opened or read, isn't a
/// database, is full or locked.
pub fn isAboutDatabase(code: c_int) bool {
    return switch (code & 0xff) {
        5, 6, 7, 10, 11, 13, 14, 15, 26 => true,
        else => false,
    };
}

/// Called on the thread that opened a database which couldn't be opened before (`Connection.openLater`).
pub const ReadyFn = *const fn (ctx: ?*anyopaque, conn: *Connection) anyerror!void;

pub const OpenError = error{ DatabaseBusy, SqliteOpenFailed, OutOfMemory };

/// Of a statement in `query_log`
const max_logged = 10_000;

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
    /// Counts the transactions, to tell a failed statement of this one from an older one's.
    tx_count: u64 = 0,
    /// The file couldn't be opened yet: the next statement tries again.
    later: ?Later = null,
    /// Its number in this process
    serial: u64,
    opened: Opened = .{ .wal = false },
    /// Counts the statements that may have changed roles or permissions.
    access: u64 = 0,
    /// The thread that opened it and still prepares it: others wait.
    opener: ?std.Thread.Id = null,
    log_bindings: bool = false,
    query_log: std.ArrayList(QueryLogEntry) = .empty,
    read_hook: ?ReadHookFn = null,
    read_hook_ctx: ?*anyopaque = null,
    write_hook: ?WriteHookFn = null,
    writes_hook: ?WritesHookFn = null,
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

    const Later = struct { wal: bool, ready: ?ReadyFn = null, ctx: ?*anyopaque = null };

    /// What tells a connection to the file that is there now from one to the file that was there before.
    const Opened = struct {
        wal: bool,
        /// The file that SQLite writes first, beside the database: it must not be read as another database's
        wal_inode: ?std.Io.File.INode = null,
        again: ?ReadyFn = null,
        ctx: ?*anyopaque = null,
        times: u64 = 0,
    };

    /// Changes when roles or permissions may have: by another connection to the file, by a statement of this one that
    /// names their tables, or because another file is there.
    pub const Version = struct {
        data: i64 = 0,
        access: u64 = 0,
        file: u64 = 0,
    };

    /// Null when it isn't known at once: another thread has the connection, and `wait` is false.
    pub fn accessVersion(self: *Connection, wait: bool) !?Version {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        if (!wait) {
            if (!self.mu.tryLock()) return null;
            const owner = self.tx_owner orelse self.opener;
            const ready = self.handle != null and (owner == null or owner.? == std.Thread.getCurrentId());
            self.mu.unlock();
            if (!ready) return null;
        }
        try self.acquire();
        defer self.release();
        const db = self.handle orelse return error.NotConnected;
        const sql = "PRAGMA data_version";
        var stmt: ?*sqlite3_stmt = null;
        const ok = sqlite3_prepare_v2(db, sql, sql.len, &stmt, null) == SQLITE_OK;
        defer if (stmt) |s| {
            _ = sqlite3_finalize(s);
        };
        if (!ok or sqlite3_step(stmt.?) != SQLITE_ROW) {
            failure.note(self, self.tx_count, sqlite3_errcode(db), std.mem.span(sqlite3_errmsg(db)));
            return error.SqlStepFailed;
        }
        return .{ .data = sqlite3_column_int64(stmt.?, 0), .access = self.access, .file = self.opened.times };
    }

    /// For what runs a statement: it may change roles or permissions. (Also a ROLLBACK: what was read before it isn't so.)
    pub fn noteAccess(self: *Connection, sql: []const u8) void {
        for ([_][]const u8{ "lyn_role", "lyn_user_", "lyn_group_roles", "lyn_permission_", "rollback" }) |word| {
            if (std.ascii.findIgnoreCase(sql, word) == null) continue;
            const start = std.mem.trimStart(u8, sql, " \t\r\n(");
            if (!std.ascii.startsWithIgnoreCase(start, "select")) self.access +%= 1;
            return;
        }
    }

    pub fn openSqlite(allocator: std.mem.Allocator, path: []const u8, wal: bool) !Connection {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        var conn = try openLater(allocator, path, wal);
        errdefer conn.deinit();
        conn.handle = try conn.openFile(wal);
        conn.opened.wal = wal;
        conn.later = null;
        return conn;
    }

    /// A connection to a file that is opened when the first statement needs it, and again at the next one when that
    /// failed: an app can start while its database is away.
    pub fn openLater(allocator: std.mem.Allocator, path: []const u8, wal: bool) !Connection {
        return .{ .allocator = allocator, .dsn = try allocator.dupe(u8, path), .dialect = .sqlite, .later = .{ .wal = wal }, .serial = serials.fetchAdd(1, .monotonic) + 1 };
    }

    /// Has `f` called once the file is open, before any statement but its own runs. When it fails, the file is closed and
    /// the next statement tries both again.
    pub fn whenOpen(self: *Connection, f: ReadyFn, ctx: ?*anyopaque) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.later) |*l| {
            l.ready = f;
            l.ctx = ctx;
        }
    }

    /// Has `f` called when another file has taken the place of the one that was open, before it is used: to make the tables
    /// that it needs.
    pub fn whenReplaced(self: *Connection, f: ReadyFn, ctx: ?*anyopaque) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.opened.again = f;
        self.opened.ctx = ctx;
    }

    /// Whether the file has been opened. (It may be away again by now.)
    pub fn isOpen(self: *Connection) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.later == null;
    }

    fn openFile(self: *const Connection, wal: bool) OpenError!*sqlite3 {
        const zpath = try allocZ(self.allocator, self.dsn);
        defer self.allocator.free(zpath);
        var opened: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(zpath.ptr, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, null);
        const db = opened orelse return error.OutOfMemory;
        errdefer _ = sqlite3_close_v2(db);
        if (rc != SQLITE_OK) {
            failure.note(null, 0, rc, std.mem.span(sqlite3_errmsg(db)));
            return error.SqliteOpenFailed;
        }
        _ = sqlite3_busy_timeout(db, 5000);
        const first = [_][*:0]const u8{ "PRAGMA foreign_keys = ON;", "PRAGMA journal_mode = WAL;", "PRAGMA synchronous = NORMAL;" };
        for (first[0..if (wal and !std.mem.eql(u8, self.dsn, ":memory:")) 3 else 1]) |sql| {
            if (sqlite3_exec(db, sql, null, null, null) == SQLITE_OK) continue;
            failure.note(null, 0, sqlite3_errcode(db), std.mem.span(sqlite3_errmsg(db)));
            return error.SqliteOpenFailed;
        }
        return db;
    }

    /// Opens the file that was away, with `mu` held; and has the app prepare it while other threads wait.
    fn openNow(self: *Connection, me: std.Thread.Id) OpenError!void {
        const l = self.later.?;
        self.handle = try self.openFile(l.wal);
        if (l.ready) |f| {
            self.opener = me;
            self.mu.unlock();
            failure.len = 0;
            const prepared = f(l.ctx, self);
            self.mu.lock();
            self.opener = null;
            prepared catch |err| {
                if (failure.len == 0) failure.note(self, 0, 0, @errorName(err));
                _ = sqlite3_close_v2(self.handle.?);
                self.handle = null;
                self.tx_depth = 0;
                self.tx_owner = null;
                return error.SqliteOpenFailed;
            };
        }
        self.opened.wal = l.wal;
        self.opened.times += 1;
        self.later = null;
    }

    /// With `mu` held and outside a transaction: when the file isn't the one that was opened any more (a copy was put
    /// back, or a new one deployed), that one is let go, as what is written there is lost, and the new one is opened.
    /// While there is none, statements fail; the same file goes on when it is back.
    fn checkFile(self: *Connection, db: *sqlite3) OpenError!void {
        var moved: c_int = 0;
        const has_moved = 20; // SQLITE_FCNTL_HAS_MOVED
        if (sqlite3_file_control(db, "main", has_moved, &moved) != SQLITE_OK) return; // (a database in memory)
        var buf: [4096]u8 = undefined;
        const io = std.Io.Threaded.global_single_threaded.io();
        const cwd = std.Io.Dir.cwd();
        const beside = struct {
            fn f(b: []u8, dsn: []const u8, end: []const u8) ?[]const u8 {
                return std.fmt.bufPrint(b, "{s}{s}", .{ dsn, end }) catch null;
            }
        }.f;
        if (moved == 0) {
            if (self.opened.wal and self.opened.wal_inode == null) if (beside(&buf, self.dsn, "-wal")) |p| {
                self.opened.wal_inode = if (cwd.statFile(io, p, .{})) |s| s.inode else |_| null;
            };
            return;
        }
        if (cwd.statFile(io, self.dsn, .{})) |_| {} else |_| {
            failure.note(self, self.tx_count, 14, std.fmt.bufPrint(&buf, "the file {s} is gone", .{self.dsn}) catch "the file is gone");
            return error.SqliteOpenFailed;
        }
        _ = sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", null, null, null); // (whole, wherever it was moved to)
        _ = sqlite3_close_v2(db);
        self.handle = null;
        if (self.opened.wal_inode) |old| if (beside(&buf, self.dsn, "-wal")) |p| {
            const now: ?std.Io.File.INode = if (cwd.statFile(io, p, .{})) |s| s.inode else |_| null;
            if (now == old) {
                // SQLite would take it for the new file's. (And `-shm` says what is in it)
                cwd.deleteFile(io, p) catch {};
                if (beside(&buf, self.dsn, "-shm")) |q| cwd.deleteFile(io, q) catch {};
            }
        };
        self.opened.wal_inode = null;
        self.later = .{ .wal = self.opened.wal, .ready = self.opened.again, .ctx = self.opened.ctx };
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

    /// Takes `mu` for a statement, once no other thread is in a transaction. (`inspect.zig` does too.)
    pub fn acquire(self: *Connection) OpenError!void {
        const me = std.Thread.getCurrentId();
        var waited: u32 = 0;
        while (true) {
            self.mu.lock();
            const owner = self.tx_owner orelse self.opener orelse {
                if (comptime build_options.enable_sqlite) {
                    errdefer self.mu.unlock();
                    if (self.handle) |h| if (!self.inTransactionLocked()) try self.checkFile(h);
                    if (self.handle == null and self.later != null) try self.openNow(me);
                }
                return;
            };
            if (owner == me) return;
            self.mu.unlock();
            if (waited >= self.tx_wait_ms) return error.DatabaseBusy;
            sync_mod.sleepMs(1);
            waited += 1;
        }
    }

    pub fn release(self: *Connection) void {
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

    pub fn inTransactionLocked(self: *const Connection) bool {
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
    fn takePendingLocked(self: *Connection, from: usize) std.ArrayList(TxPending) {
        if (from >= self.tx_pending.items.len) return .empty;
        var taken: std.ArrayList(TxPending) = .empty;
        // All of it needs no memory, so nothing of a transaction that ended is left for the next one to tell
        if (from == 0) {
            std.mem.swap(std.ArrayList(TxPending), &taken, &self.tx_pending);
        } else {
            taken.appendSlice(self.allocator, self.tx_pending.items[from..]) catch return .empty;
            self.tx_pending.shrinkRetainingCapacity(from);
        }
        return taken;
    }

    /// Runs taken work: after a commit in order; after a rollback writes are forgotten and callbacks hear
    /// `committed=false`.
    fn finishPending(self: *Connection, ended: Ended) void {
        var taken, const committed = .{ ended.items, ended.committed };
        defer taken.deinit(self.allocator);
        const items = taken.items;
        const told = committed and self.tellTogether(items);
        for (items) |item| switch (item) {
            .write => |w| {
                if (committed and !told) if (self.write_hook) |hook| hook(self.write_hook_ctx, .{ .table = w.table, .action = w.action, .row_id = w.row_id });
                self.allocator.free(w.table);
            },
            .callback => |c| c.cb(c.ctx, c.token, committed),
        };
    }

    /// Tells `writes_hook` of the writes of a transaction. False when it has none, or there is no memory for the list.
    fn tellTogether(self: *Connection, items: []const TxPending) bool {
        const hook = self.writes_hook orelse return false;
        var evs: std.ArrayList(WriteEvent) = .empty;
        defer evs.deinit(self.allocator);
        for (items) |item| if (item == .write) evs.append(self.allocator, .{ .table = item.write.table, .action = item.write.action, .row_id = item.write.row_id }) catch return false;
        if (evs.items.len > 0) hook(self.write_hook_ctx, evs.items);
        return true;
    }

    const Ended = struct { items: std.ArrayList(TxPending) = .empty, committed: bool = true };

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
        self.writes_hook = null;
        self.write_hook_ctx = ctx;
    }

    /// A write hook that hears of the writes of a transaction together (`many`), and of others one by one.
    pub fn setWriteHooks(self: *Connection, one: WriteHookFn, many: WritesHookFn, ctx: ?*anyopaque) void {
        self.write_hook = one;
        self.writes_hook = many;
        self.write_hook_ctx = ctx;
    }

    /// What one statement was: for `query_log`, and for the request that Studio's Profiler shows.
    const Ran = struct { args: []const Value = &.{}, start: u64, rows: i64 = 0, err: ?[]const u8 = null };

    fn recordQuery(self: *Connection, sql: []const u8, ran: Ran) void {
        const took = trace.microseconds() -| ran.start;
        if (ran.err) |said| failure.note(self, self.tx_count, if (self.handle) |h| sqlite3_errcode(h) else 0, said);
        if (trace.current) |t| noteQuery(t, sql, ran, took) catch {};
        if (self.query_log.items.len >= 256) {
            const old = self.query_log.orderedRemove(0);
            self.allocator.free(old.sql);
            if (old.err_msg) |m| self.allocator.free(m);
        }
        const sql_copy = self.allocator.dupe(u8, sql[0..@min(sql.len, max_logged)]) catch return;
        const err_copy = if (ran.err) |e| self.allocator.dupe(u8, e) catch null else null;
        self.query_log.append(self.allocator, .{
            .sql = sql_copy,
            .arg_count = ran.args.len,
            .duration_us = took,
            .err_msg = err_copy,
        }) catch {
            self.allocator.free(sql_copy);
            if (err_copy) |m| self.allocator.free(m);
        };
    }

    fn noteQuery(t: *trace.Trace, sql: []const u8, ran: Ran, took: u64) !void {
        // (counted only: a copy of each statement of a long import would stay until the request is over)
        if (t.isFull()) return t.addQuery(.{ .sql = "", .duration_us = took, .rows = ran.rows, .at = 0 });
        const bindings = try t.allocator.alloc(std.json.Value, ran.args.len);
        for (ran.args, bindings) |v, *b| b.* = switch (v) {
            .null_val => .null,
            .int => |n| .{ .integer = n },
            .float => |f| .{ .float = f },
            .bool_val => |x| .{ .bool = x },
            .text => |x| .{ .string = try t.allocator.dupe(u8, x) },
        };
        t.addQuery(.{ .sql = try t.allocator.dupe(u8, sql), .bindings = bindings, .duration_us = took, .rows = ran.rows, .at = trace.now() });
    }

    pub fn exec(self: *Connection, sql: []const u8) !void {
        try self.acquire();
        const ended = self.execLocked(sql) catch |err| {
            self.release();
            return err;
        };
        self.release();
        self.finishPending(ended);
    }

    fn execLocked(self: *Connection, sql: []const u8) !Ended {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        const db = self.handle orelse return error.NotConnected;
        try self.stillThere(db);
        const zsql = try allocZ(self.allocator, sql);
        defer self.allocator.free(zsql);
        const start = trace.microseconds();
        self.noteAccess(sql);

        var errmsg: ?[*:0]u8 = null;
        const rc = sqlite3_exec(db, zsql.ptr, null, null, &errmsg);
        if (rc != SQLITE_OK) {
            const err_slice = if (errmsg) |m| std.mem.span(m) else "sqlite exec error";
            self.recordQuery(sql, .{ .start = start, .err = err_slice });
            if (errmsg) |m| sqlite3_free(m);
            return error.SqlExecFailed;
        }
        self.recordQuery(sql, .{ .start = start, .rows = sqlite3_changes(db) });
        return self.afterRawStatementLocked(sql);
    }

    /// SQLite ends a transaction by itself after some errors (a full disk, `OR ROLLBACK`). What was to be all or nothing
    /// must not go on one by one then: nothing runs until whoever began it has ended it.
    pub fn stillThere(self: *const Connection, db: *sqlite3) error{TransactionEnded}!void {
        if (self.tx_depth > 0 and sqlite3_get_autocommit(db) != 0) return error.TransactionEnded;
    }

    /// For `inspect.zig`, which runs statements of its own.
    pub fn noteFailure(self: *const Connection, code: c_int, said: []const u8) void {
        failure.note(self, self.tx_count, code, said);
    }

    /// What the database said about the last statement of this thread that failed, or "". It is there until the next one
    /// that fails; a ROLLBACK that fails after it doesn't count.
    pub fn lastError(self: *const Connection) []const u8 {
        return if (failure.of == self.serial) failure.said() else "";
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

    fn notBound(self: *const Connection, db: *sqlite3, err: anytype) @TypeOf(err) {
        if (err == error.SqlBindFailed) failure.note(self, self.tx_count, sqlite3_errcode(db), std.mem.span(sqlite3_errmsg(db)));
        return err;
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
        self.finishPending(ended);
        return res;
    }

    fn runLocked(self: *Connection, sql: []const u8, args: []const Value, ended: *Ended) !RunResult {
        if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;
        const db = self.handle orelse return error.NotConnected;
        try self.stillThere(db);
        self.noteAccess(sql);
        const start = trace.microseconds();
        var stmt: ?*sqlite3_stmt = null;
        if (sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != SQLITE_OK or stmt == null) {
            self.recordQuery(sql, .{ .args = args, .start = start, .err = std.mem.span(sqlite3_errmsg(db)) });
            return error.SqlPrepareFailed;
        }
        {
            defer _ = sqlite3_finalize(stmt.?);
            bindValues(stmt.?, args) catch |err| return self.notBound(db, err);
            const rc = sqlite3_step(stmt.?);
            if (rc != SQLITE_DONE and rc != SQLITE_ROW) {
                self.recordQuery(sql, .{ .args = args, .start = start, .err = std.mem.span(sqlite3_errmsg(db)) });
                return error.SqlStepFailed;
            }
        }
        self.recordQuery(sql, .{ .args = args, .start = start, .rows = sqlite3_changes(db) });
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
        try self.stillThere(db);
        const start = trace.microseconds();
        var stmt: ?*sqlite3_stmt = null;
        if (sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != SQLITE_OK or stmt == null) {
            self.recordQuery(sql, .{ .args = args, .start = start, .err = std.mem.span(sqlite3_errmsg(db)) });
            return error.SqlPrepareFailed;
        }
        defer _ = sqlite3_finalize(stmt.?);

        bindValues(stmt.?, args) catch |err| return self.notBound(db, err);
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
                        // (a blob: `inspect.zig` tells what it is)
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
                self.recordQuery(sql, .{ .args = args, .start = start, .err = std.mem.span(sqlite3_errmsg(db)) });
                return error.SqlStepFailed;
            }
        }
        self.recordQuery(sql, .{ .args = args, .start = start, .rows = @intCast(res.rows.items.len) });
        return res;
    }

    pub fn begin(self: *Connection, immediate: bool) !void {
        try self.acquire();
        defer self.release();
        try self.tx_marks.append(self.allocator, self.tx_pending.items.len);
        errdefer _ = self.tx_marks.pop();
        if (self.tx_depth == 0) {
            _ = try self.execLocked(if (immediate and self.dialect == .sqlite) "BEGIN IMMEDIATE" else "BEGIN");
            self.tx_count += 1;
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
        defer self.finishPending(ended);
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
        defer self.finishPending(ended);
        try self.acquire();
        defer self.release();
        if (self.tx_depth == 0) return;
        // SQLite may have ended the transaction itself (a full disk, a trigger with RAISE(ROLLBACK)), and then refuses to
        // do it again: what is worth knowing is the statement that failed before
        const cause = failure;
        errdefer if (cause.of == self.serial and cause.tx == self.tx_count and cause.len > 0) {
            failure = cause;
        };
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

    /// Undoes the transaction that this thread began and left open, if there is one: nobody else could use the database,
    /// and what comes next would be in it.
    pub fn rollbackOpen(self: *Connection) bool {
        self.mu.lock();
        const open = self.mineLocked();
        const began = self.tx_depth > 0;
        self.mu.unlock();
        if (!open) return false;
        if (!began) {
            self.exec("ROLLBACK") catch {}; // of a BEGIN of its own
            return true;
        }
        while (self.inTransaction()) self.rollback() catch break;
        return true;
    }

    /// False also when the database can't be read: see `tableExists`.
    pub fn hasTable(self: *Connection, table_name: []const u8) bool {
        return self.tableExists(table_name) catch false;
    }

    pub fn tableExists(self: *Connection, table_name: []const u8) !bool {
        var res = try self.query(
            self.allocator,
            "SELECT name FROM sqlite_master WHERE type='table' AND name = ?",
            &.{.{ .text = table_name }},
        );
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
            // Only what holds for every row: `id > 1` names no row, and beside an OR the query reads others as well
            const either = for (self.wheres.items, 0..) |w, i| {
                if (i > 0 and w.is_or) break true;
            } else false;
            for (self.wheres.items) |w| {
                if (!either and std.mem.eql(u8, w.col, "id") and std.mem.eql(u8, w.op, "=") and w.val != null) {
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

pub const MigrationState = struct { name: []const u8, batch: ?i64, applied_at: ?[]const u8 = null };

pub const Migrator = struct {
    allocator: std.mem.Allocator,
    conn: *Connection,
    migrations: std.ArrayList(Migration) = .empty,
    /// The migration that `migrate` or `rollback` stopped at; null when they didn't get as far as one of them.
    failed: ?[]const u8 = null,
    owned: std.ArrayList([]u8) = .empty,
    /// The names of what the last `migrate` applied or the last `rollback` undid, in that order.
    done: std.ArrayList([]const u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, conn: *Connection) Migrator {
        return .{ .allocator = allocator, .conn = conn };
    }

    pub fn deinit(self: *Migrator) void {
        self.migrations.deinit(self.allocator);
        self.done.deinit(self.allocator);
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
        self.failed = null;
        try self.ensureTable();
        self.done.clearRetainingCapacity();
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
            try self.done.append(self.allocator, m.name);
            applied += 1;
        }
        self.failed = null;
        return applied;
    }

    /// Undoes the last `steps` batches (one batch is what one `migrate` applied), the newest migration first. Each
    /// migration is undone whole or not at all.
    pub fn rollback(self: *Migrator, steps: usize) !usize {
        self.failed = null;
        try self.ensureTable();
        self.done.clearRetainingCapacity();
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
                self.failed = try self.own(try self.allocator.dupe(u8, mname));
                const m = for (self.migrations.items) |m| {
                    if (std.mem.eql(u8, m.name, mname)) break m;
                } else return error.MigrationMissing;
                if (std.mem.trim(u8, m.down_sql, " \t\r\n;").len == 0) return error.MigrationNotReversible;
                try self.conn.begin(true);
                errdefer self.conn.rollback() catch {};
                try self.conn.exec(m.down_sql);
                _ = try self.conn.execute("DELETE FROM \"_lyn_migrations\" WHERE name = ?", &.{.{ .text = mname }});
                try self.conn.commit();
                try self.done.append(self.allocator, m.name);
                rolled += 1;
            }
        }
        self.failed = null;
        return rolled;
    }

    /// Every migration with the batch it was applied in and when, or null. Free the list, not the texts. It only reads:
    /// a database that was never migrated has no table for this, and doesn't get one here.
    pub fn status(self: *Migrator) ![]MigrationState {
        const out = try self.allocator.alloc(MigrationState, self.migrations.items.len);
        errdefer self.allocator.free(out);
        for (self.migrations.items, out) |m, *st| st.* = .{ .name = m.name, .batch = null };
        if (!try self.conn.tableExists("_lyn_migrations")) return out;
        var res = try self.conn.query(self.allocator, "SELECT name, batch, applied_at FROM \"_lyn_migrations\"", &.{});
        defer res.deinit();
        for (res.rows.items) |*row| for (out) |*st| {
            if (!std.mem.eql(u8, st.name, row.getText("name") orelse continue)) continue;
            st.batch = row.getInt("batch");
            st.applied_at = if (row.getText("applied_at")) |t| try self.own(try self.allocator.dupe(u8, t)) else null;
        };
        return out;
    }
};

/// The database of the running app: the one that `DB_PATH` or lyn.json names, or the one its setup gave to `useDb`. For server functions,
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

    pub const LoadError = error{ UnknownRelation, RelationHasNoKey, NoDatabase, OutOfMemory, SqliteDisabled, NotConnected, DatabaseBusy, SqlPrepareFailed, SqlStepFailed, SqlBindFailed, InvalidText, InvalidIdentifier, NoSpaceLeft, SqliteOpenFailed, TransactionEnded };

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

test "the writes of a transaction are told together: once, only when there are any, and one by one without memory" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;
    const T = std.testing;
    const Heard = struct {
        one: usize = 0,
        many: usize = 0,
        last: usize = 0,
        ends: usize = 0,
        fn oneHook(ctx: ?*anyopaque, _: WriteEvent) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).one += 1;
        }
        fn manyHook(ctx: ?*anyopaque, evs: []const WriteEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.many += 1;
            self.last = evs.len;
        }
        fn end(ctx: ?*anyopaque, _: u64, _: bool) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).ends += 1;
        }
    };
    var short = T.FailingAllocator.init(T.allocator, .{});
    var conn = try Connection.openSqlite(short.allocator(), ":memory:", false);
    defer conn.deinit();
    var heard: Heard = .{};
    conn.setWriteHooks(Heard.oneHook, Heard.manyHook, &heard);
    const w: WriteEvent = .{ .table = "t", .action = "insert", .row_id = 1 };

    try conn.begin(false);
    for (0..3) |_| conn.notifyWrite(w);
    try conn.commit();
    try T.expectEqual(Heard{ .many = 1, .last = 3 }, heard);
    // Something waits for the end of it, and nothing was written
    try conn.begin(false);
    try conn.afterTransaction(Heard.end, &heard, 0);
    try conn.commit();
    try T.expectEqual(Heard{ .many = 1, .last = 3, .ends = 1 }, heard);

    // No memory for the list of them, whichever request for memory it is that fails
    var alone = false;
    for (0..12) |n| {
        heard = .{};
        try conn.begin(false);
        for (0..3) |_| conn.notifyWrite(w);
        short.fail_index = short.alloc_index + n;
        conn.commit() catch {};
        short.fail_index = std.math.maxInt(usize);
        try T.expect(heard.one == 0 or (heard.one == 3 and heard.many == 0));
        alone = alone or heard.one == 3;
        _ = conn.rollbackOpen(); // of a COMMIT that failed
    }
    try T.expect(alone);

    // A hook for single writes takes the place of both
    heard = .{};
    conn.setWriteHook(Heard.oneHook, &heard);
    try conn.begin(false);
    for (0..3) |_| conn.notifyWrite(w);
    try conn.commit();
    try T.expectEqual(Heard{ .one = 3 }, heard);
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
    try std.testing.expectEqualStrings("001_a", one_way.failed.?);
    try std.testing.expectEqual(@as(usize, 0), try mig.migrate());
    try std.testing.expect(mig.failed == null);

    // The file of one is gone: that one is named, not the one that was undone before it
    try mig.add(.{ .name = "002_b", .up_sql = "CREATE TABLE b (id INTEGER)", .down_sql = "DROP TABLE b" });
    try mig.add(.{ .name = "003_c", .up_sql = "CREATE TABLE c (id INTEGER)", .down_sql = "DROP TABLE c" });
    try std.testing.expectEqual(@as(usize, 2), try mig.migrate());
    try std.testing.expect(mig.failed == null);
    var part = Migrator.init(allocator, &conn);
    defer part.deinit();
    try part.add(mig.migrations.items[2]);
    try std.testing.expectError(error.MigrationMissing, part.rollback(1));
    try std.testing.expectEqualStrings("002_b", part.failed.?);
    try std.testing.expectEqual(@as(usize, 1), part.done.items.len);
    try std.testing.expect(conn.hasTable("b") and !conn.hasTable("c"));

    // Nothing is named when it didn't get as far as one of them
    try conn.exec("DROP TABLE _lyn_migrations; PRAGMA query_only = 1");
    part.failed = "an earlier one";
    try std.testing.expectError(error.SqlExecFailed, part.migrate());
    try std.testing.expect(part.failed == null);
    part.failed = "an earlier one";
    try std.testing.expectError(error.SqlExecFailed, part.rollback(1));
    try std.testing.expect(part.failed == null);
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
        try std.testing.expect(std.mem.find(u8, explain(err), "whereIn(") != null);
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

test "the read hook names a row only when the query reads no other one" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var conn = try Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT); INSERT INTO notes VALUES (1,'a'),(2,'b'),(3,'a')");
    const Seen = struct {
        buf: [32]u8 = undefined,
        id: ?[]const u8 = null,
        fn hook(ctx: ?*anyopaque, ev: ReadEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.id = if (ev.id_filter) |id| std.fmt.bufPrint(&self.buf, "{s}", .{id}) catch unreachable else null;
        }
    };
    var seen = Seen{};
    conn.setReadHook(Seen.hook, &seen);
    const Case = struct { op: []const u8 = "=", then: enum { nothing, an_and, an_or, first_or } = .nothing, rows: usize, id: ?[]const u8 };
    for ([_]Case{
        .{ .rows = 1, .id = "1" },
        .{ .then = .an_and, .rows = 1, .id = "1" },
        .{ .then = .an_or, .rows = 2, .id = null },
        .{ .then = .first_or, .rows = 1, .id = "1" }, // (nothing stands before it: no OR in the SQL)
        .{ .op = ">", .rows = 2, .id = null },
        .{ .op = "!=", .rows = 2, .id = null },
    }) |case| {
        var q = QueryBuilder.init(T.allocator, &conn, "notes");
        defer q.deinit();
        _ = if (case.then == .first_or) try q.orWhere("id", case.op, .{ .int = 1 }) else try q.whereOp("id", case.op, .{ .int = 1 });
        if (case.then == .an_and) _ = try q.where("title", .{ .text = "a" });
        if (case.then == .an_or) _ = try q.orWhere("title", "=", .{ .text = "a" });
        var res = try q.get(T.allocator);
        defer res.deinit();
        try T.expectEqual(case.rows, res.rows.items.len);
        if (case.id) |id| try T.expectEqualStrings(id, seen.id orelse "none") else try T.expectEqual(@as(?[]const u8, null), seen.id);
    }
}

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

test "a database that is away when the app starts is opened by the first statement that finds it" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try tmp.dir.realPathFileAlloc(T.io, ".", a);
    const path = try std.fs.path.join(a, &.{ top, "app.sqlite" });
    try tmp.dir.createDir(T.io, "app.sqlite", .default_dir); // (a folder can't be opened)
    try T.expectError(error.SqliteOpenFailed, Connection.openSqlite(T.allocator, path, true));
    try T.expectEqualStrings("unable to open database file", explain(error.SqliteOpenFailed));

    const Prepared = struct {
        var times: usize = 0;
        var fails: ?anyerror = null;
        var waited: std.atomic.Value(bool) = .init(false);
        fn f(ctx: ?*anyopaque, conn: *Connection) anyerror!void {
            const n: *i64 = @ptrCast(@alignCast(ctx.?));
            try conn.begin(true);
            errdefer conn.rollback() catch {};
            @atomicStore(usize, &times, times + 1, .release);
            try conn.exec("CREATE TABLE IF NOT EXISTS made (n INTEGER)");
            _ = try conn.execute("INSERT INTO made VALUES (?)", &.{.{ .int = n.* }});
            if (fails) |err| return err;
            try conn.commit();
            sync_mod.sleepMs(20); // (another thread's statement comes meanwhile)
        }
        fn other(conn: *Connection) void {
            while (@atomicLoad(usize, &times, .acquire) == 0) sync_mod.sleepMs(1);
            var res = conn.query(std.heap.smp_allocator, "SELECT n FROM made", &.{}) catch return;
            defer res.deinit();
            waited.store(res.rows.items.len == 1, .release);
        }
    };
    var n: i64 = 7;
    var conn = try Connection.openLater(std.heap.smp_allocator, path, true);
    defer conn.deinit();
    conn.whenOpen(Prepared.f, &n);
    try T.expect(!conn.isOpen());
    for (0..2) |_| {
        try T.expectError(error.SqliteOpenFailed, conn.exec("SELECT 1"));
        try T.expectError(error.SqliteOpenFailed, conn.begin(true));
    }
    try T.expectEqual(@as(usize, 0), Prepared.times);

    // It is there, but can't be used: closed again, and nothing of the attempt stays
    try tmp.dir.deleteDir(T.io, "app.sqlite");
    Prepared.fails = error.NoTables;
    try T.expectError(error.SqliteOpenFailed, conn.exec("SELECT 1"));
    try T.expectEqualStrings("NoTables", explain(error.SqliteOpenFailed));
    try T.expect(!conn.isOpen() and conn.tx_owner == null and conn.tx_depth == 0);

    Prepared.fails = null;
    Prepared.times = 0;
    const thread = try std.Thread.spawn(.{}, Prepared.other, .{&conn});
    var res = try conn.query(T.allocator, "SELECT n FROM made", &.{});
    defer res.deinit();
    thread.join();
    try T.expect(res.rows.items.len == 1 and res.rows.items[0].getInt("n").? == 7);
    try T.expect(Prepared.waited.load(.acquire) and conn.isOpen());
    try T.expectEqual(@as(usize, 1), Prepared.times);
    var mode = try conn.query(T.allocator, "PRAGMA journal_mode", &.{});
    defer mode.deinit();
    try T.expectEqualStrings("wal", mode.rows.items[0].getText("journal_mode").?);

    // A file of something else
    try tmp.dir.writeFile(T.io, .{ .sub_path = "other", .data = "this is no database, whatever its name says" });
    try T.expectError(error.SqliteOpenFailed, Connection.openSqlite(T.allocator, try std.fs.path.join(a, &.{ top, "other" }), true));
    try T.expectEqualStrings("file is not a database", explain(error.SqliteOpenFailed));
    try T.expect(isAboutDatabase(failure.code) and !isAboutDatabase(1) and isAboutDatabase(10 | (2 << 8)));
}

test "a file that takes the place of the database is used from the next statement on" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (an open file can't be replaced there)
    const T = std.testing;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try tmp.dir.realPathFileAlloc(T.io, ".", a);
    const paths: [2][]const u8 = .{ try std.fs.path.join(a, &.{ top, "app.sqlite" }), try std.fs.path.join(a, &.{ top, "new.sqlite" }) };
    const Count = struct {
        fn of(conn: *Connection, al: std.mem.Allocator, want: []const u8) !void {
            const res = try conn.query(al, "SELECT group_concat(t, ' ') AS t FROM notes", &.{});
            try T.expectEqualStrings(want, res.rows.items[0].getText("t") orelse "");
        }
        fn again(ctx: ?*anyopaque, conn: *Connection) anyerror!void {
            const n: *usize = @ptrCast(@alignCast(ctx.?));
            n.* += 1;
            try conn.exec("CREATE TABLE IF NOT EXISTS needed (x)");
        }
    };
    for ([_]bool{ true, false }) |wal| {
        errdefer std.debug.print("wal: {}\n", .{wal});
        for (paths, [_][]const u8{ "old", "new" }) |p, word| {
            var c = try Connection.openSqlite(T.allocator, p, false);
            defer c.deinit();
            try c.exec("CREATE TABLE notes (t TEXT)");
            _ = try c.execute("INSERT INTO notes VALUES (?)", &.{.{ .text = word }});
        }
        var conn = try Connection.openSqlite(T.allocator, paths[0], wal);
        defer conn.deinit();
        var times: usize = 0;
        conn.whenReplaced(Count.again, &times);
        _ = try conn.execute("INSERT INTO notes VALUES ('more')", &.{});
        try Count.of(&conn, a, "old more");
        const first = (try conn.accessVersion(true)).?;
        try T.expectEqual(first, (try conn.accessVersion(false)).?);

        // Away for a moment: nothing is lost, and nothing goes to a file that nobody will find
        try tmp.dir.rename("app.sqlite", tmp.dir, "aside.sqlite", T.io);
        try T.expectError(error.SqliteOpenFailed, conn.exec("INSERT INTO notes VALUES ('lost')"));
        try T.expect(std.mem.endsWith(u8, explain(error.SqliteOpenFailed), "app.sqlite is gone"));
        try T.expectError(error.SqliteOpenFailed, conn.accessVersion(true));
        try T.expectError(error.FileNotFound, tmp.dir.statFile(T.io, "app.sqlite", .{}));
        try tmp.dir.rename("aside.sqlite", tmp.dir, "app.sqlite", T.io);
        try Count.of(&conn, a, "old more");
        try T.expectEqual(@as(usize, 0), times);

        // A transaction ends where it began
        try conn.begin(true);
        try tmp.dir.rename("app.sqlite", tmp.dir, "aside.sqlite", T.io);
        try tmp.dir.rename("new.sqlite", tmp.dir, "app.sqlite", T.io);
        // (without a -wal SQLite refuses this by itself)
        if (wal) {
            _ = try conn.execute("INSERT INTO notes VALUES ('last')", &.{});
            try conn.commit();
        } else {
            try T.expectError(error.SqlStepFailed, conn.execute("INSERT INTO notes VALUES ('last')", &.{}));
            try conn.rollback();
        }
        try Count.of(&conn, a, "new"); // (and what the old one's -wal has isn't put into it)
        try T.expectEqual(@as(usize, 1), times);
        try conn.exec("INSERT INTO needed VALUES (1); INSERT INTO notes VALUES ('kept')");
        try T.expect((try conn.accessVersion(true)).?.file != first.file);
        for ([_][2][]const u8{ .{ "aside.sqlite", if (wal) "old more last" else "old more" }, .{ "app.sqlite", "new kept" } }) |x| {
            var c = try Connection.openSqlite(T.allocator, try std.fs.path.join(a, &.{ top, x[0] }), false);
            defer c.deinit();
            try Count.of(&c, a, x[1]);
            var check = try c.query(a, "PRAGMA integrity_check", &.{});
            try T.expectEqualStrings("ok", check.rows.items[0].getText("integrity_check").?);
        }
        // One that is no database: an error, until there is a good one
        try tmp.dir.rename("app.sqlite", tmp.dir, "good.sqlite", T.io);
        try tmp.dir.writeFile(T.io, .{ .sub_path = "app.sqlite", .data = "this is no database, whatever its name says" });
        for (0..2) |_| try T.expectError(error.SqliteOpenFailed, conn.exec("SELECT 1"));
        try tmp.dir.rename("good.sqlite", tmp.dir, "app.sqlite", T.io);
        try Count.of(&conn, a, "new kept");
        conn.deinit();
        for ([_][]const u8{ "app.sqlite", "aside.sqlite", "app.sqlite-wal", "app.sqlite-shm" }) |n| tmp.dir.deleteFile(T.io, n) catch {};
        conn = try Connection.openLater(T.allocator, paths[0], false);
    }
}

test "a change by another connection, or to the tables of roles by this one, is noticed" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(T.io, &buf);
    const path = try std.fmt.bufPrint(buf[n..], "{s}/app.sqlite", .{buf[0..n]});
    var one = try Connection.openSqlite(std.heap.smp_allocator, path, true);
    defer one.deinit();
    var two = try Connection.openSqlite(T.allocator, path, true);
    defer two.deinit();
    try one.exec("CREATE TABLE lyn_user_roles (user_id TEXT); CREATE TABLE other (x)");
    var at = (try one.accessVersion(true)).?;
    const Step = struct { *Connection, []const u8, bool };
    for ([_]Step{
        .{ &one, "INSERT INTO other VALUES (1)", false },
        .{ &one, "SELECT * FROM lyn_user_roles", false },
        .{ &one, "DELETE FROM \"LYN_USER_ROLES\"", true },
        .{ &two, "INSERT INTO lyn_user_roles VALUES ('7')", true },
        .{ &one, "BEGIN", false },
        .{ &one, "ROLLBACK", true },
    }) |s| {
        errdefer std.debug.print("{s}\n", .{s[1]});
        try s[0].exec(s[1]);
        const now = (try one.accessVersion(true)).?;
        try T.expectEqual(s[2], !std.meta.eql(at, now));
        at = now;
    }
    // While another thread is in a transaction, it isn't known, and nobody has to wait for that
    const Other = struct {
        fn f(c: *Connection, got: *?Connection.Version) void {
            got.* = c.accessVersion(false) catch null;
        }
    };
    try one.begin(true);
    var got: ?Connection.Version = at;
    (try std.Thread.spawn(.{}, Other.f, .{ &one, &got })).join();
    try T.expectEqual(null, got);
    try one.commit();
    (try std.Thread.spawn(.{}, Other.f, .{ &one, &got })).join();
    try T.expectEqual(at, got.?);
}

test "after SQLite has ended a transaction by itself, nothing of it is kept" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var conn = try Connection.openSqlite(T.allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE t (x TEXT UNIQUE)");
    for (1..3) |deep| {
        for (0..deep) |_| try conn.begin(true);
        _ = try conn.execute("INSERT INTO t VALUES ('one')", &.{});
        try T.expectError(error.SqlStepFailed, conn.execute("INSERT OR ROLLBACK INTO t VALUES ('one')", &.{}));
        try T.expectError(error.TransactionEnded, conn.execute("INSERT INTO t VALUES ('two')", &.{}));
        try T.expectError(error.TransactionEnded, conn.exec("INSERT INTO t VALUES ('two')"));
        try T.expectError(error.TransactionEnded, conn.query(T.allocator, "SELECT * FROM t", &.{}));
        try T.expectError(error.TransactionEnded, conn.begin(true));
        try T.expect(isDatabaseError(error.TransactionEnded) and std.mem.indexOf(u8, explain(error.TransactionEnded), "undone") != null);
        for (0..deep) |i| {
            if (conn.commit()) |_| return error.Committed else |_| {}
            try T.expectEqual(deep - 1 - i, conn.tx_depth);
        }
        try T.expect(!conn.inTransaction());
        var res = try conn.query(T.allocator, "SELECT * FROM t", &.{});
        defer res.deinit();
        try T.expectEqual(@as(usize, 0), res.rows.items.len);
    }
}

test "why a statement failed: of the thread that ran it, and not what a ROLLBACK says after it" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var conn = try Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    try T.expectEqualStrings("", conn.lastError());
    try conn.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT UNIQUE NOT NULL)");
    try T.expectError(error.SqlPrepareFailed, conn.query(T.allocator, "SELECT nope FROM notes", &.{}));
    try T.expectEqualStrings("no such column: nope", conn.lastError());
    const Other = struct {
        fn f(c: *Connection, ok: *bool) void {
            if (c.lastError().len != 0) return;
            _ = c.execute("INSERT INTO gone VALUES (1)", &.{}) catch {};
            ok.* = std.mem.eql(u8, c.lastError(), "no such table: gone");
        }
    };
    var ok = false;
    (try std.Thread.spawn(.{}, Other.f, .{ &conn, &ok })).join();
    try T.expect(ok);
    try T.expectEqualStrings("no such column: nope", conn.lastError());
    // The next connection, at the same address, didn't fail
    conn.deinit();
    conn = try Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    try T.expectEqualStrings("", conn.lastError());
    try conn.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT UNIQUE NOT NULL)");

    // SQLite ends the transaction by itself, and its answer to ROLLBACK is "no transaction is active"
    try conn.begin(true);
    _ = try conn.execute("INSERT INTO notes (title) VALUES ('a')", &.{});
    try T.expectError(error.SqlStepFailed, conn.execute("INSERT OR ROLLBACK INTO notes (title) VALUES ('a')", &.{}));
    try T.expectError(error.SqlExecFailed, conn.rollback());
    try T.expectEqualStrings("UNIQUE constraint failed: notes.title", conn.lastError());
    try T.expectEqualStrings("UNIQUE constraint failed: notes.title", explain(error.SqlStepFailed));
    try T.expect(!conn.inTransaction());
    // (what failed before this transaction isn't its reason)
    try conn.begin(true);
    try conn.exec("ROLLBACK");
    try T.expectError(error.SqlExecFailed, conn.rollback());
    try T.expectEqualStrings("cannot rollback - no transaction is active", conn.lastError());
    try T.expectEqualStrings("Broken", explain(error.Broken));

    // The log keeps the start of a long statement
    const long = try T.allocator.alloc(u8, 50_000);
    defer T.allocator.free(long);
    @memset(long, ' ');
    @memcpy(long[0..8], "SELECT 1");
    try conn.exec(long);
    try T.expectEqual(@as(usize, max_logged), conn.query_log.items[conn.query_log.items.len - 1].sql.len);
}

test "a transaction that somebody left open can be undone by its thread, and by no other" {
    if (comptime !sqlite_enabled) return error.SkipZigTest;
    const T = std.testing;
    var conn = try Connection.openSqlite(std.heap.smp_allocator, ":memory:", false);
    defer conn.deinit();
    conn.tx_wait_ms = 5;
    try conn.exec("CREATE TABLE notes (title TEXT)");
    try T.expect(!conn.rollbackOpen());
    const Other = struct {
        fn f(c: *Connection, undid: *bool) void {
            undid.* = c.rollbackOpen();
        }
    };
    for (0..3) |how| {
        switch (how) {
            0 => try conn.begin(true),
            1 => {
                try conn.begin(false);
                try conn.begin(false);
            },
            else => try conn.exec("BEGIN"),
        }
        _ = try conn.execute("INSERT INTO notes VALUES ('x')", &.{});
        var undid = true;
        (try std.Thread.spawn(.{}, Other.f, .{ &conn, &undid })).join();
        try T.expect(!undid and conn.inTransaction());
        try T.expect(conn.rollbackOpen());
        try T.expect(!conn.inTransaction() and conn.tx_depth == 0 and conn.tx_marks.items.len == 0 and !conn.rollbackOpen());
        var left = try conn.query(T.allocator, "SELECT * FROM notes", &.{});
        defer left.deinit();
        try T.expectEqual(@as(usize, 0), left.rows.items.len);
    }
}
