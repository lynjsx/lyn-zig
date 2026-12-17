# Components, State & Server Functions

## What You'll Learn

This guide explains the heart of Lyn-Zig: writing `.lynz` components. By the end, you will understand:

1. How Lyn-Zig distinguishes **Components** from **Server Functions (RPCs)** in the same file.
2. Why static components ship **0 bytes of JavaScript** and how interactive **islands** hydrate.
3. All five reactive primitives (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`, `lyn.call`).
4. Event handlers, HTML5 drag-and-drop, XSS escaping, URL sanitization (`safeUrl`), trusted `html={...}`, and `permission="..."` gating.
5. Every compiler diagnostic (`LYNZ001`, `LYNZ002`, `LYNZ003`, `LYNZ004`, `LYNZ010`, `LYNZ011`) and how to fix it.

### Plain-English Glossary

| Term | Plain-English Meaning |
| --- | --- |
| **Component** | A top-level `pub fn` in a `.lynz` file that returns `lyn.Node` (or starts with an uppercase letter). You render it like an HTML tag: `<Badge label="New" />`. |
| **JSX** | HTML-like markup embedded inside Zig (`return (<h1>Hello {name}</h1>);`). The compiler translates it into `lyn.node.el(...)` calls. |
| **Prop** | An input parameter passed to a component (`<Badge label="New" />` compiles to `Badge(.{ .label = "New" })`). |
| **State** | A reactive variable declared with `var x = lyn.state(initial);`. Changing it in an event handler automatically updates the DOM in the browser. |
| **Island** | An interactive component rendered inside HTML with hydration markers (`data-lyn` / `data-pe-id`). Static parts of the page never download island JS. |
| **SSR (Server-Side Rendering)** | Running your Zig component on the server first so the browser gets complete, readable HTML immediately. |
| **Hydration** | The moment the tiny browser runtime reads the initial JSON state and attaches your compiled event handlers to existing DOM nodes. |
| **Server Function (RPC)** | A normal non-component `pub fn` called inside a browser event handler. The compiler automatically sends it over `POST /_lyn/rpc`. |

---

## Step 1: Static Components (0 Bytes of JavaScript)

Any component that uses **no** reactive hooks (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`, `lyn.call`) and **no** event handlers (`onClick`, `onInput`, etc.) is compiled as pure Zig SSR with **0 bytes of JavaScript**:

```zig
// ui/components/CourseCard.lynz
const lyn = @import("lyn");

pub fn CourseCard(code: []const u8, title: []const u8, credits: []const u8) lyn.Node {
    return (
        <article class="card">
            <span class="badge">{code}</span>
            <h2>{title}</h2>
            <p>Credits: {credits}</p>
        </article>
    );
}
```

### JSX Rules in `.lynz`

- **Multi-line markup**: Wrap JSX in parentheses: `return ( <article>...</article> );`.
- **Dynamic text**: Write `{expr}` inside tags. The renderer (`src/core/node.zig`) escapes `&`, `<`, `>`, `"`, and `'` automatically.
- **Attributes**: Accept quoted strings (`class="card"`), Zig expressions (`value={draft}`), or boolean shorthands (`<button disabled>`).
- **`className` and `htmlFor`**: Both standard HTML (`class`, `for`) and React-style (`className`, `htmlFor`) work identically on SSR.
- **Void HTML elements**: `<input>`, `<br>`, `<hr>`, `<img>`, `<meta>`, `<link>`, `<source>`, `<wbr>`, `<area>`, `<base>`, `<col>`, `<embed>`, `<param>`, `<track>` automatically self-close even without `/>`.
- **Fragments**: Group sibling elements without adding an extra wrapper `<div>` using `<>...</>` (compiles to `lyn.node.fragment(&.{...})`).
- **Comments inside JSX**: Use `{/* comment */}` or `<!-- comment -->`; both are stripped cleanly by `JsxParser`.

---

## Step 2: Interactive State with `lyn.state()`

To make a component interactive, declare reactive state at the **top level** of the component body and update it inside `on<Event>` handlers:

```zig
// ui/pages/counter.lynz
const lyn = @import("lyn");

//lyn:route GET /counter
pub fn Counter() lyn.Node {
    var count = lyn.state(0);
    var step = lyn.state(1);

    return (
        <main class="card">
            <h1>Interactive Counter</h1>
            <p>Current value: <strong>{count}</strong></p>
            <label>
                Step size:
                <input
                    type="number"
                    value={step}
                    onInput={(e) => step = parseInt(e.target.value, 10)}
                />
            </label>
            <div class="toolbar">
                <button onClick={() => count = @max(0, count - step)}>-</button>
                <button onClick={() => count += step}>+</button>
                <button onClick={() => count = 0}>Reset</button>
            </div>
        </main>
    );
}
```

Notice `@max(0, count - step)`: the compiler automatically lowers Zig's `@max(...)` and `@min(...)` builtins into browser-compatible helpers (`__pe.zig.max` / `Math.max`). You stay in familiar Zig syntax without writing manual DOM queries.

---

## Step 3: Zero-`async`/`await` Server Functions (RPC)

In a `.lynz` file, any top-level `pub fn` that does **not** return `lyn.Node` is a regular Zig server function.

When you call that function inside a browser event handler (`onClick`, `onSubmit`, `onDrop`, etc.):

1. The compiler detects the call in `scanExprForHelpersAndRpcs`.
2. It registers the function name as a **Server RPC** (`result.server_rpcs`).
3. It rewrites the browser handler expression into `(await __lyn.rpc("fnName", [...]))` (and in dev mode `await __lyn.callServer("fnName", [...])`).
4. On click, the browser sends `POST /_lyn/rpc` with header `X-Lyn-Rpc: 1` and JSON body `{"fn":"fnName","args":[...]}`.
5. The server verifies CSRF/same-origin, checks that `args` is a JSON array (`400` otherwise), checks `//lyn:ratelimit`, `//lyn:auth`, and `//lyn:permission`, runs the `//lyn:middleware` middlewares, executes the Zig function, and returns `{"ok":true,"result":...}`. An ability or permission check needs a guard registered with `app.rpc.setGuard(...)`; without one the call is denied (see [Auth & Middleware](auth-and-middleware.md)).

```zig
// ui/pages/tasks.lynz
const lyn = @import("lyn");

// Server function: runs ONLY on the Zig server
//lyn:permission tasks.create label="Create Tasks" group="Tasks"
//lyn:ratelimit 30 60
pub fn createTask(title: []const u8, priority: []const u8) ![]const u8 {
    _ = priority;
    return title;
}

//lyn:route GET /tasks
pub fn TasksPage() lyn.Node {
    var draft = lyn.state("");
    var priority = lyn.state("medium");
    var lastAdded = lyn.state("None yet");
    var total = lyn.state(0);

    return (
        <section class="card">
            <h1>Sprint Tasks ({total})</h1>
            <input
                value={draft}
                onInput={(e) => draft = e.target.value}
                placeholder="Describe a task..."
            />
            <select value={priority} onChange={(e) => priority = e.target.value}>
                <option value="high">High</option>
                <option value="medium">Medium</option>
                <option value="low">Low</option>
            </select>
            <button
                permission="tasks.create"
                onClick={() => { lastAdded = createTask(draft, priority); total += 1; draft = ""; }}
            >
                Add Task
            </button>
            <p>Last saved on server: <strong>{lastAdded}</strong></p>
        </section>
    );
}
```

### Handling RPC Errors

When implementing an `RpcHandlerFn` in Zig (`src/http/rpc.zig`), return `.err` to send a structured error status (such as HTTP `422`) and field-level error JSON back to the browser:

```zig
return .{
    .err = .{
        .status = 422,
        .message = "Validation failed",
        .fields_json = "{\"title\":\"title is required\"}",
    },
};
```

---

### Checking Arguments in Hand-Written RPC Handlers (`lyn.rpc.decodeArgs`)

When you register an RPC handler yourself in a standalone Zig binary, the arguments arrive as untrusted JSON. Don't convert them by hand (`@intFromFloat` on `1e300` crashes the server). Describe the parameters as a struct and let `lyn.rpc.decodeArgs` check them:

