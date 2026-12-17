//! Docs-only challenge app for Lyn-Zig: a standalone binary (docs/standalone.md) that
//! exercises SSR via lyn.node, endpoints, RPCs, sessions, uploads and hostile input.
const std = @import("std");
const lyn = @import("lyn");
const parsers = @import("parsers.zig");

const N = lyn.Node;
const A = std.mem.Allocator;

// ---------------------------------------------------------------- helpers
const Tm = struct {
    fn read(_: Tm) u64 {
        return 0;
    }
};
fn txt(a: A, comptime f: []const u8, args: anytype) N {
    const s = std.fmt.allocPrint(a, f, args) catch "ERR";
    return lyn.node.text(s);
}

fn page(req: *lyn.Request, title: []const u8, body_tree: N, helpers: []const []const u8, server: bool) !lyn.Response {
    var pg = lyn.Page.init(req.allocator);
    defer pg.deinit();
    pg.setTitle(title);
    pg.spa = false;
    pg.hot = false;
    for (helpers) |h| try pg.useHelper(h);
    if (server) {
        pg.features.server = true;
        pg.has_islands = true;
    }
    const body = try lyn.node.render(req.allocator, body_tree);
    const html = try pg.renderDocument(req.allocator, body);
    return lyn.Response.htmlOwned(req.allocator, pg.status, html);
}

// ---------------------------------------------------------------- 1. deep nesting
fn level(a: A, n: usize, leaf: []const u8) N {
    if (n == 0) return lyn.node.el("span", &.{lyn.Attr.str("class", "leaf")}, &.{lyn.node.text(leaf)});
    const kids = a.alloc(N, 1) catch unreachable;
    kids[0] = level(a, n - 1, leaf);
    const cls = std.fmt.allocPrint(a, "lvl-{d}", .{n}) catch "x";
    return lyn.node.el("div", &.{lyn.Attr.str("class", cls)}, kids);
}

fn deepPage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const depth: usize = @intCast(std.math.clamp(req.queryInt("depth", 12), 0, 100000));
    const tree = level(req.allocator, depth, "bottom");
    return page(req, "Deep", tree, &.{}, false);
}

// ---------------------------------------------------------------- 1b. recursive tree
var tree_count: usize = 0;
fn treeNode(a: A, depth: usize, max_depth: usize, fan: usize, counter: *usize) N {
    counter.* += 1;
    const id = counter.*;
    var kids: std.ArrayList(N) = .empty;
    kids.append(a, txt(a, "node {d} d={d}", .{ id, depth })) catch {};
    if (depth < max_depth) {
        // spine child continues the depth, plus `fan` leaves
        kids.append(a, treeNode(a, depth + 1, max_depth, fan, counter)) catch {};
        var i: usize = 0;
        while (i < fan) : (i += 1) {
            counter.* += 1;
            kids.append(a, lyn.node.el("li", &.{}, &.{txt(a, "leaf {d}", .{counter.*})})) catch {};
        }
    }
    const ul_kids = a.alloc(N, 1) catch unreachable;
    ul_kids[0] = lyn.node.el("ul", &.{}, kids.items);
    return lyn.node.el("li", &.{lyn.Attr.str("data-depth", std.fmt.allocPrint(a, "{d}", .{depth}) catch "")}, ul_kids);
}

fn treePage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const depth: usize = @intCast(std.math.clamp(req.queryInt("depth", 60), 0, 100000));
    const fan: usize = @intCast(std.math.clamp(req.queryInt("fan", 32), 0, 1000));
    var counter: usize = 0;
    const root = treeNode(req.allocator, 0, depth, fan, &counter);
    const tree = lyn.node.el("main", &.{}, &.{ txt(req.allocator, "total={d}", .{counter}), lyn.node.el("ul", &.{}, &.{root}) });
    return page(req, "Tree", tree, &.{}, false);
}

// ---------------------------------------------------------------- 1c. conditionals & loops
fn grade(score: i64) []const u8 {
    return if (score >= 90) "A" else if (score >= 80) "B" else if (score >= 70) "C" else if (score >= 60) "D" else if (score >= 0) "F" else "invalid";
}

fn condPage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    const x = req.queryInt("x", 75);
    const name = req.query("name");
    var kids: std.ArrayList(N) = .empty;
    try kids.append(a, lyn.node.el("p", &.{lyn.Attr.str("id", "grade")}, &.{lyn.node.text(grade(x))}));
    // nested + short circuit
    const msg = if (name) |n| (if (n.len == 0) "empty-name" else if (n.len > 10 and std.mem.startsWith(u8, n, "admin")) "long-admin" else n) else "no-name";
    try kids.append(a, lyn.node.el("p", &.{lyn.Attr.str("id", "name")}, &.{lyn.node.text(msg)}));
    if (x > 50 and (name == null or name.?.len < 3)) try kids.append(a, lyn.node.el("p", &.{lyn.Attr.str("id", "sc")}, &.{lyn.node.text("short-circuit-branch")}));
    // loops 3 deep with continue / break, keyed
    var rows: std.ArrayList(N) = .empty;
    outer: for (0..6) |i| {
        if (i == 1) continue;
        for (0..5) |j| {
            if (j == 3) continue :outer;
            var cells: std.ArrayList(N) = .empty;
            for (0..4) |k| {
                if (k == 2 and i == 4) break;
                try cells.append(a, txt(a, "{d}{d}{d} ", .{ i, j, k }));
            }
            const key = try std.fmt.allocPrint(a, "r-{d}-{d}", .{ i, j });
            try rows.append(a, lyn.node.el("li", &.{lyn.Attr.str("data-key", key)}, cells.items));
            if (i == 5 and j == 1) break :outer;
        }
    }
    try kids.append(a, lyn.node.el("ul", &.{lyn.Attr.str("id", "loops")}, rows.items));
    // empty list
    const empty: []const N = &.{};
    try kids.append(a, lyn.node.el("ul", &.{lyn.Attr.str("id", "empty")}, empty));
    return page(req, "Cond", lyn.node.el("main", &.{}, kids.items), &.{}, false);
}

