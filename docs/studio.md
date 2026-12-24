# Lyn Studio (`/_lyn/studio`) & Dev Error Page

Studio is a page with development tools at `/_lyn/studio`. `lynz serve` turns it on outside production, and it only answers this computer. Its page is the same in every Lyn port.

```bash
./bin/lynz serve examples/taskboard --port 8080
```

Open `http://localhost:8080/_lyn/studio`.

---

## The Page

| Tab | What it is for |
| --- | --- |
| Overview | How many components, pages, endpoints, functions and tables there are, how long the last build took, and requests with an error. **Cache**: the keys of `s.cache` with their size and the time left (never the values), **Forget** for one and **Flush** for all. **Environment**: the variables of `.env`. The value of a secret (a key with `SECRET`, `KEY`, `PASS`, `TOKEN`, `AUTH`, `PRIVATE`, `CREDENTIAL` or `DSN` in it) comes with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole). **Unmask** and **Copy** fetch the full value from `POST env/reveal`, which only Studio's own page can call and which only gives values loaded from `.env`, not the process environment |
| Routes & RPC | Every page, endpoint and server function: its path, its parameters, its file, and the directives that guard it. A form that calls a function, with its answer and time. The [services](microservices.md) of the app |
| Components | The [component graph](#the-component-graph): every component with its props, what it renders, the pages and their layouts, and who reads or changes each context |
| Auth & Middleware | [Acting as another account](#acting-as-another-account), the middleware around every request, and a table of what guards each page, endpoint and function |
| Database | Tables with their columns and rows, page by page. An SQL prompt whose result shows as a table, one column per field (`NULL` marked, JSON values shown inline; **JSON** shows the raw response). It runs one statement that reads; "Allow write queries" is needed for any other. A statement is stopped after 10 seconds; until then, what else in the app uses the database waits. [Migrations](database.md): run them, or undo the last batch. [Jobs](queue.md) with their progress and errors: run the waiting ones, try failed ones again, or remove them |
| Activity | What the app does while nobody looks: [live events, scheduled tasks and mail](#live-events-scheduled-tasks-and-mail) |
| UI & Generator | The [UI components](ui-components.md), to copy into the project; the [Online Explorer](#components-of-others); a form that writes a [page for a table](cli.md#scaffolding-ui-kit--editor-commands) (the same as `lynz make:crud`); and components as bundles, to take from one project to another |
| Profiler | The last 200 requests: status, time, user, the function that was called, its parameters and the SQL that each one ran, without passwords and the like. It starts empty after each rebuild |
| Diagnostics | What `lynz check` says, and the files that it checked |

A function without a directive can still look at the user itself: "Public" means that no directive guards it.

What Studio and the Admin Console say about an error has no password in it: an address keeps its server's name (`redis://••••••••@cache:6379`), and `password=...` and the values of the secrets in `.env` are hidden. The app starts without its database too, for example when the file is away or no database: Studio then shows what is wrong, and everything works once the file is back.

---

## Acting as Another Account

**Auth & Middleware** lists up to 50 accounts: those that `s.accounts(...)` gives, or those of the table of `s.useUsers(...)`, or of a table `users`. Click one, and the app treats this browser as that account until **Stop Impersonating**: `lyn.auth.user(req)`, `req.user_id`, `//lyn:auth`, `//lyn:permission` and `permission="..."` answer for it. It works on this computer in development only, with a signed cookie, and signs nobody in or out.

An app whose accounts aren't in a table lists them itself:

```zig
// app/boot.zig
const std = @import("std");
const lyn = @import("lyn");

fn team(allocator: std.mem.Allocator) ![]const lyn.lynz.serve.Account {
    return allocator.dupe(lyn.lynz.serve.Account, &.{
        .{ .id = "1", .name = "Ada", .email = "ada@example.com", .role = "admin" },
        .{ .id = "2", .name = "Ben", .email = "ben@example.com", .role = "member" },
    });
}

pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    s.accounts(team);
}
```

---

## Live Events, Scheduled Tasks and Mail

**Live Hub** lists the channels that pages may follow (`s.live.channel(...)` and those that a component names) and those that had an event, with the newest event of each. **Send** sends one as `lyn.live.notify("orders", "{\"id\":1}")` does, so the pages that follow the channel change. It says so when the app lets no page follow one of that name.

**Schedules** lists the tasks of `s.scheduler.call(...)`, when each runs next, and how its last run went: from `lynz schedule:work`, `lynz schedule:run`, `lynz serve --work` or this page. One whose expression can't be read says so, and runs only when you ask for it. **Run now** runs one task, once, due or not:

- in a process of its own, as `lynz schedule:run` does: no request and nobody signed in, the server's folder and environment. A task that crashes or ends its process doesn't take the server with it, and what it prints is in the terminal of `lynz serve`. It has to be registered in the setup file (`"bootstrap"` in lyn.json);
- it doesn't count as the run of this minute: the scheduler still has its own. A second Run now of a task that still runs is refused. `noOverlap()` also keeps it from running beside one of the scheduler's, when the app has a database or the server itself runs the tasks;
- Studio waits 30 seconds. Then the task goes on by itself, and how it ends is in the list later.

**Sent Mail** shows the last mails that the app gave to `lyn.mail.send`, or a `Mailer`, with what became of each: its addressees, its text, its HTML as it looks, and the names and sizes of its attachments. Links are listed beside it, to be copied (a sign-in, a new password). In the picture of the mail they don't work, nothing is loaded from the web, and no script runs. A queued mail is there once `lynz queue:work` has sent it.

### What is kept for these pages

The last 50 mails (8 MB in all, 256 KB of a text and of an HTML body, nothing of an attachment's content) and the last run of each task, in `.lyn-cache/studio`, which only your user can read. Live events are read from where they are: the app's database, or the memory of the server.

A mail can hold a link that signs somebody in. So nothing is kept

- in production, or in tests;
- by an app with a `main` of its own (below): only `lynz serve` and the commands of the app that `lynz` builds do;
- once `lynz serve` was started, and Studio last used, more than 24 hours ago, or on another computer than that one.

Mails older than 24 hours are deleted when the app starts, when it sends the next one and when Studio shows the list. **Clear** deletes all of them at once.

---

## Components of Others

The Online Explorer shows the components that a repository on GitHub shares: by default `lynjsx/zig-components`, or one that you name. Its page has the list, the code, the documentation and a demo of each. Read the code before you install a component: it becomes part of your app.

A demo is somebody else's code, compiled and run on your computer. `lynz` makes a small program of the component and its example, in a temporary folder that is removed afterwards:

- **What it may use is a list**: Zig that computes, the parts of `std` for lists, texts, numbers and times, and what a component uses of `lyn`. Everything else is refused with its line before anything is compiled, such as `@embedFile`, `@cImport`, `asm`, `extern`, `std.Io.Dir`, `lyn.db`, or another file.
- **The compiler runs in a sandbox.** It reads its own library, Lyn's source and the demo's folder, writes in that folder and in `.lyn-cache/demo-zig`, and has no network. Its command line is the same for every demo, without a `build.zig` and without a library to link.
- **The program runs in a smaller one**: no files, no network, no other programs, ten seconds, 512 MB of memory, and 5 MB for its page. It gets nothing of the app's `.env` or environment.

This needs macOS, or Linux 5.19 or newer with Landlock. Elsewhere, and on Windows, Studio runs no demos: look at the source of a component instead. A demo that fails, panics or shows nothing is an error with its text, never an empty page.

The page is shown in a sandboxed frame without access to Studio or the app. Studio still asks before it runs a demo of a repository other than the default one: only say yes to code you trust.

A branch can move between the moment you look and the moment you install, so each call first asks which commit the branch is at, and reads the files of that commit. `lyn-ui.lock.json` beside `lyn.json` records what was installed: repository, branch, commit, and the SHA-256 of what was read and written. Commit it with your code. The same commit must give the same bytes later, or nothing is written.

---

## The Component Graph

- Every component of the project (a `fn` that returns `lyn.Node`) as a box: pages (with their route), layouts (`Layout` of `ui/pages/layout.lynz` and of the folders under it) and components, in columns from the pages to what they render.
- **Renders**: an arrow from a component to each component it uses, labelled with the attributes it passes (`title, count, children`). Tags inside `{...}` count too (`{lyn.map(&rows, (r) => <Row item={r} />)}`). A layout's dashed arrow points to the pages it wraps.
- **Props** are the component's parameters, with their Zig types as written: a `?T` parameter is optional (the tag may leave it out), every other one is required. Zig parameters have no default values, so `default` is always `null`. `*lyn.Request` and `std.mem.Allocator` parameters are filled in by the server and aren't props.
- **Contexts**: shared browser state (`var cartCount = lyn.context("cartCount", 0);`) and request values that stay on the server (`lyn.serverContext([]const u8, "plan")`) as round boxes. An orange arrow goes from each component that writes a context (a handler assigns to the variable: `cartCount += qty`), a dotted one to each component that only reads it. Any function that calls `lyn.serverContext` reads that key, server functions included. The setup file (lyn.json `"bootstrap"`) is a writer of what it defines: `contexts.provide("theme", .allow, f)` or `.guard` gives the shared context `lyn.context("theme", ...)` starts with; `.server_only` (and `contexts.define`/`contexts.set` without a policy for the browser) is server context.
- A component's `id` is its file in the sources folder without its extension, and its name (`components/card.Card`): two files may each have a component of the same name.
- Click a box for its details: the props with their types, what it renders and with which props, who renders it (and a required prop they leave out), the layouts around it, and its contexts. Clicking a context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing renders, and files whose markup doesn't parse (`LYNZ001`), are listed when nothing is selected; the rest of the graph is still drawn.
- `GET /_lyn/studio/api/graph` answers the same data as JSON: `{components: [{id, name, file, line, kind, route, layouts, props: [{name, type, required, default}], renders: [{component, tag, props, line}], contexts: [{id, key, kind, access, variable}]}], contexts: [{id, key, kind, default, readers, writers}], problems: [{file, line, message}]}`. It is built from the same scan `lynz check` makes (`src/compiler/graph.zig`). Every Lyn port answers it in this shape and draws it with the same view (`src/dev/ui/studio-graph.js`, put into the Studio page).

---

## The API

The page gets its data from an API that you can use too. It is the same in every Lyn port.

```bash
S=http://localhost:8080/_lyn/studio/api
curl $S/db/tables
```

`GET`: `overview`, `routes`, `graph`, `services`, `middlewares`, `impersonation`, `db/tables`, `db/rows?table=notes&page=1&perPage=25`, `migrations`, `queue`, `live`, `schedules`, `mail`, `mail/message?id=...`, `cache`, `profiler`, `ui/catalog` and `diagnostics`. `live`, `mail` and `mail/message` need the header `X-Lyn-Studio: 1` as well: they show what the app sends to people.

A number that JavaScript can't hold (more than 2^53) comes as text, and bytes that are no text as a note of how many there are. `db/tables` has an `error` for a table that can't be read, and the others are all there.

Calls that change something are `POST`, with the header `X-Lyn-Studio: 1`. The body is a JSON object: anything else is a `400`, and a field of a wrong type a `422` that names it.

```bash
curl -H 'X-Lyn-Studio: 1' -H 'Content-Type: application/json' -d '{"sql":"SELECT COUNT(*) AS n FROM notes"}' $S/db/query
```

| `POST` | Body |
| --- | --- |
| `impersonation/start`, `impersonation/stop` | `{"id": "7"}` or `{"email": "ann@example.com"}` to start |
| `env/reveal` | `{"key": "APP_KEY"}`. Gives `{"key", "value"}` for a variable loaded from `.env`, or `404` |
| `db/query` | `{"sql": "..."}`. For anything but one statement that reads, add `"allowWrite": true` (exactly that: no other value counts): several run one after another, up to the first that fails, and a transaction without its `COMMIT` is rolled back |
| `migrations/run`, `migrations/rollback` | |
| `queue/work` | `{"queue": "mail", "maxJobs": 25}`: runs jobs that are due. Without a queue, of all of them |
| `queue/retry`, `queue/forget` | `{"id": "7"}`, or `{"all": true}` for all failed ones |
| `live/send` | `{"channel": "orders", "payload": "{\"id\":1}"}`: the payload is JSON in a text, 64 KB at most |
| `schedules/run` | `{"id": "0:digest"}`, with an `id` of `schedules` |
| `mail/clear` | |
| `cache/forget`, `cache/flush` | `{"key": "teas"}` to forget one |
| `profiler/clear` | |
| `ui/add` | `{"name": "Pagination"}`; `"force": true` writes over a file |
| `ui/crud` | `{"model": "product", "fields": "title price:float", "auth": true}` (`auth` adds `//lyn:auth`; the page needs its permissions either way), without `fields` for a table that is there |
| `ui/export`, `ui/install` | `{"file": "ui/components/Price.lynz"}`; `{"bundle": "..."}` |
| `ui/remote/install` | `{"file": "...", "commit": "..."}` |

`GET ui/remote` and `ui/remote/preview?file=...` read from GitHub, so they need the header too; `ui/remote/demo?...` answers only Studio's own frame. An error is `{"error": "..."}`: `400` for a call that can't be read or an app without a database, `404` for something that isn't there, `422` for a value that doesn't fit, `500` with the database's own words when it fails.

---

## Who Can Open It

Only a browser on this computer. On every request Studio looks at:

1. the address that connected: it has to be a loopback address (`127.x.x.x`, `::1`);
2. the headers in which tunnels and proxies name their visitor (see [below](#tunnels-and-proxies-in-front-of-lynz-serve)): each of them has to be this computer;
3. the `Host` header: `localhost`, `*.localhost` or an address. A name that leads to this computer could be another site's (DNS rebinding). For one of your own, such as `my-app.test` in `/etc/hosts`, put `LYN_STUDIO_HOSTS=my-app.test` in `.env` (more with commas between them);
4. `Origin` and `Sec-Fetch-Site`, with which a browser says that another site asks.

Anything else gets a `403` that says why. In production (`LYN_ENV=production`, `app.production = true`) Studio isn't there at all. Answers can't be framed or cached.

### Tunnels and proxies in front of `lynz serve`

One rule (`lyn.security.devRequestRefusal`) decides who is the developer, for Studio, `/_lyn/hmr`, the Admin Console without a password, its quick sign-in, and `//lyn:auth` routes of an app without users. Visitors of a tunnel or proxy get your pages, and `403` for these tools.

What counts is the address that connected. Every address in `X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`, `X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP`, `Forwarded` (`for=`) and headers whose names end like these (`X-Original-Forwarded-For`) has to be an address of your own machine, and every name in `X-Forwarded-Host` one of its names. What can't be read (`unknown`) counts as somebody elsewhere. `app.trusted_proxies` changes nothing here.

A proxy on your machine that only you use keeps working if it sends the `Host` you typed and addresses of your machine. nginx:

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

Apache sends `X-Forwarded-For` by itself, and needs `ProxyPreserveHost On`.

**What Lyn can't detect:** whatever passes on no address looks exactly like your own browser, and opens these tools to all its visitors. Never put one of these in front of a dev server that others can reach:

- raw TCP forwards: `ssh -R`, `ngrok tcp`, a port forwarded in your router;
- a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`.

To show somebody your app, use an HTTP tunnel such as ngrok or cloudflared, or run it in [production mode](standalone.md#step-4-production-mode-for-lynz-serve-lyn_envproduction). To use Studio on a remote machine yourself, `ssh -L` is fine: only you can connect to it.

---

## In an App Without `lynz`

If you embed `lyn.App` in your own `src/main.zig`, mount Studio **only** when `is_dev` is `true`:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn attachDevTools(
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *lyn.App,
    env: *const lyn.env.Env,
    conn: *lyn.db.Connection,
    hub: *lyn.live.LiveHub,
    q: *lyn.queue.Queue,
    profiler: *lyn.studio.Profiler,
    is_dev: bool,
) !?lyn.studio.Studio {
    if (!is_dev) return null; // and in production set app.production = true: Studio then never answers

    app.debug = true;
    app.on_request = lyn.studio.Profiler.recordHook;
    app.on_request_ctx = profiler;

    var stu = lyn.studio.Studio.init(allocator, app, profiler);
    stu.io = io;
    stu.project_dir = ".";
    stu.env = env;
    stu.db = conn;
    stu.live = hub;
    stu.queue = q;
    return stu;
}
```

`stu.scheduler = &scheduler;` lists your scheduled tasks. **Run now** runs one on a thread of your program then, so a task that ends the process ends your server. Sent Mail stays empty: only an app that `lynz` builds keeps mails.

Then mount `app.mountStudio(lyn.studio.Studio.handleHttp, &stu);` on a stable address (for example a local variable in `main` with `defer stu.deinit();`).

### `.lynz`-Mapped Dev Error Page

In development an error is told with the statement that it came from, the first one in your own files:

```text
error: GET /orders: SqlStepFailed: UNIQUE constraint failed: orders.item (ui/pages/orders.lynz:14)
```

The terminal says so for pages, components, endpoints, server functions, actions of the Admin Console, tasks and jobs. The page (as text) and the answer of a server function (`{"error": "..."}`, or an endpoint that is asked for `application/json`) say the same, with passwords hidden. An error of the compiler names the line in the `.lynz` file too, also inside markup of several lines. The place comes from Zig's error return trace, which only the `Debug` builds of development have: write `else => return err` in a `catch |err| switch (err)`, because `else => err` makes Zig forget it.

What went wrong is for you alone: the error's name on a failed page and the errors of a build that failed are shown to a browser at `localhost` on the computer that runs the server, by the same rule as Studio. A visitor from elsewhere, a colleague on your network or somebody behind a tunnel, sees a plain `500` page that says where the developer finds the rest: the terminal always has it. In production nobody sees more than `Internal Server Error`.

For custom error handlers during development, render a dark-themed diagnostic page showing the exact `.lynz` file and line number (the error name, file and message are HTML-escaped, so source snippets or request data in them can't inject markup, and passwords in the message are hidden). Ask `app.showsErrorsTo(req)` first: it is false in production and for everybody else.

```zig
if (app.showsErrorsTo(req)) {
    const err_html = try lyn.studio.renderDevErrorPage(
        req.allocator,
        "SqlStepFailed",
        "ui/pages/tasks.lynz",
        42,
        "UNIQUE constraint failed: tasks.slug",
    );
    return lyn.Response.htmlOwned(req.allocator, 500, err_html);
}
return lyn.Response.text(req.allocator, 500, "Internal Server Error");
```

---

## Common Mistakes & Troubleshooting

### 1. `403` from another machine or a container

Studio refuses requests that don't come from your own machine. In Docker, use `-p 127.0.0.1:8080:8080`; for a remote machine, bring its port to yours with `ssh -L 8080:127.0.0.1:8080 devbox`. Then open `http://localhost:8080/_lyn/studio`. A container's own bridge address counts as another machine: run the browser where the app runs, or forward the port into it.

### 2. The Profiler is empty in a custom Zig binary

Set both `app.on_request = lyn.studio.Profiler.recordHook;` **and** `app.on_request_ctx = &profiler;`.

### 3. Studio for operators

Studio is never there in production. For dashboards, CSV imports and user roles, use the [Admin Console](admin.md).

---

## Try It Yourself

1. Run `./bin/lynz serve examples/coop --port 8080`.
2. Click around the app (`/savings`, `/loans`, `/approvals`), then open `http://localhost:8080/_lyn/studio`.
3. Look at the requests you made in **Profiler**, and at **Components** to see how the pages are made.

## Next Steps

- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md): dashboards for people who don't write the app.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md): the development server.
- [Testing](testing.md): test Studio and the Profiler in `zig build test`.
