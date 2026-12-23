//! What the Zig compiler says about a `.lynz` page, for the language server (`lynz lsp`).
//!
//! The page is translated the way `lynz serve` does it (codegen, with the project's other `.lynz` files read from
//! disk and the open page as the editor has it), and the Zig it becomes is given to `zig ast-check`: Zig's parser
//! and AstGen, which report syntax errors (`x = a +;`), names that are declared nowhere (`use of undeclared
//! identifier`), unused locals and the like, in Zig's own words. A generated file keeps the lines of its `.lynz`
//! file, and markup becomes one line followed by blank ones, so each error goes back to its line (a name is looked
//! up in the lines the markup had). What Lyn adds after the page (imports, island tables) is never reported.
//! Lyn's own translation errors for the page (the ones `lynz check` gives) are reported too; with any of them
//! the Zig isn't checked, since it isn't complete.
const std = @import("std");
const codegen = @import("../compiler/codegen.zig");
const project = @import("../compiler/project.zig");
const source_file = @import("../compiler/source_file.zig");
const jsx = @import("../compiler/jsx_parser.zig");

pub const Diag = struct {
    /// 0-based, like LSP positions
    line: usize,
    col: usize,
    end_col: usize,
    /// 1 error, 2 warning, 3 information
    severity: u8,
    code: []const u8,
    /// "zig" or "lynz"
    source: []const u8,
    message: []const u8,
};

pub const Options = struct {
    /// The zig executable (`ZIG` in the environment, else `zig` on the PATH)
    zig_exe: []const u8 = "zig",
    /// A folder for the file `zig ast-check` reads
    tmp_dir: []const u8 = "/tmp",
    timeout_ms: i64 = 10_000,
};

/// A file open in the editor: its text counts, not what is on disk (it may not be saved, or not be there yet)
pub const Open = struct { path: []const u8, text: []const u8 };

pub const Outcome = struct {
    diags: []const Diag = &.{},
    /// zig couldn't be started: nothing of Zig's was checked
    zig_missing: bool = false,
};

/// The path of a `file://` URI (percent-decoded), or null.
pub fn uriPath(arena: std.mem.Allocator, uri: []const u8) !?[]const u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return if (std.fs.path.isAbsolute(uri)) uri else null;
    const raw = uri[prefix.len..];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |b| {
                try out.append(arena, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(arena, raw[i]);
    }
    // file:///C:/x on Windows
    if (out.items.len > 2 and out.items[0] == '/' and out.items[2] == ':') return out.items[1..];
    return out.items;
}

/// The nearest folder up from `file` with a lyn.json, or null.
pub fn projectRoot(arena: std.mem.Allocator, io: std.Io, file: []const u8) !?[]const u8 {
    var dir = std.fs.path.dirname(file) orelse return null;
    var depth: usize = 0;
    while (depth < 40) : (depth += 1) {
        const probe = try std.fs.path.join(arena, &.{ dir, "lyn.json" });
        if (std.Io.Dir.cwd().access(io, probe, .{})) |_| return dir else |_| {}
        dir = std.fs.path.dirname(dir) orelse return null;
    }
    return null;
}

