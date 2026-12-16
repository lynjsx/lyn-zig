# Database, Migrations & ORM (`src/db/db.zig`)

Lyn-Zig provides a zero-dependency native SQLite3 C-ABI driver (with WAL mode, prepared statements, busy timeouts, and foreign keys enabled), multi-dialect SQL generation (`sqlite`, `postgres`, `mysql`, `sqlsrv`), a fluent `QueryBuilder`, `TableBuilder` DDL, `Migrator`, ActiveRecord `ModelRepo`, nested `SAVEPOINT` transactions, SQL profiling, and live read/write hooks.

## Connecting to SQLite3

```zig
const lyn = @import("lyn");

// File-backed SQLite3 with WAL mode + foreign_keys=ON + 5s busy timeout
var conn = try lyn.db.Connection.openSqlite(allocator, "app.db", true);
defer conn.deinit();

// Or in-memory SQLite3 for ultra-fast tests
var mem_conn = try lyn.db.Connection.openSqlite(allocator, ":memory:", false);
defer mem_conn.deinit();
```

## Schema DDL & Migrator

```zig
var tb = lyn.db.TableBuilder.init(allocator, "tasks");
defer tb.deinit();
_ = try tb.id();
_ = try tb.string("title");
_ = try tb.boolean("done");
_ = try tb.timestamps();
_ = try tb.softDeletes();
const ddl = try tb.toCreateSql(allocator);
defer allocator.free(ddl);

var mig = lyn.db.Migrator.init(allocator, &conn);
defer mig.deinit();
try mig.add(.{
    .name = "001_create_tasks",
    .up_sql = ddl,
    .down_sql = "DROP TABLE IF EXISTS tasks",
});
_ = try mig.migrate();      // tracks batches in _lyn_migrations
_ = try mig.rollback(1);    // rolls back last batch
```

## Fluent Query Builder

```zig
var qb = conn.table("tasks");
defer qb.deinit();
_ = try qb.where("done", .{ .int = 0 });
_ = qb.orderBy("id", "DESC").limit(20);

var res = try qb.get(allocator);
defer res.deinit();
const json = try res.toJson(allocator);
defer allocator.free(json);
```

Supported operations: `select`, `where`, `whereOp`, `orWhere`, `whereNull`, `orderBy`, `limit`, `offset`, `lockForUpdate`, `get`, `count`, `insertGetId`, `update`, `delete`, and `upsert`.

## Race-Safe Transactions & Nested Savepoints

```zig
try conn.begin(true); // BEGIN IMMEDIATE (prevents SQLite write-lock races)
errdefer conn.rollback() catch {};

try conn.begin(false); // SAVEPOINT lyn_sp_1
// rollback() here restores only the inner savepoint!
try conn.commit(); // RELEASE SAVEPOINT lyn_sp_1

try conn.commit(); // COMMIT outer transaction
```

## ActiveRecord `ModelRepo`

Protects against mass-assignment via explicit `fillable` allowlists and supports soft deletes:

```zig
var repo = lyn.db.ModelRepo{
    .conn = &conn,
    .table_name = "tasks",
    .fillable = &.{ "title", "done" },
    .soft_deletes = true,
};
const id = try repo.create(allocator, &.{ "title", "done" }, &.{ .{ .text = "Ship v1" }, .{ .int = 0 } });
var found = try repo.findOrFail(allocator, id); // returns error.ModelNotFound if missing/soft-deleted
defer found.deinit();
_ = try repo.softDelete(id);
```

## Live Hooks & Query Profiler

Attach `conn.setReadHook(...)` and `conn.setWriteHook(...)` (used automatically by `LiveHub.bindDb(&conn)`) and inspect executed SQL statements via `conn.query_log` (bindings are redacted by default so PII never leaks into Studio).
