//! The part of Zig that `.lynz` browser code is written in: a lexer and parser for Zig expressions and statements
//! (with JSX in them), used to
//!   - find what markup depends on (state, server values, rows of a list) and the shape of `lyn.map(...)` and
//!     `if (...) <a/> else <b/>` in markup, and
//!   - translate event handlers and markup that changes in the browser to JavaScript.
//!
//! What can't be translated is an error at its file:line:col, never JavaScript that would fail in the browser.
const std = @import("std");
const jsx = @import("jsx_parser.zig");

// ---------------------------------------------------------------------------------------------------------------------
// Lexer

pub const Tag = enum { eof, ident, builtin, int, float, string, char, multiline_string, punct, keyword, invalid };

pub const Token = struct {
    tag: Tag,
    start: usize,
    end: usize,
};

const keywords = [_][]const u8{
    "and",      "or",          "orelse",      "catch",   "if",     "else",      "for",       "while",       "break",          "continue",
    "return",   "var",         "const",       "try",     "switch", "defer",     "errdefer",  "comptime",    "inline",         "fn",
    "struct",   "enum",        "union",       "true",    "false",  "null",      "undefined", "unreachable", "pub",            "error",
    "anyframe", "await",       "async",       "suspend", "resume", "nosuspend", "test",      "asm",         "volatile",       "allowzero",
    "noalias",  "linksection", "threadlocal", "export",  "extern", "packed",    "opaque",    "callconv",    "usingnamespace",
};

const puncts = [_][]const u8{
    "<<|=", "<<=", ">>=", "...", "<<|", "+%=", "-%=", "*%=", "+|=", "-|=", "*|=",
    "..",   "=>",  "==",  "!=",  "<=",  ">=",  "<<",  ">>",  "+=",  "-=",  "*=",
    "/=",   "%=",  "&=",  "|=",  "^=",  "++",  "**",  ".*",  ".?",  "+%",  "-%",
    "*%",   "+|",  "-|",  "*|",  "||",  "(",   ")",   "[",   "]",   "{",   "}",
    ",",    ";",   ":",   ".",   "=",   "+",   "-",   "*",   "/",   "%",   "&",
    "|",    "^",   "~",   "!",   "<",   ">",   "?",
};

pub fn isKeyword(s: []const u8) bool {
    for (keywords) |k| if (std.mem.eql(u8, k, s)) return true;
    return false;
}

pub const Lexer = struct {
    src: []const u8,
    pos: usize,
    limit: usize,

    pub fn next(self: *Lexer) Token {
        self.skipTrivia();
        const s = self.src;
        const start = self.pos;
        if (start >= self.limit) return .{ .tag = .eof, .start = self.limit, .end = self.limit };
        const c = s[start];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            var i = start + 1;
            while (i < self.limit and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
            self.pos = i;
            return .{ .tag = if (isKeyword(s[start..i])) .keyword else .ident, .start = start, .end = i };
        }
        if (c == '@') {
            if (start + 1 < self.limit and s[start + 1] == '"') {
                // @"name": an identifier
                const e = self.stringEnd(start + 1);
                self.pos = e;
                return .{ .tag = .ident, .start = start, .end = e };
            }
            var i = start + 1;
            while (i < self.limit and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
            self.pos = i;
            return .{ .tag = if (i > start + 1) .builtin else .invalid, .start = start, .end = i };
        }
        if (std.ascii.isDigit(c)) {
            var i = start;
            var is_float = false;
            const hex = c == '0' and i + 1 < self.limit and (s[i + 1] == 'x' or s[i + 1] == 'X');
            if (hex or (c == '0' and i + 1 < self.limit and (s[i + 1] == 'b' or s[i + 1] == 'o'))) i += 2;
            while (i < self.limit) {
                const d = s[i];
                if (std.ascii.isAlphanumeric(d) or d == '_') {
                    if (!hex and (d == 'e' or d == 'E')) {
                        is_float = true;
                        if (i + 1 < self.limit and (s[i + 1] == '+' or s[i + 1] == '-')) i += 1;
                    }
                    if (hex and (d == 'p' or d == 'P')) {
                        is_float = true;
                        if (i + 1 < self.limit and (s[i + 1] == '+' or s[i + 1] == '-')) i += 1;
                    }
                    i += 1;
                } else if (d == '.' and i + 1 < self.limit and std.ascii.isHex(s[i + 1]) and !(i + 1 < self.limit and s[i + 1] == '.')) {
                    is_float = true;
                    i += 1;
                } else break;
            }
            self.pos = i;
            return .{ .tag = if (is_float) .float else .int, .start = start, .end = i };
        }
        if (c == '"') {
            const e = self.stringEnd(start);
            self.pos = e;
            return .{ .tag = .string, .start = start, .end = e };
        }
        if (c == '\'') {
            var i = start + 1;
            while (i < self.limit and s[i] != '\'' and s[i] != '\n') : (i += 1) {
                if (s[i] == '\\') i += 1;
            }
            if (i < self.limit and s[i] == '\'') i += 1;
            self.pos = i;
            return .{ .tag = .char, .start = start, .end = i };
        }
        if (c == '\\' and start + 1 < self.limit and s[start + 1] == '\\') {
            var i = start;
            while (true) {
                while (i < self.limit and s[i] != '\n') i += 1;
                // Another \\ line right after this one belongs to the same string
                var j = i;
                while (j < self.limit and std.ascii.isWhitespace(s[j])) j += 1;
                if (j + 1 < self.limit and s[j] == '\\' and s[j + 1] == '\\') {
                    i = j;
                    continue;
                }
                break;
            }
            self.pos = i;
            return .{ .tag = .multiline_string, .start = start, .end = i };
        }
        for (puncts) |p| {
            if (start + p.len <= self.limit and std.mem.eql(u8, s[start .. start + p.len], p)) {
                self.pos = start + p.len;
                return .{ .tag = .punct, .start = start, .end = start + p.len };
            }
        }
        self.pos = start + 1;
        return .{ .tag = .invalid, .start = start, .end = start + 1 };
    }

    fn stringEnd(self: *const Lexer, quote_at: usize) usize {
        var i = quote_at + 1;
        while (i < self.limit and self.src[i] != '"' and self.src[i] != '\n') : (i += 1) {
            if (self.src[i] == '\\') i += 1;
        }
        if (i < self.limit and self.src[i] == '"') i += 1;
        return i;
    }

    fn skipTrivia(self: *Lexer) void {
        const s = self.src;
        while (self.pos < self.limit) {
            const c = s[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.limit and s[self.pos + 1] == '/') {
                while (self.pos < self.limit and s[self.pos] != '\n') self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.limit and s[self.pos + 1] == '*') {
                // JSX-style {/* comment */}
                self.pos += 2;
                while (self.pos + 1 < self.limit and !(s[self.pos] == '*' and s[self.pos + 1] == '/')) self.pos += 1;
                self.pos = @min(self.pos + 2, self.limit);
            } else break;
        }
    }
};

// ---------------------------------------------------------------------------------------------------------------------
// AST

pub const Field = struct { name: []const u8, value: *Expr };

pub const Lambda = struct {
    params: []const []const u8,
    body_expr: ?*Expr = null,
    body_block: ?[]const *Stmt = null,
};

pub const Expr = struct {
    start: usize,
    end: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        ident: []const u8,
        builtin_call: struct { name: []const u8, args: []const *Expr },
        int_lit: []const u8,
        float_lit: []const u8,
        string_lit: []const u8, // the source text, quotes included
        multiline_string: []const u8,
        char_lit: []const u8,
        bool_lit: bool,
        null_lit,
        undefined_lit,
        enum_lit: []const u8,
        anon_struct: []const Field,
        anon_list: []const *Expr,
        typed_struct: struct { type_src: []const u8, fields: []const Field },
        typed_list: struct { type_src: []const u8, items: []const *Expr },
        type_expr: []const u8,
        member: struct { obj: *Expr, name: []const u8 },
        index: struct { obj: *Expr, idx: *Expr },
        slice: struct { obj: *Expr, from: *Expr, to: ?*Expr },
        call: struct { callee: *Expr, args: []const *Expr },
        unary: struct { op: []const u8, operand: *Expr },
        deref: *Expr,
        unwrap: *Expr,
        binary: struct { op: []const u8, lhs: *Expr, rhs: *Expr },
        catch_expr: struct { lhs: *Expr, capture: ?[]const u8, rhs: *Expr },
        if_expr: struct { cond: *Expr, capture: ?[]const u8, then: *Expr, else_capture: ?[]const u8 = null, otherwise: ?*Expr },
        switch_expr: *Switch,
        /// `blk: { ... break :blk value; }`
        block_expr: struct { label: []const u8, stmts: []const *Stmt },
        /// `return x` inside an expression: `opt orelse return x`
        return_expr: ?*Expr,
        lambda: Lambda,
        paren: *Expr,
        jsx: *jsx.JsxElement,
        /// Code a lenient parser couldn't read (see `Parser.lenient`), and why
        opaque_code: Opaque,
    };
};

pub const Opaque = struct { pos: usize, msg: []const u8 };

/// `switch (subject) { a, b...c => body, else => body }`: as a value each prong has an `expr`, as a statement a `stmt`.
pub const Switch = struct {
    subject: *Expr,
    prongs: []const Prong,

    pub const Pattern = struct { from: *Expr, to: ?*Expr = null };
    pub const Prong = struct {
        start: usize,
        /// Empty for `else`
        patterns: []const Pattern,
        capture: ?[]const u8 = null,
        expr: ?*Expr = null,
        stmt: ?*Stmt = null,
    };
};

pub const ForInput = struct {
    expr: ?*Expr = null, // a list
    range_from: ?*Expr = null, // `0..` or `0..n`
    range_to: ?*Expr = null,
};

pub const Stmt = struct {
    start: usize,
    end: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        var_decl: struct { is_const: bool, name: []const u8, type_src: []const u8 = "", init: ?*Expr },
        destructure: struct { targets: []const Target, value: *Expr },
        assign: struct { op: []const u8, target: *Expr, value: *Expr },
        discard: *Expr,
        expr: *Expr,
        block: struct { label: ?[]const u8, stmts: []const *Stmt },
        if_stmt: struct { cond: *Expr, capture: ?[]const u8, then: *Stmt, else_capture: ?[]const u8 = null, otherwise: ?*Stmt },
        switch_stmt: *Switch,
        while_stmt: struct { label: ?[]const u8, cond: *Expr, capture: ?[]const u8 = null, cont: ?*Stmt, body: *Stmt },
        for_stmt: struct { label: ?[]const u8, inputs: []const ForInput, captures: []const []const u8, body: *Stmt },
        break_stmt: ?[]const u8,
        break_value: struct { label: ?[]const u8, value: *Expr },
        continue_stmt: ?[]const u8,
        return_stmt: ?*Expr,
        /// Code a lenient parser couldn't read (see `Parser.lenient`), and why
        opaque_code: Opaque,
    };

    pub const Target = struct { decl: ?enum { var_, const_ } = null, name: ?[]const u8 = null, expr: ?*Expr = null };
};

// ---------------------------------------------------------------------------------------------------------------------
// Parser

pub const ParseError = error{ Syntax, OutOfMemory };

