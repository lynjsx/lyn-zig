# Known Limits & Roadmap

## What You'll Learn

Honest engineering documentation tells you clearly what a framework does well **and** where its current boundaries lie — before you invest weeks into a project. This page explains the nine current architectural limits of Lyn-Zig `v0.4.0`, why each exists, and the cleanest workaround today.

---

## 1. Zig Compiler Version (`0.17.1+`)

- **Current Limit**: Lyn-Zig is built and verified specifically against **Zig 0.17.1+** (`std.Io`, `std.process.Init`, `std.Io.net`, unmanaged `std.ArrayList(.empty)`, and `std.Io.Writer.Allocating`). Earlier Zig versions (`0.13`, `0.14`, `0.15`) have incompatible standard library I/O APIs and will not compile.
- **Why**: Zig 0.17 introduced first-class explicit `std.Io` interfaces that allow Lyn-Zig's HTTP server, file watcher, storage, and SMTP/Redis TCP clients to remain 100% zero-dependency without external event-loop libraries.
- **Workaround**: Install Zig `0.17.1+` via your package manager or official Zig tarballs and confirm with `zig version`.

---

## 2. Database Drivers (SQLite3 Native Now; Postgres/MySQL Wire Drivers Planned)

- **Current Limit**:
  - **SQLite3** runs natively out of the box via direct C ABI declarations (`src/db/db.zig`, linked via `-Dsqlite=true` default).
  - **PostgreSQL, MySQL, and SQL Server (`sqlsrv`)** are supported in the **SQL Dialect & QueryBuilder layer** (correct identifier quoting `"col"` / `` `col` `` / `[col]`, parameter placeholders `$1` / `?` / `@p1`, and `FOR UPDATE`), while direct pure-Zig TCP wire-protocol drivers for Postgres and MySQL are planned as optional future modules.
- **Workaround**: For single-server apps, SQLite3 in WAL mode comfortably handles tens of thousands of reads per second and thousands of writes per second. When scaling horizontally across multiple nodes, pair SQLite read-local services or `--split` workers with `RedisResp2` caching and `S3Disk` object storage — or wrap your preferred Postgres client inside a Zig server function.

---

## 3. JSON-Serializable Island State & RPC Arguments

- **Current Limit**: Values stored in `lyn.state()`, shared via `lyn.context()`, or passed across `POST /_lyn/rpc` must be **JSON-serializable** (strings, numbers, booleans, `null`, arrays, and plain structs/objects). You cannot store a `*lyn.db.Connection`, an `std.mem.Allocator`, a file descriptor, or a Zig function pointer inside `lyn.state()`.
- **Why**: Island state is serialized into `<script type="application/json" data-pe-state="...">` on SSR so the browser runtime can hydrate it cleanly, and RPC payloads travel as JSON over HTTP.
- **Workaround**: Keep handles (`Connection`, `AuthManager`, `Queue`, `LiveHub`, `LocalDisk`) in server-side Zig structs (`ctx`), and pass only lightweight IDs and display data (e.g., `task_id: i64`, `title: []const u8`) across the browser boundary.

---

## 4. Browser Expressions vs. Full Zig Language Features

