# Projects & `lyn.json`

## What You'll Learn

As your app grows beyond a single file, Lyn-Zig uses a lightweight `lyn.json` file at your project root (`src/compiler/project.zig`) to locate your `.lynz` templates, static assets, navigation mode, the app's setup, and the build cache.

In this guide you will learn:

1. Every configuration key supported in `lyn.json` and its exact default value.
2. The standard Lyn-Zig directory layout and what belongs in each folder.
3. How `ProjectScan` walks your files, detects cross-file errors like `LYNZ010`, and writes the app into `.lyn-cache/app/`.
4. How the app's setup (`bootstrap`) adds a database, guards, middlewares and live channels.
5. How to format compiler diagnostics for terminals (`text`), GitHub Actions (`github`), and tools (`json`).

### Plain-English Mental Model

Think of `lyn.json` as the project map read by `lynz check`, `lynz list`, `lynz compile`, `lynz build`, `lynz serve`, and `lynz split:plan`. If a directory has no `lyn.json`, `ProjectConfig.loadOrDefault` cleanly falls back to the standard defaults so small prototypes still work with zero boilerplate.

---

## Step 1: Complete `lyn.json` Configuration Schema

```json
{
  "sources": "ui",
  "cache": ".lyn-cache",
  "public": "public",
  "navigation": "spa",
  "bootstrap": "app/setup.zig"
}
```

### Key Reference (`ProjectConfig` in `src/compiler/project.zig`)

