# Cache & Pure-Zig Redis RESP2

## What You'll Learn

Running the same expensive SQL query or external HTTP calculation on every page load slows down your app and wastes CPU. Caching stores a computed result temporarily under a string key with a **Time-To-Live (TTL)** so repeated reads return in microseconds.

In this guide you will learn:

1. How to use `MemoryCache` with TTL expiration, atomic integer counters, and **tag-based invalidation** (`putTagged` / `flushTag`).
2. How to persist cached entries across restarts in SQLite with `DatabaseCache` (`_lyn_cache`).
3. How to keep the cache in files or in Redis, with TLS and a password, through settings in `.env`.
4. How to implement the **cache-aside pattern** safely without leaking heap memory.

## The Cache of a `lynz` Project

`lyn.cache.remember` gives the kept value, or runs the function and keeps what it returns:

```zig
pub fn visits(allocator: std.mem.Allocator) !i64 {
    return lyn.cache.remember(i64, allocator, "visits", 60, countVisits, .{});
}

fn countVisits() !i64 {
    return 42; // a slow query
}
```

The value can be anything that can be JSON; the last argument is a tuple with the function's arguments. An error is not kept.

```zig
try lyn.cache.put("motd", "Closed on Monday", 3600); // seconds; null keeps it
const motd = try lyn.cache.get(allocator, "motd"); // ?[]u8
try lyn.cache.forget("motd");
const n = try lyn.cache.increment("hits", 1, 60);
```

`.env` says where it is kept:

```bash
CACHE_STORE=redis           # memory (default), file, database, redis
CACHE_PREFIX=myapp:
CACHE_PATH=storage/cache    # file
REDIS_ADDR=127.0.0.1:6379   # redis
REDIS_USERNAME=
REDIS_PASSWORD=secret
REDIS_DB=0
REDIS_TLS=true
```

`memory` is one process's own: with `--split`, several servers or a worker, use `database` (one machine) or `redis`.

### Plain-English Mental Model: Choosing the Right Cache Store

| Store (`lyn.cache.*`) | Where Data Lives | Survives Restart? | Shared Across Multiple Servers? | Best For |
| --- | --- | --- | --- | --- |
| `MemoryCache` | Process RAM (`StringHashMapUnmanaged`) | No | No | Single-binary apps, hot fragments, counters, tagged invalidation. |
| `DatabaseCache` | SQLite `_lyn_cache` table | Yes | Within shared DB | Zero-infra persistent caching on a single server. |
| `FileCache` | Files in a folder | Yes | Processes of one machine | A cache without a database. |
| `RedisCache` | External Redis / Valkey server, also over TLS | Configurable | Yes | Multi-node deployments and `--split` microservices. |

---

## Step 1: In-Memory Cache with TTL, Tags & Counters (`MemoryCache`)

