# Hot Reloading (`/_lyn/hmr`)

## What You'll Learn

Nothing slows down learning web development like editing a CSS rule or component label, restarting your server, refreshing the browser, and re-typing your form inputs 50 times an hour.

Lyn-Zig ships a native, zero-dependency **Hot Module Reloading (HMR)** engine (`src/dev/hmr.zig`) paired with the embedded `runtime/hmr.js` client — directly inside `lynz serve`, with **no external file-watcher binary** and **no Node.js** required.

In this guide you will learn:

1. How `HmrHub` computes independent SHA-256 content fingerprints for **code** (`.lynz`, `.lzig`, `.zig`) and **CSS** (`.css`).
2. Why **CSS-only edits** hot-swap stylesheets without resetting scroll position or form state, while **`.lynz` edits** recompile and swap DOM in place while preserving island state.
3. How push **Server-Sent Events (SSE)** works by default and when to use the `--poll` fallback or `--no-hot`.
4. How the **`Build failed` page** shows check and Zig errors in the browser and clears after the rebuild that fixes them.

### Plain-English Mental Model: Two Separate Fingerprints (`code` vs. `css`)

Most simple live-reload tools do a blunt `window.location.reload()` on every file save, wiping out your form state and counter values.

Lyn-Zig's `HmrHub` tracks two independent 16-hex-character SHA-256 hashes:

- **`css` fingerprint**: Hashes every `.css` file inside `public/`.
- **`code` fingerprint**: Hashes the app's build status (`.lyn-cache/app/status/build.txt`), which `lynz serve` rewrites after every rebuild.

When you save `public/app.css`, **only** `css` changes — `hmr.js` updates `<link rel="stylesheet">` with a `?lyn-hmr=<timestamp>` cache buster and never touches the DOM or your `lyn.state()` variables. When you save `ui/pages/index.lynz`, `lynz serve` notices within 300 ms, rebuilds the app with `zig build` (a few seconds for a Debug build) and restarts it; the new status changes `code`, so `hmr.js` fetches the updated HTML and swaps the page in place while preserving island state, shared context, and scroll position. If the change doesn't compile, the old app keeps running and every page answers with a `Build failed` page (HTTP 500) listing Zig's errors at your `.lynz` lines, until you fix it. After the swap, each component's script runs on its own. One that throws in the browser is reported as a `lyn:error` event (`where: "hot reload"`), and the other islands still get their new code.

---

## Step 1: Running `lynz serve` in Each HMR Mode

```bash
# 1. Default: Live push SSE HMR + background watcher + auto-recompile
./bin/lynz serve --port 8080

# 2. Force JSON fingerprint polling fallback (useful behind proxies that buffer SSE)
./bin/lynz serve --poll --port 8080

# 3. Disable HMR completely (0 HMR scripts injected)
./bin/lynz serve --no-hot --port 8080
```

Expected startup output in default SSE mode:

```text
[lynz] building . (the first build compiles lyn-zig too: it takes a while)
Lyn-Zig dev server listening on http://127.0.0.1:8080 (HMR: push (SSE /_lyn/hmr))
  App:    http://127.0.0.1:8080/
  Studio: http://127.0.0.1:8080/_lyn/studio
  Admin:  http://127.0.0.1:8080/_lyn/admin
```

---

## Step 2: How the HMR Protocol Works End-to-End

1. **HTML Injection (`src/core/page.zig`)**: When `pg.hot = true`, every rendered page includes:
   - `<meta name="lyn-hmr" content="/_lyn/hmr">`
   - `<script src="/_lyn/lyn.js?v=..." data-lyn-runtime></script>`
   - `<script src="/_lyn/nav.js?v=..." data-lyn-runtime></script>` (`hmr.js` depends on `nav.js` for state-preserving DOM swaps)
   - `<script src="/_lyn/hmr.js?v=..." data-lyn-runtime></script>`
2. **Rebuilds (`lynz serve`, `src/cli/cli.zig`)**: every 300 ms `lynz serve` fingerprints the `.lynz` and `.lzig` files in `sources`, `lyn.json`, `.env` and the setup file. On a change it rebuilds and restarts the app (new and deleted files included, so new routes need no restart) and writes `ok …` or `error …` into the status file.
3. **Background Watcher Thread (`src/dev/hmr.zig`, in the app)**:
   - Scans `code_dirs` (the status file) and `css_dirs` (`.css`) every **`80 ms`** (`scan_interval_ms`), capping at `MAX_FILES = 5000` and skipping `node_modules`, `vendor`, `.git`, `storage`, `.lyn-cache`, `.zig-cache`, and `zig-out`.
   - Uses a **`25 ms` settle window** (`settle_ms`) so editors that perform atomic write-and-rename saves trigger a single clean push instead of two.
   - Re-hashes files modified within the last `3 seconds` (`RECENT_NS`) so rapid back-to-back saves within the same filesystem timestamp tick are never missed.
4. **Push SSE Stream (`GET /_lyn/hmr` with `Accept: text/event-stream`)**:
   - `HttpServer` hands SSE connections directly to `HmrHub.streamSse`, sending headers `Content-Type: text/event-stream; charset=utf-8`, `Cache-Control: no-store`, and `X-Accel-Buffering: no`.
   - Emits `retry: 1000` plus the initial fingerprint immediately, sends `: ping` keep-alive heartbeats every **`15 s`** (`heartbeat_ms`), and pushes:

```text
data: {"code":"9f4c1a0b2e3d4f5a","css":"7b8e2c1a9d0f3e4b","changed":["ui/pages/index.lynz"],"timing":{"lag":12.4,"scan":0.8,"settle":25}}
```

