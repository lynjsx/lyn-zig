//! Studio's look into a database: its tables with their columns, a page of a table's rows, and the SQL Runner. Unlike
//! `Connection.query` it knows blobs, stops after so many rows and so much time, and can run a statement that SQLite itself
//! promises only reads: while it is prepared, every step of it is asked about here (`sqlite3_set_authorizer`).
const std = @import("std");
const db = @import("db.zig");
const trace = @import("../core/trace.zig");

const Allocator = std.mem.Allocator;
const Connection = db.Connection;
const Value = std.json.Value;

const Db = opaque {};
const Stmt = opaque {};
const OK: c_int = 0;
const DENY: c_int = 1;
const INTERRUPT: c_int = 9;
const ROW: c_int = 100;
const DONE: c_int = 101;

const Authorizer = *const fn (ctx: ?*anyopaque, action: c_int, a: ?[*:0]const u8, b: ?[*:0]const u8, schema: ?[*:0]const u8, trigger: ?[*:0]const u8) callconv(.c) c_int;

extern "c" fn sqlite3_set_authorizer(db: *Db, f: ?Authorizer, ctx: ?*anyopaque) c_int;
extern "c" fn sqlite3_progress_handler(db: *Db, n: c_int, f: ?*const fn (?*anyopaque) callconv(.c) c_int, ctx: ?*anyopaque) void;
extern "c" fn sqlite3_prepare_v2(db: *Db, sql: [*]const u8, n: c_int, out: *?*Stmt, tail: ?*[*]const u8) c_int;
extern "c" fn sqlite3_stmt_readonly(s: *Stmt) c_int;
extern "c" fn sqlite3_finalize(s: *Stmt) c_int;
extern "c" fn sqlite3_step(s: *Stmt) c_int;

extern "c" fn sqlite3_column_count(s: *Stmt) c_int;
extern "c" fn sqlite3_column_name(s: *Stmt, i: c_int) ?[*:0]const u8;
extern "c" fn sqlite3_column_type(s: *Stmt, i: c_int) c_int;
extern "c" fn sqlite3_column_int64(s: *Stmt, i: c_int) i64;
extern "c" fn sqlite3_column_double(s: *Stmt, i: c_int) f64;
extern "c" fn sqlite3_column_text(s: *Stmt, i: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(s: *Stmt, i: c_int) c_int;
extern "c" fn sqlite3_total_changes(db: *Db) c_int;
extern "c" fn sqlite3_errmsg(db: *Db) [*:0]const u8;
extern "c" fn sqlite3_errcode(db: *Db) c_int;
extern "c" fn sqlite3_exec(db: *Db, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, err: ?*?[*:0]u8) c_int;

pub const max_rows = 200;
/// A text of a row is cut there: the page shows rows, and is no way to load a file of 100 MB
pub const max_text = 100_000;
pub const time_limit_ms = 10_000;

pub const Options = struct {
    /// Only a single statement that reads
    read_only: bool = true,
    max_rows: usize = max_rows,
    limit_ms: u64 = time_limit_ms,
};

pub const Answer = struct {
    columns: []const []const u8 = &.{},
    /// Objects, a value for each column; null when no statement had columns
    rows: ?[]const Value = null,
    /// Rows that it had, counted no further than one after the last in `rows`
    more: bool = false,
    affected: i64 = 0,
    duration_us: u64 = 0,
};

/// What a statement failed with, for people. Of `Allocator`, like everything here (an arena).
pub const Outcome = union(enum) {
    ok: Answer,
    /// Not run at all: it isn't a read
    refused: []const u8,
    failed: []const u8,
    /// Not the statement's fault: the database can't be read, or is locked. (`db.explain` says it too.)
    broken: []const u8,
};

/// Pragmas that tell something, and those that need the name of a table or an index for it.
const pragmas = [_][]const u8{ "database_list", "collation_list", "compile_options", "function_list", "module_list", "pragma_list", "table_list", "user_version", "schema_version", "application_id", "page_count", "page_size", "freelist_count", "encoding", "journal_mode", "foreign_keys", "data_version", "auto_vacuum", "cache_size", "synchronous", "busy_timeout", "query_only" };
const pragmas_of_a_table = [_][]const u8{ "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check" };
/// Functions that a build of SQLite may have and that do more than compute
const functions = [_][]const u8{ "load_extension", "readfile", "writefile", "edit", "fts3_tokenizer", "fts5_source_id", "sqlite_rename_table", "system", "shell" };

fn among(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, name)) return true;
    return false;
}

