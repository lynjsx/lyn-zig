# Lyn Zig: fixes for the docs-only challenge (2026-12-17)

These are the fixes for the findings in [doc-challenge-2026-12-17.md](doc-challenge-2026-12-17.md).

**The main change.** `lynz serve` used to answer with a demo runtime. Now it runs the project's own Zig.

- A new code generator (`src/compiler/codegen.zig`, `src/compiler/zexpr.zig`) turns each `.lynz` file into a Zig file, keeping its line numbers.
  - Markup becomes `lyn.node` calls.
  - Every interactive component becomes an island. Its browser code is translated from its Zig handlers.
  - Anything the generator can't translate is a compile error, with file and line, in `check`, `compile` and `serve`.
- `lynz serve` writes the app into `.lyn-cache/app/` and builds it with `zig build`, then runs it. It watches the files and rebuilds on every change:
  - If the new code builds, `lynz serve` restarts the app.
  - If it doesn't build, the running app shows the errors on its pages until they are fixed.
- `lynz build` makes the same app into a single binary.

I checked the getting-started walkthrough end to end on a real `lynz serve` (port 9262):

1. `lynz new`, `check` and `list`.
2. `serve`, `/`, RPC.
3. Adding `about.lynz`: rebuilt without a restart, then served.
4. The Quick Notes page: `saveNote` was called over `POST /_lyn/rpc`.
5. A Zig type error: the page showed the error at `./ui/pages/index.lynz:6:17`.
6. A `LYNZ012` error: shown on the page.
7. The fix: the app recovered.

I also checked the documented `bootstrap` setup (a middleware and a SQLite database) under `lynz serve` (port 9264). All five examples build and answer every GET route with `200`.

## Findings

Test names are Zig test names unless they are marked `scenario`. A scenario is a function in `tests/js/lynz_scenarios.js`, which `tests/lynz_test.zig` runs in Node against the pages of `tests/lynz/app`, as the generated app renders them. `zig build examples` compiles the app of every example; `zig build test` runs it.

