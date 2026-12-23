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
const flow = @import("flow.zig");
const source_file = @import("source_file.zig");

pub const Diagnostic = jsx.Diagnostic;

/// Browser code that can't be translated
pub const code_browser = "LYNZ012";
/// Markup, components and hooks put together in a way the compiler doesn't support
pub const code_structure = "LYNZ013";
/// A value or a return that depends on state, computed in a way the browser can't follow
pub const code_flow = "LYNZ014";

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
    for (files) |*f| if (try skeleton(arena, f)) |el| {
        // Nothing goes down into this file: its markup would use up the stack
        try p.diags.append(arena, .{ .file = f.source.path, .line = el.line, .col = el.col, .severity = .err, .code = "LYNZ001", .message = jsx.too_deep });
        f.* = .{ .source = .{ .path = f.source.path, .rel = f.source.rel, .src = "" } };
    };

    try oneFileEach(&p, sources);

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

/// `pages/index.lynz` as the generated file: `pages/index.zig`. (`oneFileEach` sees to it that no other has that name.)
pub fn zigPathFor(arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.zig", .{source_file.stem(rel) orelse rel});
}

/// Card.lynz and Card.lzig would both be Card.zig. So would card.lzig on a disk that takes `c` and `C` for the same.
fn oneFileEach(p: *Project, sources: []const Source) !void {
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    for (sources, 0..) |s, i| {
        const stem = source_file.stem(s.rel) orelse continue;
        const got = try seen.getOrPut(p.arena, try std.ascii.allocLowerString(p.arena, stem));
        if (!got.found_existing) {
            got.value_ptr.* = i;
            continue;
        }
        const first = got.value_ptr.*;
        // (two names that differ in more than their extension are two files where the disk could hold both)
        if (std.mem.eql(u8, s.rel[stem.len..], sources[first].rel[stem.len..])) continue;
        // On both, so that an editor shows it in the one that is open
        for ([_][2]usize{ .{ first, i }, .{ i, first } }) |pair| try p.diagFmt(pair[0], 0, code_structure, "{s} and {s} are the same component's file, with either extension: keep one of them, or give one another name", .{ sources[first].path, s.path });
    }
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

/// `a: i64, b: []const u8` as names and types.
pub fn parseParams(arena: std.mem.Allocator, raw: []const u8) ![]const Param {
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

/// Finds the file's functions, constants, markup and hooks. Returns where its markup is nested too deeply, if it is.
fn skeleton(arena: std.mem.Allocator, fi: *FileInfo) !?jsx.SourceLoc {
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
                if (try jsx.tooDeep(arena, src, el)) |deep| return deep;
                try fi.sites.append(arena, .{ .start = i, .end = el.end_offset, .el = el });
                i = el.end_offset;
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (err == error.TooDeep) return jp.last_error_loc;
                i += 1; // the compiler reports it (LYNZ001)
            }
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
    return null;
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
    .{ .name = "amp", .cp = '&' },      .{ .name = "lt", .cp = '<' },        .{ .name = "gt", .cp = '>' },
    .{ .name = "quot", .cp = '"' },     .{ .name = "apos", .cp = '\'' },     .{ .name = "nbsp", .cp = 0xA0 },
    .{ .name = "copy", .cp = 0xA9 },    .{ .name = "reg", .cp = 0xAE },      .{ .name = "trade", .cp = 0x2122 },
    .{ .name = "mdash", .cp = 0x2014 }, .{ .name = "ndash", .cp = 0x2013 },  .{ .name = "hellip", .cp = 0x2026 },
    .{ .name = "middot", .cp = 0xB7 },  .{ .name = "bull", .cp = 0x2022 },   .{ .name = "rarr", .cp = 0x2192 },
    .{ .name = "larr", .cp = 0x2190 },  .{ .name = "uarr", .cp = 0x2191 },   .{ .name = "darr", .cp = 0x2193 },
    .{ .name = "times", .cp = 0xD7 },   .{ .name = "divide", .cp = 0xF7 },   .{ .name = "laquo", .cp = 0xAB },
    .{ .name = "raquo", .cp = 0xBB },   .{ .name = "deg", .cp = 0xB0 },      .{ .name = "euro", .cp = 0x20AC },
    .{ .name = "pound", .cp = 0xA3 },   .{ .name = "yen", .cp = 0xA5 },      .{ .name = "cent", .cp = 0xA2 },
    .{ .name = "sect", .cp = 0xA7 },    .{ .name = "para", .cp = 0xB6 },     .{ .name = "lsquo", .cp = 0x2018 },
    .{ .name = "rsquo", .cp = 0x2019 }, .{ .name = "ldquo", .cp = 0x201C },  .{ .name = "rdquo", .cp = 0x201D },
    .{ .name = "check", .cp = 0x2713 }, .{ .name = "hearts", .cp = 0x2665 }, .{ .name = "star", .cp = 0x2606 },
    .{ .name = "plusmn", .cp = 0xB1 },  .{ .name = "frac12", .cp = 0xBD },   .{ .name = "shy", .cp = 0xAD },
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

/// Around the place in the source of what comes after it, in what is made from markup. No Zig has this character, though a
/// source that isn't right may.
const place_mark = 1;

/// The place that `text` begins with, between two marks, and how long that is.
fn placeAt(text: []const u8, site: Site) ?struct { usize, usize } {
    const end = std.mem.indexOfScalarPos(u8, text, 1, place_mark) orelse return null;
    const pos = std.fmt.parseInt(usize, text[1..end], 10) catch return null;
    return if (pos >= site.start and pos <= site.end) .{ pos, end + 1 } else null;
}

fn orderOf(pos: usize, line_end: usize) std.math.Order {
    return std.math.order(pos, line_end);
}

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

        // @import("x.lynz") → the generated file (with either extension)
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, self.src, from, "@import(\"")) |at| {
            from = at + 9;
            const close = std.mem.indexOfScalarPos(u8, self.src, from, '"') orelse break;
            if (source_file.stem(self.src[from..close])) |stem| {
                try self.edits.append(a, .{ .start = from + stem.len, .end = close, .text = ".zig" });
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
        // Each piece on the line where the markup has it (`CompGen.onLine`), and as many lines in all as the markup has, so
        // that what follows stays on its own
        var breaks: std.ArrayList(usize) = .empty; // (where the lines of the markup end)
        for (self.src[site.start..site.end], site.start..) |c, i| if (c == '\n') try breaks.append(a, i);
        var line: usize = 0;
        var want: usize = 0;
        var rest = text;
        while (true) {
            const next = std.mem.indexOfScalar(u8, rest, place_mark) orelse rest.len;
            const piece = rest[0..next];
            // (what was written for a line before this one, or is there twice, would push the others down)
            const later = line + std.mem.count(u8, piece, "\n") > breaks.items.len;
            const shown = if (line > want or later) try oneLine(a, piece) else piece;
            line += std.mem.count(u8, shown, "\n");
            try t.appendSlice(a, shown);
            if (next == rest.len) break;
            const pos, const long = placeAt(rest[next..], site) orelse {
                // The source's own, which Zig refuses with its place
                try t.append(a, place_mark);
                rest = rest[next + 1 ..];
                continue;
            };
            rest = rest[next + long ..];
            want = std.sort.lowerBound(usize, breaks.items, pos, orderOf);
            while (line < want) : (line += 1) try t.append(a, '\n');
        }
        try t.appendNTimes(a, '\n', breaks.items.len -| line);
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

const StateKind = enum { state, context, live, live_channel, live_job, call };

const StateVar = struct {
    name: []const u8,
    kind: StateKind,
    key: []const u8 = "",
    live_channels: []const []const u8 = &.{},
    live_rpc: []const u8 = "",
    live_args: []const []const u8 = &.{},
    /// lyn.liveJob: the job's reference
    job_ref: ?*const zx.Expr = null,
    /// lyn.call and lyn.fetch: the server function or the URL, the arguments, and the options
    call_fn: []const u8 = "",
    call_url: ?*const zx.Expr = null,
    call_args: []const *zx.Expr = &.{},
    call_opts: []const zx.Field = &.{},
};

/// What lyn.call and lyn.fetch keep, as Zig and runtime/call.js name it.
const call_slots = [_]struct { zig: []const u8, js: []const u8 }{
    .{ .zig = "data", .js = "data" },
    .{ .zig = "status", .js = "status" },
    .{ .zig = "err", .js = "error" },
    .{ .zig = "loading", .js = "loading" },
    .{ .zig = "progress", .js = "progress" },
    .{ .zig = "err_data", .js = "errorData" },
    .{ .zig = "code", .js = "code" },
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

/// A value of the server browser code reads: `js` is its name among the props (or the state).
const Cap = struct {
    js: []const u8,
    value: union(enum) { zig: []const u8, cond: u32, state },
    guards: []const zx.Guard,
};

/// Browser code in the returns of `mask`, and what it reads.
const Piece = struct { mask: u64, caps: []const Cap };

/// A local the browser computes again: a function of the state and the props.
const Derived = struct {
    decl: *flow.Decl,
    /// With how many of its assignments (those before where it is read)
    count: usize,
    mask: u64,
    anywhere: bool,
    js: []const u8 = "",
    name: []const u8 = "",
    caps: []const Cap = &.{},
    done: bool = false,
};

/// The ways something can hold, each the guards that must: `(admin and paid) or owner`.
const Formula = []const []const zx.Guard;
const always: Formula = &.{&.{}};
const never: Formula = &.{};

fn isAlways(f: Formula) bool {
    for (f) |way| if (way.len == 0) return true;
    return false;
}

/// Stands for a condition only the browser decides.
const browser_decides: u32 = std.math.maxInt(u32);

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
    calls: std.ArrayList(u8) = .empty,
    page_js: std.ArrayList(u8) = .empty,
    returned: bool = false,
    /// An island's: what its body does
    body: *flow.Body = undefined,
    /// What the browser code being translated reads of the server's, and what must hold for it to
    caps: std.ArrayList(Cap) = .empty,
    guards: std.ArrayList(zx.Guard) = .empty,
    /// The returns (a bit each) it can be in
    mask: u64 = 0,
    pieces: std.ArrayList(Piece) = .empty,
    /// The locals browser code computes again
    derived: std.ArrayList(*Derived) = .empty,
    derived_js: std.ArrayList(u8) = .empty,
    /// `user.name` -> its name among the props
    fields: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Conditions only safe to evaluate where they are
    unsafe_conds: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// Conditions of event handlers the server decided
    in_handlers: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// The local whose value is being translated
    computing: ?*const Derived = null,
    /// What truth() is in the middle of, and how far it went
    tracing: std.ArrayList(struct { d: *const flow.Decl, pos: usize }) = .empty,
    trace_steps: usize = 0,
    trace_work: usize = 0,
    asking: ?*const zx.Expr = null,
    /// The conditions letCond() is in the middle of
    letting: std.ArrayList(u32) = .empty,
    /// Markup turned out to be the browser's after it was written as the server's: write it again
    again: bool = false,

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
        for (fi.sites.items, 0..) |site, i| {
            if (site.start < fd.body_start or site.start >= fd.body_end) continue;
            in_fn[i] = true;
            if (self.interactive) continue;
            var out: std.ArrayList(u8) = .empty;
            self.zigNode(&out, site.el, .static) catch |err| switch (err) {
                error.Reported => continue,
                else => return err,
            };
            try self.fg.replaceSite(site, out.items, null);
        }
        if (self.interactive) try self.island();
    }

    // --- islands: what the server renders, and what the browser renders again

    fn island(self: *CompGen) !void {
        const a = self.alloc();
        const fd = self.fd.?;
        const fi = self.fg.info();
        const body = try a.create(flow.Body);
        const markup = try a.alloc([2]usize, fi.sites.items.len);
        for (fi.sites.items, markup) |site, *m| m.* = .{ site.start, site.end };
        const names = try a.alloc([]const u8, self.states.items.len);
        for (self.states.items, names) |st, *n| n.* = st.name;
        body.* = .{ .arena = a, .src = self.source(), .markup = markup, .states = names };
        self.body = body;
        for (fd.params) |prm| try body.param(prm.name, prm.type_src);
        try body.read(fd.body_start + 1, fd.body_end - 1);
        if (body.too_many) {
            _ = self.fail(fd.start, code_flow, "this component returns in more than 64 places: split it into smaller ones") catch {};
            return;
        }
        try self.shareMarkup();

        const edit_mark = self.fg.edits.items.len;
        const diag_mark = self.fg.p.diags.items.len;
        while (true) {
            self.again = false;
            self.em = zx.Emitter.init(a, self.source(), .{ .ctx = self, .lookup = lookup });
            self.em.jsx_hook = .{ .ctx = self, .emit = jsxHook };
            self.em.host = .{ .ctx = self, .ident = hostIdent, .field = hostField, .cond = hostCond, .pushGuards = pushGuards, .popGuards = popGuards, .assigned = hostAssigned, .truth = hostTruth, .needed = hostNeeded, .isBool = hostIsBool };
            self.el_seq = 0;
            self.slot_seq = 0;
            for ([_]*std.ArrayList(u8){ &self.events, &self.texts, &self.attrs, &self.blocks, &self.derived_js, &self.calls, &self.page_js }) |list| list.* = .empty;
            var call_names: std.ArrayList([]const u8) = .empty;
            for (self.states.items) |s| if (s.kind == .call) try call_names.append(a, s.name);
            self.em.calls = call_names.items;
            self.pieces = .empty;
            self.derived = .empty;
            self.returned = false;
            try self.render();
            if (!self.again) break;
            self.fg.edits.shrinkRetainingCapacity(edit_mark);
            self.fg.p.diags.shrinkRetainingCapacity(diag_mark);
        }
        if (!self.returned) {
            if (self.fg.p.diags.items.len > diag_mark) return; // (reported)
            _ = self.fail(fd.start, code_structure, "a component with state or event handlers must return its markup: return (<div>...</div>);") catch {};
            return;
        }
        self.finishIsland(edit_mark) catch |err| if (err != error.Reported) return err;
    }

    fn allReturns(self: *const CompGen) u64 {
        const n = self.body.rets.items.len;
        return if (n >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(n)) - 1;
    }

    /// Markup of a local works where the server puts it when that is one place. In two, the browser renders it.
    fn shareMarkup(self: *CompGen) !void {
        const a = self.alloc();
        for (self.body.rets.items) |r| {
            const counts = try a.alloc(u32, self.body.decls.items.len);
            @memset(counts, 0);
            var steps: usize = 0;
            try self.countReads(try self.returnNames(r), counts, 1, &steps);
            for (self.body.decls.items) |d| if (d.live and counts[d.id] > 1) {
                d.in_browser = true;
            };
        }
    }

    fn countReads(self: *CompGen, names: []const flow.Name, counts: []u32, times: u32, steps: *usize) Err!void {
        for (names) |n| {
            if (n.where == .handler) continue;
            const d = self.body.resolve(n.name, n.pos) orelse continue;
            steps.* += 1;
            if (d.kind == .param or d.kind == .state or steps.* > 5000) continue;
            const t = if (n.repeated) @as(u32, 2) else times;
            counts[d.id] +|= t;
            for (d.assigns.items) |x| if (x.kind == .set) if (x.value) |e| try self.countReads(try self.body.namesOf(e), counts, t, steps);
        }
    }

    fn returnNames(self: *CompGen, r: *const flow.Ret) Err![]const flow.Name {
        if (r.expr) |e| return self.body.namesOf(e);
        const at = r.site orelse return &.{};
        for (self.fg.info().sites.items) |site| if (site.start == at) return self.body.namesOfText(site.start, site.end, .code);
        return &.{};
    }

    /// The returns that show the local `d`, directly or in another local.
    fn returnsWith(self: *CompGen, d: *const flow.Decl) Err!u64 {
        var mask: u64 = 0;
        for (self.body.rets.items) |r| {
            const seen = try self.alloc().alloc(bool, self.body.decls.items.len);
            @memset(seen, false);
            try self.reach(try self.returnNames(r), seen);
            if (seen[d.id]) mask |= @as(u64, 1) << r.index;
        }
        return mask;
    }

    fn reach(self: *CompGen, names: []const flow.Name, seen: []bool) Err!void {
        for (names) |n| {
            const d = self.body.resolve(n.name, n.pos) orelse continue;
            if (seen[d.id]) continue;
            seen[d.id] = true;
            for (d.assigns.items) |x| if (x.value) |e| try self.reach(try self.body.namesOf(e), seen);
        }
    }

    fn render(self: *CompGen) !void {
        const body = self.body;
        const fd = self.fd.?;
        var changes = false;
        for (body.rets.items) |r| {
            for (r.ctls) |c| if (body.anyChanges(c.names, .code)) {
                changes = true;
            };
            if (r.expr) |e| if (strip(e).kind != .jsx and body.anyChanges(try body.namesOf(e), .code)) {
                changes = true;
            };
        }
        if (changes) {
            self.renderReturned() catch |err| if (err != error.Reported) return err;
        } else for (body.rets.items) |r| {
            self.mask = @as(u64, 1) << r.index;
            self.renderReturn(r) catch |err| if (err != error.Reported) return err;
        }
        // Markup of locals, and in calls. The last first: what reads a local decides who renders it
        const sites = self.fg.info().sites.items;
        var i = sites.len;
        while (i > 0) {
            i -= 1;
            const site = sites[i];
            if (site.start < fd.body_start or site.start >= fd.body_end) continue;
            const place = body.sites.get(site.start) orelse {
                // In a function declared in the body
                var out: std.ArrayList(u8) = .empty;
                self.zigNode(&out, site.el, .static) catch |err| if (err == error.Reported) continue else return err;
                try self.fg.replaceSite(site, out.items, null);
                continue;
            };
            if (place.owner == .ret) continue;
            self.guards = .empty;
            try self.guards.appendSlice(self.alloc(), place.known);
            defer self.guards = .empty;
            self.renderValue(site, place) catch |err| if (err != error.Reported) return err;
        }
        self.mask = self.allReturns();
        for (self.states.items) |s| if (s.kind == .call) self.addCall(s) catch |err| if (err != error.Reported) return err;
        self.addTitles() catch |err| if (err != error.Reported) return err;
        for (self.states.items) |s| if (s.kind == .live_job) self.addJob(s) catch |err| if (err != error.Reported) return err;
        try self.useLocals();
    }

    /// The browser's side of lyn.call and lyn.fetch, for runtime/call.js.
    fn addCall(self: *CompGen, s: StateVar) Err!void {
        const a = self.alloc();
        // (progress only when something shows it: the request is then made with XMLHttpRequest)
        const js = try self.capture(callInto, .{ self, s });
        if (self.calls.items.len > 0) try self.calls.append(a, ',');
        try self.calls.append(a, '{');
        try self.calls.appendSlice(a, "vars:{");
        for (call_slots, 0..) |slot, i| {
            if (std.mem.eql(u8, slot.js, "progress") and std.mem.indexOf(u8, self.source()[self.fd.?.body_start..self.fd.?.body_end], try std.fmt.allocPrint(a, "{s}.progress", .{s.name})) == null) continue;
            if (i > 0) try self.calls.append(a, ',');
            try self.calls.print(a, "{s}:\"{s}${s}\"", .{ slot.js, s.name, slot.zig });
        }
        try self.calls.print(a, "}},{s}}}", .{js});
    }

    fn callInto(self: *CompGen, s: StateVar) zx.Emitter.EmitError!void {
        const em = &self.em;
        if (s.call_fn.len > 0) {
            try em.w("fn:(__s, __p, ...$a) => __lyn.callServer(");
            try zx.appendJsString(self.alloc(), &em.out, s.call_fn);
            try em.w(", $a.length > 0 ? $a : [");
            for (s.call_args, 0..) |x, i| {
                if (i > 0) try em.w(", ");
                try em.expr(x);
            }
            try em.w("])");
        } else {
            try em.w("url:");
            try self.exprInto(s.call_url.?);
        }
        for (s.call_opts) |o| {
            try em.w(",");
            try em.w(o.name);
            try em.w(":");
            try self.exprInto(o.value);
        }
    }

    /// `lyn.title(...)` of a value that changes with state: the browser follows it.
    fn addTitles(self: *CompGen) Err!void {
        const a = self.alloc();
        const fd = self.fd.?;
        const src = self.source();
        for (self.fg.info().hooks.items) |h| {
            if (h.pos <= fd.body_start or h.pos >= fd.body_end or h.depth != 1 or !std.mem.startsWith(u8, src[h.pos..], "lyn.title(")) continue;
            var parser = zx.Parser.init(a, src, h.pos, fd.body_end);
            const call = parser.parseExpr() catch continue;
            if (call.kind != .call or call.kind.call.args.len != 1) continue;
            const x = call.kind.call.args[0];
            if (!self.body.anyChanges(try self.body.namesOf(x), .code)) continue;
            const js = try self.capture(exprInto, .{ self, x });
            if (self.page_js.items.len > 0) try self.page_js.append(a, ',');
            try self.page_js.print(a, "{{kind:\"title\",fn:{s}}}", .{js});
        }
    }

    /// `lyn.liveJob(ref)` of a reference that changes with state, such as that of a job a click started: the browser
    /// follows the job it names now (the server could only bind the one it rendered).
    fn addJob(self: *CompGen, s: StateVar) Err!void {
        const a = self.alloc();
        const ref = s.job_ref.?;
        if (!self.body.anyChanges(try self.body.namesOf(ref), .code)) return;
        const js = try self.capture(jobInto, .{ self, s });
        if (self.page_js.items.len > 0) try self.page_js.append(a, ',');
        try self.page_js.print(a, "{{kind:\"job\",fn:(__s, __p) => {s}}}", .{js});
    }

    fn jobInto(self: *CompGen, s: StateVar) zx.Emitter.EmitError!void {
        const em = &self.em;
        try em.w("__lyn.live.follow(__s, ");
        try zx.appendJsString(self.alloc(), &em.out, s.name);
        try em.w(", \"job:\", ");
        try em.expr(s.job_ref.?);
        try em.w(", {status: \"pending\", percent: 0, message: \"\", result: \"\"})");
    }

    /// Markup the body has outside its returns.
    fn renderValue(self: *CompGen, site: Site, place: flow.Site) Err!void {
        const body = self.body;
        const a = self.alloc();
        var mode: Mode = .island;
        self.mask = 0;
        if (place.owner == .decl) {
            const d = place.owner.decl;
            for (d.assigns.items) |x| {
                // rows = lyn.map(items, (it) => <li>...</li>): Zig has no such function, so all of it is written
                const e = x.value orelse continue;
                if (site.start < e.start or site.start >= e.end or !mapsMarkup(e)) continue;
                if (d.live and !d.reactive and !d.in_browser) {
                    d.in_browser = true;
                    self.again = true;
                }
                var out: std.ArrayList(u8) = .empty;
                try self.zigMarkup(&out, e, if (d.live or d.reactive) .block_server else .static);
                for (self.fg.edits.items) |ed| if (ed.start == e.start and ed.end == e.end) return; // (by another of its sites)
                return self.fg.replaceSite(.{ .start = e.start, .end = e.end, .el = site.el }, out.items, null);
            }
            if (d.reactive or d.in_browser) mode = .block_server;
            self.mask = try self.returnsWith(d);
        }
        if (mode == .island and place.loop) {
            const names = try body.namesOfText(site.start, site.end, .code);
            if (body.anyChanges(names, .code_and_markup) or zx.hasHandlerAttr(self.source(), site.start, site.end)) {
                return self.fail(site.start, code_flow, "markup made in a loop can't have event handlers or show state, which the browser attaches to one element: write the list in the returned markup, as {lyn.map(items, (item) => <li>...</li>)}");
            }
        }
        if (self.mask == 0) for (body.rets.items) |r| if (r.start > site.start) {
            self.mask |= @as(u64, 1) << r.index;
        };
        var out: std.ArrayList(u8) = .empty;
        try self.zigNode(&out, site.el, mode);
        _ = a;
        try self.fg.replaceSite(site, out.items, null);
    }

    /// A return the server decides on: its markup is the island, as it is.
    fn renderReturn(self: *CompGen, r: *flow.Ret) Err!void {
        const a = self.alloc();
        const fd = self.fd.?;
        const start = if (r.expr) |e| strip(e).start else r.site orelse return;
        if (r.expr == null or strip(r.expr.?).kind == .jsx) {
            const site = for (self.fg.info().sites.items) |x| {
                if (x.start == start) break x;
            } else return;
            if (site.el.is_fragment or site.el.is_component) {
                return self.fail(site.start, code_structure, "a component with state or event handlers returns one element: wrap this in a <div> (the browser needs an element to attach to)");
            }
            self.returned = true;
            var out: std.ArrayList(u8) = .empty;
            try out.print(a, "lyn.lynz.island(&__lynz_isl_{s}, @@LYNZ_DATA@@, ", .{fd.name});
            try self.zigNode(&out, site.el, .island);
            try out.append(a, ')');
            return self.fg.replaceSite(site, out.items, r.index);
        }
        // return if (admin) <p>..</p> else panel;
        const e = r.expr.?;
        var own: usize = 0;
        for (self.fg.info().sites.items) |x| if (x.start >= e.start and x.start < e.end) {
            own += 1;
        };
        var live = own > 0;
        for (try self.body.namesOf(e)) |n| if (self.body.resolve(n.name, n.pos)) |d| if (d.live) {
            live = true;
        };
        if (!live) return; // nothing of it runs in the browser
        self.returned = true;
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "lyn.lynz.islandOf(&__lynz_isl_{s}, @@LYNZ_DATA@@, ", .{fd.name});
        if (own > 0 and strip(e).kind != .call) {
            try self.zigExprChild(&out, self.source()[e.start..e.end], .island);
            try out.append(a, ')');
            return self.fg.replaceSite(.{ .start = e.start, .end = e.end, .el = undefined }, out.items, r.index);
        }
        // card("title", <p>...</p>): its markup in place
        try self.fg.edits.append(a, .{ .start = e.start, .end = e.start, .text = out.items, .data_of = r.index });
        for (self.fg.info().sites.items) |x| if (x.start >= e.start and x.start < e.end) {
            var node: std.ArrayList(u8) = .empty;
            try self.zigNode(&node, x.el, .island);
            try self.fg.replaceSite(x, node.items, null);
        };
        try self.fg.edits.append(a, .{ .start = e.end, .end = e.end, .text = ")" });
    }

    /// What the component returns depends on state: all of it is one block, rendered again by the browser, which
    /// decides between the returns as the body does.
    fn renderReturned(self: *CompGen) Err!void {
        const a = self.alloc();
        const fd = self.fd.?;
        self.mask = self.allReturns();
        self.returned = true;
        for (self.states.items) |st| {
            const d = for (self.body.decls.items) |d| {
                if (d.kind == .state and std.mem.eql(u8, d.name, st.name)) break d;
            } else continue;
            for (self.body.rets.items) |r| if (r.start < d.pos) {
                return self.failFmt(d.pos, code_flow, "'{s}' is declared after a return, and what this component returns depends on state: declare its state before the first return", .{st.name});
            };
        }
        const n = self.nextSlot();
        try self.putBlock(n, try self.capture(rootInto, .{self}));
        for (self.body.rets.items) |r| {
            const e = r.expr orelse continue;
            if (isErrorValue(e)) continue;
            var out: std.ArrayList(u8) = .empty;
            try out.print(a, "lyn.lynz.islandOf(&__lynz_isl_{s}, @@LYNZ_DATA@@, lyn.lynz.block({d}, ", .{ fd.name, n });
            try self.zigMarkup(&out, e, .block_server);
            try out.appendSlice(a, "))");
            try self.fg.replaceSite(.{ .start = e.start, .end = e.end, .el = undefined }, out.items, r.index);
        }
    }

    fn rootInto(self: *CompGen) zx.Emitter.EmitError!void {
        for (self.body.rets.items) |r| if (r.unfollowed) return self.unfollowed(r.start);
        try self.em.w("(__s, __p) => (");
        try self.treeInto(try self.body.tree(), false);
        try self.em.w(")");
    }

    fn unfollowed(self: *CompGen, pos: usize) zx.Emitter.EmitError {
        return self.flowFail(pos, "what this component returns depends on state, so the browser decides it again when the state changes, and it can't follow this return: it is in a loop, or inside an expression. Choose what to return with if/else or switch at the top level of the component", .{});
    }

    fn treeInto(self: *CompGen, t: *const flow.Tree, by_state: bool) zx.Emitter.EmitError!void {
        const em = &self.em;
        switch (t.*) {
            .end => return em.w("null"),
            .unfollowed => |pos| return self.unfollowed(pos),
            .leaf => |r| {
                const e = r.expr orelse return em.w("null");
                if (isErrorValue(e)) {
                    if (by_state) return self.flowFail(r.start, "the browser can't return an error: this return depends on state. Return markup that says what is wrong", .{});
                    return em.w("null");
                }
                if (strip(e).kind == .jsx) return em.expr(e);
                const mark = em.diags.items.len;
                em.expr(e) catch |err| return self.reword(err, mark, "what this component returns depends on state, so the browser renders it, and it can't run this: {s}", .{});
            },
            .node => |n| {
                const mark = em.diags.items.len;
                var g: zx.Emitter.Branches = .{};
                var by_server = false;
                try em.w("(");
                if (n.cond.kind == .bool_) {
                    g = em.condition(n.cond.expr) catch |err| return self.rewordCond(err, mark);
                    by_server = !self.body.anyChanges(try self.body.namesOf(n.cond.expr), .code);
                } else if (try em.hostCond(n.cond)) |c| {
                    by_server = true;
                    try em.w(c.js);
                    g = .{ .yes = try self.alloc().dupe(zx.Guard, &.{c.guard}), .no = try self.alloc().dupe(zx.Guard, &.{.{ .id = c.guard.id, .yes = !c.guard.yes }}) };
                } else {
                    const x = em.captureExpr(n.cond.expr) catch |err| return self.rewordCond(err, mark);
                    switch (n.cond.kind) {
                        .some => try em.out.print(self.alloc(), "({s} ?? null) !== null", .{x}),
                        .is_null => try em.out.print(self.alloc(), "({s} ?? null) === null", .{x}),
                        .prong => em.prongTest(n.cond.patterns, x) catch |err| return self.rewordCond(err, mark),
                        .is_error => return self.flowFail(n.cond.expr.start, "the browser can't tell whether this fails, and whether the component returns here depends on it: only the server runs it. Call it in an event handler and keep the result in a state", .{}),
                        .bool_ => unreachable,
                    }
                    g = try em.truth(n.cond);
                }
                try em.w(" ? ");
                {
                    const m = try em.guard(g.yes);
                    defer em.unguard(m);
                    try self.treeInto(n.then, by_state or !by_server);
                }
                try em.w(" : ");
                const m = try em.guard(g.no);
                defer em.unguard(m);
                try self.treeInto(n.otherwise, by_state or !by_server);
                try em.w(")");
            },
        }
    }

    fn rewordCond(self: *CompGen, err: zx.Emitter.EmitError, mark: usize) zx.Emitter.EmitError {
        return self.reword(err, mark, "whether the component returns here depends on state, so the browser decides it, and it can't run this: {s}", .{});
    }

    fn flowFail(self: *CompGen, pos: usize, comptime fmt: []const u8, args: anytype) zx.Emitter.EmitError {
        try self.em.diags.append(self.alloc(), .{ .pos = pos, .code = code_flow, .message = try std.fmt.allocPrint(self.alloc(), fmt, args) });
        return error.Unsupported;
    }

    /// Says why code the translation refused (the last diagnostic) has to run in the browser at all.
    fn reword(self: *CompGen, err: zx.Emitter.EmitError, mark: usize, comptime fmt: []const u8, args: anytype) zx.Emitter.EmitError {
        if (err == error.Unsupported) for (self.em.diags.items[mark..]) |*d| if (d.code.len == 0) {
            d.code = code_flow;
            d.message = try std.fmt.allocPrint(self.alloc(), fmt, args ++ .{d.message});
        };
        return err;
    }

    /// Zig wants every local used: those only browser code reads now are, in the body.
    fn useLocals(self: *CompGen) !void {
        const a = self.alloc();
        for (self.body.decls.items) |d| {
            if (!d.read) continue;
            const use = try std.fmt.allocPrint(a, " _ = &{s};", .{d.name});
            if (d.kind == .local) {
                try self.fg.edits.append(a, .{ .start = d.after, .end = d.after, .text = use });
            } else if (d.body) |b| {
                if (b.kind == .block) {
                    const brace = std.mem.indexOfScalarPos(u8, self.source(), b.start, '{').? + 1;
                    try self.fg.edits.append(a, .{ .start = brace, .end = brace, .text = use });
                } else {
                    try self.fg.edits.append(a, .{ .start = b.start, .end = b.start, .text = try std.fmt.allocPrint(a, "{{{s} ", .{use}) });
                    try self.fg.edits.append(a, .{ .start = b.end, .end = b.end, .text = if (self.source()[b.end - 1] == ';') " }" else "; }" });
                }
            }
        }
    }

    // --- what browser code reads (zx.Host)

    fn pushGuards(ctx: *anyopaque, list: []const zx.Guard) error{OutOfMemory}!usize {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        const mark = self.guards.items.len;
        try self.guards.appendSlice(self.alloc(), list);
        if (list.len == 0) try self.guards.append(self.alloc(), .{ .id = browser_decides, .yes = true });
        return mark;
    }

    fn popGuards(ctx: *anyopaque, mark: usize) void {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        self.guards.shrinkRetainingCapacity(mark);
    }

    fn guardPermission(self: *CompGen, el: *const jsx.JsxElement) error{OutOfMemory}!void {
        if (!self.interactive) return;
        const at = el.getAttr("permission") orelse return;
        if (at.value != .string_lit) return;
        try self.guards.append(self.alloc(), .{ .id = try self.body.permissionId(at.value.string_lit), .yes = true });
    }

    /// The returns the code being translated can be in, with what is known where it is.
    fn relevant(self: *const CompGen) u64 {
        var mask = self.mask;
        for (self.body.rets.items) |r| {
            for (self.guards.items) |g| if (g.id != browser_decides and !self.canHold(g, r)) {
                mask &= ~(@as(u64, 1) << r.index);
            };
        }
        return mask;
    }

    fn canHold(self: *const CompGen, g: zx.Guard, r: *const flow.Ret) bool {
        if (self.body.conds.items[g.id].any) |any| {
            next: for (any) |way| {
                for (way) |x| if (!self.canHold(x, r)) continue :next;
                return true;
            }
            return false;
        }
        for (r.known) |k| if (g.id == k.id and g.yes != k.yes) return false;
        return true;
    }

    /// Whether the server has the value `d` has at `pos`, in every return that needs it.
    fn available(self: *const CompGen, d: *const flow.Decl, pos: usize) bool {
        if (d.kind == .param) return true;
        const mask = self.relevant();
        const count = d.assignsBefore(pos);
        for (self.body.rets.items) |r| {
            if (mask & (@as(u64, 1) << r.index) == 0) continue;
            if (r.start < d.after or r.start >= d.scope_end or d.assignsBefore(r.start) != count) return false;
        }
        return true;
    }

    fn addCap(self: *CompGen, js: []const u8, value: @FieldType(Cap, "value")) error{OutOfMemory}!void {
        try self.caps.append(self.alloc(), .{ .js = js, .value = value, .guards = try self.alloc().dupe(zx.Guard, self.guards.items) });
    }

    fn hostAssigned(ctx: *anyopaque, name: []const u8) error{OutOfMemory}!void {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        try self.addCap(name, .state);
    }

    fn hostIdent(ctx: *anyopaque, em: *zx.Emitter, e: *const zx.Expr, name: []const u8) zx.Emitter.EmitError!bool {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        const d = self.body.resolve(name, e.start) orelse {
            // A constant of the file, or a local of code that couldn't be read
            if (lookup(self, name) != .server_value) return false;
            try self.addCap(name, .{ .zig = name });
            try em.w("__p.");
            try em.w(name);
            return true;
        };
        if (d.kind == .state) {
            if (!em.call_member) for (em.calls) |c| if (std.mem.eql(u8, c, name)) {
                return em.failFmt(e.start, "'{s}' is a call: show {s}.data, {s}.loading, {s}.err, {s}.status, {s}.progress or {s}.code, and start it with {s}.run()", .{ name, name, name, name, name, name, name, name });
            };
            try self.addCap(name, .state);
            try em.w("__s.");
            try em.w(name);
            return true;
        }
        if (d.kind == .param and std.mem.endsWith(u8, d.type_src, "Node")) {
            try em.diags.append(self.alloc(), .{ .pos = e.start, .code = code_structure, .message = try std.fmt.allocPrint(self.alloc(), "'{s}' is markup from the server, and this is rendered by the browser (it changes with state, or has event handlers): put {{{s}}} in markup that doesn't change", .{ name, name }) });
            return error.Unsupported;
        }
        d.read = true;
        const markup = d.kind != .param and self.body.isMarkupDecl(d);
        if (!d.reactive and !markup and self.available(d, e.start)) {
            try self.addCap(name, .{ .zig = name });
            try em.w("__p.");
            try em.w(name);
            return true;
        }
        if (d.live and !d.in_browser) {
            d.in_browser = true;
            self.again = true;
        }
        try self.computed(em, d, e.start);
        return true;
    }

    /// `user.name` is sent as its value: not all of user.
    fn hostField(ctx: *anyopaque, em: *zx.Emitter, e: *const zx.Expr) zx.Emitter.EmitError!bool {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        const root = fieldRoot(e) orelse return false;
        if (em.isLocal(root)) return false;
        if (self.body.resolve(root, e.start)) |d| {
            if (d.reactive or d.kind == .state or !self.available(d, e.start) or self.body.isMarkupDecl(d) or std.mem.endsWith(u8, d.type_src, "Node")) return false;
            d.read = true;
        } else {
            for (self.fg.info().consts.items) |c| {
                if (std.mem.eql(u8, c.name, root)) break;
            } else return false;
            if (std.mem.eql(u8, root, "std") or std.mem.eql(u8, root, "lyn") or !(std.ascii.isUpper(root[0]) or lookup(self, root) == .server_value)) return false;
        }
        // (the same text can be another value elsewhere: a name is per return too)
        const key = try std.fmt.allocPrint(self.alloc(), "{s} {d}", .{ self.source()[e.start..e.end], if (self.body.resolve(root, e.start)) |d| d.id else std.math.maxInt(u32) });
        const entry = try self.fields.getOrPut(self.alloc(), key);
        const js = try std.fmt.allocPrint(self.alloc(), "__v{d}", .{entry.index});
        try self.addCap(js, .{ .zig = self.source()[e.start..e.end] });
        try em.w("__p.");
        try em.w(js);
        return true;
    }

    fn inMarkup(self: *const CompGen, pos: usize) bool {
        for (self.body.markup) |m| if (pos >= m[0] and pos < m[1]) return true;
        return false;
    }

    fn hostCond(ctx: *anyopaque, em: *zx.Emitter, c: zx.Cond) zx.Emitter.EmitError!?zx.Guard {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        if (em.recomputing and hasReturn(c.expr)) return null;
        const in_handler = em.async_ok;
        const d = (try self.decide(c, .{ .em = em, .handler = in_handler, .unsure = self.unsure(in_handler) })) orelse return null;
        if (d.unsafe) {
            // The server would run `rows[0].open` where the code around it says it may not: the browser decides,
            // and nothing may depend on the server's answer (see dataFor())
            if (c.kind != .bool_) return null;
            try em.expr(c.expr);
            return .{ .id = d.id, .yes = true };
        }
        const js = try std.fmt.allocPrint(self.alloc(), "__c{d}", .{d.id});
        try self.addCap(js, .{ .cond = d.id });
        try em.w("__p.");
        try em.w(js);
        return .{ .id = d.id, .yes = true };
    }

    /// Whether the code being translated runs only when the browser says so.
    fn unsure(self: *const CompGen, in_handler: bool) bool {
        if (in_handler) return true;
        for (self.guards.items) |g| if (g.id == browser_decides) return true;
        return false;
    }

    // --- what the server knows of a condition
    //
    // `if (show)` with `var show = n > 0; if (!admin) show = false;`: whether `show` can be true for this visitor is
    // the server's to say, and what only its branch reads is sent only then. A condition is true in one of some ways,
    // each a list of the server's conditions (a Formula); what the browser decides can always be either. Conditions on
    // state are in it too, by their text, as `if (open) show = admin; if (open and show)` is never true for a guest
    // whatever `show` was before; they are left out when it comes to what is sent (see settled()).

    /// Both ways of a condition, as far as the server knows.
    const Truth = struct { yes: Formula, no: Formula };

    const either: Truth = .{ .yes = always, .no = always };
    const neither: Truth = .{ .yes = never, .no = never };

    /// What is asked of a value: whether it is true, isn't null, or compares (`len`: its length) to another.
    const Asked = union(enum) { holds, some, cmp: struct { op: []const u8, with: *const zx.Expr, len: bool = false } };

    const Place = struct {
        /// Of browser code, whose names are its own first; null in the body of the component
        em: ?*const zx.Emitter = null,
        handler: bool = false,
        /// Runs only when something the browser decides says so
        unsure: bool = false,
        /// Code of the body, also when the browser runs it again: the items of its loops are the server's
        of_body: bool = true,
        /// State may change between two conditions: in a handler
        moving: bool = false,
        /// `if (source) |name|` around the expression
        captured: []const Captured = &.{},

        const Captured = struct { name: []const u8, source: ?*const zx.Expr };

        fn under(self: Place, dynamic: bool) Place {
            var p = self;
            p.unsure = self.unsure or dynamic;
            return p;
        }

        fn with(self: Place, a: std.mem.Allocator, name: ?[]const u8, from: ?*const zx.Expr) error{OutOfMemory}!Place {
            var p = self;
            p.captured = try std.mem.concat(a, Captured, &.{ self.captured, &.{.{ .name = name orelse return self, .source = from }} });
            return p;
        }

        fn capture(self: Place, name: []const u8) ?Captured {
            for (self.captured) |c| if (std.mem.eql(u8, c.name, name)) return c;
            return null;
        }
    };

    fn one(self: *CompGen, g: zx.Guard) error{OutOfMemory}!Formula {
        return self.alloc().dupe([]const zx.Guard, &.{try self.alloc().dupe(zx.Guard, &.{g})});
    }

    /// f or g
    fn anyOf(self: *CompGen, f: Formula, g: Formula) error{OutOfMemory}!Formula {
        if (isAlways(f) or isAlways(g)) return always;
        return self.simpler(try std.mem.concat(self.alloc(), []const zx.Guard, &.{ f, g }));
    }

    /// More than is worth working out: an error, if a value is sent because of it.
    fn tooMuch(self: *CompGen) error{OutOfMemory}!Formula {
        return (if (self.asking) |e| try self.lostAt(e) else try self.lostAtPos(self.fd.?.body_start)).yes;
    }

    /// f and g
    fn both(self: *CompGen, f: Formula, g: Formula) error{OutOfMemory}!Formula {
        if (isAlways(f)) return g;
        if (isAlways(g)) return f;
        self.trace_work += f.len * g.len;
        if (self.trace_work > 5000) return self.tooMuch();
        if (f.len * g.len > 200) {
            // Too much to keep apart
            const f2 = try self.settled(f);
            const g2 = try self.settled(g);
            if (f2.len * g2.len > 200) return self.tooMuch();
            if (isAlways(f2) or isAlways(g2) or f2.len * g2.len < f.len * g.len) return self.both(f2, g2);
        }
        var out: std.ArrayList([]const zx.Guard) = .empty;
        for (f) |x| next: for (g) |y| {
            var way: std.ArrayList(zx.Guard) = .empty;
            try way.appendSlice(self.alloc(), x);
            each: for (y) |b| {
                for (x) |a| if (a.id == b.id) {
                    if (a.yes != b.yes) continue :next;
                    continue :each;
                };
                try way.append(self.alloc(), b);
            }
            try out.append(self.alloc(), way.items);
        };
        return self.simpler(out.items);
    }

    /// The same without ways that say no more than another: `a or (a and b)` is `a`, `(a and b) or (!a and b)` is `b`.
    fn simpler(self: *CompGen, f: Formula) error{OutOfMemory}!Formula {
        const a = self.alloc();
        var ways: std.ArrayList([]const zx.Guard) = .empty;
        try ways.appendSlice(a, f);
        var i: usize = 0;
        again: while (i < ways.items.len) {
            for (ways.items, 0..) |other, j| {
                if (i == j) continue;
                const way = ways.items[i];
                var flipped: ?usize = null;
                const covers = for (other, 0..) |g, k| {
                    const at = for (way) |h| {
                        if (g.id == h.id) break h;
                    } else break false;
                    if (at.yes == g.yes) continue;
                    if (flipped != null) break false;
                    flipped = k;
                } else true;
                if (!covers) continue;
                if (flipped) |k| {
                    // `(!a and b) or (a and b and c)`: the second needs no `a`
                    const id = other[k].id;
                    var less: std.ArrayList(zx.Guard) = .empty;
                    for (way) |h| if (h.id != id) try less.append(a, h);
                    ways.items[i] = less.items;
                    i = 0;
                } else _ = ways.orderedRemove(i);
                continue :again;
            }
            i += 1;
        }
        return ways.items;
    }

    /// What is left of it when the browser may decide its conditions either way.
    fn settled(self: *CompGen, f: Formula) error{OutOfMemory}!Formula {
        const conds = self.body.conds.items;
        var out: std.ArrayList([]const zx.Guard) = .empty;
        for (f) |way| {
            var left: std.ArrayList(zx.Guard) = .empty;
            for (way) |g| if (conds[g.id].dynamic == null) try left.append(self.alloc(), g);
            try out.append(self.alloc(), left.items);
        }
        return self.simpler(out.items);
    }

    /// A condition on state: the same one wherever it is the same text and reads the same values.
    fn onState(self: *CompGen, e: *const zx.Expr, asked: Asked, at: Place) error{OutOfMemory}!Truth {
        if (at.moving or runsCode(e) or (asked == .cmp and runsCode(asked.cmp.with))) return either;
        const a = self.alloc();
        var key: std.ArrayList(u8) = .empty;
        var flipped = false;
        for ([_]?*const zx.Expr{ e, if (asked == .cmp) asked.cmp.with else null }) |part| for (try self.body.namesOf(part orelse continue)) |n| {
            if (n.where != .code or n.repeated or at.capture(n.name) != null) return either;
            const d = self.body.resolve(n.name, n.pos) orelse {
                if (at.em) |em| if (em.isLocal(n.name)) return either;
                continue;
            };
            switch (d.kind) {
                .state, .param => {},
                .local => {
                    if (d.assigns.items.len != 1 or d.assigns.items[0].kind != .set) return either;
                    for (d.assigns.items[0].ctls) |c| if (c.loop) return either;
                    try key.print(a, "{d} ", .{d.pos});
                },
                .capture, .item => return either,
            }
        };
        const src = self.source();
        const x = std.mem.trim(u8, src[strip(e).start..strip(e).end], " ");
        switch (asked) {
            .holds => if (strip(e).kind == .binary and opposite(strip(e).kind.binary.op) != null) {
                const b = strip(e).kind.binary;
                flipped = try self.comparison(&key, b.lhs, false, b.op, b.rhs);
            } else try key.appendSlice(a, x),
            .some => try key.print(a, "{s}\n?", .{x}),
            .cmp => |c| flipped = try self.comparison(&key, e, c.len, c.op, c.with),
        }
        const id = for (self.body.conds.items) |c| {
            if (c.dynamic) |k| if (std.mem.eql(u8, k, key.items)) break c.id;
        } else try self.body.newCond(.{ .id = 0, .cond = .{ .kind = .bool_, .expr = e }, .dynamic = key.items });
        return .{ .yes = try self.one(.{ .id = id, .yes = !flipped }), .no = try self.one(.{ .id = id, .yes = flipped }) };
    }

    /// Writes one name for `n > 0`, `0 < n` and their opposites `n <= 0` and `0 >= n`. Returns whether it is the opposite.
    fn comparison(self: *CompGen, key: *std.ArrayList(u8), lhs: *const zx.Expr, len: bool, op: []const u8, rhs: *const zx.Expr) error{OutOfMemory}!bool {
        const src = self.source();
        const turn = isLiteral(strip(lhs)) and !isLiteral(strip(rhs)) and !len;
        const l = strip(if (turn) rhs else lhs);
        const r = strip(if (turn) lhs else rhs);
        var o = if (turn) opposite(op).? else op;
        var flipped = false;
        if (std.mem.eql(u8, o, "!=")) {
            o = "==";
            flipped = true;
        } else if (o.len == 2 and o[0] != '=' and (len or (try self.isWhole(l) and try self.isWhole(r)))) {
            // (not of floats: nan is neither)
            o = if (o[0] == '<') ">" else "<";
            flipped = true;
        }
        try key.print(self.alloc(), "{s}{s}\n{s}\n{s}", .{ src[l.start..l.end], if (len) ".len" else "", o, src[r.start..r.end] });
        return flipped;
    }

    /// Whether `e` is an integer, as far as its declarations say.
    fn isWhole(self: *CompGen, e: *const zx.Expr) error{OutOfMemory}!bool {
        switch (e.kind) {
            .int_lit => return true,
            .member => |m| return std.mem.eql(u8, m.name, "len"),
            .builtin_call => |c| return std.mem.eql(u8, c.name, "@as") and c.args.len == 2 and isIntType(self.source()[c.args[0].start..c.args[0].end]),
            .ident => |name| {
                const d = self.body.resolve(name, e.start) orelse return false;
                if (d.type_src.len > 0 or d.kind == .param) return isIntType(d.type_src);
                if (d.kind != .state or d.assigns.items.len == 0) return false;
                const v = strip(d.assigns.items[0].value orelse return false);
                return v.kind == .call and v.kind.call.args.len > 0 and try self.isWhole(strip(v.kind.call.args[0]));
            },
            else => return false,
        }
    }

    /// A formula as guards, which all hold.
    fn asGuards(self: *CompGen, f: Formula) error{OutOfMemory}![]const zx.Guard {
        if (f.len == 1) return f[0];
        const id = for (self.body.conds.items) |c| {
            const any = c.any orelse continue;
            if (any.len != f.len) continue;
            for (any, f) |x, y| {
                if (!sameGuards(x, y)) break;
            } else break c.id;
        } else try self.body.newCond(.{ .id = 0, .cond = undefined, .any = f });
        return self.alloc().dupe(zx.Guard, &.{.{ .id = id, .yes = true }});
    }

    /// The server can't tell from `e`. Only an error if a value is sent because of it (see allOf()).
    fn lostAt(self: *CompGen, e: *const zx.Expr) error{OutOfMemory}!Truth {
        const id = for (self.body.conds.items) |c| {
            if (c.lost and c.cond.expr.start == e.start) break c.id;
        } else try self.body.newCond(.{ .id = 0, .cond = .{ .kind = .bool_, .expr = e }, .lost = true });
        const f = try self.one(.{ .id = id, .yes = true });
        return .{ .yes = f, .no = f };
    }

    const Decided = struct { id: u32, unsafe: bool };

    /// The condition as the server's, if nothing of it changes in the browser.
    fn decide(self: *CompGen, c: zx.Cond, at: Place) error{OutOfMemory}!?Decided {
        var names: std.ArrayList(flow.Name) = .empty;
        try names.appendSlice(self.alloc(), try self.body.namesOf(c.expr));
        if (names.items.len == 0) return null; // (a literal)
        for (c.patterns) |p| {
            try names.appendSlice(self.alloc(), try self.body.namesOf(p.from));
            if (p.to) |to| try names.appendSlice(self.alloc(), try self.body.namesOf(to));
        }
        if (!self.fixed(names.items, at)) return null;
        // (a part of the condition of an `if` of the body, or of a local's value, is Zig that runs there)
        const id = try self.body.condId(c, !self.inMarkup(c.expr.start));
        if (!self.body.conds.items[id].in_body and !plain(c.expr, at.handler)) return null;
        if (hasReturn(c.expr)) return null;

        var unsafe = false;
        if (at.unsure and mayFail(c.expr)) {
            const mask = self.relevant();
            const known = for (self.body.rets.items) |r| {
                if (mask & (@as(u64, 1) << r.index) == 0) continue;
                for (r.known) |k| {
                    if (k.id == id) break;
                } else break false;
            } else true;
            if (!known) {
                if (c.kind == .bool_ and splits(c.expr)) return null;
                try self.unsafe_conds.put(self.alloc(), id, {});
                unsafe = true;
            }
        }
        for (names.items) |n| if (self.body.resolve(n.name, n.pos)) |d| {
            d.read = true;
        };
        if (at.handler) try self.in_handlers.put(self.alloc(), id, {});
        return .{ .id = id, .unsafe = unsafe };
    }

    /// Whether the server has all of these.
    fn fixed(self: *CompGen, names: []const flow.Name, at: Place) bool {
        for (names) |n| {
            if (n.where != .code or n.repeated or at.capture(n.name) != null) return false;
            const d = self.body.resolve(n.name, n.pos) orelse {
                if (at.em) |em| if (em.isLocal(n.name)) return false;
                continue;
            };
            if (d.reactive or d.kind == .state or !self.available(d, n.pos)) return false;
        }
        return true;
    }

    fn hostTruth(ctx: *anyopaque, em: *zx.Emitter, c: zx.Cond) error{OutOfMemory}!zx.Emitter.Branches {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        const at: Place = .{ .em = em, .handler = em.async_ok, .unsure = self.unsure(em.async_ok), .of_body = em.recomputing, .moving = em.async_ok };
        self.trace_steps = 0;
        self.trace_work = 0;
        self.asking = c.expr;
        const t = try self.askCond(c, at);
        const last: zx.Guard = .{ .id = browser_decides, .yes = true };
        return .{
            .yes = try std.mem.concat(self.alloc(), zx.Guard, &.{ try self.asGuards(t.yes), &.{last} }),
            .no = try std.mem.concat(self.alloc(), zx.Guard, &.{ try self.asGuards(t.no), &.{last} }),
        };
    }

    /// How a value of `e` can be what is asked, and how it can't.
    fn ask(self: *CompGen, e: *const zx.Expr, asked: Asked, at: Place) error{OutOfMemory}!Truth {
        self.trace_steps += 1;
        if (self.trace_steps > 1500 or self.tracing.items.len > 60) return self.lostAt(e);
        if (e.kind == .paren) return self.ask(e.kind.paren, asked, at);
        // `show == false`: the other of `show`, when that is one of the two (an optional may be null)
        if (asked == .cmp and !asked.cmp.len and strip(asked.cmp.with).kind == .bool_lit and self.isBool(e)) {
            const t = try self.ask(e, .holds, at);
            return if (strip(asked.cmp.with).kind.bool_lit == std.mem.eql(u8, asked.cmp.op, "==")) t else not(t);
        }
        if (asked != .cmp) if (try self.decide(.{ .kind = if (asked == .holds) .bool_ else .some, .expr = e }, at)) |d| {
            return .{ .yes = try self.one(.{ .id = d.id, .yes = true }), .no = try self.one(.{ .id = d.id, .yes = false }) };
        };
        switch (e.kind) {
            .unary => |u| if (asked == .holds and std.mem.eql(u8, u.op, "!")) {
                const t = try self.ask(u.operand, .holds, at);
                return not(t);
            },
            .binary => |b| {
                if (std.mem.eql(u8, b.op, "orelse")) {
                    const l = try self.ask(b.lhs, .some, at);
                    const v = if (asked == .some) either else try self.ask(b.lhs, asked, at);
                    const r = if (b.rhs.kind == .return_expr) neither else try self.ask(b.rhs, asked, at.under(true));
                    if (asked == .some) return .{ .yes = try self.anyOf(l.yes, try self.both(l.no, r.yes)), .no = try self.both(l.no, r.no) };
                    return self.choice(l, v, r);
                }
                if (asked != .holds) return self.leaf(e, asked, at);
                if (std.mem.eql(u8, b.op, "and") or std.mem.eql(u8, b.op, "or") or std.mem.eql(u8, b.op, "&") or std.mem.eql(u8, b.op, "|")) {
                    const l = try self.ask(b.lhs, .holds, at);
                    const r = try self.ask(b.rhs, .holds, at.under(self.body.anyChanges(try self.body.namesOf(b.lhs), .code)));
                    if (b.op[0] == 'a' or b.op[0] == '&') return self.and_(l, r);
                    return .{ .yes = try self.anyOf(l.yes, try self.both(l.no, r.yes)), .no = try self.both(l.no, r.no) };
                }
                if (opposite(b.op) != null) return self.askCompared(e, b.lhs, b.op, b.rhs, at);
                if (std.mem.eql(u8, b.op, "^")) return self.askCompared(e, b.lhs, "!=", b.rhs, at);
            },
            .call => |c| if (asked == .holds and c.args.len == 3 and isPath(c.callee, "std.mem.eql")) return self.askCompared(e, c.args[1], "==", c.args[2], at),
            .if_expr => |f| {
                if (f.else_capture != null) return self.lostAt(e);
                const c = try self.ask(f.cond, if (f.capture != null) .some else .holds, at);
                const in = at.under(true);
                const then = try self.ask(f.then, asked, try in.with(self.alloc(), f.capture, f.cond));
                return self.choice(c, then, if (f.otherwise) |o| try self.ask(o, asked, in) else neither);
            },
            .switch_expr => |sw| {
                var out = neither;
                var rest = always;
                for (sw.prongs) |p| {
                    const c: Truth = if (p.patterns.len == 0) .{ .yes = always, .no = never } else try self.askProng(sw.subject, p.patterns, at);
                    const in = at.under(true);
                    const v = try self.ask(p.expr.?, asked, try in.with(self.alloc(), p.capture, null));
                    const taken = try self.both(rest, c.yes);
                    out = .{ .yes = try self.anyOf(out.yes, try self.both(taken, v.yes)), .no = try self.anyOf(out.no, try self.both(taken, v.no)) };
                    rest = try self.both(rest, c.no);
                }
                return out;
            },
            .block_expr, .opaque_code, .catch_expr => {
                // (its value is made by more than one expression)
                if (!self.body.anyChanges(try self.body.namesOf(e), .code) and !at.of_body) return either;
                return if (try self.mixes(e, at)) self.lostAt(e) else either;
            },
            .ident => |name| {
                if (at.capture(name)) |c| return if (c.source) |from| self.ask(from, asked, at) else self.lostAt(e);
                const d = self.body.resolve(name, e.start) orelse return self.leaf(e, asked, at);
                switch (d.kind) {
                    .state => return self.onState(e, asked, at),
                    .item => return if (d.reactive or !at.of_body) either else self.lostAt(e),
                    .param => {},
                    .capture => if (d.reactive or !self.available(d, e.start)) return self.ask(d.source.?, asked, at),
                    .local => if (d.reactive or !self.available(d, e.start)) return self.askLocal(d, e, asked, at),
                }
            },
            .member => if (try self.fieldValue(e, at)) |v| return self.ask(v, asked, at),
            else => {},
        }
        return self.leaf(e, asked, at);
    }

    /// `flags.show` of `const flags = .{ .show = admin and n > 0 };`: the value the field was given.
    fn fieldValue(self: *const CompGen, e: *const zx.Expr, at: Place) error{OutOfMemory}!?*const zx.Expr {
        if (e.kind != .member) return null;
        const obj = strip(e.kind.member.obj);
        const x = switch (obj.kind) {
            .ident => |name| blk: {
                if (at.capture(name) != null) return null;
                const d = self.body.resolve(name, e.start) orelse return null;
                if (d.kind != .local or (!d.reactive and self.available(d, e.start))) return null;
                if (d.assigns.items.len != 1 or d.assigns.items[0].kind != .set) return null;
                break :blk strip(d.assigns.items[0].value orelse return null);
            },
            .member => strip((try self.fieldValue(obj, at)) orelse return null),
            else => return null,
        };
        const fields = switch (x.kind) {
            .anon_struct => |f| f,
            .typed_struct => |t| t.fields,
            else => return null,
        };
        for (fields) |f| if (std.mem.eql(u8, f.name, e.kind.member.name)) return f.value;
        return null;
    }

    fn not(t: Truth) Truth {
        return .{ .yes = t.no, .no = t.yes };
    }

    /// `l and r` (made apart from where it is assigned: `x = .{ .yes = ..., .no = f(x.yes) }` would read the new one)
    fn and_(self: *CompGen, l: Truth, r: Truth) error{OutOfMemory}!Truth {
        return .{ .yes = try self.both(l.yes, r.yes), .no = try self.anyOf(l.no, try self.both(l.yes, r.no)) };
    }

    /// `if (c) then else otherwise`.
    fn choice(self: *CompGen, c: Truth, then: Truth, otherwise: Truth) error{OutOfMemory}!Truth {
        return .{
            .yes = try self.anyOf(try self.both(c.yes, then.yes), try self.both(c.no, otherwise.yes)),
            .no = try self.anyOf(try self.both(c.yes, then.no), try self.both(c.no, otherwise.no)),
        };
    }

    /// Whether `subject` is one of a prong's values.
    fn askProng(self: *CompGen, subject: *const zx.Expr, patterns: []const zx.Switch.Pattern, at: Place) error{OutOfMemory}!Truth {
        if (try self.decide(.{ .kind = .prong, .expr = subject, .patterns = patterns }, at)) |d| {
            return .{ .yes = try self.one(.{ .id = d.id, .yes = true }), .no = try self.one(.{ .id = d.id, .yes = false }) };
        }
        var out: Truth = .{ .yes = never, .no = always };
        for (patterns) |p| {
            var t = try self.askSide(subject, if (p.to != null) ">=" else "==", p.from, at);
            if (p.to) |to| {
                const u = try self.askSide(subject, "<=", to, at);
                t = try self.and_(t, u);
            }
            out = .{ .yes = try self.anyOf(out.yes, t.yes), .no = try self.both(out.no, t.no) };
        }
        return out;
    }

    fn askCompared(self: *CompGen, e: *const zx.Expr, lhs: *const zx.Expr, op: []const u8, rhs: *const zx.Expr, at: Place) error{OutOfMemory}!Truth {
        for ([_][2]*const zx.Expr{ .{ lhs, rhs }, .{ rhs, lhs } }) |x| {
            // `(admin and open) == true`
            if (strip(x[1]).kind == .bool_lit and self.isBool(strip(x[0]))) return self.askSide(x[0], op, x[1], at);
        }
        const equal = std.mem.eql(u8, op, "==");
        if ((equal or std.mem.eql(u8, op, "!=")) and self.isBool(strip(lhs)) and self.isBool(strip(rhs))) {
            // `show == admin`: both, or neither
            const r = try self.ask(rhs, .holds, at);
            const t = try self.choice(try self.ask(lhs, .holds, at), r, not(r));
            return if (equal) t else not(t);
        }
        if (self.followed(lhs, at)) return self.askSide(lhs, op, rhs, at);
        if (self.followed(rhs, at)) return self.askSide(rhs, opposite(op).?, lhs, at);
        return self.leaf(e, .holds, at);
    }

    fn askSide(self: *CompGen, x: *const zx.Expr, op: []const u8, with: *const zx.Expr, at: Place) error{OutOfMemory}!Truth {
        const equal = std.mem.eql(u8, op, "==");
        if (equal or std.mem.eql(u8, op, "!=")) {
            if (strip(with).kind == .null_lit) {
                const t = try self.ask(x, .some, at);
                return if (equal) not(t) else t;
            }
        }
        const s = strip(x);
        if (s.kind == .member and std.mem.eql(u8, s.kind.member.name, "len") and try self.fieldValue(s, at) == null) return self.ask(s.kind.member.obj, .{ .cmp = .{ .op = op, .with = with, .len = true } }, at);
        return self.ask(x, .{ .cmp = .{ .op = op, .with = with } }, at);
    }

    fn hostIsBool(ctx: *anyopaque, e: *const zx.Expr) bool {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        return self.isBool(e);
    }

    /// Whether `e` is true or false, and nothing else.
    fn isBool(self: *const CompGen, e: *const zx.Expr) bool {
        return self.isBoolIn(e, 0);
    }

    fn isBoolIn(self: *const CompGen, e: *const zx.Expr, depth: usize) bool {
        switch (e.kind) {
            .bool_lit => return true,
            .paren => |x| return self.isBoolIn(x, depth),
            .call => |c| return for ([_][]const u8{ "std.mem.eql", "std.mem.startsWith", "std.mem.endsWith", "std.ascii.eqlIgnoreCase" }) |p| {
                if (isPath(c.callee, p)) break true;
            } else false,
            .unary => |u| return std.mem.eql(u8, u.op, "!"),
            .binary => |b| return std.mem.eql(u8, b.op, "and") or std.mem.eql(u8, b.op, "or") or opposite(b.op) != null or
                (b.op.len == 1 and std.mem.indexOfScalar(u8, "&|^", b.op[0]) != null and (self.isBoolIn(b.lhs, depth) or self.isBoolIn(b.rhs, depth))),
            .if_expr => |f| return self.isBoolIn(f.then, depth) and f.otherwise != null and self.isBoolIn(f.otherwise.?, depth),
            .switch_expr => |sw| return for (sw.prongs) |p| {
                if (!self.isBoolIn(p.expr.?, depth)) break false;
            } else true,
            .ident => |name| {
                const d = self.body.resolve(name, e.start) orelse return false;
                if (d.type_src.len > 0 or d.kind == .param) return std.mem.eql(u8, d.type_src, "bool");
                if ((d.kind != .local and d.kind != .state) or depth > 3 or d.assigns.items.len == 0) return false;
                // (Zig gives it the type of its first value)
                const first = d.assigns.items[0];
                const v = strip(first.value orelse return false);
                if (d.kind == .state) return v.kind == .call and v.kind.call.args.len > 0 and self.isBoolIn(v.kind.call.args[0], depth + 1);
                return first.kind == .set and self.isBoolIn(v, depth + 1);
            },
            else => return false,
        }
    }

    /// Whether `x` is a value that ask() sees through: a local, or a choice.
    fn followed(self: *const CompGen, x: *const zx.Expr, at: Place) bool {
        return switch (strip(x).kind) {
            .ident => |name| at.capture(name) != null or if (self.body.resolve(name, x.start)) |d| (d.kind == .local or d.kind == .capture) and (d.reactive or !self.available(d, x.start)) else false,
            .if_expr, .switch_expr => true,
            .binary => |b| std.mem.eql(u8, b.op, "orelse"),
            .member => |m| (std.mem.eql(u8, m.name, "len") and self.followed(m.obj, at)) or (self.fieldValue(strip(x), at) catch null) != null,
            else => false,
        };
    }

    /// The value of a local where `e` reads it: after each assignment, the new value if that ran, else the one before.
    fn askLocal(self: *CompGen, d: *flow.Decl, e: *const zx.Expr, asked: Asked, from: Place) error{OutOfMemory}!Truth {
        // (a value made from itself in a loop: what it can be comes from the others it is given)
        for (self.tracing.items) |t| if (t.d == d and t.pos == e.start) return neither;
        try self.tracing.append(self.alloc(), .{ .d = d, .pos = e.start });
        defer _ = self.tracing.pop();

        const read: Reading = .{ .d = d, .e = e, .asked = asked, .at = .{ .unsure = from.unsure, .moving = from.moving } };
        // The loops that the value is read in and changed in, from the outside in
        var loops: std.ArrayList(flow.Ctl) = .empty;
        for (d.assigns.items) |x| for (read.ctlsOf(x)) |c| if (c.loop and read.within(c)) {
            for (loops.items, 0..) |l, i| {
                if (l.start == c.start) break;
                if (l.start > c.start) {
                    try loops.insert(self.alloc(), i, c);
                    break;
                }
            } else try loops.append(self.alloc(), c);
        };

        var now = neither;
        for (d.assigns.items) |x| if (read.before(x) and read.loopOf(x) == null) {
            now = try self.assigned(read, x, now, null);
        };
        for (loops.items) |l| {
            // What an earlier round left
            var left = neither;
            for (d.assigns.items) |x| for (x.ctls) |c| if (c.loop and c.start == l.start) {
                left = try self.assigned(read, x, left, l);
            };
            now = try self.eitherOf(now, left);
            for (d.assigns.items) |x| if (read.before(x) and read.loopOf(x) == l.start) {
                now = try self.assigned(read, x, now, null);
            };
        }
        return now;
    }

    const Reading = struct {
        d: *const flow.Decl,
        e: *const zx.Expr,
        asked: Asked,
        at: Place,

        /// What decides whether `x` runs, once the local is declared
        fn ctlsOf(self: Reading, x: flow.Assign) []const flow.Ctl {
            const own = if (self.d.assigns.items.len > 0) self.d.assigns.items[0].ctls.len else 0;
            return x.ctls[@min(own, x.ctls.len)..];
        }

        fn within(self: Reading, c: flow.Ctl) bool {
            return c.start < self.e.start and self.e.start < c.end;
        }

        fn before(self: Reading, x: flow.Assign) bool {
            // (the value of `show = show and admin` reads the one before)
            return x.pos < self.e.start and !(x.value != null and x.value.?.start <= self.e.start and self.e.start < x.value.?.end);
        }

        /// The innermost loop around both.
        fn loopOf(self: Reading, x: flow.Assign) ?usize {
            var out: ?usize = null;
            for (self.ctlsOf(x)) |c| if (c.loop and self.within(c)) {
                out = c.start;
            };
            return out;
        }
    };

    fn eitherOf(self: *CompGen, l: Truth, r: Truth) error{OutOfMemory}!Truth {
        return .{ .yes = try self.anyOf(l.yes, r.yes), .no = try self.anyOf(l.no, r.no) };
    }

    /// What the value is after `x`, when it was `now` before. In an earlier round of `round`, or else in this one.
    fn assigned(self: *CompGen, read: Reading, x: flow.Assign, now: Truth, round: ?flow.Ctl) error{OutOfMemory}!Truth {
        var in = read.at;
        const did = (try self.runs(read, x, round, &in)) orelse return now;
        const v: Truth = switch (x.kind) {
            .set => if (x.value) |value| try self.ask(value, read.asked, in) else neither,
            .op => blk: {
                if (read.asked == .holds and x.op.len == 2 and (x.op[0] == '&' or x.op[0] == '|')) {
                    const t = try self.ask(x.value.?, .holds, in);
                    break :blk if (x.op[0] == '&') try self.and_(now, t) else not(try self.and_(not(now), not(t)));
                }
                // (more or less than it was)
                break :blk if (try self.body.assignChanges(x) or (try self.body.namesOf(x.value.?)).len == 0) either else try self.lostAt(x.value.?);
            },
            .many, .field, .call, .inner => if (x.value != null and !try self.mixes(x.value.?, in)) either else try self.lostAt(x.value orelse read.e),
        };
        var ran = did.truth;
        if (did.list) |pos| {
            // A loop over the server's list: whether it has anything in it isn't known. With a condition that compares
            // its items with state it is the browser that looks through the list
            const unknown = (try self.lostAtPos(pos)).yes;
            const no = try self.anyOf(ran.no, unknown);
            const by_state = did.by_state or self.looksThrough(if (x.value) |value| try self.body.namesOf(value) else &.{});
            ran = .{ .yes = if (by_state) did.truth.yes else try self.both(did.truth.yes, unknown), .no = no };
        }
        return self.choice(ran, v, now);
    }

    /// `x.id == selected` in a loop: an item of it (or a counter), and state.
    fn looksThrough(self: *const CompGen, names: []const flow.Name) bool {
        if (!self.body.anyChanges(names, .code)) return false;
        return for (names) |n| {
            const d = self.body.resolve(n.name, n.pos) orelse continue;
            if (d.kind == .item or (d.kind == .local and d.assigns.items.len > 1)) break true;
        } else false;
    }

    /// `i < rows.len` or `it.next()`: goes through a list, and says nothing else.
    fn onlyCounts(self: *const CompGen, e: *const zx.Expr) bool {
        const x = strip(e);
        const counter = switch (x.kind) {
            .binary => |b| if (opposite(b.op) != null) strip(b.lhs) else return false,
            .call => |c| if (c.args.len == 0 and c.callee.kind == .member) c.callee.kind.member.obj else return false,
            else => return false,
        };
        if (counter.kind != .ident) return false;
        const d = self.body.resolve(counter.kind.ident, counter.start) orelse return false;
        return d.kind == .local and !d.reactive and d.assigns.items.len > 1;
    }

    const Run = struct {
        truth: Truth,
        /// Something on state decides it too
        by_state: bool = false,
        /// Where a loop starts that may have nothing to do
        list: ?usize = null,
    };

    /// Whether `x` ran when the value is read; null: not at all.
    fn runs(self: *CompGen, read: Reading, x: flow.Assign, round: ?flow.Ctl, in: *Place) error{OutOfMemory}!?Run {
        var out: Run = .{ .truth = .{ .yes = always, .no = never } };
        var first: ?usize = null; // the first that isn't known to have let it through
        for (read.ctlsOf(x)) |c| {
            const around = if (round) |l| c.start <= l.start and c.end >= l.end else read.within(c);
            if (around) {
                if (!c.loop and !(c.from <= read.e.start and read.e.start < c.to)) return null; // (it's in the other branch)
                if (!c.loop or c.jumps.len == 0) continue;
            }
            if (first == null) first = c.start;
            const r = try self.askCtl(c, around, in.*);
            if (!c.loop and self.looksThrough(c.names)) out.by_state = true;
            if (r.list) |l| out.list = l;
            out.truth = try self.and_(out.truth, r.truth);
            in.* = in.under(c.loop or self.body.anyChanges(c.names, .code));
        }
        // if (!admin) return ...; before it, in one of those
        if (first) |start| for (x.known) |k| {
            const t = (try self.askKnown(x, k, start, in.*)) orelse continue;
            out.truth = try self.and_(out.truth, t);
        };
        return out;
    }

    /// Whether code under `c` runs (`around`: only whether a `break` or `continue` left it out).
    fn askCtl(self: *CompGen, c: flow.Ctl, around: bool, in: Place) error{OutOfMemory}!Run {
        var out: Run = .{ .truth = .{ .yes = always, .no = never } };
        if (!c.loop) {
            out.truth = switch (c.on) {
                .other => if (self.body.anyChanges(c.names, .code)) either else try self.lostAtPos(c.start),
                .cond => |i| blk: {
                    const t = try self.ask(i.expr, if (i.some) .some else .holds, in);
                    break :blk if (i.yes) t else not(t);
                },
                .prong => |i| try self.askTaken(i.of, i.index, in),
            };
            return out;
        }
        if (!around) {
            if (c.while_cond) |cond| {
                if (self.onlyCounts(cond.expr)) out.list = c.start else out.truth = try self.ask(cond.expr, if (cond.some) .some else .holds, in);
            }
            if (self.body.anyChanges(c.lists, .code)) out.truth = either else if (c.lists.len > 0) out.list = c.start;
        }
        for (c.jumps) |j| {
            const t = try self.ask(j, .holds, in.under(true));
            out.truth = try self.and_(out.truth, if (try self.undecided(t)) either else try self.lostAt(j));
        }
        return out;
    }

    /// What a condition whose branch left the component says of `x`, if it is in what starts at `start`.
    fn askKnown(self: *CompGen, x: flow.Assign, k: zx.Guard, start: usize, in: Place) error{OutOfMemory}!?Truth {
        const cond = self.body.conds.items[k.id].cond;
        if (cond.expr.start <= start) return null;
        for (x.ctls) |c| switch (c.on) {
            .other => {},
            .cond => |i| if (i.expr.start == cond.expr.start) return null,
            .prong => |i| if (i.of.subject.start == cond.expr.start) return null,
        };
        const t = try self.askCond(cond, in);
        return if (k.yes) t else not(t);
    }

    fn askCond(self: *CompGen, c: zx.Cond, at: Place) error{OutOfMemory}!Truth {
        return switch (c.kind) {
            .bool_ => self.ask(c.expr, .holds, at),
            .some => self.ask(c.expr, .some, at),
            .is_null => not(try self.ask(c.expr, .some, at)),
            .is_error => if (self.body.anyChanges(try self.body.namesOf(c.expr), .code)) either else self.lostAt(c.expr),
            .prong => self.askProng(c.expr, c.patterns, at),
        };
    }

    fn lostAtPos(self: *CompGen, pos: usize) error{OutOfMemory}!Truth {
        const e = try self.alloc().create(zx.Expr);
        e.* = .{ .start = pos, .end = pos, .kind = .undefined_lit };
        return self.lostAt(e);
    }

    fn askTaken(self: *CompGen, sw: *const zx.Switch, index: usize, at: Place) error{OutOfMemory}!Truth {
        if (sw.prongs[index].patterns.len > 0) return self.askProng(sw.subject, sw.prongs[index].patterns, at);
        var out: Truth = .{ .yes = always, .no = never };
        for (sw.prongs) |p| if (p.patterns.len > 0) {
            const t = try self.askProng(sw.subject, p.patterns, at);
            out = try self.and_(out, not(t));
        };
        return out;
    }

    /// What can be said of a value as it is written.
    fn leaf(self: *CompGen, e: *const zx.Expr, asked: Asked, at: Place) error{OutOfMemory}!Truth {
        if (e.kind == .undefined_lit) return neither;
        if (foldAsked(e, asked)) |yes| return if (yes) .{ .yes = always, .no = never } else .{ .yes = never, .no = always };
        const names = try self.body.namesOf(e);
        const others = if (asked == .cmp) try self.body.namesOf(asked.cmp.with) else &.{};
        for ([_][]const flow.Name{ names, others }) |list| for (list) |n| {
            // (an item of a list in markup: the browser decides for each)
            if (at.capture(n.name) != null or n.repeated) return either;
            const d = self.body.resolve(n.name, n.pos) orelse {
                if (at.em) |em| if (em.isLocal(n.name)) return either;
                continue;
            };
            if (d.kind == .item and !at.of_body) return either;
        };
        if (self.body.anyChanges(names, .code) or self.body.anyChanges(others, .code)) {
            if (try self.mixes(e, at) or (asked == .cmp and try self.mixes(asked.cmp.with, at))) return self.lostAt(e);
            return self.onState(e, asked, at);
        }
        // The server's value
        if (asked != .cmp) return if (at.of_body) self.lostAt(e) else either;
        const c = asked.cmp;
        if (!self.fixed(names, at) or !self.fixed(others, at) or hasCall(e) or hasCall(c.with) or (at.unsure and (mayFail(e) or mayFail(c.with)))) return self.lostAt(e);
        const a = self.alloc();
        const x = try oneLine(a, self.source()[e.start..e.end]);
        const y = try oneLine(a, self.source()[c.with.start..c.with.end]);
        const text = if (c.len)
            try std.fmt.allocPrint(a, "({s}).len {s} ({s})", .{ x, c.op, y })
        else if (c.op.len == 2 and c.op[1] == '=' and (c.op[0] == '=' or c.op[0] == '!'))
            try std.fmt.allocPrint(a, "{s}lyn.lynz.same({s}, {s})", .{ if (c.op[0] == '!') "!" else "", x, y })
        else
            try std.fmt.allocPrint(a, "({s}) {s} ({s})", .{ x, c.op, y });
        const id = for (self.body.conds.items) |info| {
            if (info.zig) |z| if (std.mem.eql(u8, z, text)) break info.id;
        } else try self.body.newCond(.{ .id = 0, .cond = .{ .kind = .bool_, .expr = e }, .zig = text, .risky = mayFail(e) or mayFail(c.with) });
        for ([_][]const flow.Name{ names, others }) |list| for (list) |n| if (self.body.resolve(n.name, n.pos)) |d| {
            d.read = true;
        };
        return .{ .yes = try self.one(.{ .id = id, .yes = true }), .no = try self.one(.{ .id = id, .yes = false }) };
    }

    const Parts = struct {
        /// The server chooses between values
        chosen: bool = false,
        /// One of them is the same whatever the state is
        steady: bool = false,
        /// And is the server's (not a literal)
        own: bool = false,
    };

    /// Whether the value of `e`, which depends on state, may still be up to who the visitor is.
    fn mixes(self: *CompGen, e: *const zx.Expr, at: Place) error{OutOfMemory}!bool {
        var parts: Parts = .{};
        try self.partsOf(e, at, &parts, false);
        return parts.own or (parts.chosen and parts.steady);
    }

    fn partsOf(self: *CompGen, e: *const zx.Expr, at: Place, parts: *Parts, is_value: bool) error{OutOfMemory}!void {
        self.trace_steps += 1;
        if (self.trace_steps > 1500) {
            parts.own = true;
            return;
        }
        const names = try self.body.namesOf(e);
        if (!self.body.anyChanges(names, .code)) {
            if (is_value) {
                if (names.len > 0) parts.own = true else if (e.kind != .undefined_lit) parts.steady = true;
            }
            return;
        }
        switch (e.kind) {
            .paren => |x| return self.partsOf(x, at, parts, is_value),
            .if_expr => |f| {
                if (!try self.undecided(try self.ask(f.cond, if (f.capture != null) .some else .holds, at))) parts.chosen = true;
                try self.partsOf(f.then, at, parts, true);
                if (f.otherwise) |o| try self.partsOf(o, at, parts, true);
                return;
            },
            .switch_expr => |sw| {
                for (sw.prongs) |p| {
                    if (p.patterns.len > 0 and !try self.undecided(try self.askProng(sw.subject, p.patterns, at))) parts.chosen = true;
                    try self.partsOf(p.expr.?, at, parts, true);
                }
                return;
            },
            .binary => |b| if (std.mem.eql(u8, b.op, "and") or std.mem.eql(u8, b.op, "or")) {
                if (!try self.undecided(try self.ask(e, .holds, at))) {
                    parts.chosen = true;
                    parts.steady = true;
                }
                return;
            } else {
                // (`orelse` gives one of two values)
                const is_choice = std.mem.eql(u8, b.op, "orelse");
                try self.partsOf(b.lhs, at, parts, is_value and is_choice);
                return self.partsOf(b.rhs, at, parts, is_choice);
            },
            .ident => |name| if (self.body.resolve(name, e.start)) |d| if (d.kind == .local) {
                for (self.tracing.items) |t| if (t.d == d and t.pos == e.start) return;
                try self.tracing.append(self.alloc(), .{ .d = d, .pos = e.start });
                defer _ = self.tracing.pop();
                const read: Reading = .{ .d = d, .e = e, .asked = .holds, .at = .{ .unsure = true } };
                for (d.assigns.items) |x| {
                    if (!read.before(x) and read.loopOf(x) == null) continue;
                    for (read.ctlsOf(x)) |c| if (!try self.undecided((try self.askCtl(c, read.within(c), read.at)).truth)) {
                        parts.chosen = true;
                    };
                    if (x.value) |v| try self.partsOf(v, read.at, parts, true);
                }
                return;
            },
            .unary => |u| return self.partsOf(u.operand, at, parts, false),
            .deref, .unwrap => |x| return self.partsOf(x, at, parts, false),
            .member => |m| return self.partsOf((try self.fieldValue(e, at)) orelse m.obj, at, parts, false),
            .index => |x| {
                try self.partsOf(x.obj, at, parts, false);
                return self.partsOf(x.idx, at, parts, false);
            },
            .slice => |x| {
                try self.partsOf(x.obj, at, parts, false);
                try self.partsOf(x.from, at, parts, false);
                return if (x.to) |to| self.partsOf(to, at, parts, false);
            },
            .call => |c| {
                try self.partsOf(c.callee, at, parts, false);
                for (c.args) |x| try self.partsOf(x, at, parts, false);
                return;
            },
            .builtin_call => |c| {
                for (c.args) |x| try self.partsOf(x, at, parts, false);
                return;
            },
            .anon_struct => |fields| {
                for (fields) |f| try self.partsOf(f.value, at, parts, true);
                return;
            },
            .typed_struct => |t| {
                for (t.fields) |f| try self.partsOf(f.value, at, parts, true);
                return;
            },
            .anon_list => |items| {
                for (items) |x| try self.partsOf(x, at, parts, true);
                return;
            },
            .typed_list => |t| {
                for (t.items) |x| try self.partsOf(x, at, parts, true);
                return;
            },
            .block_expr, .catch_expr, .opaque_code => for (names) |n| {
                // Statements: if the server has a say in them, it isn't known which
                if (n.where != .code or n.repeated) continue;
                const d = self.body.resolve(n.name, n.pos) orelse continue;
                if (d.kind != .state and d.kind != .item and !d.reactive) parts.own = true;
            },
            else => {},
        }
        for (names) |n| if (self.body.resolve(n.name, n.pos)) |d| if (d.kind == .local and d.reactive) {
            const x = try self.alloc().create(zx.Expr);
            x.* = .{ .start = n.pos, .end = n.pos + n.name.len, .kind = .{ .ident = d.name } };
            try self.partsOf(x, at, parts, false);
        };
    }

    /// Whether it is all the browser's.
    fn undecided(self: *CompGen, t: Truth) error{OutOfMemory}!bool {
        return isAlways(try self.settled(t.yes)) and isAlways(try self.settled(t.no));
    }

    /// `v = secret; if (!admin) v = "";`: who isn't an admin never sees the first value, so it isn't needed.
    fn hostNeeded(ctx: *anyopaque, s: *const zx.Stmt) error{OutOfMemory}!?zx.Need {
        const self: *CompGen = @ptrCast(@alignCast(ctx));
        const x = self.computing orelse return null;
        const d = x.decl;
        const first = for (d.assigns.items) |a| {
            if (a.pos >= s.start and a.pos < s.end) break a;
        } else return null;
        // (in a loop: what comes after it, as what is in it may come round again)
        var from = s.end;
        var after = s.end;
        for (first.ctls) |c| if (c.loop and c.start < s.start and c.start >= d.pos) {
            from = @min(from, c.start);
            after = @max(after, c.end);
        };
        // (nothing of the server's in it)
        for (if (first.value) |v| try self.body.namesOf(v) else &.{}) |n| {
            const y = self.body.resolve(n.name, n.pos) orelse break;
            if (y.kind != .state) break;
        } else return null;
        self.trace_steps = 0;
        self.trace_work = 0;
        self.asking = first.value;
        var need: Formula = always;
        for (d.assigns.items, 0..) |a, i| {
            if (i >= x.count or a.pos < after or a.kind != .set or a.value == null) continue;
            if (namesDecl(self, try self.body.namesOf(a.value.?), d)) continue;
            // Read by something else before that?
            if (try self.readBetween(d, from, a.pos)) continue;
            var same_place: usize = 0;
            const apart = while (same_place < a.ctls.len and same_place < first.ctls.len and first.ctls[same_place].start < s.start) : (same_place += 1) {
                const c = a.ctls[same_place];
                const f = first.ctls[same_place];
                if (c.start != f.start) break false;
                if (!sameBranch(c, f)) break true;
            } else false;
            if (apart) continue;
            var ran: Truth = .{ .yes = always, .no = never };
            var at: Place = .{ .unsure = self.unsure(false) };
            const skip = for (a.ctls[same_place..]) |c| {
                if (namesDecl(self, c.names, d)) break true;
                const t = try self.askCtl(c, false, at);
                if (t.list != null) break true;
                ran = try self.and_(ran, t.truth);
                at = at.under(c.loop or self.body.anyChanges(c.names, .code));
            } else false;
            if (!skip) need = try self.both(need, ran.no);
        }
        // if (!admin) return ...; before it, in the same branch
        if (first.ctls.len > 0) for (first.known) |k| {
            const t = (try self.askKnown(first, k, first.ctls[0].start, .{ .unsure = self.unsure(false) })) orelse continue;
            need = try self.both(need, t.yes);
        };
        need = try self.settled(need);
        if (isAlways(need)) return null;
        // (the browser must not run it without what it reads: `secret[0..3]`)
        var js: std.ArrayList(u8) = .empty;
        for (need, 0..) |way, i| {
            if (i > 0) try js.appendSlice(self.alloc(), " || ");
            for (way, 0..) |g, k| {
                const name = try std.fmt.allocPrint(self.alloc(), "__c{d}", .{g.id});
                if (!self.body.conds.items[g.id].lost) try self.addCap(name, .{ .cond = g.id });
                try js.print(self.alloc(), "{s}{s}__p.{s}", .{ if (k > 0) " && " else "", if (g.yes) "" else "!", name });
            }
        }
        return .{ .js = try std.fmt.allocPrint(self.alloc(), "({s})", .{if (need.len == 0) "false" else js.items}), .guards = try self.asGuards(need) };
    }

    fn namesDecl(self: *const CompGen, names: []const flow.Name, d: *const flow.Decl) bool {
        for (names) |n| if (self.body.resolve(n.name, n.pos) == d) return true;
        return false;
    }

    /// Whether code of the body between the two reads `d`, other than to give it a new value.
    fn readBetween(self: *CompGen, d: *const flow.Decl, from: usize, to: usize) error{OutOfMemory}!bool {
        for (self.body.decls.items) |other| if (other != d) for (other.assigns.items) |a| if (a.pos >= from and a.pos < to) {
            if (a.value) |v| if (namesDecl(self, try self.body.namesOf(v), d)) return true;
            for (a.ctls) |c| if (c.start >= from and namesDecl(self, c.names, d)) return true;
        };
        return false;
    }

    // --- locals the browser computes again

    /// Writes a call of the function that gives `d` as it is at `pos`.
    fn computed(self: *CompGen, em: *zx.Emitter, d: *flow.Decl, pos: usize) zx.Emitter.EmitError!void {
        const a = self.alloc();
        const mask = self.relevant();
        const count = d.assignsBefore(pos);
        var anywhere = false;
        for (self.guards.items) |g| if (g.id == browser_decides) {
            anywhere = true;
        };
        const x = for (self.derived.items) |x| {
            if (x.decl == d and x.count == count and x.mask == mask and x.anywhere == anywhere) break x;
        } else blk: {
            const x = try a.create(Derived);
            x.* = .{ .decl = d, .count = count, .mask = mask, .anywhere = anywhere };
            try self.derived.append(a, x);
            try self.compute(em, x);
            break :blk x;
        };
        if (!x.done) return self.flowFail(pos, "'{s}' is computed from itself in a way the browser can't follow: compute it in one expression", .{d.name});
        try em.w(x.name);
        try em.w("(__s, __p)");
        for (x.caps) |c| try self.caps.append(a, .{ .js = c.js, .value = c.value, .guards = try std.mem.concat(a, zx.Guard, &.{ self.guards.items, c.guards }) });
    }

    fn compute(self: *CompGen, em: *zx.Emitter, x: *Derived) zx.Emitter.EmitError!void {
        const a = self.alloc();
        const d = x.decl;
        const saved = em.*;
        const saved_caps = self.caps;
        const saved_guards = self.guards;
        const saved_mask = self.mask;
        const saved_computing = self.computing;
        self.computing = x;
        em.out = .empty;
        em.locals = .empty;
        em.async_ok = false;
        em.lambda_depth = 0;
        em.value_label = null;
        em.recomputing = true;
        em.callee = null;
        self.caps = .empty;
        self.guards = .empty;
        if (x.anywhere) try self.guards.append(a, .{ .id = browser_decides, .yes = true });
        self.mask = x.mask;
        defer {
            em.out = saved.out;
            em.locals = saved.locals;
            em.async_ok = saved.async_ok;
            em.lambda_depth = saved.lambda_depth;
            em.value_label = saved.value_label;
            em.recomputing = saved.recomputing;
            em.callee = saved.callee;
            self.caps = saved_caps;
            self.guards = saved_guards;
            self.mask = saved_mask;
            self.computing = saved_computing;
        }
        const mark = em.diags.items.len;
        self.computeInto(em, d, x.count) catch |err| {
            if (d.reactive) return self.reword(err, mark, "'{s}' depends on state, so the browser computes it again when the state changes, and it can't run this: {s}", .{d.name});
            if (self.body.isMarkupDecl(d)) return self.reword(err, mark, "'{s}' is in markup the browser renders again, so the browser renders it too, and it can't run this: {s}", .{d.name});
            return self.reword(err, mark, "'{s}' is computed after a return that depends on state (or only in one branch), and markup the browser can switch to reads it: the server may not have computed it. Compute it before the first such if (the browser can't do it instead: {s})", .{d.name});
        };
        x.js = em.out.items;
        x.caps = self.caps.items;
        // The same code for another return
        for (self.derived.items) |y| if (y.done and y.decl == d and std.mem.eql(u8, y.js, x.js)) {
            x.name = y.name;
        };
        if (x.name.len == 0) {
            var n: usize = 0;
            for (self.derived.items) |y| if (y.done) {
                n += 1;
            };
            x.name = try std.fmt.allocPrint(a, "$d{d}", .{n});
            try self.derived_js.print(a, "const {s} = {s};", .{ x.name, x.js });
        }
        x.done = true;
    }

    fn computeInto(self: *CompGen, em: *zx.Emitter, d: *flow.Decl, count: usize) zx.Emitter.EmitError!void {
        if (d.kind == .item) return self.flowFail(d.pos, "'{s}' comes from code here that only the server runs, and what reads it depends on state: compute what you need in a local before it", .{d.name});
        if (d.kind == .capture) {
            try em.w("(__s, __p) => (");
            try em.expr(d.source.?);
            return em.w(")");
        }
        const before = d.assigns.items[0..@min(count, d.assigns.items.len)];
        if (before.len == 0) return self.flowFail(d.pos, "'{s}' has no value yet where it is read", .{d.name});
        if (before.len == 1 and before[0].kind == .set and before[0].value != null) {
            try em.w("(__s, __p) => (");
            try em.expr(before[0].value.?);
            return em.w(")");
        }
        // The statements that make its value, run again
        var end = d.pos + 1;
        for (before) |x| {
            end = @max(end, x.pos + 1);
            // (the rest of a loop too: what the next round starts with, and its breaks)
            for (x.ctls) |c| if (c.loop and c.start >= d.pos) {
                end = @max(end, c.end);
            };
        }
        var steps: Steps = .{ .cg = self, .d = d, .end = end };
        const list = try steps.collect();
        try em.w("(__s, __p) => {");
        try em.stmtsOpen(list);
        try em.w("return ");
        try em.localName(d.name);
        try em.w(";}");
    }

    /// The statements of the body that make the value of a local, up to `end`, without the rest.
    const Steps = struct {
        cg: *CompGen,
        d: *flow.Decl,
        end: usize,
        vars: std.ArrayList(*flow.Decl) = .empty,

        fn collect(self: *Steps) zx.Emitter.EmitError![]const *zx.Stmt {
            const a = self.cg.alloc();
            const body = self.cg.body;
            try self.vars.append(a, self.d);
            while (true) {
                var first = self.d.index;
                for (self.vars.items) |v| {
                    if (v.list.ptr == self.d.list.ptr) first = @min(first, v.index);
                    // (the one that brings state in first: `p.* = n`, not `const p = &x`)
                    for ([_]bool{ true, false }) |by_state| for (v.assigns.items) |x| if (x.pos < self.end and (!by_state or try self.bringsState(v, x))) switch (x.kind) {
                        .set, .op, .many => {},
                        .field => return self.cg.flowFail(x.pos, "'{s}' depends on state, and the browser can't follow a change of one of its fields or items: assign the whole value with =", .{v.name}),
                        .call, .inner => return self.cg.flowFail(x.pos, "'{s}' depends on state, and the browser can't follow how it is changed here (by a call, through a pointer, or in code it can't run): compute it with = and if/else, or keep it in a lyn.state that the event handlers change", .{v.name}),
                    };
                }
                var out: std.ArrayList(*zx.Stmt) = .empty;
                for (self.d.list[first..]) |s| {
                    if (s.start >= self.end) break;
                    if (try self.keep(s, false)) |k| try out.append(a, k);
                }
                var added = false;
                for (out.items) |s| for (try body.namesOfStmt(s)) |n| {
                    if (n.buffer or n.where == .handler) continue;
                    const y = body.resolve(n.name, n.pos) orelse continue;
                    if (y.kind != .local or self.has(y)) continue;
                    const start = self.d.list[first].start;
                    var needed = y.pos > start and y.list.ptr != self.d.list.ptr; // declared in one of the statements
                    if (!needed) for (y.assigns.items) |x| {
                        if (x.pos > n.pos and x.pos < self.end) needed = true;
                        for (x.ctls) |c| if (c.loop and c.start >= start and n.pos >= c.start and n.pos < c.end) {
                            needed = true;
                        };
                    };
                    if (!needed) continue;
                    if (y.pos < start and y.list.ptr != self.d.list.ptr) return self.cg.flowFail(n.pos, "'{s}' is read here and changed again later, so the browser can't tell which value '{s}' needs: give each value a const of its own", .{ y.name, self.d.name });
                    try self.vars.append(a, y);
                    added = true;
                };
                if (!added) return out.items;
            }
        }

        fn bringsState(self: *const Steps, d: *const flow.Decl, x: flow.Assign) error{OutOfMemory}!bool {
            for (if (x.value) |e| try self.cg.body.namesOf(e) else &.{}) |n| {
                if (n.where == .code and self.cg.body.changes(n) and self.cg.body.resolve(n.name, n.pos) != d) return true;
            }
            return false;
        }

        fn has(self: *const Steps, d: *const flow.Decl) bool {
            for (self.vars.items) |v| if (v == d) return true;
            return false;
        }

        fn new(self: *Steps, s: *const zx.Stmt, kind: zx.Stmt.Kind) error{OutOfMemory}!*zx.Stmt {
            const p = try self.cg.alloc().create(zx.Stmt);
            p.* = .{ .start = s.start, .end = s.end, .kind = kind };
            return p;
        }

        fn declares(self: *const Steps, s: *const zx.Stmt) bool {
            for (self.vars.items) |v| if (v.pos == s.start and v.kind == .local) return true;
            return false;
        }

        /// The part of `s` that makes the values, or null.
        fn keep(self: *Steps, s: *zx.Stmt, in_loop: bool) error{OutOfMemory}!?*zx.Stmt {
            const body = self.cg.body;
            if (s.start >= self.end) return null;
            switch (s.kind) {
                .var_decl => return if (self.declares(s)) s else null,
                .destructure => |t| {
                    var any = self.declares(s);
                    for (t.targets) |x| if (x.expr) |e| if (flow.rootName(e)) |n| if (body.resolve(n, e.start)) |d| if (self.has(d)) {
                        any = true;
                    };
                    if (!any) return null;
                    for (body.decls.items) |d| if (d.pos == s.start and d.kind == .local and !self.has(d)) try self.vars.append(self.cg.alloc(), d);
                    return s;
                },
                .assign => |x| {
                    const d = body.resolve(flow.rootName(x.target) orelse return null, x.target.start) orelse return null;
                    return if (self.has(d)) s else null;
                },
                .break_stmt, .continue_stmt, .break_value => return if (in_loop) s else null,
                .block => |b| {
                    const list = try self.keepAll(b.stmts, in_loop or b.label != null);
                    if (!self.changesAny(list)) if (!(in_loop and list.len > 0)) return null;
                    return try self.new(s, .{ .block = .{ .label = b.label, .stmts = list } });
                },
                .if_stmt => |f| {
                    const then = try self.keep(f.then, in_loop);
                    const otherwise = if (f.otherwise) |o| try self.keep(o, in_loop) else null;
                    if (then == null and otherwise == null) return null;
                    return try self.new(s, .{ .if_stmt = .{ .cond = f.cond, .capture = f.capture, .then = then orelse try self.new(f.then, .{ .block = .{ .label = null, .stmts = &.{} } }), .else_capture = f.else_capture, .otherwise = otherwise } });
                },
                .switch_stmt => |sw| {
                    const prongs = try self.cg.alloc().dupe(zx.Switch.Prong, sw.prongs);
                    var any = false;
                    for (prongs) |*p| {
                        const k = try self.keep(p.stmt.?, in_loop);
                        if (k != null) any = true;
                        p.stmt = k orelse try self.new(p.stmt.?, .{ .block = .{ .label = null, .stmts = &.{} } });
                    }
                    if (!any) return null;
                    const copy = try self.cg.alloc().create(zx.Switch);
                    copy.* = .{ .subject = sw.subject, .prongs = prongs };
                    return try self.new(s, .{ .switch_stmt = copy });
                },
                .while_stmt => |loop| {
                    const inner = try self.keep(loop.body, true);
                    const cont = if (loop.cont) |c| try self.keep(c, true) else null;
                    if (cont == null and (inner == null or !self.changesAny(&.{inner.?}))) return null;
                    return try self.new(s, .{ .while_stmt = .{ .label = loop.label, .cond = loop.cond, .capture = loop.capture, .cont = cont, .body = inner orelse try self.new(loop.body, .{ .block = .{ .label = null, .stmts = &.{} } }) } });
                },
                .for_stmt => |f| {
                    const inner = try self.keep(f.body, true) orelse return null;
                    if (!self.changesAny(&.{inner})) return null;
                    return try self.new(s, .{ .for_stmt = .{ .label = f.label, .inputs = f.inputs, .captures = f.captures, .body = inner } });
                },
                // (what they change is reported in collect())
                .discard, .expr, .return_stmt, .opaque_code => return null,
            }
        }

        fn keepAll(self: *Steps, list: []const *zx.Stmt, in_loop: bool) error{OutOfMemory}![]const *zx.Stmt {
            var out: std.ArrayList(*zx.Stmt) = .empty;
            for (list) |s| if (try self.keep(s, in_loop)) |k| try out.append(self.cg.alloc(), k);
            return out.items;
        }

        /// Whether more is left of the code than its breaks.
        fn changesAny(self: *const Steps, list: []const *zx.Stmt) bool {
            for (list) |s| switch (s.kind) {
                .break_stmt, .continue_stmt, .break_value => {},
                .block => |b| if (self.changesAny(b.stmts)) return true,
                .if_stmt => |f| if (self.changesAny(&.{f.then}) or (f.otherwise != null and self.changesAny(&.{f.otherwise.?}))) return true,
                .switch_stmt => |sw| for (sw.prongs) |p| if (self.changesAny(&.{p.stmt.?})) return true,
                else => return true,
            };
            return false;
        }
    };

    // --- what the island starts with

    const Sent = struct {
        js: []const u8,
        value: @FieldType(Cap, "value"),
        /// What each piece of code that reads it is guarded by: none needed when one has no guards
        ways: std.ArrayList([]const zx.Guard) = .empty,
        always: bool = false,
    };

    /// What of `guards` is still open in return `r`: one of the results must hold, none is never.
    fn openWays(self: *CompGen, guards: []const zx.Guard, r: *const flow.Ret, may_be_lost: bool) Err!Formula {
        self.trace_work = 0;
        var out: Formula = always;
        for (guards) |g| {
            if (g.id == browser_decides) continue;
            const info = self.body.conds.items[g.id];
            if (info.lost and may_be_lost) continue;
            out = try self.both(out, if (info.any) |any| any else try self.one(g));
        }
        var open: std.ArrayList([]const zx.Guard) = .empty;
        next: for (out) |way| {
            var left: std.ArrayList(zx.Guard) = .empty;
            each: for (way) |g| {
                if (self.body.conds.items[g.id].dynamic != null or (may_be_lost and self.body.conds.items[g.id].lost)) continue;
                for (r.known) |k| if (k.id == g.id) {
                    if (k.yes != g.yes) continue :next;
                    continue :each;
                };
                try left.append(self.alloc(), g);
            }
            try open.append(self.alloc(), left.items);
        }
        return self.simpler(open.items);
    }

    /// The data of the island as return `r` renders it: its state, the server values its browser code reads, its live
    /// values. What only code the server ruled out reads isn't in it.
    fn dataFor(self: *CompGen, r: *const flow.Ret) Err![]const u8 {
        const a = self.alloc();
        const bit = @as(u64, 1) << r.index;
        var sent: std.StringArrayHashMapUnmanaged(Sent) = .empty;
        var used: std.StringArrayHashMapUnmanaged(void) = .empty; // states any return's code uses
        for (self.pieces.items) |p| for (p.caps) |c| {
            if (c.value == .state) try used.put(a, c.js, {});
            if (p.mask & bit == 0) continue;
            const open = try self.openWays(c.guards, r, c.value == .cond);
            if (open.len == 0) continue;
            const entry = try sent.getOrPut(a, c.js);
            if (!entry.found_existing) entry.value_ptr.* = .{ .js = c.js, .value = c.value };
            try entry.value_ptr.ways.appendSlice(a, open);
        };
        for (sent.values()) |*x| {
            const ways = try self.simpler(x.ways.items);
            x.ways = .empty;
            try x.ways.appendSlice(a, ways);
            x.always = isAlways(ways);
        }

        var lets: std.ArrayList(u8) = .empty;
        var written: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;

        var data: std.ArrayList(u8) = .empty;
        // (an empty `.{}` would be sent as `[]`: lyn.lynz.empty is `{}`)
        try data.appendSlice(a, ".{ .state = ");
        var n: usize = 0;
        var live: std.ArrayList(u8) = .empty;
        var gated_state: std.ArrayList(u8) = .empty;
        for (self.states.items) |s| {
            const d = for (self.body.decls.items) |d| {
                if (d.kind == .state and std.mem.eql(u8, d.name, s.name)) break d;
            } else null;
            if (d) |x| if (x.pos > r.start) continue; // declared after this return
            var only_if: []const u8 = "";
            if (s.kind != .context and used.contains(s.name)) {
                const x = sent.get(s.name) orelse continue;
                if (self.byPermission(x) and s.kind == .state) {
                    try self.gate(&gated_state, x, s.name, r, &lets, &written);
                    continue;
                }
                if (!x.always) only_if = try self.anyWay(x.ways.items, r, &lets, &written);
            }
            if (s.kind == .call) {
                for (call_slots) |slot| {
                    try data.print(a, "{s} .@\"{s}${s}\" = {s}.{s}", .{ if (n > 0) "," else ".{", s.name, slot.zig, s.name, slot.zig });
                    n += 1;
                }
                continue;
            }
            const text = if (only_if.len == 0) s.name else try std.fmt.allocPrint(a, "if ({s}) lyn.lynz.some({s}) else null", .{ only_if, s.name });
            try data.print(a, "{s} .{s} = {s}", .{ if (n > 0) "," else ".{", s.name, text });
            n += 1;
            if (s.kind == .live or s.kind == .live_channel or s.kind == .live_job) try self.liveInto(&live, s, only_if);
        }
        try data.appendSlice(a, if (n == 0) "lyn.lynz.empty" else " }");

        try data.appendSlice(a, ", .props = ");
        n = 0;
        var gated: std.ArrayList(u8) = .empty;
        for (sent.values()) |x| {
            if (x.value == .state) continue;
            if (x.value == .cond) try self.letCond(x.value.cond, r, &lets, &written);
            const value = if (x.value == .cond) x.js else try oneLine(a, x.value.zig);
            if (self.byPermission(x)) {
                try self.gate(&gated, x, value, r, &lets, &written);
                continue;
            }
            const only_if = if (x.always) "" else try self.anyWay(x.ways.items, r, &lets, &written);
            const text = if (only_if.len == 0) value else try std.fmt.allocPrint(a, "if ({s}) lyn.lynz.some({s}) else null", .{ only_if, value });
            try data.print(a, "{s} .{s} = {s}", .{ if (n > 0) "," else ".{", x.js, text });
            n += 1;
        }
        try data.appendSlice(a, if (n == 0) "lyn.lynz.empty" else " }");
        if (gated_state.items.len > 0) try data.print(a, ", .gated_state = .{{{s} }}", .{std.mem.trimEnd(u8, gated_state.items, ",")});
        if (gated.items.len > 0) try data.print(a, ", .gated_props = .{{{s} }}", .{std.mem.trimEnd(u8, gated.items, ",")});
        if (live.items.len > 0) try data.print(a, ", .live = .{{{s} }}", .{live.items});
        try data.appendSlice(a, " }");
        if (lets.items.len == 0) return data.items;
        const label = self.fg.label();
        return std.fmt.allocPrint(a, "__lynz_d{d}: {{ {s}break :__lynz_d{d} {s}; }}", .{ label, lets.items, label, data.items });
    }

    fn byPermission(self: *const CompGen, x: Sent) bool {
        if (!x.always) for (x.ways.items) |way| for (way) |g| if (self.body.conds.items[g.id].permission != null) return true;
        return false;
    }

    /// A value only markup with a `permission` reads: who gets that markup gets the value, when the page is rendered.
    fn gate(self: *CompGen, out: *std.ArrayList(u8), x: Sent, value: []const u8, r: *const flow.Ret, lets: *std.ArrayList(u8), written: *std.AutoArrayHashMapUnmanaged(u32, void)) Err!void {
        const a = self.alloc();
        next: for (x.ways.items, 0..) |way, i| {
            for (x.ways.items[0..i]) |w2| if (sameGuards(w2, way)) continue :next;
            const only_if = try self.allOf(way, r, lets, written);
            try out.print(a, " .{{ \"{s}\", ", .{x.js});
            if (std.mem.eql(u8, only_if, "true")) try out.print(a, "lyn.lynz.some({s})", .{value}) else try out.print(a, "if ({s}) lyn.lynz.some({s}) else null", .{ only_if, value });
            try out.appendSlice(a, ", &[_][]const u8{");
            var n: usize = 0;
            for (way) |g| if (self.body.conds.items[g.id].permission) |key| {
                if (n > 0) try out.appendSlice(a, ", ");
                n += 1;
                try appendZigString(a, out, key);
            };
            try out.appendSlice(a, "} },");
        }
    }

    fn liveInto(self: *CompGen, out: *std.ArrayList(u8), s: StateVar, only_if: []const u8) Err!void {
        const a = self.alloc();
        try out.print(a, "{s} .{s} = ", .{ if (out.items.len > 0) "," else "", s.name });
        if (only_if.len > 0) try out.print(a, "if ({s}) lyn.lynz.some(", .{only_if});
        try out.appendSlice(a, ".{ .channels = .{");
        const chans: []const []const u8 = if (s.kind == .live) s.live_channels else &.{s.key};
        if (s.kind == .live_job) {
            try out.print(a, "lyn.lynz.jobChannel({s}, {s})", .{ s.key, s.name });
        } else for (chans, 0..) |c, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try appendZigString(a, out, c);
        }
        try out.appendSlice(a, "}");
        if (s.kind == .live) {
            try out.appendSlice(a, ", .rpc = ");
            try appendZigString(a, out, s.live_rpc);
            try out.appendSlice(a, ", .args = .{");
            for (s.live_args, 0..) |arg, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, arg);
            }
            try out.appendSlice(a, "}");
        }
        try out.appendSlice(a, " }");
        if (only_if.len > 0) try out.appendSlice(a, ") else null");
    }

    /// `__c1 and !__c2`: what the guards (but permissions) say, in Zig.
    fn allOf(self: *CompGen, way: []const zx.Guard, r: *const flow.Ret, lets: *std.ArrayList(u8), written: *std.AutoArrayHashMapUnmanaged(u32, void)) Err![]const u8 {
        const a = self.alloc();
        var out: std.ArrayList(u8) = .empty;
        for (way) |g| {
            const info = self.body.conds.items[g.id];
            if (info.permission != null) continue;
            if (info.lost) return self.fail(info.cond.expr.start, code_flow, "a condition depends on this, and the server can't tell from it whether the condition can hold for this visitor, so it can't tell whether to send the values it guards: give the local a value with =, if/else or switch (a bool in each branch), or write what the server decides as a condition of its own (if (is_admin and show))");
            if (self.unsafe_conds.contains(g.id)) return self.fail(info.cond.expr.start, code_flow, "this condition reads no state, so the server decides it and sends only what it lets through, but it may not be safe to evaluate where the code around it isn't run: compute it in a const before the code that depends on state (const ok = ...;), and use that");
            for (self.letting.items) |id| if (id == g.id) return self.fail(info.cond.expr.start, code_flow, "the server decides this condition, but whether it may be evaluated depends on another one that depends on it: compute it in a const before the code that depends on state (const ok = ...;), and use that");
            try self.letCond(g.id, r, lets, written);
            if (out.items.len > 0) try out.appendSlice(a, " and ");
            try out.print(a, "{s}__c{d}", .{ if (g.yes) "" else "!", g.id });
        }
        return if (out.items.len == 0) "true" else out.items;
    }

    /// What one of them must say; "" when one needs nothing (but a permission).
    fn anyWay(self: *CompGen, ways: []const []const zx.Guard, r: *const flow.Ret, lets: *std.ArrayList(u8), written: *std.AutoArrayHashMapUnmanaged(u32, void)) Err![]const u8 {
        const a = self.alloc();
        var out: std.ArrayList(u8) = .empty;
        next: for (ways, 0..) |way, i| {
            for (ways[0..i]) |w2| if (sameGuards(w2, way)) continue :next;
            const all = try self.allOf(way, r, lets, written);
            if (std.mem.eql(u8, all, "true")) return "";
            if (out.items.len > 0) try out.appendSlice(a, " or ");
            if (std.mem.indexOfScalar(u8, all, ' ') != null and ways.len > 1) try out.print(a, "({s})", .{all}) else try out.appendSlice(a, all);
        }
        return out.items;
    }

    /// Declares `__c<id>`: what the server decides of a condition in return `r`.
    fn letCond(self: *CompGen, id: u32, r: *const flow.Ret, lets: *std.ArrayList(u8), written: *std.AutoArrayHashMapUnmanaged(u32, void)) Err!void {
        if (written.contains(id)) return;
        try written.put(self.alloc(), id, {});
        const a = self.alloc();
        for (r.known) |k| if (k.id == id) return lets.print(a, "const __c{d} = {}; ", .{ id, k.yes });
        // Only where the code it is in runs: `user.?.admin` under `if (user != null)`
        var ways: std.ArrayList([]const zx.Guard) = .empty;
        for (self.pieces.items) |p| {
            if (p.mask & (@as(u64, 1) << r.index) == 0) continue;
            for (p.caps) |c| if (c.value == .cond and c.value.cond == id) {
                try ways.appendSlice(a, try self.openWays(c.guards, r, true));
            };
        }
        const info = &self.body.conds.items[id];
        // (it is only sent where it is read, see dataFor(): what can be evaluated anywhere needs no more than that)
        var only_if: []const u8 = "";
        if (info.risky or mayFail(info.cond.expr) or hasCall(info.cond.expr)) {
            // (`x and id` where `id` itself is read: that is `x`)
            for (ways.items) |*way| {
                var others: std.ArrayList(zx.Guard) = .empty;
                for (way.*) |g| if (g.id != id) try others.append(a, g);
                way.* = others.items;
            }
            try self.letting.append(a, id);
            defer _ = self.letting.pop();
            only_if = try self.anyWay(try self.simpler(ways.items), r, lets, written);
        }
        if (info.zig) |text| {
            if (only_if.len > 0) return lets.print(a, "const __c{d} = ({s}) and ({s}); ", .{ id, only_if, text });
            return lets.print(a, "const __c{d} = ({s}); ", .{ id, text });
        }
        const e = info.cond.expr;
        const in_handler = self.in_handlers.contains(id);
        const text = try oneLine(a, if (in_handler) try self.serverText(e) else self.source()[e.start..e.end]);
        var value: []const u8 = undefined;
        if (info.cond.kind == .prong) {
            var pats: std.ArrayList(u8) = .empty;
            for (info.cond.patterns) |p| try pats.print(a, "{s}, ", .{self.source()[p.from.start..if (p.to) |to| to.end else p.from.end]});
            value = try std.fmt.allocPrint(a, "switch ({s}) {{ {s} => true, else => false }}", .{ text, std.mem.trimEnd(u8, pats.items, ", ") });
        } else {
            value = try std.fmt.allocPrint(a, "lyn.lynz.holds({s})", .{text});
            const replaced = for (self.fg.edits.items) |ed| {
                if (ed.end > ed.start and ed.start <= e.start and ed.end >= e.end) break true;
            } else false;
            if (info.in_body and hasCall(e) and !replaced) {
                // It may have run in the body: not a second time
                if (!info.noted) {
                    info.noted = true;
                    const top = self.fd.?.body_start + 1;
                    try self.fg.edits.append(a, .{ .start = top, .end = top, .text = try std.fmt.allocPrint(a, " var __lynz_c{d}: ?bool = null;", .{id}) });
                    try self.fg.edits.append(a, .{ .start = e.start, .end = e.start, .text = try std.fmt.allocPrint(a, "lyn.lynz.note(&__lynz_c{d}, (", .{id}) });
                    try self.fg.edits.append(a, .{ .start = e.end, .end = e.end, .text = "))" });
                }
                value = try std.fmt.allocPrint(a, "(__lynz_c{d} orelse {s})", .{ id, value });
            }
            if (info.cond.kind == .is_null or info.cond.kind == .is_error) value = try std.fmt.allocPrint(a, "!{s}", .{value});
        }
        if (only_if.len > 0) {
            try lets.print(a, "const __c{d} = ({s}) and {s}; ", .{ id, only_if, value });
        } else try lets.print(a, "const __c{d} = {s}; ", .{ id, value });
    }

    /// A handler's condition as the server can evaluate it: `role == "admin"` compares the text, as in the browser.
    fn serverText(self: *CompGen, e: *const zx.Expr) error{OutOfMemory}![]const u8 {
        const a = self.alloc();
        switch (e.kind) {
            .paren => |x| return std.fmt.allocPrint(a, "({s})", .{try self.serverText(x)}),
            .unary => |u| if (std.mem.eql(u8, u.op, "!")) return std.fmt.allocPrint(a, "!lyn.lynz.holds({s})", .{try self.serverText(u.operand)}),
            .binary => |b| {
                const l = try self.serverText(b.lhs);
                const r = try self.serverText(b.rhs);
                if (std.mem.eql(u8, b.op, "and") or std.mem.eql(u8, b.op, "or")) return std.fmt.allocPrint(a, "lyn.lynz.holds({s}) {s} lyn.lynz.holds({s})", .{ l, b.op, r });
                if ((std.mem.eql(u8, b.op, "==") or std.mem.eql(u8, b.op, "!=")) and b.lhs.kind != .null_lit and b.rhs.kind != .null_lit) return std.fmt.allocPrint(a, "{s}lyn.lynz.same({s}, {s})", .{ if (b.op[0] == '!') "!" else "", l, r });
            },
            else => {},
        }
        return self.source()[e.start..e.end];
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
            else if (std.mem.startsWith(u8, after, "liveJob("))
                .live_job
            else if (std.mem.startsWith(u8, after, "call(") or std.mem.startsWith(u8, after, "fetch("))
                .call
            else
                null;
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
                var text: std.ArrayList(u8) = .empty;
                if (kind == .context) {
                    try text.appendSlice(a, "lyn.lynz.context(");
                    try appendZigString(a, &text, sv.key);
                    try text.appendSlice(a, ", ");
                } else try text.appendSlice(a, "lyn.lynz.state(");
                try self.fg.edits.append(a, .{ .start = pos, .end = args[1].start, .text = text.items });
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
                _ = try self.fg.importName(self.fg.p.findServerFn(self.fg.file, fname).?.file, fname);
                var live_args: std.ArrayList([]const u8) = .empty;
                for (fetch.kind.call.args) |arg| try live_args.append(a, src[arg.start..arg.end]);
                sv.live_channels = channels.items;
                sv.live_rpc = fname;
                sv.live_args = live_args.items;
                try self.fg.edits.append(a, .{ .start = pos, .end = args[1].start, .text = "lyn.lynz.orNull(" });
            },
            .live_job => {
                if (args.len != 1) return self.fail(pos, code_structure, "write it as lyn.liveJob(ref): the reference lyn.queue.dispatch gave");
                sv.key = src[args[0].start..args[0].end];
                sv.job_ref = args[0];
                try self.fg.edits.append(a, .{ .start = pos, .end = pos + "lyn.liveJob".len, .text = "lyn.lynz.liveJob" });
            },
            .call => {
                const fetches = std.mem.startsWith(u8, src[pos + 4 ..], "fetch(");
                const usage_call = if (fetches)
                    "write it as lyn.fetch(Type, \"/api/url\", .{ .method = \"POST\", .body = draft, .lazy = true }): the type of the answer's JSON, the URL, and the options method, body, headers, credentials and lazy"
                else
                    "write it as lyn.call(save, .{ draft }, .{ .lazy = true }): a server function, its arguments, and the option lazy (wait for run())";
                if (args.len < 1 or args.len > 3 or (fetches and args.len < 2)) return self.fail(pos, code_structure, usage_call);
                if (std.mem.indexOfScalar(u8, name, '$') != null or name[0] == '@') return self.fail(pos, code_structure, usage_call);
                var lazy = false;
                if (args.len == 3) {
                    switch (args[2].kind) {
                        .anon_struct => |fields| sv.call_opts = fields,
                        .anon_list => |items| if (items.len > 0) return self.fail(args[2].start, code_structure, usage_call),
                        else => return self.fail(args[2].start, code_structure, usage_call),
                    }
                    for (sv.call_opts) |o| {
                        const known = if (std.mem.eql(u8, o.name, "lazy")) true else fetches and for ([_][]const u8{ "method", "body", "headers", "credentials" }) |k| {
                            if (std.mem.eql(u8, o.name, k)) break true;
                        } else false;
                        if (!known) return self.fail(o.value.start, code_structure, usage_call);
                        if (std.mem.eql(u8, o.name, "lazy")) {
                            if (o.value.kind != .bool_lit) return self.fail(o.value.start, code_structure, "lazy is true or false");
                            lazy = o.value.kind.bool_lit;
                        }
                    }
                }
                if (fetches) {
                    sv.call_url = args[1];
                } else {
                    if (args[0].kind != .ident) return self.fail(args[0].start, code_structure, usage_call);
                    sv.call_fn = args[0].kind.ident;
                    if (self.fg.p.findServerFn(self.fg.file, sv.call_fn) == null) return self.failFmt(args[0].start, code_structure, "'{s}' is not a server function of this project (a pub fn that doesn't return lyn.Node)", .{sv.call_fn});
                    try self.fg.p.expose(self.fg.file, args[0].start, sv.call_fn);
                    _ = try self.fg.importName(self.fg.p.findServerFn(self.fg.file, sv.call_fn).?.file, sv.call_fn);
                    if (args.len > 1) sv.call_args = switch (args[1].kind) {
                        .anon_list => |items| items,
                        .anon_struct => |f| if (f.len == 0) &.{} else return self.fail(args[1].start, code_structure, usage_call),
                        else => return self.fail(args[1].start, code_structure, usage_call),
                    };
                }
                // The server only needs the type: the browser makes the call
                try self.fg.edits.append(a, .{ .start = pos, .end = args[0].start, .text = if (fetches) "lyn.lynz.callOf(" else "lyn.lynz.callState(" });
                try self.fg.edits.append(a, .{ .start = args[0].end, .end = call.end, .text = if (lazy) ", false)" else ", true)" });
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

    /// Whether markup's code src[start..end] shows what changes with state, so the browser keeps it up to date.
    fn readsState(self: *CompGen, start: usize, end: usize) Err!bool {
        if (!self.interactive) return false;
        return self.body.anyChanges(try self.body.namesOfText(start, end, .markup), .code_and_markup);
    }

    // --- markup on the server

    /// What is written next belongs on the line of the source that has `pos`: Zig's errors, and those of a running app,
    /// name it.
    fn onLine(self: *CompGen, out: *std.ArrayList(u8), pos: usize) !void {
        try out.print(self.alloc(), "\x01{d}\x01", .{pos});
    }

    /// Code of the source as it is, on its own line.
    fn wAsIs(self: *CompGen, out: *std.ArrayList(u8), start: usize, end: usize) !void {
        try self.onLine(out, start);
        try self.w(out, self.source()[start..end]);
    }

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
        const mark = self.guards.items.len;
        defer self.guards.shrinkRetainingCapacity(mark);
        if (mode == .island) try self.guardPermission(el);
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
                    if (mode == .island and try self.readsState(start, start + x.len)) {
                        if (el_id == null) el_id = self.nextEl();
                        try self.addAttrBinding(el_id.?, at.name, x);
                    }
                    try self.onLine(&attrs, start);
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
        try self.onLine(out, el.start_loc.offset);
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

    fn isHandlerName(name: []const u8) bool {
        return name.len > 2 and name[0] == 'o' and name[1] == 'n' and std.ascii.isUpper(name[2]);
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
            if (t.tag != .punct) continue;
            // `onClick={...}`: that code runs in the browser
            if (n >= 3 and std.mem.eql(u8, src[t.start..t.end], "{") and isHandlerName(src[toks[n - 3].start..toks[n - 3].end]) and
                std.mem.eql(u8, src[toks[n - 2].start..toks[n - 2].end], "="))
            {
                var depth: usize = 1;
                while (depth > 0) {
                    const h = lex.next();
                    if (h.tag == .eof) return;
                    if (h.tag != .punct) continue;
                    if (std.mem.eql(u8, src[h.start..h.end], "{") or std.mem.eql(u8, src[h.start..h.end], ".{")) depth += 1;
                    if (std.mem.eql(u8, src[h.start..h.end], "}")) depth -= 1;
                }
                n = 0;
                continue;
            }
            if (!std.mem.eql(u8, src[t.start..t.end], "(")) continue;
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

    /// `x` without a comment at its end, which would hide what is written behind it.
    fn withoutLastComment(self: *CompGen, x: []const u8) []const u8 {
        const start = self.offsetOf(x);
        var lex = zx.Lexer{ .src = self.source(), .pos = start, .limit = start + x.len };
        var end: usize = 0;
        while (true) {
            const t = lex.next();
            if (t.tag == .eof) break;
            end = t.end - start;
        }
        return if (end > 0 and std.mem.startsWith(u8, std.mem.trimStart(u8, x[end..], " \t\r\n"), "//")) x[0..end] else x;
    }

    fn zigExprChild(self: *CompGen, out: *std.ArrayList(u8), given: []const u8, mode: Mode) Err!void {
        const x = self.withoutLastComment(given);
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
            if (mode == .island and (try self.readsState(start, end) or zx.hasHandlerAttr(self.source(), start, end))) {
                const n = self.nextSlot();
                try self.addBlock(n, e);
                try self.onLine(out, start);
                try out.print(self.alloc(), "lyn.lynz.block({d}, ", .{n});
                try self.zigMarkup(out, e, .block_server);
                try self.w(out, ")");
                return;
            }
            return self.zigMarkup(out, e, if (mode == .island) .static else mode);
        }
        if (mode == .island and try self.readsState(start, end)) {
            const e = parsed orelse try self.parseOrFail(start, end);
            const n = self.nextSlot();
            if (self.body.isMarkup(e)) {
                // A local that holds markup
                try self.addBlock(n, e);
                try self.onLine(out, start);
                try out.print(self.alloc(), "lyn.lynz.block({d}, ", .{n});
                try self.zigMarkup(out, e, .block_server);
                try self.w(out, ")");
                return;
            }
            try self.addText(n, e);
            try self.onLine(out, start);
            try out.print(self.alloc(), "lyn.lynz.textSlot({d}, (", .{n});
            try self.w(out, x);
            try self.w(out, "))");
            return;
        }
        try self.onLine(out, start);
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
                try self.onLine(out, e.start);
                try self.w(out, "(if (");
                try self.wAsIs(out, f.cond.start, f.cond.end);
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
                try self.wAsIs(out, c.args[0].start, c.args[0].end);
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
        if (e.kind == .switch_expr and containsJsx(e)) {
            const sw = e.kind.switch_expr;
            try self.w(out, "(switch (");
            try self.wAsIs(out, sw.subject.start, sw.subject.end);
            try self.w(out, ") { ");
            for (sw.prongs) |p| {
                if (p.patterns.len == 0) try self.w(out, "else");
                for (p.patterns, 0..) |pat, i| {
                    if (i > 0) try self.w(out, ", ");
                    try self.wAsIs(out, pat.from.start, if (pat.to) |to| to.end else pat.from.end);
                }
                try self.w(out, " => ");
                if (p.capture) |cap| try out.print(self.alloc(), "|{s}| ", .{cap});
                try self.zigMarkup(out, p.expr.?, mode);
                try self.w(out, ", ");
            }
            return self.w(out, "})");
        }
        if (containsJsx(e)) return self.fail(e.start, code_structure, "markup in code can be in lyn.map(items, (item) => <li>...</li>), in if (cond) <p>...</p> else <p>...</p>, or on its own");
        try self.onLine(out, e.start);
        try self.w(out, "lyn.lynz.child((");
        try self.w(out, src[e.start..e.end]);
        try self.w(out, "))");
    }

    fn zigComponent(self: *CompGen, out: *std.ArrayList(u8), el: *const jsx.JsxElement, mode: Mode) Err!void {
        const a = self.alloc();
        const pos = el.start_loc.offset;
        if (mode == .block_server) return self.failFmt(pos, code_structure, "<{s}> is in markup the browser renders again (a lyn.map or if that reads state or has event handlers, or what a component returns when that depends on state), where components can't be: write its markup here, or give the component its own state", .{el.tag});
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
                if (try self.readsState(start, start + x.len)) return self.failFmt(at.loc.offset, code_structure, "what is passed to <{s}> can't depend on state (the server renders it once): show the value in this component, or give <{s}> its own lyn.state", .{ el.tag, el.tag });
            }
        }
        const has_children = el.children.items.len > 0;
        if (has_children and decl.param("children") == null) return self.failFmt(pos, code_structure, "<{s}> has content but no children: lyn.Node parameter to put it in", .{el.tag});

        var call: std.ArrayList(u8) = .empty;
        try self.onLine(&call, pos);
        try call.print(a, "{s}(", .{callee});
        for (decl.params, 0..) |prm, i| {
            if (i > 0) try self.w(&call, ", ");
            if (std.mem.eql(u8, prm.name, "children")) {
                try self.w(&call, "lyn.node.fragment(&.{");
                const mark = self.guards.items.len;
                defer self.guards.shrinkRetainingCapacity(mark);
                if (mode == .island) try self.guardPermission(el);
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
                    try self.onLine(&call, self.offsetOf(x));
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
        const saved_caps = self.caps;
        self.em.out = .empty;
        self.caps = .empty;
        defer {
            self.em.out = saved;
            self.caps = saved_caps;
        }
        const diag_mark = self.em.diags.items.len;
        @call(.auto, f, args) catch |err| switch (err) {
            error.Unsupported => {
                for (self.em.diags.items[diag_mark..]) |d| try self.fg.p.diag(self.fg.file, d.pos, if (d.code.len > 0) d.code else code_browser, d.message);
                return error.Reported;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        try self.pieces.append(self.alloc(), .{ .mask = self.mask, .caps = self.caps.items });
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
        try self.putBlock(n, try self.capture(exprInto, .{ self, e }));
    }

    fn putBlock(self: *CompGen, n: u32, js: []const u8) Err!void {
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
        if (el.is_component) return em.failFmt(el.start_loc.offset, "<{s}> is in markup the browser renders again (a lyn.map or if that reads state or has event handlers, or what a component returns when that depends on state), where components can't be: write its markup here", .{el.tag});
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
        const mark = self.guards.items.len;
        defer self.guards.shrinkRetainingCapacity(mark);
        try self.guardPermission(el);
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
    fn finishIsland(self: *CompGen, edit_mark: usize) Err!void {
        const a = self.alloc();
        const fd = self.fd.?;
        for (self.em.rpcs_used.keys()) |name| try self.fg.p.expose(self.fg.file, fd.start, name);

        // In lyn.guard(): an exception while it registers is reported with its name, and when its script is run
        // again (navigation, a hot reload) the report says which component it was
        var js: std.ArrayList(u8) = .empty;
        try js.appendSlice(a, "__lyn.guard(");
        try zx.appendJsString(a, &js, fd.name);
        try js.appendSlice(a, ",()=>{");
        try js.appendSlice(a, self.derived_js.items);
        try js.appendSlice(a, "__lyn.register(");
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
            .{ .name = "calls", .open = "[", .close = "]", .body = self.calls.items },
            .{ .name = "page", .open = "[", .close = "]", .body = self.page_js.items },
        }) |sec| {
            if (sec.body.len == 0) continue;
            if (sections > 0) try js.append(a, ',');
            sections += 1;
            try js.print(a, "{s}:{s}{s}{s}", .{ sec.name, sec.open, sec.body, sec.close });
        }
        try js.appendSlice(a, "});});");

        var has_live = false;
        var has_call = false;
        for (self.states.items) |s| switch (s.kind) {
            .live, .live_channel, .live_job => has_live = true,
            .call => has_call = true,
            .state, .context => {},
        };
        const features = try std.fmt.allocPrint(a, ".{{ .blocks = {}, .context = {}, .server = {}, .live = {}, .call = {} }}", .{
            self.blocks.items.len > 0,
            contexts.items.len > 0,
            self.em.rpcs_used.count() > 0 or has_live or has_call,
            has_live,
            has_call,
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

        // (by index: dataFor() adds edits, for the conditions it notes)
        const edit_end = self.fg.edits.items.len;
        for (edit_mark..edit_end) |i| {
            const index = self.fg.edits.items[i].data_of orelse continue;
            const data = try self.dataFor(self.body.rets.items[index]);
            self.fg.edits.items[i].text = try std.mem.replaceOwned(u8, a, self.fg.edits.items[i].text, "@@LYNZ_DATA@@", data);
        }
    }
};

fn strip(e: *const zx.Expr) *const zx.Expr {
    return if (e.kind == .paren) strip(e.kind.paren) else e;
}

/// `return error.NotFound;`
fn isErrorValue(e: *const zx.Expr) bool {
    const x = strip(e);
    return x.kind == .type_expr and std.mem.startsWith(u8, x.kind.type_expr, "error");
}

/// `user`, of `user.address.city`.
fn fieldRoot(e: *const zx.Expr) ?[]const u8 {
    return switch (e.kind) {
        .member => |m| if (m.obj.kind == .ident) m.obj.kind.ident else fieldRoot(m.obj),
        else => null,
    };
}

fn sameBranch(x: flow.Ctl, y: flow.Ctl) bool {
    return switch (x.on) {
        .other => y.on == .other,
        .cond => |c| y.on == .cond and y.on.cond.yes == c.yes,
        .prong => |p| y.on == .prong and y.on.prong.index == p.index,
    };
}

/// The operator with its sides swapped; null when it isn't a comparison.
fn opposite(op: []const u8) ?[]const u8 {
    for ([_][2][]const u8{ .{ "==", "==" }, .{ "!=", "!=" }, .{ "<", ">" }, .{ ">", "<" }, .{ "<=", ">=" }, .{ ">=", "<=" } }) |p| {
        if (std.mem.eql(u8, op, p[0])) return p[1];
    }
    return null;
}

fn intOf(e: *const zx.Expr) ?i128 {
    const x = strip(e);
    return switch (x.kind) {
        .int_lit => |s| std.fmt.parseInt(i128, s, 0) catch null,
        .unary => |u| if (std.mem.eql(u8, u.op, "-")) -(intOf(u.operand) orelse return null) else null,
        else => null,
    };
}

/// `"text"` without escapes, or the name of `.red` and `Color.red`.
fn nameOf(e: *const zx.Expr, comptime kind: enum { text, tag }) ?[]const u8 {
    const x = strip(e);
    return switch (x.kind) {
        .string_lit => |s| if (kind == .text and std.mem.indexOfScalar(u8, s, '\\') == null and s.len >= 2) s[1 .. s.len - 1] else null,
        .enum_lit => |s| if (kind == .tag) s else null,
        .member => |m| if (kind == .tag and m.obj.kind == .ident and m.obj.kind.ident.len > 0 and std.ascii.isUpper(m.obj.kind.ident[0])) m.name else null,
        else => null,
    };
}

/// The answer when a value is written out: `false`, `null`, `0 > 0`, `"none" == "full"`.
fn foldAsked(e: *const zx.Expr, asked: CompGen.Asked) ?bool {
    switch (asked) {
        .holds => return if (e.kind == .bool_lit) e.kind.bool_lit else null,
        .some => return switch (e.kind) {
            .null_lit => false,
            .int_lit, .float_lit, .string_lit, .multiline_string, .char_lit, .bool_lit, .enum_lit, .anon_struct, .anon_list, .typed_struct, .typed_list, .jsx => true,
            else => null,
        },
        .cmp => |c| {
            const is_eq = std.mem.eql(u8, c.op, "==");
            if (e.kind == .null_lit and !c.len) {
                // (null is no value of the other side's)
                if (foldAsked(strip(c.with), .some) orelse return null) return if (is_eq) false else if (std.mem.eql(u8, c.op, "!=")) true else null;
                return null;
            }
            var x = intOf(e);
            if (c.len) x = if (nameOf(e, .text)) |s| @as(i128, @intCast(s.len)) else null;
            if (x) |l| if (intOf(c.with)) |r| {
                if (is_eq) return l == r;
                if (std.mem.eql(u8, c.op, "!=")) return l != r;
                if (std.mem.eql(u8, c.op, "<")) return l < r;
                if (std.mem.eql(u8, c.op, ">")) return l > r;
                if (std.mem.eql(u8, c.op, "<=")) return l <= r;
                return l >= r;
            };
            if (c.len or !(is_eq or std.mem.eql(u8, c.op, "!="))) return null;
            if (e.kind == .bool_lit and strip(c.with).kind == .bool_lit) return (e.kind.bool_lit == strip(c.with).kind.bool_lit) == is_eq;
            inline for (.{ .text, .tag }) |kind| if (nameOf(e, kind)) |l| if (nameOf(c.with, kind)) |r| return std.mem.eql(u8, l, r) == is_eq;
            return null;
        },
    }
}

fn sameGuards(x: []const zx.Guard, y: []const zx.Guard) bool {
    if (x.len != y.len) return false;
    for (x, y) |g, h| if (g.id != h.id or g.yes != h.yes) return false;
    return true;
}

/// Code for the middle of a line: the lines after it stay where they are in the `.lynz` file.
fn oneLine(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\n') == null or std.mem.indexOf(u8, text, "//") != null or std.mem.indexOf(u8, text, "\\\\") != null) return text;
    const out = try a.dupe(u8, text);
    for (out) |*c| if (c.* == '\n' or c.* == '\r') {
        c.* = ' ';
    };
    return out;
}

fn splits(e: *const zx.Expr) bool {
    return switch (e.kind) {
        .paren => |x| splits(x),
        .unary => |u| std.mem.eql(u8, u.op, "!"),
        .binary => |b| std.mem.eql(u8, b.op, "and") or std.mem.eql(u8, b.op, "or"),
        else => false,
    };
}

/// Whether part of the expression is `what` says.
fn anyPart(e: *const zx.Expr, comptime what: fn (*const zx.Expr) bool) bool {
    if (what(e)) return true;
    var buf: [2048]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    var it: flow.Children = .{};
    it.of(fixed.allocator(), e) catch return true; // (too long to tell)
    for (it.exprs.items) |x| if (anyPart(x, what)) return true;
    return it.stmts.items.len > 0;
}

fn hasCall(e: *const zx.Expr) bool {
    return anyPart(e, struct {
        fn f(x: *const zx.Expr) bool {
            return x.kind == .call or x.kind == .opaque_code;
        }
    }.f);
}

fn hasReturn(e: *const zx.Expr) bool {
    return anyPart(e, struct {
        fn f(x: *const zx.Expr) bool {
            return x.kind == .return_expr;
        }
    }.f);
}

/// Whether Zig could stop the server on it (`rows[0]` of an empty list, `x.?` of null, a negative usize).
fn mayFail(e: *const zx.Expr) bool {
    return anyPart(e, struct {
        fn f(x: *const zx.Expr) bool {
            return switch (x.kind) {
                .index, .slice, .unwrap, .opaque_code => true,
                .binary => |b| for ([_][]const u8{ "-", "/", "%", "*", "+", "<<" }) |op| {
                    if (std.mem.eql(u8, op, b.op)) break true;
                } else false,
                .builtin_call => |b| for ([_][]const u8{ "@min", "@max", "@as", "@tagName", "@intFromBool", "@floatFromInt" }) |n| {
                    if (std.mem.eql(u8, n, b.name)) break false;
                } else true,
                else => false,
            };
        }
    }.f);
}

/// Whether the server can decide a condition of markup or a handler by itself, with no other effect: comparisons of
/// values. In a handler, which only the browser runs, only what is the same Zig and JavaScript.
fn plain(e: *const zx.Expr, in_handler: bool) bool {
    const no_calls = !anyPart(e, struct {
        fn f(x: *const zx.Expr) bool {
            return switch (x.kind) {
                .call => |c| !comparesText(c.callee),
                .opaque_code, .jsx, .lambda, .block_expr, .return_expr, .catch_expr, .type_expr => true,
                .unary => |u| std.mem.eql(u8, u.op, "try"),
                else => false,
            };
        }
    }.f);
    if (!no_calls or !in_handler) return no_calls;
    return !anyPart(e, struct {
        fn f(x: *const zx.Expr) bool {
            return switch (x.kind) {
                .ident, .member, .paren, .unwrap, .index, .call, .int_lit, .float_lit, .string_lit, .bool_lit, .null_lit, .enum_lit => false,
                .unary => |u| !std.mem.eql(u8, u.op, "!"),
                .binary => |b| for ([_][]const u8{ "and", "or", "==", "!=", "<", ">", "<=", ">=" }) |op| {
                    if (std.mem.eql(u8, op, b.op)) break false;
                } else true,
                else => true,
            };
        }
    }.f);
}

/// Whether evaluating it twice may give two answers, or do something.
fn runsCode(e: *const zx.Expr) bool {
    return anyPart(e, struct {
        fn f(x: *const zx.Expr) bool {
            return switch (x.kind) {
                .call => |c| !comparesText(c.callee),
                .opaque_code, .block_expr, .return_expr => true,
                else => false,
            };
        }
    }.f);
}

fn isIntType(t: []const u8) bool {
    if (std.mem.eql(u8, t, "usize") or std.mem.eql(u8, t, "isize")) return true;
    if (t.len < 2 or (t[0] != 'i' and t[0] != 'u')) return false;
    return for (t[1..]) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
}

fn isLiteral(e: *const zx.Expr) bool {
    return switch (e.kind) {
        .int_lit, .float_lit, .string_lit, .char_lit, .bool_lit, .null_lit, .enum_lit => true,
        .unary => |u| std.mem.eql(u8, u.op, "-") and isLiteral(u.operand),
        else => false,
    };
}

fn comparesText(callee: *const zx.Expr) bool {
    for ([_][]const u8{ "std.mem.eql", "std.mem.startsWith", "std.mem.endsWith", "std.mem.indexOf", "std.mem.containsAtLeast", "std.mem.trim", "std.ascii.eqlIgnoreCase" }) |p| {
        if (isPath(callee, p)) return true;
    }
    return false;
}

/// A value with `lyn.map(items, (item) => <li>...</li>)` in it.
fn mapsMarkup(e: *const zx.Expr) bool {
    return anyPart(e, struct {
        fn f(x: *const zx.Expr) bool {
            return x.kind == .lambda and containsJsx(x);
        }
    }.f);
}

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
        .switch_expr => |sw| for (sw.prongs) |p| {
            if (containsJsx(p.expr.?)) break true;
        } else false,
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

test "every piece of markup is on its own line in the Zig that is made from it, and so is what comes after" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // `at_N` stands on line N
    const still =
        \\const lyn = @import("lyn");
        \\pub fn Card(b: []const u8, a: []const u8, children: lyn.Node) lyn.Node { return (<b title={a}>{b}{children}</b>); }
        \\pub fn Index() lyn.Node {
        \\    const head = (<i>
        \\        {at_5}
        \\    </i>);
        \\    const x = at_7;
        \\    return (
        \\        <main
        \\            class={at_10}
        \\            title={join(
        \\                at_12,
        \\                at_13,
        \\            )}
        \\        >
        \\            text
        \\            <p>{join(at_17,
        \\                at_18,
        \\            )}</p>
        \\            {if (at_20)
        \\                <b>{at_21}</b>
        \\            else
        \\                <b>{at_23}</b>}
        \\            <ul>{lyn.map(at_24, (item) => <li
        \\                class={at_25}>{item}
        \\            </li>)}</ul>
        \\            {switch (at_27) {
        \\                .one => <b>{at_28}</b>,
        \\                else => at_29,
        \\            }}
        \\            <Card
        \\                a={at_32}
        \\                b={join(
        \\                    at_34,
        \\                )}>
        \\                {at_36}
        \\            </Card>
        \\        </main>
        \\    );
        \\}
        \\const last = at_41;
        \\
    ;
    const live = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, still, "    const x = at_7;", "    var n = lyn.state(at_7);"), "            text\n", "            <button onClick={() => n += 1}>{n}</button>\n");
    for ([_][]const u8{ still, live }) |src| {
        const r = try genOne(a, src);
        for (r.diagnostics) |d| std.debug.print("{d}: {s}\n", .{ d.line, d.message });
        try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
        const code = r.files[0].code;
        errdefer std.debug.print("{s}\n", .{code});
        try std.testing.expect(std.mem.indexOfScalar(u8, code, place_mark) == null);
        var seen: usize = 0;
        var lines = std.mem.splitScalar(u8, code, '\n');
        var n: usize = 0;
        while (lines.next()) |line| {
            n += 1;
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, line, from, "at_")) |i| {
                from = i + 3;
                var end = from;
                while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
                const want = std.fmt.parseInt(usize, line[from..end], 10) catch continue;
                errdefer std.debug.print("at_{d} is on line {d}\n", .{ want, n });
                // (an attribute that comes before the one that the component names first)
                if (want == 32) try std.testing.expect(n >= 32 and n < 36) else try std.testing.expectEqual(want, n);
                seen += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 19), seen);
    }
}