const Judge = struct {
    a: Allocator,
    why: ?[]const u8 = null,

    fn no(self: *Judge, comptime fmt: []const u8, args: anytype) c_int {
        if (self.why == null) self.why = std.fmt.allocPrint(self.a, fmt, args) catch "it isn't a read";
        return DENY;
    }

    /// SQLite asks before each thing that a statement would do. What isn't known here is refused.
    fn ask(raw: ?*anyopaque, action: c_int, a: ?[*:0]const u8, b: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) c_int {
        const self: *Judge = @ptrCast(@alignCast(raw.?));
        const first = if (a) |p| std.mem.span(p) else "";
        const second = if (b) |p| std.mem.span(p) else "";
        switch (action) {
            20, 21, 33 => return OK, // a column, a SELECT, a recursive one
            31 => return if (among(&functions, second)) self.no("{s}() does more than read the database", .{second}) else OK,
            19 => {
                if (among(&pragmas_of_a_table, first)) return OK;
                if (!among(&pragmas, first)) return self.no("PRAGMA {s} is not one of those that only read", .{first});
                return if (b == null) OK else self.no("PRAGMA {s} would set a value", .{first});
            },
            else => return self.no("{s} is not for reading", .{switch (action) {
                18 => "INSERT",
                9 => "DELETE",
                23 => "UPDATE",
                22 => "a transaction",
                32 => "a savepoint",
                24, 25 => "ATTACH or DETACH",
                1...8, 29 => "CREATE",
                10...17, 30 => "DROP",
                26 => "ALTER",
                27 => "REINDEX",
                28 => "ANALYZE",
                else => "this statement",
            }}),
        }
    }
};

const Clock = struct {
    until: u64,

    fn over(raw: ?*anyopaque) callconv(.c) c_int {
        const self: *const Clock = @ptrCast(@alignCast(raw.?));
        return @intFromBool(trace.microseconds() > self.until);
    }
};

/// A value of a row, as JSON for the page. A whole number that JavaScript would round is a text, and a blob a text that
/// says so.
fn cell(a: Allocator, s: *Stmt, i: c_int) !Value {
    const len: usize = @intCast(sqlite3_column_bytes(s, i));
    return switch (sqlite3_column_type(s, i)) {
        1 => wholeNumber(a, sqlite3_column_int64(s, i)),
        2 => .{ .float = sqlite3_column_double(s, i) },
        3 => blk: {
            const text: []const u8 = if (sqlite3_column_text(s, i)) |p| p[0..len] else "";
            if (len <= max_text) break :blk .{ .string = try a.dupe(u8, text) };
            break :blk .{ .string = try std.fmt.allocPrint(a, "{s}\u{2026} ({d} bytes)", .{ text[0..max_text], len }) };
        },
        4 => .{ .string = try std.fmt.allocPrint(a, "(binary, {d} bytes)", .{len}) },
        else => .null,
    };
}

/// JavaScript has no whole number past 2^53: it goes to the page as a text.
pub fn wholeNumber(a: Allocator, n: i64) !Value {
    return if (@abs(n) > (1 << 53) - 1) .{ .string = try std.fmt.allocPrint(a, "{d}", .{n}) } else .{ .integer = n };
}

/// The same for every number in a value.
pub fn exact(a: Allocator, v: Value) error{OutOfMemory}!Value {
    switch (v) {
        .integer => |n| return wholeNumber(a, n),
        .number_string => |n| return .{ .string = n },
        .array => |l| for (l.items) |*x| {
            x.* = try exact(a, x.*);
        },
        .object => |o| for (o.values()) |*x| {
            x.* = try exact(a, x.*);
        },
        else => {},
    }
    return v;
}

