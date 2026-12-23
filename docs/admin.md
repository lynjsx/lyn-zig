# Admin Console (`/_lyn/admin`) & Granular RBAC

Lyn-Zig has an admin panel and a role-based permission system in your binary. The panel's pages are the same in every Lyn port; what is in it comes from your own functions.

In this guide you will learn:

1. How to put an endpoint or a server function in the Console with one `//lyn:admin` directive.
2. The nine panel types, and which one a function gets without `type=`.
3. Who can open it: at your computer, with a password, with the accounts of your app, or as your app decides.
4. How Permission Objects, roles and user groups work in markup, on the server and in the Console's **Access Control** tab.

| Console | URL | Who uses it | Where |
| --- | --- | --- | --- |
| [Lyn Studio](studio.md) | `/_lyn/studio` | You, while you write the app: SQL, profiler, routes, `.env` | Development, at this computer only |
| **Lyn Admin** | `/_lyn/admin` | Operations, support, finance, team admins | Development and production |

---

## Step 1: `//lyn:admin`

Write `//lyn:admin` above an endpoint or a server function in any `.lynz` file:

```zig
// ui/admin/members.lynz
const std = @import("std");
const lyn = @import("lyn");

const Kpis = struct { members: i64, admins: i64, healthy: bool };
const Member = struct { id: i64, name: []const u8, email: []const u8, role: []const u8 };

// Cards with numbers, loaded when the tab opens
//lyn:route GET /api/admin/workspace
//lyn:admin group=Dashboard type=stats title="Workspace" order=1
//lyn:auth admin
pub fn workspace() !Kpis {
    const db = try lyn.db.default();
    var all = db.table("users");
    defer all.deinit();
    var admins = db.table("users");
    defer admins.deinit();
    _ = try admins.where("role", .{ .text = "admin" });
    return .{ .members = try all.count(), .admins = try admins.count(), .healthy = true };
}

// A table that can be searched, sorted and saved as CSV
//lyn:route GET /api/admin/members
//lyn:admin group="Users & Team" type=table title="Members" columns=id,name,email,role
//lyn:auth admin
pub fn listMembers(allocator: std.mem.Allocator, search: ?[]const u8) ![]Member {
    var q = (try lyn.db.default()).table("users");
    defer q.deinit();
    _ = q.select("id, name, email, role");
    if (search) |text| _ = try q.whereOp("name", "LIKE", .{ .text = try std.fmt.allocPrint(allocator, "%{s}%", .{text}) });
    const rows = try q.limit(100).get(allocator);
    return rows.as(Member, allocator);
}

// A form: one input for each parameter, and //lyn:field says more about one
//lyn:route POST /api/admin/members/role
//lyn:admin group="Users & Team" type=form title="Change a role"
//lyn:field role options="admin,member" help="Admins may use this console"
//lyn:auth admin
pub fn changeRole(id: i64, role: []const u8) !struct { ok: bool } {
    _ = try (try lyn.db.default()).execute("UPDATE users SET role = ? WHERE id = ?", &.{ .{ .text = role }, .{ .int = id } });
    return .{ .ok = true };
}
```

`//lyn:admin` puts a function in the Console. It does **not** protect the function's own address: write `//lyn:auth` or `//lyn:permission` above it too, or everybody can call `/api/admin/members` without the Console.