test "a control character in a source is Zig's to refuse, on its line, and stops nothing here" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "\x01", "\x017\x01", "\x0199999999999999999999999\x01", "\x01x\x01", "\x01-1\x01" }) |odd| {
        errdefer std.debug.print("{x}\n", .{odd});
        const src = try std.mem.replaceOwned(u8, a, "const lyn = @import(\"lyn\");\npub fn A(a: []const u8) lyn.Node {\n    return (<p title=\"?\">?\n    {// ?\n    a // ?\n    }</p>);\n}\nconst last = 1;\n", "?", odd);
        const code = (try genOne(a, src)).files[0].code;
        var it = std.mem.splitScalar(u8, code, '\n');
        for (0..3) |_| _ = it.next();
        try std.testing.expect(std.mem.endsWith(u8, it.next().?, try std.fmt.allocPrint(a, "((// {s}", .{odd})));
        // (a comment at the end would take the brackets behind it with it)
        try std.testing.expectEqualStrings("    a))})", it.next().?);
        for (0..2) |_| _ = it.next();
        try std.testing.expectEqualStrings("const last = 1;", it.next().?);
    }
}

test "long markup takes no more time than its length" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const line = "    <p>one of very many lines like it</p>\n";
    const lines = 20_000;
    const src = try a.alloc(u8, line.len * lines);
    var text: std.ArrayList(u8) = .empty;
    for (0..lines) |i| {
        @memcpy(src[i * line.len ..][0..line.len], line);
        try text.print(a, "\x01{d}\x01.{{}}, ", .{i * line.len + 4});
    }
    var p: Project = .{ .arena = a, .files = &.{} };
    var fg: FileGen = .{ .p = &p, .file = 0, .src = src };
    const clock = std.Io.Clock.awake;
    const before = clock.now(std.testing.io);
    try fg.replaceSite(.{ .start = 0, .end = src.len, .el = undefined }, text.items, null);
    try std.testing.expect(@divTrunc(clock.now(std.testing.io).nanoseconds - before.nanoseconds, std.time.ns_per_ms) < 3000);
    const out = fg.edits.items[0].text;
    try std.testing.expectEqual(lines, std.mem.count(u8, out, ".{}, \n"));
    try std.testing.expectEqual(lines, std.mem.count(u8, out, "\n"));
}

