//! User-land parsers used by the challenge app (CSV, arithmetic expressions, mini-markdown).
const std = @import("std");

pub const CsvError = error{ UnterminatedQuote, BadQuote, OutOfMemory };

/// RFC-4180 CSV: quoted fields, "" escapes, embedded CR/LF inside quotes.
pub fn parseCsv(a: std.mem.Allocator, src: []const u8) CsvError![][][]const u8 {
    var rows: std.ArrayList([][]const u8) = .empty;
    var row: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_quotes = false;
    var field_started = false;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (in_quotes) {
            if (c == '"') {
                if (i + 1 < src.len and src[i + 1] == '"') {
                    try field.append(a, '"');
                    i += 1;
                } else {
                    in_quotes = false;
                    // after closing quote only , \r \n or EOF are legal
                    if (i + 1 < src.len and src[i + 1] != ',' and src[i + 1] != '\n' and src[i + 1] != '\r') return error.BadQuote;
                }
            } else try field.append(a, c);
            continue;
        }
        switch (c) {
            '"' => {
                if (field.items.len != 0) return error.BadQuote;
                in_quotes = true;
                field_started = true;
            },
            ',' => {
                try row.append(a, try field.toOwnedSlice(a));
                field_started = false;
            },
            '\r' => {},
            '\n' => {
                try row.append(a, try field.toOwnedSlice(a));
                try rows.append(a, try row.toOwnedSlice(a));
                field_started = false;
            },
            else => {
                try field.append(a, c);
                field_started = true;
            },
        }
    }
    if (in_quotes) return error.UnterminatedQuote;
    if (field.items.len > 0 or row.items.len > 0 or field_started) {
        try row.append(a, try field.toOwnedSlice(a));
        try rows.append(a, try row.toOwnedSlice(a));
    }
    return rows.toOwnedSlice(a);
}

pub const ExprError = error{ UnexpectedChar, UnexpectedEnd, DivByZero, TooDeep, Trailing };

/// Recursive-descent arithmetic: + - * / % ^ (right assoc), unary minus, parentheses.
pub const Expr = struct {
    s: []const u8,
    i: usize = 0,
    depth: usize = 0,

    pub fn eval(src: []const u8) ExprError!f64 {
        var p = Expr{ .s = src };
        const v = try p.parseAdd();
        p.skip();
        if (p.i != p.s.len) return error.Trailing;
        return v;
    }
    fn skip(p: *Expr) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t')) p.i += 1;
    }
    fn peek(p: *Expr) ?u8 {
        p.skip();
        return if (p.i < p.s.len) p.s[p.i] else null;
    }
    fn parseAdd(p: *Expr) ExprError!f64 {
        var v = try p.parseMul();
        while (p.peek()) |c| {
            if (c == '+') {
                p.i += 1;
                v += try p.parseMul();
            } else if (c == '-') {
                p.i += 1;
                v -= try p.parseMul();
            } else break;
        }
        return v;
    }
    fn parseMul(p: *Expr) ExprError!f64 {
        var v = try p.parsePow();
        while (p.peek()) |c| {
            if (c == '*') {
                p.i += 1;
                v *= try p.parsePow();
            } else if (c == '/') {
                p.i += 1;
                const d = try p.parsePow();
                if (d == 0) return error.DivByZero;
                v /= d;
            } else if (c == '%') {
                p.i += 1;
                const d = try p.parsePow();
                if (d == 0) return error.DivByZero;
                v = @rem(v, d);
            } else break;
        }
        return v;
    }
    fn parsePow(p: *Expr) ExprError!f64 {
        const base = try p.parseUnary();
        if (p.peek()) |c| if (c == '^') {
            p.i += 1;
            const e = try p.parsePow();
            return std.math.pow(f64, base, e);
        };
        return base;
    }
    fn parseUnary(p: *Expr) ExprError!f64 {
        if (p.peek()) |c| if (c == '-') {
            p.i += 1;
            p.depth += 1;
            if (p.depth > 500) return error.TooDeep;
            defer p.depth -= 1;
            return -(try p.parseUnary());
        };
        return p.parseAtom();
    }
    fn parseAtom(p: *Expr) ExprError!f64 {
        const c = p.peek() orelse return error.UnexpectedEnd;
        if (c == '(') {
            p.i += 1;
            p.depth += 1;
            if (p.depth > 500) return error.TooDeep;
            defer p.depth -= 1;
            const v = try p.parseAdd();
            if ((p.peek() orelse return error.UnexpectedEnd) != ')') return error.UnexpectedChar;
            p.i += 1;
            return v;
        }
        const start = p.i;
        while (p.i < p.s.len and (std.ascii.isDigit(p.s[p.i]) or p.s[p.i] == '.')) p.i += 1;
        if (start == p.i) return error.UnexpectedChar;
        return std.fmt.parseFloat(f64, p.s[start..p.i]) catch error.UnexpectedChar;
    }
};

/// JSON nesting depth and some stats of a parsed std.json.Value.
pub const JsonStats = struct { depth: usize, strings: usize, numbers: usize, max_string_bytes: usize, codepoints_of_longest: usize };

pub fn jsonStats(v: std.json.Value) JsonStats {
    var st = JsonStats{ .depth = 0, .strings = 0, .numbers = 0, .max_string_bytes = 0, .codepoints_of_longest = 0 };
    walk(v, 1, &st);
    return st;
}
fn walk(v: std.json.Value, d: usize, st: *JsonStats) void {
    if (d > st.depth) st.depth = d;
    switch (v) {
        .array => |arr| for (arr.items) |x| walk(x, d + 1, st),
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |e| walk(e.value_ptr.*, d + 1, st);
        },
        .string => |s| {
            st.strings += 1;
            if (s.len > st.max_string_bytes) {
                st.max_string_bytes = s.len;
                st.codepoints_of_longest = std.unicode.utf8CountCodepoints(s) catch 0;
            }
        },
        .integer, .float, .number_string => st.numbers += 1,
        else => {},
    }
}
