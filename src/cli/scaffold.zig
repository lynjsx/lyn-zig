//! `lynz new`: an app with the folders and the lyn.json that every port of Lyn has (docs/project-structure.md).
const std = @import("std");
const files_mod = @import("../core/files.zig");
const make = @import("make.zig");
const settings = @import("../compiler/settings.zig");
const source_file = @import("../compiler/source_file.zig");
const command_line = @import("command_line.zig");

pub const Preset = enum { fullstack, minimal, api, saas };

const File = struct { path: []const u8, text: []const u8 };

const gitignore =
    \\.env
    \\.env.*
    \\!.env.example
    \\.lyn-cache/
    \\dist/
    \\build/
    \\.zig-cache/
    \\zig-out/
    \\*.sqlite
    \\*.sqlite-*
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
    \\            <p><a href="/register">Make an account</a> or <a href="/login">sign in</a> to see <a href="/dashboard">your dashboard</a>.</p>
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
    \\// `lynz test` runs this: the whole app, with a database of its own in memory and the project's migrations
    \\test "the home page" {
    \\    var t = try lyn.testing.start(&@import("app").spec, .{});
    \\    defer t.deinit();
    \\    var home = try t.http.get("/");
    \\    defer home.deinit();
    \\    _ = try home.assertOk();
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

const accounts_boot =
    \\const lyn = @import("lyn");
    \\
    \\/// Runs when the app starts, in every process of it: the server, `lynz queue:work`, `lynz schedule:work`, a test.
    \\/// Users, jobs, scheduled tasks and middlewares are told to the app here (docs/projects.md).
    \\pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    \\    // The app's users are the rows of `users` (database/migrations): they sign in with their email
    \\    try s.useUsers(.{});
    \\    // Who has this role may do everything. Accounts get it in the Admin Console (Access Control) or in Studio's database tab:
    \\    // INSERT INTO lyn_user_roles (user_id, role_id) SELECT id, 'admin' FROM users WHERE email = 'you@example.com'
    \\    try s.permissions.saveRole("admin", "Admin", "May do everything", &.{"*"});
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
    \\            <p><a href="/register">Make an account</a> or <a href="/login">sign in</a>, then see <a href="/projects">your projects</a>.</p>
    \\        </section>
    \\    );
    \\}
    \\
;

const login_page =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\/// "" when it worked. Ten tries a minute for an account and an address, and it takes as long when there is no such account.
    \\pub fn signIn(allocator: std.mem.Allocator, req: *lyn.Request, email: []const u8, password: []const u8) ![]const u8 {
    \\    const address = try std.ascii.allocLowerString(allocator, std.mem.trim(u8, email, " \t\r\n"));
    \\    const found = lyn.auth.attempt(req, address, password) catch |err| return if (err == error.TooManyAttempts) "Too many tries: wait a minute" else err;
    \\    return if (found) "" else "Wrong email or password";
    \\}
    \\
    \\//lyn:route GET /login
    \\pub fn LoginPage() lyn.Node {
    \\    var email = lyn.state("");
    \\    var password = lyn.state("");
    \\    var problem = lyn.state("");
    \\    lyn.title("Sign in");
    \\    return (
    \\        <form onSubmit={(e) => { e.preventDefault(); problem = signIn(email, password); if (problem == "") lyn.navigate("/dashboard"); }}>
    \\            <h1>Sign in</h1>
    \\            <p><label>Email <input name="email" type="email" autocomplete="username" required value={email} onInput={(e) => email = e.target.value} /></label></p>
    \\            <p><label>Password <input name="password" type="password" autocomplete="current-password" required value={password} onInput={(e) => password = e.target.value} /></label></p>
    \\            <button type="submit">Sign in</button>
    \\            <p role="alert">{problem}</p>
    \\            <p>No account yet? <a href="/register">Make one</a></p>
    \\        </form>
    \\    );
    \\}
    \\
;