| DC | Status | Reason | Files | Test |
| --- | --- | --- | --- | --- |
| DC-01 | Fixed | `lynz serve` builds the project into a Zig app (`.lyn-cache/app/`) and runs it: pages, endpoints and server functions are the project's own. The demo runtime is no longer used by `serve`. | src/compiler/codegen.zig, src/compiler/zexpr.zig, src/compiler/project.zig (`emitApp`), src/lynz/lynz.zig, src/lynz/serve.zig, src/cli/cli.zig (`cmdServe`), build.zig | "only the server functions browser code calls can be called, with their own Zig (DC-01)"; scenario `quicknotes` (the getting-started page as written) |
| DC-02 | Fixed | SSR is the component's own Zig, so any expression renders. A component with no state and no handlers is plain markup with no JS. | src/compiler/codegen.zig | "a component without state or handlers is rendered on the server whole, with no JavaScript (DC-02)" |
| DC-03 | Fixed | The generated Zig is what `serve` and `build` compile. `lynz build` makes `dist/app`. `lynz compile` prints the Zig that is really used, and docs/cli.md and standalone.md describe it. | src/compiler/project.zig, src/cli/cli.zig, build.zig, docs/cli.md, docs/standalone.md | `zig build examples` (5 apps); `tests/lynz_test.zig` imports the generated app |
| DC-04 | Fixed | Handlers are parsed as Zig and translated: loops, typed locals, casts, tuple swaps, multi-value assignment, `catch`, labels, and JS-reserved names renamed. Anything else is `LYNZ012` at its line. Each island's script is a separate `<script>`. | src/compiler/zexpr.zig, src/compiler/codegen.zig, src/core/page.zig, tests/js/fake-browser.js | "Zig statements become JavaScript: loops, typed locals, captures, labels, destructuring (DC-04)"; "what the browser can't do is an error with its line, never code that does something else (DC-04, DC-05, DC-13)"; scenarios `lists`, `isolated` |
| DC-05 | Fixed | `std.mem.*`, `std.fmt.parseInt/parseFloat/allocPrint`, `std.ascii.*`, `std.math.*`, `lyn.<helper>`, `formatNumber`, `zIndex*` and `isAllowed` become `__pe.zig` helpers, and the page carries the helpers it uses. A browser helper used in markup (which renders on the server first) is `LYNZ013`. | src/compiler/zexpr.zig, src/compiler/codegen.zig, runtime/zig.js (`parseIntStrict`, `parseFloatStrict`, `eqlIgnoreCase`, `concatAll`) | scenario `lists`; codegen cases "browser helper" |
| DC-06 | Fixed | A bare `parseInt`/`parseFloat` is the `lyn` helper (`""` and `"12abc"` give 0), never JS's own. A call to any other name the file doesn't have is `LYNZ012`. The docs' Counter uses `lyn.parseInt`. | src/compiler/zexpr.zig, docs/components.md | scenario `counter`; codegen case "not a function of this project" |
| DC-07 | Fixed | `<Badge label="New" />` calls `Badge` from any file of the project: arguments by parameter name, `children`, and `permission=`. The UI Kit's DataTable template used a JS ternary; it now uses Zig. | src/compiler/codegen.zig, src/ui/uikit.zig | scenario `shop`; "the project lynz new writes passes lynz check, and the UI kit's components too (DC-07)"; "the UI Kit's DataTable in the fixture is the one lynz ui:add writes" |
| DC-08 | Fixed | In `pages/`, a file with no `//lyn:route` is a page only if it has exactly one pub component. Several pub components is `LYNZ010`, and so is a route two files claim (including inferred routes). A non-pub component is a helper. docs/snippets.md recipe 1 is fixed. | src/compiler/project.zig, docs/pages.md, docs/snippets.md | "a page file's routes: its one pub component, several are LYNZ010, as are two routes alike (DC-08)" |
| DC-09 | Fixed | `{lyn.map(items, (it) => <li key={it.id}>…</li>)}` and `{if (c) <p/> else <p/>}` render on the server. When they read state, they are also re-rendered in the browser as blocks. | src/compiler/codegen.zig, docs/components.md | "lists and ifs that read state are rendered by the browser, with their handlers; components are called with their props"; scenario `lists` |
| DC-10 | Fixed | Page parameters come from the route, then the query, by name, parsed as their type. A missing or invalid one is a 400. `*lyn.Request`, `std.mem.Allocator` and `lyn.UploadedFile` are injected. Browser code reads server values as `__p.name` (props), never as a global. | src/lynz/lynz.zig (`callWithRequest`, `param`), src/compiler/codegen.zig, docs/pages.md | scenario `item` |
| DC-11 | Fixed | `lyn.state(v)` takes any Zig value; it is encoded by `rpc.encodeValue` and escaped for the script element. | src/lynz/lynz.zig, src/compiler/codegen.zig | scenarios `lists`, `hostile` |
| DC-12 | Fixed | A Layout with `lyn.context` is an island. Pages wrap their content in `<lyn-slot data-pe-slot="Layout">`, and the context is shared with the page's islands. | src/lynz/lynz.zig (`renderPage`), src/compiler/codegen.zig | scenario `item` (the layout's badge follows the page) |
| DC-13 | Doc fixed | `lyn.call` is not supported: `LYNZ013` names the alternative. docs/uploads-and-storage.md now shows a form posting to a `//lyn:route POST` endpoint with `lyn.UploadedFile`. Upload progress is left open (see below). | src/compiler/codegen.zig, docs/uploads-and-storage.md | codegen case "lyn.call" |
| DC-14 | Fixed | The generator walks the source skipping strings, multiline strings and comments, so a string never becomes markup. | src/compiler/codegen.zig | scenario `hostile` |
| DC-15 | Fixed | `lyn.liveChannel("ch", initial)` keeps its initial value. `lyn.live("ch", load())` takes the channel first (the one-argument form is `LYNZ013`). Found on the way: `GET /_lyn/live` answered only `versions`, while the runtime reads `cursor` and `events`. It now answers those too, so live values refresh. | src/compiler/codegen.zig, src/live/live.zig | scenario `live`; "a live poll answers what the browser runtime reads: cursor and the channels changed since it" |
| DC-16 | Fixed | Server and browser write values the same way. Numbers use Zig's `{d}` (shortest digits, no exponent, `nan`/`inf`/`-0`). Bools and null show nothing. Lists are joined. Hydration doesn't change the text. | src/lynz/lynz.zig (`show`), runtime/lyn.js (`formatFloat`) | "values in markup are shown as the browser shows them (DC-16)"; parity "numbers in markup: the browser's text is the server's {d} text (DC-16)"; scenario `lists` |
| DC-17 | Fixed | Rendering is limited to depth 1,000: `error.RenderTooDeep` gives a 500 for that request, and the server keeps running. | src/core/node.zig, docs/limits.md | "a tree nested deeper than max_render_depth fails that render, never the process (DC-17)"; "a page that nests too deep fails with 500 and the server keeps serving (DC-17)" |
| DC-18 | Fixed | Text from expressions is never written into an executable `<script>`. JSON scripts and `<style>` escape what could end them. `<plaintext>` is never rendered. | src/core/node.zig, docs/components.md | "text in raw-text elements never runs and can't end them (DC-18)" |
| DC-19 | Fixed | A `srcset` candidate split by whitespace is checked whole. The server and the browser apply the same rule. | src/core/node.zig, runtime (port parts) | "srcset: a candidate split by whitespace is checked whole too (DC-19)"; parity "srcset: …" |
| DC-20 | Fixed | `req.query` documents that it returns the last value. `req.queryAll(allocator, key)` returns every value. | src/http/request.zig, docs/endpoints.md | "repeated query keys: query gives the last value, queryAll gives every one (DC-20)" |
| DC-21 | Doc fixed | Documented: the `build.zig.zon` dependency and module name (Step 0 of standalone.md), the middleware signature, and a session middleware that sets `req.user_id` (tested). `.lynz` projects get the `bootstrap` setup hook. | docs/standalone.md, docs/auth-and-middleware.md, docs/projects.md, src/lynz/serve.zig (`Setup`) | "docs: a session middleware sets req.user_id, so auth_required routes let the user in (DC-21)"; manual: the projects.md setup under `lynz serve` |
| DC-22 | Fixed | `Accept: application/json` gets `{"error":"Not Found"}` even when the app has a custom NotFound page. | src/http/app.zig | "API clients get the JSON 404 even when the app has its own NotFound page (DC-22)" |
| DC-23 | Fixed | The browser's `parseFloat` accepts hex floats and `_`. `jsonStringify` writes `-0`. `urlDecode` decodes as `req.query` does. | runtime/zig.js, docs/zig-in-the-browser.md | parity "parseFloat: hexadecimal and underscores…", "jsonStringify: -0 as std.json writes it…", "urlDecode: + and valid %XX…" |
| DC-24 | Fixed | A lone surrogate is sent as U+FFFD, so the RPC body is valid JSON. | runtime (port parts), src/http/rpc.zig | parity "an RPC body with lone surrogates: U+FFFD, valid JSON" |
| DC-25 | Fixed | `encodeValue` writes invalid UTF-8 as U+FFFD (never a byte array) and NaN/±inf as null. It is used for RPC results, `Response.jsonValue` and island state. | src/http/rpc.zig, src/http/response.zig | "encodeValue: invalid UTF-8 as U+FFFD, NaN and inf as null, numbers kept (DC-25)" |
| DC-26 | Fixed | `POST /_lyn/rpc` accepts `{"batch":[…]}` (100 calls at most). | src/http/rpc.zig | "a {\"batch\": [...]} request calls each function and lists each result (DC-26)" |
| DC-27 | Fixed | `email` refuses control characters; `date` refuses days that don't exist. | src/validation/validator.zig | "email refuses control characters and odd shapes, date refuses days that don't exist (DC-27)" |
| DC-28 | Fixed | `lynz check` runs the code generator, so everything the browser can't run is `LYNZ012`/`LYNZ013` before anything is served. The DC-28 page now passes: the loop is translated, the state is valid, and the `if` renders. | src/compiler/project.zig, src/compiler/codegen.zig | "what can't run in the browser is an error at its position, never JavaScript (DC-04, DC-05, DC-28)"; codegen error cases |
| DC-29 | Doc fixed | In the object form of `sources`, the key is the folder (as in Lyn PHP); this is documented. `lynz new` now writes `"sources": "ui"`. | src/compiler/project.zig, src/cli/cli.zig, docs/projects.md | "lyn.json sources: a string is the folder, in an object the key is (DC-29)" |
| DC-30 | Doc fixed | docs/limits.md, README.md and llms.txt now list the request header limits: 100 headers and 16 KiB, then 431. | docs/limits.md, README.md, llms.txt | (documentation) |