test "what the browser can't do is an error with its line, never code that does something else (DC-04, DC-05, DC-13)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]struct { src: []const u8, line: usize, says: []const u8 }{
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<button onClick={() => n = std.fs.cwd()}>x</button>);\n}\n", .line = 4, .says = "std.fs.cwd" },
        .{ .src = "const lyn = @import(\"lyn\");\nfn secret() i64 { return 1; }\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<button onClick={() => n = secret()}>x</button>);\n}\n", .line = 3, .says = "pub fn" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var v = lyn.call(load);\n    return (<p>{v}</p>);\n}\n", .line = 3, .says = "not a server function" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn load() i64 { return 1; }\npub fn P() lyn.Node {\n    var v = lyn.live(load());\n    return (<p>{v}</p>);\n}\n", .line = 4, .says = "channel first" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn Card(title: []const u8) lyn.Node { return (<h2>{title}</h2>); }\npub fn P() lyn.Node {\n    var t = lyn.state(\"x\");\n    return (<div><Card title={t} /></div>);\n}\n", .line = 5, .says = "can't depend on state" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    return (<><p>{n}</p></>);\n}\n", .line = 4, .says = "one element" },
        .{ .src = "const lyn = @import(\"lyn\");\npub fn Card() lyn.Node { return (<h2>x</h2>); }\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    if (n > 0) return (<p>x</p>);\n    return (<div onClick={() => n += 1}><Card /></div>);\n}\n", .line = 6, .says = "when that depends on state" },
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

test "what depends on state and can't be followed by the browser is an error at its line, never a value that stays as it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const head = "const lyn = @import(\"lyn\");\npub fn load(n: i64) i64 { return n; }\npub fn P(items: []const i64, admin: bool) !lyn.Node {\n    var n = lyn.state(0);\n";
    const tail = "}\n";
    for ([_]struct { body: []const u8, line: usize = 5, says: []const u8 }{
        // Computed by the server
        .{ .body = "    const x = load(n);\n    return (<b onClick={() => n += 1}>{x}</b>);\n", .says = "'x' depends on state" },
        .{ .body = "    const x = load(n);\n    return (<b onClick={() => n = x}>go</b>);\n", .says = "'load' runs on the server" },
        .{ .body = "    const x = if (n > 0) load(1) else 2;\n    const y = x;\n    return (<b onClick={() => n += 1}>{y}</b>);\n", .says = "'x' depends on state" },
        // Changed through a pointer, a call or a field
        .{ .body = "    var x: i64 = 0;\n    fill(&x, n);\n    return (<b onClick={() => n += 1}>{x}</b>);\n", .line = 6, .says = "can't follow how it is changed" },
        .{ .body = "    var x: i64 = 0;\n    const p = &x;\n    p.* = n;\n    return (<b onClick={() => n += 1}>{x}</b>);\n", .line = 7, .says = "can't follow how it is changed" },
        .{ .body = "    var x: ?i64 = 0;\n    if (x) |*v| v.* = n;\n    return (<b onClick={() => n += 1}>{x}</b>);\n", .line = 6, .says = "can't follow how it is changed" },
        .{ .body = "    var x: List = .empty;\n    if (n > 0) x.add(1);\n    return (<b onClick={() => n += 1}>{x.len}</b>);\n", .line = 6, .says = "can't follow how it is changed" },
        .{ .body = "    var x = [_]i64{ 1, 2 };\n    if (n > 0) x[0] = 3;\n    return (<b onClick={() => n += 1}>{x[0]}</b>);\n", .line = 6, .says = "one of its fields or items" },
        // Returns
        .{ .body = "    for (items) |x| {\n        if (x == n) return (<b>{x}</b>);\n    }\n    return (<b onClick={() => n += 1}>x</b>);\n", .line = 6, .says = "can't follow this return" },
        .{ .body = "    if (n > 0) return error.Big;\n    return (<b onClick={() => n += 1}>x</b>);\n", .says = "can't return an error" },
        .{ .body = "    const x = load(n) catch return (<b>failed</b>);\n    return (<b onClick={() => n += 1}>{x}</b>);\n", .says = "whether the component returns here depends on state" },
        .{ .body = "    if (load(n) > 0) return (<b>a</b>);\n    return (<b onClick={() => n += 1}>x</b>);\n", .says = "whether the component returns here depends on state" },
        .{ .body = "    if (n > 0) return (<b onClick={() => n = 0}>back</b>);\n    const x = load(1);\n    return (<b onClick={() => n += 1}>{x}</b>);\n", .line = 6, .says = "'x' is computed after a return that depends on state" },
        .{ .body = "    if (n > 0) return (<b onClick={() => n = 0}>back</b>);\n    var m = lyn.state(1);\n    return (<b onClick={() => m += 1}>{m}</b>);\n", .line = 6, .says = "'m' is declared after a return" },
        .{ .body = "    var list: lyn.lynz.List = .{};\n    for (items) |x| list.add(<b onClick={() => n = x}>{x}</b>);\n    return (<p>{n}{list.done()}</p>);\n", .line = 6, .says = "markup made in a loop" },
        // A condition of the server's that can't be evaluated before the browser's lets it run
        .{ .body = "    const secret = load(1);\n    return (<b onClick={() => n += 1}>{if (n > 0 and items[0] == 1) secret else 2}</b>);\n", .line = 6, .says = "compute it in a const before" },
        // Whether a local that holds a condition can be true for this visitor
        .{ .body = "    const secret = load(1);\n    var show = false;\n    for (items) |x| {\n        if (x == 3) show = n > 0;\n    }\n    return (<b onClick={() => n += 1}>{if (show) secret else 2}</b>);\n", .line = 8, .says = "can't tell from it whether the condition can hold for this visitor" },
        .{ .body = "    const secret = load(1);\n    var show = false;\n    for ([_]i64{ 1, 2 }) |_| {\n        if (!admin) break;\n        show = n > 0;\n    }\n    return (<b onClick={() => n += 1}>{if (show) secret else 2}</b>);\n", .line = 8, .says = "can't tell from it whether the condition can hold for this visitor" },
        .{ .body = "    const secret = load(1);\n    const f = [_]bool{ admin and n > 0, false };\n    return (<b onClick={() => n += 1}>{if (f[0]) secret else 2}</b>);\n", .line = 7, .says = "can't tell from it whether the condition can hold for this visitor" },
        .{ .body = "    const secret = load(1);\n    const show = admin and n > 0;\n    return (<b onClick={() => n += 1}>{if (@intFromBool(show) == 1) secret else 2}</b>);\n", .line = 7, .says = "can't tell from it whether the condition can hold for this visitor" },
        .{ .body = "    const secret = load(1);\n    const show = blk: {\n        if (!admin) break :blk false;\n        break :blk n > 0;\n    };\n    return (<b onClick={() => n += 1}>{if (show) secret else 2}</b>);\n", .line = 6, .says = "can't tell from it whether the condition can hold for this visitor" },
    }) |case| {
        const src = try std.mem.concat(a, u8, &.{ head, case.body, tail });
        errdefer std.debug.print("source:\n{s}\n", .{src});
        const r = try genOne(a, src);
        try std.testing.expect(r.diagnostics.len >= 1);
        const d = r.diagnostics[0];
        errdefer std.debug.print("got {d}: {s} {s}\n", .{ d.line, d.code, d.message });
        try std.testing.expectEqualStrings(code_flow, d.code);
        try std.testing.expectEqual(case.line, d.line);
        try std.testing.expect(std.mem.indexOf(u8, d.message, case.says) != null);
    }
    // The same code is fine where nothing of it depends on state, or the browser doesn't read it
    for ([_][]const u8{
        "    const x = load(1);\n    return (<b onClick={() => n = x}>{x}</b>);\n",
        "    const x = load(n);\n    _ = x;\n    return (<b onClick={() => n += 1}>x</b>);\n",
        "    var x: i64 = 0;\n    fill(&x, 1);\n    return (<b onClick={() => n = x}>{x}</b>);\n",
        "    for (items) |x| {\n        if (x == 3) return (<b onClick={() => n = x}>{x}</b>);\n    }\n    return (<b onClick={() => n += 1}>x</b>);\n",
        "    if (!admin) return error.Forbidden;\n    const x = load(1);\n    var m = lyn.state(x);\n    return (<b onClick={() => m += n}>{m}</b>);\n",
        "    const x = load(1) catch return (<b>failed</b>);\n    return (<b onClick={() => n += x}>{n}</b>);\n",
        "    const ok = items[0] == 1;\n    const secret = load(1);\n    return (<b onClick={() => n += 1}>{if (n > 0 and ok) secret else 2}</b>);\n",
        // The browser looks through the list; nothing is kept from anybody; the server has no say in it
        "    const title = load(1);\n    var found = false;\n    for (items) |x| {\n        if (x == n) found = true;\n    }\n    return (<b onClick={() => n += 1}>{if (found) title else 2}</b>);\n",
        "    var show = false;\n    for (items) |x| {\n        if (x == 3) show = n > 0;\n    }\n    return (<b onClick={() => n += 1}>{if (show) 1 else 2}</b>);\n",
        "    const title = load(1);\n    var total: i64 = 0;\n    for (items) |x| total += x * n;\n    const many = total > 100;\n    return (<b onClick={() => n += 1}>{if (many) title else 2}</b>);\n",
    }) |body| {
        const src = try std.mem.concat(a, u8, &.{ head, body, tail });
        errdefer std.debug.print("source:\n{s}\n", .{src});
        const r = try genOne(a, src);
        for (r.diagnostics) |d| std.debug.print("{d}: {s}\n", .{ d.line, d.message });
        try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    }
}

test "the server sends what only a branch reads when its own conditions let it: one value per field, per return" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try genOne(a,
        \\const lyn = @import("lyn");
        \\pub fn P(admin: bool, user: User) lyn.Node {
        \\    var open = lyn.state(false);
        \\    if (!admin) return (<p>denied</p>);
        \\    const secret = user.secret;
        \\    if (open) return (<p>{secret} {user.name}</p>);
        \\    return (<button onClick={() => open = true}>{user.name}</button>);
        \\}
        \\
    );
    for (r.diagnostics) |d| std.debug.print("{d}: {s}\n", .{ d.line, d.message });
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    const code = r.files[0].code;
    errdefer std.debug.print("{s}\n", .{code});
    var lines = std.mem.splitScalar(u8, code, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        // The denied return: no value at all. The others: the fields, not the user
        if (n == 4) try std.testing.expect(std.mem.indexOf(u8, line, "user") == null and std.mem.indexOf(u8, line, ".state = lyn.lynz.empty") != null);
        if (n == 6 or n == 7) try std.testing.expect(std.mem.indexOf(u8, line, " = user.name") != null and std.mem.indexOf(u8, line, " = user,") == null and std.mem.indexOf(u8, line, " = user ") == null);
    }
    try std.testing.expect(n > 7);
}