pub const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    lex: Lexer,
    file: []const u8 = "",
    err_pos: usize = 0,
    err_msg: []const u8 = "",
    /// Set when the code uses something Zig has that this translation doesn't (rather than a typo)
    unsupported: bool = false,
    depth: usize = 0,
    /// For the body of a component, which is any Zig: what this parser can't read becomes `opaque_code` (up to the end
    /// of that expression or statement) instead of an error, so the ifs and returns around it are still understood
    lenient: bool = false,
    /// Markup in the source ([start, end], in order): skipped whole when code is skipped
    markup: []const [2]usize = &.{},
    /// In the body of a switch prong, which ends at a ','
    in_prong: bool = false,
    /// In the branch before an `else`, whose statement has no ';': `if (c) a = 1 else a = 2;`
    before_else: bool = false,

    const max_depth = 200;

    pub fn init(arena: std.mem.Allocator, src: []const u8, start: usize, end: usize) Parser {
        return .{ .arena = arena, .src = src, .lex = .{ .src = src, .pos = start, .limit = end } };
    }

    fn peek(self: *Parser) Token {
        var l = self.lex;
        return l.next();
    }

    fn peekN(self: *Parser, n: usize) Token {
        var l = self.lex;
        var t = l.next();
        var i: usize = 0;
        while (i < n) : (i += 1) t = l.next();
        return t;
    }

    fn advance(self: *Parser) Token {
        return self.lex.next();
    }

    fn text(self: *const Parser, t: Token) []const u8 {
        return self.src[t.start..t.end];
    }

    fn isP(self: *Parser, t: Token, p: []const u8) bool {
        return (t.tag == .punct or t.tag == .keyword) and std.mem.eql(u8, self.text(t), p);
    }

    fn eat(self: *Parser, p: []const u8) bool {
        if (self.isP(self.peek(), p)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn expect(self: *Parser, p: []const u8) ParseError!Token {
        const t = self.peek();
        if (!self.isP(t, p)) {
            return self.failAt(t.start, try std.fmt.allocPrint(self.arena, "expected '{s}' here", .{p}));
        }
        return self.advance();
    }

    pub fn failAt(self: *Parser, pos: usize, msg: []const u8) ParseError {
        if (self.err_msg.len == 0) {
            self.err_pos = pos;
            self.err_msg = msg;
        }
        return error.Syntax;
    }

    fn unsupportedAt(self: *Parser, pos: usize, msg: []const u8) ParseError {
        self.unsupported = true;
        return self.failAt(pos, msg);
    }

    fn new(self: *Parser, start: usize, kind: Expr.Kind) ParseError!*Expr {
        const e = try self.arena.create(Expr);
        e.* = .{ .start = start, .end = @max(start, self.lex.pos), .kind = kind };
        return e;
    }

    pub fn atEnd(self: *Parser) bool {
        return self.peek().tag == .eof;
    }

    // --- code that can't be read (lenient)

    /// The next token, with markup as one token.
    fn skipToken(self: *Parser) Token {
        const t = self.peek();
        for (self.markup) |m| if (m[0] == t.start and t.tag != .eof) {
            self.lex.pos = m[1];
            return .{ .tag = .invalid, .start = m[0], .end = m[1] };
        };
        return self.advance();
    }

    /// Skips to the end of the expression: a ';', ',', ')', ']', '}' of the code around it, or the `else` of an if
    /// around it.
    fn skipExpr(self: *Parser) void {
        var depth: usize = 0;
        var ifs: usize = 0;
        while (true) {
            const t = self.peek();
            if (t.tag == .eof) return;
            if (depth == 0) {
                if (self.isP(t, ";") or self.isP(t, ",") or self.isP(t, ")") or self.isP(t, "]") or self.isP(t, "}")) return;
                if (self.isP(t, "if") or self.isP(t, "for") or self.isP(t, "while")) ifs += 1;
                if (self.isP(t, "else")) {
                    if (ifs == 0) return;
                    ifs -= 1;
                }
            }
            if (self.isP(t, "(") or self.isP(t, "[") or self.isP(t, "{")) depth += 1;
            if (self.isP(t, ")") or self.isP(t, "]") or self.isP(t, "}")) depth -= 1;
            _ = self.skipToken();
        }
    }

    /// Skips a statement: to its ';', or to the '}' that ends it (a loop's or a block's).
    fn skipStmt(self: *Parser) void {
        const start = self.lex.pos;
        const first = self.peek();
        const blocky = for ([_][]const u8{ "for", "while", "inline", "switch", "if", "comptime", "defer", "errdefer", "nosuspend", "{" }) |k| {
            if (self.isP(first, k)) break true;
        } else first.tag == .ident and self.isP(self.peekN(1), ":");
        var depth: usize = 0;
        while (true) {
            const t = self.peek();
            if (t.tag == .eof) return;
            if (depth == 0 and self.isP(t, "}")) {
                if (self.lex.pos == start) _ = self.advance(); // (never without progress)
                return;
            }
            _ = self.skipToken();
            if (self.isP(t, "(") or self.isP(t, "[") or self.isP(t, "{")) depth += 1;
            if (self.isP(t, ")") or self.isP(t, "]") or self.isP(t, "}")) {
                depth -|= 1;
                if (depth == 0 and blocky and self.isP(t, "}") and !self.isP(self.peek(), "else")) return;
            }
            if (depth == 0 and self.isP(t, ";")) return;
        }
    }

    /// parseExpr(); in a lenient parser, code it can't read (or that goes on after it) is `opaque_code`.
    fn exprOr(self: *Parser) ParseError!*Expr {
        if (!self.lenient) return self.parseExpr();
        const saved = self.lex;
        const start = self.peek().start;
        const depth = self.depth;
        if (self.parseExpr()) |e| {
            const t = self.peek();
            if (t.tag == .eof) return e;
            for ([_][]const u8{ ";", ",", ")", "]", "}", "else", "|", "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "+%=", "-%=", "*%=", "+|=", "-|=", "*|=", "<<|=", ".." }) |p| {
                if (self.isP(t, p)) return e;
            }
            self.err_pos = t.start;
            self.err_msg = "unexpected code here";
        } else |err| if (err == error.OutOfMemory) return err;
        const why: Opaque = .{ .pos = self.err_pos, .msg = self.err_msg };
        self.err_msg = "";
        self.unsupported = false;
        self.depth = depth;
        self.lex = saved;
        self.skipExpr();
        const e = try self.new(start, .{ .opaque_code = why });
        return e;
    }

    // --- expressions

    pub fn parseExpr(self: *Parser) ParseError!*Expr {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return self.failAt(self.lex.pos, "this expression is nested too deeply");
        return self.parseBinary(0);
    }

    const Level = struct { ops: []const []const u8 };
    const levels = [_][]const []const u8{
        &.{"or"},
        &.{"and"},
        &.{ "==", "!=", "<", ">", "<=", ">=" },
        &.{ "&", "^", "|", "orelse", "catch" },
        &.{ "<<", ">>", "<<|" },
        &.{ "+", "-", "++", "+%", "-%", "+|", "-|" },
        &.{ "*", "/", "%", "**", "*%", "*|", "||" },
    };

    fn parseBinary(self: *Parser, level: usize) ParseError!*Expr {
        if (level >= levels.len) return self.parsePrefix();
        var lhs = try self.parseBinary(level + 1);
        while (true) {
            const t = self.peek();
            if (t.tag != .punct and t.tag != .keyword) break;
            const op_text = self.text(t);
            var matched: ?[]const u8 = null;
            for (levels[level]) |op| if (std.mem.eql(u8, op, op_text)) {
                matched = op;
                break;
            };
            const op = matched orelse break;
            _ = self.advance();
            if (std.mem.eql(u8, op, "catch")) {
                var capture: ?[]const u8 = null;
                if (self.eat("|")) {
                    const c = self.advance();
                    if (c.tag != .ident) return self.failAt(c.start, "expected a name in |...|");
                    capture = self.text(c);
                    _ = try self.expect("|");
                }
                const rhs = try self.parseBinary(level + 1);
                lhs = try self.new(lhs.start, .{ .catch_expr = .{ .lhs = lhs, .capture = capture, .rhs = rhs } });
                continue;
            }
            const rhs = try self.parseBinary(level + 1);
            lhs = try self.new(lhs.start, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
            // Comparisons don't chain in Zig
            if (level == 2) break;
        }
        return lhs;
    }

    fn parsePrefix(self: *Parser) ParseError!*Expr {
        const t = self.peek();
        if (t.tag == .punct or t.tag == .keyword) {
            const p = self.text(t);
            for ([_][]const u8{ "!", "-", "~", "-%", "&", "try" }) |op| {
                if (std.mem.eql(u8, p, op)) {
                    _ = self.advance();
                    // `&[_]T{...}`, `&.{...}`: a slice of what follows; `&x` a pointer to it
                    const operand = try self.parsePrefix();
                    return self.new(t.start, .{ .unary = .{ .op = op, .operand = operand } });
                }
            }
            if (std.mem.eql(u8, p, "?") or std.mem.eql(u8, p, "*") or std.mem.eql(u8, p, "!")) {
                return self.parseTypeExpr();
            }
        }
        return self.parsePostfix();
    }

    /// A type (`[]const u8`, `?i64`, `*const T`, `std.ArrayList(u8)`), kept as its source text.
    fn parseTypeExpr(self: *Parser) ParseError!*Expr {
        const start = self.peek().start;
        while (true) {
            const t = self.peek();
            if (t.tag == .eof) return self.failAt(t.start, "expected a type");
            if (self.isP(t, "?") or self.isP(t, "*") or self.isP(t, "const") or self.isP(t, "volatile") or self.isP(t, "allowzero") or self.isP(t, "!")) {
                _ = self.advance();
                continue;
            }
            if (self.isP(t, "[")) {
                _ = self.advance();
                var depth: usize = 1;
                while (depth > 0) {
                    const u = self.advance();
                    if (u.tag == .eof) return self.failAt(u.start, "unclosed '['");
                    if (self.isP(u, "[")) depth += 1;
                    if (self.isP(u, "]")) depth -= 1;
                }
                continue;
            }
            break;
        }
        _ = try self.parsePostfixNoInit();
        // T!U
        if (self.isP(self.peek(), "!")) {
            _ = self.advance();
            _ = try self.parsePostfixNoInit();
        }
        return self.new(start, .{ .type_expr = std.mem.trim(u8, self.src[start..self.lex.pos], " \t\r\n") });
    }

    fn parsePostfixNoInit(self: *Parser) ParseError!*Expr {
        var e = try self.parsePrimary();
        while (true) {
            if (self.eat(".")) {
                const n = self.advance();
                if (n.tag != .ident) return self.failAt(n.start, "expected a name after '.'");
                e = try self.new(e.start, .{ .member = .{ .obj = e, .name = self.text(n) } });
            } else if (self.isP(self.peek(), "(")) {
                _ = self.advance();
                const args = try self.parseArgs(")");
                e = try self.new(e.start, .{ .call = .{ .callee = e, .args = args } });
            } else break;
        }
        return e;
    }

    fn parsePostfix(self: *Parser) ParseError!*Expr {
        var e = try self.parsePrimary();
        while (true) {
            const t = self.peek();
            if (self.isP(t, ".")) {
                _ = self.advance();
                const n = self.advance();
                if (n.tag != .ident) return self.failAt(n.start, "expected a name after '.'");
                e = try self.new(e.start, .{ .member = .{ .obj = e, .name = self.text(n) } });
            } else if (self.isP(t, ".*")) {
                _ = self.advance();
                e = try self.new(e.start, .{ .deref = e });
            } else if (self.isP(t, ".?")) {
                _ = self.advance();
                e = try self.new(e.start, .{ .unwrap = e });
            } else if (self.isP(t, "(")) {
                _ = self.advance();
                const args = try self.parseArgs(")");
                e = try self.new(e.start, .{ .call = .{ .callee = e, .args = args } });
            } else if (self.isP(t, "[")) {
                _ = self.advance();
                const from = try self.parseExpr();
                if (self.eat("..")) {
                    var to: ?*Expr = null;
                    if (!self.isP(self.peek(), "]")) to = try self.parseExpr();
                    _ = try self.expect("]");
                    e = try self.new(e.start, .{ .slice = .{ .obj = e, .from = from, .to = to } });
                } else {
                    _ = try self.expect("]");
                    e = try self.new(e.start, .{ .index = .{ .obj = e, .idx = from } });
                }
            } else if (self.isP(t, "{") and isTypeLike(e) and self.looksLikeInit()) {
                _ = self.advance();
                const type_src = self.src[e.start..e.end];
                if (self.isP(self.peek(), ".") and self.peekN(1).tag == .ident and self.isP(self.peekN(2), "=")) {
                    const fields = try self.parseFields();
                    e = try self.new(e.start, .{ .typed_struct = .{ .type_src = type_src, .fields = fields } });
                } else {
                    const items = try self.parseArgs("}");
                    e = try self.new(e.start, .{ .typed_struct = .{ .type_src = type_src, .fields = &.{} } });
                    if (items.len > 0) return self.failAt(t.start, "expected .field = value in a struct literal");
                }
            } else break;
        }
        return e;
    }

    pub fn looksLikeInit(self: *Parser) bool {
        const a = self.peekN(1);
        if (self.isP(a, "}")) return true;
        return self.isP(a, ".") and self.peekN(2).tag == .ident and self.isP(self.peekN(3), "=");
    }

    fn isTypeLike(e: *const Expr) bool {
        return switch (e.kind) {
            .ident => true,
            .member => |m| isTypeLike(m.obj),
            else => false,
        };
    }

    fn parseArgs(self: *Parser, close: []const u8) ParseError![]const *Expr {
        var list: std.ArrayList(*Expr) = .empty;
        while (!self.isP(self.peek(), close)) {
            if (self.peek().tag == .eof) return self.failAt(self.peek().start, try std.fmt.allocPrint(self.arena, "expected '{s}'", .{close}));
            try list.append(self.arena, try self.parseExpr());
            if (!self.eat(",")) break;
        }
        _ = try self.expect(close);
        return list.toOwnedSlice(self.arena);
    }

    fn parseFields(self: *Parser) ParseError![]const Field {
        var fields: std.ArrayList(Field) = .empty;
        while (!self.isP(self.peek(), "}")) {
            _ = try self.expect(".");
            const n = self.advance();
            if (n.tag != .ident) return self.failAt(n.start, "expected a field name");
            _ = try self.expect("=");
            const v = try self.parseExpr();
            try fields.append(self.arena, .{ .name = fieldName(self.text(n)), .value = v });
            if (!self.eat(",")) break;
        }
        _ = try self.expect("}");
        return fields.toOwnedSlice(self.arena);
    }

    pub fn lambdaAhead(self: *Parser) bool {
        // ( [name (, name)*] ) =>
        var l = self.lex;
        var t = l.next();
        if (!self.isP(t, "(")) return false;
        t = l.next();
        if (self.isP(t, ")")) return self.isP(l.next(), "=>");
        while (true) {
            if (t.tag != .ident) return false;
            t = l.next();
            if (self.isP(t, ":")) {
                // a type: skip to , or )
                var depth: usize = 0;
                while (true) {
                    t = l.next();
                    if (t.tag == .eof) return false;
                    if (self.isP(t, "(") or self.isP(t, "[")) depth += 1;
                    if ((self.isP(t, ")") or self.isP(t, "]")) and depth > 0) {
                        depth -= 1;
                        continue;
                    }
                    if (depth == 0 and (self.isP(t, ",") or self.isP(t, ")"))) break;
                }
            }
            if (self.isP(t, ")")) return self.isP(l.next(), "=>");
            if (!self.isP(t, ",")) return false;
            t = l.next();
        }
    }

    pub const Handler = struct { params: []const []const u8, stmts: []const *Stmt };

    /// An event handler: `() => statement`, `(e) => statement` or `(e) => { statements }`.
    pub fn parseHandler(self: *Parser) ParseError!Handler {
        if (!self.lambdaAhead()) return self.failAt(self.peek().start, "an event handler is a function: onClick={() => ...} or onInput={(e) => ...}");
        _ = try self.expect("(");
        var params: std.ArrayList([]const u8) = .empty;
        while (!self.isP(self.peek(), ")")) {
            const n = self.advance();
            if (n.tag != .ident) return self.failAt(n.start, "expected a parameter name");
            try params.append(self.arena, identName(self.text(n)));
            if (self.eat(":")) _ = try self.parseTypeExpr();
            if (!self.eat(",")) break;
        }
        _ = try self.expect(")");
        _ = try self.expect("=>");
        var list: []const *Stmt = undefined;
        if (self.isP(self.peek(), "{") and !self.looksLikeInit()) {
            _ = self.advance();
            list = try self.parseStmtsUntil("}");
            _ = try self.expect("}");
        } else {
            list = try self.parseStmtsUntil(null);
        }
        if (!self.atEnd()) return self.failAt(self.peek().start, "unexpected code after the handler");
        return .{ .params = try params.toOwnedSlice(self.arena), .stmts = list };
    }

    pub fn parseLambda(self: *Parser) ParseError!*Expr {
        const start = (try self.expect("(")).start;
        var params: std.ArrayList([]const u8) = .empty;
        while (!self.isP(self.peek(), ")")) {
            const n = self.advance();
            if (n.tag != .ident) return self.failAt(n.start, "expected a parameter name");
            try params.append(self.arena, self.text(n));
            if (self.eat(":")) _ = try self.parseTypeExpr();
            if (!self.eat(",")) break;
        }
        _ = try self.expect(")");
        _ = try self.expect("=>");
        var lam: Lambda = .{ .params = try params.toOwnedSlice(self.arena) };
        if (self.isP(self.peek(), "{") and !self.looksLikeInit()) {
            _ = self.advance();
            lam.body_block = try self.parseStmtsUntil("}");
            _ = try self.expect("}");
        } else {
            lam.body_expr = try self.parseExpr();
        }
        return self.new(start, .{ .lambda = lam });
    }

    fn parsePrimary(self: *Parser) ParseError!*Expr {
        const t = self.peek();
        const s = self.text(t);
        switch (t.tag) {
            .eof => return self.failAt(t.start, "expected an expression"),
            .ident => {
                if (self.isP(self.peekN(1), ":") and self.isP(self.peekN(2), "{")) {
                    _ = self.advance();
                    _ = self.advance();
                    _ = self.advance();
                    const list = try self.parseStmtsUntil("}");
                    _ = try self.expect("}");
                    return self.new(t.start, .{ .block_expr = .{ .label = s, .stmts = list } });
                }
                _ = self.advance();
                return self.new(t.start, .{ .ident = identName(s) });
            },
            .int => {
                _ = self.advance();
                return self.new(t.start, .{ .int_lit = s });
            },
            .float => {
                _ = self.advance();
                return self.new(t.start, .{ .float_lit = s });
            },
            .string => {
                _ = self.advance();
                return self.new(t.start, .{ .string_lit = s });
            },
            .multiline_string => {
                _ = self.advance();
                return self.new(t.start, .{ .multiline_string = s });
            },
            .char => {
                _ = self.advance();
                return self.new(t.start, .{ .char_lit = s });
            },
            .builtin => {
                _ = self.advance();
                _ = try self.expect("(");
                const args = try self.parseArgs(")");
                return self.new(t.start, .{ .builtin_call = .{ .name = s, .args = args } });
            },
            .keyword => {
                if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false")) {
                    _ = self.advance();
                    return self.new(t.start, .{ .bool_lit = s[0] == 't' });
                }
                if (std.mem.eql(u8, s, "null")) {
                    _ = self.advance();
                    return self.new(t.start, .null_lit);
                }
                if (std.mem.eql(u8, s, "undefined")) {
                    _ = self.advance();
                    return self.new(t.start, .undefined_lit);
                }
                if (std.mem.eql(u8, s, "if")) return self.parseIfExpr();
                if (std.mem.eql(u8, s, "switch")) {
                    const sw = try self.parseSwitch(true);
                    return self.new(t.start, .{ .switch_expr = sw });
                }
                if (std.mem.eql(u8, s, "return") and self.lenient) {
                    _ = self.advance();
                    var value: ?*Expr = null;
                    const nx = self.peek();
                    if (nx.tag != .eof and !self.isP(nx, ";") and !self.isP(nx, "}") and !self.isP(nx, ",") and !self.isP(nx, "else")) value = try self.parseExpr();
                    return self.new(t.start, .{ .return_expr = value });
                }
                if (std.mem.eql(u8, s, "const")) return self.parseTypeExpr();
                if (std.mem.eql(u8, s, "error") or std.mem.eql(u8, s, "anyerror")) {
                    // error.NotFound, error{ A, B }
                    _ = self.advance();
                    if (self.isP(self.peek(), ".")) {
                        _ = self.advance();
                        _ = self.advance();
                    } else if (self.isP(self.peek(), "{")) while (true) {
                        const u = self.advance();
                        if (u.tag == .eof) return self.failAt(u.start, "unclosed '{'");
                        if (self.isP(u, "}")) break;
                    };
                    return self.new(t.start, .{ .type_expr = std.mem.trim(u8, self.src[t.start..self.lex.pos], " \t\r\n") });
                }
                return self.unsupportedAt(t.start, try std.fmt.allocPrint(self.arena, "'{s}' can't be used in browser code", .{s}));
            },
            .punct => {
                if (std.mem.eql(u8, s, "(")) {
                    if (self.lambdaAhead()) return self.parseLambda();
                    _ = self.advance();
                    const inner = try self.parseExpr();
                    _ = try self.expect(")");
                    return self.new(t.start, .{ .paren = inner });
                }
                if (std.mem.eql(u8, s, "<")) {
                    // JSX starts right after '<' with a tag name or '>'
                    if (t.start + 1 < self.lex.limit and (std.ascii.isAlphabetic(self.src[t.start + 1]) or self.src[t.start + 1] == '>')) {
                        var p = jsx.JsxParser.init(self.arena, self.src, t.start, self.file);
                        const el = p.parseElement() catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return self.failAt(p.last_error_loc.offset, p.last_error_msg orelse "invalid markup"),
                        };
                        self.lex.pos = el.end_offset;
                        return self.new(t.start, .{ .jsx = el });
                    }
                }
                if (std.mem.eql(u8, s, ".")) {
                    const n = self.peekN(1);
                    if (n.tag == .ident) {
                        _ = self.advance();
                        _ = self.advance();
                        return self.new(t.start, .{ .enum_lit = self.text(n) });
                    }
                    if (self.isP(n, "{")) {
                        _ = self.advance();
                        _ = self.advance();
                        if (self.isP(self.peek(), ".") and self.peekN(1).tag == .ident and self.isP(self.peekN(2), "=")) {
                            const fields = try self.parseFields();
                            return self.new(t.start, .{ .anon_struct = fields });
                        }
                        const items = try self.parseArgs("}");
                        return self.new(t.start, .{ .anon_list = items });
                    }
                }
                if (std.mem.eql(u8, s, "[")) {
                    // [_]T{ ... } / [3]T{ ... } (a list), or a type
                    var l = self.lex;
                    _ = l.next();
                    var depth: usize = 1;
                    while (depth > 0) {
                        const u = l.next();
                        if (u.tag == .eof) return self.failAt(t.start, "unclosed '['");
                        if (self.isP(u, "[")) depth += 1;
                        if (self.isP(u, "]")) depth -= 1;
                    }
                    // the element type, then '{'
                    var probe = l;
                    var u = probe.next();
                    var type_end = u.start;
                    while (u.tag != .eof and !self.isP(u, "{") and !self.isP(u, ",") and !self.isP(u, ")") and !self.isP(u, ";")) {
                        type_end = u.end;
                        u = probe.next();
                    }
                    if (self.isP(u, "{")) {
                        const type_src = self.src[t.start..type_end];
                        self.lex = probe;
                        const items = try self.parseArgs("}");
                        return self.new(t.start, .{ .typed_list = .{ .type_src = type_src, .items = items } });
                    }
                    return self.parseTypeExpr();
                }
                return self.failAt(t.start, try std.fmt.allocPrint(self.arena, "unexpected '{s}'", .{s}));
            },
            .invalid => return self.failAt(t.start, "unexpected character"),
        }
    }

    fn parseIfExpr(self: *Parser) ParseError!*Expr {
        const start = (try self.expect("if")).start;
        _ = try self.expect("(");
        const cond = try self.parseExpr();
        _ = try self.expect(")");
        const capture = try self.parseCapture();
        const then = try self.parseExpr();
        var otherwise: ?*Expr = null;
        var else_capture: ?[]const u8 = null;
        if (self.eat("else")) {
            else_capture = try self.parseCapture();
            otherwise = try self.parseExpr();
        }
        return self.new(start, .{ .if_expr = .{ .cond = cond, .capture = capture, .then = then, .else_capture = else_capture, .otherwise = otherwise } });
    }

    /// `switch (x) { ... }`, as a value or as a statement.
    fn parseSwitch(self: *Parser, as_value: bool) ParseError!*Switch {
        _ = try self.expect("switch");
        _ = try self.expect("(");
        const subject = try self.parseExpr();
        _ = try self.expect(")");
        _ = try self.expect("{");
        const was_prong = self.in_prong;
        const was_else = self.before_else;
        defer {
            self.in_prong = was_prong;
            self.before_else = was_else;
        }
        var prongs: std.ArrayList(Switch.Prong) = .empty;
        while (!self.isP(self.peek(), "}")) {
            _ = self.eat("inline");
            var prong: Switch.Prong = .{ .start = self.peek().start, .patterns = &.{} };
            if (!self.eat("else")) {
                var pats: std.ArrayList(Switch.Pattern) = .empty;
                while (!self.isP(self.peek(), "=>")) {
                    var pat: Switch.Pattern = .{ .from = try self.parseExpr() };
                    if (self.eat("...")) pat.to = try self.parseExpr();
                    try pats.append(self.arena, pat);
                    if (!self.eat(",")) break;
                }
                if (pats.items.len == 0) return self.failAt(self.peek().start, "expected the values of this switch prong");
                prong.patterns = pats.items;
            }
            _ = try self.expect("=>");
            prong.capture = try self.parseCapture();
            if (as_value) {
                prong.expr = try self.parseExpr();
            } else {
                self.in_prong = true;
                self.before_else = false;
                prong.stmt = try self.parseStmt();
                self.in_prong = was_prong;
            }
            try prongs.append(self.arena, prong);
            if (!self.eat(",") and !self.isP(self.peek(), "}")) {
                // (a prong with a { block } may leave out its ',' only at the end)
                return self.failAt(self.peek().start, "expected ',' after this switch prong");
            }
        }
        _ = try self.expect("}");
        const sw = try self.arena.create(Switch);
        sw.* = .{ .subject = subject, .prongs = prongs.items };
        return sw;
    }

    fn parseCapture(self: *Parser) ParseError!?[]const u8 {
        if (!self.eat("|")) return null;
        _ = self.eat("*");
        const n = self.advance();
        if (n.tag != .ident) return self.failAt(n.start, "expected a name in |...|");
        if (self.isP(self.peek(), ",")) return self.unsupportedAt(n.start, "several captures here are not supported in browser code");
        _ = try self.expect("|");
        return self.text(n);
    }

    // --- statements

    pub fn parseStmtsUntil(self: *Parser, close: ?[]const u8) ParseError![]const *Stmt {
        const was_prong = self.in_prong;
        const was_else = self.before_else;
        self.in_prong = false;
        self.before_else = false;
        defer {
            self.in_prong = was_prong;
            self.before_else = was_else;
        }
        var list: std.ArrayList(*Stmt) = .empty;
        while (true) {
            const t = self.peek();
            if (t.tag == .eof) break;
            if (close) |c| if (self.isP(t, c)) break;
            if (self.eat(";")) continue;
            const saved = self.lex;
            const depth = self.depth;
            const s = self.parseStmt() catch |err| blk: {
                if (err == error.OutOfMemory or !self.lenient) return err;
                const why: Opaque = .{ .pos = self.err_pos, .msg = self.err_msg };
                self.err_msg = "";
                self.unsupported = false;
                self.depth = depth;
                self.in_prong = false;
                self.before_else = false;
                self.lex = saved;
                self.skipStmt();
                break :blk try self.newStmt(t.start, .{ .opaque_code = why });
            };
            try list.append(self.arena, s);
        }
        return list.toOwnedSlice(self.arena);
    }

    fn newStmt(self: *Parser, start: usize, kind: Stmt.Kind) ParseError!*Stmt {
        const s = try self.arena.create(Stmt);
        s.* = .{ .start = start, .end = @max(start, self.lex.pos), .kind = kind };
        return s;
    }

    fn endStmt(self: *Parser) ParseError!void {
        const t = self.peek();
        if (self.isP(t, ";")) {
            _ = self.advance();
            return;
        }
        // The last statement of a handler body or a block may leave out its ';'
        if (t.tag == .eof or self.isP(t, "}")) return;
        if (self.in_prong and self.isP(t, ",")) return;
        if (self.before_else and self.isP(t, "else")) return;
        return self.failAt(t.start, "expected ';'");
    }

    pub fn parseStmt(self: *Parser) ParseError!*Stmt {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return self.failAt(self.lex.pos, "this code is nested too deeply");
        const t = self.peek();
        const s = self.text(t);
        // label: for / while / {
        if (t.tag == .ident and self.isP(self.peekN(1), ":")) {
            const after = self.peekN(2);
            if (self.isP(after, "for") or self.isP(after, "while") or self.isP(after, "{") or self.isP(after, "inline")) {
                _ = self.advance();
                _ = self.advance();
                return self.parseLabeled(t.start, s);
            }
        }
        if (t.tag == .keyword) {
            if (std.mem.eql(u8, s, "var") or std.mem.eql(u8, s, "const")) {
                _ = self.advance();
                // const a, const b = ...
                const n = self.advance();
                if (n.tag != .ident) return self.failAt(n.start, "expected a name");
                if (self.isP(self.peek(), ",")) return self.parseDestructure(t.start, .{ .decl = if (s[0] == 'v') .var_ else .const_, .name = identName(self.text(n)) });
                var type_src: []const u8 = "";
                if (self.eat(":")) {
                    const type_start = self.peek().start;
                    if (self.lenient) {
                        while (true) {
                            const u = self.peek();
                            if (u.tag == .eof or self.isP(u, "=") or self.isP(u, ";")) break;
                            _ = self.skipToken();
                        }
                    } else _ = try self.parseTypeExpr();
                    type_src = std.mem.trim(u8, self.src[type_start..@max(type_start, self.lex.pos)], " \t\r\n");
                }
                var init_e: ?*Expr = null;
                if (self.eat("=")) init_e = try self.exprOr();
                try self.endStmt();
                return self.newStmt(t.start, .{ .var_decl = .{ .is_const = s[0] == 'c', .name = identName(self.text(n)), .type_src = type_src, .init = init_e } });
            }
            if (std.mem.eql(u8, s, "if")) {
                _ = self.advance();
                _ = try self.expect("(");
                const cond = try self.exprOr();
                _ = try self.expect(")");
                const capture = try self.parseCapture();
                const was_else = self.before_else;
                self.before_else = true;
                const then = try self.parseBodyStmt();
                self.before_else = was_else;
                var otherwise: ?*Stmt = null;
                var else_capture: ?[]const u8 = null;
                if (self.eat("else")) {
                    else_capture = try self.parseCapture();
                    otherwise = try self.parseBodyStmt();
                }
                return self.newStmt(t.start, .{ .if_stmt = .{ .cond = cond, .capture = capture, .then = then, .else_capture = else_capture, .otherwise = otherwise } });
            }
            if (std.mem.eql(u8, s, "switch")) {
                const sw = try self.parseSwitch(false);
                return self.newStmt(t.start, .{ .switch_stmt = sw });
            }
            if (std.mem.eql(u8, s, "while") or std.mem.eql(u8, s, "for") or std.mem.eql(u8, s, "inline")) return self.parseLabeled(t.start, null);
            if (std.mem.eql(u8, s, "break") or std.mem.eql(u8, s, "continue")) {
                _ = self.advance();
                var label: ?[]const u8 = null;
                if (self.eat(":")) {
                    const n = self.advance();
                    if (n.tag != .ident) return self.failAt(n.start, "expected a label");
                    label = self.text(n);
                }
                const nx = self.peek();
                if (nx.tag != .eof and !self.isP(nx, ";") and !self.isP(nx, "}") and !self.isP(nx, ",") and !self.isP(nx, "else")) {
                    if (s[0] == 'c') return self.failAt(nx.start, "continue takes no value");
                    const value = try self.parseExpr();
                    try self.endStmt();
                    return self.newStmt(t.start, .{ .break_value = .{ .label = label, .value = value } });
                }
                try self.endStmt();
                return self.newStmt(t.start, if (s[0] == 'b') .{ .break_stmt = label } else .{ .continue_stmt = label });
            }
            if (std.mem.eql(u8, s, "return")) {
                _ = self.advance();
                var value: ?*Expr = null;
                const nx = self.peek();
                if (nx.tag != .eof and !self.isP(nx, ";") and !self.isP(nx, "}") and !self.isP(nx, ",") and !self.isP(nx, "else")) value = try self.exprOr();
                try self.endStmt();
                return self.newStmt(t.start, .{ .return_stmt = value });
            }
            for ([_][]const u8{ "defer", "errdefer", "comptime", "suspend", "nosuspend", "asm", "unreachable" }) |k| {
                if (std.mem.eql(u8, s, k)) return self.unsupportedAt(t.start, try std.fmt.allocPrint(self.arena, "'{s}' is not supported in browser code: move this into a server function", .{k}));
            }
        }
        if (self.isP(t, "{")) {
            _ = self.advance();
            const stmts = try self.parseStmtsUntil("}");
            _ = try self.expect("}");
            return self.newStmt(t.start, .{ .block = .{ .label = null, .stmts = stmts } });
        }
        // _ = e;
        if (t.tag == .ident and std.mem.eql(u8, s, "_") and self.isP(self.peekN(1), "=")) {
            _ = self.advance();
            _ = self.advance();
            const e = try self.exprOr();
            try self.endStmt();
            return self.newStmt(t.start, .{ .discard = e });
        }
        const lhs = try self.parseExpr();
        if (!self.in_prong and self.isP(self.peek(), ",")) return self.parseDestructure(t.start, .{ .expr = lhs });
        const op_t = self.peek();
        if (op_t.tag == .punct) {
            const op = self.text(op_t);
            for ([_][]const u8{ "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", "+%=", "-%=", "*%=", "+|=", "-|=", "*|=", "<<|=" }) |a| {
                if (std.mem.eql(u8, op, a)) {
                    _ = self.advance();
                    const value = try self.exprOr();
                    try self.endStmt();
                    return self.newStmt(t.start, .{ .assign = .{ .op = a, .target = lhs, .value = value } });
                }
            }
        }
        try self.endStmt();
        return self.newStmt(t.start, .{ .expr = lhs });
    }

    fn parseDestructure(self: *Parser, start: usize, first: Stmt.Target) ParseError!*Stmt {
        var targets: std.ArrayList(Stmt.Target) = .empty;
        try targets.append(self.arena, first);
        while (self.eat(",")) {
            const t = self.peek();
            if (self.isP(t, "var") or self.isP(t, "const")) {
                _ = self.advance();
                const n = self.advance();
                if (n.tag != .ident) return self.failAt(n.start, "expected a name");
                try targets.append(self.arena, .{ .decl = if (self.text(t)[0] == 'v') .var_ else .const_, .name = identName(self.text(n)) });
            } else {
                try targets.append(self.arena, .{ .expr = try self.parseExpr() });
            }
        }
        _ = try self.expect("=");
        const value = try self.parseExpr();
        try self.endStmt();
        return self.newStmt(start, .{ .destructure = .{ .targets = try targets.toOwnedSlice(self.arena), .value = value } });
    }

    fn parseBodyStmt(self: *Parser) ParseError!*Stmt {
        return self.parseStmt();
    }

    fn parseLabeled(self: *Parser, start: usize, label: ?[]const u8) ParseError!*Stmt {
        _ = self.eat("inline");
        const t = self.peek();
        if (self.isP(t, "{")) {
            _ = self.advance();
            const stmts = try self.parseStmtsUntil("}");
            _ = try self.expect("}");
            return self.newStmt(start, .{ .block = .{ .label = label, .stmts = stmts } });
        }
        if (self.eat("while")) {
            _ = try self.expect("(");
            const cond = try self.parseExpr();
            _ = try self.expect(")");
            const capture = try self.parseCapture();
            var cont: ?*Stmt = null;
            if (self.eat(":")) {
                _ = try self.expect("(");
                const cs = self.peek().start;
                const target = try self.parseExpr();
                const op_t = self.advance();
                const op = self.text(op_t);
                if (op_t.tag != .punct or op.len == 0 or op[op.len - 1] != '=') return self.failAt(op_t.start, "expected an assignment in the while continue expression");
                const value = try self.parseExpr();
                cont = try self.newStmt(cs, .{ .assign = .{ .op = op, .target = target, .value = value } });
                _ = try self.expect(")");
            }
            const was_else = self.before_else;
            self.before_else = false;
            const body = try self.parseStmt();
            self.before_else = was_else;
            if (!was_else and self.isP(self.peek(), "else")) return self.unsupportedAt(self.peek().start, "while ... else is not supported in browser code");
            return self.newStmt(start, .{ .while_stmt = .{ .label = label, .cond = cond, .capture = capture, .cont = cont, .body = body } });
        }
        if (self.eat("for")) {
            _ = try self.expect("(");
            var inputs: std.ArrayList(ForInput) = .empty;
            while (!self.isP(self.peek(), ")")) {
                const e = try self.parseExpr();
                if (self.eat("..")) {
                    var to: ?*Expr = null;
                    if (!self.isP(self.peek(), ",") and !self.isP(self.peek(), ")")) to = try self.parseExpr();
                    try inputs.append(self.arena, .{ .range_from = e, .range_to = to });
                } else try inputs.append(self.arena, .{ .expr = e });
                if (!self.eat(",")) break;
            }
            _ = try self.expect(")");
            _ = try self.expect("|");
            var caps: std.ArrayList([]const u8) = .empty;
            while (true) {
                _ = self.eat("*");
                const n = self.advance();
                if (n.tag != .ident) return self.failAt(n.start, "expected a name in |...|");
                try caps.append(self.arena, identName(self.text(n)));
                if (!self.eat(",")) break;
            }
            _ = try self.expect("|");
            if (caps.items.len != inputs.items.len) return self.failAt(start, "a for loop needs one capture for each thing it goes over");
            const was_else = self.before_else;
            self.before_else = false;
            const body = try self.parseStmt();
            self.before_else = was_else;
            if (!was_else and self.isP(self.peek(), "else")) return self.unsupportedAt(self.peek().start, "for ... else is not supported in browser code");
            return self.newStmt(start, .{ .for_stmt = .{ .label = label, .inputs = try inputs.toOwnedSlice(self.arena), .captures = try caps.toOwnedSlice(self.arena), .body = body } });
        }
        return self.failAt(t.start, "expected for, while or a block after the label");
    }
};

fn identName(s: []const u8) []const u8 {
    // @"name" is name
    if (s.len >= 3 and s[0] == '@' and s[1] == '"') return s[2 .. s.len - 1];
    return s;
}

fn fieldName(s: []const u8) []const u8 {
    return identName(s);
}

/// The value of a Zig string literal (quotes included), or null if it uses an escape that isn't valid.
pub fn decodeString(allocator: std.mem.Allocator, lit: []const u8) !?[]u8 {
    if (lit.len < 2 or lit[0] != '"' or lit[lit.len - 1] != '"') return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 1;
    const end = lit.len - 1;
    while (i < end) {
        const c = lit[i];
        if (c != '\\') {
            try out.append(allocator, c);
            i += 1;
            continue;
        }
        if (i + 1 >= end) return null;
        const e = lit[i + 1];
        i += 2;
        switch (e) {
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            '\\' => try out.append(allocator, '\\'),
            '\'' => try out.append(allocator, '\''),
            '"' => try out.append(allocator, '"'),
            'x' => {
                if (i + 2 > end) return null;
                const b = std.fmt.parseInt(u8, lit[i .. i + 2], 16) catch return null;
                try out.append(allocator, b);
                i += 2;
            },
            'u' => {
                if (i >= end or lit[i] != '{') return null;
                const close = std.mem.indexOfScalarPos(u8, lit, i, '}') orelse return null;
                const cp = std.fmt.parseInt(u21, lit[i + 1 .. close], 16) catch return null;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return null;
                try out.appendSlice(allocator, buf[0..n]);
                i = close + 1;
            },
            else => return null,
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// The value of a multiline `\\` string.
pub fn decodeMultiline(allocator: std.mem.Allocator, lit: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, lit, '\n');
    var first = true;
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "\\\\")) continue;
        if (!first) try out.append(allocator, '\n');
        first = false;
        try out.appendSlice(allocator, std.mem.trimEnd(u8, line[2..], "\r"));
    }
    return out.toOwnedSlice(allocator);
}

