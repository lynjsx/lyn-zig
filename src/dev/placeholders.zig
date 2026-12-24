//! Tells which columns the placeholders of a statement belong to: those a value is stored in or compared with. The
//! profiler hides the values of sensitive ones. It reads the statement's words, not its grammar: a value belongs to every
//! column of its expression, on both sides of the `=` (`COALESCE(token, '') = ?`), and to all those of a comparison of
//! several (`(token, id) = (?, ?)`). Where it can't tell, it says so (`unknown`), and the value is treated as one that
//! could be a secret.
//!
//! Texts, names in quotes and placeholders are read as SQLite reads them: `?`, `?2`, `:name`, `@name` and `$name` all have a
//! number, and it is by number that values are given.
const std = @import("std");
const redact = @import("redact.zig");

const Allocator = std.mem.Allocator;

/// Stands for a column whose name the statement doesn't tell, as in `INSERT INTO users VALUES (?, ?)`.
pub const unknown = "?";

/// Longer statements aren't read: a request must not wait for its profile.
const longest = 200_000;
/// Nor are those with more brackets in one another.
const deepest = 500;
/// A longer text isn't looked at for the name of a secret.
const longest_name = 200;
/// An expression with more columns than this has `unknown` for the rest.
const most = 50;

pub const Placeholder = struct {
    /// Without its sign, null for one that is only a `?`
    name: ?[]const u8 = null,
    columns: []const []const u8,
};

/// The placeholders of `sql`, the one with number 1 first. `values`: how many values it is given, if that is known: a
/// statement that has another number of placeholders was misread, or is wrong, and then nothing is said about any of them.
/// (`a` is an arena.)
pub fn columns(a: Allocator, sql: []const u8, values: ?usize) Allocator.Error![]const Placeholder {
    return read(a, sql, values) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unreadable => {
            const all = try a.alloc(Placeholder, values orelse 0);
            @memset(all, .{ .columns = &.{unknown} });
            return all;
        },
    };
}

const Error = Allocator.Error || error{Unreadable};

fn read(a: Allocator, sql: []const u8, values: ?usize) Error![]const Placeholder {
    if (sql.len > longest) return error.Unreadable;
    // (what comes after a NUL isn't there for SQLite either)
    var r: Reader = .{ .a = a, .tokens = try tokensOf(a, sql[0 .. std.mem.indexOfScalar(u8, sql, 0) orelse sql.len]) };
    try r.readAll();
    if (r.highest > longest or (values orelse r.highest) != r.highest) return error.Unreadable;
    return r.result();
}

const Token = struct {
    is: enum { text, quoted, word, placeholder, number, sign },
    /// What it says: a name without its quotes
    text: []const u8,
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

fn tokensOf(a: Allocator, sql: []const u8) Error![]const Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < sql.len) {
        const from = i;
        const next: u8 = if (i + 1 < sql.len) sql[i + 1] else 0;
        switch (sql[i]) {
            ' ', '\t', '\n', '\r', 0x0b, 0x0c => i += 1,
            '\'', '"', '`', '[' => |quote| {
                i = try endOfQuoted(sql, i);
                try out.append(a, if (quote == '\'')
                    .{ .is = .text, .text = sql[from..i] }
                else
                    .{ .is = .quoted, .text = try unquoted(a, sql[from..i]) });
            },
            '?' => {
                i += 1;
                while (i < sql.len and std.ascii.isDigit(sql[i])) i += 1;
                try out.append(a, .{ .is = .placeholder, .text = sql[from..i] });
            },
            ':', '@', '$', '#' => {
                i = endOfVariable(sql, i);
                try out.append(a, .{ .is = if (i > from + 1) .placeholder else .sign, .text = sql[from..i] });
            },
            '0'...'9' => {
                while (i < sql.len and (isWord(sql[i]) or sql[i] == '.')) i += 1;
                try out.append(a, .{ .is = .number, .text = sql[from..i] });
            },
            'a'...'z', 'A'...'Z', '_', 0x80...0xff => |c| {
                if ((c == 'x' or c == 'X') and next == '\'') { // (bytes: x'0aff')
                    i = try endOfQuoted(sql, i + 1);
                    try out.append(a, .{ .is = .text, .text = sql[from..i] });
                    continue;
                }
                while (i < sql.len and isWord(sql[i])) i += 1;
                try out.append(a, .{ .is = .word, .text = sql[from..i] });
            },
            else => |c| {
                if (c == '-' and next == '-') {
                    i = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse sql.len;
                } else if (c == '/' and next == '*') {
                    i = if (std.mem.indexOfPos(u8, sql, i + 2, "*/")) |end| end + 2 else sql.len;
                } else {
                    i += 1;
                    try out.append(a, .{ .is = .sign, .text = sql[from..i] });
                }
            },
        }
    }
    return out.items;
}

/// What comes after the text or name in quotes that begins at `from`. One without an end began somewhere else than it
/// looks.
fn endOfQuoted(sql: []const u8, from: usize) Error!usize {
    const close: u8 = if (sql[from] == '[') ']' else sql[from];
    var i = from + 1;
    while (std.mem.indexOfScalarPos(u8, sql, i, close)) |end| {
        if (close == ']' or end + 1 == sql.len or sql[end + 1] != close) return end + 1;
        i = end + 2;
    }
    return error.Unreadable;
}

fn unquoted(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const inside = name[1 .. name.len - 1];
    if (name[0] == '[' or std.mem.indexOfScalar(u8, inside, name[0]) == null) return inside;
    return std.mem.replaceOwned(u8, a, inside, &.{ name[0], name[0] }, name[0..1]);
}

/// What comes after the `:name`, `@name` or `$name` that begins at `from`. (`$` names may go on as Tcl's do: `$a::b(c)`.)
fn endOfVariable(sql: []const u8, from: usize) usize {
    var i = from + 1;
    while (i < sql.len) {
        if (isWord(sql[i])) {
            i += 1;
        } else if (sql[i] == ':' and i + 1 < sql.len and sql[i + 1] == ':') {
            i += 2;
        } else if (sql[i] == '(' and i > from + 1) {
            const end = std.mem.indexOfAnyPos(u8, sql, i, ") \t\r\n") orelse return i;
            return if (sql[end] == ')') end + 1 else i;
        } else break;
    }
    return i;
}

