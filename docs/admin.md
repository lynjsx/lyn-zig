# Application Admin Console (`/_lyn/admin`) & Granular RBAC

## What You'll Learn

Most web frameworks force you to spend weeks building an internal admin panel and a role-based permissions system from scratch — or pull in heavy third-party packages. Lyn-Zig includes both natively in your compiled binary (`src/admin/admin.zig` and `src/auth/permissions.zig`) via `@embedFile("admin.html")` and `@embedFile("login.html")`.

In this guide you will learn:

1. The critical difference between **Lyn Studio (`/_lyn/studio`)** (development-only) and **Lyn Admin (`/_lyn/admin`)** (built for both development and production).
2. How to expose any Zig endpoint or RPC in `/_lyn/admin` with a single `//lyn:admin` directive.
3. All **9 typed renderers** (`stats`, `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, `custom`), smart inference rules, and RFC-4180 CSV Import/Export.
4. How `AdminPanel` enforces **fail-closed production security**, rate-limited logins, CSRF headers, and zero-CORS hardening.
5. How **Granular RBAC & Permission Objects** work across JSX (`<button permission="key">`), `//lyn:permission`, `isAllowed` / `is_allowed`, 7 SQLite `lyn_*` tables, and the live `/_lyn/admin#rbac` console.

### Plain-English Mental Model: Studio vs. Admin

| Console | URL | Who Uses It | Environments |
| --- | --- | --- | --- |
| **Lyn Studio** | `/_lyn/studio` | Developers debugging SQL, profiler traces, routes, and `.env` | **Development localhost ONLY** (403 for non-local requests; off in production mode) |
| **Lyn Admin** | `/_lyn/admin` | Operations, support staff, finance, and team admins | **Development AND Production** (fail-closed in production without auth) |

---

## Step 1: Annotate Endpoints & RPCs with `//lyn:admin`

Add `//lyn:admin` (or `/// @admin`) above any endpoint or server function in `ui/api/` (or any `.lynz` file):

```zig
// ui/api/admin.lynz
const lyn = @import("lyn");

// 1. Auto-loading KPI metric cards
//lyn:route GET /api/admin/kpis
//lyn:admin group=Dashboard type=stats title="Workspace KPIs" order=1
pub fn adminKpis() ![]const u8 {
    return "{\"users\":42,\"openTickets\":7,\"healthy\":true}";
}

// 2. Searchable, sortable, CSV-exportable table
//lyn:route GET /api/admin/users
//lyn:admin group=Users type=table title="All Users" order=1 columns=id,name,email,role
pub fn listAdminUsers() ![]const u8 {
    return "{\"items\":[{\"id\":1,\"name\":\"Ada Lovelace\",\"email\":\"ada@lynjsx.com\",\"role\":\"admin\"}]}";
}

// 3. Bulk RFC-4180 CSV Import with drag-and-drop, Paste CSV, and preview
//lyn:route POST /api/admin/users/import
//lyn:admin group=Users type=import title="Import Users CSV" order=2 columns=name,email,role
//lyn:auth admin
//lyn:permission users.import label="Import Users CSV" group="Users"
pub fn importAdminUsers(file: lyn.UploadedFile) ![]const u8 {
    _ = file;
    return "{\"imported\":0}";
}

// 4. Destructive operational action with confirmation prompt
//lyn:route POST /api/admin/sessions/prune
//lyn:admin group=Maintenance type=action title="Prune Expired Sessions" danger=true confirm="Prune expired sessions now?"
//lyn:auth admin
pub fn pruneSessions() ![]const u8 {
    return "{\"pruned\":12}";
}
```

### All `//lyn:admin` Directive Keys (`src/compiler/directives.zig`)

| Option | Type / Default | Purpose |
| --- | --- | --- |
| `group` | string (`"General"`) | Sidebar tab name grouping related panels (e.g. `Dashboard`, `Users`, `Billing`). |
| `type` | one of 9 renderers | Explicit renderer type; inferred automatically if omitted. |
| `title` | string (fn name) | Human-readable panel heading. |
| `description` | string (`""`) | Subtitle shown under the panel title. |
| `icon` | string (`""`) | Optional SVG icon key (Admin uses SVG-only icons, zero emojis). |
| `order` | `i32` (`100`) | Sort priority within the group (lower numbers appear first). |
| `columns` | comma-separated | Explicit column order for `table` and CSV `import` templates (`columns=id,name,email`). |
| `confirm` | string (`null`) | Confirmation prompt text required before running an action. |
| `danger` | `bool` (`false`) | Highlights destructive actions in red (auto-inferred for `DELETE` or `delete`/`purge`/`reset` names). |
| `hidden` | `bool` (`false`) | Excludes the function from `/_lyn/admin` even if scanned. |
| `ability` | string (`null`) | Specific auth gate or RBAC permission required to invoke this panel. An option the compiler does not know (such as `abilty=`) is the error `LYNZ011`. |
| `submitLabel` / `submit_label` | string | Custom submit button text (e.g. `"Run Sync"`). |
| `autoLoad` / `auto_load` | `bool` | Whether the panel fetches data immediately on tab open (defaults `false` for `action` and `import`). |

---

## Step 2: All 9 Typed Renderers & Smart Inference

| Type | Default Button | Purpose & Built-In UI |
| --- | --- | --- |
| `stats` | `Fetch` | Auto-loading KPI metric cards for counts, totals, and health booleans. |
| `table` | `Load` | Searchable, sortable data table with one-click CSV Export. |
| `chart` | `Fetch` | Visual breakdown, bar, and series charts. |
| `log` | `Load` | Chronological audit log and activity event feed. |
| `detail` | `Fetch` | Key-value status, health, and configuration inspector. |
| `form` | `Submit` | Auto-generated typed input form with validation feedback. |
| `import` | `Import CSV` | Drag-and-drop file upload, Paste CSV area, downloadable template, and live preview (`POST /_lyn/admin/api/csv-preview`) powered by `lyn.admin.parseCsv` (RFC-4180 quoted fields and escaped `""`). |
| `action` | `Run Action` | Operational trigger button with optional red danger styling and confirmation bar. |
| `custom` | `Execute` | Custom rendered HTML or structured JSON panel. |

If you omit `type=`, `directives.inferAdminType` automatically selects the best renderer from the function name, HTTP method, and parameters (`stats`/`kpi` -> `stats`, `audit`/`log` -> `log`, `chart`/`trend` -> `chart`, `health`/`status`/`get_` -> `detail`, `import_` or `UploadedFile` -> `import`, `GET`/`list_` -> `table`, `DELETE`/`prune_`/`reset_` -> `action`).

---

## Step 3: Mounting `AdminPanel` & Production Fail-Closed Security

`lynz serve` and `lynz build` apps already mount Lyn Admin at `/_lyn/admin` with the project's `//lyn:admin` panels (the setup gets it as `s.admin`). In a hand-written app, mount `AdminPanel` onto `lyn.App` yourself:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn mountAdminConsole(
    allocator: std.mem.Allocator,
    io: std.Io,
    adm: *lyn.admin.AdminPanel, // lives in main, next to `app`, so the pointer stays valid
    app: *lyn.App,
    env: *const lyn.env.Env,
    auth_mgr: *lyn.auth.AuthManager,
    perms: *lyn.permissions.Permissions,
    is_prod: bool,
) void {
    adm.* = lyn.admin.AdminPanel.init(allocator, .{
        .title = "SprintFlow Admin",
        .prefix = "/_lyn/admin",
        .production = is_prod,
        .admin_password_hash = env.get("ADMIN_PASSWORD_HASH"),
        .ability = "admin.access",
        .allowed_hosts = if (is_prod) &.{"admin.example.com"} else &.{},
        .studio_url = if (is_prod) null else "/_lyn/studio",
    });
    adm.io = io; // required: logins fail with error.AdminPanelIoRequired without it

    adm.attachAuth(auth_mgr, perms);
    app.mountAdmin("/_lyn/admin", lyn.admin.AdminPanel.handleHttp, adm);
}
```

Call it from `main` with `var adm: lyn.admin.AdminPanel = undefined;`, then `mountAdminConsole(gpa, io, &adm, &app, &env, &auth_mgr, &perms, is_prod);` and `defer adm.deinit();`. `lynz serve` does all of this for you: it reads `ADMIN_PASSWORD` / `ADMIN_PASSWORD_HASH` from the environment (or `.env`) in production mode and sets `adm.io`.

### Non-Negotiable Security Guarantees (`src/admin/admin.zig`)

1. **Fail-Closed in Production**: When `production = true`, `AdminPanel.dispatch` checks `isConfiguredForProduction()`. If none of `guard`, `ability`, `admin_password`, or `admin_password_hash` are configured, every request to `/_lyn/admin` returns HTTP `403`.
2. **Local-Only Dev Mode**: In development without explicit auth credentials, Admin only answers requests that really come from your own machine: the socket peer is loopback (`127.0.0.1`, `::1`), the `Host` header is `localhost`, `127.0.0.1` or `[::1]` (this blocks DNS-rebinding tricks), no header says that a tunnel or proxy asks for somebody elsewhere ([which ones, and what can't be detected](studio.md#tunnels-and-proxies-in-front-of-lynz-serve)), and the request is not cross-site. `POST /_lyn/admin/api/dev-login` signs in without a password under the same conditions only: it is off when `production = true`, `allow_loopback_dev = false`, or a password, `guard` or `ability` is set. Its sessions work only from your machine and end when one of those is set.
3. **Rate-Limited Login & Strict Cookies**: `POST /_lyn/admin/login` (and `/api/login`) only answers same-origin requests, and enforces **10 attempts per 60 seconds per address** (an IPv6 /64 network counts as one address) plus **60 per minute from all addresses together** (`AdminOptions.login_attempts_per_minute`, 0 turns it off). More get `429 Too Many Requests` until the minute is over; sessions that are already open keep working. It verifies PBKDF2 hashes with `lyn.auth.verifyPassword` (a plain `admin_password` is compared in constant time), and sets an `HttpOnly; SameSite=Strict` `_lyn_admin` cookie (`Max-Age=28800`, plus `Secure` in production or over HTTPS).
4. **Real Server-Side Sessions**: The cookie holds a random 256-bit token (needs `adm.io`). The session lives on the server for **8 hours** (`lyn.admin.admin_session_ttl_sec`), expired sessions are pruned at each new login, and `POST /_lyn/admin/api/logout` (same-origin only) deletes the session on the server, so a copied cookie stops working too.
5. **Item Abilities Fail Closed**: A panel with `ability=...` is denied (`403`) unless an `AuthManager` is attached (`adm.attachAuth`) and says yes. `register` does not read `//lyn:auth` or `//lyn:permission`: repeat the key in `.ability`, or call `adm.attachRpc(&app.rpc)`. Panels then also ask your `app.rpc.setGuard` guard about the signed-in user, with the requirements of the server function named in `.fn_name`.
6. **Access Control Is Bound by Your Own Permissions**: A user let in by `.guard` or `.ability` needs the permission `admin.rbac` (`AdminOptions.rbac_ability`) to change roles, groups and permissions, and can only grant, edit or remove what they hold themselves. The admin password and local dev mode are not limited. The role `admin` can't be deleted.
7. **Hardened Response Headers on Every Response**: `AdminPanel.handleHttp` strips `Access-Control-Allow-Origin` and `Access-Control-Allow-Credentials` and enforces:
   - `X-Content-Type-Options: nosniff`
   - `X-Frame-Options: DENY`
   - `Content-Security-Policy: frame-ancestors 'none'`
   - `Referrer-Policy: no-referrer`
   - `Cache-Control: no-store`
