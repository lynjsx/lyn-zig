//! Random and mutated input for every parser that reads what others send: none may panic, read out of bounds, leak or
//! loop. The seed is fixed, so a failure repeats. A longer run: `zig build fuzz -Doptimize=ReleaseSafe -Dfuzz-rounds=200000`.
const std = @import("std");
const lyn = @import("lyn");
const options = @import("fuzz_options");

const allocator = std.testing.allocator;

const Target = struct {
    name: []const u8,
    seeds: []const []const u8,
    run: *const fn (input: []const u8) anyerror!void,
};

const targets = [_]Target{
    .{ .name = "http head", .run = httpHead, .seeds = &.{
        "GET /a?b=c HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nCookie: a=b; c=\"d\"\r\n\r\n",
        "POST /x HTTP/1.1\r\nHost: [::1]:80\r\nTransfer-Encoding: chunked\r\n\r\n",
    } },
    .{ .name = "chunked body", .run = chunkedBody, .seeds = &.{
        "5\r\nhello\r\n0\r\n\r\n",
        "a;x=y\r\n0123456789\r\nffffffff\r\nz\r\n0\r\nTrailer: v\r\n\r\n",
    } },
    .{ .name = "target and cookies", .run = targetAndCookies, .seeds = &.{
        "/p?a=%41%zz&b[]=+%2&c=%u0041&=&&x",
        "a=b; c=\"d%22\"; =x; __Host-s=1;;",
    } },
    .{ .name = "multipart", .run = multipart, .seeds = &.{
        "--B\r\nContent-Disposition: form-data; name=\"a\"; filename=\"x.png\"\r\nContent-Type: image/png\r\n\r\n\x89PNG\r\n--B\r\nContent-Disposition: form-data; name=\"t\"\r\n\r\nv\r\n--B--\r\n",
        "--B\r\n\r\n--B--",
    } },
    .{ .name = "json body and rpc", .run = jsonBody, .seeds = &.{
        "{\"fn\":\"add\",\"args\":[1,-9223372036854775808,1e999,\"\\ud800\",{\"a\":[null,true]}]}",
        "[[[[{\"a\":1,\"a\":2}]]]]",
    } },
    .{ .name = "csv", .run = csv, .seeds = &.{ "a,\"b \"\"c\"\"\",\r\n\"x\ny\",2\n", ",,\r\r\n\"" } },
    .{ .name = "signed values", .run = signedValues, .seeds = &.{
        "u1:1000:99999999999.0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "pbkdf2_sha256$1$73616c74$00",
        "a:b:c:d.e",
    } },
    .{ .name = "client address", .run = clientAddress, .seeds = &.{ "203.0.113.9, 10.0.0.1", "2001:db8::1%en0", "::ffff:1.2.3.4", "[::1]:8080" } },
    .{ .name = "smtp replies", .run = smtpReplies, .seeds = &.{
        "220 hi\r\n250-a\r\n250 b\r\n250 ok\r\n250 ok\r\n354 go\r\n250 done\r\n221 bye\r\n",
        "250-\r\n2\r\n99999999999 x\r\n",
    } },
    .{ .name = "mail address", .run = mailAddress, .seeds = &.{ "\"Doe, J\" <j@example.com>", "<>", "a@b <" } },
    .{ .name = "env file", .run = envFile, .seeds = &.{ "A=1\nexport B=\"x\\n${A}\"\n# c\nC='q' # d\n", "=\nA\nA=\"\\" } },
    .{ .name = "urls and css", .run = urlsAndCss, .seeds = &.{ "java\tscript:alert(1)", "/a.png 1x, data:text/html,x 2x", "red;}\\", "//evil/\\x" } },
    .{ .name = "lynz source", .run = lynzSource, .seeds = &.{
        "//lyn:route GET /x\n//lyn:auth admin\npub fn Page() lyn.Node {\n    var n = lyn.state(0);\n    return (<main class=\"a\" {...p}><b onClick={() => n += 1}>{n}</b><><i/></></main>);\n}\n",
        "pub fn f(a: u8) ![]const u8 { return \"}\"; }\n//lyn:ratelimit 1 2 key=\"\\",
    } },
    .{ .name = "lynz component bodies", .run = componentBodies, .seeds = &.{
        @embedFile("lynz/app/ui/pages/if/forms.lynz"),
        @embedFile("lynz/app/ui/pages/if/markup.lynz"),
        @embedFile("lynz/app/ui/pages/if/returns.lynz"),
        @embedFile("lynz/app/ui/pages/if/held.lynz"),
        @embedFile("lynz/app/ui/pages/if/twice.lynz"),
        "pub fn P(a: ?i64) !lyn.Node {\n    var n = lyn.state(0);\n    const v = a orelse return (<p>{n}</p>);\n    for (0..3) |i| { if (i == n) return error.X; }\n    const s = b: { while (n > v) : (n -= 1) { break :b \"x\"; } };\n    return if (n > 0) <b permission=\"k\" onClick={() => n = v}>{s}</b> else <i/>;\n}\n",
    } },
    .{ .name = "language server", .run = languageServer, .seeds = &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/hover\",\"params\":{\"textDocument\":{\"uri\":\"file:///a\"},\"position\":{\"line\":0,\"character\":4}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///a\",\"text\":\"<b/>\"}}}",
        "{\"id\":1,\"method\":\"initialize\"}",
    } },
};

