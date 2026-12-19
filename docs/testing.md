# Testing & Headless Browser E2E

## What You'll Learn

One of Zig's greatest superpowers for students and production teams is `std.testing.allocator`: every time you run `zig build test`, Zig tracks every single heap allocation and **fails the test automatically if even 1 byte leaks**.

Lyn-Zig builds directly on `zig build test` with two testing tools in `src/testing/tester.zig`:

1. **`AppTester` & `TestResponse`** — fast, in-process HTTP, JSON, RPC, LiveHub, RBAC, Admin, and Studio feature tests with fluent assertions (no sockets or ports needed!).
2. **`BrowserSession`** — headless Chrome DevTools Protocol (CDP) helpers for full end-to-end DOM testing and zero-console-error checks.
3. **Built-in test fakes** — `:memory:` SQLite, `Mailer.fake`, `EventBus.fake`, and `MemoryDisk` so your test suite runs in milliseconds with zero external services.

### Plain-English Mental Model: Fast In-Process Tests + Real Browser E2E

- **Layer 1 (Static `.lynz` check)**: `./bin/lynz check` catches JSX syntax errors (`LYNZ001`), `html=` with children (`LYNZ002`), nested state (`LYNZ003`), empty permissions (`LYNZ004`), duplicate routes (`LYNZ010`), guards that would not run (`LYNZ011`), browser code the compiler can't translate (`LYNZ012`) and unsupported combinations (`LYNZ013`). `lynz build` (or `lynz serve`) then has Zig compile the app, which catches type errors in your Zig.
- **Layer 2 (Unit & Feature tests via `AppTester`)**: Sends real `lyn.Request` objects straight through `app.handle(&req)` — exercising your middleware pipeline, CSRF guards, rate limiters, SQLite queries, RBAC permissions, RPCs, LiveHub, and Admin Console in microseconds.
- **Layer 3 (Headless Chrome E2E via `BrowserSession`)**: Navigates a real browser over Chrome DevTools Protocol (CDP) to verify client-side hydration, clicks, and zero JavaScript console errors.

---

## Testing a `lynz` Project

`lynz test` runs the static checks and then every `tests/*.zig`:

```zig
// tests/app_test.zig
const std = @import("std");
const lyn = @import("lyn");

test "only signed-in users export, and the job runs" {
    var t = try lyn.testing.start(&@import("app").spec, .{});
    defer t.deinit();

    var denied = try t.http.rpc("startExport", "[]");
    defer denied.deinit();
    _ = try denied.assertRpcError(401);

    var started = try t.http.actingAs("1", "").rpc("startExport", "[]");
    defer started.deinit();
    _ = try started.assertRpcOk();
    try std.testing.expectEqual(@as(usize, 1), try t.runJobs(&.{"default"}));
}
```

`lyn.testing.start` starts the whole app without a port: its pages, server functions and setup, and an empty database in memory with your migrations. It does not read `.env`; give settings as `.{ .env = "MAIL_FROM=me@x.test\n" }`.

| | |
| --- | --- |
| `t.http.get`, `postJson`, `postForm`, `rpc(name, args_json)` | Requests, as below in Step 2 |
| `t.http.upload("/api/upload", &.{}, &.{.{ .name = "a.txt", .data = "hello" }})` | A form with a file (its field is `file`, or your `.field`) |
| `t.http.actingAs("1", "")` | The next requests come from user 1 |
| `t.db()` | The database |
| `t.runJobs(&.{"default"})` | Runs the waiting jobs and returns how many |
| `t.host.mailer`, `t.host.perms` | The app's mailer and permissions |

---

## Step 1: Running Lyn-Zig's Own Test Suite

From the repository root:

```bash
# Run all Zig unit tests (src/) + full-stack E2E tests (tests/e2e_test.zig) with leak detection
zig build test
```

