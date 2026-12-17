//! `.lynz` files into Zig and JavaScript.
//!
//! Each `.lynz` file becomes a Zig file: its own code, as written, with the markup (JSX) replaced by `lyn.node`
//! calls and the hooks (`lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`) by `lyn.lynz` calls. Lines stay
//! where they were, so the Zig compiler's errors point at the `.lynz` line. A component with state or event handlers
//! (an island) also gets its browser code: its handlers, and the parts of its markup that change with its state,
//! translated from Zig into JavaScript (see zexpr.zig). What can't be translated is an error here, with its position:
//! the browser never gets code that doesn't do what the Zig says.
const std = @import("std");
const jsx = @import("jsx_parser.zig");
const zx = @import("zexpr.zig");

pub const Diagnostic = jsx.Diagnostic;

/// Browser code that can't be translated
pub const code_browser = "LYNZ012";
/// Markup, components and hooks put together in a way the compiler doesn't support
pub const code_structure = "LYNZ013";
/// The LYNZ013 message for `lyn.call(...)`, which `lynz` doesn't support: `lynz check` and the editor's LSP say the same
pub const call_unsupported = "lyn.call is not supported by lynz: call the server function in an event handler (saved = save(draft)), or keep a value fresh with lyn.live(\"channel\", load())";

pub const Source = struct {
    /// The path diagnostics show
    path: []const u8,
    /// The file relative to the sources folder, with '/': "pages/index.lynz"
    rel: []const u8,
    src: []const u8,
};

pub const Param = struct { name: []const u8, type_src: []const u8 };

pub const FnDecl = struct {
    name: []const u8,
    is_pub: bool,
    params: []const Param,
    ret: []const u8,
    line: usize,
    start: usize,
    body_start: usize,
    body_end: usize,

    pub fn returnsNode(self: FnDecl) bool {
        return std.mem.indexOf(u8, self.ret, "Node") != null;
    }

    pub fn returnsError(self: FnDecl) bool {
        return std.mem.indexOfScalar(u8, self.ret, '!') != null;
    }

    pub fn param(self: FnDecl, name: []const u8) ?Param {
        for (self.params) |p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }
};

pub const GenFile = struct {
    /// "pages/index.zig"
    rel_zig: []const u8,
    code: []const u8,
    fns: []const FnDecl,
    islands: usize,
};

pub const Exposed = struct { name: []const u8, file: usize, decl: FnDecl };

pub const Result = struct {
    files: []GenFile,
    /// Server functions browser code calls: registered as RPCs, and no others
    rpcs: []Exposed,
    diagnostics: []Diagnostic,

    pub fn hasErrors(self: Result) bool {
        for (self.diagnostics) |d| if (d.severity == .err) return true;
        return false;
    }
};

const ConstDecl = struct { name: []const u8, is_type: bool };
const Site = struct { start: usize, end: usize, el: *jsx.JsxElement };
const HookRef = struct { pos: usize, depth: usize };

const FileInfo = struct {
    source: Source,
    fns: std.ArrayList(FnDecl) = .empty,
    consts: std.ArrayList(ConstDecl) = .empty,
    sites: std.ArrayList(Site) = .empty,
    hooks: std.ArrayList(HookRef) = .empty,

    fn hasConst(self: *const FileInfo, name: []const u8) bool {
        for (self.consts.items) |c| if (std.mem.eql(u8, c.name, name)) return true;
        return false;
    }

    fn fnNamed(self: *const FileInfo, name: []const u8) ?*const FnDecl {
        for (self.fns.items) |*f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }
};

const Found = struct { file: usize, decl: *const FnDecl };

const Project = struct {
    arena: std.mem.Allocator,
    files: []FileInfo,
    diags: std.ArrayList(Diagnostic) = .empty,
    exposed: std.StringArrayHashMapUnmanaged(Exposed) = .empty,

    fn diag(self: *Project, file: usize, pos: usize, code: []const u8, msg: []const u8) !void {
        const src = self.files[file].source.src;
        const loc = jsx.JsxParser.locAt(src, pos);
        // The same problem found twice (a name read in two places is reported at each)
        for (self.diags.items) |d| {
            if (d.line == loc.line and d.col == loc.col and std.mem.eql(u8, d.file, self.files[file].source.path) and std.mem.eql(u8, d.message, msg)) return;
        }
        try self.diags.append(self.arena, .{ .file = self.files[file].source.path, .line = loc.line, .col = loc.col, .severity = .err, .code = code, .message = msg });
    }

    fn diagFmt(self: *Project, file: usize, pos: usize, code: []const u8, comptime fmt: []const u8, args: anytype) !void {
        return self.diag(file, pos, code, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    /// A component (a `pub fn` returning a node) of the project by name: this file's first.
    fn findComponent(self: *const Project, from: usize, name: []const u8) ?Found {
        if (self.files[from].fnNamed(name)) |d| if (d.returnsNode()) return .{ .file = from, .decl = d };
        for (self.files, 0..) |*f, i| {
            if (f.fnNamed(name)) |d| if (d.is_pub and d.returnsNode()) return .{ .file = i, .decl = d };
        }
        return null;
    }

    /// A server function (a function not returning a node) by name: this file's first, else a `pub` one of another file.
    fn findServerFn(self: *const Project, from: usize, name: []const u8) ?Found {
        if (self.files[from].fnNamed(name)) |d| if (!d.returnsNode()) return .{ .file = from, .decl = d };
        for (self.files, 0..) |*f, i| {
            if (i == from) continue;
            if (f.fnNamed(name)) |d| if (d.is_pub and !d.returnsNode()) return .{ .file = i, .decl = d };
        }
        return null;
    }

    fn expose(self: *Project, from: usize, pos: usize, name: []const u8) !void {
        const found = self.findServerFn(from, name) orelse return;
        if (!found.decl.is_pub) {
            return self.diagFmt(from, pos, code_structure, "'{s}' is called from the browser, so it must be a pub fn (pub functions are what the browser may call)", .{name});
        }
        if (self.exposed.get(name)) |prev| {
            if (prev.file != found.file) return self.diagFmt(from, pos, code_structure, "two files have a server function named '{s}': browser calls go by name, so rename one", .{name});
            return;
        }
        try self.exposed.put(self.arena, name, .{ .name = name, .file = found.file, .decl = found.decl.* });
    }
};

/// Translates the project's `.lynz` files. Everything lives in `arena`.
pub fn generate(arena: std.mem.Allocator, sources: []const Source) !Result {
    const files = try arena.alloc(FileInfo, sources.len);
    for (sources, 0..) |s, i| files[i] = .{ .source = s };
    var p: Project = .{ .arena = arena, .files = files };
    for (files) |*f| try skeleton(arena, f);

    const out = try arena.alloc(GenFile, sources.len);
    for (files, 0..) |*f, i| {
        var fg: FileGen = .{ .p = &p, .file = i, .src = f.source.src };
        out[i] = try fg.run();
    }
    return .{ .files = out, .rpcs = p.exposed.values(), .diagnostics = p.diags.items };
}

/// One Zig expression of browser code as the JavaScript it becomes, on its own (no state, props or server
/// functions): for tests of the translation.
pub fn exprToJs(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    const Unknown = struct {
        fn lookup(_: *anyopaque, _: []const u8) zx.NameKind {
            return .unknown;
        }
    };
    var ctx: u8 = 0;
    var em = zx.Emitter.init(arena, src, .{ .ctx = &ctx, .lookup = Unknown.lookup });
    var parser = zx.Parser.init(arena, src, 0, src.len);
    const e = parser.parseExpr() catch return error.Unsupported;
    if (!parser.atEnd()) return error.Unsupported;
    try em.expr(e);
    return em.out.items;
}

/// `pages/index.lynz` as the generated file: `pages/index.zig`.
pub fn zigPathFor(arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
    const stem = if (std.mem.endsWith(u8, rel, ".lynz")) rel[0 .. rel.len - 5] else rel;
    return std.fmt.allocPrint(arena, "{s}.zig", .{stem});
}

// ---------------------------------------------------------------------------------------------------------------------
// The file's outline: functions, constants, markup and hooks

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn identEnd(src: []const u8, i: usize) usize {
    var j = i;
    while (j < src.len and isIdentChar(src[j])) j += 1;
    return j;
}

fn wordAt(src: []const u8, i: usize) []const u8 {
    if (i >= src.len or !(std.ascii.isAlphabetic(src[i]) or src[i] == '_')) return "";
    return src[i..identEnd(src, i)];
}

fn skipWs(src: []const u8, i: usize) usize {
    var j = i;
    while (j < src.len and std.ascii.isWhitespace(src[j])) j += 1;
    return j;
}

fn lineEnd(src: []const u8, i: usize) usize {
    var j = i;
    while (j < src.len and src[j] != '\n') j += 1;
    return j;
}

/// Past a "..." or '...' literal starting at i (not past the end of its line).
fn skipQuoted(src: []const u8, i: usize) usize {
    const q = src[i];
    var j = i + 1;
    while (j < src.len and src[j] != q and src[j] != '\n') {
        j += if (src[j] == '\\') 2 else 1;
    }
    return @min(src.len, j + 1);
}

/// The index of the ')' matching the '(' at i.
fn matchParen(src: []const u8, i: usize) ?usize {
    var depth: usize = 0;
    var j = i;
    while (j < src.len) {
        const c = src[j];
        if (c == '"' or c == '\'') {
            j = skipQuoted(src, j);
            continue;
        }
        if (c == '(') depth += 1;
        if (c == ')') {
            depth -= 1;
            if (depth == 0) return j;
        }
        j += 1;
    }
    return null;
}

fn parseParams(arena: std.mem.Allocator, raw: []const u8) ![]const Param {
    var list: std.ArrayList(Param) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= raw.len) : (i += 1) {
        const c: u8 = if (i < raw.len) raw[i] else ',';
        switch (c) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => if (depth == 0) {
                var part = std.mem.trim(u8, raw[start..i], " \t\r\n");
                start = i + 1;
                if (part.len == 0) continue;
                for ([_][]const u8{ "comptime ", "noalias " }) |kw| {
                    if (std.mem.startsWith(u8, part, kw)) part = std.mem.trimStart(u8, part[kw.len..], " ");
                }
                const colon = std.mem.indexOfScalar(u8, part, ':') orelse continue;
                try list.append(arena, .{
                    .name = std.mem.trim(u8, part[0..colon], " \t\r\n"),
                    .type_src = std.mem.trim(u8, part[colon + 1 ..], " \t\r\n"),
                });
            },
            else => {},
        }
    }
    return list.items;
}

