# UI Components & Semantic Z-Index

## What You'll Learn

Instead of installing 200 megabytes of JavaScript UI packages that hide their source code inside `node_modules`, Lyn-Zig uses a **copy-into-your-project UI Component Kit** (`src/ui/uikit.zig`) paired with a **Semantic Z-Index Layer Manager** (`src/ui/zindex.zig`).

In this guide you will learn:

1. How to list and install the 5 built-in `.lynz` UI Kit components (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal`).
2. How to export and install shareable `.lyn-ui.json` bundles across projects or teams.
3. How to eliminate `z-index: 999999` bugs using Lyn-Zig's 9 semantic stacking layers on both SSR and browser.
4. How to compose `DataTable`, `Modal`, and `CrudPanel` on a real page.

### Plain-English Mental Model

- **Own your UI code**: `lynz ui:add DataTable` writes readable `.lynz` source directly into `ui/components/DataTable.lynz`. You can edit its HTML classes, props, and behavior freely without fighting a third-party dependency tree.
- **Layered stacking (`ZIndex`)**: Modals should always appear above drawers, toasts above popovers, and tooltips above everything else. Rather than guessing random numbers, every UI layer gets a reserved 100-point band (`base: 0` up to `tooltip: 800`), plus dynamic `next()` / `release()` stacks for nested dialogs.

---

## Step 1: Exploring & Installing Built-In UI Kit Components

List all 5 built-in components from the command line:

```bash
./bin/lynz ui:list
```

Expected output:

```text
Built-in Lyn-Zig UI Kit Components:
  DataTable      — Searchable, sortable, multi-select table with per-page pagination
  Pagination     — Accessible numbered pagination bar with page size controls
  VirtualList    — Windowed high-performance virtual scroller for 10,000+ rows
  CrudPanel      — Full-stack Create/Read/Update/Delete workspace panel with RBAC permission gates
  Modal          — Accessible dialog powered by Lyn-Zig semantic ZIndex layering
```

Install components into your project's `ui/components/` folder:

```bash
./bin/lynz ui:add DataTable
./bin/lynz ui:add Pagination
./bin/lynz ui:add Modal
./bin/lynz ui:add CrudPanel
./bin/lynz ui:add VirtualList
```

Expected output:

```text
Installed DataTable -> ./ui/components/DataTable.lynz
```

`ui:add` never overwrites an existing file unless you pass `--force` (`./bin/lynz ui:add DataTable --force`). You can also install components with one click from **Lyn Studio (`/_lyn/studio`)** via the UI Catalog tab (`POST /_lyn/studio/api/ui/add`).

### Built-In UI Kit Component Catalog (`src/ui/uikit.zig`)

| Component | File Installed | Props | Key Features Built In |
| --- | --- | --- | --- |
| `DataTable` | `ui/components/DataTable.lynz` | `title: []const u8, rows_count: i64` | Reactive `search`, `sortDir` (`ASC`/`DESC`), and `page` reset on input. |
| `Pagination` | `ui/components/Pagination.lynz` | `total_pages: i64` | Accessible `<nav aria-label="Pagination">` with `@max(1, current - 1)` and `@min(total_pages, current + 1)`. |
| `VirtualList` | `ui/components/VirtualList.lynz` | `total_items: i64, row_height: i64` | Tracks `scrollTop` via `onScroll` for windowed rendering of 10,000+ rows. |
| `CrudPanel` | `ui/components/CrudPanel.lynz` | `resource: []const u8` | Draft input, toggleable form state, and `<button permission="crud.create">` RBAC gate. |
| `Modal` | `ui/components/Modal.lynz` | `title: []const u8` | Accessible `role="dialog"` calling `zIndexNext("modal")` on open and `zIndexRelease("modal")` on close. |

---

## Step 2: Sharing Components with `.lyn-ui.json` Bundles

Built a custom `.lynz` component you want to reuse across multiple apps or share with classmates and teammates? Export it into a portable `lyn-ui-bundle/v1` JSON file:

```bash
# Export your component
./bin/lynz ui:export ui/components/CourseCard.lynz
# Output: Exported bundle -> CourseCard.lyn-ui.json

# Install it in another Lyn-Zig project
cd ../other-app
../bin/lynz ui:install ../my-app/CourseCard.lyn-ui.json
# Output: Installed UI bundle -> ui/components/CourseCard.lynz
```

Format of a `.lyn-ui.json` bundle:

```json
{
  "format": "lyn-ui-bundle/v1",
  "framework": "lyn-zig",
  "filename": "CourseCard.lynz",
  "source": "const lyn = @import(\"lyn\");\n..."
}
```

---

## Step 3: Using the Semantic Z-Index Layer Manager

Both the Zig server (`src/ui/zindex.zig`) and the browser runtime (`runtime/zig.js`) share the exact same 9 semantic layers:

| Layer Enum (`lyn.zindex.Layer`) | Layer Name String | Base `z-index` Value | Typical UI Element |
| --- | --- | --- | --- |
| `.base` | `"base"` | `0` | Normal document flow |
| `.sticky` | `"sticky"` | `100` | Sticky table headers and top navbars |
| `.dropdown` | `"dropdown"` | `200` | Select menus, autocomplete lists |
| `.overlay` | `"overlay"` | `300` | Dimmed backdrop behind drawers/modals |
| `.drawer` | `"drawer"` | `400` | Slide-over side panels |
| `.modal` | `"modal"` | `500` | Dialog windows and confirmation prompts |
| `.popover` | `"popover"` | `600` | Date pickers and floating cards |
| `.toast` | `"toast"` | `700` | Notification banners |
| `.tooltip` | `"tooltip"` | `800` | Hover tips (always on top) |

### Using `lyn.ZIndex` on the Server (Zig SSR)

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn computeLayers() void {
    var z = lyn.ZIndex.init();

    // Fixed layer values with optional offset
    const header_z = lyn.ZIndex.value(.sticky, 0);          // 100
    const backdrop_z = lyn.ZIndex.value(.overlay, 5);       // 305
    const tip_z = lyn.ZIndex.valueByName("tooltip", 0);     // 800

    // Dynamic stacking for nested dialogs
    const dialog1 = z.next(.modal);     // 501
    const dialog2 = z.next(.modal);     // 502
    const active = z.current(.modal);   // 502
    const after_close = z.release(.modal); // 501

    z.reset(); // resets all 9 layer stacks back to 0

    _ = .{ header_z, backdrop_z, tip_z, dialog1, dialog2, active, after_close };
}
```

### Using `zIndex*` in `.lynz` Browser Event Handlers

Here is a complete stacked-modal page using the browser helpers (which tree-shake automatically from `runtime/dist/zig.json`):

```zig
// ui/pages/modals.lynz
const lyn = @import("lyn");

//lyn:route GET /modals
pub fn ModalDemo() lyn.Node {
    var primaryOpen = lyn.state(false);
    var primaryZ = lyn.state(500);
    var confirmOpen = lyn.state(false);
    var confirmZ = lyn.state(500);

    return (
        <main class="card">
            <h1>Semantic Z-Index Stacking</h1>
            <p>Primary z-index: {primaryZ} · Confirm z-index: {confirmZ}</p>
            <button onClick={() => { primaryZ = zIndexNext("modal"); primaryOpen = true; }}>
                Open Primary Dialog
            </button>
            <button onClick={() => { confirmZ = zIndexNext("modal"); confirmOpen = true; }}>
                Open Nested Confirmation
            </button>
            <button onClick={() => { confirmZ = zIndexRelease("modal"); confirmOpen = false; }}>
                Close Nested
            </button>
            <button onClick={() => { primaryZ = zIndexRelease("modal"); primaryOpen = false; }}>
                Close Primary
            </button>
        </main>
    );
}
```

Notice how opening the primary dialog allocates `501`, opening the nested confirmation allocates `502` (always above the primary dialog), and closing each calls `zIndexRelease("modal")` to unwind the stack cleanly.

---

## Where Does Each Line Run?

| Feature | Native Zig SSR | Compiled Browser JS |
| --- | --- | --- |
| `lyn.ZIndex` (`src/ui/zindex.zig`) | Computes initial `z-index` styles during SSR | Never shipped directly |
| `zIndex`, `zIndexNext`, `zIndexCurrent`, `zIndexRelease` | Detected by compiler to populate `used_helpers` | Tree-shaken from `runtime/dist/zig.json` and maintained on `window.__lynZ` |
| `ui:add` / `ui:export` / `ui:install` | Local CLI file operations | Installed `.lynz` components compile just like your own components |

### What Reaches the Browser (Security)

- UI Kit components live inside `ui/components/` as normal `.lynz` files — they inherit all Lyn-Zig XSS escaping, `safeUrl()` filtering, and `permission="..."` RBAC stripping automatically.
- A bundle can only create `ui/components/<Name>.lynz`, and never replaces a file unless you pass `--force`. It is still code that will run on your server.
- Before running `lynz ui:install` on a `.lyn-ui.json` bundle from someone else, read its `"source"` field just like any other source file you add to your project.

---

## Common Mistakes & Troubleshooting

### 1. Forgetting to call `zIndexRelease("modal")` when closing a dialog

If you open dialogs with `zIndexNext("modal")` and never call `zIndexRelease("modal")`, the counter keeps incrementing (`501`, `502`, `503`...) and can eventually cross into the `popover` band (`600`). Always pair every `zIndexNext` with a matching `zIndexRelease` on close.

### 2. `ui:add failed: FileAlreadyExists`

`lynz ui:add Modal` protects your local edits by refusing to overwrite `ui/components/Modal.lynz`. Pass `--force` only if you want to discard your customizations.

### 3. `ui:add failed: UnknownUiComponent`

Run `./bin/lynz ui:list` to check exact spelling (matching is case-insensitive, e.g., `datatable` or `DataTable`).

### 4. `DataTable.lynz:12:60: error[LYNZ012]: unexpected '='` after `ui:add DataTable`

The `DataTable` that `ui:add` installs still writes its sort toggle in JavaScript (`sortDir === "ASC" ? "DESC" : "ASC"`), which browser code in `.lynz` can't be. Until the kit is fixed, write that handler in Zig and add `const std = @import("std");` at the top of the file:

```zig
<button onClick={() => sortDir = if (std.mem.eql(u8, sortDir, "ASC")) "DESC" else "ASC"}>Sort ({sortDir})</button>
```

The other four components pass `lynz check` as installed.

### 5. Unstyled UI Kit components on a new page

UI Kit components emit clean semantic CSS classes (`.lyn-datatable`, `.lyn-pagination`, `.lyn-virtual-list`, `.lyn-crud`, `.lyn-modal-host`). Add rules for them in `public/app.css` so they match your own design system instead of forcing a rigid CSS framework on you.

---

## Try It Yourself

1. Run `./bin/lynz ui:add DataTable` and `./bin/lynz ui:add Modal` in your project.
2. Open `ui/components/CrudPanel.lynz` (after installing it with `ui:add CrudPanel`) and notice `<button permission="crud.create">`. Run `./bin/lynz list` to verify `crud.create` is automatically discovered as a Permission Object.
3. Export your customized `Modal.lynz` using `./bin/lynz ui:export ui/components/Modal.lynz` and inspect the generated `Modal.lyn-ui.json`.

## Next Steps

- [Zig in the Browser (`__pe.zig.*`)](zig-in-the-browser.md) — see all 60+ browser helpers available inside custom UI components.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — learn how `permission="crud.create"` integrates with Roles and User Groups.
- [Lyn Studio & Dev Error Page](studio.md) — browse and install UI Kit components visually from `/_lyn/studio`.
