//! What the Zig that `lynz` generates from `.lynz` files calls (`lyn.lynz.*`): island state and markers, values
//! shown in markup, lists, server function and endpoint wrappers, and page rendering. Not meant to be called by hand,
//! but stable enough that `lynz compile` output can be read and built (see docs/standalone.md).
const std = @import("std");
const node = @import("../core/node.zig");
const page_mod = @import("../core/page.zig");
const rpc = @import("../http/rpc.zig");
const security = @import("../http/security.zig");
const req_mod = @import("../http/request.zig");
const res_mod = @import("../http/response.zig");
const runtime = @import("../runtime/embed.zig");
const context_mod = @import("../core/context.zig");
const queue_mod = @import("../queue/queue.zig");
const mask = @import("../core/mask.zig");
const whence = @import("../core/whence.zig");
const running = @import("../core/running.zig");
const db_mod = @import("../db/db.zig");

pub const serve = @import("serve.zig");
pub const once = @import("once.zig");

const Node = node.Node;
const Attr = node.Attr;
const Request = req_mod.Request;
const Response = res_mod.Response;

// ---------------------------------------------------------------------------------------------------------------------
// State

/// The type a `lyn.state(v)` variable has: what `v` is, with literals made into runtime types (`0` is an `i64`,
/// `1.5` an `f64`, `"x"` a `[]const u8`, `&[_]T{...}` a `[]const T`).
pub fn State(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .comptime_int => i64,
        .comptime_float => f64,
        .pointer => |p| switch (@typeInfo(p.child)) {
            .array => |a| []const a.child,
            else => T,
        },
        .null => @compileError("lyn.state(null) has no type: write lyn.state(@as(?T, null))"),
        .@"struct" => |s| if (s.is_tuple and s.fields.len == 0) []const u8 else T,
        else => T,
    };
}

/// `lyn.state(v)`, `lyn.context("key", v)`, `lyn.liveChannel("channel", v)`: on the server, the value the page
/// starts with.
pub fn state(v: anytype) State(@TypeOf(v)) {
    const T = @TypeOf(v);
    if (comptime @typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".is_tuple and @typeInfo(T).@"struct".fields.len == 0) return "";
    return v;
}

fn Payload(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |e| State(e.payload),
        else => State(T),
    };
}

/// `lyn.live("channel", fetch(args))`: what `fetch` returned, or null when it failed (the page still renders; the
/// browser asks again when the channel changes).
pub fn orNull(v: anytype) ?Payload(@TypeOf(v)) {
    if (comptime @typeInfo(@TypeOf(v)) == .error_union) {
        const x = v catch |err| {
            std.log.warn("lyn.live: the first value failed: {s}", .{@errorName(err)});
            return null;
        };
        return x;
    }
    return v;
}

/// `lyn.context("key", v)`: the value the app's setup provides for this request (`s.app.contexts`), else `v`. A value
/// whose policy keeps it on the server is never used here, since an island's state goes to the browser.
pub fn context(key: []const u8, v: anytype) State(@TypeOf(v)) {
    const T = State(@TypeOf(v));
    const ctx = current orelse return state(v);
    const reg = ctx.contexts orelse return state(v);
    const json = (reg.clientValueFor(node.scratchAllocator(), ctx.req orelse return state(v), key) catch |err| {
        if (err == error.ContextIsPrivate) {
            std.log.warn("lyn.context(\"{s}\"): its policy keeps it on the server, so the page starts with the component's own value", .{key});
        } else std.log.warn("lyn.context(\"{s}\"): {s}", .{ key, @errorName(err) });
        return state(v);
    }) orelse return state(v);
    return std.json.parseFromSliceLeaky(T, node.scratchAllocator(), json, .{ .ignore_unknown_fields = true }) catch |err| {
        std.log.warn("lyn.context(\"{s}\"): the setup's value doesn't fit the component's type {s}: {s}", .{ key, @typeName(T), @errorName(err) });
        return state(v);
    };
}

/// The context `key` of this request for server code, whatever its policy; null when the setup doesn't provide it.
pub fn serverContext(comptime T: type, key: []const u8) !?T {
    const ctx = current orelse return null;
    const reg = ctx.contexts orelse return null;
    const json = try reg.valueFor(node.scratchAllocator(), ctx.req orelse return null, key) orelse return null;
    return try std.json.parseFromSliceLeaky(T, node.scratchAllocator(), json, .{ .ignore_unknown_fields = true });
}

/// What `lyn.call` and `lyn.fetch` keep of a call the browser makes: `saved.loading`, `saved.data`...
pub fn Call(comptime T: type) type {
    return struct {
        data: ?T = null,
        /// "idle" before the first run, then "loading", "success" or "error"
        status: []const u8 = "idle",
        err: ?[]const u8 = null,
        loading: bool = false,
        /// Percent of an upload
        progress: i64 = 0,
        /// What the server said beyond the message of an error, such as a field's errors
        err_data: ?std.json.Value = null,
        /// The HTTP status
        code: i64 = 0,
    };
}

pub fn callOf(comptime T: type, starts: bool) Call(T) {
    return if (starts) .{ .status = "loading", .loading = true } else .{};
}

