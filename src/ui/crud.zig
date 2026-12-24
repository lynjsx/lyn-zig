//! `lynz make:crud Product title price:float`: a page that lists, adds, changes and deletes the rows of a table, with the
//! migration that makes the table. Studio's CRUD generator writes the same. A table that is there already, in the app's
//! database or in one of its migrations, is the one to use, whatever it is called: the page then has its columns.
const std = @import("std");
const uikit = @import("uikit.zig");
const settings = @import("../compiler/settings.zig");
const source_file = @import("../compiler/source_file.zig");
const db_mod = @import("../db/db.zig");
const migration_files = @import("../db/migration_files.zig");
const project = @import("../compiler/project.zig");
const inspect = @import("../db/inspect.zig");
const env_mod = @import("../config/env.zig");
const files = @import("../core/files.zig");
const redact = @import("../dev/redact.zig");
const sync = @import("../core/sync.zig");

const Allocator = std.mem.Allocator;
const Kit = uikit.Kit;

pub const Options = struct {
    /// Write over a page that is there already
    force: bool = false,
    /// Add `//lyn:auth` to the page and its functions, which have a `//lyn:permission` each
    auth: bool = false,
    /// Without `//lyn:permission` and `//lyn:auth`: everybody can open the page and change the rows
    public: bool = false,
    /// For many rows: up to 10,000 of them, of which the page shows 50 at a time
    virtual_list: bool = false,
    /// The database of the app that runs; otherwise the file that `.env` or lyn.json names
    conn: ?*db_mod.Connection = null,
};

/// What was written.
pub const Crud = struct {
    /// All files, by their paths in the project, the page last
    files: []const []const u8,
    page: []const u8,
    component: []const u8,
    route: []const u8,
    table: []const u8,
    /// The table is still to be made: `lynz migrate`
    migrate: bool,
};

pub const Kind = enum { string, text, int, float, bool, date };

pub const Field = struct {
    name: []const u8,
    kind: Kind,
    optional: bool = false,
    /// The column of a table that is there takes NULL: an empty field is that, and not 0 or an empty text
    nullable: bool = false,
    /// The longest text that it takes
    longest: u32 = 255,

    /// `price:float`; `note:text?` (or `note:text:nullable`) for one that may be empty
    pub fn read(k: Kit, given: []const u8) !Field {
        const t = std.mem.trim(u8, given, " \t\r\n");
        const colon = std.mem.indexOfScalar(u8, t, ':') orelse t.len;
        const name = try std.ascii.allocLowerString(k.a, std.mem.trim(u8, t[0..colon], " "));
        try plain(k, name);
        var kind = if (colon < t.len) std.mem.trim(u8, t[colon + 1 ..], " ") else "string";
        var optional = false;
        for ([_][]const u8{ ":nullable", "?" }) |end| if (std.mem.endsWith(u8, kind, end)) {
            kind = kind[0 .. kind.len - end.len];
            optional = true;
        };
        const known = [_]struct { []const u8, Kind }{ .{ "integer", .int }, .{ "boolean", .bool }, .{ "", .string } };
        const of = std.meta.stringToEnum(Kind, kind) orelse for (known) |x| {
            if (std.mem.eql(u8, x[0], kind)) break x[1];
        } else return k.refusal.no(422, "{s}: the type is string, text, int, float, bool or date, not \"{s}\"", .{ name, kind });
        if (optional and (of == .int or of == .float or of == .bool)) return k.refusal.no(422, "{s}: only string, text and date can be empty", .{name});
        return .{ .name = name, .kind = of, .optional = optional };
    }

    fn isText(self: Field) bool {
        return self.kind == .string or self.kind == .text or self.kind == .date;
    }
};

/// The column that is a table's primary key: `id` in the page.
const Key = struct {
    column: []const u8 = "id",
    text: bool = false,
    /// SQLite numbers new rows by itself: it is the number that every row has anyway
    given: bool = true,
};

const max_fields = 200;

fn plainProblem(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > 40 or !std.ascii.isLower(name[0])) return "use letters, digits and _, and start with a letter";
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return "use letters, digits and _";
    if (std.mem.eql(u8, name, "id")) return "every table has an id already";
    if (std.zig.Token.getKeyword(name) != null) return "it is a word of Zig";
    return null;
}

fn plain(k: Kit, name: []const u8) !void {
    if (plainProblem(name)) |why| return k.refusal.no(422, "\"{s}\" can't be a name here: {s}", .{ name, why });
}

/// The databases that say which tables there are: the app's, and one in memory with what its migrations make (`planned`).
const Known = struct { conn: *db_mod.Connection, planned: bool };

fn openFile(k: Kit, cfg: *const settings.ProjectConfig) !?*db_mod.Connection {
    if (comptime !db_mod.sqlite_enabled) return null;
    var env = env_mod.Env.init(k.a);
    env.loadFile(k.io, try k.path(".env")) catch |err| if (err != error.EnvUnreadable) return err else return k.refusal.no(422, ".env can't be read, and it may name the database", .{});
    const named = cfg.databasePath(env.get("DB_PATH")) orelse return null;
    const given = settings.sqlitePath(named) catch return k.refusal.no(422, "{s}", .{try settings.notSqlite(k.a, named)});
    const path = if (std.fs.path.isAbsolute(given)) given else try k.path(given);
    if ((files.kindOf(k.io, path) orelse return null) == .directory) return null;
    const c = try k.a.create(db_mod.Connection);
    c.* = db_mod.Connection.openSqlite(k.a, path, true) catch return k.refusal.no(422, "The database {s} can't be opened", .{given});
    return c;
}

/// (Migrations that can't run on an empty database say nothing here.)
fn plan(k: Kit, cfg: *const settings.ProjectConfig) !?*db_mod.Connection {
    if (comptime !db_mod.sqlite_enabled) return null;
    const c = try k.a.create(db_mod.Connection);
    c.* = db_mod.Connection.openSqlite(k.a, ":memory:", false) catch return null;
    var m = db_mod.Migrator.init(k.a, c);
    m.addDir(k.io, try k.path(cfg.migrations_dir)) catch return c;
    _ = m.migrate() catch {};
    return c;
}

/// The table that a name means, if there is one: the one with this very name, or else as its rows or all of them are
/// called.
fn tableOf(a: Allocator, conn: *db_mod.Connection, resource: []const u8) !?[]const u8 {
    const tables = try inspect.names(a, conn);
    const name = try snake(a, resource);
    for ([_][]const u8{ resource, name, try plural(a, name), try singular(a, name), try std.fmt.allocPrint(a, "{s}s", .{name}) }) |n| {
        for (tables) |t| if (std.mem.eql(u8, t, n)) return t;
        for (tables) |t| if (std.ascii.eqlIgnoreCase(t, n) or std.mem.eql(u8, try snake(a, t), n)) return t;
    }
    return null;
}

fn holds(text: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.findIgnoreCase(text, w) != null) return true;
    return false;
}

const Shape = struct {
    table: []const u8,
    key: Key,
    fields: []const Field,
    /// The columns that the page leaves out and says so: secrets, rights, and others that a new row needs
    left_out: []const []const u8,
    /// A new row needs a value for one of them
    lacks: bool,
};