/// Checks the page `text` (the open document `uri`); the project's other files as `open` has them, else from disk.
/// Everything lives in `arena`.
pub fn check(arena: std.mem.Allocator, io: std.Io, opts: Options, uri: []const u8, text: []const u8, open: []const Open) !Outcome {
    const path = (try uriPath(arena, uri)) orelse uri;

    // The project's sources, with this page as the editor has it
    var sources: std.ArrayList(codegen.Source) = .empty;
    var in_project = false;
    var current: usize = 0;
    if (try projectRoot(arena, io, path)) |root| {
        const cfg = try project.ProjectConfig.loadOrDefault(arena, io, root);
        const src_root = try std.fs.path.join(arena, &.{ root, cfg.sources_dir });
        const under = std.mem.startsWith(u8, path, src_root) and path.len > src_root.len + 1 and std.fs.path.isSep(path[src_root.len]);
        if (under) {
            in_project = true;
            const own_rel = try arena.dupe(u8, path[src_root.len + 1 ..]);
            std.mem.replaceScalar(u8, own_rel, '\\', '/');
            var rels: std.ArrayList([]const u8) = .empty;
            if (std.Io.Dir.cwd().openDir(io, src_root, .{ .iterate = true })) |dir_handle| {
                var dh = dir_handle;
                defer dh.close(io);
                var walker = try dh.walk(arena);
                defer walker.deinit();
                var count: usize = 0;
                while (walker.next(io) catch null) |entry| {
                    if (entry.kind != .file or !source_file.is(entry.path)) continue;
                    const rel = try arena.dupe(u8, entry.path);
                    std.mem.replaceScalar(u8, rel, '\\', '/');
                    try rels.append(arena, rel);
                    count += 1;
                    if (count > 5000) break;
                }
            } else |_| {}
            // This page, and files open in the editor that aren't saved yet
            var extra: std.ArrayList([]const u8) = .empty;
            try extra.append(arena, own_rel);
            for (open) |o| {
                if (!source_file.is(o.path) or !std.mem.startsWith(u8, o.path, src_root) or o.path.len <= src_root.len + 1 or !std.fs.path.isSep(o.path[src_root.len])) continue;
                const rel = try arena.dupe(u8, o.path[src_root.len + 1 ..]);
                std.mem.replaceScalar(u8, rel, '\\', '/');
                try extra.append(arena, rel);
            }
            for (extra.items) |e| {
                const known = for (rels.items) |r| {
                    if (std.mem.eql(u8, r, e)) break true;
                } else false;
                if (!known) try rels.append(arena, e);
            }
            std.mem.sort([]const u8, rels.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lt);
            for (rels.items) |rel| {
                if (std.mem.eql(u8, rel, own_rel)) {
                    current = sources.items.len;
                    try sources.append(arena, .{ .path = path, .rel = rel, .src = text });
                    continue;
                }
                const full = try std.fs.path.join(arena, &.{ src_root, rel });
                const content = for (open) |o| {
                    if (std.mem.eql(u8, o.path, full)) break o.text;
                } else std.Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(8 * 1024 * 1024)) catch continue;
                try sources.append(arena, .{ .path = full, .rel = rel, .src = content });
            }
        }
    }
    if (!in_project) {
        try sources.append(arena, .{ .path = path, .rel = std.fs.path.basename(path), .src = text });
        current = 0;
    }

    const gen = codegen.generate(arena, sources.items) catch return .{};
    var diags: std.ArrayList(Diag) = .empty;
    var lyn_errors = false;
    for (gen.diagnostics) |d| {
        if (!std.mem.eql(u8, d.file, path)) continue;
        if (d.severity == .err) lyn_errors = true;
        // A page alone can't know the project's other components and functions: only a project's are reported
        if (!in_project) continue;
        const ln = if (d.line > 0) d.line - 1 else 0;
        const ch = if (d.col > 0) d.col - 1 else 0;
        try diags.append(arena, .{
            .line = ln,
            .col = ch,
            .end_col = ch + 1,
            .severity = switch (d.severity) {
                .err => 1,
                .warning => 2,
                .info => 3,
            },
            .code = d.code,
            .source = "lynz",
            .message = d.message,
        });
    }
    if (lyn_errors) return .{ .diags = diags.items };

    const code = gen.files[current].code;
    var outcome = try astCheck(arena, io, opts, text, code);
    if (outcome.diags.len > 0) {
        try diags.appendSlice(arena, outcome.diags);
    }
    outcome.diags = diags.items;
    return outcome;
}

