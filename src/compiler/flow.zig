//! What the body of a component does, for codegen.zig: its locals and where they are assigned, its ifs and what each
//! return needs to be reached, and which of it depends on state. The browser computes what depends on state again when
//! the state changes, so it needs the code of every value and the conditions around it; what doesn't is the server's.
const std = @import("std");
const jsx = @import("jsx_parser.zig");
const zx = @import("zexpr.zig");

const Expr = zx.Expr;
const Stmt = zx.Stmt;
const Error = error{OutOfMemory};

/// A name code reads.
pub const Name = struct {
    name: []const u8,
    pos: usize,
    where: Where,
    /// Read for each item of a list
    repeated: bool,
    /// The buffer or allocator of std.fmt.bufPrint(...) and the like, which the browser has no use for
    buffer: bool = false,

    pub const Where = enum { code, markup, handler };
};

pub const Decl = struct {
    name: []const u8,
    kind: Kind,
    id: u32 = 0,
    /// Where its declaration starts, and the code that can read it: [after, scope_end)
    pos: usize,
    after: usize,
    scope_end: usize,
    type_src: []const u8 = "",
    is_var: bool = false,
    /// The statements its declaration is one of, and its place there
    list: []const *Stmt = &.{},
    index: usize = 0,
    /// A capture's: what it is the value of (`if (source) |name|`), and the code it is for
    source: ?*Expr = null,
    body: ?*Stmt = null,
    assigns: std.ArrayList(Assign) = .empty,
    reactive: bool = false,
    /// Its markup has handlers or values that change, which work where the server puts it (once)
    live: bool = false,
    /// Markup was assigned to it
    markup: bool = false,
    /// The browser renders it (see codegen.zig)
    in_browser: bool = false,
    /// Browser code reads it
    read: bool = false,

    /// `capture`: of an if. `item`: of a loop, a switch prong or an else, whose value only the server has.
    pub const Kind = enum { param, state, local, capture, item };

    /// Whether a call of one of its functions may change it: a var, or a pointer to something (`const w = &list.writer;`)
    fn mutable(self: *const Decl) bool {
        if (self.is_var or std.mem.startsWith(u8, self.type_src, "*")) return true;
        const e = if (self.assigns.items.len > 0) self.assigns.items[0].value else null;
        return if (e) |x| switch (x.kind) {
            .unary => |u| std.mem.eql(u8, u.op, "&"),
            .call => true, // (it may have returned a pointer)
            else => false,
        } else true;
    }

    pub fn assignsBefore(self: *const Decl, pos: usize) usize {
        var n: usize = 0;
        for (self.assigns.items) |a| if (a.pos < pos) {
            n += 1;
        };
        return n;
    }
};

pub const Assign = struct {
    pos: usize,
    kind: Kind,
    value: ?*Expr,
    /// Of `op`
    op: []const u8 = "",
    /// What decides whether (and how often) it runs, outermost first
    ctls: []const Ctl,
    /// What the code before it and around it decided: `if (!admin) return ...;`
    known: []const zx.Guard = &.{},

    /// `set`: with `=` (or the declaration). `op`: `+=` and the like. `many`: in `const a, const b = ...`.
    /// `field`: of a field or an item. `call`: by a call, through a pointer. `inner`: inside an expression, or code
    /// that can't be followed.
    pub const Kind = enum { set, op, many, field, call, inner };
};

pub const Ctl = struct {
    start: usize,
    end: usize,
    /// What its condition (a loop: its lists) reads
    names: []const Name,
    loop: bool = false,
    /// The branch (or the loop's body) the code is in
    from: usize = 0,
    to: usize = 0,
    /// Of a loop: what its lists and ranges read, the condition of a `while`, and the conditions its `break`s and
    /// `continue`s are under
    lists: []const Name = &.{},
    while_cond: ?struct { expr: *Expr, some: bool } = null,
    jumps: []const *Expr = &.{},
    /// What decides it: the condition of an `if` (`some`: with a capture) and which branch this is, or a switch's prong
    on: union(enum) { other, cond: struct { expr: *Expr, some: bool, yes: bool }, prong: struct { of: *zx.Switch, index: usize } } = .other,
};

pub const CondInfo = struct {
    id: u32,
    cond: zx.Cond,
    /// Of the body's own code, so it may have run already; else of markup or a handler
    in_body: bool = false,
    /// Its result is kept when it runs, in `__lynz_c<id>`
    noted: bool = false,
    /// A `permission="key"` on markup rather than a condition
    permission: ?[]const u8 = null,
    /// The Zig of one that isn't in the source as it is: `mode == "full"` for the value of a local
    zig: ?[]const u8 = null,
    /// It may fail where the code it is in doesn't run
    risky: bool = false,
    /// One of these holds (a guard of its own for `(admin and ...) or (owner and ...)`)
    any: ?[]const []const zx.Guard = null,
    /// On state, so the browser's: only told apart so that `open and !open` is never (see codegen.zig)
    dynamic: ?[]const u8 = null,
    /// The server can't tell: `cond.expr` is what it can't follow
    lost: bool = false,
};

pub const Ret = struct {
    index: u6 = 0,
    start: usize,
    expr: ?*Expr,
    /// What held for this return to be reached
    known: []const zx.Guard,
    ctls: []const Ctl,
    /// The returned markup, when the code around it couldn't be read
    site: ?usize = null,
    /// Inside a loop, or an expression: the browser can't follow it
    unfollowed: bool = false,
};

/// Where the body has markup of its own ("<p>..." in a return, a value, a call).
pub const Site = struct {
    owner: union(enum) { ret: *Ret, decl: *Decl, none },
    known: []const zx.Guard,
    loop: bool,
};

/// What the component returns, as its ifs decide it.
pub const Tree = union(enum) {
    leaf: *Ret,
    /// The end of the body
    end,
    node: struct { cond: zx.Cond, then: *const Tree, otherwise: *const Tree },
    /// A return the ifs don't lead to
    unfollowed: usize,
};

