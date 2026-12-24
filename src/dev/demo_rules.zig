//! Which Zig a demo of Studio's Online Explorer may be made of.
//!
//! The component and its example come from a repository, so this is somebody else's code, and Zig does more than compute
//! while it compiles: `@embedFile` and `@cImport` read files, `asm` and `extern` bring in what no rule sees. So what a demo
//! may use is a list, and everything else is refused before the compiler gets it: a demo computes, and shows what came
//! out. The compiler and the program run in a sandbox as well (`demo.zig`), and each of the two has to do by itself.
//!
//! The generated files are looked at, not the `.lynz` ones: they are what is compiled, Zig from the first line to the last,
//! and have the lines of their `.lynz` file.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Tag = std.zig.Token.Tag;

/// Why a file isn't compiled. `what` is the code that isn't on the list.
pub const Refused = struct { line: usize, what: []const u8 };

/// What of `std` a demo may use, with all that is in it: nothing there knows a file, a connection, a process or a thread.
pub const of_std = [_][]const u8{
    "ArrayHashMapUnmanaged",
    "ArrayList",
    "ArrayListUnmanaged",
    "AutoArrayHashMapUnmanaged",
    "AutoHashMap",
    "AutoHashMapUnmanaged",
    "BufSet",
    "Deque",
    "DoublyLinkedList",
    "DynamicBitSet",
    "EnumArray",
    "EnumMap",
    "EnumSet",
    "HashMap",
    "HashMapUnmanaged",
    "Io.Writer",
    "MultiArrayList",
    "PriorityQueue",
    "Random",
    "SemanticVersion",
    "SinglyLinkedList",
    "StaticBitSet",
    "StaticStringMap",
    "StringArrayHashMapUnmanaged",
    "StringHashMap",
    "StringHashMapUnmanaged",
    "ascii",
    "atomic.Value",
    "base64",
    "debug.assert",
    "enums",
    "fmt",
    "hash",
    "json",
    "math",
    "mem",
    "meta",
    "sort",
    "time",
    "unicode",
};

/// What of `lyn` a component uses, by itself or in the Zig that is generated from it. The rest is the app's: its request,
/// database, files, mail, queue and server.
pub const of_lyn = [_][]const u8{
    "Attr",
    "Node",
    "ZIndex",
    "lynz.Call",
    "lynz.IslandDef",
    "lynz.List",
    "lynz.State",
    "lynz.attr",
    "lynz.block",
    "lynz.callOf",
    "lynz.callState",
    "lynz.child",
    "lynz.context",
    "lynz.empty",
    "lynz.failed",
    "lynz.holds",
    "lynz.island",
    "lynz.islandOf",
    "lynz.note",
    "lynz.orNull",
    "lynz.same",
    "lynz.show",
    "lynz.some",
    "lynz.state",
    "lynz.textSlot",
    "meta",
    "node.el",
    "node.empty",
    "node.fragment",
    "node.gated",
    "node.rawHtml",
    "node.scratchAllocator",
    "node.text",
    "title",
};

const Names = std.StaticStringMap(void);

/// The builtins that compute, or say something about a type. (`@field` isn't one of them: it finds `std` under any name.)
const builtins: Names = .initComptime(.{
    .{"@Vector"},    .{"@Int"},             .{"@Tuple"},    .{"@Struct"},       .{"@Union"},        .{"@Enum"},        .{"@EnumLiteral"},     .{"@TypeOf"},          .{"@This"},
    .{"@abs"},       .{"@addWithOverflow"}, .{"@alignOf"},  .{"@as"},           .{"@backingInt"},   .{"@bitCast"},     .{"@bitReverse"},      .{"@bitSizeOf"},       .{"@branchHint"},
    .{"@byteSwap"},  .{"@ceil"},            .{"@clz"},      .{"@compileError"}, .{"@cos"},          .{"@ctz"},         .{"@divExact"},        .{"@divFloor"},        .{"@divTrunc"},
    .{"@errorName"}, .{"@exp"},             .{"@exp2"},     .{"@floatCast"},    .{"@floatFromInt"}, .{"@floor"},       .{"@fromBackingInt"},  .{"@hasDecl"},         .{"@hasField"},
    .{"@import"},    .{"@inComptime"},      .{"@intCast"},  .{"@intFromBool"},  .{"@intFromEnum"},  .{"@enumFromInt"}, .{"@intFromFloat"},    .{"@log"},             .{"@log10"},
    .{"@log2"},      .{"@max"},             .{"@memcpy"},   .{"@memmove"},      .{"@memset"},       .{"@min"},         .{"@mod"},             .{"@mulAdd"},          .{"@mulWithOverflow"},
    .{"@panic"},     .{"@popCount"},        .{"@reduce"},   .{"@rem"},          .{"@round"},        .{"@select"},      .{"@shlExact"},        .{"@shlWithOverflow"}, .{"@shrExact"},
    .{"@shuffle"},   .{"@sin"},             .{"@sizeOf"},   .{"@splat"},        .{"@sqrt"},         .{"@src"},         .{"@subWithOverflow"}, .{"@tagName"},         .{"@tan"},
    .{"@trunc"},     .{"@truncate"},        .{"@typeInfo"}, .{"@typeName"},     .{"@unionInit"},
});