/// `"name"`, whatever is in it.
pub fn quoted(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "\"{s}\"", .{try std.mem.replaceOwned(u8, a, name, "\"", "\"\"")});
}

/// Runs what somebody typed into the SQL Runner. Everything in the answer is of `a`.
pub fn run(a: Allocator, conn: *Connection, sql: []const u8, opts: Options) !Outcome {
    if (comptime !db.sqlite_enabled) return .{ .failed = "this app was built without SQLite" };
    if (std.mem.indexOfScalar(u8, sql, 0) != null) return .{ .refused = "it contains a NUL byte" };
    try conn.acquire();
    defer conn.release();
    const h: *Db = @ptrCast(conn.handle orelse return .{ .failed = "the database is closed" });
    const outside = !conn.inTransactionLocked();

    var judge: Judge = .{ .a = a };
    if (opts.read_only) _ = sqlite3_set_authorizer(h, Judge.ask, &judge);
    defer if (opts.read_only) {
        _ = sqlite3_set_authorizer(h, null, null);
    };
    const start = trace.microseconds();
    var clock: Clock = .{ .until = start + opts.limit_ms * 1000 };
    sqlite3_progress_handler(h, 10_000, Clock.over, &clock);
    defer sqlite3_progress_handler(h, 0, null, null);

    if (!opts.read_only) conn.noteAccess(sql);
    const before = sqlite3_total_changes(h);
    var out: Answer = .{};
    var rest = sql;
    var statements: usize = 0;
    while (true) {
        var stmt: ?*Stmt = null;
        var tail: [*]const u8 = rest.ptr;
        const rc = sqlite3_prepare_v2(h, rest.ptr, @intCast(rest.len), &stmt, &tail);
        defer if (stmt) |s| {
            _ = sqlite3_finalize(s);
        };
        if (rc != OK) {
            if (judge.why) |why| return .{ .refused = why };
            return stopped(a, conn, h, outside);
        }
        const s = stmt orelse break; // only spaces and comments are left
        rest = rest[@intFromPtr(tail) - @intFromPtr(rest.ptr) ..];
        statements += 1;
        if (opts.read_only) {
            if (sqlite3_stmt_readonly(s) == 0 or sqlite3_column_count(s) == 0) return .{ .refused = "it isn't one that reads" };
            if (!onlySpace(h, rest)) return .{ .refused = "only one statement can run at a time" };
        }
        const columns: usize = @intCast(sqlite3_column_count(s));
        var rows: std.ArrayList(Value) = .empty;
        const heads = try a.alloc([]const u8, columns);
        for (heads, 0..) |*n, i| n.* = try nameOf(a, heads[0..i], if (sqlite3_column_name(s, @intCast(i))) |p| std.mem.span(p) else "?");
        while (true) {
            const step = sqlite3_step(s);
            if (step == DONE) break;
            if (step == INTERRUPT) {
                undo(h, outside);
                return .{ .failed = try std.fmt.allocPrint(a, "stopped after {d} seconds", .{opts.limit_ms / 1000}) };
            }
            if (step != ROW) return stopped(a, conn, h, outside);
            if (rows.items.len >= opts.max_rows) {
                out.more = true;
                break;
            }
            var row: std.json.ObjectMap = .empty;
            for (heads, 0..) |n, i| try row.put(a, n, try cell(a, s, @intCast(i)));
            try rows.append(a, .{ .object = row });
        }
        if (columns > 0) {
            out.columns = heads;
            out.rows = rows.items;
        } else {
            out.columns = &.{};
            out.rows = null;
        }
    }
    if (statements == 0) return .{ .refused = "there is no statement in it" };
    // A BEGIN without its COMMIT would keep everybody else out, and take what comes later with it
    if (outside and conn.inTransactionLocked()) {
        undo(h, outside);
        return .{ .failed = "it began a transaction and didn't end it: everything since BEGIN was undone. Add COMMIT" };
    }
    out.affected = sqlite3_total_changes(h) - before;
    out.duration_us = trace.microseconds() -| start;
    if (trace.current) |t| t.addQuery(.{ .sql = try a.dupe(u8, sql), .duration_us = out.duration_us, .rows = if (out.rows) |x| @intCast(x.len) else out.affected, .at = trace.now() });
    return .{ .ok = out };
}