/// Whether a page made from a table leaves this column out: it holds a secret by its name (a password's hash, a token: the
/// names that Studio masks), or says who may do what, which a form for everybody mustn't change.
fn keptOff(column: []const u8) bool {
    if (redact.isSecret(column)) return true;
    var words = std.mem.tokenizeAny(u8, column, "_- ");
    while (words.next()) |w| for ([_][]const u8{ "hash", "salt", "otp" }) |x| if (std.ascii.eqlIgnoreCase(w, x)) return true;
    for ([_][]const u8{ "role", "roles", "is_admin", "is_staff", "is_superuser", "admin" }) |x| if (std.ascii.eqlIgnoreCase(column, x)) return true;
    return std.ascii.endsWithIgnoreCase(column, "permission") or std.ascii.endsWithIgnoreCase(column, "permissions");
}

/// The primary key of a table and its other columns: those that `named` says (`email`, or `email:string` as for a new
/// table), and without that all but the ones that nobody should see on a page.
fn shapeOf(k: Kit, conn: *db_mod.Connection, name: []const u8, named: []const []const u8) !Shape {
    const a = k.a;
    var fine = name.len > 0 and std.ascii.isAlphabetic(name[0]);
    for (name) |c| fine = fine and (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_- ", c) != null);
    if (!fine) return k.refusal.no(422, "There is no page for the table \"{s}\": its name may have only letters, digits, _, - and spaces, and starts with a letter", .{name});
    const t = try inspect.table(a, conn, name);
    if (t.@"error") |why| return k.refusal.no(422, "The table {s} can't be read: {s}", .{ name, why });
    var keys: usize = 0;
    var key: Key = .{};
    for (t.columns) |c| if (c.pk) {
        keys += 1;
        key = .{ .column = c.name, .text = !holds(c.type, &.{"INT"}) };
        if (key.text and !holds(c.type, &.{ "CHAR", "CLOB", "TEXT" })) keys += 1;
        for (c.name) |x| if (!std.ascii.isAlphanumeric(x) and x != '_') {
            keys += 1;
        };
    };
    if (keys != 1) return k.refusal.no(422, "The table {s} needs a primary key that is one column with a whole number or a text", .{name});
    if (keptOff(key.column)) return k.refusal.no(422, "The primary key of {s} is {s}, which a page mustn't show: write this page yourself", .{ name, key.column });
    // (one with an index of its own isn't the number that SQLite gives each row)
    const indexes = try conn.query(a, try std.fmt.allocPrint(a, "PRAGMA index_list({s})", .{try inspect.quoted(a, name)}), &.{});
    for (indexes.rows.items) |*r| if (std.mem.eql(u8, r.getText("origin") orelse "", "pk")) {
        key.given = false;
    };
    const wanted = try a.alloc([]const u8, named.len);
    for (named, wanted) |n, *w| {
        w.* = std.mem.trim(u8, n[0 .. std.mem.indexOfScalar(u8, n, ':') orelse n.len], " \t\r\n");
        for (t.columns) |c| {
            if (std.ascii.eqlIgnoreCase(c.name, w.*)) break;
        } else return k.refusal.no(422, "The table {s} is there already, and has no column {s}: name some of its columns, or none for a page with all of them", .{ name, w.* });
        for (t.columns) |c| if (std.ascii.eqlIgnoreCase(c.name, w.*)) {
            if (c.pk) return k.refusal.no(422, "The page has {s}.{s} anyway: it is the primary key", .{ name, c.name });
            if (plainProblem(c.name)) |why| return k.refusal.no(422, "{s}.{s} can't be on a page: {s}", .{ name, c.name, why });
            if (holds(c.type, &.{"BLOB"})) return k.refusal.no(422, "{s}.{s} is a BLOB, which can't be on a page", .{ name, c.name });
        };
    }
    var fields: std.ArrayList(Field) = .empty;
    var left_out: std.ArrayList([]const u8) = .empty;
    var lacks = false;
    var secrets = false;
    for (t.columns) |c| {
        if (std.mem.eql(u8, c.name, key.column)) continue;
        const needed = !c.nullable and c.default == null;
        const off = if (wanted.len > 0) for (wanted) |w| {
            if (std.ascii.eqlIgnoreCase(c.name, w)) break false;
        } else true else plainProblem(c.name) != null or keptOff(c.name) or std.mem.endsWith(u8, c.name, "_at") or holds(c.type, &.{"BLOB"});
        if (off) {
            const secret = wanted.len == 0 and keptOff(c.name);
            secrets = secrets or secret;
            lacks = lacks or needed;
            if (secret or needed) try left_out.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ try oneWord(a, c.name), if (needed) " (needs a value)" else "" }));
            continue;
        }
        const kind: Kind = if (holds(c.type, &.{"BOOL"})) .bool else if (holds(c.type, &.{"INT"})) .int else if (holds(c.type, &.{ "REAL", "FLOA", "DOUB", "DEC", "NUM" })) .float else if (std.ascii.eqlIgnoreCase(c.type, "DATE")) .date else if (std.ascii.eqlIgnoreCase(c.type, "TEXT")) .text else .string;
        try fields.append(a, .{ .name = c.name, .kind = kind, .optional = !needed, .nullable = c.nullable, .longest = 20_000 });
    }
    if (fields.items.len == 0 and secrets) return k.refusal.no(422, "The columns of {s} hold secrets or rights by their names ({s}): name the ones that the page shows", .{ name, try std.mem.join(a, ", ", left_out.items) });
    if (fields.items.len == 0) return k.refusal.no(422, "The table {s} has no column for a page but its primary key", .{name});
    return .{ .table = name, .key = key, .fields = fields.items, .left_out = left_out.items, .lacks = lacks };
}

// --- Names ------------------------------------------------------------------------------------------------------------

/// One and several, where the endings don't say it
const irregular = [_][2][]const u8{
    .{ "person", "people" }, .{ "child", "children" },    .{ "man", "men" },        .{ "woman", "women" }, .{ "mouse", "mice" },      .{ "foot", "feet" },
    .{ "tooth", "teeth" },   .{ "movie", "movies" },      .{ "cookie", "cookies" }, .{ "tie", "ties" },    .{ "pie", "pies" },        .{ "cache", "caches" },
    .{ "menu", "menus" },    .{ "status", "statuses" },   .{ "bonus", "bonuses" },  .{ "bus", "buses" },   .{ "campus", "campuses" }, .{ "virus", "viruses" },
    .{ "alias", "aliases" }, .{ "analysis", "analyses" }, .{ "axis", "axes" },
};
/// The same for one and several
const same = [_][]const u8{ "news", "series", "species", "staff", "equipment", "information", "money" };

fn endsWithAny(word: []const u8, ends: []const []const u8) bool {
    for (ends) |e| if (std.mem.endsWith(u8, word, e)) return true;
    return false;
}

fn isVowel(c: u8) bool {
    return std.mem.indexOfScalar(u8, "aeiou", c) != null;
}

/// `order_items`: what stands before its last word, and that word.
fn lastWord(name: []const u8) [2][]const u8 {
    const at = if (std.mem.lastIndexOfScalar(u8, name, '_')) |i| i + 1 else 0;
    return .{ name[0..at], name[at..] };
}

