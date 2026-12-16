# Database, Migrations & ORM

## What You'll Learn

Lyn-Zig includes a zero-dependency database layer (`src/db/db.zig`) built directly on the native **SQLite3 C ABI** — no external Zig packages, no fragile `@cImport` header search issues, and no separate database server required to start building.

In this guide you will learn:

1. How `Connection.openSqlite` configures **WAL mode**, **foreign keys**, and **busy timeouts** automatically.
2. How to write SQL-injection-proof queries with `exec`, `execute`, `query`, and the fluent `QueryBuilder`.
3. How to support multi-dialect SQL generation (`sqlite`, `postgres`, `mysql`, `sqlsrv`).
4. How to protect multi-step updates with `BEGIN IMMEDIATE` and nested `SAVEPOINT` transactions.
5. How to version your schema with `TableBuilder`, `Migrator`, `_lyn_migrations`, and `lynz migrate`.
6. How to use `ModelRepo` for `fillable` mass-assignment protection and `soft_deletes`.

### Plain-English Mental Model: Why WAL Mode and Prepared Statements Matter

- **WAL (Write-Ahead Logging)**: By default, SQLite locks the entire database file while writing. Turning on WAL (`PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;`) lets many HTTP reader threads read your database concurrently while a writer commits — dramatically improving web app throughput.
- **Prepared Statements (`?` bindings)**: Never concatenate user input into a SQL string like `"WHERE email = '" ++ email ++ "'"`. Always pass `?` placeholders and a slice of `lyn.db.Value` arguments so SQLite treats user input purely as data, making SQL injection impossible.
- **`busy_timeout = 5000`**: If two threads write at the same millisecond, SQLite waits up to 5 seconds instead of immediately throwing `SQLITE_BUSY`.

---

## Step 1: Opening a SQLite Connection

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn openAppDb(allocator: std.mem.Allocator) !lyn.db.Connection {
    // Third argument `wal = true` enables WAL mode + synchronous=NORMAL for disk DBs.
    // Pass ":memory:" with wal = false for fast in-memory unit tests.
    return lyn.db.Connection.openSqlite(allocator, "app.db", true);
}
```

Remember to close it cleanly when your program exits:

```zig
var conn = try openAppDb(allocator);
defer conn.deinit();
```

`openSqlite` automatically runs:

- `sqlite3_busy_timeout(db, 5000)`
- `PRAGMA foreign_keys = ON;`
- `PRAGMA journal_mode = WAL;` and `PRAGMA synchronous = NORMAL;` (whenever `wal == true` and path is not `":memory:"`).

> Building freestanding without C/SQLite? Pass `zig build -Dsqlite=false`. Calling `openSqlite` in that mode returns `error.SqliteDisabled` cleanly.

---

## Step 2: Schema DDL (`TableBuilder`) & Migrations (`Migrator`)

You can define schemas either with SQL files in `migrations/` (applied via `./bin/lynz migrate`) or programmatically in Zig with `TableBuilder` + `Migrator`:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn setupSchema(allocator: std.mem.Allocator, conn: *lyn.db.Connection) !void {
    var tb = lyn.db.TableBuilder.init(allocator, "tasks");
    defer tb.deinit();

    _ = try tb.id();          // "id" INTEGER PRIMARY KEY AUTOINCREMENT
    _ = try tb.string("title");
    _ = try tb.string("priority");
    _ = try tb.boolean("done"); // INTEGER NOT NULL DEFAULT 0
    _ = try tb.timestamps();  // created_at, updated_at DEFAULT CURRENT_TIMESTAMP
    _ = try tb.softDeletes(); // deleted_at TEXT (nullable)

    const create_sql = try tb.toCreateSql(allocator);
    defer allocator.free(create_sql);

    var mig = lyn.db.Migrator.init(allocator, conn);
    defer mig.deinit();

    try mig.add(.{
        .name = "001_create_tasks",
        .up_sql = create_sql,
        .down_sql = "DROP TABLE IF EXISTS tasks",
    });

    const applied = try mig.migrate();
    std.debug.print("Applied {d} migration(s)\n", .{applied});
}
```

### CLI Migration Workflow

Generate and apply numbered `.sql` files in `migrations/`:

```bash
./bin/lynz make:migration create_courses
./bin/lynz migrate:status
./bin/lynz migrate
./bin/lynz migrate:rollback --steps 1
```

`Migrator` automatically creates the `_lyn_migrations` table (`id`, `name`, `batch`, `applied_at`) and wraps every migration in `BEGIN IMMEDIATE` / `COMMIT` (rolling back automatically if any SQL error occurs).

---

## Step 3: Fluent `QueryBuilder` CRUD & `upsert()`