**Counts:** 26 Fixed, 4 Doc fixed (DC-13, DC-21, DC-29, DC-30), 0 Not a bug, 0 Left open as a whole. The parts that are still open are listed under Left open.

Everything a doc promised and the code didn't do is now either done, made a compile error, or written out of the docs. The docs fork checked every `.lynz` snippet in docs/ (26 blocks) with `lynz check`, and built each one that passes.

## Upgrade notes

**The `lynz` commands**

- **`lynz serve` builds and runs your Zig.**
  - It needs the lyn-zig sources: either `LYN_ZIG_ROOT`, or the checkout whose `zig-out/bin/lynz` you run. It needs `zig` on `PATH` (or `ZIG`).
  - The first build compiles lyn-zig, so it takes a while. Later builds take seconds.
  - New files are picked up without a restart.
  - A change that doesn't build leaves the last build running, and its pages show the errors (500).
  - `.lyn-demo.db` is no longer written. `lyn.demo` stays as a library.
- **`lynz build`** writes `<out>/app` (ReleaseSafe; set it with `--optimize`). Run it in the project folder. `--static` is gone and is now an error.
- **`lynz compile`**
  - `lynz compile <file.lynz>` prints the generated Zig. An island's JS is the `.js` of its `lyn.lynz.IslandDef`. `--out-js` is gone.
  - `lynz compile <dir>` and `lynz cache` write `<cache>/app/`, not `<cache>/gen/`. They take `--app-out <dir>` and `--lyn-root <dir>`.
