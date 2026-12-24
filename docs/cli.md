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
lynz v0.8.0 (Zig 0.17.1)
```

If you are building in a freestanding environment without `libsqlite3`, pass `-Dsqlite=false`:

```bash
zig build -Dsqlite=false
```

To have `lynz` in every folder, put `bin` on your `PATH` (`export PATH="$PWD/bin:$PATH"`), or make a link to it in a folder that is on it:

```bash
ln -s "$PWD/bin/lynz" /usr/local/bin/lynz
```

`lynz serve`, `lynz build` and `lynz cache` build your project into a Zig program that uses the lyn-zig sources, so `lynz` must find the checkout: it looks up to three folders above its own executable (`bin/lynz` and `zig-out/bin/lynz` find it), else set `LYN_ZIG_ROOT` to the checkout's path. `ZIG` names the `zig` to run (default: `zig` on `PATH`).

---

## Step-by-Step CLI Walkthrough

Here is a typical beginner workflow from zero to running app:

```bash
# Step 1: Scaffold a new project
lynz new study-tracker
cd study-tracker

# Step 2: Check all .lynz templates for syntax, reactivity, and route errors
lynz check

# Step 3: Inspect discovered pages, endpoints, server RPCs, and permissions
lynz list

# Step 4: Add a built-in UI Kit component
lynz ui:add DataTable

# Step 5: Write an interactive component, a page, and a page that lists and edits the rows of a new table
lynz make:component PomodoroTimer --island
lynz make:page about
lynz make:crud Note title:string body:text done:bool

# Step 6: Create the tables in the database, database/app.sqlite
lynz migrate

# Step 7: Run the checks and the tests in tests/
lynz test

# Step 8: Start the live dev server + Lyn Studio + Lyn Admin
lynz serve
```

Expected output for `lynz ui:add DataTable`:

```text
Installed DataTable -> ui/components/DataTable.lynz
```

Expected output for `lynz make:component PomodoroTimer --island`:

```text
Created ui/components/PomodoroTimer.lynz
```

Expected output for `lynz migrate`:

```text
Applied 2 migration(s) to ./database/app.sqlite.
```

---

## Complete Command Reference

`[target]` is the folder of the app. Without it, a command is about the app of the folder where you type it, or of the one above it that has a `lyn.json`. Where there is none, it does nothing: `There is no lyn.json in /home/ann or above: lynz new my-app makes an app`. A command or an option that `lynz` doesn't have is refused, with those that it has.

### Project & Development Commands

| Command | Flags / Options | What It Does |
| --- | --- | --- |
| `lynz new <dir>` | `--minimal`, `--api`, `--saas`, `--ext=lzig`, `--force` | Prints what to do next, to be copied. Makes a project in the [standard layout](project-structure.md#what-lynz-new-writes): `lyn.json`, `.env` (with a fresh random 32-byte `APP_KEY`), `.gitignore`, `app/boot.zig`, `public/app.css`, `ui/`, `database/migrations/` and a test. |
| `lynz serve [target]` (or `dev`) | `--host 127.0.0.1`, `--port 8080`, `--poll`, `--no-hot`, `--work`, `--split`, `--replicas 1`, `--service name` | Checks the project, writes its app into `.lyn-cache/app/`, builds it with `zig build` and runs it: your pages, endpoints and server functions with HMR (`/_lyn/hmr`), Lyn Studio (`/_lyn/studio`) and Lyn Admin (`/_lyn/admin`). With `--work` it also runs the jobs and the scheduled tasks, and with `--split` it runs each `//lyn:service` in processes of its own ([Microservices](microservices.md)). It rebuilds and restarts the app when a `.lynz` file, `lyn.json`, `.env` or a `.zig` file of the setup folder changes; while a change doesn't compile, the last build keeps running and its pages show the errors. With `LYN_ENV=production` (or `APP_ENV`) it runs in production mode instead: a `ReleaseSafe` build, no file watching, Studio, HMR and debug output off, `APP_KEY` (32+ bytes) required, and an [Admin Console](admin.md#step-3-who-can-open-it) that needs a way in. When another program has the port, it says so and ends. `//lyn:auth`, `//lyn:permission` and `//lyn:ratelimit` are enforced, for the [app's own users](auth-and-middleware.md#users-in-a-lynz-project) once the setup calls `s.useUsers`. Until then whoever is signed in to Lyn Admin (or works on the same machine in development) passes, and everyone else gets `401` (see [Standalone](standalone.md#step-4-production-mode-for-lynz-serve-lyn_envproduction)). |
| `lynz check [target]` | `--format=text`, `--format=github`, `--format=json` | Scans every `.lynz` and `.lzig` file and reports diagnostics (`LYNZ001`–`LYNZ014`) with exact `file:line:col`. Exits `1` if any error exists. It doesn't compile your Zig: a name that nothing has shows in `lynz serve` and `lynz build`. |
| `lynz list [target]` | `--json` | Lists all discovered pages, endpoints, server RPCs, and Permission Objects. |
| `lynz compile <file or dir>` | `--out-zig=<path>`, `--app-out=<dir>` | For one `.lynz` or `.lzig` file: prints the Zig it becomes (or writes it with `--out-zig`); an island's browser code is the `.js` string of its `lyn.lynz.IslandDef`. For a project: writes its app into `<cache>/app/` (or `--app-out`) without building it. |
| `lynz cache [target]` | none | Alias for `lynz compile [target]`: writes `<cache>/app/`. |
| `lynz clear [target]` | none | Deletes `<target>/<cache>` (`.lyn-cache` by default). Of a folder with another name only what `lynz` made goes; when the folder is the app's, or holds something of the app (`"cache": "ui"`), nothing is deleted and the command says why and exits with `1`. |
| `lynz build [target]` | `--out dist`, `--optimize ReleaseSafe` | Checks the project, builds its app and copies it to `<target>/<out>/app`: one program that serves the project (run it in the project folder: it reads `.env` and serves `public/`). It runs in production mode when neither `LYN_ENV` nor `APP_ENV` says something else. The build takes a minute or two. `--static` is not supported and exits with an error. |
| `lynz test [target]` | `--filter name` | Runs the static checks and then the tests in `tests/*.zig`, with the whole app and an empty database in memory ([Testing](testing.md)). |

