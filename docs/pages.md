# Pages, Layouts & SPA Navigation

## What You'll Learn

In this guide you will learn how Lyn-Zig maps `.lynz` files to URLs, wraps pages inside shared layouts, builds complete HTML5 documents with `lyn.Page`, and performs fast Single-Page Application (SPA) navigation after a server-rendered first visit — while still letting static pages ship **0 bytes of JavaScript** when you want pure HTML.

You will cover:

1. File-based routing rules under `ui/pages/` (`RouteTable.filePathToRoute`).
2. Explicit `//lyn:route` overrides, URL path parameters (`{slug}`) and query values as parameters of the page component.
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

`ProjectScan` (`src/compiler/project.zig`) automatically scans every `.lynz` file inside `ui/pages/` and converts its relative path into a `GET` route using `RouteTable.filePathToRoute` (`src/http/router.zig`). That route goes to the file's one `pub` component:

- A file with exactly one `pub` component and no `//lyn:route` gets the file's route.
- A file where some function has `//lyn:route` gets only the routes it declares: helper components next to the page don't take the URL.
- A file with several `pub` components and no `//lyn:route` is an error (`LYNZ010`), because which one is the page isn't clear. Give the page `//lyn:route`, make the helpers not `pub`, or move them to `ui/components/`.

| File Path Under `ui/pages/` | Generated URL Pattern | Special Behavior |
| --- | --- | --- |
| `ui/pages/index.lynz` | `/` | Home page (`index` segment is stripped). |
| `ui/pages/about.lynz` | `/about` | Lowercased path segment. |
| `ui/pages/products/index.lynz` | `/products` | Nested index page. |
| `ui/pages/products/[slug].lynz` | `/products/{slug}` | Bracketed `[param]` becomes `{param}`. |
| `ui/pages/layout.lynz` | Layout wrapper (no route) | Its `Layout` wraps every page via `<lyn-slot data-pe-slot="Layout">`. |
| `ui/pages/admin/layout.lynz` | Layout of a folder | Its `Layout` wraps the pages of `ui/pages/admin/` and below, inside the layout above. |
| `ui/pages/not_found.lynz` | Custom HTTP `404` page | Its `NotFound` is registered on `app.routes.setNotFound(...)`. |

Example folder tree from `examples/site/`:

```text
examples/site/
├── lyn.json
├── public/
│   └── site.css
└── ui/
    ├── api/
    │   └── shop.lynz            # Admin panels and the cart server function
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
pub fn ProductDetail(slug: []const u8) lyn.Node {
    var qty = lyn.state(1);

    return (
        <article class="card">
            <h1>Single-Origin Selection: {slug}</h1>
            <p>Quantity: {qty}</p>
            <button onClick={() => qty = @max(1, qty - 1)}>-</button>
            <button onClick={() => qty += 1}>+</button>
            <p><a href="/products">Back to Catalog</a></p>
        </article>
    );
}
```

### Parameters of a Page Component

A parameter of a page component gets the route parameter of its name, else the query value of its name, parsed as its type: `[]const u8`, an integer, a float, a `bool` (`true`/`false`/`1`/`0`) or an enum. A missing value, or one that doesn't parse, answers `400`; make the parameter optional (`?i64`) to get `null` instead. A `*lyn.Request` or `std.mem.Allocator` parameter gets the request or its allocator.

```zig
// ui/pages/search.lynz
const lyn = @import("lyn");

//lyn:route GET /search
pub fn Search(q: ?[]const u8, page: ?i64) lyn.Node {
    return (
        <main>
            <h1>Results for "{q orelse ""}"</h1>
            <p>Page {page orelse 1}</p>
        </main>
    );
}
```

`/search?q=tea&page=2` shows page 2 of the results for "tea". The values are rendered by the server; an island's browser code can read them too (they are sent with the island), but not change them.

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

When rendered, the page given as `children` is wrapped inside `<lyn-slot data-pe-slot="Layout">...</lyn-slot>` and `<meta name="lyn-layouts" content="Layout">` is emitted in `<head>`, enabling SPA slot swaps without re-rendering the header or footer. The layout may have state of its own, or a `lyn.context` it shares with the pages (a cart badge, see [Shared Context](context.md)).

### A layout for a folder

```zig
// ui/pages/admin/layout.lynz
const lyn = @import("lyn");

pub fn Layout(children: lyn.Node) lyn.Node {
    return (
        <section>
            <nav><a href="/admin">Overview</a> <a href="/admin/users">Users</a></nav>
            {children}
        </section>
    );
}
```