- **`lynz list`** shows only the server functions that browser code calls.
- **`lynz split:plan`** says that the app doesn't split yet.

**Rules that are now enforced**

- **Only server functions called from browser code (or `lyn.live`) are reachable over RPC.** Two files may not both define a browser-called server function of the same name.
- **New compile errors** (each points at the line):
  - `lyn.live(load())` must be written `lyn.live("channel", load())`.
  - `lyn.call` is `LYNZ013`.
  - Untranslatable browser code is `LYNZ012`.
  - A call to a name the file doesn't have (`alert(...)`, a JS global) is `LYNZ012`.
  - A browser helper in markup is `LYNZ013`.
  - A page file with several pub components and no `//lyn:route` is `LYNZ010`.
  - Props that depend on state are `LYNZ013`.

**What pages and the browser get**

- **Numbers in browser text** use Zig's `{d}` form (`0.30000000000000004`, `1000000000000000000000`, `nan`, `inf`), as on the server. The old form was PHP's (`0.3`, `1.0E+21`, `NAN`).
  - Integers past 2^53 can't be exact in the browser (JSON numbers); they stay numbers. This is documented.
- **Pages:**
  - Each island's script is its own `<script data-lyn-components>`.
  - With a layout, the page sits in `<lyn-slot data-pe-slot="Layout">`.
  - `<select value=...>` renders no `value` attribute; it marks the matching `<option selected>` instead.
