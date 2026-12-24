//! Recursive-descent JSX AST Parser for `.lynz` (JSX-in-Zig) templates.
//! Supports HTML elements, component tags, fragments (`<>...</>`), dynamic `{expr}` attributes
//! and children, event handlers (`onClick={() => ...}`), `permission="..."`, `html={...}`,
//! and nested JSX inside `{...}` conditionals/loops with exact line:column tracking.
const std = @import("std");

pub const SourceLoc = struct {
    offset: usize = 0,
    line: usize = 1,
    col: usize = 1,
};

pub const DiagnosticSeverity = enum {
    err,
    warning,
    info,
};

pub const Diagnostic = struct {
    file: []const u8,
    line: usize,
    col: usize,
    severity: DiagnosticSeverity = .err,
    code: []const u8 = "LYNZ001",
    message: []const u8,
    hint: ?[]const u8 = null,
};

pub const JsxAttrValue = union(enum) {
    string_lit: []const u8,
    expr: []const u8,
    bool_true: void,
};

pub const JsxAttr = struct {
    name: []const u8,
    value: JsxAttrValue,
    loc: SourceLoc,

    pub fn isEventHandler(self: JsxAttr) bool {
        return self.name.len >= 3 and std.mem.startsWith(u8, self.name, "on") and std.ascii.isUpper(self.name[2]);
    }
};

pub const JsxChild = union(enum) {
    text: []const u8,
    expr: []const u8,
    element: *JsxElement,
};

pub const JsxElement = struct {
    tag: []const u8, // empty string "" for fragments <>...</>
    is_fragment: bool = false,
    is_component: bool = false,
    self_closing: bool = false,
    attrs: std.ArrayList(JsxAttr) = .empty,
    children: std.ArrayList(JsxChild) = .empty,
    start_loc: SourceLoc = .{},
    end_offset: usize = 0,

    pub fn deinit(self: *JsxElement, allocator: std.mem.Allocator) void {
        self.attrs.deinit(allocator);
        for (self.children.items) |child| {
            if (child == .element) {
                child.element.deinit(allocator);
                allocator.destroy(child.element);
            }
        }
        self.children.deinit(allocator);
    }

    pub fn getAttr(self: *const JsxElement, name: []const u8) ?JsxAttr {
        for (self.attrs.items) |a| {
            if (std.mem.eql(u8, a.name, name)) return a;
        }
        return null;
    }
};

pub const ParseError = error{
    UnexpectedEof,
    ExpectedTagOpen,
    InvalidTagName,
    UnterminatedString,
    UnterminatedExpr,
    MismatchedClosingTag,
    InvalidAttribute,
    TooDeep,
    OutOfMemory,
};

/// How many elements may be inside each other, those in `{...}` and the brackets of its code included: far more than a
/// page has, and few enough for the stack of everything that goes down into markup.
pub const max_depth = 200;
pub const too_deep = "This markup is nested too deeply: move a part of it into a component";