fn stopped(a: Allocator, conn: *const Connection, h: *Db, outside: bool) !Outcome {
    const why = try a.dupe(u8, std.mem.span(sqlite3_errmsg(h)));
    const code = sqlite3_errcode(h);
    undo(h, outside);
    conn.noteFailure(code, why);
    return if (db.isAboutDatabase(code)) .{ .broken = why } else .{ .failed = why };
}

/// Ends a transaction that a script began and left open.
fn undo(h: *Db, outside: bool) void {
    if (!outside) return;
    _ = sqlite3_set_authorizer(h, null, null);
    _ = sqlite3_exec(h, "ROLLBACK", null, null, null);
}

fn onlySpace(h: *Db, rest: []const u8) bool {
    if (std.mem.trim(u8, rest, " \t\r\n;").len == 0) return true;
    // (a comment, maybe: SQLite knows)
    var s: ?*Stmt = null;
    var left = rest;
    while (left.len > 0) {
        var tail: [*]const u8 = left.ptr;
        const rc = sqlite3_prepare_v2(h, left.ptr, @intCast(left.len), &s, &tail);
        if (s) |x| _ = sqlite3_finalize(x);
        if (rc != OK or s != null) return false;
        const read = @intFromPtr(tail) - @intFromPtr(left.ptr);
        if (read == 0) return true;
        left = left[read..];
    }
    return true;
}

/// `SELECT 1 AS a, 2 AS a`: both are shown, the second as "a (2)".
fn nameOf(a: Allocator, before: []const []const u8, name: []const u8) ![]const u8 {
    var out: []const u8 = try a.dupe(u8, name);
    var n: usize = 2;
    again: while (true) {
        for (before) |b| if (std.mem.eql(u8, b, out)) {
            out = try std.fmt.allocPrint(a, "{s} ({d})", .{ name, n });
            n += 1;
            continue :again;
        };
        return out;
    }
}

pub const Column = struct { name: []const u8, type: []const u8, nullable: bool, default: ?[]const u8, pk: bool };

pub const Table = struct {
    name: []const u8,
    rows: ?i64 = null,
    @"error": ?[]const u8 = null,
    /// It is the database that can't be read, and `error` says why (as `db.explain(error.SqlStepFailed)` does)
    broken: bool = false,
    columns: []const Column = &.{},
    /// Rows can be found by `rowid` (not in a view or a table WITHOUT ROWID)
    has_rowid: bool = true,

    pub fn has(self: *const Table, column: []const u8) bool {
        return self.columnNamed(column) != null;
    }

    pub fn columnNamed(self: *const Table, column: []const u8) ?Column {
        for (self.columns) |c| if (std.ascii.eqlIgnoreCase(c.name, column)) return c;
        return null;
    }
};

/// The names of the tables and views, without SQLite's own.
pub fn names(a: Allocator, conn: *Connection) ![]const []const u8 {
    if (comptime !db.sqlite_enabled) return &.{};
    const res = try conn.query(a, "SELECT name FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name", &.{});
    var out: std.ArrayList([]const u8) = .empty;
    for (res.rows.items) |*r| if (r.getText("name")) |n| try out.append(a, n);
    return out.items;
}

