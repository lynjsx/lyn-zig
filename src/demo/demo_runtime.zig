//! Thread-safe SQLite-backed backend runtime for the 4 standard Lyn-Zig demo apps
//! (`site`, `taskboard`/`kanban`, `roster`, `coop`) plus `lynz new` starter RPCs.
//! Powers live RPCs, JSON API endpoints, Admin Console panels, RBAC roles, and
//! live SSR state hydration from SQLite (with graceful fallback under `-Dsqlite=false`).
const std = @import("std");
const build_options = @import("lyn_build_options");
const db_mod = @import("../db/db.zig");
const sync_mod = @import("../core/sync.zig");
const req_mod = @import("../http/request.zig");
const res_mod = @import("../http/response.zig");
const rpc_mod = @import("../http/rpc.zig");
const admin_mod = @import("../admin/admin.zig");
const perms_mod = @import("../auth/permissions.zig");

pub const DemoRuntime = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    conn: ?db_mod.Connection = null,
    // Fallback atomic counters when compiled with -Dsqlite=false
    fallback_cart: i64 = 0,
    fallback_tasks_open: i64 = 4,
    fallback_tasks_done: i64 = 2,
    fallback_shifts_open: i64 = 3,
    fallback_shifts_assigned: i64 = 18,
    fallback_roster_pending: i64 = 2,
    fallback_coop_savings: i64 = 28500,
    fallback_coop_pending: i64 = 2,

    pub fn init(allocator: std.mem.Allocator, db_path: []const u8) !DemoRuntime {
        var self = DemoRuntime{ .allocator = allocator };
        if (comptime build_options.enable_sqlite) {
            self.conn = try db_mod.Connection.openSqlite(allocator, db_path, true);
            errdefer {
                if (self.conn) |*c| c.deinit();
                self.conn = null;
            }
            try self.migrateAndSeed();
        }
        return self;
    }

    pub fn deinit(self: *DemoRuntime) void {
        if (self.conn) |*c| c.deinit();
        self.conn = null;
    }

    fn migrateAndSeed(self: *DemoRuntime) !void {
        const c = &(self.conn orelse return);

        // 1. Kumo Tea & Craft (examples/site)
        try c.exec(
            \\CREATE TABLE IF NOT EXISTS site_products (
            \\  sku TEXT PRIMARY KEY,
            \\  name TEXT NOT NULL,
            \\  category TEXT NOT NULL,
            \\  price_usd REAL NOT NULL,
            \\  stock INTEGER NOT NULL
            \\);
            \\CREATE TABLE IF NOT EXISTS site_cart (
            \\  sku TEXT PRIMARY KEY,
            \\  qty INTEGER NOT NULL DEFAULT 0
            \\);
            \\INSERT OR IGNORE INTO site_products (sku, name, category, price_usd, stock) VALUES
            \\  ('uji-matcha', 'Ceremonial Uji Matcha', 'Green Tea', 29.0, 44),
            \\  ('wazuka-sencha', 'Wazuka Spring Sencha', 'Green Tea', 22.0, 60),
            \\  ('tokoname-kyusu', 'Tokoname Clay Kyusu', 'Ceramics', 68.0, 12),
            \\  ('bizen-chawan', 'Bizen Matcha Chawan', 'Ceramics', 54.0, 18);
        );

        // 2. Zig TaskBoard (examples/taskboard & examples/kanban)
        try c.exec(
            \\CREATE TABLE IF NOT EXISTS tasks (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  title TEXT NOT NULL,
            \\  priority TEXT NOT NULL DEFAULT 'medium',
            \\  col TEXT NOT NULL DEFAULT 'todo'
            \\);
        );
        if (try self.scalarInt("SELECT COUNT(*) FROM tasks", &.{}) == 0) {
            try self.seedTasksLocked();
        }

        // 3. ShiftGrid Hospital Roster (examples/roster)
        try c.exec(
            \\CREATE TABLE IF NOT EXISTS roster_shifts (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  dept TEXT NOT NULL,
            \\  shift_type TEXT NOT NULL,
            \\  role TEXT NOT NULL,
            \\  status TEXT NOT NULL DEFAULT 'open'
            \\);
            \\CREATE TABLE IF NOT EXISTS roster_requests (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  clinician TEXT NOT NULL,
            \\  dept TEXT NOT NULL,
            \\  summary TEXT NOT NULL,
            \\  status TEXT NOT NULL DEFAULT 'pending'
            \\);
        );
        if (try self.scalarInt("SELECT COUNT(*) FROM roster_shifts", &.{}) == 0) {
            try c.exec(
                \\INSERT INTO roster_shifts (id, dept, shift_type, role, status) VALUES
                \\  (101, 'ER', 'night', 'Trauma Triage Nurse', 'open'),
                \\  (102, 'ICU', 'day', 'Critical Care RN', 'open'),
                \\  (103, 'PEDS', 'evening', 'Pediatric Specialist', 'open'),
                \\  (201, 'ER', 'day', 'Charge Nurse', 'assigned'),
                \\  (202, 'ER', 'evening', 'Attending Physician', 'assigned'),
                \\  (203, 'ER', 'day', 'Triage RN', 'assigned'),
                \\  (204, 'ER', 'night', 'Resident MD', 'assigned'),
                \\  (205, 'ICU', 'day', 'Critical Care MD', 'assigned'),
                \\  (206, 'ICU', 'evening', 'ICU RN', 'assigned'),
                \\  (207, 'ICU', 'night', 'Respiratory Therapist', 'assigned'),
                \\  (208, 'ICU', 'day', 'Charge RN', 'assigned'),
                \\  (209, 'ICU', 'evening', 'Attending MD', 'assigned'),
                \\  (210, 'PEDS', 'day', 'Attending Pediatrician', 'assigned'),
                \\  (211, 'PEDS', 'day', 'NICU RN', 'assigned'),
                \\  (212, 'PEDS', 'night', 'Pediatric RN', 'assigned'),
                \\  (213, 'SURG', 'day', 'OR Scrub Nurse', 'assigned'),
                \\  (214, 'SURG', 'day', 'Anesthesiologist', 'assigned'),
                \\  (215, 'SURG', 'evening', 'PACU Nurse', 'assigned'),
                \\  (216, 'SURG', 'night', 'On-Call Surgeon', 'assigned'),
                \\  (217, 'ER', 'day', 'Operations Manager', 'assigned'),
                \\  (218, 'PEDS', 'evening', 'Pediatric Fellow', 'assigned');
            );
        }
        if (try self.scalarInt("SELECT COUNT(*) FROM roster_requests", &.{}) == 0) {
            try c.exec(
                \\INSERT INTO roster_requests (id, clinician, dept, summary, status) VALUES
                \\  (1, 'Dr. Elena Vance', 'ER', 'Swap Tue Night with Nurse Marcus Chen', 'pending'),
                \\  (2, 'Nurse Priya Patel', 'ICU', 'PTO request for Fri Day Shift', 'pending');
            );
        }

        // 4. BayaniCoop Member Portal (examples/coop)
        try c.exec(
            \\CREATE TABLE IF NOT EXISTS coop_members (
            \\  id INTEGER PRIMARY KEY,
            \\  code TEXT NOT NULL,
            \\  name TEXT NOT NULL,
            \\  role TEXT NOT NULL,
            \\  share_capital INTEGER NOT NULL,
            \\  savings_php INTEGER NOT NULL,
            \\  loan_balance INTEGER NOT NULL
            \\);
            \\CREATE TABLE IF NOT EXISTS coop_loans (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  member TEXT NOT NULL,
            \\  purpose TEXT NOT NULL,
            \\  principal_php INTEGER NOT NULL,
            \\  months INTEGER NOT NULL,
            \\  status TEXT NOT NULL DEFAULT 'pending'
            \\);
            \\CREATE TABLE IF NOT EXISTS coop_session (
            \\  id INTEGER PRIMARY KEY,
            \\  active_member_id INTEGER NOT NULL
            \\);
            \\INSERT OR IGNORE INTO coop_members (id, code, name, role, share_capital, savings_php, loan_balance) VALUES
            \\  (1, 'BC-1042', 'Maria Santos', 'Credit Committee', 45000, 28500, 15000),
            \\  (2, 'BC-1088', 'Juan Dela Cruz', 'Member', 22000, 14200, 15000),
            \\  (3, 'BC-1003', 'Elena Reyes', 'Treasurer', 80000, 64000, 0);
            \\INSERT OR IGNORE INTO coop_session (id, active_member_id) VALUES (1, 1);
        );
        if (try self.scalarInt("SELECT COUNT(*) FROM coop_loans", &.{}) == 0) {
            try c.exec(
                \\INSERT INTO coop_loans (id, member, purpose, principal_php, months, status) VALUES
                \\  (1, 'Juan Dela Cruz', 'Calamity Loan', 15000, 12, 'pending'),
                \\  (2, 'Carlo Mendoza', 'Appliance Financing', 32000, 18, 'pending');
            );
        }
    }

    fn seedTasksLocked(self: *DemoRuntime) !void {
        const c = &(self.conn orelse return);
        try c.exec(
            \\DELETE FROM tasks;
            \\INSERT INTO tasks (id, title, priority, col) VALUES
            \\  (1, 'Compile .lynz JSX to native Zig', 'high', 'todo'),
            \\  (2, 'Add SQLite WAL migration runner', 'medium', 'todo'),
            \\  (3, 'Stream push SSE HMR on save', 'high', 'doing'),
            \\  (4, 'Wire Admin Console CSV importer', 'medium', 'doing'),
            \\  (5, 'Zero-dependency AWS SigV4 S3Disk', 'low', 'done'),
            \\  (6, 'Granular RBAC 7 SQL tables & Admin UI', 'medium', 'done');
        );
    }

    fn scalarInt(self: *DemoRuntime, sql: []const u8, args: []const db_mod.Value) !i64 {
        const c = &(self.conn orelse return 0);
        var qr = try c.query(self.allocator, sql, args);
        defer qr.deinit();
        if (qr.rows.items.len == 0) return 0;
        var it = qr.rows.items[0].cols.iterator();
        if (it.next()) |e| return e.value_ptr.asInt() orelse 0;
        return 0;
    }

    /// Registers all demo RPC handlers onto `rpc_reg`.
    pub fn registerRpcs(self: *DemoRuntime, rpc_reg: *rpc_mod.ServerRegistry) !void {
        const entries = [_]struct { []const u8, rpc_mod.RpcHandlerFn }{
            .{ "siteAddToCart", rpcSiteAddToCart },
            .{ "addToCart", rpcSiteAddToCart },
            .{ "createTask", rpcCreateTask },
            .{ "moveTask", rpcMoveTask },
            .{ "deleteTask", rpcDeleteTask },
            .{ "computeSprintVelocity", rpcComputeSprintVelocity },
            .{ "rosterClaimShift", rpcRosterClaimShift },
            .{ "rosterAddShift", rpcRosterAddShift },
            .{ "rosterApproveRequest", rpcRosterApproveRequest },
            .{ "rosterRejectRequest", rpcRosterRejectRequest },
            .{ "coopSwitchPersona", rpcCoopSwitchPersona },
            .{ "coopDeposit", rpcCoopDeposit },
            .{ "coopWithdraw", rpcCoopWithdraw },
            .{ "coopApplyLoan", rpcCoopApplyLoan },
            .{ "coopApproveLoan", rpcCoopApproveLoan },
            .{ "coopRejectLoan", rpcCoopRejectLoan },
            .{ "greetServer", rpcGreetServer },
        };
        for (entries) |e| {
            try rpc_reg.register(.{ .name = e[0], .handler = e[1], .ctx = self });
        }
    }

    /// Returns a live SSR state JSON literal (caller frees) if the demo database tracks this state variable.
    pub fn hydrateStateJson(
        self: *DemoRuntime,
        allocator: std.mem.Allocator,
        project_hint: []const u8,
        symbol: []const u8,
        state_name: []const u8,
    ) !?[]u8 {
        self.mu.lock();
        defer self.mu.unlock();

        // Site cart hydration
        if (std.mem.eql(u8, state_name, "inCart") or std.mem.eql(u8, state_name, "cartCount")) {
            const total = if (self.conn != null)
                try self.scalarInt("SELECT COALESCE(SUM(qty), 0) FROM site_cart", &.{})
            else
                self.fallback_cart;
            return try std.fmt.allocPrint(allocator, "{d}", .{total});
        }

        // TaskBoard counts hydration
        if (std.mem.eql(u8, state_name, "openCount")) {
            const open = if (self.conn != null)
                try self.scalarInt("SELECT COUNT(*) FROM tasks WHERE col != 'done'", &.{})
            else
                self.fallback_tasks_open;
            return try std.fmt.allocPrint(allocator, "{d}", .{open});
        }
        if (std.mem.eql(u8, state_name, "doneCount")) {
            const done = if (self.conn != null)
                try self.scalarInt("SELECT COUNT(*) FROM tasks WHERE col = 'done'", &.{})
            else
                self.fallback_tasks_done;
            return try std.fmt.allocPrint(allocator, "{d}", .{done});
        }

        // Roster hydration
        if (std.mem.eql(u8, state_name, "openShifts")) {
            const n = if (self.conn != null)
                try self.scalarInt("SELECT COUNT(*) FROM roster_shifts WHERE status = 'open'", &.{})
            else
                self.fallback_shifts_open;
            return try std.fmt.allocPrint(allocator, "{d}", .{n});
        }
        if (std.mem.eql(u8, state_name, "assignedShifts")) {
            const n = if (self.conn != null)
                try self.scalarInt("SELECT COUNT(*) FROM roster_shifts WHERE status = 'assigned'", &.{})
            else
                self.fallback_shifts_assigned;
            return try std.fmt.allocPrint(allocator, "{d}", .{n});
        }
        if (std.mem.eql(u8, state_name, "pending")) {
            if (std.mem.eql(u8, symbol, "Requests") or std.mem.indexOf(u8, project_hint, "roster") != null) {
                const n = if (self.conn != null)
                    try self.scalarInt("SELECT COUNT(*) FROM roster_requests WHERE status = 'pending'", &.{})
                else
                    self.fallback_roster_pending;
                return try std.fmt.allocPrint(allocator, "{d}", .{n});
            }
            if (std.mem.eql(u8, symbol, "Approvals") or std.mem.indexOf(u8, project_hint, "coop") != null) {
                const n = if (self.conn != null)
                    try self.scalarInt("SELECT COUNT(*) FROM coop_loans WHERE status = 'pending'", &.{})
                else
                    self.fallback_coop_pending;
                return try std.fmt.allocPrint(allocator, "{d}", .{n});
            }
        }

        // BayaniCoop active persona + balances hydration
        if (std.mem.eql(u8, state_name, "memberName") or
            std.mem.eql(u8, state_name, "shareCapital") or
            std.mem.eql(u8, state_name, "savingsBalance") or
            std.mem.eql(u8, state_name, "loanBalance") or
            std.mem.eql(u8, state_name, "balance") or
            (std.mem.eql(u8, state_name, "note") and std.mem.indexOf(u8, project_hint, "coop") != null))
        {
            if (self.conn) |*c| {
                var qr = try c.query(
                    allocator,
                    "SELECT m.code, m.name, m.role, m.share_capital, m.savings_php, m.loan_balance FROM coop_members m JOIN coop_session s ON s.active_member_id = m.id WHERE s.id = 1",
                    &.{},
                );
                defer qr.deinit();
                if (qr.rows.items.len > 0) {
                    const row = &qr.rows.items[0];
                    if (std.mem.eql(u8, state_name, "memberName")) {
                        return try jsonQuote(allocator, row.getText("name") orelse "Maria Santos");
                    }
                    if (std.mem.eql(u8, state_name, "shareCapital")) {
                        return try std.fmt.allocPrint(allocator, "{d}", .{row.getInt("share_capital") orelse 45000});
                    }
                    if (std.mem.eql(u8, state_name, "savingsBalance") or std.mem.eql(u8, state_name, "balance")) {
                        return try std.fmt.allocPrint(allocator, "{d}", .{row.getInt("savings_php") orelse 28500});
                    }
                    if (std.mem.eql(u8, state_name, "loanBalance")) {
                        return try std.fmt.allocPrint(allocator, "{d}", .{row.getInt("loan_balance") orelse 15000});
                    }
                    if (std.mem.eql(u8, state_name, "note")) {
                        const raw = try std.fmt.allocPrint(allocator, "Active session: {s} ({s} · {s})", .{
                            row.getText("name") orelse "Maria Santos",
                            row.getText("code") orelse "BC-1042",
                            row.getText("role") orelse "Credit Committee",
                        });
                        defer allocator.free(raw);
                        return try jsonQuote(allocator, raw);
                    }
                }
            } else if (std.mem.eql(u8, state_name, "balance") or std.mem.eql(u8, state_name, "savingsBalance")) {
                return try std.fmt.allocPrint(allocator, "{d}", .{self.fallback_coop_savings});
            }
        }

        return null;
    }

    /// Invokes a named Admin Panel or JSON endpoint symbol and returns owned JSON bytes.
    pub fn invokeSymbolJson(
        self: *DemoRuntime,
        allocator: std.mem.Allocator,
        symbol: []const u8,
        req: *req_mod.Request,
        params: std.json.Value,
    ) ![]u8 {
        self.mu.lock();
        defer self.mu.unlock();

        // Site
        if (std.mem.eql(u8, symbol, "storeKpis")) {
            const products = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM site_products", &.{}) else 4;
            const cart = if (self.conn != null) try self.scalarInt("SELECT COALESCE(SUM(qty), 0) FROM site_cart", &.{}) else self.fallback_cart;
            return std.fmt.allocPrint(
                allocator,
                "{{\"products\":{d},\"cartItems\":{d},\"orders\":128,\"revenueUsd\":4820,\"healthy\":true}}",
                .{ products, cart },
            );
        }
        if (std.mem.eql(u8, symbol, "listProducts")) {
            return self.queryTableJsonLocked(allocator, "SELECT sku, name, category, price_usd AS price, stock FROM site_products ORDER BY sku");
        }
        if (std.mem.eql(u8, symbol, "flushStoreCache")) {
            var cleared: i64 = self.fallback_cart;
            if (self.conn) |*c| {
                cleared = try self.scalarInt("SELECT COALESCE(SUM(qty), 0) FROM site_cart", &.{});
                _ = try c.execute("DELETE FROM site_cart", &.{});
            } else {
                self.fallback_cart = 0;
            }
            return std.fmt.allocPrint(allocator, "{{\"flushed\":true,\"clearedCartItems\":{d}}}", .{cleared});
        }

        // TaskBoard
        if (std.mem.eql(u8, symbol, "health")) {
            const total = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM tasks", &.{}) else (self.fallback_tasks_open + self.fallback_tasks_done);
            return std.fmt.allocPrint(allocator, "{{\"ok\":true,\"app\":\"taskboard\",\"engine\":\"lyn-zig\",\"tasks\":{d}}}", .{total});
        }
        if (std.mem.eql(u8, symbol, "uploadAttachment")) {
            return std.fmt.allocPrint(allocator, "{{\"uploaded\":true,\"bytes\":{d}}}", .{req.body.len});
        }
        if (std.mem.eql(u8, symbol, "taskboardKpis")) {
            const open = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM tasks WHERE col != 'done'", &.{}) else self.fallback_tasks_open;
            const done = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM tasks WHERE col = 'done'", &.{}) else self.fallback_tasks_done;
            return std.fmt.allocPrint(
                allocator,
                "{{\"openTasks\":{d},\"completedTasks\":{d},\"totalTasks\":{d},\"velocity\":{d}}}",
                .{ open, done, open + done, 22 + done * 2 },
            );
        }
        if (std.mem.eql(u8, symbol, "listAdminTasks")) {
            return self.queryTableJsonLocked(allocator, "SELECT id, title, priority, col FROM tasks ORDER BY id DESC");
        }
        if (std.mem.eql(u8, symbol, "importTasksCsv")) {
            var imported: usize = 0;
            var mp_opt: ?req_mod.MultipartData = null;
            defer if (mp_opt) |*m| m.deinit();
            const csv_text: []const u8 = blk: {
                if (params == .object) {
                    if (params.object.get("csv")) |cv| {
                        if (cv == .string) break :blk cv.string;
                    }
                }
                if (std.mem.indexOf(u8, req.contentType(), "multipart/form-data") != null) {
                    if (req.parseMultipart(allocator)) |mp| {
                        mp_opt = mp;
                        if (mp_opt.?.files.items.len > 0) break :blk mp_opt.?.files.items[0].data;
                        if (mp_opt.?.fields.get("csv")) |cf| break :blk cf;
                    } else |_| {}
                }
                break :blk req.body;
            };
            if (csv_text.len > 0) {
                var rows = try admin_mod.parseCsv(allocator, csv_text);
                defer {
                    for (rows.items) |*r| {
                        for (r.items) |cell| allocator.free(cell);
                        r.deinit(allocator);
                    }
                    rows.deinit(allocator);
                }
                for (rows.items, 0..) |r, idx| {
                    if (idx == 0 and r.items.len > 0 and std.ascii.eqlIgnoreCase(r.items[0], "title")) continue;
                    if (r.items.len == 0 or r.items[0].len == 0) continue;
                    const title = r.items[0];
                    const prio = if (r.items.len > 1 and r.items[1].len > 0) r.items[1] else "medium";
                    const col = if (r.items.len > 2 and r.items[2].len > 0) r.items[2] else "todo";
                    if (self.conn) |*c| {
                        _ = try c.execute("INSERT INTO tasks (title, priority, col) VALUES (?, ?, ?)", &.{
                            .{ .text = title },
                            .{ .text = prio },
                            .{ .text = col },
                        });
                    } else {
                        self.fallback_tasks_open += 1;
                    }
                    imported += 1;
                }
            }
            return std.fmt.allocPrint(allocator, "{{\"imported\":{d}}}", .{imported});
        }
        if (std.mem.eql(u8, symbol, "resetTaskboard")) {
            if (self.conn != null) {
                try self.seedTasksLocked();
            } else {
                self.fallback_tasks_open = 4;
                self.fallback_tasks_done = 2;
            }
            return allocator.dupe(u8, "{\"reset\":true,\"tasks\":6}");
        }

        // ShiftGrid Roster
        if (std.mem.eql(u8, symbol, "rosterHealth")) {
            return allocator.dupe(u8, "{\"ok\":true,\"app\":\"roster\",\"engine\":\"lyn-zig\"}");
        }
        if (std.mem.eql(u8, symbol, "rosterForecast")) {
            const open = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM roster_shifts WHERE status = 'open'", &.{}) else self.fallback_shifts_open;
            const assigned = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM roster_shifts WHERE status = 'assigned'", &.{}) else self.fallback_shifts_assigned;
            const pending = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM roster_requests WHERE status = 'pending'", &.{}) else self.fallback_roster_pending;
            const total = open + assigned;
            const cov: i64 = if (total > 0) @divTrunc(assigned * 100, total) else 100;
            return std.fmt.allocPrint(
                allocator,
                "{{\"coveragePct\":{d},\"assignedShifts\":{d},\"openShifts\":{d},\"pendingRequests\":{d},\"overtimeAlerts\":0}}",
                .{ cov, assigned, open, pending },
            );
        }
        if (std.mem.eql(u8, symbol, "listAdminShifts")) {
            return self.queryTableJsonLocked(allocator, "SELECT id, dept, shift_type, role, status FROM roster_shifts ORDER BY status DESC, id ASC");
        }

        // BayaniCoop
        if (std.mem.eql(u8, symbol, "coopSummary")) {
            const members = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM coop_members", &.{}) else 3;
            const savings = if (self.conn != null) try self.scalarInt("SELECT COALESCE(SUM(savings_php), 0) FROM coop_members", &.{}) else self.fallback_coop_savings;
            const cbu = if (self.conn != null) try self.scalarInt("SELECT COALESCE(SUM(share_capital), 0) FROM coop_members", &.{}) else 147000;
            const pending = if (self.conn != null) try self.scalarInt("SELECT COUNT(*) FROM coop_loans WHERE status = 'pending'", &.{}) else self.fallback_coop_pending;
            return std.fmt.allocPrint(
                allocator,
                "{{\"members\":{d},\"totalSavingsPhp\":{d},\"totalShareCapitalPhp\":{d},\"pendingApprovals\":{d}}}",
                .{ members, savings, cbu, pending },
            );
        }
        if (std.mem.eql(u8, symbol, "listCoopMembers")) {
            return self.queryTableJsonLocked(allocator, "SELECT code, name, role, share_capital, savings_php, loan_balance FROM coop_members ORDER BY id ASC");
        }
        if (std.mem.eql(u8, symbol, "listCoopLoans")) {
            return self.queryTableJsonLocked(allocator, "SELECT id, member, purpose, principal_php, months, status FROM coop_loans ORDER BY id DESC");
        }

        // Generic endpoint fallback
        return std.fmt.allocPrint(allocator, "{{\"ok\":true,\"symbol\":\"{s}\",\"engine\":\"lyn-zig\"}}", .{symbol});
    }

    fn queryTableJsonLocked(self: *DemoRuntime, allocator: std.mem.Allocator, sql: []const u8) ![]u8 {
        if (self.conn) |*c| {
            var qr = try c.query(allocator, sql, &.{});
            defer qr.deinit();
            const items_json = try qr.toJson(allocator);
            defer allocator.free(items_json);
            return std.fmt.allocPrint(allocator, "{{\"items\":{s},\"total\":{d}}}", .{ items_json, qr.rows.items.len });
        }
        return allocator.dupe(u8, "{\"items\":[],\"total\":0}");
    }

    // -------------------------------------------------------------------------
    // RPC Handlers
    // -------------------------------------------------------------------------

    fn rpcSiteAddToCart(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const sku = argStr(args, 0, "uji-matcha");
        const qty = argIntIn(args, 1, 1, 1, 1000);
        var total: i64 = 0;
        if (self.conn) |*c| {
            _ = try c.execute(
                "INSERT INTO site_cart (sku, qty) VALUES (?, ?) ON CONFLICT(sku) DO UPDATE SET qty = qty + excluded.qty",
                &.{ .{ .text = sku }, .{ .int = qty } },
            );
            total = try self.scalarInt("SELECT COALESCE(SUM(qty), 0) FROM site_cart", &.{});
        } else {
            self.fallback_cart +|= qty;
            total = self.fallback_cart;
        }
        return .{ .ok_json = try std.fmt.allocPrint(allocator, "{d}", .{total}) };
    }

    fn rpcCreateTask(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const raw_title = std.mem.trim(u8, argStr(args, 0, ""), " \t\r\n");
        const title = if (raw_title.len > 0) raw_title else "Sprint Task";
        const prio = argStr(args, 1, "medium");
        var id: i64 = 1;
        if (self.conn) |*c| {
            id = try c.insert("INSERT INTO tasks (title, priority, col) VALUES (?, ?, 'todo')", &.{
                .{ .text = title },
                .{ .text = prio },
            });
        } else {
            self.fallback_tasks_open += 1;
            id = self.fallback_tasks_open + self.fallback_tasks_done;
        }
        const msg = try std.fmt.allocPrint(allocator, "Created '{s}' ({s}) — #{d}", .{ title, prio, id });
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcMoveTask(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const id = argInt(args, 0, 1);
        const col = argStr(args, 1, "doing");
        if (self.conn) |*c| {
            _ = try c.execute("UPDATE tasks SET col = ? WHERE id = ?", &.{
                .{ .text = col },
                .{ .int = id },
            });
        }
        const msg = try std.fmt.allocPrint(allocator, "Moved task #{d} to {s}", .{ id, col });
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcDeleteTask(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const id = argInt(args, 0, 1);
        if (self.conn) |*c| {
            _ = try c.execute("DELETE FROM tasks WHERE id = ?", &.{.{ .int = id }});
        } else if (self.fallback_tasks_open > 0) {
            self.fallback_tasks_open -= 1;
        }
        return .{ .ok_json = try std.fmt.allocPrint(allocator, "{d}", .{id}) };
    }

    fn rpcComputeSprintVelocity(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const sprint_id = argIntIn(args, 0, 3, 0, 1_000_000);
        const done = if (self.conn != null)
            try self.scalarInt("SELECT COUNT(*) FROM tasks WHERE col = 'done'", &.{})
        else
            self.fallback_tasks_done;
        return .{ .ok_json = try std.fmt.allocPrint(allocator, "{d}", .{sprint_id * 13 + done * 2}) };
    }

    fn rpcRosterClaimShift(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const id = argInt(args, 0, 101);
        if (self.conn) |*c| {
            _ = try c.execute("UPDATE roster_shifts SET status = 'assigned' WHERE id = ?", &.{.{ .int = id }});
        } else {
            if (self.fallback_shifts_open > 0) self.fallback_shifts_open -= 1;
            self.fallback_shifts_assigned += 1;
        }
        const msg = try std.fmt.allocPrint(allocator, "Claimed shift #{d} (saved to SQLite)", .{id});
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcRosterAddShift(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const dept = argStr(args, 0, "ER");
        const stype = argStr(args, 1, "day");
        var id: i64 = 104;
        if (self.conn) |*c| {
            id = try c.insert(
                "INSERT INTO roster_shifts (dept, shift_type, role, status) VALUES (?, ?, 'Staff Clinician', 'open')",
                &.{ .{ .text = dept }, .{ .text = stype } },
            );
        } else {
            self.fallback_shifts_open += 1;
        }
        const msg = try std.fmt.allocPrint(allocator, "Published {s} {s} shift (#{d})", .{ dept, stype, id });
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcRosterApproveRequest(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const id = argInt(args, 0, 1);
        if (self.conn) |*c| {
            _ = try c.execute("UPDATE roster_requests SET status = 'approved' WHERE id = ?", &.{.{ .int = id }});
        } else if (self.fallback_roster_pending > 0) {
            self.fallback_roster_pending -= 1;
        }
        const msg = try std.fmt.allocPrint(allocator, "Approved swap/PTO request #{d}", .{id});
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcRosterRejectRequest(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const id = argInt(args, 0, 1);
        if (self.conn) |*c| {
            _ = try c.execute("UPDATE roster_requests SET status = 'declined' WHERE id = ?", &.{.{ .int = id }});
        } else if (self.fallback_roster_pending > 0) {
            self.fallback_roster_pending -= 1;
        }
        const msg = try std.fmt.allocPrint(allocator, "Declined swap/PTO request #{d}", .{id});
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcCoopSwitchPersona(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const member_id = argInt(args, 0, 1);
        if (self.conn) |*c| {
            _ = try c.execute("UPDATE coop_session SET active_member_id = ? WHERE id = 1", &.{.{ .int = member_id }});
            var qr = try c.query(allocator, "SELECT code, name, role FROM coop_members WHERE id = ?", &.{.{ .int = member_id }});
            defer qr.deinit();
            if (qr.rows.items.len > 0) {
                const row = &qr.rows.items[0];
                const msg = try std.fmt.allocPrint(allocator, "Active session: {s} ({s} · {s})", .{
                    row.getText("name") orelse "Member",
                    row.getText("code") orelse "BC-1000",
                    row.getText("role") orelse "Member",
                });
                defer allocator.free(msg);
                return .{ .ok_json = try jsonQuote(allocator, msg) };
            }
        }
        const msg = try std.fmt.allocPrint(allocator, "Switched to member #{d}", .{member_id});
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcCoopDeposit(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const amount = argIntIn(args, 0, 1000, 1, 10_000_000);
        var bal: i64 = 0;
        if (self.conn) |*c| {
            _ = try c.execute(
                "UPDATE coop_members SET savings_php = savings_php + ? WHERE id = (SELECT active_member_id FROM coop_session WHERE id = 1)",
                &.{.{ .int = amount }},
            );
            bal = try self.scalarInt(
                "SELECT m.savings_php FROM coop_members m JOIN coop_session s ON s.active_member_id = m.id WHERE s.id = 1",
                &.{},
            );
        } else {
            self.fallback_coop_savings +|= amount;
            bal = self.fallback_coop_savings;
        }
        return .{ .ok_json = try std.fmt.allocPrint(allocator, "{d}", .{bal}) };
    }

    fn rpcCoopWithdraw(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const amount = argIntIn(args, 0, 1000, 1, 10_000_000);
        var bal: i64 = 0;
        if (self.conn) |*c| {
            _ = try c.execute(
                "UPDATE coop_members SET savings_php = MAX(0, savings_php - ?) WHERE id = (SELECT active_member_id FROM coop_session WHERE id = 1)",
                &.{.{ .int = amount }},
            );
            bal = try self.scalarInt(
                "SELECT m.savings_php FROM coop_members m JOIN coop_session s ON s.active_member_id = m.id WHERE s.id = 1",
                &.{},
            );
        } else {
            self.fallback_coop_savings = @max(@as(i64, 0), self.fallback_coop_savings - amount);
            bal = self.fallback_coop_savings;
        }
        return .{ .ok_json = try std.fmt.allocPrint(allocator, "{d}", .{bal}) };
    }

    fn rpcCoopApplyLoan(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const principal = argIntIn(args, 0, 20000, 1000, 10_000_000);
        const months = argIntIn(args, 1, 12, 3, 360);
        var loan_id: i64 = 3;
        if (self.conn) |*c| {
            var qr = try c.query(
                allocator,
                "SELECT m.name FROM coop_members m JOIN coop_session s ON s.active_member_id = m.id WHERE s.id = 1",
                &.{},
            );
            defer qr.deinit();
            const member_name = if (qr.rows.items.len > 0) (qr.rows.items[0].getText("name") orelse "Maria Santos") else "Maria Santos";
            loan_id = try c.insert(
                "INSERT INTO coop_loans (member, purpose, principal_php, months, status) VALUES (?, 'Member Loan', ?, ?, 'pending')",
                &.{ .{ .text = member_name }, .{ .int = principal }, .{ .int = months } },
            );
        } else {
            self.fallback_coop_pending += 1;
        }
        const msg = try std.fmt.allocPrint(allocator, "Loan #{d} submitted: PHP {d} over {d} mos (pending approval)", .{ loan_id, principal, months });
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcCoopApproveLoan(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const id = argInt(args, 0, 1);
        if (self.conn) |*c| {
            _ = try c.execute("UPDATE coop_loans SET status = 'approved' WHERE id = ?", &.{.{ .int = id }});
        } else if (self.fallback_coop_pending > 0) {
            self.fallback_coop_pending -= 1;
        }
        const msg = try std.fmt.allocPrint(allocator, "Approved loan #{d} for disbursement", .{id});
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcCoopRejectLoan(raw_ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const self: *DemoRuntime = @ptrCast(@alignCast(raw_ctx.?));
        self.mu.lock();
        defer self.mu.unlock();
        const id = argInt(args, 0, 1);
        if (self.conn) |*c| {
            _ = try c.execute("UPDATE coop_loans SET status = 'declined' WHERE id = ?", &.{.{ .int = id }});
        } else if (self.fallback_coop_pending > 0) {
            self.fallback_coop_pending -= 1;
        }
        const msg = try std.fmt.allocPrint(allocator, "Declined loan #{d}", .{id});
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }

    fn rpcGreetServer(_: ?*anyopaque, allocator: std.mem.Allocator, _: *req_mod.Request, args: std.json.Value) anyerror!rpc_mod.RpcResult {
        const name = argStr(args, 0, "Zig");
        const msg = try std.fmt.allocPrint(allocator, "Hello from Zig server, {s}!", .{name});
        defer allocator.free(msg);
        return .{ .ok_json = try jsonQuote(allocator, msg) };
    }
};

pub const EndpointDispatchCtx = struct {
    demo: *DemoRuntime,
    symbol: []const u8,
};

pub fn handleDemoEndpoint(raw_ctx: ?*anyopaque, req: *req_mod.Request) anyerror!res_mod.Response {
    const ctx: *const EndpointDispatchCtx = @ptrCast(@alignCast(raw_ctx.?));
    const json_bytes = try ctx.demo.invokeSymbolJson(req.allocator, ctx.symbol, req, .null);
    var res = res_mod.Response.init(req.allocator, 200);
    errdefer {
        req.allocator.free(json_bytes);
        res.deinit();
    }
    try res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setBodyOwned(json_bytes);
    return res;
}

pub fn handleDemoAdminPanel(
    raw_ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    req: *req_mod.Request,
    params: std.json.Value,
) anyerror![]u8 {
    const ctx: *const EndpointDispatchCtx = @ptrCast(@alignCast(raw_ctx.?));
    return ctx.demo.invokeSymbolJson(allocator, ctx.symbol, req, params);
}

/// Seeds realistic RBAC roles and user groups matching the discovered project.
pub fn seedDemoRbac(perms: *perms_mod.Permissions, target: []const u8) !void {
    try perms.createRole("admin", "Administrator", "Full administrative access");
    try perms.setRolePermissions("admin", &.{"*"});
    try perms.assignRoleToUser("dev-admin@localhost", "admin");

    if (std.mem.indexOf(u8, target, "site") != null) {
        try perms.createRole("merchandiser", "Catalog Merchandiser", "Manage teas & ceramics catalog");
        try perms.setRolePermissions("merchandiser", &.{ "shop.view", "catalog.manage" });
        try perms.createUserGroup("store-ops", "Store Operations", "Kyoto fulfillment & catalog team");
        try perms.assignRoleToGroup("store-ops", "merchandiser");
    } else if (std.mem.indexOf(u8, target, "taskboard") != null or std.mem.indexOf(u8, target, "kanban") != null) {
        try perms.createRole("engineer", "Sprint Engineer", "View and create sprint tasks");
        try perms.setRolePermissions("engineer", &.{ "tasks.view", "tasks.create" });
        try perms.createRole("lead", "Engineering Lead", "Manage and import sprint boards");
        try perms.setRolePermissions("lead", &.{ "tasks.view", "tasks.create", "tasks.delete", "tasks.import" });
        try perms.createUserGroup("core-eng", "Core Engineering", "Zig platform engineers");
        try perms.assignRoleToGroup("core-eng", "lead");
    } else if (std.mem.indexOf(u8, target, "roster") != null) {
        try perms.createRole("clinician", "Hospital Clinician", "View schedule and claim open shifts");
        try perms.setRolePermissions("clinician", &.{"roster.view"});
        try perms.createRole("charge_manager", "Operations Manager", "Publish shifts and approve swaps");
        try perms.setRolePermissions("charge_manager", &.{ "roster.view", "roster.manage", "roster.approve" });
        try perms.createUserGroup("er-ops", "Emergency Ops", "ER & ICU charge managers");
        try perms.assignRoleToGroup("er-ops", "charge_manager");
    } else if (std.mem.indexOf(u8, target, "coop") != null) {
        try perms.createRole("member", "Cooperative Member", "Access portal and manage personal savings");
        try perms.setRolePermissions("member", &.{ "coop.member", "coop.savings" });
        try perms.createRole("credit_committee", "Credit Committee", "Approve or decline member loans");
        try perms.setRolePermissions("credit_committee", &.{ "coop.member", "coop.savings", "coop.approve" });
        try perms.createUserGroup("committee", "Credit Committee", "BayaniCoop elected loan approvers");
        try perms.assignRoleToGroup("committee", "credit_committee");
    }
}

fn argStr(args: std.json.Value, idx: usize, default_val: []const u8) []const u8 {
    if (args == .array and args.array.items.len > idx) {
        return switch (args.array.items[idx]) {
            .string => |s| s,
            else => default_val,
        };
    }
    return default_val;
}

fn argInt(args: std.json.Value, idx: usize, default_val: i64) i64 {
    if (args == .array and args.array.items.len > idx) {
        return switch (args.array.items[idx]) {
            .integer => |n| n,
            // Never @intFromFloat on client data: 1e300 or NaN would panic the server (H-24)
            .float => |f| rpc_mod.floatToInt(i64, f) catch default_val,
            .string => |s| std.fmt.parseInt(i64, s, 10) catch default_val,
            else => default_val,
        };
    }
    return default_val;
}

/// An integer argument that is added to or multiplied: kept in a range where that can't overflow. An i64 from the
/// client can, and an overflow stops the whole server in safe builds.
fn argIntIn(args: std.json.Value, idx: usize, default_val: i64, min: i64, max: i64) i64 {
    return std.math.clamp(argInt(args, idx, default_val), min, max);
}

fn jsonQuote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(allocator);
    errdefer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.write(s);
    return w.toOwnedSlice();
}

test "demo RPC argument conversion never panics on out-of-range floats (H-24)" {
    const allocator = std.testing.allocator;
    var p = try std.json.parseFromSlice(std.json.Value, allocator, "[1e300, -1e300, 2.0, 2.5]", .{});
    defer p.deinit();
    try std.testing.expectEqual(@as(i64, 1000), argInt(p.value, 0, 1000));
    try std.testing.expectEqual(@as(i64, 1000), argInt(p.value, 1, 1000));
    try std.testing.expectEqual(@as(i64, 2), argInt(p.value, 2, 1000));
    try std.testing.expectEqual(@as(i64, 1000), argInt(p.value, 3, 1000));
}

test "DemoRuntime persists cart, tasks, roster shifts, and coop savings/loans in SQLite" {
    const allocator = std.testing.allocator;
    var demo = try DemoRuntime.init(allocator, ":memory:");
    defer demo.deinit();

    var reg = rpc_mod.ServerRegistry.init(allocator);
    defer reg.deinit();
    try demo.registerRpcs(&reg);

    // 1. Site cart persistence
    var req1 = try req_mod.Request.init(allocator, "POST", "/_lyn/rpc");
    defer req1.deinit();
    try req1.addHeader("X-Lyn-Rpc", "1");
    req1.body = "{\"fn\":\"siteAddToCart\",\"args\":[\"uji-matcha\",3]}";
    var res1 = try reg.handleHttp(&req1, &.{}, 1700000000);
    defer res1.deinit();
    try std.testing.expectEqual(@as(u16, 200), res1.status);
    try std.testing.expect(std.mem.indexOf(u8, res1.body, "\"result\":3") != null);

    // 2. TaskBoard create + move + KPI query
    var req2 = try req_mod.Request.init(allocator, "POST", "/_lyn/rpc");
    defer req2.deinit();
    try req2.addHeader("X-Lyn-Rpc", "1");
    req2.body = "{\"fn\":\"createTask\",\"args\":[\"Ship Demo Suite\",\"high\"]}";
    var res2 = try reg.handleHttp(&req2, &.{}, 1700000000);
    defer res2.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res2.body, "Ship Demo Suite") != null);

    const kpis = try demo.invokeSymbolJson(allocator, "taskboardKpis", &req2, .null);
    defer allocator.free(kpis);
    try std.testing.expect(std.mem.indexOf(u8, kpis, "\"openTasks\":5") != null);

    // 3. Roster shift claim + add + approve
    var req3 = try req_mod.Request.init(allocator, "POST", "/_lyn/rpc");
    defer req3.deinit();
    try req3.addHeader("X-Lyn-Rpc", "1");
    req3.body = "{\"fn\":\"rosterClaimShift\",\"args\":[101]}";
    var res3 = try reg.handleHttp(&req3, &.{}, 1700000000);
    defer res3.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res3.body, "Claimed shift #101") != null);

    const forecast = try demo.invokeSymbolJson(allocator, "rosterForecast", &req3, .null);
    defer allocator.free(forecast);
    try std.testing.expect(std.mem.indexOf(u8, forecast, "\"openShifts\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, forecast, "\"assignedShifts\":19") != null);

    // 4. BayaniCoop deposit + loan application + live SSR state hydration
    var req4 = try req_mod.Request.init(allocator, "POST", "/_lyn/rpc");
    defer req4.deinit();
    try req4.addHeader("X-Lyn-Rpc", "1");
    req4.body = "{\"fn\":\"coopDeposit\",\"args\":[5000]}";
    var res4 = try reg.handleHttp(&req4, &.{}, 1700000000);
    defer res4.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res4.body, "\"result\":33500") != null);

    const hydrated = (try demo.hydrateStateJson(allocator, "examples/coop", "Index", "savingsBalance")).?;
    defer allocator.free(hydrated);
    try std.testing.expectEqualStrings("33500", hydrated);
}

test "extreme integers in server function arguments don't overflow (H-24)" {
    const allocator = std.testing.allocator;
    var demo = try DemoRuntime.init(allocator, ":memory:");
    defer demo.deinit();
    var req = try req_mod.Request.init(allocator, "POST", "/_lyn/rpc");
    defer req.deinit();
    var p = try std.json.parseFromSlice(std.json.Value, allocator, "[9223372036854775807, 9223372036854775807]", .{});
    defer p.deinit();
    var sku = try std.json.parseFromSlice(std.json.Value, allocator, "[\"uji-matcha\", 9223372036854775807]", .{});
    defer sku.deinit();
    const self: *anyopaque = &demo;
    for (0..2) |_| {
        for ([_]rpc_mod.RpcHandlerFn{ DemoRuntime.rpcComputeSprintVelocity, DemoRuntime.rpcCoopDeposit, DemoRuntime.rpcCoopWithdraw, DemoRuntime.rpcCoopApplyLoan }) |f| {
            allocator.free((try f(self, allocator, &req, p.value)).ok_json);
        }
        const total = (try DemoRuntime.rpcSiteAddToCart(self, allocator, &req, sku.value)).ok_json;
        defer allocator.free(total);
        // SUM(qty) used to fail with "integer overflow" from the second call on, and the page with it
        try std.testing.expect(try std.fmt.parseInt(i64, total, 10) <= 10_000);
    }
}