4. **Polling Fallback (`GET /_lyn/hmr` without `text/event-stream` or `--poll`)**:
   - Returns JSON `{"code":"...","css":"..."}` with `Cache-Control: no-store`. `runtime/hmr.js` automatically falls back to polling every `500 ms`.
5. **Live Compile Error Overlay**:
   - If you save a `.lynz` file with a compile error (e.g. `LYNZ002` or `LYNZ003`), `HmrHub.recompileProject` records the formatted diagnostics in `hub.last_error`.
   - The page returns HTTP `500` with `<title>Lyn error</title><pre>...</pre>`, which `hmr.js` displays in a clear error overlay.
   - The moment you fix the error and save again, `hub.clearError()` runs, the new `code` fingerprint pushes, and the overlay vanishes automatically!

---

## Step 3: Embedding `HmrHub` in a Custom Zig Dev Server

```zig
const std = @import("std");
const lyn = @import("lyn");

fn streamHmr(raw_ctx: ?*anyopaque, io: std.Io, http_req: *std.http.Server.Request) anyerror!void {
    const hub: *lyn.hmr.HmrHub = @ptrCast(@alignCast(raw_ctx.?));
    return hub.streamSse(io, http_req);
}

pub fn attachHmr(allocator: std.mem.Allocator, io: std.Io, app: *lyn.App) !lyn.hmr.HmrHub {
    var hub = lyn.hmr.HmrHub.init(allocator, io);
    errdefer hub.deinit();

    try hub.watchProject(io, ".", "ui", "public");
    app.hot = true;
    app.mountHmr(lyn.hmr.HmrHub.handleHttp, &hub);
    app.mountHmrStream(streamHmr, &hub);
    try hub.startWatcher();
    return hub;
}
```

---

## Where Does Each Line Run?

| Component | Runs On | Notes |
| --- | --- | --- |
| `Watcher`, `HmrHub`, `recompileProject`, `streamSse` | Native Zig Dev Server ONLY | Stopped cleanly by `defer hub.deinit();`. |
| `runtime/hmr.js` | Browser (dev mode only) | Never loaded when `pg.hot = false` (production). |

### What Reaches the Browser (Security)

- Always run production builds with `pg.hot = false` / `app.hot = false` (never mount `HmrHub` in production). With `app.production = true` (what `LYN_ENV=production` does for `lynz serve`) the App never routes to `/_lyn/hmr`, even if a hub is mounted.
- `/_lyn/hmr` and its SSE stream only answer local requests: a loopback peer, a loopback `Host` (`localhost`, `127.0.0.1`, `[::1]`), no header of a tunnel or proxy that names somebody elsewhere, and not cross-site. Anything else gets `403 {"error":"Lyn HMR is restricted to localhost in development mode"}`.
- The compile-error page and overlay are for local requests too: a visitor from elsewhere gets a plain `500` page without the errors. They HTML-escape the text, so a source snippet in it can't inject markup, and hide passwords in it (`postgres://••••••••@db.example`).
- In production, browsers keep `/_lyn/*.js` for a year, but only under the address with the version of the runtime (`/_lyn/lyn.js?v=...`), which changes when an upgrade changes the runtime. Any other address is answered with `Cache-Control: no-cache`.

---

## Common Mistakes & Troubleshooting

### 1. Editing a CSS file outside `public/`

The app watches `public/` (or the `public` path configured in `lyn.json`) for `.css` files, and `lynz serve` watches `sources` for `.lynz` and `.lzig` files. Place stylesheets inside `public/` so CSS hot swap detects them.

### 2. A `.zig` file your setup imports doesn't reload

`lynz serve` watches `.lynz` and `.lzig` files, `lyn.json`, `.env` and the setup file itself, not other Zig files the setup imports. Save the setup file (or restart `lynz serve`) after changing one. New and deleted `.lynz` files need nothing: they rebuild the app like any edit.

### 3. HMR does not connect through a reverse proxy, tunnel or LAN IP

HMR refuses any request that a tunnel or proxy makes for somebody elsewhere (`X-Forwarded-For`, `CF-Connecting-IP`, `Forwarded`, …) or whose `Host` is not a loopback name, so it does not work through a public tunnel or from another device on your network. A proxy on your own machine [has to pass on `Host` and the address](studio.md#tunnels-and-proxies-in-front-of-lynz-serve). Open the dev server directly as `http://localhost:8080` or `http://127.0.0.1:8080` (use `ssh -L 8080:127.0.0.1:8080 devbox` for a remote machine). If SSE still feels delayed, start the server with `./bin/lynz serve --poll`.

---

## Try It Yourself

1. Start `./bin/lynz serve examples/site --port 8080` and open `http://127.0.0.1:8080/`.
2. Increment the quantity to `5` on the home page, then change a color in `examples/site/public/site.css` and save — watch the styling update instantly while quantity stays at `5`!
3. Temporarily introduce a `LYNZ002` error (`<div html={x}><span>oops</span></div>`) in `index.lynz`, save to see the `Build failed` page, then undo and save to watch it disappear after the rebuild.

## Next Steps

- [Lyn Studio & Dev Error Page](studio.md) — inspect requests, routes, and diagnostics alongside HMR.
- [Editor Support & LSP 3.17 (`lynz lsp`)](editors.md) — get the same `LYNZ001`–`LYNZ014` diagnostics right inside your editor before you even hit Save.
- [CLI & Scaffolding (`lynz`)](cli.md) — review all `lynz serve` flags.