fn httpHead(input: []const u8) !void {
    _ = lyn.wire.checkHead(input) catch return;
}

fn chunkedBody(input: []const u8) !void {
    var r = std.Io.Reader.fixed(input);
    const body = lyn.wire.readBody(allocator, &r, .{ .chunked = true }, 4096, .{}) catch return;
    defer allocator.free(body);
    try std.testing.expect(body.len <= 4096);
}

fn targetAndCookies(input: []const u8) !void {
    var req = lyn.request.Request.init(allocator, "GET", input) catch return;
    defer req.deinit();
    req.addHeader("Cookie", input) catch {};
    _ = req.cookie("a");
    _ = req.queryInt("a", 1);
    const decoded = try lyn.request.urlDecode(allocator, input);
    allocator.free(decoded);
}

fn multipart(input: []const u8) !void {
    var req = try lyn.request.Request.init(allocator, "POST", "/");
    defer req.deinit();
    try req.addHeader("Content-Type", "multipart/form-data; boundary=B");
    req.body = input;
    var form = req.parseMultipart(allocator) catch return;
    defer form.deinit();
    for (form.files.items) |f| {
        const name = try f.safeFilename(allocator);
        defer allocator.free(name);
        try std.testing.expect(std.mem.indexOfAny(u8, name, "/\\\x00") == null);
        _ = f.sniffedMime();
    }
}

fn echo(_: ?*anyopaque, a: std.mem.Allocator, _: *lyn.request.Request, args: std.json.Value) anyerror!lyn.rpc.RpcResult {
    const In = struct { a: i32, b: ?u64, c: ?f64, d: ?[]const u8 };
    _ = lyn.rpc.decodeArgs(In, args) catch return .{ .err = .{ .status = 422, .message = "no" } };
    return .{ .ok_json = try a.dupe(u8, "1") };
}

fn jsonBody(input: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator); // as the server: one per request
    defer arena.deinit();
    var reg = lyn.rpc.ServerRegistry.init(allocator);
    defer reg.deinit();
    try reg.register(.{ .name = "add", .handler = echo });
    var req = try lyn.request.Request.init(arena.allocator(), "POST", "/_lyn/rpc");
    try req.addHeader("X-Lyn-Rpc", "1");
    req.body = input;
    var res = try reg.handleHttp(&req, &.{}, 1000);
    defer res.deinit();
    try std.testing.expect(res.status < 500);
}

fn csv(input: []const u8) !void {
    var rows = lyn.admin.parseCsv(allocator, input) catch return;
    defer {
        for (rows.items) |*r| {
            for (r.items) |c| allocator.free(c);
            r.deinit(allocator);
        }
        rows.deinit(allocator);
    }
}

fn signedValues(input: []const u8) !void {
    var mgr = try lyn.auth.AuthManager.init(allocator, "0123456789abcdef0123456789abcdef");
    defer mgr.deinit();
    try std.testing.expect(mgr.verifyToken(input, 1000) == null);
    try std.testing.expect(mgr.lookupSession(input, 1000) == null);
    try std.testing.expect(lyn.auth.verifyHmac("0123456789abcdef0123456789abcdef", "d", input) == null);
    // Not with the iteration count of the input: that alone can take seconds
    if (std.mem.indexOfScalar(u8, input, '$') == null) try std.testing.expect(!lyn.auth.verifyPassword("x", input));
    _ = lyn.service.Mesh.checkHopCount(input) catch {};
}

fn clientAddress(input: []const u8) !void {
    const ip = lyn.security.clientIpFromForwarded("10.0.0.1", input, &.{"10."});
    var buf: [lyn.security.rate_key_len]u8 = undefined;
    _ = lyn.security.rateLimitAddress(&buf, ip);
    _ = lyn.security.hostWithoutPort(input);
    _ = lyn.security.isLoopbackHost(input);
    _ = lyn.request.isLoopbackAddress(input);
    var req = try lyn.request.Request.init(allocator, "GET", "/");
    defer req.deinit();
    req.remote_ip = "127.0.0.1";
    for ([_][]const u8{ "X-Forwarded-For", "Forwarded", "X-Forwarded-Host", "Host" }) |name| try req.addHeader(name, input);
    _ = lyn.security.isDevRequestAllowed(&req);
}

const test_message: lyn.mail.Message = .{ .from = "a@example.com", .to = "b@example.com", .subject = "s", .html_body = "h", .text_body = "t" };