- **`GET /_lyn/live`** now returns `cursor` and `events` alongside `versions`.

**Zig API changes**

- Removed: `lyn.compiler.CompileResult.zig_code`/`js_code` and `lyn.compiler.lowerZigExprToJs` (use `lyn.codegen.generate` / `lyn.codegen.exprToJs`); `lyn.cli.DevPageCtx`, `lyn.cli.renderDevPage` and `lyn.cli.detectStylesheetHref` (now `lyn.lynz.serve.detectStylesheetHref(allocator, io, dir, public_dir)`).
- New: `lyn.lynz` (the generated code's support), `lyn.lynz.serve` (the app's server, `Setup`, `live()`), `lyn.codegen` and `lyn.zexpr`.

**Projects and examples**

- **`lynz new`** writes `"sources": "ui"`, ignores `dist/` instead of `.lyn-demo.db*`, and has a page whose server function returns a greeting it shows.
- **Examples:**
  - site: `siteAddToCart` lives once, in `ui/api/shop.lynz`, and counts the cart.
  - kanban: uses `lyn.live("tasks", doingCount())` and no longer uses `lyn.call`.

**From the library fork** (details in its commits)

- Rendering stops at depth 1,000 (`error.RenderTooDeep`, 500).
- Script text from expressions is never written.
- `<plaintext>` is never rendered.
- JSON:
  - non-JSON bodies get a 400;
  - with `Accept: json` every 404 is JSON;
  - RPC accepts `{"batch":[…]}`;
  - `encodeValue` writes U+FFFD for invalid UTF-8 and null for NaN/inf.
- The validator refuses control characters in emails and dates that don't exist.

## Needs a shared runtime change

- **`runtime/nav.js` `runScript` and `runtime/hmr.js` line 229: run each component script in its own `try`/`catch`** (or report the error and go on to the next script). On a first load, the browser runs each `<script data-lyn-components>` separately, so in Lyn Zig one island that throws no longer stops the others (decision 2). After an SPA navigation (`nav.js` line 213) or a hot reload (`hmr.js` line 229), the scripts run one after another in a loop, and an exception from one stops the loop. The islands after it are left without handlers.
- (Not checked, and Lyn Zig can't reach it.) `blocks.js` `__pe.h` creates an element of any tag name it is given, including `script` and `style`. `lynz` only passes literal tag names from markup, so nothing here depends on it. A port that passes tag names from data at runtime would need a check there.

## Left open

- **`lyn.call`** (calls with progress, uploads from browser code) is not supported. It is a `LYNZ013` error, and the docs show a form plus an endpoint instead.
- **`//lyn:service` splitting** is not wired into the app that `serve`/`build` make: it has no `--service` and doesn't read `LYN_SPLIT_SERVICES`. `split:plan` says so, and so does docs/microservices.md.
- **The `pages` key of lyn.json** is read but not used: pages are always `<sources>/pages/`. This is documented.
- **A relative `@import("../x.zig")` in a `.lynz` file** passes `check` but doesn't build: the generated file lives in `.lyn-cache/app/gen/`. Import through the setup file (`@import("bootstrap")`) instead. This is documented.
- **Endpoints and server functions get no `std.Io` injected.** Keep `s.io` from the setup. This is documented.
- **`lynz serve` watches the setup file, but not the files it imports.** This is documented.
- **An inline anonymous struct type** in `lyn.state([_]struct{…}{…})` is `LYNZ013`. A named struct type works, and the docs use one.
- **Before the first successful build**, `lynz serve` serves nothing: the errors appear only in the terminal.
- **Building apps needs a lyn-zig source checkout** (`LYN_ZIG_ROOT`). A `lynz` binary without its sources can check projects but can't build them.
- **Zig's column numbers** for lines that contain markup are approximate. Line numbers are exact.
- **Not run in a real browser.** Browser behaviour was tested in Node with the fake DOM (`tests/js`) and by `curl` against the running apps. Not tried on Windows: the parent-death pipe, process restarts and path mapping were tested on macOS only.