Call `conn.table("tasks")` to get a `QueryBuilder` — always pair it with `defer qb.deinit();`:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn queryExamples(allocator: std.mem.Allocator, conn: *lyn.db.Connection) !void {
    // 1. INSERT and get auto-increment row ID
    var ins = conn.table("tasks");
    defer ins.deinit();
    const new_id = try ins.insertGetId(
        &.{ "title", "priority", "done" },
        &.{ .{ .text = "Write Zig docs" }, .{ .text = "high" }, .{ .int = 0 } },
    );

    // 2. SELECT with WHERE, ORDER BY, LIMIT, OFFSET
    var sel = conn.table("tasks");
    defer sel.deinit();
    _ = sel.select("id, title, priority");
    _ = try sel.where("done", .{ .int = 0 });
    _ = try sel.whereNull("deleted_at");
    _ = sel.orderBy("id", "DESC").limit(20).offset(0);

    var res = try sel.get(allocator);
    defer res.deinit();

    for (res.rows.items) |*row| {
        const id = row.getInt("id") orelse 0;
        const title = row.getText("title") orelse "";
        std.debug.print("#{d}: {s}\n", .{ id, title });
    }

    // Export QueryResult directly as a JSON array string
    const json = try res.toJson(allocator);
    defer allocator.free(json);

    // 3. COUNT(*)
    var cnt_qb = conn.table("tasks");
    defer cnt_qb.deinit();
    _ = try cnt_qb.where("priority", .{ .text = "high" });
    const high_count = try cnt_qb.count();
    _ = high_count;

    // 4. UPDATE
    var upd = conn.table("tasks");
    defer upd.deinit();
    _ = try upd.where("id", .{ .int = new_id });
    _ = try upd.update(&.{"done"}, &.{.{ .int = 1 }});

    // 5. UPSERT (INSERT ... ON CONFLICT(col) DO UPDATE SET ...)
    var ups = conn.table("settings");
    defer ups.deinit();
    _ = try ups.upsert(
        &.{ "k", "v" },
        &.{ .{ .text = "theme" }, .{ .text = "dark" } },
        "k",
    );

    // 6. DELETE
    var del = conn.table("tasks");
    defer del.deinit();
    _ = try del.where("id", .{ .int = new_id });
    _ = try del.delete();
}
```

### Raw Parameterized Queries

When you need `JOIN`s, CTEs, or aggregates, use `conn.query` and `conn.execute` with `lyn.db.Value` bindings:

```zig
var res = try conn.query(
    allocator,
    "SELECT id, title FROM tasks WHERE priority = ? AND done = ? ORDER BY id DESC",
    &.{ .{ .text = "high" }, .{ .int = 0 } },
);
defer res.deinit();
```

---

## Step 4: Race-Safe Transactions & Nested Savepoints

In SQLite, a plain `BEGIN` defers acquiring a write lock until the first `INSERT`/`UPDATE`, which can cause deadlocks if two transactions both read then try to upgrade to write. Passing `true` to `conn.begin(true)` issues `BEGIN IMMEDIATE`, reserving the write lock upfront.

Nested calls to `conn.begin(...)` track `conn.tx_depth` and automatically use SQL `SAVEPOINT lyn_sp_N`, `RELEASE SAVEPOINT lyn_sp_N`, and `ROLLBACK TO SAVEPOINT lyn_sp_N`:

```zig
try conn.begin(true); // depth 0 -> BEGIN IMMEDIATE
errdefer conn.rollback() catch {};

var q1 = conn.table("tasks");
defer q1.deinit();
_ = try q1.insertGetId(&.{"title"}, &.{.{ .text = "Outer task" }});

// Inner savepoint: rolling this back keeps "Outer task" intact!
try conn.begin(false); // depth 1 -> SAVEPOINT lyn_sp_1
var q2 = conn.table("tasks");
defer q2.deinit();
_ = try q2.insertGetId(&.{"title"}, &.{.{ .text = "Experimental task" }});
try conn.rollback(); // ROLLBACK TO SAVEPOINT lyn_sp_1

try conn.commit(); // COMMIT outer transaction
```

---

## Step 5: ActiveRecord `ModelRepo` (`fillable`, `hidden`, `soft_deletes`)

`ModelRepo` wraps a table with mass-assignment protection and soft-delete awareness:

```zig
const tasks_repo = lyn.db.ModelRepo{
    .conn = &conn,
    .table_name = "tasks",
    .fillable = &.{ "title", "priority", "done" },
    .hidden = &.{"internal_token"},
    .soft_deletes = true,
};

// Any column not listed in `fillable` is ignored automatically
const id = try tasks_repo.create(
    allocator,
    &.{ "title", "priority", "done", "secret_col" },
    &.{ .{ .text = "Study Zig" }, .{ .text = "high" }, .{ .int = 0 }, .{ .text = "ignored" } },
);

