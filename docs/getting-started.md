# Getting Started with Lyn-Zig

## Requirements

- **Zig 0.17.1+** (`zig version`)
- System `sqlite3` library (preinstalled on macOS and standard Linux; pass `-Dsqlite=false` for pure-Zig freestanding builds)
- **No Node.js required** at runtime — the minified browser runtime is compiled directly into your Zig binary via `@embedFile`.

## 1. Build the CLI & Verify Tests

```bash
git clone https://github.com/lynjsx/lyn-zig.git
cd lyn-zig
zig build && zig build test
./bin/lynz version
```

## 2. Scaffold a New Project

Pick one of the four presets:

```bash
# Full-stack default (pages, API, Admin, Studio, SQLite)
./bin/lynz new my-app

# Minimal static/interactive site
./bin/lynz new my-site --minimal

# REST / JSON API starter
./bin/lynz new my-api --api

# Multi-page SaaS starter
./bin/lynz new my-saas --saas
```

## 3. Write Your First `.lynz` Page

Open `my-app/ui/pages/index.lynz`:

```zig
const lyn = @import("lyn");

pub fn saveNote(text: []const u8) ![]const u8 {
    return text;
}

//lyn:route GET /
pub fn Index() lyn.Node {
    var draft = lyn.state("");
    var saved = lyn.state("");
    return (
        <main>
            <h1>Quick Notes</h1>
            <input value={draft} onInput={(e) => draft = e.target.value} placeholder="Write a note..." />
            <button onClick={() => saved = saveNote(draft)}>Save</button>
            <p>Last saved: {saved}</p>
        </main>
    );
}
```

## 4. Check, Inspect & Run

```bash
cd my-app
../bin/lynz check
../bin/lynz list
../bin/lynz serve --port 8080
```

Open:
- **App**: `http://127.0.0.1:8080/`
- **Lyn Studio**: `http://127.0.0.1:8080/_lyn/studio`
- **Lyn Admin**: `http://127.0.0.1:8080/_lyn/admin`

## 5. Try the 4 Standard Showcase Apps

All 4 standard Lyn showcase apps ship ready to run with live SQLite3 persistence, SPA `<lyn-slot>` layouts, 0-JS static pages, push SSE HMR, Lyn Studio, and Admin Console RBAC:

```bash
# 1. Kumo Tea & Craft (storefront, catalog, 0-JS About, SQLite cart RPC, Admin Catalog)
./bin/lynz serve examples/site --port 8080

# 2. Zig TaskBoard (HTML5 DnD, SQLite CRUD RPCs, //lyn:service analytics, CSV Import Admin)
./bin/lynz serve examples/taskboard --port 8080

# 3. ShiftGrid Hospital Roster (shift claiming, swap approvals, 0-JS Staff Directory, forecast API)
./bin/lynz serve examples/roster --port 8080

# 4. BayaniCoop Member Portal (persona switching, savings/CBU, loan calculator, Credit Committee approvals)
./bin/lynz serve examples/coop --port 8080
```
