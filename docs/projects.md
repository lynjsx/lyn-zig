# Projects & `lyn.json`

## What You'll Learn

As your app grows beyond a single file, Lyn-Zig uses a lightweight `lyn.json` file at your project root (`src/compiler/project.zig`) to locate your `.lynz` templates, pages, static assets, navigation mode, and generated build cache.

In this guide you will learn:

1. Every configuration key supported in `lyn.json` and its exact default value.
2. The standard Lyn-Zig directory layout and what belongs in each folder.
3. How `ProjectScan` walks your files, detects cross-file errors like `LYNZ010`, and emits `.lyn-cache/gen/`.
4. How to format compiler diagnostics for terminals (`text`), GitHub Actions (`github`), and tools (`json`).

### Plain-English Mental Model

Think of `lyn.json` as the project map read by `lynz check`, `lynz list`, `lynz compile`, `lynz build`, `lynz serve`, and `lynz split:plan`. If a directory has no `lyn.json`, `ProjectConfig.loadOrDefault` cleanly falls back to the standard defaults so small prototypes still work with zero boilerplate.

---

## Step 1: Complete `lyn.json` Configuration Schema

```json
{
  "sources": { "ui": "app" },
  "cache": ".lyn-cache",
  "pages": "ui/pages",
  "public": "public",
  "navigation": "spa",
  "bootstrap": "src/bootstrap.zig"
}
```

### Key Reference (`ProjectConfig` in `src/compiler/project.zig`)