/// `zig ast-check` on the generated Zig `code` of the page `text`: its errors at the page's lines.
pub fn astCheck(arena: std.mem.Allocator, io: std.Io, opts: Options, text: []const u8, code: []const u8) !Outcome {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    const name = try std.fmt.allocPrint(arena, "lynz-check-{s}.zig", .{std.fmt.bytesToHex(raw, .lower)});
    const file = try std.fs.path.join(arena, &.{ opts.tmp_dir, name });
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = code }) catch return .{};
    defer std.Io.Dir.cwd().deleteFile(io, file) catch {};

    const res = std.process.run(arena, io, .{
        .argv = &.{ opts.zig_exe, "ast-check", "--color", "off", file },
        .stderr_limit = .limited(4 * 1024 * 1024),
        .stdout_limit = .limited(4 * 1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(opts.timeout_ms), .clock = .awake } },
    }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.InvalidExe => return .{ .zig_missing = true },
        else => return .{},
    };
    if (res.term == .exited and res.term.exited == 0) return .{};
    return .{ .diags = try mapErrors(arena, file, res.stderr, text, code) };
}

/// Zig's semantic check of the page's project (`zig build check` of the app `lynz serve` would build, in a folder
/// of its own under `opts.tmp_dir`): the type errors of the page `text`, which must be what is on disk (it runs on
/// open and save), at its lines. Nothing when the project has errors Lyn finds, or isn't one.
pub fn semanticCheck(arena: std.mem.Allocator, io: std.Io, opts: Options, lyn_root: []const u8, sqlite: bool, uri: []const u8, text: []const u8) ![]const Diag {
    const path = (try uriPath(arena, uri)) orelse return &.{};
    const root = (try projectRoot(arena, io, path)) orelse return &.{};
    const disk = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(8 * 1024 * 1024)) catch return &.{};
    if (!std.mem.eql(u8, disk, text)) return &.{};
    var scan = project.ProjectScan.scan(arena, io, root) catch return &.{};
    if (scan.hasErrors()) return &.{};
    const gen = scan.gen orelse return &.{};
    const src_root = try std.fs.path.join(arena, &.{ root, scan.config.sources_dir });
    if (!std.mem.startsWith(u8, path, src_root) or path.len <= src_root.len + 1) return &.{};
    const own_rel = try arena.dupe(u8, path[src_root.len + 1 ..]);
    std.mem.replaceScalar(u8, own_rel, '\\', '/');
    const idx = for (scan.rels.items, 0..) |r, i| {
        if (std.mem.eql(u8, r, own_rel)) break i;
    } else return &.{};

    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &h, .{});
    const out_dir = try std.fs.path.join(arena, &.{ opts.tmp_dir, try std.fmt.allocPrint(arena, "lynz-lsp-{s}", .{std.fmt.bytesToHex(h[0..8].*, .lower)}), "app" });
    const app_dir = scan.emitApp(io, .{ .lyn_root = lyn_root, .sqlite = sqlite, .out_dir = out_dir }) catch return &.{};
    // A step that only checks: nothing uses the program, so Zig analyses it without making it
    const build_path = try std.fs.path.join(arena, &.{ app_dir, "build.zig" });
    const build_src = std.Io.Dir.cwd().readFileAlloc(io, build_path, arena, .limited(1024 * 1024)) catch return &.{};
    const install = "    b.installArtifact(exe);\n";
    const at = std.mem.indexOf(u8, build_src, install) orelse return &.{};
    const patched = try std.mem.concat(arena, u8, &.{ build_src[0 .. at + install.len], "    b.step(\"check\", \"Check the app\").dependOn(&b.addExecutable(.{ .name = \"app\", .root_module = root }).step);\n", build_src[at + install.len ..] });
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = build_path, .data = patched }) catch return &.{};

    const res = std.process.run(arena, io, .{
        .argv = &.{ opts.zig_exe, "build", "check", "--color", "off" },
        .cwd = .{ .path = app_dir },
        .stderr_limit = .limited(8 * 1024 * 1024),
        .stdout_limit = .limited(8 * 1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } },
    }) catch return &.{};
    if (res.term == .exited and res.term.exited == 0) return &.{};
    // Errors name the generated file relative to the app's folder, or in full
    const rel_zig = try std.fmt.allocPrint(arena, "gen/{s}", .{gen.files[idx].rel_zig});
    const full_zig = try std.fs.path.join(arena, &.{ app_dir, rel_zig });
    var lines: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, res.stderr, '\n');
    while (it.next()) |l| {
        try lines.appendSlice(arena, if (std.mem.startsWith(u8, l, full_zig)) l[full_zig.len - rel_zig.len ..] else l);
        try lines.append(arena, '\n');
    }
    return mapErrors(arena, rel_zig, lines.items, text, gen.files[idx].code);
}