`build.zig` runs these on `zig build test`:
1. `src/root.zig` (all module tests via `std.testing.refAllDecls(@This())`).
2. `src/main.zig` (executable tests).
3. `tests/e2e_test.zig` (full-stack SSR RBAC + RPC + SQLite + LiveHub + Admin + Studio + multi-threaded concurrency tests).
4. The apps of all 5 `examples/` projects, compiled the way `lynz` builds them (`zig build examples` runs only this).
5. `tests/lynz_test.zig`, `tests/runtime_test.zig` and `tests/parity_test.zig`: a test `.lynz` app's pages and browser code, the browser runtime on pages Zig rendered, and server/browser parity, run in Node (skipped without `node`).
6. `tests/fuzz_test.zig` (the parsers on random input).

---

## Step 2: Writing Full-Stack Feature Tests with `AppTester`

Here is a complete, leak-free integration test you can adapt directly for your own routes, RPCs, permissions, and database queries:

```zig
const std = @import("std");
const lyn = @import("lyn");

fn checkPerm(ctx: ?*anyopaque, key: []const u8) bool {
    const p: *const lyn.permissions.Permissions = @ptrCast(@alignCast(ctx.?));
    return p.allowed("user-ada", key);
}

fn boardPage(ctx: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const perms: *const lyn.permissions.Permissions = @ptrCast(@alignCast(ctx.?));
    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("h1", &.{}, &.{lyn.node.text("Sprint Board")}),
        lyn.node.el("button", &.{lyn.Attr.str("permission", "tasks.create")}, &.{lyn.node.text("New Task")}),
        lyn.node.el("button", &.{lyn.Attr.str("permission", "billing.refund")}, &.{lyn.node.text("Refund")}),
    });
    const html = try lyn.node.renderWithPermissions(req.allocator, tree, .{
        .ctx = @constCast(perms),
        .check_fn = checkPerm,
    });
    return lyn.Response.htmlOwned(req.allocator, 200, html);
}

fn createTaskRpc(
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    _: *lyn.Request,
    args: std.json.Value,
) anyerror!lyn.rpc.RpcResult {
    const conn: *lyn.db.Connection = @ptrCast(@alignCast(ctx.?));
    if (args != .array or args.array.items.len < 1 or args.array.items[0] != .string) {
        return .{ .err = .{ .status = 422, .message = "title is required" } };
    }
    const title = args.array.items[0].string;
    var qb = conn.table("tasks");
    defer qb.deinit();
    const id = try qb.insertGetId(&.{"title"}, &.{.{ .text = title }});
    // Encode with std.json so quotes, backslashes and control characters in the title stay valid JSON
    return .{ .ok_json = try std.json.Stringify.valueAlloc(allocator, .{ .id = id, .title = title }, .{}) };
}

test "board SSR permissions, SQLite RPC, LiveHub auto-watch, and validation error" {
    const allocator = std.testing.allocator;

    // 1. In-memory SQLite (fast, isolated, zero temp files)
    var conn = try lyn.db.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL)");

    // 2. RBAC permissions
    var perms = lyn.permissions.Permissions.init(allocator);
    defer perms.deinit();
    try perms.attachDb(&conn);
    try perms.define("tasks.create", "Create Tasks", "Tasks", "");
    try perms.createRole("dev", "Developer", "");
    try perms.setRolePermissions("dev", &.{"tasks.*"});
    try perms.assignRoleToUser("user-ada", "dev");

    // 3. LiveHub watching `tasks`
    var hub = lyn.live.LiveHub.init(allocator);
    defer hub.deinit();
    try hub.channel("tasks", null, null);
    try hub.watch("tasks");
    hub.bindDb(&conn);

    // 4. App + Routes + RPC + Live (default security headers are already on: app.security_headers)
    var app = lyn.App.init(allocator);
    defer app.deinit();
    try app.routes.addPage("/", "Board", boardPage, &perms);
    try app.rpc.register(.{ .name = "createTask", .handler = createTaskRpc, .ctx = &conn });
    app.mountLive(lyn.live.LiveHub.handleHttp, &hub);

    // 5. Fluent AppTester assertions
    var t = lyn.testing.AppTester.init(allocator, &app);
    defer t.deinit();

    // Verify SSR renders allowed button, hides forbidden button, never leaks permission=
    var page_res = try t.actingAs("user-ada", "dev").get("/");
    defer page_res.deinit();
    _ = try page_res.assertOk();
    _ = try page_res.assertSee("New Task");
    _ = try page_res.assertDontSee("Refund");
    _ = try page_res.assertDontSee("permission=");
    _ = try page_res.assertHeaderContains("X-Content-Type-Options", "nosniff");

    // Verify RPC inserts into SQLite and bumps LiveHub automatically
    var rpc_ok = try t.rpc("createTask", "[\"Write tests\"]");
    defer rpc_ok.deinit();
    _ = try rpc_ok.assertRpcOk();
    _ = try rpc_ok.assertSee("Write tests");

    // Verify invalid RPC payload returns structured HTTP 422 error
    var rpc_bad = try t.rpc("createTask", "[]");
    defer rpc_bad.deinit();
    _ = try rpc_bad.assertRpcError(422);

    // Verify LiveHub returns updated version
    var live_res = try t.live("tasks");
    defer live_res.deinit();
    _ = try live_res.assertOk();
    _ = try live_res.assertSee("\"tasks\":");
}
```

