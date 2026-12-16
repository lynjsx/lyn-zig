//! Native multi-threaded HTTP/1.1 TCP Server powered by Zig 0.17 `std.Io.net` + `std.http.Server`.
const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const App = @import("app.zig").App;
const security = @import("security.zig");

pub const ListenOptions = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    /// Hard cap on any request body (H-06). The per-path limit from `App.bodyLimitFor` applies when smaller:
    /// `app.rpc.max_body_bytes` (1 MiB) for `/_lyn/rpc`, `app.max_upload_bytes` (10 MiB) for everything else.
    max_body_bytes: usize = 32 * 1024 * 1024,
    /// Maximum concurrent connections (one thread each); more are refused with 503.
    max_connections: u32 = 512,
};

pub const HttpServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *App,
    opts: ListenOptions,
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    active_connections: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The port actually bound (useful with `port = 0`); 0 until listening.
    bound_port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, app: *App, opts: ListenOptions) HttpServer {
        app.io = io;
        return .{
            .allocator = allocator,
            .io = io,
            .app = app,
            .opts = opts,
        };
    }

    pub fn stop(self: *HttpServer) void {
        self.stop_flag.store(true, .release);
    }

    /// Starts accepting TCP connections and dispatching HTTP requests to `self.app`.
    pub fn listenAndServe(self: *HttpServer) !void {
        const addr = try std.Io.net.IpAddress.parse(self.opts.host, self.opts.port);
        var tcp_server = try addr.listen(self.io, .{ .reuse_address = true });
        defer tcp_server.deinit(self.io);
        self.bound_port.store(tcp_server.socket.address.getPort(), .release);

        while (!self.stop_flag.load(.acquire)) {
            const stream = tcp_server.accept(self.io) catch |err| {
                if (self.stop_flag.load(.acquire)) break;
                std.log.err("HTTP accept error: {s}", .{@errorName(err)});
                continue;
            };
            // Bounded number of connection threads (H-06): each may hold a request body in memory.
            if (self.active_connections.fetchAdd(1, .acq_rel) >= self.opts.max_connections) {
                _ = self.active_connections.fetchSub(1, .acq_rel);
                refuseBusy(self.io, stream);
                continue;
            }
            // Spawn connection worker thread so concurrent SSE/API/page requests never block each other
            const thread = std.Thread.spawn(.{}, handleConnection, .{ self, stream }) catch {
                self.serveStream(stream);
                _ = self.active_connections.fetchSub(1, .acq_rel);
                continue;
            };
            thread.detach();
        }
    }

    fn handleConnection(self: *HttpServer, stream: std.Io.net.Stream) void {
        defer _ = self.active_connections.fetchSub(1, .acq_rel);
        self.serveStream(stream);
    }

    fn refuseBusy(io: std.Io, stream: std.Io.net.Stream) void {
        defer stream.close(io);
        var wbuf: [256]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        w.interface.writeAll("HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch return;
        w.interface.flush() catch {};
    }

    fn serveStream(self: *HttpServer, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);

        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [16 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);

        var http_server = std.http.Server.init(&reader.interface, &writer.interface);

        var arena_inst = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_inst.deinit();

        while (!self.stop_flag.load(.acquire)) {
            _ = arena_inst.reset(.retain_capacity);
            const arena = arena_inst.allocator();

            var http_req = http_server.receiveHead() catch break;
            const method_str = @tagName(http_req.head.method);
            // Copy target and headers into the per-request arena BEFORE reading the body,
            // because Zig's std.http.Server body reader reuses `read_buf` and overwrites head slices!
            const target_copy = arena.dupe(u8, http_req.head.target) catch break;

            var req = Request.init(arena, method_str, target_copy) catch break;
            req.remote_ip = formatRemoteIp(arena, stream.socket.address) catch "127.0.0.1";

            var hit = http_req.iterateHeaders();
            while (hit.next()) |h| {
                const name_copy = arena.dupe(u8, h.name) catch continue;
                const val_copy = arena.dupe(u8, h.value) catch continue;
                req.addHeader(name_copy, val_copy) catch {};
            }

            // Long-lived live SSE push stream for HMR (Accept: text/event-stream on GET /_lyn/hmr).
            // Same local-dev gate as Studio (H-01); refused requests fall through to the HMR handler's 403.
            if (self.app.hmr_stream) |hs| {
                if (std.ascii.eqlIgnoreCase(req.method, "GET") and std.mem.eql(u8, req.path, hs.prefix) and
                    security.isDevRequestAllowed(&req))
                {
                    const wants_sse = if (req.header("accept")) |acc|
                        std.mem.indexOf(u8, acc, "text/event-stream") != null
                    else
                        false;
                    if (wants_sse) {
                        hs.stream_fn(hs.ctx, self.io, &http_req) catch {};
                        break;
                    }
                }
            }

            // Read the request body, refusing it with 413 before buffering when it is over the limit for its path
            // (H-06). Over-limit chunked bodies are cut off at the limit and refused the same way.
            var too_large = false;
            if (http_req.head.content_length != null or http_req.head.transfer_encoding != .none) {
                const limit = @min(self.opts.max_body_bytes, self.app.bodyLimitFor(req.path));
                if (http_req.head.content_length) |cl| {
                    if (cl > limit) too_large = true;
                }
                if (!too_large) {
                    var body_buf: [8192]u8 = undefined;
                    if (http_req.readerExpectContinue(&body_buf)) |body_reader| {
                        if (body_reader.allocRemaining(arena, .limited(limit))) |body_bytes| {
                            req.body = body_bytes;
                        } else |err| switch (err) {
                            error.StreamTooLong => too_large = true,
                            else => break,
                        }
                    } else |_| break;
                }
            }

            var res = if (too_large)
                (Response.jsonRaw(arena, 413, "{\"error\":\"Payload Too Large\"}") catch break)
            else
                self.app.handle(&req) catch |err| blk: {
                    // Error names only in development (H-02); production gets a generic body and the error is logged.
                    std.log.err("{s} {s}: {s}", .{ req.method, req.path, @errorName(err) });
                    const msg = if (self.app.showErrorDetails())
                        std.fmt.allocPrint(arena, "Internal Server Error: {s}", .{@errorName(err)}) catch "Internal Server Error"
                    else
                        "Internal Server Error";
                    break :blk Response.text(arena, 500, msg) catch break;
                };
            defer res.deinit();

            var extra_headers: std.ArrayList(std.http.Header) = .empty;
            for (res.headers.items) |h| {
                // Last line of defence against response splitting (H-08): Response refuses CR/LF/NUL already;
                // a header that still has one is dropped rather than written (or asserted on by std.http).
                if (!security.isToken(h.name) or !security.isSafeHeaderValue(h.value)) continue;
                extra_headers.append(arena, .{ .name = h.name, .value = h.value }) catch {};
            }

            const status_enum: std.http.Status = @enumFromInt(res.status);
            const keep_alive = http_req.head.keep_alive and !too_large;
            http_req.respond(res.body, .{
                .status = status_enum,
                .keep_alive = keep_alive,
                .extra_headers = extra_headers.items,
            }) catch break;

            if (!keep_alive) break;
        }
    }
};