pub fn callState(comptime f: anytype, starts: bool) Call(Payload(fnInfo(f).return_type.?)) {
    return callOf(Payload(fnInfo(f).return_type.?), starts);
}

/// `lyn.liveJob(ref)`: the progress of a job, for the visitor of this page.
pub fn liveJob(ref: []const u8) queue_mod.JobView {
    const gone: queue_mod.JobView = .{ .found = false };
    if (ref.len == 0) return gone;
    const user = if (currentRequest()) |r| r.user_id else null;
    return (queue_mod.view(node.scratchAllocator(), ref, user) catch null) orelse gone;
}

/// The channel of a job, or none (the browser follows nothing) for one this visitor may not see.
pub fn jobChannel(ref: []const u8, view: queue_mod.JobView) []const u8 {
    if (!view.found) return "";
    return std.fmt.allocPrint(node.scratchAllocator(), "job:{s}", .{ref}) catch "";
}

// ---------------------------------------------------------------------------------------------------------------------
// The page a component is rendered for

/// The title of the page being rendered. A layout's is used when neither the page nor a layout inside it has one.
pub fn title(text: []const u8) void {
    const ctx = current orelse return;
    if (!ctx.in_layout or ctx.title == null) ctx.title = text;
}

/// A `<meta name="..." content="...">` of the page being rendered. One of each name: a page's wins over its layout's.
pub fn meta(name: []const u8, content: []const u8) void {
    const ctx = current orelse return;
    for (ctx.metas.items) |*m| if (std.mem.eql(u8, m.name, name)) {
        if (!ctx.in_layout) m.content = content;
        return;
    };
    ctx.metas.append(ctx.allocator, .{ .name = name, .content = content }) catch {};
}

/// The request of the page being rendered, in a component or layout (a page can also take it as a parameter).
pub fn currentRequest() ?*Request {
    return (current orelse return null).req;
}

// ---------------------------------------------------------------------------------------------------------------------
// Values in markup

/// `v` as text, as the browser runtime shows it after an update (so hydrating changes nothing): strings as they are,
/// numbers as `{d}` writes them, nothing for a bool or null, a list's items one after another, an enum's name.
pub fn show(v: anytype) []const u8 {
    const T = @TypeOf(v);
    const a = node.scratchAllocator();
    switch (@typeInfo(T)) {
        .comptime_int, .int, .comptime_float, .float => {
            if (comptime @typeInfo(T) == .float) {
                if (std.math.isNan(v)) return "nan";
                if (std.math.isInf(v)) return if (v > 0) "inf" else "-inf";
            }
            return std.fmt.allocPrint(a, "{d}", .{v}) catch "";
        },
        .bool, .null, .void, .undefined => return "",
        .optional => return if (v) |x| show(x) else "",
        .@"enum", .enum_literal => return @tagName(v),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return v;
            if (p.size == .one) switch (@typeInfo(p.child)) {
                .array => |arr| {
                    if (arr.child == u8) return v;
                    return showList(v[0..]);
                },
                else => return show(v.*),
            };
            if (p.size == .slice) return showList(v);
            @compileError("lyn: can't show a " ++ @typeName(T) ++ " in markup");
        },
        .array => |arr| {
            if (arr.child == u8) return a.dupe(u8, &v) catch "";
            return showList(&v);
        },
        .error_union => @compileError("lyn: a value in markup can't be an error union: use try or catch first"),
        else => @compileError("lyn: can't show a " ++ @typeName(T) ++ " in markup: format it as text first (std.fmt.allocPrint)"),
    }
}

fn showList(items: anytype) []const u8 {
    const a = node.scratchAllocator();
    var out: std.ArrayList(u8) = .empty;
    for (items) |it| out.appendSlice(a, show(it)) catch return "";
    return out.items;
}

/// A `{value}` in markup: a node as it is, anything else as text.
pub fn child(v: anytype) Node {
    if (@TypeOf(v) == Node) return v;
    if (comptime @typeInfo(@TypeOf(v)) == .optional) {
        if (@typeInfo(@TypeOf(v)).optional.child == Node) return v orelse node.empty();
    }
    return node.text(show(v));
}

/// `name={value}` on an element: a bool switches a boolean attribute, null leaves it out, numbers are written as
/// `{d}`, enums by name, strings as they are.
pub fn attr(name: []const u8, v: anytype) Attr {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .bool => return Attr.boolean(name, v),
        .null => return .{ .name = name, .value = .{ .null_val = {} } },
        .optional => return if (v) |x| attr(name, x) else .{ .name = name, .value = .{ .null_val = {} } },
        .comptime_int, .int => return Attr.str(name, show(v)),
        .comptime_float, .float => return Attr.str(name, show(v)),
        .@"enum", .enum_literal => return Attr.str(name, @tagName(v)),
        else => return Attr.str(name, show(v)),
    }
}

/// A `{value}` the browser updates: `<!--pe:t:N-->value<!---->`.
pub fn textSlot(comptime n: u32, v: anytype) Node {
    const marker = std.fmt.comptimePrint("<!--pe:t:{d}-->", .{n});
    return node.fragment(&.{ node.rawHtml(marker), child(v), node.rawHtml("<!---->") });
}