// ---------------------------------------------------------------- 1d. 10k table
const Row = struct { id: u32, name: []const u8, score: f64, cat: []const u8 };
var rows_10k: [10000]Row = undefined;
var names_buf: [10000][24]u8 = undefined;
const cats = [_][]const u8{ "alpha", "beta", "gamma", "délta", "ε", "<b>x</b>" };

fn initRows() void {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    for (&rows_10k, 0..) |*row, i| {
        const nm = std.fmt.bufPrint(&names_buf[i], "item-{d:0>5}", .{(i * 7919) % 10000}) catch "x";
        row.* = .{ .id = @intCast(i + 1), .name = nm, .score = @as(f64, @floatFromInt(r.intRangeAtMost(i32, -50000, 50000))) / 100.0, .cat = cats[i % cats.len] };
    }
}

const SortCtx = struct { col: []const u8, desc: bool };
fn sortLess(ctx: SortCtx, x: Row, y: Row) bool {
    return if (ctx.desc) baseLess(ctx.col, y, x) else baseLess(ctx.col, x, y);
}
fn baseLess(col: []const u8, x: Row, y: Row) bool {
    const lt = if (std.mem.eql(u8, col, "score")) (x.score < y.score or (x.score == y.score and x.id < y.id)) else if (std.mem.eql(u8, col, "name")) (std.mem.order(u8, x.name, y.name) == .lt) else if (std.mem.eql(u8, col, "cat")) (std.mem.order(u8, x.cat, y.cat) == .lt or (std.mem.eql(u8, x.cat, y.cat) and x.id < y.id)) else x.id < y.id;
    return lt;
}

fn tablePage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    const t = Tm{};
    const q = req.query("q") orelse "";
    const col = req.query("sort") orelse "id";
    const desc = std.mem.eql(u8, req.query("dir") orelse "asc", "desc");
    const per: usize = @intCast(std.math.clamp(req.queryInt("per", 50), 1, 10000));
    const pg_no: usize = @intCast(std.math.clamp(req.queryInt("page", 1), 1, 1_000_000));
    var filtered: std.ArrayList(Row) = .empty;
    for (rows_10k) |r| {
        if (q.len == 0 or std.mem.indexOf(u8, r.name, q) != null or std.mem.indexOf(u8, r.cat, q) != null) try filtered.append(a, r);
    }
    std.mem.sort(Row, filtered.items, SortCtx{ .col = col, .desc = desc }, sortLess);
    const total = filtered.items.len;
    const pages = if (total == 0) 1 else (total + per - 1) / per;
    const start = @min((pg_no - 1) * per, total);
    const end = @min(start + per, total);
    var trs: std.ArrayList(N) = .empty;
    for (filtered.items[start..end]) |r| {
        const tds = try a.alloc(N, 4);
        tds[0] = lyn.node.el("td", &.{}, &.{txt(a, "{d}", .{r.id})});
        tds[1] = lyn.node.el("td", &.{}, &.{lyn.node.text(r.name)});
        tds[2] = lyn.node.el("td", &.{}, &.{txt(a, "{d:.2}", .{r.score})});
        tds[3] = lyn.node.el("td", &.{}, &.{lyn.node.text(r.cat)});
        try trs.append(a, lyn.node.el("tr", &.{lyn.Attr.str("data-key", try std.fmt.allocPrint(a, "{d}", .{r.id}))}, tds));
    }
    const build_ns = t.read();
    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("p", &.{lyn.Attr.str("id", "meta")}, &.{txt(a, "total={d} pages={d} page={d} build_ms={d}", .{ total, pages, pg_no, build_ns / 1_000_000 })}),
        lyn.node.el("table", &.{}, &.{lyn.node.el("tbody", &.{}, trs.items)}),
    });
    return page(req, "Table", tree, &.{}, false);
}