/// A JavaScript string literal for bytes that are a Zig string's value. Bytes that are not UTF-8 become U+FFFD,
/// as the browser reads them.
pub fn appendJsString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '"');
    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];
        const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (n > 1) {
            if (i + n <= value.len) {
                if (std.unicode.utf8Decode(value[i .. i + n])) |cp| {
                    if (cp == 0x2028 or cp == 0x2029) {
                        try out.print(allocator, "\\u{x:0>4}", .{cp});
                    } else try out.appendSlice(allocator, value[i .. i + n]);
                    i += n;
                    continue;
                } else |_| {}
            }
            try out.appendSlice(allocator, "\\ufffd");
            i += 1;
            continue;
        }
        if (n == 0) {
            try out.appendSlice(allocator, "\\ufffd");
            i += 1;
            continue;
        }
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            // `</script>` and `<!--` must not appear in a script element
            '<' => try out.appendSlice(allocator, "\\x3c"),
            '>' => try out.appendSlice(allocator, "\\x3e"),
            else => if (c < 0x20 or c == 0x7f) try out.print(allocator, "\\x{x:0>2}", .{c}) else try out.append(allocator, c),
        }
        i += 1;
    }
    try out.append(allocator, '"');
}

// ---------------------------------------------------------------------------------------------------------------------
// Translation to JavaScript