/// Markup the browser renders again when state changes (a list, an if/else): between `<!--pe:b:N-->` markers.
pub fn block(comptime n: u32, inner: Node) Node {
    const open = std.fmt.comptimePrint("<!--pe:b:{d}-->", .{n});
    const close = std.fmt.comptimePrint("<!--/pe:b:{d}-->", .{n});
    return node.fragment(&.{ node.rawHtml(open), inner, node.rawHtml(close) });
}

/// The rows of `lyn.map(...)` in markup.
pub const List = struct {
    items: std.ArrayList(Node) = .empty,

    pub fn add(self: *List, n: Node) void {
        self.items.append(node.scratchAllocator(), n) catch {};
    }

    pub fn done(self: *List) Node {
        return node.fragment(self.items.items);
    }
};

// ---------------------------------------------------------------------------------------------------------------------
// Islands

/// No state or no props: sent as `{}`
pub const Empty = struct {};
pub const empty: Empty = .{};

/// A component the browser makes interactive: its JavaScript, and what of the runtime it needs.
pub const IslandDef = struct {
    name: []const u8,
    js: []const u8,
    features: runtime.FeatureFlags = .{},
    helpers: []const []const u8 = &.{},
};

/// Whether the browser needs a value, and it: what only other users' markup reads isn't sent.
pub fn some(v: anytype) if (@TypeOf(v) == @TypeOf(null)) ?bool else ?State(@TypeOf(v)) {
    return v;
}

/// What a condition decides: a bool as it is, else whether there is a value (`if (x) |v|`, `x catch ...`).
pub fn holds(v: anytype) bool {
    return switch (@typeInfo(@TypeOf(v))) {
        .bool => v,
        .optional => v != null,
        .null => false,
        .error_union => if (v) |_| true else |_| false,
        else => true,
    };
}

/// `a == b` as the browser compares: text by what it says.
pub fn same(a: anytype, b: anytype) bool {
    const A = @TypeOf(a);
    const B = @TypeOf(b);
    if (comptime @typeInfo(A) == .optional and @typeInfo(B) != .null) return if (a) |x| same(x, b) else (comptime @typeInfo(B) == .optional) and b == null;
    if (comptime @typeInfo(B) == .optional and @typeInfo(A) != .null) return if (b) |x| same(a, x) else false;
    if (comptime isString(A) and isString(B)) return std.mem.eql(u8, a, b);
    return a == b;
}

/// A condition of the component's body: keeps what it decided for the browser's copy, so it runs once.
pub fn note(into: *?bool, v: anytype) @TypeOf(v) {
    into.* = holds(v);
    return v;
}

/// What the islands rendered for one page need (see `renderPage`).
pub const RenderCtx = struct {
    allocator: std.mem.Allocator,
    seq: u32 = 0,
    defs: std.ArrayList(*const IslandDef) = .empty,
    req: ?*Request = null,
    contexts: ?*const context_mod.ContextRegistry = null,
    title: ?[]const u8 = null,
    metas: std.ArrayList(page_mod.MetaTag) = .empty,
    in_layout: bool = false,
    failure: ?*Failure = null,
};

/// The first component of a page that returned an error.
pub const Failure = struct { component: []const u8 = "", err: ?anyerror = null };

threadlocal var current: ?*RenderCtx = null;

pub fn beginRender(ctx: *RenderCtx) ?*RenderCtx {
    const prev = current;
    current = ctx;
    return prev;
}

pub fn endRender(prev: ?*RenderCtx) void {
    current = prev;
}

/// The root element of an interactive component, marked as an island, followed by its state:
/// `<root data-pe-id="isl-N" data-pe-comp="Name">` and `<script type="application/json" data-pe-state="isl-N">`.
/// `data` is `.{ .state = .{...}, .props = .{...} }` (and `.live` for live values). Its `.gated_state` and
/// `.gated_props` are read only by markup with a `permission`: each is `.{ "name", value, permissions }`, sent to who
/// has them all.
pub fn island(def: *const IslandDef, data: anytype, root: Node) Node {
    const a = node.scratchAllocator();
    var id_buf: [32]u8 = undefined;
    var seq: u32 = 0;
    if (current) |ctx| {
        seq = ctx.seq;
        ctx.seq += 1;
        var known = false;
        for (ctx.defs.items) |d| if (d == def) {
            known = true;
        };
        if (!known) ctx.defs.append(ctx.allocator, def) catch {};
    }
    const id = a.dupe(u8, std.fmt.bufPrint(&id_buf, "isl-{d}", .{seq}) catch "isl-0") catch return root;

    var el = switch (root) {
        .element => |e| e,
        // The code generator only wraps elements; anything else stays as it is (and static)
        else => return root,
    };
    var attrs = a.alloc(Attr, el.attrs.len + 2) catch return root;
    @memcpy(attrs[0..el.attrs.len], el.attrs);
    attrs[el.attrs.len] = Attr.str("data-pe-id", id);
    attrs[el.attrs.len + 1] = Attr.str("data-pe-comp", def.name);
    el.attrs = attrs;

    const open = std.fmt.allocPrint(a, "<script type=\"application/json\" data-pe-state=\"{s}\">", .{id}) catch return root;
    const D = @TypeOf(data);
    if (comptime @hasField(D, "gated_state") or @hasField(D, "gated_props")) {
        return node.fragment(&.{
            .{ .element = el },
            node.rawHtml(open),
            node.rawHtml("{\"state\":"),
            gatedJson(def, data.state, if (comptime @hasField(D, "gated_state")) data.gated_state else .{}),
            node.rawHtml(",\"props\":"),
            gatedJson(def, data.props, if (comptime @hasField(D, "gated_props")) data.gated_props else .{}),
            node.rawHtml(if (comptime @hasField(D, "live")) ",\"live\":" else ""),
            node.rawHtml(if (comptime @hasField(D, "live")) dataJson(def, data.live) else ""),
            node.rawHtml("}</script>"),
        });
    }
    return node.fragment(&.{ .{ .element = el }, node.rawHtml(open), node.rawHtml(dataJson(def, data)), node.rawHtml("</script>") });
}