fn skeleton(arena: std.mem.Allocator, fi: *FileInfo) !void {
    const src = fi.source.src;
    var i: usize = 0;
    var depth: usize = 0;
    var open_fn: ?usize = null;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = lineEnd(src, i);
            continue;
        }
        if (c == '\\' and i + 1 < src.len and src[i + 1] == '\\') {
            i = lineEnd(src, i);
            continue;
        }
        if (c == '"' or c == '\'') {
            i = skipQuoted(src, i);
            continue;
        }
        if (c == '<' and jsx.looksLikeJsxStart(src, i)) {
            var jp = jsx.JsxParser.init(arena, src, i, fi.source.path);
            if (jp.parseElement()) |el| {
                try fi.sites.append(arena, .{ .start = i, .end = el.end_offset, .el = el });
                i = el.end_offset;
            } else |_| i += 1; // the compiler reports it (LYNZ001)
            continue;
        }
        if (c == '{') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == '}') {
            depth -|= 1;
            i += 1;
            if (depth == 0) if (open_fn) |f| {
                fi.fns.items[f].body_end = i;
                open_fn = null;
            };
            continue;
        }
        if ((std.ascii.isAlphabetic(c) or c == '_') and (i == 0 or (!isIdentChar(src[i - 1]) and src[i - 1] != '.' and src[i - 1] != '@'))) {
            const w_end = identEnd(src, i);
            if (depth == 0) {
                if (try declAt(arena, fi, i, &open_fn)) |next| {
                    i = next;
                    continue;
                }
            } else if (std.mem.eql(u8, src[i..w_end], "lyn") and w_end < src.len and src[w_end] == '.') {
                try fi.hooks.append(arena, .{ .pos = i, .depth = depth });
            }
            i = w_end;
            continue;
        }
        i += 1;
    }
}

fn declAt(arena: std.mem.Allocator, fi: *FileInfo, start: usize, open_fn: *?usize) !?usize {
    const src = fi.source.src;
    var i = start;
    var w = wordAt(src, i);
    var is_pub = false;
    if (std.mem.eql(u8, w, "pub")) {
        is_pub = true;
        i = skipWs(src, i + w.len);
        w = wordAt(src, i);
    }
    while (std.mem.eql(u8, w, "export") or std.mem.eql(u8, w, "inline") or std.mem.eql(u8, w, "noinline") or std.mem.eql(u8, w, "extern")) {
        i = skipWs(src, i + w.len);
        w = wordAt(src, i);
    }
    if (std.mem.eql(u8, w, "fn")) {
        i = skipWs(src, i + 2);
        const name = wordAt(src, i);
        if (name.len == 0) return null;
        i = skipWs(src, i + name.len);
        if (i >= src.len or src[i] != '(') return null;
        const close = matchParen(src, i) orelse return null;
        const params = try parseParams(arena, src[i + 1 .. close]);
        var j = close + 1;
        const ret_start = j;
        while (j < src.len and src[j] != '{' and src[j] != ';') j += 1;
        if (j >= src.len or src[j] == ';') return j;
        try fi.fns.append(arena, .{
            .name = name,
            .is_pub = is_pub,
            .params = params,
            .ret = std.mem.trim(u8, src[ret_start..j], " \t\r\n"),
            .line = jsx.JsxParser.locAt(src, start).line,
            .start = start,
            .body_start = j,
            .body_end = j,
        });
        open_fn.* = fi.fns.items.len - 1;
        return j; // the body's '{' is counted by the caller
    }
    if (std.mem.eql(u8, w, "const") or std.mem.eql(u8, w, "var")) {
        i = skipWs(src, i + w.len);
        const name = wordAt(src, i);
        if (name.len == 0) return null;
        var j = skipWs(src, i + name.len);
        if (j < src.len and src[j] == ':') {
            while (j < src.len and src[j] != '=' and src[j] != ';') j += 1;
        }
        var is_type = false;
        if (j < src.len and src[j] == '=') {
            const v = skipWs(src, j + 1);
            for ([_][]const u8{ "struct", "enum", "union", "opaque", "error", "packed", "extern", "@import", "@This", "@Type", "@Tuple", "std.", "lyn." }) |k| {
                if (std.mem.startsWith(u8, src[v..], k)) is_type = true;
            }
        }
        try fi.consts.append(arena, .{ .name = name, .is_type = is_type });
        return i + name.len;
    }
    return null;
}

// ---------------------------------------------------------------------------------------------------------------------
// Text

/// A Zig string literal of s.
pub fn appendZigString(arena: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(arena, '"');
    for (s) |c| switch (c) {
        '\\' => try out.appendSlice(arena, "\\\\"),
        '"' => try out.appendSlice(arena, "\\\""),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        0...8, 11, 12, 14...31, 127 => try out.print(arena, "\\x{x:0>2}", .{c}),
        else => try out.append(arena, c),
    };
    try out.append(arena, '"');
}

const entities = [_]struct { name: []const u8, cp: u21 }{
    .{ .name = "amp", .cp = '&' },      .{ .name = "lt", .cp = '<' },         .{ .name = "gt", .cp = '>' },
    .{ .name = "quot", .cp = '"' },     .{ .name = "apos", .cp = '\'' },      .{ .name = "nbsp", .cp = 0xA0 },
    .{ .name = "copy", .cp = 0xA9 },    .{ .name = "reg", .cp = 0xAE },       .{ .name = "trade", .cp = 0x2122 },
    .{ .name = "mdash", .cp = 0x2014 }, .{ .name = "ndash", .cp = 0x2013 },   .{ .name = "hellip", .cp = 0x2026 },
    .{ .name = "middot", .cp = 0xB7 },  .{ .name = "bull", .cp = 0x2022 },    .{ .name = "rarr", .cp = 0x2192 },
    .{ .name = "larr", .cp = 0x2190 },  .{ .name = "uarr", .cp = 0x2191 },    .{ .name = "darr", .cp = 0x2193 },
    .{ .name = "times", .cp = 0xD7 },   .{ .name = "divide", .cp = 0xF7 },    .{ .name = "laquo", .cp = 0xAB },
    .{ .name = "raquo", .cp = 0xBB },   .{ .name = "deg", .cp = 0xB0 },       .{ .name = "euro", .cp = 0x20AC },
    .{ .name = "pound", .cp = 0xA3 },   .{ .name = "yen", .cp = 0xA5 },       .{ .name = "cent", .cp = 0xA2 },
    .{ .name = "sect", .cp = 0xA7 },    .{ .name = "para", .cp = 0xB6 },      .{ .name = "lsquo", .cp = 0x2018 },
    .{ .name = "rsquo", .cp = 0x2019 }, .{ .name = "ldquo", .cp = 0x201C },   .{ .name = "rdquo", .cp = 0x201D },
    .{ .name = "check", .cp = 0x2713 }, .{ .name = "hearts", .cp = 0x2665 },  .{ .name = "star", .cp = 0x2606 },
    .{ .name = "plusmn", .cp = 0xB1 },  .{ .name = "frac12", .cp = 0xBD },    .{ .name = "shy", .cp = 0xAD },
};

/// Markup text with its character references (`&amp;`, `&#169;`, `&#x2014;`) as the characters they stand for,
/// as the browser reads them: the server escapes text when it writes it, so `&amp;` written in a component shows `&`.
pub fn decodeEntities(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i + 1, ';')) |semi| if (semi - i <= 12) {
            const name = s[i + 1 .. semi];
            var cp: ?u21 = null;
            if (name.len > 1 and name[0] == '#') {
                const n = if (name[1] == 'x' or name[1] == 'X') std.fmt.parseInt(u21, name[2..], 16) catch null else std.fmt.parseInt(u21, name[1..], 10) catch null;
                if (n) |v| if (v != 0 and v <= 0x10FFFF and !(v >= 0xD800 and v <= 0xDFFF)) {
                    cp = v;
                };
            } else for (entities) |e| if (std.mem.eql(u8, e.name, name)) {
                cp = e.cp;
            };
            if (cp) |v| {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(v, &buf) catch unreachable;
                try out.appendSlice(arena, buf[0..len]);
                i = semi + 1;
                continue;
            }
        };
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// Text between tags as JSX reads it: text on one line as it is; across lines, each line trimmed, empty lines dropped,
/// the rest joined with one space.
pub fn jsxText(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\n') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    var idx: usize = 0;
    const count = std.mem.count(u8, raw, "\n") + 1;
    while (lines.next()) |line_raw| : (idx += 1) {
        var line = std.mem.trimEnd(u8, line_raw, "\r");
        if (idx != 0) line = std.mem.trimStart(u8, line, " \t");
        if (idx != count - 1) line = std.mem.trimEnd(u8, line, " \t");
        if (line.len == 0) continue;
        if (!first) try out.append(arena, ' ');
        try out.appendSlice(arena, line);
        first = false;
    }
    return out.items;
}

