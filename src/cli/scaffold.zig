//! `lynz new`: an app with the folders and the lyn.json that every port of Lyn has (docs/project-structure.md).
const std = @import("std");
const files_mod = @import("../core/files.zig");
const make = @import("make.zig");
const source_file = @import("../compiler/source_file.zig");

pub const Preset = enum { fullstack, minimal, api, saas };

const File = struct { path: []const u8, text: []const u8 };

const gitignore =
    \\.env
    \\.env.*
    \\!.env.example
    \\.lyn-cache/
    \\dist/
    \\database/*.sqlite
    \\database/*.sqlite-*
    \\*.db
    \\*.db-*
    \\storage/
    \\
;

const app_css =
    \\:root{--bg:#0f172a;--fg:#f8fafc;--accent:#f59e0b}
    \\body{margin:0;font:15px/1.6 ui-sans-serif,system-ui,sans-serif;background:var(--bg);color:var(--fg);padding:32px}
    \\main{max-width:780px;margin:0 auto}button{background:var(--accent);color:#0f172a;border:0;border-radius:6px;padding:8px 14px;font-weight:700;cursor:pointer}
    \\a{color:var(--accent)}input{padding:7px 10px;border-radius:6px;border:1px solid #475569;background:#1e293b;color:inherit}
    \\
;

const layout =
    \\const lyn = @import("lyn");
    \\
    \\// Around every page. Another layout in a folder of ui/pages goes around the pages of that folder too
    \\pub fn Layout(children: lyn.Node) lyn.Node {
    \\    return (<main>{children}</main>);
    \\}
    \\
;

const not_found =
    \\const lyn = @import("lyn");
    \\
    \\pub fn NotFound() lyn.Node {
    \\    lyn.title("Not found");
    \\    return (<section><h1>Nothing here</h1><p>There is no such page. <a href="/">Home</a></p></section>);
    \\}
    \\
;

const counter =
    \\const lyn = @import("lyn");
    \\
    \\pub fn Counter(start: i64) lyn.Node {
    \\    var count = lyn.state(start);
    \\    return (<button onClick={() => count += 1}>Clicked {count} times</button>);
    \\}
    \\
;

const index =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\// A server function: called from the browser below, it runs here, on the server
    \\pub fn greetServer(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    \\    return std.fmt.allocPrint(allocator, "Hello from Zig, {s}!", .{name});
    \\}
    \\
    \\//lyn:route GET /
    \\pub fn Index() lyn.Node {
    \\    var greeting = lyn.state("Not called yet");
    \\    return (
    \\        <section>
    \\            <h1>Welcome to Lyn-Zig!</h1>
    \\            <Counter start={0} />
    \\            <button onClick={() => greeting = greetServer("Zig")}>Ping Server RPC</button>
    \\            <p>Server says: {greeting}</p>
    \\        </section>
    \\    );
    \\}
    \\
;

const index_minimal =
    \\const lyn = @import("lyn");
    \\
    \\//lyn:route GET /
    \\pub fn Index() lyn.Node {
    \\    return (<section><h1>Welcome to Lyn-Zig!</h1><Counter start={0} /></section>);
    \\}
    \\
;

const health =
    \\const lyn = @import("lyn");
    \\
    \\//lyn:route GET /api/health
    \\//lyn:admin group=System type=stats title="Service Health" order=1
    \\pub fn healthStats() ![]const u8 {
    \\    return "{\"ok\":true,\"engine\":\"lyn-zig\"}";
    \\}
    \\
;

const home_test =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\// `lynz test` runs this: the whole app, with a database of its own in memory
    \\test "the home page" {
    \\    var t = try lyn.testing.start(&@import("app").spec, .{});
    \\    defer t.deinit();
    \\    var home = try t.http.get("/");
    \\    defer home.deinit();
    \\    _ = try (try home.assertOk()).assertSee("Welcome to Lyn-Zig!");
    \\}
    \\
;

const api_items =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\const Item = struct { id: i64, name: []const u8 };
    \\
    \\// GET /api/items
    \\//lyn:route GET /api/items
    \\pub fn listItems(allocator: std.mem.Allocator) ![]Item {
    \\    const conn = try lyn.db.default();
    \\    var res = try conn.query(allocator, "SELECT id, name FROM items ORDER BY id DESC LIMIT 200", &.{});
    \\    defer res.deinit();
    \\    return res.as(Item, allocator);
    \\}
    \\
    \\// curl -H 'Content-Type: application/json' -d '{"name": "Tea"}' http://127.0.0.1:8080/api/items
    \\//lyn:route POST /api/items
    \\//lyn:ratelimit 60 60
    \\pub fn addItem(allocator: std.mem.Allocator, name: []const u8) !lyn.Response {
    \\    const clean = std.mem.trim(u8, name, " \t\r\n");
    \\    if (clean.len == 0 or clean.len > 255) return lyn.Response.jsonValue(allocator, 422, .{ .@"error" = "name has 1 to 255 bytes" });
    \\    const conn = try lyn.db.default();
    \\    const id = try conn.insert("INSERT INTO items (name) VALUES (?)", &.{.{ .text = clean }});
    \\    return lyn.Response.jsonValue(allocator, 201, .{ .id = id, .name = clean });
    \\}
    \\
;

const items_table =
    \\-- up
    \\CREATE TABLE items (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    name TEXT NOT NULL
    \\);
    \\
    \\-- down
    \\DROP TABLE items;
    \\
;

const api_test =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\// `lynz test` runs this: the whole app, with a database of its own in memory and the project's migrations
    \\test "the items" {
    \\    var t = try lyn.testing.start(&@import("app").spec, .{});
    \\    defer t.deinit();
    \\    var list = try t.http.get("/api/items");
    \\    defer list.deinit();
    \\    _ = try (try list.assertOk()).assertSee("[]");
    \\}
    \\
;

const users_table =
    \\-- up
    \\CREATE TABLE users (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    name TEXT NOT NULL,
    \\    email TEXT NOT NULL UNIQUE,
    \\    password TEXT NOT NULL,
    \\    -- 'admin' may use the Admin Console
    \\    role TEXT NOT NULL DEFAULT 'member',
    \\    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    \\);
    \\
    \\-- down
    \\DROP TABLE users;
    \\
;

const projects_table =
    \\-- up
    \\CREATE TABLE projects (
    \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    user_id INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    name TEXT NOT NULL,
    \\    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    \\);
    \\
    \\-- down
    \\DROP TABLE projects;
    \\
;

const saas_boot =
    \\const lyn = @import("lyn");
    \\
    \\/// Runs when the app starts, in every process of it: the server, `lynz queue:work`, `lynz schedule:work`, a test.
    \\/// Users, jobs, scheduled tasks and middlewares are told to the app here (docs/projects.md).
    \\pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    \\    // The app's users are the rows of `users` (database/migrations): they sign in with their email
    \\    try s.useUsers(.{});
    \\}
    \\
;

const saas_index =
    \\const lyn = @import("lyn");
    \\
    \\//lyn:route GET /
    \\pub fn Index() lyn.Node {
    \\    return (
    \\        <section>
    \\            <h1>Welcome to Lyn-Zig!</h1>
    \\            <Counter start={0} />
    \\            <p><a href="/login">Sign in or make an account</a>, then see <a href="/dashboard">your projects</a>.</p>
    \\        </section>
    \\    );
    \\}
    \\
;

const saas_login =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\pub fn signIn(req: *lyn.Request, email: []const u8, password: []const u8) !bool {
    \\    return lyn.auth.attempt(req, email, password);
    \\}
    \\
    \\/// "" when it worked: the new user is signed in.
    \\//lyn:ratelimit 10 60
    \\pub fn signUp(allocator: std.mem.Allocator, req: *lyn.Request, email: []const u8, password: []const u8) ![]const u8 {
    \\    const address = std.mem.trim(u8, email, " \t\r\n");
    \\    if (address.len > 255 or std.mem.indexOfScalar(u8, address, '@') == null) return "Give an email address";
    \\    if (password.len < 12) return "A password has at least 12 characters";
    \\    const conn = try lyn.db.default();
    \\    const taken = try conn.query(allocator, "SELECT id FROM users WHERE email = ?", &.{.{ .text = address }});
    \\    if (taken.rows.items.len > 0) return "Sign in: there is an account with this address";
    \\    const hash = try lyn.auth.hash(allocator, password);
    \\    const id = try conn.insert("INSERT INTO users (name, email, password) VALUES (?, ?, ?)", &.{ .{ .text = address }, .{ .text = address }, .{ .text = hash } });
    \\    try lyn.auth.login(req, try std.fmt.allocPrint(allocator, "{d}", .{id}));
    \\    return "";
    \\}
    \\
    \\pub fn signOut(req: *lyn.Request) !void {
    \\    try lyn.auth.logout(req);
    \\}
    \\
    \\//lyn:route GET /login
    \\pub fn LoginPage() lyn.Node {
    \\    var email = lyn.state("");
    \\    var password = lyn.state("");
    \\    var problem = lyn.state("");
    \\    lyn.title("Sign in");
    \\    return (
    \\        <form onSubmit={(e) => { e.preventDefault(); if (signIn(email, password)) lyn.navigate("/dashboard") else problem = "Wrong email or password"; }}>
    \\            <h1>Sign in</h1>
    \\            <p><label>Email <input type="email" value={email} onInput={(e) => email = e.target.value} /></label></p>
    \\            <p><label>Password <input type="password" value={password} onInput={(e) => password = e.target.value} /></label></p>
    \\            <button type="submit">Sign in</button>
    \\            <button type="button" onClick={() => { problem = signUp(email, password); if (problem == "") lyn.navigate("/dashboard"); }}>Make an account</button>
    \\            <p>{problem}</p>
    \\        </form>
    \\    );
    \\}
    \\
;

const saas_dashboard =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\const User = struct { id: i64, email: []const u8 };
    \\const Project = struct { id: i64, name: []const u8 };
    \\
    \\fn projectsOf(allocator: std.mem.Allocator, req: *lyn.Request) ![]Project {
    \\    const conn = try lyn.db.default();
    \\    var res = try conn.query(allocator, "SELECT id, name FROM projects WHERE user_id = ? ORDER BY id DESC LIMIT 200", &.{.{ .text = req.user_id orelse return error.SignedOut }});
    \\    defer res.deinit();
    \\    return res.as(Project, allocator);
    \\}
    \\
    \\//lyn:auth
    \\pub fn addProject(allocator: std.mem.Allocator, req: *lyn.Request, name: []const u8) ![]Project {
    \\    const clean = std.mem.trim(u8, name, " \t\r\n");
    \\    if (clean.len > 0 and clean.len <= 255) {
    \\        const conn = try lyn.db.default();
    \\        _ = try conn.insert("INSERT INTO projects (user_id, name) VALUES (?, ?)", &.{ .{ .text = req.user_id orelse return error.SignedOut }, .{ .text = clean } });
    \\    }
    \\    return projectsOf(allocator, req);
    \\}
    \\
    \\//lyn:route GET /dashboard
    \\//lyn:auth redirect=/login
    \\pub fn Dashboard(allocator: std.mem.Allocator, req: *lyn.Request) !lyn.Node {
    \\    const me = try lyn.auth.user(User, req) orelse return error.SignedOut;
    \\    var projects = lyn.state(try projectsOf(allocator, req));
    \\    var name = lyn.state("");
    \\    lyn.title("Your projects");
    \\    return (
    \\        <section>
    \\            <h1>Your projects</h1>
    \\            <p>{me.email}</p>
    \\            <form onSubmit={(e) => { e.preventDefault(); projects = addProject(name); name = ""; }}>
    \\                <input value={name} onInput={(e) => name = e.target.value} />
    \\                <button type="submit">Add</button>
    \\            </form>
    \\            <ul>{lyn.map(projects, (p) => <li key={p.id}>{p.name}</li>)}</ul>
    \\        </section>
    \\    );
    \\}
    \\
;

const base = [_]File{
    .{ .path = ".gitignore", .text = gitignore },
    .{ .path = "public/app.css", .text = app_css },
};
const pages = [_]File{
    .{ .path = "ui/pages/layout.lynz", .text = layout },
    .{ .path = "ui/pages/not_found.lynz", .text = not_found },
    .{ .path = "ui/components/counter.lynz", .text = counter },
};
const boot: File = .{ .path = make.boot_file, .text = make.setup_template };
const no_migrations: File = .{ .path = "database/migrations/.gitkeep", .text = "" };

/// The files of a preset, but for the two that differ in each project.
pub fn filesOf(preset: Preset) []const File {
    return switch (preset) {
        .fullstack => &(base ++ pages ++ [_]File{
            boot,
            no_migrations,
            .{ .path = "ui/pages/index.lynz", .text = index },
            .{ .path = "ui/api/health.lynz", .text = health },
            .{ .path = "tests/app_test.zig", .text = home_test },
        }),
        .minimal => &(base ++ pages ++ [_]File{
            boot,
            no_migrations,
            .{ .path = "ui/pages/index.lynz", .text = index_minimal },
        }),
        .api => &(base ++ [_]File{
            boot,
            .{ .path = "ui/pages/.gitkeep", .text = "" },
            .{ .path = "ui/components/.gitkeep", .text = "" },
            .{ .path = "ui/api/health.lynz", .text = health },
            .{ .path = "ui/api/items.lynz", .text = api_items },
            .{ .path = "database/migrations/001_create_items.sql", .text = items_table },
            .{ .path = "tests/app_test.zig", .text = api_test },
        }),
        .saas => &(base ++ pages ++ [_]File{
            .{ .path = make.boot_file, .text = saas_boot },
            .{ .path = "ui/pages/index.lynz", .text = saas_index },
            .{ .path = "ui/pages/login.lynz", .text = saas_login },
            .{ .path = "ui/pages/dashboard.lynz", .text = saas_dashboard },
            .{ .path = "ui/api/health.lynz", .text = health },
            .{ .path = "database/migrations/001_create_users.sql", .text = users_table },
            .{ .path = "database/migrations/002_create_projects.sql", .text = projects_table },
            .{ .path = "tests/app_test.zig", .text = home_test },
        }),
    };
}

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

/// lyn.json with every key there is, so that they are easy to find and change.
fn settingsOf(a: std.mem.Allocator, title: []const u8, extension: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{
        \\  "name": {f},
        \\  "sources": {{ "ui": "" }},
        \\  "pages": "ui/pages",
        \\  "components": "ui/components",
        \\  "extension": "{s}",
        \\  "public": "public",
        \\  "cache": ".lyn-cache",
        \\  "navigation": "spa",
        \\  "bootstrap": "{s}",
        \\  "database": "database/app.sqlite",
        \\  "migrations": "database/migrations",
        \\  "port": 8080
        \\}}
        \\
    , .{ std.json.fmt(title, .{}), extension, make.boot_file });
}

fn dotEnv(a: std.mem.Allocator, title: []const u8, key: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\APP_NAME="{s}"
        \\APP_ENV=development
        \\# Signs sessions, tokens and links. Another one for each place the app runs
        \\APP_KEY={s}
        \\# The database is database/app.sqlite (lyn.json). DB_PATH names another file
        \\#DB_PATH=/var/lib/my-app/app.sqlite
        \\
    , .{ title, key });
}

const usage = "Usage: lynz new <dir> [--minimal|--api|--saas] [--ext=lzig] [--force]\n";

pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    var dir: []const u8 = "";
    var preset: Preset = .fullstack;
    var force = false;
    var extension: []const u8 = source_file.extensions[0];
    var value_next = false;
    for (args) |arg| {
        if (value_next or std.mem.startsWith(u8, arg, "--ext=")) {
            const given = if (value_next) arg else arg["--ext=".len..];
            value_next = false;
            extension = source_file.known(given) orelse {
                try out.print("Unknown extension '{s}': Lyn's source files end in .lynz or .lzig\n{s}", .{ given, usage });
                return 1;
            };
        } else if (std.mem.eql(u8, arg, "--ext")) {
            value_next = true;
        } else if (!std.mem.startsWith(u8, arg, "--")) {
            if (dir.len == 0) dir = arg;
        } else if (std.mem.eql(u8, arg, "--force")) {
            force = true;
        } else preset = std.meta.stringToEnum(Preset, arg[2..]) orelse {
            try out.print("There is no {s}.\n{s}", .{ arg, usage });
            return 1;
        };
    }
    if (dir.len == 0 or value_next) {
        try out.writeAll(usage);
        return 1;
    }
    if (!force) if (cwd.openDir(io, dir, .{ .iterate = true })) |opened| {
        var d = opened;
        defer d.close(io);
        var it = d.iterate();
        if (try it.next(io) != null) {
            try out.print("{s} is there already and not empty: nothing was written (--force writes into it, over the files that lynz new makes)\n", .{dir});
            return 1;
        }
    } else |err| if (err != error.FileNotFound) {
        try out.print("can't make a project in {s}: {s}\n", .{ dir, @errorName(err) });
        return 1;
    };

    // A new random key for each project (H-03), never one that others could know
    var raw: [32]u8 = undefined;
    try io.randomSecure(&raw);
    const key = std.fmt.bytesToHex(raw, .lower);
    const title = try titleOf(a, std.fs.path.basename(try std.fs.path.resolve(a, &.{ try cwd.realPathFileAlloc(io, ".", a), dir })));
    const own = [_]File{
        .{ .path = "lyn.json", .text = try settingsOf(a, title, extension) },
        .{ .path = ".env", .text = try dotEnv(a, title, &key) },
    };
    try out.print("Created {s} ({s}) in {s}:\n", .{ title, @tagName(preset), dir });
    for ([_][]const File{ &own, filesOf(preset) }) |files| for (files) |given| {
        var f = given;
        if (source_file.stem(f.path)) |stem| f.path = try source_file.target(a, io, dir, stem, extension);
        // (a project that is there keeps its secrets: another key would sign everybody out)
        if (std.mem.eql(u8, f.path, ".env")) if (cwd.access(io, try std.fs.path.join(a, &.{ dir, f.path }), .{})) |_| {
            try out.writeAll("  = .env (kept)\n");
            continue;
        } else |_| {};
        write(a, io, dir, f) catch |err| {
            try out.print("could not write {s}/{s}: {s}\n", .{ dir, f.path, @errorName(err) });
            return 1;
        };
        try out.print("  + {s}\n", .{f.path});
    };
    try out.print("\nNext:\n  cd {s}\n{s}  lynz serve\n  Open http://127.0.0.1:8080 and http://127.0.0.1:8080/_lyn/studio\n", .{ try quoted(a, dir), if (preset == .api or preset == .saas) "  lynz migrate\n" else "" });
    return 0;
}

/// A path as a shell reads it: in quotes when it has a space in it, or another special character.
fn quoted(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    for (path) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-/", c) == null) break;
    } else return path;
    return std.fmt.allocPrint(a, "'{s}'", .{try std.mem.replaceOwned(u8, a, path, "'", "'\\''")});
}

fn write(a: std.mem.Allocator, io: std.Io, dir: []const u8, f: File) !void {
    const full = try std.fs.path.join(a, &.{ dir, f.path });
    try files_mod.makeFolderOf(io, full);
    // .env holds the project's secret: for its owner only
    const secret = std.mem.eql(u8, f.path, ".env");
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = full,
        .data = f.text,
        .flags = .{ .permissions = if (comptime std.Io.File.Permissions.has_executable_bit) (if (secret) .fromMode(0o600) else .default_file) else .default_file },
    });
}

const T = std.testing;

test "an app's name comes from its folder" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "my-shop", "My Shop" },    .{ "My Shop", "My Shop" }, .{ "caf\u{e9}_\u{1fad6}", "Caf\u{e9} \u{1fad6}" },
        .{ "a\"b\\c\nd", "A B C D" }, .{ "---", "Lyn App" },     .{ "\xff", "Lyn App" },
    }) |c| try T.expectEqualStrings(c[1], try titleOf(arena.allocator(), c[0]));
}

test "a folder's name as a shell reads it" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expectEqualStrings("my-shop/v1.2", try quoted(arena.allocator(), "my-shop/v1.2"));
    try T.expectEqualStrings("'it'\\''s; $here'", try quoted(arena.allocator(), "it's; $here"));
}

test "lynz new writes the standard folders, once, and only into an empty folder" {
    const io = T.io;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    for ([_][]const u8{ "--fullstack", "--minimal", "--api", "--saas" }) |preset| {
        const dir = try std.fmt.allocPrint(a, "{s}/my shop{s}", .{ root, preset });
        var w: std.Io.Writer.Allocating = .init(a);
        try T.expectEqual(@as(u8, 0), try run(T.allocator, io, &.{ dir, preset }, &w.writer));
        var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
        defer d.close(io);
        for ([_][]const u8{ "lyn.json", ".env", ".gitignore", "ui/pages", "ui/components", "public", "database/migrations", "app/boot.zig" }) |p| {
            errdefer std.debug.print("{s} {s}\n", .{ preset, p });
            try d.access(io, p, .{});
        }
        try T.expectError(error.FileNotFound, d.access(io, "migrations", .{}));
        var cfg = try @import("../compiler/settings.zig").ProjectConfig.loadOrDefault(T.allocator, io, dir);
        defer cfg.deinit(T.allocator);
        try T.expectEqual(@as(usize, 0), cfg.problems.items.len + cfg.notices.items.len);
        try T.expect(std.mem.startsWith(u8, cfg.name.?, "My Shop"));
        try T.expectEqualStrings("database/app.sqlite", cfg.database.?);
        try T.expectEqualStrings("app/boot.zig", cfg.bootstrap.?);
        const env = try d.readFileAlloc(io, ".env", a, .limited(4096));
        const key = env[std.mem.indexOf(u8, env, "APP_KEY=").? + 8 ..][0..64];
        for (key) |c| try T.expect(std.ascii.isHex(c));
        if (comptime std.Io.File.Permissions.has_executable_bit) try T.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try d.statFile(io, ".env", .{})).permissions.toMode() & 0o777)));

        try T.expect(std.mem.indexOf(u8, w.written(), try std.fmt.allocPrint(a, "  cd '{s}'\n", .{dir})) != null);

        // A second time, it says no and changes nothing; with --force the key stays
        try d.writeFile(io, .{ .sub_path = "app/boot.zig", .data = "// mine\n" });
        w.clearRetainingCapacity();
        try T.expectEqual(@as(u8, 1), try run(T.allocator, io, &.{ dir, preset }, &w.writer));
        try T.expect(std.mem.indexOf(u8, w.written(), "nothing was written") != null);
        try T.expectEqualStrings("// mine\n", try d.readFileAlloc(io, "app/boot.zig", a, .limited(4096)));
        try T.expectEqual(@as(u8, 0), try run(T.allocator, io, &.{ dir, preset, "--force" }, &w.writer));
        try T.expectEqualStrings(env, try d.readFileAlloc(io, ".env", a, .limited(4096)));
        try T.expect(!std.mem.eql(u8, "// mine\n", try d.readFileAlloc(io, "app/boot.zig", a, .limited(4096))));
    }
}

test "lynz new says what it can't do" {
    const io = T.io;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    try tmp.dir.createDirPath(io, "blocked/public/app.css"); // a folder where a file goes
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{}, "Usage: lynz new" },
        .{ &.{ "x", "--sass" }, "There is no --sass" },
        .{ &.{try std.fmt.allocPrint(a, "{s}/file", .{root})}, "can't make a project" },
        .{ &.{ try std.fmt.allocPrint(a, "{s}/blocked", .{root}), "--force" }, "could not write" },
    }) |c| {
        var w: std.Io.Writer.Allocating = .init(a);
        try T.expectEqual(@as(u8, 1), try run(T.allocator, io, c[0], &w.writer));
        errdefer std.debug.print("{s}\n", .{w.written()});
        try T.expect(std.mem.indexOf(u8, w.written(), c[1]) != null);
    }
}
