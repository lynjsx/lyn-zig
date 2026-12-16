# Zig in the Browser (`__pe.zig.*`)

## What You'll Learn

A common question from computer science students and Zig developers is: *"Wait — Zig compiles to native machine code, so how does my `.lynz` event handler run in Chrome or Firefox without WebAssembly or Node.js?"*

In this guide you will learn:

1. How the `.lynz` compiler splits one file into **Native Zig SSR** and **minimal browser JavaScript**.
2. How the embedded browser runtime (`runtime/assets.zig` via `@embedFile`) works with zero Node.js.
3. How per-page **tree-shaking** (`bundleZigHelpers` + `runtime/dist/zig.json`) ensures a page downloads **only** the helpers it actually calls.
4. The complete catalog of all **60+ `__pe.zig.*` helpers** verified directly from `runtime/zig.js`.

### Plain-English Mental Model: Dual-Target Compilation

When `./bin/lynz compile` reads a `.lynz` file, it produces two outputs:

1. **Zig SSR Output (`zig_code`)**: Standard Zig source where `<article class="card">...</article>` is lowered to `lyn.node.el("article", &.{ lyn.Attr.str("class", "card") }, &.{ ... })`. This compiles with `zig build` into native CPU instructions.
2. **Browser Island JS (`js_code`)**: Emitted **only** for components that declare reactive hooks or event handlers. Inside an event handler or dynamic expression:
   - `@max(a, b)` lowers to `__pe.zig.max(a, b)` (and `Math.max(a, b)` in dev mode).
   - `@min(a, b)` lowers to `__pe.zig.min(a, b)` (and `Math.min(a, b)` in dev mode).
   - `isAllowed("perm")` / `is_allowed("perm")` lowers to `__pe.zig.isAllowed("perm")`.
   - Local server functions like `saveNote(draft)` lower to `(await __lyn.rpc("saveNote", [draft]))`.
   - Expressions calling stdlib helpers (`std.mem.trim`, `std.mem.eql`, `std.fmt.*`, `formatNumber`, `zIndexNext`, `lyn.filter`, `lyn.map`, `lyn.sum`, `lyn.slugify`, etc.) record the helper name in `compiled.used_helpers`.

---

## Step 1: Embedded Browser Runtime Architecture (`@embedFile`)

Look at `runtime/assets.zig`:

```zig
pub const lyn_js: []const u8 = @embedFile("dist/lyn.js");
pub const blocks_js: []const u8 = @embedFile("dist/blocks.js");
pub const call_js: []const u8 = @embedFile("dist/call.js");
pub const components_js: []const u8 = @embedFile("dist/components.js");
pub const context_js: []const u8 = @embedFile("dist/context.js");
pub const hmr_js: []const u8 = @embedFile("dist/hmr.js");
pub const live_js: []const u8 = @embedFile("dist/live.js");
pub const nav_js: []const u8 = @embedFile("dist/nav.js");
pub const server_js: []const u8 = @embedFile("dist/server.js");
pub const zig_json: []const u8 = @embedFile("dist/zig.json");
pub const manifest_json: []const u8 = @embedFile("dist/manifest.json");
```

`@embedFile` is a Zig comptime builtin that bakes the exact byte contents of each minified script into your compiled binary's read-only data section. At runtime, `lyn.App` serves `/_lyn/lyn.js`, `/_lyn/nav.js`, and `/_lyn/hmr.js` straight from memory with `Cache-Control: public, max-age=31536000, immutable` in production (`no-store` in hot dev mode).

### Modular Feature Flags (`lyn.runtime.FeatureFlags`)

Optional runtime modules are injected inline **only** when a page actually uses that feature (`src/runtime/embed.zig`):

| `FeatureFlags` Field | Embedded Asset | Enabled Automatically When |
| --- | --- | --- |
| `blocks` | `blocks.js` | Markup uses `lyn.map(...)` or conditional ternary ` ? ` blocks. |
| `components` | `components.js` | Component renders child components (`<Badge />`). |
| `context` | `context.js` | Component calls `lyn.context("key", init)`. |
| `server` | `server.js` | Event handler invokes a Server RPC or `lyn.live()`. |
| `call` | `call.js` | Component calls `lyn.call(...)`. |
| `live` | `live.js` | Component calls `lyn.live(...)` or `lyn.liveChannel(...)`. |
| `nav` | `nav.js` | `Page.spa = true` or `Page.hot = true`. |
| `hmr` | `hmr.js` | `Page.hot = true` (development mode only). |

---

## Step 2: Per-Page Tree-Shaking (`bundleZigHelpers`)

Instead of shipping all 60+ browser helpers to every page, `runtime/dist/zig.json` stores every function body plus its dependency graph (`needs`). When `Page.renderDocument` calls `lyn.runtime.buildInlineExtensions`:

