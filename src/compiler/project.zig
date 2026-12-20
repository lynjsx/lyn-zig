//! Cross-file Lyn-Zig Project Scanner, `lyn.json` Config Loader, Symbol Table,
//! Cache Code Generator (`.lyn-cache/gen/`), and Diagnostic Formatter (`text|github|json`).
const std = @import("std");
const jsx = @import("jsx_parser.zig");
const compiler = @import("compiler.zig");
const directives = @import("directives.zig");
const router = @import("../http/router.zig");
const codegen = @import("codegen.zig");

/// A `.lynz` file as it is: its path in the sources folder ("pages/index.lynz") and its contents
pub const Embedded = struct { rel: []const u8, content: []const u8 };

fn isSpecial(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "Layout") or std.ascii.eqlIgnoreCase(name, "NotFound");
}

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
        const cfg_path = try std.fs.path.join(allocator, &.{ project_root, "lyn.json" });
        defer allocator.free(cfg_path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, allocator, .limited(1024 * 1024)) catch null;
        defer if (bytes) |b| allocator.free(b);
        return parse(allocator, bytes);
    }

    /// The settings of a lyn.json file's contents (null: no lyn.json): the defaults where it says nothing.
    pub fn parse(allocator: std.mem.Allocator, bytes: ?[]const u8) !ProjectConfig {
        var cfg = ProjectConfig{
            .sources_dir = try allocator.dupe(u8, "ui"),
            .cache_dir = try allocator.dupe(u8, ".lyn-cache"),
            .pages_dir = try allocator.dupe(u8, "ui/pages"),
            .public_dir = try allocator.dupe(u8, "public"),
            .navigation = try allocator.dupe(u8, "spa"),
            .bootstrap = null,
        };
        errdefer cfg.deinit(allocator);

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes orelse return cfg, .{}) catch return cfg;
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

