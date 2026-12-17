# Lyn Zig: docs-only challenge (2026-12-17)

## 1. Summary

**What I built.** Working only from `README.md`, `llms.txt`, `SECURITY.md` and `docs/**`, I scaffolded an app with `lynz new` and built it in two halves.

- **The `.lynz` half** runs under `lynz serve`. It holds the docs' own examples, used word for word (Quick Notes, Counter, Shop, tasks, upload, live orders, layout, 404, `[slug]`, UI Kit `DataTable`), plus pages built to stress client logic, nested state, lists, hostile state and the Zig-to-JS helpers.
- **The library half** is a standalone binary (`src/main.zig`, as `docs/standalone.md` describes). It uses `lyn.App`, `lyn.Page`, `lyn.node`, RPC handlers with `decodeArgs`, endpoints, the validator, multipart, sessions (`AuthManager`), `LiveHub` and `BroadcastHub`. It covers:
  - Server rendering: 8 to 7,000 levels of nesting, a recursive tree (depth 60, 1,981 nodes), long if/else-if chains, three-deep labelled loops, keyed rows, and a 10,000-row table with filter, sort and paging.
  - Parsing: CSV (RFC 4180), an expression parser, JSON up to depth 100,000 with Unicode and big numbers, query strings, multipart, and malformed input of every kind.
  - Flows: a 3-step wizard with server session state, auth-protected pages, rate limits, the 404 and 500 pages, live updates over SSE, and two concurrent browser sessions.
  - Server/browser parity: 35 `fmt`/`parseInt`/`trim`/... cases run on the server against the documented `__pe.zig.*` helpers in headless Chrome.

**The short version.** The Zig library, used directly, is solid: escaping, CSRF, limits, JSON hardening and helper parity held up. **The `.lynz` path is a different story.**

- `lynz serve` never runs the app's Zig: server functions, endpoints and `lyn.live` return canned demo answers or `404`.
- Server rendering leaves every non-state expression empty.
- Handler "Zig lowering" passes Zig straight into JavaScript.
- Components in other files, lists, props and route params don't work.
- The Zig that `lynz compile` writes does not compile.

Most of the docs' `.lynz` examples break in the browser.

| Category | High | Medium | Low | Total |
|---|---|---|---|---|
| Bug | 7 | 6 | 3 | 16 |
| Crash | 0 | 1 | 0 | 1 |
| Parity | 0 | 1 | 2 | 3 |
| Security | 0 | 1 | 2 | 3 |
| Perf | 0 | 0 | 0 | 0 |
| Doc gap | 2 | 1 | 1 | 4 |
| Doc wrong | 1 | 0 | 2 | 3 |
| **Total** | **10** | **10** | **10** | **30** |

**The 5 most important findings**

1. **DC-01:** `lynz serve` never executes the app's Zig. RPCs return canned text (`"Hello from Zig server, <script>!"`) or `404 Unknown server function`. Endpoints return `{"ok":true,"symbol":"calc","engine":"lyn-zig"}` whatever the body says. The getting-started Quick Notes example fails in the browser.
2. **DC-04 / DC-05:** handler "lowering" is a copy. Zig statements (`var n: i64 = 0; for (items) |it|`, `if (c) "a" else "b"`) reach the browser as-is: a `SyntaxError` disables every island on the page. Every documented helper mapping (`std.mem.trim`, `lyn.sum`, `formatNumber`, `zIndexNext`, `isAllowed`, ...) fails with `ReferenceError`. `lynz check` reports `OK: 0 diagnostics found.` for all of it.
3. **DC-02 / DC-03:** "Finished HTML on first paint" does not hold. Under `lynz serve` every `{expr}` other than a bare state variable renders empty. The Zig that `lynz compile` writes does not compile (`root source file struct 'root' has no member named 'state'`), so there is no documented path from `.lynz` to a native binary.
4. **DC-07 / DC-08 / DC-09:** no composition.
   - Components from other files (your own, or `lynz ui:add DataTable`) render as literal `<Badge>` / `<DataTable>` tags.
   - A helper component in a page file takes over the page's route, with no `LYNZ010`. Snippet recipe 1 (`/shop`) shows only the banner.
   - There is no documented, working way to render a list or a conditional in markup.
5. **DC-18:** in `lyn.node`, a tag name from data may be `script`, and `text()` inside it is entity-escaped rather than made inert. `<script id="tag">tag-from-data</script>` executed in Chrome (`ReferenceError: from is not defined`).

---

## 2. Findings

### DC-01: `lynz serve` never runs the app's server functions or endpoints

- **Category / Severity:** Bug / High
- **Docs:**
  - `docs/getting-started.md:157`: "**Ping Server RPC** (calls `greetServer` on the Zig server over `POST /_lyn/rpc`)"
  - `docs/getting-started.md:256-259`: "Non-component `pub fn` called from an event handler; runs only on the server via `POST /_lyn/rpc`."
  - `llms.txt:66` and `README.md:42`: "Direct Server Functions (RPC)"
