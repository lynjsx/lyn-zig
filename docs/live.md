# Realtime `live()` Subscriptions, Broadcast & Events

## What You'll Learn

Building live dashboards, collaborative Kanban boards, and real-time order feeds usually requires configuring WebSocket brokers, serialization layers, and manual client reconciliation. Lyn-Zig makes live UI updates declarative and secure by default (`src/live/live.zig` and `src/events/events.zig`).

In this guide you will learn:

1. How `lyn.live("orders", openOrderCount())` and `lyn.liveChannel("job:42", init)` subscribe components to live updates in `.lynz`.
2. How `LiveHub` enforces **deny-by-default channel authorization** (`channel(pattern, guard, ctx)`).
3. How `LiveHub.watch(table)` + `LiveHub.bindDb(&conn)` automatically notify browsers whenever SQLite rows change — at both table (`orders`) and row (`orders:42`) granularity.
4. How `GET /_lyn/live` saves bandwidth with deterministic **ETag `304 Not Modified`** and can answer in the form of **Server-Sent Events** (`&stream=1`): one answer with what changed, which ends. A browser asks again; it is no connection that stays open.
5. How to decouple backend logic with `EventBus` and push custom SSE event streams via `BroadcastHub` (`/_lyn/events`), which is also **deny-by-default**.

### Plain-English Mental Model: Versioned Channels + ETag 304 + SSE

- Every live channel (like `"orders"`, `"tasks"`, or `"job:17"`) has a version number: that of its last event. The numbers of one `LiveHub` only go up. They follow the clock (milliseconds), so they don't start over when the app is started again: a page that is still open asks for what is newer than what it has seen, and goes on hearing.
- When SQLite inserts, updates, or deletes a row in a watched table, the DB write hook bumps the version of `"orders"` and `"orders:<row_id>"`. Inside a transaction, the bump waits until `COMMIT`; if the transaction rolls back, browsers are never told about it.
- Browsers check `GET /_lyn/live?channels=orders,tasks` (multiplexing multiple channels into one request):
  - If nothing changed, the `If-None-Match` ETag matches and the server replies with an instant empty **HTTP `304 Not Modified`**.
  - If a version changed (or when connected over SSE `GET /_lyn/live?channels=orders&stream=1`), the client sees the bumped version and refreshes only the subscribed component!

---

## Step 1: Writing Live Components in `.lynz`

Declare `lyn.live(...)` or `lyn.liveChannel(...)` at the top level of a component:

```zig
// ui/pages/orders.lynz
const std = @import("std");
const lyn = @import("lyn");

var open_orders: std.atomic.Value(i64) = .init(0);

pub fn openOrderCount() !i64 {
    return open_orders.load(.monotonic);
}

pub fn placeOrder() !i64 {
    const n = open_orders.fetchAdd(1, .monotonic) + 1;
    if (lyn.lynz.serve.live()) |hub| hub.notify("orders", "{}") catch {};
    return n;
}

//lyn:route GET /orders
pub fn OrderMonitor() lyn.Node {
    var open = lyn.live("orders", openOrderCount());
    var exportStatus = lyn.liveChannel("job:daily-export", "Idle");
    var placed = lyn.state(0);

    return (
        <main class="card">
            <h1>Live Order Queue</h1>
            <p>Open orders: <strong>{open}</strong></p>
            <p>Export job status: <strong>{exportStatus}</strong></p>
            <button onClick={() => placed = placeOrder()}>Place an order</button>
            <p>You placed order #{placed}</p>
        </main>
    );
}
```

- `lyn.live("orders", openOrderCount())` gives the value of server function `openOrderCount` (rendered by the server first). Whenever channel `"orders"` changes, the browser calls `openOrderCount` again over `POST /_lyn/rpc` and shows the new value: open the page in two tabs and place an order in one. The channel comes first; `lyn.live(&.{ "orders", "stock" }, load())` follows several. The arguments of the call are computed by the server and sent again with each refresh. The one-argument form `lyn.live(load())` is an error (`LYNZ013`).
- To follow a job of the queue, use `lyn.liveJob(ref)` ([Queue](queue.md)).
- `lyn.liveChannel("job:daily-export", "Idle")` starts at `"Idle"` and takes the payload of each `hub.notify("job:daily-export", payload_json)`.
- A server function changes a channel with `lyn.lynz.serve.live()`, the running app's `LiveHub` (`null` outside `lynz serve` and `lynz build` apps). A watched SQLite table does it on its own (Step 2).