It wraps the pages of its folder, inside the app's layout. Navigation between two of those pages replaces only the innermost part.

### A custom 404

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

### The page's title and description

```zig
pub fn ProductPage(slug: []const u8) lyn.Node {
    lyn.title(slug);
    lyn.meta("description", "Single-origin tea, shipped fresh");
    return (<h1>{slug}</h1>);
}
```

A title made from state changes with it in the browser. A page's title wins over its layout's; with none, it is `APP_NAME`.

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
| `addIslandScript(js)` | `!void` | Sets `has_islands = true` and queues an inline island registration script, rendered as a `<script data-lyn-components>` of its own. Wrap hand-written code in `__lyn.guard("Name", () => { ... })`, as `lynz` does, so an error in it is reported with the component's name. |
| `useHelper(name)` | `!void` | Marks a `__pe.zig.*` helper for tree-shaken inline bundling. |
| `spa` | `bool = true` | Wraps `body_html` in `<lyn-slot data-pe-slot="">` and emits `/_lyn/nav.js` plus `lyn-navigation`, `lyn-version`, and `lyn-layouts` meta tags. |
| `hot` | `bool = false` | Emits `<meta name="lyn-hmr" content="/_lyn/hmr">` and loads `/_lyn/nav.js` and `/_lyn/hmr.js`. |
| `csp_nonce` | `?[]const u8 = null` | Attaches `nonce="..."` to every `<script>` tag emitted by `renderDocument`. |
| `permissions_json` | `?[]const u8 = null` | Emits `<meta name="lyn-permissions" content="...">` for browser `isAllowed()`. |
| `shared_contexts_json` | `?[]const u8 = null` | Injects `window.__lyn_context = ...;` inside the inline `<script data-lyn-components>` block. |
| `renderDocument(allocator, body_html)` | `![]u8` | Renders the complete `<!DOCTYPE html>` document. Emits **zero `<script>` tags** when `has_islands`, `spa`, and `hot` are all `false`. |

---

## Step 5: Programmatic & Shallow SPA Navigation

```zig
<button onClick={() => lyn.navigate("/products", .{ .replace = true })}>Products</button>
```

`lyn.navigate(path, options)` works in event handlers. The options are `replace`, `shallow`, `reload`, `title` and `external`; another site is refused unless you say `.external = true`.

In hand-written JavaScript it is `__lyn.navigate(url, options)`, from `/_lyn/nav.js`:

| Call | Behavior |
| --- | --- |
| `__lyn.navigate("/products/uji-matcha")` | Fetches HTML from the server and swaps the deepest matching `<lyn-slot>` in place, updating the URL and browser history. |
| `__lyn.navigate("?tab=backlog", { shallow: true, title: "Backlog" })` | Updates the address bar and Back/Forward history (emitting `lyn:popstate`) without making a network request. |
| `__lyn.navigate("/login", { reload: true })` | Forces a full browser navigation (best practice right after sign-in or sign-out so cookies and permissions reload cleanly). |

On standard HTML links, add `data-reload` (`<a href="/logout" data-reload>`) whenever you want to bypass SPA interception and perform a full document load.

What a navigation runs, in this order:

1. **Script files.** The new page may have `<script src>` files in its `<body>` that the current page doesn't (a runtime module, a script you added). Each is loaded once, in page order, with the page's CSP nonce, before the new page's components run.
2. **Component scripts.** The new page's `<script data-lyn-components>` scripts run one by one, as on a first load. One that throws is reported as a `lyn:error` event (`where: "navigating"`, `component` its name), and the scripts after it still run. The other islands work; the broken one stays as the server rendered it. See [When Browser Code Fails](components.md#when-browser-code-fails).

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

If `ui/pages/about.lynz` exists and another file also declares `//lyn:route GET /about`, `lynz check` fails with `LYNZ010: Duplicate route definition detected`. Keep one canonical owner per URL. The same code reports a page file with several `pub` components and no `//lyn:route`.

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
2. Add a dynamic route `ui/pages/notes/[id].lynz` with `pub fn Note(id: i64) lyn.Node`, verify with `./bin/lynz list` that it maps to `GET /notes/{id}`, and open `/notes/7` and `/notes/x` (a `400`).
3. Visit an unknown URL like `http://127.0.0.1:8080/missing` and confirm your custom `NotFound` page renders with HTTP status `404`.

## Next Steps

- [Shared Context & Access Policies](context.md) — persist state like a shopping cart or theme across pages and islands.
- [JSON & Multipart Endpoints](endpoints.md) — build REST APIs alongside your HTML pages.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — see how `<lyn-slot>` enables state-preserving HMR swaps.