// ---------------------------------------------------------------- 1e. odd values (SSR text + state JSON)
fn valuesPage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    const neg0: f64 = -0.0;
    const big: i64 = 9007199254740993;
    const f: f64 = 0.1 + 0.2;
    const opt: ?i64 = null;
    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("p", &.{lyn.Attr.str("id", "neg0")}, &.{txt(a, "{d}", .{neg0})}),
        lyn.node.el("p", &.{lyn.Attr.str("id", "big")}, &.{txt(a, "{d}", .{big})}),
        lyn.node.el("p", &.{lyn.Attr.str("id", "f")}, &.{txt(a, "{d}", .{f})}),
        lyn.node.el("p", &.{lyn.Attr.str("id", "null")}, &.{txt(a, "{?}", .{opt})}),
        lyn.node.el("p", &.{lyn.Attr.str("id", "zero")}, &.{txt(a, "{d}", .{@as(i64, 0)})}),
        lyn.node.el("p", &.{lyn.Attr.str("id", "emptytext")}, &.{lyn.node.text("")}),
    });
    return page(req, "Values", tree, &.{ "fmt", "parseInt", "parseFloat", "round", "len", "slice", "split", "join", "replace", "indexOf", "toUpper", "trim", "padLeft", "formatNumber", "jsonParse", "jsonStringify", "keys", "sort", "unique", "urlDecode", "urlEncode", "substr", "eql", "str", "contains", "slugify", "range", "sum", "capitalize" }, true);
}

// ---------------------------------------------------------------- 5. hostile render
fn xssPage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    const s = req.query("s") orelse "<script>alert(1)</script>\"'&";
    const url = req.query("u") orelse "javascript:alert(1)";
    const attr = req.query("an") orelse "onclick";
    const tag = req.query("tag") orelse "div";
    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("p", &.{lyn.Attr.str("id", "t")}, &.{lyn.node.text(s)}),
        lyn.node.el("p", &.{ lyn.Attr.str("id", "attr"), lyn.Attr.str("title", s), lyn.Attr.str("class", s) }, &.{lyn.node.text("attr")}),
        lyn.node.el("a", &.{ lyn.Attr.str("id", "href"), lyn.Attr.str("href", url) }, &.{lyn.node.text("link")}),
        lyn.node.el("img", &.{ lyn.Attr.str("id", "img"), lyn.Attr.str("src", url) }, &.{}),
        lyn.node.el("iframe", &.{ lyn.Attr.str("id", "ifr"), lyn.Attr.str("srcdoc", s) }, &.{}),
        lyn.node.el("p", &.{ lyn.Attr.str("id", "dyn"), lyn.Attr.str(attr, "alert(2)") }, &.{lyn.node.text("dyn-attr")}),
        lyn.node.el(tag, &.{lyn.Attr.str("id", "tag")}, &.{lyn.node.text("tag-from-data")}),
        lyn.node.el("a", &.{ lyn.Attr.str("id", "srcset"), lyn.Attr.str("srcset", url) }, &.{}),
        lyn.node.el("style", &.{}, &.{lyn.node.text(s)}),
        lyn.node.el("script", &.{lyn.Attr.str("type", "application/json")}, &.{lyn.node.text(s)}),
        lyn.node.el("textarea", &.{}, &.{lyn.node.text(s)}),
    });
    _ = a;
    return page(req, s, tree, &.{}, false);
}

// ---------------------------------------------------------------- permissions + document head
fn checkPerm(_: ?*anyopaque, key: []const u8) bool {
    return std.mem.startsWith(u8, key, "tasks.");
}
fn permPage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("button", &.{lyn.Attr.str("permission", "tasks.create")}, &.{lyn.node.text("New Task")}),
        lyn.node.el("button", &.{lyn.Attr.str("permission", "billing.refund")}, &.{lyn.node.text("Refund")}),
        lyn.node.el("div", &.{lyn.Attr.str("permission", "billing.view|tasks.view")}, &.{lyn.node.text("either")}),
        lyn.node.el("div", &.{lyn.Attr.str("permission", "")}, &.{lyn.node.text("empty-perm")}),
    });
    const body = try lyn.node.renderWithPermissions(a, tree, .{ .ctx = null, .check_fn = checkPerm });
    const plain = try lyn.node.render(a, tree);
    var pg = lyn.Page.init(a);
    defer pg.deinit();
    pg.setTitle(req.query("t") orelse "Perms");
    pg.spa = true;
    pg.hot = false;
    pg.csp_nonce = req.query("nonce") orelse "n0nce";
    pg.permissions_json = req.query("pj") orelse "[\"tasks.*\"]";
    pg.lang = req.query("lang") orelse "en";
    try pg.addMeta("description", req.query("d") orelse "x");
    const both = try std.fmt.allocPrint(a, "{s}<hr><section id=plain>{s}</section>", .{ body, plain });
    const html = try pg.renderDocument(a, both);
    return lyn.Response.htmlOwned(a, 200, html);
}

// ---------------------------------------------------------------- 2. parsing endpoints
fn csvEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const t = Tm{};
    const rows = parsers.parseCsv(req.allocator, req.body) catch |e| {
        return lyn.Response.jsonValue(req.allocator, 422, .{ .@"error" = @errorName(e) });
    };
    return lyn.Response.jsonValue(req.allocator, 200, .{ .rows = rows.len, .data = if (rows.len <= 50) rows else rows[0..50], .ms = t.read() / 1_000_000 });
}

fn exprEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const src = req.query("e") orelse req.body;
    const v = parsers.Expr.eval(src) catch |e| return lyn.Response.jsonValue(req.allocator, 422, .{ .@"error" = @errorName(e) });
    return lyn.Response.jsonValue(req.allocator, 200, .{ .value = v });
}

