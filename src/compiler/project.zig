//! Cross-file Lyn-Zig Project Scanner, `lyn.json` Config Loader, Symbol Table,
//! Cache Code Generator (`.lyn-cache/gen/`), and Diagnostic Formatter (`text|github|json`).
const std = @import("std");
const jsx = @import("jsx_parser.zig");
const compiler = @import("compiler.zig");
const directives = @import("directives.zig");
const router = @import("../http/router.zig");

pub const ProjectConfig = struct {
    sources_dir: []u8,
    cache_dir: []u8,
    pages_dir: []u8,
    public_dir: []u8,
    navigation: []u8, // "spa" or "ssr"
    bootstrap: ?[]u8 = null,

    pub fn deinit(self: *ProjectConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.sources_dir);
        allocator.free(self.cache_dir);
        allocator.free(self.pages_dir);
        allocator.free(self.public_dir);
        allocator.free(self.navigation);
        if (self.bootstrap) |b| allocator.free(b);
    }

    pub fn loadOrDefault(allocator: std.mem.Allocator, io: std.Io, project_root: []const u8) !ProjectConfig {
        var cfg = ProjectConfig{
            .sources_dir = try allocator.dupe(u8, "ui"),
            .cache_dir = try allocator.dupe(u8, ".lyn-cache"),
            .pages_dir = try allocator.dupe(u8, "ui/pages"),
            .public_dir = try allocator.dupe(u8, "public"),
            .navigation = try allocator.dupe(u8, "spa"),
            .bootstrap = null,
        };
        errdefer cfg.deinit(allocator);

        const cfg_path = try std.fs.path.join(allocator, &.{ project_root, "lyn.json" });
        defer allocator.free(cfg_path);

        const bytes = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(1024 * 1024)) catch return cfg;
        defer allocator.free(bytes);

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return cfg;
        defer parsed.deinit();

        if (parsed.value != .object) return cfg;
        const obj = parsed.value.object;
        if (obj.get("cache")) |v| if (v == .string) {
            allocator.free(cfg.cache_dir);
            cfg.cache_dir = try allocator.dupe(u8, v.string);
        };
        if (obj.get("pages")) |v| if (v == .string) {
            allocator.free(cfg.pages_dir);
            cfg.pages_dir = try allocator.dupe(u8, v.string);
        };
        if (obj.get("public")) |v| if (v == .string) {
            allocator.free(cfg.public_dir);
            cfg.public_dir = try allocator.dupe(u8, v.string);
        };
        if (obj.get("navigation")) |v| if (v == .string) {
            allocator.free(cfg.navigation);
            cfg.navigation = try allocator.dupe(u8, v.string);
        };
        if (obj.get("bootstrap")) |v| if (v == .string) {
            cfg.bootstrap = try allocator.dupe(u8, v.string);
        };
        if (obj.get("sources")) |sv| {
            if (sv == .string) {
                allocator.free(cfg.sources_dir);
                cfg.sources_dir = try allocator.dupe(u8, sv.string);
            } else if (sv == .object) {
                var it = sv.object.iterator();
                if (it.next()) |first| {
                    allocator.free(cfg.sources_dir);
                    cfg.sources_dir = try allocator.dupe(u8, first.key_ptr.*);
                }
            }
        }
        return cfg;
    }
};

test "lyn.json sources: a string is the folder, in an object the key is (DC-29)" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_][2][]const u8{
        .{ "{\"sources\": \"app\"}", "app" },
        .{ "{\"sources\": {\"ui\": \"app\"}}", "ui" },
        .{ "{\"sources\": {\"web\": \"does-not-exist\"}}", "web" },
        .{ "{}", "ui" },
    }) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "lyn.json", .data = c[0] });
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        var cfg = try ProjectConfig.loadOrDefault(a, io, root);
        defer cfg.deinit(a);
        try std.testing.expectEqualStrings(c[1], cfg.sources_dir);
    }
}

pub const DiscoveredRoute = struct {
    method: []u8,
    path: []u8,
    kind: []const u8, // "page" | "endpoint"
    symbol: []u8,
    source_file: []u8,
    auth_ability: ?[]u8 = null,
    service: ?[]u8 = null,
};

