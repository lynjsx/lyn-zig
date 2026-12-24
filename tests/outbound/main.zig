//! `outbound fakes.mjs` starts the fakes in node (skipped without node), and they start this program again: `outbound <https> <smtp> <smtps> <redis> <rediss> <plain http>
//! <folder with ca.pem and other.pem>`. Prints what went wrong and exits 1, or prints "ok".
const std = @import("std");
const lyn = @import("lyn");

const t = std.testing;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2) {
        var node = std.process.spawn(io, .{ .argv = &.{ "node", args[1], args[0] } }) catch |err| {
            if (err != error.FileNotFound) return err;
            std.debug.print("skipped: no node\n", .{});
            return;
        };
        const term = try node.wait(io);
        if (term != .exited or term.exited != 0) std.process.exit(1);
        return;
    }
    const https = try std.fmt.parseInt(u16, args[1], 10);
    const smtp = try std.fmt.parseInt(u16, args[2], 10);
    const smtps = try std.fmt.parseInt(u16, args[3], 10);
    const redis = try std.fmt.parseInt(u16, args[4], 10);
    const rediss = try std.fmt.parseInt(u16, args[5], 10);
    const http = try std.fmt.parseInt(u16, args[6], 10);
    const dir = args[7];
    lyn.running.io = io;
    lyn.running.secret = "super-secret-signing-key-0123456789abcdef";
    const base = try std.fmt.allocPrint(a, "https://localhost:{d}", .{https});
    const plain = try std.fmt.allocPrint(a, "http://localhost:{d}", .{http});
    const C = struct {
        fn url(al: std.mem.Allocator, b: []const u8, path: []const u8) ![]const u8 {
            return std.mem.concat(al, u8, &.{ b, path });
        }
    };
    const here: lyn.http.Options = .{ .allow_private = true };

    // A certificate nobody signed, one of another authority, one for another name
    try refused(lyn.http.get(a, io, try C.url(a, base, "/hello"), here));
    lyn.outbound.extra_ca_file = try C.url(a, dir, "/other.pem");
    lyn.outbound.reloadCertificates();
    try refused(lyn.http.get(a, io, try C.url(a, base, "/hello"), here));
    lyn.outbound.extra_ca_file = try C.url(a, dir, "/ca.pem");
    lyn.outbound.reloadCertificates();
    try refused(lyn.http.get(a, io, try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/hello", .{https}), here));

    var res = try lyn.http.get(a, io, try C.url(a, base, "/hello"), here);
    try t.expectEqualStrings("hello over TLS", res.body);
    try t.expectEqualStrings("yes", res.header("x-test").?);
    try t.expectError(error.PrivateAddress, lyn.http.get(a, io, try C.url(a, base, "/hello"), .{}));
    res = try lyn.http.get(a, io, try C.url(a, base, "/big"), here);
    try t.expectEqual(@as(usize, 3_000_000), res.body.len);
    try t.expectError(error.ResponseTooLarge, lyn.http.get(a, io, try C.url(a, base, "/big"), .{ .allow_private = true, .max_response = 1000 }));
    try t.expectError(error.Timeout, lyn.http.get(a, io, try C.url(a, base, "/slow"), .{ .allow_private = true, .timeout_ms = 300 }));
    const J = struct { echo: struct { n: i64 } };
    res = try lyn.http.postJson(a, io, try C.url(a, base, "/echo"), .{ .n = 5 }, here);
    try t.expectEqual(@as(i64, 5), (try res.json(J)).echo.n);

    // Redirects: not followed unless asked, the token stays with its server, never from TLS to none
    const secret: lyn.http.Options = .{ .allow_private = true, .max_redirects = 3, .headers = &.{.{ .name = "Authorization", .value = "Bearer t" }} };
    try t.expectEqual(@as(u16, 302), (try lyn.http.get(a, io, try C.url(a, base, "/to-auth"), here)).status);
    try t.expectEqualStrings("Bearer t", (try lyn.http.get(a, io, try C.url(a, base, "/to-auth"), secret)).body);
    try t.expectEqualStrings("none", (try lyn.http.get(a, io, try C.url(a, plain, "/to-tls"), secret)).body);
    try t.expectError(error.InsecureRedirect, lyn.http.get(a, io, try C.url(a, base, "/to-plain"), secret));
    try t.expectError(error.TooManyRedirects, lyn.http.get(a, io, try C.url(a, base, "/loop"), secret));

    // S3 (the fake checks the signature as S3 does)
    const s3: lyn.storage.S3Disk = .{ .endpoint = base, .region = "eu-west-1", .bucket = "files", .access_key = "AK", .secret_key = "SK" };
    try s3.put(a, io, "a b/caf\u{e9}+1.txt", "some bytes", "text/plain");
    try t.expect(try s3.exists(a, io, "a b/caf\u{e9}+1.txt"));
    try t.expectEqualStrings("some bytes", try s3.get(a, io, "a b/caf\u{e9}+1.txt"));
    const link = try s3.temporaryUrl(a, "a b/caf\u{e9}+1.txt", 60);
    try t.expectEqualStrings("some bytes", (try lyn.http.get(a, io, link, here)).body);
    try s3.delete(a, io, "a b/caf\u{e9}+1.txt");
    try t.expectError(error.NotFound, s3.get(a, io, "a b/caf\u{e9}+1.txt"));
    var wrong = s3;
    wrong.secret_key = "other";
    try t.expectError(error.AccessDenied, wrong.put(a, io, "x", "y", ""));

    // Mail APIs
    const msg: lyn.mail.Message = .{ .from = "App <app@example.com>", .to = "ada@example.com", .subject = "Hi \u{2014} you", .html_body = "<p>x</p>", .text_body = "x", .attachments = &.{.{ .filename = "a.txt", .content_type = "text/plain", .data = "attached" }} };
    inline for (.{ .resend, .postmark, .mailgun }) |kind| {
        var m = lyn.mail.Mailer.init(a, kind);
        m.api_key = "key-1";
        m.api_domain = "mg.example.com";
        m.api_url = base;
        m.send(msg) catch |err| {
            std.debug.print("{s}: {s}\n", .{ @tagName(kind), @errorName(err) });
            return err;
        };
        m.api_key = "wrong";
        try t.expectError(error.MailRejected, m.send(msg));
    }

    // SMTP: STARTTLS, TLS from the start, and a server that says it has none
    var m = lyn.mail.Mailer.init(a, .smtp);
    m.smtp = .{ .host = "localhost", .port = smtp, .username = "u", .password = "p" };
    try m.send(msg);
    m.smtp.port = smtps;
    m.smtp.tls = .implicit;
    try m.send(msg);
    m.smtp = .{ .host = "127.0.0.1", .port = smtp, .username = "u", .password = "p" };
    if (m.send(msg)) |_| return error.WrongNameAccepted else |_| {}
    m.smtp = .{ .host = "localhost", .port = redis, .tls = .starttls, .timeout_ms = 2000 };
    if (m.send(msg)) |_| return error.NotSmtpAccepted else |_| {}

    // OAuth
    var p = lyn.auth.OAuthProvider.github("client", "s3cret", "https://app.example/cb");
    p.token_url = try C.url(a, base, "/oauth/token");
    p.user_info_url = try C.url(a, base, "/oauth/user");
    var req = try lyn.Request.init(a, "GET", "/login");
    const go = try lyn.auth.oauthStart(&req, p);
    const loc = go.getHeader("Location").?;
    const st = loc[std.mem.indexOf(u8, loc, "&state=").? + 7 ..][0..64];
    const challenge = loc[std.mem.indexOf(u8, loc, "&code_challenge=").? + 16 ..][0..43];
    const ck = req.out_cookies.items[0];
    var back = try lyn.Request.init(a, "GET", try std.fmt.allocPrint(a, "/cb?code=good-{s}&state={s}", .{ challenge, st }));
    try back.addHeader("Cookie", ck[0..std.mem.indexOfScalar(u8, ck, ';').?]);
    const who = try lyn.auth.oauthFinish(&back, p);
    try t.expectEqualStrings("583231", who.id);
    try t.expectEqualStrings("checked@example.com", who.email);
    try t.expect(who.email_verified);

    // Redis
    for ([_]lyn.cache.RedisCache{
        .{ .io = io, .host = "localhost", .port = redis, .password = "pw", .db = 2, .prefix = "app:" },
        .{ .io = io, .host = "localhost", .port = rediss, .password = "pw", .tls = true, .prefix = "tls:" },
    }) |r| {
        var c: lyn.cache.Cache = .{ .allocator = a, .store = .{ .redis = r } };
        try t.expect(try c.get(a, "k") == null);
        try c.put("k", "v\r\nw", 60);
        try t.expectEqualStrings("v\r\nw", (try c.get(a, "k")).?);
        try t.expectEqual(@as(i64, 3), try c.increment("n", 3, null));
        try t.expectEqual(@as(i64, 5), try c.increment("n", 2, 60));
        try c.forget("k");
        try t.expect(try c.get(a, "k") == null);
        // Forgetting everything is forgetting what is under this prefix, which is no pattern
        for ([_][]const u8{ "a*p:", "a?p:", "[at]*", "app:" }) |prefix| {
            var other = r;
            other.prefix = prefix;
            var o: lyn.cache.Cache = .{ .allocator = a, .store = .{ .redis = other } };
            try c.put("k", "mine", 60);
            try o.put("k", "other", 60);
            try o.flush();
            try t.expect(try o.get(a, "k") == null);
            try t.expectEqual(std.mem.eql(u8, prefix, r.prefix), try c.get(a, "k") == null);
        }
        var shared = r;
        shared.prefix = "";
        try t.expectError(error.SharedCache, shared.flush(a));
        var bad = r;
        bad.password = "nope";
        try t.expectError(error.RedisError, bad.get(a, "k"));
    }
    std.debug.print("ok\n", .{});
}

fn refused(r: anytype) !void {
    if (r) |_| return error.BadCertificateAccepted else |_| {}
}
