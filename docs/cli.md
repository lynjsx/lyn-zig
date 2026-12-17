# CLI & Scaffolding (`lynz`)

## What You'll Learn

The `lynz` command-line tool is a single native Zig executable that compiles `.lynz` templates, checks your project for errors, builds each project into its own Zig program and runs it with hot reloading, manages SQLite migrations, inspects background queues and cron schedules, scaffolds components and backend modules, manages the UI Component Kit, plans microservice deployments, and runs the built-in LSP 3.17 language server.

In this guide you will learn:

1. How `./bin/lynz`, `zig build`, and `zig build run` relate to each other.
2. Every `lynz` subcommand and flag (verified directly against `src/cli/cli.zig`).
3. Exact terminal output you should expect for common commands.
4. How to integrate `lynz check` and `lynz list` into CI pipelines.

---

## Building and Running `lynz`

From the `lyn-zig` repository root, you can build or run `lynz` in three ways:

```bash
# 1. Build the binary into zig-out/bin/lynz
zig build

# 2. Run via the ./bin/lynz helper (auto-builds zig-out/bin/lynz if missing)
./bin/lynz version

# 3. Build optimized for production (fast, and keeps Zig's safety checks)
zig build -Doptimize=ReleaseSafe
./zig-out/bin/lynz version
```

Expected output:

```text
lynz v0.2.0 (Zig 0.17.1)
```

If you are building in a freestanding environment without `libsqlite3`, pass `-Dsqlite=false`:

```bash
zig build -Dsqlite=false
```

To copy `lynz` onto your shell `PATH` (for example `/usr/local/bin/lynz` on macOS/Linux):

```bash
zig build -Doptimize=ReleaseSafe
cp zig-out/bin/lynz /usr/local/bin/lynz
```

`lynz serve`, `lynz build` and `lynz cache` build your project into a Zig program that uses the lyn-zig sources, so `lynz` must find the checkout: it looks up to three folders above its own executable (`zig-out/bin/lynz` finds it), else set `LYN_ZIG_ROOT` to the checkout's path. `ZIG` names the `zig` to run (default: `zig` on `PATH`).

---

## Step-by-Step CLI Walkthrough

Here is a typical beginner workflow from zero to running app:

```bash
# Step 1: Scaffold a new project
./bin/lynz new study-tracker

# Step 2: Check all .lynz templates for syntax, reactivity, and route errors
./bin/lynz check study-tracker

# Step 3: Inspect discovered pages, endpoints, server RPCs, and permissions
./bin/lynz list study-tracker

# Step 4: Add a built-in UI Kit component
cd study-tracker
../bin/lynz ui:add DataTable

# Step 5: Generate a new interactive island component and a SQL migration
../bin/lynz make components/PomodoroTimer --island
../bin/lynz make:migration create_sessions

# Step 6: Run SQLite migrations against app.db
../bin/lynz migrate

# Step 7: Write the app into .lyn-cache/app/ (serve and build do it too)
../bin/lynz cache

# Step 8: Start the live dev server + Lyn Studio + Lyn Admin
../bin/lynz serve --port 8080
```

Expected output for `../bin/lynz ui:add DataTable`:

```text
Installed DataTable -> ./ui/components/DataTable.lynz
```

Expected output for `../bin/lynz make components/PomodoroTimer --island`:

```text
Created ui/components/PomodoroTimer.lynz
```

Expected output for `../bin/lynz migrate`:

```text
Applied 1 migration(s) to ./app.db
```

---

## Complete Command Reference

### Project & Development Commands

