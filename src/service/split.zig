//! An app in more than one process: the functions marked `//lyn:service billing` run in processes started with
//! `--service billing`, and the app's main process, which knows their addresses from `LYN_SPLIT_SERVICES`, hands their
//! calls on. The main process checks who may call what; a service process only answers calls signed with
//! `INTERNAL_SERVICE_KEY`, each once.
const std = @import("std");
const mesh_mod = @import("mesh.zig");
const rpc_mod = @import("../http/rpc.zig");
const client = @import("../http/client.zig");
const running = @import("../core/running.zig");
const app_mod = @import("../http/app.zig");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

const path = "/_lyn/rpc";
const token_header = "x-lyn-service-token";
const max_answer = 32 * 1024 * 1024;

pub const Split = struct {
    mesh: mesh_mod.Mesh,
    replay: mesh_mod.ReplayCache,
    app: *app_mod.App,
    timeout_ms: u32 = 30_000,

    pub fn init(allocator: std.mem.Allocator, app: *app_mod.App, key: []const u8) !Split {
        return .{ .mesh = try .init(allocator, key), .replay = .init(allocator), .app = app };
    }

    pub fn deinit(self: *Split) void {
        self.mesh.deinit();
        self.replay.deinit();
    }

    /// Puts this process in its place: the one that runs `service`, or the main one, which hands on the calls of the
    /// services in `spec` (`billing=http://127.0.0.1:8081,http://127.0.0.1:8082;search=...`). Keep it at one address.
    pub fn attach(self: *Split, service: ?[]const u8, spec: ?[]const u8) !void {
        if (service) |name| {
            try self.mesh.setSelf(name);
            self.app.service = .{ .handler = serve, .ctx = self };
            return;
        }
        try self.mesh.loadFromSplitSpec(spec orelse return);
        for (self.mesh.services.values()) |*s| for (s.urls.items) |u| {
            const parsed = try client.Url.parse(self.mesh.allocator, u);
            if (parsed.target.len > 1) return error.InvalidServiceUrl;
        };
        self.app.rpc.setServiceForwarder(forward, self);
    }

    fn forward(raw: ?*anyopaque, a: std.mem.Allocator, service: []const u8, fn_name: []const u8, req: *const Request, args: std.json.Value) anyerror!?Response {
        const self: *Split = @ptrCast(@alignCast(raw.?));
        const ep = self.mesh.services.getPtr(service) orelse return null; // not split off: it runs here
        const io = running.io orelse return error.NoIo;
        const body = try std.json.Stringify.valueAlloc(a, .{ .@"fn" = fn_name, .args = args }, .{});
        defer a.free(body);
        // The user's id goes encoded: it may hold a character that separates the fields of a token
        const enc = std.base64.url_safe_no_pad.Encoder;
        const uid = req.user_id orelse "";
        if (uid.len > 180) return error.InvalidClaim;
        var user_buf: [250]u8 = undefined;
        user_buf[0] = if (req.user_id != null) 'u' else '-';
        const user = user_buf[0 .. 1 + enc.encode(user_buf[1..], uid).len];
        for (0..ep.urls.items.len) |_| {
            const base = ep.nextUrl().?;
            const url = try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, base, "/"), path });
            defer a.free(url);
            // A token is good for one request, so each process that is tried gets its own
            const token = try mesh_mod.ServiceAuth.issue(a, io, self.mesh.internal_key, service, user, "POST", path, body, 60, running.secondsOf(io));
            defer a.free(token);
            var reached = false;
            var res = client.request(a, io, url, .{
                .method = "POST",
                .body = body,
                .headers = &.{ .{ .name = "Content-Type", .value = "application/json" }, .{ .name = token_header, .value = token }, .{ .name = "X-Lyn-Hops", .value = "1" } },
                .allow_private = true,
                .timeout_ms = self.timeout_ms,
                .max_response = max_answer,
                .reached = &reached,
            }) catch |err| {
                std.log.warn("service {s} at {s}: {s}", .{ service, base, @errorName(err) });
                // Only a call that never arrived may be made again: the other one may have charged the card
                if (!reached) continue;
                return try unavailable(a);
            };
            defer res.deinit();
            // The service, asked from this computer, says what went wrong. What the app itself says is JSON
            if (res.status == 500 and !self.app.showsErrorsTo(req) and std.mem.startsWith(u8, res.header("content-type") orelse "", "text/plain"))
                return try Response.text(a, 500, "Internal Server Error");
            var out = Response.init(a, res.status);
            errdefer out.deinit();
            try out.setHeader("Content-Type", res.header("content-type") orelse "application/json; charset=utf-8");
            for (res.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) try out.addHeader("Set-Cookie", h.value);
            out.setBodyOwned(try a.dupe(u8, res.body));
            return out;
        }
        return try unavailable(a);
    }

    fn unavailable(a: std.mem.Allocator) !Response {
        return Response.jsonRaw(a, 502, "{\"error\":\"This part of the app can't be reached right now\"}");
    }

    /// Everything a service process answers: signed calls of its own functions.
    fn serve(raw: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *Split = @ptrCast(@alignCast(raw.?));
        const a = req.allocator;
        const me = self.mesh.self_service.?;
        if (!std.mem.eql(u8, req.path, path) or !std.ascii.eqlIgnoreCase(req.method, "POST")) return Response.jsonRaw(a, 404, "{\"error\":\"Not found\"}");
        _ = mesh_mod.Mesh.checkHopCount(req.header("x-lyn-hops")) catch return Response.jsonRaw(a, 508, "{\"error\":\"Loop Detected\"}");
        if (req.body.len > self.app.rpc.max_body_bytes + 64 * 1024) return Response.jsonRaw(a, 413, "{\"error\":\"RPC payload too large\"}");
        const now = self.app.currentEpochSec();
        const claims = mesh_mod.ServiceAuth.verify(self.mesh.internal_key, req.header(token_header) orelse "", "POST", path, req.body, now, &self.replay) orelse
            return Response.jsonRaw(a, 401, "{\"error\":\"Unauthorized\"}");
        if (!std.mem.eql(u8, claims.service, me)) return Response.jsonRaw(a, 401, "{\"error\":\"Unauthorized\"}");
        if (claims.user_id[0] == 'u') {
            const dec = std.base64.url_safe_no_pad.Decoder;
            const uid = try a.alloc(u8, try dec.calcSizeForSlice(claims.user_id[1..]));
            errdefer a.free(uid);
            try dec.decode(uid, claims.user_id[1..]);
            req.owned_user_id = uid;
            req.user_id = uid;
        }
        var parsed = req.parseJsonBody(a) catch return Response.jsonRaw(a, 400, "{\"error\":\"Invalid JSON RPC body\"}");
        defer parsed.deinit();
        if (parsed.value != .object) return Response.jsonRaw(a, 400, "{\"error\":\"RPC body must be a JSON object\"}");
        const name = parsed.value.object.get("fn") orelse .null;
        const args = parsed.value.object.get("args") orelse .null;
        if (name != .string or args != .array) return Response.jsonRaw(a, 400, "{\"error\":\"Invalid call\"}");
        const entry = self.app.rpc.get(name.string) orelse return Response.jsonRaw(a, 404, "{\"error\":\"Unknown server function\"}");
        if (entry.admin_only or !std.mem.eql(u8, entry.service_name orelse "", me)) return Response.jsonRaw(a, 404, "{\"error\":\"Unknown server function\"}");
        return rpc_mod.ServerRegistry.runHere(entry, req, args);
    }
};

