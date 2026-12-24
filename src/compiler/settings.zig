//! `lyn.json`: the project's settings, with the same names in every port of Lyn (docs/project-structure.md). A key with a
//! wrong value is named and its default used, so that the others still count; only without `sources` or `bootstrap` can
//! the app not start, as it would run without its pages, or without its sign-in and access rules.
const std = @import("std");
const source_file = @import("source_file.zig");

/// Something that lyn.json says wrongly, and the line it is in (1 when that isn't known).
pub const Problem = struct { line: usize, message: []const u8 };

pub const default_port: u16 = 8080;

/// `my-shop` as "My Shop". (Letters, digits and spaces: nothing that .env or JSON reads as something else.)
pub fn titleOf(a: std.mem.Allocator, folder: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var start = true;
    for (folder) |c| {
        if (std.ascii.isAlphanumeric(c) or c >= 0x80) {
            if (start and out.items.len > 0) try out.append(a, ' ');
            try out.append(a, if (start) std.ascii.toUpper(c) else c);
            start = false;
        } else start = true;
    }
    return if (out.items.len == 0 or !std.unicode.utf8ValidateSlice(out.items)) "Lyn App" else out.items;
}

pub const ProjectConfig = struct {
    arena: *std.heap.ArenaAllocator,
    /// The app's name: the Admin Console's title, and the pages' titles without one of their own.
    name: ?[]const u8 = null,
    sources_dir: []const u8 = "ui",
    /// The folder of the pages, null for none (`"pages": false`).
    pages_dir: ?[]const u8 = "ui/pages",
    /// Where the pages are in the sources folder, with a `/` at the end: "pages/".
    pages_rel: ?[]const u8 = "pages/",
    components_dir: []const u8 = "ui/components",
    /// What the generators name source files: one of `source_file.extensions`. Files of both are always read.
    extension: []const u8 = source_file.extensions[0],
    public_dir: []const u8 = "public",
    cache_dir: []const u8 = ".lyn-cache",
    /// The cache folder as lyn.json has it, when that can't be used: `lynz clear` says so.
    cache_wanted: ?[]const u8 = null,
    /// "spa" or "mpa"
    navigation: []const u8 = "spa",
    bootstrap: ?[]const u8 = null,
    /// The SQLite database of an app whose `.env` names no other.
    database: ?[]const u8 = null,
    migrations_dir: []const u8 = "database/migrations",
    port: u16 = default_port,

    problems: std.ArrayList(Problem) = .empty,
    /// A line for each old folder that the project still uses, which names the new one.
    notices: std.ArrayList([]const u8) = .empty,
    /// The app can't start with this: `sources` or `bootstrap` can't be read.
    fatal: bool = false,
    /// lyn.json says itself where the migrations are.
    has_migrations: bool = false,

    pub fn deinit(self: *ProjectConfig, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }

    pub fn loadOrDefault(allocator: std.mem.Allocator, io: std.Io, project_root: []const u8) !ProjectConfig {
        const cfg_path = try std.fs.path.join(allocator, &.{ project_root, "lyn.json" });
        defer allocator.free(cfg_path);
        var failed: ?anyerror = null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(1024 * 1024)) catch |err| blk: {
            if (err != error.FileNotFound and err != error.NotDir) failed = err;
            break :blk null;
        };
        defer if (bytes) |b| allocator.free(b);
        var cfg = try parse(allocator, bytes);
        errdefer cfg.deinit(allocator);
        if (failed) |err| {
            cfg.fatal = true;
            try cfg.problem(1, "it can't be read: {s}", .{@errorName(err)});
        }
        try cfg.findOldFolders(io, project_root);
        return cfg;
    }

    /// The settings of a lyn.json file's contents (null: no lyn.json): the defaults where it says nothing.
    pub fn parse(allocator: std.mem.Allocator, bytes: ?[]const u8) !ProjectConfig {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(allocator);
        var cfg: ProjectConfig = .{ .arena = arena };
        errdefer cfg.deinit(allocator);
        if (bytes) |b| try cfg.read(b);
        return cfg;
    }

    fn problem(self: *ProjectConfig, line: usize, comptime fmt: []const u8, args: anytype) !void {
        const a = self.arena.allocator();
        try self.problems.append(a, .{ .line = line, .message = try std.fmt.allocPrint(a, "lyn.json: " ++ fmt, args) });
    }

    fn read(self: *ProjectConfig, given: []const u8) !void {
        const a = self.arena.allocator();
        // (some editors on Windows put a byte order mark first)
        const bytes = if (std.mem.startsWith(u8, given, "\xef\xbb\xbf")) given[3..] else given;
        var diag: std.json.Diagnostics = .{};
        var scanner = std.json.Scanner.initCompleteInput(a, bytes);
        scanner.enableDiagnostics(&diag);
        const value = std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{ .allocate = .alloc_always }) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.fatal = true;
            return self.problem(@intCast(diag.getLine()), "it isn't valid JSON (line {d}, column {d}{s})", .{ diag.getLine(), diag.getColumn(), if (err == error.DuplicateField) ": a key is there twice" else "" });
        };
        if (value != .object) {
            self.fatal = true;
            return self.problem(1, "it has to be an object, like {{\"name\": \"My app\"}}", .{});
        }
        const obj = value.object;
        const at: Where = .{ .bytes = bytes };

        if (obj.get("name")) |v| {
            if (textOf(v)) |t| self.name = t else try self.problem(at.line("name"), "\"name\" has to be a text: none is used", .{});
        }
        if (obj.get("sources")) |v| {
            const folders: []const []const u8 = switch (v) {
                .string => |s| try a.dupe([]const u8, &.{s}),
                .object => |o| o.keys(),
                .array => |list| blk: {
                    const out = try a.alloc([]const u8, list.items.len);
                    for (list.items, out) |x, *o| o.* = if (x == .string) x.string else "";
                    break :blk out;
                },
                else => &.{},
            };
            const wrong = for (folders) |f| {
                if (cleanPath(f) == null) break true;
            } else folders.len == 0;
            if (wrong) {
                self.fatal = true;
                try self.problem(at.line("sources"), "\"sources\" has to be a folder, a list of folders or an object with folders as its keys, like {{\"ui\": \"\"}}", .{});
            } else {
                self.sources_dir = cleanPath(folders[0]).?;
                if (folders.len > 1) try self.problem(at.line("sources"), "\"sources\" has {d} folders: only the first, \"{s}\", is read", .{ folders.len, self.sources_dir });
            }
        }
        if (obj.get("bootstrap")) |v| if (v != .null) {
            if (pathOf(v)) |p| self.bootstrap = p else {
                self.fatal = true;
                try self.problem(at.line("bootstrap"), "\"bootstrap\" has to be the path of a Zig file, like \"app/boot.zig\"", .{});
            }
        };

        self.pages_dir = try std.fmt.allocPrint(a, "{s}/pages", .{self.sources_dir});
        if (obj.get("pages")) |v| {
            const inside: ?[]const u8 = if (pathOf(v)) |p| self.inSources(p) else null;
            if (v == .bool and !v.bool) {
                self.pages_dir = null;
                self.pages_rel = null;
            } else if (inside) |rel| {
                self.pages_dir = pathOf(v).?;
                self.pages_rel = try std.fmt.allocPrint(a, "{s}/", .{rel});
            } else try self.problem(at.line("pages"), "\"pages\" has to be a folder in \"{s}\", or false for none: \"{s}\" is used", .{ self.sources_dir, self.pages_dir.? });
        }
        self.components_dir = try std.fmt.allocPrint(a, "{s}/components", .{self.sources_dir});
        if (obj.get("components")) |v| {
            const p = pathOf(v);
            if (p != null and self.inSources(p.?) != null) self.components_dir = p.? else try self.problem(at.line("components"), "\"components\" has to be a folder in \"{s}\": \"{s}\" is used", .{ self.sources_dir, self.components_dir });
        }
        if (obj.get("extension")) |v| if (v != .null) {
            const x = if (v == .string) source_file.known(v.string) else null;
            if (x) |ok| self.extension = ok else try self.problem(at.line("extension"), "\"extension\" has to be \"lynz\" or \"lzig\", without a dot: \"{s}\" is used", .{self.extension});
        };
        if (obj.get("public")) |v| {
            if (pathOf(v)) |p| self.public_dir = p else try self.problem(at.line("public"), "\"public\" has to be a folder: \"{s}\" is used", .{self.public_dir});
        }
        if (obj.get("cache")) |v| {
            // (The app is written there: it can't be the project, or a folder around it)
            const p = pathOf(v);
            if (p != null and leadsOut(p.?)) self.cache_wanted = p;
            if (p != null and !leadsOut(p.?)) self.cache_dir = p.? else try self.problem(at.line("cache"), "\"cache\" has to be a folder of its own in the project: \"{s}\" is used", .{self.cache_dir});
        }
        if (obj.get("navigation")) |v| {
            const t = textOf(v) orelse "";
            // ("ssr" is what lyn-zig called it before)
            if (std.mem.eql(u8, t, "mpa") or std.mem.eql(u8, t, "ssr")) self.navigation = "mpa" else if (!std.mem.eql(u8, t, "spa")) try self.problem(at.line("navigation"), "\"navigation\" has to be \"spa\" or \"mpa\": \"spa\" is used", .{});
        }
        if (obj.get("database")) |v| if (v != .null) {
            if (pathOf(v)) |p| self.database = p else try self.problem(at.line("database"), "\"database\" has to be the path of a file, like \"database/app.sqlite\": none is used", .{});
        };
        if (obj.get("migrations")) |v| {
            if (pathOf(v)) |p| {
                self.migrations_dir = p;
                self.has_migrations = true;
            } else try self.problem(at.line("migrations"), "\"migrations\" has to be a folder: \"{s}\" is used", .{self.migrations_dir});
        }
        if (obj.get("port")) |v| {
            const n = if (v == .integer) std.math.cast(u16, v.integer) orelse 0 else 0;
            if (n > 0) self.port = n else try self.problem(at.line("port"), "\"port\" has to be a number from 1 to 65535: {d} is used", .{default_port});
        }
    }

    /// The path of a folder in the sources folder; null when it is somewhere else.
    fn inSources(self: *const ProjectConfig, path: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, self.sources_dir, ".")) return if (std.mem.eql(u8, path, ".")) null else path;
        if (!std.mem.startsWith(u8, path, self.sources_dir) or path.len < self.sources_dir.len + 2 or path[self.sources_dir.len] != '/') return null;
        return path[self.sources_dir.len + 1 ..];
    }

    /// A file's path in the pages folder ("admin/index.lynz"), by its path in the sources folder; null for others.
    /// (`Pages/` is read too where lyn.json doesn't name the folder.)
    pub fn inPages(self: *const ProjectConfig, rel: []const u8) ?[]const u8 {
        const dir = self.pages_rel orelse return null;
        if (std.mem.startsWith(u8, rel, dir)) return rel[dir.len..];
        if (std.mem.eql(u8, dir, "pages/") and std.mem.startsWith(u8, rel, "Pages/")) return rel[dir.len..];
        return null;
    }

    /// The folders of projects that were made before every port had the same ones. (`parse` can't look for them.)
    pub fn findOldFolders(self: *ProjectConfig, io: std.Io, root: []const u8) !void {
        if (self.has_migrations) return;
        const a = self.arena.allocator();
        if (!try hasSql(a, io, root, "migrations")) return;
        if (try hasSql(a, io, root, self.migrations_dir)) {
            try self.notices.append(a, "migrations/ is not read: database/migrations/ is there too, so move its files there");
            return;
        }
        self.migrations_dir = "migrations";
        try self.notices.append(a, "migrations/ is now database/migrations/ (or name it in lyn.json: \"migrations\": \"migrations\")");
    }

    /// The database file of the app: what `DB_PATH` says, or else lyn.json. Null for none.
    pub fn databasePath(self: *const ProjectConfig, env_path: ?[]const u8) ?[]const u8 {
        if (env_path) |p| if (p.len > 0) return p;
        return self.database;
    }
};

