# Components, State & Server Functions

## What You'll Learn

This guide explains the heart of Lyn-Zig: writing `.lynz` components. By the end, you will understand:

1. How Lyn-Zig distinguishes **Components** from **Server Functions (RPCs)** in the same file.
2. Why static components ship **0 bytes of JavaScript** and how interactive **islands** hydrate.
3. Components from other files, lists and conditionals in markup, and how values are shown.
4. The four reactive primitives (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`).
5. Event handlers, HTML5 drag-and-drop, XSS escaping, URL sanitization (`safeUrl`), trusted `html={...}`, and `permission="..."` gating.
6. Conditions: values and returns that depend on state, and what the server keeps to itself.
7. Every compiler diagnostic (`LYNZ001`–`LYNZ004`, `LYNZ010`–`LYNZ014`) and how to fix it.

### Plain-English Glossary

| Term | Plain-English Meaning |
| --- | --- |
| **Component** | A top-level `pub fn` in a `.lynz` file that returns `lyn.Node`. You render it like an HTML tag: `<Badge label="New" />`. |
| **JSX** | HTML-like markup embedded inside Zig (`return (<h1>Hello {name}</h1>);`). The compiler translates it into `lyn.node.el(...)` calls. |
| **Prop** | A parameter of a component, given as an attribute of the same name: `<Badge label="New" />` calls `Badge("New")`. |
| **State** | A reactive variable declared with `var x = lyn.state(initial);`. Changing it in an event handler automatically updates the DOM in the browser. State that the component body itself gives a value is [computed](#state-that-the-component-computes). |
| **Island** | An interactive component rendered inside HTML with hydration markers (`data-lyn` / `data-pe-id`). Static parts of the page never download island JS. |
| **SSR (Server-Side Rendering)** | Running your Zig component on the server first so the browser gets complete, readable HTML immediately. |
| **Hydration** | The moment the tiny browser runtime reads the initial JSON state and attaches your compiled event handlers to existing DOM nodes. |
| **Server Function (RPC)** | A normal non-component `pub fn` called inside a browser event handler. The compiler automatically sends it over `POST /_lyn/rpc`. |

### From `.lynz` to a Program

`lynz serve` and `lynz build` turn each `.lynz` file into a `.zig` file (`.lyn-cache/app/gen/`): the markup becomes `lyn.node.*` calls, on the same lines, and the browser code of each island (its event handlers, and the markup that changes with state) becomes JavaScript, stored in the generated file. Then `zig build` compiles them with the framework into one program. `lynz compile ui/pages/index.lynz` prints the generated Zig of one file.

Everything else in a `.lynz` file is ordinary Zig, compiled as it is: imports, constants, types and server functions.

---

## Step 1: Static Components (0 Bytes of JavaScript)

Any component that uses **no** reactive hooks (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`) and **no** event handlers (`onClick`, `onInput`, etc.) is compiled as pure Zig SSR with **0 bytes of JavaScript**:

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
- **Strings and comments are code**: markup starts only where code has a `<` that opens a tag. A `"</i><b>bold</b>"` string or a `// <p>` comment is never read as markup.

### Components from Other Files

A component of any `.lynz` file of the project is rendered like a tag. Attributes are its parameters, by name; what is between the tags goes to a `children: lyn.Node` parameter:

```zig
// ui/components/Card.lynz
const lyn = @import("lyn");

pub fn Card(title: []const u8, children: lyn.Node) lyn.Node {
    return (
        <section class="card">
            <h2>{title}</h2>
            {children}
        </section>
    );
}
```

```zig
// ui/pages/welcome.lynz
const lyn = @import("lyn");

//lyn:route GET /welcome
pub fn Welcome() lyn.Node {
    return (
        <main>
            <Card title="Hello">
                <p>Cards can hold any markup.</p>
            </Card>
        </main>
    );
}
```

Each parameter needs its attribute (an optional `?T` parameter may be left out), and an attribute the component has no parameter for is an error. A component tag in an island is rendered by the server: what you pass to it can't depend on the island's state, and you can't pass it an event handler (both `LYNZ013`). Give such a component its own `lyn.state` instead. A component that returns an error union (`!lyn.Node`) passes its error on when the component using it returns `!lyn.Node` too; otherwise it is rendered as nothing when it fails, and the error is logged.

### Lists, Conditionals and Values in Markup