test "a handler inside a list of server values may use browser helpers: it runs in the browser (F03)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try genOne(a,
        \\const lyn = @import("lyn");
        \\pub fn P() lyn.Node {
        \\    var picked = lyn.state(&[_]i64{});
        \\    const xs = [_]i64{ 1, 2 };
        \\    return (<ul>{lyn.map(&xs, (x) => <li onClick={() => { picked = lyn.append(picked, x); }}>{x}</li>)}{picked.len}</ul>);
        \\}
        \\
    );
    errdefer for (r.diagnostics) |d| std.debug.print("{d}: {s} {s}\n", .{ d.line, d.code, d.message });
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    // The markup around the handler is still the server's
    const bad = try genOne(a, "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var n = lyn.state(0);\n    const xs = [_]i64{ 1, 2 };\n    return (<ul>{lyn.map(&xs, (x) => <li onClick={() => { n = 1; }}>{lyn.sum(&xs)}</li>)}{n}</ul>);\n}\n");
    try std.testing.expect(bad.diagnostics.len >= 1);
}

test "lyn.call and lyn.live of a server function in another file import it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const res = try generate(a, &.{
        .{ .path = "api/x.lynz", .rel = "api/x.lynz", .src = "const lyn = @import(\"lyn\");\npub fn load() !i64 { return 1; }\npub fn count() !i64 { return 1; }\n" },
        .{ .path = "p.lynz", .rel = "pages/p.lynz", .src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var v = lyn.call(load, .{}, .{});\n    var n = lyn.live(\"c\", count());\n    return (<p>{v.data}{n}</p>);\n}\n" },
    });
    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
    for ([_][]const u8{ "const load = @import(\"../api/x.zig\").load;", "const count = @import(\"../api/x.zig\").count;" }) |want|
        try std.testing.expect(std.mem.indexOf(u8, res.files[1].code, want) != null);
}