test "a service process only answers signed calls of its own functions" {
    const t = std.testing;
    const a = t.allocator;
    const key = "mesh-secret-0123456789abcdef0123456789";
    var app = app_mod.App.init(a);
    defer app.deinit();
    const F = struct {
        fn who(_: ?*anyopaque, al: std.mem.Allocator, req: *Request, _: std.json.Value) anyerror!rpc_mod.RpcResult {
            return rpc_mod.okValue(al, req.user_id);
        }
        fn ask(ap: *app_mod.App, token: ?[]const u8, body: []const u8, want: u16, text: []const u8) !void {
            var req = try Request.init(t.allocator, "POST", path);
            defer req.deinit();
            req.body = body;
            try req.addHeader("X-Lyn-Rpc", "1");
            try req.addHeader("Content-Type", "application/json");
            if (token) |k| try req.addHeader("X-Lyn-Service-Token", k);
            var res = try ap.handle(&req);
            defer res.deinit();
            try t.expectEqual(want, res.status);
            try t.expect(std.mem.indexOf(u8, res.body, text) != null);
        }
    };
    try app.rpc.register(.{ .name = "charge", .handler = F.who, .service_name = "billing", .auth_required = true });
    try app.rpc.register(.{ .name = "open", .handler = F.who });
    var split = try Split.init(a, &app, key);
    defer split.deinit();
    try split.attach("billing", null);
    const now = app.currentEpochSec();
    const body = "{\"fn\":\"charge\",\"args\":[]}";
    const T = struct {
        fn token(k: []const u8, service: []const u8, b: []const u8, n: i64) ![]u8 {
            return mesh_mod.ServiceAuth.issue(t.allocator, t.io, k, service, "uYTpi", "POST", path, b, 60, n);
        }
    };
    try F.ask(&app, null, body, 401, "Unauthorized");
    const good = try T.token(key, "billing", body, now);
    defer a.free(good);
    try F.ask(&app, good, "{\"fn\":\"charge\",\"args\":[1]}", 401, "Unauthorized");
    try F.ask(&app, good, body, 200, "\"a:b\"");
    try F.ask(&app, good, body, 401, "Unauthorized"); // once
    const other = try T.token(key, "search", body, now);
    defer a.free(other);
    try F.ask(&app, other, body, 401, "Unauthorized");
    const forged = try T.token("another-secret-0123456789abcdef01234", "billing", body, now);
    defer a.free(forged);
    try F.ask(&app, forged, body, 401, "Unauthorized");
    const open_body = "{\"fn\":\"open\",\"args\":[]}";
    const mine = try T.token(key, "billing", open_body, now);
    defer a.free(mine);
    try F.ask(&app, mine, open_body, 404, "Unknown server function");
}
