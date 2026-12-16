# Pages, Layouts & SPA Navigation

## File-Based Routing (`ui/pages/`)

Components under `ui/pages/` map automatically to URLs via `RouteTable.filePathToRoute`:

| File Path | URL Pattern |
| --- | --- |
| `ui/pages/index.lynz` | `/` |
| `ui/pages/about.lynz` | `/about` |
| `ui/pages/products/index.lynz` | `/products` |
| `ui/pages/products/[slug].lynz` | `/products/{slug}` |
| `ui/pages/layout.lynz` | Nested layout wrapper (`<lyn-slot>`) |
| `ui/pages/not_found.lynz` | Custom 404 NotFound page |

## Explicit `//lyn:route` Overrides

Attach `//lyn:route` to any component for custom URLs:

```zig
//lyn:route GET /shop/items/{sku}
pub fn ShowItem() lyn.Node {
    return (<article><h1>Item Details</h1></article>);
}
```

Static routes always match before parameterized `{param}` routes. Matched parameters are available via `req.param("sku")`.

## Reactive `Page` API (`src/core/page.zig`)

Control document metadata, status codes, redirects, CSP nonces, and `<meta name="lyn-permissions">`:

```zig
var pg = lyn.Page.init(allocator);
defer pg.deinit();
pg.setTitle("MatchaCraft Store");
try pg.addMeta("description", "Ceremonial Uji matcha shipped fresh");
try pg.addHead("<link rel=\"stylesheet\" href=\"/app.css\">");
pg.csp_nonce = req_nonce;
pg.permissions_json = try perms.effectivePermissionsJson(allocator, req.user_id);

const html = try pg.renderDocument(allocator, body_html);
```

- When `pg.spa = true`, `Page.renderDocument` wraps body markup in `<lyn-slot data-lyn-slot="root">` and loads `/_lyn/nav.js`.
- When `pg.spa = false`, `pg.hot = false`, and `pg.has_islands = false`, **zero `<script>` tags** are emitted.

## Shallow & Full SPA Navigation

From any browser event handler:
- `__lyn.navigate("/products/matcha")` — fetches HTML and swaps the deepest `<lyn-slot>` in place.
- `__lyn.navigate("?tab=backlog", { shallow: true, title: "Backlog" })` — updates URL query/path with full Back/Forward history (`lyn:popstate`) without refetching HTML.
- `__lyn.navigate("/login", { reload: true })` — performs a full document reload (recommended after sign-in/sign-out).