pub fn singular(a: Allocator, name: []const u8) ![]const u8 {
    const before, const w = lastWord(name);
    for (irregular) |i| if (std.mem.eql(u8, i[1], w)) return std.mem.concat(a, u8, &.{ before, i[0] });
    for (same) |s| if (std.mem.eql(u8, s, w)) return name;
    if (endsWithAny(w, &.{ "ss", "us", "is" })) return name;
    if (std.mem.endsWith(u8, w, "ies") and w.len > 4 and !isVowel(w[w.len - 4])) return std.mem.concat(a, u8, &.{ before, w[0 .. w.len - 3], "y" });
    if (endsWithAny(w, &.{ "sses", "shes", "ches", "xes" })) return name[0 .. name.len - 2];
    return if (std.mem.endsWith(u8, w, "s") and w.len > 2) name[0 .. name.len - 1] else name;
}

pub fn plural(a: Allocator, name: []const u8) ![]const u8 {
    const before, const w = lastWord(name);
    for (irregular) |i| if (std.mem.eql(u8, i[0], w)) return std.mem.concat(a, u8, &.{ before, i[1] });
    for (same) |s| if (std.mem.eql(u8, s, w)) return name;
    if (!std.mem.eql(u8, try singular(a, w), w)) return name; // (they are several already)
    if (w.len > 1 and w[w.len - 1] == 'y' and !isVowel(w[w.len - 2])) return std.mem.concat(a, u8, &.{ name[0 .. name.len - 1], "ies" });
    return std.mem.concat(a, u8, &.{ name, if (endsWithAny(w, &.{ "ss", "us", "sh", "ch", "x" })) "es" else "s" });
}

/// `OrderItem`, `order-items` or `Order items` as the name of a table or of one of its rows.
pub fn snake(a: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const t = std.mem.trim(u8, name, " \t\r\n");
    for (t, 0..) |given, i| {
        const c = if (given == ' ' or given == '-') '_' else given;
        if (std.ascii.isUpper(c) and i > 0 and t[i - 1] != '_' and t[i - 1] != ' ' and t[i - 1] != '-' and !std.ascii.isUpper(t[i - 1])) try out.append(a, '_');
        try out.append(a, std.ascii.toLower(c));
    }
    return out.items;
}

fn camel(a: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, name, '_');
    while (it.next()) |w| {
        try out.append(a, std.ascii.toUpper(w[0]));
        try out.appendSlice(a, w[1..]);
    }
    return out.items;
}

/// `unit_price` as `Unit price`.
fn label(a: Allocator, name: []const u8) ![]const u8 {
    const out = try std.ascii.allocLowerString(a, name);
    std.mem.replaceScalar(u8, out, '_', ' ');
    std.mem.replaceScalar(u8, out, '-', ' ');
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// A column's name for a comment, which it can't end.
fn oneWord(a: Allocator, name: []const u8) ![]const u8 {
    const out = try a.dupe(u8, name);
    for (out) |*c| if (!std.ascii.isAlphanumeric(c.*) and c.* != ' ' and c.* != '-') {
        c.* = '_';
    };
    return out;
}

const Out = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,

    fn put(self: *Out, comptime fmt: []const u8, args: anytype) !void {
        try self.text.print(self.a, fmt, args);
    }
};

/// A name as SQL has it, for a text in the page's code. All are quoted: a column may be called `order`.
fn sqlName(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "\\\"{s}\\\"", .{name});
}

/// The migration whose file name ends like this: its path in the project.
fn migrationWith(k: Kit, dir: []const u8, part: []const u8) !?[]const u8 {
    var d = std.Io.Dir.cwd().openDir(k.io, try k.path(dir), .{ .iterate = true }) catch return null;
    defer d.close(k.io);
    var it = d.iterate();
    while (try it.next(k.io)) |e| {
        if (std.mem.endsWith(u8, e.name, part)) return try std.fmt.allocPrint(k.a, "{s}/{s}", .{ dir, e.name });
    }
    return null;
}

/// The migration that makes a table, by its name.
fn createdIn(k: Kit, cfg: *const settings.ProjectConfig, table: []const u8) !?[]const u8 {
    return migrationWith(k, cfg.migrations_dir, try std.fmt.allocPrint(k.a, "_create_{s}.sql", .{table}));
}

/// Where a new migration goes. Only the date orders them: two people who each add one don't both get 004.
pub fn migrationPath(k: Kit, dir: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(k.a, "{s}/{s}_{s}.sql", .{ dir, &migration_files.next(k.io, try k.path(dir), migration_files.now(k.io)), name });
}

pub fn tableSql(a: Allocator, table: []const u8, fields: []const Field) ![]const u8 {
    var o: Out = .{ .a = a };
    try o.put("-- up\nCREATE TABLE \"{s}\" (\n    id INTEGER PRIMARY KEY AUTOINCREMENT", .{table});
    for (fields) |f| try o.put(",\n    \"{s}\" {s}{s}", .{ f.name, switch (f.kind) {
        .string => "VARCHAR(255) NOT NULL",
        .text => "TEXT NOT NULL",
        .int => "INTEGER NOT NULL DEFAULT 0",
        .float => "REAL NOT NULL DEFAULT 0",
        .bool => "BOOLEAN NOT NULL DEFAULT 0",
        .date => "DATE NOT NULL",
    }, if (f.optional) " DEFAULT ''" else "" });
    try o.put(",\n    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n\n-- down\nDROP TABLE \"{s}\";\n", .{table});
    return o.text.items;
}

// --- Writing ------------------------------------------------------------------------------------------------------------

/// lyn.json with another key at its start. Null when it says something else about the key already.
pub fn withKey(k: Kit, comptime key: []const u8, value: []const u8) !?[]const u8 {
    const json = files.read(k.a, k.io, try k.path("lyn.json"), 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => "{}\n",
        else => return k.refusal.no(422, "lyn.json can't be read: {s}", .{@errorName(err)}),
    };
    const brace = std.mem.indexOfScalar(u8, json, '{') orelse return null;
    const rest = json[brace + 1 ..];
    const empty = std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " \t\r\n"), "}");
    const next = try std.fmt.allocPrint(k.a, "{s}\n  \"{s}\": \"{s}\"{s}{s}", .{ json[0 .. brace + 1], key, value, if (empty) "\n" else ",", rest });
    const cfg = try settings.ProjectConfig.parse(k.a, next);
    const now = @field(cfg, key) orelse return null; // (null is in it, or it is there twice)
    return if (std.mem.eql(u8, now, value)) next else null;
}

/// Two clicks at once: the second one finds what the first one made.
var one_at_a_time: sync.Mutex = .{};