/// What a database is called when it isn't a SQLite file: `postgres` of `postgres://...`. Null for a file. (One letter and
/// a colon is a disk of Windows. A file with a colon in its name is written as `./a:b`.)
fn otherDatabase(given: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, given, ':') orelse return null;
    if (colon < 2 or std.ascii.eqlIgnoreCase(given[0..colon], "sqlite") or std.mem.eql(u8, given[0..colon], "file")) return null;
    for (given[0..colon]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "+-.", c) == null) return null;
    return given[0..colon];
}

/// The path that names a SQLite file, `:memory:` or a `file:` address, also when it is written as other tools do
/// (`sqlite:database/app.sqlite`, `sqlite:///srv/app.sqlite`). An error for a database that isn't SQLite.
pub fn sqlitePath(given: []const u8) error{NotSqlite}![]const u8 {
    if (otherDatabase(given) != null) return error.NotSqlite;
    if (given.len < 7 or !std.ascii.eqlIgnoreCase(given[0..7], "sqlite:")) return given;
    const rest = given[7..];
    const path = if (std.mem.startsWith(u8, rest, "//")) rest[2..] else rest;
    return if (path.len > 0) path else error.NotSqlite;
}

/// Why that is an error. Without the address, which can have a password in it.
pub fn notSqlite(a: std.mem.Allocator, given: []const u8) ![]const u8 {
    const what = otherDatabase(given) orelse return "\"sqlite:\" names no file: write the path of the database, such as database/app.sqlite";
    return std.fmt.allocPrint(a, "The app's database is a SQLite file, and DB_PATH or lyn.json's \"database\" names a {s}: address. Write a path such as database/app.sqlite, and open another database in the app's setup (s.useDb)", .{what});
}