When the compiler sees `lyn.live(...)` or `lyn.liveChannel(...)`, it automatically enables both `features.live = true` (`runtime/dist/live.js`) and `features.server = true` (`runtime/dist/server.js`). The app `lynz` builds allows exactly the channels its components name (deny-by-default, Step 2); to allow more, or to add guards and table watches, use the project's setup ([Projects](projects.md#the-apps-setup-bootstrap)), where `s.live` is the hub.

---

## Step 2: Mounting `LiveHub` with Deny-by-Default Authorization & DB Auto-Watch

**Crucial security rule:** `LiveHub` is **deny-by-default**. Any browser requesting a channel not matched by `hub.channel(...)` receives HTTP `403 {"error":"Forbidden live channel"}`.

```zig
const std = @import("std");
const lyn = @import("lyn");

// Guard callback: users may only subscribe to their own private channel `user:<their_id>`
fn guardOwnUserChannel(_: ?*anyopaque, req: *const lyn.Request, ch_name: []const u8) bool {
    const uid = req.user_id orelse return false;
    if (!std.mem.startsWith(u8, ch_name, "user:")) return false;
    return std.mem.eql(u8, ch_name[5..], uid);
}

// The caller owns `hub`: the app keeps a pointer to it, so it must outlive the server.
// (Returning a LiveHub by value would leave the app pointing at a dead stack copy.)
pub fn wireLiveHub(app: *lyn.App, hub: *lyn.live.LiveHub, conn: *lyn.db.Connection) !void {
    // 1. Authorize public and guarded channels (supports exact match or trailing `*`)
    try hub.channel("orders", null, null);                 // public channel
    try hub.channel("orders:*", null, null);               // row-scoped channels like orders:42
    try hub.channel("job:*", null, null);                  // job progress channels
    try hub.channel("user:*", guardOwnUserChannel, null);  // private per-user guard

    // 2. Watch SQLite tables so QueryBuilder writes bump versions automatically
    try hub.watch("orders");
    hub.bindDb(conn);

    // 3. Mount at GET /_lyn/live
    app.mountLive(lyn.live.LiveHub.handleHttp, hub);
}

// In a hand-written app's main(), next to the App:
//   var hub = lyn.live.LiveHub.init(allocator);
//   defer hub.deinit();
//   try wireLiveHub(&app, &hub, &conn);
```

In a `lynz` project the hub already exists and is mounted: do steps 1 and 2 in the project's setup on `s.live` (`try s.live.channel("user:*", guardOwnUserChannel, null);`, `try s.live.watch("orders");`) and skip the rest: it is bound to the database at `DB_PATH`.

### Triggering Notifications Manually

When something changes outside a `QueryBuilder` call (like a background job updating progress or an external webhook arriving), tell the channel. In a `lynz` project, server functions, jobs and tasks do it with `lyn.live.notify`:

```zig
try lyn.live.notify("orders", "{\"id\":1}");
```

With a hub of your own, call `hub.notify`:

```zig
try hub.notify("job:daily-export", "{\"percent\":75,\"message\":\"Writing CSV\"}");
```