/// `values` as JSON, with those of `gated` (see island()) for who has their permissions.
fn gatedJson(def: *const IslandDef, values: anytype, gated: anytype) Node {
    const a = node.scratchAllocator();
    var parts: std.ArrayList(Node) = .empty;
    inline for (gated) |g| if (g[1]) |v| {
        var one = node.rawHtml(std.fmt.allocPrint(a, "\"{s}\":{s},", .{ g[0], dataJson(def, v) }) catch return node.rawHtml("{}"));
        for (g[2]) |permission| one = node.gated(permission, one);
        parts.append(a, one) catch return node.rawHtml("{}");
    };
    // (each of those ends in a comma: something follows)
    const rest = dataJson(def, values);
    return node.fragment(&.{ node.rawHtml("{"), node.fragment(parts.items), node.rawHtml(if (rest.len > 2) rest[1..] else "\"__g\":0}") });
}

fn dataJson(def: *const IslandDef, v: anytype) []const u8 {
    const a = node.scratchAllocator();
    const json = rpc.encodeValue(a, v) catch |err| {
        std.log.err("island {s}: its state can't be sent to the browser: {s}", .{ def.name, @errorName(err) });
        return "{}";
    };
    var out: std.ArrayList(u8) = .empty;
    security.appendScriptJson(a, &out, json) catch return "{}";
    return out.items;
}

/// An island whose root is the browser's to change (what the component returns depends on state) or isn't known to be
/// one element: in a `<div>` that takes no part in the layout.
pub fn islandOf(def: *const IslandDef, data: anytype, inner: Node) Node {
    return island(def, data, node.el("div", &.{Attr.str("style", "display:contents")}, &.{inner}));
}

// ---------------------------------------------------------------------------------------------------------------------
// Requests

pub const ParamError = error{ MissingParam, InvalidParam };

/// A page's or endpoint's parameter `name`: the route's `{name}`, else the query string's `name`, else the body's
/// (a JSON object's value, or a form's field). A struct parameter is the body's value of that name, or the whole body.
pub fn param(comptime T: type, req: *Request, name: []const u8) !T {
    if (comptime !isText(T)) return bodyParam(T, req, name);
    const raw = req.param(name) orelse req.query(name) orelse {
        const body = try req.bodyFields() orelse return if (@typeInfo(T) == .optional) null else error.MissingParam;
        const v = if (body == .object) body.object.get(name) orelse .null else .null;
        if (v == .string) return try parse(if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T, v.string);
        return bodyParam(T, req, name);
    };
    if (@typeInfo(T) == .optional) {
        return try parse(@typeInfo(T).optional.child, raw);
    }
    return parse(T, raw);
}

/// Types a route or query string can hold.
fn isText(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .float, .bool, .@"enum" => true,
        .optional => |o| isText(o.child),
        .pointer => T == []const u8,
        else => false,
    };
}

fn bodyParam(comptime T: type, req: *Request, name: []const u8) !T {
    const optional = comptime @typeInfo(T) == .optional;
    const body = try req.bodyFields() orelse return if (optional) null else error.MissingParam;
    const named: ?std.json.Value = if (body == .object) body.object.get(name) else null;
    const V = if (optional) @typeInfo(T).optional.child else T;
    const v = named orelse if (comptime @typeInfo(V) == .@"struct" or V == std.json.Value) body else return if (optional) null else error.MissingParam;
    if (v == .null) return if (optional) null else error.MissingParam;
    return std.json.parseFromValueLeaky(V, req.allocator, v, .{ .ignore_unknown_fields = true }) catch error.InvalidParam;
}

fn parse(comptime T: type, s: []const u8) ParamError!T {
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, s, 10) catch error.InvalidParam,
        .float => std.fmt.parseFloat(T, s) catch error.InvalidParam,
        .bool => if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "1")) true else if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "0")) false else error.InvalidParam,
        .pointer => if (T == []const u8) s else @compileError("lyn: a route parameter can be a []const u8, an integer, a float or a bool"),
        .@"enum" => std.meta.stringToEnum(T, s) orelse error.InvalidParam,
        else => @compileError("lyn: a route parameter can be a []const u8, an integer, a float or a bool"),
    };
}