- **Repro.** The scaffold's `ui/pages/index.lynz` has `pub fn greetServer(name: []const u8) ![]const u8 { return name; }`. The verbatim Quick Notes page from getting-started is `ui/pages/notes.lynz`. I added `ui/api/calc.lynz`:

  ```zig
  //lyn:route GET /api/calc
  pub fn calc() ![]const u8 {
      return "{\"answer\":42}";
  }
  ```

  ```
  $ curl -X POST :9260/_lyn/rpc -H 'X-Lyn-Rpc: 1' -H 'Origin: http://127.0.0.1:9260' --data '{"fn":"greetServer","args":["<script>"]}'
  {"ok":true,"result":"Hello from Zig server, <script>!"}          <- the function returns `name`
  $ ... --data '{"fn":"countA","args":["banana"]}'                   <- a pub fn with a loop, called from onClick
  HTTP/1.1 404  {"error":"Unknown server function"}
  $ curl :9260/api/calc
  {"ok":true,"symbol":"calc","engine":"lyn-zig"} [200]               <- expected {"answer":42}
  $ curl :9260/api/health
  {"ok":true,"symbol":"healthStats","engine":"lyn-zig"}              <- body says {"ok":true,"engine":"lyn-zig"}
  $ curl -F file=@fake.png :9260/api/upload                          <- body returns {"uploaded":true}
  {"uploaded":true,"bytes":209} [200]
  ```

  In Chrome, on `/notes`, clicking "Save to Server":

  ```
  console.error: [Lyn] <Index> click handler failed: LynServerError: Unknown server function
  ```

  `lyn.live(listOrders())`, where `listOrders` returns `"[]"`, renders `1 live task (Compile .lynz to native Zig)`. Studio's SQL runner shows the showcase apps' tables (`site_products`, `coop_members`, `roster_shifts`, ...) in my app's database.
- **Expected:** the app's Zig runs. **Actual:** a demo runtime answers instead.
- **Reproduced:** more than 6 times (greetServer, saveNote, countA, addToCart, calc, health, upload).

### DC-02: SSR renders only literal markup and bare state, so other expressions are empty and static components ship JS

- **Category / Severity:** Bug / High
- **Docs:**
  - `README.md:40`: "Finished HTML on first paint. `ProductCard` renders on the server in compiled native Zig"
  - `docs/components.md:28-30`: static components ship "0 bytes of JavaScript"
- **Repro** (`lynz serve`):

  ```zig
  //lyn:route GET /probe2
  pub fn Probe2() lyn.Node {
      const a: i64 = 2 + 3;
      const name = "World";
      const show = a > 3;
      return (<main><p id="a">{a}</p><p id="name">{name}</p>
          <p id="cond">{if (show) "yes" else "no"}</p><p id="dbl">{double(21)}</p></main>);
  }
  ```

  ```
  <main data-pe-id="isl-0" data-pe-comp="Probe2"><p id="a"><!--pe:t:0--><!----></p><p id="big"><!--pe:t:1--><!----></p>
  <p id="f"><!--pe:t:2--><!----></p><p id="name"><!--pe:t:3--><!----></p><p id="cond"><!--pe:t:4--><!----></p>...
  ```

  A component with no state and no handlers (`const greeting = "<em>hi</em>"; ... <p id="t">{greeting}</p>`) renders `<p id="t"><!--pe:t:0--><!----></p>`. It still ships `__lyn.register("StrLit2",{events:[],texts:{"0":(s,p)=>greeting},attrs:[]});`.

  Derived state expressions are empty on first paint and appear only after the first client update. On `/lists`, SSR gives `['', '', '']`; after one click, `['pos', '2', '[{"id":1,...}]']`.
- **Reproduced:** 4 times.

### DC-03: the Zig that `lynz compile` writes does not compile, and nothing documents `.lynz` to binary

- **Category / Severity:** Doc wrong / High
- **Docs:**
  - `docs/zig-in-the-browser.md:18`: "Standard Zig source ... This compiles with `zig build` into native CPU instructions."
  - `lynz build` prints: "Run `zig build -Doptimize=ReleaseSafe` for native binary."
- **Repro:**

  ```
  $ lynz compile ui/pages/notes.lynz --out-zig=src/gen_notes.zig    # verbatim getting-started page
  $ zig build gentest   # a module that @imports gen_notes.zig and calls Index()
  src/gen_notes.zig:14:9: error: local variable is never mutated
  src/gen_notes.zig:12:20: error: root source file struct 'root' has no member named 'state'
  ```

  Other generated code is not valid Zig either:
  - `Badge(.{.label = "hello"})` against `pub fn Badge(label: []const u8)`
  - `lyn.node.text(lyn.map(items, (it) => <li>{it}</li>))`
  - `lyn.node.text(n)` with an integer

  The browser JS that `lynz compile` prints (`__lyn.register("Index",{state:[...],handlers:{h0:async function(e,s){draft = e.target.value}}})`) also differs in format from what `lynz serve` sends (`events:[...]`, `s.draft`). No doc explains how to serve `.lynz` pages from a standalone binary.
- **Reproduced:** 2 times.

### DC-04: handler "Zig to JS lowering" copies Zig into JavaScript, and one bad handler kills the page's islands

