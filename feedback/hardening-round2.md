# Lyn-Zig: hardening round 2 (H-36 to H-53)

- **Date:** 2026-12-17
- **Branch:** `hardening-round-2`, from `main` (2f6cc84, after v0.2.0)
- **Method:** each weakness was first shown on the old code, with a request to a server built in `ReleaseSafe` or with
  the new test added to the old source. Two exceptions are named under "Proof".

## Findings and fixes

| Item | Finding (severity) | Fix | Test |
|---|---|---|---|
| H-37 | **Critical.** One request without a login stopped the server: a multipart body with two delimiters in a row (`--B\r\n--B--`), a chunk size of `ffffffffffffffff`, or a body on a request that std takes as having none. | Own body reader (`src/http/wire.zig`) with checked arithmetic; multipart handles empty parts. | `request.zig` "multipart: two delimiters in a row don't stop the server"; `wire.zig` "chunked bodies are decoded with exact framing and no overflow"; `server.zig` "malformed requests are refused and never stop the server" |
| H-37 | **High.** Ambiguous framing was accepted (`Content-Length` with `Transfer-Encoding`, `+5`, `0_5`, `Content-Length :`, unknown codings). Behind a proxy one request could be answered as two. | `wire.checkHead`: 400, and the connection is closed. | `wire.zig` "request framing that another server could read differently is refused" |
| H-37 | **High.** Connections had no deadline: 512 half-sent requests took the server down. | `header_timeout_ms`, `transfer_timeout_ms`, `max_streams` in `ListenOptions`. | `server.zig` "stalled connections are closed and free their slot" |
| H-24 | **Critical** (`lynz serve`). A server function argument of 2^63-1 stopped the server. | Saturating arithmetic and bounds in the demo runtime. | `demo_runtime.zig` "extreme integers in server function arguments don't overflow" |
| H-13 | **High.** `lynz serve` ignored `//lyn:auth`, `//lyn:permission`, `//lyn:ratelimit` and `permission=`, also in production: anyone could read guarded pages and import tasks. | Enforced on pages, endpoints and server functions. Production does not start with guards that would not run. | `cli.zig` "lynz serve enforces //lyn:auth, //lyn:permission, //lyn:ratelimit and permission=" |
| H-13 | **High.** Guards that silently did nothing: misspelled or detached directives, options and constants that can't be read, a second permission, guards on layouts, `NotFound` and plain components, `RouteEntry.middlewares`, `permission=` on a component tag. | They run now, or are the compile error `LYNZ011`. Middlewares work on server functions too. Admin panels can ask the guard of the server functions (`attachRpc`). | `compiler.zig` "guards that would be ignored are errors", "permission on a component tag is compiled into a check"; `project.zig` "a guard on something that never runs it is an error", "a guard on a function that only the app itself calls is reported"; `app.zig` "a path that reaches a route is the one its middleware sees, and named middlewares run"; `admin.zig` "admin panels ask the guard of the server functions" |
| H-13 | **High.** `//admin` and `/admin/` reached `/admin` past a middleware that checks the path. | One normalized path for middleware and router. | `app.zig`, same test |
| H-45 | **High.** Anyone let into the Admin Console could give themselves every permission. | `admin.rbac` needed; nobody can hand out or change what they don't hold. | `admin.zig` "a limited admin can't grant, change or hand out more than they hold" |
| H-45 | **Medium.** Deleting a role kept its assignments, so a new role with that name was granted at once. Group and permission deletions did not reach the database. | Both are removed everywhere. | `permissions.zig` "a deleted role takes its assignments with it, in memory and in the database" |
| H-45 | **Medium.** Console login limits were per address only, and an IPv6 client has 2^64 of those. | Per /64 network, and 60 per minute in total. | `admin.zig` "admin logins are limited by the real address, by IPv6 network and for the account" |
| H-53 | **High** where user ids are chosen by users. Tokens were split from the left, so the user id `admin:0:99999999999` got a token for `admin` that never expires. | Claims are read from the right. | `auth.zig` "a revoked token can't come back in another spelling, and a user id can't carry its own expiry" |
| H-53 | **Medium.** A revoked token worked again with its signature in upper case. No way to end a user's other sessions. | Canonical signatures only; `destroyUserSessions`. | same, and "a password change ends the user's other sessions; expired ones are pruned" |
| H-47 | **High.** Memory errors under load: the shared SQLite connection, permission maps, session pointers, `MemoryCache`, the event bus. | Locks; sessions on the heap; copies where a slice could be freed. | `db.zig` "one connection can be used by many request threads"; `permissions.zig` "permissions can be edited while requests check them"; `auth.zig` "a session looked up by one request survives logins and logouts of others"; `cache.zig` "the memory cache is shared by threads without losing counts"; `queue.zig` "progress can be read while the job reports it" |
| H-47 | **High.** Another request's write joined an open transaction and was lost when that rolled back. | Transactions belong to a thread; others wait. | `db.zig` "a write from another thread doesn't join an open transaction" |
| H-47 | **Medium.** `setGrantOverride` in a request gave its permissions to all later visitors. | It applies to the calling thread and is refused during a request. | `app.zig` "permissions granted for a test or in a request don't reach other visitors" |
| H-48 | **High.** Component nodes pointed into a stack frame that was gone (crash or other data in the page). Large floats stopped the renderer. | Nodes are copied into a per-request arena; floats, tag names and style keys are checked. | `node.zig` "nodes returned by components stay valid after the component returns", "attribute numbers, tag names, style keys and permissions from data" |
| H-39, H-46 | **Medium.** Pages for a signed-in user had no `Cache-Control`; CORS answers had no `Vary`. | `private, no-cache` by default; `Vary: Origin` always. | `app.zig` "responses for one user are not left to shared caches"; `middleware.zig` "CORS answers that depend on the origin say so to caches" |
| H-43 | **High.** `lynz ui:install` wrote outside `ui/components` (`"name":"../../x"`) and replaced existing files. | Plain names only; `--force` to replace. | `uikit.zig` "a UI bundle can't write outside ui/components or over an existing file" |
| H-43 | **Low.** Studio changed things on `GET`, and named the organization's old name as its component source (it downloads nothing yet). | `POST` only; `lynjsx/zig-components`. | `studio.zig` "studio changes things only on POST, and keeps an edited component" |
| – | **Low** (development only). Studio's read-only SQL ran `PRAGMA user_version = 7` and `EXPLAIN PRAGMA foreign_keys = OFF`, which turns foreign keys off for the whole app. | A list of reading `PRAGMA`s, without values. | `studio.zig` "Studio's read-only SQL can't change the database or its settings" |
| H-48 | **High** where a page shows HTML from others. Lyn's own attributes in `html={...}` content (sanitizers keep `data-*`) started components and took over handlers, and a form with a control named `getAttribute` stopped every island: the server never wrote the mark (`data-pe-html`) that the browser looks for. | The node renderer and `lynz serve` write it. The browser also ignores `data-pe-re` there, and form controls named like DOM properties. | `tests/runtime_test.zig` (markers, forms, rows); `node.zig` "elements with html={...} are marked for the browser…"; `cli.zig` "lynz serve renders html={...} as marked content…" |
| H-48 | **High** where a site serves uploaded HTML as a download or sandboxed. In-page navigation showed it as a page and ran its scripts; scripts that the new page's own nonces would block ran too. | Only pages are swapped in, and only scripts that their policy allows run. | `tests/runtime_test.zig` (navigation) |
| H-48 | **Low.** `<object data="javascript:...">` was not checked; an element with the id `__lynZ` broke the z-index helpers. | `data` is a URL attribute on both sides; only a plain object is trusted. | `node.zig` "SSR: srcset checked…"; `tests/runtime_test.zig` (zindex) |
| H-44 | **Medium.** CSV export kept formulas; CSV import had no limits. | `'` before formulas; 100,000 rows, 1,000,000 cells. | `admin.zig` "CSV input is bounded" (the export was checked by hand) |
| H-36 | **Medium.** Work or memory that grows with input: JSON depth and keys, multipart boundaries, the limiter's sweep (quadratic), completed jobs, live channels, recorded events, cache entries. Redis and SMTP could hang a thread. | Limits, one-pass sweeps, timeouts. | `request.zig` "JSON bodies have a depth and a key limit", "multipart: long boundaries refused…"; `middleware.zig` "sweeping and evicting rate-limit buckets is one pass"; `queue.zig` "completed jobs are forgotten after a while"; `live.zig`, `events.zig`, `cache.zig` and `mail.zig` (H-36 tests) |
| H-38 | **Medium.** One mail field could hold several recipients. An unreadable `X-Lyn-Hops` counted as the first hop. | One address per field; unreadable is a loop. | `mail.zig` "one recipient field is one recipient"; `mesh.zig` "mesh tokens…" |
| H-40, H-52 | **Low.** Line breaks in logged paths and mail subjects; a file name could forge a GitHub annotation; CI actions were not pinned. | `security.logSafe`; escaping; pinned to commits, no stored credentials. | `project.zig` "GitHub annotations can't be forged by a file name" |
| – | **Low.** A malformed message stopped the language server. | Ignored. | `tests/fuzz_test.zig` |