/// The columns of a table and how many rows it has. One that can't be read says why, and the others are still there.
pub fn table(a: Allocator, conn: *Connection, name: []const u8) !Table {
    var out: Table = .{ .name = name };
    const q = try quoted(a, name);
    var answers: [2]Answer = undefined;
    inline for (.{ "PRAGMA table_xinfo({s})", "SELECT count(*) AS n FROM {s}" }, &answers) |sql, *into| {
        const outcome = try run(a, conn, try std.fmt.allocPrint(a, sql, .{q}), .{ .max_rows = 2000 });
        switch (outcome) {
            .ok => |x| into.* = x,
            .refused, .failed, .broken => |why| {
                out.@"error" = why;
                out.broken = outcome == .broken;
                return out;
            },
        }
    }
    const info, const count = answers;
    out.rows = if (count.rows.?[0].object.get("n")) |n| (if (n == .integer) n.integer else 0) else 0;
    var columns: std.ArrayList(Column) = .empty;
    for (info.rows.?) |r| {
        // (1: a hidden column of a virtual table)
        if (r.object.get("hidden")) |x| if (x == .integer and x.integer == 1) continue;
        const kind = textIn(r, "type");
        try columns.append(a, .{
            .name = textIn(r, "name"),
            .type = if (kind.len == 0) "ANY" else kind,
            .nullable = numberIn(r, "notnull") == 0 and numberIn(r, "pk") == 0,
            .default = if (r.object.get("dflt_value")) |d| (if (d == .string) d.string else null) else null,
            .pk = numberIn(r, "pk") > 0,
        });
    }
    out.columns = columns.items;
    out.has_rowid = switch (try run(a, conn, try std.fmt.allocPrint(a, "SELECT rowid FROM {s} LIMIT 0", .{q}), .{})) {
        .ok => true,
        .refused, .failed, .broken => false,
    };
    return out;
}

fn textIn(row: Value, key: []const u8) []const u8 {
    const v = row.object.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn numberIn(row: Value, key: []const u8) i64 {
    const v = row.object.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

/// Rows `offset`... of a table, in the order of its key.
pub fn page(a: Allocator, conn: *Connection, t: *const Table, offset: usize, limit: usize) !Outcome {
    var order: std.ArrayList(u8) = .empty;
    for (t.columns) |c| if (c.pk) try order.print(a, "{s}{s}", .{ if (order.items.len > 0) ", " else " ORDER BY ", try quoted(a, c.name) });
    if (order.items.len == 0 and t.has_rowid and !t.has("rowid")) try order.appendSlice(a, " ORDER BY rowid");
    const sql = try std.fmt.allocPrint(a, "SELECT * FROM {s}{s} LIMIT {d} OFFSET {d}", .{ try quoted(a, t.name), order.items, limit, offset });
    return run(a, conn, sql, .{ .max_rows = limit });
}

const T = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    conn: Connection,

    fn init() !Fixture {
        if (!db.sqlite_enabled) return error.SkipZigTest;
        var conn = try Connection.openSqlite(T.allocator, ":memory:", false);
        errdefer conn.deinit();
        try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, note TEXT DEFAULT 'x', photo BLOB); INSERT INTO users (name, photo) VALUES ('Ann', x'00ff'), ('Bo', NULL);");
        return .{ .arena = .init(T.allocator), .conn = conn };
    }

    fn deinit(self: *Fixture) void {
        self.conn.deinit();
        self.arena.deinit();
    }

    fn count(self: *Fixture) !i64 {
        var r = try self.conn.query(T.allocator, "SELECT count(*) AS n FROM users", &.{});
        defer r.deinit();
        return r.rows.items[0].getInt("n").?;
    }
};

test "the SQL Runner lets reads through" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for ([_][]const u8{
        "SELECT * FROM users",
        "select name from users where note = 'please; DROP TABLE users' ;",
        "WITH a AS (SELECT 1) SELECT * FROM a -- the end",
        "VALUES (1), (2)",
        "EXPLAIN QUERY PLAN SELECT 1",
        "SELECT /* a note */ 1;;  /* and another */ -- one more",
        "SELECT replace(name, 'a', 'b'), count(*) FROM users GROUP BY 1",
        "PRAGMA table_info(users)",
        "PRAGMA main.user_version",
        "SELECT 'it''s'",
        "SELECT name FROM pragma_table_info('users')",
    }) |sql| {
        const got = try run(a, &f.conn, sql, .{});
        errdefer std.debug.print("{s}: {any}\n", .{ sql, got });
        try T.expect(got == .ok and got.ok.rows != null);
    }
}