test "lyn.call, lyn.fetch, navigate and a title from state as browser code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\const lyn = @import("lyn");
        \\pub fn save(title: []const u8, n: i64) !i64 { _ = title; return n; }
        \\pub fn P(id: i64) lyn.Node {
        \\    var draft = lyn.state("");
        \\    var saved = lyn.call(save, .{ draft, id }, .{ .lazy = true });
        \\    var up = lyn.fetch(i64, "/api/up", .{ .method = "POST", .lazy = true });
        \\    var job = lyn.liveJob("x");
        \\    var started = lyn.liveJob(draft);
        \\    lyn.title(draft);
        \\    return (<div><input value={draft} onInput={(e) => draft = e.target.value} />
        \\        <button disabled={saved.loading} onClick={() => { saved.run(); lyn.navigate("/done", .{ .replace = true }); }}>Save</button>
        \\        <input type="file" onChange={(e) => up.run(e.target.files[0])} />
        \\        <p>{saved.err}</p><p>{up.progress}</p><p>{job.percent}{started.percent}</p></div>);
        \\}
        \\
    ;
    const res = try generate(a, &.{.{ .path = "p.lynz", .rel = "pages/p.lynz", .src = src }});
    for (res.diagnostics) |d| std.debug.print("{d}:{d} {s}\n", .{ d.line, d.col, d.message });
    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
    const code = res.files[0].code;
    for ([_][]const u8{
        "var saved = lyn.lynz.callState(save, false); _ = &saved;",
        "var up = lyn.lynz.callOf(i64, false);",
        "__lyn.callServer(\\\"save\\\", $a.length > 0 ? $a : [__s.draft, __p.id]),lazy:",
        "await __s.__call(0)",
        "await __s.__call(1, e$.target.files[0])",
        "__lyn.navigate(\\\"/done\\\", {replace: true, sameOrigin: true})",
        "page:[{kind:\\\"title\\\",fn:(__s, __p) => (__s.draft)},{kind:\\\"job\\\",fn:(__s, __p) => __lyn.live.follow(__s, \\\"started\\\", \\\"job:\\\", __s.draft, ",
        ".@\"saved$loading\" = saved.loading",
        ".job = .{ .channels = .{lyn.lynz.jobChannel(\"x\", job)} }",
        "progress:\\\"up$progress\\\"",
        ".call = true",
    }) |needle| if (std.mem.indexOf(u8, code, needle) == null) {
        std.debug.print("missing: {s}\n{s}\n", .{ needle, code });
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.indexOf(u8, code, "saved$progress\\\"") == null);
    try std.testing.expectEqual(@as(usize, 1), res.rpcs.len);
    const wrong = [_][]const u8{
        "var v = lyn.call(nothing);",
        "var v = lyn.call(save, .{}, .{ .method = \"GET\" });",
        "var v = lyn.fetch(i64);",
    };
    for (wrong) |line| {
        const bad = try std.fmt.allocPrint(a, "const lyn = @import(\"lyn\");\npub fn save() !i64 {{ return 1; }}\npub fn P() lyn.Node {{\n    {s}\n    return (<p>{{v.data}}</p>);\n}}\n", .{line});
        const r = try generate(a, &.{.{ .path = "p.lynz", .rel = "pages/p.lynz", .src = bad }});
        try std.testing.expect(r.diagnostics.len > 0);
        try std.testing.expectEqualStrings(code_structure, r.diagnostics[0].code);
    }
}