/// The words that mean something here.
const Word = enum {
    AND,
    OR,
    WHERE,
    ON,
    HAVING,
    SELECT,
    LIMIT,
    OFFSET,
    FETCH,
    ORDER,
    GROUP,
    PARTITION,
    RETURNING,
    UNION,
    INTERSECT,
    EXCEPT,
    MINUS,
    UPDATE,
    DELETE,
    VALUES,
    WHEN,
    THEN,
    ELSE,
    SET,
    WINDOW,
    FROM,
    JOIN,
    USING,
    WITH,
    LIKE,
    ILIKE,
    IN,
    BETWEEN,
    IS,
    REGEXP,
    RLIKE,
    GLOB,
    MATCH,
    SIMILAR,
    NOT,
    NULL,
    ALL,
    ANY,
    SOME,
    DISTINCT,
    AS,
    TO,
    BINARY,
    TRUE,
    FALSE,
    DEFAULT,
    ESCAPE,
    COLLATE,
    BY,
    FOR,
    ASC,
    DESC,
    ARRAY,
    ROW,
    RECURSIVE,
    END,
    // Those that stand for something else than a column only here and there
    INSERT,
    REPLACE,
    CASE,
    TABLE,

    fn of(text: []const u8) ?Word {
        var buf: [12]u8 = undefined;
        return if (text.len <= buf.len) std.meta.stringToEnum(Word, std.ascii.upperString(&buf, text)) else null;
    }

    /// What it does to the expression before it. Null: it is a name like any other.
    fn does(w: Word) ?Does {
        return switch (w) {
            .AND, .OR, .WHERE, .ON, .HAVING, .SELECT, .LIMIT, .OFFSET, .FETCH, .ORDER, .GROUP, .PARTITION, .RETURNING, .UNION, .INTERSECT, .EXCEPT, .MINUS, .UPDATE, .DELETE, .VALUES, .WHEN, .THEN, .ELSE => .ends,
            .SET, .WINDOW => .ends_in_query,
            .FROM, .JOIN, .USING, .WITH => .names_tables,
            .INSERT, .REPLACE, .CASE, .TABLE => null,
            else => .nothing,
        };
    }
};

const Does = enum {
    nothing,
    /// Another expression begins
    ends,
    /// The same, but only as a part of a query: not in `EXTRACT(YEAR FROM token)`
    ends_in_query,
    /// The same, and what follows is where the rows come from
    names_tables,
};

/// The words between INSERT and the table.
const before_table = [_][]const u8{ "OR", "REPLACE", "IGNORE", "ROLLBACK", "ABORT", "FAIL", "LOW_PRIORITY", "HIGH_PRIORITY", "DELAYED", "INTO" };

/// Columns, and which bracket in the expression each is from: 0 for none (it is the expression's own), `several`.
const Names = std.StringArrayHashMapUnmanaged(i32);
const several = -1;

/// Of a row's values: null where a column has no name.
const Row = []const ?[]const u8;

/// What the values of a row are stored in.
const List = union(enum) {
    none,
    columns: Row,
    /// Names that come after the rows: a place in `later`
    later: u32,
};

/// An expression that is read now.
const Now = struct {
    names: Names = .empty,
    /// The placeholders in it
    places: std.ArrayList(u32) = .empty,
    /// Its number, if it has one already
    at: ?u32 = null,

    fn isEmpty(n: *const Now) bool {
        return n.names.count() == 0 and n.places.items.len == 0;
    }
};

/// One that is over, and holds a placeholder or a bracket.
const Expression = struct {
    names: Names = .empty,
    /// The expression that its bracket is a part of, and that bracket's number
    in: ?u32 = null,
    bracket: i32 = 0,
    /// What it takes over from there: all columns, or only those from other brackets
    sees_all: bool = true,
};

const Bracket = struct {
    is: enum { statement, bracket, case, values },
    number: i32,
    /// The expression that it is a part of
    in: ?u32 = null,
    /// When it is one of a query's tables: the word before them
    source: ?Word = null,
    /// A query, whose commas end an expression
    query: bool,
    /// The columns whose values it stands for
    given: Names = .empty,
    /// The columns that the SELECT in it is stored in
    into: ?Row = null,
    /// Those of a row's values, and which comes now
    list: List = .none,
    item: usize = 0,
    /// The expression that the WHENs of `CASE a WHEN ...` are compared with
    kept: union(enum) { none, empty, now: Now } = .none,
    now: Now = .{},
    /// The next AND is BETWEEN's
    between: bool = false,
    /// The columns of the expression are among `given`
    gives: bool,
    tables: ?Word = null,
    /// A SELECT can follow
    fresh: bool,
};

