# Testing & Headless Browser E2E (`src/testing/tester.zig`)

## 1. Feature Testing with `AppTester` & `TestResponse`

Test pages, JSON endpoints, RPCs, auth guards, rate limits, live channels, and admin routes directly in memory with zero TCP overhead and Zig's leak-detecting `std.testing.allocator`:

```zig
const std = @import("std");
const lyn = @import("lyn");

test "authenticated user can invoke RPC and view page" {
    const allocator = std.testing.allocator;
    var app = lyn.App.init(allocator);
    defer app.deinit();
    // mount routes, rpc, live, admin...

    var t = lyn.testing.AppTester.init(allocator, &app);
    defer t.deinit();

    var page_res = try t.actingAs("user-1", "admin").get("/");
    defer page_res.deinit();
    _ = try (try (try page_res.assertOk()).assertSee("MatchaCraft")).assertDontSee("Traceback");

    var rpc_res = try t.rpc("addToCart", "[\"uji-matcha\", 2]");
    defer rpc_res.deinit();
    _ = try rpc_res.assertRpcOk();
}
```

## 2. Faking Side Effects

- **Mail**: `var mailer = lyn.mail.Mailer.fake(allocator);` -> `mailer.assertSent("to@example.com", "Subject")`
- **Events**: `bus.fake();` -> `bus.assertDispatched("order.created")`
- **Storage**: `lyn.storage.MemoryDisk.init(allocator)`
- **Database**: `lyn.db.Connection.openSqlite(allocator, ":memory:", false)`
- **Permissions**: `try perms.setGrantOverride(&.{"tasks.view"});`

## 3. Headless Browser E2E (`BrowserSession`)

`lyn.testing.BrowserSession` generates Chrome DevTools Protocol (`Page.navigate`, `Runtime.evaluate`) commands and tracks console errors (`bs.assertNoConsoleErrors()`) for headless Chromium E2E testing of clicks, typing, HTML5 drag-and-drop, and SPA Back/Forward history.
