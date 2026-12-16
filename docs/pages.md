# Pages, Layouts & SPA Navigation

## What You'll Learn

In this guide you will learn how Lyn-Zig maps `.lynz` files to URLs, wraps pages inside shared layouts, builds complete HTML5 documents with `lyn.Page`, and performs fast Single-Page Application (SPA) navigation after a server-rendered first visit — while still letting static pages ship **0 bytes of JavaScript** when you want pure HTML.

You will cover:

1. File-based routing rules under `ui/pages/` (`RouteTable.filePathToRoute`).
2. Explicit `//lyn:route` overrides and URL path parameters (`{slug}`).
3. Shared layouts (`ui/pages/layout.lynz` with `<lyn-slot>`) and custom 404 pages (`ui/pages/not_found.lynz`).
4. The reactive `lyn.Page` API (`src/core/page.zig`) for titles, `<meta>` tags, CSP nonces, redirects, and status codes.
5. Full SPA navigation, shallow History API updates (`lyn:popstate`), and full reloads.

### Mental Model: SSR First, SPA Second

When a visitor types `https://yourapp.com/products/uji-matcha` into their browser:

1. **First visit (SSR)**: Your native Zig server renders the full HTML5 document, including `ui/pages/layout.lynz` wrapping `ui/pages/products/[slug].lynz`. Search engines, curl, and browsers get finished HTML immediately.
2. **Subsequent clicks (SPA)**: When `navigation` is `"spa"` in `lyn.json` (and `pg.spa = true`), `/_lyn/nav.js` intercepts internal `<a href="...">` clicks, fetches the next page in the background, and swaps only the `<lyn-slot>` markup in place — keeping your header, styles, and scroll smoothness intact without a white flash.
3. **Opt-out per link or globally**: Add `data-reload` to any link (like `<a href="/_lyn/studio" data-reload>`) or set `"navigation": "ssr"` in `lyn.json` to use standard full-page browser loads.

---

## Step 1: File-Based Routing (`ui/pages/`)

`ProjectScan` (`src/compiler/project.zig`) automatically scans every `.lynz` file inside `ui/pages/` and converts its relative path into a `GET` route using `RouteTable.filePathToRoute` (`src/http/router.zig`):

| File Path Under `ui/pages/` | Generated URL Pattern | Special Behavior |
| --- | --- | --- |
| `ui/pages/index.lynz` | `/` | Home page (`index` segment is stripped). |
| `ui/pages/about.lynz` | `/about` | Lowercased path segment. |
| `ui/pages/products/index.lynz` | `/products` | Nested index page. |
| `ui/pages/products/[slug].lynz` | `/products/{slug}` | Bracketed `[param]` becomes `{param}`. |
| `ui/pages/layout.lynz` | Layout wrapper (no route) | Wraps pages via `<lyn-slot data-pe-slot="Layout">`. |
| `ui/pages/not_found.lynz` | Custom HTTP `404` page | Registered on `app.routes.setNotFound(...)`. |

Example folder tree from `examples/site/`:

```text
examples/site/
├── lyn.json
├── public/
│   └── site.css
└── ui/
    ├── api/
    │   └── admin.lynz
    └── pages/
        ├── layout.lynz          # Shared navbar + footer wrapping every page
        ├── index.lynz           # GET /
        ├── products.lynz        # GET /products
        ├── product_detail.lynz  # //lyn:route GET /products/{slug}
        ├── about.lynz           # GET /about (0 bytes component JS)
        └── not_found.lynz       # Custom 404 page
```

---

## Step 2: Explicit `//lyn:route` & Dynamic Parameters

Attach `//lyn:route` (or `/// @route`) to any component function to declare an explicit URL pattern — useful when you want a custom slug, nested path, or readable filename like `product_detail.lynz`:

```zig
// ui/pages/product_detail.lynz
const lyn = @import("lyn");

//lyn:route GET /products/{slug}
pub fn ProductDetail() lyn.Node {
    var qty = lyn.state(1);

    return (
        <article class="card">
            <h1>Single-Origin Selection</h1>
            <p>Quantity: {qty}</p>
            <button onClick={() => qty = @max(1, qty - 1)}>-</button>
            <button onClick={() => qty += 1}>+</button>
            <p><a href="/products">Back to Catalog</a></p>
        </article>
    );
}
```

### Route Matching Precedence (`src/http/router.zig`)

`RouteTable.match` always runs in two passes:

1. **Pass 1 — Static exact routes**: `/products/featured` matches before `/products/{slug}`.
2. **Pass 2 — Parameterized and wildcard routes**: `/products/{slug}` (or `/products/[slug]`, or `*`) extracts matched segments into `req.params`.

In a Zig route handler, read matched parameters with `req.param("slug")` (returns `?[]const u8`):

```zig
fn showProduct(_: ?*anyopaque, req: *lyn.Request) !lyn.Response {
    const slug = req.param("slug") orelse "unknown";
    return lyn.Response.text(req.allocator, 200, slug);
}
```