/// Writes the page, the migration if there is no such table yet, and names a database in lyn.json if there is none.
pub fn generate(k: Kit, resource_given: []const u8, words: []const []const u8, options: Options) !Crud {
    one_at_a_time.lock();
    defer one_at_a_time.unlock();
    const a = k.a;
    const resource = std.mem.trim(u8, resource_given, " \t\r\n");
    const cfg = try k.config();
    if (resource.len == 0 or resource.len > 100 or std.mem.indexOfScalar(u8, resource, 0) != null) return k.refusal.no(422, "\"{s}\" can't be the name of a table", .{resource});

    var known: std.ArrayList(Known) = .empty;
    const own = if (options.conn == null) try openFile(k, &cfg) else null;
    defer if (own) |c| c.deinit();
    if (options.conn orelse own) |c| try known.append(a, .{ .conn = c, .planned = false });
    const planned = try plan(k, &cfg);
    defer if (planned) |c| c.deinit();
    if (planned) |c| try known.append(a, .{ .conn = c, .planned = true });

    var there: ?Shape = null;
    var is_planned = false;
    var renewed: ?[]const u8 = null;
    for (known.items) |d| {
        const t = try tableOf(a, d.conn, resource) orelse continue;
        // (its migration didn't run yet: with force and fields it is written again)
        const anew = d.planned and options.force and words.len > 0 and try createdIn(k, &cfg, t) != null;
        renewed = if (anew) t else null;
        if (!anew) there = try shapeOf(k, d.conn, t, words);
        is_planned = d.planned;
        break;
    }
    const table = if (there) |t| t.table else renewed orelse blk: {
        const name = try plural(a, try snake(a, resource));
        try plain(k, name);
        break :blk name;
    };
    const slug = try snake(a, table);
    const page = try source_file.target(a, k.io, k.dir, try std.fmt.allocPrint(a, "{s}/{s}", .{ cfg.pages_dir orelse cfg.sources_dir, slug }), cfg.extension);
    if (files.kindOf(k.io, try k.path(page)) != null and !options.force) return k.refusal.no(409, "{s} is already there (force writes over it)", .{page});

    const old = try createdIn(k, &cfg, table);
    if (there == null and old != null and !options.force) return k.refusal.no(409, "{s} is there already, for the table {s}: run it with lynz migrate, or write over it with force", .{ old.?, table });

    var fields: []const Field = if (there) |t| t.fields else &.{};
    if (there == null) {
        var list: std.ArrayList(Field) = .empty;
        for (if (words.len > 0) words else &[_][]const u8{"title"}) |w| {
            const f = try Field.read(k, w);
            // (every table gets this one)
            if (std.mem.eql(u8, f.name, "created_at")) return k.refusal.no(422, "every table has a created_at already", .{});
            for (list.items) |x| if (std.mem.eql(u8, x.name, f.name)) return k.refusal.no(422, "There are two fields {s}", .{f.name});
            try list.append(a, f);
        }
        fields = list.items;
    }
    if (fields.len > max_fields) return k.refusal.no(422, "A page for {d} fields: {d} is the most", .{ fields.len, max_fields });

    const one = try singular(a, slug);
    const source = try code(a, slug, one, table, there orelse .{ .table = table, .key = .{}, .fields = fields, .left_out = &.{}, .lacks = false }, options);
    // Another page has its address, or its functions' names
    if (try k.problemWith(&cfg, page, source)) |p| return k.refusal.no(422, "The page wouldn't work here, so nothing was written: {s}: {s}", .{ p.file, p.message });

    var made: std.ArrayList([]const u8) = .empty;
    if (known.items.len == 0 or known.items[0].planned) if (cfg.database == null) {
        var env = env_mod.Env.init(a);
        env.loadFile(k.io, try k.path(".env")) catch |err| if (err != error.EnvUnreadable) return err else return k.refusal.no(422, ".env can't be read, and it may name the database", .{});
        if (cfg.databasePath(env.get("DB_PATH")) == null) {
            const json = try withKey(k, "database", "database/app.sqlite") orelse return k.refusal.no(422, "lyn.json says that there is no database: write \"database\": \"database/app.sqlite\" there", .{});
            try k.write("lyn.json", json, true);
            try made.append(a, "lyn.json");
        }
    };
    if (there == null) {
        const path = old orelse try migrationPath(k, cfg.migrations_dir, try std.fmt.allocPrint(a, "create_{s}", .{table}));
        try k.write(path, try tableSql(a, table, fields), options.force);
        try made.append(a, path);
    }
    try k.write(page, source, options.force);
    try made.append(a, page);
    return .{
        .files = made.items,
        .page = page,
        .component = try std.fmt.allocPrint(a, "{s}Page", .{try camel(a, one)}),
        .route = try std.fmt.allocPrint(a, "/{s}", .{slug}),
        .table = table,
        .migrate = there == null or is_planned,
    };
}

/// Who may open the page, and what lets somebody in: said when it was written.
pub fn wayIn(k: Kit, cfg: *const settings.ProjectConfig, made: Crud, options: Options) ![]const u8 {
    const a = k.a;
    const slug = made.route[1..];
    if (options.public) return "Everybody can open it and change the rows: before others can reach the app, write it again without --public.\n";
    const who = try std.fmt.allocPrint(a, "Only accounts with the permissions {s}.view, {s}.save and {s}.delete can open it and change the rows.", .{ slug, slug, slug });
    const boot = if (cfg.bootstrap) |b| files.read(a, k.io, try k.path(b), 1024 * 1024) catch "" else "";
    if (std.mem.indexOf(u8, boot, "useUsers(") == null) return std.fmt.allocPrint(a, "{s}\nThis app has no sign-in (docs/auth-and-middleware.md): while you develop, you may open it on this computer; in production only who is signed in to the Admin Console may. With --public everybody can.\n", .{who});
    var scan = try project.ProjectScan.scan(a, k.io, k.dir);
    defer scan.deinit();
    var register = false;
    var login = false;
    for (scan.routes.items) |r| {
        register = register or std.mem.eql(u8, r.path, "/register");
        login = login or std.mem.eql(u8, r.path, "/login");
    }
    const at = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{cfg.port});
    return std.fmt.allocPrint(a,
        \\{s}
        \\{s}{s}{s}
        \\{s}The role "admin" has every permission. To give it to an account, run this in Studio ({s}/_lyn/studio, Database, with "Allow write queries"):
        \\  INSERT INTO lyn_user_roles (user_id, role_id) SELECT id, 'admin' FROM users WHERE email = 'you@example.com'
        \\Or make a role of your own with these permissions in the Admin Console ({s}/_lyn/admin, Access Control). With --public everybody can open the page.
        \\
    , .{
        who,
        if (register) "Make an account at " else if (login) "Sign in at " else "The app has no sign-in page (/login): docs/auth-and-middleware.md has one.",
        if (register or login) at else "",
        if (register) "/register" else if (login) "/login" else "",
        if (std.mem.indexOf(u8, boot, "\"admin\"") != null) "" else try std.fmt.allocPrint(a, "Put this into setup in {s}:\n  try s.permissions.saveRole(\"admin\", \"Admin\", \"May do everything\", &.{{\"*\"}});\n", .{cfg.bootstrap.?}),
        at,
        at,
    });
}