/// The uploaded file of form field `name` (or the only one) of a multipart request.
pub fn upload(req: *Request, name: []const u8) !req_mod.UploadedFile {
    const mp = try req.allocator.create(req_mod.MultipartData);
    mp.* = try req.parseMultipart(req.allocator);
    if (mp.file(name)) |f| return f;
    if (mp.files.items.len == 1) return mp.files.items[0];
    return error.MissingUpload;
}

fn Unwrapped(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |e| e.payload,
        else => T,
    };
}

/// What a server function returned, as its RPC result (a `[]const u8` is a string).
pub fn rpcResult(allocator: std.mem.Allocator, result: anytype) !rpc.RpcResult {
    const v: Unwrapped(@TypeOf(result)) = if (comptime @typeInfo(@TypeOf(result)) == .error_union) try result else result;
    if (@TypeOf(v) == rpc.RpcResult) return v;
    if (@TypeOf(v) == void) return .{ .ok_json = try allocator.dupe(u8, "null") };
    return rpc.okValue(allocator, v);
}

pub fn badArgs() rpc.RpcResult {
    return .{ .err = .{ .status = 400, .message = "Invalid arguments" } };
}

/// What an endpoint returned, as its response: a `[]const u8` is the JSON body as it is, a `lyn.Response` is sent,
/// `void` is `204`, anything else is written as JSON.
pub fn endpointResult(req: *Request, result: anytype) !Response {
    const v: Unwrapped(@TypeOf(result)) = if (comptime @typeInfo(@TypeOf(result)) == .error_union) try result else result;
    const T = @TypeOf(v);
    if (T == Response) return v;
    if (T == void) return Response.noContent(req.allocator);
    if (comptime isString(T)) return Response.jsonRaw(req.allocator, 200, v);
    return Response.jsonValue(req.allocator, 200, v);
}

fn isString(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| (p.size == .slice and p.child == u8) or (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8),
        else => false,
    };
}

/// A component of another component that returned an error: logged, and nothing is shown in its place.
pub inline fn failed(name: []const u8, err: anyerror) Node {
    // (inline: the way that the error came is known where it is caught)
    return failedOn(name, err, @errorReturnTrace());
}

fn failedOn(name: []const u8, err: anyerror, way: ?*const std.builtin.StackTrace) Node {
    if (current) |ctx| if (ctx.failure) |f| {
        if (f.err == null) f.* = .{ .component = name, .err = err };
        return node.empty();
    };
    var buf: [1024]u8 = undefined;
    var few: std.heap.FixedBufferAllocator = .init(&buf);
    std.log.err("<{s}> failed: {f}{s}", .{ name, db_mod.named(err), if (running.production) "" else whence.note(few.allocator(), way) });
    return node.empty();
}

// ---------------------------------------------------------------------------------------------------------------------
// Calling the project's functions

fn isInjected(comptime T: type) bool {
    return T == *Request or T == std.mem.Allocator;
}

fn fnInfo(comptime f: anytype) std.builtin.Type.Fn {
    return @typeInfo(@TypeOf(f)).@"fn";
}

/// What `f` returns, without its error.
pub fn Ret(comptime f: anytype) type {
    return Unwrapped(fnInfo(f).return_type.?);
}

/// Calls page or endpoint function `f` for `req`: a `*lyn.Request` or `std.mem.Allocator` parameter gets the request
/// or its allocator, a `lyn.UploadedFile` the file of the field of that name, any other the route parameter or query
/// value of its name (`names`, the parameter names in order), parsed as its type.
pub fn callWithRequest(comptime f: anytype, req: *Request, comptime names: []const []const u8) !Ret(f) {
    const info = comptime fnInfo(f);
    var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    inline for (info.param_types, 0..) |pt, i| {
        const T = pt orelse @compileError("lyn: a page or endpoint can't have generic parameters");
        if (T == *Request) {
            args[i] = req;
        } else if (T == std.mem.Allocator) {
            args[i] = req.allocator;
        } else if (T == req_mod.UploadedFile) {
            args[i] = try upload(req, names[i]);
        } else {
            args[i] = try param(T, req, names[i]);
        }
    }
    const r = @call(.auto, f, args);
    return if (comptime @typeInfo(@TypeOf(r)) == .error_union) try r else r;
}

fn simpleArg(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .float, .bool => true,
        .optional => |o| simpleArg(o.child),
        .pointer => T == []const u8,
        else => T == std.json.Value,
    };
}

fn decodeArg(comptime T: type, allocator: std.mem.Allocator, v: std.json.Value) !T {
    if (comptime simpleArg(T)) return rpc.decodeOne(T, v);
    return std.json.parseFromValueLeaky(T, allocator, v, .{ .ignore_unknown_fields = true }) catch error.InvalidArguments;
}