/// Words of the language that reach out of the program, or say where it lies in memory
fn isRefused(tag: Tag) bool {
    return switch (tag) {
        .keyword_asm, .keyword_extern, .keyword_export, .keyword_linksection, .keyword_addrspace, .keyword_callconv, .keyword_volatile, .keyword_allowzero, .keyword_threadlocal => true,
        else => false,
    };
}

/// What is wrong with the code of a file, the first thing. `others` are the files that it may import: those of the demo.
pub fn problem(a: Allocator, code: []const u8, others: []const []const u8) Allocator.Error!?Refused {
    const source = try a.dupeSentinel(u8, code, 0);
    // (Zig's own reader ends at the first of these)
    if (std.mem.indexOfScalar(u8, code, 0)) |at| return .{ .line = lineOf(code, at), .what = "a NUL" };
    const r: Reader = .{ .source = source, .tokens = try tokensOf(a, source), .others = others };
    var i: usize = 0;
    while (i < r.tokens.len) {
        const read = try r.one(a, i);
        if (read.what) |what| return .{ .line = lineOf(code, r.tokens[i].from), .what = what };
        i = read.next;
    }
    return null;
}

const Token = struct { tag: Tag, from: usize, to: usize };

fn tokensOf(a: Allocator, source: [:0]const u8) Allocator.Error![]const Token {
    var out: std.ArrayList(Token) = .empty;
    var it = std.zig.Tokenizer.init(source);
    while (true) {
        const t = it.next();
        if (t.tag == .eof) return out.items;
        try out.append(a, .{ .tag = t.tag, .from = t.loc.start, .to = t.loc.end });
    }
}

fn lineOf(code: []const u8, at: usize) usize {
    return 1 + std.mem.count(u8, code[0..at], "\n");
}

const Reader = struct {
    source: [:0]const u8,
    tokens: []const Token,
    others: []const []const u8,

    const Read = struct {
        next: usize = 0,
        what: ?[]const u8 = null,
    };

    fn tag(self: Reader, i: usize) Tag {
        return if (i < self.tokens.len) self.tokens[i].tag else .eof;
    }

    fn text(self: Reader, i: usize) []const u8 {
        return if (i < self.tokens.len) self.source[self.tokens[i].from..self.tokens[i].to] else "";
    }

    /// The name that an identifier is: `@"std"` is `std`. Null for one with an escape in it, which nobody needs.
    fn name(self: Reader, i: usize) ?[]const u8 {
        const t = self.text(i);
        if (!std.mem.startsWith(u8, t, "@\"")) return t;
        if (t.len < 3 or std.mem.indexOfScalar(u8, t, '\\') != null) return null;
        return t[2 .. t.len - 1];
    }

    fn one(self: Reader, a: Allocator, i: usize) Allocator.Error!Read {
        const t = self.tag(i);
        if (t == .invalid or isRefused(t)) return .{ .what = self.text(i) };
        if (t == .builtin) {
            if (!builtins.has(self.text(i))) return .{ .what = self.text(i) };
            if (std.mem.eql(u8, self.text(i), "@import")) return self.import(a, i);
        }
        if (t != .identifier) return .{ .next = i + 1 };
        const word = self.name(i) orelse return .{ .what = self.text(i) };
        for ([_]struct { []const u8, []const []const u8 }{ .{ "std", &of_std }, .{ "lyn", &of_lyn } }) |lib| if (std.mem.eql(u8, word, lib[0])) return self.path(a, i, lib[0], lib[1]);
        return .{ .next = i + 1 };
    }

    /// `const std = @import("std");` is the one form there is of it, so that every use of `std` has that name.
    fn declares(self: Reader, i: usize, lib: []const u8) bool {
        if (self.tag(i) != .identifier or i == 0 or self.tag(i - 1) != .keyword_const) return false;
        const rest = [_]Tag{ .equal, .builtin, .l_paren, .string_literal, .r_paren, .semicolon };
        for (rest, i + 1..) |want, k| if (self.tag(k) != want) return false;
        const given = self.text(i + 4);
        return std.mem.eql(u8, self.name(i) orelse "", lib) and std.mem.eql(u8, self.text(i + 2), "@import") and std.mem.eql(u8, given[1 .. given.len - 1], lib);
    }

    /// `std` and `lyn` stand before a dot and a name of the list: whoever could name them by themselves could name all of it.
    fn path(self: Reader, a: Allocator, i: usize, lib: []const u8, list: []const []const u8) Allocator.Error!Read {
        if (self.declares(i, lib)) return .{ .next = i + 7 };
        // (`x.std` is `std` too, where `x` is a file)
        if (i > 0 and self.tag(i - 1) == .period) return .{ .what = try std.fmt.allocPrint(a, ".{s}", .{lib}) };
        var used: []const u8 = "";
        var next = i + 1;
        for (0..2) |_| {
            if (self.tag(next) != .period or self.tag(next + 1) != .identifier) break;
            const part = self.name(next + 1) orelse break;
            used = if (used.len == 0) part else try std.fmt.allocPrint(a, "{s}.{s}", .{ used, part });
            next += 2;
            for (list) |allowed| if (std.mem.eql(u8, allowed, used)) return .{ .next = next };
        }
        return .{ .what = if (used.len == 0) lib else try std.fmt.allocPrint(a, "{s}.{s}", .{ lib, used }) };
    }

    /// Only the demo's own files here: `std` and `lyn` have been read with their names.
    fn import(self: Reader, a: Allocator, i: usize) Allocator.Error!Read {
        const given = if (self.tag(i + 1) == .l_paren and self.tag(i + 2) == .string_literal and self.tag(i + 3) == .r_paren) self.text(i + 2) else return .{ .what = "@import" };
        for (self.others) |o| if (std.mem.eql(u8, given[1 .. given.len - 1], o)) return .{ .next = i + 4 };
        return .{ .what = try std.fmt.allocPrint(a, "@import({s})", .{given}) };
    }
};