fn containsWord(hay: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, hay, from, word)) |at| {
        from = at + 1;
        if (at > 0 and (isIdentChar(hay[at - 1]) or hay[at - 1] == '.' or hay[at - 1] == '@')) continue;
        const end = at + word.len;
        if (end < hay.len and isIdentChar(hay[end])) continue;
        return true;
    }
    return false;
}

fn eventName(arena: std.mem.Allocator, attr: []const u8) ![]const u8 {
    const raw = attr[2..];
    if (std.mem.eql(u8, raw, "DoubleClick")) return "dblclick";
    const lower = try arena.alloc(u8, raw.len);
    for (raw, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    return lower;
}

/// Whether the markup at `pos` is what the function returns: `return (<div>...`.
fn isReturned(src: []const u8, pos: usize) bool {
    var i = pos;
    while (i > 0 and (std.ascii.isWhitespace(src[i - 1]) or src[i - 1] == '(')) i -= 1;
    return i >= 6 and std.mem.eql(u8, src[i - 6 .. i], "return") and (i == 6 or !isIdentChar(src[i - 7]));
}

fn relImport(arena: std.mem.Allocator, from_rel: []const u8, to_rel: []const u8) ![]const u8 {
    const from_dir = std.fs.path.dirnamePosix(from_rel) orelse "";
    var up: usize = 0;
    var it = std.mem.splitScalar(u8, from_dir, '/');
    while (it.next()) |seg| {
        if (seg.len > 0) up += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < up) : (k += 1) try out.appendSlice(arena, "../");
    try out.appendSlice(arena, to_rel);
    return out.items;
}

// ---------------------------------------------------------------------------------------------------------------------
// Files

const Edit = struct { start: usize, end: usize, text: []const u8, data_of: ?usize = null };

const FileGen = struct {
    p: *Project,
    file: usize,
    src: []const u8,
    edits: std.ArrayList(Edit) = .empty,
    tail: std.ArrayList(u8) = .empty,
    imports: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    label_seq: usize = 0,
    islands: usize = 0,

    fn info(self: *FileGen) *FileInfo {
        return &self.p.files[self.file];
    }

    fn arena(self: *FileGen) std.mem.Allocator {
        return self.p.arena;
    }

    fn run(self: *FileGen) !GenFile {
        const fi = self.info();
        const a = self.arena();

        // Markup and hooks inside functions
        const in_fn = try a.alloc(bool, fi.sites.items.len);
        @memset(in_fn, false);
        for (fi.fns.items) |*fd| {
            var cg: CompGen = .{ .fg = self, .fd = fd };
            try cg.run(in_fn);
        }
        // Markup outside functions: plain nodes
        for (fi.sites.items, 0..) |site, i| {
            if (in_fn[i]) continue;
            var cg: CompGen = .{ .fg = self, .fd = null };
            var out: std.ArrayList(u8) = .empty;
            cg.zigNode(&out, site.el, .static) catch |err| switch (err) {
                error.Reported => continue,
                else => return err,
            };
            try self.replaceSite(site, out.items, null);
        }

        // @import("x.lynz") → the generated file
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, self.src, from, "@import(\"")) |at| {
            from = at + 9;
            const close = std.mem.indexOfScalarPos(u8, self.src, from, '"') orelse break;
            if (std.mem.endsWith(u8, self.src[from..close], ".lynz")) {
                try self.edits.append(a, .{ .start = close - 5, .end = close, .text = ".zig" });
            }
        }

        // The file, with the edits
        std.mem.sort(Edit, self.edits.items, {}, struct {
            fn lt(_: void, x: Edit, y: Edit) bool {
                return x.start < y.start;
            }
        }.lt);
        var code: std.ArrayList(u8) = .empty;
        var cursor: usize = 0;
        for (self.edits.items) |e| {
            if (e.start < cursor) continue; // inside an edit already made
            try code.appendSlice(a, self.src[cursor..e.start]);
            try code.appendSlice(a, e.text);
            cursor = e.end;
        }
        try code.appendSlice(a, self.src[cursor..]);
        // At the end, so line N here is line N of the .lynz file (Zig's errors point at the right line)
        try code.print(a, "\n// Generated by lynz from {s}: edit that file, not this one.\n", .{fi.source.rel});
        if (!fi.hasConst("lyn")) try code.appendSlice(a, "const lyn = @import(\"lyn\");\n");
        for (self.imports.keys(), self.imports.values()) |name, path| {
            try code.print(a, "const {s} = @import(\"{s}\").{s};\n", .{ name, path, name });
        }
        try code.appendSlice(a, self.tail.items);
        return .{ .rel_zig = try zigPathFor(a, fi.source.rel), .code = code.items, .fns = fi.fns.items, .islands = self.islands };
    }

    fn replaceSite(self: *FileGen, site: Site, text: []const u8, data_of: ?usize) !void {
        const a = self.arena();
        var t: std.ArrayList(u8) = .empty;
        try t.appendSlice(a, text);
        // As many lines as the markup had, so what follows stays on its line
        const lines = std.mem.count(u8, self.src[site.start..site.end], "\n");
        try t.appendNTimes(a, '\n', lines);
        try self.edits.append(a, .{ .start = site.start, .end = site.end, .text = t.items, .data_of = data_of });
    }

    fn label(self: *FileGen) usize {
        self.label_seq += 1;
        return self.label_seq;
    }

    /// The name `name` of file `target` usable in this file (an import is added when it is another file's).
    fn importName(self: *FileGen, target: usize, name: []const u8) ![]const u8 {
        if (target == self.file) return name;
        const fi = self.info();
        if (fi.hasConst(name)) return name;
        if (!self.imports.contains(name)) {
            const to = try zigPathFor(self.arena(), self.p.files[target].source.rel);
            try self.imports.put(self.arena(), name, try relImport(self.arena(), fi.source.rel, to));
        }
        return name;
    }
};

// ---------------------------------------------------------------------------------------------------------------------
// Functions and components

const StateKind = enum { state, context, live, live_channel };

const StateVar = struct {
    name: []const u8,
    kind: StateKind,
    key: []const u8 = "",
    live_channels: []const []const u8 = &.{},
    live_rpc: []const u8 = "",
    live_args: []const []const u8 = &.{},
};

const Mode = enum {
    /// Plain markup: what isn't an island
    static,
    /// Markup of an island: what changes with state is marked for the browser
    island,
    /// The server's first rendering of markup the browser renders again (a block)
    block_server,
};

const Err = error{ Reported, OutOfMemory };