/// The UTF-16 units of `bytes` (LSP counts columns so; Zig and Lyn count bytes); a cut UTF-8 sequence counts once.
fn utf16Len(bytes: []const u8) usize {
    var n: usize = 0;
    for (bytes) |c| {
        if (c & 0xC0 == 0x80) continue;
        n += if (c >= 0xF0) 2 else 1;
    }
    return n;
}

/// `diags` with their columns (bytes of a line of `text`) in UTF-16 units, as an editor counts them.
pub fn utf16Columns(arena: std.mem.Allocator, text: []const u8, diags: []const Diag) ![]const Diag {
    const lines = try splitLines(arena, text);
    const out = try arena.dupe(Diag, diags);
    for (out) |*d| {
        if (d.line >= lines.len) continue;
        const l = lines[d.line];
        const col = utf16Len(l[0..@min(d.col, l.len)]) + (d.col -| l.len);
        const end = utf16Len(l[0..@min(d.end_col, l.len)]) + (d.end_col -| l.len);
        d.col = col;
        d.end_col = @max(end, col + 1);
    }
    return out;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '@';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The column of `name` read as a name in `line` (a whole word, not a field after '.', not in a string or a
/// comment), or null.
fn columnOf(line: []const u8, name: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '"' or c == '\'') {
            i += 1;
            while (i < line.len and line[i] != c) : (i += 1) {
                if (line[i] == '\\') i += 1;
            }
            i += 1;
        } else if (c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return null;
        } else if (isIdentStart(c)) {
            var j = i + 1;
            while (j < line.len and isIdentChar(line[j])) j += 1;
            if (std.mem.eql(u8, line[i..j], name)) {
                const before = std.mem.trimEnd(u8, line[0..i], " \t");
                if (before.len == 0 or before[before.len - 1] != '.') return i;
            }
            i = j;
        } else i += 1;
    }
    return null;
}

/// The lines of `s` (without the '\n')
fn splitLines(arena: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| try out.append(arena, std.mem.trimEnd(u8, l, "\r"));
    return out.items;
}

fn isBlank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r").len == 0;
}