---

## Step 3: Using Test Fakes Across Subsystems

Every I/O subsystem in Lyn-Zig has an in-memory test double so tests stay fast, offline, and deterministic:

| Subsystem | Test Double | Assertion Helper |
| --- | --- | --- |
| Database (`lyn.db`) | `Connection.openSqlite(allocator, ":memory:", false)` | `conn.hasTable(...)`, `qb.count()` |
| Mail (`lyn.mail`) | `Mailer.fake(allocator)` | `mailer.assertSent("to@example.com", "Subject")` |
| Events (`lyn.events`) | `bus.fake()` | `bus.assertDispatched("order.created")` |
| Storage (`lyn.storage`) | `MemoryDisk.init(allocator)` | `mem_disk.get("key")` |
| Clock (`lyn.App`) | `app.now_sec_override = 1700000000` | Deterministic TTL, rate-limit, and token expiry tests |
| RBAC (`lyn.permissions`) | `perms.setGrantOverride(&.{"tasks.*"})` | Override the grants of every user, for checks made by the test's own thread. A request handler that calls it gets `error.GrantOverrideInRequest` |

---

## Step 4: Headless Chrome CDP E2E (`BrowserSession`)

When you want to test real DOM hydration, button clicks, drag-and-drop, and History API navigation in headless Chrome, launch Chrome with `--remote-debugging-port=9222` and use `lyn.testing.BrowserSession`:

```zig
const std = @import("std");
const lyn = @import("lyn");

test "BrowserSession builds CDP Page.navigate and Runtime.evaluate commands" {
    const allocator = std.testing.allocator;
    var bs = lyn.testing.BrowserSession.init(allocator, "http://127.0.0.1:8080");
    defer bs.deinit();

    const nav_cmd = try lyn.testing.BrowserSession.buildCdpNavigateCommand(
        allocator,
        1,
        "http://127.0.0.1:8080/",
    );
    defer allocator.free(nav_cmd);
    // {"id":1,"method":"Page.navigate","params":{"url":"http://127.0.0.1:8080/"}}

    const eval_cmd = try lyn.testing.BrowserSession.buildCdpEvalCommand(
        allocator,
        2,
        "document.querySelector('h1').textContent",
    );
    defer allocator.free(eval_cmd);

    try bs.assertNoConsoleErrors();
}
```

---

## Complete `AppTester` & `TestResponse` Reference (`src/testing/tester.zig`)

### `AppTester` Methods

