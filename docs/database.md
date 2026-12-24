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

## The Database of a `lynz` Project

`"database": "database/app.sqlite"` in `lyn.json` names it (`DB_PATH` in the environment or `.env` can name another file; `sqlite:database/app.sqlite` is the same, and a database that isn't SQLite can't be named here), and `lyn.db.default()` gives it to server functions, jobs and tasks:

```zig
const Post = struct { id: i64, title: []const u8, author: []const u8 };

pub fn recentPosts(allocator: std.mem.Allocator, tag_ids: []const i64) ![]Post {
    const ids = try allocator.alloc(lyn.db.Value, tag_ids.len);
    for (tag_ids, ids) |t, *v| v.* = .{ .int = t };
    var q = (try lyn.db.default()).table("posts");
    defer q.deinit();
    _ = q.select("posts.id, posts.title, users.email AS author");
    _ = try q.join("users", "users.id", "=", "posts.user_id");
    _ = try q.whereIn("posts.tag_id", ids);
    const res = try q.orderBy("posts.id", "DESC").limit(20).get(allocator);
    return res.as(Post, allocator);
}
```

The app also starts when the file can't be used, and says so: a page that needs the database is a `500` then, [Lyn Studio](studio.md) shows what is wrong, and each statement tries the file again. Once it is back, everything works without a restart. (A setup that makes its own tables needs the database: the app doesn't start without it.)

`res.as(T, allocator)` makes structs of the rows; a column that is missing or has another type is an error. Column names and operators are checked and quoted, values are always bound: only `select(...)` is raw SQL.

### Models and Relations

```zig
const users: lyn.db.ModelRepo = .{ .table_name = "users", .hidden = &.{"password"} };
const posts: lyn.db.ModelRepo = .{
    .table_name = "posts",
    .fillable = &.{ "title", "user_id" },
    .relations = &.{.{ .name = "author", .kind = .belongs_to, .repo = &users, .foreign_key = "user_id" }},
};

//lyn:route GET /api/posts
pub fn postsJson(allocator: std.mem.Allocator) !lyn.Response {
    var res = try posts.all(allocator);
    try posts.load(allocator, &res, &.{"author"}); // one query for all the authors
    return lyn.Response.jsonValue(allocator, 200, res);
}
```

`load` takes one query per relation, however many rows there are; `"comments.author"` goes deeper. The kinds are `belongs_to`, `has_one`, `has_many` and `belongs_to_many` (with `pivot_table` and `pivot_other_key`). `hidden` columns are never in the JSON.

### Migrations

```sql
-- database/migrations/20261219_090000_create_posts.sql
-- up
CREATE TABLE posts (
    id INTEGER PRIMARY KEY,
    title TEXT NOT NULL,
    tag_id INTEGER NOT NULL DEFAULT 0,
    user_id INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE
);

-- down
DROP TABLE posts;
```

`lynz make:migration create_posts title:string` writes such a file, `lynz migrate` applies the new ones and `lynz migrate:rollback` runs the `-- down` part of the last batch. A migration without a `-- down` part can't be rolled back, and the command says so.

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
    return lyn.db.Connection.openSqlite(allocator, "database/app.sqlite", true);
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

To put another file in the place of the database while the app runs, copy it beside the old one and then rename it (`cp backup.sqlite database/new.sqlite && mv database/new.sqlite database/app.sqlite`): each process opens the new file at its next use, makes Lyn's own tables there if they are missing, and saves the roles again that the app's setup made after `useUsers` (as at a start). A copy straight over the file (`cp backup.sqlite database/app.sqlite`) changes it under the app's hands: stop the app for that. To restore a backup with the app stopped, first remove the old `database/app.sqlite-wal` and `database/app.sqlite-shm`: SQLite would take them for the restored file's.

> Building freestanding without C/SQLite? Pass `zig build -Dsqlite=false`. Calling `openSqlite` in that mode returns `error.SqliteDisabled` cleanly.

---

## Step 2: Schema DDL (`TableBuilder`) & Migrations (`Migrator`)

You can define schemas either with SQL files in `database/migrations/` (above) or in Zig with `TableBuilder` + `Migrator`:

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

Generate and apply the `.sql` files in `database/migrations/`, in the order of their names:

```bash
./bin/lynz make:migration create_courses code:string credits:int
./bin/lynz migrate:status
./bin/lynz migrate
./bin/lynz migrate:rollback --steps 1
```

A column takes options after it: `stringMax(col, 80)`, `.nullable()`, `.unique()`, `.default(.{ .int = 0 })`, `foreignId("user_id", "users")` with `.onDelete(.cascade)`. `index(&.{"a", "b"})` and `uniqueIndex(...)` add indexes, and `toAlterSql` adds the columns to a table that exists.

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
    _ = sel.select("id, title, priority"); // raw SQL: never put user input here (see selectColumns below)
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

`update`, `delete` and `increment` change every row that the conditions match. After `limit`, `offset`, `join`, `groupBy` or `havingOp` they return an error (`error.LimitNotSupported`, ...) and change nothing: read the ids first, then `whereIn("id", ids)`.