pub const ProjectScan = struct {
    allocator: std.mem.Allocator,
    root: []u8,
    config: ProjectConfig,
    files: std.ArrayList(compiler.CompiledFile) = .empty,
    sources_owned: std.ArrayList([]u8) = .empty,
    paths_owned: std.ArrayList([]u8) = .empty,
    routes: std.ArrayList(DiscoveredRoute) = .empty,
    diagnostics: std.ArrayList(jsx.Diagnostic) = .empty,

    pub fn deinit(self: *ProjectScan) void {
        for (self.files.items) |*f| f.deinit();
        self.files.deinit(self.allocator);
        for (self.sources_owned.items) |s| self.allocator.free(s);
        self.sources_owned.deinit(self.allocator);
        for (self.paths_owned.items) |p| self.allocator.free(p);
        self.paths_owned.deinit(self.allocator);
        for (self.routes.items) |r| {
            self.allocator.free(r.method);
            self.allocator.free(r.path);
            self.allocator.free(r.symbol);
            self.allocator.free(r.source_file);
            if (r.auth_ability) |a| self.allocator.free(a);
            if (r.service) |s| self.allocator.free(s);
        }
        self.routes.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        self.config.deinit(self.allocator);
        self.allocator.free(self.root);
    }

    pub fn hasErrors(self: *const ProjectScan) bool {
        for (self.diagnostics.items) |d| {
            if (d.severity == .err) return true;
        }
        return false;
    }

    /// Some `//lyn:` directive would not do what it says.
    pub fn hasDirectiveErrors(self: *const ProjectScan) bool {
        for (self.diagnostics.items) |d| {
            if (d.severity == .err and std.mem.eql(u8, d.code, compiler.directive_code)) return true;
        }
        return false;
    }

    pub fn scan(allocator: std.mem.Allocator, io: std.Io, project_root: []const u8) !ProjectScan {
        const cfg = try ProjectConfig.loadOrDefault(allocator, io, project_root);
        var result = ProjectScan{
            .allocator = allocator,
            .root = try allocator.dupe(u8, project_root),
            .config = cfg,
        };
        errdefer result.deinit();

        const src_root = try std.fs.path.join(allocator, &.{ project_root, result.config.sources_dir });
        defer allocator.free(src_root);

        var dir_handle = std.Io.Dir.cwd().openDir(io, src_root, .{ .iterate = true }) catch return result;
        defer dir_handle.close(io);

        var walker = try dir_handle.walk(allocator);
        defer walker.deinit();

        var route_seen: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer {
            var rit = route_seen.keyIterator();
            while (rit.next()) |k| allocator.free(k.*);
            route_seen.deinit(allocator);
        }

        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".lynz")) continue;

            const full_path = try std.fs.path.join(allocator, &.{ src_root, entry.path });
            try result.paths_owned.append(allocator, full_path);

            const content = try std.Io.Dir.cwd().readFileAlloc(io, full_path, allocator, .limited(8 * 1024 * 1024));
            try result.sources_owned.append(allocator, content);

            const compiled = try compiler.compileSource(allocator, content, full_path);
            try result.files.append(allocator, compiled);
            const compiled_ref = &result.files.items[result.files.items.len - 1];

            for (compiled_ref.diagnostics.items) |d| {
                try result.diagnostics.append(allocator, d);
            }

            // Discover routes from file-based pages/ and explicit //lyn:route directives
            const is_in_pages = std.mem.startsWith(u8, entry.path, "pages/") or std.mem.startsWith(u8, entry.path, "Pages/");
            for (compiled_ref.functions.items) |f| {
                if (f.directives.route) |rd| {
                    const kind = if (f.is_component) "page" else "endpoint";
                    try result.routes.append(allocator, .{
                        .method = try allocator.dupe(u8, rd.method),
                        .path = try allocator.dupe(u8, rd.path),
                        .kind = kind,
                        .symbol = try allocator.dupe(u8, f.name),
                        .source_file = try allocator.dupe(u8, full_path),
                        .auth_ability = if (f.directives.auth) |a| (if (a.ability) |ab| try allocator.dupe(u8, ab) else null) else null,
                        .service = if (f.directives.service) |s| try allocator.dupe(u8, s) else null,
                    });
                    const rk = try std.fmt.allocPrint(allocator, "{s} {s}", .{ rd.method, rd.path });
                    if (route_seen.contains(rk)) {
                        allocator.free(rk);
                        try result.diagnostics.append(allocator, .{
                            .file = full_path,
                            .line = f.line,
                            .col = 1,
                            .severity = .err,
                            .code = "LYNZ010",
                            .message = "Duplicate route definition detected",
                        });
                    } else {
                        try route_seen.put(allocator, rk, full_path);
                    }
                } else if (is_in_pages and f.is_component and
                    !std.ascii.eqlIgnoreCase(f.name, "Layout") and
                    !std.ascii.eqlIgnoreCase(f.name, "NotFound"))
                {
                    const rel_page = entry.path[6..]; // strip "pages/"
                    const inferred = try router.RouteTable.filePathToRoute(allocator, rel_page);
                    // Only the first component of a page file is the page
                    if (guarded(&f.directives)) for (result.routes.items) |r| {
                        if (!std.mem.eql(u8, r.path, inferred) or !std.mem.eql(u8, r.method, "GET")) continue;
                        try result.diagnostics.append(allocator, .{
                            .file = full_path,
                            .line = f.line,
                            .col = 1,
                            .severity = .err,
                            .code = compiler.directive_code,
                            .message = "this component is not the page (another one has its path already), so its //lyn: guards would not run: put them on the page",
                        });
                        break;
                    };
                    try result.routes.append(allocator, .{
                        .method = try allocator.dupe(u8, "GET"),
                        .path = inferred,
                        .kind = "page",
                        .symbol = try allocator.dupe(u8, f.name),
                        .source_file = try allocator.dupe(u8, full_path),
                        .auth_ability = if (f.directives.auth) |a| (if (a.ability) |ab| try allocator.dupe(u8, ab) else null) else null,
                    });
                } else if (f.is_component and guarded(&f.directives)) {
                    try result.diagnostics.append(allocator, .{
                        .file = full_path,
                        .line = f.line,
                        .col = 1,
                        .severity = .err,
                        .code = compiler.directive_code,
                        .message = "//lyn:auth, //lyn:permission, //lyn:ratelimit and //lyn:middleware do not run for a component without a route: put them on the page, or permission=\"key\" on the element (enforce=false only lists a key)",
                    });
                }
            }
        }

        // A guard runs for calls from outside. The compiler can't see functions registered by hand, so this is a warning.
        for (result.files.items) |file| for (file.functions.items) |f| {
            if (f.is_component or f.directives.route != null or f.directives.admin != null or !guarded(&f.directives)) continue;
            if (result.calledFromBrowser(f.name)) continue;
            try result.diagnostics.append(allocator, .{
                .file = file.source_path,
                .line = f.line,
                .col = 1,
                .severity = .warning,
                .code = compiler.directive_code,
                .message = "no page calls this function from the browser and it has no route: its //lyn: guards do not run when your own code calls it, only for calls that come in through app.rpc",
            });
        };

        return result;
    }

    fn calledFromBrowser(self: *const ProjectScan, name: []const u8) bool {
        for (self.files.items) |file| {
            for (file.server_rpcs.items) |r| if (std.mem.eql(u8, r, name)) return true;
            // `lyn.live(orders())` and `lyn.call(save)` fetch it from the browser too
            for (file.functions.items) |f| for (f.states.items) |st| {
                if ((st.kind == .live or st.kind == .call) and std.mem.indexOf(u8, st.init_expr, name) != null) return true;
            };
        }
        return false;
    }

    /// Emits compiled Zig + JS outputs into `<project>/<cache>/gen/`.
    pub fn emitCache(self: *const ProjectScan, io: std.Io) !usize {
        const gen_dir = try std.fs.path.join(self.allocator, &.{ self.root, self.config.cache_dir, "gen" });
        defer self.allocator.free(gen_dir);
        try std.Io.Dir.cwd().createDirPath(io, gen_dir);

        var written: usize = 0;
        for (self.files.items, 0..) |f, idx| {
            const base = std.fs.path.basename(f.source_path);
            const stem = if (std.mem.endsWith(u8, base, ".lynz")) base[0 .. base.len - 5] else base;
            const out_zig = try std.fmt.allocPrint(self.allocator, "{s}/{d}_{s}.zig", .{ gen_dir, idx, stem });
            defer self.allocator.free(out_zig);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_zig, .data = f.zig_code });
            written += 1;

            if (f.js_code.len > 0) {
                const out_js = try std.fmt.allocPrint(self.allocator, "{s}/{d}_{s}.js", .{ gen_dir, idx, stem });
                defer self.allocator.free(out_js);
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_js, .data = f.js_code });
            }
        }
        return written;
    }
};