- **Category / Severity:** Bug / High
- **Docs:**
  - `docs/zig-in-the-browser.md:19-24`: "Inside an event handler ... lowers to ..."
  - `docs/limits.md:36`: "Code inside `.lynz` browser event handlers ... is lowered to JavaScript"
- **Repro:**

  ```zig
  <button id="b1" onClick={() => { var n: i64 = 0; for (items) |it| { if (it == 2) continue; n += it; } total = n; }}>forloop</button>
  ```

  The browser receives:

  ```
  {el:1,event:"click",fn:async(s,p,e)=>{var n: i64 = 0; for (s.items) |it| { if (it == 2) continue; n += it; } s.total = n;}}
  ```

  In Chrome: `EXCEPTION: SyntaxError: Unexpected token ':'`. No handler on the page works. `{if (s.n > 0) "pos" else "nonpos"}` and `.{2.675}` do the same. Identifiers after a spread are not rewritten: `[...todos, x]` becomes `[...todos` and throws `ReferenceError: todos is not defined`.

  `lynz check` prints `OK: 0 diagnostics found.` for all of these.
- **Reproduced:** 4 times.

### DC-05: none of the documented helper mappings reach the browser

- **Category / Severity:** Bug / High
- **Docs:**
  - `docs/zig-in-the-browser.md:89-105` (mapping table: `std.mem.trim` to `trim`, `lyn.sum` to `sum`, `formatNumber`, `zIndexNext`, `isAllowed`)
  - `docs/ui-components.md:140-176` (stacked-modal example)
  - `docs/components.md:278`
- **Repro.** `/helpers` has one button per mapping. The page carries no `__pe.zig.extend` at all (count 0). Clicking each button in Chrome:

  ```
  ReferenceError: std is not defined            (std.mem.trim / eql / startsWith / ascii.lowerString)
  ReferenceError: lyn is not defined            (lyn.sum / lyn.filter / lyn.slugify)
  ReferenceError: formatNumber is not defined
  ReferenceError: zIndexNext is not defined
  ReferenceError: isAllowed is not defined
  ```

  This also makes the complete stacked-modal page in `docs/ui-components.md:140-176` unusable (`zIndexNext`/`zIndexRelease`). `n = s.len` (Zig `.len` on a string) sets `undefined`. Only `@min`/`@max` were lowered, to `Math.min`/`Math.max`.
- **Reproduced:** 2 times, 11 helpers each.

### DC-06: `parseInt` in the docs' own Counter is JS `parseInt`, so an empty step shows "NAN"

- **Category / Severity:** Bug / Medium
- **Docs:**
  - `docs/components.md:81`: `onInput={(e) => step = parseInt(e.target.value, 10)}`
  - `docs/zig-in-the-browser.md:161`: "`std.fmt.parseInt(i64, s, radix) catch 0` ... (`"12abc"` gives `0`)"
- **Repro.** Verbatim Counter page: type 5, then `+ + -`. That gives `5`, which is right. Then clear the input and press `+`:

  ```
  document.querySelector('main strong').textContent => 'NAN'
  log.warning: The specified value "NAN" cannot be parsed, or is out of range.
  ```

  A handler `n = parseInt("12abc", 10)` sets `12`, where the documented helper says `0`.
- **Reproduced:** 2 times.

### DC-07: components from other files are not resolved, including the UI Kit

- **Category / Severity:** Bug / High
- **Docs:**
  - `docs/components.md:17`: "You render it like an HTML tag: `<Badge label="New" />`"
  - `docs/ui-components.md:12`: "compose `DataTable`, `Modal`, and `CrudPanel` on a real page"
  - `docs/projects.md:68`
- **Repro.** `ui/components/Badge.lynz` contains `pub fn Badge(label: []const u8) lyn.Node`. After `lynz ui:add DataTable` (output: `Installed DataTable -> ./ui/components/DataTable.lynz`), the pages use it:

  ```
  <main data-pe-id="isl-0" data-pe-comp="Probe"><Badge label="hello"></Badge>...
  <section data-pe-id="isl-0" data-pe-comp="KitPage"><h1>Kit</h1><DataTable data-pe-e="0" title="Rows" rows_count=""></DataTable></section>
  ```

- **Reproduced:** 3 times.

### DC-08: a helper component in a page file takes the page's route, with no `LYNZ010`

- **Category / Severity:** Bug / High
- **Docs:**
  - `docs/projects.md:85-86`: every `ui/pages/` component "is added to `scan.routes`" ... "emits **`LYNZ010`** if two functions claim the same route"
  - `docs/snippets.md:23-66`: recipe 1 puts `ShippingBanner` and `ShopPage` in `ui/pages/shop.lynz`
- **Repro.** Recipe 1, verbatim:

  ```
  $ lynz check   ->  OK: 0 diagnostics found.
  $ lynz list
    GET    /shop                        [page] ShippingBanner (./ui/pages/shop.lynz)
    GET    /shop                        [page] ShopPage (./ui/pages/shop.lynz)
  $ curl :9260/shop
  <lyn-slot data-pe-slot=""><aside class="banner"><p>Free carbon-neutral shipping on orders over $40.</p></aside></lyn-slot>
  ```

  The shop itself never renders. The same happened with `Badge` plus `Probe` in one page file: `/probe` served `Badge`, and its JS used an undefined `label`.