| Method | Signature | Purpose |
| --- | --- | --- |
| `init(allocator, app)` / `deinit()` | constructor / cleanup | Creates tester bound to an in-process `*lyn.App`. |
| `actingAs(user_id, role)` | `*AppTester` | Sets `req.user_id` and `req.user_role` on subsequent requests. |
| `guest()` | `*AppTester` | Clears `acting_user_id` and `acting_user_role`. |
| `withHeader(name, value)` | `!*AppTester` | Adds a persistent default header to every subsequent request. |
| `request(method, target, body, extra_headers)` | `!TestResponse` | Low-level request builder supporting any method, body, and headers. |
| `get(target)` | `!TestResponse` | Dispatches `GET <target>`. |
| `postJson(target, json_body)` | `!TestResponse` | Dispatches `POST` with `Content-Type: application/json` and `Accept: application/json`. |
| `rpc(fn_name, args_json_array)` | `!TestResponse` | Dispatches `POST /_lyn/rpc` with `X-Lyn-Rpc: 1` and `{"fn":...,"args":...}`. |
| `live(channels)` | `!TestResponse` | Dispatches `GET /_lyn/live?channels=<channels>`. |

### `TestResponse` Assertions

| Method | Checks |
| --- | --- |
| `assertStatus(expected)` | `res.status == expected` |
| `assertOk()` | `res.status == 200` |
| `assertSee(needle)` | `res.body` contains `needle` |
| `assertDontSee(needle)` | `res.body` does **not** contain `needle` |
| `assertHeaderContains(name, needle)` | Response header `name` exists and contains `needle` |
| `assertRedirect(location)` | `res.status` is `3xx` and `Location` equals `location` |
| `assertRpcOk()` | `res.status == 200` and body contains `"result":` |
| `assertRpcError(status)` | `res.status == status` and body contains `"error":` |

---

## Common Mistakes & Troubleshooting

### 1. `error(gpa): memory leak detected` on `zig build test`

`std.testing.allocator` prints the exact stack trace of every unfreed allocation. The top two causes in tests are:

1. Forgetting `defer resp.deinit();` after `var resp = try t.get("/");`.
2. Forgetting `defer` on `App`, `AppTester`, `Connection`, `QueryBuilder`, `QueryResult`, `AdminPanel`, or `Permissions`.

### 2. Ignoring the returned `*const TestResponse` in Zig

Because `assertOk()`, `assertSee()`, etc. return `!*const TestResponse` for fluent chaining, Zig requires you to discard or chain the return value:

```zig
_ = try resp.assertOk();
_ = try resp.assertSee("Welcome");
```

### 3. Testing `/_lyn/admin/api/*` without `X-Lyn-Admin: 1`

When calling Admin API routes via `t.request(...)`, pass `.{ .name = "X-Lyn-Admin", .value = "1" }` (just as the embedded Admin UI does) or the CSRF guard will return HTTP `403`. For login tests, also set `adm.io = std.testing.io;` (logins fail with `error.AdminPanelIoRequired` without it) and `adm.now_sec_override = 1000;` if you want to control the session clock.

### 4. Tests that need secrets fail with `error.WeakSecret`

Keys for `AuthManager`, `Mesh`, `ServiceAuth` and `LocalDisk` must be at least 32 bytes, in tests too. Use a long literal or a random one:

```zig
const key = try lyn.auth.randomSecretHex(std.testing.io); // [64]u8
var mgr = try lyn.auth.AuthManager.init(allocator, &key);
defer mgr.deinit();
```

### 5. A protected RPC returns `403` in tests

`//lyn:auth <ability>` and `//lyn:permission` need a guard (`app.rpc.setGuard(...)`); without one they are always denied, even for `t.actingAs(...)`. Register the same guard your app uses.

### 6. Tests that need SQLite when building with `-Dsqlite=false`

Skip them instead of failing:

```zig
test "needs a database" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest;
    // ...
}
```

---

## Try It Yourself

1. Open `tests/e2e_test.zig` and read the multi-threaded test (`"multi-threaded concurrent requests with Profiler and RateLimiter do not race"`).
2. Add a new test case verifying that `POST /_lyn/rpc` without `X-Lyn-Rpc: 1` returns HTTP `403`.
3. Run `zig build test` and verify every test passes with zero memory leaks.

## Next Steps

- [CLI & Scaffolding (`lynz`)](cli.md) — integrate `lynz check --format=github` and `zig build test` in CI.
- [Lyn-Zig for Large Teams](teams.md) — set up automated GitHub Actions PR gates.
- [Contributing](contributing.md) — review the PR test checklist.