fn jsonEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const t = Tm{};
    var parsed = req.parseJsonBody(req.allocator) catch |e| {
        return lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
    };
    defer parsed.deinit();
    const st = parsers.jsonStats(parsed.value);
    return lyn.Response.jsonValue(req.allocator, 200, .{ .stats = st, .echo = if (req.queryBool("echo")) parsed.value else null, .ms = t.read() / 1_000_000 });
}

fn queryEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    return lyn.Response.jsonValue(req.allocator, 200, .{
        .tag = req.query("tag"),
        .n = req.queryInt("n", -1),
        .flag = req.queryBool("flag"),
        .target = req.target,
        .path = req.path,
        .empty = req.query("empty"),
        .plus = req.query("plus"),
    });
}

fn echoEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    var parsed = req.parseJsonBody(req.allocator) catch |e| return lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
    defer parsed.deinit();
    return lyn.Response.jsonValue(req.allocator, 200, parsed.value);
}

fn validateEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    var parsed = req.parseJsonBody(req.allocator) catch return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"bad json\"}");
    defer parsed.deinit();
    if (parsed.value != .object) return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"object expected\"}");
    const o = parsed.value.object;
    const get = struct {
        fn g(ob: std.json.ObjectMap, k: []const u8) ?[]const u8 {
            const v = ob.get(k) orelse return null;
            return if (v == .string) v.string else null;
        }
    }.g;
    var outcome = try lyn.validator.validate(req.allocator, &.{
        .{ .name = "email", .value = get(o, "email") },
        .{ .name = "age", .value = get(o, "age") },
        .{ .name = "amount", .value = get(o, "amount") },
        .{ .name = "role", .value = get(o, "role") },
        .{ .name = "born", .value = get(o, "born") },
        .{ .name = "is_admin", .value = get(o, "is_admin") },
    }, &.{
        .{ .field = "email", .rules = "required|email" },
        .{ .field = "age", .rules = "required|int|between:13,120" },
        .{ .field = "amount", .rules = "nullable|numeric|min:0|max:1000" },
        .{ .field = "role", .rules = "required|in:member,lead,admin" },
        .{ .field = "born", .rules = "nullable|date" },
    });
    defer outcome.deinit();
    if (!outcome.ok()) {
        const ej = try outcome.toErrorJson(req.allocator);
        return lyn.Response.jsonRaw(req.allocator, 422, ej);
    }
    var keys: std.ArrayList([]const u8) = .empty;
    var it = outcome.validated.iterator();
    while (it.next()) |e| try keys.append(req.allocator, e.key_ptr.*);
    return lyn.Response.jsonValue(req.allocator, 200, .{ .ok = true, .validated_keys = keys.items });
}

fn uploadEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    var mp = req.parseMultipart(req.allocator) catch |e| return lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
    defer mp.deinit();
    const caption = mp.fields.get("caption") orelse "";
    const file = mp.file("doc") orelse return lyn.Response.jsonRaw(req.allocator, 400, "{\"error\":\"missing doc\"}");
    file.validate(.{ .max_bytes = 2 * 1024 * 1024, .allowed_mimes = &.{ "image/*", "text/plain" } }) catch |e| {
        return lyn.Response.jsonValue(req.allocator, 422, .{ .@"error" = @errorName(e), .sniffed = file.sniffedMime() });
    };
    const safe = try file.safeFilename(req.allocator);
    const hash = file.sha256Hex();
    return lyn.Response.jsonValue(req.allocator, 201, .{ .caption = caption, .size = file.size(), .sniffed = file.sniffedMime(), .ext = file.sniffedExtension(), .client_name = file.filename, .safe_name = safe, .sha = &hash });
}

fn boomEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    if (req.queryBool("panic")) {
        var arr = [_]u8{ 1, 2, 3 };
        const idx: usize = @intCast(req.queryInt("i", 7));
        arr[idx] = 9; // out-of-bounds in safe builds
        return lyn.Response.text(req.allocator, 200, "no panic?");
    }
    return error.SomethingBroke;
}

fn redirEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const next = req.query("next") orelse "/";
    return lyn.Response.redirect(req.allocator, next, 0) catch |e| lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
}

fn cookieEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    var res = try lyn.Response.text(req.allocator, 200, "ok");
    const v = req.query("v") orelse "x";
    res.setCookie("demo", v, .{}) catch |e| {
        res.deinit();
        return lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
    };
    res.setHeader("X-Echo", v) catch |e| {
        res.deinit();
        return lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
    };
    return res;
}

// ---------------------------------------------------------------- 4. sessions + wizard
const Wizard = struct { step: u8 = 1, name: []const u8 = "", email: []const u8 = "", plan: []const u8 = "", items: u32 = 0 };
var sess_mutex: lyn.sync.Mutex = .{};
var sessions: std.StringHashMapUnmanaged(Wizard) = .empty;
var sess_gpa: A = undefined;
var sess_counter: u64 = 0;

fn sessionId(req: *lyn.Request) ?[]const u8 {
    return req.cookie("wiz");
}

fn wizardGet(req: *lyn.Request) Wizard {
    const sid = sessionId(req) orelse return .{};
    sess_mutex.lock();
    defer sess_mutex.unlock();
    return sessions.get(sid) orelse .{};
}