test "a database is a file, however it is written, and nothing else" {
    for ([_][2][]const u8{
        .{ "database/app.sqlite", "database/app.sqlite" }, .{ "sqlite:database/app.sqlite", "database/app.sqlite" },            .{ "sqlite:///srv/app.sqlite", "/srv/app.sqlite" },
        .{ "sqlite:/srv/app.sqlite", "/srv/app.sqlite" },  .{ "SQLite::memory:", ":memory:" },                                  .{ "sqlite://:memory:", ":memory:" },
        .{ ":memory:", ":memory:" },                       .{ "file:x?mode=memory", "file:x?mode=memory" },                     .{ "C:\\data\\app.sqlite", "C:\\data\\app.sqlite" },
        .{ "./a:b.sqlite", "./a:b.sqlite" },               .{ "data/2026-12-24 10:00.sqlite", "data/2026-12-24 10:00.sqlite" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try T.expectEqualStrings(c[1], try sqlitePath(c[0]));
    }
    for ([_][]const u8{ "postgres://app:pw@db.example/shop", "pgsql:host=db", "mysql:dbname=x", "sqlite:", "sqlite://", "libsql://db.example" }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try T.expectError(error.NotSqlite, sqlitePath(bad));
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        const said = try notSqlite(arena.allocator(), bad);
        try T.expect(std.mem.indexOf(u8, said, "pw") == null and std.mem.indexOf(u8, said, "db.example") == null);
    }
}

fn hasSql(a: std.mem.Allocator, io: std.Io, root: []const u8, dir: []const u8) !bool {
    var d = std.Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ root, dir }), .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| if (std.mem.endsWith(u8, e.name, ".sql")) return true;
    return false;
}

