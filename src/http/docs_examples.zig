//! The examples of docs/auth-and-middleware.md and docs/standalone.md that wire sessions into your own binary,
//! word for word between the `// --- docs:` markers, so the docs show code that compiles and works.
const std = @import("std");
const lyn = @import("../root.zig");

// --- docs: session middleware
/// What the session middleware needs: the AuthManager that made the cookies, and the Io for the clock.
const Sessions = struct {
    mgr: *lyn.auth.AuthManager,
    io: std.Io,
};

/// A middleware: `fn (ctx, req, next, next_ctx) anyerror!lyn.Response` (`lyn.middleware.MiddlewareFn`).
/// Call `next(next_ctx, req)` to go on to the route, or return a response of your own to stop there.
/// This one reads the session cookie and sets `req.user_id`, which `.auth_required`, `//lyn:auth` and guards check.
fn sessionMiddleware(ctx: ?*anyopaque, req: *lyn.Request, next: lyn.middleware.NextFn, next_ctx: ?*anyopaque) anyerror!lyn.Response {
    const s: *Sessions = @ptrCast(@alignCast(ctx.?));
    if (req.cookie("session")) |cookie| {
        const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
        // A copy in the request's arena: it lives as long as the request
        req.user_id = try s.mgr.sessionUserId(req.allocator, cookie, now);
    }
    return next(next_ctx, req);
}

fn login(ctx: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const s: *Sessions = @ptrCast(@alignCast(ctx.?));
    // ... check the password first (lyn.auth.verifyPassword) ...
    const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
    const cookie = try s.mgr.createSession(s.io, "ada", 8 * 3600, now);
    defer s.mgr.allocator.free(cookie);
    var res = try lyn.Response.redirect(req.allocator, "/secret", 303);
    try res.setCookie("session", cookie, .{ .max_age = 8 * 3600 }); // HttpOnly, SameSite=Lax; add .secure = true on HTTPS
    return res;
}

fn secret(_: ?*anyopaque, req: *lyn.Request) anyerror!lyn.Response {
    const body = try std.fmt.allocPrint(req.allocator, "secret for {s}", .{req.user_id.?});
    return lyn.Response.text(req.allocator, 200, body);
}

fn wireSessions(app: *lyn.App, sessions: *Sessions) !void {
    try app.use("Sessions", sessionMiddleware, sessions); // every request, before routing
    try app.routes.addEndpoint("POST", "/login", "login", login, sessions);
    try app.routes.add(.{ .method = "GET", .pattern = "/secret", .kind = .page, .name = "secret", .handler = secret, .auth_required = true });
}
// --- docs: end

test "docs: a session middleware sets req.user_id, so auth_required routes let the user in (DC-21)" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const key = try lyn.auth.randomSecretHex(io);
    var mgr = try lyn.auth.AuthManager.init(a, &key);
    defer mgr.deinit();
    var sessions: Sessions = .{ .mgr = &mgr, .io = io };
    var app = lyn.App.init(a);
    defer app.deinit();
    try wireSessions(&app, &sessions);

    var anon = try lyn.Request.init(a, "GET", "/secret");
    defer anon.deinit();
    var r1 = try app.handle(&anon);
    defer r1.deinit();
    try std.testing.expectEqual(@as(u16, 401), r1.status);

    var post = try lyn.Request.init(a, "POST", "/login");
    defer post.deinit();
    var r2 = try app.handle(&post);
    defer r2.deinit();
    try std.testing.expectEqual(@as(u16, 303), r2.status);
    const set_cookie = r2.getHeader("Set-Cookie").?;
    const value = set_cookie["session=".len..std.mem.indexOfScalar(u8, set_cookie, ';').?];

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var again = try lyn.Request.init(arena.allocator(), "GET", "/secret");
    const cookie_header = try std.fmt.allocPrint(arena.allocator(), "session={s}", .{value});
    try again.addHeader("Cookie", cookie_header);
    var r3 = try app.handle(&again);
    defer r3.deinit();
    try std.testing.expectEqual(@as(u16, 200), r3.status);
    try std.testing.expectEqualStrings("secret for ada", r3.body);
}