fn wizardPut(sid: []const u8, w: Wizard) !void {
    sess_mutex.lock();
    defer sess_mutex.unlock();
    const gop = try sessions.getOrPut(sess_gpa, sid);
    if (!gop.found_existing) gop.key_ptr.* = try sess_gpa.dupe(u8, sid);
    // copy strings into long-lived memory
    gop.value_ptr.* = .{ .step = w.step, .name = try sess_gpa.dupe(u8, w.name), .email = try sess_gpa.dupe(u8, w.email), .plan = try sess_gpa.dupe(u8, w.plan), .items = w.items };
}

fn wizardPage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    const step_s = req.param("step") orelse "1";
    const step = std.fmt.parseInt(u8, step_s, 10) catch return lyn.Response.text(a, 404, "no such step");
    const w = wizardGet(req);
    if (step > w.step) return lyn.Response.redirect(a, try std.fmt.allocPrint(a, "/wizard/{d}", .{w.step}), 303);
    const tree = lyn.node.el("main", &.{}, &.{
        lyn.node.el("h1", &.{}, &.{txt(a, "Step {d} of 3", .{step})}),
        lyn.node.el("p", &.{lyn.Attr.str("id", "state")}, &.{txt(a, "name={s} email={s} plan={s} items={d} reached={d}", .{ w.name, w.email, w.plan, w.items, w.step })}),
    });
    return page(req, "Wizard", tree, &.{}, false);
}

fn wizardPost(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    var parsed = req.parseJsonBody(a) catch return lyn.Response.jsonRaw(a, 400, "{\"error\":\"bad json\"}");
    defer parsed.deinit();
    if (parsed.value != .object) return lyn.Response.jsonRaw(a, 400, "{\"error\":\"object expected\"}");
    const o = parsed.value.object;
    var sid_owned: []const u8 = undefined;
    var new_cookie = false;
    if (sessionId(req)) |s| sid_owned = s else {
        sess_mutex.lock();
        sess_counter += 1;
        const n = sess_counter;
        sess_mutex.unlock();
        sid_owned = try std.fmt.allocPrint(a, "s{d}", .{n});
        new_cookie = true;
    }
    var w = blk: {
        sess_mutex.lock();
        defer sess_mutex.unlock();
        break :blk sessions.get(sid_owned) orelse Wizard{};
    };
    const step: u8 = if (o.get("step")) |v| (if (v == .integer) @intCast(std.math.clamp(v.integer, 1, 3)) else 1) else 1;
    if (step > w.step) return lyn.Response.jsonValue(a, 409, .{ .@"error" = "step not reached", .reached = w.step });
    const sget = struct {
        fn g(ob: std.json.ObjectMap, k: []const u8) ?[]const u8 {
            const v = ob.get(k) orelse return null;
            return if (v == .string) v.string else null;
        }
    }.g;
    switch (step) {
        1 => {
            const name = sget(o, "name") orelse "";
            if (std.mem.trim(u8, name, " ").len < 2) return lyn.Response.jsonValue(a, 422, .{ .errors = .{ .name = "too short" } });
            w.name = name;
            w.step = @max(w.step, 2);
        },
        2 => {
            var outcome = try lyn.validator.validate(a, &.{.{ .name = "email", .value = sget(o, "email") }}, &.{.{ .field = "email", .rules = "required|email" }});
            defer outcome.deinit();
            if (!outcome.ok()) return lyn.Response.jsonRaw(a, 422, try outcome.toErrorJson(a));
            w.email = sget(o, "email").?;
            w.step = @max(w.step, 3);
        },
        else => {
            w.plan = sget(o, "plan") orelse "free";
            w.items += 1;
        },
    }
    try wizardPut(sid_owned, w);
    var res = try lyn.Response.jsonValue(a, 200, .{ .ok = true, .reached = w.step, .items = w.items });
    if (new_cookie) try res.setCookie("wiz", sid_owned, .{});
    return res;
}

// ---------------------------------------------------------------- auth
var auth_mgr: lyn.auth.AuthManager = undefined;
var g_io: std.Io = undefined;

fn loginEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    const user = req.query("user") orelse "ada";
    const now: i64 = 1_800_000_000;
    const cookie = try auth_mgr.createSession(g_io, user, 3600, now);
    var res = try lyn.Response.redirect(a, req.query("next") orelse "/secret", 303);
    try res.setCookie("sid", cookie, .{});
    return res;
}

fn secretPage(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const a = req.allocator;
    return page(req, "Secret", lyn.node.el("main", &.{}, &.{txt(a, "secret for {?s}", .{req.user_id})}), &.{}, false);
}

/// Global middleware (signature learned from the compiler; not in the docs):
/// turns the AuthManager session cookie into req.user_id.
fn sessionMw(_: ?*anyopaque, req: *lyn.Request, next: *const fn (?*anyopaque, *lyn.Request) anyerror!lyn.Response, next_ctx: ?*anyopaque) anyerror!lyn.Response {
    if (req.cookie("sid")) |c| {
        if (auth_mgr.lookupSession(c, 1_800_000_100)) |sess| {
            req.user_id = sess.effectiveUserId();
        }
    }
    return next(next_ctx, req);
}

