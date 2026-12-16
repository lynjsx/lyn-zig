# UI Components & Semantic Z-Index

## Built-In Shareable UI Component Kit (`src/ui/uikit.zig`)

Lyn-Zig ships 5 ready-to-use `.lynz` UI components that you can install into your project and customize freely:

| Component | Description |
| --- | --- |
| `DataTable` | Searchable, sortable table with per-page pagination |
| `Pagination` | Accessible numbered pagination bar |
| `VirtualList` | Windowed virtual scroller for large datasets |
| `CrudPanel` | Full-stack Create/Read/Update/Delete workspace with RBAC `permission=` gates |
| `Modal` | Dialog powered by Lyn-Zig semantic Z-Index layering |

### Managing Components with `lynz`

```bash
# Browse available built-in components
./bin/lynz ui:list

# Install a component into ui/components/<Name>.lynz (won't overwrite without --force)
./bin/lynz ui:add DataTable
./bin/lynz ui:add Modal

# Export any custom .lynz component as a shareable .lyn-ui.json bundle
./bin/lynz ui:export ui/components/DataTable.lynz

# Install a shared bundle into another Lyn-Zig project
./bin/lynz ui:install DataTable.lyn-ui.json
```

## Semantic Z-Index Layer Manager (`src/ui/zindex.zig`)

Eliminate arbitrary `z-index: 99999` wars with shared semantic layers across Zig SSR and browser JavaScript (`__pe.zig.zIndex*`):

| Layer | Base Z-Index |
| --- | --- |
| `base` | `0` |
| `sticky` | `100` |
| `dropdown` | `200` |
| `overlay` | `300` |
| `drawer` | `400` |
| `modal` | `500` |
| `popover` | `600` |
| `toast` | `700` |
| `tooltip` | `800` |

```zig
var z = lyn.ZIndex.init();
const first_modal = z.next(.modal);   // 501
const second_modal = z.next(.modal);  // 502
_ = z.release(.modal);                // 501
const toast_z = lyn.ZIndex.value(.toast, 10); // 710
```