/// Calls server function `f` with the JSON arguments the browser sent (`args`, an array, one per parameter that
/// isn't a `*lyn.Request` or an allocator). Arguments that don't fit the parameters are a 400, never a crash.
pub fn callRpc(comptime f: anytype, allocator: std.mem.Allocator, req: *Request, args: std.json.Value) !rpc.RpcResult {
    const info = comptime fnInfo(f);
    if (args != .array) return badArgs();
    const items = args.array.items;
    var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    comptime var j: usize = 0;
    inline for (info.param_types, 0..) |pt, i| {
        const T = pt orelse @compileError("lyn: a server function can't have generic parameters");
        if (T == *Request) {
            call_args[i] = req;
        } else if (T == std.mem.Allocator) {
            call_args[i] = allocator;
        } else {
            if (j < items.len and items[j] != .null) {
                call_args[i] = decodeArg(T, allocator, items[j]) catch return badArgs();
            } else if (comptime @typeInfo(T) == .optional) {
                call_args[i] = null;
            } else return badArgs();
            j += 1;
        }
    }
    if (items.len > j) return badArgs();
    return rpcResult(allocator, @call(.auto, f, call_args));
}

/// Calls a function that only the Admin Console calls, with its arguments in order. As an endpoint's, a `[]const u8` that
/// it returns is JSON already.
pub fn callAdmin(comptime f: anytype, allocator: std.mem.Allocator, req: *Request, args: std.json.Value) !rpc.RpcResult {
    const R = Ret(f);
    if (comptime !isString(R)) return callRpc(f, allocator, req, args);
    const said = try callRpc(f, allocator, req, args);
    if (said != .ok_json) return said;
    defer allocator.free(said.ok_json);
    const v = try std.json.parseFromSlice([]const u8, allocator, said.ok_json, .{});
    defer v.deinit();
    const json = std.json.validate(allocator, v.value) catch false;
    return if (json) .{ .ok_json = try allocator.dupe(u8, v.value) } else rpc.okValue(allocator, v.value);
}

// ---------------------------------------------------------------------------------------------------------------------
// Pages

pub const PageFn = *const fn (req: *Request) anyerror!Node;
pub const LayoutFn = *const fn (children: Node) Node;
/// A layout of a page: `name` tells the browser which part stays when it goes from one page to another.
pub const Layout = struct { name: []const u8, render: LayoutFn };

/// How pages of an app are put together (see serve.zig, which fills it in from the project).
pub const PageSetup = struct {
    title_prefix: []const u8 = "",
    stylesheet_href: ?[]const u8 = null,
    spa: bool = true,
    hot: bool = false,
    layout: ?LayoutFn = null,
    /// Set in development when the last build failed: pages show it (and the browser's overlay picks it up)
    error_text: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) ?[]const u8 = null,
    error_ctx: ?*anyopaque = null,
    permission_check: ?node.PermissionCheckFn = null,
    permission_ctx_for: ?*const fn (setup_ctx: ?*anyopaque, req: *Request) ?*anyopaque = null,
    setup_ctx: ?*anyopaque = null,
    /// What `lyn.context` starts with
    contexts: ?*const context_mod.ContextRegistry = null,
    csp_nonce_for: ?*const fn (req: *Request) ?[]const u8 = null,
    /// The visitor's permissions as a JSON list, for `isAllowed(...)` in the browser: asked for when the page's browser code does
    grants_for: ?*const fn (setup_ctx: ?*anyopaque, req: *Request) ?[]const u8 = null,
    /// Where a component that fails is told, for a page that isn't one without it (null: it is logged)
    failure: ?*Failure = null,
};

/// Renders page component `render` into a whole document, with its layout, its islands' JavaScript and what of the
/// runtime they need.
pub fn renderPage(setup: *const PageSetup, app_title: []const u8, status: u16, render: PageFn, req: *Request) !Response {
    return renderPageIn(setup, app_title, status, if (setup.layout) |l| &.{.{ .name = "Layout", .render = l }} else &.{}, render, req);
}

