# Shared Context & Access Policies

## What You'll Learn

When your page has two or more interactive islands — for example, a **Navbar Cart Badge** in the header and a **Product Card** in the main body — `lyn.state()` is local to a single island. You need a safe way to share state across islands *without* accidentally leaking server-only secrets (like database credentials or internal API keys) into browser HTML.

In this guide you will learn:

1. How `lyn.context("key", default)` synchronizes reactive values across multiple islands on the same page.
2. How `lyn.context.ContextRegistry` (`src/core/context.zig`) manages server-side request context.
3. All four access policies (`server_only`, `allow`, `guard`, `strict`) and `strict_mode`.
4. How `exportClientJson` feeds `window.__lyn_context` safely via `lyn.Page`.

### Plain-English Mental Model

Think of **Context** as a labeled locker room for a single HTTP request:

- Some lockers hold **private server data** (like `db_secret` or `internal_tenant_key`) that must never leave the Zig server.
- Other lockers hold **shared UI data** (like `theme` or `cart_count`) that multiple islands on the page want to read and update together.
- Every locker has an **Access Policy**. By default, a defined context key is `server_only` — meaning it stays strictly on the Zig server unless you explicitly open it with `.allow` or a `.guard` callback.

---

## Step 1: Sharing Reactive State Across Islands in `.lynz`

Any two components that call `lyn.context("cartCount", 0)` with the same key automatically stay in sync in the browser. When the product button increments `cartCount`, the header badge updates immediately:

```zig
// ui/components/CartBadge.lynz
const lyn = @import("lyn");

pub fn CartBadge() lyn.Node {
    var cartCount = lyn.context("cartCount", 0);
    return (
        <span class="cart-pill">Cart ({cartCount})</span>
    );
}
```

```zig
// ui/pages/product.lynz
const lyn = @import("lyn");

//lyn:route GET /product
pub fn ProductPage() lyn.Node {
    var cartCount = lyn.context("cartCount", 0);
    var qty = lyn.state(1);

    return (
        <main class="card">
            <h1>Tokoname Kyusu Teapot</h1>
            <p>Quantity: {qty}</p>
            <button onClick={() => qty += 1}>+</button>
            <button onClick={() => cartCount += qty}>Add to Shared Cart</button>
            <p>Items in shared cart: <strong>{cartCount}</strong></p>
        </main>
    );
}
```

When the compiler sees `lyn.context(...)` in a `.lynz` file:

- The component becomes an island, and `runtime/dist/context.js` is bundled automatically for the pages that render it.
- The server renders the initial value; in the browser, every island with the same key shares one value from then on.
- The key is a string literal, and the initial value any Zig value that can be JSON.
- Like `lyn.state()`, `lyn.context()` **must** be declared at the top level of the component function (nesting it inside `if`/`for` triggers diagnostic `LYNZ003`).

The layout (`ui/pages/layout.lynz`) can share a context with the pages too, for a cart badge in the header:

```zig
// ui/pages/layout.lynz
const lyn = @import("lyn");

pub fn Layout(children: lyn.Node) lyn.Node {
    var cartCount = lyn.context("cartCount", 0);
    return (
        <div class="shell">
            <header><span class="cart-pill">Cart ({cartCount})</span></header>
            <main>{children}</main>
        </div>
    );
}
```

With this layout, the `Add to Shared Cart` button of `ProductPage` above updates the header too. A context lives as long as the page in the browser: SPA navigation keeps it, and the first island that names it sets it. A full page load starts again from the server's value (keep it on the server, through a server function, to make it last).

---

## Step 2: A Context That Starts with a Value from the Server

```zig
// app/setup.zig
pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    try s.app.contexts.provide("theme", .allow, theme);
    try s.app.contexts.provide("plan", .server_only, plan);
}

fn theme(_: std.mem.Allocator, req: *lyn.Request) []const u8 {
    return if (std.mem.eql(u8, req.cookie("theme") orelse "", "dark")) "dark" else "light";
}

fn plan(_: std.mem.Allocator, req: *lyn.Request) []const u8 {
    return if (req.user_id == null) "free" else "pro";
}
```

`.allow` lets the value go to the browser: `lyn.context("theme", "light")` then starts with it on every page. `.server_only` keeps it on the server, where `lyn.serverContext(T, name)` reads it.