```zig
fn addToCartRpc(_: ?*anyopaque, allocator: std.mem.Allocator, _: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    // args[0] -> sku, args[1] -> qty (optional fields may be missing or null)
    const Args = struct { sku: []const u8, qty: ?u32 };
    const a = lyn.rpc.decodeArgs(Args, args) catch |err| switch (err) {
        error.InvalidArguments => return .{ .err = .{ .status = 422, .message = "Invalid arguments" } },
        else => return err,
    };
    return .{ .ok_json = try std.fmt.allocPrint(allocator, "{d}", .{a.qty orelse 1}) };
}
```

`decodeArgs` returns `error.InvalidArguments` for a wrong type, a missing required argument, too many arguments, an integer out of range, or a float with a fraction (`1.5`) for an integer field. It never truncates and never panics. Strings point into the parsed request body.

---

## Step 4: All Five Reactive Primitives

Every reactive primitive must be declared at the **top level** of a component function (brace nesting depth `1`):

| Primitive | Browser Runtime Module Enabled | Purpose |
| --- | --- | --- |
| `var x = lyn.state(init);` | Core (`lyn.js`) | Local island state (JSON-serializable scalars, arrays, objects). |
| `var c = lyn.context("key", init);` | `context.js` | Shared state synchronized across every island on the page (see [Shared Context](context.md)). |
| `var rows = lyn.live(listRows());` | `live.js` + `server.js` | Auto-tracked live subscription that refreshes when watched SQLite tables change (see [Realtime `live()`](live.md)). |
| `var job = lyn.liveChannel("job:1", init);` | `live.js` + `server.js` | Explicit subscription to a named live channel on `LiveHub`. |
| `var up = lyn.call("/api/upload", .{ .method = "POST", .lazy = true });` | `call.js` | Reactive wrapper for external REST APIs, browser Promises, and multipart file uploads with live `0`–`100%` `$progress`, race protection, and abort-on-unmount. |

---

## Step 5: Event Handlers & HTML5 Drag-and-Drop

Any attribute starting with `on` followed by an uppercase letter (`onClick`, `onInput`, `onChange`, `onSubmit`, `onKeyDown`, `onScroll`, `onDragStart`, `onDragOver`, `onDrop`, `onMount`) is recognized by `JsxAttr.isEventHandler()`.

- During SSR (`src/core/node.zig`), event attributes are automatically stripped so no inline `onclick="..."` leaks into HTML. More generally, SSR never renders any attribute whose name starts with `on` (in any case), `srcdoc`, or a name with characters outside `A-Z a-z 0-9 _ : . -`, even if the attribute comes from data. The browser runtime (`runtime/lyn.js`) applies the same rule.
- During browser hydration, the compiled handler attaches cleanly to the element.

Here is an HTML5 Drag-and-Drop example modeled directly on `examples/taskboard/ui/pages/index.lynz`:

```zig
const lyn = @import("lyn");

pub fn moveTask(task_id: i64, col: []const u8) ![]const u8 {
    _ = task_id;
    return col;
}

//lyn:route GET /board
pub fn Board() lyn.Node {
    var statusMsg = lyn.state("Drag a card to In Progress");

    return (
        <section class="board">
            <div class="column" onDragOver={(e) => e.preventDefault()} onDrop={() => statusMsg = moveTask(1, "todo")}>
                <h2>To Do</h2>
                <article class="task-card" draggable="true" onDragStart={() => statusMsg = "Dragging task #1..."}>
                    <strong>Write unit tests</strong>
                </article>
            </div>
            <div class="column" onDragOver={(e) => e.preventDefault()} onDrop={() => statusMsg = moveTask(1, "doing")}>
                <h2>In Progress</h2>
                <p>{statusMsg}</p>
            </div>
        </section>
    );
}
```

---

## Step 6: XSS Escaping, `safeUrl()`, Trusted `html={...}`, and `permission="..."`

Security is built into `src/core/node.zig` and `runtime/lyn.js` identically:

1. **Text Escaping**: `{expr}` escapes `&`, `<`, `>`, `"`, and `'`. User-submitted strings like `<script>alert(1)</script>` render safely as visible text.
2. **URL Sanitization (`safeUrlFor`)**: Attributes `href`, `xlink:href`, `src`, `action`, `formaction`, `poster`, `cite`, `data`, and `srcset` only allow relative paths, `http:`, `https:`, `mailto:`, `tel:`, `sms:`, and `blob:`. `data:image/*` is allowed **only** on image attributes (`src`, `poster`, `srcset`): an `href="data:image/svg+xml,..."` link could run script, so it is refused. In `srcset`, every candidate URL is checked, and one bad candidate blanks the whole list. Dangerous schemes like `javascript:alert(1)`, `vbscript:`, and `data:text/html` are rewritten to `about:blank` on both server and client. In your own Zig code, call `lyn.node.safeUrlFor(allocator, url, "href")` (the older `lyn.node.safeUrl` behaves like an image `src`).
3. **Trusted Raw HTML (`html={...}`)**: When rendering pre-sanitized HTML (such as compiled Markdown), pass it via `html={trustedHtml}` on an **empty** element:

```zig
<div class="prose" html={trustedHtml}></div>
```

   Lyn does not sanitize this HTML: do that first when it comes from users. The element gets a `data-pe-html` attribute, so islands and Lyn's own `data-pe-*` attributes inside it are ignored. `lyn.node.rawHtml` in Zig code has no such element: use it only for markup that you rendered yourself.

4. **Declarative RBAC (`permission="..."`)**: Attach `permission="key"` to any HTML element or component tag:

```zig
<button permission="tasks.delete" onClick={() => deleteTask(1)}>Delete</button>
<BillingPanel permission="billing.view" />
```

The compiler auto-discovers every `permission="..."` key, `isAllowed("key")` / `is_allowed("key")` call, and `//lyn:permission` directive so they appear immediately in `/_lyn/admin#rbac`. During SSR, `lyn.node.renderWithPermissions` omits unauthorized elements completely and **never emits** `permission="..."` into the HTML DOM. On a component tag the key is checked too: without it the component is not rendered at all. `lyn.node.render` knows no permissions, so it leaves gated content out; use `renderWithPermissions`.

A tag name from data that isn't a plain name renders nothing, and neither does an element whose `permission` is not a string.

---

## Where Does Each Line Run?

| Syntax / Construct | Runs On | Notes |
| --- | --- | --- |
| `pub fn Foo() lyn.Node` (no state, no events) | Native Zig SSR only | 0 bytes of component JS emitted. |
| `pub fn bar(...) !T` (never called from events) | Native Zig Server only | Private helper; not exposed over HTTP. |
| `pub fn bar(...) !T` (called from `onClick`, etc.) | Native Zig Server via `POST /_lyn/rpc` | Automatically CSRF-guarded (`X-Lyn-Rpc: 1` + same-origin). |
| `onClick={() => ...}` / `onInput={(e) => ...}` | Compiled Browser JS | Lowered by `lowerZigExprToJs`; `@min`/`@max`/`isAllowed` map to `__pe.zig.*`. |
| `lyn.node.safeUrlFor` & `escapeHtml` | Both Native Zig SSR and Browser JS | Identical escaping, attribute and URL filtering rules on both sides. |

### What Reaches the Browser (Security)

- Server function implementations never leave your Zig binary.
- `permission="..."` attributes are stripped during SSR and never appear in the rendered DOM.
- `lyn.rpc.ServerRegistry` enforces a 1 MiB body cap (`max_body_bytes`; the HTTP server answers `413` before reading a bigger body), rejects non-POST methods (`405`), requires `X-Lyn-Rpc: 1` or `Authorization: Bearer <token of 16+ characters>` (`403`), verifies same-origin unless a Bearer token is present (`403`), requires `args` to be an array (`400`), and hides `admin_only` RPCs as `404`.
- Store only JSON-serializable, user-safe data in `lyn.state()`. Never initialize `lyn.state()` with database passwords, secret tokens, or private fields of other users.

---

## Compiler Diagnostics Reference (`LYNZ001`–`LYNZ011`)

Every diagnostic emitted by `src/compiler/jsx_parser.zig`, `src/compiler/compiler.zig`, and `src/compiler/project.zig`:

| Code | Severity | Exact Cause | How to Fix |
| --- | --- | --- | --- |
| `LYNZ001` | Error | JSX syntax error: unclosed tag, mismatched closing tag (`<div></span>`), invalid attribute, or unterminated string/`{...}` expression. | Match opening and closing tag names, close quotes/braces, and wrap multi-line JSX in `( ... )`. |
| `LYNZ002` | Error | Element with `html={...}` also contains child elements or text. | Remove all children inside the element: `<div html={trusted}></div>`. |
| `LYNZ003` | Error | Reactive declaration (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`, `lyn.call`) nested inside `if`, `for`, `while`, or an inner `{ ... }` block. | Move the declaration to the top level of the component function body. |
| `LYNZ004` | Error | Empty `permission=""` attribute on a JSX tag. | Provide a non-empty permission key such as `permission="tasks.view"` or remove the attribute. |
| `LYNZ010` | Error | Duplicate `//lyn:route` (`METHOD + path`) registered in two places in the project. | Remove or rename one of the conflicting routes; run `lynz list` to locate both files. |
| `LYNZ011` | Error | A `//lyn:` directive that would not do what it says: misspelled, not directly above a `pub fn`, given twice, with options it doesn't have, a second enforced `//lyn:permission`, or a guard on a component that has no route. | Follow the message. `lynz serve` refuses to start in production while one is left, because a guard would be missing. |

---

## Common Mistakes & Troubleshooting

### 1. Triggering `LYNZ002` with whitespace or children inside `html={...}`

```zig
// WRONG: triggers LYNZ002
<div html={renderedMarkdown}><p>Loading...</p></div>

// CORRECT: empty body
<div html={renderedMarkdown}></div>
```

### 2. Triggering `LYNZ003` by calling `lyn.state()` inside a branch

```zig
// WRONG: depth > 1 inside component triggers LYNZ003
pub fn Profile(logged_in: bool) lyn.Node {
    if (logged_in) {
        var editing = lyn.state(false);
    }
    return (<section>Profile</section>);
}

// CORRECT: declare at top level, use conditionally in markup/handlers
pub fn Profile(logged_in: bool) lyn.Node {
    var editing = lyn.state(false);
    _ = logged_in;
    return (<section><button onClick={() => editing = !editing}>Toggle</button></section>);
}
```

### 3. Triggering `LYNZ001` with a Zig `<` comparison adjacent to JSX

`JsxParser.looksLikeJsxStart` checks whether `<` follows `(`, `=`, `?`, `:`, `,`, `[`, `{`, `|`, `>`, `return`, or `else` and is immediately followed by `>` or a letter. Keep spaces around numeric comparisons (`if (a < b)`) and wrap JSX in parentheses (`return (<p>Hi</p>);`) so the parser is never confused.

### 4. Expecting a server helper to be callable from another `.lynz` file's event handler

The compiler checks local non-component `pub fn` declarations in the same `.lynz` file when auto-generating RPC calls. Put shared backend logic in a plain `.zig` module imported by your server functions, and expose thin RPC entrypoints in the `.lynz` file (or register them explicitly on `app.rpc`).

---

## Try It Yourself

1. Create `ui/pages/mood.lynz` with a `lyn.state("focused")` variable, three buttons (`Focused`, `Curious`, `Tired`), and a server function `pub fn logMood(mood: []const u8) ![]const u8 { return mood; }`.
2. Intentionally nest `var broken = lyn.state(0);` inside an `if (true) { ... }` block and run `./bin/lynz check` to see `LYNZ003` with exact `line:col` and hint.
3. Move it back to the top level, add `<button permission="mood.reset" onClick={() => mood = "focused"}>Reset</button>`, and run `./bin/lynz list` to see both the `logMood` RPC and the `mood.reset` Permission Object auto-discovered.

## Next Steps

- [Zig in the Browser (`__pe.zig.*`)](zig-in-the-browser.md) — see every Zig helper that compiles to browser JS.
- [Pages, Layouts & SPA Navigation](pages.md) — organize components into URLs and shared layouts.
- [Shared Context & Access Policies](context.md) — share reactive state across multiple islands safely.
- [UI Components & Z-Index](ui-components.md) — add prebuilt `DataTable`, `Modal`, and `CrudPanel` components.