const Where = struct {
    bytes: []const u8,

    /// The line of a key, for messages: the first `"key"` with a `:` after it.
    fn line(self: Where, comptime key: []const u8) usize {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, self.bytes, from, "\"" ++ key ++ "\"")) |i| {
            from = i + key.len + 2;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, self.bytes[from..], " \t\r\n"), ":")) return 1 + std.mem.countScalar(u8, self.bytes[0..i], '\n');
        }
        return 1;
    }
};

fn textOf(v: std.json.Value) ?[]const u8 {
    if (v != .string) return null;
    const t = std.mem.trim(u8, v.string, " \t\r\n");
    return if (t.len == 0 or std.mem.indexOfScalar(u8, t, 0) != null) null else t;
}

fn pathOf(v: std.json.Value) ?[]const u8 {
    return cleanPath(textOf(v) orelse return null);
}

/// `./ui/` as `ui`: the start of what is compared with the files' paths. Null for what is no path.
fn cleanPath(path: []const u8) ?[]const u8 {
    if (std.mem.indexOfAny(u8, path, "\x00\r\n") != null) return null;
    var p = path;
    while (std.mem.startsWith(u8, p, "./") and p.len > 2) p = p[2..];
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return if (p.len == 0) null else p;
}

/// `.`, `..`, `a/../..` and `/`: the project itself or a folder around it.
fn leadsOut(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) return std.mem.trim(u8, path, "/").len == 0;
    var depth: isize = 0;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |p| {
        if (std.mem.eql(u8, p, "..")) depth -= 1 else if (!std.mem.eql(u8, p, ".")) depth += 1;
        if (depth < 0) return true;
    }
    return depth == 0;
}