```zig
<ul>{lyn.map(todos, (t) => <li key={t.id}>{t.title}</li>)}</ul>
<ul>{lyn.map(names, (name, i) => <li>{i}: {name}</li>)}</ul>
{if (todos.len == 0) <p>Nothing to do</p> else <p>{todos.len} to do</p>}
<p>{if (total > 0) "positive" else "zero"}</p>
```

- `lyn.map(items, (item) => <markup/>)` renders one piece of markup per item; the function may take the index as a second parameter. Its body is one markup expression (no `{ ... }` block).
- `if (cond) <a/> else <b/>` picks markup; `if (cond) x else y` picks a value. A `switch` does both.
- When these read state, the browser renders them again when the state changes. In a list that the browser renders, component tags are not allowed (`LYNZ013`): write the markup there.
- Give list items a `key={...}` (an id) when the list can change order: the browser then moves the existing rows instead of rewriting them, and an `<input>` in a moved row keeps the focus and its caret.
- Anything else in `{...}` is a Zig expression run by the server, and also by the browser when it reads state or a local computed from state (see [Conditions](#conditions-if)).

Values are shown the same way on the server and in the browser: integers and floats as Zig's `{d}` writes them (`0.30000000000000004`, `-0`, `1e21` as `1000000000000000000000`), strings as they are, `true`/`false` and `null` as nothing, and a list as its items one after the other. A value that doesn't depend on state (a parameter, a constant) is rendered once and never changes in the browser.

On the first load the browser keeps the text the server wrote for a number it would write another way, until that value changes. An `i64` past 2^53 (`9007199254740993`) is held rounded in the browser (`9007199254740992`), so the page keeps showing the server's digits instead of changing on load. `{n}{n}` with `n = 0` stays `00`.

### When Browser Code Fails

Each island runs on its own. When an island's code throws, Lyn reports the error with `console.error` and a `lyn:error` event on `window` (`event.detail` holds `error`, `component` and `where`). The other islands on the page keep working. This applies when:

- an island throws while it registers or on its first render (`where` is `registering` or `hydrating`): it stays as the server rendered it;
- an event handler, a binding or an update throws (`updating`, `updating block N`, ...): the island keeps its last good markup;
- one component's script fails after SPA navigation (`navigating`) or after a hot reload (`hot reload`): the scripts after it still run.

Each island's code is wrapped in `__lyn.guard("Name", ...)`, so a report names its component. To log the errors yourself, listen for them:

```js
window.addEventListener("lyn:error", (e) => console.warn(e.detail.component, e.detail.where, e.detail.error));
```

### Text Inside `<script>` and `<style>`

Text in `<script>` and `<style>` is not ordinary text. In a `<script>` with no type or a JavaScript type, Lyn does not write text from expressions at all, because it would run: put code you wrote yourself in `lyn.node.rawHtml`. To pass data to a script, use `<script type="application/json">{data}</script>`: there `<`, `>`, `&`, U+2028 and U+2029 are written as `\u003c` and so on, so the data can't end the tag. In `<style>`, `<` is written as `\3c `. `<plaintext>` is never rendered. A tree deeper than 1,000 levels fails that render with `error.RenderTooDeep` (a 500).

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
                    onInput={(e) => step = lyn.parseInt(e.target.value, 10)}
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

Notice `@max(0, count - step)`: event handlers are Zig, which the compiler translates to JavaScript (`__pe.zig.max(0, (__s.count - __s.step))`). `lyn.parseInt` is the browser helper for `std.fmt.parseInt(i64, s, 10) catch 0`: an empty or partly numeric input (`""`, `"12abc"`) gives `0`, never `NaN`. What browser code can use is listed in [Zig in the Browser](zig-in-the-browser.md); anything else is a `LYNZ012` error at its line, so a page never gets JavaScript that fails.

---

## Conditions: `if`

An `if` that reads state works the way it reads. Locals computed from state are computed again in the browser when the state changes, with the values assigned in its branches, and so is the markup the component returns:

```zig
pub fn Inbox(messages: []const Message) lyn.Node {
    var unread = lyn.state(@as(i64, 12));
    var open = lyn.state(@as(?i64, null));

    var label: []const u8 = "No messages";
    if (unread > 9) {
        label = "Lots of messages";
    } else if (unread > 0) {
        label = "A few messages";
    }

    if (open) |id| {
        return (<article><button onClick={() => open = null}>Back</button><p>Message {id}</p></article>);
    }
    return (
        <section>
            <h2>{label}</h2>
            <button onClick={() => unread = 0}>Mark as read</button>
            <ul>{lyn.map(messages, (m) => <li key={m.id} onClick={() => open = m.id}>{m.subject}</li>)}</ul>
        </section>
    );
}
```

When `open` changes, the browser renders the markup of the return that now applies, with its handlers, and the same on the way back. What works:

- `if`/`else if`/`else`, with and without braces, nested, and `if (opt) |v|`; `switch` as a statement and as an expression (without a `|capture|`); `orelse`, also `orelse return (...)`.
- `var label: []const u8 = undefined;` assigned in each branch, labeled blocks (`blk: { ... break :blk v; }`), `+=` and the like, `for` and `while` loops that compute a value, and locals computed from other locals.
- Markup in a local: `var panel: lyn.Node = <p>...</p>;` and `panel = <div>...</div>;` in a branch.
- An event handler that reads such a local gets its current value.

The browser runs this code too, so it can only use [what browser code can use](zig-in-the-browser.md#step-3-what-browser-code-can-be). What it can't follow is the error `LYNZ014` at its line, never a value that stays as it was:

| Code that depends on state | Write instead |
| --- | --- |
| A local computed by a function of yours (`const rows = search(query);`) | Call it in the event handler (`rows = search(query)`) and keep the result in a state. |
| A local changed by a call, through a pointer, or one field or item at a time (`list.append(...)`, `fill(&x, n)`, `row.name = ...`) | Give it whole values with `=`. |
| A `return` in a loop or inside an expression, or `return error.X` | Choose with `if`/`else` or `switch` at the top level of the component, and return markup that says what is wrong. |
| After a `return` that depends on state: a `lyn.state` declared there, or a local that only the server can compute | Move it before the first such `if`. |
| A component tag or `{children}` in markup that such a return gives (`LYNZ013`) | Keep it in markup that doesn't change, and put the `if` inside (`{if (open) <p>...</p> else null}`). |

### State That the Component Computes

A `lyn.state` that the component body gives a value works as a local does:

```zig
pub fn Level() lyn.Node {
    var count = lyn.state(0);
    var level = lyn.state("low");
    if (count > 2) {
        level = "high";
    } else {
        level = "low";
    }
    return (<button onClick={() => count += 1}>{count}: {level}</button>);
}
```

`level` has the type of its first value (`[]const u8` here) and follows `count`, as `var level: []const u8 = "low";` would. When nothing it reads is state, the server computes it once and it stays as it is.

An event handler can't change it as well: the next change of `count` would overwrite that. `lynz check` reports `LYNZ012: state variable "level" is computed in the component body and also changed in an event handler` at the line of the handler. Let handlers change one value, and compute a second one from it. The values of `lyn.context`, `lyn.live`, `lyn.liveChannel`, `lyn.liveJob`, `lyn.call` and `lyn.fetch` come from outside the component: the body can't give them a value (`LYNZ014`).

### Branches for Some Visitors Only

The server decides a condition that reads no state. The browser gets the answer, and the page carries nothing that only the other branch reads:

```zig
pub fn Salaries(is_admin: bool) !lyn.Node {
    var open = lyn.state(false);
    if (!is_admin) {
        return (<p onClick={() => open = !open}>{if (open) "Ask your manager for access." else "Not for you"}</p>);
    }
    const rows = try loadSalaries();
    if (open) {
        return (<ul>{lyn.map(rows, (r) => <li key={r.name}>{r.name}: {r.salary}</li>)}</ul>);
    }
    return (<button onClick={() => open = true}>Show salaries</button>);
}
```

A visitor who isn't an admin gets no `rows`, and `loadSalaries` doesn't run. The same goes for values assigned in branches (`if (is_admin) label = secret;`), for the part of a condition that reads no state (`if (open and is_admin)`, in either order), and for what only markup with a `permission="..."` reads. Such a condition can use any Zig, as it never runs in the browser. Of a struct, only the fields browser code reads are sent; a list is sent whole, with every field of its items.

A local can hold the condition. It is followed through every value the local is given, so in each of these only an admin's page has `secret`:

```zig
const show = open and is_admin;       // if (show) line = secret;

var shown = open;
if (!is_admin) shown = false;         // if (shown == true) line = secret;

var found: ?i64 = null;
if (is_admin and open) found = 1;     // if (found != null) line = secret;
```

The same condition on state asked twice has one answer. After `if (open and !is_admin) return (<p>denied</p>);`, what `if (open)` guards is for admins only.

When the server can't tell whether such a condition can hold for this visitor (it depends on an item of a list the server has, on a `break` the server decides, on a `blk: { ... }` value, or on a function given the local), a value that depends on it is the error `LYNZ014`. Write what the server decides as a condition of its own: `if (is_admin and shown)`. Arithmetic, calls and loops that compare the items of a list with state are the browser's to decide (`if (limit * n > 3)`, `lyn.filter(...).len > 0`, `if (item.id == selected) found = true;`): everyone gets what the branch reads.

What stays in the page for everyone is the code itself: the markup's own text and the handlers of every branch are in its JavaScript. So don't write a secret as a literal in a branch, and check permissions again in the server functions that handlers call.

---

## Step 3: Zero-`async`/`await` Server Functions (RPC)

In a `.lynz` file, any top-level `pub fn` that does **not** return `lyn.Node` is a regular Zig server function.

When you call that function inside a browser event handler (`onClick`, `onSubmit`, `onDrop`, etc.):

1. The compiler registers the function as a **Server RPC**. Only functions that browser code calls (or that `lyn.live` uses) are registered: a `pub fn` nothing in the browser calls can't be called over HTTP.
2. It translates the call to `(await __lyn.callServer("fnName", [...]))`. You never write `await`.
3. On click, the browser sends `POST /_lyn/rpc` with header `X-Lyn-Rpc: 1` and JSON body `{"fn":"fnName","args":[...]}`.
4. The server verifies CSRF/same-origin, checks that `args` is a JSON array (`400` otherwise), checks `//lyn:ratelimit`, `//lyn:auth`, and `//lyn:permission`, runs the `//lyn:middleware` middlewares, converts each argument to its parameter's type (`400 {"error":"Invalid arguments"}` when one doesn't fit), executes the Zig function, and returns `{"ok":true,"result":...}`. A function that returns an error answers `500`.

A server function can take a `*lyn.Request` and a `std.mem.Allocator` (the request's) anywhere in its parameters: they are filled in by the server, not sent by the browser. Its result is sent as JSON (a `[]const u8` as a string). To answer with a status of your own, such as a `422` with field errors, return a `lyn.rpc.RpcResult` (see below). A server function can be in any `.lynz` file of the project: two files may not have server functions of the same name, because the browser calls them by name (`LYNZ013`).

`lynz serve` lets whoever may use Lyn Admin pass `//lyn:auth` and `//lyn:permission` (the admin password in production, any local request in development). For your own users, set a guard with `app.rpc.setGuard(...)` in the project's setup (see [Projects](projects.md#the-apps-setup-bootstrap) and [Auth & Middleware](auth-and-middleware.md)).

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

A server function (or a hand-written `RpcHandlerFn`, `src/http/rpc.zig`) that returns a `lyn.rpc.RpcResult` sends a structured error status (such as HTTP `422`) and field-level error JSON back to the browser with `.err`, and a result with `.ok_json`:

```zig
pub fn renameTask(allocator: std.mem.Allocator, title: []const u8) !lyn.rpc.RpcResult {
    if (title.len == 0) return .{
        .err = .{
            .status = 422,
            .message = "Validation failed",
            .fields_json = "{\"title\":\"title is required\"}",
        },
    };
    return .{ .ok_json = try std.json.Stringify.valueAlloc(allocator, title, .{}) };
}
```

In the browser, the call then throws an error with that `status` and `message`: the handler stops there, and the island reports the error.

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

## Step 4: The Four Reactive Primitives

Every reactive primitive is declared as `var name = lyn.<primitive>(...);` at the **top level** of a component function (brace nesting depth `1`):

| Primitive | Browser Runtime Module Enabled | Purpose |
| --- | --- | --- |
| `var x = lyn.state(init);` | Core (`lyn.js`) | Local island state. `init` is any Zig value that can be JSON: numbers, strings, `[_]i64{ 3, 1, 2 }`, `[_]Todo{ .{ .id = 1, .title = "Write" } }` with `const Todo = struct { id: i64, title: []const u8 };`, a struct. |
| `var c = lyn.context("key", init);` | `context.js` | Shared state synchronized across every island on the page, the layout's included (see [Shared Context](context.md)). |
| `var rows = lyn.live("orders", listOrders());` | `live.js` + `server.js` | The value of a server function, fetched again in the browser whenever channel `"orders"` changes (see [Realtime `live()`](live.md)). |
| `var job = lyn.liveChannel("job:1", init);` | `live.js` + `server.js` | Explicit subscription to a named live channel on `LiveHub`, starting at `init`. |
| `var job = lyn.liveJob(ref);` | `live.js` + `server.js` | The progress of a background job (see [Queue](queue.md)). |
| `var saved = lyn.call(save, .{draft}, .{ .lazy = true });` | `call.js` + `server.js` | A server function with its state: `data`, `loading`, `err`... |
| `var up = lyn.fetch(T, "/api/up", .{ .method = "POST" });` | `call.js` + `server.js` | The same for a URL whose answer is JSON of type `T`. |

### `lyn.call` and `lyn.fetch`

```zig
// ui/pages/save.lynz
const std = @import("std");
const lyn = @import("lyn");

pub fn saveDraft(text: []const u8) ![]const u8 {
    if (text.len == 0) return error.Empty;
    return text;
}

pub fn visits(allocator: std.mem.Allocator) !i64 {
    return lyn.cache.remember(i64, allocator, "visits", 60, countVisits, .{});
}

fn countVisits() !i64 {
    return 42; // a slow query
}

pub fn SavePage() lyn.Node {
    var draft = lyn.state("");
    var saved = lyn.call(saveDraft, .{draft}, .{ .lazy = true });
    var count = lyn.call(visits, .{}, .{});
    var sent = lyn.fetch(usize, "/api/upload", .{ .method = "POST", .lazy = true });
    lyn.title(draft);
    lyn.meta("description", "Write and save a draft");
    return (
        <main>
            <input value={draft} onInput={(e) => draft = e.target.value} />
            <button disabled={saved.loading} onClick={() => saved.run()}>Save</button>
            <p>{saved.data}{saved.err}</p>
            <p>{count.data} visits</p>
            <input type="file" onChange={(e) => sent.run(e.target.files[0])} />
            <p>{sent.progress}%</p>
        </main>
    );
}
```

It runs when the page loads, or with `.lazy = true` when a handler says `saved.run()`. `saved` has `data` (null until it answers), `status` (`"idle"`, `"loading"`, `"success"`, `"error"`), `loading`, `err`, `err_data`, `code` (the HTTP status) and `progress` (of an upload, 0 to 100).

`run()` uses the current state, and `run(x)` replaces the arguments of `lyn.call`, or the body of `lyn.fetch`. Only the answer of the last run counts. `lyn.fetch` has the options `method`, `body`, `headers`, `credentials` and `lazy`.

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
| `onClick={() => ...}` / `onInput={(e) => ...}` | Compiled Browser JS | Translated from Zig by `src/compiler/zexpr.zig`; `@min`/`@max`/`lyn.*` helpers map to `__pe.zig.*`. |
| `{expr}` that reads state, and the locals and `if`s it depends on | Native Zig SSR, then Browser JS | The server renders it; the browser renders it again when the state changes. |
| A condition that reads no state (`if (is_admin)`) | Native Zig Server only | The browser gets the answer, and nothing that only the other branch reads. |
| `lyn.node.safeUrlFor` & `escapeHtml` | Both Native Zig SSR and Browser JS | Identical escaping, attribute and URL filtering rules on both sides. |

### What Reaches the Browser (Security)

- Server function implementations never leave your Zig binary.
- An interactive component sends its state, and of the server's values those that its browser code reads, as JSON in the page. Values that only a branch the server ruled out reads are left out (see [Branches for Some Visitors Only](#branches-for-some-visitors-only)).
- `permission="..."` attributes are stripped during SSR and never appear in the rendered DOM.
- `lyn.rpc.ServerRegistry` enforces a 1 MiB body cap (`max_body_bytes`; the HTTP server answers `413` before reading a bigger body), rejects non-POST methods (`405`), requires `X-Lyn-Rpc: 1` or `Authorization: Bearer <token of 16+ characters>` (`403`), verifies same-origin unless a Bearer token is present (`403`), requires `args` to be an array (`400`), and hides `admin_only` RPCs as `404`.
- Store only JSON-serializable, user-safe data in `lyn.state()`. Never initialize `lyn.state()` with database passwords, secret tokens, or private fields of other users.

---

## Compiler Diagnostics Reference (`LYNZ001`–`LYNZ014`)

Every diagnostic emitted by `src/compiler/jsx_parser.zig`, `src/compiler/compiler.zig`, `src/compiler/codegen.zig`, and `src/compiler/project.zig`. `lynz check`, `lynz compile` and `lynz serve` all report them as `file:line:col`:

| Code | Severity | Exact Cause | How to Fix |
| --- | --- | --- | --- |
| `LYNZ001` | Error | JSX syntax error: unclosed tag, mismatched closing tag (`<div></span>`), invalid attribute, or unterminated string/`{...}` expression. | Match opening and closing tag names, close quotes/braces, and wrap multi-line JSX in `( ... )`. |
| `LYNZ002` | Error | Element with `html={...}` also contains child elements or text. | Remove all children inside the element: `<div html={trusted}></div>`. |
| `LYNZ003` | Error | Reactive declaration (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`) nested inside `if`, `for`, `while`, or an inner `{ ... }` block. | Move the declaration to the top level of the component function body. |
| `LYNZ004` | Error | Empty `permission=""` attribute on a JSX tag. | Provide a non-empty permission key such as `permission="tasks.view"` or remove the attribute. |
| `LYNZ010` | Error | Two routes with the same `METHOD + path` (a `//lyn:route` or a file's route), or a page file with several `pub` components and no `//lyn:route`, so the page isn't clear. | Remove or rename one of the conflicting routes (`lynz list` shows both files); give the page `//lyn:route`, or move the other components to `ui/components/` or make them not `pub`. |
| `LYNZ011` | Error | A `//lyn:` directive that would not do what it says: misspelled, not directly above a `pub fn`, given twice, with options it doesn't have, a second enforced `//lyn:permission`, or a guard on a component that has no route. | Follow the message. `lynz serve` refuses to start in production while one is left, because a guard would be missing. |
| `LYNZ012` | Error | Browser code (an event handler, or markup that changes with state) uses Zig the browser can't run: `std.fs`, a function that is neither a server function nor a browser helper, a type as a value, wrapping arithmetic, and so on. Or a handler changes a state that the component body computes. | Use what [Zig in the Browser](zig-in-the-browser.md) lists, or move the work into a server function and call it from the handler. |
| `LYNZ013` | Error | Hooks, markup or components put together in a way the compiler doesn't support: `lyn.live` without a channel, a `lyn.call` of something that isn't a server function, a server function called in markup or a lambda, a non-`pub` server function called from the browser, two files with the same server function, an island returning a fragment, a prop that depends on state, a component tag or `{children}` in markup the browser renders. | Follow the message: it says what to write instead. |
| `LYNZ014` | Error | A local or a `return` that depends on state, computed in a way the browser can't follow: by a server function or a pointer, in a loop that returns, with `return error.X`, or after a return that depends on state. Or a condition in a local that may keep a value from some visitors, in a way the server can't follow. Reported only if browser code needs it. Or the component body gives a `lyn.context` or `lyn.live` value a new value. | Follow the message, or see [Conditions](#conditions-if). |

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

Outside strings and comments, a `<` that follows `(`, `=`, `?`, `:`, `,`, `[`, `{`, `|`, `>`, `return`, `else`, `orelse`, `catch`, or the `)` of an `if (...)` and is immediately followed by `>` or a letter starts markup. Keep spaces around numeric comparisons (`if (a < b)`) and wrap JSX in parentheses (`return (<p>Hi</p>);`) so the parser is never confused.

### 4. Calling a server function from another file

A handler may call a `pub` server function of any `.lynz` file of the project. A function that isn't `pub` can only be used by server code (`LYNZ013` if the browser calls it), and two files can't both have a server function of the same name.

---

## Try It Yourself

1. Create `ui/pages/mood.lynz` with a `lyn.state("focused")` variable, three buttons (`Focused`, `Curious`, `Tired`), and a server function `pub fn logMood(mood: []const u8) ![]const u8 { return mood; }`.
2. Intentionally nest `var broken = lyn.state(0);` inside an `if (true) { ... }` block and run `./bin/lynz check` to see `LYNZ003` with exact `line:col` and hint.
3. Move it back to the top level, add `<button permission="mood.reset" onClick={() => mood = "focused"}>Reset</button>`, and run `./bin/lynz list` to see both the `logMood` RPC and the `mood.reset` Permission Object auto-discovered.

## Next Steps

- [Zig in the Browser (`__pe.zig.*`)](zig-in-the-browser.md) — see what Zig compiles to browser JS.
- [Pages, Layouts & SPA Navigation](pages.md) — organize components into URLs and shared layouts.
- [Shared Context & Access Policies](context.md) — share reactive state across multiple islands safely.
- [UI Components & Z-Index](ui-components.md) — add prebuilt `DataTable`, `Modal`, and `CrudPanel` components.