- **Reproduced:** 2 times.

### DC-09: no documented, working way to render lists or conditionals in `.lynz` markup

- **Category / Severity:** Doc gap / High
- **Docs:** not documented. The only hints are `docs/zig-in-the-browser.md:54` ("Markup uses `lyn.map(...)` or conditional ternary ` ? ` blocks") and the helper table.
- **Repro:**

  ```zig
  <ul id="m1">{lyn.map(todos, (t) => <li key={t.id}>{t.title}</li>)}</ul>
  <ul id="m2">{todos.map((t) => <li key={t.id}>{t.title}</li>)}</ul>
  <p id="tern">{n > 0 ? "pos" : "nonpos"}</p>
  ```

  SSR: `<ul id="m1"><!--pe:t:1--><!----></ul>`. JS: `"1":(s,p)=><li key={t.id}>{t.title} ({t.tags.length})</li>)` gives a `SyntaxError`, and every island on the page is dead. Keyed lists, nested loops and empty-list states cannot be built in `.lynz`.
- **Reproduced:** 3 times.

### DC-10: route params and props don't reach page components; the JS binds to a global DOM element instead

- **Category / Severity:** Bug / Medium
- **Docs:** `docs/pages.md:34` (`[slug].lynz` to `/products/{slug}`). How a `.lynz` page reads `{slug}` is not documented.
- **Repro.** `ui/pages/items/[slug].lynz` contains `pub fn ItemPage(slug: []const u8) lyn.Node`, rendering `<h1 id="slug">Item: {slug}</h1>`. `lynz list` shows `GET /items/{slug} [page] ItemPage`.

  ```
  SSR: <h1 id="slug">Item: <!--pe:t:0--><!----></h1>
  JS : texts:{"0":(s,p)=>slug, ...}
  Chrome after one click: 'Item: [object HTMLHeadingElement]'     <- window.slug is the <h1 id="slug">
  ```

  The same holds for any parameter of a page component: `Badge(label)` served as a page (DC-08) also reads a free `label` in its JS. Every page state blob in this run had `"props":{}`.
- **Reproduced:** 3 times.

### DC-11: `lyn.state` literals for arrays, structs and escapes are copied verbatim into the state JSON

- **Category / Severity:** Bug / Medium
- **Docs:**
  - `docs/components.md:196`: "JSON-serializable scalars, arrays, objects"
  - `docs/limits.md:28`
  - No syntax for array or object state is documented.