const Reader = struct {
    a: Allocator,
    tokens: []const Token,
    /// Of each placeholder, in their order: its number, and the expression that it is in
    numbers: std.ArrayList(u32) = .empty,
    places: std.ArrayList(u32) = .empty,
    named: std.StringHashMapUnmanaged(u32) = .empty,
    highest: u32 = 0,
    expressions: std.ArrayList(Expression) = .empty,
    /// Expressions that are alike are one: a statement may have thousands of placeholders
    alike: std.StringHashMapUnmanaged(u32) = .empty,
    /// The open brackets, the statement itself first
    open: std.ArrayList(Bracket) = .empty,
    brackets: i32 = 0,
    /// Something is where it can't be: a bracket or CASE that ends without a beginning or the other way round, or a query's
    /// word in a CASE
    broken: bool = false,
    /// The columns that are told after the rows: `(VALUES (?, ?)) AS source (id, token)`
    later: std.ArrayList(Row) = .empty,
    /// The columns that another name stands for: `SELECT token AS t`
    aliases: std.HashMapUnmanaged([]const u8, Names, AnyCase, 80) = .empty,

    fn readAll(self: *Reader) Error!void {
        try self.push(.statement, .none);
        var i: usize = 0;
        while (i < self.tokens.len) : (i += 1) i = try self.token(i);
        if (self.broken or self.open.items.len > 1) return error.Unreadable;
        try self.endOfExpression();
    }

    fn top(self: *Reader) *Bracket {
        return &self.open.items[self.open.items.len - 1];
    }

    /// Whether token `i` is this word or sign (not in quotes).
    fn is(self: *const Reader, i: usize, text: []const u8) bool {
        if (i >= self.tokens.len) return false;
        const t = self.tokens[i];
        return t.is != .quoted and t.is != .text and std.ascii.eqlIgnoreCase(t.text, text);
    }

    fn comesAfter(self: *const Reader, i: usize, text: []const u8) bool {
        return i > 0 and self.is(i - 1, text);
    }

    /// Reads token `i` and returns the last one that was read with it.
    fn token(self: *Reader, i: usize) Error!usize {
        const t = self.tokens[i];
        const now = self.top();
        switch (t.is) {
            .placeholder => {
                try now.now.places.append(self.a, @intCast(self.numbers.items.len));
                try self.numbers.append(self.a, try self.numberOf(t.text));
                try self.places.append(self.a, 0);
            },
            .word, .quoted => return self.word(i),
            // The key of a secret in JSON: data->>'token' = ?, json_set(data, '$.token', ?)
            .text => if (t.text.len <= longest_name and redact.isSecret(t.text)) try add(self.a, &now.now.names, t.text, 0),
            .number => {},
            .sign => switch (t.text[0]) {
                '(' => try self.push(.bracket, .none),
                ')' => {
                    self.broken = self.broken or self.open.items.len == 1;
                    try self.pop();
                },
                ',' => if (now.query) {
                    try self.endOfExpression();
                    now.item += 1;
                },
                ';' => {
                    self.broken = self.broken or self.open.items.len > 1;
                    try self.clause(null);
                    now.into = null;
                },
                '*' => for ([_][]const u8{ ".", ",", "SELECT", "DISTINCT", "ALL" }) |before| if (self.comesAfter(i, before)) {
                    try add(self.a, &now.now.names, unknown, 0); // (SELECT * FROM t) = ?
                    if (now.list != .none) now.list = .{ .columns = &.{} }; // SELECT u.*, ?: how many columns come before it isn't known
                    break;
                },
                else => {},
            },
        }
        return i;
    }

    /// SQLite's number of a placeholder: `?2` is the second, a `?` the one after the highest, a name the same everywhere.
    fn numberOf(self: *Reader, text: []const u8) Error!u32 {
        const number = blk: {
            if (text[0] != '?') {
                const e = try self.named.getOrPut(self.a, text);
                if (!e.found_existing) e.value_ptr.* = self.highest + 1;
                break :blk e.value_ptr.*;
            }
            if (text.len == 1) break :blk self.highest + 1;
            const n = std.fmt.parseInt(u32, text[1..], 10) catch return error.Unreadable;
            // (SQLite takes none so high)
            if (n == 0 or n > 1_000_000_000) return error.Unreadable;
            break :blk n;
        };
        self.highest = @max(self.highest, number);
        return number;
    }

    fn word(self: *Reader, i: usize) Error!usize {
        const t = self.tokens[i];
        const now = self.top();
        const w: Word = (if (t.is == .quoted) null else Word.of(t.text)) orelse {
            try self.name(i);
            return i;
        };
        switch (w) {
            .INSERT, .REPLACE => return self.insert(i),
            .VALUES => if (self.is(i + 1, "(") or self.is(i + 1, "ROW")) return self.values(i),
            .CASE => {
                try self.push(.case, .none);
                // CASE a WHEN ...: what a is compared with is one expression with it
                self.top().kept = if (self.is(i + 1, "WHEN")) .none else .empty;
                return i;
            },
            .END => if (now.is == .case) {
                try self.pop();
                return i;
            },
            else => {},
        }
        const does = w.does() orelse {
            try self.name(i);
            return i;
        };
        switch (w) {
            .BETWEEN => now.between = true,
            .AND => if (now.between) {
                now.between = false; // BETWEEN ? AND ?
            } else try self.endOfExpression(),
            .OR => try self.endOfExpression(),
            .WHEN, .THEN, .ELSE => if (now.is == .case) try self.when(w) else try self.clause(w),
            // (the start of a query, not `WITH TIES` and the like)
            .WITH => if (now.fresh or (now.query and now.now.isEmpty())) try self.clause(w),
            .FROM, .ON => if ((does == .ends or now.query) and !self.comesAfter(i, "DISTINCT")) try self.clause(w),
            else => if (does == .ends or (does != .nothing and now.query)) try self.clause(w),
        }
        return i;
    }

    /// A word that may be a column. (A name before a bracket is a function's, one before a dot a table's.)
    fn name(self: *Reader, i: usize) Error!void {
        const t = self.tokens[i];
        const now = self.top();
        if (self.is(i, "TABLE") and self.comesAfter(i, "(")) try add(self.a, &now.now.names, unknown, 0); // (TABLE t) = ?
        if (self.is(i + 1, "(")) {
            if (redact.isSecret(t.text)) try add(self.a, &now.now.names, t.text, 0); // set_password(?, ?)
            return;
        }
        if (self.is(i + 1, ".")) return;
        const renames = self.comesAfter(i, "AS") or (now.gives and i > 0 and self.endsValue(i - 1)); // (SELECT token t)
        if (now.query and now.tables == null and now.now.names.count() > 0 and renames) {
            const e = try self.aliases.getOrPut(self.a, t.text);
            if (!e.found_existing) e.value_ptr.* = .empty;
            for (now.now.names.keys()) |n| try add(self.a, e.value_ptr, n, 0);
        }
        try add(self.a, &now.now.names, t.text, 0);
        now.fresh = false;
    }

    /// Whether a value can end with token `i`, so that a name after it is another one for it.
    fn endsValue(self: *const Reader, i: usize) bool {
        const t = self.tokens[i];
        return switch (t.is) {
            .text, .quoted, .number, .placeholder => true,
            .sign => t.text[0] == ')',
            .word => if (Word.of(t.text)) |w| w == .END or w.does() == null else true,
        };
    }

    /// What begins with one of a query's words.
    fn clause(self: *Reader, w: ?Word) Error!void {
        try self.endOfExpression();
        const now = self.top();
        const begins = if (w) |x| x == .SELECT or x == .WITH or x == .UPDATE or x == .DELETE or x == .VALUES else false;
        self.broken = self.broken or now.is == .case;
        now.query = now.query or begins;
        now.gives = w == .SELECT or w == .VALUES or !now.query;
        now.list = if (w == .SELECT) (if (now.into) |columns_| .{ .columns = columns_ } else .none) else .none;
        now.item = 0;
        now.tables = if (w) |x| (if (x.does() == .names_tables) x else null) else null;
        now.fresh = if (w) |x| x == .UNION or x == .INTERSECT or x == .EXCEPT or x == .MINUS else false;
    }

    /// CASE [a] WHEN ... THEN ... ELSE ...: its value is one after THEN or ELSE, the others are only looked at.
    fn when(self: *Reader, w: Word) Error!void {
        const now = self.top();
        if (now.kept == .none) {
            try self.endOfExpression();
        } else if (w == .WHEN) {
            if (now.kept == .now) {
                try self.endOfExpression();
                now.now = now.kept.now;
                now.kept = .empty;
            }
        } else if (!now.gives) {
            now.kept = .{ .now = now.now };
            now.now = .{};
        } else try self.endOfExpression();
        now.gives = w != .WHEN;
    }

    fn push(self: *Reader, what: @FieldType(Bracket, "is"), list: List) Error!void {
        if (self.open.items.len > deepest) return error.Unreadable;
        self.brackets += 1;
        var b: Bracket = .{
            .is = what,
            .number = self.brackets,
            .query = what == .statement or list != .none,
            .list = list,
            .gives = what == .bracket,
            .fresh = what == .bracket,
        };
        if (self.open.items.len > 0) {
            const now = self.top();
            if (now.now.at == null) {
                now.now.at = @intCast(self.expressions.items.len);
                try self.expressions.append(self.a, .{});
            }
            b.in = now.now.at;
            b.source = now.tables orelse (if (now.query and list == .none) null else now.source);
            b.into = if (what == .bracket and now.fresh) now.into else null;
        }
        try self.open.append(self.a, b);
    }

    fn pop(self: *Reader) Error!void {
        if (self.open.items.len <= 1) return;
        try self.endOfExpression();
        const now = self.top();
        if (now.kept == .now) {
            now.now = now.kept.now;
            now.gives = false;
            try self.endOfExpression();
        }
        const closed = self.open.pop().?;
        const around = self.top();
        for (closed.given.keys()) |n| try add(self.a, &around.now.names, n, closed.number); // LOWER(token) = ?
        around.fresh = false;
    }

    fn endOfExpression(self: *Reader) Error!void {
        const now = self.top();
        if (now.gives) for (now.now.names.keys()) |n| try add(self.a, &now.given, n, 0);
        if (now.now.places.items.len > 0 or now.now.at != null) {
            // FROM unnest(?, ?) AS new (id, t)
            if (now.tables != null and now.now.at != null) try now.now.names.put(self.a, unknown, 0);
            // A value of a query that is one of the tables of another: where that puts it isn't followed. MERGE's USING calls
            // its values what the table does
            const of_table = now.source != null and now.query;
            const value = of_table and (now.list != .none or now.gives);
            var first: [2]?[]const u8 = .{ null, null };
            if (value and (now.source != .USING or (now.now.names.count() == 0 and now.list == .none))) first[1] = unknown;
            first[0] = switch (now.list) {
                .none => null,
                .columns => |row| if (now.item < row.len) row[now.item] orelse unknown else unknown,
                .later => |n| try std.fmt.allocPrint(self.a, "\x00{d} {d}", .{ n, now.item }),
            };
            const e: Expression = .{
                .in = if (of_table and !value) null else now.in,
                .bracket = if (now.given.count() == 0 and now.is != .case) 0 else now.number,
                .sees_all = !value,
            };
            const at = now.now.at orelse try self.theSame(e, first, now.now.names.keys());
            const known = &self.expressions.items[at];
            if (now.now.at != null or known.names.count() == 0) {
                known.* = e;
                for (first) |n| if (n) |x| try known.names.put(self.a, x, 0);
                for (now.now.names.keys(), now.now.names.values()) |n, from| {
                    const kept = try known.names.getOrPut(self.a, n);
                    if (!kept.found_existing) kept.value_ptr.* = from;
                }
            }
            for (now.now.places.items) |place| self.places.items[place] = at;
        }
        now.now = .{};
        now.between = false;
        now.fresh = false;
    }

    /// The number of the expression that is like this one, a new one's if there is none.
    fn theSame(self: *Reader, e: Expression, first: [2]?[]const u8, names: []const []const u8) Error!u32 {
        var key: std.ArrayList(u8) = .empty;
        try key.print(self.a, "{?d} {d} {}", .{ e.in, e.bracket, e.sees_all });
        for (first) |n| if (n) |x| {
            try key.append(self.a, 0);
            try key.appendSlice(self.a, x);
        };
        for (names) |n| {
            try key.append(self.a, 0);
            try key.appendSlice(self.a, n);
        }
        const known = try self.alike.getOrPut(self.a, key.items);
        if (known.found_existing) {
            key.deinit(self.a);
        } else {
            known.value_ptr.* = @intCast(self.expressions.items.len);
            try self.expressions.append(self.a, .{});
        }
        return known.value_ptr.*;
    }

    /// INSERT [OR ...|IGNORE] INTO table [AS alias] [(columns)], then VALUES (...), (...), or SELECT ..., or SET column = ...
    fn insert(self: *Reader, at: usize) Error!usize {
        var i = at + 1;
        if (self.is(i, "(")) {
            // Either MERGE's INSERT (columns) VALUES (...), or the function INSERT(...) or REPLACE(...)
            const list = try self.nameList(i) orelse return at;
            return if (self.is(list.after, "VALUES")) self.rows(list.after + 1, .{ .columns = list.names }) else at;
        }
        while (i < self.tokens.len and self.tokens[i].is == .word) : (i += 1) {
            for (before_table) |b| {
                if (std.ascii.eqlIgnoreCase(b, self.tokens[i].text)) break;
            } else break;
        }
        i += 1;
        while (self.is(i, ".")) i += 2; // schema.table
        if (self.is(i, "AS")) i += 2;
        var row: Row = &.{};
        if (try self.nameList(i)) |list| {
            row = list.names;
            i = list.after;
        }
        const now = self.top();
        now.query = true;
        now.source = null; // (WITH x AS (INSERT ...): the values are stored, whatever x is used for)
        now.in = null;
        // What may come first: OUTPUT (SQL Server), OVERRIDING ... VALUE (PostgreSQL)
        while (i < self.tokens.len and !self.is(i, "VALUES") and !self.is(i + 1, "(") and !self.is(i, "SELECT") and !self.is(i, "SET") and !self.is(i, "WITH") and !self.is(i, "(")) i += 1;
        if (self.is(i, "VALUES") or self.is(i, "VALUE")) return self.rows(i + 1, .{ .columns = row });
        try self.clause(null);
        now.fresh = true;
        now.into = row;
        return i - 1;
    }

    /// Rows of values from token `from` on. Returns the last token.
    fn rows(self: *Reader, from: usize, list: List) Error!usize {
        try self.clause(.VALUES);
        const depth = self.open.items.len;
        var i = from;
        while (true) {
            if (self.is(i, "ROW")) i += 1;
            if (!self.is(i, "(")) return i - 1;
            try self.push(.values, list);
            i += 1;
            while (i < self.tokens.len and !(self.is(i, ")") and self.open.items.len == depth + 1)) : (i += 1) i = try self.token(i);
            self.broken = self.broken or i >= self.tokens.len;
            try self.pop();
            if (!self.is(i + 1, ",")) return i;
            i += 2;
        }
    }

    /// VALUES that aren't an INSERT's: `(VALUES (?, ?)) AS source (id, token)`, and MySQL's VALUES(column).
    fn values(self: *Reader, i: usize) Error!usize {
        if (self.is(i + 3, ")") and self.tokens[i + 2].is != .placeholder) return i;
        if (self.top().into) |row| return self.rows(i + 1, .{ .columns = row });
        const number: u32 = @intCast(self.later.items.len);
        try self.later.append(self.a, &.{});
        const end = try self.rows(i + 1, .{ .later = number });
        if (self.is(end + 1, ")")) if (try self.nameList(end + @as(usize, if (self.is(end + 2, "AS")) 4 else 3))) |list| {
            self.later.items[number] = list.names;
            self.broken = self.broken or self.open.items.len == 1;
            try self.pop();
            return list.after - 1;
        };
        return end;
    }

    /// The names in the bracket at `from`, and what comes after it. Null when it isn't a list of names.
    fn nameList(self: *Reader, from: usize) Error!?struct { names: Row, after: usize } {
        if (!self.is(from, "(")) return null;
        var list: std.ArrayList(?[]const u8) = .empty;
        var named = false; // (this item)
        var i = from + 1;
        while (i < self.tokens.len and !self.is(i, ")")) : (i += 1) {
            const t = self.tokens[i];
            if ((t.is == .word or t.is == .quoted) and !named) {
                try list.append(self.a, t.text);
                named = true;
            } else if (self.is(i, ",")) {
                if (!named) try list.append(self.a, null);
                named = false;
            } else {
                list.deinit(self.a);
                return null;
            }
        }
        return .{ .names = list.items, .after = i + 1 };
    }

    /// The columns of each number. One can stand in several places: it has those of all.
    fn result(self: *Reader) Error![]const Placeholder {
        const told = try self.toldOfAll();
        const out = try self.a.alloc(Placeholder, self.highest);
        const seen = try self.a.alloc(?u32, self.highest); // the expression that its columns are of
        @memset(out, .{ .columns = &.{unknown} }); // (a number that doesn't stand anywhere)
        @memset(seen, null);
        var merged: std.AutoHashMapUnmanaged(u32, std.StringArrayHashMapUnmanaged(void)) = .empty;
        for (self.numbers.items, self.places.items) |number, at| {
            const n = number - 1;
            if (seen[n] == at) continue;
            if (seen[n] == null) {
                out[n].columns = told[at];
            } else {
                const all = try merged.getOrPut(self.a, n);
                if (!all.found_existing) {
                    all.value_ptr.* = .empty;
                    for (out[n].columns) |c| try all.value_ptr.put(self.a, c, {});
                }
                for (told[at]) |c| try all.value_ptr.put(self.a, c, {});
            }
            seen[n] = at;
        }
        var it = merged.iterator();
        while (it.next()) |e| out[e.key_ptr.*].columns = e.value_ptr.keys();
        var names = self.named.iterator();
        while (names.next()) |e| out[e.value_ptr.* - 1].name = e.key_ptr.*[1..];
        return out;
    }

    const Around = struct { in: u32, bracket: i32, sees_all: bool };

    /// The columns of each expression, with those that it takes over from the ones around it.
    fn toldOfAll(self: *Reader) Error![]const []const []const u8 {
        const all = self.expressions.items;
        const told = try self.a.alloc([]const []const u8, all.len);
        const around = try self.a.alloc(*const Names, all.len);
        var alike: std.AutoHashMapUnmanaged(Around, *const Names) = .empty;
        const none: Names = .empty;
        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (all, 0..) |*e, i| {
            around[i] = if (e.in) |in| blk: {
                // (what a bracket is in has a lower number, so it is known by now)
                const outer = &all[in].names;
                const from: i32 = for (outer.values()) |v| {
                    if (v == e.bracket) break v;
                } else 0;
                const known = try alike.getOrPut(self.a, .{ .in = in, .bracket = from, .sees_all = e.sees_all });
                if (!known.found_existing) known.value_ptr.* = try self.aroundOf(around[in], outer, from, e.sees_all);
                break :blk known.value_ptr.*;
            } else &none;
            names.clearRetainingCapacity();
            for ([_]*const Names{ around[i], &e.names }) |list| for (list.keys()) |n| try names.put(self.a, self.nameOf(n), {});
            if (self.aliases.count() > 0) try self.addAliases(&names);
            told[i] = try self.a.dupe([]const u8, names.keys());
        }
        return told;
    }

    /// The columns that an expression has from those around it: without what they have from its own bracket. In
    /// `(a = ? OR token = ?)` the first value isn't the token.
    fn aroundOf(self: *Reader, around: *const Names, outer: *const Names, bracket: i32, sees_all: bool) Error!*const Names {
        const out = try self.a.create(Names);
        out.* = try around.clone(self.a);
        for (outer.keys(), outer.values()) |n, from| {
            if ((bracket == 0 or from != bracket) and (sees_all or from != 0)) try add(self.a, out, n, 0);
        }
        return out;
    }

    /// The name itself, or the one that came after the rows in its place.
    fn nameOf(self: *const Reader, n: []const u8) []const u8 {
        if (n.len == 0 or n[0] != 0) return n;
        var parts = std.mem.splitScalar(u8, n[1..], ' ');
        const row = self.later.items[std.fmt.parseInt(usize, parts.first(), 10) catch unreachable];
        const item = std.fmt.parseInt(usize, parts.rest(), 10) catch unreachable;
        return if (item < row.len) row[item] orelse unknown else unknown;
    }

    /// With `SELECT LOWER(token) AS t`, t is the token. An alias can be one of another.
    fn addAliases(self: *Reader, names: *std.StringArrayHashMapUnmanaged(void)) Error!void {
        var i: usize = 0;
        while (i < names.count()) : (i += 1) {
            const of = self.aliases.getPtr(names.keys()[i]) orelse continue;
            for (of.keys()) |n| {
                if (names.count() >= most and !names.contains(n)) try names.put(self.a, unknown, {}) else try names.put(self.a, n, {});
            }
        }
    }
};