8. **CSRF & Origin Protection**: Every `/_lyn/admin/api/*` endpoint requires header `X-Lyn-Admin: 1` and passes `middleware.verifySameOrigin`.
9. **Built-In Documentation Dock**: The embedded `/_lyn/admin` UI includes Dark/Light theme switching, contextual Tab Docs, and a fixed 9-guide Documentation dock for operators.

---

## Step 4: Granular RBAC & Permission Objects (`src/auth/permissions.zig`)

**Permission Objects** are named capabilities (like `"tasks.view"`, `"tasks.delete"`, `"invoices.refund"`) that stay synchronized across your `.lynz` templates, your Zig server, your SQLite database, and the live **Access Control (`#rbac`)** tab inside `/_lyn/admin`.

### Five Ways to Define & Check Permission Objects

1. **JSX HTML Element**: `<button permission="tasks.delete" onClick={() => deleteTask(id)}>Delete</button>`
2. **JSX Component Tag**: `<BillingPanel permission="billing.view" />`
3. **Directive**: `//lyn:permission tasks.import label="Bulk Import Tasks" group="Tasks" description="Upload task CSVs"` above a page, endpoint or server function, which then needs the permission. `enforce=false` only lists the key.
4. **Code Check (`isAllowed` / `is_allowed`)**: `isAllowed("tasks.create")` or `is_allowed("tasks.create")` in `.lynz` expressions and handlers (both camelCase `isAllowed` and snake_case `is_allowed` work identically in SSR and browser!).
5. **Programmatic Registry**: `try perms.define("reports.export", "Export Reports", "Reports", "Download CSV reports");`