fn code(a: Allocator, slug: []const u8, one: []const u8, table: []const u8, shape: Shape, options: Options) ![]const u8 {
    const key = shape.key;
    const fields = shape.fields;
    var o: Out = .{ .a = a };
    const name = try camel(a, one);
    const many = try camel(a, slug);
    const title = try label(a, table);
    const from = try sqlName(a, table);
    const id = try sqlName(a, key.column);
    const id_label = if (std.ascii.eqlIgnoreCase(key.column, "id")) "Id" else try label(a, key.column);

    try o.put("// Written by lynz make:crud, to change as you like\nconst std = @import(\"std\");\nconst lyn = @import(\"lyn\");\n\n", .{});
    if (shape.left_out.len > 0) try o.put("// Left out: {s}. The page neither shows nor changes {s}.\n{s}\n", .{
        try std.mem.join(a, ", ", shape.left_out),
        if (shape.left_out.len == 1) "it" else "them",
        if (shape.lacks) try std.fmt.allocPrint(a, "// A new row needs a value for what can't be empty: set it in save{s}.\n", .{name}) else "",
    });
    var whole = !key.text;
    for (fields) |f| whole = whole or f.kind == .int;
    if (whole) try o.put("// (Whole numbers are texts here, as a browser rounds those past 9007199254740991)\n", .{});
    try o.put("pub const {s} = struct {{\n    id: []const u8,\n", .{name});
    for (fields) |f| try o.put("    {s}: {s},\n", .{ f.name, switch (f.kind) {
        .float => if (f.nullable) "?f64" else "f64",
        .bool => "bool",
        else => "[]const u8",
    } });
    try o.put("}};\n\n/// What the form sends: numbers as they were typed, which are read below.\npub const {s}Form = struct {{\n", .{name});
    if (key.text) try o.put("    new_id: []const u8 = \"\",\n", .{});
    for (fields) |f| try o.put("    {s}: {s},\n", .{ f.name, if (f.kind == .bool) "bool" else "[]const u8" });
    try o.put("}};\n\n/// The rows as they are after a change, or why nothing was changed.\npub const {s}Saved = struct {{ problem: []const u8 = \"\", rows: []const {s} = &.{{}} }};\n\n", .{ many, name });

    // The rows. One without a key that SQLite doesn't give can't be changed by it, so it isn't here
    // (Named with their table: "id" alone is the text in ORDER BY)
    const row_id = try std.fmt.allocPrint(a, "{s}.{s}", .{ from, id });
    try o.put("// (No browser can call this one: only the page and the functions below do)\nfn list{s}(allocator: std.mem.Allocator) ![]const {s} {{\n    const db = try lyn.db.default();\n    var res = try db.query(allocator, \"SELECT CAST({s} AS TEXT) AS id", .{ many, name, id });
    for (fields) |f| {
        const c = try sqlName(a, f.name);
        switch (f.kind) {
            .float => if (f.nullable) try o.put(", {s}", .{c}) else try o.put(", COALESCE({s}, 0) AS {s}", .{ c, c }),
            .bool => try o.put(", COALESCE({s}, 0) AS {s}", .{ c, c }),
            else => try o.put(", COALESCE(CAST({s} AS TEXT), '') AS {s}", .{ c, c }),
        }
    }
    const only = if (key.given) "" else if (key.text) try std.fmt.allocPrint(a, " WHERE {s} <> ''", .{row_id}) else try std.fmt.allocPrint(a, " WHERE {s} IS NOT NULL", .{row_id});
    try o.put(" FROM {s}{s} ORDER BY {s}{s} LIMIT {d}\", &.{{}});\n    defer res.deinit();\n    return res.as({s}, allocator);\n}}\n\n", .{ from, only, row_id, if (key.text) "" else " DESC", @as(u32, if (options.virtual_list) 10_000 else 200), name });

    const auth = if (options.auth and !options.public) "//lyn:auth\n" else "";
    const Need = struct {
        fn line(al: Allocator, open: bool, of: []const u8, what: []const u8, says: []const u8, group: []const u8) ![]const u8 {
            return if (open) "" else std.fmt.allocPrint(al, "//lyn:permission {s}.{s} label=\"{s} {s}\" group=\"{s}\"\n", .{ of, what, says, group, group });
        }
    };
    try o.put("/// {s}\n{s}{s}pub fn save{s}(allocator: std.mem.Allocator, id: []const u8, form: {s}Form) !{s}Saved {{\n", .{
        if (key.text) try std.fmt.allocPrint(a, "With an empty id, a new one: `new_id` is its {s}, and one is made when that is empty too", .{id_label}) else "With an empty id, a new one", try Need.line(a, options.public, slug, "save", "Add and change", title), auth, name, name, many,
    });
    for (fields) |f| {
        const l = try label(a, f.name);
        switch (f.kind) {
            .bool => {},
            .int, .float => {
                const t, const reads, const what = if (f.kind == .int) .{ "i64", "wholeNumber", "whole number" } else .{ "f64", "decimalNumber", "number" };
                if (f.nullable) try o.put("    const {s}_value: ?{s} = if (std.mem.trim(u8, form.{s}, \" \").len == 0) null else {s}(form.{s}) orelse return .{{ .problem = \"{s} is a {s}\" }};\n", .{ f.name, t, f.name, reads, f.name, l, what }) else try o.put("    const {s}_value = {s}(form.{s}) orelse return .{{ .problem = \"{s} is a {s}\" }};\n", .{ f.name, reads, f.name, l, what });
            },
            else => {
                try o.put("    const {s}_value = std.mem.trim(u8, form.{s}, \" \\t\\r\\n\");\n", .{ f.name, f.name });
                if (!f.optional) try o.put("    if ({s}_value.len == 0) return .{{ .problem = \"{s} is missing\" }};\n", .{ f.name, l });
                if (f.kind == .date) try o.put("    if ({s}_value.len > 0 and !isDate({s}_value)) return .{{ .problem = \"{s} is a date like 2026-12-31\" }};\n", .{ f.name, f.name, l }) else try o.put("    if ({s}_value.len > {d}) return .{{ .problem = \"{s} is too long\" }};\n", .{ f.name, if (f.kind == .text) 20_000 else f.longest, l });
            },
        }
    }
    if (key.text) try o.put("    const new_id = std.mem.trim(u8, form.new_id, \" \\t\\r\\n\");\n    if (new_id.len > 255) return .{{ .problem = \"{s} is too long\" }};\n", .{id_label});
    if (!key.text) try o.put("    const row = if (id.len == 0) 0 else wholeNumber(id) orelse return .{{ .problem = \"It isn't there any more\" }};\n", .{});
    try o.put("    const db = try lyn.db.default();\n    const wrong: {s}Saved = .{{ .problem = \"The database doesn't take this: is there one like it already?\" }};\n    if (id.len == 0) {{\n        ", .{many});
    var names: Out = .{ .a = a };
    var marks: Out = .{ .a = a };
    var sets: Out = .{ .a = a };
    var values: Out = .{ .a = a };
    var changes: Out = .{ .a = a };
    for (fields, 0..) |f, i| {
        const comma = if (i > 0) ", " else "";
        const c = try sqlName(a, f.name);
        try names.put("{s}{s}", .{ comma, c });
        try marks.put("{s}?", .{comma});
        // (a box that isn't ticked says nothing about a value that wasn't known, and a text that nobody touched keeps its spaces)
        if (f.nullable and f.kind == .bool) try sets.put("{s}{s} = CASE WHEN ? THEN 1 WHEN {s} IS NOT NULL THEN 0 END", .{ comma, c, c }) else if (f.isText()) try sets.put("{s}{s} = CASE WHEN CAST({s} AS TEXT) = ? THEN {s} ELSE ? END", .{ comma, c, c, c }) else try sets.put("{s}{s} = ?", .{ comma, c });
        const value = switch (f.kind) {
            .bool => try std.fmt.allocPrint(a, ".{{ .bool_val = form.{s} }}", .{f.name}),
            .int, .float => if (f.nullable) try std.fmt.allocPrint(a, "if ({s}_value) |n| .{{ .{t} = n }} else .{{ .null_val = {{}} }}", .{ f.name, f.kind }) else try std.fmt.allocPrint(a, ".{{ .{t} = {s}_value }}", .{ f.kind, f.name }),
            else => if (f.nullable) try std.fmt.allocPrint(a, "if ({s}_value.len > 0) .{{ .text = {s}_value }} else .{{ .null_val = {{}} }}", .{ f.name, f.name }) else try std.fmt.allocPrint(a, ".{{ .text = {s}_value }}", .{f.name}),
        };
        try values.put("{s}{s}", .{ comma, value });
        if (f.isText()) try changes.put("{s}.{{ .text = form.{s} }}, {s}", .{ comma, f.name, value }) else try changes.put("{s}{s}", .{ comma, value });
    }
    if (key.given) {
        try o.put("const added = db.execute(\"INSERT INTO {s} ({s}) VALUES ({s})\", &.{{ {s} }}) catch return wrong;\n        if (added == 0) return wrong;\n", .{ from, names.text.items, marks.text.items, values.text.items });
    } else if (key.text) {
        try o.put("const added = db.execute(\"INSERT INTO {s} ({s}, {s}) VALUES (COALESCE(NULLIF(?, ''), lower(hex(randomblob(16)))), {s}) ON CONFLICT ({s}) DO NOTHING\", &.{{ .{{ .text = new_id }}, {s} }}) catch return wrong;\n        if (added == 0) return .{{ .problem = \"There is one with this {s} already\" }};\n", .{ from, id, names.text.items, marks.text.items, id, values.text.items, id_label });
    } else {
        try o.put("const added = db.execute(\"INSERT INTO {s} ({s}, {s}) VALUES ((SELECT COALESCE(MAX({s}), 0) + 1 FROM {s}), {s})\", &.{{ {s} }}) catch return wrong;\n        if (added == 0) return wrong;\n", .{ from, id, names.text.items, id, from, marks.text.items, values.text.items });
    }
    const row_value = if (key.text) ".{ .text = id }" else ".{ .int = row }";
    try o.put("    }} else {{\n        const changed = db.execute(\"UPDATE {s} SET {s} WHERE {s} = ?\", &.{{ {s}, {s} }}) catch return wrong;\n        if (changed == 0) return .{{ .problem = \"Nothing was changed: it isn't there any more, or the database refuses it\" }};\n    }}\n    return .{{ .rows = try list{s}(allocator) }};\n}}\n\n", .{ from, sets.text.items, id, changes.text.items, row_value, many });
    try o.put("{s}{s}pub fn delete{s}(allocator: std.mem.Allocator, id: []const u8) !{s}Saved {{\n", .{ try Need.line(a, options.public, slug, "delete", "Delete", title), auth, name, many });
    if (!key.text) try o.put("    const row = wholeNumber(id) orelse return .{{ .problem = \"It isn't there any more\", .rows = try list{s}(allocator) }};\n", .{many});
    try o.put("    const db = try lyn.db.default();\n    const deleted = db.execute(\"DELETE FROM {s} WHERE {s} = ?\", &.{{{s}}}) catch 0;\n    const still = try db.query(allocator, \"SELECT 1 FROM {s} WHERE {s} = ?\", &.{{{s}}});\n    const problem = if (still.rows.items.len > 0) \"The database doesn't let it go: something else needs it\" else if (deleted == 0) \"It isn't there any more\" else \"\";\n    return .{{ .problem = problem, .rows = try list{s}(allocator) }};\n}}\n\n", .{ from, id, row_value, from, id, row_value, many });
    // (Zig's own reading takes `1_0` and `0x10` too, which nobody types for a number)
    if (whole) {
        try o.put("fn wholeNumber(text: []const u8) ?i64 {{\n    const t = std.mem.trim(u8, text, \" \");\n    for (t) |c| if (!std.ascii.isDigit(c) and c != '-' and c != '+') return null;\n    return std.fmt.parseInt(i64, t, 10) catch null;\n}}\n\n", .{});
    }
    for (fields) |f| if (f.kind == .float) {
        try o.put("fn decimalNumber(text: []const u8) ?f64 {{\n    const t = std.mem.trim(u8, text, \" \");\n    for (t) |c| if (std.mem.indexOfScalar(u8, \"0123456789+-.eE\", c) == null) return null;\n    const n = std.fmt.parseFloat(f64, t) catch return null;\n    return if (std.math.isFinite(n)) n else null;\n}}\n\n", .{});
        break;
    };
    for (fields) |f| if (f.kind == .date) {
        try o.put("fn isDate(text: []const u8) bool {{\n    if (text.len != 10) return false;\n    for (text, 0..) |c, i| if (if (i == 4 or i == 7) c != '-' else !std.ascii.isDigit(c)) return false;\n    return true;\n}}\n\n", .{});
        break;
    };

    // The page
    try o.put("//lyn:route GET /{s}\n{s}{s}pub fn {s}Page(allocator: std.mem.Allocator) !lyn.Node {{\n    var rows = lyn.state(try list{s}(allocator));\n    var editing = lyn.state(\"\");\n    var problem = lyn.state(\"\");\n", .{ slug, try Need.line(a, options.public, slug, "view", "View", title), auth, name, many });
    if (options.virtual_list) try o.put("    var from = lyn.state(@as(usize, 0));\n", .{});
    if (key.text) try o.put("    var new_id = lyn.state(\"\");\n", .{});
    for (fields) |f| try o.put("    var new_{s} = lyn.state({s});\n", .{ f.name, if (f.kind == .bool) "false" else "\"\"" });
    try o.put("    lyn.title(\"{s}\");\n    return (\n        <main>\n            <h1>{s}</h1>\n            <p role=\"alert\">{{problem}}</p>\n            <form onSubmit={{(e) => {{\n                e.preventDefault();\n                const done = save{s}(editing, .{{ ", .{ title, title, name });
    if (key.text) try o.put(".new_id = new_id, ", .{});
    for (fields, 0..) |f, i| try o.put("{s}.{s} = new_{s}", .{ if (i > 0) ", " else "", f.name, f.name });
    try o.put(" }});\n                problem = done.problem;\n                if (done.problem.len == 0) {{\n                    rows = done.rows;\n                    editing = \"\";\n", .{});
    if (key.text) try o.put("                    new_id = \"\";\n", .{});
    for (fields) |f| try o.put("                    new_{s} = {s};\n", .{ f.name, if (f.kind == .bool) "false" else "\"\"" });
    try o.put("                }}\n            }}}}>\n", .{});
    if (key.text) try o.put("                <label>{s} <input value={{new_id}} onInput={{(e) => new_id = e.target.value}} placeholder=\"for a new one; made when it is empty\" /></label>\n", .{id_label});
    for (fields) |f| {
        try o.put("                <label>{s} ", .{try label(a, f.name)});
        switch (f.kind) {
            .bool => try o.put("<input type=\"checkbox\" checked={{new_{s}}} onChange={{(e) => new_{s} = e.target.checked}} />", .{ f.name, f.name }),
            .text => try o.put("<textarea value={{new_{s}}} onInput={{(e) => new_{s} = e.target.value}}></textarea>", .{ f.name, f.name }),
            else => try o.put("<input {s}value={{new_{s}}} onInput={{(e) => new_{s} = e.target.value}} />", .{ switch (f.kind) {
                .int => "type=\"number\" ",
                .float => "type=\"number\" step=\"any\" ",
                .date => "type=\"date\" ",
                else => "",
            }, f.name, f.name }),
        }
        try o.put("</label>\n", .{});
    }
    try o.put("                <button type=\"submit\">{{if (editing.len == 0) \"Add\" else \"Save\"}}</button>\n            </form>\n", .{});
    if (options.virtual_list) try o.put(
        \\            <p>
        \\                <button type="button" disabled={{from == 0}} onClick={{() => from = @max(0, from - 50)}}>Previous</button>
        \\                {{@min(from + 1, rows.len)}} to {{@min(from + 50, rows.len)}} of {{rows.len}}
        \\                <button type="button" disabled={{from + 50 >= rows.len}} onClick={{() => from += 50}}>Next</button>
        \\            </p>
        \\
    , .{});
    try o.put("            <table>\n                <thead><tr>", .{});
    if (key.text) try o.put("<th>{s}</th>", .{id_label});
    for (fields) |f| try o.put("<th>{s}</th>", .{try label(a, f.name)});
    try o.put("<th></th></tr></thead>\n                <tbody>{{lyn.map({s}, (r) => <tr key={{r.id}}>", .{if (options.virtual_list) "rows[@min(from, rows.len)..@min(from + 50, rows.len)]" else "rows"});
    if (key.text) try o.put("<td>{{r.id}}</td>", .{});
    for (fields) |f| if (f.kind == .bool) try o.put("<td>{{if (r.{s}) \"yes\" else \"no\"}}</td>", .{f.name}) else try o.put("<td>{{r.{s}}}</td>", .{f.name});
    try o.put("<td><button type=\"button\" onClick={{() => {{ editing = r.id; problem = \"\";", .{});
    for (fields) |f| if (f.kind != .float) try o.put(" new_{s} = r.{s};", .{ f.name, f.name }) else if (f.nullable) try o.put(" new_{s} = if (r.{s}) |n| \"\" ++ n else \"\";", .{ f.name, f.name }) else try o.put(" new_{s} = \"\" ++ r.{s};", .{ f.name, f.name });
    try o.put(" }}}}>Edit</button> <button type=\"button\" onClick={{() => {{ const done = delete{s}(r.id); problem = done.problem; rows = done.rows; }}}}>Delete</button></td></tr>)}}</tbody>\n            </table>\n        </main>\n    );\n}}\n", .{name});
    return o.text.items;
}

