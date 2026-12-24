# Getting Started with Lyn-Zig

## What You'll Learn

By the end of this 15-minute walkthrough, you will:

1. Verify your **Zig 0.17.1+** toolchain and build the native `lynz` CLI binary.
2. Scaffold a full-stack Lyn-Zig project and understand every generated folder and file.
3. Write a **static page** that ships **0 bytes of JavaScript**.
4. Upgrade it into an **interactive island** using `lyn.state()` and a typed **Server Function (RPC)** — with no `fetch()`, no `async`/`await`, and no Node.js.
5. Explore **Lyn Studio (`/_lyn/studio`)**, **Lyn Admin (`/_lyn/admin`)**, and all 4 full-stack showcase apps.

### Mental Model: Why Zig + JSX?

In traditional web stacks, you maintain two separate worlds: a backend language (Python, PHP, Go, Ruby) and a JavaScript frontend framework with a bundler (`vite`, `webpack`, `node_modules`).

Lyn-Zig unifies both worlds inside `.lynz` files:

- **Server-Side Rendering (SSR)** runs as compiled native Zig returning a `lyn.Node` tree. Every visitor receives finished HTML on the very first HTTP response.
- **Selective Hydration (Islands)** means static markup stays pure HTML with **0 bytes of JavaScript**. Only components that hold reactive state (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`) or attach event handlers (`onClick`, `onInput`) emit minimal browser JavaScript.
- **Single-Binary Runtime** means your project becomes one Zig program: `lynz` turns each `.lynz` file into a `.zig` file, and `zig build` compiles them with the framework. The tiny minified browser runtime (`runtime/dist/*.js`) is compiled straight into that executable via `@embedFile`. You never need Node.js installed on your server.

---

## Requirements

On Ubuntu or Debian: `sudo apt install git xz-utils libsqlite3-dev`, and Zig 0.17.1 from [ziglang.org/download](https://ziglang.org/download/): the system's own packages have none, or an older one. On a Mac: `brew install zig`.

| Requirement | Version / Notes |
| --- | --- |
| Zig Compiler | **Zig 0.17.1+** (uses Zig 0.17 `std.Io`, unmanaged `std.ArrayList`, and `std.process.Init`). Check with `zig version`. |
| System SQLite3 | The library and what programs need to use it. macOS has both; on Ubuntu or Debian: `sudo apt install libsqlite3-dev`. Pass `-Dsqlite=false` for pure-Zig freestanding builds without C linking. |
| The lyn-zig checkout | `lynz serve` and `lynz build` compile your project against the lyn-zig sources, so keep the clone. They find it from the `lynz` you run (`zig-out/bin/lynz` of the checkout), or from `LYN_ZIG_ROOT`. `ZIG` picks the `zig` they run (default: `zig` on your `PATH`). |
| Memory | `lynz serve` needs about 1 GB to build an app. `lynz build` needs about 3 GB; where there is less, it builds a second time without debug information (a panic then names no lines), which takes about 1.5 GB. |
| Node.js / npm | **Not required** to build, test, develop, or deploy Lyn-Zig apps. |

Check your Zig version before starting:

```bash
zig version
```

Expected output:

```text
0.17.1
```

---

## Step 1: Clone, Build `lynz`, and Run the Test Suite

Clone the repository and compile the `lynz` CLI binary along with all unit and end-to-end tests:

```bash
git clone https://github.com/lynjsx/lyn-zig.git
cd lyn-zig
export PATH="$PWD/bin:$PATH"
lynz version
```

The `export` counts for this terminal. To keep the command, put that line, with the whole path, into `~/.zshrc` or `~/.bashrc`, or make a link in a folder that is on your `PATH`: `ln -s "$PWD/bin/lynz" /usr/local/bin/lynz`. Without either, call `./bin/lynz`. `zig build test` runs the framework's own tests, if you want to.

Expected output:

```text
lynz v0.8.0 (Zig 0.17.1)
```

What just happened?

- `zig build` compiled `src/main.zig` and the `lyn` module (`src/root.zig`), embedded `runtime/dist/*` via `@embedFile`, linked system `sqlite3`, and placed the executable at `zig-out/bin/lynz`.
- `zig build test` ran every unit test in `src/` and the integration tests in `tests/` under `std.testing.allocator`, verifying **zero memory leaks** across the compiler, HTTP server, SQLite engine, RBAC, Admin Console, Studio, and HMR watcher. It also compiles the apps of `examples/` the way `lynz` builds them, and runs a test app's pages and browser code in Node (skipped without `node`).
- `bin/lynz` is a small script that builds `zig-out/bin/lynz` if it is missing and passes everything on to it. It says so when Zig or the files of SQLite are missing.

---

## Step 2: Scaffold Your First Project

Go out of the framework's folder first, so that the app isn't in its repository. `lynz new` has four starters:

```bash
cd ..

# Pages, signing up and in, an API, Admin, Studio, SQLite
lynz new my-app

# The others:
# lynz new my-site --minimal     pages only
# lynz new my-api --api          an API, no pages
# lynz new my-saas --saas        the default, with projects and settings
```

Expected terminal output:

```text
Created My App (fullstack) in my-app:
  + lyn.json
  + .env
  ...

Next:
  cd my-app
  lynz migrate
  lynz serve
Then open http://127.0.0.1:8080, and Studio at http://127.0.0.1:8080/_lyn/studio
```

When `lynz` isn't on your `PATH`, the steps have its whole path, so they can be copied as they are.

Inspect the generated directory tree:

```text
my-app/
├── lyn.json                  # Project config: sources, pages, public, cache, navigation mode
├── .env                      # Settings and secrets of this computer: APP_NAME, APP_ENV and a random APP_KEY
├── .gitignore                # Keeps .env, databases, storage/, dist/ and .lyn-cache/ out of Git
├── app/
│   └── boot.zig              # Runs when the app starts: users, jobs, middlewares
├── database/
│   └── migrations/           # SQL files that make the tables, here users (the database is database/app.sqlite)
├── public/
│   └── app.css               # Static CSS served at /app.css (hot-reloaded without losing UI state)
├── tests/
│   └── app_test.zig          # Run by lynz test
└── ui/
    ├── api/
    │   └── health.lynz       # GET /api/health endpoint + //lyn:admin stats panel
    ├── components/
    │   ├── counter.lynz      # A component with a button
    │   └── sign_out.lynz     # The button to sign out
    └── pages/
        ├── dashboard.lynz    # For who is signed in
        ├── index.lynz        # Home page mapped to GET /
        ├── layout.lynz       # Around every page
        ├── login.lynz        # Signing in
        ├── not_found.lynz    # The page for 404
        └── register.lynz     # Signing up
```

[Project Structure and `lyn.json`](project-structure.md) describes each folder and setting.

---

## Step 3: Start the Live Development Server

Move into `my-app`, make the tables, and start the dev server. `check` and `list` look at the code without building it:

```bash
cd my-app
lynz migrate
lynz check
lynz list
lynz serve
```

Expected output from `lynz check`:

```text
OK: 0 diagnostics found.
(Zig's own errors, like a name that nothing has, show when the app is built: lynz serve, lynz build)
```

`lynz list` names the pages, the endpoints, and the server functions that a browser may call.

Expected output from `lynz serve`:

```text
[lynz] building . (the first build compiles lyn-zig too: it takes a while)
[lynz] built in 14.2 s
Lyn-Zig dev server listening on http://127.0.0.1:8080 (HMR: push (SSE /_lyn/hmr))
  App:    http://127.0.0.1:8080/
  Studio: http://127.0.0.1:8080/_lyn/studio
  Admin:  http://127.0.0.1:8080/_lyn/admin
```

What `lynz serve` does: it checks the project, writes it as a Zig program into `.lyn-cache/app/` (`gen/` holds the `.zig` file each `.lynz` file becomes, with the same line numbers), runs `zig build` there, and starts the program it built. The first build compiles the framework too, so it can take a minute; later builds are faster.

Open those three URLs in your browser:

- **Your App (`http://127.0.0.1:8080/`)**: Click **Clicked 0 times** (runs instantly in the browser) and **Ping Server RPC** (calls `greetServer` on the Zig server over `POST /_lyn/rpc`). Make an account at `/register`: `/dashboard` is for who is signed in.
- **Lyn Studio (`http://127.0.0.1:8080/_lyn/studio`)**: Developer dashboard showing masked `.env` variables, discovered routes, RPCs, SQLite tables, live channels, and every profiled HTTP request.
- **Lyn Admin (`http://127.0.0.1:8080/_lyn/admin`)**: Application Admin Console displaying the `Service Health` KPI card discovered from `//lyn:admin` in `ui/api/health.lynz`.

Keep the server running. `lynz serve` watches your `.lynz` files, `lyn.json` and `.env`: when one changes, it builds the app again and restarts it, and Hot Module Reloading (HMR) over SSE reloads the browser. CSS in `public/` is swapped in without a rebuild.

Studio, HMR and the Admin quick-login are development tools, so they only answer requests from your own computer. Open them as `http://127.0.0.1:8080` or `http://localhost:8080`. From your phone, through your LAN IP, or through a tunnel they answer `403`: that is a safety feature, not a bug. Some forwards can't be told from you, though: never open the dev server to others with `ssh -R`, `ngrok tcp` or a router's port forward ([why](studio.md#tunnels-and-proxies-in-front-of-lynz-serve)).

`lynz new` also put a random `APP_KEY` in `.env`. Treat it like a password: never commit `.env` (the generated `.gitignore` already excludes it) and never share it.

---

## Step 4: Build a Static Page (0 Bytes of JavaScript)

Create a new file `my-app/ui/pages/about.lynz`:

```zig
const lyn = @import("lyn");

//lyn:route GET /about
pub fn About() lyn.Node {
    return (
        <main class="card">
            <h1>About My Lyn-Zig App</h1>
            <p>This page uses no reactive state and no event handlers.</p>
            <p>The compiler emits finished HTML and zero bytes of component JavaScript.</p>
            <p><a href="/">Back to Home</a></p>
        </main>
    );
}
```

Save it. `lynz serve` sees the new file, rebuilds and restarts the app (no need to stop it), so after a few seconds `http://127.0.0.1:8080/about` shows the page.

### Gentle Zig Breakdown

- `const lyn = @import("lyn");` imports the Lyn-Zig framework module.
- `pub fn About() lyn.Node` declares a public function that returns a `lyn.Node` tree. Returning `lyn.Node` tells the `.lynz` compiler that `About` is a **Component**.
- `//lyn:route GET /about` is a doc-comment directive binding this component to `GET /about`. (A file inside `ui/pages/` with one `pub` component also gets a file-based route without `//lyn:route` — see [Pages, Layouts & SPA Navigation](pages.md).)
- Because `About` has no `lyn.state()` and no `onClick`/`onInput` handlers, the compiler generates **0 bytes** of island JavaScript.

---

## Step 5: Build an Interactive Page with State & Server RPC

Now replace `my-app/ui/pages/index.lynz` with a complete Quick Notes page that combines local browser reactivity with a typed Zig server function:

```zig
const lyn = @import("lyn");

// Plain server Zig function (does NOT return lyn.Node).
// Calling it from an event handler automatically exposes it over POST /_lyn/rpc.
pub fn saveNote(note: []const u8) ![]const u8 {
    return note;
}

//lyn:route GET /
pub fn Index() lyn.Node {
    var draft = lyn.state("");
    var saved = lyn.state("Nothing saved yet");
    var saveCount = lyn.state(0);

    return (
        <main class="card">
            <h1>Quick Notes</h1>
            <p>Draft preview: <strong>{draft}</strong></p>
            <input
                value={draft}
                onInput={(e) => draft = e.target.value}
                placeholder="Type a note..."
            />
            <div style="margin-top:12px">
                <button onClick={() => { saved = saveNote(draft); saveCount += 1; draft = ""; }}>
                    Save to Server
                </button>
            </div>
            <p>Last saved: {saved}</p>
            <p>Total saves: {saveCount}</p>
            <p><a href="/about">Read the 0-JS About Page</a></p>
        </main>
    );
}
```

Save the file. `lynz serve` rebuilds the app and your open browser tab reloads.

If you make a mistake, the build fails: the terminal shows the error at its line in `index.lynz`, the app keeps running the last good build, and its pages show the error until you fix it.

Let's unpack the Zig types in `saveNote`:

- `note: []const u8` — a Zig read-only byte slice (a string). Unlike C's `char*`, a Zig slice carries its own length (`note.len`), preventing buffer overruns.
- `![]const u8` — a Zig **error union**. The `!` means "this function returns a `[]const u8` on success, or an error if something goes wrong."

---

## Where Does Each Line Run?

Understanding execution boundaries is the single most important skill in Lyn-Zig. Here is where each part of `index.lynz` executes:

| Code in `index.lynz` | Where It Runs | Why |
| --- | --- | --- |
| `pub fn saveNote(note: []const u8) ![]const u8` | **Native Zig Server (RPC)** | Non-component `pub fn` called from an event handler; runs only on the server via `POST /_lyn/rpc`. |
| `var draft = lyn.state("");` | **SSR initial value, then Browser JS** | Initialized on the server for first paint, serialized into `data-pe-state`, then mutated live in the browser. |
| `onInput={(e) => draft = e.target.value}` | **Compiled Browser JS** | Runs locally in the browser on every keystroke with zero network latency. |
| `saved = saveNote(draft);` inside `onClick` | **Browser JS calls Typed Server RPC** | The compiler translates the handler to JavaScript, and `saveNote(draft)` to `(await __lyn.callServer("saveNote", [__s.draft]))`. |
| `<h1>Quick Notes</h1>` | **Native Zig SSR** | Rendered directly to HTML on the server and sent in the initial HTTP response. |

### What Reaches the Browser (Security)

- The body of `saveNote` **never** leaves the server. Database queries, API keys, file paths, and business logic stay inside your compiled Zig binary.
- Only the **function name** (`"saveNote"`), the **event handlers translated to JavaScript**, and the **initial JSON values** of your `lyn.state()` variables are sent to the browser. A server function is reachable over `POST /_lyn/rpc` only when browser code calls it (or `lyn.live` uses it): `pub` alone doesn't expose it.
- All `{expr}` text interpolations are automatically HTML-escaped (`&`, `<`, `>`, `"`, `'`), blocking Cross-Site Scripting (XSS).
- `POST /_lyn/rpc` enforces `X-Lyn-Rpc: 1` and same-origin verification so third-party websites cannot trigger your server functions via CSRF.
- The RPC body is checked before any function runs: `args` must be a JSON array (otherwise `400`), and a number that doesn't fit an integer (such as `1e300`) can no longer crash the server. In hand-written Zig RPC handlers, `lyn.rpc.decodeArgs` does this checking for you (see [Components](components.md)).

---

## Step 6: Explore the Showcase Apps

From the `lyn-zig` repository root, you can run any of the five showcase applications. Each has SPA `<lyn-slot>` layouts, interactive islands calling server functions, an Admin Console with RBAC, Lyn Studio and HMR. Their server functions keep data in memory or return fixed data (no database), so they are for reading and clicking through, not a reference for persistence (see [Database](database.md) for that):

```bash
# 1. Kumo Tea & Craft — storefront, catalog, product page, 0-JS About, cart RPC, Admin catalog panels
./bin/lynz serve examples/site --port 8080

# 2. Zig TaskBoard — drag-and-drop board, task RPCs, //lyn:service, Admin task panels
./bin/lynz serve examples/taskboard --port 8080

# 3. ShiftGrid Hospital Roster — shift claiming, swap approvals, 0-JS Staff Directory, forecast API
./bin/lynz serve examples/roster --port 8080

# 4. BayaniCoop Member Portal — savings, loans, Credit Committee approvals
./bin/lynz serve examples/coop --port 8080

# 5. SprintFlow Kanban — lyn.live board counter, permission-gated buttons
./bin/lynz serve examples/kanban --port 8080
```

Read their `.lynz` files under `examples/*/ui/` to see realistic patterns in action.

---

## Common Mistakes & Troubleshooting

### 1. Wrong Zig version (`error: root struct of file 'std' has no member named 'Io'`)

Lyn-Zig targets **Zig 0.17.1+**, which introduced the new `std.Io` and `std.process.Init` APIs. Older versions like Zig 0.13, 0.14, or 0.15 will fail to compile.

**Fix:** Check `zig version` and install Zig 0.17.1 or newer.

### 2. Missing `libsqlite3` on minimal Linux containers

If `zig build` complains that `-lsqlite3` cannot be found, install your distro's SQLite development package (`libsqlite3-dev` on Debian/Ubuntu, `sqlite-devel` on Fedora) or build freestanding without SQLite:

```bash
zig build -Dsqlite=false
```

### 3. Nesting `lyn.state()` inside `if` or `for` (`LYNZ003`)

```zig
// WRONG: triggers compile error LYNZ003
pub fn Broken(show: bool) lyn.Node {
    if (show) {
        var count = lyn.state(0);
    }
    return (<p>Hi</p>);
}
```

**Fix:** Always declare `lyn.state()`, `lyn.context()`, `lyn.live()`, and `lyn.liveChannel()` at the top level of the component function body.

### 4. Unused function parameter compiler error in Zig

Zig treats unused function parameters as compile errors (not warnings). If a server function ignores a parameter temporarily, discard it explicitly:

```zig
pub fn addToCart(sku: []const u8, qty: i64) !i64 {
    _ = sku;
    return qty;
}
```

### 5. Duplicate routes across files (`LYNZ010`)

If two `.lynz` files declare `//lyn:route GET /about`, `lynz check` reports diagnostic `LYNZ010: Duplicate route definition detected`. Run `./bin/lynz list` to see every registered route and which file defined it.

### 6. "Build failed" in the browser, or `LYNZ012` in the terminal

`lynz serve` shows a failed build on every page until you fix it (the error is also in the terminal, at its `.lynz` line). `LYNZ012` means an event handler or a value shown in markup uses Zig that the browser can't run, such as `std.fs` or a function that isn't in [Zig in the Browser](zig-in-the-browser.md). Other errors are the Zig compiler's own, about your server code.

### 7. `lynz builds each project into a Zig program ... could not find them`

`lynz serve` and `lynz build` need the lyn-zig sources. Run the `lynz` that `zig build` made in your clone (`./bin/lynz` or `zig-out/bin/lynz`), or set `LYN_ZIG_ROOT=/path/to/lyn-zig`.

---

## Try It Yourself

1. Add a **Clear** button to `my-app/ui/pages/index.lynz` that resets `draft = ""` and `saveCount = 0`.
2. Add a second server function `pub fn noteLength(note: []const u8) !usize { return note.len; }` and wire a button that calls it.
3. Run `../bin/lynz check` and `../bin/lynz list` to confirm `noteLength` appears under `Server RPCs`.
4. Open `http://127.0.0.1:8080/_lyn/studio`, click **Routes & RPC**, and watch your requests appear in the **Profiler** tab.

## Next Steps

- [Common Snippets & Cookbook](snippets.md) — ready-to-paste recipes for everyday tasks.
- [Components, State & Server Functions](components.md) — deep dive into `.lynz` syntax, reactivity, and `LYNZ001`–`LYNZ014`.
- [Pages, Layouts & SPA Navigation](pages.md) — the layout, dynamic `[slug].lynz` URLs and page parameters, and `lyn.Page`.
- [CLI & Scaffolding (`lynz`)](cli.md) — learn every `lynz` command and CI flag.