const register_page =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\/// "" when it worked: the new user is signed in.
    \\//lyn:ratelimit 10 60
    \\pub fn signUp(allocator: std.mem.Allocator, req: *lyn.Request, name: []const u8, email: []const u8, password: []const u8) ![]const u8 {
    \\    const called = std.mem.trim(u8, name, " \t\r\n");
    \\    const address = try std.ascii.allocLowerString(allocator, std.mem.trim(u8, email, " \t\r\n"));
    \\    if (called.len == 0 or called.len > 80) return "Give a name of 80 letters at most";
    \\    if (address.len > 255 or address.len < 3 or std.mem.indexOfScalar(u8, address[1 .. address.len - 1], '@') == null) return "Give an email address";
    \\    if (password.len < 8 or password.len > 1024) return "A password has at least 8 characters";
    \\    // (before anything is looked up: the answer takes as long when there is an account already)
    \\    const hash = try lyn.auth.hash(allocator, password);
    \\    const conn = try lyn.db.default();
    \\    const added = try conn.execute("INSERT INTO users (name, email, password) VALUES (?, ?, ?) ON CONFLICT (email) DO NOTHING", &.{ .{ .text = called }, .{ .text = address }, .{ .text = hash } });
    \\    if (added == 0) return "This address can't be used. If it is yours, sign in";
    \\    const row = try conn.query(allocator, "SELECT CAST(id AS TEXT) AS id FROM users WHERE email = ?", &.{.{ .text = address }});
    \\    if (row.rows.items.len == 0) return error.NoSuchUser;
    \\    try lyn.auth.login(req, row.rows.items[0].getText("id") orelse return error.NoSuchUser);
    \\    return "";
    \\}
    \\
    \\//lyn:route GET /register
    \\pub fn RegisterPage() lyn.Node {
    \\    var name = lyn.state("");
    \\    var email = lyn.state("");
    \\    var password = lyn.state("");
    \\    var problem = lyn.state("");
    \\    lyn.title("Make an account");
    \\    return (
    \\        <form onSubmit={(e) => { e.preventDefault(); problem = signUp(name, email, password); if (problem == "") lyn.navigate("/dashboard"); }}>
    \\            <h1>Make an account</h1>
    \\            <p><label>Name <input name="name" autocomplete="name" required value={name} onInput={(e) => name = e.target.value} /></label></p>
    \\            <p><label>Email <input name="email" type="email" autocomplete="username" required value={email} onInput={(e) => email = e.target.value} /></label></p>
    \\            <p><label>Password <input name="password" type="password" autocomplete="new-password" minlength="8" required value={password} onInput={(e) => password = e.target.value} /></label></p>
    \\            <button type="submit">Make the account</button>
    \\            <p role="alert">{problem}</p>
    \\            <p>There is one already? <a href="/login">Sign in</a></p>
    \\        </form>
    \\    );
    \\}
    \\
;

const sign_out =
    \\const lyn = @import("lyn");
    \\
    \\pub fn signOut(req: *lyn.Request) !void {
    \\    try lyn.auth.logout(req);
    \\}
    \\
    \\pub fn SignOut() lyn.Node {
    \\    return (<button type="button" onClick={() => { signOut(); lyn.navigate("/login"); }}>Sign out</button>);
    \\}
    \\
;

const dashboard_page =
    \\const lyn = @import("lyn");
    \\
    \\const User = struct { id: i64, name: []const u8 };
    \\
    \\//lyn:route GET /dashboard
    \\//lyn:auth redirect=/login
    \\pub fn Dashboard(req: *lyn.Request) !lyn.Node {
    \\    const me = try lyn.auth.user(User, req) orelse return error.SignedOut;
    \\    lyn.title("Dashboard");
    \\    return (
    \\        <section>
    \\            <h1>Hello, {me.name}</h1>
    \\            <p>Only who signed in sees this page.</p>
    \\            <SignOut />
    \\        </section>
    \\    );
    \\}
    \\
;

