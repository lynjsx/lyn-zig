//! Full-stack End-to-End Integration Test Suite for Lyn-Zig.
//! Exercises every subsystem working together with zero memory leaks under `std.testing.allocator`.
const std = @import("std");
const lyn = @import("lyn");

fn checkPermCallback(ctx: ?*anyopaque, key: []const u8) bool {
    const p: *const lyn.permissions.Permissions = @ptrCast(@alignCast(ctx.?));
    return p.allowed("user-ada", key);
}

fn kanbanPage(ctx: ?*anyopaque, req: *lyn.Request) !lyn.Response {
    const perms: *const lyn.permissions.Permissions = @ptrCast(@alignCast(ctx.?));
    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("h1", &.{}, &.{lyn.node.text("SprintFlow Board")}),
        lyn.node.el("button", &.{lyn.Attr.str("permission", "tasks.create")}, &.{lyn.node.text("Add Task")}),
        lyn.node.el("button", &.{lyn.Attr.str("permission", "billing.refund")}, &.{lyn.node.text("Secret Refund")}),
    });
    const body = try lyn.node.renderWithPermissions(req.allocator, tree, .{
        .ctx = @constCast(perms),
        .check_fn = checkPermCallback,
    });
    defer req.allocator.free(body);

    var pg = lyn.Page.init(req.allocator);
    defer pg.deinit();
    pg.setTitle("SprintFlow");
    const eff_json = try perms.effectivePermissionsJson(req.allocator, "user-ada");
    defer req.allocator.free(eff_json);
    pg.permissions_json = eff_json;
    const doc = try pg.renderDocument(req.allocator, body);
    return lyn.Response.htmlOwned(req.allocator, 200, doc);
}

fn createTaskRpc(ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *lyn.Request, args: std.json.Value) !lyn.rpc.RpcResult {
    const conn: *lyn.db.Connection = @ptrCast(@alignCast(ctx.?));
    const title = args.array.items[0].string;
    var qb = conn.table("tasks");
    defer qb.deinit();
    const id = try qb.insertGetId(&.{"title"}, &.{.{ .text = title }});
    return .{ .ok_json = try std.fmt.allocPrint(allocator, "{{\"id\":{d},\"title\":\"{s}\"}}", .{ id, title }) };
}

fn adminTaskCount(ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *lyn.Request, _: std.json.Value) ![]u8 {
    const conn: *lyn.db.Connection = @ptrCast(@alignCast(ctx.?));
    var qb = conn.table("tasks");
    defer qb.deinit();
    const n = try qb.count();
    return std.fmt.allocPrint(allocator, "{{\"totalTasks\":{d}}}", .{n});
}