const T = std.testing;

fn expectProblems(cfg: *const ProjectConfig, want: []const []const u8) !void {
    errdefer for (cfg.problems.items) |p| std.debug.print("{d}: {s}\n", .{ p.line, p.message });
    try T.expectEqual(want.len, cfg.problems.items.len);
    for (want, cfg.problems.items) |w, p| try T.expect(std.mem.indexOf(u8, p.message, w) != null);
}

test "lyn.json: every key, and the defaults without one" {
    var none = try ProjectConfig.parse(T.allocator, null);
    defer none.deinit(T.allocator);
    try T.expectEqual(null, none.name);
    try T.expectEqualStrings("ui/pages", none.pages_dir.?);
    try T.expectEqualStrings("database/migrations", none.migrations_dir);
    try T.expectEqual(@as(u16, 8080), none.port);
    try T.expectEqual(null, none.database);
    try T.expectEqualStrings("lynz", none.extension);

    var cfg = try ProjectConfig.parse(T.allocator, "\xef\xbb\xbf{\r\n  \"name\": \"Zo\u{eb}'s \u{1fad6} </script>\",\r\n  \"sources\": {\"./web/\": \"\"},\r\n  \"pages\": \"web/site\", \"components\": \"web/parts\",\r\n  \"public\": \"/srv/static\", \"cache\": \"tmp/cache\", \"navigation\": \"mpa\", \"bootstrap\": \"app/boot.zig\",\r\n  \"database\": \"database/app.sqlite\", \"migrations\": \"db\", \"port\": 9000, \"extension\": \"lzig\", \"theme\": 7\r\n}\r\n");
    defer cfg.deinit(T.allocator);
    try expectProblems(&cfg, &.{}); // (a key that nobody knows is nobody's mistake)
    try T.expectEqualStrings("Zo\u{eb}'s \u{1fad6} </script>", cfg.name.?);
    try T.expectEqualStrings("web", cfg.sources_dir);
    try T.expectEqualStrings("site/", cfg.pages_rel.?);
    try T.expectEqualStrings("a/b.lynz", cfg.inPages("site/a/b.lynz").?);
    try T.expectEqual(null, cfg.inPages("pages/a.lynz"));
    try T.expectEqualStrings("web/parts", cfg.components_dir);
    try T.expectEqualStrings("/srv/static", cfg.public_dir);
    try T.expectEqualStrings("tmp/cache", cfg.cache_dir);
    try T.expectEqualStrings("mpa", cfg.navigation);
    try T.expectEqualStrings("app/boot.zig", cfg.bootstrap.?);
    try T.expectEqualStrings("db", cfg.migrations_dir);
    try T.expectEqual(@as(u16, 9000), cfg.port);
    try T.expectEqualStrings("lzig", cfg.extension);
    try T.expectEqualStrings("database/app.sqlite", cfg.databasePath("").?);
    try T.expectEqualStrings("other.db", cfg.databasePath("other.db").?);
}