### Wildcards, OR Expressions & 7 Standard SQL Tables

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

### SSR & Browser Hydration Parity

1. **Server-Side Rendering**: `lyn.node.renderWithPermissions(allocator, tree, perms_ctx)` checks every element's `permission` attribute before writing its tag. Unauthorized elements are omitted completely, and `permission="..."` is **never leaked** into the rendered HTML DOM.
2. **Browser Hydration**: Pass `try perms.effectivePermissionsJson(allocator, req.user_id)` into `pg.permissions_json`. `Page.renderDocument` writes `<meta name="lyn-permissions" content="[...]">`, which `__pe.zig.isAllowed` and `__pe.zig.is_allowed` read automatically.
3. **Live Access Control Tab (`/_lyn/admin#rbac`)**: Create custom Permission Objects, edit Roles, manage User Groups and members, and test any user's effective access live via the built-in RBAC API:

| Admin API Endpoint | Method | Purpose |
| --- | --- | --- |
| `/_lyn/admin/api/schema` | `GET` | Lists groups, panel items, counts, and `rbacSummary`. |
| `/_lyn/admin/api/invoke` | `POST` | Invokes an admin panel handler by `id` (enforcing `item.ability`). |
| `/_lyn/admin/api/csv-preview` | `POST` | Parses RFC-4180 CSV text and returns row preview JSON (`413` above 100,000 rows or 1,000,000 cells, `error.CsvTooLarge` from `parseCsv`). |
| `/_lyn/admin/api/rbac` | `GET` | Full RBAC snapshot (`permissions`, `roles`, `groups`, `users`). |
| `/_lyn/admin/api/rbac/permissions` | `POST` / `DELETE` | Create or delete custom Permission Objects. |
| `/_lyn/admin/api/rbac/roles` | `POST` / `DELETE` | Create, update permissions on, or delete Roles. |
| `/_lyn/admin/api/rbac/groups` | `POST` / `DELETE` | Create, update roles/members on, or delete User Groups. |
| `/_lyn/admin/api/rbac/inspect?userId=u1&check=tasks.delete` | `GET` | Inspect a user's groups, roles, effective permissions, and live check result. |