Trailing slashes are normalized automatically (`/products/matcha/` matches `/products/{slug}` with `slug = "matcha"`).

---

## Step 3: Layouts (`layout.lynz`) and Custom 404 (`not_found.lynz`)

Create `ui/pages/layout.lynz` with a `pub fn Layout` component that renders `{children}` where the active page belongs:

```zig
// ui/pages/layout.lynz
const lyn = @import("lyn");

pub fn Layout(children: lyn.Node) lyn.Node {
    return (
        <div class="app-shell">
            <header class="topbar">
                <a href="/" class="brand"><strong>Kumo Tea &amp; Craft</strong></a>
                <nav>
                    <a href="/">Home</a>
                    <a href="/products">Catalog</a>
                    <a href="/about">About</a>
                    <a href="/_lyn/studio" data-reload>Studio</a>
                    <a href="/_lyn/admin" data-reload>Admin</a>
                </nav>
            </header>
            <main class="content">
                {children}
            </main>
            <footer class="footer">
                <p>Built with Lyn-Zig — zero Node.js required.</p>
            </footer>
        </div>
    );
}
```

When rendered, `{children}` is wrapped inside `<lyn-slot data-pe-slot="Layout">...</lyn-slot>` and `<meta name="lyn-layouts" content="Layout">` is emitted in `<head>`, enabling SPA slot swaps without re-rendering the header or footer.

Create `ui/pages/not_found.lynz` to serve a friendly, branded HTTP `404` page:

```zig
// ui/pages/not_found.lynz
const lyn = @import("lyn");

pub fn NotFound() lyn.Node {
    return (
        <section class="card">
            <h1>404 — Page Not Found</h1>
            <p>The page you requested does not exist.</p>
            <p><a href="/">Return Home</a></p>
        </section>
    );
}
```

---

## Step 4: The `lyn.Page` Document API (`src/core/page.zig`)

When building custom Zig page handlers (for example in standalone binaries or custom `app.routes.addPage` handlers), use `lyn.Page` to assemble the full HTML5 document:

```zig
const std = @import("std");
const lyn = @import("lyn");

fn productPage(ctx: ?*anyopaque, req: *lyn.Request) !lyn.Response {
    const perms: *const lyn.permissions.Permissions = @ptrCast(@alignCast(ctx.?));

    var pg = lyn.Page.init(req.allocator);
    defer pg.deinit();

    pg.setTitle("Uji Ceremonial Matcha — Kumo Tea");
    pg.lang = "en";
    pg.spa = true;
    pg.layout_name = "Layout";
    pg.csp_nonce = "random-per-request-nonce";
    try pg.addMeta("description", "Direct-trade first-flush matcha shipped fresh.");
    try pg.addHead("<link rel=\"stylesheet\" href=\"/site.css\">");

    const eff_json = try perms.effectivePermissionsJson(req.allocator, req.user_id);
    defer req.allocator.free(eff_json);
    pg.permissions_json = eff_json;

    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("h1", &.{}, &.{lyn.node.text("Uji Ceremonial Matcha")}),
        lyn.node.el("p", &.{}, &.{lyn.node.text("Harvested in Uji, Kyoto.")}),
    });
    const body = try lyn.node.render(req.allocator, tree);
    defer req.allocator.free(body);

    const html = try pg.renderDocument(req.allocator, body);
    return lyn.Response.htmlOwned(req.allocator, pg.status, html);
}
```

### `lyn.Page` Field & Method Reference

| Member | Default / Signature | Purpose |
| --- | --- | --- |
| `Page.init(allocator)` / `deinit()` | constructor / cleanup | Initializes and frees internal metadata, head snippets, helper lists, and island scripts. |
| `setTitle(t)` | `void` | Sets HTML-escaped `<title>...</title>`. |
| `addMeta(name, content)` | `!void` | Appends `<meta name="..." content="...">` (both escaped). |
| `addHead(raw_head)` | `!void` | Appends trusted raw `<head>` HTML such as `<link rel="stylesheet" href="/app.css">`. |
| `redirect(url, code)` | `void` | Records `redirect_url` and `redirect_status` (defaults `0` to `302`). When you turn it into a response, `Response.redirect` accepts only local paths (`/login`); use `Response.redirectExternal` for a deliberate off-site target. |
| `markNotFound()` | `void` | Sets `not_found = true` and `status = 404`. |
| `addIslandScript(js)` | `!void` | Sets `has_islands = true` and queues an inline island registration script. |
| `useHelper(name)` | `!void` | Marks a `__pe.zig.*` helper for tree-shaken inline bundling. |
| `spa` | `bool = true` | Wraps `body_html` in `<lyn-slot data-pe-slot="">` and emits `/_lyn/nav.js` plus `lyn-navigation`, `lyn-version`, and `lyn-layouts` meta tags. |
| `hot` | `bool = false` | Emits `<meta name="lyn-hmr" content="/_lyn/hmr">` and loads `/_lyn/nav.js` and `/_lyn/hmr.js`. |
| `csp_nonce` | `?[]const u8 = null` | Attaches `nonce="..."` to every `<script>` tag emitted by `renderDocument`. |
| `permissions_json` | `?[]const u8 = null` | Emits `<meta name="lyn-permissions" content="...">` for browser `isAllowed()`. |
| `shared_contexts_json` | `?[]const u8 = null` | Injects `window.__lyn_context = ...;` inside the inline `<script data-lyn-components>` block. |
| `renderDocument(allocator, body_html)` | `![]u8` | Renders the complete `<!DOCTYPE html>` document. Emits **zero `<script>` tags** when `has_islands`, `spa`, and `hot` are all `false`. |