var g_hub: *lyn.live.LiveHub = undefined;
var g_bc: *lyn.events.BroadcastHub = undefined;
fn guardOwnUserChannel(_: ?*anyopaque, req: *const lyn.Request, ch_name: []const u8) bool {
    const uid = req.user_id orelse return false;
    if (!std.mem.startsWith(u8, ch_name, "user:")) return false;
    return std.mem.eql(u8, ch_name[5..], uid);
}
fn notifyEndpoint(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const ch = req.query("ch") orelse "orders";
    g_hub.notify(ch, if (req.body.len > 0) req.body else "{}") catch |e| return lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
    g_bc.publish("chat", req.query("ev") orelse "message", if (req.body.len > 0) req.body else "{}") catch |e| return lyn.Response.jsonValue(req.allocator, 400, .{ .@"error" = @errorName(e) });
    return lyn.Response.jsonValue(req.allocator, 200, .{ .ok = true, .version = g_hub.versionOf(ch) });
}

fn notFound(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    var pg = lyn.Page.init(req.allocator);
    defer pg.deinit();
    pg.spa = false;
    pg.hot = false;
    pg.markNotFound();
    pg.setTitle("Not here");
    const html = try pg.renderDocument(req.allocator, "<main><h1>Custom 404</h1></main>");
    return lyn.Response.htmlOwned(req.allocator, 404, html);
}

// ---------------------------------------------------------------- RPCs
fn rpcCsv(_: ?*anyopaque, a: A, _: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    const Args = struct { src: []const u8 };
    const x = lyn.rpc.decodeArgs(Args, args) catch return .{ .err = .{ .status = 422, .message = "Invalid arguments" } };
    const rows = parsers.parseCsv(a, x.src) catch |e| return .{ .err = .{ .status = 422, .message = @errorName(e) } };
    return .{ .ok_json = try std.json.Stringify.valueAlloc(a, rows, .{}) };
}

fn rpcExpr(_: ?*anyopaque, a: A, _: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    const Args = struct { src: []const u8 };
    const x = lyn.rpc.decodeArgs(Args, args) catch return .{ .err = .{ .status = 422, .message = "Invalid arguments" } };
    const v = parsers.Expr.eval(x.src) catch |e| return .{ .err = .{ .status = 422, .message = @errorName(e) } };
    return .{ .ok_json = try std.json.Stringify.valueAlloc(a, v, .{}) };
}

fn rpcJson(_: ?*anyopaque, a: A, _: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    if (args != .array or args.array.items.len != 1) return .{ .err = .{ .status = 422, .message = "one arg" } };
    const st = parsers.jsonStats(args.array.items[0]);
    return .{ .ok_json = try std.json.Stringify.valueAlloc(a, .{ .stats = st, .echo = args.array.items[0] }, .{}) };
}

fn rpcTyped(_: ?*anyopaque, a: A, _: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    const Args = struct { n: i64, small: ?u8, f: f64, s: []const u8, b: bool };
    const x = lyn.rpc.decodeArgs(Args, args) catch |e| return .{ .err = .{ .status = 422, .message = @errorName(e) } };
    return .{ .ok_json = try std.json.Stringify.valueAlloc(a, .{ .n = x.n, .small = x.small, .f = x.f, .s_len = x.s.len, .b = x.b }, .{}) };
}

var chain_counter: std.atomic.Value(u64) = .init(0);
fn rpcBump(_: ?*anyopaque, a: A, _: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    const Args = struct { by: i64 };
    const x = lyn.rpc.decodeArgs(Args, args) catch return .{ .err = .{ .status = 422, .message = "Invalid arguments" } };
    const v = chain_counter.fetchAdd(@intCast(@max(0, x.by)), .seq_cst) + @as(u64, @intCast(@max(0, x.by)));
    return .{ .ok_json = try std.fmt.allocPrint(a, "{d}", .{v}) };
}

/// Odd values crossing the RPC boundary (docs/limits.md section 7).
fn rpcValues(_: ?*anyopaque, a: A, _: *lyn.Request, _: std.json.Value) anyerror!lyn.rpc.RpcResult {
    var m: std.json.ObjectMap = .empty;
    try m.put(a, "10", .{ .integer = 1 });
    try m.put(a, "b", .{ .integer = 2 });
    try m.put(a, "2", .{ .integer = 3 });
    try m.put(a, "a", .{ .integer = 4 });
    const S = struct { badutf8: []const u8, big: i64, big_u: u64, f: f64, whole: f64, neg0: f64, empty: []const u8, nul: ?i64, list: []const i64, emoji: []const u8, rtl: []const u8, comb: []const u8, map: std.json.Value };
    const v = S{ .badutf8 = "h\xc3", .big = 9007199254740993, .big_u = std.math.maxInt(u64), .f = 0.1 + 0.2, .whole = 2.0, .neg0 = -0.0, .empty = "", .nul = null, .list = &.{}, .emoji = "👨‍👩‍👧‍👦", .rtl = "שלום عربى", .comb = "e\u{301}", .map = .{ .object = m } };
    return .{ .ok_json = try std.json.Stringify.valueAlloc(a, v, .{}) };
}