pub const JsxParser = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    pos: usize,
    depth: usize = 0,
    file: []const u8 = "<source>",
    last_error_msg: ?[]const u8 = null,
    last_error_loc: SourceLoc = .{},

    pub fn init(allocator: std.mem.Allocator, source: []const u8, start_pos: usize, file: []const u8) JsxParser {
        return .{
            .allocator = allocator,
            .source = source,
            .pos = start_pos,
            .file = file,
        };
    }

    pub fn locAt(source: []const u8, offset: usize) SourceLoc {
        var line: usize = 1;
        var col: usize = 1;
        const limit = @min(offset, source.len);
        for (source[0..limit]) |c| {
            if (c == '\n') {
                line += 1;
                col = 1;
            } else {
                col += 1;
            }
        }
        return .{ .offset = limit, .line = line, .col = col };
    }

    fn fail(self: *JsxParser, err: ParseError, msg: []const u8) ParseError {
        self.last_error_msg = msg;
        self.last_error_loc = locAt(self.source, self.pos);
        return err;
    }

    fn skipWs(self: *JsxParser) void {
        while (self.pos < self.source.len and std.ascii.isWhitespace(self.source[self.pos])) {
            self.pos += 1;
        }
    }

    pub fn parseElement(self: *JsxParser) ParseError!*JsxElement {
        self.skipWs();
        if (self.pos >= self.source.len or self.source[self.pos] != '<') {
            return self.fail(error.ExpectedTagOpen, "Expected '<' to start JSX element");
        }
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return self.fail(error.TooDeep, too_deep);

        const start_loc = locAt(self.source, self.pos);
        self.pos += 1; // consume '<'

        const elem = try self.allocator.create(JsxElement);
        elem.* = .{ .tag = "", .start_loc = start_loc };
        errdefer {
            elem.deinit(self.allocator);
            self.allocator.destroy(elem);
        }

        // Fragment <>...</>
        if (self.pos < self.source.len and self.source[self.pos] == '>') {
            self.pos += 1;
            elem.is_fragment = true;
            try self.parseChildren(elem);
            elem.end_offset = self.pos;
            return elem;
        }

        const tag_start = self.pos;
        while (self.pos < self.source.len and isTagNameChar(self.source[self.pos])) {
            self.pos += 1;
        }
        if (self.pos == tag_start) {
            return self.fail(error.InvalidTagName, "Expected valid JSX tag name after '<'");
        }
        elem.tag = self.source[tag_start..self.pos];
        // Capitalized tag or dotted module.Component is a component
        const last_dot = std.mem.lastIndexOfScalar(u8, elem.tag, '.');
        const short_tag = if (last_dot) |d| elem.tag[d + 1 ..] else elem.tag;
        elem.is_component = short_tag.len > 0 and std.ascii.isUpper(short_tag[0]);

        // Parse attributes
        while (self.pos < self.source.len) {
            self.skipWs();
            if (self.pos >= self.source.len) return self.fail(error.UnexpectedEof, "Unexpected end of file inside opening JSX tag");

            if (self.source[self.pos] == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '>') {
                self.pos += 2;
                elem.self_closing = true;
                elem.end_offset = self.pos;
                return elem;
            }
            if (self.source[self.pos] == '>') {
                self.pos += 1;
                break;
            }

            const attr_loc = locAt(self.source, self.pos);
            const aname_start = self.pos;
            while (self.pos < self.source.len and isAttrNameChar(self.source[self.pos])) {
                self.pos += 1;
            }
            if (self.pos == aname_start) {
                return self.fail(error.InvalidAttribute, "Invalid attribute name in JSX opening tag");
            }
            const attr_name = self.source[aname_start..self.pos];
            self.skipWs();

            if (self.pos < self.source.len and self.source[self.pos] == '=') {
                self.pos += 1;
                self.skipWs();
                if (self.pos >= self.source.len) return self.fail(error.UnexpectedEof, "Expected attribute value after '='");

                if (self.source[self.pos] == '"' or self.source[self.pos] == '\'') {
                    const quote = self.source[self.pos];
                    self.pos += 1;
                    const vstart = self.pos;
                    while (self.pos < self.source.len and self.source[self.pos] != quote) {
                        if (self.source[self.pos] == '\\' and self.pos + 1 < self.source.len) {
                            self.pos += 2;
                            continue;
                        }
                        self.pos += 1;
                    }
                    if (self.pos >= self.source.len) return self.fail(error.UnterminatedString, "Unterminated string literal in JSX attribute");
                    const val = self.source[vstart..self.pos];
                    self.pos += 1;
                    try elem.attrs.append(self.allocator, .{
                        .name = attr_name,
                        .value = .{ .string_lit = val },
                        .loc = attr_loc,
                    });
                } else if (self.source[self.pos] == '{') {
                    const expr = try self.readBalancedBraces();
                    try elem.attrs.append(self.allocator, .{
                        .name = attr_name,
                        .value = .{ .expr = expr },
                        .loc = attr_loc,
                    });
                } else {
                    return self.fail(error.InvalidAttribute, "JSX attribute value must be a quoted string or {expression}");
                }
            } else {
                // Boolean shorthand attribute, e.g. <button disabled>
                try elem.attrs.append(self.allocator, .{
                    .name = attr_name,
                    .value = .{ .bool_true = {} },
                    .loc = attr_loc,
                });
            }
        }

        // Void HTML elements without explicit `/>` close immediately
        if (!elem.is_component and isHtmlVoidTag(elem.tag)) {
            elem.self_closing = true;
            elem.end_offset = self.pos;
            return elem;
        }

        try self.parseChildren(elem);
        elem.end_offset = self.pos;
        return elem;
    }

    fn parseChildren(self: *JsxParser, elem: *JsxElement) ParseError!void {
        while (self.pos < self.source.len) {
            // Closing tag `</tag>` or `</>`
            if (self.source[self.pos] == '<' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') {
                self.pos += 2;
                self.skipWs();
                const cstart = self.pos;
                while (self.pos < self.source.len and isTagNameChar(self.source[self.pos])) {
                    self.pos += 1;
                }
                const close_tag = self.source[cstart..self.pos];
                self.skipWs();
                if (self.pos >= self.source.len or self.source[self.pos] != '>') {
                    return self.fail(error.MismatchedClosingTag, "Expected '>' to close JSX closing tag");
                }
                self.pos += 1;

                if (elem.is_fragment) {
                    if (close_tag.len != 0) {
                        return self.fail(error.MismatchedClosingTag, "Fragment '<>' must close with '</>'");
                    }
                    return;
                }
                if (!std.mem.eql(u8, close_tag, elem.tag)) {
                    return self.fail(error.MismatchedClosingTag, "Closing JSX tag does not match opening tag");
                }
                return;
            }

            // HTML comment <!-- ... -->
            if (std.mem.startsWith(u8, self.source[self.pos..], "<!--")) {
                if (std.mem.indexOfPos(u8, self.source, self.pos + 4, "-->")) |end_c| {
                    self.pos = end_c + 3;
                    continue;
                }
                return self.fail(error.UnexpectedEof, "Unterminated HTML comment in JSX");
            }

            // Nested child JSX element
            if (self.source[self.pos] == '<') {
                const child = try self.parseElement();
                try elem.children.append(self.allocator, .{ .element = child });
                continue;
            }

            // Embedded expression `{...}`
            if (self.source[self.pos] == '{') {
                const expr = try self.readBalancedBraces();
                const trimmed = std.mem.trim(u8, expr, " \t\r\n");
                // Ignore JSX comments `{/* ... */}`
                if (std.mem.startsWith(u8, trimmed, "/*") and std.mem.endsWith(u8, trimmed, "*/")) {
                    continue;
                }
                if (trimmed.len > 0) {
                    try elem.children.append(self.allocator, .{ .expr = trimmed });
                }
                continue;
            }

            // Plain text child
            const tstart = self.pos;
            while (self.pos < self.source.len and self.source[self.pos] != '<' and self.source[self.pos] != '{') {
                self.pos += 1;
            }
            const raw_text = self.source[tstart..self.pos];
            // Skip pure whitespace-with-newline indentation between JSX tags
            if (isPureIndentation(raw_text)) continue;
            try elem.children.append(self.allocator, .{ .text = raw_text });
        }

        return self.fail(error.UnexpectedEof, "Unclosed JSX element — missing closing tag");
    }

    fn readBalancedBraces(self: *JsxParser) ParseError![]const u8 {
        if (self.pos >= self.source.len or self.source[self.pos] != '{') {
            return self.fail(error.UnterminatedExpr, "Expected '{'");
        }
        self.pos += 1;
        const start = self.pos;
        var depth: usize = 1;
        while (self.pos < self.source.len and depth > 0) {
            const c = self.source[self.pos];
            if (c == '"' or c == '\'' or c == '`') {
                self.pos += 1;
                while (self.pos < self.source.len and self.source[self.pos] != c) {
                    if (self.source[self.pos] == '\\' and self.pos + 1 < self.source.len) {
                        self.pos += 2;
                        continue;
                    }
                    self.pos += 1;
                }
                if (self.pos < self.source.len) self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') {
                while (self.pos < self.source.len and self.source[self.pos] != '\n') self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.source.len and !(self.source[self.pos] == '*' and self.source[self.pos + 1] == '/')) {
                    self.pos += 1;
                }
                if (self.pos + 1 < self.source.len) self.pos += 2;
                continue;
            }
            if (c == '{') {
                depth += 1;
            } else if (c == '}') {
                depth -= 1;
                if (depth == 0) {
                    const expr = self.source[start..self.pos];
                    self.pos += 1;
                    return expr;
                }
            }
            self.pos += 1;
        }
        return self.fail(error.UnterminatedExpr, "Unterminated '{...}' expression in JSX");
    }
};

