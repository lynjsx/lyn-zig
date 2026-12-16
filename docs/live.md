# Realtime `live()` Subscriptions, Broadcast & Events

## Realtime `LiveHub` (`src/live/live.zig`)

Subscribe component state directly to live server data with `lyn.live(listOrders())` or explicit `lyn.liveChannel("job:42", init)`:

```zig
var hub = lyn.live.LiveHub.init(allocator);
defer hub.deinit();

// Deny-by-default: only explicitly authorized patterns are readable by clients
try hub.channel("orders", null, null);
try hub.channel("job:*", authJobGuard, &auth_mgr);

// Auto-bump versions whenever SQLite writes to the `orders` table
try hub.watch("orders");
hub.bindDb(&conn);

app.mountLive(lyn.live.LiveHub.handleHttp, &hub);
```

### Protocol Modes

- **Multiplexed Polling + ETag `304`**: `GET /_lyn/live?channels=orders,job:1` returns JSON channel versions and an `ETag`. Unchanged polls short-circuit with HTTP `304 Not Modified` (zero body).
- **Native SSE Push**: `GET /_lyn/live?channels=orders&stream=1` responds with `text/event-stream`.
- **Scale-Out Transports**: Configure `hub.transport` for `.memory`, `.database`, `.redis` (via `lyn.cache.RedisResp2`), or `.mercure`.

## Domain Event Bus (`src/events/events.zig`)

```zig
var bus = lyn.events.EventBus.init(allocator);
defer bus.deinit();
try bus.listen("order.created", onOrderCreated, &ctx);
try bus.dispatch("order.created", "{\"id\":99}");

// Testing:
bus.fake();
try std.testing.expect(bus.assertDispatched("order.created"));
```

## Real-Time `BroadcastHub` (`/_lyn/events`)

```zig
var bc = lyn.events.BroadcastHub.init(allocator);
defer bc.deinit();
try bc.publish("room:general", "chat.message", "{\"text\":\"Hello Zig!\"}");
app.mountBroadcast(lyn.events.BroadcastHub.handleSse, &bc);
```