const CompGen = struct {
    fg: *FileGen,
    fd: ?*const FnDecl,
    states: std.ArrayList(StateVar) = .empty,
    locals: std.StringArrayHashMapUnmanaged(void) = .empty,
    interactive: bool = false,
    em: zx.Emitter = undefined,
    el_seq: u32 = 0,
    slot_seq: u32 = 0,
    events: std.ArrayList(u8) = .empty,
    texts: std.ArrayList(u8) = .empty,
    attrs: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(u8) = .empty,
    first_edit: usize = 0,
    returned: bool = false,

    fn alloc(self: *CompGen) std.mem.Allocator {
        return self.fg.arena();
    }

    fn source(self: *CompGen) []const u8 {
        return self.fg.src;
    }

    fn fail(self: *CompGen, pos: usize, code: []const u8, msg: []const u8) Err {
        try self.fg.p.diag(self.fg.file, pos, code, msg);
        return error.Reported;
    }

    fn failFmt(self: *CompGen, pos: usize, code: []const u8, comptime fmt: []const u8, args: anytype) Err {
        return self.fail(pos, code, try std.fmt.allocPrint(self.alloc(), fmt, args));
    }

    fn offsetOf(self: *CompGen, s: []const u8) usize {
        return @intFromPtr(s.ptr) - @intFromPtr(self.source().ptr);
    }

    fn run(self: *CompGen, in_fn: []bool) !void {
        const fd = self.fd.?;
        const fi = self.fg.info();
        if (fd.body_end <= fd.body_start + 1) return;
        try self.findHooks();
        self.interactive = fd.returnsNode() and (self.states.items.len > 0 or zx.hasHandlerAttr(self.source(), fd.body_start, fd.body_end));
        self.em = zx.Emitter.init(self.alloc(), self.source(), .{ .ctx = self, .lookup = lookup });
        self.em.jsx_hook = .{ .ctx = self, .emit = jsxHook };
        try self.findLocals(fi);
        self.first_edit = self.fg.edits.items.len;

        const edit_mark = self.fg.edits.items.len;
        for (fi.sites.items, 0..) |site, i| {
            if (site.start < fd.body_start or site.start >= fd.body_end) continue;
            in_fn[i] = true;
            var out: std.ArrayList(u8) = .empty;
            const root = self.interactive and isReturned(self.source(), site.start);
            if (root) {
                if (site.el.is_fragment or site.el.is_component) {
                    _ = self.fail(site.start, code_structure, "a component with state or event handlers returns one element: wrap this in a <div> (the browser needs an element to attach to)") catch {};
                    continue;
                }
                self.returned = true;
                try out.print(self.alloc(), "lyn.lynz.island(&__lynz_isl_{s}, @@LYNZ_DATA@@, ", .{fd.name});
            }
            self.zigNode(&out, site.el, if (self.interactive) .island else .static) catch |err| switch (err) {
                error.Reported => continue,
                else => return err,
            };
            if (root) try out.append(self.alloc(), ')');
            try self.fg.replaceSite(site, out.items, if (root) @as(usize, 1) else null);
        }
        if (!self.interactive) return;
        if (!self.returned) {
            _ = self.fail(fd.start, code_structure, "a component with state or event handlers must return its markup: return (<div>...</div>);") catch {};
            return;
        }
        try self.finishIsland(edit_mark);
    }

    // --- hooks

    fn findHooks(self: *CompGen) !void {
        const fd = self.fd.?;
        const fi = self.fg.info();
        const src = self.source();
        for (fi.hooks.items) |h| {
            if (h.pos <= fd.body_start or h.pos >= fd.body_end) continue;
            const after = src[h.pos + 4 ..];
            const kind: ?StateKind = if (std.mem.startsWith(u8, after, "state("))
                .state
            else if (std.mem.startsWith(u8, after, "context("))
                .context
            else if (std.mem.startsWith(u8, after, "liveChannel("))
                .live_channel
            else if (std.mem.startsWith(u8, after, "live("))
                .live
            else
                null;
            if (std.mem.startsWith(u8, after, "call(")) {
                _ = self.fail(h.pos, code_structure, call_unsupported) catch {};
                continue;
            }
            const k = kind orelse continue;
            if (h.depth != 1) continue; // LYNZ003, reported by the compiler
            if (!fd.returnsNode()) {
                _ = self.fail(h.pos, code_structure, "lyn.state and the other hooks belong in a component (a function that returns lyn.Node)") catch {};
                continue;
            }
            self.hook(h.pos, k) catch |err| switch (err) {
                error.Reported => continue,
                else => return err,
            };
        }
    }

    fn hook(self: *CompGen, pos: usize, kind: StateKind) Err!void {
        const src = self.source();
        const a = self.alloc();
        // var name = lyn.state(...);  /  const name: T = lyn.state(...);
        var s = pos;
        while (s > 0 and src[s - 1] != ';' and src[s - 1] != '{' and src[s - 1] != '}') s -= 1;
        // Comment lines before the statement aren't part of it
        while (true) {
            while (s < pos and std.ascii.isWhitespace(src[s])) s += 1;
            if (!std.mem.startsWith(u8, src[s..pos], "//")) break;
            s = (std.mem.indexOfScalarPos(u8, src[0..pos], s, '\n') orelse pos) + 1;
            if (s > pos) s = pos;
        }
        const head = std.mem.trim(u8, src[s..pos], " \t\r\n");
        const usage = "write it as var name = lyn.state(value);";
        if (!std.mem.endsWith(u8, head, "=")) return self.fail(pos, code_structure, usage);
        var rest: []const u8 = undefined;
        if (std.mem.startsWith(u8, head, "var ")) rest = head[4..] else if (std.mem.startsWith(u8, head, "const ")) rest = head[6..] else return self.fail(pos, code_structure, usage);
        rest = std.mem.trimStart(u8, rest, " \t");
        const name = wordAt(rest, 0);
        if (name.len == 0) return self.fail(pos, code_structure, usage);

        var parser = zx.Parser.init(a, src, pos, self.fd.?.body_end);
        const call = parser.parseExpr() catch return self.fail(parser.err_pos, code_structure, parser.err_msg);
        if (call.kind != .call) return self.fail(pos, code_structure, usage);
        const args = call.kind.call.args;
        var semi = skipWs(src, call.end);
        if (semi >= src.len or src[semi] != ';') return self.fail(call.end, code_structure, "expected ';' after the hook");
        semi += 1;

        var sv: StateVar = .{ .name = name, .kind = kind };
        switch (kind) {
            .state => {
                if (args.len != 1) return self.fail(pos, code_structure, "lyn.state takes the starting value: lyn.state(0)");
                try self.fg.edits.append(a, .{ .start = pos, .end = pos + "lyn.state".len, .text = "lyn.lynz.state" });
            },
            .context, .live_channel => {
                const what = if (kind == .context) "lyn.context(\"key\", value)" else "lyn.liveChannel(\"channel\", value)";
                if (args.len != 2 or args[0].kind != .string_lit) return self.failFmt(pos, code_structure, "write it as {s}", .{what});
                sv.key = (try zx.decodeString(a, args[0].kind.string_lit)) orelse return self.fail(args[0].start, code_structure, "this string can't be read");
                try self.fg.edits.append(a, .{ .start = pos, .end = args[1].start, .text = "lyn.lynz.state(" });
            },
            .live => {
                const usage_live = "write it as lyn.live(\"channel\", load(args)): the channel first, then the server function that gives the value (called again in the browser when the channel changes)";
                if (args.len != 2) return self.fail(pos, code_structure, usage_live);
                var channels: std.ArrayList([]const u8) = .empty;
                switch (args[0].kind) {
                    .string_lit => |lit| try channels.append(a, (try zx.decodeString(a, lit)) orelse return self.fail(args[0].start, code_structure, usage_live)),
                    .unary => |u| if (std.mem.eql(u8, u.op, "&") and u.operand.kind == .anon_list) {
                        for (u.operand.kind.anon_list) |item| {
                            if (item.kind != .string_lit) return self.fail(item.start, code_structure, usage_live);
                            try channels.append(a, (try zx.decodeString(a, item.kind.string_lit)) orelse return self.fail(item.start, code_structure, usage_live));
                        }
                    } else return self.fail(args[0].start, code_structure, usage_live),
                    else => return self.fail(args[0].start, code_structure, usage_live),
                }
                const fetch = args[1];
                if (fetch.kind != .call or fetch.kind.call.callee.kind != .ident) return self.fail(fetch.start, code_structure, usage_live);
                const fname = fetch.kind.call.callee.kind.ident;
                if (self.fg.p.findServerFn(self.fg.file, fname) == null) return self.failFmt(fetch.start, code_structure, "'{s}' is not a server function of this project (a pub fn that doesn't return lyn.Node)", .{fname});
                try self.fg.p.expose(self.fg.file, fetch.start, fname);
                var live_args: std.ArrayList([]const u8) = .empty;
                for (fetch.kind.call.args) |arg| try live_args.append(a, src[arg.start..arg.end]);
                sv.live_channels = channels.items;
                sv.live_rpc = fname;
                sv.live_args = live_args.items;
                try self.fg.edits.append(a, .{ .start = pos, .end = args[1].start, .text = "lyn.lynz.orNull(" });
            },
        }
        // A state is changed by the browser, not by this code: Zig would say it is never mutated
        try self.fg.edits.append(a, .{ .start = semi, .end = semi, .text = try std.fmt.allocPrint(a, " _ = &{s};", .{name}) });
        try self.states.append(a, sv);
    }

    fn findLocals(self: *CompGen, fi: *FileInfo) !void {
        const fd = self.fd.?;
        const src = self.source();
        var segs: std.ArrayList([2]usize) = .empty;
        var cursor = fd.body_start;
        for (fi.sites.items) |site| {
            if (site.start < fd.body_start or site.start >= fd.body_end) continue;
            try segs.append(self.alloc(), .{ cursor, site.start });
            cursor = site.end;
        }
        try segs.append(self.alloc(), .{ cursor, fd.body_end });
        for (segs.items) |seg| {
            var lex = zx.Lexer{ .src = src, .pos = seg[0], .limit = seg[1] };
            var prev_decl = false;
            while (true) {
                const t = lex.next();
                if (t.tag == .eof) break;
                const txt = src[t.start..t.end];
                if (prev_decl and t.tag == .ident) try self.locals.put(self.alloc(), txt, {});
                prev_decl = t.tag == .keyword and (std.mem.eql(u8, txt, "const") or std.mem.eql(u8, txt, "var"));
            }
        }
    }

    fn stateNamed(self: *const CompGen, name: []const u8) ?StateVar {
        for (self.states.items) |s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    fn lookup(ctx: *anyopaque, name: []const u8) zx.NameKind {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        if (self.stateNamed(name) != null) return .state;
        if (self.fd) |fd| if (fd.param(name) != null) return .server_value;
        if (self.locals.contains(name)) return .server_value;
        const p = self.fg.p;
        if (self.fg.info().fnNamed(name)) |f| return if (f.returnsNode()) .component else .server_fn;
        if (p.findServerFn(self.fg.file, name) != null) return .server_fn;
        if (p.findComponent(self.fg.file, name) != null) return .component;
        for (self.fg.info().consts.items) |c| if (std.mem.eql(u8, c.name, name)) return if (c.is_type) .namespace else .server_value;
        if (std.mem.eql(u8, name, "std") or std.mem.eql(u8, name, "lyn")) return .namespace;
        return .unknown;
    }

    /// Whether code src[start..end] reads state (so the browser keeps it up to date).
    fn readsState(self: *CompGen, start: usize, end: usize, has_markup: bool) bool {
        if (self.states.items.len == 0) return false;
        if (has_markup) {
            // Markup text can't be lexed as Zig: a word that is a state's name
            const text = self.source()[start..end];
            for (self.states.items) |s| if (containsWord(text, s.name)) return true;
            return false;
        }
        const Scan = struct {
            cg: *CompGen,
            found: bool = false,
            fn f(sc: *@This(), name: []const u8, _: usize) anyerror!void {
                if (sc.cg.stateNamed(name) != null) sc.found = true;
            }
        };
        var sc: Scan = .{ .cg = self };
        zx.scanNames(self.source(), start, end, &sc, Scan.f) catch return true;
        return sc.found;
    }

    // --- markup on the server

    fn w(self: *CompGen, out: *std.ArrayList(u8), s: []const u8) !void {
        try out.appendSlice(self.alloc(), s);
    }

    fn zigStr(self: *CompGen, out: *std.ArrayList(u8), s: []const u8) !void {
        try appendZigString(self.alloc(), out, s);
    }

    fn zigNode(self: *CompGen, out: *std.ArrayList(u8), el: *const jsx.JsxElement, mode: Mode) Err!void {
        if (el.is_fragment) {
            try self.w(out, "lyn.node.fragment(&.{");
            try self.zigChildren(out, el.children.items, mode);
            try self.w(out, "})");
            return;
        }
        if (el.is_component) return self.zigComponent(out, el, mode);
        const a = self.alloc();
        var attrs: std.ArrayList(u8) = .empty;
        var el_id: ?u32 = null;
        for (el.attrs.items) |at| {
            const pos = at.loc.offset;
            if (at.isEventHandler()) {
                switch (mode) {
                    .island => {
                        if (el_id == null) el_id = self.nextEl();
                        try self.addEvent(el_id.?, at);
                    },
                    .block_server => {},
                    .static => return self.fail(pos, code_structure, "event handlers belong in a component (a function that returns lyn.Node)"),
                }
                continue;
            }
            if (attrs.items.len > 0) try self.w(&attrs, ", ");
            switch (at.value) {
                .string_lit => |s| {
                    try self.w(&attrs, "lyn.Attr.str(");
                    try self.zigStr(&attrs, at.name);
                    try self.w(&attrs, ", ");
                    try self.zigStr(&attrs, try decodeEntities(a, s));
                    try self.w(&attrs, ")");
                },
                .bool_true => {
                    try self.w(&attrs, "lyn.Attr.boolean(");
                    try self.zigStr(&attrs, at.name);
                    try self.w(&attrs, ", true)");
                },
                .expr => |x| {
                    const start = self.offsetOf(x);
                    try self.checkServerCode(start, start + x.len);
                    if (mode == .island and self.readsState(start, start + x.len, false)) {
                        if (el_id == null) el_id = self.nextEl();
                        try self.addAttrBinding(el_id.?, at.name, x);
                    }
                    try self.w(&attrs, "lyn.lynz.attr(");
                    try self.zigStr(&attrs, at.name);
                    try self.w(&attrs, ", (");
                    try self.w(&attrs, x);
                    try self.w(&attrs, "))");
                },
            }
        }
        if (el_id) |id| {
            if (attrs.items.len > 0) try self.w(&attrs, ", ");
            try attrs.print(a, "lyn.Attr.str(\"data-pe-e\", \"{d}\")", .{id});
        }
        try self.w(out, "lyn.node.el(");
        try self.zigStr(out, el.tag);
        try self.w(out, ", &.{");
        try self.w(out, attrs.items);
        try self.w(out, "}, &.{");
        try self.zigChildren(out, el.children.items, mode);
        try self.w(out, "})");
    }

    fn zigChildren(self: *CompGen, out: *std.ArrayList(u8), children: []const jsx.JsxChild, mode: Mode) Err!void {
        var first = true;
        for (children) |ch| {
            var part: std.ArrayList(u8) = .empty;
            switch (ch) {
                .text => |t| {
                    const txt = try jsxText(self.alloc(), try decodeEntities(self.alloc(), t));
                    if (txt.len == 0) continue;
                    try self.w(&part, "lyn.node.text(");
                    try self.zigStr(&part, txt);
                    try self.w(&part, ")");
                },
                .element => |el| try self.zigNode(&part, el, mode),
                .expr => |x| try self.zigExprChild(&part, x, mode),
            }
            if (!first) try self.w(out, ", ");
            first = false;
            try self.w(out, part.items);
        }
    }

    fn parseWhole(self: *CompGen, start: usize, end: usize) ?*zx.Expr {
        var parser = zx.Parser.init(self.alloc(), self.source(), start, end);
        const e = parser.parseExpr() catch return null;
        if (!parser.atEnd()) return null;
        return e;
    }

    fn parseOrFail(self: *CompGen, start: usize, end: usize) Err!*zx.Expr {
        var parser = zx.Parser.init(self.alloc(), self.source(), start, end);
        const e = parser.parseExpr() catch {
            const msg = if (parser.err_msg.len > 0) parser.err_msg else "this can't be read";
            return self.failFmt(parser.err_pos, code_browser, "in browser code: {s}", .{msg});
        };
        if (!parser.atEnd()) return self.fail(parser.lex.pos, code_browser, "in browser code: unexpected code here");
        return e;
    }

    /// Markup is rendered on the server first: a browser helper (`lyn.sum(...)`, `formatNumber(...)`) isn't there.
    fn checkServerCode(self: *CompGen, start: usize, end: usize) Err!void {
        const src = self.source();
        var lex = zx.Lexer{ .src = src, .pos = start, .limit = end };
        var toks: [4]zx.Token = undefined;
        var n: usize = 0;
        while (true) {
            const t = lex.next();
            if (t.tag == .eof) break;
            if (n == toks.len) {
                std.mem.copyForwards(zx.Token, toks[0 .. toks.len - 1], toks[1..]);
                n -= 1;
            }
            toks[n] = t;
            n += 1;
            if (!(t.tag == .punct and std.mem.eql(u8, src[t.start..t.end], "("))) continue;
            if (n >= 2 and toks[n - 2].tag == .ident) {
                const name = src[toks[n - 2].start..toks[n - 2].end];
                const qualified = n >= 4 and toks[n - 4].tag == .ident and std.mem.eql(u8, src[toks[n - 4].start..toks[n - 4].end], "lyn") and
                    std.mem.eql(u8, src[toks[n - 3].start..toks[n - 3].end], ".");
                const after_dot = n >= 3 and std.mem.eql(u8, src[toks[n - 3].start..toks[n - 3].end], ".");
                const browser_only = if (qualified)
                    zx.Emitter.isLynHelper(name) and !std.mem.eql(u8, name, "map")
                else
                    !after_dot and zx.Emitter.isBareHelper(name) and self.fg.info().fnNamed(name) == null and !self.locals.contains(name);
                if (browser_only) return self.failFmt(toks[n - 2].start, code_structure, "{s}{s}(...) is a browser helper, and markup is rendered on the server first: compute the value in Zig (in the component, or a function of this file) and show that", .{ if (qualified) "lyn." else "", name });
            }
        }
    }

    fn zigExprChild(self: *CompGen, out: *std.ArrayList(u8), x: []const u8, mode: Mode) Err!void {
        const start = self.offsetOf(x);
        const end = start + x.len;
        try self.checkServerCode(start, end);
        const parsed = self.parseWhole(start, end);
        const has_markup = if (parsed) |e| containsJsx(e) else false;
        if (parsed == null and std.mem.indexOfScalar(u8, x, '<') != null and std.mem.indexOf(u8, x, "=>") != null) {
            // Markup in code the parser can't read: say why rather than give Zig the markup
            _ = try self.parseOrFail(start, end);
        }
        if (has_markup) {
            const e = parsed.?;
            if (mode == .island and (self.readsState(start, end, true) or zx.hasHandlerAttr(self.source(), start, end))) {
                const n = self.nextSlot();
                try self.addBlock(n, e);
                try out.print(self.alloc(), "lyn.lynz.block({d}, ", .{n});
                try self.zigMarkup(out, e, .block_server);
                try self.w(out, ")");
                return;
            }
            return self.zigMarkup(out, e, if (mode == .island) .static else mode);
        }
        if (mode == .island and self.readsState(start, end, false)) {
            const e = parsed orelse try self.parseOrFail(start, end);
            const n = self.nextSlot();
            try self.addText(n, e);
            try out.print(self.alloc(), "lyn.lynz.textSlot({d}, (", .{n});
            try self.w(out, x);
            try self.w(out, "))");
            return;
        }
        try self.w(out, "lyn.lynz.child((");
        try self.w(out, x);
        try self.w(out, "))");
    }

    fn zigMarkup(self: *CompGen, out: *std.ArrayList(u8), e: *const zx.Expr, mode: Mode) Err!void {
        const src = self.source();
        switch (e.kind) {
            .jsx => |el| return self.zigNode(out, el, mode),
            .paren => |inner| return self.zigMarkup(out, inner, mode),
            .null_lit => return self.w(out, "lyn.node.empty()"),
            .if_expr => |f| {
                try self.w(out, "(if (");
                try self.w(out, src[f.cond.start..f.cond.end]);
                try self.w(out, ")");
                if (f.capture) |cap| try out.print(self.alloc(), " |{s}|", .{if (containsWord(src[f.then.start..f.then.end], cap)) cap else "_"});
                try self.w(out, " ");
                try self.zigMarkup(out, f.then, mode);
                try self.w(out, " else ");
                if (f.otherwise) |o| try self.zigMarkup(out, o, mode) else try self.w(out, "lyn.node.empty()");
                try self.w(out, ")");
                return;
            },
            .call => |c| if (isPath(c.callee, "lyn.map") and containsJsx(e)) {
                if (c.args.len != 2 or c.args[1].kind != .lambda) return self.fail(e.start, code_structure, "write a list of markup as lyn.map(items, (item) => <li>...</li>)");
                const lam = c.args[1].kind.lambda;
                const body = lam.body_expr orelse return self.fail(c.args[1].start, code_structure, "the function of lyn.map returns its markup: (item) => <li>...</li>, without { }");
                if (lam.params.len == 0 or lam.params.len > 2) return self.fail(c.args[1].start, code_structure, "the function of lyn.map takes the item, and its index if you want it: (item, i) => ...");
                const n = self.fg.label();
                const body_src = src[body.start..body.end];
                const item = if (containsWord(body_src, lam.params[0])) lam.params[0] else "_";
                try out.print(self.alloc(), "(__lynz_b{d}: {{ var __lynz_l{d}: lyn.lynz.List = .{{}}; for (", .{ n, n });
                try self.w(out, src[c.args[0].start..c.args[0].end]);
                if (lam.params.len == 2) {
                    const idx = if (containsWord(body_src, lam.params[1])) lam.params[1] else "_";
                    try out.print(self.alloc(), ", 0..) |{s}, {s}| {{ __lynz_l{d}.add(", .{ item, idx, n });
                } else {
                    try out.print(self.alloc(), ") |{s}| {{ __lynz_l{d}.add(", .{ item, n });
                }
                try self.zigMarkup(out, body, mode);
                try out.print(self.alloc(), "); }} break :__lynz_b{d} __lynz_l{d}.done(); }})", .{ n, n });
                return;
            },
            else => {},
        }
        if (containsJsx(e)) return self.fail(e.start, code_structure, "markup in code can be in lyn.map(items, (item) => <li>...</li>), in if (cond) <p>...</p> else <p>...</p>, or on its own");
        try self.w(out, "lyn.lynz.child((");
        try self.w(out, src[e.start..e.end]);
        try self.w(out, "))");
    }

    fn zigComponent(self: *CompGen, out: *std.ArrayList(u8), el: *const jsx.JsxElement, mode: Mode) Err!void {
        const a = self.alloc();
        const pos = el.start_loc.offset;
        if (mode == .block_server) return self.failFmt(pos, code_structure, "<{s}> is in markup the browser renders again (a lyn.map or if that reads state or has event handlers), where components can't be: write its markup here, or give the component its own state", .{el.tag});
        const dot = std.mem.lastIndexOfScalar(u8, el.tag, '.');
        const short = if (dot) |d| el.tag[d + 1 ..] else el.tag;
        const found = self.fg.p.findComponent(self.fg.file, short) orelse
            return self.failFmt(pos, code_structure, "<{s}> is not a component of this project: a component is a pub fn that returns lyn.Node", .{el.tag});
        const callee = if (dot != null) el.tag else try self.fg.importName(found.file, short);
        const decl = found.decl;

        var permission: ?[]const u8 = null;
        for (el.attrs.items) |at| {
            if (std.mem.eql(u8, at.name, "permission") or std.mem.eql(u8, at.name, "key")) {
                if (std.mem.eql(u8, at.name, "permission")) {
                    if (at.value != .string_lit) return self.fail(at.loc.offset, code_structure, "permission on a component is a key: permission=\"billing.view\"");
                    permission = at.value.string_lit;
                }
                continue;
            }
            if (at.isEventHandler()) return self.failFmt(at.loc.offset, code_structure, "passing an event handler to <{s}> is not supported: put the handler on an element of this component, or give <{s}> its own handler", .{ el.tag, el.tag });
            if (decl.param(at.name) == null) return self.failFmt(at.loc.offset, code_structure, "<{s}> has no parameter '{s}'", .{ el.tag, at.name });
            if (mode == .island and at.value == .expr) {
                const x = at.value.expr;
                const start = self.offsetOf(x);
                if (self.readsState(start, start + x.len, false)) return self.failFmt(at.loc.offset, code_structure, "what is passed to <{s}> can't depend on state (the server renders it once): show the value in this component, or give <{s}> its own lyn.state", .{ el.tag, el.tag });
            }
        }
        const has_children = el.children.items.len > 0;
        if (has_children and decl.param("children") == null) return self.failFmt(pos, code_structure, "<{s}> has content but no children: lyn.Node parameter to put it in", .{el.tag});

        var call: std.ArrayList(u8) = .empty;
        try call.print(a, "{s}(", .{callee});
        for (decl.params, 0..) |prm, i| {
            if (i > 0) try self.w(&call, ", ");
            if (std.mem.eql(u8, prm.name, "children")) {
                try self.w(&call, "lyn.node.fragment(&.{");
                try self.zigChildren(&call, el.children.items, mode);
                try self.w(&call, "})");
                continue;
            }
            const at = el.getAttr(prm.name) orelse {
                if (prm.type_src.len > 0 and prm.type_src[0] == '?') {
                    try self.w(&call, "null");
                    continue;
                }
                return self.failFmt(pos, code_structure, "<{s}> needs {s}={{...}}", .{ el.tag, prm.name });
            };
            switch (at.value) {
                .string_lit => |s| try self.zigStr(&call, try decodeEntities(a, s)),
                .bool_true => try self.w(&call, "true"),
                .expr => |x| {
                    try self.w(&call, "(");
                    try self.w(&call, x);
                    try self.w(&call, ")");
                },
            }
        }
        try self.w(&call, ")");
        if (decl.returnsError()) {
            const inner = call.items;
            call = .empty;
            if (self.fd != null and self.fd.?.returnsError()) {
                try call.print(a, "(try {s})", .{inner});
            } else {
                try call.print(a, "({s} catch |err| lyn.lynz.failed(\"{s}\", err))", .{ inner, short });
            }
        }
        if (permission) |perm| {
            try self.w(out, "lyn.node.gated(");
            try self.zigStr(out, perm);
            try self.w(out, ", ");
            try self.w(out, call.items);
            try self.w(out, ")");
        } else try self.w(out, call.items);
    }

    // --- the browser's part

    fn nextEl(self: *CompGen) u32 {
        defer self.el_seq += 1;
        return self.el_seq;
    }

    fn nextSlot(self: *CompGen) u32 {
        defer self.slot_seq += 1;
        return self.slot_seq;
    }

    /// Runs `f` with the emitter writing into a buffer of its own; reports what it couldn't translate.
    fn capture(self: *CompGen, comptime f: anytype, args: anytype) Err![]const u8 {
        const saved = self.em.out;
        self.em.out = .empty;
        defer self.em.out = saved;
        const diag_mark = self.em.diags.items.len;
        @call(.auto, f, args) catch |err| switch (err) {
            error.Unsupported => {
                for (self.em.diags.items[diag_mark..]) |d| try self.fg.p.diag(self.fg.file, d.pos, code_browser, d.message);
                return error.Reported;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        return self.em.out.items;
    }

    fn handlerInto(self: *CompGen, at: jsx.JsxAttr) zx.Emitter.EmitError!void {
        const em = &self.em;
        if (at.value != .expr) return em.fail(at.loc.offset, "an event handler is code: onClick={() => ...}");
        const x = at.value.expr;
        const start = self.offsetOf(x);
        var parser = zx.Parser.init(self.alloc(), self.source(), start, start + x.len);
        const h = parser.parseHandler() catch return em.fail(parser.err_pos, if (parser.err_msg.len > 0) parser.err_msg else "this handler can't be read");
        if (h.params.len > 1) return em.fail(start, "an event handler takes one parameter, the event: (e) => ...");
        const saved_async = em.async_ok;
        const saved_depth = em.lambda_depth;
        em.async_ok = true;
        em.lambda_depth = 0;
        defer {
            em.async_ok = saved_async;
            em.lambda_depth = saved_depth;
        }
        const mark = em.locals.items.len;
        defer em.locals.shrinkRetainingCapacity(mark);
        try em.w("async (__s, __p, ");
        if (h.params.len == 1) {
            try em.pushLocal(h.params[0]);
            try em.localName(h.params[0]);
        } else try em.w("$ev");
        try em.w(") => {");
        try em.stmts(h.stmts);
        try em.w("}");
    }

    fn addEvent(self: *CompGen, id: u32, at: jsx.JsxAttr) Err!void {
        const js = try self.capture(handlerInto, .{ self, at });
        const ev = try eventName(self.alloc(), at.name);
        if (self.events.items.len > 0) try self.events.append(self.alloc(), ',');
        try self.events.print(self.alloc(), "{{el:{d},event:", .{id});
        try zx.appendJsString(self.alloc(), &self.events, ev);
        try self.events.print(self.alloc(), ",fn:{s}}}", .{js});
    }

    fn exprInto(self: *CompGen, e: *const zx.Expr) zx.Emitter.EmitError!void {
        try self.em.w("(__s, __p) => (");
        try self.em.expr(e);
        try self.em.w(")");
    }

    fn addText(self: *CompGen, n: u32, e: *const zx.Expr) Err!void {
        const js = try self.capture(exprInto, .{ self, e });
        if (self.texts.items.len > 0) try self.texts.append(self.alloc(), ',');
        try self.texts.print(self.alloc(), "\"{d}\":{s}", .{ n, js });
    }

    fn addBlock(self: *CompGen, n: u32, e: *const zx.Expr) Err!void {
        const js = try self.capture(exprInto, .{ self, e });
        if (self.blocks.items.len > 0) try self.blocks.append(self.alloc(), ',');
        try self.blocks.print(self.alloc(), "\"{d}\":{s}", .{ n, js });
    }

    fn addAttrBinding(self: *CompGen, id: u32, name: []const u8, x: []const u8) Err!void {
        const start = self.offsetOf(x);
        const e = try self.parseOrFail(start, start + x.len);
        const js = try self.capture(exprInto, .{ self, e });
        if (self.attrs.items.len > 0) try self.attrs.append(self.alloc(), ',');
        try self.attrs.print(self.alloc(), "{{el:{d},attr:", .{id});
        try zx.appendJsString(self.alloc(), &self.attrs, name);
        try self.attrs.print(self.alloc(), ",fn:{s}}}", .{js});
    }

    /// Markup in browser code (a block): `__pe.h(tag, {attributes}, ...children)`.
    fn jsxHook(ctx: *anyopaque, em: *zx.Emitter, el: *const jsx.JsxElement) zx.Emitter.EmitError!void {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        const a = self.alloc();
        if (el.is_component) return em.failFmt(el.start_loc.offset, "<{s}> is in markup the browser renders again (a lyn.map or if that reads state or has event handlers), where components can't be: write its markup here", .{el.tag});
        if (el.is_fragment) {
            try em.w("__pe.frag(");
            try self.jsChildren(em, el.children.items, true);
            try em.w(")");
            return;
        }
        var permission: ?[]const u8 = null;
        if (el.getAttr("permission")) |pa| {
            if (pa.value != .string_lit) return em.fail(pa.loc.offset, "permission is a key: permission=\"tasks.delete\"");
            permission = pa.value.string_lit;
        }
        if (permission) |perm| {
            try em.useHelper("isAllowed");
            try em.w("(__pe.zig.isAllowed(");
            try zx.appendJsString(a, &em.out, perm);
            try em.w(") ? ");
        }
        try em.w("__pe.h(");
        try zx.appendJsString(a, &em.out, el.tag);
        try em.w(", {");
        var first = true;
        for (el.attrs.items) |at| {
            if (std.mem.eql(u8, at.name, "permission")) continue;
            if (!first) try em.w(", ");
            first = false;
            try zx.appendJsString(a, &em.out, at.name);
            try em.w(": ");
            if (at.isEventHandler()) {
                try self.handlerInto(at);
                continue;
            }
            switch (at.value) {
                .string_lit => |s| try zx.appendJsString(a, &em.out, try decodeEntities(a, s)),
                .bool_true => try em.w("true"),
                .expr => |x| {
                    const start = self.offsetOf(x);
                    var parser = zx.Parser.init(a, self.source(), start, start + x.len);
                    const e = parser.parseExpr() catch return em.fail(parser.err_pos, if (parser.err_msg.len > 0) parser.err_msg else "this can't be read");
                    try em.expr(e);
                },
            }
        }
        try em.w("}");
        try self.jsChildren(em, el.children.items, false);
        try em.w(")");
        if (permission != null) try em.w(" : null)");
    }

    fn jsChildren(self: *CompGen, em: *zx.Emitter, children: []const jsx.JsxChild, first_arg: bool) zx.Emitter.EmitError!void {
        const a = self.alloc();
        var first = first_arg;
        for (children) |ch| {
            switch (ch) {
                .text => |t| {
                    const txt = try jsxText(a, try decodeEntities(a, t));
                    if (txt.len == 0) continue;
                    if (!first) try em.w(", ");
                    try zx.appendJsString(a, &em.out, txt);
                },
                .element => |el| {
                    if (!first) try em.w(", ");
                    try jsxHook(self, em, el);
                },
                .expr => |x| {
                    if (!first) try em.w(", ");
                    const start = self.offsetOf(x);
                    var parser = zx.Parser.init(a, self.source(), start, start + x.len);
                    const e = parser.parseExpr() catch return em.fail(parser.err_pos, if (parser.err_msg.len > 0) parser.err_msg else "this can't be read");
                    if (!parser.atEnd()) return em.fail(parser.lex.pos, "unexpected code here");
                    try em.expr(e);
                },
            }
            first = false;
        }
    }

    /// The island's browser code and its data, once all its markup is done.
    fn finishIsland(self: *CompGen, edit_mark: usize) !void {
        const a = self.alloc();
        const fd = self.fd.?;
        for (self.em.rpcs_used.keys()) |name| try self.fg.p.expose(self.fg.file, fd.start, name);

        // In lyn.guard(): an exception while it registers is reported with its name, and when its script is run
        // again (navigation, a hot reload) the report says which component it was
        var js: std.ArrayList(u8) = .empty;
        try js.appendSlice(a, "__lyn.guard(");
        try zx.appendJsString(a, &js, fd.name);
        try js.appendSlice(a, ",()=>{__lyn.register(");
        try zx.appendJsString(a, &js, fd.name);
        try js.appendSlice(a, ",{");
        var sections: usize = 0;
        const Section = struct { name: []const u8, open: []const u8, close: []const u8, body: []const u8 };
        var contexts: std.ArrayList(u8) = .empty;
        for (self.states.items) |s| if (s.kind == .context) {
            if (contexts.items.len > 0) try contexts.append(a, ',');
            try zx.appendJsString(a, &contexts, s.name);
            try contexts.append(a, ':');
            try zx.appendJsString(a, &contexts, s.key);
        };
        for ([_]Section{
            .{ .name = "events", .open = "[", .close = "]", .body = self.events.items },
            .{ .name = "texts", .open = "{", .close = "}", .body = self.texts.items },
            .{ .name = "attrs", .open = "[", .close = "]", .body = self.attrs.items },
            .{ .name = "blocks", .open = "{", .close = "}", .body = self.blocks.items },
            .{ .name = "context", .open = "{", .close = "}", .body = contexts.items },
        }) |sec| {
            if (sec.body.len == 0) continue;
            if (sections > 0) try js.append(a, ',');
            sections += 1;
            try js.print(a, "{s}:{s}{s}{s}", .{ sec.name, sec.open, sec.body, sec.close });
        }
        try js.appendSlice(a, "});});");

        var has_live = false;
        for (self.states.items) |s| {
            if (s.kind == .live or s.kind == .live_channel) has_live = true;
        }
        const features = try std.fmt.allocPrint(a, ".{{ .blocks = {}, .context = {}, .server = {}, .live = {} }}", .{
            self.blocks.items.len > 0,
            contexts.items.len > 0,
            self.em.rpcs_used.count() > 0 or has_live,
            has_live,
        });
        var helpers: std.ArrayList(u8) = .empty;
        for (self.em.helpers_used.keys(), 0..) |h, i| {
            if (i > 0) try helpers.appendSlice(a, ", ");
            try appendZigString(a, &helpers, h);
        }
        try self.fg.tail.print(a, "const __lynz_isl_{s} = lyn.lynz.IslandDef{{ .name = \"{s}\", .features = {s}, .helpers = &.{{{s}}}, .js = ", .{ fd.name, fd.name, features, helpers.items });
        try appendZigString(a, &self.fg.tail, js.items);
        try self.fg.tail.appendSlice(a, " };\n");
        self.fg.islands += 1;

        // What the island starts with: its state, the server values its browser code reads, its live values
        var data: std.ArrayList(u8) = .empty;
        // (an empty `.{}` would be sent as `[]`: lyn.lynz.empty is `{}`)
        try data.appendSlice(a, ".{ .state = ");
        if (self.states.items.len == 0) try data.appendSlice(a, "lyn.lynz.empty") else {
            try data.appendSlice(a, ".{");
            for (self.states.items, 0..) |s, i| {
                try data.print(a, "{s} .{s} = {s}", .{ if (i > 0) "," else "", s.name, s.name });
            }
            try data.appendSlice(a, " }");
        }
        try data.appendSlice(a, ", .props = ");
        if (self.em.props_used.count() == 0) try data.appendSlice(a, "lyn.lynz.empty") else {
            try data.appendSlice(a, ".{");
            for (self.em.props_used.keys(), 0..) |name, i| {
                try data.print(a, "{s} .{s} = {s}", .{ if (i > 0) "," else "", name, name });
            }
            try data.appendSlice(a, " }");
        }
        if (has_live) {
            try data.appendSlice(a, ", .live = .{");
            var n: usize = 0;
            for (self.states.items) |s| {
                if (s.kind != .live and s.kind != .live_channel) continue;
                try data.print(a, "{s} .{s} = .{{ .channels = .{{", .{ if (n > 0) "," else "", s.name });
                n += 1;
                const chans: []const []const u8 = if (s.kind == .live) s.live_channels else &.{s.key};
                for (chans, 0..) |c, i| {
                    if (i > 0) try data.appendSlice(a, ", ");
                    try appendZigString(a, &data, c);
                }
                try data.appendSlice(a, "}");
                if (s.kind == .live) {
                    try data.appendSlice(a, ", .rpc = ");
                    try appendZigString(a, &data, s.live_rpc);
                    try data.appendSlice(a, ", .args = .{");
                    for (s.live_args, 0..) |arg, i| {
                        if (i > 0) try data.appendSlice(a, ", ");
                        try data.appendSlice(a, arg);
                    }
                    try data.appendSlice(a, "}");
                }
                try data.appendSlice(a, " }");
            }
            try data.appendSlice(a, " }");
        }
        try data.appendSlice(a, " }");
        for (self.fg.edits.items[edit_mark..]) |*e| {
            if (e.data_of == null) continue;
            e.text = try std.mem.replaceOwned(u8, a, e.text, "@@LYNZ_DATA@@", data.items);
        }
    }
};

fn isPath(e: *const zx.Expr, path: []const u8) bool {
    switch (e.kind) {
        .ident => |n| return std.mem.eql(u8, n, path),
        .member => |m| {
            const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return false;
            return std.mem.eql(u8, m.name, path[dot + 1 ..]) and isPath(m.obj, path[0..dot]);
        },
        else => return false,
    }
}

fn containsJsx(e: *const zx.Expr) bool {
    return switch (e.kind) {
        .jsx => true,
        .paren, .deref, .unwrap => |inner| containsJsx(inner),
        .if_expr => |f| containsJsx(f.then) or (if (f.otherwise) |o| containsJsx(o) else false),
        .call => |c| blk: {
            for (c.args) |arg| if (containsJsx(arg)) break :blk true;
            break :blk false;
        },
        .lambda => |l| if (l.body_expr) |b| containsJsx(b) else false,
        .binary => |b| containsJsx(b.lhs) or containsJsx(b.rhs),
        .catch_expr => |c| containsJsx(c.lhs) or containsJsx(c.rhs),
        else => false,
    };
}

// ---------------------------------------------------------------------------------------------------------------------
// Tests

fn genOne(arena: std.mem.Allocator, src: []const u8) !Result {
    return generate(arena, &.{.{ .path = "ui/pages/index.lynz", .rel = "pages/index.lynz", .src = src }});
}

test "the getting-started page becomes Zig and an island: state, a text, an input, a server call (DC-01, DC-02, DC-04)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try genOne(a,
        \\const lyn = @import("lyn");
        \\
        \\pub fn saveNote(note: []const u8) ![]const u8 {
        \\    return note;
        \\}
        \\
        \\pub fn Index() lyn.Node {
        \\    var draft = lyn.state("");
        \\    var saved = lyn.state("Nothing saved yet");
        \\    return (
        \\        <main class="card">
        \\            <p>Draft: <strong>{draft}</strong> &amp; more</p>
        \\            <input value={draft} onInput={(e) => draft = e.target.value} />
        \\            <button onClick={() => { saved = saveNote(draft); draft = ""; }}>Save</button>
        \\            <p>Last saved: {saved}</p>
        \\        </main>
        \\    );
        \\}
        \\
    );
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    const code = r.files[0].code;
    try std.testing.expect(std.mem.indexOf(u8, code, "var draft = lyn.lynz.state(\"\"); _ = &draft;") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "lyn.lynz.island(&__lynz_isl_Index, .{ .state = .{ .draft = draft, .saved = saved }, .props = lyn.lynz.empty }, lyn.node.el(\"main\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "lyn.lynz.textSlot(0, (draft))") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "lyn.node.text(\" & more\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "lyn.lynz.attr(\"value\", (draft)), lyn.Attr.str(\"data-pe-e\", \"0\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__lyn.register(\\\"Index\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__lyn.callServer(\\\"saveNote\\\", [__s.draft])") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__s.draft = e$.target.value;") != null);
    try std.testing.expectEqual(@as(usize, 1), r.rpcs.len);
    try std.testing.expectEqualStrings("saveNote", r.rpcs[0].name);
    // The lines stay where they are: `pub fn Index` is on line 7 of both
    var lines = std.mem.splitScalar(u8, code, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (std.mem.startsWith(u8, line, "pub fn Index")) break;
    }
    try std.testing.expectEqual(@as(usize, 7), n);
}

test "what the browser can't do is an error with its line, never code that does something else (DC-04, DC-05, DC-13)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]struct { src: []const u8, line: usize, says: []const u8 }{
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<button onClick={() => n = std.fs.cwd()}>x</button>);\n}\n", .line = 4, .says = "std.fs.cwd" },
        .{ .src = "const lyn = @import(\"lyn\");\nfn secret() i64 { return 1; }\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<button onClick={() => n = secret()}>x</button>);\n}\n", .line = 3, .says = "pub fn" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var v = lyn.call(load);\n    return (<p>{v}</p>);\n}\n", .line = 3, .says = "lyn.call" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn load() i64 { return 1; }\npub fn P() lyn.Node {\n    var v = lyn.live(load());\n    return (<p>{v}</p>);\n}\n", .line = 4, .says = "channel first" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn Card(title: []const u8) lyn.Node { return (<h2>{title}</h2>); }\npub fn P() lyn.Node {\n    var t = lyn.state(\"x\");\n    return (<div><Card title={t} /></div>);\n}\n", .line = 5, .says = "can't depend on state" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<><p>{n}</p></>);\n}\n", .line = 4, .says = "one element" },
        // JavaScript's parseInt or alert never stand in for a name the file doesn't have (DC-06)
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<button onClick={() => n = alert(1)}>x</button>);\n}\n", .line = 4, .says = "not a function of this project" },
        // Markup is rendered on the server first, where browser helpers aren't
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<p>{formatNumber(n, 2)}</p>);\n}\n", .line = 4, .says = "browser helper" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    const xs = [_]i64{ 1, 2 };\n    return (<p>{lyn.sum(&xs)}</p>);\n}\n", .line = 4, .says = "browser helper" },
    }) |case| {
        errdefer std.debug.print("source:\n{s}\n", .{case.src});
        const r = try genOne(a, case.src);
        try std.testing.expect(r.diagnostics.len >= 1);
        const d = r.diagnostics[0];
        errdefer std.debug.print("got {d}: {s}\n", .{ d.line, d.message });
        try std.testing.expectEqual(case.line, d.line);
        try std.testing.expect(std.mem.indexOf(u8, d.message, case.says) != null);
    }
}