In development, **Activity → Live Hub** in [Lyn Studio](studio.md#live-events-scheduled-tasks-and-mail) shows the channels with their newest event, and sends one to try a page with.

### More Than One Process

With a `DB_PATH` the channels are kept in the app's database (`_lyn_live`), so a change made by a worker or a replica reaches the pages of every other process on the machine. In your own binary, call `hub.useDb(conn)` for this.

Without a database the channels are in the server's memory, and gone when it ends. A page that is open meanwhile calls the functions of its `lyn.live` values once more then, so an event of the last moment isn't missed; a `lyn.liveChannel` keeps its value until the next event.

---

## Step 3: Domain `EventBus` & SSE `BroadcastHub` (`src/events/events.zig`)

Use `EventBus` to decouple backend side effects (for example: when an order is created, send an email and notify analytics without tangling them inside the HTTP handler), and `BroadcastHub` to stream named SSE events over `GET /_lyn/events?channel=<name>`.

Like `LiveHub`, **`BroadcastHub` is deny-by-default**: register every channel with `bc.channel(pattern, guard, ctx)`. A request for an unregistered channel gets `403 {"error":"Forbidden broadcast channel"}`, and a request without `?channel=` gets `400`.

```zig
const std = @import("std");
const lyn = @import("lyn");

fn logOrderEvent(_: ?*anyopaque, event_name: []const u8, payload_json: []const u8) void {
    std.log.info("Domain event {s}: {s}", .{ event_name, payload_json });
}

// `bc` lives in main next to `app` (app keeps a pointer to it), created with lyn.events.BroadcastHub.init(allocator)
pub fn setupEvents(allocator: std.mem.Allocator, app: *lyn.App, bc: *lyn.events.BroadcastHub) !void {
    // 1. In-process EventBus (supports exact event names or "*" wildcard listeners)
    var bus = lyn.events.EventBus.init(allocator);
    defer bus.deinit();

    try bus.listen("order.created", logOrderEvent, null);
    try bus.dispatch("order.created", "{\"id\":101,\"total\":2900}");
    std.debug.assert(bus.assertDispatched("order.created"));

    // In unit tests, call `bus.fake();` to record events in `bus.recorded` without running side-effect listeners!

    // 2. BroadcastHub for custom Server-Sent Events at /_lyn/events
    try bc.channel("chat", null, null);                     // public channel
    try bc.channel("user:*", guardOwnUserChannel, null);    // same guard type as LiveHub

    // Event names can't contain newlines (error.InvalidEventName);
    // multi-line data is sent as several `data:` lines, so it can't fake extra events
    try bc.publish("chat", "message", "{\"author\":\"Ada\",\"text\":\"Hello!\"}");
    app.mountBroadcast(lyn.events.BroadcastHub.handleSse, bc);
}
```

---

## Complete API Reference

### `LiveHub` (`src/live/live.zig`)

| Method | Signature | Purpose |
| --- | --- | --- |
| `init(allocator)` / `deinit()` | constructor / cleanup | Creates and frees rules, watched tables, versions, and payload cache. |
| `channel(pattern, guard, ctx)` | `!void` | Authorizes an exact channel name or trailing wildcard (`"job:*"`, `"*"`). |
| `watch(table_name)` | `!void` | Adds a SQL table name to the DB auto-notification set. |
| `bindDb(conn)` | `void` | Installs `conn.setWriteHook` so `QueryBuilder` writes auto-bump `table` and `table:<row_id>`. |
| `notify(ch_name, payload_json)` | `!void` | Gives the channel the next number and this payload. Can be called from any thread. |
| `versionOf(ch_name)` | `u64` | Returns current version number (`0` if never updated). |
| `authorize(req, ch_name)` | `bool` | Evaluates deny-by-default channel rules and guard callbacks. |
| `handleHttp(ctx, req)` | `!Response` | Serves `GET /_lyn/live?channels=a,b` (with ETag `304`) and `&stream=1` (`text/event-stream`). |

### `EventBus` & `BroadcastHub` (`src/events/events.zig`)

| Method | Purpose |
| --- | --- |
| `EventBus.listen(event_name, cb, ctx)` | Subscribes a callback to a specific event name or `"*"`. |
| `EventBus.dispatch(event_name, payload_json)` | Records event (the last 256; all of them when faked) and invokes matching listeners (unless `faked == true`). Can be called from any thread. |
| `EventBus.fake()` / `assertDispatched(name)` | Test helper to assert events fired without invoking side effects. |
| `BroadcastHub.channel(pattern, guard, ctx)` | Allows an exact channel name or trailing wildcard (`"room:*"`); with a guard, the guard decides per request. Nothing is allowed until you call it. |
| `BroadcastHub.authorize(req, ch_name)` | Evaluates the deny-by-default channel rules and guard callbacks. |
| `BroadcastHub.publish(channel, event, data_json)` | Appends SSE frame to a 512-message ring buffer. Returns `error.InvalidEventName` if the event or channel name contains CR, LF or NUL. |
| `BroadcastHub.handleSse(ctx, req)` | Streams matching channel events over `GET /_lyn/events?channel=...` (`400` without `channel`, `403` for a channel you didn't register). |

---

## Where Does Each Line Run?

| Piece | Runs On | Purpose |
| --- | --- | --- |
| `LiveHub`, `EventBus`, `BroadcastHub` | Native Zig Server | Holds channel versions, guards, and DB write hooks in RAM. |
| `lyn.live(...)` / `lyn.liveChannel(...)` | SSR + Browser (`live.js`) | Renders initial data via SSR, then connects to `/_lyn/live` to refresh on change. |

### What Reaches the Browser (Security)

- `LiveHub` **never** broadcasts raw SQL rows over `/_lyn/live` — it only sends channel version numbers (`{"versions":{"orders":1798009276812}}`), and the browser re-fetches authorized data via your protected Server RPC.
- Always register specific channel patterns (`"orders"`, `"user:*"` with a guard) instead of `"*"` in production so unauthenticated users cannot probe private channel names. The same goes for `BroadcastHub`, whose messages carry real data. (`lynz serve` allows only the channels that your components subscribe to.) The hub remembers at most 10,000 channels and forgets those that changed longest ago.

---

## Common Mistakes & Troubleshooting

### 1. Getting HTTP `403 {"error":"Forbidden live channel"}`

`LiveHub` denies every channel by default. Make sure you registered `try hub.channel("orders", null, null);` (or a wildcard pattern) during startup.

### 2. Database writes are not bumping `hub.versionOf("orders")`

Check three things:
1. You called **both** `try hub.watch("orders");` **and** `hub.bindDb(&conn);`.
2. You wrote through `conn.table("orders")` (`insertGetId`, `update`, `delete`, `upsert`). Raw `conn.exec(...)` SQL strings bypass `QueryBuilder` write hooks — call `try hub.notify("orders", "{}");` manually after raw SQL writes.
3. You are not still inside a transaction. Writes made after `conn.begin(...)` (or a raw `BEGIN`) are reported when the outermost `commit()` (or raw `COMMIT`) runs, and dropped on `rollback()`. This is on purpose: browsers never refresh for data that was never saved.

### 2b. `GET /_lyn/events` returns `403` or `400`

`BroadcastHub` is deny-by-default too. Register the channel with `try bc.channel("chat", null, null);`, and always pass `?channel=<name>`.

### 3. Nesting `lyn.live(...)` inside an `if` block (`LYNZ003`)

Move `var open = lyn.live("orders", openOrderCount());` to the top level of the component function.

---

## Try It Yourself

1. Follow `tests/e2e_test.zig` to open a `:memory:` SQLite DB, attach `LiveHub` watching `"tasks"`, and mount it on `lyn.App`.
2. Send a `GET /_lyn/live?channels=tasks` request via `AppTester`, read the `ETag` response header, send a second request with `If-None-Match: <etag>`, and verify HTTP `304`.
3. Insert a row into `tasks` via `conn.table("tasks")`, repeat the request with the old ETag, and verify it now returns HTTP `200` with the bumped version.

## Next Steps

- [Durable Job Queue & Live Progress](queue.md) — wire `Queue.setProgressListener` to `LiveHub.notify` for real-time progress bars.
- [Database, Migrations & ORM](database.md) — learn how `QueryBuilder` emits read/write events.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — see how Lyn-Zig also uses native SSE for instant dev reloads.