test "lyn.json sources: a string is the folder, in an object the key is (DC-29), a list has folders" {
    for ([_][3][]const u8{
        .{ "{\"sources\": \"app\"}", "app", "app/pages" },
        .{ "{\"sources\": {\"ui\": \"app\"}}", "ui", "ui/pages" },
        .{ "{\"sources\": {\"web\": \"does-not-exist\"}}", "web", "web/pages" },
        .{ "{\"sources\": [\"src\"]}", "src", "src/pages" },
        .{ "{\"sources\": \".\"}", ".", "./pages" },
        .{ "{}", "ui", "ui/pages" },
    }) |c| {
        var cfg = try ProjectConfig.parse(T.allocator, c[0]);
        defer cfg.deinit(T.allocator);
        try expectProblems(&cfg, &.{});
        try T.expectEqualStrings(c[1], cfg.sources_dir);
        try T.expectEqualStrings(c[2], cfg.pages_dir.?);
    }
    var two = try ProjectConfig.parse(T.allocator, "{\"sources\": [\"a\", \"b\"]}");
    defer two.deinit(T.allocator);
    try expectProblems(&two, &.{"only the first, \"a\", is read"});
    try T.expect(!two.fatal);
}

test "lyn.json: one key that is wrong is named, by its line, and the others count" {
    const cases = [_][2][]const u8{
        .{ "\"name\": 7", "\"name\" has to be a text" },
        .{ "\"name\": \"a\\u0000b\"", "\"name\" has to be a text" },
        .{ "\"pages\": true", "\"pages\" has to be a folder in \"ui\"" },
        .{ "\"pages\": \"../pages\"", "\"pages\" has to be a folder in \"ui\"" },
        .{ "\"pages\": \"uix/pages\"", "\"pages\" has to be a folder in \"ui\"" },
        .{ "\"components\": \"ui\"", "\"components\" has to be a folder in \"ui\"" },
        .{ "\"public\": [\"public\"]", "\"public\" has to be a folder" },
        .{ "\"cache\": \".\"", "\"cache\" has to be a folder of its own" },
        .{ "\"cache\": \"a/../..\"", "\"cache\" has to be a folder of its own" },
        .{ "\"cache\": \"/\"", "\"cache\" has to be a folder of its own" },
        .{ "\"navigation\": \"fast\"", "\"navigation\" has to be \"spa\" or \"mpa\"" },
        .{ "\"database\": {}", "\"database\" has to be the path of a file" },
        .{ "\"migrations\": \"\"", "\"migrations\" has to be a folder" },
        .{ "\"extension\": \"zig\"", "\"extension\" has to be \"lynz\" or \"lzig\"" },
        .{ "\"extension\": \".lzig\"", "\"extension\" has to be" },
        .{ "\"extension\": \"LZIG\"", "\"extension\" has to be" },
        .{ "\"extension\": \"\"", "\"extension\" has to be" },
        .{ "\"extension\": \"../lynz\"", "\"extension\" has to be" },
        .{ "\"extension\": 7", "\"extension\" has to be" },
        .{ "\"extension\": [\"lzig\"]", "\"extension\" has to be" },
        .{ "\"port\": \"8080\"", "\"port\" has to be a number" },
        .{ "\"port\": 0", "\"port\" has to be a number" },
        .{ "\"port\": 65536", "\"port\" has to be a number" },
        .{ "\"port\": 80.5", "\"port\" has to be a number" },
        .{ "\"port\": 99999999999999999999", "\"port\" has to be a number" },
    };
    for (cases) |c| {
        const json = try std.fmt.allocPrint(T.allocator, "{{\n  \"bootstrap\": \"app/boot.zig\",\n  {s}\n}}", .{c[0]});
        defer T.allocator.free(json);
        var cfg = try ProjectConfig.parse(T.allocator, json);
        defer cfg.deinit(T.allocator);
        errdefer std.debug.print("{s}\n", .{json});
        try expectProblems(&cfg, &.{c[1]});
        try T.expectEqual(@as(usize, 3), cfg.problems.items[0].line);
        try T.expect(!cfg.fatal);
        try T.expectEqualStrings("app/boot.zig", cfg.bootstrap.?);
        try T.expectEqualStrings(".lyn-cache", cfg.cache_dir);
        try T.expectEqualStrings("lynz", cfg.extension);
        try T.expectEqual(@as(u16, 8080), cfg.port);
    }
}