/// The outermost elements in `source[pos..end]`, one after the other: an expression's, or a whole file's. What can't be
/// read is passed over, the compiler reports it (LYNZ001).
pub const Markup = struct {
    arena: std.mem.Allocator,
    source: []const u8,
    pos: usize = 0,
    end: usize,
    /// The elements and brackets around what is at `pos`
    depth: usize = 0,

    const Error = error{ OutOfMemory, TooDeep };

    /// (With `error.TooDeep`, `pos` is where the element is that has too many around it.)
    pub fn next(self: *Markup) Error!?*JsxElement {
        const src = self.source;
        while (self.pos < self.end) {
            const c = src[self.pos];
            if (c == '"' or c == '\'') {
                self.pos += 1;
                while (self.pos < self.end and src[self.pos] != c and src[self.pos] != '\n') self.pos += if (src[self.pos] == '\\') 2 else 1;
            } else if (c == '/' and self.pos + 1 < self.end and src[self.pos + 1] == '/') {
                while (self.pos < self.end and src[self.pos] != '\n') self.pos += 1;
                continue;
            } else if (c == '<' and looksLikeJsxStart(src, self.pos)) {
                var p = JsxParser.init(self.arena, src, self.pos, "");
                p.depth = self.depth;
                if (p.parseElement()) |el| {
                    self.pos = @max(el.end_offset, self.pos + 1);
                    return el;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooDeep => {
                        self.pos = p.pos;
                        return error.TooDeep;
                    },
                    else => {},
                }
            } else switch (c) {
                '(', '[', '{' => self.depth += 1,
                ')', ']', '}' => self.depth -|= 1,
                else => {},
            }
            self.pos += 1;
        }
        return null;
    }

    /// Those of an expression, which is a part of `source`.
    pub fn in(self: Markup, expr: []const u8) Markup {
        const at = @intFromPtr(expr.ptr) - @intFromPtr(self.source.ptr);
        return .{ .arena = self.arena, .source = self.source, .pos = at, .end = at + expr.len };
    }
};