pub const AppOptions = struct {
    /// The lyn-zig checkout the app builds against (the `.path` of its build.zig.zon dependency)
    lyn_root: []const u8,
    sqlite: bool = true,
    /// Where to write the app (default: `<project>/<cache>/app`)
    out_dir: ?[]const u8 = null,
};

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
    /// Each file's path in the sources folder ("pages/index.lynz")
    rels: std.ArrayList([]u8) = .empty,
    /// The generated Zig and JavaScript (`scan` only)
    gen: ?codegen.Result = null,
    gen_arena: ?*std.heap.ArenaAllocator = null,

    pub fn deinit(self: *ProjectScan) void {
        for (self.rels.items) |r| self.allocator.free(r);
        self.rels.deinit(self.allocator);
        if (self.gen_arena) |ar| {
            ar.deinit();
            self.allocator.destroy(ar);
        }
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
        const src_root = std.fs.path.join(allocator, &.{ project_root, cfg.sources_dir }) catch |err| {
            var c = cfg;
            c.deinit(allocator);
            return err;
        };
        defer allocator.free(src_root);

        var files: std.ArrayList(Embedded) = .empty;
        defer {
            for (files.items) |f| {
                allocator.free(f.rel);
                allocator.free(f.content);
            }
            files.deinit(allocator);
        }
        if (std.Io.Dir.cwd().openDir(io, src_root, .{ .iterate = true })) |dir_handle| {
            var dh = dir_handle;
            defer dh.close(io);
            var walker = try dh.walk(allocator);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.path, ".lynz")) continue;
                const full_path = try std.fs.path.join(allocator, &.{ src_root, entry.path });
                defer allocator.free(full_path);
                const content = try std.Io.Dir.cwd().readFileAlloc(io, full_path, allocator, .limited(8 * 1024 * 1024));
                errdefer allocator.free(content);
                const rel = try allocator.dupe(u8, entry.path);
                // '/' on every system: it is part of the route and of the generated imports
                std.mem.replaceScalar(u8, rel, '\\', '/');
                try files.append(allocator, .{ .rel = rel, .content = content });
            }
        } else |_| {}
        // The same order everywhere (the walk's order depends on the file system)
        std.mem.sort(Embedded, files.items, {}, struct {
            fn lt(_: void, x: Embedded, y: Embedded) bool {
                return std.mem.lessThan(u8, x.rel, y.rel);
            }
        }.lt);
        return scanFiles(allocator, project_root, cfg, files.items, true);
    }

    /// The scan of files given as they are (an app's own sources, embedded in it): `cfg` is the project's settings,
    /// owned by the result. The paths are the root, the sources folder and `rel` joined.
    pub fn fromSources(allocator: std.mem.Allocator, project_root: []const u8, cfg: ProjectConfig, files: []const Embedded) !ProjectScan {
        return scanFiles(allocator, project_root, cfg, files, false);
    }

    fn scanFiles(allocator: std.mem.Allocator, project_root: []const u8, cfg: ProjectConfig, files: []const Embedded, generate: bool) !ProjectScan {
        var result = ProjectScan{
            .allocator = allocator,
            .root = allocator.dupe(u8, project_root) catch |err| {
                var c = cfg;
                c.deinit(allocator);
                return err;
            },
            .config = cfg,
        };
        errdefer result.deinit();

        var route_seen: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer {
            var rit = route_seen.keyIterator();
            while (rit.next()) |k| allocator.free(k.*);
            route_seen.deinit(allocator);
        }

        for (files) |file| {
            const full_path = try std.fs.path.join(allocator, &.{ project_root, result.config.sources_dir, file.rel });
            try result.paths_owned.append(allocator, full_path);
            try result.rels.append(allocator, try allocator.dupe(u8, file.rel));
            const content = try allocator.dupe(u8, file.content);
            try result.sources_owned.append(allocator, content);

            const compiled = try compiler.compileSource(allocator, content, full_path);
            try result.files.append(allocator, compiled);
            const compiled_ref = &result.files.items[result.files.items.len - 1];

            for (compiled_ref.diagnostics.items) |d| {
                try result.diagnostics.append(allocator, d);
            }

            // Routes: //lyn:route, and the page of each file in pages/
            const is_in_pages = std.mem.startsWith(u8, file.rel, "pages/") or std.mem.startsWith(u8, file.rel, "Pages/");
            const is_special = is_in_pages and (std.mem.eql(u8, std.fs.path.basename(file.rel), "layout.lynz") or std.mem.eql(u8, file.rel[6..], "not_found.lynz"));
            // The page of a page file: the one component with //lyn:route marks the file's pages itself; else its
            // one pub component (DC-08: a helper component never takes the page's route)
            var routed = false;
            var candidates: usize = 0;
            for (compiled_ref.functions.items) |f| {
                if (f.directives.route != null) routed = true;
                if (f.is_component and f.is_pub and !isSpecial(f.name)) candidates += 1;
            }
            const infer = is_in_pages and !is_special and !routed and candidates == 1;
            if (is_in_pages and !is_special and !routed and candidates > 1) {
                const first = for (compiled_ref.functions.items) |f| {
                    if (f.is_component and f.is_pub) break f.line;
                } else 1;
                try result.diagnostics.append(allocator, .{
                    .file = full_path,
                    .line = first,
                    .col = 1,
                    .severity = .err,
                    .code = "LYNZ010",
                    .message = "this page file has several pub components and none has //lyn:route, so which one is the page is not clear: put //lyn:route GET /path on the page, or make the others not pub (or move them to ui/components/)",
                });
            }
            for (compiled_ref.functions.items) |f| {
                var method: []const u8 = undefined;
                var path_owned: []u8 = undefined;
                if (f.directives.route) |rd| {
                    method = rd.method;
                    path_owned = try allocator.dupe(u8, rd.path);
                } else if (infer and f.is_component and f.is_pub and !isSpecial(f.name)) {
                    method = "GET";
                    path_owned = try router.RouteTable.filePathToRoute(allocator, file.rel[6..]);
                } else {
                    if (f.is_component and guarded(&f.directives)) {
                        try result.diagnostics.append(allocator, .{
                            .file = full_path,
                            .line = f.line,
                            .col = 1,
                            .severity = .err,
                            .code = compiler.directive_code,
                            .message = "//lyn:auth, //lyn:permission, //lyn:ratelimit and //lyn:middleware do not run for a component without a route: put them on the page, or permission=\"key\" on the element (enforce=false only lists a key)",
                        });
                    }
                    continue;
                }
                {
                    errdefer allocator.free(path_owned);
                    const kind = if (f.is_component) "page" else "endpoint";
                    try result.routes.append(allocator, .{
                        .method = try allocator.dupe(u8, method),
                        .path = path_owned,
                        .kind = kind,
                        .symbol = try allocator.dupe(u8, f.name),
                        .source_file = try allocator.dupe(u8, full_path),
                        .auth_ability = if (f.directives.auth) |a| (if (a.ability) |ab| try allocator.dupe(u8, ab) else null) else null,
                        .service = if (f.directives.service) |sv| try allocator.dupe(u8, sv) else null,
                    });
                }
                const rk = try std.fmt.allocPrint(allocator, "{s} {s}", .{ method, path_owned });
                if (route_seen.get(rk)) |other| {
                    allocator.free(rk);
                    try result.diagnostics.append(allocator, .{
                        .file = full_path,
                        .line = f.line,
                        .col = 1,
                        .severity = .err,
                        .code = "LYNZ010",
                        .message = try std.fmt.allocPrint(result.genArena(), "Duplicate route definition detected: {s} {s} is {s} already", .{ method, path_owned, other }),
                    });
                } else {
                    try route_seen.put(allocator, rk, full_path);
                }
            }
        }

        // The Zig and JavaScript of the whole project, and what can't be made of it
        if (generate) {
            var sources: std.ArrayList(codegen.Source) = .empty;
            const ga = result.genArena();
            for (result.files.items, 0..) |f, idx| {
                try sources.append(ga, .{ .path = f.source_path, .rel = result.rels.items[idx], .src = result.sources_owned.items[idx] });
            }
            const gen = try codegen.generate(ga, sources.items);
            // (the scan already reported some of the same, such as lyn.call's LYNZ013: each is listed once)
            gen: for (gen.diagnostics) |d| {
                for (result.diagnostics.items) |seen| {
                    if (seen.line == d.line and seen.col == d.col and std.mem.eql(u8, seen.code, d.code) and
                        std.mem.eql(u8, seen.message, d.message) and std.mem.eql(u8, seen.file, d.file)) continue :gen;
                }
                try result.diagnostics.append(allocator, d);
            }
            result.gen = gen;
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

    /// Generates the code again, with the source maps of a development server (`lynz serve`).
    pub fn withSourceMaps(self: *ProjectScan, io: std.Io) !void {
        if (self.gen == null) return;
        const ga = self.genArena();
        const sources = try ga.alloc(codegen.Source, self.files.items.len);
        for (sources, self.files.items, self.rels.items, self.sources_owned.items) |*s, f, rel, src| s.* = .{
            .path = f.source_path,
            .rel = rel,
            .src = src,
            .map_path = std.Io.Dir.cwd().realPathFileAlloc(io, f.source_path, ga) catch null,
        };
        self.gen = try codegen.generate(ga, sources);
    }

    /// Memory that lives as long as the scan (generated code, messages).
    fn genArena(self: *ProjectScan) std.mem.Allocator {
        if (self.gen_arena == null) {
            const ar = self.allocator.create(std.heap.ArenaAllocator) catch @panic("out of memory");
            ar.* = .init(self.allocator);
            self.gen_arena = ar;
        }
        return self.gen_arena.?.allocator();
    }

    fn calledFromBrowser(self: *const ProjectScan, name: []const u8) bool {
        // (the generated code knows the calls made from another file than the function's own)
        if (self.gen) |gen| for (gen.rpcs) |r| if (std.mem.eql(u8, r.name, name)) return true;
        for (self.files.items) |file| {
            for (file.server_rpcs.items) |r| if (std.mem.eql(u8, r, name)) return true;
            // `lyn.live(orders())` and `lyn.call(save)` fetch it from the browser too
            for (file.functions.items) |f| for (f.states.items) |st| {
                if ((st.kind == .live or st.kind == .call) and std.mem.indexOf(u8, st.init_expr, name) != null) return true;
            };
        }
        return false;
    }

    /// Writes the app the project is into `<project>/<cache>/app/` (see `emitApp`); returns how many `.lynz` files
    /// it has.
    pub fn emitCache(self: *ProjectScan, io: std.Io, opts: AppOptions) !usize {
        const dir = try self.emitApp(io, opts);
        self.allocator.free(dir);
        return self.files.items.len;
    }

    /// Writes the app the project is: `<cache>/app/` with `build.zig`, `build.zig.zon`, `main.zig`, `gen/` (the Zig
    /// each `.lynz` file becomes) and `src/` (the `.lynz` files and lyn.json, which the app embeds). `zig build` in
    /// that folder makes `zig-out/bin/app`. Returns the folder (the caller frees it).
    pub fn emitApp(self: *ProjectScan, io: std.Io, opts: AppOptions) ![]u8 {
        const gen = self.gen orelse return error.NotGenerated;
        const a = self.genArena();
        const cwd = std.Io.Dir.cwd();
        const app_dir = if (opts.out_dir) |d| try self.allocator.dupe(u8, d) else try std.fs.path.join(self.allocator, &.{ self.root, self.config.cache_dir, "app" });
        errdefer self.allocator.free(app_dir);

        // gen/ and src/ from scratch: a file that is gone must not stay
        const gen_dir = try std.fs.path.join(a, &.{ app_dir, "gen" });
        const src_dir = try std.fs.path.join(a, &.{ app_dir, "src" });
        cwd.deleteTree(io, gen_dir) catch {};
        cwd.deleteTree(io, src_dir) catch {};
        try cwd.createDirPath(io, gen_dir);
        try cwd.createDirPath(io, src_dir);
        try cwd.createDirPath(io, try std.fs.path.join(a, &.{ app_dir, "status" }));
        for (gen.files, 0..) |gf, i| {
            const zig_path = try std.fs.path.join(a, &.{ gen_dir, gf.rel_zig });
            if (std.fs.path.dirname(zig_path)) |d| try cwd.createDirPath(io, d);
            try cwd.writeFile(io, .{ .sub_path = zig_path, .data = gf.code });
            const copy = try std.fs.path.join(a, &.{ src_dir, self.rels.items[i] });
            if (std.fs.path.dirname(copy)) |d| try cwd.createDirPath(io, d);
            try cwd.writeFile(io, .{ .sub_path = copy, .data = self.sources_owned.items[i] });
        }
        const lyn_json_path = try std.fs.path.join(a, &.{ self.root, "lyn.json" });
        const lyn_json = cwd.readFileAlloc(io, lyn_json_path, a, .limited(1024 * 1024)) catch null;
        if (lyn_json) |bytes| try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ src_dir, "lyn.json" }), .data = bytes });

        var bootstrap_abs: ?[]const u8 = null;
        if (self.config.bootstrap) |b| {
            const p = try std.fs.path.join(a, &.{ self.root, b });
            bootstrap_abs = cwd.realPathFileAlloc(io, p, a) catch return error.BootstrapNotFound;
        }

        const main_zig = try self.appMain(a, lyn_json != null, bootstrap_abs != null);
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ app_dir, "main.zig" }), .data = main_zig });

        var build: std.ArrayList(u8) = .empty;
        try build.appendSlice(a,
            \\// Generated by lynz: builds the app of this project (zig build, then zig-out/bin/app).
            \\const std = @import("std");
            \\
            \\pub fn build(b: *std.Build) void {
            \\    const target = b.standardTargetOptions(.{});
            \\    const optimize = b.standardOptimizeOption(.{});
            \\
        );
        try build.print(a, "    const lyn_dep = b.dependency(\"lyn\", .{{ .target = target, .optimize = optimize, .sqlite = {} }});\n", .{opts.sqlite});
        try build.appendSlice(a,
            \\    const lyn = lyn_dep.module("lyn");
            \\    const root = b.createModule(.{
            \\        .root_source_file = b.path("main.zig"),
            \\        .target = target,
            \\        .optimize = optimize,
            \\        .imports = &.{.{ .name = "lyn", .module = lyn }},
            \\    });
            \\
        );
        if (bootstrap_abs) |bp| {
            try build.appendSlice(a, "    const bootstrap = b.createModule(.{ .root_source_file = .{ .cwd_relative = ");
            try codegen.appendZigString(a, &build, bp);
            try build.appendSlice(a, " }, .target = target, .optimize = optimize, .imports = &.{.{ .name = \"lyn\", .module = lyn }} });\n");
            try build.appendSlice(a, "    root.addImport(\"bootstrap\", bootstrap);\n");
        }
        try build.appendSlice(a,
            \\    const exe = b.addExecutable(.{ .name = "app", .root_module = root });
            \\    b.installArtifact(exe);
            \\
            \\    // lynz test: each tests/*.zig of the project, with the app to test as @import("app").spec
            \\    const test_step = b.step("test", "Run the project's tests");
            \\    const filter = b.option([]const u8, "test-filter", "Only the tests with this in their name");
            \\
        );
        for (try self.testFiles(io, a)) |t| {
            try build.appendSlice(a, "    {\n        const t = b.addTest(.{ .filters = if (filter) |f| &.{f} else &.{}, .root_module = b.createModule(.{ .root_source_file = .{ .cwd_relative = ");
            try codegen.appendZigString(a, &build, t);
            try build.appendSlice(a, " }, .target = target, .optimize = optimize, .imports = &.{ .{ .name = \"lyn\", .module = lyn }, .{ .name = \"app\", .module = root }");
            if (bootstrap_abs != null) try build.appendSlice(a, ", .{ .name = \"bootstrap\", .module = bootstrap }");
            try build.appendSlice(a, " } }) });\n        const run = b.addRunArtifact(t);\n        run.setCwd(.{ .cwd_relative = ");
            try codegen.appendZigString(a, &build, try cwd.realPathFileAlloc(io, self.root, a));
            try build.appendSlice(a, " });\n        run.has_side_effects = true;\n        test_step.dependOn(&run.step);\n    }\n");
        }
        try build.appendSlice(a, "    _ = .{ &test_step, &filter };\n}\n");
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ app_dir, "build.zig" }), .data = build.items });

        // The fingerprint belongs to the package name (.lyn_app): its upper half is the name's CRC-32
        const fingerprint = (@as(u64, std.hash.Crc32.hash("lyn_app")) << 32) | 0x4c796e5a;
        var zon: std.ArrayList(u8) = .empty;
        try zon.print(a, ".{{\n    .name = .lyn_app,\n    .version = \"0.0.0\",\n    .fingerprint = 0x{x},\n    .minimum_zig_version = \"0.17.1\",\n    .dependencies = .{{\n        .lyn = .{{ .path = ", .{fingerprint});
        // A dependency's path is relative to the app's folder
        const real_app = try cwd.realPathFileAlloc(io, app_dir, a);
        const real_lyn = cwd.realPathFileAlloc(io, opts.lyn_root, a) catch return error.LynRootNotFound;
        const rel_lyn = try std.fs.path.relativeAlloc(a, real_app, null, real_app, real_lyn);
        try codegen.appendZigString(a, &zon, if (rel_lyn.len == 0) "." else rel_lyn);
        try zon.appendSlice(a, " },\n    },\n    .paths = .{\"\"},\n}\n");
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ app_dir, "build.zig.zon" }), .data = zon.items });
        return app_dir;
    }

    /// The absolute paths of `<project>/tests/*.zig`, in order.
    fn testFiles(self: *const ProjectScan, io: std.Io, a: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const dir = try std.fs.path.join(a, &.{ self.root, "tests" });
        var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return &.{};
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| if (e.kind == .file and std.mem.endsWith(u8, e.name, ".zig")) {
            try out.append(a, try std.Io.Dir.cwd().realPathFileAlloc(io, try std.fs.path.join(a, &.{ dir, e.name }), a));
        };
        std.mem.sort([]const u8, out.items, {}, struct {
            fn f(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.f);
        return out.items;
    }

    fn fnDecl(self: *const ProjectScan, file: usize, name: []const u8) ?codegen.FnDecl {
        const gen = self.gen orelse return null;
        for (gen.files[file].fns) |f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }

    fn paramNames(a: std.mem.Allocator, decl: ?codegen.FnDecl) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "&.{");
        if (decl) |d| for (d.params, 0..) |prm, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try codegen.appendZigString(a, &out, prm.name);
        };
        try out.appendSlice(a, "}");
        return out.items;
    }

    fn fileIndex(self: *const ProjectScan, source_file: []const u8) ?usize {
        for (self.files.items, 0..) |f, i| if (std.mem.eql(u8, f.source_path, source_file)) return i;
        return null;
    }

    /// main.zig of the app: the project's functions, wrapped for the server, and lyn.lynz.serve.main.
    fn appMain(self: *const ProjectScan, a: std.mem.Allocator, has_lyn_json: bool, has_bootstrap: bool) ![]const u8 {
        const gen = self.gen.?;
        var head: std.ArrayList(u8) = .empty;
        var body: std.ArrayList(u8) = .empty;
        var spec: std.ArrayList(u8) = .empty;
        try head.appendSlice(a,
            \\// Generated by lynz: the app of this project. Edit the .lynz files, not this one.
            \\const std = @import("std");
            \\const lyn = @import("lyn");
            \\
        );
        for (gen.files, 0..) |gf, i| try head.print(a, "const file{d} = @import(\"gen/{s}\");\n", .{ i, gf.rel_zig });
        if (has_bootstrap) try head.appendSlice(a, "const bootstrap = @import(\"bootstrap\");\n");

        try spec.appendSlice(a, "pub const spec: lyn.lynz.serve.Spec = .{\n");
        if (has_lyn_json) try spec.appendSlice(a, "    .lyn_json = @embedFile(\"src/lyn.json\"),\n");
        try spec.appendSlice(a, "    .sources = &.{\n");
        for (self.rels.items) |rel| {
            const path = try std.fs.path.join(a, &.{ self.config.sources_dir, rel });
            try spec.appendSlice(a, "        .{ .path = ");
            try codegen.appendZigString(a, &spec, path);
            try spec.appendSlice(a, ", .rel = ");
            try codegen.appendZigString(a, &spec, rel);
            try spec.appendSlice(a, ", .content = @embedFile(");
            try codegen.appendZigString(a, &spec, try std.fmt.allocPrint(a, "src/{s}", .{rel}));
            try spec.appendSlice(a, ") },\n");
        }
        try spec.appendSlice(a, "    },\n");

        var pages: std.ArrayList(u8) = .empty;
        var endpoints: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        // The layouts: pages/layout.lynz around every page, pages/admin/layout.lynz around those of pages/admin/
        const FoundLayout = struct { dir: []const u8, name: []const u8, file: usize };
        var layouts: std.ArrayList(FoundLayout) = .empty;
        var nested = false;
        for (self.rels.items, 0..) |rel, fi| {
            if (!std.mem.startsWith(u8, rel, "pages/") or !std.mem.eql(u8, std.fs.path.basename(rel), "layout.lynz")) continue;
            const d = self.fnDecl(fi, "Layout") orelse continue;
            const dir = rel[0 .. rel.len - "layout.lynz".len];
            const root = std.mem.eql(u8, dir, "pages/");
            if (!root) nested = true;
            try layouts.append(a, .{ .dir = dir, .file = fi, .name = if (root) "Layout" else try std.fmt.allocPrint(a, "{s}Layout", .{dir["pages/".len..]}) });
            try body.print(a, "fn layout{d}(children: lyn.Node) lyn.Node {{\n    return file{d}.Layout(children)", .{ fi, fi });
            if (d.returnsError()) try body.appendSlice(a, " catch |err| lyn.lynz.failed(\"Layout\", err)");
            try body.appendSlice(a, ";\n}\n");
        }
        std.mem.sort(FoundLayout, layouts.items, {}, struct {
            fn f(_: void, x: FoundLayout, y: FoundLayout) bool {
                return x.dir.len < y.dir.len;
            }
        }.f);
        for (self.routes.items) |r| {
            const fi = self.fileIndex(r.source_file) orelse continue;
            const file_path = try std.fs.path.join(a, &.{ self.config.sources_dir, self.rels.items[fi] });
            const names = try paramNames(a, self.fnDecl(fi, r.symbol));
            n += 1;
            if (std.mem.eql(u8, r.kind, "page")) {
                try body.print(a, "fn page{d}(req: *lyn.Request) anyerror!lyn.Node {{\n    return lyn.lynz.callWithRequest(file{d}.{s}, req, {s});\n}}\n", .{ n, fi, r.symbol, names });
                try pages.print(a, "        .{{ .symbol = \"{s}\", .file = ", .{r.symbol});
                try codegen.appendZigString(a, &pages, file_path);
                try pages.print(a, ", .render = page{d}", .{n});
                if (nested) {
                    try pages.appendSlice(a, ", .layouts = &.{");
                    var many = false;
                    for (layouts.items) |l| if (std.mem.startsWith(u8, self.rels.items[fi], l.dir)) {
                        try pages.print(a, "{s}.{{ .name = ", .{if (many) ", " else " "});
                        try codegen.appendZigString(a, &pages, l.name);
                        try pages.print(a, ", .render = layout{d} }}", .{l.file});
                        many = true;
                    };
                    try pages.appendSlice(a, " }");
                }
                try pages.appendSlice(a, " },\n");
            } else {
                try body.print(a, "fn endpoint{d}(req: *lyn.Request) anyerror!lyn.Response {{\n    return lyn.lynz.endpointResult(req, try lyn.lynz.callWithRequest(file{d}.{s}, req, {s}));\n}}\n", .{ n, fi, r.symbol, names });
                try endpoints.print(a, "        .{{ .symbol = \"{s}\", .file = ", .{r.symbol});
                try codegen.appendZigString(a, &endpoints, file_path);
                try endpoints.print(a, ", .handler = endpoint{d} }},\n", .{n});
            }
        }
        try spec.print(a, "    .pages = &.{{\n{s}    }},\n    .endpoints = &.{{\n{s}    }},\n", .{ pages.items, endpoints.items });

        try spec.appendSlice(a, "    .rpcs = &.{\n");
        for (gen.rpcs) |r| {
            n += 1;
            try body.print(a, "fn rpc{d}(_: ?*anyopaque, a: std.mem.Allocator, req: *lyn.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {{\n    return lyn.lynz.callRpc(file{d}.{s}, a, req, args);\n}}\n", .{ n, r.file, r.name });
            try spec.print(a, "        .{{ .name = \"{s}\", .handler = rpc{d} }},\n", .{ r.name, n });
        }
        try spec.appendSlice(a, "    },\n");

        try spec.appendSlice(a, "    .admin = &.{\n");
        for (self.files.items, 0..) |f, fi| for (f.functions.items) |fnm| {
            const ad = fnm.directives.admin orelse continue;
            if (ad.hidden or fnm.is_component) continue;
            n += 1;
            const file_path = try std.fs.path.join(a, &.{ self.config.sources_dir, self.rels.items[fi] });
            try body.print(a, "fn admin{d}(_: ?*anyopaque, a: std.mem.Allocator, req: *lyn.Request, input: std.json.Value) anyerror![]u8 {{\n    return lyn.lynz.callAdmin(file{d}.{s}, a, req, input, {s});\n}}\n", .{ n, fi, fnm.name, try paramNames(a, self.fnDecl(fi, fnm.name)) });
            try spec.print(a, "        .{{ .symbol = \"{s}\", .file = ", .{fnm.name});
            try codegen.appendZigString(a, &spec, file_path);
            try spec.print(a, ", .handler = admin{d} }},\n", .{n});
        };
        try spec.appendSlice(a, "    },\n");

        // Layout and NotFound of the pages folder
        for (self.rels.items, 0..) |rel, fi| {
            if (std.mem.eql(u8, rel, "pages/layout.lynz") and self.fnDecl(fi, "Layout") != null) try spec.print(a, "    .layout = layout{d},\n", .{fi});
            if (std.mem.eql(u8, rel, "pages/not_found.lynz")) if (self.fnDecl(fi, "NotFound")) |d| {
                try body.print(a, "fn notFound(req: *lyn.Request) anyerror!lyn.Node {{\n    return lyn.lynz.callWithRequest(file{d}.NotFound, req, {s});\n}}\n", .{ fi, try paramNames(a, d) });
                try spec.appendSlice(a, "    .not_found = notFound,\n");
            };
        }
        if (has_bootstrap) try spec.appendSlice(a, "    .setup = bootstrap.setup,\n");
        try spec.appendSlice(a, "};\n\npub fn main(init: std.process.Init) !void {\n    return lyn.lynz.serve.main(init, &spec);\n}\n");

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, head.items);
        try out.append(a, '\n');
        try out.appendSlice(a, body.items);
        try out.append(a, '\n');
        try out.appendSlice(a, spec.items);
        return out.items;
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