/// What a name in browser code is (see `Resolver`).
pub const NameKind = enum {
    /// Island state (`lyn.state`, `lyn.context`, `lyn.live*`): `__s.name`, can be assigned
    state,
    /// A value the server computed (a parameter, a local, a file constant): sent with the island, `__p.name`, read-only
    server_value,
    /// A `pub fn` that is not a component: called over RPC
    server_fn,
    /// A component: rendered in the browser through its translated markup (`__pe.fn.<name>`)
    component,
    /// A type, `std`, `lyn` or another namespace: only as part of a call this file knows
    namespace,
    unknown,
};

pub const Resolver = struct {
    ctx: *anyopaque,
    lookup: *const fn (ctx: *anyopaque, name: []const u8) NameKind,
};

pub const Diag = struct { pos: usize, message: []const u8, code: []const u8 = "" };

/// A condition the server decided, and how (see `Host`): what is sent only when it holds.
pub const Guard = struct { id: u32, yes: bool };

/// What decides whether a branch runs: a condition (`if (c)`), an optional (`if (x) |v|`, `x orelse return`), an error
/// (`f() catch return`) or the values of a switch prong.
pub const Cond = struct {
    kind: enum { bool_, some, is_null, is_error, prong },
    expr: *const Expr,
    patterns: []const Switch.Pattern = &.{},

    /// The same for every reading of one condition of the source.
    pub fn key(self: Cond) u64 {
        const e = if (self.kind == .prong) self.patterns[0].from else self.expr;
        return (@as(u64, e.start) << 35) | (@as(u64, e.end) << 3) | @backingInt(self.kind);
    }
};

/// When a value is needed: as JavaScript, and as guards.
pub const Need = struct { js: []const u8, guards: []const Guard };

/// The component browser code is translated for (codegen.zig): it knows the locals, and decides on the server what
/// doesn't depend on state.
pub const Host = struct {
    ctx: *anyopaque,
    /// Writes the JavaScript of a name; false when it isn't a name of the component's (or the file's) code
    ident: *const fn (ctx: *anyopaque, em: *Emitter, e: *const Expr, name: []const u8) Emitter.EmitError!bool,
    /// Writes `a.b.c` as one value from the server, if none of it changes in the browser
    field: *const fn (ctx: *anyopaque, em: *Emitter, e: *const Expr) Emitter.EmitError!bool,
    /// Writes a condition that reads no state as what the server decided; null when the browser decides
    cond: *const fn (ctx: *anyopaque, em: *Emitter, c: Cond) Emitter.EmitError!?Guard,
    /// The code that follows runs only when these hold, until popGuards(what this returned)
    pushGuards: *const fn (ctx: *anyopaque, guards: []const Guard) error{OutOfMemory}!usize,
    popGuards: *const fn (ctx: *anyopaque, mark: usize) void,
    /// What the server knows of a condition the browser decides: what must hold for it to be true, and to be false
    truth: *const fn (ctx: *anyopaque, em: *Emitter, c: Cond) error{OutOfMemory}!Emitter.Branches,
    /// Whether a value is true or false, as far as its declarations say
    isBool: *const fn (ctx: *anyopaque, e: *const Expr) bool,
    /// What must hold for the value `s` gives a local to be read (nothing gives it another one first); null: nothing
    needed: *const fn (ctx: *anyopaque, s: *const Stmt) error{OutOfMemory}!?Need,
    /// A state is assigned
    assigned: *const fn (ctx: *anyopaque, name: []const u8) error{OutOfMemory}!void,
    /// Whether a name is a state that the body of the component gives a value
    computed: *const fn (ctx: *anyopaque, name: []const u8) bool,
};

/// Names the browser runtime and generated code use: a user name that is one of them gets a `$` added.
const reserved_js = [_][]const u8{
    "abstract",     "arguments", "await",    "boolean",    "break",     "byte",      "case",   "catch",    "char",       "class",
    "const",        "continue",  "debugger", "default",    "delete",    "do",        "double", "else",     "enum",       "eval",
    "export",       "extends",   "false",    "final",      "finally",   "float",     "for",    "function", "goto",       "if",
    "implements",   "import",    "in",       "instanceof", "int",       "interface", "let",    "long",     "native",     "new",
    "null",         "package",   "private",  "protected",  "public",    "return",    "short",  "static",   "super",      "switch",
    "synchronized", "this",      "throw",    "throws",     "transient", "true",      "try",    "typeof",   "var",        "void",
    "volatile",     "while",     "with",     "yield",      "let",       "undefined", "NaN",    "Infinity", "globalThis", "window",
    "document",     "console",   "Math",     "JSON",       "Object",    "Array",     "String", "Number",   "Boolean",    "Symbol",
    "Promise",      "Error",     "Date",     "RegExp",     "Map",       "Set",       "async",  "of",       "get",        "set",
    "s",            "p",         "e",        "h",          "t",         "l",         "el",     "ev",       "fn",
};

fn needsRename(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "__")) return true;
    if (std.mem.indexOfScalar(u8, name, '$') != null) return true;
    for (reserved_js) |r| if (std.mem.eql(u8, r, name)) return true;
    // Not a JS identifier (from @"...")
    for (name, 0..) |c, i| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_') or (i == 0 and std.ascii.isDigit(c))) return true;
    }
    return name.len == 0;
}