- **Current Limit**: Code inside `.lynz` browser event handlers (`onClick`, `onInput`, etc.) and reactive JSX expressions is translated to JavaScript by the compiler (with the tree-shaken helpers in `runtime/zig.js`). [Zig in the Browser](zig-in-the-browser.md#step-3-what-browser-code-can-be) lists what is translated: `if`/`switch`/`while`/`for`, labeled blocks, optionals, `catch`, `orelse`, slices, `++`, struct literals and the listed `std` and `lyn` calls. Anything else, such as a `switch` prong with a capture, wrapping or saturating operators, `comptime`, pointers, `std.fs`, C interop or a call that is neither a project function nor a browser helper, is reported by `lynz check` as `LYNZ012` (`LYNZ014` in a local or a `return` that depends on state) instead of becoming broken JavaScript.
- **Why**: Browsers execute JavaScript, not native x86_64/ARM64 machine code — and shipping a multi-megabyte WebAssembly runtime would defeat Lyn-Zig's zero-JS static page and tiny-island philosophy.
- **Workaround**: Put any systems-level Zig code (crypto, SIMD, SQLite, file I/O, C interop, heavy computation) in a top-level `pub fn` server function and call it directly from `onClick`. Lyn-Zig turns it into a typed `POST /_lyn/rpc` call automatically.

---

## 5. Production TLS Termination & Multi-Node LiveHub

- **Current Limit**:
  - `lyn.HttpServer` speaks native HTTP/1.1 over TCP; it does not terminate TLS/HTTPS directly.
  - `LiveHub`'s default `.memory` transport broadcasts version increments within a single process.
- **Workaround**:
  - Place **Caddy**, **Nginx**, or **Cloudflare Tunnel** in front of `lyn.HttpServer` for automatic TLS 1.3 + HTTP/2 + HTTP/3, list the proxy in `app.trusted_proxies`, and set `app.security_headers = .{ .hsts_max_age = 31536000 }` (HSTS is only sent on requests that arrived over HTTPS).
  - For multi-replica real-time fan-out, use `RedisResp2` / Mercure transport hooks alongside `--split` microservices.

---

## 6. Outbound Connections: No TLS for SMTP and Redis; No HTTP Mail Drivers

- **Current Limit**:
  - `Mailer.sendSmtp` and `RedisResp2` connect over plain TCP. There is no TLS/STARTTLS. A server that stops answering gives an error after 30 seconds (SMTP) or 10 seconds (Redis), but the time to connect is up to the operating system.
  - Because a password must not travel in clear text, `sendSmtp` refuses SMTP AUTH to any server that is not on loopback (`error.SmtpAuthRequiresTls`).
  - The Resend, Postmark and Mailgun transports are not implemented: `mailer.send` returns `error.TransportNotImplemented`. Only the JSON body (`Mailer.buildApiPayload`) is provided.
  - Each open `/_lyn/hmr` SSE connection keeps one server thread (development only; local requests only, and counted in the 512-connection cap).
- **Why**: Zig 0.17.1's `std.Io.Threaded` cannot yet connect with a timeout. Rather than pretend, Lyn-Zig reports these gaps as errors.
- **Workaround**: Run a local mail relay (Postfix, or `stunnel` in front of your provider) and a local or private-network Redis; call them on `127.0.0.1`. Send through HTTP mail APIs with your own HTTPS client using `buildApiPayload`. Send mail from a queue job (see [Queue](queue.md)), so a slow mail server never blocks a web request.

---

## 7. Numbers and Maps Crossing into the Browser

Island state, RPC results and live events reach the browser as JSON, and browser code sends JSON back. The browser keeps each map's key order and key type, so iterating a map there gives the order the server wrote. `tests/parity_test.zig` checks this against the server's Zig on every `zig build test`. A few differences come from JavaScript itself:

- **Current Limit**:
  - **Integers past 2^53.** A JavaScript number is an `f64`, so an integer beyond plus or minus 9007199254740991 (2^53 − 1) loses precision in the browser. This covers a large `u64` or `i64`, or a `comptime_int` such as `1 << 60`. For example, `std.math.maxInt(u64)` arrives as `18446744073709552000`. Lyn never changes its type: it is written as a JSON number and arrives as a number (the nearest `f64`), never as a string.
  - **A whole float is an integer in the browser.** `std.json` writes `@as(f64, 2.0)` as `2` (and `1e21` as `1000000000000000000000`), so browser code cannot tell an `f64` 2.0 from an `i64` 2. The server's own `std.json.Value` reads it back as `.integer` too. A float with a fraction (`2.5`, `0.1`, an `f32`) and `-0.0` arrive as floats.
  - **`fmt` width on a signed integer.** Zig writes `{d:4}` of an `i64` 42 as `" +42"`. The browser cannot tell signed from unsigned, so it writes `"  42"`.
  - **NaN and infinity become `null`.** JSON has no NaN or infinity, so `lyn.rpc.encodeValue` writes NaN, `inf` and `-inf` as `null`, as the browser's `JSON.stringify` does. It writes island state, the results of `.lynz` server functions, `lyn.rpc.okValue` results and `Response.jsonValue` bodies. (`std.json` itself writes NaN as the string `"nan"` and infinity as a bare `inf`, which is not valid JSON: if you write JSON with `std.json` or `Response.jsonRaw` yourself, keep them out, or use `encodeValue`.) A NaN in state reads back as `null` in the browser.
  - **Maps without an order.** The browser keeps the order the server wrote. `std.json.ObjectMap`, `std.json.ArrayHashMap` and structs write theirs in insertion or declaration order (`@"10"` fields included). `std.HashMap` and `std.StringHashMap` have no defined order, and `std.json` cannot write them. If you write one yourself by iterating it, the browser keeps that iteration order, which is not the insertion order.
  - **Removing keys.** A key deleted in the browser leaves the others in place, as `orderedRemove` does. `swapRemove` on the server moves the last key into the gap, so the two orders differ after a removal.
  - **Bytes that are not UTF-8.** Browser strings are Unicode text. `lyn.rpc.encodeValue` (state, `.lynz` server function results, `okValue`, `Response.jsonValue`) writes a `[]const u8` that is not valid UTF-8, including a `slice` that cuts a multi-byte character, as a string with U+FFFD for each bad byte, in values and in map keys. `std.json` itself writes such a slice as an **array of numbers** (`"h\xc3"` becomes `[104,195]`), so JSON you write with `std.json` directly does not get this: use `encodeValue`.
  - **Strings the browser sends.** A JavaScript string may hold a lone UTF-16 surrogate (half of an emoji, from slicing). JSON with one is refused by the server's parser, so the runtime sends each lone surrogate as U+FFFD: an RPC call or state with one still arrives, with U+FFFD in its place.
- **Why**: JSON has one number type, and the browser reads it as an `f64`. JavaScript strings are UTF-16 text, not bytes.
- **Workaround**: Send large IDs and counters as strings. `std.json.Stringify` option `.emit_nonportable_numbers_as_strings = true` writes every integer past 2^53 as a string. Format floats for display with `fmt("{d:.2}", x)`. Use `std.json.ArrayHashMap` or `std.json.ObjectMap` for maps whose order matters, and `orderedRemove` to remove keys.

---

## 8. Depth and Size Limits

Recursion and big inputs fail the one request, never the server. These are the limits, and what you get past them:

| What | Limit | Past it |
| --- | --- | --- |
| `lyn.node` tree depth in one render (elements, fragments, islands, gated content) | 1,000 levels (`lyn.node.max_render_depth`) | `error.RenderTooDeep`: a `500` for that request. 1,000 levels fit a server thread's 16 MiB stack, and the 8 MiB main thread, many times over; browsers stop nesting at 512 anyway. |
| JSON request bodies (`req.parseJsonBody`, `POST /_lyn/rpc`) | 128 levels, 10,000 keys in one object, 1 MiB for RPC | `400` with `{"error": ...}` (also when an endpoint does `try req.parseJsonBody(...)`) |
| JSON that isn't JSON (a syntax error, a duplicate key, a lone surrogate escape) | | `400 {"error":"Invalid JSON body"}` from endpoints, `400 {"error":"Invalid JSON RPC body"}` from RPC |
| JSON written by `lyn.rpc.encodeValue` | 256 levels (`max_json_output_depth`, `std.json`'s own limit) | `error.JsonTooDeep` (`std.json` would panic) |
| Calls in one `{"batch": [...]}` RPC request | 100 | `400` |
| Request headers | 100 headers (`lyn.wire.max_header_count`), 16 KiB for the request line and headers together | `431 Request Header Fields Too Large`, connection closed |

---

## 9. What `lynz` Projects Don't Do Yet

`lynz serve` and `lynz build` turn a project into one Zig program. These parts of the framework are not wired into that program yet:

| Not yet | What happens | Do this instead |
| --- | --- | --- |
| `lyn.call(...)` in a component | `LYNZ013` | Call the server function in an event handler (`saved = save(draft)`), or keep a value fresh with `lyn.live("channel", load())`. |
| More than one layout (nested layouts) | Only `pages/layout.lynz` wraps pages | Put shared sections in components and use them in each page. |
| A component tag inside markup the browser renders (a `lyn.map` or `if` that uses state, or the returns of a component whose state decides what it returns) | `LYNZ013` | Write the markup inline, or render the component outside the reactive block. |
| Browser helpers such as `formatNumber(...)` or `lyn.sum(...)` directly in markup (`{formatNumber(total, 2)}`) | `lynz check` passes, but the build fails: `use of undeclared identifier 'formatNumber'` | Use them in event handlers and store the result in state. |
| `//lyn:service` forwarding (`LYN_SPLIT_SERVICES`, `--service`) | The app runs every function itself | Wire `Mesh` yourself ([Microservices](microservices.md)). |
| The `pages` key of `lyn.json` | Ignored: pages are always `<sources>/pages/` | Keep pages in `ui/pages/`. |
| Importing your own `.zig` files from a `.lynz` file by relative path | `lynz check` passes, the build fails with `unable to load` | Import them in the setup file and reach them as `@import("bootstrap")` ([Projects](projects.md#the-apps-setup-bootstrap)). |
| `std.Io` in server functions and endpoints | Not passed in | Keep `s.io` from the project's setup. |

---

## Summary Comparison Table

| Area | Available Today (`v0.4.0`) | Planned Roadmap |
| --- | --- | --- |
| Core SSR, Islands, RPC, SPA, HMR | Production-ready, leak-tested | `lyn.call`, nested layouts, more of Zig in the browser (section 9) |
| SQLite3 WAL, Migrations, `ModelRepo` | Native C ABI, zero packages | Optional pure-Zig Postgres & MySQL TCP drivers |
| Auth, PBKDF2, Sessions, OAuth PKCE, RBAC | Complete (7 `lyn_*` SQL tables) | WebAuthn / Passkey helpers |
| Admin Console (`/_lyn/admin`) & Studio | Complete (9 renderers, CSV, RBAC) | Custom chart themes & audit export |
| Microservices (`Mesh`, `split:plan`), Queue, Cron, S3 SigV4 | Libraries complete, zero-dependency; `lynz serve` doesn't forward `//lyn:service` yet | Forwarding in the app `lynz` builds; HTTP/2 client pool for the mesh |
| Mail (SMTP) & Redis clients | Plain TCP, loopback AUTH only | TLS/STARTTLS, connect timeouts, HTTP mail API drivers |
| LSP 3.17 (`lynz lsp`) & VS Code Extension | Diagnostics, hover, completion, symbols | Cross-file go-to-definition & rename |

---

## Where Each Boundary Applies

| Boundary | Applies During SSR (Zig Server)? | Applies in Browser JS? | Recommended Pattern |
| --- | --- | --- | --- |
| Zig `0.17.1+` `std.Io` | Yes | No | Pin Zig `0.17.1+` locally and in CI (`mlugg/setup-zig@v2`). |
| Native SQLite3 vs. Postgres/MySQL wire drivers | Yes | No | Use WAL SQLite3 natively; scale out with `--split` + `RedisResp2` + `S3Disk`. |
| JSON-serializable state (`lyn.state` / `lyn.context`) | Initial serialization | Hydration & updates | Keep handles in server `ctx`; pass scalar IDs and display structs across JSON. |
| Browser expression lowering (`__pe.zig.*`) | No (full Zig works in SSR & RPCs) | Yes | Keep UI formatting in handlers; call a top-level `pub fn` RPC for systems Zig. |
| Integers past 2^53, whole floats, unordered hash maps | Serialization | Hydration & updates | Send big integers as strings; use `ArrayHashMap`/`ObjectMap` and `orderedRemove` for ordered maps. |
| NaN/inf, bytes that aren't UTF-8 | Serialization (`encodeValue`) | Reads `null` and U+FFFD | Write JSON with `lyn.rpc.encodeValue` / `Response.jsonValue`, not `std.json` directly. |
| Render depth, JSON depth, header count | Yes | No | See [section 8](#8-depth-and-size-limits). |
| HTTPS / TLS termination | Yes (`lyn.HttpServer` is HTTP/1.1) | Browser sees HTTPS | Put Caddy, Nginx, or Cloudflare Tunnel in front, set `app.trusted_proxies`, and enable HSTS. |
| Outbound SMTP / Redis (no TLS) | Yes | No | Use a local relay or TLS tunnel on `127.0.0.1`; send mail from queue jobs. |

### What Reaches the Browser (Security)

Understanding these limits protects your app as well as your schedule: because full Zig `std.fs`, SQLite handles, and server structs cannot cross the JSON boundary, server internals are structurally isolated from the browser by design.

---

## Common Mistakes & Troubleshooting

### 1. Trying to build Lyn-Zig with Zig `0.14` or `0.15`

Compile errors mentioning missing `std.Io` or `std.process.Init` mean your installed `zig` binary predates `0.17.1`. Upgrade Zig and verify with `zig version`.

### 2. Attempting to store a `lyn.db.Connection` or `std.mem.Allocator` in `lyn.state()`

`lyn.state()` values must serialize cleanly to JSON for browser hydration. Store handles on your server context struct and keep only IDs, strings, numbers, booleans, arrays, and plain structs in reactive state.

### 3. Writing `std.fs` or C interop inside `onClick={() => ...}`

Event handlers compile to JavaScript and cannot access the server filesystem or C libraries directly. Move that code into a top-level `pub fn` server function in your `.lynz` file and call it from `onClick` — Lyn-Zig turns it into a CSRF-protected `POST /_lyn/rpc` call automatically.

### 4. Expecting `lyn.HttpServer` to load `.pem` TLS certificates directly

Lyn-Zig intentionally leaves TLS termination to battle-tested reverse proxies (Caddy, Nginx, Cloudflare Tunnel) so certificate rotation, ALPN, and HTTP/2/3 stay zero-maintenance.

---

## Try It Yourself

1. Check your toolchain and freestanding build compatibility right now:

```bash
zig version
zig build -Dsqlite=false
zig build && zig build test
```

2. Inspect `examples/taskboard/ui/pages/index.lynz` to see how a real app splits browser-friendly state (`draft`, `priority`, `filterPrio`) from server-side SQLite RPCs (`createTask`, `moveTask`, `deleteTask`) and a splittable service (`//lyn:service analytics`).

---

## Next Steps

- [Getting Started](getting-started.md) — try Lyn-Zig hands-on in 15 minutes.
- [Standalone Native Zig Binaries](standalone.md) — see the recommended Caddy/Nginx TLS deployment setup.
- [Contributing](contributing.md) — help build roadmap items!