Every method takes an explicit `now_sec: i64` Unix epoch timestamp (available from `app.currentEpochSec()`), making expiration logic 100% deterministic and effortless to unit test without sleeping!

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn memoryCacheWalkthrough(allocator: std.mem.Allocator, now_sec: i64) !void {
    var cache = lyn.cache.MemoryCache.init(allocator);
    defer cache.deinit();

    // 1. Store a value with a 60-second TTL
    try cache.put("homepage:kpis", "{\"users\":42}", 60, now_sec);

    if (cache.get("homepage:kpis", now_sec + 10)) |hit| {
        std.debug.print("Cache HIT: {s}\n", .{hit});
    }

    // After TTL passes, get() returns null and automatically evicts the stale entry
    std.debug.assert(cache.get("homepage:kpis", now_sec + 61) == null);

    // 2. Group related keys under a tag and flush them together
    try cache.putTagged("product:matcha", "{\"price\":2900}", "catalog", 300, now_sec);
    try cache.putTagged("product:kyusu", "{\"price\":8400}", "catalog", 300, now_sec);

    // When an admin updates catalog pricing, flush all "catalog" entries in one call
    const evicted = cache.flushTag("catalog");
    std.debug.print("Flushed {d} catalog cache entries\n", .{evicted});

    // 3. Fast integer counter (creates key if missing)
    const views1 = try cache.increment("page:views:/", 1, now_sec); // 1
    const views2 = try cache.increment("page:views:/", 5, now_sec); // 6
    _ = .{ views1, views2 };

    // 4. Delete a single key
    cache.delete("page:views:/");
}
```

---

## Step 2: Persistent SQLite Cache (`DatabaseCache`)

`DatabaseCache` automatically creates the `"_lyn_cache"` table (`k TEXT PRIMARY KEY, v TEXT NOT NULL, expires_at INTEGER`) on first use and cleans up expired keys lazily on read:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn cacheAsideUserSummary(
    allocator: std.mem.Allocator,
    conn: *lyn.db.Connection,
    user_id: i64,
    now_sec: i64,
) ![]u8 {
    const db_cache = lyn.cache.DatabaseCache{ .conn = conn };
    const key = try std.fmt.allocPrint(allocator, "user:summary:{d}", .{user_id});
    defer allocator.free(key);

    // 1. Check cache first
    if (try db_cache.get(allocator, key, now_sec)) |cached_json| {
        return cached_json; // Caller owns and frees this slice
    }

    // 2. Cache MISS -> compute from SQLite
    var qb = conn.table("orders");
    defer qb.deinit();
    _ = try qb.where("user_id", .{ .int = user_id });
    const total_orders = try qb.count();

    const fresh_json = try std.fmt.allocPrint(allocator, "{{\"userId\":{d},\"orders\":{d}}}", .{ user_id, total_orders });
    errdefer allocator.free(fresh_json);

    // 3. Populate cache for 120 seconds
    try db_cache.put(key, fresh_json, 120, now_sec);
    return fresh_json;
}
```

---

## Step 3: The Redis Protocol (`RedisResp2`)

Redis uses a simple text protocol called **RESP2** (REdis Serialization Protocol). For example, `SET foo bar` on the wire is:

```text
*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$3\r\nbar\r\n
```

`lyn.cache.RedisResp2` encodes commands and sends them directly over Zig 0.17 `std.Io.net.IpAddress` TCP sockets with zero C libraries:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn writeToRedis(allocator: std.mem.Allocator, io: std.Io) !void {
    // Send SET with 60-second expiry (EX 60)
    const set_reply = try lyn.cache.RedisResp2.sendCommand(
        allocator,
        io,
        "127.0.0.1",
        6379,
        &.{ "SET", "session:banner", "Maintenance at 02:00 UTC", "EX", "60" },
    );
    defer allocator.free(set_reply);
    // set_reply is "+OK"

    // Inspect raw wire encoding (useful for debugging and unit tests)
    const wire = try lyn.cache.RedisResp2.encodeCommand(allocator, &.{ "PING" });
    defer allocator.free(wire);
    // wire is "*1\r\n$4\r\nPING\r\n"
}
```

---

## Complete API Reference (`src/cache/cache.zig`)

| Type & Method | Signature | Returns |
| --- | --- | --- |
| `MemoryCache.init` / `deinit` | `(allocator)` / `(*MemoryCache)` | Initializes and frees all owned keys, values, and tags. |
| `MemoryCache.put` | `(key, val, ttl_sec: ?i64, now_sec: i64)` | `!void` (`ttl_sec = null` means no expiration). |
| `MemoryCache.putTagged` | `(key, val, tag: ?[]const u8, ttl_sec: ?i64, now_sec: i64)` | `!void` |
| `MemoryCache.get` | `(key, now_sec: i64)` | `?[]const u8` (borrowed slice valid until key is deleted/replaced/evicted, also by another thread). |
| `MemoryCache.getAlloc` | `(allocator, key, now_sec: i64)` | `!?[]u8` (a copy you own: use this when threads share the cache). |
| `MemoryCache.max_entries` | `usize = 100_000` | When full, expired entries and then others make room. |
| `MemoryCache.delete` | `(key)` | `void` |
| `MemoryCache.flushTag` | `(tag)` | `usize` (number of entries deleted). |
| `MemoryCache.increment` | `(key, delta: i64, now_sec: i64)` | `!i64` (new counter value). Keeps the expiry and tag of the entry. |
| `DatabaseCache.ensureTable` | `()` | `!void` (creates `_lyn_cache` if missing). |
| `DatabaseCache.put` | `(key, val, ttl_sec: ?i64, now_sec: i64)` | `!void` |
| `DatabaseCache.get` | `(allocator, key, now_sec: i64)` | `!?[]u8` (owned slice — caller must free!). |
| `lyn.cache.remember` | `(T, allocator, key, ttl_sec: ?i64, load, args)` | `!T` (the kept value, or that of `load`). |
| `lyn.cache.get` / `put` / `forget` / `increment` | see above | The running app's store. |
| `RedisCache.command` | `(allocator, args)` | `!Reply` (any other Redis command, with the store's address, password and TLS). |
| `RedisResp2.encodeCommand` | `(allocator, args: []const []const u8)` | `![]u8` |
| `RedisResp2.sendCommand` | `(allocator, io, host, port, args)` | `![]u8` (at most 10 s; `sendCommandTimeout` takes your own limit in ms). |

---

## Where Does Each Line Run?

| Component | Runs On | Notes |
| --- | --- | --- |
| `MemoryCache`, `DatabaseCache`, `RedisResp2` | Native Zig Server ONLY | Never compiled to browser JavaScript. |
| Admin Cache Flush button (`//lyn:admin type=action`) | Server RPC triggered from `/_lyn/admin` | Lets operators call `cache.flushTag("catalog")` safely with confirmation. |

