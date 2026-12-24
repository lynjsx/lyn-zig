//! The pages of Studio and the Admin Console, and what they show that differs between the ports of Lyn: the framework's
//! name, language and file extension, the sections there are, and texts and code samples in Zig. The pages themselves
//! (`src/dev/ui/`) are the same files in every port. lyn-php's `docs/studio-api.md` says what they ask; never edit them here.
//!
//! The texts are HTML written here, never a user's data: the pages put them in as they are.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("lyn_build_options");
const node = @import("../core/node.zig");
const rpc = @import("../http/rpc.zig");

const Allocator = std.mem.Allocator;

pub const studio_html = @embedFile("ui/studio.html");
/// The component graph view, which goes into Studio's page
pub const graph_js = @embedFile("ui/studio-graph.js");
pub const admin_html = @embedFile("ui/admin.html");
pub const login_html = @embedFile("ui/admin-login.html");
pub const forbidden_html = @embedFile("ui/admin-forbidden.html");
const admin_docs = @embedFile("admin-docs.json");

/// The sections of Studio (tab.section) that this port has. The page hides the others: an app has one database here
/// (`db.connections`), and there are no workflows or traces.
pub const studio_features = [_][]const u8{
    "overview.summary", "overview.env",       "overview.cache",     "routes.pages",      "routes.endpoints", "routes.rpc", "routes.services", "routes.playground",
    "graph",            "auth.impersonation", "auth.matrix",        "auth.global",       "auth.builtin",     "db.tables",  "db.sql",          "db.migrations",
    "db.queue",         "activity.live",      "activity.schedules", "activity.mail",     "ui.catalog",       "ui.remote",  "ui.crud",         "ui.export",
    "ui.install",       "profiler",           "diagnostics",        "diagnostics.files",
};

pub const admin_features = [_][]const u8{ "groups", "login", "devLogin", "rbac", "rbac.inspect", "docs", "csv.import", "csv.export" };

pub const Filling = struct { name: []const u8, value: []const u8 };

/// Fills the placeholders of a page in one pass, so that a value which holds another placeholder's name stays as it is.
pub fn fill(a: Allocator, page: []const u8, values: []const Filling) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var size = page.len;
    for (values) |v| size += v.value.len;
    try out.ensureTotalCapacity(a, size);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, page, i, "__")) |at| {
        try out.appendSlice(a, page[i..at]);
        for (values) |v| {
            if (!std.mem.startsWith(u8, page[at..], v.name)) continue;
            try out.appendSlice(a, v.value);
            i = at + v.name.len;
            break;
        } else {
            try out.append(a, '_');
            i = at + 1;
        }
    }
    try out.appendSlice(a, page[i..]);
    return out.toOwnedSlice(a);
}