---

## Where Does Each Line Run?

| Feature | Native Zig Server | Browser (`/admin` & Pages) |
| --- | --- | --- |
| `AdminPanel.handleHttp` & `apiInvoke` | Verifies auth, `X-Lyn-Admin: 1`, origin, host allowlist, and panel `ability`. | Renders the embedded Admin Console SPA (`admin.html`). |
| `Permissions` (`allowed`, `effectivePermissions`) | Enforces SSR omission (`renderWithPermissions`), RPC guards, and SQL persistence. | Reads `<meta name="lyn-permissions">` for `isAllowed` / `is_allowed` UI controls. |
| `parseCsv` | Parses RFC-4180 CSV bytes natively in Zig. | Displays drag-and-drop preview before submitting import. CSV Export puts a `'` before cells that a spreadsheet would run as a formula (`=`, `+`, `-`, `@`; plain numbers stay as they are). |

### What Reaches the Browser (Security)

- Unauthorized JSX elements with `permission="..."` never appear in the HTML source sent over the network.
- Even if a malicious user edits `<meta name="lyn-permissions">` in browser DevTools to unhide a button, the actual Zig server function or endpoint **re-checks** `Permissions.allowed` via `//lyn:permission` / `rpc.setGuard` and returns HTTP `403 Forbidden`.