pub const Body = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    /// All markup of the file, in order
    markup: []const [2]usize,
    states: []const []const u8,
    /// States the body itself gives a value: locals whose first value is what lyn.state(...) has
    computed: []const []const u8 = &.{},
    stmts: []const *Stmt = &.{},
    decls: std.ArrayList(*Decl) = .empty,
    conds: std.ArrayList(CondInfo) = .empty,
    cond_ids: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    rets: std.ArrayList(*Ret) = .empty,
    sites: std.AutoHashMapUnmanaged(usize, Site) = .empty,
    too_many: bool = false,

    // While walking
    ctls: std.ArrayList(Ctl) = .empty,
    known: std.ArrayList(zx.Guard) = .empty,
    /// The value of the statement: what a call in it passes decides what it does to the others
    whole: ?*Expr = null,

    /// Reads the body src[start..end] (inside its braces).
    pub fn read(self: *Body, start: usize, end: usize) Error!void {
        var p = zx.Parser.init(self.arena, self.src, start, end);
        p.lenient = true;
        p.markup = self.markup;
        self.stmts = p.parseStmtsUntil(null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => unreachable, // (lenient)
        };
        try self.walk(self.stmts, end);
        var again = true;
        while (again) {
            again = false;
            for (self.decls.items) |d| if (!d.markup and self.givenMarkup(d)) {
                d.markup = true;
                again = true;
            };
        }
        try self.settle();
    }

    pub fn param(self: *Body, name: []const u8, type_src: []const u8) Error!void {
        _ = try self.declare(.{ .name = name, .kind = .param, .pos = 0, .after = 0, .scope_end = self.src.len, .type_src = type_src });
    }

    fn declare(self: *Body, d: Decl) Error!*Decl {
        const p = try self.arena.create(Decl);
        p.* = d;
        p.id = @intCast(self.decls.items.len);
        try self.decls.append(self.arena, p);
        return p;
    }

    /// The local, parameter or state `name` is at `pos`.
    pub fn resolve(self: *const Body, name: []const u8, pos: usize) ?*Decl {
        var i = self.decls.items.len;
        while (i > 0) {
            i -= 1;
            const d = self.decls.items[i];
            if (pos >= d.after and pos < d.scope_end and std.mem.eql(u8, d.name, name)) return d;
        }
        return null;
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Conditions

    pub fn condId(self: *Body, c: zx.Cond, in_body: bool) Error!u32 {
        const entry = try self.cond_ids.getOrPut(self.arena, c.key());
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.conds.items.len);
            try self.conds.append(self.arena, .{ .id = entry.value_ptr.*, .cond = c, .in_body = in_body });
        }
        return entry.value_ptr.*;
    }

    /// The guard of markup with `permission="key"`.
    pub fn permissionId(self: *Body, permission: []const u8) Error!u32 {
        for (self.conds.items) |c| if (c.permission) |p| if (std.mem.eql(u8, p, permission)) return c.id;
        const id: u32 = @intCast(self.conds.items.len);
        try self.conds.append(self.arena, .{ .id = id, .cond = undefined, .permission = permission });
        return id;
    }

    /// A condition that isn't one of the source.
    pub fn newCond(self: *Body, info: CondInfo) Error!u32 {
        const id: u32 = @intCast(self.conds.items.len);
        try self.conds.append(self.arena, info);
        self.conds.items[id].id = id;
        return id;
    }

    /// `value orelse return x` and `value catch return x`, as a whole statement's value: the condition, and the return.
    pub fn leavesOn(e: *const Expr) ?struct { cond: zx.Cond, ret: *Expr } {
        switch (e.kind) {
            .binary => |b| if (std.mem.eql(u8, b.op, "orelse") and b.rhs.kind == .return_expr) return .{ .cond = .{ .kind = .is_null, .expr = b.lhs }, .ret = b.rhs },
            .catch_expr => |c| if (c.rhs.kind == .return_expr) return .{ .cond = .{ .kind = .is_error, .expr = c.lhs }, .ret = c.rhs },
            else => {},
        }
        return null;
    }

    // -----------------------------------------------------------------------------------------------------------------
    // The walk

    fn snapshot(self: *Body) Error![]const Ctl {
        return self.arena.dupe(Ctl, self.ctls.items);
    }

    fn inLoop(self: *const Body) bool {
        for (self.ctls.items) |c| if (c.loop) return true;
        return false;
    }

    fn know(self: *Body, id: u32, yes: bool) Error!void {
        try self.known.append(self.arena, .{ .id = id, .yes = yes });
    }

    fn walk(self: *Body, list: []const *Stmt, scope_end: usize) Error!void {
        for (list, 0..) |s, i| try self.walkStmt(s, list, i, scope_end);
    }

    fn walkBranch(self: *Body, s: *Stmt, ctl: Ctl) Error!void {
        try self.ctls.append(self.arena, ctl);
        self.ctls.items[self.ctls.items.len - 1].from = s.start;
        self.ctls.items[self.ctls.items.len - 1].to = s.end;
        const mark = self.known.items.len;
        const one = try self.arena.dupe(*Stmt, &.{s});
        try self.walk(one, s.end);
        self.known.shrinkRetainingCapacity(mark);
        _ = self.ctls.pop();
    }

    fn walkStmt(self: *Body, s: *Stmt, list: []const *Stmt, index: usize, scope_end: usize) Error!void {
        switch (s.kind) {
            .var_decl => |v| {
                const is_state = if (v.init) |e| isHook(e) and self.isState(v.name) else false;
                if (v.init) |e| if (!is_state and isHook(e) and self.isComputed(v.name)) {
                    const first = e.kind.call.args[0];
                    // (lyn.state(.{}) is an empty list, see lynz.zig)
                    if (first.kind == .anon_list and first.kind.anon_list.len == 0) first.kind = .{ .string_lit = "\"\"" };
                    s.kind.var_decl.init = first;
                    return self.walkStmt(s, list, index, scope_end);
                };
                const d = try self.declare(.{
                    .name = v.name,
                    .kind = if (is_state) .state else .local,
                    .pos = s.start,
                    .after = s.end,
                    .scope_end = scope_end,
                    .type_src = v.type_src,
                    .is_var = !v.is_const,
                    .list = list,
                    .index = index,
                    .reactive = is_state,
                });
                if (v.init) |e| try self.value(e, .{ .decl = d }, s.start);
                try self.assign(d, s.start, .set, v.init);
            },
            .destructure => |t| {
                var first: ?*Decl = null;
                for (t.targets) |target| {
                    var d: ?*Decl = null;
                    if (target.name) |n| {
                        d = try self.declare(.{ .name = n, .kind = .local, .pos = s.start, .after = s.end, .scope_end = scope_end, .list = list, .index = index });
                    } else if (target.expr) |e| if (rootName(e)) |n| {
                        d = self.resolve(n, e.start);
                    };
                    if (d) |x| {
                        try self.assign(x, s.start, if (target.name != null or target.expr.?.kind == .ident) .many else .field, t.value);
                        if (first == null) first = x;
                    }
                }
                try self.value(t.value, if (first) |d| .{ .decl = d } else .none, s.start);
            },
            .assign => |a| {
                const d = if (rootName(a.target)) |n| self.resolve(n, a.target.start) else null;
                try self.value(a.value, if (d) |x| .{ .decl = x } else .none, s.start);
                if (a.target.kind != .ident) try self.scan(a.target, .none, s.start);
                if (d) |x| {
                    try self.assign(x, s.start, if (a.target.kind != .ident) .field else if (std.mem.eql(u8, a.op, "=")) .set else .op, a.value);
                    x.assigns.items[x.assigns.items.len - 1].op = a.op;
                }
            },
            .discard => |e| {
                if (e.kind == .unary and std.mem.eql(u8, e.kind.unary.op, "&") and e.kind.unary.operand.kind == .ident) return; // _ = &x;
                try self.value(e, .none, s.start);
                try self.receivers(e, s.start);
            },
            .expr => |e| {
                try self.value(e, .none, s.start);
                try self.receivers(e, s.start);
            },
            .block => |b| {
                if (b.label != null and hasBreak(s)) {
                    // What follows a `break :label` in it may not run
                    try self.walkBranchList(b.stmts, s, .{ .start = s.start, .end = s.end, .names = try self.jumpNames(b.stmts), .loop = true, .from = s.start, .to = s.end, .jumps = try self.jumpConds(b.stmts) });
                } else try self.walk(b.stmts, s.end);
            },
            .if_stmt => |f| {
                try self.scan(f.cond, .none, s.start);
                const id = try self.condId(.{ .kind = if (f.capture != null) .some else .bool_, .expr = f.cond }, true);
                const ctl: Ctl = .{ .start = s.start, .end = s.end, .names = try self.namesOf(f.cond), .on = .{ .cond = .{ .expr = f.cond, .some = f.capture != null, .yes = true } } };
                if (f.capture) |name| if (!std.mem.eql(u8, name, "_")) {
                    const d = try self.declare(.{ .name = name, .kind = .capture, .pos = s.start, .after = f.then.start, .scope_end = f.then.end, .source = f.cond, .body = f.then });
                    try self.assign(d, s.start, .set, f.cond);
                };
                const mark = self.known.items.len;
                try self.know(id, true);
                try self.walkBranch(f.then, ctl);
                self.known.shrinkRetainingCapacity(mark);
                if (f.otherwise) |o| {
                    if (f.else_capture) |name| if (!std.mem.eql(u8, name, "_")) {
                        const d = try self.declare(.{ .name = name, .kind = .item, .pos = s.start, .after = o.start, .scope_end = o.end, .body = o });
                        try self.assign(d, s.start, .inner, f.cond);
                    };
                    try self.know(id, false);
                    var other = ctl;
                    other.on.cond.yes = false;
                    try self.walkBranch(o, other);
                    self.known.shrinkRetainingCapacity(mark);
                }
                if (leaves(f.then)) try self.know(id, false) else if (f.otherwise) |o| if (leaves(o)) try self.know(id, true);
            },
            .switch_stmt => |sw| {
                try self.scan(sw.subject, .none, s.start);
                const names = try self.namesOf(sw.subject);
                const mark = self.known.items.len;
                for (sw.prongs, 0..) |p, index_of| {
                    const before = self.known.items.len;
                    var id: ?u32 = null;
                    if (p.patterns.len > 0) {
                        id = try self.condId(.{ .kind = .prong, .expr = sw.subject, .patterns = p.patterns }, true);
                        try self.know(id.?, true);
                    }
                    if (p.capture) |name| if (!std.mem.eql(u8, name, "_")) {
                        const d = try self.declare(.{ .name = name, .kind = .item, .pos = s.start, .after = p.stmt.?.start, .scope_end = p.stmt.?.end, .body = p.stmt.? });
                        try self.assign(d, s.start, .inner, sw.subject);
                    };
                    try self.walkBranch(p.stmt.?, .{ .start = s.start, .end = s.end, .names = names, .on = .{ .prong = .{ .of = sw, .index = index_of } } });
                    self.known.shrinkRetainingCapacity(before);
                    if (id) |x| try self.know(x, false);
                }
                // After it: the prongs that return weren't taken
                self.known.shrinkRetainingCapacity(mark);
                for (sw.prongs) |p| if (p.patterns.len > 0 and leaves(p.stmt.?)) {
                    try self.know(try self.condId(.{ .kind = .prong, .expr = sw.subject, .patterns = p.patterns }, true), false);
                };
            },
            .while_stmt => |w| {
                try self.scan(w.cond, .none, s.start);
                var names: std.ArrayList(Name) = .empty;
                try names.appendSlice(self.arena, try self.namesOf(w.cond));
                if (w.capture) |name| if (!std.mem.eql(u8, name, "_")) {
                    const d = try self.declare(.{ .name = name, .kind = .item, .pos = s.start, .after = w.body.start, .scope_end = w.body.end, .body = w.body });
                    try self.assign(d, s.start, .inner, w.cond);
                };
                try names.appendSlice(self.arena, try self.jumpNames(&.{w.body}));
                const ctl: Ctl = .{ .start = s.start, .end = s.end, .names = names.items, .loop = true, .while_cond = .{ .expr = w.cond, .some = w.capture != null }, .jumps = try self.jumpConds(&.{w.body}) };
                if (w.cont) |c| {
                    // (it runs after the body, which it is written before)
                    try self.ctls.append(self.arena, ctl);
                    defer _ = self.ctls.pop();
                    try self.walkBranch(c, .{ .start = c.start, .end = c.end, .names = names.items });
                }
                try self.walkBranch(w.body, ctl);
            },
            .for_stmt => |f| {
                var names: std.ArrayList(Name) = .empty;
                for (f.inputs) |in| for ([_]?*Expr{ in.expr, in.range_from, in.range_to }) |e| if (e) |x| {
                    try self.scan(x, .none, s.start);
                    try names.appendSlice(self.arena, try self.namesOf(x));
                };
                for (f.captures, f.inputs) |name, in| if (!std.mem.eql(u8, name, "_")) {
                    const d = try self.declare(.{ .name = name, .kind = .item, .pos = s.start, .after = f.body.start, .scope_end = f.body.end, .body = f.body });
                    try self.assign(d, s.start, .inner, in.expr orelse in.range_from);
                };
                const lists = try self.arena.dupe(Name, names.items);
                try names.appendSlice(self.arena, try self.jumpNames(&.{f.body}));
                try self.walkBranch(f.body, .{ .start = s.start, .end = s.end, .names = names.items, .loop = true, .lists = lists, .jumps = try self.jumpConds(&.{f.body}) });
            },
            .return_stmt => |e| try self.ret(s.start, e, false),
            .break_value => |b| try self.value(b.value, .none, s.start),
            .break_stmt, .continue_stmt => {},
            .opaque_code => try self.scanText(s.start, s.end, .none, s.start, true),
        }
    }

    /// What decides the `break`s and `continue`s in a loop (or a labeled block): the rest of it depends on that.
    fn jumpNames(self: *Body, list: []const *Stmt) Error![]const Name {
        var out: std.ArrayList(Name) = .empty;
        for (list) |s| {
            if (!hasJump(s)) continue;
            switch (s.kind) {
                .block => |b| try out.appendSlice(self.arena, try self.jumpNames(b.stmts)),
                .if_stmt => |f| {
                    try out.appendSlice(self.arena, try self.namesOf(f.cond));
                    try out.appendSlice(self.arena, try self.jumpNames(&.{f.then}));
                    if (f.otherwise) |o| try out.appendSlice(self.arena, try self.jumpNames(&.{o}));
                },
                .switch_stmt => |sw| {
                    try out.appendSlice(self.arena, try self.namesOf(sw.subject));
                    for (sw.prongs) |p| try out.appendSlice(self.arena, try self.jumpNames(&.{p.stmt.?}));
                },
                .break_stmt, .continue_stmt, .break_value => {},
                else => try out.appendSlice(self.arena, try self.namesOfStmt(s)),
            }
        }
        return out.items;
    }

    /// The conditions those are under.
    fn jumpConds(self: *Body, list: []const *Stmt) Error![]const *Expr {
        var out: std.ArrayList(*Expr) = .empty;
        for (list) |s| {
            if (!hasJump(s)) continue;
            switch (s.kind) {
                .block => |b| try out.appendSlice(self.arena, try self.jumpConds(b.stmts)),
                .if_stmt => |f| {
                    try out.append(self.arena, f.cond);
                    try out.appendSlice(self.arena, try self.jumpConds(&.{f.then}));
                    if (f.otherwise) |o| try out.appendSlice(self.arena, try self.jumpConds(&.{o}));
                },
                .switch_stmt => |sw| {
                    try out.append(self.arena, sw.subject);
                    for (sw.prongs) |p| try out.appendSlice(self.arena, try self.jumpConds(&.{p.stmt.?}));
                },
                .while_stmt => |w| try out.appendSlice(self.arena, try self.jumpConds(&.{w.body})),
                .for_stmt => |f| try out.appendSlice(self.arena, try self.jumpConds(&.{f.body})),
                else => {},
            }
        }
        return out.items;
    }

    fn walkBranchList(self: *Body, list: []const *Stmt, s: *const Stmt, ctl: Ctl) Error!void {
        try self.ctls.append(self.arena, ctl);
        const mark = self.known.items.len;
        try self.walk(list, s.end);
        self.known.shrinkRetainingCapacity(mark);
        _ = self.ctls.pop();
    }

    fn isState(self: *const Body, name: []const u8) bool {
        for (self.states) |s| if (std.mem.eql(u8, s, name)) return true;
        return false;
    }

    fn isComputed(self: *const Body, name: []const u8) bool {
        for (self.computed) |s| if (std.mem.eql(u8, s, name)) return true;
        return false;
    }

    fn assign(self: *Body, d: *Decl, pos: usize, kind: Assign.Kind, e: ?*Expr) Error!void {
        try d.assigns.append(self.arena, .{ .pos = pos, .kind = kind, .value = e, .ctls = try self.snapshot(), .known = try self.arena.dupe(zx.Guard, self.known.items) });
        if (kind == .set and !d.markup) if (e) |x| {
            d.markup = self.markupDepth(x, 0);
        };
    }

    const Owner = @FieldType(Site, "owner");

    /// The value of a statement, which may leave the component: `const x = find(id) orelse return (<p>...</p>);`
    fn value(self: *Body, e: *Expr, owner: Owner, pos: usize) Error!void {
        self.whole = e;
        defer self.whole = null;
        if (owner == .decl) try self.receivers(e, pos);
        const l = leavesOn(e) orelse return self.scan(e, owner, pos);
        try self.scan(l.cond.expr, owner, pos);
        const id = try self.condId(l.cond, true);
        try self.ctls.append(self.arena, .{ .start = pos, .end = e.end, .names = try self.namesOf(l.cond.expr) });
        try self.know(id, true);
        try self.ret(l.ret.start, l.ret.kind.return_expr, false);
        _ = self.known.pop();
        _ = self.ctls.pop();
        try self.know(id, false);
    }

    /// `return if (c) a else b;` and `return switch (x) {...};` are a return for each branch, at its value.
    fn ret(self: *Body, start: usize, e: ?*Expr, unfollowed: bool) Error!void {
        if (!unfollowed and !self.inLoop()) if (e) |x| {
            const inner = branchesOf(x);
            switch (inner.kind) {
                .if_expr => |f| if (splitIf(inner)) {
                    try self.scan(f.cond, .none, start);
                    const id = try self.condId(.{ .kind = .bool_, .expr = f.cond }, true);
                    const ctl: Ctl = .{ .start = inner.start, .end = inner.end, .names = try self.namesOf(f.cond) };
                    try self.retBranch(f.then, ctl, &.{.{ .id = id, .yes = true }});
                    try self.retBranch(f.otherwise.?, ctl, &.{.{ .id = id, .yes = false }});
                    return;
                },
                .switch_expr => |sw| if (splitSwitch(inner)) {
                    try self.scan(sw.subject, .none, start);
                    const ctl: Ctl = .{ .start = inner.start, .end = inner.end, .names = try self.namesOf(sw.subject) };
                    var others: std.ArrayList(zx.Guard) = .empty;
                    for (sw.prongs) |p| {
                        const mark = others.items.len;
                        var id: ?u32 = null;
                        if (p.patterns.len > 0) {
                            id = try self.condId(.{ .kind = .prong, .expr = sw.subject, .patterns = p.patterns }, true);
                            try others.append(self.arena, .{ .id = id.?, .yes = true });
                        }
                        try self.retBranch(p.expr.?, ctl, others.items);
                        if (id != null) others.items[mark].yes = false;
                    }
                    return;
                },
                else => {},
            }
        };
        return self.retLeaf(start, e, unfollowed);
    }

    fn retBranch(self: *Body, e: *Expr, ctl: Ctl, guards: []const zx.Guard) Error!void {
        try self.ctls.append(self.arena, ctl);
        const mark = self.known.items.len;
        try self.known.appendSlice(self.arena, guards);
        try self.ret(e.start, e, false);
        self.known.shrinkRetainingCapacity(mark);
        _ = self.ctls.pop();
    }

    fn retLeaf(self: *Body, start: usize, e: ?*Expr, unfollowed: bool) Error!void {
        const r = try self.arena.create(Ret);
        r.* = .{ .start = start, .expr = e, .known = try self.arena.dupe(zx.Guard, self.known.items), .ctls = try self.snapshot(), .unfollowed = unfollowed or self.inLoop() };
        if (self.rets.items.len > std.math.maxInt(u6)) {
            self.too_many = true;
            return;
        }
        r.index = @intCast(self.rets.items.len);
        try self.rets.append(self.arena, r);
        if (e) |x| try self.scan(x, .{ .ret = r }, start);
    }

    /// The markup in an expression, the returns in it, and what it changes through a pointer.
    fn scan(self: *Body, e: *const Expr, owner: Owner, pos: usize) Error!void {
        switch (e.kind) {
            .jsx => {
                try self.sites.put(self.arena, e.start, .{ .owner = owner, .known = try self.arena.dupe(zx.Guard, self.known.items), .loop = self.inLoop() });
                return;
            },
            .return_expr => |v| return self.ret(e.start, v, true),
            .unary => |u| if (std.mem.eql(u8, u.op, "&")) if (rootName(u.operand)) |n| if (self.resolve(n, e.start)) |d| {
                try self.assign(d, pos, .call, self.whole orelse @constCast(e));
            },
            .opaque_code => return self.scanText(e.start, e.end, owner, pos, false),
            else => {},
        }
        var it: Children = .{};
        try it.of(self.arena, e);
        for (it.exprs.items) |x| try self.scan(x, owner, pos);
        for (it.stmts.items) |s| try self.scanInner(s, owner, pos);
    }

    /// A statement inside an expression (a labeled block's).
    fn scanInner(self: *Body, s: *const Stmt, owner: Owner, pos: usize) Error!void {
        if (s.kind == .opaque_code) return self.scanText(s.start, s.end, owner, pos, false);
        const target: ?*Expr = if (s.kind == .assign) s.kind.assign.target else null;
        if (target) |t| if (rootName(t)) |n| if (self.resolve(n, t.start)) |d| try self.assign(d, pos, .inner, s.kind.assign.value);
        if (s.kind == .return_stmt) return self.ret(s.start, s.kind.return_stmt, true);
        var it: Children = .{};
        try it.ofStmt(self.arena, s);
        for (it.exprs.items) |x| try self.scan(x, owner, pos);
        for (it.stmts.items) |x| try self.scanInner(x, owner, pos);
    }

    /// Code that couldn't be read: the same as scan(), from its tokens.
    fn scanText(self: *Body, start: usize, end: usize, owner: Owner, pos: usize, is_stmt: bool) Error!void {
        var lex = zx.Lexer{ .src = self.src, .pos = start, .limit = end };
        // A function of its own inside it (struct { fn f() ... }) returns from itself
        const has_fn = self.hasWord(start, end, "fn");
        const names = try self.namesOfText(start, end, .code);
        const ctl: Ctl = .{ .start = start, .end = end, .names = names, .loop = true };
        // if (x) |*v| v.* = 1;
        const by_pointer = std.mem.indexOf(u8, self.src[start..end], "|*") != null;
        var prev: []const u8 = "";
        var last: ?[]const u8 = null; // the name a chain `a.b[...]` started with
        var ret_at: ?usize = null;
        while (true) {
            const next = blk: {
                var l = lex;
                break :blk l.next();
            };
            if (next.tag == .eof) break;
            const site_end = self.markupAt(next.start);
            if (site_end) |stop| {
                if (!has_fn) {
                    try self.ctls.append(self.arena, ctl);
                    defer _ = self.ctls.pop();
                    var own = owner;
                    if (ret_at) |at| {
                        try self.ret(at, null, true);
                        if (!self.too_many) {
                            const r = self.rets.items[self.rets.items.len - 1];
                            r.site = next.start;
                            own = .{ .ret = r };
                        }
                    }
                    try self.sites.put(self.arena, next.start, .{ .owner = own, .known = try self.arena.dupe(zx.Guard, self.known.items), .loop = ret_at == null and is_stmt });
                }
                ret_at = null;
                lex.pos = stop;
                prev = "";
                continue;
            }
            const t = lex.next();
            const txt = self.src[t.start..t.end];
            if (t.tag == .keyword and std.mem.eql(u8, txt, "return")) {
                ret_at = t.start;
            } else if (!std.mem.eql(u8, txt, "(")) {
                if (ret_at) |at| if (!has_fn) {
                    try self.ctls.append(self.arena, ctl);
                    defer _ = self.ctls.pop();
                    try self.ret(at, null, true);
                };
                ret_at = null;
            }
            if (t.tag == .ident and !std.mem.eql(u8, prev, ".")) {
                last = txt;
                if (by_pointer or std.mem.eql(u8, prev, "&")) if (self.resolve(txt, t.start)) |d| {
                    if (d.kind != .param) try self.assignText(d, pos, names);
                };
            } else if (t.tag == .punct and txt.len > 0 and txt[txt.len - 1] == '=' and !std.mem.eql(u8, txt, "==") and !std.mem.eql(u8, txt, "!=") and !std.mem.eql(u8, txt, "<=") and !std.mem.eql(u8, txt, ">=")) {
                if (last) |n| if (self.resolve(n, t.start)) |d| try self.assignText(d, pos, names);
                last = null;
            } else if (is_stmt and t.tag == .punct and std.mem.eql(u8, txt, "(") and last != null) {
                if (self.resolve(last.?, t.start)) |d| if (d.kind != .param) try self.assignText(d, pos, names);
                last = null;
            } else if (t.tag == .punct and !std.mem.eql(u8, txt, ".") and !std.mem.eql(u8, txt, ".*") and !std.mem.eql(u8, txt, ".?") and !std.mem.eql(u8, txt, "]")) {
                last = null;
            }
            prev = txt;
        }
    }

    fn assignText(self: *Body, d: *Decl, pos: usize, names: []const Name) Error!void {
        try self.ctls.append(self.arena, .{ .start = pos, .end = pos, .names = names });
        defer _ = self.ctls.pop();
        try self.assign(d, pos, .inner, null);
    }

    fn markupAt(self: *const Body, pos: usize) ?usize {
        for (self.markup) |m| if (m[0] == pos) return m[1];
        return null;
    }

    fn hasWord(self: *const Body, start: usize, end: usize, word: []const u8) bool {
        var lex = zx.Lexer{ .src = self.src, .pos = start, .limit = end };
        while (true) {
            var l = lex;
            const n = l.next();
            if (n.tag == .eof) return false;
            if (self.markupAt(n.start)) |stop| {
                lex.pos = stop;
                continue;
            }
            const t = lex.next();
            if (std.mem.eql(u8, self.src[t.start..t.end], word)) return true;
        }
    }

    /// `list.append(...)` as a statement may change `list`.
    fn receivers(self: *Body, e: *const Expr, pos: usize) Error!void {
        if (e.kind == .call) if (e.kind.call.callee.kind == .member) if (rootName(e.kind.call.callee)) |n| if (self.resolve(n, e.start)) |d| {
            if (d.kind == .capture or d.kind == .item or (d.kind == .local and d.mutable())) try self.assign(d, pos, .call, self.whole orelse @constCast(e));
        };
        switch (e.kind) {
            .call => |c| try self.receivers(c.callee, pos),
            .unary => |u| try self.receivers(u.operand, pos),
            .paren, .deref, .unwrap => |x| try self.receivers(x, pos),
            .member => |m| try self.receivers(m.obj, pos),
            .catch_expr => |c| try self.receivers(c.lhs, pos),
            .binary => |b| try self.receivers(b.lhs, pos),
            else => {},
        }
    }

    // -----------------------------------------------------------------------------------------------------------------
    // What depends on state

    /// A name whose value the browser has to keep up to date.
    pub fn changes(self: *const Body, n: Name) bool {
        const d = self.resolve(n.name, n.pos) orelse return false;
        return d.reactive or (d.live and d.in_browser);
    }

    pub fn anyChanges(self: *const Body, names: []const Name, where: enum { code, code_and_markup }) bool {
        for (names) |n| {
            if (n.where == .handler or (where == .code and n.where != .code)) continue;
            if (self.changes(n)) return true;
        }
        return false;
    }

    /// Whether the value assigned depends on state.
    pub fn assignChanges(self: *Body, a: Assign) Error!bool {
        return if (a.value) |e| self.anyChanges(try self.namesOf(e), .code) else false;
    }

    fn settle(self: *Body) Error!void {
        var again = true;
        while (again) {
            again = false;
            for (self.decls.items) |d| {
                if (d.reactive or d.kind == .param) continue;
                for (d.assigns.items) |a| {
                    var dep = try self.assignChanges(a);
                    // (what decides whether the local exists at all isn't its value's business)
                    if (!dep) for (a.ctls) |c| if (c.start >= d.pos and self.anyChanges(c.names, .code)) {
                        dep = true;
                    };
                    if (!dep) continue;
                    d.reactive = true;
                    again = true;
                    // const w = &list.writer; w.print(...) changes list too
                    if (a.kind == .call or a.kind == .inner or a.kind == .field) if (d.assigns.items[0].value) |e| try self.changesThrough(e, a, d.kind == .capture or d.kind == .item);
                    break;
                }
            }
        }
        for (self.decls.items) |d| for (d.assigns.items) |a| if (a.value) |e| {
            if (a.kind == .call) continue;
            for (try self.namesOf(e)) |n| {
                if (n.where == .handler or (n.where == .markup and self.changes(n))) d.live = true;
            }
            if (hasHandler(self, e)) d.live = true;
        };
        // Markup of a local in another local: its handlers are in both
        again = true;
        while (again) {
            again = false;
            for (self.decls.items) |d| {
                if (d.live or d.reactive) continue;
                for (d.assigns.items) |a| if (a.value) |e| for (try self.namesOf(e)) |n| {
                    const other = self.resolve(n.name, n.pos) orelse continue;
                    if (!d.live and other.live and other != d and n.where != .handler) {
                        d.live = true;
                        again = true;
                    }
                };
            }
        }
    }

    fn changesThrough(self: *Body, e: *const Expr, a: Assign, captured: bool) Error!void {
        const from: ?*const Expr = if (captured) (if (e.kind == .unary) e.kind.unary.operand else e) else switch (e.kind) {
            .unary => |u| if (std.mem.eql(u8, u.op, "&")) u.operand else if (std.mem.eql(u8, u.op, "try")) return self.changesThrough(u.operand, a, false) else null,
            .call => |c| c.callee,
            else => null,
        };
        const d = self.resolve(rootName(from orelse return) orelse return, e.start) orelse return;
        if (d.reactive or d.kind != .local) return;
        try d.assigns.append(self.arena, .{ .pos = a.pos, .kind = .inner, .value = a.value, .ctls = a.ctls });
    }

    fn hasHandler(self: *Body, e: *const Expr) bool {
        return zx.hasHandlerAttr(self.src, e.start, e.end);
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Names

    pub fn namesOf(self: *Body, e: *const Expr) Error![]const Name {
        var c: Collector = .{ .body = self };
        try c.expr(e);
        return c.out.items;
    }

    pub fn namesOfStmt(self: *Body, s: *const Stmt) Error![]const Name {
        var c: Collector = .{ .body = self };
        try c.stmt(s);
        return c.out.items;
    }

    /// The names src[start..end] reads: an expression of markup, or (if it can't be read) any code.
    pub fn namesOfText(self: *Body, start: usize, end: usize, where: Name.Where) Error![]const Name {
        var c: Collector = .{ .body = self, .where = where };
        if (where == .markup) try c.source(start, end) else try c.tokens(start, end);
        return c.out.items;
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Returns

    const Rest = struct { list: []const *Stmt, next: ?*const Rest };

    /// What the component returns, as a tree of its conditions.
    pub fn tree(self: *Body) Error!*const Tree {
        var size: usize = 0;
        return self.build(self.stmts, null, &size);
    }

    fn new(self: *Body, t: Tree) Error!*const Tree {
        const p = try self.arena.create(Tree);
        p.* = t;
        return p;
    }

    /// The tree of `return e;` (see ret()).
    fn returned(self: *Body, start: usize, e: ?*Expr) Error!*const Tree {
        if (e) |x| {
            const inner = branchesOf(x);
            switch (inner.kind) {
                .if_expr => |f| if (splitIf(inner)) return self.new(.{ .node = .{
                    .cond = .{ .kind = .bool_, .expr = f.cond },
                    .then = try self.returned(f.then.start, f.then),
                    .otherwise = try self.returned(f.otherwise.?.start, f.otherwise),
                } }),
                .switch_expr => |sw| if (splitSwitch(inner)) {
                    var t: *const Tree = undefined;
                    var i = sw.prongs.len;
                    while (i > 0) {
                        i -= 1;
                        const p = sw.prongs[i];
                        const then = try self.returned(p.expr.?.start, p.expr);
                        t = if (i == sw.prongs.len - 1) then else try self.new(.{ .node = .{ .cond = .{ .kind = .prong, .expr = sw.subject, .patterns = p.patterns }, .then = then, .otherwise = t } });
                    }
                    return t;
                },
                else => {},
            }
        }
        return self.new(if (self.retAt(start)) |r| .{ .leaf = r } else .{ .unfollowed = start });
    }

    fn retAt(self: *const Body, start: usize) ?*Ret {
        for (self.rets.items) |r| if (r.start == start) return r;
        return null;
    }

    fn build(self: *Body, list: []const *Stmt, rest: ?*const Rest, size: *usize) Error!*const Tree {
        size.* += 1;
        for (list, 0..) |s, i| {
            if (!self.returnsIn(s)) continue;
            if (size.* > 500) return self.new(.{ .unfollowed = s.start });
            const after: Rest = .{ .list = list[i + 1 ..], .next = rest };
            switch (s.kind) {
                .return_stmt => |e| return self.returned(s.start, e),
                .block => |b| if (b.label == null or !hasBreak(s)) return self.build(b.stmts, &after, size),
                .if_stmt => |f| {
                    const then = try self.build(&.{f.then}, &after, size);
                    const otherwise = if (f.otherwise) |o| try self.build(&.{o}, &after, size) else try self.build(after.list, after.next, size);
                    return self.new(.{ .node = .{ .cond = .{ .kind = if (f.capture != null) .some else .bool_, .expr = f.cond }, .then = then, .otherwise = otherwise } });
                },
                .switch_stmt => |sw| {
                    var t: *const Tree = try self.build(after.list, after.next, size);
                    var i_p = sw.prongs.len;
                    while (i_p > 0) {
                        i_p -= 1;
                        const p = sw.prongs[i_p];
                        const then = try self.build(&.{p.stmt.?}, &after, size);
                        t = if (p.patterns.len == 0) then else try self.new(.{ .node = .{ .cond = .{ .kind = .prong, .expr = sw.subject, .patterns = p.patterns }, .then = then, .otherwise = t } });
                    }
                    return t;
                },
                .var_decl, .assign, .discard, .expr => {
                    const e: ?*Expr = switch (s.kind) {
                        .var_decl => |v| v.init,
                        .assign => |a| a.value,
                        .discard, .expr => |x| x,
                        else => unreachable,
                    };
                    if (leavesOn(e.?)) |l| {
                        return self.new(.{ .node = .{ .cond = l.cond, .then = try self.returned(l.ret.start, l.ret.kind.return_expr), .otherwise = try self.build(after.list, after.next, size) } });
                    }
                },
                else => {},
            }
            return self.new(.{ .unfollowed = s.start });
        }
        if (rest) |r| return self.build(r.list, r.next, size);
        return self.new(.end);
    }

    fn returnsIn(self: *const Body, s: *const Stmt) bool {
        for (self.rets.items) |r| if (r.start >= s.start and r.start < s.end) return true;
        return false;
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Markup

    /// Whether a value is markup rather than text.
    pub fn isMarkup(self: *const Body, e: *const Expr) bool {
        return self.markupDepth(e, 0);
    }

    fn markupDepth(self: *const Body, e: *const Expr, depth: usize) bool {
        if (depth > 50) return false;
        switch (e.kind) {
            .jsx => return true,
            .paren, .unwrap, .deref => |x| return self.markupDepth(x, depth + 1),
            .if_expr => |f| return self.markupDepth(f.then, depth + 1) or (if (f.otherwise) |o| self.markupDepth(o, depth + 1) else false),
            .switch_expr => |sw| {
                for (sw.prongs) |p| if (self.markupDepth(p.expr.?, depth + 1)) return true;
                return false;
            },
            .binary => |b| return std.mem.eql(u8, b.op, "orelse") and (self.markupDepth(b.lhs, depth + 1) or self.markupDepth(b.rhs, depth + 1)),
            .catch_expr => |c| return self.markupDepth(c.lhs, depth + 1) or self.markupDepth(c.rhs, depth + 1),
            .block_expr => |b| {
                for (b.stmts) |s| if (self.breaksWithMarkup(s, depth + 1)) return true;
                return false;
            },
            .call => |c| {
                if (c.callee.kind == .member and c.callee.kind.member.obj.kind == .member and std.mem.eql(u8, c.callee.kind.member.obj.kind.member.name, "node")) return std.mem.eql(u8, rootName(c.callee) orelse "", "lyn");
                for (c.args) |a| if (a.kind == .lambda) if (a.kind.lambda.body_expr) |b| if (self.markupDepth(b, depth + 1)) return true;
                return false;
            },
            .ident => |n| return self.isMarkupDecl(self.resolve(n, e.start) orelse return false),
            else => return false,
        }
    }

    fn breaksWithMarkup(self: *const Body, s: *const Stmt, depth: usize) bool {
        return switch (s.kind) {
            .break_value => |b| self.markupDepth(b.value, depth),
            .block => |b| for (b.stmts) |x| {
                if (self.breaksWithMarkup(x, depth)) break true;
            } else false,
            .if_stmt => |f| self.breaksWithMarkup(f.then, depth) or (if (f.otherwise) |o| self.breaksWithMarkup(o, depth) else false),
            .switch_stmt => |sw| for (sw.prongs) |p| {
                if (self.breaksWithMarkup(p.stmt.?, depth)) break true;
            } else false,
            .for_stmt => |f| self.breaksWithMarkup(f.body, depth),
            .while_stmt => |w| self.breaksWithMarkup(w.body, depth),
            else => false,
        };
    }

    pub fn isMarkupDecl(_: *const Body, d: *const Decl) bool {
        if (std.mem.endsWith(u8, d.type_src, "Node")) return d.kind != .state;
        if (d.type_src.len > 0 or d.kind == .state or d.kind == .param) return false;
        return d.markup;
    }

    /// Whether an assignment of `d` gives it markup, as far as that is known of the locals it reads.
    fn givenMarkup(self: *const Body, d: *const Decl) bool {
        for (d.assigns.items) |a| if (a.kind == .set) if (a.value) |e| if (self.markupDepth(e, 0)) return true;
        return false;
    }
};

/// `lyn.state(...)`, `lyn.context(...)`, `lyn.live(...)`, `lyn.liveChannel(...)`
fn isHook(e: *const Expr) bool {
    if (e.kind != .call or e.kind.call.callee.kind != .member) return false;
    const m = e.kind.call.callee.kind.member;
    if (m.obj.kind != .ident or !std.mem.eql(u8, m.obj.kind.ident, "lyn")) return false;
    for ([_][]const u8{ "state", "context", "live", "liveChannel", "liveJob", "call", "fetch" }) |h| if (std.mem.eql(u8, m.name, h)) return true;
    return false;
}

/// The name `a.b[0].c` starts with.
pub fn rootName(e: *const Expr) ?[]const u8 {
    return switch (e.kind) {
        .ident => |n| n,
        .member => |m| rootName(m.obj),
        .index => |x| rootName(x.obj),
        .slice => |x| rootName(x.obj),
        .deref, .unwrap, .paren => |x| rootName(x),
        else => null,
    };
}

fn branchesOf(e: *const Expr) *const Expr {
    return if (e.kind == .paren) branchesOf(e.kind.paren) else e;
}

fn splitIf(e: *const Expr) bool {
    const f = e.kind.if_expr;
    return f.capture == null and f.else_capture == null and f.otherwise != null;
}

/// (the last prong is what is left: `else`, or the last values of an enum)
fn splitSwitch(e: *const Expr) bool {
    const sw = e.kind.switch_expr;
    if (sw.prongs.len == 0) return false;
    for (sw.prongs, 0..) |p, i| if (p.capture != null or p.expr == null or (p.patterns.len == 0 and i != sw.prongs.len - 1)) return false;
    return true;
}

/// Whether what follows the statement never runs, because it returned.
fn leaves(s: *const Stmt) bool {
    return switch (s.kind) {
        .return_stmt => true,
        .block => |b| if (b.label != null) false else for (b.stmts) |x| {
            if (leaves(x)) break true;
        } else false,
        .if_stmt => |f| if (f.otherwise) |o| leaves(f.then) and leaves(o) else false,
        .switch_stmt => |sw| sw.prongs.len > 0 and for (sw.prongs) |p| {
            if (!leaves(p.stmt.?)) break false;
        } else true,
        else => false,
    };
}

fn hasJump(s: *const Stmt) bool {
    return switch (s.kind) {
        .break_stmt, .continue_stmt, .break_value, .opaque_code => true,
        .block => |b| for (b.stmts) |x| {
            if (hasJump(x)) break true;
        } else false,
        .if_stmt => |f| hasJump(f.then) or (if (f.otherwise) |o| hasJump(o) else false),
        .switch_stmt => |sw| for (sw.prongs) |p| {
            if (hasJump(p.stmt.?)) break true;
        } else false,
        .while_stmt => |w| hasJump(w.body),
        .for_stmt => |f| hasJump(f.body),
        else => false,
    };
}

fn hasBreak(s: *const Stmt) bool {
    return switch (s.kind) {
        .break_stmt => |l| l != null,
        .break_value => true,
        .block => |b| for (b.stmts) |x| {
            if (hasBreak(x)) break true;
        } else false,
        .if_stmt => |f| hasBreak(f.then) or (if (f.otherwise) |o| hasBreak(o) else false),
        .switch_stmt => |sw| for (sw.prongs) |p| {
            if (hasBreak(p.stmt.?)) break true;
        } else false,
        .while_stmt => |w| hasBreak(w.body),
        .for_stmt => |f| hasBreak(f.body),
        .opaque_code => true,
        else => false,
    };
}

/// The parts of an expression or statement.
pub const Children = struct {
    exprs: std.ArrayList(*const Expr) = .empty,
    stmts: std.ArrayList(*const Stmt) = .empty,

    fn add(self: *Children, a: std.mem.Allocator, list: []const ?*const Expr) Error!void {
        for (list) |e| if (e) |x| try self.exprs.append(a, x);
    }

    pub fn of(self: *Children, a: std.mem.Allocator, e: *const Expr) Error!void {
        switch (e.kind) {
            .builtin_call => |b| for (b.args) |x| try self.exprs.append(a, x),
            .anon_struct => |fields| for (fields) |f| try self.exprs.append(a, f.value),
            .typed_struct => |t| for (t.fields) |f| try self.exprs.append(a, f.value),
            .anon_list => |items| for (items) |x| try self.exprs.append(a, x),
            .typed_list => |t| for (t.items) |x| try self.exprs.append(a, x),
            .member => |m| try self.add(a, &.{m.obj}),
            .index => |x| try self.add(a, &.{ x.obj, x.idx }),
            .slice => |x| try self.add(a, &.{ x.obj, x.from, x.to }),
            .call => |c| {
                try self.add(a, &.{c.callee});
                for (c.args) |x| try self.exprs.append(a, x);
            },
            .unary => |u| try self.add(a, &.{u.operand}),
            .deref, .unwrap, .paren => |x| try self.add(a, &.{x}),
            .binary => |b| try self.add(a, &.{ b.lhs, b.rhs }),
            .catch_expr => |c| try self.add(a, &.{ c.lhs, c.rhs }),
            .if_expr => |f| try self.add(a, &.{ f.cond, f.then, f.otherwise }),
            .switch_expr => |sw| {
                try self.add(a, &.{sw.subject});
                for (sw.prongs) |p| {
                    for (p.patterns) |x| try self.add(a, &.{ x.from, x.to });
                    try self.add(a, &.{p.expr});
                }
            },
            .block_expr => |b| for (b.stmts) |s| try self.stmts.append(a, s),
            .return_expr => |v| try self.add(a, &.{v}),
            .lambda => |l| {
                try self.add(a, &.{l.body_expr});
                if (l.body_block) |b| for (b) |s| try self.stmts.append(a, s);
            },
            else => {},
        }
    }

    pub fn ofStmt(self: *Children, a: std.mem.Allocator, s: *const Stmt) Error!void {
        switch (s.kind) {
            .var_decl => |v| try self.add(a, &.{v.init}),
            .destructure => |d| {
                try self.add(a, &.{d.value});
                for (d.targets) |t| try self.add(a, &.{t.expr});
            },
            .assign => |x| try self.add(a, &.{ x.target, x.value }),
            .discard, .expr => |e| try self.add(a, &.{e}),
            .block => |b| for (b.stmts) |x| try self.stmts.append(a, x),
            .if_stmt => |f| {
                try self.add(a, &.{f.cond});
                try self.stmts.append(a, f.then);
                if (f.otherwise) |o| try self.stmts.append(a, o);
            },
            .switch_stmt => |sw| {
                try self.add(a, &.{sw.subject});
                for (sw.prongs) |p| try self.stmts.append(a, p.stmt.?);
            },
            .while_stmt => |w| {
                try self.add(a, &.{w.cond});
                if (w.cont) |c| try self.stmts.append(a, c);
                try self.stmts.append(a, w.body);
            },
            .for_stmt => |f| {
                for (f.inputs) |in| try self.add(a, &.{ in.expr, in.range_from, in.range_to });
                try self.stmts.append(a, f.body);
            },
            .break_value => |b| try self.add(a, &.{b.value}),
            .return_stmt => |v| try self.add(a, &.{v}),
            .break_stmt, .continue_stmt, .opaque_code => {},
        }
    }
};

/// Collects the names code reads, without those it declares itself (a lambda's parameters, a capture).
const Collector = struct {
    body: *Body,
    out: std.ArrayList(Name) = .empty,
    bound: std.ArrayList([]const u8) = .empty,
    where: Name.Where = .code,
    repeated: bool = false,
    buffer: bool = false,

    fn bind(self: *Collector, name: ?[]const u8) Error!void {
        if (name) |n| try self.bound.append(self.body.arena, n);
    }

    fn add(self: *Collector, name: []const u8, pos: usize) Error!void {
        for (self.bound.items) |b| if (std.mem.eql(u8, b, name)) return;
        try self.out.append(self.body.arena, .{ .name = name, .pos = pos, .where = self.where, .repeated = self.repeated, .buffer = self.buffer });
    }

    fn expr(self: *Collector, e: *const Expr) Error!void {
        const mark = self.bound.items.len;
        defer self.bound.shrinkRetainingCapacity(mark);
        switch (e.kind) {
            .ident => |n| return self.add(n, e.start),
            .jsx => |el| return self.element(el),
            .opaque_code => return self.tokens(e.start, e.end),
            .return_expr => return,
            .call => |c| {
                try self.expr(c.callee);
                for (c.args, 0..) |x, i| {
                    const was = self.buffer;
                    defer self.buffer = was;
                    if (i == 0 and takesBuffer(c.callee)) self.buffer = true;
                    try self.expr(x);
                }
            },
            .catch_expr => |c| {
                try self.expr(c.lhs);
                try self.bind(c.capture);
                try self.expr(c.rhs);
            },
            .if_expr => |f| {
                try self.expr(f.cond);
                try self.bind(f.capture);
                try self.expr(f.then);
                self.bound.shrinkRetainingCapacity(mark);
                try self.bind(f.else_capture);
                if (f.otherwise) |o| try self.expr(o);
            },
            .switch_expr => |sw| {
                try self.expr(sw.subject);
                for (sw.prongs) |p| {
                    for (p.patterns) |x| {
                        try self.expr(x.from);
                        if (x.to) |to| try self.expr(to);
                    }
                    try self.bind(p.capture);
                    try self.expr(p.expr.?);
                    self.bound.shrinkRetainingCapacity(mark);
                }
            },
            .block_expr => |b| for (b.stmts) |s| try self.stmt(s),
            .lambda => |l| {
                const was = self.repeated;
                defer self.repeated = was;
                self.repeated = true;
                for (l.params) |p| try self.bind(p);
                if (l.body_expr) |b| try self.expr(b);
                if (l.body_block) |b| for (b) |s| try self.stmt(s);
            },
            else => {
                var it: Children = .{};
                try it.of(self.body.arena, e);
                for (it.exprs.items) |x| try self.expr(x);
            },
        }
    }

    /// What a declaration in `s` binds stays bound for the statements after it.
    fn stmt(self: *Collector, s: *const Stmt) Error!void {
        const mark = self.bound.items.len;
        switch (s.kind) {
            .var_decl => |v| {
                if (v.init) |e| try self.expr(e);
                return self.bind(v.name);
            },
            .destructure => |d| {
                try self.expr(d.value);
                for (d.targets) |t| if (t.expr) |e| try self.expr(e) else try self.bind(t.name);
                return;
            },
            .if_stmt => |f| {
                try self.expr(f.cond);
                try self.bind(f.capture);
                try self.stmt(f.then);
                self.bound.shrinkRetainingCapacity(mark);
                try self.bind(f.else_capture);
                if (f.otherwise) |o| try self.stmt(o);
            },
            .switch_stmt => |sw| {
                try self.expr(sw.subject);
                for (sw.prongs) |p| {
                    for (p.patterns) |x| {
                        try self.expr(x.from);
                        if (x.to) |to| try self.expr(to);
                    }
                    try self.bind(p.capture);
                    try self.stmt(p.stmt.?);
                    self.bound.shrinkRetainingCapacity(mark);
                }
            },
            .while_stmt => |w| {
                try self.expr(w.cond);
                try self.bind(w.capture);
                if (w.cont) |c| try self.stmt(c);
                try self.stmt(w.body);
            },
            .for_stmt => |f| {
                for (f.inputs) |in| for ([_]?*Expr{ in.expr, in.range_from, in.range_to }) |e| if (e) |x| try self.expr(x);
                for (f.captures) |c| try self.bind(c);
                try self.stmt(f.body);
            },
            .opaque_code => try self.tokens(s.start, s.end),
            else => {
                var it: Children = .{};
                try it.ofStmt(self.body.arena, s);
                for (it.exprs.items) |x| try self.expr(x);
                for (it.stmts.items) |x| try self.stmt(x);
            },
        }
        self.bound.shrinkRetainingCapacity(mark);
    }

    fn element(self: *Collector, el: *const jsx.JsxElement) Error!void {
        const was = self.where;
        defer self.where = was;
        if (was == .code) self.where = .markup;
        for (el.attrs.items) |at| if (at.value == .expr) {
            const start = self.offset(at.value.expr);
            if (at.isEventHandler()) {
                const outer = self.where;
                self.where = .handler;
                defer self.where = outer;
                const mark = self.bound.items.len;
                defer self.bound.shrinkRetainingCapacity(mark);
                var p = zx.Parser.init(self.body.arena, self.body.src, start, start + at.value.expr.len);
                if (p.parseHandler()) |h| {
                    for (h.params) |n| try self.bind(n);
                    for (h.stmts) |s| try self.stmt(s);
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory else try self.tokens(start, start + at.value.expr.len);
            } else try self.source(start, start + at.value.expr.len);
        };
        for (el.children.items) |ch| switch (ch) {
            .text => {},
            .element => |c| try self.element(c),
            .expr => |x| try self.source(self.offset(x), self.offset(x) + x.len),
        };
    }

    fn offset(self: *const Collector, s: []const u8) usize {
        return @intFromPtr(s.ptr) - @intFromPtr(self.body.src.ptr);
    }

    fn source(self: *Collector, start: usize, end: usize) Error!void {
        var p = zx.Parser.init(self.body.arena, self.body.src, start, end);
        const e = p.parseExpr() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else self.tokens(start, end);
        if (!p.atEnd()) return self.tokens(start, end);
        try self.expr(e);
    }

    /// Code that can't be read: every name in it that isn't a field's, and those of its markup.
    fn tokens(self: *Collector, start: usize, end: usize) Error!void {
        var lex = zx.Lexer{ .src = self.body.src, .pos = start, .limit = end };
        var after_dot = false;
        while (true) {
            var l = lex;
            const next = l.next();
            if (next.tag == .eof) return;
            if (self.body.markupAt(next.start)) |stop| {
                if (stop > end) return;
                var p = jsx.JsxParser.init(self.body.arena, self.body.src, next.start, "");
                if (p.parseElement()) |el| try self.element(el) else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                lex.pos = stop;
                after_dot = false;
                continue;
            }
            const t = lex.next();
            if (t.tag == .ident and !after_dot) try self.add(self.body.src[t.start..t.end], t.start);
            after_dot = t.tag == .punct and std.mem.eql(u8, self.body.src[t.start..t.end], ".");
        }
    }
};

fn takesBuffer(callee: *const Expr) bool {
    if (callee.kind != .member) return false;
    const m = callee.kind.member;
    if (!std.mem.eql(u8, rootName(m.obj) orelse return false, "std")) return false;
    for ([_][]const u8{ "bufPrint", "allocPrint", "lowerString", "upperString", "allocLowerString", "allocUpperString", "concat" }) |n| {
        if (std.mem.eql(u8, m.name, n)) return true;
    }
    return false;
}