const saas_dashboard =
    \\const lyn = @import("lyn");
    \\
    \\const User = struct { id: i64, name: []const u8 };
    \\
    \\//lyn:route GET /dashboard
    \\//lyn:auth redirect=/login
    \\pub fn Dashboard(req: *lyn.Request) !lyn.Node {
    \\    const me = try lyn.auth.user(User, req) orelse return error.SignedOut;
    \\    lyn.title("Dashboard");
    \\    return (
    \\        <section>
    \\            <h1>Hello, {me.name}</h1>
    \\            <p>Only who signed in sees this page.</p>
    \\            <p><a href="/projects">Projects</a> <a href="/settings">Settings</a></p>
    \\            <SignOut />
    \\        </section>
    \\    );
    \\}
    \\
;

const saas_projects =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\const Project = struct { id: i64, name: []const u8 };
    \\
    \\// (No browser can call this one: only the page and the functions below do)
    \\fn projectsOf(allocator: std.mem.Allocator, req: *lyn.Request) ![]Project {
    \\    const conn = try lyn.db.default();
    \\    var res = try conn.query(allocator, "SELECT id, name FROM projects WHERE user_id = ? ORDER BY id DESC LIMIT 200", &.{.{ .text = req.user_id orelse return error.SignedOut }});
    \\    defer res.deinit();
    \\    return res.as(Project, allocator);
    \\}
    \\
    \\//lyn:auth
    \\//lyn:ratelimit 30 60
    \\pub fn addProject(allocator: std.mem.Allocator, req: *lyn.Request, name: []const u8) ![]Project {
    \\    const clean = std.mem.trim(u8, name, " \t\r\n");
    \\    if (clean.len > 0 and clean.len <= 255) {
    \\        const conn = try lyn.db.default();
    \\        _ = try conn.insert("INSERT INTO projects (user_id, name) VALUES (?, ?)", &.{ .{ .text = req.user_id orelse return error.SignedOut }, .{ .text = clean } });
    \\    }
    \\    return projectsOf(allocator, req);
    \\}
    \\
    \\// Each function that a handler calls has its own line for who may call it, as the page's isn't about them: anyone can
    \\// call them. And each keeps to the caller's own rows
    \\//lyn:auth
    \\pub fn removeProject(allocator: std.mem.Allocator, req: *lyn.Request, id: i64) ![]Project {
    \\    const conn = try lyn.db.default();
    \\    _ = try conn.execute("DELETE FROM projects WHERE id = ? AND user_id = ?", &.{ .{ .int = id }, .{ .text = req.user_id orelse return error.SignedOut } });
    \\    return projectsOf(allocator, req);
    \\}
    \\
    \\//lyn:route GET /projects
    \\//lyn:auth redirect=/login
    \\pub fn Projects(allocator: std.mem.Allocator, req: *lyn.Request) !lyn.Node {
    \\    var projects = lyn.state(try projectsOf(allocator, req));
    \\    var name = lyn.state("");
    \\    lyn.title("Projects");
    \\    return (
    \\        <section>
    \\            <h1>Projects</h1>
    \\            <form onSubmit={(e) => { e.preventDefault(); projects = addProject(name); name = ""; }}>
    \\                <input name="name" aria-label="Name" placeholder="Name" required value={name} onInput={(e) => name = e.target.value} />
    \\                <button type="submit">Add</button>
    \\            </form>
    \\            <ul>{lyn.map(projects, (p) => <li key={p.id}>{p.name} <button type="button" onClick={() => projects = removeProject(p.id)}>Delete</button></li>)}</ul>
    \\            <p><a href="/dashboard">Dashboard</a></p>
    \\        </section>
    \\    );
    \\}
    \\
;