| Command | Flags / Options | What It Does |
| --- | --- | --- |
| `lynz new <dir>` | `--minimal`, `--api`, `--saas`, `--force` | Scaffolds `lyn.json`, `.env` (with a fresh random 32-byte `APP_SECRET`), `.gitignore`, `public/app.css`, `ui/pages/index.lynz`, `ui/api/health.lynz`, `ui/components/`, and `migrations/`. |
| `lynz serve [target]` | `--host 127.0.0.1`, `--port 8080`, `--poll`, `--no-hot` | Checks the project, writes its app into `.lyn-cache/app/`, builds it with `zig build` and runs it: your pages, endpoints and server functions with HMR (`/_lyn/hmr`), Lyn Studio (`/_lyn/studio`) and Lyn Admin (`/_lyn/admin`). It rebuilds and restarts the app when a `.lynz` file, `lyn.json`, `.env` or the setup file changes; while a change doesn't compile, the last build keeps running and its pages show the errors. With `LYN_ENV=production` (or `APP_ENV`) it runs in production mode instead: a `ReleaseSafe` build, no file watching, Studio, HMR and debug output off, `APP_SECRET` (32+ bytes) required, Admin login via `ADMIN_PASSWORD` / `ADMIN_PASSWORD_HASH`. `//lyn:auth`, `//lyn:permission` and `//lyn:ratelimit` are enforced: whoever is signed in to Lyn Admin (or works on the same machine in development) passes, everyone else gets `401` (see [Standalone](standalone.md#step-4-production-mode-for-lynz-serve-lyn_envproduction)). |
| `lynz check [target]` | `--format=text`, `--format=github`, `--format=json` | Scans every `.lynz` file and reports diagnostics (`LYNZ001`–`LYNZ013`) with exact `file:line:col`. Exits `1` if any error exists. |
| `lynz list [target]` | `--json` | Lists all discovered pages, endpoints, server RPCs, and Permission Objects. |
| `lynz compile <file or dir>` | `--out-zig=<path>`, `--app-out=<dir>` | For one `.lynz` file: prints the Zig it becomes (or writes it with `--out-zig`); an island's browser code is the `.js` string of its `lyn.lynz.IslandDef`. For a project: writes its app into `<cache>/app/` (or `--app-out`) without building it. |
| `lynz cache [target]` | none | Alias for `lynz compile [target]`: writes `<cache>/app/`. |
| `lynz clear [target]` | none | Deletes `<target>/<cache>` (`.lyn-cache` by default). |
| `lynz build [target]` | `--out dist`, `--optimize ReleaseSafe` | Checks the project, builds its app and copies it to `<target>/<out>/app`: one program that serves the project (run it in the project folder: it reads `.env` and serves `public/`). `--static` is not supported and exits with an error. |
| `lynz test [target]` | `--format=text`, `--format=github`, `--format=json` | Runs static `.lynz` checks and reminds you to run `zig build test` for Zig unit/integration suites. |

### Database, Queue, Schedule & Microservices Commands

| Command | Flags / Options | What It Does |
| --- | --- | --- |
| `lynz migrate [target]` | none | Applies pending `.sql` files in `<target>/migrations/` to `<target>/app.db` using `_lyn_migrations`. |
| `lynz migrate:status [target]` | none | Reports how many `.sql` migration files exist in `<target>/migrations/`. |
| `lynz migrate:rollback [target]` | `--steps N` (default `1`) | Rolls back the last `N` migration batches. |
| `lynz queue:work [target]` | `--queue default`, `--stop-when-empty` | Starts a worker listening on the named queue. |
| `lynz queue:status [target]` | `--queue default` | Prints `pending`, `delayed`, `running`, `completed`, and `failed` counts. |
| `lynz queue:failed [target]` | `--queue default` | Reports failed (dead-lettered) job count on the queue. |
| `lynz queue:retry [target]` | `--queue default` | Re-queues failed jobs for another attempt. |
| `lynz schedule:list [target]` | none | Lists registered scheduled tasks. |
| `lynz schedule:run [target]` | none | Evaluates 5-field cron tasks due at the current minute. |
| `lynz schedule:work [target]` | none | Starts the 60-second cron tick scheduler daemon. |
| `lynz split:plan [target]` | `--port 8080`, `--replicas 1`, `--json` | Scans `//lyn:service` directives and prints worker commands plus `LYN_SPLIT_SERVICES`. |