test "a comment line before a hook is not part of it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const r = try genOne(arena_state.allocator(), "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    // the count\n    // (two lines)\n    var n = lyn.state(0);\n    return (<button onClick={() => n += 1}>{n}</button>);\n}\n");
    errdefer for (r.diagnostics) |d| std.debug.print("{d}: {s}\n", .{ d.line, d.message });
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try std.testing.expect(std.mem.indexOf(u8, r.files[0].code, "lyn.lynz.state(0); _ = &n;") != null);
}

test "lists and ifs that read state are rendered by the browser, with their handlers; components are called with their props" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try generate(a, &.{
        .{ .path = "ui/components/card.lynz", .rel = "components/card.lynz", .src = "const lyn = @import(\"lyn\");\npub fn Card(title: []const u8, children: lyn.Node) lyn.Node {\n    return (<section><h2>{title}</h2>{children}</section>);\n}\n" },
        .{ .path = "ui/pages/todo.lynz", .rel = "pages/todo.lynz", .src =
        \\const lyn = @import("lyn");
        \\pub fn remove(id: i64) !void { _ = id; }
        \\pub fn Todo(limit: i64) lyn.Node {
        \\    var items = lyn.state(&[_]i64{ 1, 2 });
        \\    return (
        \\        <div>
        \\            <Card title="Tasks"><p>Up to {limit}</p></Card>
        \\            <ul>{lyn.map(items, (it) => <li onClick={() => remove(it)}>{it}</li>)}</ul>
        \\            {if (items.len > limit) <p>Too many</p> else null}
        \\        </div>
        \\    );
        \\}
        \\
        },
    });
    for (r.diagnostics) |d| std.debug.print("{d}: {s}\n", .{ d.line, d.message });
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    const code = r.files[1].code;
    try std.testing.expect(std.mem.indexOf(u8, code, "Card(\"Tasks\", lyn.node.fragment(&.{lyn.node.el(\"p\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "const Card = @import(\"../components/card.zig\").Card;") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "lyn.lynz.block(0, (__lynz_b1: { var __lynz_l1: lyn.lynz.List = .{}; for (items) |it| { __lynz_l1.add(") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "lyn.lynz.block(1, (if (items.len > limit) lyn.node.el(\"p\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".props = .{ .limit = limit }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__pe.zig.map(__s.items, ((it) => (__pe.h(\\\"li\\\", {\\\"onClick\\\": async (__s, __p, $ev) => {(await __lyn.callServer(\\\"remove\\\", [it]));}}, it))))") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "((__pe.zig.len(__s.items) > __p.limit) ? __pe.h(\\\"p\\\", {}, \\\"Too many\\\") : null)") != null);
}