// Automatically adds `WHERE deleted_at IS NULL` when soft_deletes = true
// Returns `error.ModelNotFound` if missing or soft-deleted
var row_res = try tasks_repo.findOrFail(allocator, id);
defer row_res.deinit();

// Sets deleted_at instead of hard-deleting when soft_deletes = true
_ = try tasks_repo.softDelete(id);
```

---

## Multi-Dialect SQL Support & Live Read/Write Hooks

### `lyn.db.Dialect`

`QueryBuilder` quotes identifiers and formats parameter placeholders according to `conn.dialect`:

| Dialect | Identifier Quoting | Placeholder Format | `lockForUpdate()` |
| --- | --- | --- | --- |
| `.sqlite` | `"column"` | `?` | No-op (use `BEGIN IMMEDIATE`) |
| `.postgres` | `"column"` | `$1`, `$2`, ... | Appends `FOR UPDATE` |
| `.mysql` | `` `column` `` | `?` | Appends `FOR UPDATE` |
| `.sqlsrv` | `[column]` | `@p1`, `@p2`, ... | Appends `FOR UPDATE` |

### Read/Write Hooks & Built-In Query Log

- `conn.setReadHook(hook, ctx)` fires on every `QueryBuilder.get()` with `{ .table, .id_filter }`.
- `conn.setWriteHook(hook, ctx)` fires on every `insertGetId`, `update`, `delete`, and `upsert` with `{ .table, .action, .row_id }` — this is how `LiveHub.bindDb(&conn)` automatically pushes live UI updates!
- `conn.query_log` retains the last **256** queries (`sql`, `arg_count`, `duration_us`, `err_msg`) for profiling and debugging.

---

## Where Does Each Line Run?

| Operation | Runs On | Notes |
| --- | --- | --- |
| `Connection`, `QueryBuilder`, `Migrator`, `ModelRepo` | Native Zig Server ONLY | Linked directly to native `libsqlite3` via C ABI. |
| `LiveHub.bindDb(&conn)` | Native Zig Server -> Browser | Server write hooks bump channel versions; browser `live.js` re-fetches updated data. |

### What Reaches the Browser (Security)

- SQL strings, table schemas, and `conn.query_log` never reach production browsers.
- **Lyn Studio (`/_lyn/studio`)** lets you browse tables and run SQL queries locally on loopback only — and requires toggling "Allow write queries" before running non-`SELECT`/`PRAGMA`/`EXPLAIN` statements.
- Always declare `ModelRepo.fillable` explicitly (an empty `fillable` slice denies all columns by default — fail-closed!).

---

## Common Mistakes & Troubleshooting

### 1. Memory leak from forgetting `defer res.deinit();` or `defer qb.deinit();`

Both `QueryBuilder` (which owns `wheres`) and `QueryResult` (which owns every `Row`, column name, and `.text` value) allocate memory. Always write:

```zig
var qb = conn.table("tasks");
defer qb.deinit();
var res = try qb.get(allocator);
defer res.deinit();
```

### 2. Reading a `Row` text slice after `res.deinit()` (Use-After-Free)

`row.getText("title")` borrows memory owned by `res`. If you need the string to outlive `res`, duplicate it with `try allocator.dupe(u8, title)` before `res.deinit()` runs.

### 3. Inserting zero columns when `ModelRepo.fillable` is empty

`ModelRepo.isFillable` returns `false` when `fillable.len == 0` so you can never accidentally allow unrestricted mass assignment. Always list the allowed column names in `.fillable = &.{ ... }`.

### 4. Calling `where` with `=` vs custom operators

`qb.where("age", .{ .int = 20 })` always uses `=`. For `>`, `<`, `>=`, `LIKE`, or `!=`, call `qb.whereOp("age", ">=", .{ .int = 18 })` or `qb.orWhere("role", "=", .{ .text = "admin" })`.

---

## Try It Yourself

1. Open a `:memory:` SQLite database in a `test "..."` block.
2. Build a `courses` table with `TableBuilder` (`id`, `code`, `title`, `credits`, `softDeletes`) and run it through `Migrator`.
3. Insert two courses inside a transaction, start a nested savepoint, insert a third course, roll back the savepoint, commit the outer transaction, and assert `qb.count()` equals `2`.
4. Run `zig build test` and confirm zero leaks.

## Next Steps

- [Cache & Redis RESP2](cache.md) — speed up repeated database reads with TTL and tag invalidation.
- [Realtime `live()` Subscriptions, Broadcast & Events](live.md) — auto-refresh UI islands whenever watched SQLite tables change.
- [Durable Job Queue & Live Progress](queue.md) — persist background jobs in SQLite `_lyn_jobs`.