Every parser is now fuzzed (`tests/fuzz_test.zig`, 14 targets): briefly with a fixed seed in `zig build test`, and for
this round with 1,000,000 inputs per target in `ReleaseSafe`.

**Proof.** The Redis and SMTP timeout tests were not run on the old code, where they would hang. The multi-address mail
and event findings were shown by the new tests only.

**Not affected:** child processes (H-42, there are none), unsafe deserialization (H-41), URLs built from `Host` (H-51,
there are none), temporary files (H-50).

## Upgrade notes

The table "Second Hardening Round" in [docs/standalone.md](../docs/standalone.md) lists what an app can notice. In
short: run `lynz check`, add `enforce=false` to permissions that a page only lists, register named middlewares with
`app.defineMiddleware`, and give your admins `admin.rbac`.

Smaller ones: `Connection.inTransaction` and `EventBus.assertDispatched` take mutable pointers; write hooks run outside
the connection's lock; multipart boundaries over 70 characters are refused; elements with `html={...}` carry a `data-pe-html` attribute, and
islands inside such content no longer start; `lynz new` writes `.env` with mode 0600.

## Left open

- **Guards check calls from outside.** A guarded function that a page calls itself while rendering still runs. This is
  the rule in all ports. `lynz check` only warns about a guarded function that nothing calls from the browser, because
  it can't see functions registered by hand.
- `AdminPanel.register` doesn't know the directives of a function: pass `ability`, or use `attachRpc`.
- The login limit for everyone together lets an attacker block new console logins while the attack lasts.
- Numeric role and group ids in the access-control tab shift after a deletion.
- A thread that ends inside a transaction blocks the connection for the others (they get `error.DatabaseBusy`).
- No TLS for Redis and SMTP, and no limit on the time to connect (std has none yet).
- Failed jobs and expired `DatabaseCache` rows are not pruned. Sessions, limits and revocations are per process.
- The example apps have server functions without guards, which anyone can call in `lynz serve`.
- `lyn.node.rawHtml` writes HTML as a part of the page, without an element to mark: islands in it start. Use `html` on an
  element for HTML from others.
- No automated test for the CSV export in `admin.html`.