const T = std.testing;

fn refusedOf(a: Allocator, code: []const u8) ![]const u8 {
    const r = try problem(a, code, &.{ "component.zig", "../components/demo.zig" }) orelse return "";
    return std.fmt.allocPrint(a, "{d}: {s}", .{ r.line, r.what });
}

test "a demo may compute and show, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",
        "const std = @import(\"std\");\nconst lyn = @import(\"lyn\");\n",
        "const c = @import(\"component.zig\").Card;",
        "const Card = @import(\"../components/demo.zig\");",
        "const std = @import(\"std\");\nconst mem = std.mem;\nfn f(a: std.mem.Allocator) !void { var l: std.ArrayList(u8) = .empty; try l.print(a, \"{d}\", .{@as(i64, 1)}); std.debug.assert(mem.eql(u8, \"std.os\", \"lyn.db\")); }",
        "const lyn = @import(\"lyn\"); pub fn Demo() lyn.Node { return lyn.node.el(\"b\", &.{lyn.Attr.str(\"class\", \"x\")}, &.{lyn.lynz.child(@max(1, 2))}); }",
        // Words in texts and comments are only words
        "// @cImport asm std.os\nconst x = \"@embedFile(\\\"x\\\") extern\";\nconst y =\n    \\\\std.os.linux\n;",
        "const s = struct { const Self = @This(); standard: u8, lynx: u8 };",
        "const std = @import(\"std\"); const w = std.Io.Writer.fixed;",
    }) |fine| try T.expectEqualStrings("", try refusedOf(a, fine));

    const std_ = "const std = @import(\"std\"); const lyn = @import(\"lyn\");\n";
    for ([_][2][]const u8{
        // What reads while it compiles, or brings in code from elsewhere
        .{ "const c = @cImport(@cInclude(\"stdio.h\"));", "2: @cImport" },
        .{ "const x = @embedFile(\"component.zig\");", "2: @embedFile" },
        .{ "\n\ncomptime { asm (\".incbin \\\"/etc/passwd\\\"\"); }", "4: asm" },
        .{ "const f = @extern(*const fn () c_int, .{ .name = \"fork\" });", "2: @extern" },
        .{ "extern \"c\" fn system([*:0]const u8) c_int;", "2: extern" },
        .{ "export fn main() void {}", "2: export" },
        .{ "comptime { @export(&f, .{ .name = \"main\" }); }", "2: @export" },
        .{ "const p: *u8 = @ptrFromInt(8);", "2: @ptrFromInt" },
        .{ "var x: u8 linksection(\".text\") = 1;", "2: linksection" },
        .{ "comptime { @setEvalBranchQuota(4_000_000_000); }", "2: @setEvalBranchQuota" },
        .{ "const b = @import(\"build.zig\");", "2: @import(\"build.zig\")" },
        .{ "const b = @import(\"../../../../secret.zig\");", "2: @import(\"../../../../secret.zig\")" },
        .{ "const b = @import(\"root\");", "2: @import(\"root\")" },
        .{ "const b = @import(\"builtin\");", "2: @import(\"builtin\")" },
        .{ "const b = @import(\"component.\\x7aig\");", "2: @import(\"component.\\x7aig\")" },
        .{ "const n = \"std\"; const b = @import(n);", "2: @import" },
        // What isn't on the lists
        .{ "const x = std.os.linux.fork();", "2: std.os.linux" },
        .{ "const x = std.posix;", "2: std.posix" },
        .{ "const x = std.c.system;", "2: std.c.system" },
        .{ "const x = std.debug.print;", "2: std.debug.print" },
        .{ "const x = std.Io.Dir.cwd();", "2: std.Io.Dir" },
        .{ "const x = std.heap.page_allocator;", "2: std.heap.page_allocator" },
        .{ "const x = std.process.run;", "2: std.process.run" },
        .{ "const x = std\n.\nos;", "2: std.os" },
        .{ "const x = std.@\"os\".linux;", "2: std.os.linux" },
        .{ "const x = @\"std\".os.linux;", "2: std.os.linux" },
        .{ "const x = @\"st\\x64\".os;", "2: @\"st\\x64\"" },
        .{ "const x = std.@\"\\x6fs\";", "2: std" },
        .{ "const x = lyn.db;", "2: lyn.db" },
        .{ "const x = lyn.running.io;", "2: lyn.running.io" },
        .{ "const x = lyn.lynz.serve.main;", "2: lyn.lynz.serve" },
        .{ "const x = lyn.http.get(a, io, \"http://127.0.0.1/\", .{});", "2: lyn.http.get" },
        // The libraries by other names
        .{ "const s = std; const o = s.os;", "2: std" },
        .{ "const o = @field(std, \"o\" ++ \"s\");", "2: @field" },
        .{ "const o = @This().std.os;", "2: .std" },
        .{ "const o = f(lyn);", "2: lyn" },
        .{ "const s = @import(\"std\");", "2: @import(\"std\")" },
        .{ "const o = @import(\"std\").os;", "2: @import(\"std\")" },
        .{ "var lyn = @import(\"lyn\");", "2: lyn" },
        .{ "const std = @import(\"lyn\");", "2: std" },
        .{ "const lyn = struct {};", "2: lyn" },
        .{ "const std = @import(\"std\")\n.os;", "2: std" },
        .{ "const o = .{ .std = 1 };", "2: .std" },
        .{ "fn f(std: anytype) void {}", "2: std" },
        .{ "const x = 'ab\n;", "2: 'ab" },
        .{ "const x = 1;\x00 const y = std.os;", "2: a NUL" },
    }) |c| try T.expectEqualStrings(c[1], try refusedOf(a, try std.mem.concat(a, u8, &.{ std_, c[0] })));
}