---

## Step 5: Programmatic & Shallow SPA Navigation

When `spa` navigation is enabled, `/_lyn/nav.js` exposes `__lyn.navigate(url, options)` for browser event handlers:

| Call | Behavior |
| --- | --- |
| `__lyn.navigate("/products/uji-matcha")` | Fetches HTML from the server and swaps the deepest matching `<lyn-slot>` in place, updating the URL and browser history. |
| `__lyn.navigate("?tab=backlog", { shallow: true, title: "Backlog" })` | Updates the address bar and Back/Forward history (emitting `lyn:popstate`) without making a network request. |
| `__lyn.navigate("/login", { reload: true })` | Forces a full browser navigation (best practice right after sign-in or sign-out so cookies and permissions reload cleanly). |

On standard HTML links, add `data-reload` (`<a href="/logout" data-reload>`) whenever you want to bypass SPA interception and perform a full document load.

---

## Where Does Each Line Run?

| Feature | Native Zig Server | Browser JS (`nav.js`) |
| --- | --- | --- |
| `RouteTable.match` & `filePathToRoute` | Runs on every HTTP request | Never runs in browser |
| `Layout` & `Page.renderDocument` | Renders full HTML5 document with `<lyn-slot>` markers | Reads `<meta name="lyn-layouts">` and swaps matching `<lyn-slot>` |
| Static page (`spa = false`, `hot = false`, no islands) | Renders pure HTML5 | **0 bytes of JavaScript loaded** |
| `__lyn.navigate(..., { shallow: true })` | No server round-trip | Updates `history.pushState` and dispatches `lyn:popstate` |

### What Reaches the Browser (Security)

- `Page.renderDocument` HTML-escapes `lang`, `title`, `rpc_url`, `version`, `layout_name`, `permissions_json`, `csp_nonce`, and all `addMeta` values.
- `addHead(...)` accepts raw HTML so you can inject `<link>` tags — never pass untrusted user input into `addHead`.
- Setting `pg.csp_nonce` automatically propagates the per-request cryptographic nonce onto `/_lyn/lyn.js`, `/_lyn/nav.js`, `/_lyn/hmr.js`, and the inline `<script data-lyn-components>` block so you can enforce strict `Content-Security-Policy: script-src 'nonce-...'` headers.

---

## Common Mistakes & Troubleshooting

### 1. Duplicate route error (`LYNZ010`)

If `ui/pages/about.lynz` exists and another file also declares `//lyn:route GET /about`, `lynz check` fails with `LYNZ010: Duplicate route definition detected`. Keep one canonical owner per URL.

### 2. Clicking Studio or Admin links inside an SPA layout

Links to `/_lyn/studio` and `/_lyn/admin` serve standalone HTML applications rather than `<lyn-slot>` fragments. Always add `data-reload` to those links:

```zig
<a href="/_lyn/studio" data-reload>Lyn Studio</a>
<a href="/_lyn/admin" data-reload>Lyn Admin</a>
```

### 3. Forgetting `defer pg.deinit();` or freeing `renderDocument` output

`renderDocument` allocates and returns a `[]u8`. Either pass ownership to `lyn.Response.htmlOwned(req.allocator, 200, html)` (which frees it when `res.deinit()` runs) or free it manually with `defer allocator.free(html);`. Do **not** free `html` manually if you already passed it to `htmlOwned` — that would cause a double free.

### 4. Expecting zero `<script>` tags while `spa = true` or `hot = true`

Static components emit **0 bytes of island registration JS**, while `spa = true` still loads the tiny shared `/_lyn/lyn.js` + `/_lyn/nav.js` shell for client-side link transitions (and `hot = true` loads `/_lyn/hmr.js` in dev). Set `pg.spa = false; pg.hot = false;` for strictly scriptless static HTML documents.

---

## Try It Yourself

1. Add `ui/pages/layout.lynz` and `ui/pages/not_found.lynz` to your starter project.
2. Add a dynamic route `ui/pages/notes/[id].lynz` and verify with `./bin/lynz list` that it maps to `GET /notes/{id}`.
3. Visit an unknown URL like `http://127.0.0.1:8080/missing` and confirm your custom `NotFound` page renders with HTTP status `404`.

## Next Steps

- [Shared Context & Access Policies](context.md) — persist state like a shopping cart or theme across pages and islands.
- [JSON & Multipart Endpoints](endpoints.md) — build REST APIs alongside your HTML pages.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — see how `<lyn-slot>` enables state-preserving HMR swaps.
