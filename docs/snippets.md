# Common Snippets & Cookbook

Copy-paste recipes for every core Lyn-Zig feature.

## 1. Reactive Form + Validation (HTTP 422)

```zig
const lyn = @import("lyn");

pub fn createLead(allocator: std.mem.Allocator, email: []const u8, name: []const u8) !lyn.Response {
    var outcome = try lyn.validator.validate(allocator, &.{
        .{ .name = "email", .value = email },
        .{ .name = "name", .value = name },
    }, &.{
        .{ .field = "email", .rules = "required|email" },
        .{ .field = "name", .rules = "required|string|min:2|max:80" },
    });
    defer outcome.deinit();

    if (!outcome.ok()) {
        const err_json = try outcome.toErrorJson(allocator);
        defer allocator.free(err_json);
        return lyn.Response.jsonRaw(allocator, 422, err_json);
    }
    return lyn.Response.jsonValue(allocator, 201, .{ .ok = true, .email = outcome.validated.get("email").? });
}
```

## 2. Race-Safe Database Transaction with Nested Savepoints

```zig
var conn = try lyn.db.Connection.openSqlite(allocator, "app.db", true);
defer conn.deinit();

try conn.begin(true); // BEGIN IMMEDIATE
errdefer conn.rollback() catch {};

var qb = conn.table("accounts");
defer qb.deinit();
_ = try qb.insertGetId(&.{ "owner", "balance" }, &.{ .{ .text = "Ada" }, .{ .int = 500 } });

// Nested savepoint
try conn.begin(false); // SAVEPOINT lyn_sp_1
// If an inner step fails, conn.rollback() rolls back only to lyn_sp_1
try conn.commit();
try conn.commit();
```

## 3. Realtime `lyn.live()` with Automatic SQLite Table Watch

```zig
var hub = lyn.live.LiveHub.init(allocator);
defer hub.deinit();
try hub.channel("orders", null, null);
try hub.watch("orders");
hub.bindDb(&conn);
app.mountLive(lyn.live.LiveHub.handleHttp, &hub);
```

In `.lynz`:

```zig
pub fn OrderFeed() lyn.Node {
    var orders = lyn.live(listOrders());
    return (<section><h2>Live Orders</h2><pre>{orders}</pre></section>);
}
```

## 4. File Upload with Reactive `lyn.call()` Progress (0–100%)

```zig
//lyn:route POST /api/attachments
pub fn uploadAttachment(req: *lyn.Request, disk: lyn.storage.LocalDisk, io: std.Io) !lyn.Response {
    var mp = try req.parseMultipart(req.allocator);
    defer mp.deinit();
    const file = mp.file("file") orelse return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing file\"}");
    try file.validate(.{
        .max_bytes = 5 * 1024 * 1024,
        .allowed_mimes = &.{"image/*"},
        .allowed_extensions = &.{ "png", "jpg", "webp" },
        .require_image = true,
    });
    const key = try std.fmt.allocPrint(req.allocator, "uploads/{s}", .{file.filename});
    defer req.allocator.free(key);
    try disk.put(io, key, file.data);
    return lyn.Response.jsonValue(req.allocator, 201, .{ .key = key, .sha256 = &file.sha256Hex() });
}
```

## 5. Durable Job Queue + Live Progress Reporting

```zig
fn generateReport(_: ?*anyopaque, jctx: *lyn.queue.JobContext) !void {
    try jctx.progress(25, "Querying metrics...", null);
    try jctx.progress(80, "Formatting CSV...", null);
    try jctx.progress(100, "Complete", "{\"file\":\"report.csv\"}");
}

var q = lyn.queue.Queue.init(allocator);
defer q.deinit();
try q.register("report", generateReport, null);
const job_id = try q.dispatch("report", "{}", .{ .priority = 5, .unique_key = "daily-report" }, now_sec);
_ = try q.workNext("default", now_sec);
const prog = q.jobProgress(job_id).?;
```

## 6. Granular RBAC Permission Objects + Admin Console

```zig
// In .lynz:
//lyn:permission invoices.refund label="Issue Refunds" group="Billing"
pub fn BillingBar() lyn.Node {
    return (
        <div>
            <button permission="invoices.refund" onClick={() => refundLast()}>Refund</button>
        </div>
    );
}
```

```zig
// In Zig bootstrap:
var perms = lyn.permissions.Permissions.init(allocator);
defer perms.deinit();
try perms.attachDb(&conn);
try perms.define("invoices.refund", "Issue Refunds", "Billing", "Allows refunding paid invoices");
try perms.createRole("finance", "Finance Lead", "Billing operations");
try perms.setRolePermissions("finance", &.{"invoices.*"});
try perms.assignRoleToUser("user-7", "finance");
```

## 7. Microservice Split (`//lyn:service`)

```zig
//lyn:service billing
pub fn chargeSubscription(account_id: i64, cents: i64) ![]const u8 {
    _ = account_id;
    _ = cents;
    return "{\"charged\":true}";
}
```

```bash
./bin/lynz split:plan --replicas=2 --port=8080
```

## 8. Semantic Z-Index Layering

```zig
var z = lyn.ZIndex.init();
const modal_z = z.next(.modal);     // 501
const nested_z = z.next(.modal);    // 502
_ = z.release(.modal);              // back to 501
const tooltip_z = lyn.ZIndex.value(.tooltip, 0); // 800
```