| Key | Default | Accepted Types | Purpose |
| --- | --- | --- | --- |
| `sources` | `"ui"` | string (e.g. `"ui"`) or object (e.g. `{"ui": "app"}`) | Root directory recursively scanned for `.lynz` files. In the object form the **key** is the folder, as in Lyn PHP (where the value is that folder's PHP namespace); Lyn-Zig has no namespaces, so the value is ignored, and only the first key is scanned. `{"ui": "app"}` scans `ui/`; write `"sources": "app"` to scan `app/`. |
| `cache` | `".lyn-cache"` | string | Directory where `lynz compile` / `lynz cache` / `lynz serve` emit `<cache>/gen/`. |
| `pages` | `"ui/pages"` | string | Folder containing file-based page components (`index.lynz`, `[slug].lynz`, `layout.lynz`, `not_found.lynz`). |
| `public` | `"public"` | string | Static assets served directly by `lyn.App` (CSS, images, fonts) and watched by HMR for CSS hot swaps. |
| `navigation` | `"spa"` | `"spa"` or `"ssr"` | Controls whether pages enable SPA `<lyn-slot>` transitions (`"spa"`) or traditional full-page loads (`"ssr"`). |
| `bootstrap` | `null` | optional string | Optional Zig bootstrap source path for custom project wiring. |

---

## Step 2: Standard Directory Layout

Here is the layout created by `lynz new my-app` and used across all 4 showcase apps (`examples/site`, `examples/taskboard`, `examples/roster`, `examples/coop`):

```text
my-app/
├── lyn.json                   # Project map (sources, cache, pages, public, navigation)
├── .env                       # Local secrets & settings, incl. a random APP_SECRET (NEVER commit to Git!)
├── .gitignore                 # Written by lynz new: .env, .env.*, .lyn-cache/, *.db, *.sqlite*, storage/
├── migrations/                # Numbered .sql files tracked in SQLite _lyn_migrations
│   └── 001_create_items.sql
├── public/                    # Public static assets (path-traversal hardened)
│   ├── app.css                # Auto-detected stylesheet (/site.css, /style.css, or /app.css)
│   └── logo.svg
├── ui/
│   ├── pages/                 # File-based routes & special layout/404 templates
│   │   ├── layout.lynz        # Wraps pages in <lyn-slot data-pe-slot="Layout">
│   │   ├── index.lynz         # GET /
│   │   ├── about.lynz         # GET /about (0 bytes JS when static)
│   │   ├── not_found.lynz     # Custom HTTP 404 page
│   │   └── items/
│   │       └── [slug].lynz    # GET /items/{slug}
│   ├── components/            # Reusable .lynz islands & UI Kit components
│   │   └── DataTable.lynz
│   └── api/                   # //lyn:route endpoints & //lyn:admin panels
│       ├── health.lynz
│       └── admin.lynz
└── .lyn-cache/
    └── gen/                   # Generated <idx>_<stem>.zig + <idx>_<stem>.js artifacts
```

---

## Step 3: How `ProjectScan` & `.lyn-cache/gen/` Work

When you run `./bin/lynz check`, `./bin/lynz compile`, or `./bin/lynz list`:

1. `ProjectScan.scan` loads `lyn.json` (or defaults) and walks every `.lynz` file inside `sources`.
2. Each file is compiled via `compiler.compileSource` (maximum 8 MiB per source file).
3. Every `//lyn:route` directive and every `ui/pages/` component (excluding `Layout` and `NotFound`) is added to `scan.routes`.
4. `ProjectScan` checks `METHOD + path` across the entire project and emits **`LYNZ010: Duplicate route definition detected`** if two functions claim the same route.
5. `emitCache` writes `<idx>_<stem>.zig` for every `.lynz` file into `<cache>/gen/`, and writes `<idx>_<stem>.js` **only** for files whose interactive JavaScript is non-empty (0 `.js` files written for purely static templates!).

Clean and rebuild the cache anytime:

```bash
./bin/lynz clear
./bin/lynz compile
```

Expected output:

```text
Cleared ./.lyn-cache
Compiled 6 .lynz file(s) into ./.lyn-cache/gen/
```

---

## Step 4: Diagnostic Output Formats

```bash
# Human-friendly terminal format (default)
./bin/lynz check --format=text

# GitHub Actions PR inline error annotations
./bin/lynz check --format=github

# Machine-readable JSON array for scripts and editor tooling
./bin/lynz check --format=json
```

---

## Where Does Each File Live & Run?

| Path | Committed to Git? | Served Publicly to Browsers? |
| --- | --- | --- |
| `lyn.json`, `ui/`, `migrations/`, `src/` | Yes | Never served raw; compiled on server |
| `public/` | Yes | Yes (GET/HEAD only, path-traversal hardened by `isSafeRelativePath`) |
| `.env`, `*.db`, `*.db-wal`, `*.db-shm` | **No** | Never |
| `.lyn-cache/`, `.zig-cache/`, `zig-out/` | **No** | Never |

### What Reaches the Browser (Security)

- `lyn.App.tryServeStatic` only serves files under `public/` on `GET` and `HEAD`, rejecting `..`, `.`, empty segments, `\`, null bytes, and control characters before opening any file (16 MiB read limit).
- Dotfiles and dot-folders (`/.env`, `/.git/config`) are never served; only `/.well-known/` is allowed. A symlink inside `public/` that points outside it is not followed.
- Never store `.env`, `.db` files, private uploads, or `.lyn-cache/` inside `public/`.

---

## Common Mistakes & Troubleshooting

### 1. Committing `.lyn-cache/` or `.lyn-demo.db` to version control

Add `.lyn-cache/`, `.zig-cache/`, `zig-out/`, `.env`, and `*.db*` to `.gitignore` on Day 1. New projects from `lynz new` already get a `.gitignore` covering `.env`, `.env.*` (except `.env.example`), `.lyn-cache/`, `.lyn-demo.db*`, `*.db`, `*.sqlite*` and `storage/`; add `.zig-cache/` and `zig-out/` if you build a binary inside the project.

### 2. Custom stylesheet not auto-linked by `lynz serve`

`detectStylesheetHref` (`src/cli/cli.zig`) automatically links the first match among `public/site.css`, `public/style.css`, and `public/app.css`. Name your main stylesheet one of those three (or link additional sheets explicitly in `ui/pages/layout.lynz` / `pg.addHead`).

### 3. Duplicate route error (`LYNZ010`) between file path and `//lyn:route`

If `ui/pages/about.lynz` has `pub fn About() lyn.Node` (auto-mapped to `GET /about`) and another file adds `//lyn:route GET /about`, `lynz check` flags `LYNZ010`. Run `./bin/lynz list` to inspect all discovered routes.

---

## Try It Yourself

1. Inspect `examples/site/lyn.json` and run `./bin/lynz compile examples/site`.
2. List `examples/site/.lyn-cache/gen/` and verify that `about.lynz` produced a `.zig` file and **no** `.js` file, while interactive `index.lynz` produced both `.zig` and `.js`.
3. Run `./bin/lynz check examples/site --format=json` to inspect the JSON output format.

## Next Steps

- [CLI & Scaffolding (`lynz`)](cli.md) — every `lynz` subcommand.
- [Standalone Native Zig Binaries](standalone.md) — compile your app into a single `ReleaseSafe` binary.
- [Lyn-Zig for Large Teams](teams.md) — structure multi-team repositories cleanly.