/// Formats the socket peer address (H-01/H-12). IPv4-mapped IPv6 (`::ffff:a.b.c.d`) is shown as IPv4 so the
/// loopback check and rate-limit keys see the real client; other IPv6 peers keep their own address.
pub fn formatRemoteIp(allocator: std.mem.Allocator, addr: std.Io.net.IpAddress) ![]u8 {
    return switch (addr) {
        .ip4 => |ip4| std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{
            ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3],
        }),
        .ip6 => |ip6| blk: {
            const b = ip6.bytes;
            const mapped_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
            if (std.mem.eql(u8, b[0..12], &mapped_prefix)) {
                break :blk std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{ b[12], b[13], b[14], b[15] });
            }
            const loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
            if (std.mem.eql(u8, &b, &loopback)) break :blk allocator.dupe(u8, "::1");
            var groups: [8]u16 = undefined;
            for (&groups, 0..) |*g, gi| g.* = (@as(u16, b[gi * 2]) << 8) | b[gi * 2 + 1];
            break :blk std.fmt.allocPrint(allocator, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
                groups[0], groups[1], groups[2], groups[3], groups[4], groups[5], groups[6], groups[7],
            });
        },
    };
}

test "http server initializes cleanly" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var srv = HttpServer.init(std.testing.allocator, std.testing.io, &app, .{ .port = 0 });
    srv.stop();
    try std.testing.expect(srv.stop_flag.load(.acquire));
}