/// Zig's messages about the generated file (`<file>:<line>:<col>: error: <message>`) at the page's lines.
pub fn mapErrors(arena: std.mem.Allocator, file: []const u8, stderr: []const u8, text: []const u8, code: []const u8) ![]const Diag {
    const src_lines = try splitLines(arena, text);
    const gen_lines = try splitLines(arena, code);
    // The page's own lines (a final newline makes no line of its own)
    var n_src = src_lines.len;
    while (n_src > 0 and isBlank(src_lines[n_src - 1])) n_src -= 1;
    var out: std.ArrayList(Diag) = .empty;
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, file) or line.len <= file.len or line[file.len] != ':') continue;
        var rest = line[file.len + 1 ..];
        const c1 = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
        const gl = std.fmt.parseInt(usize, rest[0..c1], 10) catch continue;
        rest = rest[c1 + 1 ..];
        const c2 = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
        const gc = std.fmt.parseInt(usize, rest[0..c2], 10) catch continue;
        rest = std.mem.trimStart(u8, rest[c2 + 1 ..], " ");
        const err_prefix = "error: ";
        if (!std.mem.startsWith(u8, rest, err_prefix)) continue; // notes go with their error
        const message = rest[err_prefix.len..];
        if (gl == 0) continue;

        var d: Diag = .{ .line = 0, .col = 0, .end_col = 0, .severity = 1, .code = "zig", .source = "zig", .message = try arena.dupe(u8, message) };
        if (gl > n_src) {
            // After the page: code Lyn added. Only a page that ends too early (`expected '}', found EOF`) is the
            // page's, at its last line.
            if (!std.mem.startsWith(u8, message, "expected ") or n_src == 0) continue;
            d.line = n_src - 1;
            d.col = 0;
            d.end_col = src_lines[n_src - 1].len;
        } else {
            const li = gl - 1;
            // The lines the generated line stands for: it, and the blank lines markup left after it
            var last = li;
            while (last + 1 < n_src and last + 1 < gen_lines.len and isBlank(gen_lines[last + 1]) and !isBlank(src_lines[last + 1])) last += 1;
            var placed = false;
            const same = li < gen_lines.len and std.mem.eql(u8, gen_lines[li], src_lines[li]);
            if (!same) {
                // The line was rewritten (markup, a hook): find the name Zig points at, or the one its message
                // quotes ('nosuchvar'), in the lines the page has there
                var name: []const u8 = "";
                if (li < gen_lines.len and gc > 0 and gc - 1 < gen_lines[li].len and isIdentStart(gen_lines[li][gc - 1])) {
                    var e = gc;
                    while (e < gen_lines[li].len and isIdentChar(gen_lines[li][e])) e += 1;
                    name = gen_lines[li][gc - 1 .. e];
                } else if (std.mem.indexOfScalar(u8, message, '\'')) |q1| {
                    if (std.mem.indexOfScalarPos(u8, message, q1 + 1, '\'')) |q2| name = message[q1 + 1 .. q2];
                }
                if (name.len > 0 and isIdentStart(name[0])) {
                    var l = li;
                    while (l <= last) : (l += 1) {
                        if (columnOf(src_lines[l], name)) |col| {
                            d.line = l;
                            d.col = col;
                            d.end_col = col + name.len;
                            placed = true;
                            break;
                        }
                    }
                }
            }
            if (!placed) {
                d.line = li;
                const src_line = src_lines[li];
                if (same and gc > 0) {
                    d.col = @min(gc - 1, src_line.len);
                    var e = d.col;
                    while (e < src_line.len and isIdentChar(src_line[e])) e += 1;
                    d.end_col = @max(e, d.col + 1);
                } else {
                    d.col = src_line.len - std.mem.trimStart(u8, src_line, " \t").len;
                    d.end_col = @max(src_line.len, d.col + 1);
                }
            }
        }
        var dup = false;
        for (out.items) |o| if (o.line == d.line and o.col == d.col and std.mem.eql(u8, o.message, d.message)) {
            dup = true;
        };
        if (!dup) try out.append(arena, d);
    }
    return out.items;
}

