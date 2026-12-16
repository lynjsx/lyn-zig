# Zig in the Browser (`__pe.zig.*`)

When a `.lynz` component uses reactive state or event handlers, Lyn-Zig compiles expressions and handlers to compact JavaScript powered by the embedded runtime (`runtime/dist/`):

- **`/_lyn/lyn.js`** (~5 KB gzipped) — Core hydration, reactive proxy dirty tracking, safe attribute/URL/CSS sanitization, `onMount`/unmount cleanups, `lyn:error` event reporting.
- **Optional inline modules** (included only when used on a page): `blocks.js`, `components.js`, `context.js`, `server.js`, `call.js`, `live.js`.
- **Optional external modules**: `/_lyn/nav.js` (SPA navigation), `/_lyn/hmr.js` (dev hot reloading).
- **Tree-shaken Zig stdlib helpers (`runtime/dist/zig.json`)**: `src/runtime/embed.zig` inspects the exact helper names used by components on the page, computes transitive helper dependencies, and emits only those functions into `__pe.zig.*` (`__pe.php.extend(...)`).

## Available Browser Helpers (60+)

| Category | Helpers |
| --- | --- |
| **Collections & Slices** | `len`, `eql`, `append`, `slice`, `concat`, `filter`, `map`, `find`, `any`, `all`, `count`, `sum`, `sumBy`, `sort`, `reverse`, `unique`, `range`, `keys`, `values`, `entries`, `removeAt` |
| **Strings (`std.mem`/`std.ascii`)** | `trim`, `trimLeft`, `trimRight`, `toLower`, `toUpper`, `capitalize`, `startsWith`, `endsWith`, `contains`, `indexOf`, `split`, `join`, `replace`, `repeat`, `substr`, `padLeft`, `padRight`, `slugify` |
| **Formatting & Parsing (`std.fmt`)** | `fmt`, `formatNumber`, `parseInt`, `parseFloat`, `str`, `int`, `float`, `bool` |
| **Math (`std.math`)** | `min`, `max`, `abs`, `floor`, `ceil`, `round`, `sqrt`, `pow`, `clamp` |
| **JSON & URL** | `jsonStringify`, `jsonParse`, `urlEncode`, `urlDecode` |
| **Z-Index Layers** | `zIndex`, `zIndexNext`, `zIndexCurrent`, `zIndexRelease` |
| **RBAC & Navigation** | `isAllowed`, `is_allowed`, `pagePath` |

## Zig-to-JS Lowering Examples

| `.lynz` Expression | Emitted Browser JS |
| --- | --- |
| `@max(1, qty - 1)` | `__pe.zig.max(1, qty - 1)` |
| `@min(total, page + 1)` | `__pe.zig.min(total, page + 1)` |
| `isAllowed("tasks.delete")` | `__pe.zig.isAllowed("tasks.delete")` |
| `addToCart(sku, qty)` (server fn) | `(await __lyn.rpc("addToCart",[sku, qty]))` |

## Rebuilding Runtime Assets (Contributors Only)

End users never need Node.js because `runtime/dist/*` is committed and embedded via `@embedFile` in `runtime/assets.zig`. If you modify `runtime/*.js`:

```bash
node runtime/build.mjs
zig build test
```