const saas_settings =
    \\const std = @import("std");
    \\const lyn = @import("lyn");
    \\
    \\const User = struct { id: i64, name: []const u8, email: []const u8 };
    \\
    \\//lyn:auth
    \\//lyn:ratelimit 30 60
    \\pub fn saveName(req: *lyn.Request, name: []const u8) ![]const u8 {
    \\    const clean = std.mem.trim(u8, name, " \t\r\n");
    \\    if (clean.len == 0 or clean.len > 80) return "Give a name of 80 letters at most";
    \\    const conn = try lyn.db.default();
    \\    _ = try conn.execute("UPDATE users SET name = ? WHERE id = ?", &.{ .{ .text = clean }, .{ .text = req.user_id orelse return error.SignedOut } });
    \\    return "Saved";
    \\}
    \\
    \\//lyn:route GET /settings
    \\//lyn:auth redirect=/login
    \\pub fn Settings(req: *lyn.Request) !lyn.Node {
    \\    const me = try lyn.auth.user(User, req) orelse return error.SignedOut;
    \\    var name = lyn.state(me.name);
    \\    var message = lyn.state("");
    \\    lyn.title("Settings");
    \\    return (
    \\        <section>
    \\            <h1>Settings</h1>
    \\            <p>{me.email}</p>
    \\            <form onSubmit={(e) => { e.preventDefault(); message = saveName(name); }}>
    \\                <p><label>Name <input name="name" autocomplete="name" required value={name} onInput={(e) => name = e.target.value} /></label></p>
    \\                <button type="submit">Save</button>
    \\                <p role="status">{message}</p>
    \\            </form>
    \\            <p><a href="/dashboard">Dashboard</a> <SignOut /></p>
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
/// Signing up, signing in and out, and a page for who is signed in.
const accounts = [_]File{
    .{ .path = make.boot_file, .text = accounts_boot },
    .{ .path = "ui/pages/login.lynz", .text = login_page },
    .{ .path = "ui/pages/register.lynz", .text = register_page },
    .{ .path = "ui/components/sign_out.lynz", .text = sign_out },
    .{ .path = "database/migrations/001_create_users.sql", .text = users_table },
};
const boot: File = .{ .path = make.boot_file, .text = make.setup_template };
const no_migrations: File = .{ .path = "database/migrations/.gitkeep", .text = "" };

/// The files of a preset, but for the two that differ in each project.
pub fn filesOf(preset: Preset) []const File {
    return switch (preset) {
        .fullstack => &(base ++ pages ++ accounts ++ [_]File{
            .{ .path = "ui/pages/index.lynz", .text = index },
            .{ .path = "ui/pages/dashboard.lynz", .text = dashboard_page },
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
        .saas => &(base ++ pages ++ accounts ++ [_]File{
            .{ .path = "ui/pages/index.lynz", .text = saas_index },
            .{ .path = "ui/pages/dashboard.lynz", .text = saas_dashboard },
            .{ .path = "ui/pages/projects.lynz", .text = saas_projects },
            .{ .path = "ui/pages/settings.lynz", .text = saas_settings },
            .{ .path = "ui/api/health.lynz", .text = health },
            .{ .path = "database/migrations/002_create_projects.sql", .text = projects_table },
            .{ .path = "tests/app_test.zig", .text = home_test },
        }),
    };
}

pub const titleOf = settings.titleOf;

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

pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8, out: *std.Io.Writer, environ: ?*const std.process.Environ.Map) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();

    var dir: []const u8 = "";
    var preset: ?Preset = null;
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
            if (dir.len > 0) {
                try out.print("One folder at a time, not {s} and {s} (a name with spaces goes in quotes)\n{s}", .{ dir, arg, usage });
                return 1;
            }
            dir = arg;
        } else if (std.mem.eql(u8, arg, "--force")) {
            force = true;
        } else {
            const one = if (std.mem.eql(u8, arg, "--default")) Preset.fullstack else std.meta.stringToEnum(Preset, arg[2..]) orelse {
                try out.print("There is no {s}.\n{s}", .{ arg, usage });
                return 1;
            };
            if (preset != null and preset.? != one) {
                try out.print("One preset at a time: --default, --minimal, --api or --saas\n{s}", .{usage});
                return 1;
            }
            preset = one;
        }
    }
    if (dir.len == 0 or value_next) {
        try out.writeAll(usage);
        return 1;
    }
    if (!force) if (cwd.openDir(io, dir, .{ .iterate = true })) |opened| {
        var d = opened;
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| {
            // (a repository that was just made, and what a Mac's Finder leaves)
            if (std.mem.eql(u8, e.name, ".git") or std.mem.eql(u8, e.name, ".DS_Store")) continue;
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
    try out.print("Created {s} ({s}) in {s}:\n", .{ title, @tagName(preset orelse .fullstack), dir });
    for ([_][]const File{ &own, filesOf(preset orelse .fullstack) }) |files| for (files) |given| {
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
    const lynz = try command_line.program(a, io, environ);
    // (`cd` takes a name that begins with - for an option)
    const to = if (dir[0] == '-') try std.fmt.allocPrint(a, "./{s}", .{dir}) else dir;
    try out.writeAll("\nNext:\n");
    if (!std.mem.eql(u8, dir, ".")) try out.print("  cd {s}\n", .{try command_line.quoted(a, to)});
    if (preset != .minimal) try out.print("  {s} migrate\n", .{lynz});
    try out.print("  {s} serve\nThen open http://127.0.0.1:8080, and Studio at http://127.0.0.1:8080/_lyn/studio\n", .{lynz});
    return 0;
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
        try T.expectEqual(@as(u8, 0), try run(T.allocator, io, &.{ dir, preset }, &w.writer, null));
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
        try T.expectEqual(@as(u8, 1), try run(T.allocator, io, &.{ dir, preset }, &w.writer, null));
        try T.expect(std.mem.indexOf(u8, w.written(), "nothing was written") != null);
        try T.expectEqualStrings("// mine\n", try d.readFileAlloc(io, "app/boot.zig", a, .limited(4096)));
        try T.expectEqual(@as(u8, 0), try run(T.allocator, io, &.{ dir, preset, "--force" }, &w.writer, null));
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
        .{ &.{ "x", "--api", "--saas" }, "One preset at a time" },
        .{ &.{ "my", "shop" }, "One folder at a time, not my and shop" },
        .{ &.{try std.fmt.allocPrint(a, "{s}/file", .{root})}, "can't make a project" },
        .{ &.{ try std.fmt.allocPrint(a, "{s}/blocked", .{root}), "--force" }, "could not write" },
    }) |c| {
        var w: std.Io.Writer.Allocating = .init(a);
        try T.expectEqual(@as(u8, 1), try run(T.allocator, io, c[0], &w.writer, null));
        errdefer std.debug.print("{s}\n", .{w.written()});
        try T.expect(std.mem.indexOf(u8, w.written(), c[1]) != null);
    }
}

test "lynz new writes into a folder that has only a repository, and its steps can be copied" {
    const io = T.io;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "it's mine/.git");
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/it's mine", .{tmp.sub_path});
    var w: std.Io.Writer.Allocating = .init(a);
    try T.expectEqual(@as(u8, 0), try run(T.allocator, io, &.{ dir, "--default" }, &w.writer, null));
    const lynz = try command_line.program(a, io, null);
    const steps = try std.fmt.allocPrint(a, "\nNext:\n  cd {s}\n  {s} migrate\n  {s} serve\nThen open http://127.0.0.1:8080, and Studio at http://127.0.0.1:8080/_lyn/studio\n", .{ try command_line.quoted(a, dir), lynz, lynz });
    errdefer std.debug.print("{s}\n", .{w.written()});
    try T.expect(std.mem.endsWith(u8, w.written(), steps));
    // The files that make an app of the ones with accounts
    for ([_][]const u8{ "login", "register", "dashboard" }) |page| try tmp.dir.access(io, try std.fmt.allocPrint(a, "it's mine/ui/pages/{s}.lynz", .{page}), .{});
}