test "mapErrors: a name in markup goes to the line the markup had; code after the page is never reported" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "pub fn P() lyn.Node {\n    return (\n        <div>\n            <p>{nosuch}</p>\n        </div>\n    );\n}\n";
    const code = "pub fn P() lyn.Node {\n    return (\n        lyn.node.el(\"div\", &.{}, &.{lyn.node.el(\"p\", &.{}, &.{lyn.lynz.child((nosuch))})})\n\n\n    );\n}\n\nconst Extra = @import(\"x.zig\").Extra;\n";
    const stderr = "/t/f.zig:3:79: error: use of undeclared identifier 'nosuch'\n/t/f.zig:9:7: error: unused local constant\n/t/f.zig:7:1: note: something\n";
    const d = try mapErrors(a, "/t/f.zig", stderr, text, code);
    try std.testing.expectEqual(@as(usize, 1), d.len);
    try std.testing.expectEqual(@as(usize, 3), d[0].line);
    try std.testing.expectEqual(@as(usize, 16), d[0].col);
    try std.testing.expectEqualStrings("use of undeclared identifier 'nosuch'", d[0].message);

    // the same line in both: Zig's column; a page that ends too early: its last line
    const t2 = "pub fn f() i64 {\n    const x = 1 +;\n";
    const d2 = try mapErrors(a, "/t/g.zig", "/t/g.zig:2:18: error: expected expression, found ';'\n/t/g.zig:4:1: error: expected '}', found EOF\n", t2, t2 ++ "\n// Generated\n");
    try std.testing.expectEqual(@as(usize, 2), d2.len);
    try std.testing.expectEqual(@as(usize, 1), d2[0].line);
    try std.testing.expectEqual(@as(usize, 17), d2[0].col);
    try std.testing.expectEqual(@as(usize, 1), d2[1].line);

    try std.testing.expectEqual(@as(?usize, null), columnOf("x.nosuch + \"nosuch\" // nosuch", "nosuch"));
    try std.testing.expectEqual(@as(?usize, 4), columnOf("a + nosuch", "nosuch"));
    try std.testing.expectEqualStrings("/a b/c.lynz", (try uriPath(a, "file:///a%20b/c.lynz")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try uriPath(a, "untitled:Untitled-1"));
}

test "mapErrors: a name quoted in the message, a line it can't place, the same error twice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The generated line differs from the page's, and Zig points at no name: the name it quotes is looked up
    const text = "pub fn P() lyn.Node {\n    return (<p>{count}</p>);\n}\n";
    const code = "pub fn P() lyn.Node {\n    return (lyn.node.el(\"p\", &.{}, &.{lyn.lynz.child((count))}));\n}\n";
    const d = try mapErrors(a, "/t/f.zig", "/t/f.zig:2:12: error: unused 'count' here\n/t/f.zig:2:12: error: unused 'count' here\n", text, code);
    try std.testing.expectEqual(@as(usize, 1), d.len);
    try std.testing.expectEqual(@as(usize, 1), d[0].line);
    try std.testing.expectEqual(@as(usize, 16), d[0].col);
    try std.testing.expectEqual(@as(usize, 21), d[0].end_col);
    // Nothing to look up: the whole line, from its first character that isn't blank
    const e = try mapErrors(a, "/t/f.zig", "/t/f.zig:2:12: error: something is wrong\nnot a message\n/t/f.zig:x:1: error: no line\n/t/f.zig:0:1: error: line 0\n", text, code);
    try std.testing.expectEqual(@as(usize, 1), e.len);
    try std.testing.expectEqual(@as(usize, 4), e[0].col);
    try std.testing.expectEqual(text.len - "\n}\n".len - "pub fn P() lyn.Node {\n".len, e[0].end_col);
}

test "utf16Columns: bytes become UTF-16 units; past the line and past the text stay put" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "a\u{e9}\u{1F642}x\r\nsecond\n";
    const in = [_]Diag{
        .{ .line = 0, .col = 7, .end_col = 8, .severity = 1, .code = "", .source = "", .message = "" },
        .{ .line = 1, .col = 8, .end_col = 9, .severity = 1, .code = "", .source = "", .message = "" },
        .{ .line = 9, .col = 3, .end_col = 3, .severity = 1, .code = "", .source = "", .message = "" },
    };
    const out = try utf16Columns(a, text, &in);
    try std.testing.expectEqual(@as(usize, 4), out[0].col);
    try std.testing.expectEqual(@as(usize, 5), out[0].end_col);
    try std.testing.expectEqual(@as(usize, 8), out[1].col);
    try std.testing.expectEqual(@as(usize, 9), out[1].end_col);
    try std.testing.expectEqual(@as(usize, 3), out[2].col);
}