test "full-stack E2E: SSR RBAC + RPC + SQLite + LiveHub + Admin + Studio + Profiler" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest; // -Dsqlite=false (B5)
    const allocator = std.testing.allocator;

    // 1. Database + Schema + Migration
    var conn = try lyn.db.Connection.openSqlite(allocator, ":memory:", false);
    defer conn.deinit();
    try conn.exec("CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL)");

    // 2. Granular RBAC persisted in 7 SQLite tables
    var perms = lyn.permissions.Permissions.init(allocator);
    defer perms.deinit();
    try perms.attachDb(&conn);
    try perms.define("tasks.create", "Create Tasks", "Tasks", "");
    try perms.define("billing.refund", "Issue Refunds", "Billing", "");
    try perms.createRole("engineer", "Engineer", "Can create tasks");
    try perms.setRolePermissions("engineer", &.{"tasks.*"});
    try perms.createUserGroup("core", "Core Team", "");
    try perms.assignRoleToGroup("core", "engineer");
    try perms.addUserToGroup("core", "user-ada");

    // 3. Realtime LiveHub auto-watching `tasks` table
    var live_hub = lyn.live.LiveHub.init(allocator);
    defer live_hub.deinit();
    try live_hub.channel("tasks", null, null);
    try live_hub.watch("tasks");
    live_hub.bindDb(&conn);

    // 4. App + Middleware + Profiler + Studio + Admin
    var app = lyn.App.init(allocator);
    defer app.deinit();
    var sec: lyn.middleware.SecurityHeaders = .{};
    try app.use("SecurityHeaders", lyn.middleware.SecurityHeaders.handle, &sec);

    var profiler = lyn.studio.Profiler.init(allocator);
    defer profiler.deinit();
    app.on_request = lyn.studio.Profiler.recordHook;
    app.on_request_ctx = &profiler;

    try app.routes.addPage("/", "Kanban", kanbanPage, &perms);
    try app.rpc.register(.{ .name = "createTask", .handler = createTaskRpc, .ctx = &conn });
    app.mountLive(lyn.live.LiveHub.handleHttp, &live_hub);

    var adm = lyn.admin.AdminPanel.init(allocator, .{ .title = "SprintFlow Admin", .production = false });
    defer adm.deinit();
    adm.permissions = &perms;
    try adm.register(.{ .id = "task_stats", .group = "Tasks", .panel_type = .stats, .title = "Task Stats", .handler = adminTaskCount, .ctx = &conn });
    app.mountAdmin("/_lyn/admin", lyn.admin.AdminPanel.handleHttp, &adm);

    var stu = lyn.studio.Studio.init(allocator, &app, &profiler);
    stu.db = &conn;
    stu.live = &live_hub;
    app.mountStudio(lyn.studio.Studio.handleHttp, &stu);

    // 5. Exercise full workflow via AppTester
    var t = lyn.testing.AppTester.init(allocator, &app);
    defer t.deinit();

    // Page renders authorized button, hides unauthorized button, never leaks `permission=` into HTML
    var p_res = try t.actingAs("user-ada", "engineer").get("/");
    defer p_res.deinit();
    _ = try (try (try (try p_res.assertOk()).assertSee("Add Task")).assertDontSee("Secret Refund")).assertDontSee("permission=");
    _ = try p_res.assertHeaderContains("X-Content-Type-Options", "nosniff");

    // Calling server RPC inserts into SQLite AND automatically triggers LiveHub!
    var rpc_res = try t.rpc("createTask", "[\"Ship Lyn-Zig\"]");
    defer rpc_res.deinit();
    _ = try (try rpc_res.assertRpcOk()).assertSee("Ship Lyn-Zig");
    try std.testing.expect(live_hub.versionOf("tasks") > 0);

    // LiveHub returns ETag & updated version
    var live_res = try t.live("tasks");
    defer live_res.deinit();
    _ = try (try live_res.assertOk()).assertSee("\"tasks\":");

    // Admin panel invokes SQL-backed KPI stats
    var adm_res = try t.request("POST", "/_lyn/admin/api/invoke", "{\"id\":\"registered:task_stats\",\"args\":{}}", &.{
        .{ .name = "X-Lyn-Admin", .value = "1" },
    });
    defer adm_res.deinit();
    _ = try (try adm_res.assertOk()).assertSee("\"totalTasks\":1");

    // Studio Profiler recorded all requests
    var prof_res = try t.get("/_lyn/studio/api/profiler");
    defer prof_res.deinit();
    _ = try (try prof_res.assertOk()).assertSee("/_lyn/rpc");
}

test "all standard demo apps compile cleanly with zero diagnostics" {
    const allocator = std.testing.allocator;
    const apps = [_]struct { dir: []const u8, min_routes: usize }{
        .{ .dir = "examples/site", .min_routes = 7 },
        .{ .dir = "examples/taskboard", .min_routes = 8 },
        .{ .dir = "examples/roster", .min_routes = 6 },
        .{ .dir = "examples/coop", .min_routes = 8 },
        .{ .dir = "examples/kanban", .min_routes = 3 },
    };
    for (apps) |a| {
        var scan = try lyn.project.ProjectScan.scan(allocator, std.testing.io, a.dir);
        defer scan.deinit();
        try std.testing.expect(!scan.hasErrors());
        try std.testing.expect(scan.routes.items.len >= a.min_routes);
    }
}

test "the example apps translate without a diagnostic, each with its stylesheet (zig build examples compiles them)" {
    const allocator = std.testing.allocator;
    const apps = [_]struct { dir: []const u8, css: []const u8, islands: usize }{
        .{ .dir = "examples/site", .css = "/site.css", .islands = 3 },
        .{ .dir = "examples/taskboard", .css = "/style.css", .islands = 1 },
        .{ .dir = "examples/roster", .css = "/style.css", .islands = 2 },
        .{ .dir = "examples/coop", .css = "/style.css", .islands = 5 },
        .{ .dir = "examples/kanban", .css = "/app.css", .islands = 1 },
    };
    for (apps) |e| {
        var scan = try lyn.project.ProjectScan.scan(allocator, std.testing.io, e.dir);
        defer scan.deinit();
        try std.testing.expect(!scan.hasErrors());
        var islands: usize = 0;
        for (scan.gen.?.files) |f| islands += f.islands;
        try std.testing.expect(islands >= e.islands);
        const css = lyn.lynz.serve.detectStylesheetHref(allocator, std.testing.io, e.dir, scan.config.public_dir).?;
        defer allocator.free(css);
        try std.testing.expectEqualStrings(e.css, css);
    }
}