test "lyn.json that can't be read, or whose sources or bootstrap can't: the app can't start" {
    for ([_][2][]const u8{
        .{ "", "valid JSON" },
        .{ "{\n\"name\": \"x\",\n}", "valid JSON (line 3" },
        .{ "{\"port\": 1, \"port\": 2}", "a key is there twice" },
        .{ "[]", "has to be an object" },
        .{ "\"ui\"", "has to be an object" },
        .{ "null", "has to be an object" },
        .{ "{\"sources\": null}", "\"sources\" has to be" },
        .{ "{\"sources\": 7}", "\"sources\" has to be" },
        .{ "{\"sources\": {}}", "\"sources\" has to be" },
        .{ "{\"sources\": [\"ui\", 7]}", "\"sources\" has to be" },
        .{ "{\"sources\": \"\"}", "\"sources\" has to be" },
        .{ "{\"bootstrap\": true}", "\"bootstrap\" has to be" },
        .{ "{\"bootstrap\": \"\"}", "\"bootstrap\" has to be" },
        .{ "{\"name\": \"\xff\"}", "valid JSON" },
    }) |c| {
        var cfg = try ProjectConfig.parse(T.allocator, c[0]);
        defer cfg.deinit(T.allocator);
        errdefer std.debug.print("{s}\n", .{c[0]});
        try expectProblems(&cfg, &.{c[1]});
        try T.expect(cfg.fatal);
    }
    // Null is as good as nothing where nothing is allowed
    var cfg = try ProjectConfig.parse(T.allocator, "{\"bootstrap\": null, \"database\": null, \"extension\": null, \"pages\": false}");
    defer cfg.deinit(T.allocator);
    try expectProblems(&cfg, &.{});
    try T.expectEqual(null, cfg.inPages("pages/index.lynz"));
}

test "the folders of older projects are still read, and the new one is named" {
    const io = T.io;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(T.allocator, ".zig-cache/tmp/{s}/my app", .{tmp.sub_path});
    defer T.allocator.free(root);
    const load = struct {
        fn f(dir: []const u8, folder: []const u8, notice: ?[]const u8) !void {
            var cfg = try ProjectConfig.loadOrDefault(T.allocator, T.io, dir);
            defer cfg.deinit(T.allocator);
            try expectProblems(&cfg, &.{});
            try T.expectEqualStrings(folder, cfg.migrations_dir);
            try T.expectEqual(@as(usize, if (notice == null) 0 else 1), cfg.notices.items.len);
            if (notice) |n| try T.expect(std.mem.indexOf(u8, cfg.notices.items[0], n) != null);
        }
    }.f;
    try load("/no/such/project", "database/migrations", null);
    try tmp.dir.createDirPath(io, "my app/migrations");
    try load(root, "database/migrations", null); // (an empty folder says nothing)
    try tmp.dir.writeFile(io, .{ .sub_path = "my app/migrations/1_a.sql", .data = "" });
    try load(root, "migrations", "migrations/ is now database/migrations/");
    try tmp.dir.createDirPath(io, "my app/database/migrations");
    try tmp.dir.writeFile(io, .{ .sub_path = "my app/database/migrations/1_a.sql", .data = "" });
    try load(root, "database/migrations", "migrations/ is not read");
    try tmp.dir.writeFile(io, .{ .sub_path = "my app/lyn.json", .data = "{\"migrations\": \"migrations\"}" });
    try load(root, "migrations", null);

    // A lyn.json that is a folder can't be read
    try tmp.dir.deleteFile(io, "my app/lyn.json");
    try tmp.dir.createDirPath(io, "my app/lyn.json");
    var cfg = try ProjectConfig.loadOrDefault(T.allocator, io, root);
    defer cfg.deinit(T.allocator);
    try expectProblems(&cfg, &.{"it can't be read"});
    try T.expect(cfg.fatal);
}