```zig
// ui/pages/theme.lynz
const lyn = @import("lyn");

pub fn myPlan() ![]const u8 {
    return (try lyn.serverContext([]const u8, "plan")) orelse "free";
}

pub fn ThemePage() lyn.Node {
    var theme = lyn.context("theme", "light");
    var plan = lyn.call(myPlan, .{}, .{});
    return (
        <main class={theme}>
            <button onClick={() => theme = "dark"}>Dark</button>
            <p>Your plan: {plan.data}</p>
        </main>
    );
}
```

The function runs for each request that reads the context. A component that asks for a context whose policy keeps it on the server gets its own first value, and the log says why.

---

## Step 3: The Library: `ContextRegistry` & Access Policies in Your Own Binary

Every `lyn.App` includes `app.contexts` (`lyn.context.ContextRegistry` from `src/core/context.zig`). You can also create a per-request `ContextRegistry` in a handler.

Here is a complete, runnable example demonstrating all four policies:

```zig
const std = @import("std");
const lyn = @import("lyn");

fn allowNonEmptyCart(_: ?*anyopaque, _: []const u8, val_json: []const u8) bool {
    return !std.mem.eql(u8, val_json, "null") and val_json.len > 2;
}

pub fn renderShopPage(req: *lyn.Request) !lyn.Response {
    var ctx = lyn.context.ContextRegistry.init(req.allocator);
    defer ctx.deinit();

    // Enable strict_mode in production so ad-hoc undefined keys are NEVER exported
    ctx.strict_mode = true;

    // 1. server_only (default): readable in Zig, NEVER exported to browser
    try ctx.define(.{
        .name = "stripe_secret",
        .policy = .server_only,
        .default_json = "\"sk_live_never_ship_this\"",
    });

    // 2. allow: safe public UI state exported to window.__lyn_context
    try ctx.define(.{
        .name = "theme",
        .policy = .allow,
        .default_json = "\"dark\"",
    });

    // 3. guard: exported ONLY when guard_fn returns true
    try ctx.define(.{
        .name = "cart",
        .policy = .guard,
        .default_json = "[]",
        .guard_fn = allowNonEmptyCart,
    });
    try ctx.set("cart", "[{\"sku\":\"uji-matcha\",\"qty\":2}]");

    // 4. strict: explicitly blocked from client export (same client protection as server_only)
    try ctx.define(.{
        .name = "audit_trace_id",
        .policy = .strict,
        .default_json = "\"trace-991\"",
    });

    // Export ONLY permitted keys to the page
    const client_json = try ctx.exportClientJson(req.allocator);
    defer req.allocator.free(client_json);
    // client_json contains ONLY "theme" and "cart" — never "stripe_secret" or "audit_trace_id"!

    var pg = lyn.Page.init(req.allocator);
    defer pg.deinit();
    pg.setTitle("Shop");
    pg.features.context = true;
    pg.has_islands = true;
    pg.shared_contexts_json = client_json;

    const html = try pg.renderDocument(req.allocator, "<main><h1>Shop</h1></main>");
    return lyn.Response.htmlOwned(req.allocator, 200, html);
}
```

When `pg.renderDocument` runs with `pg.shared_contexts_json` set, it writes:

```html
<script data-lyn-components>
window.__lyn_context={"theme":"dark","cart":[{"sku":"uji-matcha","qty":2}]};
...
</script>
```

---

## Complete Policy & API Reference

### Access Policies (`lyn.context.Policy`)

| Policy | Exported to `window.__lyn_context`? | Intended Use |
| --- | --- | --- |
| `.server_only` (default) | Never (`false`) | Database connections metadata, secrets, internal flags, tenant billing IDs. |
| `.allow` | Always (`true`) | Public UI preferences like `theme`, `locale`, `cartCount`, `sidebarOpen`. |
| `.guard` | Only when `guard_fn(guard_ctx, name, value_json)` returns `true` (defaults to `false` if `guard_fn == null`) | Conditional exports (e.g., export `cart` only if non-empty, or export `userProfile` only when signed in). |
| `.strict` | Never (`false`) | Explicitly locked-down sensitive keys that cannot be exposed to the browser. |

### `ContextRegistry` Methods (`src/core/context.zig`)