test "and refuses everything that isn't one, without running it (corrections 10, 23)" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for ([_][2][]const u8{
        .{ "DELETE FROM users", "DELETE is not for reading" },
        .{ "", "no statement" },
        .{ " -- nothing\n", "no statement" },
        .{ "SELECT 1; DELETE FROM users", "one statement" },
        .{ "SELECT 1; nonsense", "one statement" },
        .{ "WITH a AS (SELECT 1) DELETE FROM users", "DELETE is not for reading" },
        .{ "EXPLAIN INSERT INTO users (name) VALUES (1)", "INSERT is not for reading" },
        .{ "UPDATE users SET name = 'x'", "UPDATE is not" },
        .{ "INSERT INTO users (name) SELECT name FROM users", "INSERT is not" },
        .{ "CREATE TABLE t (a)", "is not for reading" },
        .{ "DROP TABLE users", "is not for reading" },
        .{ "ALTER TABLE users RENAME TO people", "is not for reading" },
        .{ "PRAGMA user_version = 3", "would set a value" },
        .{ "PRAGMA user_version(3)", "would set a value" },
        .{ "PRAGMA query_only(1)", "would set a value" },
        .{ "PRAGMA writable_schema", "is not one of those that only read" },
        .{ "PRAGMA wal_checkpoint", "is not one of those that only read" },
        .{ "ATTACH 'x' AS y", "ATTACH" },
        .{ "BEGIN", "a transaction is not" },
        .{ "SAVEPOINT a", "a savepoint is not" },
        .{ "VACUUM", "" },
        .{ "REINDEX", "" },
        .{ "SELECT 1\x00; DROP TABLE users", "NUL" },
    }) |c| {
        const got = try run(a, &f.conn, c[0], .{});
        errdefer std.debug.print("{s}: {any}\n", .{ c[0], got });
        try T.expect(got == .refused);
        try T.expect(std.mem.indexOf(u8, got.refused, c[1]) != null);
    }
    try T.expectEqual(@as(i64, 2), try f.count());
    // The app's own writes work as before
    _ = try f.conn.execute("INSERT INTO users (name) VALUES ('Cy')", &.{});
    try T.expectEqual(@as(i64, 3), try f.count());
    // (a mistake is the database's own message, not a refusal)
    const wrong = try run(a, &f.conn, "SELECT nope FROM users", .{});
    try T.expect(std.mem.indexOf(u8, wrong.failed, "nope") != null);
}

test "a script with writes runs to its end, and leaves no transaction behind" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const w: Options = .{ .read_only = false };
    const three = try run(a, &f.conn, "INSERT INTO users (name) VALUES ('Cy'); INSERT INTO users (name) VALUES ('Di'), ('Ed'); -- done", w);
    try T.expectEqual(@as(i64, 3), three.ok.affected);
    try T.expect(three.ok.rows == null);
    const back = try run(a, &f.conn, "DELETE FROM users WHERE name = 'Ed' RETURNING name; SELECT count(*) AS n FROM users", w);
    try T.expectEqual(@as(i64, 4), back.ok.rows.?[0].object.get("n").?.integer);

    const open = try run(a, &f.conn, "BEGIN; DELETE FROM users", w);
    try T.expect(std.mem.indexOf(u8, open.failed, "COMMIT") != null);
    try T.expectEqual(@as(i64, 4), try f.count());
    // The one that fails in the middle takes only what is in the transaction with it
    const broken = try run(a, &f.conn, "BEGIN; DELETE FROM users; SELECT nope FROM users; COMMIT", w);
    try T.expect(broken == .failed);
    try T.expectEqual(@as(i64, 4), try f.count());
    try T.expect(!f.conn.inTransaction());
    try T.expect((try run(a, &f.conn, "BEGIN; DELETE FROM users WHERE name = 'Di'; COMMIT", w)) == .ok);
    try T.expectEqual(@as(i64, 3), try f.count());

    // A role that somebody takes away here counts at the next check, so the connection says that it may have changed
    const before = (try f.conn.accessVersion(true)).?;
    try T.expect((try run(a, &f.conn, "CREATE TABLE lyn_user_roles (user_id TEXT); DELETE FROM lyn_user_roles", w)) == .ok);
    try T.expect((try f.conn.accessVersion(true)).?.access != before.access);
}