- **Repro:**

  ```
  var items = lyn.state([_]i64{ 3, 1, 2 });   -> {"state":{"items":[_]i64{ 3, 1, 2 }, ...}}
  var todos = lyn.state([.{ .id = 1, .title = "Write" }]);  -> "todos":[.{ .id = 1, .title = "Write" }]
  var t = lyn.state("...\u{2028}");           -> island static:
     console.error: [Lyn] <Hostile> reading the server state (the island stays static) failed: SyntaxError: Bad Unicode escape in JSON
  var cls = lyn.state("x\" onmouseover=...")  -> class attribute value is `x\" onmouseover=...` (backslash kept)
  ```

  JSON-style literals (`[{ "id": 1 }]`) do work. `lynz check` reports nothing for any of these.
- **Reproduced:** 4 times.

### DC-12: `lyn.context` in a Layout is never hydrated or shared

- **Category / Severity:** Bug / Medium
- **Docs:** `docs/context.md:24-59`: "Any two components that call `lyn.context("cartCount", 0)` with the same key automatically stay in sync"
- **Repro.** `ui/pages/layout.lynz` has `var cartCount = lyn.context("cartCount", 0);` and `<span id="badge">Cart ({cartCount})</span>`. The `[slug]` page has the same context and a button `cartCount += qty`.

  ```
  SSR: <span id="badge">Cart ()</span>        (layout gets no data-pe-id)
  after clicking Add: ['2', 'In cart: 2', 'Cart ()', ...]   <- page updated, layout did not
  ```

- **Reproduced:** 2 times.

### DC-13: the docs' `lyn.call` upload example throws `TypeError`

- **Category / Severity:** Bug / High
- **Docs:** `docs/uploads-and-storage.md:198-214`
- **Repro.** The example, verbatim. State is `{"upload":"Ready (0%)"}`, a string. Choosing a file:

  ```
  console.error: [Lyn] <UploadPage> change handler failed: TypeError: s.upload.run is not a function
  ```

- **Reproduced:** 1 time (Chrome) plus the HTML check.

### DC-14: a string literal containing `>` and then a tag becomes the component's markup

- **Category / Severity:** Bug / Medium
- **Docs:** `docs/components.md:338` describes `looksLikeJsxStart`. Nothing says string literals are scanned.
- **Repro:**

  ```zig
  var t = lyn.state("</i><b>bold</b>");
  return (<main><p id="t">{t}</p></main>);
  ```

  `lynz serve` sends `<b data-pe-id="isl-0" data-pe-comp="StrLit">bold</b>` instead of `<main>...`. With `lyn.state("</script><script>window.__pwn1=1</script>")`, the page's component root became `<script data-pe-id="isl-0" data-pe-comp="Hostile">window.__pwn1=1</script>`. `lynz check` reports nothing. `lynz compile` of the same file prints the correct `lyn.node.el("main", ...)`, so the two disagree.
- **Reproduced:** 3 times.

### DC-15: `lyn.liveChannel` loses its initial value

- **Category / Severity:** Bug / Low
- **Docs:** `docs/live.md:43`: `var exportStatus = lyn.liveChannel("job:daily-export", "Idle");`
- **Repro.** The live.md example verbatim gives `"exportStatus":""` and `<strong><!--pe:t:0--><!----></strong>`. Expected "Idle".
- **Reproduced:** 2 times.

### DC-16: the same expression renders differently on the server and after a client update

- **Category / Severity:** Parity / Medium
- **Docs:** `docs/getting-started.md:257` (state is initialized on the server, then mutated in the browser).
- **Repro** (`/helpers`):
  - `{nums}`, with state `[3, 1, 2]`, gives SSR `[3, 1, 2]` and `312` after any update.
  - `{ok}`, with state `false`, gives SSR `false` and `""` after an update.
- **Reproduced:** 2 times.

### DC-17: deep `lyn.node` trees crash the whole server process

- **Category / Severity:** Crash / Medium
- **Docs:** not documented. No depth limit is mentioned in `docs/components.md` or `docs/standalone.md`. `docs/endpoints.md:236` says the server "catches handler errors".
- **Repro.** The standalone `/deep?depth=N` builds N nested `div`s with `lyn.node.el` and calls `lyn.node.render` (Debug build):

  ```
  deep 5000: 200 139109B 0.020381s
  deep 7000: 000 0B 1.607324s
  Bus error at address 0x16c603fd0
  .../src/core/node.zig:530:35: 0x1049c2ef3 in renderInto (challenge)   (repeated)
  ```

  The process exits, so every other connection is dropped. A JSON-driven comment tree or similar can reach this depth.
- **Reproduced:** 3 times (7,000, 10,000, 50,000).

### DC-18: tag names from data may be `script`/`style`, and text inside them is not made inert

- **Category / Severity:** Security / Medium
- **Docs:**
  - `docs/components.md:248`: "User-submitted strings like `<script>alert(1)</script>` render safely as visible text."
  - `docs/components.md:267`: "A tag name from data that isn't a plain name renders nothing"
- **Repro:** `lyn.node.el(req.query("tag"), &.{...}, &.{lyn.node.text("tag-from-data")})`.

  ```
  /xss?tag=script  ->  <script id="tag">tag-from-data</script>
  Chrome: EXCEPTION: ReferenceError: from is not defined     <- the data ran as JS
  /xss?s={"a":"b"} in <script type="application/json"> ->  {&quot;a&quot;:&quot;b&quot;}  (JSON.parse fails)
  ```

  Entity-escaping is wrong inside raw-text elements (`script`, `style`). An attacker who controls the tag name and the text gets script execution. There is no allow-list of tags, and no warning.
- **Reproduced:** 2 times.

### DC-19: the `srcset` filter misses a tab-obfuscated `javascript:`

- **Category / Severity:** Security / Low
- **Docs:** `docs/components.md:249`: "In `srcset`, every candidate URL is checked"
- **Repro:**

  ```
  /xss?u=java%09script:alert(1)
  <a id="href" href="about:blank">  <img id="img" src="about:blank">  <a id="srcset" srcset="java	script:alert(1)">
  ```

  The same value is blanked on `href` and `src` but kept in `srcset`. Image candidates don't run script, so the impact is low, but the rule is inconsistent.
- **Reproduced:** 1 time.

### DC-20: repeated query keys: `req.query` returns the last one, and no API returns all of them

- **Category / Severity:** Doc gap / Medium
- **Docs:** `docs/endpoints.md:182`: "`req.query("q")` ... URL-decoded query string parameter" (one value, which one is not said).
- **Repro:**

  ```
  /api/query?tag=a&tag=b&tag=c   -> "tag":"c"
  /api/query?tag=&tag=b          -> "tag":"b"
  /api/query?tag%5B%5D=1&tag%5B%5D=2 -> "tag":null
  ```

  Multi-select forms and filter lists can't be read without parsing `req.target` by hand.
- **Reproduced:** 1 time.

### DC-21: custom-binary wiring is undocumented: the dependency, middleware signature and sessions

- **Category / Severity:** Doc gap / High
- **Docs:**
  - `docs/endpoints.md:180`: `req.user_id` is "Populated by authentication middleware / `AppTester.actingAs`"
  - `docs/auth-and-middleware.md:262`: `app.use("Cors", ...)` with no signature
  - `docs/standalone.md`: no `build.zig`
- **Repro.** A route with `.auth_required = true`, after `AuthManager.createSession` set the cookie:

  ```
  login: 303 -> secret with cookie: Unauthorized [401]
  ```

  I had to learn the middleware type from a compiler error:

  ```
  error: expected type '*const fn (T, U, *const fn (T, U) V, T) V', found '*const fn (T, U) void'
  note: T = ?*anyopaque  U = *http.request.Request  V = anyerror!http.response.Response
  ```

  I then wrote `sessionMw`, which sets `req.user_id` from `auth_mgr.lookupSession`. After that: `secret for ada`, and `LiveHub` guards work. How to depend on `lyn` from `build.zig` (module name `lyn`) is also not documented.
- **Reproduced:** 2 times.

### DC-22: a custom `NotFound` answers JSON clients with HTML

- **Category / Severity:** Bug / Low
- **Docs:** `docs/endpoints.md:264-266`: "Send `Accept: application/json` ... so `404` responses return `{"error":"Not Found"}`."
- **Repro:** with `ui/pages/not_found.lynz` present, `curl -H 'Accept: application/json' :9260/api/nope` returns `404` with `<!DOCTYPE html>...`.
- **Reproduced:** 2 times.

### DC-23: small server/browser helper differences

- **Category / Severity:** Parity / Low
- **Docs:**
  - `docs/zig-in-the-browser.md:161`: "`parseFloat` ... `std.fmt.parseFloat(f64, s) catch 0`"
  - `docs/zig-in-the-browser.md:169-170`: `jsonStringify` "as `std.json` does"; `urlDecode` is "`+`-aware decoding"
- **Repro.** Chrome `__pe.zig.*` against the server's `std` (35 cases, 32 equal):

  ```
  parseFloat_0x10: server="16" browser="0"
  __pe.zig.jsonStringify(-0) -> "0"         (std.json writes -0; the server's RPC result had "neg0":-0)
  __pe.zig.urlDecode('%E2%82%AC%zz') -> '%E2%82%AC%zz' (nothing decoded)  vs  req.query -> "€%zz"
  ```

  (One more diff, `0.1+0.2`, came from Zig comptime folding in my test and is not counted.)
- **Reproduced:** 2 times.

### DC-24: a lone UTF-16 surrogate from the browser rejects the whole RPC

- **Category / Severity:** Parity / Low
- **Docs:** `docs/limits.md:65-79` covers only the server-to-browser direction.
- **Repro:**

  ```
  __lyn.callServer('inspect', ['a\u0000b\u0001\u001f 😀\ud800']) -> {err:'Invalid JSON RPC body', status:400}
  ```

  Without the trailing `\ud800`: `200 {"len":12,"ctrl":3,"nul":1,...}`. A JS string sliced in the middle of an emoji is enough to make every call fail.
- **Reproduced:** 3 times.

### DC-25: invalid UTF-8 reaches the browser as a byte array, not U+FFFD

- **Category / Severity:** Doc wrong / Low
- **Docs:** `docs/limits.md:76`: "Bytes that are not valid UTF-8, including a `slice` that cuts a multi-byte character, read as U+FFFD in the browser."
- **Repro.** In an RPC result built with `std.json.Stringify.valueAlloc`:

  ```
  .badutf8 = "h\xc3"          -> {"ok":true,"result":{"badutf8":[104,195], ...}}
  ```

  The same happens to `UploadedFile.safeFilename` for a name with a 0xFF byte: `"safe_name":[101,204,129,255,46,116,120,116]`. The browser receives an array of numbers, not a string.
- **Reproduced:** 2 times.

### DC-26: the shipped browser runtime sends `{"batch":[...]}`, which the server rejects

- **Category / Severity:** Bug / Low
- **Docs:** not documented. I observed it in the `server` runtime script that pages receive.
- **Repro:**

  ```
  fetch('/_lyn/rpc',{method:'POST',headers:{'Content-Type':'application/json','X-Lyn-Rpc':'1'},
        body:JSON.stringify({batch:[{fn:'bump',args:[1]},{fn:'typed',args:[1]}]})})
  -> [400, '{"error":"Missing \'fn\' field"}']
  ```

  The runtime script sent to every interactive page (`__lyn.extend("server", ...)`) builds exactly this body for server values in markup.
- **Reproduced:** 1 time.

### DC-27: the validator accepts NUL in emails and impossible dates

- **Category / Severity:** Security / Low
- **Docs:** `docs/auth-and-middleware.md:117-125` ("`email` Validates local-part, single `@`, and domain with dot"; `date` "`YYYY-MM-DD`").
- **Repro:** `POST /api/validate`:

  ```
  {"email":"\u0000@y.io",...}  -> email passes (only "age" fails)
  {"born":"2000-02-30",...}    -> {"ok":true,"validated_keys":[...,"born"]}
  ```

- **Reproduced:** 1 time each.

### DC-28: `lynz check` passes Zig-only handler code and state that break in the browser

- **Category / Severity:** Bug / Medium
- **Docs:**
  - `docs/components.md:290-301`: the diagnostics table
  - `docs/testing.md:15`: `lynz check` is the "Static `.lynz` check" layer
- **Repro.** A fresh project with one page (`lynz check` run from the checkout's `bin/lynz`):

  ```zig
  var items = lyn.state([_]i64{ 1, 2 });
  var total = lyn.state(0);
  return (<main>
      <button onClick={() => { var n: i64 = 0; for (items) |it| { n += it; } total = n; }}>sum</button>
      <p>{if (total > 0) "pos" else "zero"}</p>
  </main>);
  ```

  ```
  $ lynz check
  OK: 0 diagnostics found.
  exit=0
  ```

  This one page has the handler that becomes a `SyntaxError` (DC-04), the state that becomes invalid JSON (DC-11) and the Zig `if` expression that renders empty (DC-02). The DC-04 pages also printed `OK: 0 diagnostics found.`
- **Reproduced:** 2 times.

### DC-29: `"sources": {"ui": "app"}` (written by `lynz new`) has no effect

- **Category / Severity:** Doc wrong / Low
- **Docs:** `docs/projects.md:37`: "`sources` ... string (e.g. `"ui"`) or object (e.g. `{"ui": "app"}`) | Root directory recursively scanned"
- **Repro:**

  ```
  "sources": { "ui": "does-not-exist" }  -> lynz list: Lyn-Zig Project (.): 18 .lynz file(s)   (still scans ui/)
  "sources": "does-not-exist"            -> lynz list: Lyn-Zig Project (.): 0 .lynz file(s)
  ```

  Also, `docs/getting-started.md:109` lists `ui/components/` in the scaffold, but `lynz new` did not create it.
- **Reproduced:** 1 time.

### DC-30: the request header count limit is undocumented (101 headers gets `431`)

- **Category / Severity:** Doc gap / Low
- **Docs:** `docs/standalone.md`: only "headers that are too large (`431`)"
- **Repro** (standalone binary, `GET /values`; curl adds 3 headers of its own):

  ```
  96 custom headers: 200     97: 200     98: 431     99: 431     120: 431
  one 16 KB header: 200      one 70 KB header: 431
  ```

  So 100 headers in total pass and 101 are refused, even though 101 short headers are about 1 KB, far below the size that passes in a single header.
- **Reproduced:** 2 times.

---

## 3. What held up

Tested through the library in the standalone binary (`src/main.zig`) unless noted.

- **SSR with `lyn.node`:**
  - 12 to 5,000 levels of nesting.
  - A recursive tree (depth 60, 1,981 nodes, 36 KB) in 6 ms.
  - A long `if`/`else if` grade chain, nested short-circuits, three-deep labelled loops with `continue :outer`/`break :outer`, and keyed `data-key` rows. All output was correct.
  - The **10,000-row table** (filter, sort on 4 columns both ways, paging, out-of-range pages) rendered 880 KB in **62 ms** (Debug).
  - Empty lists, `null`, `-0`, `2^53+1` and `0.1+0.2` all rendered as Zig formats them.
- **Escaping:**
  - Text, attribute, `<title>`, `lang`, `<meta>`, CSP nonce and `lyn-permissions` content are all escaped.
  - `javascript:`, `JaVaScRiPt:`, a leading newline, `vbscript:` and `data:text/html` become `about:blank`. `data:image/*` is kept on `src` only.
  - `on*` names from data, `srcdoc`, and odd attribute names (`x" onmouseover="a`) are dropped. Tag names with spaces render nothing.
  - The client runtime applied the same URL rules when state changed in Chrome.
- **RPC:**
  - `decodeArgs` rejected `1e300`, `2^63`, `1.5` for an int, `256` for `u8`, too many or too few args, and a wrong type. It accepted `1.0` and `-0`.
  - Non-array `args` gives `400`. NaN, duplicate keys and malformed JSON give `400`.
  - CSRF holds: no `X-Lyn-Rpc` gives `403`; a foreign or `null` `Origin` and `Sec-Fetch-Site: cross-site` give `403`; a short Bearer gives `403`; `GET` gives `405`; 1.1 MB gives `413` while 1 MB passes.
- **JSON bodies:**
  - Depth 128 passes; 129, 1,000 and 100,000 give `400 JsonTooDeep` in about 1 ms.
  - 10,000 keys pass; 10,001 give `JsonTooManyKeys`.
  - Duplicate keys, a lone surrogate, invalid UTF-8 and a BOM are rejected.
  - RTL, combining marks, ZWJ emoji, surrogate pairs and 23-digit numbers round-trip.
- **Multipart:** `413` above 10 MiB, `TooManyParts` at 1,001 fields, magic-byte sniffing (`<script>` named `.png` sniffs as `text/plain`), and `safeFilename` strips `../` and `\`.
- **Responses:**
  - `Response.redirect` refused `https://`, `//`, `/\`, `%2F%2F`, CRLF and `javascript:`.
  - `setCookie`/`setHeader` refused `;`, CRLF, NUL, spaces and quotes.
  - The rate limit gave `429` with `Retry-After: 60` after 5 calls.
  - A handler error gives `500 Internal Server Error: SomethingBroke` in dev.
- **Sessions and wizard:**
  - Steps enforced (`409`, `422`, and a `303` to the reached step).
  - Two cookie sessions isolated.
  - 50 parallel step-3 posts all counted (items=50).
- **Live and broadcast:**
  - Deny by default (`403`), guards with session `user_id`, ETag `304`, SSE push.
  - `BroadcastHub` splits multi-line data into `data:` lines (no event injection), and refuses `\n` in event names (`InvalidEventName`).
- **Helper parity** (Chrome against server `std`, 35 cases, 32 identical):
  - `{d:.2}` of 2.675 gives `2.68`; `{x}` of -255 gives `-ff`.
  - Byte-width padding with `é` matches. `{s:^9}`, `{b}`/`{o}`/`{X}` match.
  - `@round(-2.5)` gives `-3` on both sides.
  - `parseInt` (`12abc`, `1_000`, ` +7 `, hex, overflow) matches.
  - `trim` leaves NBSP alone, and `toUpper` is ASCII-only.
  - Map key order `{"10","b","2","a"}` is kept by `__pe.zig.keys` (plain `Object.keys` reorders it to `2,10,...`).
- **Client runtime (`lynz serve`, plain JS-style handlers):**
  - Counter: 200 rapid clicks gave exactly `200`.
  - Two concurrent headless Chrome sessions behaved identically.
  - 2,000 input events were handled.
  - JS-style list editing (filter, map, edit) and client validation worked.
- **Tooling:**
  - `LYNZ001`/`002`/`003`/`004`/`010`/`011` fire with `file:line:col` and hints.
  - HMR pushes a changed fingerprint over SSE and shows the `LYNZ002` overlay with status `500`.
  - Studio refuses a foreign `Host`, `X-Forwarded-For` and `*.nip.io`. It needs `X-Lyn-Studio`, and blocks writes (`DELETE`, CTE-`DELETE`, `ATTACH`, `VACUUM INTO`, `PRAGMA` set). The second statement after `;` did not run.
  - Production mode: a short `APP_SECRET` makes it exit with status 1; Studio and HMR give `404`, Admin `403`, and assets get the `immutable` cache header.
- **Performance:**
  - 200 RPCs in parallel from the browser: **77 ms**. 200 sequential: 179 ms.
  - 200 via curl with 50-way concurrency: 0.72 s.
  - A 7.6 MB JSON body (100k objects) parsed in 0.95 s, and 0.8 MB in 0.09 s, so linear (Debug).
  - A 7.4 MB CSV (my parser) took 0.5 s.
  - URLs: 16 KB gives `200`, 65 KB gives `431`.

## 4. Not tested

- **Real `.lynz` server logic.** It cannot be run (DC-01, DC-03). All server-side parsing, heavy SSR and session tests therefore went through the library API in a hand-written binary, not through `.lynz` server functions.
- **Keyed list updates and focus retention in the browser.** No way to render lists in `.lynz` (DC-09).
- **`renderWithPermissions` with `a|b` keys.** An element `permission="billing.view|tasks.view"` was omitted with my `check_fn`. The docs don't say whether `check_fn` receives the OR list whole, so I did not file it.
- **The rest of the platform:** OAuth PKCE, S3 SigV4, mail, queue, scheduler, `--split` microservices, Admin panels beyond the `403`/dev login, the DB/ORM and migrations, Redis.
- **`AppTester` and `BrowserSession`.** I drove Chrome with my own CDP script, and did not run `zig build test`.
- **ReleaseSafe timings.** All numbers are from Debug builds.
- **HMR's "state-preserving swap" in a browser.** Only the SSE event and the overlay were checked.

## 5. Environment

- macOS 26.7.1 (25G241), Apple Silicon
- Zig 0.17.1 (`/opt/homebrew/bin/zig`), Node v24.11.0, Google Chrome 159.0.8154.60 (headless, CDP)
- `lynz version`: `lynz v0.2.0 (Zig 0.17.1)`
- Framework commit: `bb3ce1f88dbb6a4017b45eeec45809175dd44d7f` (branch `doc-challenge`)
- Ports used: 9260 (`lynz serve`), 9261 (standalone binary), 9262 (production-mode check), 9268/9269 (Chrome CDP)
- App source and repro tools: `feedback/doc-challenge-2026-12-17/app/` (`tools/` holds the CDP driver and the plan files used above). `.env`, the caches, the databases and build output are excluded.

## 6. Reading log

Framework files opened, in order:

1. `BRIEF.md` (the challenge brief, outside the checkout)
2. `README.md`
3. `llms.txt`
4. `docs/README.md`
5. `docs/getting-started.md`
6. `docs/components.md`
7. `docs/pages.md`
8. `docs/endpoints.md`
9. `docs/limits.md`
10. `docs/zig-in-the-browser.md`
11. `docs/snippets.md`
12. `docs/cli.md`
13. `docs/projects.md`
14. `docs/context.md`
15. `docs/standalone.md`
16. `docs/testing.md`
17. `docs/auth-and-middleware.md`
18. `docs/live.md`
19. `docs/uploads-and-storage.md`
20. `docs/ui-components.md`
21. `SECURITY.md`
22. `docs/hot-reloading.md`
23. `docs/studio.md`
24. `docs/teams.md`
25. `docs/admin.md` (lines 1-140)

I listed only the top-level folder names of the checkout (`ls`). I ran `grep` over `docs/*.md README.md llms.txt` only.

I did not open `src/`, `runtime/`, `bin/`, `tests/`, `examples/`, `build.zig*`, the `.lyn-cache/` files or `ui/components/DataTable.lynz` (installed by `ui:add`). I saw framework source lines only where they were printed to me: in Zig compiler errors and in panic stack traces (DC-17, DC-21).
