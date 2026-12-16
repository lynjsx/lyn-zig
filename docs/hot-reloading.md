# Hot Reloading (`/_lyn/hmr`)

Lyn-Zig ships full native Hot Module Reloading (`src/dev/hmr.zig` + embedded `runtime/hmr.js`) directly inside `lynz serve` — matching `phpeir`'s push SSE + polling protocol with **no separate watcher binary** needed.

## How It Works

1. When `lynz serve` runs in development mode, every rendered HTML page includes:
   - `<meta name="lyn-hmr" content="/_lyn/hmr">`
   - `<script src="/_lyn/lyn.js">` -> `<script src="/_lyn/nav.js">` -> `<script src="/_lyn/hmr.js">`
2. A background native Zig watcher thread scans your `sources` (`.lynz`, `.zig`) and `public` (`.css`) directories with content-hashed SHA-256 fingerprints (`code` and `css` computed independently, skipping `node_modules`, `.git`, `.lyn-cache`, `.zig-cache`, `zig-out`, `storage`).
3. **Push SSE Mode (default)**: `runtime/hmr.js` opens `new EventSource('/_lyn/hmr')` (`Accept: text/event-stream`). The server holds an open SSE stream (`retry: 1000`, `: ping` heartbeats every 15 s) and pushes `data: {"code":"...","css":"...","changed":[...],"timing":{"lag":...,"scan":...,"settle":...}}\n\n` the millisecond a file is saved.
4. **Polling Fallback (`--poll`)**: Non-EventSource clients or `lynz serve --poll` receive JSON `{"code":"...","css":"..."}` on `GET /_lyn/hmr`, which `runtime/hmr.js` automatically falls back to polling every 500 ms.
5. **State-Preserving Swap & CSS Hot Reload**:
   - **CSS-only edits** (`css` changed, `code` unchanged): `hmr.js` reloads only `<link rel="stylesheet">` tags with a `?lyn-hmr=<ts>` cache buster — 100% of DOM, scroll position, and island state remain untouched.
   - **`.lynz` / `.zig` edits** (`code` changed): the watcher automatically recompiles `.lynz` files into `.lyn-cache/gen/`; `hmr.js` fetches the updated page and swaps it in place while preserving island state, shared context values, and scroll position.
   - **Live Compile Error Overlay**: if a saved `.lynz` file has a syntax or reactivity error, the page returns HTTP 500 with `<title>Lyn error</title><pre>...</pre>`, which `hmr.js` displays in a dismiss-on-save red overlay and clears automatically once fixed.

## CLI Options

```bash
# Default: live push SSE HMR + auto-recompile
./bin/lynz serve --port 8080

# Force JSON fingerprint polling mode
./bin/lynz serve --poll --port 8080

# Disable HMR completely
./bin/lynz serve --no-hot --port 8080
```
