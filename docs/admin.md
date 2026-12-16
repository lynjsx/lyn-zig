# Application Admin Console (`/_lyn/admin`) & Granular RBAC

**Lyn Admin** is a built-in, zero-dependency Application Admin Console served at `/_lyn/admin`. Unlike Lyn Studio (strictly dev-only), **Lyn Admin works in both development and production** with fail-closed production guards, rate-limited authentication, CSRF/Host/Origin checks, 9 typed renderers, RFC-4180 CSV Import & Export, SVG-only iconography (zero emojis), a fixed bottom 9-guide Documentation dock, and a live **Access Control (`#rbac`)** console for **Granular RBAC Permission Objects**.

## 1. Annotate Endpoints & RPCs with `//lyn:admin`

```zig
// 1. KPI Stats card
//lyn:route GET /api/admin/kpis
//lyn:admin group=Dashboard type=stats title="Workspace KPIs" order=1
pub fn adminKpis() ![]const u8 {
    return "{\"users\":42,\"openTickets\":7,\"healthy\":true}";
}

// 2. Searchable, sortable, CSV-exportable table
//lyn:route GET /api/admin/users
//lyn:admin group=Users type=table title="All Users" order=1 columns=id,name,email,role
pub fn listAdminUsers() ![]const u8 {
    return "{\"items\":[]}";
}

// 3. Bulk RFC-4180 CSV Import
//lyn:route POST /api/admin/users/import
//lyn:admin group=Users type=import title="Import Users CSV" order=2 columns=name,email,role
//lyn:auth admin
pub fn importAdminUsers(file: lyn.UploadedFile) ![]const u8 {
    _ = file;
    return "{\"imported\":0}";
}

// 4. Destructive operational action with confirmation bar
//lyn:route POST /api/admin/sessions/prune
//lyn:admin group=Maintenance type=action title="Prune Expired Sessions" danger=true confirm="Prune expired sessions now?"
//lyn:auth admin
pub fn pruneSessions() ![]const u8 {
    return "{\"pruned\":12}";
}
```

## 2. All 9 Typed Renderers

| Type | Purpose |
| --- | --- |
| `stats` | Auto-loading KPI metric cards |
| `table` | Searchable, sortable, CSV-exportable data table |
| `chart` | Visual breakdown / bar / series chart |
| `log` | Chronological audit & activity event feed |
| `detail` | Key-value status, health, and config inspector |
| `form` | Auto-generated typed input form with validation |
| `import` | Drag-and-drop & Paste RFC-4180 CSV importer (`/_lyn/admin/api/csv-preview`) |
| `action` | Operational trigger with optional danger confirmation bar |
| `custom` | Custom rendered HTML/JSON panel |

## 3. Mounting & Production Fail-Closed Security

```zig
var adm = lyn.admin.AdminPanel.init(allocator, .{
    .title = "SprintFlow Admin",
    .prefix = "/_lyn/admin",
    .production = !is_dev,
    .admin_password_hash = env.get("LYN_ADMIN_PASSWORD_HASH"),
    .allowed_hosts = &.{"admin.example.com"},
});
defer adm.deinit();
adm.attachAuth(&auth_mgr, &perms);
app.mountAdmin("/_lyn/admin", lyn.admin.AdminPanel.handleHttp, &adm);
```

Security guarantees:
- **Fail-closed in production**: returns HTTP `403` when `production = true` and none of `guard`, `ability`, `admin_password`, or `admin_password_hash` are configured.
- **Rate-limited login**: `POST /_lyn/admin/login` (10 attempts / 60 s per IP) issues `HttpOnly; SameSite=Strict` cookies; `POST /_lyn/admin/api/dev-login` works only on localhost in development.
- **Hardened headers**: strips CORS headers, enforces `X-Frame-Options: DENY`, `Content-Security-Policy: frame-ancestors 'none'`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, and `Cache-Control: no-store`.
- **CSRF defense**: every `/_lyn/admin/api/*` endpoint requires `X-Lyn-Admin: 1` and same-origin verification.

## 4. Granular RBAC & Permission Objects (`src/auth/permissions.zig`)

Declare Permission Objects anywhere:
1. JSX HTML element: `<button permission="tasks.delete">Delete</button>`
2. JSX Component tag: `<BillingPanel permission="billing.view" />`
3. Directive: `//lyn:permission tasks.import label="Bulk Import Tasks" group="Tasks"`
4. Code check: `isAllowed("tasks.create")` / `is_allowed("tasks.create")`
5. Programmatic registry: `perms.define("reports.export", "Export Reports", "Reports", "...")`

RBAC persistence & matching:
- Persists to 7 standard SQL tables (`lyn_permission_objects`, `lyn_roles`, `lyn_role_permissions`, `lyn_user_groups`, `lyn_user_group_members`, `lyn_group_roles`, `lyn_user_roles`) via `perms.attachDb(&conn)` or runs automatically in-memory.
- Supports wildcards (`*`, `tasks.*`, `tasks:*`) and OR lists (`tasks.edit|tasks.manage`).
- Enforced identically during SSR (`Node.renderWithPermissions`) and browser hydration (`<meta name="lyn-permissions">` + `__pe.zig.isAllowed`) without ever leaking `permission=` into HTML DOM.
- Manage Roles, User Groups, Members, and inspect effective permissions live via `/_lyn/admin#rbac` (`GET /_lyn/admin/api/rbac`, `POST /_lyn/admin/api/rbac/roles`, `POST /_lyn/admin/api/rbac/groups`, `GET /_lyn/admin/api/rbac/inspect?user=u1`).