/// Where the first element is that has `max_depth` others and brackets around it, if one has. (The parser counts only the
/// elements that are directly in each other: to it, what is in braces is text.)
pub fn tooDeep(arena: std.mem.Allocator, source: []const u8, el: *const JsxElement) error{OutOfMemory}!?SourceLoc {
    const at = try deeperThan(.{ .arena = arena, .source = source, .end = source.len }, el, 0) orelse return null;
    return JsxParser.locAt(source, at);
}

fn deeperThan(all: Markup, el: *const JsxElement, around: usize) error{OutOfMemory}!?usize {
    if (around >= max_depth) return el.start_loc.offset;
    for (el.attrs.items) |at| if (at.value == .expr) if (try deeperIn(all, at.value.expr, around + 1)) |found| return found;
    for (el.children.items) |ch| switch (ch) {
        .text => {},
        .element => |e| if (try deeperThan(all, e, around + 1)) |found| return found,
        .expr => |x| if (try deeperIn(all, x, around + 1)) |found| return found,
    };
    return null;
}

fn deeperIn(all: Markup, expr: []const u8, around: usize) error{OutOfMemory}!?usize {
    var it = all.in(expr);
    it.depth = around;
    while (it.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return it.pos,
    }) |el| if (try deeperThan(all, el, it.depth)) |found| return found;
    return null;
}

fn isTagNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':';
}

fn isAttrNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == ':' or c == '.';
}

fn isPureIndentation(s: []const u8) bool {
    var has_nl = false;
    for (s) |c| {
        if (c == '\n' or c == '\r') {
            has_nl = true;
        } else if (c != ' ' and c != '\t') {
            return false;
        }
    }
    return has_nl;
}