/// Server-side parity reference for browser helpers.
fn rpcParity(_: ?*anyopaque, a: A, _: *lyn.Request, _: std.json.Value) anyerror!lyn.rpc.RpcResult {
    var out: std.ArrayList(u8) = .empty;
    const w = struct {
        fn kv(list: *std.ArrayList(u8), al: A, k: []const u8, v: []const u8) void {
            if (list.items.len > 0) list.appendSlice(al, "\n") catch {};
            list.appendSlice(al, k) catch {};
            list.appendSlice(al, "=") catch {};
            list.appendSlice(al, v) catch {};
        }
    }.kv;
    const f = std.fmt.allocPrint;
    w(&out, a, "fmt_d_2675", try f(a, "{d:.2}", .{@as(f64, 2.675)}));
    w(&out, a, "fmt_d_0.1+0.2", try f(a, "{d}", .{@as(f64, 0.1 + 0.2)}));
    w(&out, a, "fmt_d_1e-7", try f(a, "{d}", .{@as(f64, 1e-7)}));
    w(&out, a, "fmt_d_1e21", try f(a, "{d}", .{@as(f64, 1e21)}));
    w(&out, a, "fmt_x_-255", try f(a, "{x}", .{@as(i64, -255)}));
    w(&out, a, "fmt_d_0>4_7", try f(a, "{d:0>4}", .{@as(u64, 7)}));
    w(&out, a, "fmt_s_<10", try f(a, "[{s:<10}]", .{"héllo"}));
    w(&out, a, "fmt_s_^9", try f(a, "[{s:^9}]", .{"ab"}));
    w(&out, a, "fmt_d_neg0", try f(a, "{d}", .{@as(f64, -0.0)}));
    w(&out, a, "fmt_d_.0_2.5", try f(a, "{d:.0}", .{@as(f64, 2.5)}));
    w(&out, a, "fmt_d_.1_0.05", try f(a, "{d:.1}", .{@as(f64, 0.05)}));
    w(&out, a, "fmt_d_.3_1.0005", try f(a, "{d:.3}", .{@as(f64, 1.0005)}));
    w(&out, a, "fmt_d_big", try f(a, "{d}", .{@as(f64, 9007199254740993.0)}));
    w(&out, a, "fmt_d_1.5e300", try f(a, "{d}", .{@as(f64, 1.5e300)}));
    w(&out, a, "fmt_b_10", try f(a, "{b}", .{@as(u64, 10)}));
    w(&out, a, "fmt_o_64", try f(a, "{o}", .{@as(u64, 64)}));
    w(&out, a, "fmt_X_255", try f(a, "{X}", .{@as(u64, 255)}));
    w(&out, a, "round_-2.5", try f(a, "{d}", .{@round(@as(f64, -2.5))}));
    w(&out, a, "round_0.5", try f(a, "{d}", .{@round(@as(f64, 0.5))}));
    w(&out, a, "parseInt_12abc", try f(a, "{d}", .{std.fmt.parseInt(i64, "12abc", 10) catch 0}));
    w(&out, a, "parseInt_1_000", try f(a, "{d}", .{std.fmt.parseInt(i64, "1_000", 10) catch 0}));
    w(&out, a, "parseInt_ +7 ", try f(a, "{d}", .{std.fmt.parseInt(i64, std.mem.trim(u8, " +7 ", " "), 10) catch 0}));
    w(&out, a, "parseInt_-0x1F_16", try f(a, "{d}", .{std.fmt.parseInt(i64, "-1F", 16) catch 0}));
    w(&out, a, "parseInt_overflow", try f(a, "{d}", .{std.fmt.parseInt(i64, "9223372036854775808", 10) catch 0}));
    w(&out, a, "parseFloat_1e3", try f(a, "{d}", .{std.fmt.parseFloat(f64, "1e3") catch 0}));
    w(&out, a, "parseFloat_.5", try f(a, "{d}", .{std.fmt.parseFloat(f64, ".5") catch 0}));
    w(&out, a, "parseFloat_inf", try f(a, "{d}", .{std.fmt.parseFloat(f64, "inf") catch 0}));
    w(&out, a, "parseFloat_0x10", try f(a, "{d}", .{std.fmt.parseFloat(f64, "0x10") catch 0}));
    w(&out, a, "len_emoji", try f(a, "{d}", .{"👨‍👩‍👧‍👦".len}));
    w(&out, a, "len_comb", try f(a, "{d}", .{"e\u{301}".len}));
    w(&out, a, "upper_straße", try std.ascii.allocUpperString(a, "straße é"));
    w(&out, a, "trim_nbsp", std.mem.trim(u8, "\u{a0} x \u{a0}", &std.ascii.whitespace));
    w(&out, a, "trim_tabs", std.mem.trim(u8, "\t\x0b x \r\n\x0c", &std.ascii.whitespace));
    w(&out, a, "indexOf_é_x", try f(a, "{?d}", .{std.mem.indexOf(u8, "héllo x", "x")}));
    // slice_0_2 tested separately (invalid UTF-8)
    w(&out, a, "pad_left_é", try f(a, "[{s:>6}]", .{"é"}));
    return .{ .ok_json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .string = out.items }, .{}) };
}