### Database, Queue, Schedule & Microservices Commands

| Command | Flags / Options | What It Does |
| --- | --- | --- |
| `lynz migrate [target]` | none | Applies the pending `.sql` files of `database/migrations/`, in the order of their names, to the project's database (`"database"` in `lyn.json`, or `DB_PATH`). |
| `lynz migrate:status [target]` | none | Lists the migrations, each applied (with its batch) or pending. |
| `lynz migrate:rollback [target]` | `--steps N` (default `1`) | Undoes the last `N` batches (a batch is what one `migrate` applied) with the `-- down` part of each file. |
| `lynz queue:work [target]` | `--queue a,b`, `--threads 1`, `--stop-when-empty` | Builds the app and runs its background jobs. |
| `lynz queue:status [target]` | `--queue default` | Prints `pending`, `delayed`, `running`, `completed`, and `failed` counts. |
| `lynz queue:failed [target]` | none | Lists the failed jobs, with their last error. |
| `lynz queue:retry [target] <id>` | `--all` | Queues a failed job (or all of them) again. |
| `lynz queue:forget [target] <id>` | `--all` | Deletes a failed job (or all of them). |
| `lynz schedule:list [target]` | none | Lists the app's scheduled tasks and their cron rules. |
| `lynz schedule:run [target] [name]` | none | Runs the tasks due this minute once, or the named one now. |
| `lynz schedule:work [target]` | none | Runs the due tasks every minute, until it is stopped. |
| `lynz split:plan [target]` | `--port 8080`, `--replicas 1`, `--json` | Scans `//lyn:service` directives and prints worker commands plus `LYN_SPLIT_SERVICES`. |

### Scaffolding, UI Kit & Editor Commands