/// A page whose markup has `open` and `close` `n` times around a number, each on a line of its own.
fn nested(a: std.mem.Allocator, state: bool, open: []const u8, close: []const u8, n: usize) ![]const u8 {
    var src: std.ArrayList(u8) = .empty;
    try src.print(a, "const lyn = @import(\"lyn\");\npub fn Box(of: lyn.Node) lyn.Node {{ return (<b>{{of}}</b>); }}\npub fn P() lyn.Node {{\n    {s}\n    return (<div>{{(\n", .{if (state) "var n = lyn.state(0);" else "const n = 1;"});
    for (0..n) |_| try src.print(a, "{s}\n", .{open});
    try src.appendSlice(a, "0");
    for (0..n) |_| try src.appendSlice(a, close);
    try src.appendSlice(a, ")}</div>);\n}\n");
    return src.items;
}

test "markup may be nested two hundred deep, with the brackets of its code; more is one error, and never the end of the stack" {
    const T = std.testing;
    const Kind = struct { open: []const u8, close: []const u8, state: bool = false, levels: usize = 1 };
    const ten: [10]u8 = @splat('(');
    for ([_]Kind{
        .{ .open = "<p>", .close = "</p>" },
        .{ .open = "<>", .close = "</>" },
        .{ .open = "<p>{", .close = "}</p>" },
        .{ .open = "<Box of={", .close = "} />" },
        .{ .open = "<p>{if (n > 0)", .close = " else null}</p>", .state = true },
        .{ .open = "<p>{lyn.map(&[_]i64{ 1, 2 }, (x) =>", .close = ")}</p>", .levels = 2 },
        .{ .open = "<p onClick={() => n += 1}>{" ++ ten, .close = "))))))))))}</p>", .state = true, .levels = 11 },
    }) |k| {
        var arena_state = std.heap.ArenaAllocator.init(T.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        errdefer std.debug.print("{s}\n", .{k.open});
        // (the <div> and the bracket around everything are two levels)
        const most = (jsx.max_depth - 2) / k.levels;
        for ([_]usize{ most, most + 1, 4000 }) |n| {
            const r = try genOne(a, try nested(a, k.state, k.open, k.close, n));
            errdefer std.debug.print("{d} levels: {d} problems\n{s}\n", .{ n, r.diagnostics.len, if (r.diagnostics.len > 0) r.diagnostics[0].message else "" });
            try T.expectEqual(@as(usize, @intFromBool(n > most)), r.diagnostics.len);
            if (n == most) continue;
            try T.expectEqualStrings("LYNZ001", r.diagnostics[0].code);
            try T.expectEqualStrings(jsx.too_deep, r.diagnostics[0].message);
            try T.expectEqual(6 + most, r.diagnostics[0].line);
        }
    }
}

fn repeated(a: std.mem.Allocator, text: []const u8, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(a, text);
    return out.items;
}

test "what counts as deep: elements in each other and code together, but no brackets in texts and comments" {
    const T = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(T.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const half = jsx.max_depth / 2;
    const all: [jsx.max_depth]u8 = @splat('(');
    const elements = try std.fmt.allocPrint(a, "{s}{{(<i>x</i>)}}{s}", .{ try repeated(a, "<p>", half), try repeated(a, "</p>", half) });
    for ([_]struct { []const u8, usize }{
        .{ elements, 0 },
        .{ try std.fmt.allocPrint(a, "{s}{{{s}<i>x</i>{s}}}{s}", .{ try repeated(a, "<p>", half), try repeated(a, "(", half), try repeated(a, ")", half), try repeated(a, "</p>", half) }), 1 },
        .{ "<p>{if (std.mem.eql(u8, \"" ++ all ++ "\\\"(\", \"\")) <i>x</i> else null}</p>", 0 },
        .{ "<p>{if (true) // " ++ all ++ "\n <i>x</i> else null}</p>", 0 },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const src = try std.fmt.allocPrint(a, "const lyn = @import(\"lyn\");\nconst std = @import(\"std\");\npub fn P() lyn.Node {{\n    return ({s});\n}}\n", .{c[0]});
        var deep: usize = 0;
        for ((try genOne(a, src)).diagnostics) |d| deep += @intFromBool(std.mem.eql(u8, d.message, jsx.too_deep));
        try T.expectEqual(c[1], deep);
    }
}