fn rpcSlow(_: ?*anyopaque, a: A, _: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    const Args = struct { s: []const u8 };
    const x = lyn.rpc.decodeArgs(Args, args) catch return .{ .err = .{ .status = 422, .message = "Invalid arguments" } };
    var ctrl: usize = 0;
    var nul: usize = 0;
    for (x.s) |c| {
        if (c < 0x20) ctrl += 1;
        if (c == 0) nul += 1;
    }
    return .{ .ok_json = try std.json.Stringify.valueAlloc(a, .{ .len = x.s.len, .ctrl = ctrl, .nul = nul, .head = x.s[0..@min(16, x.s.len)] }, .{}) };
}

// ---------------------------------------------------------------- main
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    g_io = io;
    sess_gpa = std.heap.page_allocator;
    initRows();

    var app = lyn.App.init(gpa);
    defer app.deinit();
    app.io = io;
    app.debug = true;

    const secret = try lyn.auth.randomSecretHex(io);
    auth_mgr = try lyn.auth.AuthManager.init(gpa, &secret);
    defer auth_mgr.deinit();

    try app.routes.addPage("/deep", "Deep", deepPage, null);
    try app.routes.addPage("/tree", "Tree", treePage, null);
    try app.routes.addPage("/cond", "Cond", condPage, null);
    try app.routes.addPage("/table", "Table", tablePage, null);
    try app.routes.addPage("/values", "Values", valuesPage, null);
    try app.routes.addPage("/xss", "Xss", xssPage, null);
    try app.routes.addPage("/perm", "Perm", permPage, null);
    try app.routes.addPage("/wizard/{step}", "Wizard", wizardPage, null);
    try app.routes.addEndpoint("POST", "/api/wizard", "wizardPost", wizardPost, null);
    try app.routes.addEndpoint("POST", "/api/csv", "csvEndpoint", csvEndpoint, null);
    try app.routes.addEndpoint("GET", "/api/expr", "exprEndpoint", exprEndpoint, null);
    try app.routes.addEndpoint("POST", "/api/expr", "exprEndpoint", exprEndpoint, null);
    try app.routes.addEndpoint("POST", "/api/json", "jsonEndpoint", jsonEndpoint, null);
    try app.routes.addEndpoint("POST", "/api/echo", "echoEndpoint", echoEndpoint, null);
    try app.routes.addEndpoint("GET", "/api/query", "queryEndpoint", queryEndpoint, null);
    try app.routes.addEndpoint("POST", "/api/validate", "validateEndpoint", validateEndpoint, null);
    try app.routes.addEndpoint("POST", "/api/upload", "uploadEndpoint", uploadEndpoint, null);
    try app.routes.addEndpoint("GET", "/api/boom", "boomEndpoint", boomEndpoint, null);
    try app.routes.addEndpoint("GET", "/api/redir", "redirEndpoint", redirEndpoint, null);
    try app.routes.addEndpoint("GET", "/api/cookie", "cookieEndpoint", cookieEndpoint, null);
    try app.routes.addEndpoint("GET", "/login", "loginEndpoint", loginEndpoint, null);
    try app.routes.add(.{ .method = "GET", .pattern = "/secret", .kind = .page, .name = "secretPage", .handler = secretPage, .ctx = null, .auth_required = true });
    try app.routes.add(.{ .method = "POST", .pattern = "/api/limited", .kind = .endpoint, .name = "limited", .handler = queryEndpoint, .ctx = null, .rate_limit_max = 5, .rate_limit_decay = 60 });

    try app.rpc.register(.{ .name = "parseCsv", .handler = rpcCsv, .ctx = null });
    try app.rpc.register(.{ .name = "evalExpr", .handler = rpcExpr, .ctx = null });
    try app.rpc.register(.{ .name = "jsonStats", .handler = rpcJson, .ctx = null });
    try app.rpc.register(.{ .name = "typed", .handler = rpcTyped, .ctx = null });
    try app.rpc.register(.{ .name = "bump", .handler = rpcBump, .ctx = null });
    try app.rpc.register(.{ .name = "values", .handler = rpcValues, .ctx = null });
    try app.rpc.register(.{ .name = "parity", .handler = rpcParity, .ctx = null });
    try app.rpc.register(.{ .name = "inspect", .handler = rpcSlow, .ctx = null });

    // Realtime (docs/live.md)
    var hub = lyn.live.LiveHub.init(gpa);
    defer hub.deinit();
    try hub.channel("orders", null, null);
    try hub.channel("job:*", null, null);
    try hub.channel("user:*", guardOwnUserChannel, null);
    app.mountLive(lyn.live.LiveHub.handleHttp, &hub);
    g_hub = &hub;
    var bc = lyn.events.BroadcastHub.init(gpa);
    defer bc.deinit();
    try bc.channel("chat", null, null);
    app.mountBroadcast(lyn.events.BroadcastHub.handleSse, &bc);
    g_bc = &bc;
    try app.routes.addEndpoint("POST", "/api/notify", "notifyEndpoint", notifyEndpoint, null);

    app.routes.setNotFound(notFound, null);
    try app.use("Session", sessionMw, null);

    const port: u16 = 9261;
    std.log.info("challenge listening on 127.0.0.1:{d}", .{port});
    var srv = lyn.HttpServer.init(gpa, io, &app, .{ .host = "127.0.0.1", .port = port, .max_connections = 512 });
    try srv.listenAndServe();
}