fn guarded(d: *const @import("directives.zig").FunctionDirectives) bool {
    return d.auth != null or d.rate_limit != null or d.middlewares.items.len > 0 or d.requiredPermission() != null;
}

pub const DiagFormat = enum { text, github, json };

pub fn formatDiagnostics(
    allocator: std.mem.Allocator,
    diags: []const jsx.Diagnostic,
    format: DiagFormat,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    switch (format) {
        .text => {
            if (diags.len == 0) {
                try out.appendSlice(allocator, "OK: 0 diagnostics found.\n");
            } else {
                for (diags) |d| {
                    const sev = switch (d.severity) {
                        .err => "error",
                        .warning => "warning",
                        .info => "info",
                    };
                    const line = try std.fmt.allocPrint(allocator, "{s}:{d}:{d}: {s}[{s}]: {s}\n", .{
                        d.file, d.line, d.col, sev, d.code, d.message,
                    });
                    defer allocator.free(line);
                    try out.appendSlice(allocator, line);
                    if (d.hint) |h| {
                        const hline = try std.fmt.allocPrint(allocator, "  hint: {s}\n", .{h});
                        defer allocator.free(hline);
                        try out.appendSlice(allocator, hline);
                    }
                }
            }
        },
        .github => {
            for (diags) |d| {
                const sev = if (d.severity == .err) "error" else "warning";
                const file = try escapeAnnotation(allocator, d.file, true);
                defer allocator.free(file);
                const message = try escapeAnnotation(allocator, d.message, false);
                defer allocator.free(message);
                const line = try std.fmt.allocPrint(allocator, "::{s} file={s},line={d},col={d}::[{s}] {s}\n", .{
                    sev, file, d.line, d.col, d.code, message,
                });
                defer allocator.free(line);
                try out.appendSlice(allocator, line);
            }
        },
        .json => {
            var w: std.Io.Writer.Allocating = .init(allocator);
            errdefer w.deinit();
            var jw: std.json.Stringify = .{ .writer = &w.writer };
            try jw.beginArray();
            for (diags) |d| {
                try jw.beginObject();
                try jw.objectField("file");
                try jw.write(d.file);
                try jw.objectField("line");
                try jw.write(d.line);
                try jw.objectField("col");
                try jw.write(d.col);
                try jw.objectField("severity");
                try jw.write(@tagName(d.severity));
                try jw.objectField("code");
                try jw.write(d.code);
                try jw.objectField("message");
                try jw.write(d.message);
                try jw.endObject();
            }
            try jw.endArray();
            const json_bytes = try w.toOwnedSlice();
            defer allocator.free(json_bytes);
            try out.appendSlice(allocator, json_bytes);
            try out.append(allocator, '\n');
        },
    }
    return out.toOwnedSlice(allocator);
}