fn add(a: Allocator, names: *Names, name: []const u8, bracket: i32) Allocator.Error!void {
    const e = try names.getOrPut(a, if (names.count() >= most and !names.contains(name)) unknown else name);
    e.value_ptr.* = if (!e.found_existing or e.value_ptr.* == bracket) bracket else several;
}

/// Names of columns are the same in capital and small letters.
const AnyCase = struct {
    pub fn hash(_: AnyCase, s: []const u8) u64 {
        var h: std.hash.Wyhash = .init(0);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < s.len) : (i += buf.len) h.update(std.ascii.lowerString(&buf, s[i..@min(i + buf.len, s.len)]));
        return h.final();
    }

    pub fn eql(_: AnyCase, x: []const u8, y: []const u8) bool {
        return std.ascii.eqlIgnoreCase(x, y);
    }
};

const T = std.testing;

fn series(a: Allocator, comptime fmt: []const u8, count: usize, between: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |i| {
        if (i > 0) try out.appendSlice(a, between);
        try out.print(a, fmt, .{i + 1});
    }
    return out.items;
}

fn times(a: Allocator, text: []const u8, n: usize) ![]const u8 {
    const out = try a.alloc(u8, text.len * n);
    for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

test "which columns each placeholder belongs to" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        // A row's values are counted, not its placeholders
        .{ "INSERT INTO t (a, secret, b) VALUES (1, ?, ?)", "secret b" },
        .{ "INSERT INTO t (a, secret, b) VALUES ('x, (?', ?, NULL), (?, 'it''s', ?)", "secret a b" },
        .{ "INSERT INTO t (a, secret, b) VALUES (COALESCE(?, 1, 2), LOWER(?), ?)", "a secret b" },
        .{ "INSERT INTO t (a, b, secret) VALUES (?, -1.5e3, ?),(?,?,?)", "a secret a b secret" },
        .{ "INSERT INTO t (a, secret) VALUES (/* , ? */ 1, -- , ?\n ?)", "secret" },
        .{ "INSERT INTO t (a, b, secret) VALUES (x'3f', X'2c', ?)", "secret" },
        .{ "INSERT INTO t (a, secret) VALUES (CASE WHEN ? THEN 1 ELSE 2 END, ?)", "a secret" },
        .{ "INSERT INTO t (a, owner) VALUES (?, (SELECT id FROM u WHERE token = ?))", "a owner+token" },
        // Names in quotes, with a schema, with signs in them
        .{ "INSERT INTO \"my db\".\"my (t)\" (\"a, b\", \"secret\"\" (x)\") VALUES (1, ?)", "secret\"\u{b7}(x)" },
        .{ "INSERT INTO `s`.`t` (`a`, `VALUES`, `secret`) VALUES (1, 2, ?)", "secret" },
        .{ "INSERT INTO [dbo].[my t] ([a?], [secret:x]) OUTPUT inserted.id VALUES (1, ?)", "secret:x" },
        .{ "insert\n into\tt(a,secret)values(1,?)", "secret" },
        .{ "INSERT INTO t (\"\u{43a}\u{43b}\u{44e}\u{447}\", \u{43f}\u{430}\u{440}\u{43e}\u{43b}\u{44c}) VALUES (1, ?)", "\u{43f}\u{430}\u{440}\u{43e}\u{43b}\u{44c}" },
        // Every way to begin and to go on
        .{ "INSERT OR REPLACE INTO t (a, secret) VALUES (1, ?)", "secret" },
        .{ "INSERT IGNORE INTO t (a, secret) VALUE (1, ?)", "secret" },
        .{ "REPLACE INTO t (a, secret) VALUES (1, ?)", "secret" },
        .{ "INSERT INTO t AS x (a, secret) OVERRIDING SYSTEM VALUE VALUES (1, ?)", "secret" },
        .{ "INSERT INTO t (a, secret) VALUES (1, ?) ON CONFLICT (a) DO UPDATE SET b = ?, secret = excluded.secret, c = ? RETURNING id", "secret b c" },
        .{ "INSERT INTO t (a, secret) VALUES (1, ?) ON DUPLICATE KEY UPDATE a = VALUES(a), secret = ?, b = ?", "secret secret b" },
        .{ "INSERT INTO t SET a = ?, secret = ?", "a secret" },
        .{ "INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3", "secret b id a secret" },
        .{ "INSERT INTO t (a, secret) (SELECT 1, ? FROM u WHERE id = ?)", "secret id" },
        .{ "WITH u AS (SELECT id FROM v WHERE n = ?) INSERT INTO t (a, secret) SELECT id, ? FROM u", "n secret" },
        .{ "INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM u", "n secret" },
        .{ "INSERT INTO a (x, y) VALUES (?, ?); UPDATE b SET z = ?", "x y z" },
        .{ "INSERT INTO t DEFAULT VALUES", "" },
        // The columns aren't told
        .{ "INSERT INTO t VALUES (1, ?, ?)", "? ?" },
        .{ "INSERT INTO t SELECT ?, ? FROM u WHERE id = ?", "? ? id" },
        .{ "INSERT INTO t (a) VALUES (?, ?)", "a ?" },
        .{ "INSERT INTO t (a, , secret) VALUES (?, ?, ?)", "a ? secret" },
        .{ "INSERT INTO t", "" },
        .{ "INSERT", "" },
        // Values that aren't an INSERT's
        .{ "MERGE INTO t USING (SELECT ? AS [a], ? AS [secret]) AS [s] ON (t.a = s.a) WHEN NOT MATCHED THEN INSERT ([a], [secret]) VALUES ([s].[a], ?);", "a secret secret" },
        .{ "MERGE INTO t USING (VALUES (1, ?, ?), (?, ?, ?)) AS s (a, secret, b) ON t.a = s.a", "secret b a secret b" },
        .{ "SELECT * FROM (VALUES (?, ?)) v", "? ?" },
        .{ "SELECT * FROM (VALUES ROW(?, 1), ROW(2, ?)) AS v (a, secret)", "a+? secret+?" },
        // Comparisons
        .{ "SELECT * FROM t WHERE a = 1 AND \"t\".\"secret\" = ? OR b <> ? LIMIT ? OFFSET ?", "secret b - -" },
        .{ "SELECT * FROM t WHERE secret IN (?, ?) AND b NOT IN (?) AND c NOT LIKE ? AND ? < d", "secret secret b c d" },
        .{ "SELECT * FROM t WHERE secret BETWEEN ? AND ? AND ? = b", "secret secret b" },
        .{ "UPDATE t SET a = a + ?, secret = COALESCE(?, secret), b = CASE WHEN c = ? THEN ? ELSE b END WHERE LOWER(d) = ?", "a secret b+c b d" },
        .{ "UPDATE t SET a = REPLACE(a, ?, ?), b = INSERT(b, 1, 2, ?), secret = ?", "a a b secret" },
        .{ "SELECT * FROM t WHERE LOWER(?) = secret", "secret" },
        .{ "SELECT * FROM t WHERE CAST(? AS TEXT) = secret", "secret+TEXT" },
        .{ "SELECT ?, secret FROM t WHERE x->>'a' = ? AND e = ?", "- x e" },
        // Texts and comments with question marks in them
        .{ "SELECT '?', \"a?\", `b?`, [c?], x'3f' FROM t WHERE c = ? /* ? */ -- ?", "c" },
        .{ "SELECT 1 WHERE c = ? /* ? ", "c" },
        // All columns of the expression, on both sides
        .{ "SELECT * FROM t WHERE (secret, a) = (?, ?) AND b = ?", "secret+a secret+a b" },
        .{ "SELECT * FROM t WHERE (a, secret) IN ((?, ?), (?, ?))", "a+secret a+secret a+secret a+secret" },
        .{ "UPDATE t SET (secret, a) = ROW(?, ?), b = ?", "secret+a secret+a b" },
        .{ "SELECT * FROM t WHERE COALESCE(secret, '') = ? AND ? = COALESCE(b, secret, 'x')", "secret b+secret" },
        .{ "SELECT * FROM t WHERE ? = LOWER(t.secret) OR ? = b", "secret b" },
        .{ "SELECT * FROM t WHERE secret || a = ? AND ? IN (b, secret)", "secret+a b+secret" },
        .{ "SELECT * FROM t WHERE (a = ? OR secret = ?) AND NOT (secret = 1 AND a = 2) AND b = ?", "a secret b" },
        .{ "SELECT * FROM t WHERE secret IS NOT DISTINCT FROM ? AND SUBSTRING(secret FROM ? FOR 2) = b", "secret b+secret" },
        .{ "SELECT * FROM t WHERE ? = (SELECT secret FROM u WHERE id = ? LIMIT 1) AND a = ?", "secret id a" },
        .{ "SELECT * FROM t WHERE (SELECT secret FROM u WHERE id = 1) = ?", "secret" },
        .{ "SELECT secret || b, secret c FROM t WHERE b = ? AND c = ?", "b c+secret" }, // (only a name after a value is another one for it)
        .{ "SELECT * FROM t WHERE CASE secret WHEN ? THEN 1 WHEN ? THEN ? ELSE ? END = b", "b+secret b+secret b b" },
        .{ "SELECT * FROM t WHERE CASE ? WHEN 1 THEN 2 WHEN secret THEN a END = b", "b+secret" },
        .{ "SELECT CASE WHEN secret = ? AND c = ? THEN b WHEN c = ? THEN ? END, CASE a WHEN 1 THEN 2 WHEN ? END FROM t", "secret c c - a" },
        .{ try std.fmt.allocPrint(a, "SELECT 1 WHERE {s} = ?", .{try series(a, "c{d}", 60, " || ")}), try std.fmt.allocPrint(a, "{s}+?", .{try series(a, "c{d}", 50, "+")}) },
        // Every SELECT that an INSERT stores
        .{ "INSERT INTO t (a, secret) SELECT ?, ? UNION SELECT ?, ? INTERSECT SELECT ?, ?", "a secret a secret a secret" },
        .{ "INSERT INTO t (a, secret) (SELECT ?, ?) UNION ALL ((SELECT ?, ?)) ORDER BY 1 LIMIT ?", "a secret a secret -" },
        .{ "INSERT INTO t (a, secret) SELECT u.*, ? FROM u", "?" },
        .{ "INSERT INTO t (a, secret) SELECT 1, 2 * ? FROM u ON CONFLICT (a) DO UPDATE SET b = ?", "secret b" },
        .{ "INSERT INTO t (a, secret) (VALUES (?, ?))", "a secret" },
        // A table made on the spot: where its values go isn't followed
        .{ "INSERT INTO t (a, secret) WITH u AS (SELECT ? AS x, ? AS y WHERE n = ?), v AS (SELECT 1) SELECT x, ? FROM u", "?+x ?+y n secret" },
        .{ "INSERT INTO t (a, secret) WITH u (x, secret) AS (VALUES (?, 1)) VALUES (?, ?)", "x+secret+? a secret" },
        .{ "UPDATE t SET secret = v.x FROM (SELECT ? AS x FROM w WHERE n = ?) v WHERE t.id = ?", "?+x n id" },
        .{ "SELECT COUNT(*) FROM (SELECT * FROM t WHERE a = ? AND secret = ?) AS s JOIN unnest(?) AS token ON b = ?", "a secret token+? b" },
        .{ "WITH secrets AS (INSERT INTO t (a, secret) VALUES (?, ?) RETURNING id), d AS (UPDATE t SET a = ?, secret = ? WHERE b = ?) SELECT 1", "a secret a secret b" },
        .{ "MERGE INTO t USING (SELECT 1 AS b, ?) AS s ON (t.a = s.a) WHEN MATCHED THEN UPDATE SET c = ?", "? c" },
        // The key of a secret in JSON, and a function that says what it takes
        .{ "SELECT * FROM t WHERE data->>'secret' = ? AND data->>'a' = ? AND b = 'secret'", "data+'secret' data" },
        .{ "UPDATE t SET data = json_set(data, '$.secret', ?), b = ? WHERE kind = 'secret' AND c = ?", "data+'$.secret' b c" },
        .{ "SELECT set_secret(?, ?), LOWER(?)", "set_secret set_secret -" },
        .{ try std.fmt.allocPrint(a, "SELECT '{s}' || ?", .{try times(a, "secret", 40)}), "-" },
        // Another name for a column, with and without AS
        .{ "WITH u AS (SELECT LOWER(secret) AS s, b AS c FROM t AS b) SELECT * FROM u WHERE s = ? AND C = ?", "s+secret C+b" },
        .{ "SELECT x AS y, CAST(b AS y) FROM (SELECT secret AS X FROM t) AS u WHERE y = ? AND b = ?", "y+x+secret b" },
        .{ "WITH u AS (SELECT secret s, LOWER(token) t, CASE 1 WHEN 1 THEN pin END p FROM t b) SELECT * FROM u WHERE s = ? AND T = ? AND p = ? AND b = ?", "s+secret T+token p+pin b" },
        .{ try std.fmt.allocPrint(a, "SELECT {s} WHERE k = ?", .{try series(a, "c{d} AS k", 60, ", ")}), try std.fmt.allocPrint(a, "k+{s}+?", .{try series(a, "c{d}", 49, "+")}) },
        // A query of all columns: which one it gives isn't said
        .{ "SELECT 1 FROM t WHERE (SELECT * FROM u) = ? AND a = ?", "? a" },
        .{ "SELECT 1 FROM t WHERE ? IN (SELECT u.* FROM u) AND ? = (SELECT COUNT(*) FROM u)", "? -" },
        .{ "SELECT 1 FROM t WHERE ? IN (SELECT a, * FROM u) OR ? IN (SELECT DISTINCT * FROM u) OR ? IN (TABLE u) OR 2 * ? = b", "a+? ? ?+TABLE+u b" },
        // SQLite's numbers
        .{ "INSERT INTO t (a, secret, b, c) VALUES (?3, ?1, ?, ?1)", "secret+c ? a b" },
        .{ "SELECT 1 WHERE a = ?3", "? ? a" },
        .{ "SELECT 1 WHERE a = ?1 OR b = ?1 OR a = ?1 OR secret = ?1 OR c = ?", "a+b+secret c" },
        // What a function makes rows of
        .{ "UPDATE t SET secret = u.s FROM unnest(?, ?) AS u (id, s) WHERE t.id = u.id AND b = ?", "id+s+? id+s+? b" },
        .{ "SELECT * FROM login(?, LOWER(?)) WHERE a = ?", "? ? a" },
        // Named ones: the same name is the same value, and each has a number like the others
        .{ "INSERT INTO t (a, secret) VALUES (1, :v) ON CONFLICT DO UPDATE SET n = :n", ":v=secret :n=n" },
        .{ "INSERT INTO t (a, secret, b, c) VALUES (@x, $y, ?, @x)", ":x=a+c :y=secret b" },
        .{ "UPDATE t SET a = $a::b(c), b = @b, c = #c", ":a::b(c)=a :b=b :c=c" },
        .{ "", "" },
        .{ "= ?", "-" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var got: std.ArrayList(u8) = .empty;
        for (try columns(a, c[0], null), 0..) |p, i| {
            if (i > 0) try got.append(a, ' ');
            if (p.name) |n| try got.print(a, ":{s}=", .{n});
            if (p.columns.len == 0) try got.append(a, '-');
            for (p.columns, 0..) |n, k| try got.print(a, "{s}{s}", .{ if (k > 0) "+" else "", n });
        }
        try T.expectEqualStrings(try std.mem.replaceOwned(u8, a, c[1], "\u{b7}", " "), got.items);
    }
}