fn smtpReplies(input: []const u8) !void {
    var r = std.Io.Reader.fixed(input);
    var w: std.Io.Writer.Allocating = .init(allocator);
    defer w.deinit();
    lyn.mail.smtpDialog(allocator, &r, &w.writer, .{}, test_message, "body", false) catch {};
}

fn mailAddress(input: []const u8) !void {
    const addr = lyn.mail.envelopeAddress(input) catch return;
    try std.testing.expect(std.mem.indexOfAny(u8, addr, "<>\r\n ,;") == null);
}

fn envFile(input: []const u8) !void {
    var env = lyn.env.Env.init(allocator);
    defer env.deinit();
    env.parse(input) catch {};
}

fn urlsAndCss(input: []const u8) !void {
    const url = try lyn.node.safeUrlFor(allocator, input, "href");
    defer allocator.free(url);
    const set = try lyn.node.safeUrlFor(allocator, input, "srcset");
    defer allocator.free(set);
    _ = lyn.security.isLocalRedirect(input);
    const html = try lyn.node.render(allocator, lyn.node.el("a", &.{
        .{ .name = "href", .value = .{ .string = input } },
        lyn.node.Attr.styles(&.{.{ .key = "color", .value = input }}),
    }, &.{lyn.node.text(input)}));
    defer allocator.free(html);
    // Whatever the input, the only tag is ours
    try std.testing.expectEqual(@as(usize, 2), std.mem.countScalar(u8, html, '<'));
}

fn lynzSource(input: []const u8) !void {
    var c = try lyn.compiler.compileSource(allocator, input, "fuzz.lynz");
    c.deinit();
}

fn componentBodies(input: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    _ = try lyn.codegen.generate(arena.allocator(), &.{.{ .path = "fuzz.lynz", .rel = "fuzz.lynz", .src = input }});
}

fn languageServer(input: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var srv = lyn.lsp.LspServer.init(allocator);
    defer srv.deinit();
    _ = srv.handleMessage(arena.allocator(), input) catch {};
}

const tokens = [_][]const u8{
    "\r\n",   "\r\n\r\n", "\x00", "\"", "'", "\\", "%",                   "%0",                   ";",                    ":",        "=",     "--B",  "--B--", "{",            "}",        "[", "]",  "<",  ">", "</", "/>", "<>", "...", "(", ")",
    "//lyn:", "$",        "@",    ",",  "-", "0",  "9223372036854775807", "-9223372036854775808", "18446744073709551616", "ffffffff", "1e999", "null", "\xff",  "\xed\xa0\x80", "\u{2028}", " ", "\t", "\n",
};

fn mutate(rnd: std.Random, seeds: []const []const u8, buf: []u8) []u8 {
    var len: usize = 0;
    if (rnd.uintLessThan(u8, 16) == 0) {
        len = rnd.uintLessThan(usize, 64);
        rnd.bytes(buf[0..len]);
        return buf[0..len];
    }
    const seed = seeds[rnd.uintLessThan(usize, seeds.len)];
    @memcpy(buf[0..seed.len], seed);
    len = seed.len;
    for (0..rnd.uintLessThan(usize, 8)) |_| {
        const at = rnd.uintAtMost(usize, len);
        switch (rnd.uintLessThan(u8, 5)) {
            0 => if (at < len) {
                buf[at] = rnd.int(u8);
            },
            1 => len = at, // cut off
            2 => { // remove a piece
                const n = @min(len - at, rnd.uintLessThan(usize, 12));
                std.mem.copyForwards(u8, buf[at .. len - n], buf[at + n .. len]);
                len -= n;
            },
            else => { // insert a token, or a piece of the input again
                const from = rnd.uintAtMost(usize, len);
                var piece: [32]u8 = undefined;
                const src = if (rnd.boolean()) tokens[rnd.uintLessThan(usize, tokens.len)] else buf[from..@min(len, from + 32)];
                const n = @min(src.len, piece.len);
                @memcpy(piece[0..n], src[0..n]);
                if (len + n > buf.len) continue;
                std.mem.copyBackwards(u8, buf[at + n .. len + n], buf[at..len]);
                @memcpy(buf[at..][0..n], piece[0..n]);
                len += n;
            },
        }
    }
    return buf[0..len];
}

test "parsers survive random and mutated input" {
    for (targets) |t| {
        var prng = std.Random.DefaultPrng.init(0x6c796e);
        var buf: [16384]u8 = undefined;
        for (t.seeds) |seed| try t.run(seed);
        for (0..options.rounds) |round| {
            const input = mutate(prng.random(), t.seeds, &buf);
            errdefer std.debug.print("{s}, round {d}: \"{f}\"\n", .{ t.name, round, std.ascii.hexEscape(input, .lower) });
            try t.run(input);
        }
    }
}