test "values the page can show: blobs, big numbers, long texts, columns of one name" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const got = (try run(a, &f.conn, "SELECT photo, 9007199254740992 AS big, 9007199254740991 AS fits, 1.5 AS n, NULL AS no, 1 AS a, 2 AS a, 3 AS a, replace(hex(zeroblob(60000)), '0', 'ab') AS long FROM users LIMIT 1", .{})).ok;
    const row = got.rows.?[0].object;
    try T.expectEqualStrings("(binary, 2 bytes)", row.get("photo").?.string);
    try T.expectEqualStrings("9007199254740992", row.get("big").?.string);
    try T.expectEqual(@as(i64, 9007199254740991), row.get("fits").?.integer);
    try T.expect(row.get("no").? == .null and row.get("n").?.float == 1.5);
    try T.expect(row.get("a").?.integer == 1 and row.get("a (2)").?.integer == 2 and row.get("a (3)").?.integer == 3);
    try T.expect(std.mem.endsWith(u8, row.get("long").?.string, "(240000 bytes)"));
    const many = (try run(a, &f.conn, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n", .{})).ok;
    try T.expect(many.rows.?.len == max_rows and many.more);
    const endless = try run(a, &f.conn, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n", .{ .limit_ms = 30 });
    try T.expect(std.mem.indexOf(u8, endless.failed, "stopped after") != null);
}

test "tables of any name, without a key, without rows, and one that can't be read (correction 6)" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.conn.exec("CREATE TABLE \"order-items\" (a, b TEXT); CREATE TABLE \"select\" (\"from\" TEXT PRIMARY KEY, n INT) WITHOUT ROWID; CREATE TABLE \"say \"\"hi\"\"\" (x); CREATE TABLE \"\u{1fad6} t\u{e9}a\" (x); INSERT INTO \"order-items\" VALUES (2, 'b'), (1, 'a'); INSERT INTO \"select\" VALUES ('z', 1), ('a', 2); CREATE TABLE gone (x); CREATE VIEW broken AS SELECT x FROM gone; DROP TABLE gone;");
    const all = try names(a, &f.conn);
    try T.expectEqual(@as(usize, 6), all.len);
    for (all) |n| {
        const t = try table(a, &f.conn, n);
        if (std.mem.eql(u8, n, "broken")) {
            try T.expect(t.rows == null and std.mem.indexOf(u8, t.@"error".?, "gone") != null);
            continue;
        }
        try T.expect(t.rows != null and t.columns.len > 0 and t.@"error" == null);
        const rows = (try page(a, &f.conn, &t, 0, 25)).ok.rows.?;
        try T.expectEqual(@as(usize, @intCast(t.rows.?)), rows.len);
        if (std.mem.eql(u8, n, "select")) {
            try T.expect(!t.has_rowid and t.columns[0].pk and !t.columns[0].nullable and !t.columns[1].pk);
            try T.expectEqualStrings("a", rows[0].object.get("from").?.string);
        }
        if (std.mem.eql(u8, n, "order-items")) {
            try T.expectEqualStrings("ANY", t.columns[0].type);
            try T.expectEqual(@as(i64, 2), rows[0].object.get("a").?.integer);
        }
    }
    const users = try table(a, &f.conn, "users");
    try T.expectEqualStrings("'x'", users.columnNamed("NOTE").?.default.?);
    try T.expect(users.columns[0].pk and !users.columns[1].nullable and users.columns[2].nullable);
    const second = (try page(a, &f.conn, &users, 1, 1)).ok;
    try T.expectEqualStrings("Bo", second.rows.?[0].object.get("name").?.string);
    // A virtual table has columns that `SELECT *` leaves out (where SQLite was built with this one)
    f.conn.exec("CREATE VIRTUAL TABLE found USING fts5(title, body)") catch return;
    const found = try table(a, &f.conn, "found");
    try T.expectEqual(2, found.columns.len);
    try T.expectEqualStrings("body", found.columns[1].name);
}
