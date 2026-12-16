# Cache & Pure-Zig Redis RESP2 (`src/cache/cache.zig`)

Lyn-Zig includes three zero-dependency cache drivers:

## 1. `MemoryCache` (TTL, Tags & Atomic Increment)

```zig
var cache = lyn.cache.MemoryCache.init(allocator);
defer cache.deinit();

try cache.putTagged("user:1", "{\"name\":\"Ada\"}", "users", 300, now_sec);
const hit = cache.get("user:1", now_sec);
_ = cache.flushTag("users"); // invalidates all keys tagged "users"

const count = try cache.increment("rate:hits", 1, now_sec);
```

## 2. `DatabaseCache` (`_lyn_cache` SQLite Table)

Persists cached entries across restarts in your SQLite database:

```zig
const dbc = lyn.cache.DatabaseCache{ .conn = &conn };
try dbc.put("catalog:v1", json_bytes, 600, now_sec);
if (try dbc.get(allocator, "catalog:v1", now_sec)) |val| {
    defer allocator.free(val);
}
```

## 3. Pure-Zig TCP RESP2 `RedisResp2`

Talk directly to Redis, Valkey, or Dragonfly over raw TCP with zero external C libraries:

```zig
const reply = try lyn.cache.RedisResp2.sendCommand(
    allocator,
    io,
    "127.0.0.1",
    6379,
    &.{ "SET", "session:1", "ok", "EX", "3600" },
);
defer allocator.free(reply);
```