| Method / Field | Signature | Purpose |
| --- | --- | --- |
| `init(allocator)` / `deinit()` | constructor / cleanup | Creates and frees all owned keys and JSON value strings. |
| `strict_mode` | `bool = false` | When `false`, ad-hoc `set()` keys without a `define()` are exported; when `true`, undefined keys are **blocked** from client export. |
| `provide(name, policy, f)` | `!void` | The value of `name` on every request, from `f(allocator, req)`. |
| `define(def)` | `!void` | Registers a `ContextDef` (`name`, `policy`, `default_json`, `guard_fn`, `guard_ctx`). |
| `set(name, value_json)` | `!void` | Stores a valid JSON string value for `name` (replaces previous value cleanly without leaking). |
| `get(name)` | `?[]const u8` | Returns the stored JSON value, falling back to `def.default_json`, or `null`. |
| `canExposeToClient(name)` | `bool` | Evaluates the key's policy and `strict_mode`. |
| `exportClientJson(allocator)` | `![]u8` | Builds a JSON object string containing only client-permitted keys. Caller must `defer allocator.free(...)`. |

---

## Where Does Each Line Run?

| Operation | Runs On | Purpose |
| --- | --- | --- |
| `ctx.define(...)`, `ctx.set(...)`, `ctx.get(...)` | Native Zig Server | Holds per-request or app-wide values safely in Zig memory. |
| `ctx.canExposeToClient(...)` & `exportClientJson(...)` | Native Zig Server | Filters out `.server_only`, `.strict`, and failing `.guard` entries before HTML generation. |
| `var x = lyn.context("key", init)` | SSR + Browser (`context.js`) | The server renders `init`; in the browser, one value per key is shared by every island on the page. |

### What Reaches the Browser (Security)

- Set `ctx.strict_mode = true` in production apps so that an accidental `ctx.set("temp_secret", ...)` without a `define()` call can **never** leak into `window.__lyn_context`.
- Values passed to `ctx.set(name, value_json)` are embedded as JSON values inside `window.__lyn_context = {...};`. Always pass properly serialized JSON strings (using `std.json.Stringify` for user-provided strings) rather than concatenating raw untrusted text.
- As a safety net, `exportClientJson` JSON-escapes every context name and exports a value that isn't valid JSON as `null`; `lyn.Page` replaces a whole context blob that isn't valid JSON with `{}`, and escapes `<`, `>`, `&` (and U+2028/U+2029) inside the `<script>`, so a value like `"</script><script>alert(1)"` can't end the script tag.

---

## Common Mistakes & Troubleshooting

### 1. Passing a raw string instead of a JSON-quoted string to `ctx.set`

```zig
// WRONG: not valid JSON, so it is exported as {"theme":null}
try ctx.set("theme", "dark");

// CORRECT: valid JSON string literal
try ctx.set("theme", "\"dark\"");
```

### 2. Nesting `lyn.context(...)` inside an `if` block (`LYNZ003`)

Just like `lyn.state()`, `lyn.context()` must appear at the top level of your `.lynz` component function body.

### 3. Forgetting `ctx.strict_mode = true`

With default `strict_mode = false`, any ad-hoc `ctx.set("key", ...)` that has no matching `ctx.define(...)` is exported to `window.__lyn_context`. Enable `ctx.strict_mode = true` whenever you store sensitive data alongside UI context.

### 4. Forgetting `defer allocator.free(client_json)`

`exportClientJson` allocates a fresh `[]u8` slice. Always `defer req.allocator.free(client_json);` after `pg.renderDocument(...)` finishes using it.

---

## Try It Yourself

1. Write a Zig unit test that defines three keys in a `ContextRegistry`: `"api_key"` (`.server_only`), `"currency"` (`.allow`, `"\"USD\""`), and `"discount"` (`.guard`).
2. Turn on `ctx.strict_mode = true`, call `ctx.set("unregistered_secret", "\"abc\"")`, and assert with `std.testing.expect` that `exportClientJson` contains `"currency"` but does **not** contain `"api_key"` or `"unregistered_secret"`.
3. Run `zig build test` to verify both behavior and zero memory leaks.

## Next Steps

- [Components, State & Server Functions](components.md) — review all five reactive primitives.
- [Pages, Layouts & SPA Navigation](pages.md) — see how `lyn.Page` embeds `shared_contexts_json`.
- [Config, Validation, Auth, OAuth 2.0 & Middleware](auth-and-middleware.md) — manage environment secrets cleanly with `.env`.