/// A file name from a pull request must not end the annotation and start another workflow command (H-52).
fn escapeAnnotation(allocator: std.mem.Allocator, s: []const u8, property: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        if (c == '%' or c == '\r' or c == '\n' or (property and (c == ':' or c == ','))) {
            try out.print(allocator, "%{X:0>2}", .{c});
        } else try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

test "GitHub annotations can't be forged by a file name (H-52)" {
    const diags = [_]jsx.Diagnostic{.{ .file = "ui/a\n::add-mask::x,b.lynz", .line = 1, .col = 1, .code = "LYNZ003", .message = "m" }};
    const gh = try formatDiagnostics(std.testing.allocator, &diags, .github);
    defer std.testing.allocator.free(gh);
    try std.testing.expectEqualStrings("::error file=ui/a%0A%3A%3Aadd-mask%3A%3Ax%2Cb.lynz,line=1,col=1::[LYNZ003] m\n", gh);
}

test "diagnostic formatting in text, github, and json" {
    const allocator = std.testing.allocator;
    const diags = [_]jsx.Diagnostic{
        .{ .file = "ui/Index.lynz", .line = 12, .col = 5, .code = "LYNZ003", .message = "state inside if" },
    };
    const gh = try formatDiagnostics(allocator, &diags, .github);
    defer allocator.free(gh);
    try std.testing.expect(std.mem.indexOf(u8, gh, "::error file=ui/Index.lynz,line=12,col=5::") != null);

    const js = try formatDiagnostics(allocator, &diags, .json);
    defer allocator.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"code\":\"LYNZ003\"") != null);
}