fn isHtmlVoidTag(tag: []const u8) bool {
    const voids = [_][]const u8{
        "area",  "base", "br",   "col",   "embed",  "hr",    "img",
        "input", "link", "meta", "param", "source", "track", "wbr",
    };
    for (voids) |v| {
        if (std.ascii.eqlIgnoreCase(tag, v)) return true;
    }
    return false;
}

/// Heuristic to detect whether a `<` at `pos` inside Zig source begins a JSX element/fragment
/// (versus a Zig `<` less-than comparison operator).
pub fn looksLikeJsxStart(source: []const u8, pos: usize) bool {
    if (pos >= source.len or source[pos] != '<') return false;
    // Check character right after `<`: must be `>` (fragment) or alphabetic tag start
    if (pos + 1 >= source.len) return false;
    const next = source[pos + 1];
    if (next != '>' and !std.ascii.isAlphabetic(next)) return false;

    // Look backward skipping whitespace: JSX starts after `(`, `return`, `=>`, `?`, `:`, `,`, `=`, `[`, `|`, `{`
    var back = pos;
    while (back > 0 and std.ascii.isWhitespace(source[back - 1])) back -= 1;
    if (back == 0) return true;
    const prev = source[back - 1];
    if (prev == '(' or prev == '=' or prev == '?' or prev == ':' or prev == ',' or prev == '[' or prev == '{' or prev == '|' or prev == '>') {
        return true;
    }
    // Check keywords like `return` or `else`
    if (back >= 6 and std.mem.eql(u8, source[back - 6 .. back], "return")) return true;
    if (back >= 4 and std.mem.eql(u8, source[back - 4 .. back], "else")) return true;
    if (back >= 6 and std.mem.eql(u8, source[back - 6 .. back], "orelse")) return true;
    if (back >= 5 and std.mem.eql(u8, source[back - 5 .. back], "catch")) return true;
    // if (cond) <p>...</p>: after any other `)` it is a comparison
    if (prev == ')') {
        var depth: usize = 0;
        var i = back;
        while (i > 0) {
            i -= 1;
            if (source[i] == ')') depth += 1;
            if (source[i] == '(') {
                depth -= 1;
                if (depth == 0) break;
            }
            if (source[i] == ';') return false;
        }
        while (i > 0 and std.ascii.isWhitespace(source[i - 1])) i -= 1;
        return i >= 2 and std.mem.eql(u8, source[i - 2 .. i], "if") and (i == 2 or !(std.ascii.isAlphanumeric(source[i - 3]) or source[i - 3] == '_'));
    }
    return false;
}

test "markup starts after if (...), not after another )" {
    const starts = struct {
        fn f(src: []const u8) bool {
            return looksLikeJsxStart(src, std.mem.indexOfScalar(u8, src, '<').?);
        }
    }.f;
    try std.testing.expect(starts("if (a) <p>x</p>"));
    try std.testing.expect(starts("return if ((a) and f(b))\n    <p>x</p>"));
    try std.testing.expect(starts("x orelse <p>x</p>"));
    try std.testing.expect(!starts("(a) <b"));
    try std.testing.expect(!starts("notif (a) <b"));
    try std.testing.expect(!starts("if (f(a) <b) c"));
}

test "jsx parser parses nested elements, components, fragments, handlers, and permissions" {
    const allocator = std.testing.allocator;
    const src =
        \\<article class="card" permission="tasks.view">
        \\    <h2>{title}</h2>
        \\    <ProductBadge count={qty} active />
        \\    <button onClick={() => qty += 1}>+</button>
        \\    <><span>done</span></>
        \\</article>
    ;
    var parser = JsxParser.init(allocator, src, 0, "test.lynz");
    const root = try parser.parseElement();
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }

    try std.testing.expectEqualStrings("article", root.tag);
    try std.testing.expect(!root.is_component);
    try std.testing.expectEqual(@as(usize, 2), root.attrs.items.len);
    try std.testing.expectEqualStrings("tasks.view", root.getAttr("permission").?.value.string_lit);
    try std.testing.expectEqual(@as(usize, 4), root.children.items.len);
    try std.testing.expect(root.children.items[1].element.is_component);
    try std.testing.expect(root.children.items[3].element.is_fragment);
}