### Scaffolding, UI Kit & Editor Commands

| Command | Flags / Options | What It Does |
| --- | --- | --- |
| `lynz make <Folder/Name>` | `--island`, `--force` | Creates `ui/<Folder/Name>.lynz` (static by default; interactive with `lyn.state(false)` when `--island` is passed). |
| `lynz make:migration <Name>` | `--force` | Creates `migrations/001_<Name>.sql`. |
| `lynz make:model <Name>` | `--force` | Creates a starter Zig file at `src/<Name>.zig`. |
| `lynz make:crud <Name>` | `--force` | Creates a starter CRUD Zig file at `src/<Name>.zig`. |
| `lynz make:job <Name>` | `--force` | Creates a starter background job file at `src/<Name>.zig`. |
| `lynz make:mail <Name>` | `--force` | Creates a starter mailer file at `src/<Name>.zig`. |
| `lynz ui:list` | none | Lists the 5 built-in UI Kit components (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal`). |
| `lynz ui:add <Name>` | `--force` | Copies a built-in UI Kit component into `ui/components/<Name>.lynz`. |
| `lynz ui:export <path.lynz>` | none | Packages a `.lynz` component into a shareable `<stem>.lyn-ui.json` bundle (`lyn-ui-bundle/v1`). |
| `lynz ui:install <bundle.lyn-ui.json>` | `--force` | Installs a `.lyn-ui.json` bundle into `ui/components/`. The component name must be a plain name, and an existing file is kept unless you pass `--force`. |
| `lynz lsp` | none | Starts the built-in LSP 3.17 stdio Language Server for editors. |
| `lynz version` / `lynz help` | `-v`, `--version`, `-h`, `--help` | Prints CLI version or usage summary. |

---

## Inspecting Compiled Output of a Single `.lynz` File

One of the best ways for students to understand how Lyn-Zig works is to compile a single `.lynz` file and read the generated Zig SSR and browser JavaScript side by side:

```bash
./bin/lynz compile examples/site/ui/pages/about.lynz
```

For a static component like `about.lynz`, you will see:

```text
=== Zig (examples/site/ui/pages/about.lynz) ===
const lyn = @import("lyn");
...
=== Browser JS: 0 bytes (no islands) ===
```

Now run the same command on an interactive page:

```bash
./bin/lynz compile examples/site/ui/pages/index.lynz
```

You will see the generated `lyn.node.el(...)` tree, and for the island a `lyn.lynz.IslandDef` whose `.js` is the JavaScript of its handlers and server calls; then the line `=== 1 island(s): their browser code is the .js of each lyn.lynz.IslandDef above ===`. The file has the same lines as the `.lynz` file, so a Zig error in it points at your line. A file compiled on its own doesn't know the components and server functions of other files: `examples/site/ui/pages/index.lynz` calls `siteAddToCart` from another file, so this command also prints a `LYNZ012` for it. `lynz check` on the project is the real check.

---

## CI & Automation Output Formats

### GitHub Actions Annotations

```bash
./bin/lynz check --format=github
```

Produces native GitHub workflow error lines:

```text
::error file=ui/pages/index.lynz,line=12,col=5::[LYNZ003] Reactive declarations (lyn.state/context/live/call) must be at the top level of a component
```

### Machine-Readable JSON

```bash
./bin/lynz check --format=json
./bin/lynz list --json
```

Use `lynz check --format=json` in editor plugins or custom build scripts, and `lynz list --json` in security audits to review every discovered route.

---

## Where Does Each Command Run?

| Command Category | Runs Locally on Dev Machine | Runs in CI Pipeline | Runs in Production Container |
| --- | --- | --- | --- |
| `new`, `make*`, `ui:*`, `lsp` | Yes | No | No |
| `check`, `list`, `test`, `compile` | Yes | Yes | Build step only |
| `serve` (dev mode) | Yes (with Studio & HMR) | E2E tests | Use `lynz build` (`dist/app`) with `LYN_ENV=production` |
| `build` | Yes | Yes | Its output (`dist/app`) runs there |
| `migrate`, `queue:work`, `schedule:*`, `split:plan` | Yes | Migration checks | Yes |

### What Reaches the Browser (Security)

- `lynz serve`, `build` and `cache` write the app's source and build into `.lyn-cache/app/`. Keep `.lyn-cache/` and `dist/` in `.gitignore` and never put them inside `public/`.
- `lynz serve` binds to `127.0.0.1` by default so Lyn Studio (`/_lyn/studio`) and dev-mode Admin (`/_lyn/admin`) are unreachable from external networks. Even with `--host 0.0.0.0` (the server prints a warning), Studio, HMR and the admin dev login only answer requests from the machine itself, with a loopback `Host` and no proxy headers.
- `lynz new` writes a random `APP_SECRET` into `.env` (readable only by you) and a `.gitignore` that keeps `.env` out of Git. Don't copy one project's `.env` into another: each app should have its own secret.

---

## Common Mistakes & Troubleshooting

### 1. `Unknown command` or missing `./bin/lynz`

If you run `lynz` from inside `my-app/` without installing it on `PATH`, the shell prints `command not found: lynz`.

**Fix:** Call `../bin/lynz` (relative to the repo), copy `zig-out/bin/lynz` into `/usr/local/bin/lynz`, or add `zig-out/bin` to your `PATH`.

### 2. `ui:add` fails with `FileAlreadyExists`

By design, `lynz ui:add DataTable` refuses to overwrite a customized `ui/components/DataTable.lynz`.

**Fix:** Pass `--force` only if you intentionally want to reset the file to the built-in template:

```bash
./bin/lynz ui:add DataTable --force
```

### 3. `lynz new` skips existing files

`lynz new my-app` preserves files that already exist in `my-app/` unless you pass `--force`.

### 4. `lynz serve` exits with `APP_SECRET must be set to at least 32 random bytes in production`

`LYN_ENV` or `APP_ENV` says `production` (in your shell or in `.env`) and `APP_SECRET` is missing or too short, for example the old `change-me-in-production` placeholder. Set `APP_SECRET` to the output of `openssl rand -hex 32`, or remove `APP_ENV=production` while developing.

### 5. `lynz check` exits with status `1`

Read the `LYNZ001`–`LYNZ013` code and `file:line:col` printed by `lynz check`. For example:

```text
ui/pages/index.lynz:14:9: error[LYNZ002]: Element with html={...} cannot also have children
  hint: Remove the inner children or render text normally
```

Fix the reported line and re-run `lynz check` until it prints `OK: 0 diagnostics found.`.

### 6. `lynz serve` says it `could not find` the lyn-zig sources

`lynz` builds each project into a Zig program and needs the lyn-zig checkout for it. Run the `lynz` that `zig build` made in the checkout (`zig-out/bin/lynz`, or `./bin/lynz`), or set `LYN_ZIG_ROOT` to the checkout's path.

### 7. A change shows `Build failed` instead of the page

`lynz check` passed but Zig didn't compile the app (a type error in your Zig, say). The page and the terminal show Zig's errors with your `.lynz` file and line; fix it and save, and `lynz serve` rebuilds.

---

## Try It Yourself

1. Run `./bin/lynz compile examples/taskboard/ui/pages/about.lynz` and verify it prints `Browser JS: 0 bytes (no islands)`.
2. Run `./bin/lynz list examples/taskboard --json` and inspect the JSON route list.
3. Run `./bin/lynz split:plan examples/taskboard --replicas=2 --port=8080` to see the worker commands it plans for `//lyn:service analytics` (`lynz serve` doesn't run them split yet: see [Microservices](microservices.md)).

## Next Steps

- [Projects & `lyn.json`](projects.md) — customize `sources`, `cache`, `public`, `navigation`, and the app's setup.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — understand how `lynz serve` rebuilds and pushes edits over SSE.
- [Standalone Native Zig Binaries](standalone.md) — package your app into a single `ReleaseSafe` executable.