test "a page file's routes: its one pub component, several are LYNZ010, as are two routes alike (DC-08)" {
    const allocator = std.testing.allocator;
    const cfg = try ProjectConfig.parse(allocator, null);
    var scan = try ProjectScan.fromSources(allocator, "", cfg, &.{
        // docs/snippets.md recipe 1 as it was: two pub components, no route
        .{ .rel = "pages/shop.lynz", .content = "const lyn = @import(\"lyn\");\npub fn ShippingBanner() lyn.Node { return (<aside>x</aside>); }\npub fn ShopPage() lyn.Node { return (<main><ShippingBanner /></main>); }\n" },
        // a helper that isn't pub is not a page
        .{ .rel = "pages/about.lynz", .content = "const lyn = @import(\"lyn\");\nfn Note() lyn.Node { return (<p>x</p>); }\npub fn About() lyn.Node { return (<main><Note /></main>); }\n" },
        // a route of its own that another file has too
        .{ .rel = "pages/other.lynz", .content = "const lyn = @import(\"lyn\");\n//lyn:route GET /about\npub fn Other() lyn.Node { return (<main>x</main>); }\n" },
    });
    defer scan.deinit();
    var several = false;
    var duplicate = false;
    for (scan.diagnostics.items) |d| {
        if (!std.mem.eql(u8, d.code, "LYNZ010")) continue;
        if (std.mem.indexOf(u8, d.message, "several pub components") != null) several = true;
        if (std.mem.indexOf(u8, d.message, "Duplicate route definition detected") != null) duplicate = true;
    }
    try std.testing.expect(several);
    try std.testing.expect(duplicate);
    for (scan.routes.items) |r| {
        try std.testing.expect(!std.mem.eql(u8, r.symbol, "ShippingBanner"));
        try std.testing.expect(!std.mem.eql(u8, r.symbol, "Note"));
    }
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
        \\    var list = lyn.live("orders", orders());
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

test "a guarded function that a click in another file calls is not reported as unreached" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ui/pages");
    try tmp.dir.createDirPath(io, "ui/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/data/pay.lynz", .data =
        \\//lyn:auth
        \\pub fn charge(id: i64) !i64 { return id; }
        \\//lyn:auth
        \\pub fn unused() !i64 { return 1; }
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ui/pages/index.lynz", .data =
        \\pub fn Index() lyn.Node { return (<button onClick={() => charge(1)}>x</button>); }
        \\
    });
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var scan = try ProjectScan.scan(allocator, io, root);
    defer scan.deinit();
    try std.testing.expectEqual(@as(usize, 1), scan.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 4), scan.diagnostics.items[0].line);
}

fn expectDirectiveErrors(io: std.Io, sub_path: []const u8, expected: bool) !void {
    const root = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{sub_path});
    defer std.testing.allocator.free(root);
    var scan = try ProjectScan.scan(std.testing.allocator, io, root);
    defer scan.deinit();
    try std.testing.expectEqual(expected, scan.hasDirectiveErrors());
}