Field types are `string`, `text`, `int`, `float` and `bool`; without fields you get `title:string`. `--fields=title:string,done:bool` says the same. New migrations are named by the time in UTC (`2026_12_24_231527_create_notes.sql`), always later than the ones that are there. Existing files are kept unless you pass `--force`.

| Command | Flags / Options | What It Does |
| --- | --- | --- |
| `lynz make:page <folder/name>` | `--island`, `--force` | Creates `ui/pages/<folder/name>.lynz`, the page `/<folder/name>`. |
| `lynz make:component <Folder/Name>` (or `make`) | `--island`, `--force` | Creates `ui/components/<Folder/Name>.lynz`, or `.lzig` where `"extension"` in `lyn.json` says so (static by default; interactive with `lyn.state(false)` when `--island` is passed). |
| `lynz make:migration <name> [field:type ...]` | `--force` | Creates `database/migrations/<time>_<name>.sql` with an `-- up` and a `-- down` part. |
| `lynz make:model <Name> [field:type ...]` | `--force` | Creates `app/models/<Name>.zig` (a row struct, `list`, `create`, `update`, `remove`) and its migration. |
| `lynz make:crud <Name> [field:type ...]` | `--public`, `--auth`, `--virtual`, `--fields=a:int,b`, `--force` | A page in the pages folder that lists, adds, edits and deletes the rows of a table, and the migration that makes the table. Without fields it uses the table that is there, with its columns, but for those that hold secrets (`password_hash`, `api_key`) or rights (`role`, `is_admin`, `permissions`): a comment in the page names them. With fields and a table that is there, the page has the columns that you name. The page and its functions need the permissions `notes.view`, `notes.save` and `notes.delete` ([who may open it](#who-may-open-a-page-of-makecrud)); `--auth` also asks for a signed-in user in an app without users of its own; `--public` opens the page to everybody; `--virtual` is for thousands of rows. A type is `string`, `text`, `int`, `float`, `bool` or `date`, and `text?` may be empty. Studio's CRUD generator writes the same page |
| `lynz make:job <Name>` | `--force` | Creates `app/jobs/<Name>.zig` and registers it in the setup file. |
| `lynz make:mail <Name>` | `--force` | Creates `app/mail/<Name>.zig`, a mail with its markup. |
| `lynz ui:list` | none | Lists the 5 built-in UI Kit components (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`, `Modal`). |
| `lynz ui:add <Name>` | `--all`, `--force` | Copies a built-in UI Kit component, or all of them, into `ui/components/`. |
| `lynz ui:export <Name or path>` | none | Packages a `.lynz` component into a shareable `<stem>.lyn-ui.json` bundle (`lyn-ui-bundle/v1`). |
| `lynz ui:install <bundle.lyn-ui.json>` | `--force` | Installs a `.lyn-ui.json` bundle into `ui/components/`. The component name must be a plain name, and an existing file is kept unless you pass `--force`. |
| `lynz lsp` | none | Starts the built-in LSP 3.17 stdio Language Server for editors. |
| `lynz version` / `lynz help` | `-v`, `--version`, `-h`, `--help` | Prints CLI version or usage summary. |

### Who may open a page of `make:crud`

`lynz make:crud Note` says it when it wrote the page. In a new app:

1. `lynz migrate` makes the table, and `lynz serve` the page `/notes`. Whoever isn't signed in is sent to `/login`.
2. Make an account at `/register`. It has no permissions yet, so `/notes` answers `403`.
3. Give the account the role `admin`, which has every permission (`app/boot.zig` makes it). In Studio's Database tab, with **Allow write queries**:

```sql
INSERT INTO lyn_user_roles (user_id, role_id) SELECT id, 'admin' FROM users WHERE email = 'you@example.com'
```

For others, make a role with `notes.view`, `notes.save` and `notes.delete` in the [Admin Console](admin.md), Access Control, and give it to them there. `lynz make:crud Note --public` writes a page that everybody may use instead.

An app without `s.useUsers` has no accounts. Its page opens for you while you develop, at this computer; in production only for who is signed in to the Admin Console.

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

You will see the generated `lyn.node.el(...)` tree, and for the island a `lyn.lynz.IslandDef` whose `.js` is the JavaScript of its handlers and server calls; then the line `=== 1 island(s): their browser code is the .js of each lyn.lynz.IslandDef above ===`. Each piece of code is on the same line as in the `.lynz` file, also inside markup, so a Zig error in it points at your line. A file compiled on its own doesn't know the components and server functions of other files: `examples/site/ui/pages/index.lynz` calls `siteAddToCart` from another file, so this command also prints a `LYNZ012` for it. `lynz check` on the project is the real check.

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
- `lynz new` writes a random `APP_KEY` into `.env` (readable only by you) and a `.gitignore` that keeps `.env` out of Git. Don't copy one project's `.env` into another: each app should have its own secret.

---

## Common Mistakes & Troubleshooting

### 1. `Unknown command` or missing `./bin/lynz`

If you run `lynz` from inside `my-app/` without installing it on `PATH`, the shell prints `command not found: lynz`.

**Fix:** Call it by its path, as `lynz new` printed it, or put the `bin` folder of lyn-zig on your `PATH`.

### 2. `ui:add` fails with `FileAlreadyExists`

By design, `lynz ui:add DataTable` refuses to overwrite a customized `ui/components/DataTable.lynz`.

**Fix:** Pass `--force` only if you intentionally want to reset the file to the built-in template:

```bash
./bin/lynz ui:add DataTable --force
```

### 3. `lynz new` says the folder is not empty

`lynz new my-app` writes nothing into a folder that has files (`.git` alone is fine). `--force` writes into it, over the files that `lynz new` makes; other files, and the `APP_KEY` of a `.env` that is there, stay.

### 4. `lynz serve` exits with `APP_KEY must be set to at least 32 random bytes in production`

`LYN_ENV` or `APP_ENV` says `production`, or a name that Lyn doesn't know, such as `staging` (in your shell or in `.env`), or a built app found neither of them, and `APP_KEY` is missing or too short, for example the old `change-me-in-production` placeholder. Set `APP_KEY` to the output of `openssl rand -hex 32`, or remove `APP_ENV=production` while developing.

### 5. `lynz check` exits with status `1`

Read the `LYNZ001`–`LYNZ014` code and `file:line:col` printed by `lynz check`. For example:

```text
ui/pages/index.lynz:14:9: error[LYNZ002]: Element with html={...} cannot also have children
  hint: Remove the inner children or render text normally
```

Fix the reported line and re-run `lynz check` until it prints `OK: 0 diagnostics found.`

### 6. `lynz serve` says it `could not find` the lyn-zig sources

`lynz` builds each project into a Zig program and needs the lyn-zig checkout for it. Run the `lynz` that `zig build` made in the checkout (`zig-out/bin/lynz`, or `./bin/lynz`), or set `LYN_ZIG_ROOT` to the checkout's path.

### 7. A change shows `Build failed` instead of the page

`lynz check` passed but Zig didn't compile the app (a type error in your Zig, say). The page and the terminal show Zig's errors with your `.lynz` file and line; fix it and save, and `lynz serve` rebuilds.

---

## Try It Yourself

1. Run `./bin/lynz compile examples/taskboard/ui/pages/about.lynz` and verify it prints `Browser JS: 0 bytes (no islands)`.
2. Run `./bin/lynz list examples/taskboard --json` and inspect the JSON route list.
3. Run `./bin/lynz split:plan examples/taskboard --replicas=2 --port=8080` to see the worker commands it plans for `//lyn:service analytics` ([Microservices](microservices.md)).

## Next Steps

- [Project Structure and `lyn.json`](project-structure.md) — the standard folders, and every setting.
- [Projects](projects.md) — how `lynz` builds a project, and the app's setup.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — understand how `lynz serve` rebuilds and pushes edits over SSE.
- [Standalone Native Zig Binaries](standalone.md) — package your app into a single `ReleaseSafe` executable.