/// JSON that can stand in a `<script>` or an attribute: nothing in it ends the element, or a string of the page.
pub fn scriptJson(a: Allocator, value: anytype) ![]u8 {
    const json = try rpc.encodeValue(a, value);
    defer a.free(json);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var inside = false;
    var i: usize = 0;
    while (i < json.len) : (i += 1) {
        const c = json[i];
        if (c == '\\' and i + 1 < json.len) {
            i += 1;
            if (json[i] == '"') try out.appendSlice(a, "\\u0022") else try out.appendSlice(a, &.{ '\\', json[i] });
        } else if (c == '"') {
            inside = !inside;
            try out.append(a, c);
        } else if (inside and std.mem.indexOfScalar(u8, "<>&'", c) != null) {
            try out.print(a, "\\u{X:0>4}", .{c});
        } else if (std.mem.startsWith(u8, json[i..], "\u{2028}") or std.mem.startsWith(u8, json[i..], "\u{2029}")) {
            try out.appendSlice(a, if (json[i + 2] == 0xA8) "\\u2028" else "\\u2029");
            i += 2;
        } else try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

fn escaped(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const whole = try rpc.wellFormedUtf8(a, text);
    try node.escapeHtml(a, &out, whole);
    return out.items;
}

pub fn studioPage(a: Allocator) ![]u8 {
    return fill(a, studio_html, &.{.{ .name = "__STUDIO_GRAPH_JS__", .value = graph_js }});
}

/// (These take an arena.)
pub fn adminPage(a: Allocator, prefix: []const u8, title: []const u8) ![]u8 {
    return fill(a, admin_html, &.{
        .{ .name = "__BASE_JSON__", .value = try scriptJson(a, prefix) },
        .{ .name = "__ADMIN_TITLE__", .value = try escaped(a, title) },
        .{ .name = "__ADMIN_PREFIX__", .value = try escaped(a, prefix) },
    });
}

pub const LoginInfo = struct {
    studioUrl: ?[]const u8,
    devAccounts: std.json.Value,
    openAtLocalhost: bool = false,
};

pub fn loginPage(a: Allocator, prefix: []const u8, title: []const u8, info: LoginInfo) ![]u8 {
    const json = if (info.openAtLocalhost)
        try scriptJson(a, .{ .studioUrl = info.studioUrl, .devAccounts = info.devAccounts, .openAtLocalhost = true })
    else
        try scriptJson(a, .{ .studioUrl = info.studioUrl, .devAccounts = info.devAccounts });
    return fill(a, login_html, &.{
        .{ .name = "__BASE_JSON__", .value = try scriptJson(a, prefix) },
        .{ .name = "__ADMIN_TITLE__", .value = try escaped(a, title) },
        .{ .name = "__ADMIN_PREFIX__", .value = try escaped(a, prefix) },
        .{ .name = "__LOGIN_JSON__", .value = json },
    });
}

pub fn forbiddenPage(a: Allocator, prefix: []const u8, title: []const u8, reason: []const u8) ![]u8 {
    return fill(a, forbidden_html, &.{
        .{ .name = "__BASE_JSON__", .value = try scriptJson(a, prefix) },
        .{ .name = "__ADMIN_TITLE__", .value = try escaped(a, title) },
        .{ .name = "__REASON__", .value = try escaped(a, reason) },
    });
}

pub const default_repo = "lynjsx/zig-components";

pub const Framework = struct {
    name: []const u8 = "Lyn Zig",
    id: []const u8 = "lyn-zig",
    lang: []const u8 = "zig",
    version: []const u8 = build_options.version,
    /// What the project names its files: `"extension"` of its lyn.json, with a dot.
    fileExt: []const u8 = ".lynz",
    runtime: []const u8 = "Zig",
    runtimeVersion: []const u8 = builtin.zig_version_string,
    componentsRepo: []const u8 = default_repo,
    keywords: []const []const u8 = &.{
        "fn",    "pub",    "const",     "var",         "struct",   "enum",  "union", "comptime", "inline", "defer", "errdefer", "orelse", "catch",
        "try",   "switch", "undefined", "anytype",     "anyerror", "usize", "void",  "bool",     "i64",    "u8",    "f64",      "lyn",    "lynz",
        "error", "test",   "null",      "unreachable",
    },
};

pub const StudioText = struct {
    envEmpty: []const u8 = "No .env variables loaded. Put them in <code>.env</code>, in the project's folder.",
    cacheEmpty: []const u8 = "Nothing is cached. Keep a slow result with <code>lyn.cache.remember(T, allocator, \"key\", 60, load, .{})</code>.",
    servicesEmpty: []const u8 = "No microservices. Put <code>//lyn:service billing</code> above server functions, and start with <code>lynz serve --split</code> or name them in <code>LYN_SPLIT_SERVICES</code>.",
    rpcPlaceholder: []const u8 = "Server function name (e.g. saveName)",
    middlewareEmpty: []const u8 = "No global middlewares registered via <code>s.app.use(\"audit\", audit, null)</code>.",
    accountsEmpty: []const u8 = "No accounts discovered. Call <code>s.useUsers(.{})</code> in app/boot.zig, make a table <code>users</code>, or list your own with <code>s.accounts(list)</code>.",
    dbNotConnected: []const u8 = "No database connected. Set <code>\"database\": \"database/app.sqlite\"</code> in lyn.json or <code>DB_PATH</code> in .env, or call <code>s.useDb(conn)</code> in app/boot.zig.",
    queueEmpty: []const u8 = "No active or delayed jobs in queue. Dispatch jobs with <code>lyn.queue.dispatch(allocator, \"send_email\", .{ .to = email }, .{})</code>.",
    queueProgressEmpty: []const u8 = "No tracked progress yet. Call <code>job.progress(40, \"Half way\", null)</code> inside a job handler.",
    liveEmpty: []const u8 = "No channels. Pages may follow one after <code>try s.live.channel(\"orders\", null, null);</code> in app/boot.zig, or with <code>lyn.live(\"orders\", load())</code> in a component.",
    liveEventsEmpty: []const u8 = "No events yet. The app sends one with <code>try lyn.live.notify(\"orders\", \"{\\\"id\\\":1}\");</code>. The newest of each channel is kept.",
    schedulesEmpty: []const u8 = "No scheduled tasks. Add one with <code>_ = try s.scheduler.call(\"clean-up\", \"0 3 * * *\", cleanUp, null);</code> in app/boot.zig.",
    schedulesNote: []const u8 = "Due tasks run while <code>lynz schedule:work</code> runs, when cron calls <code>lynz schedule:run</code> every minute, or in the server itself with <code>lynz serve --work</code>. Times are UTC. Run now runs a task in a process of its own: <code>noOverlap()</code> keeps it from running beside one of the scheduler's only in an app with a database, or when the server itself runs the tasks.",
    mailEmpty: []const u8 = "No mail yet. Mail sent with <code>try lyn.mail.send(.{ .to = \"ann@example.com\", .subject = \"Hello\", .text_body = \"Welcome\" });</code> shows here; queued mail does once <code>lynz queue:work</code> has sent it.",
    crudAuthLabel: []const u8 = "Protect with <code>//lyn:auth</code>",
    bundlePlaceholder: []const u8 = "{\"schema\":\"lyn-ui/v1\",\"name\":\"MyCard\",\"source\":\"const lyn = @import(\\\"lyn\\\"); ...\"}",
};

pub const AdminText = struct {
    emptyTitle: []const u8 = "Quickstart — Mark Endpoints &amp; Functions with //lyn:admin",
    emptyIntro: []const u8 = "No admin endpoints or functions were discovered yet. Put <code>//lyn:admin</code> above any <code>//lyn:route</code> endpoint or plain function of a <code>.lynz</code> file (or make endpoints under <code>/api/admin/*</code>):",
    emptyCode: []const u8 =
        \\// ui/admin/users.lynz
        \\const lyn = @import("lyn");
        \\
        \\const User = struct { id: i64, name: []const u8, email: []const u8 };
        \\
        \\//lyn:admin group=Users type=table title="All Users"
        \\//lyn:route GET /api/admin/users
        \\pub fn listAdminUsers(search: ?[]const u8) ![]const User { ... }
        \\
        \\//lyn:admin group=Users type=import title="Import Users CSV" columns=name,email,role
        \\//lyn:route POST /api/admin/users/import
        \\pub fn importAdminUsers(file: lyn.UploadedFile, dryRun: ?bool) !Imported { ... }
        \\
    ,
    discoveryAttribute: []const u8 = "//lyn:admin",
    discoveryRegistered: []const u8 = "s.admin.register(...)",
    // {name} raw; {nameJson}, {iconJson}, {descriptionJson} as JSON strings, which are Zig's too; {order}, {nextOrder}
    // numbers; {slug} the group's slug and {slugIdent} the slug with _ for what isn't a letter or digit
    groupSnippet: []const u8 =
        \\// app/boot.zig, in setup(): the tab "{name}"
        \\try s.admin.registerGroup(.{ .name = {nameJson}, .icon = {iconJson}, .order = {order}, .description = {descriptionJson} });
        \\
        \\// Add another function to this tab (in a .lynz file):
        \\//lyn:admin group={nameJson} type=table title="New Panel" order={nextOrder}
        \\//lyn:route GET /api/admin/{slug}/example
        \\pub fn example_{slugIdent}() []const []const u8 {
        \\    return &.{};
        \\}
        \\
    ,
    permissionAttr: []const u8 = "//lyn:permission",
    rbacDbWarn: []const u8 = "<strong>Database not connected:</strong> Roles and User Groups are kept until the app restarts. To keep them, name a database: <code>\"database\": \"database/app.sqlite\"</code> in <code>lyn.json</code>.",
    rbacNoPermissions: []const u8 = "No permission objects match. Put <code>//lyn:permission key</code> above a function, <code>&lt;div permission=\"key\"&gt;</code> in a component's markup or <code>isAllowed(\"key\")</code> in an event handler of a <code>.lynz</code> file, or define a custom permission object in the Permission Objects tab.",
};

pub const Middleware = struct { name: []const u8, usage: []const u8, description: []const u8 };

/// The "Built-in" list of Studio's Auth & Middleware tab.
pub const builtin_middlewares = [_]Middleware{
    .{ .name = "SecurityHeaders", .usage = "s.app.security_headers = .{ .hsts_max_age = 31536000 };", .description = "Every answer gets X-Content-Type-Options, X-Frame-Options, Referrer-Policy and Cross-Origin-Opener-Policy, and HSTS when you turn it on" },
    .{ .name = "Cors", .usage = "try s.app.use(\"Cors\", lyn.middleware.Cors.handle, &cors);", .description = "CORS headers for the origins you name, and the answers to preflight requests" },
    .{ .name = "//lyn:auth", .usage = "//lyn:auth  or  //lyn:auth admin redirect=/login", .description = "Needs a signed-in user, and optionally an ability: 401 and 403, or a redirect on pages" },
    .{ .name = "//lyn:permission", .usage = "//lyn:permission orders.refund label=\"Refund orders\"", .description = "Needs a permission that a role of the user has" },
    .{ .name = "//lyn:ratelimit", .usage = "//lyn:ratelimit 60 60", .description = "At most so many requests in so many seconds from one address, then 429 with Retry-After" },
    .{ .name = "//lyn:middleware", .usage = "//lyn:middleware AuditLog", .description = "Runs a middleware that the setup registered with s.app.defineMiddleware(\"AuditLog\", audit, null) around a page, endpoint or server function" },
};

/// `{ok, sections}`: the Admin Console's Docs tab, with the tokens that the page fills in.
pub fn adminDocs() []const u8 {
    return admin_docs;
}

const T = std.testing;

/// Of lyn-php's files, in the same order as `pages`: a copy that was edited here, or that is older, fails.
pub const hashes = [_][]const u8{
    "1af507295f019ce5d2013dccbcea52c4df0565350ab44c1b7bfd67b395355c7c",
    "7fa92d536a4584e9d39c6a51505d993c2cf44e47338fc7f1133c532c4e035125",
    "f9b534977f4673dbffa9e72bfd425f4fba7b3fb0e84acf7d586c30bf368269ec",
    "5220f7b6c6574481085bf999c6433bf12d7172de22af5c00d9eecd8f4c4ddc14",
    "0bed1b8ecdfe8ff33415ce8d042afc007ca486075eadeed1a5bd02b8ab32e16a",
};
const files = [_][]const u8{ studio_html, graph_js, admin_html, login_html, forbidden_html };

test "the shared pages are lyn-php's, byte for byte" {
    for (files, hashes, 0..) |file, want, i| {
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(file, &sum, .{});
        const got = std.fmt.bytesToHex(sum, .lower);
        errdefer std.debug.print("file {d} has the hash {s}\n", .{ i, got });
        try T.expectEqualStrings(want, &got);
        try T.expect(std.mem.indexOfScalar(u8, file, '\r') == null);
    }
}

test "a page is its file apart from the placeholders, filled in one pass" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("a __Y__ b 2 __Z__ _", try fill(a, "a __X__ b __Y__ __Z__ _", &.{ .{ .name = "__X__", .value = "__Y__" }, .{ .name = "__Y__", .value = "2" } }));
    try T.expectEqualStrings("___1", try fill(a, "___1", &.{}));

    const swap = struct {
        fn f(al: Allocator, text: []const u8, from: []const u8, to: []const u8) ![]u8 {
            return std.mem.replaceOwned(u8, al, text, from, to);
        }
    }.f;
    try T.expectEqualStrings(try swap(a, studio_html, "__STUDIO_GRAPH_JS__", graph_js), try studioPage(a));
    var want = try swap(a, admin_html, "__BASE_JSON__", "\"/x\"");
    want = try swap(a, want, "__ADMIN_TITLE__", "A &amp; B");
    want = try swap(a, want, "__ADMIN_PREFIX__", "/x");
    try T.expectEqualStrings(want, try adminPage(a, "/x", "A & B"));
    want = try swap(a, forbidden_html, "__BASE_JSON__", "\"/x\"");
    want = try swap(a, want, "__ADMIN_TITLE__", "T");
    want = try swap(a, want, "__REASON__", "&lt;why&gt;");
    try T.expectEqualStrings(want, try forbiddenPage(a, "/x", "T", "<why>"));

    const page = try loginPage(a, "/_lyn/admin", "A \"B\" \xff", .{ .studioUrl = "</script>'__ADMIN_TITLE__", .devAccounts = .{ .array = .init(a) } });
    try T.expect(std.mem.indexOf(u8, page, "{\"studioUrl\":\"\\u003C/script\\u003E\\u0027__ADMIN_TITLE__\",\"devAccounts\":[]}") != null);
    try T.expect(std.mem.indexOf(u8, page, "A &quot;B&quot; \u{fffd}") != null);
    for ([_][]const u8{ "__BASE_JSON__", "__ADMIN_PREFIX__", "__LOGIN_JSON__" }) |n| try T.expect(std.mem.indexOf(u8, page, n) == null);
    const open = try loginPage(a, "/a", "T", .{ .studioUrl = null, .devAccounts = .{ .array = .init(a) }, .openAtLocalhost = true });
    try T.expect(std.mem.indexOf(u8, open, "{\"studioUrl\":null,\"devAccounts\":[],\"openAtLocalhost\":true}") != null);
}

test "JSON for a script holds nothing that ends it, and stays the same JSON" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("\"a\\u0022b\\\\c\\u003C\\u003E\\u0026\\u0027\\n/\"", try scriptJson(a, @as([]const u8, "a\"b\\c<>&'\n/")));
    const all = "</script>\u{2028}\u{2029}\x00\t\x7fé🫖 9007199254740993";
    const json = try scriptJson(a, .{ .v = @as([]const u8, all) });
    for ([_][]const u8{ "<", "\u{2028}", "\u{2029}", "\x00" }) |bad| try T.expect(std.mem.indexOf(u8, json, bad) == null);
    const back = try std.json.parseFromSliceLeaky(struct { v: []const u8 }, a, json, .{});
    try T.expectEqualStrings(all, back.v);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, try scriptJson(a, .{ .v = @as([]const u8, "\xff\xfe") }), .{});
}