---

## Common Mistakes & Troubleshooting

### 1. Getting `403 {"error":"Lyn Admin is disabled in production..."}`

You set `.production = true` without configuring at least one of `.guard`, `.ability`, `.admin_password`, or `.admin_password_hash`.

**Fix:** Hash an admin password using `lyn.auth.hashPasswordDefault`, store it in `ADMIN_PASSWORD_HASH`, and pass `.admin_password_hash = env.get("ADMIN_PASSWORD_HASH")`. With `lynz serve`, just set `ADMIN_PASSWORD_HASH` (or `ADMIN_PASSWORD`) in the environment.

### 2. Getting `403 {"error":"Missing X-Lyn-Admin header"}` in custom API tests

All `/_lyn/admin/api/*` requests require the `X-Lyn-Admin: 1` header as a CSRF defense. Pass `.{ .name = "X-Lyn-Admin", .value = "1" }` in `AppTester.request`.

### 3. Login fails with `error.AdminPanelIoRequired`

You built your own `AdminPanel` and forgot `adm.io = io;`. Admin needs `std.Io` to create random session tokens and read the clock.

### 4. Admin says `403` in development when opened from another device or a tunnel

Dev mode only trusts requests from your own machine. Open `http://127.0.0.1:8080/_lyn/admin` or `http://localhost:8080/_lyn/admin` locally, or configure a password (`admin_password_hash`) to use Admin from elsewhere.

### 5. Empty `permission=""` attribute (`LYNZ004`)

Writing `<button permission="">Delete</button>` triggers compile error `LYNZ004: permission attribute cannot be empty`.

### 6. Forgetting `adm.attachAuth(&auth_mgr, &perms)`

If `adm.permissions` is `null`, the `/_lyn/admin#rbac` tab shows empty lists and mutations return `400 {"error":"Permissions engine not attached"}`. Panels with `ability=...` are also denied, because nothing can check the ability. Always call `adm.attachAuth(&auth_mgr, &perms)` before serving.

---

## Try It Yourself

1. Start `./bin/lynz serve examples/taskboard --port 8080` and open `http://127.0.0.1:8080/_lyn/admin`.
2. Open the **Tasks** tab, test **Import Tasks CSV** by pasting `title,priority,col` + a sample row, and click **All Tasks** to see your newly imported task in SQLite.
3. Click the **Access Control (`#rbac`)** tab, inspect `dev-admin@localhost`, create a new role `"qa-reviewer"` with `"tasks.view"`, and test a live permission check.

## Next Steps

- [Lyn Studio & Dev Error Page](studio.md) — explore the development-only companion dashboard at `/_lyn/studio`.
- [Config, Validation, Auth, OAuth 2.0 & Middleware](auth-and-middleware.md) — connect `AuthManager` sessions and OAuth logins to your RBAC roles.
- [Testing & Headless Browser E2E](testing.md) — test RBAC gating and Admin panels with `AppTester`.