/// Whether nothing that a type has leads to a part of `std` that isn't for demos. It looks at what is public, and at that
/// of it which is a type.
fn staysInside(comptime C: type, comptime depth: usize) void {
    if (depth == 0) return;
    const decls = switch (@typeInfo(C)) {
        inline .@"struct", .@"union", .@"enum", .@"opaque" => |x| x.decl_names,
        else => return,
    };
    for (decls) |d| {
        // (two that are gone, and give an error when they are named)
        if (C == std.meta and (std.mem.eql(u8, d, "declarationInfo") or std.mem.eql(u8, d, "fields"))) continue;
        if (@TypeOf(@field(C, d)) != type) continue;
        const D = @field(C, d);
        for ([_]type{ std, std.os, std.posix, std.c, std.Io, std.Io.Dir, std.Io.File, std.Io.net, std.fs, std.process, std.Thread, std.heap, std.http, std.zig, std.DynLib, std.Build }) |no| {
            if (D == no) @compileError(@typeName(C) ++ "." ++ d ++ " leads to " ++ @typeName(no));
        }
        staysInside(D, depth - 1);
    }
}

test "what is on the lists is there, and leads to nothing that isn't" {
    @setEvalBranchQuota(1_000_000);
    inline for (.{ .{ of_std, std }, .{ of_lyn, @import("../root.zig") } }) |lib| inline for (lib[0]) |path| {
        const dot = comptime std.mem.indexOfScalar(u8, path, '.');
        const In = if (dot) |d| @field(lib[1], path[0..d]) else lib[1];
        const last = if (dot) |d| path[d + 1 ..] else path;
        try T.expect(@hasDecl(In, last));
        comptime {
            if (@TypeOf(@field(In, last)) == type) staysInside(@field(In, last), 3);
        }
    };
}