pub const Emitter = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    resolver: Resolver,
    out: std.ArrayList(u8) = .empty,
    /// Names declared in the code being translated, innermost last
    locals: std.ArrayList([]const u8) = .empty,
    /// The event parameter of the handler, if it named one
    async_ok: bool = false,
    diags: std.ArrayList(Diag) = .empty,
    /// Server values the code reads (sent as the island's props)
    props_used: std.StringArrayHashMapUnmanaged(void) = .empty,
    helpers_used: std.StringArrayHashMapUnmanaged(void) = .empty,
    rpcs_used: std.StringArrayHashMapUnmanaged(void) = .empty,
    components_used: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Assignments to state (for "changes state" checks)
    uses_server: bool = false,
    tmp_seq: usize = 0,
    /// How markup (JSX) in an expression is translated; set by the code generator
    jsx_hook: ?JsxHook = null,
    /// Inside a lambda (no RPC calls: they need the handler's await)
    lambda_depth: usize = 0,
    host: ?Host = null,
    /// The label of the `blk: { ... }` value being translated (null: not in one)
    value_label: ?[]const u8 = null,
    /// In a value the browser computes again: `x orelse return ...` is x there, since the return was not taken
    recomputing: bool = false,
    /// What holds for the statements after the one just written
    rest: ?[]const Guard = null,
    /// What is being called
    callee: ?*const Expr = null,
    /// The component's lyn.call and lyn.fetch variables: `saved.data` is `__s.saved$data`
    calls: []const []const u8 = &.{},
    call_member: bool = false,

    pub const JsxHook = struct {
        ctx: *anyopaque,
        emit: *const fn (ctx: *anyopaque, em: *Emitter, el: *const jsx.JsxElement) EmitError!void,
    };

    pub const EmitError = error{ Unsupported, OutOfMemory };

    pub fn init(arena: std.mem.Allocator, src: []const u8, resolver: Resolver) Emitter {
        return .{ .arena = arena, .src = src, .resolver = resolver };
    }

    pub fn w(self: *Emitter, s: []const u8) EmitError!void {
        try self.out.appendSlice(self.arena, s);
    }

    pub fn fail(self: *Emitter, pos: usize, msg: []const u8) EmitError {
        try self.diags.append(self.arena, .{ .pos = pos, .message = msg });
        return error.Unsupported;
    }

    pub fn failFmt(self: *Emitter, pos: usize, comptime fmt: []const u8, args: anytype) EmitError {
        return self.fail(pos, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    pub fn pushLocal(self: *Emitter, name: []const u8) !void {
        try self.locals.append(self.arena, name);
    }

    pub fn isLocal(self: *const Emitter, name: []const u8) bool {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.locals.items[i], name)) return true;
        }
        return false;
    }

    pub fn localName(self: *Emitter, name: []const u8) EmitError!void {
        if (needsRename(name)) {
            // `$` can't be in a Zig name, so `default$` can't be another user name
            for (name) |c| try self.out.append(self.arena, if (std.ascii.isAlphanumeric(c) or c == '_') c else '_');
            try self.w("$");
        } else try self.w(name);
    }

    pub fn tmp(self: *Emitter) ![]const u8 {
        self.tmp_seq += 1;
        return std.fmt.allocPrint(self.arena, "$t{d}", .{self.tmp_seq});
    }

    // --- statements

    pub fn stmts(self: *Emitter, list: []const *Stmt) EmitError!void {
        const mark = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(mark);
        return self.stmtsOpen(list);
    }

    /// Statements whose locals the code after them can still read.
    pub fn stmtsOpen(self: *Emitter, list: []const *Stmt) EmitError!void {
        var before: ?usize = null;
        defer if (before) |m| self.unguard(m);
        for (list) |s| {
            self.rest = null;
            try self.stmt(s);
            // if (!admin) return; what follows is for admins
            if (self.rest) |g| {
                const m = try self.guard(g);
                if (before == null) before = m;
            }
            self.rest = null;
        }
    }

    /// Whether what follows `s` in its block doesn't run after it.
    fn leaves(s: *const Stmt) bool {
        return switch (s.kind) {
            .return_stmt, .break_stmt, .continue_stmt, .break_value => true,
            .block => |b| b.label == null and b.stmts.len > 0 and leaves(b.stmts[b.stmts.len - 1]),
            else => false,
        };
    }

    pub fn stmt(self: *Emitter, s: *const Stmt) EmitError!void {
        // (see sourcemap.zig)
        if (s.kind != .block) try self.out.print(self.arena, "\x01{d}\x02", .{s.start});
        switch (s.kind) {
            .var_decl => |d| {
                try self.w(if (d.is_const) "const " else "let ");
                // The value is read before the name is in scope (Zig doesn't allow shadowing anyway)
                const need = try self.needed(s);
                const mark = if (need) |x| try self.guard(x.guards) else 0;
                const init_out = try self.capture(d.init);
                if (need != null) self.unguard(mark);
                try self.pushLocal(d.name);
                try self.localName(d.name);
                try self.w(" = ");
                if (need) |x| {
                    try self.w(x.js);
                    try self.w(" ? ");
                }
                try self.w(init_out);
                try self.w(if (need != null) " : undefined;" else ";");
            },
            .destructure => |d| {
                const value = try self.captureExpr(d.value);
                var any_decl = false;
                for (d.targets) |t| if (t.decl != null) {
                    any_decl = true;
                };
                if (any_decl) {
                    for (d.targets) |t| if (t.decl == null) return self.fail(s.start, "mixing new names and existing ones in one destructuring is not supported in browser code");
                    try self.w("let [");
                    for (d.targets, 0..) |t, i| {
                        if (i > 0) try self.w(",");
                        try self.pushLocal(t.name.?);
                        try self.localName(t.name.?);
                    }
                    try self.w("] = __pe.zig.values(");
                } else {
                    try self.w("[");
                    for (d.targets, 0..) |t, i| {
                        if (i > 0) try self.w(",");
                        try self.assignTarget(t.expr.?);
                    }
                    try self.w("] = __pe.zig.values(");
                }
                try self.useHelper("values");
                try self.w(value);
                try self.w(");");
            },
            .assign => |a| {
                if ((std.mem.indexOfScalar(u8, a.op, '%') != null and a.op.len > 2) or (std.mem.indexOfScalar(u8, a.op, '|') != null and a.op.len > 2)) {
                    return self.failFmt(s.start, "'{s}' (wrapping or saturating arithmetic) is not supported in browser code", .{a.op});
                }
                const need = if (std.mem.eql(u8, a.op, "=")) try self.needed(s) else null;
                const mark = if (need) |x| try self.guard(x.guards) else 0;
                defer if (need != null) self.unguard(mark);
                if (need) |x| {
                    try self.w("if ");
                    try self.w(x.js);
                    try self.w(" {");
                }
                try self.assignTarget(a.target);
                try self.w(" ");
                if (self.ofBools(a.op, a.target, a.value)) {
                    try self.w("= !!(");
                    try self.expr(a.target);
                    try self.w(" ");
                    try self.w(a.op[0..1]);
                    try self.w(" ");
                    try self.expr(a.value);
                    try self.w(");");
                    return;
                }
                try self.w(a.op);
                try self.w(" ");
                try self.expr(a.value);
                try self.w(if (need != null) ";}" else ";");
            },
            .discard => |e| {
                try self.expr(e);
                try self.w(";");
            },
            .expr => |e| {
                try self.expr(e);
                try self.w(";");
            },
            .block => |b| {
                if (b.label) |l| {
                    try self.localName(l);
                    try self.w(": ");
                }
                try self.w("{");
                try self.stmts(b.stmts);
                try self.w("}");
            },
            .if_stmt => |i| {
                if (i.else_capture != null) return self.fail(s.start, "if (x) |v| ... else |err| ... is not supported in browser code");
                if (i.capture) |cap| {
                    // if (opt) |v| { ... }: v is the value, when there is one
                    if (try self.hostCond(.{ .kind = .some, .expr = i.cond })) |c| {
                        try self.w("if (");
                        try self.w(c.js);
                        try self.w(") {");
                        const yes = try self.guard(&.{c.guard});
                        const value = try self.captureExpr(i.cond);
                        const mark = self.locals.items.len;
                        try self.w("const ");
                        try self.pushLocal(cap);
                        try self.localName(cap);
                        try self.w(" = ");
                        try self.w(value);
                        try self.w(";");
                        try self.stmt(i.then);
                        self.locals.shrinkRetainingCapacity(mark);
                        try self.w("}");
                        self.unguard(yes);
                        if (i.otherwise) |o| {
                            const no = try self.guard(&.{.{ .id = c.guard.id, .yes = !c.guard.yes }});
                            defer self.unguard(no);
                            try self.w(" else ");
                            try self.blockOf(o);
                        } else if (leaves(i.then)) self.rest = try self.arena.dupe(Guard, &.{.{ .id = c.guard.id, .yes = !c.guard.yes }});
                        return;
                    }
                    const g = try self.truth(.{ .kind = .some, .expr = i.cond });
                    const t = try self.tmp();
                    try self.w("{const ");
                    try self.w(t);
                    try self.w(" = ");
                    try self.expr(i.cond);
                    try self.w("; if (");
                    try self.w(t);
                    try self.w(" !== null && ");
                    try self.w(t);
                    try self.w(" !== undefined) {const ");
                    const mark = self.locals.items.len;
                    try self.pushLocal(cap);
                    try self.localName(cap);
                    try self.w(" = ");
                    try self.w(t);
                    try self.w(";");
                    const yes = try self.guard(g.yes);
                    try self.stmt(i.then);
                    self.unguard(yes);
                    self.locals.shrinkRetainingCapacity(mark);
                    try self.w("}");
                    if (i.otherwise) |o| {
                        const no = try self.guard(g.no);
                        defer self.unguard(no);
                        try self.w(" else ");
                        try self.stmt(o);
                    } else if (leaves(i.then)) self.rest = g.no;
                    try self.w("}");
                    return;
                }
                try self.w("if (");
                const g = try self.condition(i.cond);
                try self.w(") ");
                {
                    const mark = try self.guard(g.yes);
                    defer self.unguard(mark);
                    try self.blockOf(i.then);
                }
                if (i.otherwise) |o| {
                    const mark = try self.guard(g.no);
                    defer self.unguard(mark);
                    try self.w(" else ");
                    try self.blockOf(o);
                } else if (leaves(i.then)) self.rest = g.no;
            },
            .switch_stmt => |sw| {
                const subject = try self.switchSubject(sw);
                if (subject.len > 0) try self.out.print(self.arena, "{{const {s};", .{subject});
                var guards: std.ArrayList(Guard) = .empty;
                var closed = false;
                for (sw.prongs, 0..) |p, n| {
                    if (p.capture != null) return self.fail(p.start, "a switch prong with a capture (|x|) is not supported in browser code");
                    if (n > 0) try self.w(" else ");
                    const mark = if (n > 0) try self.guard(guards.items) else 0;
                    defer if (n > 0) self.unguard(mark);
                    if (p.patterns.len > 0) {
                        try self.w("if (");
                        const g = try self.prongCond(sw, p, subject);
                        try self.w(") ");
                        const inner = try self.guard(g.yes);
                        defer self.unguard(inner);
                        try self.blockOf(p.stmt.?);
                        try guards.appendSlice(self.arena, g.no);
                    } else {
                        if (n + 1 != sw.prongs.len) return self.fail(p.start, "write the else prong of a switch last in browser code");
                        if (n == 0) try self.w("if (true) ");
                        try self.blockOf(p.stmt.?);
                        closed = true;
                    }
                }
                if (subject.len > 0) try self.w("}");
            },
            .break_value => |b| {
                const label = self.value_label orelse return self.fail(s.start, "break with a value is not supported here in browser code");
                if (b.label == null or !std.mem.eql(u8, b.label.?, label)) return self.fail(s.start, "in browser code, break with a value leaves the innermost labeled block: name its label");
                try self.w("return ");
                try self.expr(b.value);
                try self.w(";");
            },
            .opaque_code => |o| return self.failFmt(o.pos, "{s}", .{o.msg}),
            .while_stmt => |wh| {
                if (wh.capture != null) return self.fail(s.start, "while with a capture (|x|) is not supported in browser code");
                if (wh.label) |l| {
                    try self.localName(l);
                    try self.w(": ");
                }
                try self.w("for (; ");
                const g = try self.condition(wh.cond);
                const mark = try self.guard(g.yes);
                defer self.unguard(mark);
                try self.w("; ");
                if (wh.cont) |c| {
                    const a = c.kind.assign;
                    try self.assignTarget(a.target);
                    try self.w(" ");
                    try self.w(a.op);
                    try self.w(" ");
                    try self.expr(a.value);
                }
                try self.w(") ");
                try self.blockOf(wh.body);
            },
            .for_stmt => |f| try self.forStmt(s, f),
            .break_stmt => |l| {
                try self.w("break");
                if (l) |name| {
                    try self.w(" ");
                    try self.localName(name);
                }
                try self.w(";");
            },
            .continue_stmt => |l| {
                try self.w("continue");
                if (l) |name| {
                    try self.w(" ");
                    try self.localName(name);
                }
                try self.w(";");
            },
            .return_stmt => |v| {
                if (self.value_label != null) return self.fail(s.start, "return inside a labeled block that gives a value is not supported in browser code");
                try self.w("return");
                if (v) |e| {
                    try self.w(" ");
                    try self.expr(e);
                }
                try self.w(";");
            },
        }
    }

    fn blockOf(self: *Emitter, s: *const Stmt) EmitError!void {
        if (s.kind == .block and s.kind.block.label == null) return self.stmt(s);
        try self.w("{");
        const mark = self.locals.items.len;
        try self.stmt(s);
        self.locals.shrinkRetainingCapacity(mark);
        try self.w("}");
    }

    fn forStmt(self: *Emitter, s: *const Stmt, f: anytype) EmitError!void {
        const mark = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(mark);
        // Every list is read once; a range gives its first number, and the first list (or range end) the count
        const idx = try self.tmp();
        try self.w("{");
        var count_src: ?[]const u8 = null;
        var lists: std.ArrayList([]const u8) = .empty;
        for (f.inputs) |in| {
            if (in.expr) |e| {
                const t = try self.tmp();
                try self.w("const ");
                try self.w(t);
                try self.w(" = __pe.zig.values(");
                try self.useHelper("values");
                try self.expr(e);
                try self.w(");");
                try lists.append(self.arena, t);
                if (count_src == null) count_src = try std.fmt.allocPrint(self.arena, "{s}.length", .{t});
            } else {
                const from = try self.tmp();
                try self.w("const ");
                try self.w(from);
                try self.w(" = ");
                try self.expr(in.range_from.?);
                try self.w(";");
                try lists.append(self.arena, from);
                if (in.range_to) |to| if (count_src == null) {
                    const end = try self.tmp();
                    try self.w("const ");
                    try self.w(end);
                    try self.w(" = ");
                    try self.expr(to);
                    try self.w(";");
                    count_src = try std.fmt.allocPrint(self.arena, "{s} - {s}", .{ end, from });
                };
            }
        }
        const count = count_src orelse return self.fail(s.start, "a for loop needs a list or a range with an end");
        if (f.label) |l| {
            try self.localName(l);
            try self.w(": ");
        }
        try self.w("for (let ");
        try self.w(idx);
        try self.w(" = 0; ");
        try self.w(idx);
        try self.w(" < ");
        try self.w(count);
        try self.w("; ");
        try self.w(idx);
        try self.w("++) {");
        for (f.inputs, f.captures, lists.items) |in, cap, src| {
            if (std.mem.eql(u8, cap, "_")) continue;
            try self.w("const ");
            try self.pushLocal(cap);
            try self.localName(cap);
            try self.w(" = ");
            try self.w(src);
            if (in.expr != null) {
                try self.w("[");
                try self.w(idx);
                try self.w("];");
            } else {
                try self.w(" + ");
                try self.w(idx);
                try self.w(";");
            }
        }
        try self.blockOf(f.body);
        try self.w("}}");
    }

    fn assignTarget(self: *Emitter, target: *const Expr) EmitError!void {
        if (self.host) |h| if (@import("flow.zig").rootName(target)) |n| if (!self.isLocal(n) and h.computed(h.ctx, n)) {
            return self.failFmt(target.start, "state variable \"{s}\" is computed in the component body and also changed in an event handler. Change it in one place: compute it in the body, or let handlers change it and compute a second variable from it", .{n});
        };
        switch (target.kind) {
            .ident => |name| {
                if (std.mem.eql(u8, name, "_")) return self.fail(target.start, "_ can't be assigned here");
                if (self.isLocal(name)) return self.localName(name);
                switch (self.resolver.lookup(self.resolver.ctx, name)) {
                    .state => {
                        if (self.host) |h| try h.assigned(h.ctx, name);
                        try self.w("__s.");
                        try self.w(name);
                    },
                    .server_value => return self.failFmt(target.start, "'{s}' is a value from the server: browser code can read it but not change it (make it lyn.state(...) to change it)", .{name}),
                    else => return self.failFmt(target.start, "'{s}' is not something browser code can assign to", .{name}),
                }
            },
            .member, .index, .deref, .paren => {
                const js = try self.captureExpr(target);
                // ($d0 is a function of codegen.zig that computes a local: what it returned isn't kept)
                if (std.mem.startsWith(u8, js, "$d")) return self.fail(target.start, "this is computed from state: change the state it comes from instead");
                try self.w(js);
            },
            else => return self.fail(target.start, "this can't be assigned to"),
        }
    }

    fn capture(self: *Emitter, e: ?*const Expr) EmitError![]const u8 {
        const ex = e orelse return "undefined";
        return self.captureExpr(ex);
    }

    pub fn captureExpr(self: *Emitter, e: *const Expr) EmitError![]const u8 {
        const saved = self.out;
        self.out = .empty;
        defer self.out = saved;
        try self.expr(e);
        return self.out.items;
    }

    // --- conditions, and what the server decides of them

    /// What holds in the branch taken when a condition is true, and in the other one.
    pub const Branches = struct { yes: []const Guard = &.{}, no: []const Guard = &.{} };

    pub fn guard(self: *Emitter, guards: []const Guard) EmitError!usize {
        return if (self.host) |h| try h.pushGuards(h.ctx, guards) else 0;
    }

    pub fn unguard(self: *Emitter, mark: usize) void {
        if (self.host) |h| h.popGuards(h.ctx, mark);
    }

    pub fn hostCond(self: *Emitter, c: Cond) EmitError!?struct { js: []const u8, guard: Guard } {
        const h = self.host orelse return null;
        const saved = self.out;
        self.out = .empty;
        defer self.out = saved;
        const g = (try h.cond(h.ctx, self, c)) orelse return null;
        return .{ .js = self.out.items, .guard = g };
    }

    fn decided(self: *Emitter, g: Guard) EmitError!Branches {
        return .{ .yes = try self.arena.dupe(Guard, &.{g}), .no = try self.arena.dupe(Guard, &.{.{ .id = g.id, .yes = !g.yes }}) };
    }

    fn needed(self: *Emitter, s: *const Stmt) EmitError!?Need {
        if (!self.recomputing) return null;
        return if (self.host) |h| h.needed(h.ctx, s) else null;
    }

    /// What the server knows of a condition the browser decides.
    pub fn truth(self: *Emitter, c: Cond) EmitError!Branches {
        return if (self.host) |h| try h.truth(h.ctx, self, c) else .{};
    }

    /// Writes a condition. An operand of its `and`s and `or`s that reads no state is what the server decided, and
    /// what comes after it (the next operands, the branches) is guarded by that. So it is when locals hold parts of
    /// the condition (see `Host.truth`).
    pub fn condition(self: *Emitter, e: *const Expr) EmitError!Branches {
        if (try self.hostCond(.{ .kind = .bool_, .expr = e })) |c| {
            try self.w(c.js);
            return self.decided(c.guard);
        }
        switch (e.kind) {
            .paren => |inner| return self.condition(inner),
            .unary => |u| if (std.mem.eql(u8, u.op, "!")) {
                try self.w("(!");
                const b = try self.condition(u.operand);
                try self.w(")");
                return .{ .yes = b.no, .no = b.yes };
            },
            .binary => |b| {
                const is_and = std.mem.eql(u8, b.op, "and");
                if (is_and or std.mem.eql(u8, b.op, "or")) {
                    try self.w("(");
                    const l = try self.condition(b.lhs);
                    try self.w(if (is_and) " && " else " || ");
                    {
                        const mark = try self.guard(if (is_and) l.yes else l.no);
                        defer self.unguard(mark);
                        _ = try self.condition(b.rhs);
                    }
                    try self.w(")");
                    return self.truth(.{ .kind = .bool_, .expr = e });
                }
            },
            else => {},
        }
        try self.expr(e);
        return self.truth(.{ .kind = .bool_, .expr = e });
    }

    /// `$t1 = subject` to declare before the prongs, or "" when the server decides all of them.
    fn switchSubject(self: *Emitter, sw: *const Switch) EmitError![]const u8 {
        for (sw.prongs) |p| if (p.patterns.len > 0) {
            if ((try self.hostCond(.{ .kind = .prong, .expr = sw.subject, .patterns = p.patterns })) == null) {
                const t = try self.tmp();
                return std.fmt.allocPrint(self.arena, "{s} = {s}", .{ t, try self.captureExpr(sw.subject) });
            }
        };
        return "";
    }

    /// Whether `subject` (`$t1 = ...`, see switchSubject()) is one of the prong's values.
    fn prongCond(self: *Emitter, sw: *const Switch, p: Switch.Prong, subject: []const u8) EmitError!Branches {
        const c: Cond = .{ .kind = .prong, .expr = sw.subject, .patterns = p.patterns };
        if (subject.len == 0) if (try self.hostCond(c)) |x| {
            try self.w(x.js);
            return self.decided(x.guard);
        };
        try self.prongTest(p.patterns, subject[0 .. std.mem.indexOfScalar(u8, subject, ' ') orelse subject.len]);
        return self.truth(c);
    }

    pub fn prongTest(self: *Emitter, patterns: []const Switch.Pattern, subject: []const u8) EmitError!void {
        for (patterns, 0..) |pat, i| {
            if (i > 0) try self.w(" || ");
            const from = try self.captureExpr(pat.from);
            if (pat.to) |to| {
                try self.out.print(self.arena, "({s} >= {s} && {s} <= {s})", .{ subject, from, subject, try self.captureExpr(to) });
            } else try self.out.print(self.arena, "{s} === {s}", .{ subject, from });
        }
    }

    fn awaits(js: []const u8) bool {
        return std.mem.indexOf(u8, js, "(await ") != null;
    }

    pub fn useHelper(self: *Emitter, name: []const u8) !void {
        try self.helpers_used.put(self.arena, name, {});
    }

    // --- expressions

    pub fn expr(self: *Emitter, e: *const Expr) EmitError!void {
        switch (e.kind) {
            .ident => |name| try self.ident(e, name),
            .int_lit => |s| {
                var buf: std.ArrayList(u8) = .empty;
                for (s) |c| if (c != '_') try buf.append(self.arena, c);
                if (std.mem.startsWith(u8, buf.items, "0o")) {
                    try self.w("0o");
                    try self.w(buf.items[2..]);
                } else try self.w(buf.items);
            },
            .float_lit => |s| {
                for (s) |c| if (c != '_') try self.out.append(self.arena, c);
                if (std.mem.indexOfAny(u8, s, "xX") != null) return self.fail(e.start, "hexadecimal float literals are not supported in browser code");
            },
            .string_lit => |s| {
                const v = (try decodeString(self.arena, s)) orelse return self.fail(e.start, "this string has an escape Zig doesn't have");
                try appendJsString(self.arena, &self.out, v);
            },
            .multiline_string => |s| {
                const v = try decodeMultiline(self.arena, s);
                try appendJsString(self.arena, &self.out, v);
            },
            .char_lit => |s| {
                // A Zig character literal is its code point, a number
                const inner = s[1 .. s.len - 1];
                const as_str = try std.fmt.allocPrint(self.arena, "\"{s}\"", .{inner});
                const v = (try decodeString(self.arena, as_str)) orelse return self.fail(e.start, "invalid character literal");
                const cp: u21 = if (v.len == 1) v[0] else if (v.len > 1 and v.len == (std.unicode.utf8ByteSequenceLength(v[0]) catch 0)) std.unicode.utf8Decode(v) catch return self.fail(e.start, "invalid character literal") else return self.fail(e.start, "invalid character literal");
                try self.out.print(self.arena, "{d}", .{cp});
            },
            .bool_lit => |b| try self.w(if (b) "true" else "false"),
            .null_lit => try self.w("null"),
            .undefined_lit => try self.w("undefined"),
            .enum_lit => |name| try appendJsString(self.arena, &self.out, name),
            .anon_struct => |fields| try self.objectLit(fields),
            .anon_list => |items| try self.listLit(items),
            .typed_struct => |ts| try self.objectLit(ts.fields),
            .typed_list => |tl| try self.listLit(tl.items),
            .type_expr => |src| return self.failFmt(e.start, "'{s}' is a type: browser code can't use it as a value", .{src}),
            .member => |m| try self.member(e, m.obj, m.name),
            .index => |ix| {
                try self.expr(ix.obj);
                try self.w("[");
                try self.expr(ix.idx);
                try self.w("]");
            },
            .slice => |sl| {
                try self.useHelper("slice");
                try self.w("__pe.zig.slice(");
                try self.expr(sl.obj);
                try self.w(", ");
                try self.expr(sl.from);
                if (sl.to) |to| {
                    try self.w(", ");
                    try self.expr(to);
                }
                try self.w(")");
            },
            .call => |c| try self.call(e, c.callee, c.args),
            .builtin_call => |b| try self.builtin(e, b.name, b.args),
            .unary => |u| {
                if (std.mem.eql(u8, u.op, "try")) {
                    // An error is an exception in the browser: it goes up as Zig's `try` does
                    return self.expr(u.operand);
                }
                if (std.mem.eql(u8, u.op, "&")) return self.expr(u.operand);
                if (std.mem.eql(u8, u.op, "-%")) return self.fail(e.start, "-% (wrapping negation) is not supported in browser code");
                try self.w("(");
                try self.w(u.op);
                try self.expr(u.operand);
                try self.w(")");
            },
            .deref => |inner| try self.expr(inner),
            .unwrap => |inner| try self.expr(inner),
            .paren => |inner| {
                try self.w("(");
                try self.expr(inner);
                try self.w(")");
            },
            .binary => |b| try self.binary(e, b.op, b.lhs, b.rhs),
            .catch_expr => |c| {
                // x catch y: y when x throws (sync, or awaited in a handler)
                const in_async = self.async_ok and self.lambda_depth == 0;
                try self.w(if (in_async) "(await (async () => {try {return " else "((() => {try {return ");
                try self.expr(c.lhs);
                try self.w(";} catch (");
                const mark = self.locals.items.len;
                if (c.capture) |cap| {
                    try self.pushLocal(cap);
                    try self.localName(cap);
                } else try self.w("$err");
                try self.w(") {return ");
                try self.expr(c.rhs);
                self.locals.shrinkRetainingCapacity(mark);
                try self.w(";}})())");
            },
            .if_expr => |i| {
                if (i.else_capture != null) return self.fail(e.start, "if (x) |v| ... else |err| ... is not supported in browser code");
                if (i.capture) |cap| {
                    if (try self.hostCond(.{ .kind = .some, .expr = i.cond })) |c| {
                        try self.w("(");
                        try self.w(c.js);
                        try self.w(" ? ");
                        {
                            const mark = try self.guard(&.{c.guard});
                            defer self.unguard(mark);
                            const value = try self.captureExpr(i.cond);
                            const then = try self.captureWith(cap, i.then);
                            if (awaits(then.js)) try self.out.print(self.arena, "(await (async ({s}) => ({s}))({s}))", .{ then.name, then.js, value }) else try self.out.print(self.arena, "(({s}) => ({s}))({s})", .{ then.name, then.js, value });
                        }
                        try self.w(" : ");
                        const mark = try self.guard(&.{.{ .id = c.guard.id, .yes = !c.guard.yes }});
                        defer self.unguard(mark);
                        if (i.otherwise) |o| try self.expr(o) else try self.w("null");
                        try self.w(")");
                        return;
                    }
                    const g = try self.truth(.{ .kind = .some, .expr = i.cond });
                    const t = try self.tmp();
                    const yes = try self.guard(g.yes);
                    const then = try self.captureWith(cap, i.then);
                    self.unguard(yes);
                    const no = try self.guard(g.no);
                    const otherwise = if (i.otherwise) |o| try self.captureExpr(o) else "null";
                    self.unguard(no);
                    const value = try self.captureExpr(i.cond);
                    // (a server call in a branch: the functions around it wait too)
                    const close = if (awaits(then.js)) ")" else "";
                    const js = try std.fmt.allocPrint(self.arena, "({s}) => {s} !== null && {s} !== undefined ? {s}({s}) => ({s}))({s}){s} : {s}", .{ t, t, t, if (awaits(then.js)) "(await (async " else "(", then.name, then.js, t, close, otherwise });
                    if (awaits(js)) try self.out.print(self.arena, "(await (async {s})({s}))", .{ js, value }) else try self.out.print(self.arena, "({s})({s})", .{ js, value });
                    return;
                }
                try self.w("(");
                const g = try self.condition(i.cond);
                try self.w(" ? ");
                {
                    const mark = try self.guard(g.yes);
                    defer self.unguard(mark);
                    try self.expr(i.then);
                }
                try self.w(" : ");
                const mark = try self.guard(g.no);
                defer self.unguard(mark);
                if (i.otherwise) |o| try self.expr(o) else try self.w("null");
                try self.w(")");
            },
            .switch_expr => |sw| {
                const subject = try self.switchSubject(sw);
                const saved_out = self.out;
                self.out = .empty;
                var guards: std.ArrayList(Guard) = .empty;
                var closed = false;
                for (sw.prongs, 0..) |p, n| {
                    if (p.capture != null) return self.fail(p.start, "a switch prong with a capture (|x|) is not supported in browser code");
                    const mark = if (n > 0) try self.guard(guards.items) else 0;
                    defer if (n > 0) self.unguard(mark);
                    if (p.patterns.len > 0) {
                        try self.w("(");
                        const g = try self.prongCond(sw, p, subject);
                        try self.w(") ? ");
                        const inner = try self.guard(g.yes);
                        defer self.unguard(inner);
                        try self.expr(p.expr.?);
                        try self.w(" : ");
                        try guards.appendSlice(self.arena, g.no);
                    } else {
                        if (n + 1 != sw.prongs.len) return self.fail(p.start, "write the else prong of a switch last in browser code");
                        try self.expr(p.expr.?);
                        closed = true;
                    }
                }
                if (!closed) try self.w("null");
                const js = self.out.items;
                self.out = saved_out;
                if (subject.len == 0) return self.out.print(self.arena, "({s})", .{js});
                const eq = std.mem.indexOf(u8, subject, " = ").?;
                if (awaits(js)) try self.out.print(self.arena, "(await (async ({s}) => ({s}))({s}))", .{ subject[0..eq], js, subject[eq + 3 ..] }) else try self.out.print(self.arena, "(({s}) => ({s}))({s})", .{ subject[0..eq], js, subject[eq + 3 ..] });
            },
            .block_expr => |b| {
                const saved_out = self.out;
                const saved_label = self.value_label;
                self.out = .empty;
                self.value_label = b.label;
                const r = self.stmts(b.stmts);
                const js = self.out.items;
                self.out = saved_out;
                self.value_label = saved_label;
                try r;
                if (awaits(js)) try self.out.print(self.arena, "(await (async () => {{{s}}})())", .{js}) else try self.out.print(self.arena, "((() => {{{s}}})())", .{js});
            },
            .return_expr => return self.fail(e.start, "'return' can't be used in browser code"),
            .opaque_code => |o| return self.failFmt(o.pos, "{s}", .{o.msg}),
            .lambda => |lam| try self.lambda(lam),
            .jsx => |el| {
                const hook = self.jsx_hook orelse return self.fail(e.start, "markup is not allowed here");
                try hook.emit(hook.ctx, self, el);
            },
        }
    }

    const Captured = struct { name: []const u8, js: []const u8 };

    /// `e` with a name of its own, as in `if (x) |name| e`.
    fn captureWith(self: *Emitter, name: []const u8, e: *const Expr) EmitError!Captured {
        const mark = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(mark);
        try self.pushLocal(name);
        const saved = self.out;
        self.out = .empty;
        defer self.out = saved;
        try self.localName(name);
        const js_name = self.out.items;
        return .{ .name = js_name, .js = try self.captureExpr(e) };
    }

    pub fn lambda(self: *Emitter, lam: Lambda) EmitError!void {
        const mark = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(mark);
        const label = self.value_label;
        self.value_label = null;
        defer self.value_label = label;
        self.lambda_depth += 1;
        defer self.lambda_depth -= 1;
        try self.w("((");
        for (lam.params, 0..) |p, i| {
            if (i > 0) try self.w(", ");
            try self.pushLocal(p);
            try self.localName(p);
        }
        try self.w(") => ");
        if (lam.body_expr) |b| {
            try self.w("(");
            try self.expr(b);
            try self.w(")");
        } else {
            try self.w("{");
            try self.stmts(lam.body_block.?);
            try self.w("}");
        }
        try self.w(")");
    }

    fn objectLit(self: *Emitter, fields: []const Field) EmitError!void {
        try self.w("{");
        for (fields, 0..) |f, i| {
            if (i > 0) try self.w(", ");
            try appendJsString(self.arena, &self.out, f.name);
            try self.w(": ");
            try self.expr(f.value);
        }
        try self.w("}");
    }

    fn listLit(self: *Emitter, items: []const *Expr) EmitError!void {
        try self.w("[");
        for (items, 0..) |it, i| {
            if (i > 0) try self.w(", ");
            try self.expr(it);
        }
        try self.w("]");
    }

    fn ident(self: *Emitter, e: *const Expr, name: []const u8) EmitError!void {
        if (self.isLocal(name)) return self.localName(name);
        if (self.host) |h| if (try h.ident(h.ctx, self, e, name)) return;
        switch (self.resolver.lookup(self.resolver.ctx, name)) {
            .state => {
                try self.w("__s.");
                try self.w(name);
            },
            .server_value => {
                try self.props_used.put(self.arena, name, {});
                try self.w("__p.");
                try self.w(name);
            },
            .server_fn => return self.failFmt(e.start, "'{s}' is a server function: call it, as in {s}(...)", .{ name, name }),
            .component => return self.failFmt(e.start, "'{s}' is a component: render it as <{s} />", .{ name, name }),
            .namespace => return self.failFmt(e.start, "'{s}' can't be used as a value in browser code", .{name}),
            .unknown => return self.failFmt(e.start, "'{s}' is not known in browser code: browser code can use the component's state, its parameters and locals, constants of the file, server functions (called over RPC) and the helpers in docs/zig-in-the-browser.md", .{name}),
        }
    }

    /// The dotted path of a member chain (`std.mem.eql`), or null.
    fn dottedPath(self: *Emitter, e: *const Expr) !?[]const u8 {
        return switch (e.kind) {
            .ident => |n| n,
            .member => |m| blk: {
                const base = (try self.dottedPath(m.obj)) orelse break :blk null;
                break :blk try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ base, m.name });
            },
            else => null,
        };
    }

    fn rootName(e: *const Expr) ?[]const u8 {
        return switch (e.kind) {
            .ident => |n| n,
            .member => |m| rootName(m.obj),
            else => null,
        };
    }

    fn isCall(self: *const Emitter, e: *const Expr) bool {
        if (e.kind != .ident or self.isLocal(e.kind.ident)) return false;
        for (self.calls) |c| if (std.mem.eql(u8, c, e.kind.ident)) return true;
        return false;
    }

    fn member(self: *Emitter, e: *const Expr, obj: *const Expr, name: []const u8) EmitError!void {
        if (self.isCall(obj)) {
            for ([_][]const u8{ "data", "status", "err", "loading", "progress", "err_data", "code" }) |f| {
                if (std.mem.eql(u8, f, name)) break;
            } else return self.failFmt(e.start, "a call has data, status, err, loading, progress, err_data, code and run(), not '{s}'", .{name});
            self.call_member = true;
            defer self.call_member = false;
            try self.expr(obj);
            try self.w("$");
            return self.w(name);
        }
        // (`rows.get` in rows.get(1) is a function, not a value)
        if (self.callee != e) if (self.host) |h| if (try h.field(h.ctx, self, e)) return;
        if (rootName(obj)) |root| if (!self.isLocal(root)) {
            const k = self.resolver.lookup(self.resolver.ctx, root);
            if (k == .namespace or (k == .unknown and (std.mem.eql(u8, root, "std") or std.mem.eql(u8, root, "lyn")))) {
                const path = (try self.dottedPath(e)) orelse return self.fail(e.start, "not supported in browser code");
                return self.failFmt(e.start, "'{s}' is not available in browser code (see docs/zig-in-the-browser.md for what is)", .{path});
            }
        };
        if (std.mem.eql(u8, name, "len")) {
            try self.useHelper("len");
            try self.w("__pe.zig.len(");
            try self.expr(obj);
            try self.w(")");
            return;
        }
        try self.expr(obj);
        if (needsRename(name)) {
            try self.w("[");
            try appendJsString(self.arena, &self.out, name);
            try self.w("]");
        } else {
            try self.w(".");
            try self.w(name);
        }
    }

    fn callArgs(self: *Emitter, list: []const *Expr) EmitError!void {
        for (list, 0..) |a, i| {
            if (i > 0) try self.w(", ");
            try self.expr(a);
        }
    }

    fn helperCall(self: *Emitter, helper: []const u8, list: []const *Expr) EmitError!void {
        try self.useHelper(helper);
        try self.w("__pe.zig.");
        try self.w(helper);
        try self.w("(");
        try self.callArgs(list);
        try self.w(")");
    }

    const StdMap = struct { path: []const u8, helper: []const u8, skip: usize = 0 };
    /// Zig std functions and their browser helper: `skip` leading arguments (the element type `u8`) are left out
    const std_map = [_]StdMap{
        .{ .path = "std.mem.eql", .helper = "eql", .skip = 1 },
        .{ .path = "std.mem.trim", .helper = "trim", .skip = 1 },
        .{ .path = "std.mem.trimLeft", .helper = "trimLeft", .skip = 1 },
        .{ .path = "std.mem.trimStart", .helper = "trimLeft", .skip = 1 },
        .{ .path = "std.mem.trimRight", .helper = "trimRight", .skip = 1 },
        .{ .path = "std.mem.trimEnd", .helper = "trimRight", .skip = 1 },
        .{ .path = "std.mem.startsWith", .helper = "startsWith", .skip = 1 },
        .{ .path = "std.mem.endsWith", .helper = "endsWith", .skip = 1 },
        .{ .path = "std.mem.indexOf", .helper = "indexOf", .skip = 1 },
        .{ .path = "std.mem.containsAtLeast", .helper = "contains", .skip = 1 },
        .{ .path = "std.ascii.eqlIgnoreCase", .helper = "eqlIgnoreCase" },
        .{ .path = "std.fmt.parseInt", .helper = "parseIntStrict", .skip = 1 },
        .{ .path = "std.fmt.parseFloat", .helper = "parseFloatStrict", .skip = 1 },
        .{ .path = "std.math.clamp", .helper = "clamp" },
        .{ .path = "std.math.sqrt", .helper = "sqrt" },
        .{ .path = "std.math.pow", .helper = "pow", .skip = 1 },
    };

    /// `lyn.<name>(...)` in browser code: the `__pe.zig` helper of that name. Bare names are the ones the docs show
    /// without `lyn.` (`formatNumber(...)`, `zIndexNext(...)`, `isAllowed(...)`).
    const lyn_helpers = [_][]const u8{
        "len",          "eql",        "append",        "slice",         "concat",    "filter",   "map",           "find",       "any",       "all",
        "count",        "sum",        "sumBy",         "sort",          "reverse",   "unique",   "range",         "keys",       "values",    "entries",
        "removeAt",     "trim",       "trimLeft",      "trimRight",     "toLower",   "toUpper",  "capitalize",    "startsWith", "endsWith",  "contains",
        "indexOf",      "split",      "join",          "replace",       "repeat",    "substr",   "padLeft",       "padRight",   "slugify",   "fmt",
        "formatNumber", "parseInt",   "parseFloat",    "str",           "int",       "float",    "bool",          "min",        "max",       "abs",
        "floor",        "ceil",       "round",         "sqrt",          "pow",       "clamp",    "jsonStringify", "jsonParse",  "urlEncode", "urlDecode",
        "zIndex",       "zIndexNext", "zIndexCurrent", "zIndexRelease", "isAllowed", "pagePath",
    };
    const bare_helpers = [_][]const u8{ "formatNumber", "parseInt", "parseFloat", "zIndex", "zIndexNext", "zIndexCurrent", "zIndexRelease", "isAllowed", "is_allowed" };

    pub fn isBareHelper(name: []const u8) bool {
        for (bare_helpers) |h| if (std.mem.eql(u8, h, name)) return true;
        return false;
    }

    pub fn isLynHelper(name: []const u8) bool {
        for (lyn_helpers) |h| if (std.mem.eql(u8, h, name)) return true;
        return false;
    }

    fn call(self: *Emitter, e: *const Expr, callee: *const Expr, list: []const *Expr) EmitError!void {
        if (callee.kind == .member and std.mem.eql(u8, callee.kind.member.name, "run") and self.isCall(callee.kind.member.obj)) {
            if (!self.async_ok or self.lambda_depth > 0) return self.fail(e.start, "run() belongs in an event handler");
            const name = callee.kind.member.obj.kind.ident;
            const idx = for (self.calls, 0..) |c, i| {
                if (std.mem.eql(u8, c, name)) break i;
            } else unreachable;
            try self.out.print(self.arena, "(await __s.__call({d}", .{idx});
            for (list) |x| {
                try self.w(", ");
                try self.expr(x);
            }
            return self.w("))");
        }
        const path = try self.dottedPath(callee);
        if (path) |p| {
            // Markup an if can return: nothing, and text
            if (std.mem.eql(u8, p, "lyn.node.empty") and list.len == 0) return self.w("null");
            if (std.mem.eql(u8, p, "lyn.node.text") and list.len == 1) return self.expr(list[0]);
            const root = rootName(callee).?;
            if (!self.isLocal(root)) {
                if (std.mem.startsWith(u8, p, "lyn.") and std.mem.indexOfScalarPos(u8, p, 4, '.') == null) {
                    const name = p[4..];
                    if (isLynHelper(name)) return self.helperCall(name, list);
                    if (std.mem.eql(u8, name, "navigate")) {
                        if (!self.async_ok) return self.fail(e.start, "lyn.navigate belongs in an event handler");
                        if (list.len < 1 or list.len > 2) return self.fail(e.start, "write it as lyn.navigate(\"/path\") or lyn.navigate(\"/path\", .{ .replace = true })");
                        if (list.len == 2) switch (list[1].kind) {
                            .anon_struct => |fields| for (fields) |f| {
                                const known = for ([_][]const u8{ "replace", "shallow", "reload", "title", "external" }) |k| {
                                    if (std.mem.eql(u8, k, f.name)) break true;
                                } else false;
                                if (!known) return self.failFmt(f.value.start, "lyn.navigate has the options replace, shallow, reload, title and external, not '{s}'", .{f.name});
                            },
                            .anon_list => |items| if (items.len > 0) return self.fail(list[1].start, "the options of lyn.navigate are .{ .replace = true }"),
                            else => return self.fail(list[1].start, "the options of lyn.navigate are .{ .replace = true }"),
                        };
                        // This site only, unless .external = true: the address is often from data
                        try self.w("__lyn.navigate(");
                        try self.expr(list[0]);
                        try self.w(", {");
                        var external = false;
                        if (list.len == 2 and list[1].kind == .anon_struct) for (list[1].kind.anon_struct) |f| {
                            if (std.mem.eql(u8, f.name, "external")) {
                                if (f.value.kind != .bool_lit) return self.fail(f.value.start, ".external is true or false");
                                external = f.value.kind.bool_lit;
                                continue;
                            }
                            try self.w(f.name);
                            try self.w(": ");
                            try self.expr(f.value);
                            try self.w(", ");
                        };
                        return self.w(if (external) "})" else "sameOrigin: true})");
                    }
                    if (std.mem.eql(u8, name, "is_allowed")) return self.helperCall("isAllowed", list);
                    return self.failFmt(e.start, "lyn.{s} is not a browser helper (see docs/zig-in-the-browser.md)", .{name});
                }
                if (std.mem.startsWith(u8, p, "std.")) {
                    for (std_map) |m| if (std.mem.eql(u8, m.path, p)) {
                        if (list.len < m.skip) return self.failFmt(e.start, "{s} needs more arguments", .{p});
                        return self.helperCall(m.helper, list[m.skip..]);
                    };
                    if (std.mem.eql(u8, p, "std.fmt.allocPrint") or std.mem.eql(u8, p, "std.fmt.bufPrint") or std.mem.eql(u8, p, "std.fmt.comptimePrint")) {
                        // (allocator or buffer,) "format", .{ args }
                        const fmt_at: usize = if (std.mem.eql(u8, p, "std.fmt.comptimePrint")) 0 else 1;
                        if (list.len != fmt_at + 2) return self.failFmt(e.start, "{s} needs a format and .{{ arguments }}", .{p});
                        try self.useHelper("fmt");
                        try self.w("__pe.zig.fmt(");
                        try self.expr(list[fmt_at]);
                        const fa = list[fmt_at + 1];
                        switch (fa.kind) {
                            .anon_list => |items| for (items) |it| {
                                try self.w(", ");
                                try self.expr(it);
                            },
                            else => return self.fail(fa.start, "the arguments of a format must be written .{ a, b }"),
                        }
                        try self.w(")");
                        return;
                    }
                    if (std.mem.eql(u8, p, "std.ascii.lowerString") or std.mem.eql(u8, p, "std.ascii.upperString") or
                        std.mem.eql(u8, p, "std.ascii.allocLowerString") or std.mem.eql(u8, p, "std.ascii.allocUpperString"))
                    {
                        if (list.len != 2) return self.failFmt(e.start, "{s} takes two arguments", .{p});
                        return self.helperCall(if (std.mem.indexOf(u8, p, "ower") != null) "toLower" else "toUpper", list[1..]);
                    }
                    if (std.mem.eql(u8, p, "std.mem.concat")) {
                        if (list.len != 3) return self.fail(e.start, "std.mem.concat takes an allocator, a type and .{ a, b }");
                        return self.helperCall("concatAll", list[2..]);
                    }
                    return self.failFmt(e.start, "{s} is not available in browser code (see docs/zig-in-the-browser.md for what is)", .{p});
                }
                if (std.mem.indexOfScalar(u8, p, '.') == null) {
                    for (bare_helpers) |h| if (std.mem.eql(u8, h, p)) return self.helperCall(if (std.mem.eql(u8, p, "is_allowed")) "isAllowed" else p, list);
                    switch (self.resolver.lookup(self.resolver.ctx, p)) {
                        .server_fn => {
                            if (!self.async_ok or self.lambda_depth > 0) {
                                return self.failFmt(e.start, "'{s}' runs on the server: it can be called in an event handler, not in markup or a lambda (keep its result in a state and show that)", .{p});
                            }
                            try self.rpcs_used.put(self.arena, p, {});
                            self.uses_server = true;
                            try self.w("(await __lyn.callServer(");
                            try appendJsString(self.arena, &self.out, p);
                            try self.w(", [");
                            try self.callArgs(list);
                            try self.w("]))");
                            return;
                        },
                        .component => return self.failFmt(e.start, "'{s}' is a component: render it as <{s} ... />", .{ p, p }),
                        // Not JavaScript's function of that name, which does something else (DC-06)
                        .unknown, .namespace => return self.failFmt(e.start, "'{s}' is not a function of this project or a browser helper (see docs/zig-in-the-browser.md)", .{p}),
                        else => {},
                    }
                }
                // A method of a namespace or type the browser doesn't have
                const k = self.resolver.lookup(self.resolver.ctx, root);
                if (k == .namespace or (k == .unknown and !std.mem.eql(u8, root, p))) {
                    return self.failFmt(e.start, "{s} is not available in browser code (see docs/zig-in-the-browser.md for what is)", .{p});
                }
            }
        }
        // Calls of values (a lambda param, e.preventDefault(), a field)
        self.callee = callee;
        try self.expr(callee);
        self.callee = null;
        try self.w("(");
        try self.callArgs(list);
        try self.w(")");
    }

    fn builtin(self: *Emitter, e: *const Expr, name: []const u8, list: []const *Expr) EmitError!void {
        const n = name[1..];
        const Simple = struct { zig: []const u8, js: []const u8, argc: usize };
        const simple = [_]Simple{
            .{ .zig = "min", .js = "__pe.zig.min", .argc = 0 },
            .{ .zig = "max", .js = "__pe.zig.max", .argc = 0 },
            .{ .zig = "abs", .js = "Math.abs", .argc = 1 },
            .{ .zig = "floor", .js = "Math.floor", .argc = 1 },
            .{ .zig = "ceil", .js = "Math.ceil", .argc = 1 },
            .{ .zig = "trunc", .js = "Math.trunc", .argc = 1 },
            .{ .zig = "sqrt", .js = "Math.sqrt", .argc = 1 },
            .{ .zig = "round", .js = "__pe.zig.round", .argc = 1 },
        };
        for (simple) |s| if (std.mem.eql(u8, s.zig, n)) {
            if (s.argc != 0 and list.len != s.argc) return self.failFmt(e.start, "{s} takes {d} argument(s)", .{ name, s.argc });
            if (std.mem.startsWith(u8, s.js, "__pe.zig.")) try self.useHelper(s.js[9..]);
            try self.w(s.js);
            try self.w("(");
            try self.callArgs(list);
            try self.w(")");
            return;
        };
        // Casts keep the value: a JS number is both an integer and a float
        for ([_][]const u8{ "intCast", "floatCast", "floatFromInt", "ptrCast", "constCast", "alignCast", "enumFromInt", "errorCast" }) |c| {
            if (std.mem.eql(u8, c, n)) {
                if (list.len != 1) return self.failFmt(e.start, "{s} takes one argument", .{name});
                return self.expr(list[0]);
            }
        }
        if (std.mem.eql(u8, n, "as")) {
            if (list.len != 2) return self.fail(e.start, "@as takes a type and a value");
            return self.expr(list[1]);
        }
        if (std.mem.eql(u8, n, "intFromFloat") or std.mem.eql(u8, n, "truncate")) {
            if (list.len != 1) return self.failFmt(e.start, "{s} takes one argument", .{name});
            try self.w("Math.trunc(");
            try self.expr(list[0]);
            try self.w(")");
            return;
        }
        if (std.mem.eql(u8, n, "intFromBool")) {
            if (list.len != 1) return self.fail(e.start, "@intFromBool takes one argument");
            try self.w("((");
            try self.expr(list[0]);
            try self.w(") ? 1 : 0)");
            return;
        }
        if (std.mem.eql(u8, n, "divTrunc") or std.mem.eql(u8, n, "divFloor") or std.mem.eql(u8, n, "divExact")) {
            if (list.len != 2) return self.failFmt(e.start, "{s} takes two arguments", .{name});
            try self.w(if (std.mem.eql(u8, n, "divFloor")) "Math.floor((" else "Math.trunc((");
            try self.expr(list[0]);
            try self.w(") / (");
            try self.expr(list[1]);
            try self.w("))");
            return;
        }
        if (std.mem.eql(u8, n, "rem") or std.mem.eql(u8, n, "mod")) {
            if (list.len != 2) return self.failFmt(e.start, "{s} takes two arguments", .{name});
            if (n[0] == 'r') {
                try self.w("((");
                try self.expr(list[0]);
                try self.w(") % (");
                try self.expr(list[1]);
                try self.w("))");
            } else {
                // @mod: the sign of the divisor
                const a = try self.captureExpr(list[0]);
                const b = try self.captureExpr(list[1]);
                try self.out.print(self.arena, "((($a, $b) => (($a % $b) + $b) % $b)({s}, {s}))", .{ a, b });
            }
            return;
        }
        if (std.mem.eql(u8, n, "tagName")) {
            if (list.len != 1) return self.fail(e.start, "@tagName takes one argument");
            // Enum values are their names in the browser (std.json writes them so)
            return self.expr(list[0]);
        }
        return self.failFmt(e.start, "{s} is not supported in browser code", .{name});
    }

    /// `&`, `|` or `^` of two bools, which is a number in JavaScript: `(a & b) === true` is never true there.
    fn ofBools(self: *const Emitter, op: []const u8, lhs: *const Expr, rhs: *const Expr) bool {
        if (op.len == 0 or std.mem.indexOfScalar(u8, "&|^", op[0]) == null or (op.len == 2 and op[1] != '=')) return false;
        const h = self.host orelse return false;
        return h.isBool(h.ctx, lhs) or h.isBool(h.ctx, rhs);
    }

    fn binary(self: *Emitter, e: *const Expr, op: []const u8, lhs: *const Expr, rhs: *const Expr) EmitError!void {
        if (op.len == 1 and self.ofBools(op, lhs, rhs)) {
            try self.w("!!(");
            try self.expr(lhs);
            try self.w(" ");
            try self.w(op);
            try self.w(" ");
            try self.expr(rhs);
            return self.w(")");
        }
        const js: []const u8 = if (std.mem.eql(u8, op, "and"))
            "&&"
        else if (std.mem.eql(u8, op, "or"))
            "||"
        else if (std.mem.eql(u8, op, "=="))
            "==="
        else if (std.mem.eql(u8, op, "!="))
            "!=="
        else if (std.mem.eql(u8, op, "orelse"))
            "??"
        else if (std.mem.eql(u8, op, "++")) {
            try self.useHelper("concat");
            try self.w("__pe.zig.concat(");
            try self.expr(lhs);
            try self.w(", ");
            try self.expr(rhs);
            try self.w(")");
            return;
        } else if (std.mem.eql(u8, op, "**") or std.mem.eql(u8, op, "||") or (op.len == 2 and (op[1] == '%' or op[1] == '|')) or std.mem.eql(u8, op, "<<|"))
            return self.failFmt(e.start, "'{s}' is not supported in browser code", .{op})
        else
            op;
        if (std.mem.eql(u8, op, "and") or std.mem.eql(u8, op, "or")) {
            _ = try self.condition(e);
            return;
        }
        if (std.mem.eql(u8, op, "orelse") and rhs.kind == .return_expr and self.recomputing) return self.expr(lhs);
        if (std.mem.eql(u8, op, "orelse")) {
            try self.w("(");
            try self.expr(lhs);
            try self.w(" ?? ");
            const g = try self.truth(.{ .kind = .some, .expr = lhs });
            const mark = try self.guard(g.no);
            defer self.unguard(mark);
            try self.expr(rhs);
            return self.w(")");
        }
        // `.len / 2` is a whole number in Zig
        const whole = std.mem.eql(u8, op, "/") and (countsItems(lhs) or countsItems(rhs));
        try self.w(if (whole) "Math.trunc(" else "(");
        try self.expr(lhs);
        try self.w(" ");
        try self.w(js);
        try self.w(" ");
        try self.expr(rhs);
        try self.w(")");
    }

    fn countsItems(e: *const Expr) bool {
        return switch (e.kind) {
            .member => |m| std.mem.eql(u8, m.name, "len"),
            .paren => |inner| countsItems(inner),
            .binary => |b| b.op.len == 1 and (countsItems(b.lhs) or countsItems(b.rhs)),
            else => false,
        };
    }
};

