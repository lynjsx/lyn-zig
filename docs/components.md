# Components, State & Server Functions

## Components vs Server Functions

In a `.lynz` file:
- Any top-level `pub fn` returning `lyn.Node` is a **Component**. Render it with `<ComponentName prop={...} />`.
- Any other `pub fn` is a **plain/server Zig function**. Calling it from a JSX event handler automatically compiles to `await __lyn.rpc("fnName", [...])` over `POST /_lyn/rpc` — **no `async`/`await` boilerplate** required.

## Zero JS on Static Components

If a component declares no reactive hooks (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`, `lyn.call`) and attaches no event handlers (`onClick`, `onInput`, `onMount`, etc.), the compiler emits **0 bytes of JavaScript** — pure server-rendered HTML only.

## Reactive Primitives (Top-Level Only)

Declare reactive values at the top level of a component function:

| Primitive | Purpose |
| --- | --- |
| `var x = lyn.state(init);` | Local reactive island state (JSON-serializable scalars, arrays, objects) |
| `var c = lyn.context("key", init);` | Cross-island shared state synchronized across the page |
| `var rows = lyn.live(listRows());` | Auto-tracked live DB subscription re-fetching when tables mutate |
| `var job = lyn.liveChannel("job:1", init);` | Explicit live channel subscription |
| `var up = lyn.call("/api/upload", .{ .method = "POST", .lazy = true });` | Reactive REST/Promise/multipart upload wrapper with live 0–100% `$progress`, race protection, and abort-on-unmount |

> Calling `lyn.state()`, `lyn.context()`, `lyn.live()`, or `lyn.call()` inside `if`/`for`/`while` blocks is rejected at compile time with diagnostic **`LYNZ003`**.

## Event Handlers & HTML5 Drag-and-Drop

Every `on<Event>` attribute (e.g. `onClick`, `onInput`, `onChange`, `onSubmit`, `onKeyDown`, `onDragStart`, `onDragOver`, `onDrop`, `onMount`) compiles into browser JavaScript:

```zig
<article draggable="true" onDragStart={() => moveTask(id, "doing")}>
    <input value={title} onInput={(e) => title = e.target.value} />
    <button onClick={() => saveTask(id, title)}>Save</button>
</article>
```

## Trusted HTML & XSS Escaping

- `{expr}` is always HTML-escaped (`&`, `<`, `>`, `"`, `'`).
- URL attributes (`href`, `src`, `action`, `formaction`, `poster`, `cite`) block `javascript:`, `vbscript:`, and `data:text/html` (sanitizing to `about:blank` identically in SSR and browser).
- For trusted pre-sanitized HTML, use `<div html={trustedHtml}></div>`. Combining `html={...}` with child elements triggers compile error **`LYNZ002`**.

## Granular Permission Attribute

Add `permission="key"` to any HTML element or component tag:

```zig
<button permission="tasks.delete" onClick={() => deleteTask(id)}>Delete</button>
```

Lyn-Zig auto-discovers `tasks.delete`, checks it during SSR and browser hydration via `<meta name="lyn-permissions">`, and **never leaks** `permission="..."` into the rendered HTML DOM.

## Compiler Diagnostics

| Code | Meaning |
| --- | --- |
| `LYNZ001` | JSX syntax error (unclosed tag, mismatched closing tag, unterminated string/expression) |
| `LYNZ002` | `html={...}` attribute used on an element that also contains children |
| `LYNZ003` | Reactive declaration (`lyn.state`/`context`/`live`/`call`) nested inside control flow |
| `LYNZ004` | Empty `permission=""` attribute |
| `LYNZ010` | Duplicate `//lyn:route` definition across project files |