fn expectUnknown(a: Allocator, sql: []const u8, count: usize) !void {
    errdefer std.debug.print("{s}\n", .{sql[0..@min(sql.len, 100)]});
    const got = try columns(a, sql, count);
    try T.expectEqual(count, got.len);
    for (got) |p| {
        try T.expectEqual(@as(usize, 1), p.columns.len);
        try T.expectEqualStrings(unknown, p.columns[0]);
    }
}

test "of a statement that is wrong, or that can't be read, nothing is said" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Words and brackets where they can't be
    for ([_][]const u8{
        ")) ] END , ? (",
        "SELECT CASE a ? THEN 1 SELECT ? ; ELSE 3 END",
        "CASE 0 ? ELSE UPDATE THEN USING (THEN",
        "SELECT CASE a WHEN 1 THEN ? SELECT ? END",
        "SELECT CASE a WHEN ? THEN 1 FROM t",
        "CASE ( ? ) THEN INSERT INSERT t (a) THEN",
        "SELECT 1 WHERE a = ?) OR b = ?",
        "SELECT 1 WHERE a = (? ; b = ?",
        "INSERT INTO t (a, b) VALUES (?, ?",
        "INSERT INTO t (a, b) VALUES (? ; ?)",
        "SELECT (CASE WHEN a = ?) FROM t",
        "VALUES (?, 1)) AS s (a, b)",
        // A text or name that doesn't end: it began somewhere else than it looks
        "SELECT 1 -- a\n WHERE x = 'it''s AND a = ?",
        "UPDATE t SET b = \"x, a = ?",
        "UPDATE t SET `b = 1, a = ?",
        "UPDATE t SET [b = 1, a = ?",
        "UPDATE t SET b = x'3f, a = ?",
        // Numbers that SQLite doesn't take
        "SELECT ?0",
        "SELECT ?99999999999",
        "SELECT a WHERE a = ?300000000",
        // What comes after a NUL isn't there
        "SELECT 1 WHERE a = 1\x00 AND a = ?",
    }) |sql| try expectUnknown(a, sql, @max(1, std.mem.countScalar(u8, sql, '?')));
    // Another number of values than placeholders
    try expectUnknown(a, "SELECT 1 WHERE a = ?", 3);
    try expectUnknown(a, "SELECT 1 WHERE a = ? AND b = ?", 1);
    try expectUnknown(a, "SELECT 1", 2);
    try T.expectEqual(@as(usize, 0), (try columns(a, "SELECT 1 WHERE a = ?", 0)).len);
    try T.expectEqual(@as(usize, 0), (try columns(a, "SELECT 'x", null)).len);
    // Too long, or too many brackets in one another
    try expectUnknown(a, try std.fmt.allocPrint(a, "UPDATE t SET a = '{s}', secret = ?", .{try times(a, "x", longest)}), 1);
    for ([_][2][]const u8{ .{ "(", "(" }, .{ "VALUES (", "(" }, .{ "CASE ", "CASE " } }) |x| {
        try expectUnknown(a, try std.fmt.allocPrint(a, "{s}{s} ?", .{ x[0], try times(a, x[1], 190_000 / x[1].len) }), 1);
        try expectUnknown(a, try std.fmt.allocPrint(a, "{s}{s} ?", .{ x[0], try times(a, x[1], deepest + 1) }), 1);
    }
    const deep = try columns(a, try std.fmt.allocPrint(a, "SELECT secret = {s}?{s}", .{ try times(a, "(", deepest - 1), try times(a, ")", deepest - 1) }), 1);
    try T.expectEqualStrings("secret", deep[0].columns[0]);
}