// ---------------------------------------------------------------------------------------------------------------------
// Names code reads

/// Calls `f(ctx, name, pos)` for every identifier token in src[start..end] that is not a field name (after `.`):
/// what decides whether markup depends on state. Markup in the code is scanned too.
pub fn scanNames(src: []const u8, start: usize, end: usize, ctx: anytype, comptime f: fn (@TypeOf(ctx), []const u8, usize) anyerror!void) anyerror!void {
    var lex = Lexer{ .src = src, .pos = start, .limit = end };
    var prev_dot = false;
    while (true) {
        const t = lex.next();
        if (t.tag == .eof) break;
        if (t.tag == .ident and !prev_dot) try f(ctx, identName(src[t.start..t.end]), t.start);
        prev_dot = t.tag == .punct and std.mem.eql(u8, src[t.start..t.end], ".");
    }
}

/// Whether src[start..end] has markup with an event handler in it (`<button onClick={...}`).
pub fn hasHandlerAttr(src: []const u8, start: usize, end: usize) bool {
    var lex = Lexer{ .src = src, .pos = start, .limit = end };
    var prev: Token = .{ .tag = .eof, .start = 0, .end = 0 };
    while (true) {
        const t = lex.next();
        if (t.tag == .eof) return false;
        if (prev.tag == .ident and t.tag == .punct and std.mem.eql(u8, src[t.start..t.end], "=")) {
            const n = src[prev.start..prev.end];
            if (n.len > 2 and n[0] == 'o' and n[1] == 'n' and std.ascii.isUpper(n[2])) return true;
        }
        prev = t;
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Tests

fn testResolver(_: *anyopaque, name: []const u8) NameKind {
    if (std.mem.eql(u8, name, "count") or std.mem.eql(u8, name, "items") or std.mem.eql(u8, name, "total") or std.mem.eql(u8, name, "draft")) return .state;
    if (std.mem.eql(u8, name, "limit") or std.mem.eql(u8, name, "slug")) return .server_value;
    if (std.mem.eql(u8, name, "saveNote")) return .server_fn;
    if (std.mem.eql(u8, name, "std") or std.mem.eql(u8, name, "lyn")) return .namespace;
    return .unknown;
}

fn translateHandlerForTest(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    var p = Parser.init(arena, src, 0, src.len);
    const stmts = try p.parseStmtsUntil(null);
    var dummy: u8 = 0;
    var em = Emitter.init(arena, src, .{ .ctx = &dummy, .lookup = testResolver });
    em.async_ok = true;
    try em.stmts(stmts);
    return @import("sourcemap.zig").strip(arena, em.out.items);
}

test "Zig statements become JavaScript: loops, typed locals, captures, labels, destructuring (DC-04)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const js = try translateHandlerForTest(a, "var n: i64 = 0; for (items) |it| { if (it == 2) continue; n += it; } total = n;");
    try std.testing.expect(std.mem.indexOf(u8, js, "let n = 0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "__s.total = n;") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, ": i64") == null);
    try std.testing.expect(std.mem.indexOf(u8, js, "|it|") == null);

    const swap = try translateHandlerForTest(a, "count, total = .{ total, count };");
    try std.testing.expect(std.mem.indexOf(u8, swap, "[__s.count,__s.total] = __pe.zig.values([__s.total, __s.count]);") != null);

    const rpc = try translateHandlerForTest(a, "draft = saveNote(draft);");
    try std.testing.expectEqualStrings("__s.draft = (await __lyn.callServer(\"saveNote\", [__s.draft]));", rpc);

    const parsed = try translateHandlerForTest(a, "count = std.fmt.parseInt(i64, draft, 10) catch 0;");
    try std.testing.expect(std.mem.indexOf(u8, parsed, "__pe.zig.parseIntStrict(__s.draft, 10)") != null);

    const ifx = try translateHandlerForTest(a, "draft = if (count > 0) \"pos\" else \"nonpos\";");
    try std.testing.expectEqualStrings("__s.draft = ((__s.count > 0) ? \"pos\" : \"nonpos\");", ifx);

    const lbl = try translateHandlerForTest(a, "outer: for (0..3) |i| { var j: i64 = 0; while (j < 3) : (j += 1) { if (j == i) continue :outer; } }");
    try std.testing.expect(std.mem.indexOf(u8, lbl, "outer: for (let") != null);
    try std.testing.expect(std.mem.indexOf(u8, lbl, "continue outer;") != null);
    try std.testing.expect(std.mem.indexOf(u8, lbl, "for (; (j < 3); j += 1)") != null);

    // A user name that the runtime or JS uses is renamed
    const renamed = try translateHandlerForTest(a, "const new = 1; const s = new + 1; total = s;");
    try std.testing.expect(std.mem.indexOf(u8, renamed, "const new$ = 1;const s$ = (new$ + 1);__s.total = s$;") != null);
}

test "what can't run in the browser is an error at its position, never JavaScript (DC-04, DC-05, DC-28)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{
        "total = std.fs.cwd();",
        "total = undefinedHelper(1);",
        "limit = 3;",
        "switch (draft) { .text => |t| { total = t; }, else => {} }",
        "total = blk: { return; };",
        "total = outer: { total = inner: { break :outer 1; }; break :outer 2; };",
        "defer total = 1;",
        "total = lyn.db.query();",
        "total = count +% 1;",
    }) |src| {
        errdefer std.debug.print("translated: {s}\n", .{src});
        var p = Parser.init(a, src, 0, src.len);
        const stmts = p.parseStmtsUntil(null) catch continue; // a parse error is reported as such
        var dummy: u8 = 0;
        var em = Emitter.init(a, src, .{ .ctx = &dummy, .lookup = testResolver });
        em.async_ok = true;
        try std.testing.expectError(error.Unsupported, em.stmts(stmts));
        try std.testing.expect(em.diags.items.len == 1);
    }
}