test "a guard on something that never runs it is an error (H-13)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const guards = [_][]const u8{ "//lyn:auth admin", "//lyn:permission a.view", "//lyn:ratelimit 5 60", "//lyn:middleware Audit" };
    const Target = struct { file: []const u8, source: []const u8, runs: bool };
    for ([_]Target{
        .{ .file = "ui/pages/index.lynz", .source = "pub fn Index() lyn.Node { return (<main>x</main>); }\n", .runs = true },
        .{ .file = "ui/Any.lynz", .source = "//lyn:route GET /any\npub fn Any() lyn.Node { return (<main>x</main>); }\n", .runs = true },
        .{ .file = "ui/api.lynz", .source = "//lyn:route GET /api/x\npub fn x() ![]const u8 { return \"1\"; }\n", .runs = true },
        .{ .file = "ui/api.lynz", .source = "pub fn x() ![]const u8 { return \"1\"; }\n", .runs = true },
        .{ .file = "ui/pages/layout.lynz", .source = "pub fn Layout(slot: lyn.Node) lyn.Node { return (<main>{slot}</main>); }\n", .runs = false },
        .{ .file = "ui/pages/not_found.lynz", .source = "pub fn NotFound() lyn.Node { return (<main>x</main>); }\n", .runs = false },
        .{ .file = "ui/components/Card.lynz", .source = "pub fn Card() lyn.Node { return (<div>x</div>); }\n", .runs = false },
    }) |target| for (guards) |guard| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "ui/pages");
        try tmp.dir.createDirPath(io, "ui/components");
        const source = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ guard, target.source });
        defer allocator.free(source);
        try tmp.dir.writeFile(io, .{ .sub_path = target.file, .data = source });
        try expectDirectiveErrors(io, &tmp.sub_path, !target.runs);
    };

    // The second component of a page file is not the page
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ui/pages");
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/index.lynz", .data = "pub fn Index() lyn.Node { return (<Row />); }\n//lyn:auth admin\npub fn Row() lyn.Node { return (<p>x</p>); }\n" });
    try expectDirectiveErrors(io, &tmp.sub_path, true);
}

test "a guard on a function that only the app itself calls is reported (H-13)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ui/pages");
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/index.lynz", .data =
        \\//lyn:auth admin
        \\pub fn helper() i64 { return 1; }
        \\//lyn:auth
        \\pub fn save() !i64 { return 1; }
        \\//lyn:auth
        \\pub fn orders() ![]const u8 { return "[]"; }
        \\pub fn Index() lyn.Node {
        \\    var n = lyn.state(helper());
        \\    var list = lyn.live(orders());
        \\    return (<button onClick={() => n = save()}>{n}</button>);
        \\}
        \\
    });
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var scan = try ProjectScan.scan(allocator, io, root);
    defer scan.deinit();
    try std.testing.expectEqual(@as(usize, 1), scan.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 2), scan.diagnostics.items[0].line);
    try std.testing.expectEqual(jsx.DiagnosticSeverity.warning, scan.diagnostics.items[0].severity);
}

fn expectDirectiveErrors(io: std.Io, sub_path: []const u8, expected: bool) !void {
    const root = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{sub_path});
    defer std.testing.allocator.free(root);
    var scan = try ProjectScan.scan(std.testing.allocator, io, root);
    defer scan.deinit();
    try std.testing.expectEqual(expected, scan.hasDirectiveErrors());
}