test "every text and every section of the docs is there" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Doc = struct { ok: bool, sections: []const struct { id: []const u8, label: []const u8, icon: []const u8, keywords: []const u8, html: []const u8 } };
    const docs = try std.json.parseFromSliceLeaky(Doc, a, adminDocs(), .{});
    try T.expect(docs.ok);
    const ids = [_][]const u8{ "quickstart", "discovery", "attributes", "groups", "types", "fields", "csv", "rbac", "security" };
    try T.expectEqual(ids.len, docs.sections.len);
    for (ids, docs.sections) |id, s| {
        try T.expectEqualStrings(id, s.id);
        for ([_][]const u8{ s.label, s.icon, s.keywords, s.html }) |t| try T.expect(t.len > 0);
        for ([_][]const u8{ "#[", ".lynrs", "app/boot.rs", "<?php", ".lyn " }) |other| {
            errdefer std.debug.print("{s} is in {s}\n", .{ other, id });
            try T.expect(std.mem.indexOf(u8, s.html, other) == null);
        }
    }
    inline for (.{ StudioText{}, AdminText{} }) |t| inline for (@typeInfo(@TypeOf(t)).@"struct".field_names) |f| try T.expect(@field(t, f).len > 0);
    try T.expectEqual(@as(usize, 28), studio_features.len);
    const f: Framework = .{};
    for (f.keywords) |k| for (k) |c| try T.expect(std.ascii.isAlphanumeric(c) or c == '_');
}