/// `renderPage` with the page's own layouts, the outermost first.
pub fn renderPageIn(setup: *const PageSetup, app_title: []const u8, status: u16, layouts: []const Layout, render: PageFn, req: *Request) !Response {
    const a = req.allocator;
    if (setup.error_text) |et| if (et(setup.error_ctx, a)) |text| {
        // (the title and the line breaks: a page that is open shows this over itself, see errorText() in runtime/hmr.js)
        if (!security.mayReadErrors(req)) return Response.html(a, 500, "<!DOCTYPE html>\n<title>Lyn error</title>\n<h1>500 Internal Server Error</h1>\n<p>" ++ security.where_errors_are ++ "</p>\n");
        return Response.htmlOwned(a, 500, try errorPage(a, text));
    };

    var ctx: RenderCtx = .{ .allocator = a, .req = req, .contexts = setup.contexts, .failure = setup.failure };
    defer ctx.defs.deinit(a);
    defer ctx.metas.deinit(a);
    const prev = beginRender(&ctx);
    defer endRender(prev);

    var body = try render(req);
    // SPA navigation swaps what is inside the layout's slot
    ctx.in_layout = true;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(a);
    var i = layouts.len;
    while (i > 0) {
        i -= 1;
        body = layouts[i].render(node.el("lyn-slot", &.{Attr.str("data-pe-slot", layouts[i].name)}, &.{body}));
    }
    for (layouts, 0..) |l, k| try names.print(a, "{s}{s}", .{ if (k > 0) "," else "", l.name });

    var perms: node.PermissionContext = .{};
    if (setup.permission_check) |check| perms = .{
        .check_fn = check,
        .ctx = if (setup.permission_ctx_for) |f| f(setup.setup_ctx, req) else null,
    };
    const html = node.renderWithPermissions(a, body, perms) catch |err| switch (err) {
        error.RenderTooDeep => return Response.html(a, 500, "<!DOCTYPE html><title>Error</title><h1>500</h1><p>This page nests too deep to render.</p>"),
        else => return err,
    };
    defer a.free(html);

    var pg = page_mod.Page.init(a);
    defer pg.deinit();
    const page_title = ctx.title orelse app_title;
    pg.setTitle(if (setup.title_prefix.len > 0) try std.fmt.allocPrint(a, "{s}{s}", .{ setup.title_prefix, page_title }) else page_title);
    for (ctx.metas.items) |m| try pg.addMeta(m.name, m.content);
    pg.hot = setup.hot;
    pg.spa = setup.spa;
    pg.status = status;
    if (setup.csp_nonce_for) |f| pg.csp_nonce = f(req);
    if (layouts.len > 0) pg.layout_name = names.items;
    if (setup.stylesheet_href) |href| {
        const link = try std.fmt.allocPrint(a, "<link rel=\"stylesheet\" href=\"{s}\">", .{href});
        try pg.addHead(link);
    }
    pg.has_islands = ctx.defs.items.len > 0;
    for (ctx.defs.items) |d| {
        try pg.addIslandScript(d.js);
        inline for (@typeInfo(runtime.FeatureFlags).@"struct".field_names) |f| {
            if (@field(d.features, f)) @field(pg.features, f) = true;
        }
        for (d.helpers) |h| try pg.useHelper(h);
    }
    // Only for browser code that asks: finding out takes the database, which other pages may not need
    if (setup.grants_for) |f| for (pg.used_helpers.items) |h| {
        if (std.mem.eql(u8, h, "isAllowed")) pg.permissions_json = f(setup.setup_ctx, req);
    };
    const doc = try pg.renderDocument(a, html);
    return Response.htmlOwned(a, status, doc);
}

/// The development error page: what failed, escaped, and without the passwords that an address or a setting in it has.
pub fn errorPage(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>Lyn error</title><meta name=\"lyn-hmr\" content=\"/_lyn/hmr\"></head><body style=\"font-family:ui-monospace,monospace;padding:24px\"><h1>Build failed</h1><pre>");
    try node.escapeHtml(allocator, &out, try mask.secrets(arena.allocator(), .ofApp(), text));
    try out.appendSlice(allocator, "</pre><script src=\"/_lyn/lyn.js\"></script><script src=\"/_lyn/nav.js\"></script><script src=\"/_lyn/hmr.js\"></script></body></html>\n");
    return out.toOwnedSlice(allocator);
}

test "values in markup are shown as the browser shows them (DC-16)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prev = node.enterScope(arena.allocator());
    defer node.leaveScope(prev);
    try std.testing.expectEqualStrings("312", show([_]i64{ 3, 1, 2 }));
    try std.testing.expectEqualStrings("", show(false));
    try std.testing.expectEqualStrings("", show(@as(?i64, null)));
    try std.testing.expectEqualStrings("0.30000000000000004", show(@as(f64, 0.1) + @as(f64, 0.2)));
    try std.testing.expectEqualStrings("-0", show(@as(f64, -0.0)));
    try std.testing.expectEqualStrings("hi", show("hi"));
    const s: State(@TypeOf(0)) = state(0);
    try std.testing.expectEqual(@as(i64, 0), s);
    const t: []const u8 = state("x");
    try std.testing.expectEqualStrings("x", t);
}

test "a build that failed is shown to the developer at this computer alone, without the passwords in it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Build = struct {
        fn said(_: ?*anyopaque, _: std.mem.Allocator) ?[]const u8 {
            return "ui/pages/index.lynz:3:5: error: no answer from postgres://app:S3cr/et@1@db.example/shop\n    const shop = <b>;\n";
        }
        fn page(_: *Request) anyerror!Node {
            return node.text("the page");
        }
    };
    const setup: PageSetup = .{ .error_text = Build.said, .hot = true };
    for ([_]struct { []const u8, ?[]const u8, bool }{ .{ "127.0.0.1", null, true }, .{ "192.0.2.7", null, false }, .{ "127.0.0.1", "192.0.2.7", false } }) |c| {
        var req = try Request.init(a, "GET", "/");
        req.remote_ip = c[0];
        if (c[1]) |ip| try req.addHeader("X-Forwarded-For", ip);
        const res = try renderPage(&setup, "Shop", 200, Build.page, &req);
        try std.testing.expectEqual(@as(u16, 500), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "S3cr") == null and std.mem.indexOf(u8, res.body, "et@1") == null);
        for ([_][]const u8{ "Build failed", "ui/pages/index.lynz:3:5", "postgres://" ++ mask.text ++ "@db.example/shop", "const shop = &lt;b&gt;;", "/_lyn/hmr.js" }) |part|
            try std.testing.expectEqual(c[2], std.mem.indexOf(u8, res.body, part) != null);
        try std.testing.expectEqual(!c[2], std.mem.indexOf(u8, res.body, security.where_errors_are) != null);
    }
}