| Key | Default | Accepted Types | Purpose |
| --- | --- | --- | --- |
| `sources` | `"ui"` | string (e.g. `"ui"`) or object (e.g. `{"ui": "app"}`) | Root directory recursively scanned for `.lynz` files. In the object form the **key** is the folder, as in Lyn PHP (where the value is that folder's PHP namespace); Lyn-Zig has no namespaces, so the value is ignored, and only the first key is scanned. `{"ui": "app"}` scans `ui/`; write `"sources": "app"` to scan `app/`. |
| `cache` | `".lyn-cache"` | string | Directory where `lynz serve`, `lynz build` and `lynz cache` write the app (`<cache>/app/`). |
| `pages` | `"ui/pages"` | string | Read but not used yet: file-based pages are always the `pages/` folder inside `sources` (`ui/pages/` by default), including `pages/layout.lynz` and `pages/not_found.lynz`. |
| `public` | `"public"` | string | Static assets served directly by `lyn.App` (CSS, images, fonts) and watched by HMR for CSS hot swaps. |
| `navigation` | `"spa"` | `"spa"` or `"ssr"` | Controls whether pages enable SPA `<lyn-slot>` transitions (`"spa"`) or traditional full-page loads (`"ssr"`). |
| `bootstrap` | `null` (`lynz new` writes `"app/setup.zig"`) | optional string | A Zig file with the app's setup, run before the server starts ([below](#the-apps-setup-bootstrap)). |

---

## Step 2: Standard Directory Layout

Here is the layout created by `lynz new my-app` and used across the showcase apps (`examples/site`, `examples/taskboard`, `examples/roster`, `examples/coop`, `examples/kanban`):

```text
my-app/
├── lyn.json                   # Project map (sources, cache, pages, public, navigation)
├── .env                       # Local secrets & settings, incl. a random APP_SECRET (NEVER commit to Git!)
├── .gitignore                 # Written by lynz new: .env, .env.*, .lyn-cache/, dist/, *.db, *.sqlite*, storage/
├── migrations/                # Numbered .sql files tracked in SQLite _lyn_migrations
│   └── 20261219_081840_create_notes.sql
├── public/                    # Public static assets (path-traversal hardened)
│   ├── app.css                # Auto-detected stylesheet (/site.css, /style.css, or /app.css)
│   └── logo.svg
├── ui/
│   ├── pages/                 # File-based routes & special layout/404 templates
│   │   ├── layout.lynz        # Wraps pages in <lyn-slot data-pe-slot="Layout">; a layout.lynz in a subfolder wraps that folder's pages too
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
├── app/
│   ├── setup.zig              # The app's setup ("bootstrap" in lyn.json)
│   ├── models/                # lynz make:model
│   ├── jobs/                  # lynz make:job
│   └── mail/                  # lynz make:mail
├── tests/
│   └── app_test.zig           # Run by lynz test
└── .lyn-cache/
    └── app/                   # The app lynz writes and builds (see Step 3)
```

---

## Step 3: How `ProjectScan` & `.lyn-cache/app/` Work

When you run `./bin/lynz check`, `./bin/lynz list`, `./bin/lynz serve` or `./bin/lynz build`:

1. `ProjectScan.scan` loads `lyn.json` (or defaults) and walks every `.lynz` file inside `sources`.
2. Each file is compiled via `compiler.compileSource` (maximum 8 MiB per source file).
3. Every `//lyn:route` directive and the page component of each file in `pages/` is added to `scan.routes` (`Layout` and `NotFound` are not routes).
4. `ProjectScan` checks `METHOD + path` across the entire project and emits **`LYNZ010: Duplicate route definition detected`** if two functions claim the same route.
5. `serve`, `build` and `cache` then write the app into `<cache>/app/`: `gen/` (one `.zig` file per `.lynz` file, same lines, so Zig's errors point at your lines), `main.zig` (the routes, pages and server functions of the project), `build.zig` and `build.zig.zon` (which use the lyn-zig checkout), and `src/` (copies of the sources and `lyn.json`). There are no `.js` files: an island's browser code is a string in its `.zig` file.
6. `serve` and `build` run `zig build` there; `serve` starts `zig-out/bin/app`, `build` copies it to `dist/app`.

Clean and rewrite the cache anytime:

```bash
./bin/lynz clear
./bin/lynz cache
```

Expected output:

```text
Cleared ./.lyn-cache
Compiled 6 .lynz file(s) into ./.lyn-cache/app/ (gen/ has the Zig of each file; `zig build` there builds the app)
```

`lynz compile <file.lynz>` prints the Zig one file becomes, without writing anything.

---

## The App's Setup (`bootstrap`)

`lynz` writes the app's `main` for you, so anything the `.lynz` files can't say (users, jobs, scheduled tasks, a middleware, more live channels, roles) goes in a setup function. Name its file in `lyn.json` and give it a `pub fn setup`:

```json
{
  "sources": "ui",
  "bootstrap": "app/setup.zig"
}
```

```zig
// app/setup.zig
const lyn = @import("lyn");

fn poweredBy(_: ?*anyopaque, req: *lyn.Request, next: lyn.middleware.NextFn, next_ctx: ?*anyopaque) anyerror!lyn.Response {
    var res = try next(next_ctx, req);
    try res.setHeader("X-Powered-By", "lyn-zig");
    return res;
}

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    try s.useUsers(.{}); // the app's users are the rows of `users`
    try s.live.watch("orders"); // a write to `orders` refreshes lyn.live("orders", ...)
    try s.app.use("powered-by", poweredBy, null);
}
```

- `setup` runs once in every process of the app (the server, `queue:work`, `schedule:work`, a test), before it starts its work. If it returns an error, the app prints `the project's setup failed: <error>` and exits.
- The database at `DB_PATH` (`.env`) is open by then: `s.db` here, `try lyn.db.default()` in server functions, jobs and tasks. Jobs, sessions, schedules and live channels are kept in it, in tables that start with `_lyn_`.
- `s` holds `app` (the `lyn.App`: `use`, `defineMiddleware`, `rpc.setGuard`, `routes.add`, `contexts.provide`), `db`, `queue`, `scheduler`, `live` (the `LiveHub`), `permissions` (already holding the `//lyn:permission` keys), `auth`, `mailer`, `cache`, `admin` (Lyn Admin), `env` (`.env`), `allocator`, `io` and `production`. `s.useDb(conn)` gives the app another database than the one at `DB_PATH`, and `s.useUsers(...)` its own [users](auth-and-middleware.md#users-in-a-lynz-project).
- Allocate what must outlive `setup` (a connection, a guard's context) with `s.allocator`, never on `setup`'s stack.
- `.lynz` files import the setup file as `@import("bootstrap")`, and other Zig files through it (`pub const billing = @import("billing/price.zig");` in the setup file). A relative `@import("../../src/x.zig")` in a `.lynz` file passes `lynz check` but doesn't build: the generated file lives in `.lyn-cache/app/gen/`, where that path leads nowhere.
- `lynz serve` watches every `.zig` file in the setup file's folder and below: saving one rebuilds and restarts the app.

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
| `lyn.json`, `ui/`, `app/`, `migrations/`, `tests/` | Yes | Never served raw; compiled on server |
| `public/` | Yes | Yes (GET/HEAD only, path-traversal hardened by `isSafeRelativePath`) |
| `.env`, `*.db`, `*.db-wal`, `*.db-shm` | **No** | Never |
| `.lyn-cache/`, `dist/`, `.zig-cache/`, `zig-out/` | **No** | Never |

### What Reaches the Browser (Security)

- `lyn.App.tryServeStatic` only serves files under `public/` on `GET` and `HEAD`, rejecting `..`, `.`, empty segments, `\`, null bytes, and control characters before opening any file (16 MiB read limit).
- Dotfiles and dot-folders (`/.env`, `/.git/config`) are never served; only `/.well-known/` is allowed. A symlink inside `public/` that points outside it is not followed.
- Never store `.env`, `.db` files, private uploads, or `.lyn-cache/` inside `public/`.

---

## Common Mistakes & Troubleshooting

### 1. Committing `.lyn-cache/` or a database to version control

Add `.lyn-cache/`, `dist/`, `.zig-cache/`, `zig-out/`, `.env`, and `*.db*` to `.gitignore` on Day 1. New projects from `lynz new` already get a `.gitignore` covering `.env`, `.env.*` (except `.env.example`), `.lyn-cache/`, `dist/`, `*.db`, `*.sqlite*` and `storage/`; add `.zig-cache/` and `zig-out/` if you build a binary inside the project.

### 2. Custom stylesheet not auto-linked by `lynz serve`

`detectStylesheetHref` (`src/lynz/serve.zig`) automatically links the first match among `public/site.css`, `public/style.css`, and `public/app.css`. Name your main stylesheet one of those three (or link additional sheets explicitly in `ui/pages/layout.lynz` / `pg.addHead`).

### 3. Duplicate route error (`LYNZ010`) between file path and `//lyn:route`

If `ui/pages/about.lynz` has `pub fn About() lyn.Node` (auto-mapped to `GET /about`) and another file adds `//lyn:route GET /about`, `lynz check` flags `LYNZ010`. Run `./bin/lynz list` to inspect all discovered routes.

---

## Try It Yourself

1. Inspect `examples/site/lyn.json` and run `./bin/lynz cache examples/site`.
2. Open `examples/site/.lyn-cache/app/gen/pages/`: `about.zig` has no `lyn.lynz.IslandDef` (0 bytes of JS), while the interactive `index.zig` has one whose `.js` is its browser code.
3. Run `./bin/lynz check examples/site --format=json` to inspect the JSON output format.

## Next Steps

- [CLI & Scaffolding (`lynz`)](cli.md) — every `lynz` subcommand.
- [Standalone Native Zig Binaries](standalone.md) — compile your app into a single `ReleaseSafe` binary.
- [Lyn-Zig for Large Teams](teams.md) — structure multi-team repositories cleanly.