const T = std.testing;

test "names of tables, one and several" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][3][]const u8{
        .{ "OrderItem", "order_item", "order_items" }, .{ "category", "category", "categories" },      .{ "box", "box", "boxes" },
        .{ "Person", "person", "people" },             .{ "news", "news", "news" },                    .{ "day", "day", "days" },
        .{ "address", "address", "addresses" },        .{ "Order item", "order_item", "order_items" }, .{ "HTTPLog", "httplog", "httplogs" },
        .{ "status", "status", "statuses" },           .{ "crash", "crash", "crashes" },
    }) |c| {
        try T.expectEqualStrings(c[1], try snake(a, c[0]));
        try T.expectEqualStrings(c[2], try plural(a, c[1]));
        try T.expectEqualStrings(c[2], try plural(a, c[2]));
        try T.expectEqualStrings(c[1], try singular(a, c[2]));
        try T.expectEqualStrings(c[1], try singular(a, c[1]));
    }
}

test "a page for a table that isn't there: with its migration, once, and a database for an app without one" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    try box.put("lyn.json", "{\n  \"sources\": \"web\", \"pages\": \"web/site\", \"migrations\": \"db/changes\"\n}\n");
    const c = try generate(k, "OrderItem", &.{ "title", "price:float", "count:integer", "note:text:nullable", "due:date?", "done:bool", "type", "order:int" }, .{});
    try T.expectEqualStrings("web/site/order_items.lynz", c.page);
    try T.expectEqualStrings("/order_items", c.route);
    try T.expectEqualStrings("OrderItemPage", c.component);
    try T.expectEqual(@as(usize, 3), c.files.len);
    try T.expect(c.migrate and std.mem.startsWith(u8, c.files[1], "db/changes/"));
    try T.expect(std.mem.indexOf(u8, try box.read("lyn.json"), "\"database\": \"database/app.sqlite\"") != null);
    const first = try box.read(c.page);
    try T.expect(std.mem.indexOf(u8, first, "//lyn:auth") == null);
    // A row has values; a form has what was typed, and a box that is ticked or not
    for ([_][]const u8{ "    price: f64,\n    count: []const u8,\n", "    price: []const u8,\n    count: []const u8,\n" }) |part| try T.expectEqual(1, std.mem.count(u8, first, part));
    try T.expectEqual(2, std.mem.count(u8, first, "    done: bool,\n"));
    // A second time: it is there, and with force it is written again, with the same migration
    try box.expectRefused(409, "already there", generate(k, "OrderItem", &.{}, .{}));
    try box.expectRefused(409, "already there", generate(k, "order items", &.{}, .{}));
    const again = try generate(k, "OrderItem", &.{"title"}, .{ .force = true, .auth = true, .virtual_list = true });
    try T.expectEqual(@as(usize, 2), again.files.len);
    try T.expectEqualStrings(c.files[1], again.files[0]);
    const page = try box.read(c.page);
    try T.expectEqual(@as(usize, 3), std.mem.count(u8, page, "//lyn:auth\n"));
    try T.expect(std.mem.indexOf(u8, page, "from + 50") != null);
    // The columns of the migration, when no fields are given
    const third = try generate(k, "order_items", &.{}, .{ .force = true });
    try T.expect(third.migrate and third.files.len == 1);

    for ([_][2][]const u8{ .{ "id:int", "id" }, .{ "a:blob", "type" }, .{ "const", "word of Zig" }, .{ "x;DROP", "letters" }, .{ "a:int?", "empty" }, .{ "created_at", "created_at" }, .{ "", "letter" }, .{ "\u{e9}t\u{e9}", "letter" } }) |bad| {
        try box.expectRefused(422, bad[1], generate(k, "Other", &.{bad[0]}, .{}));
    }
    try box.expectRefused(422, "two fields", generate(k, "Other", &.{ "a", "A" }, .{}));
    for ([_][]const u8{ "", "../evil", "1x", "a\x00b", "a\"b", "\u{1fad6}" }) |bad| try box.expectRefused(422, "", generate(k, bad, &.{}, .{}));
    // Nothing of these was written
    try T.expectEqual(null, files.kindOf(T.io, try k.path("web/site/others.lynz")));
    // A page with this address is there under another name
    try box.put("web/site/shop.lynz", "const lyn = @import(\"lyn\");\n//lyn:route GET /things\npub fn Shop() lyn.Node { return (<main>x</main>); }\n");
    try box.expectRefused(422, "wouldn't work here", generate(k, "thing", &.{}, .{}));
    try box.put("lyn.json", "{\"database\": null}");
    try box.expectRefused(422, "no database", generate(k, "book", &.{}, .{}));
    try box.put("lyn.json", "{\"pages\": false, \"database\": \"x.sqlite\"}");
    try T.expectEqualStrings("ui/books.lynz", (try generate(k, "book", &.{}, .{})).page);
}