test "an island is its root element marked, then its state, escaped for a script element" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prev = node.enterScope(arena.allocator());
    defer node.leaveScope(prev);
    const def: IslandDef = .{ .name = "Counter", .js = "" };
    var ctx: RenderCtx = .{ .allocator = arena.allocator() };
    const prev_ctx = beginRender(&ctx);
    defer endRender(prev_ctx);
    const n = island(&def, .{ .state = .{ .msg = "</script><b>" }, .props = empty }, node.el("div", &.{}, &.{textSlot(0, "x")}));
    const html = try node.render(arena.allocator(), n);
    try std.testing.expect(std.mem.indexOf(u8, html, "<div data-pe-id=\"isl-0\" data-pe-comp=\"Counter\"><!--pe:t:0-->x<!----></div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "{\"state\":{\"msg\":\"\\u003c/script\\u003e\\u003cb\\u003e\"},\"props\":{}}") != null);
    try std.testing.expectEqual(@as(usize, 1), ctx.defs.items.len);
}

test "endpoint parameters come from the route, the query, a JSON body or a form" {
    const Address = struct { city: []const u8, zip: ?i64 = null };
    const H = struct {
        fn f(id: i64, qty: u8, memo: ?[]const u8, to: Address) !i64 {
            try std.testing.expectEqualStrings("Oslo", to.city);
            return id * qty + @as(i64, if (memo) |n| @intCast(n.len) else 0);
        }
        fn g(name: []const u8, n: i64) !i64 {
            return n + @as(i64, @intCast(name.len));
        }
    };
    const call = struct {
        fn c(comptime f: anytype, comptime names: []const []const u8, ct: []const u8, body: []const u8) !i64 {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var req = try Request.init(arena.allocator(), "POST", "/x?qty=3");
            try req.addHeader("Content-Type", ct);
            req.body = body;
            return callWithRequest(f, &req, names);
        }
    }.c;
    const names = &.{ "id", "qty", "note", "to" };
    try std.testing.expectEqual(@as(i64, 23), try call(H.f, names, "application/json", "{\"id\":7,\"qty\":99,\"note\":\"hi\",\"to\":{\"city\":\"Oslo\"}}"));
    try std.testing.expectEqual(@as(i64, 21), try call(H.f, names, "application/json; charset=utf-8", "{\"id\":7,\"city\":\"Oslo\"}"));
    try std.testing.expectError(error.MissingParam, call(H.f, names, "application/json", "{\"to\":{\"city\":\"Oslo\"}}"));
    try std.testing.expectError(error.InvalidParam, call(H.f, names, "application/json", "{\"id\":\"x\",\"city\":\"Oslo\"}"));
    try std.testing.expectError(error.InvalidJson, call(H.f, names, "application/json", "{"));
    try std.testing.expectEqual(@as(i64, 9), try call(H.g, &.{ "title", "n" }, "application/x-www-form-urlencoded", "title=a+%26b&n=5"));
    try std.testing.expectEqual(@as(i64, 7), try call(H.g, &.{ "title", "n" }, "multipart/form-data; boundary=X", "--X\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nab\r\n--X\r\nContent-Disposition: form-data; name=\"n\"\r\n\r\n5\r\n--X--\r\n"));
    try std.testing.expectError(error.MissingParam, call(H.g, &.{ "title", "n" }, "text/plain", "title=a"));
}

test "lyn.context starts with what the setup provides, and never with a private value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prev = node.enterScope(a);
    defer node.leaveScope(prev);
    var reg = context_mod.ContextRegistry.init(a);
    const give = struct {
        fn who(_: std.mem.Allocator, req: *Request) ![]const u8 {
            return req.query("name") orelse "nobody";
        }
        fn no(_: ?*anyopaque, _: []const u8, _: []const u8) bool {
            return false;
        }
    };
    try reg.provide("who", .allow, give.who);
    try reg.provide("key", .server_only, give.who);
    try reg.define(.{ .name = "guarded", .policy = .guard, .default_json = "5", .guard_fn = give.no });
    try reg.set("count", "3");
    var req = try Request.init(a, "GET", "/?name=Ada");
    var ctx: RenderCtx = .{ .allocator = a, .req = &req, .contexts = &reg };
    const outer = beginRender(&ctx);
    defer endRender(outer);
    try std.testing.expectEqualStrings("Ada", context("who", "x"));
    try std.testing.expectEqual(@as(i64, 3), context("count", 0));
    try std.testing.expectEqual(@as(i64, 9), context("unknown", 9));
    try std.testing.expectEqualStrings("x", context("key", "x"));
    try std.testing.expectEqual(@as(i64, 1), context("guarded", 1));
    try std.testing.expectEqual(@as(i64, 1), context("who", 1)); // another type
    try std.testing.expectEqualStrings("Ada", (try serverContext([]const u8, "key")).?);
    reg.strict_mode = true;
    try std.testing.expectEqual(@as(i64, 0), context("count", 0));
}