test "long statements are read soon, and in little memory" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const soon = struct {
        fn f(sql: []const u8, megabytes: usize) !void {
            var own = std.heap.ArenaAllocator.init(T.allocator);
            defer own.deinit();
            const since = processorTime();
            _ = try columns(own.allocator(), sql, null);
            const took = processorTime() - since;
            errdefer std.debug.print("{s} took {d} ms and {d} KB\n", .{ sql[0..@min(sql.len, 40)], took, own.queryCapacity() / 1024 });
            try T.expect(took < 1000);
            try T.expect(own.queryCapacity() < megabytes * 1024 * 1024);
        }
    }.f;
    const rows = 5_000;
    const many = try columns(a, try std.fmt.allocPrint(a, "INSERT INTO t (a, secret) VALUES {s} -- '{s}", .{ try series(a, "(?, ?)/*{d}*/", rows, ", "), try times(a, "x", 50_000) }), 2 * rows);
    try T.expectEqual(@as(usize, 2 * rows), many.len);
    try T.expectEqualStrings("a", many[2 * rows - 2].columns[0]);
    try T.expectEqualStrings("secret", many[2 * rows - 1].columns[0]);
    const quotes = try columns(a, try std.fmt.allocPrint(a, "UPDATE t SET a = '{s}', secret = ?", .{try times(a, "it''s ", 30_000)}), 1);
    try T.expectEqualStrings("secret", quotes[0].columns[0]);

    // As many values as SQLite takes: the request has its own work to do with the rest of the memory
    try soon(try std.fmt.allocPrint(a, "INSERT INTO t (a, secret) VALUES {s}(?,?)", .{try times(a, "(?,?),", 16_382)}), 40);

    const length = 190_000;
    for ([_][2][]const u8{
        .{ "", "(?,?)," },
        .{ "INSERT INTO t (a, secret) VALUES ", "(?,?)," },
        .{ "", "? " },
        .{ "", "? a " },
        .{ "", ":a" },
        .{ "", "INSERT(" },
        .{ "", "INSERT(a " },
        .{ "", "REPLACE(a," },
        .{ "", "INSERT INTO t OUTPUT a " },
        .{ "", "$a " },
        .{ "", "(?)" },
        .{ "", "a=?1 OR " },
        .{ "", "VALUES (?)," },
        .{ "", "(VALUES (?)) AS s (a) " },
        .{ "", "CASE a WHEN ? END " },
        .{ "INSERT INTO t (a, b) SELECT 1, 2 ", "UNION SELECT ?, ? " },
        .{ try times(a, "a = (", 490), "?," },
        .{ try times(a, "? ", 40_000), "b" },
        .{ "", "[x" },
        .{ "", "[x]" },
        .{ "SELECT ", "a b, " },
    }) |x| try soon(try std.fmt.allocPrint(a, "{s}{s}", .{ x[0], try times(a, x[1], (length - x[0].len) / x[1].len) }), 100);
    try soon(try std.fmt.allocPrint(a, "{s}{s}", .{ try series(a, "a{d} = (", 490, ""), try series(a, "b{d}=?", 15_000, ",") }), 100);
    try soon(try series(a, "(a{d}=?)", 14_000, "||"), 100);
    try soon(try series(a, "a{d} AS b", 12_000, ","), 100);
    try soon(try series(a, "$a{d}$", 15_000, " "), 100);
}

/// Milliseconds that this thread has kept a processor busy: what the clock says depends on what else the computer does.
fn processorTime() u64 {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return 0;
    var ts: std.posix.timespec = undefined;
    if (std.posix.errno(std.posix.system.clock_gettime(std.posix.CLOCK.THREAD_CPUTIME_ID, &ts)) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}