test "a table that is there is the one to use, whatever it is called" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    try box.put("lyn.json", "{\"database\": \"data.sqlite\"}");
    {
        var conn = try db_mod.Connection.openSqlite(T.allocator, try k.path("data.sqlite"), true);
        defer conn.deinit();
        try conn.exec(
            \\CREATE TABLE person (id INTEGER PRIMARY KEY, name VARCHAR(80) NOT NULL, age INT, height DECIMAL(5,2), born DATE, bio TEXT, active BOOLEAN DEFAULT 1, password_hash TEXT, photo BLOB, created_at TEXT, "Odd Name" TEXT);
            \\CREATE TABLE "order-lines" (code TEXT PRIMARY KEY, "order" INTEGER NOT NULL, "type" TEXT);
            \\CREATE TABLE seats (row_no INT PRIMARY KEY, guest TEXT NOT NULL) WITHOUT ROWID;
            \\CREATE TABLE pairs (a INT, b INT, c TEXT, PRIMARY KEY (a, b));
            \\CREATE TABLE loose (a TEXT);
            \\CREATE TABLE bare (id INTEGER PRIMARY KEY);
            \\CREATE TABLE secrets (id INTEGER PRIMARY KEY, name TEXT, api_token TEXT NOT NULL);
            \\CREATE TABLE keys (id INTEGER PRIMARY KEY, role TEXT, api_key TEXT);
            \\CREATE TABLE logins (token TEXT PRIMARY KEY, name TEXT);
            \\CREATE TABLE "tab;le" (id INTEGER PRIMARY KEY, name TEXT);
        );
    }
    const person = try generate(k, "People", &.{}, .{});
    try T.expectEqualStrings("person", person.table);
    try T.expect(!person.migrate and person.files.len == 1);
    const page = try box.read(person.page);
    for ([_][]const u8{ "height: ?f64", "age_value: ?i64", "active: bool", "isDate(born_value)", "bio_value.len > 20000" }) |want| try T.expect(std.mem.indexOf(u8, page, want) != null);
    try T.expect(std.mem.indexOf(u8, page, "\n// Left out: password_hash. The page neither shows nor changes it.\n\n// (Whole numbers are texts here") != null);
    try T.expectEqual(1, std.mem.count(u8, page, "password_hash"));
    for ([_][]const u8{ "photo", "created_at", "Odd" }) |no| try T.expect(std.mem.indexOf(u8, page, no) == null);
    const lines = try generate(k, "order-lines", &.{}, .{});
    try T.expectEqualStrings("order-lines", lines.table);
    try T.expectEqualStrings("/order_lines", lines.route);
    try T.expect(std.mem.indexOf(u8, try box.read(lines.page), "randomblob(16)") != null);
    try T.expect(std.mem.indexOf(u8, try box.read((try generate(k, "seat", &.{}, .{})).page), "COALESCE(MAX(") != null);
    try box.expectRefused(422, "has no column x", generate(k, "seats", &.{"x"}, .{ .force = true }));
    try box.expectRefused(422, "primary key", generate(k, "seats", &.{"row_no"}, .{ .force = true }));
    try box.expectRefused(422, "BLOB", generate(k, "people", &.{"photo"}, .{ .force = true }));
    try box.expectRefused(422, "can't be on a page", generate(k, "people", &.{"Odd Name"}, .{ .force = true }));
    try box.expectRefused(422, "primary key", generate(k, "pairs", &.{}, .{}));
    try box.expectRefused(422, "primary key", generate(k, "loose", &.{}, .{}));
    try box.expectRefused(422, "no column", generate(k, "bare", &.{}, .{}));
    const secret = try box.read((try generate(k, "secret", &.{}, .{})).page);
    try T.expect(std.mem.indexOf(u8, secret, "// Left out: api_token (needs a value). The page neither shows nor changes it.\n// A new row needs a value for what can't be empty: set it in saveSecret.\n") != null);
    // What the developer names is on the page, with the type that the table has
    const named = try box.read((try generate(k, "secret", &.{"API_TOKEN:int"}, .{ .force = true })).page);
    try T.expect(std.mem.indexOf(u8, named, "Left out") == null and std.mem.indexOf(u8, named, "    api_token: []const u8,\n") != null and std.mem.indexOf(u8, named, "name:") == null);
    try box.expectRefused(422, "hold secrets or rights by their names (role, api_key)", generate(k, "keys", &.{}, .{}));
    try box.expectRefused(422, "mustn't show", generate(k, "logins", &.{}, .{}));
    try box.expectRefused(422, "its name", generate(k, "tab;le", &.{}, .{}));
}