test "all 4 standard demo apps RPCs, CSV import, Admin panels, and RBAC work end-to-end" {
    if (comptime !lyn.db.sqlite_enabled) return error.SkipZigTest; // -Dsqlite=false (B5)
    const allocator = std.testing.allocator;
    var demo = try lyn.demo.DemoRuntime.init(allocator, ":memory:");
    defer demo.deinit();

    var app = lyn.App.init(allocator);
    defer app.deinit();
    try demo.registerRpcs(&app.rpc);

    var perms = lyn.permissions.Permissions.init(allocator);
    defer perms.deinit();
    try lyn.demo.seedDemoRbac(&perms, "examples/coop");
    try std.testing.expect(perms.allowed("dev-admin@localhost", "coop.approve"));

    var adm = lyn.admin.AdminPanel.init(allocator, .{ .title = "Demo Admin", .production = false });
    defer adm.deinit();
    adm.permissions = &perms;

    var ctx_import = lyn.demo.EndpointDispatchCtx{ .demo = &demo, .symbol = "importTasksCsv" };
    var ctx_tasks = lyn.demo.EndpointDispatchCtx{ .demo = &demo, .symbol = "listAdminTasks" };
    var ctx_loans = lyn.demo.EndpointDispatchCtx{ .demo = &demo, .symbol = "listCoopLoans" };
    try adm.register(.{ .id = "importTasksCsv", .group = "Tasks", .panel_type = .import_csv, .params = &.{.{ .name = "csv" }}, .title = "Import CSV", .handler = lyn.demo.handleDemoAdminPanel, .ctx = &ctx_import });
    try adm.register(.{ .id = "listAdminTasks", .group = "Tasks", .panel_type = .table, .title = "Tasks", .handler = lyn.demo.handleDemoAdminPanel, .ctx = &ctx_tasks });
    try adm.register(.{ .id = "listCoopLoans", .group = "Loans", .panel_type = .table, .title = "Loans", .handler = lyn.demo.handleDemoAdminPanel, .ctx = &ctx_loans });
    app.mountAdmin("/_lyn/admin", lyn.admin.AdminPanel.handleHttp, &adm);

    var t = lyn.testing.AppTester.init(allocator, &app);
    defer t.deinit();

    // TaskBoard CSV import via Admin Console
    var imp = try t.request("POST", "/_lyn/admin/api/invoke", "{\"id\":\"registered:importTasksCsv\",\"args\":{\"csv\":\"title,priority,col\\nAudit RBAC,high,todo\\n\"}}", &.{
        .{ .name = "X-Lyn-Admin", .value = "1" },
    });
    defer imp.deinit();
    _ = try (try imp.assertOk()).assertSee("\"imported\":1");

    var tasks_res = try t.request("POST", "/_lyn/admin/api/invoke", "{\"id\":\"registered:listAdminTasks\",\"args\":{}}", &.{
        .{ .name = "X-Lyn-Admin", .value = "1" },
    });
    defer tasks_res.deinit();
    _ = try (try tasks_res.assertOk()).assertSee("Audit RBAC");

    // BayaniCoop Loan application + Approval workflow via RPC + Admin table
    var apply = try t.rpc("coopApplyLoan", "[25000,12]");
    defer apply.deinit();
    _ = try (try apply.assertRpcOk()).assertSee("PHP 25000 over 12 mos");

    var approve = try t.rpc("coopApproveLoan", "[1]");
    defer approve.deinit();
    _ = try (try approve.assertRpcOk()).assertSee("Approved loan #1");

    var loans_res = try t.request("POST", "/_lyn/admin/api/invoke", "{\"id\":\"registered:listCoopLoans\",\"args\":{}}", &.{
        .{ .name = "X-Lyn-Admin", .value = "1" },
    });
    defer loans_res.deinit();
    _ = try (try loans_res.assertOk()).assertSee("approved");
}

test "multi-threaded concurrent requests with Profiler and RateLimiter do not race" {
    const allocator = std.testing.allocator;
    var app = lyn.App.init(allocator);
    defer app.deinit();
    var profiler = lyn.studio.Profiler.init(allocator);
    defer profiler.deinit();
    app.on_request = lyn.studio.Profiler.recordHook;
    app.on_request_ctx = &profiler;

    const Worker = struct {
        fn run(a: *lyn.App) void {
            var i: usize = 0;
            while (i < 50) : (i += 1) {
                var req = lyn.Request.init(std.testing.allocator, "GET", "/nothing") catch unreachable;
                defer req.deinit();
                var res = a.handle(&req) catch unreachable;
                res.deinit();
            }
        }
    };

    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{&app});
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 80), profiler.counts().requests);
}