### What Reaches the Browser (Security)

- Never cache user-specific private data under a shared global key like `"dashboard:data"`. Always namespace private cache keys with the user or tenant ID, such as `"dashboard:user:42"`, so User B can never receive User A's cached HTML or JSON.
- Protect Redis ports (`6379`) on a private VPC or loopback interface (`127.0.0.1`), never exposed directly to the public internet.
- `RedisCache` speaks TLS with `REDIS_TLS=true`, and checks the certificate. The lower-level `RedisResp2.sendCommand` is plain TCP: only for Redis on the same machine or a private network.
- `RedisCache` opens a connection for each command. `remember` has no lock: when a busy key runs out, several requests may compute it at once.

---

## Common Mistakes & Troubleshooting

### 1. Memory ownership difference between `MemoryCache.get` and `DatabaseCache.get`

- `MemoryCache.get(...)` returns `?[]const u8` **borrowed** from the map — do **not** call `allocator.free()` on it.
- `DatabaseCache.get(allocator, ...)` returns `!?[]u8` **newly allocated** for the caller — you **must** call `defer allocator.free(val);`.

### 2. Thread safety when sharing `MemoryCache` across `HttpServer` threads

`HttpServer` spawns a worker thread per TCP connection. `MemoryCache` locks itself, so they can share one. But `get` returns a slice that another thread may free by replacing the key: use `getAlloc` in request handlers.

### 3. Forgetting to invalidate cache after a write

Whenever an endpoint or RPC updates a product or user row, call `cache.delete(key)` or `cache.flushTag("catalog")` so users never see stale data.

---

## Try It Yourself

1. Write a `test "..."` block that stores three items tagged `"books"` and one item tagged `"users"` in a `MemoryCache`.
2. Call `cache.flushTag("books")` and assert it returns `3`, all book keys return `null`, and the `"users"` key is still present.
3. Advance `now_sec` past the `"users"` TTL and verify `cache.get` returns `null`.

## Next Steps

- [Database, Migrations & ORM](database.md) — pair SQLite queries with `DatabaseCache`.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — add a one-click "Flush Cache" action panel in `/_lyn/admin`.
- [Microservices & `--split` Mode](microservices.md) — share state across replicas with Redis.