1. It reads `pg.used_helpers` (for example `&.{ "isAllowed", "zIndexNext", "formatNumber" }`).
2. `bundleZigHelpers` walks the `needs` graph transitively — e.g. `isAllowed` automatically pulls in internal helpers `permList` and `permMatch`, while `zIndexNext` pulls in `zState`.
3. Every unused helper (such as `slugify`, `clamp`, or `urlDecode`) is completely omitted — **0 bytes** sent over the wire.

You can test tree-shaking directly in Zig:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn inspectBundle(allocator: std.mem.Allocator) !void {
    const js = try lyn.runtime.bundleZigHelpers(allocator, &.{ "formatNumber", "isAllowed" });
    defer allocator.free(js);
    // Contains formatNumber, isAllowed, permList, permMatch — and nothing else!
    std.debug.print("Tree-shaken helper bundle: {d} bytes\n", .{js.len});
}
```

---

## Step 3: Compiler Pattern Recognition Map

When scanning `.lynz` expressions (`scanExprForHelpersAndRpcs` in `src/compiler/compiler.zig`), the compiler automatically maps Zig standard library and Lyn idioms to their tree-shaken browser helper:

| Zig / `.lynz` Expression | Tree-Shaken Helper Included |
| --- | --- |
| `std.fmt.*` | `fmt` |
| `std.mem.eql(...)` | `eql` |
| `std.mem.trim(...)` | `trim` |
| `std.mem.startsWith(...)` | `startsWith` |
| `std.mem.endsWith(...)` | `endsWith` |
| `std.ascii.lowerString(...)` | `toLower` |
| `@min(...)` / `@max(...)` | `min` / `max` |
| `lyn.filter(...)`, `lyn.map(...)`, `lyn.sum(...)`, `lyn.count(...)`, `lyn.slugify(...)` | `filter`, `map`, `sum`, `count`, `slugify` |
| `formatNumber(...)` | `formatNumber` |
| `zIndex(...)`, `zIndexNext(...)`, `zIndexCurrent(...)`, `zIndexRelease(...)` | `zIndex`, `zIndexNext`, `zIndexCurrent`, `zIndexRelease` |
| `isAllowed(...)` / `is_allowed(...)` | `isAllowed` |

---

## Complete Browser Helper Reference (`runtime/zig.js`)

Every helper below is implemented in `runtime/zig.js` and exposed via `__pe.zig.*` (extended onto the core runtime):

### Core, Slice & Collection Helpers

| Helper | Signature | Behavior |
| --- | --- | --- |
| `len` | `len(v)` | UTF-8 character length of a string, array length, or object key count (`0` for `null`/`undefined`). |
| `eql` | `eql(a, b)` | Deep equality for strings, arrays, primitives, and plain objects. |
| `append` | `append(slice, ...items)` | Returns a new copied array with `items` appended (non-mutating). |
| `slice` | `slice(v, start, end)` | Slices strings or arrays cleanly. |
| `concat` | `concat(a, b)` | Concatenates arrays or strings. |
| `filter` | `filter(arr, fn)` | Filters values matching predicate `fn(item, idx)`. |
| `map` | `map(arr, fn)` | Transforms every element via `fn(item, idx)`. |
| `find` | `find(arr, fn)` | Returns first matching item or `null`. |
| `any` / `all` | `any(arr, fn)` / `all(arr, fn)` | Checks if any or every element satisfies `fn`. |
| `count` | `count(arr, fn)` | Counts all elements, or elements matching optional predicate `fn`. |
| `sum` / `sumBy` | `sum(arr)` / `sumBy(arr, fnOrKey)` | Sums numbers or sums a property/callback across objects. |
| `sort` / `reverse` | `sort(arr, fn)` / `reverse(arr)` | Non-mutating numeric/locale sort or reverse copy. |
| `unique` | `unique(arr)` | Deduplicates primitives and JSON-serialized objects. |
| `range` | `range(start, end, step)` | Generates integer sequence from `start` toward `end` (default `step = 1`). |
| `keys` / `values` / `entries` | `keys(obj)` / `values(obj)` / `entries(obj)` | Extracts keys, values, or `[k, v]` pairs. |
| `removeAt` | `removeAt(arr, idx)` | Returns a copied array with element at `idx` removed. |

### String Helpers

| Helper | Signature | Behavior |
| --- | --- | --- |
| `trim` / `trimLeft` / `trimRight` | `trim(s, chars)` | Trims whitespace or custom character set from both sides, start, or end. |
| `toLower` / `toUpper` / `capitalize` | `toLower(s)` / `toUpper(s)` / `capitalize(s)` | Case transformations. |
| `startsWith` / `endsWith` / `contains` | `startsWith(h, n)` / `endsWith(h, n)` / `contains(h, n)` | Substring or array membership checks. |
| `indexOf` | `indexOf(h, n)` | Index in string or array, returning `null` if not found. |
| `split` / `join` / `replace` / `repeat` | `split(s, d)` / `join(a, sep)` / `replace(s, n, r)` / `repeat(s, n)` | Standard string transforms. |
| `substr` / `padLeft` / `padRight` / `slugify` | `substr(s, start, len)` / `padLeft(s, w, ch)` / `slugify(s)` | Substring extraction, padding, and lowercase URL slug generation. |

### Formatting, Parsing & Math Helpers

| Helper | Signature | Behavior |
| --- | --- | --- |
| `fmt` | `fmt(template, ...args)` | Supports Zig-style format specifiers `{s}`, `{d}`, `{x}`, `{X}`, `{.2}`, `{d:.2}`, `{any}`. |
| `formatNumber` | `formatNumber(val, decimals)` | Formats numbers with thousands commas and fixed decimal places (e.g. `12,345.67`). |
| `parseInt` / `parseFloat` | `parseInt(s, radix)` / `parseFloat(s)` | Safe numeric parsing (returns `0` instead of `NaN`). |
| `str` / `int` / `float` / `bool` | type casts | Explicit scalar conversions. |
| `min` / `max` / `abs` / `floor` / `ceil` / `round` / `sqrt` / `pow` / `clamp` | math ops | Numeric math helpers mirroring `std.math` and `@min`/`@max`. |

### JSON, URL, Semantic Z-Index & RBAC Helpers

| Helper | Signature | Behavior |
| --- | --- | --- |
| `jsonStringify` / `jsonParse` | `jsonStringify(v)` / `jsonParse(s)` | Safe JSON serialization and parsing (`null` on invalid JSON). |
| `urlEncode` / `urlDecode` | `urlEncode(s)` / `urlDecode(s)` | Percent-encoding and `+`-aware decoding. |
| `zIndex` / `zIndexNext` / `zIndexCurrent` / `zIndexRelease` | `zIndex(layer, offset)` | Matches `src/ui/zindex.zig` (`base: 0` through `tooltip: 800`). |
| `isAllowed` / `is_allowed` | `isAllowed("tasks.edit")` | Checks `<meta name="lyn-permissions">` supporting `*`, `prefix.*`, `prefix:*`, and OR lists (`a` or `b`). |
| `pagePath` | `pagePath()` | Returns current `window.location.pathname`. |

---

## Where Does Each Line Run?

| Expression Type | Where It Runs | Example |
| --- | --- | --- |
| UI formatting, clamping, filtering, sorting, z-index, permission checks | Browser JS (`__pe.zig.*`) | `qty = @max(1, qty - 1)` or `zIndexNext("modal")` |
| Filesystem, SQLite, crypto, SMTP, S3, comptime reflection | Native Zig Server ONLY (via RPC) | `pub fn saveOrder(...) !i64` |

### What Reaches the Browser (Security)

- Only the minimal tree-shaken helpers referenced by interactive components on the current page are inlined into `<script data-lyn-components>`.
- Server-only Zig code (`std.fs`, `std.crypto`, `lyn.db`, `lyn.auth`, `lyn.storage`) is never transpiled to JavaScript and cannot be inspected from DevTools.

---

## Common Mistakes & Troubleshooting

### 1. Trying to call `std.fs`, `std.crypto`, or `lyn.db` inside `onClick`

Browser handlers run in JavaScript, not native OS threads. You cannot open files or query SQLite directly inside `onClick={() => ...}`.

**Fix:** Put the database or filesystem work inside a top-level `pub fn` in your `.lynz` file and call that function from `onClick`. Lyn-Zig automatically runs it on the server over `POST /_lyn/rpc`.

### 2. Editing `runtime/zig.js` without rebuilding `runtime/dist/*`

If you contribute a new helper to `runtime/zig.js`, your Zig binary embeds `runtime/dist/zig.json` (not `runtime/zig.js` directly).

**Fix:** Run `npm ci` once (it installs the pinned minifier), then `node runtime/build.mjs && zig build test` so `runtime/dist/*` is regenerated and verified.

### 3. Expecting a helper to appear when it isn't referenced

`bundleZigHelpers` intentionally omits unused helpers. If you dynamically invoke a helper from custom Zig SSR code, call `try pg.useHelper("formatNumber");` so `Page.renderDocument` includes it.

---

## Try It Yourself

1. Run `./bin/lynz compile examples/taskboard/ui/pages/index.lynz` and examine how `@max(0, openCount - 1)` and `createTask(draft, priority)` compile in the `=== Browser JS ===` output.
2. Add a quick test calling `lyn.runtime.listZigHelpers(allocator)` to print every tree-shakeable helper name compiled into your binary.

## Next Steps

- [Components, State & Server Functions](components.md) — learn how handlers trigger Server RPCs.
- [UI Components & Z-Index](ui-components.md) — see `zIndexNext` and `zIndexRelease` inside the built-in `Modal` component.
- [Standalone Native Zig Binaries](standalone.md) — ship everything in a single `ReleaseSafe` executable.