test "formatRemoteIp keeps IPv6 peers distinct and maps IPv4-mapped addresses (H-01/H-12)" {
    const a = std.testing.allocator;
    const isLoopback = @import("request.zig").isLoopbackAddress;
    const remote = try formatRemoteIp(a, try std.Io.net.IpAddress.parse("2001:db8::7", 443));
    defer a.free(remote);
    try std.testing.expectEqualStrings("2001:db8:0:0:0:0:0:7", remote);
    try std.testing.expect(!isLoopback(remote));

    const mapped = try formatRemoteIp(a, try std.Io.net.IpAddress.parse("::ffff:203.0.113.9", 443));
    defer a.free(mapped);
    try std.testing.expectEqualStrings("203.0.113.9", mapped);
    try std.testing.expect(!isLoopback(mapped));

    const lo = try formatRemoteIp(a, try std.Io.net.IpAddress.parse("::1", 443));
    defer a.free(lo);
    try std.testing.expect(isLoopback(lo));
    const mapped_lo = try formatRemoteIp(a, try std.Io.net.IpAddress.parse("::ffff:127.0.0.1", 443));
    defer a.free(mapped_lo);
    try std.testing.expect(isLoopback(mapped_lo));
}

fn testRoundTrip(io: std.Io, port: u16, request: []const u8, out: []u8) ![]const u8 {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    if (request.len > 0) {
        var wbuf: [1024]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(request);
        try w.interface.flush();
    }
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    const n = try r.interface.readSliceShort(out);
    return out[0..n];
}

test "bodies over the limit get 413 before they are read; connections are capped (H-06)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var app = App.init(allocator);
    defer app.deinit();
    var srv = HttpServer.init(allocator, io, &app, .{ .host = "127.0.0.1", .port = 0, .max_body_bytes = 1024 });
    const t = try std.Thread.spawn(.{}, struct {
        fn run(s: *HttpServer) void {
            s.listenAndServe() catch {};
        }
    }.run, .{&srv});
    var waited: usize = 0;
    while (srv.bound_port.load(.acquire) == 0 and waited < 500) : (waited += 1) {
        std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(10), .clock = .awake }, io) catch {};
    }
    const port = srv.bound_port.load(.acquire);
    try std.testing.expect(port != 0);

    var buf: [2048]u8 = undefined;
    // Declares 10 MB and sends nothing: answered at once with 413 (it used to wait for and buffer the body)
    const big = try testRoundTrip(io, port, "POST /x HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 10000000\r\n\r\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, big, "HTTP/1.1 413"));

    // With the connection cap reached, a new connection gets 503 straight away. Nothing is sent first: the
    // server closes without reading, and unread request bytes would turn the close into a reset.
    srv.opts.max_connections = 0;
    const busy = try testRoundTrip(io, port, "", &buf);
    try std.testing.expect(std.mem.startsWith(u8, busy, "HTTP/1.1 503"));

    srv.stop();
    // Wake the accept loop so it sees the stop flag
    _ = testRoundTrip(io, port, "", &buf) catch {};
    t.join();
}