### Raw Parameterized Queries

The builder also has `join`, `leftJoin`, `whereIn`, `whereNotIn`, `groupBy`, `havingOp`, `thenBy`, `sum`, `avg`, `min`, `max`, `exists`, `pluck(T, allocator, col)`, `increment` and `paginate(allocator, page, per_page)`. For CTEs and the rest of SQL, use `conn.query` and `conn.execute` with `lyn.db.Value` bindings:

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

`rollback()` on an inner level runs `ROLLBACK TO SAVEPOINT lyn_sp_1` and then `RELEASE SAVEPOINT lyn_sp_1`, so the savepoint is closed and the nesting depth stays correct.

### Notifications Wait for `COMMIT`

Write hooks (and therefore `LiveHub` updates) and jobs you `dispatch` to the queue inside a transaction are **held until the outermost `COMMIT`**. If the transaction rolls back, they are dropped: a browser is never told about a row that was never saved, and a job never runs for an order that doesn't exist. This also works for raw `conn.exec("BEGIN")` / `conn.exec("COMMIT")` / `conn.exec("ROLLBACK")`, and `ROLLBACK TO` a savepoint drops only what happened after that savepoint.

**A transaction belongs to the thread that began it.** One `Connection` can be shared by all request threads. While a transaction is open, statements from other threads wait for it (up to 5 seconds, then `error.DatabaseBusy`), so they can't slip into it and be rolled back with it. Keep transactions short, always end them on the same thread (`errdefer conn.rollback() catch {};`), and give long jobs their own connection.

You can hook your own work onto the end of a transaction with `conn.afterTransaction(callback, ctx, token)`. The callback gets `committed = true` after a commit and `false` after a rollback; outside a transaction it runs right away with `true`:

```zig
fn sendReceiptWhenSaved(ctx: ?*anyopaque, order_id: u64, committed: bool) void {
    _ = ctx;
    if (committed) std.log.info("order {d} saved: send the receipt now", .{order_id});
}

try conn.begin(true);
errdefer conn.rollback() catch {};
// ... insert order 42 ...
try conn.afterTransaction(sendReceiptWhenSaved, null, 42);
try conn.commit(); // sendReceiptWhenSaved(null, 42, true) runs here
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

// Automatically adds `WHERE deleted_at IS NULL` when soft_deletes = true, around your own conditions, so an `orWhere` brings no deleted row back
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

Identifier quoting doubles any closing quote inside the name (`a"b` becomes `"a""b"`), so a column name always stays one name. Empty names and names containing NUL return `error.InvalidIdentifier`.

| Dialect | Identifier Quoting | Placeholder Format | `lockForUpdate()` |
| --- | --- | --- | --- |
| `.sqlite` | `"column"` | `?` | No-op (use `BEGIN IMMEDIATE`) |
| `.postgres` | `"column"` | `$1`, `$2`, ... | Appends `FOR UPDATE` |
| `.mysql` | `` `column` `` | `?` | Appends `FOR UPDATE` |
| `.sqlsrv` | `[column]` | `@p1`, `@p2`, ... | Appends `FOR UPDATE` |

### Read/Write Hooks & Built-In Query Log

- `conn.setReadHook(hook, ctx)` fires on every `QueryBuilder.get()` with `{ .table, .id_filter }`. `id_filter` is set only when the query can read no other row: `where("id", 7)`, not `id > 7`, and not with an `orWhere` after it.
- `conn.setWriteHook(hook, ctx)` fires on every `insertGetId`, `update`, `delete`, and `upsert` with `{ .table, .action, .row_id }` — this is how `LiveHub.bindDb(&conn)` automatically pushes live UI updates! Inside a transaction it fires after `COMMIT` (see Step 4).
- `conn.query_log` retains the last **256** queries (`sql`, `arg_count`, `duration_us`, `err_msg`; of a statement the first 10,000 bytes) for profiling and debugging.
- `lyn.db.explain(err)` is what an error of the database means, in SQLite's own words where it has any (`no such table: tasks`). Ask on the thread that got the error, before its next statement, and don't send the text to visitors.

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

Only these operators are accepted: `=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `LIKE`, `NOT LIKE` (any case). Anything else (for example `"= 1 OR 1=1 --"`) returns `error.InvalidOperator`, so an operator taken from a request can't inject SQL.

### 5. Letting users pick columns (`?sort=` or `?fields=`)

`qb.select("...")` is raw SQL. For column names that come from a request, use `selectColumns`, which quotes each name (and better still, check the name against a list of allowed columns first):

```zig
const cols = try qb.selectColumns(allocator, &.{ "id", user_chosen_column });
defer allocator.free(cols); // keep it alive until the query has run
```

### 6. `error.InvalidText` when inserting a string

The text value contains a NUL byte (`0x00`). Other drivers and C APIs cut strings at NUL, so Lyn refuses them. Strip NUL bytes from user input, or store binary data encoded (for example as hex or base64 text).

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