| Option | Default | Meaning |
| --- | --- | --- |
| `group` | `General` | The tab in the sidebar |
| `type` | [as below](#step-2-the-nine-panel-types) | How it is shown |
| `title`, `description`, `icon` | the function's name, none | What the panel says. `icon` is a name such as `users`, `chart`, `upload` |
| `order`, `groupOrder` | `100` | Lower numbers come first |
| `columns` | those of the rows | The columns of a `table`, or of an `import`'s template: `columns=id,name,email` |
| `confirm` | none | What to ask before it runs |
| `danger` | `false` | Shows the button in red, and never runs by itself. Set for `DELETE` and names with `delete`, `purge`, `reset` and the like |
| `submitLabel` | by the type | The button's text |
| `autoLoad` | `true` for what only reads | Whether it runs when the tab opens |
| `ability` | none | A permission or gate that the person needs too |
| `hidden` | `false` | Not in the Console |

A value with spaces needs quotes around it, and in them `\"` is a quote and `\\` a backslash (`title="The \"best\" teas"`). An option that the compiler doesn't know (`abilty=`) is the error `LYNZ011`. `//lyn:field <parameter>` takes `label`, `help`, `placeholder`, `options`, `input` (`textarea`, `password`, ...), `min`, `max`, `step` and `rows`.

Functions that look like an administrator's are there without the directive: an endpoint under `/api/admin/` or `/admin/`, and a function whose name begins with `admin`. They run by themselves only for `GET`, and never when their name says `delete` or the like. `s.admin.opts.auto_discover = false;` in the setup turns this off.

The Console's **Docs** tab has all of this with samples for your own version.

---

## Step 2: The Nine Panel Types

| Type | What it shows |
| --- | --- |
| `stats` | A card for each number, text and yes/no |
| `table` | Rows to search and sort, with CSV export |
| `chart` | Bars and lines |
| `log` | Events, newest first |
| `detail` | Names and values |
| `form` | An input for each parameter, and what the function answered |
| `import` | A CSV file or pasted rows, with a template and a preview of five rows. The function gets the file as `lyn.UploadedFile`; `lyn.admin.parseCsv` reads it |
| `action` | A button |
| `custom` | HTML that you made, or JSON |

Without `type=` the function's name, method and parameters decide: a `lyn.UploadedFile` or `import...` is an `import`; `delete`, `clear`, `run`, `trigger` and the like an `action`; a name that starts with `save`, `create`, `update`, `set`, `send`... a `form`, or an `action` without parameters; then `stats`/`kpi`, `log`/`audit`, `chart`/`trend`, `health`/`status`; `GET` and `list...` are a `table`.

---

## Step 3: Who Can Open It

`lynz serve` and `lynz build` mount the Console, and the setup gets it as `s.admin`. The first of these that applies decides:

| What the app has | Who gets in |
| --- | --- |
| `s.admin.opts.guard` | Whom your function says yes to |
| `s.admin.opts.ability`, with [users](auth-and-middleware.md#users-in-a-lynz-project) | Users of the app who have that ability |
| `LYN_ADMIN_PASSWORD_HASH` or `LYN_ADMIN_PASSWORD` in the environment or `.env` | Who knows it. The user name is `LYN_ADMIN_USER` or `LYN_ADMIN_EMAIL`, or else `admin` |
| `s.admin.opts.authenticate` | Whom your function signs in |
| Users (`s.useUsers`) and none of the above | Users with the role `admin`, `super`, `superadmin`, `super_admin` or `owner`, or the permission `*`, by their own password |
| Nothing | In development, you, at this computer. In production nobody: the Console answers `403` and says what to set |

While the app's database can't be used, nobody comes in by an account, not even you at this computer: the pages answer `403` and the API `503`, and the reason is in the app's log. A guard, a password and `authenticate` go on. The Console then shows no roles, and Access Control answers with an error.

In development, an app with users and none of the first four also offers **quick sign-in**: one click on an administrator's account. It works at this computer only, under the name `localhost`, `127.0.0.1` or `[::1]`, and is off as soon as there is a password, guard, ability or `authenticate`. Its sessions end then too, and at the first request from elsewhere. [What counts as this computer](studio.md#tunnels-and-proxies-in-front-of-lynz-serve), and what Lyn can't detect, is the same as for Studio.

```zig
// app/boot.zig
const lyn = @import("lyn");

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    try s.useUsers(.{});
    s.admin.opts.ability = "admin.access"; // give it to a role in Access Control
}
```

### The password

Keep a hash, not the password. `lyn.auth.hashPasswordDefault` makes one, `pbkdf2_sha256$600000$salt$key`; any test can print it:

```zig
// tests/hash.zig: LYN_ADMIN_PASSWORD_HASH for .env. Run it with: lynz test --filter "admin password"
const std = @import("std");
const lyn = @import("lyn");

test "admin password" {
    const hash = try lyn.auth.hashPasswordDefault(std.testing.allocator, std.testing.io, "the password I chose");
    defer std.testing.allocator.free(hash);
    std.debug.print("LYN_ADMIN_PASSWORD_HASH='{s}'\n", .{hash});
}
```

Delete the file afterwards. In `.env`, put the hash in single quotes: it has `$` in it. `ADMIN_PASSWORD` and `ADMIN_PASSWORD_HASH`, the names before, still work.

### Under which names

In production the Console answers at every name that leads to your app. `LYN_ADMIN_HOSTS=admin.example.com` (more with commas between them), or `s.admin.opts.allowed_hosts`, keeps it to those. In development it answers at `localhost` and the computer's addresses; for a name such as `my-app.test` in `/etc/hosts`, add it to `LYN_ADMIN_HOSTS`.

### What it guards against

1. **Closed without a way in.** In production, an app that names nobody gets `403` with the reason, for the page and for every call.
2. **Guessed passwords.** Ten attempts a minute from one address (an IPv6 /64 counts as one), and twenty in five minutes for one account from all addresses together; an address that signed in to the account lately isn't held up by the others. Then `429`, with `Retry-After`. A name that isn't there takes as long as a wrong password.
3. **Copied cookies.** The cookie `_lyn_admin` (`HttpOnly`, `SameSite=Strict`, `Secure` in production or over HTTPS) is a random token whose hash the server keeps, in the app's database when there is one. A session lasts eight hours, ends with **Sign out**, and ends when the password changes or the account is deleted, deactivated or no longer an administrator's.
4. **Other sites.** Every call needs the header `X-Lyn-Admin: 1` and must come from the Console's own page. Answers can't be framed, cached, or read by another site.
5. **Panels keep their own guards.** `ability=`, `//lyn:auth`, `//lyn:permission`, `//lyn:ratelimit` and `//lyn:middleware` of the function count in the Console too. A panel that somebody may not use says so, and calling it answers `403`.
6. **Access Control needs more than being let in.** A user who got in with `guard` or `ability` needs the permission `admin.rbac` to change roles, groups and permissions, and can hand out, change and take away only what they hold themselves (`s.admin.opts.rbac_ability` names another one). Nobody can delete the role `admin`.

### In an app without `lynz`

A hand-written `main.zig` makes the `AdminPanel` itself and registers its panels in code:

```zig
const std = @import("std");
const lyn = @import("lyn");

fn kpis(_: ?*anyopaque, allocator: std.mem.Allocator, _: *lyn.Request, _: std.json.Value) anyerror![]u8 {
    return allocator.dupe(u8, "{\"orders\":42,\"healthy\":true}");
}

pub fn mountAdminConsole(
    allocator: std.mem.Allocator,
    io: std.Io,
    adm: *lyn.admin.AdminPanel, // lives in main, next to `app`, so the pointer stays valid
    app: *lyn.App,
    env: *const lyn.env.Env,
    auth_mgr: *lyn.auth.AuthManager,
    perms: *lyn.permissions.Permissions,
    is_prod: bool,
) !void {
    adm.* = lyn.admin.AdminPanel.init(allocator, .{
        .title = "SprintFlow Admin",
        .production = is_prod,
        .admin_user = env.get("LYN_ADMIN_USER"),
        .admin_password_hash = env.get("LYN_ADMIN_PASSWORD_HASH"),
        .secret = env.getOr("APP_KEY", ""), // or sessions end with the process
        .allowed_hosts = if (is_prod) &.{"admin.example.com"} else &.{},
        .studio_url = if (is_prod) null else "/_lyn/studio",
    });
    adm.io = io; // for random tokens and the time: without it, signing in fails with error.AdminPanelIoRequired
    adm.app = app; // shows what the app has
    adm.attachAuth(auth_mgr, perms); // or panels with an ability are denied, and Access Control is empty
    try adm.register(.{ .id = "kpis", .group = "Dashboard", .panel_type = .stats, .title = "Orders", .handler = kpis });
    app.mountAdmin("/_lyn/admin", lyn.admin.AdminPanel.handleHttp, adm);
}
```

`.fn_name` of `register` names a server function whose `//lyn:auth` and `//lyn:permission` count for the panel too; call `adm.attachRpc(&app.rpc)` for it.

---

## Step 4: Permission Objects, Roles and Groups

A **Permission Object** is a named thing that somebody may do (`tasks.view`, `tasks.delete`, `invoices.refund`). `lynz` finds them in your code, the server checks them, and the **Access Control** tab gives them to people.

### Where they come from

1. **On an element**: `<button permission="tasks.delete" onClick={() => deleteTask(id)}>Delete</button>` is only in the page of who may.
2. **On a component**: `<BillingPanel permission="billing.view" />`.
3. **Above a function**: `//lyn:permission tasks.import label="Import tasks" group="Tasks" description="Upload task CSVs"` above a page, an endpoint or a server function, which then needs it. `enforce=false` only lists the key, which is also how a component without a route names one.
4. **In an event handler**: `isAllowed("tasks.create")` (or `is_allowed`) in browser code, such as `onClick={() => { if (isAllowed("tasks.create")) open = true; }}`. It isn't for markup or the component's body, which run on the server: the compiler says so (`LYNZ013`). Use `permission=` there.
5. **In the setup**: `try s.permissions.define("reports.export", "Export reports", "Reports", "Download CSV reports");`
6. **In the Console**: Access Control can add its own.

### In Zig, and the seven tables

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn setupRbac(allocator: std.mem.Allocator, conn: *lyn.db.Connection) !lyn.permissions.Permissions {
    var perms = lyn.permissions.Permissions.init(allocator);
    errdefer perms.deinit();

    // Optional: attach SQLite to auto-create and persist across the 7 standard lyn_* tables
    // (or skip attachDb to run seamlessly in-memory)
    try perms.attachDb(conn);

    try perms.define("tasks.view", "View Tasks", "Tasks", "Read sprint tasks");
    try perms.define("tasks.create", "Create Tasks", "Tasks", "Add new tasks");
    try perms.define("tasks.delete", "Delete Tasks", "Tasks", "Archive tasks");

    try perms.createRole("lead", "Team Lead", "Full task access");
    try perms.setRolePermissions("lead", &.{"tasks.*"}); // supports *, prefix.*, prefix:*

    try perms.createUserGroup("eng", "Engineering", "Engineering department");
    try perms.assignRoleToGroup("eng", "lead");
    try perms.addUserToGroup("eng", "user-42");

    // Direct role assignment also supported:
    // try perms.assignRoleToUser("user-7", "lead");

    // Check exact, wildcard, OR expressions, or ALL requirements:
    const can_del = perms.allowed("user-42", "tasks.delete");           // true via tasks.*
    const can_any = perms.allowed("user-42", "billing.pay|tasks.view"); // true (OR check)
    const can_all = perms.allowedAll("user-42", &.{ "tasks.view", "tasks.create" }); // true
    _ = .{ can_del, can_any, can_all };

    return perms;
}
```

#### The 7 Persistent RBAC Tables

| Constant (`lyn.permissions.*`) | SQLite Table Name | Stores |
| --- | --- | --- |
| `TABLE_PERMISSIONS` | `lyn_permission_objects` | Permission Object catalog (`perm_key`, `label`, `category`, `description`, `source`). |
| `TABLE_ROLES` | `lyn_roles` | Named roles (`id`, `name`, `description`). |
| `TABLE_ROLE_PERMISSIONS` | `lyn_role_permissions` | Many-to-many mapping of roles to permission keys (including wildcards). |
| `TABLE_GROUPS` | `lyn_user_groups` | Organizational user groups (`id`, `name`, `description`). |
| `TABLE_GROUP_MEMBERS` | `lyn_user_group_members` | Users belonging to each group. |
| `TABLE_GROUP_ROLES` | `lyn_group_roles` | Roles inherited by every member of a group. |
| `TABLE_USER_ROLES` | `lyn_user_roles` | Direct roles assigned to individual users. |

### On the page and on the server

- An element or component with a `permission` that the visitor doesn't have isn't in the HTML at all, and the attribute itself is never sent.
- `<meta name="lyn-permissions" content="[...]">` has what this visitor may do, for `isAllowed` in browser code (and a `permission` in markup that the browser renders again). Only the pages with such code carry it: the others don't look for it. In a hand-written app, `pg.permissions_json = try perms.effectivePermissionsJson(allocator, req.user_id);` writes it.
- Changing that list in the browser shows a button, and no more: the server function or endpoint asks again, and answers `403`.

### Access Control

The tab lists users (up to those your app has), roles, groups and permissions, with where each permission was found; makes, changes and deletes roles, groups and own permissions; and tells for one user what they may do, and why. Changes are kept in the app's database (without one, until the app ends).

---

## The API

The page gets its data from an API that is the same in every Lyn port. Every call needs the header `X-Lyn-Admin: 1`; those that change something are `POST` or `DELETE` with a JSON object.

| Call | |
| --- | --- |
| `GET api/schema` | Groups, panels with their forms, counts, who is signed in |
| `POST api/invoke` | `{"id": "rpc:...", "args": {...}}`: runs a panel's function. `{"ok": true, "result": ...}` |
| `POST api/login`, `POST api/logout` | `{"email" or "username", "password"}` |
| `POST api/dev-login` | `{"id": "1"}`: quick sign-in |
| `GET api/docs` | The Docs tab |
| `GET api/rbac` | Permissions, roles, groups, users |
| `POST`/`DELETE api/rbac/permissions`, `api/rbac/roles`, `api/rbac/groups` | Change them |
| `GET api/rbac/inspect?userId=7&check=tasks.delete` | What one user may do |

A refused call answers `{"ok": false, "error": "..."}`.

---

## Common Mistakes & Troubleshooting

### 1. `403` in production

The app names nobody who may come in. Set `LYN_ADMIN_PASSWORD_HASH`, call `s.useUsers(...)`, or set `s.admin.opts.ability`, `guard` or `authenticate`.

### 2. `403` in development from another device or through a tunnel

Without a password the Console is for this computer. Open `http://localhost:8080/_lyn/admin`, or set `LYN_ADMIN_PASSWORD_HASH` to use it from elsewhere.

### 3. `403 {"error": "Missing X-Lyn-Admin header"}` in tests

Send `X-Lyn-Admin: 1` with every call under `/_lyn/admin/api/`.

### 4. "This account isn't an administrator's"

The password was right, but the account's role isn't one of an administrator. Give it the role `admin`, or say with `s.admin.opts.ability` who may come in.

### 5. `LYNZ004: permission attribute cannot be empty`

`<button permission="">` asks for nothing. Name a permission or leave the attribute out.

---

## Try It Yourself

1. Start `./bin/lynz serve examples/taskboard --port 8080` and open `http://localhost:8080/_lyn/admin`.
2. In **Tasks**, import a few tasks: paste `title,priority,col` and a row.
3. In **Access Control**, make a role "QA reviewer" with `tasks.view`, and look at what a user with it may do.

## Next Steps

- [Lyn Studio](studio.md): the tools for development.
- [Config, Validation, Auth & Middleware](auth-and-middleware.md): the app's users, sessions and OAuth.
- [Testing](testing.md): test panels and permissions with `AppTester`.
