# CLI & Scaffolding (`lynz`)

## What You'll Learn

The `lynz` command-line tool is a single native Zig executable that compiles `.lynz` templates, checks your project for errors, runs the hot-reloading development server, manages SQLite migrations, inspects background queues and cron schedules, scaffolds components and backend modules, manages the UI Component Kit, plans microservice deployments, and runs the built-in LSP 3.17 language server.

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

# Step 7: Precompile .lynz files into .lyn-cache/gen/
../bin/lynz compile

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
| `lynz serve [target]` | `--host 127.0.0.1`, `--port 8080`, `--poll`, `--no-hot`, `--split`, `--replicas N`, `--service name` | Starts the native multi-threaded dev server with HMR (`/_lyn/hmr`), Lyn Studio (`/_lyn/studio`), Lyn Admin (`/_lyn/admin`), and live SQLite demo runtime. With `LYN_ENV=production` (or `APP_ENV`) it runs in production mode instead: Studio, HMR and debug output off, `APP_SECRET` (32+ bytes) required, Admin login via `ADMIN_PASSWORD` / `ADMIN_PASSWORD_HASH`. `//lyn:auth`, `//lyn:permission` and `//lyn:ratelimit` are enforced: whoever is signed in to Lyn Admin (or works on the same machine in development) passes, everyone else gets `401` (see [Standalone](standalone.md#step-4-production-mode-for-lynz-serve-lyn_envproduction)). |
| `lynz check [target]` | `--format=text`, `--format=github`, `--format=json` | Scans every `.lynz` file and reports diagnostics (`LYNZ001`–`LYNZ011`) with exact `file:line:col`. Exits `1` if any error exists. |
| `lynz list [target]` | `--json` | Lists all discovered pages, endpoints, server RPCs, and Permission Objects. |
| `lynz compile <file or dir>` | `--out-zig=<path>`, `--out-js=<path>` | Compiles one `.lynz` file (printing or writing Zig SSR + browser JS) or precompiles an entire project into `.lyn-cache/gen/`. |
| `lynz cache [target]` | none | Alias for `lynz compile [target]`; warms `.lyn-cache/gen/`. |
| `lynz clear [target]` | none | Deletes `<target>/.lyn-cache`. |
| `lynz build [target]` | `--out <dir>`, `--static` | Runs `check`, emits `.lyn-cache/gen/`, and with `--static` exports a static HTML bundle into `<target>/<out>/index.html`. |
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
=== Zig SSR (examples/site/ui/pages/about.lynz) ===
// Auto-generated by lynz compiler from examples/site/ui/pages/about.lynz
...
=== Browser JS: 0 bytes (static component) ===
```

Now run the same command on an interactive page:

```bash
./bin/lynz compile examples/site/ui/pages/index.lynz
```

You will see both the generated `lyn.node.el(...)` Zig SSR tree **and** the minimal `__lyn.register("Index", ...)` JavaScript emitted for its handlers and RPC calls.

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
| `serve` (dev mode) | Yes (with Studio & HMR) | E2E tests | Use a `ReleaseSafe` binary with `LYN_ENV=production` |
| `migrate`, `queue:work`, `schedule:*`, `split:plan` | Yes | Migration checks | Yes |

### What Reaches the Browser (Security)

- `lynz compile` writes `.zig` and `.js` artifacts to `.lyn-cache/gen/`. Keep `.lyn-cache/` in `.gitignore` and never expose `.lyn-cache/` inside `public/`.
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

Read the `LYNZ001`–`LYNZ011` code and `file:line:col` printed by `lynz check`. For example:

```text
ui/pages/index.lynz:14:9: error[LYNZ002]: Element with html={...} cannot also have children
  hint: Remove the inner children or render text normally
```

Fix the reported line and re-run `lynz check` until it prints `OK: 0 diagnostics found.`.

---

## Try It Yourself

1. Run `./bin/lynz compile examples/taskboard/ui/pages/about.lynz` and verify it outputs `Browser JS: 0 bytes (static component)`.
2. Run `./bin/lynz list examples/taskboard --json` and inspect the JSON route list.
3. Run `./bin/lynz split:plan examples/taskboard --replicas=2 --port=8080` to see the generated microservice worker commands for `//lyn:service analytics`.

## Next Steps

- [Projects & `lyn.json`](projects.md) — customize `sources`, `cache`, `pages`, `public`, and `navigation`.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — understand how `lynz serve` pushes edits over SSE.
- [Standalone Native Zig Binaries](standalone.md) — package your app into a single `ReleaseSafe` executable.