test "the columns that a page leaves out by their names" {
    for ([_][]const u8{ "password", "password_hash", "PasswordHash", "remember_token", "api_key", "client_secret", "hash", "otp_code", "salt", "role", "Roles", "is_admin", "is_staff", "is_superuser", "admin", "permissions", "extra_permissions" }) |x| {
        errdefer std.debug.print("{s}\n", .{x});
        try T.expect(keptOff(x));
    }
    for ([_][]const u8{ "name", "email", "joined_by", "footprint", "hashtag", "rolex", "administrator_note", "desalted", "adminship", "is_active" }) |x| {
        errdefer std.debug.print("{s}\n", .{x});
        try T.expect(!keptOff(x));
    }
}

test "the same page twice at once is made once" {
    if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    const Worker = struct {
        fn run(dir: []const u8, made: *std.atomic.Value(u32)) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            var refusal: uikit.Refusal = .{ .a = arena.allocator() };
            _ = generate(.{ .a = arena.allocator(), .io = T.io, .dir = dir, .refusal = &refusal }, "note", &.{}, .{}) catch return;
            _ = made.fetchAdd(1, .monotonic);
        }
    };
    var made: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ k.dir, &made });
    for (threads) |t| t.join();
    try T.expectEqual(@as(u32, 1), made.load(.monotonic));
    var d = try std.Io.Dir.cwd().openDir(T.io, try k.path("database/migrations"), .{ .iterate = true });
    defer d.close(T.io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(T.io)) |_| n += 1;
    try T.expectEqual(@as(usize, 1), n);
}
