//! Native multi-threaded HTTP/1.1 TCP Server powered by Zig 0.17 `std.Io.net` + `std.http.Server`.
const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const App = @import("app.zig").App;
const security = @import("security.zig");
const wire = @import("wire.zig");
const Mutex = @import("../core/sync.zig").Mutex;

pub const ListenOptions = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    /// Hard cap on any request body (H-06). The per-path limit from `App.bodyLimitFor` applies when smaller:
    /// `app.rpc.max_body_bytes` (1 MiB) for `/_lyn/rpc`, `app.max_upload_bytes` (10 MiB) for everything else.
    max_body_bytes: usize = 32 * 1024 * 1024,
    /// Maximum concurrent connections (one thread each); more are refused with 503.
    max_connections: u32 = 512,
    /// How long a connection may sit idle between requests or take to send a complete request head (H-37).
    header_timeout_ms: u32 = 30_000,
    /// How long a request body or a response may take, plus one second per 1000 bytes moved (so a slow but
    /// steady client finishes and a stalled one is cut off).
    transfer_timeout_ms: u32 = 30_000,
    /// Concurrent HMR event streams (development only); each one holds a thread for as long as the tab is open.
    max_streams: u32 = 32,
};

/// One open connection, on its thread's stack and in `HttpServer.conns` while the socket is open.
const Conn = struct {
    server: *HttpServer,
    stream: std.Io.net.Stream,
    /// Monotonic milliseconds after which the watchdog shuts the socket down; 0 is never.
    deadline_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    phase_start_ms: i64 = 0,
    prev: ?*Conn = null,
    next: ?*Conn = null,

    fn startPhase(self: *Conn, timeout_ms: i64) void {
        self.phase_start_ms = nowMs(self.server.io);
        self.deadline_ms.store(self.phase_start_ms + timeout_ms, .release);
    }

    fn clearDeadline(self: *Conn) void {
        self.deadline_ms.store(0, .release);
    }

    fn onBodyProgress(raw: ?*anyopaque, received: usize) void {
        const self: *Conn = @ptrCast(@alignCast(raw.?));
        self.deadline_ms.store(self.phase_start_ms + self.server.opts.transfer_timeout_ms + @as(i64, @intCast(received)), .release);
    }
};

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

pub const HttpServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *App,
    opts: ListenOptions,
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    active_connections: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The port actually bound (useful with `port = 0`); 0 until listening.
    bound_port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    /// Connections over the limit that are being told so
    refused_connections: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    active_streams: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    conns_mu: Mutex = .{},
    conns: ?*Conn = null,
    watchdog_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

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

        self.watchdog_stop.store(false, .release);
        const watchdog = try std.Thread.spawn(.{}, watchdogLoop, .{self});
        defer {
            self.drainConnections();
            self.watchdog_stop.store(true, .release);
            watchdog.join();
        }

        while (!self.stop_flag.load(.acquire)) {
            const stream = tcp_server.accept(self.io) catch |err| {
                if (self.stop_flag.load(.acquire)) break;
                std.log.err("HTTP accept error: {s}", .{@errorName(err)});
                // Out of descriptors: the pending connection stays queued, so accept would fail again at once
                self.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            // Bounded number of connection threads (H-06): each may hold a request body in memory.
            if (self.active_connections.fetchAdd(1, .acq_rel) >= self.opts.max_connections) {
                _ = self.active_connections.fetchSub(1, .acq_rel);
                // Some of them in a thread that hears the client out, so that it gets the answer (`linger`)
                if (self.refused_connections.fetchAdd(1, .acq_rel) < max_refused) {
                    if (std.Thread.spawn(.{}, refuseConnection, .{ self, stream })) |t| {
                        t.detach();
                        continue;
                    } else |_| {}
                }
                _ = self.refused_connections.fetchSub(1, .acq_rel);
                refuseBusy(self.io, stream);
                continue;
            }
            // Spawn connection worker thread so concurrent SSE/API/page requests never block each other. Without
            // a thread the connection is refused: serving it here would let one client hold up every other.
            const thread = std.Thread.spawn(.{}, handleConnection, .{ self, stream }) catch {
                _ = self.active_connections.fetchSub(1, .acq_rel);
                refuseBusy(self.io, stream);
                continue;
            };
            thread.detach();
        }
    }

    fn handleConnection(self: *HttpServer, stream: std.Io.net.Stream) void {
        defer _ = self.active_connections.fetchSub(1, .acq_rel);
        self.serveStream(stream);
    }

    const max_refused = 32;

    fn refuseConnection(self: *HttpServer, stream: std.Io.net.Stream) void {
        defer _ = self.refused_connections.fetchSub(1, .acq_rel);
        defer stream.close(self.io);
        var conn: Conn = .{ .server = self, .stream = stream };
        self.addConn(&conn);
        defer self.removeConn(&conn);
        var read_buf: [4 * 1024]u8 = undefined;
        var write_buf: [256]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        self.refuse(&conn, &reader.interface, &writer.interface, "503 Service Unavailable");
    }

    fn refuseBusy(io: std.Io, stream: std.Io.net.Stream) void {
        defer stream.close(io);
        var wbuf: [256]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        w.interface.writeAll("HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch return;
        w.interface.flush() catch {};
    }

    // --- Connection deadlines (H-37) ---

    fn addConn(self: *HttpServer, conn: *Conn) void {
        self.conns_mu.lock();
        defer self.conns_mu.unlock();
        conn.next = self.conns;
        if (self.conns) |head| head.prev = conn;
        self.conns = conn;
    }

    fn removeConn(self: *HttpServer, conn: *Conn) void {
        self.conns_mu.lock();
        defer self.conns_mu.unlock();
        if (conn.prev) |p| p.next = conn.next else self.conns = conn.next;
        if (conn.next) |n| n.prev = conn.prev;
    }

    /// Shuts down sockets past their deadline, which makes the blocked read or write on them return. A socket in
    /// the list is open (it is removed before it is closed), so a descriptor reused by another thread is never hit.
    fn watchdogLoop(self: *HttpServer) void {
        const step_ms: i64 = @max(10, @min(500, @min(self.opts.header_timeout_ms, self.opts.transfer_timeout_ms) / 4));
        while (!self.watchdog_stop.load(.acquire)) {
            self.io.sleep(.fromMilliseconds(step_ms), .awake) catch {};
            const now = nowMs(self.io);
            self.conns_mu.lock();
            defer self.conns_mu.unlock();
            var it = self.conns;
            while (it) |c| : (it = c.next) {
                const deadline = c.deadline_ms.load(.acquire);
                if (deadline != 0 and now > deadline) {
                    shutdownSocket(self.io, c.stream, .both);
                }
            }
        }
    }

    /// Connection threads use `self` and `app`, so they end before `listenAndServe` returns: idle ones at once,
    /// a response being written gets two seconds.
    fn drainConnections(self: *HttpServer) void {
        var waited: usize = 0;
        while (self.active_connections.load(.acquire) + self.refused_connections.load(.acquire) > 0 and waited < 500) : (waited += 1) {
            if (waited == 0 or waited == 200) {
                self.conns_mu.lock();
                defer self.conns_mu.unlock();
                var it = self.conns;
                while (it) |c| : (it = c.next) shutdownSocket(self.io, c.stream, if (waited == 0) .recv else .both);
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn serveStream(self: *HttpServer, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);
        const peer = peerAddress(stream) orelse return; // it is over already
        var conn: Conn = .{ .server = self, .stream = stream };
        self.addConn(&conn);
        defer self.removeConn(&conn);

        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [16 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);

        var http_server = std.http.Server.init(&reader.interface, &writer.interface);

        var arena_inst = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_inst.deinit();

        while (!self.stop_flag.load(.acquire)) {
            // An idle keep-alive connection doesn't hold on to the memory of its largest request
            _ = arena_inst.reset(.{ .retain_with_limit = 64 * 1024 });
            const arena = arena_inst.allocator();

            conn.startPhase(self.opts.header_timeout_ms);
            var http_req = http_server.receiveHead() catch |err| {
                switch (err) {
                    error.HttpHeadersInvalid => self.refuse(&conn, &reader.interface, &writer.interface, "400 Bad Request"),
                    error.HttpHeadersOversize => self.refuse(&conn, &reader.interface, &writer.interface, "431 Request Header Fields Too Large"),
                    else => {},
                }
                break;
            };
            const framing = wire.checkHead(http_req.head_buffer) catch |err| {
                self.refuse(&conn, &reader.interface, &writer.interface, switch (err) {
                    error.BadRequest => "400 Bad Request",
                    error.TooManyHeaders => "431 Request Header Fields Too Large",
                });
                break;
            };
            // 100-continue is answered below, when the body is wanted; std.http must not answer it again
            const expects_continue = if (http_req.head.expect) |e| std.ascii.eqlIgnoreCase(e, "100-continue") else false;
            if (http_req.head.expect != null and !expects_continue) {
                self.refuse(&conn, &reader.interface, &writer.interface, "417 Expectation Failed");
                break;
            }
            http_req.head.expect = null;

            const method_str = @tagName(http_req.head.method);
            // Copy target and headers into the per-request arena BEFORE reading the body,
            // because reading the body reuses `read_buf` and overwrites head slices!
            const target_copy = arena.dupe(u8, http_req.head.target) catch break;

            var req = Request.init(arena, method_str, target_copy) catch break;
            req.remote_ip = formatRemoteIp(arena, peer) catch break;

            // A header that can't be kept ends the connection: without it a check could decide the wrong way
            var hit = http_req.iterateHeaders();
            const headers_ok = while (hit.next()) |h| {
                const name_copy = arena.dupe(u8, h.name) catch break false;
                const val_copy = arena.dupe(u8, h.value) catch break false;
                req.addHeader(name_copy, val_copy) catch break false;
            } else true;
            if (!headers_ok) break;

            // Long-lived live SSE push stream for HMR (Accept: text/event-stream on GET /_lyn/hmr).
            // Same local-dev gate as Studio (H-01); refused requests fall through to the HMR handler's 403.
            if (self.app.hmr_stream) |hs| {
                if (std.ascii.eqlIgnoreCase(req.method, "GET") and std.mem.eql(u8, req.path, hs.prefix) and
                    !framing.hasBody() and security.isDevRequestAllowed(&req))
                {
                    const wants_sse = if (req.header("accept")) |acc|
                        std.mem.indexOf(u8, acc, "text/event-stream") != null
                    else
                        false;
                    if (wants_sse) {
                        defer _ = self.active_streams.fetchSub(1, .acq_rel);
                        if (self.active_streams.fetchAdd(1, .acq_rel) >= self.opts.max_streams) {
                            self.refuse(&conn, &reader.interface, &writer.interface, "503 Service Unavailable");
                            break;
                        }
                        conn.clearDeadline();
                        hs.stream_fn(hs.ctx, self.io, &http_req) catch {};
                        break;
                    }
                }
            }

            // Read the request body, refusing it with 413 before buffering when it is over the limit for its path
            // (H-06). Over-limit chunked bodies are cut off at the limit and refused the same way.
            var too_large = false;
            if (framing.hasBody()) {
                conn.startPhase(self.opts.transfer_timeout_ms);
                const limit = @min(self.opts.max_body_bytes, self.app.bodyLimitFor(req.path));
                if ((framing.content_length orelse 0) > limit) {
                    too_large = true;
                } else {
                    if (expects_continue) {
                        writer.interface.writeAll("HTTP/1.1 100 Continue\r\n\r\n") catch break;
                        writer.interface.flush() catch break;
                    }
                    if (wire.readBody(arena, &reader.interface, framing, limit, .{ .ctx = &conn, .func = Conn.onBodyProgress })) |body_bytes| {
                        req.body = body_bytes;
                    } else |err| switch (err) {
                        error.TooLarge => too_large = true,
                        error.BadRequest => {
                            self.refuse(&conn, &reader.interface, &writer.interface, "400 Bad Request");
                            break;
                        },
                        else => break,
                    }
                }
            }
            // The body is consumed (or the connection closes after the response): std.http has nothing to discard
            http_server.reader.state = .ready;
            conn.clearDeadline(); // a handler may take as long as it needs

            var res = if (too_large)
                (Response.jsonRaw(arena, 413, "{\"error\":\"Payload Too Large\"}") catch break)
            else
                self.app.handle(&req) catch |err| (self.app.failed(&req, err) catch break);
            defer res.deinit();

            var extra_headers: std.ArrayList(std.http.Header) = .empty;
            for (res.headers.items) |h| {
                // Last line of defence against response splitting (H-08): Response refuses CR/LF/NUL already;
                // a header that still has one is dropped rather than written (or asserted on by std.http).
                if (!security.isToken(h.name) or !security.isSafeHeaderValue(h.value)) continue;
                extra_headers.append(arena, .{ .name = h.name, .value = h.value }) catch {};
            }

            const status_enum: std.http.Status = @fromBackingInt(@intCast(res.status));
            const keep_alive = http_req.head.keep_alive and !too_large;
            conn.startPhase(@as(i64, self.opts.transfer_timeout_ms) + @as(i64, @intCast(res.body.len)));
            http_req.respond(res.body, .{
                .status = status_enum,
                .keep_alive = keep_alive,
                .extra_headers = extra_headers.items,
            }) catch break;

            if (!keep_alive) {
                if (too_large) self.linger(&conn, &reader.interface);
                break;
            }
        }
    }

    /// Answers a request that never reaches the application, and ends the connection.
    fn refuse(self: *HttpServer, conn: *Conn, r: *std.Io.Reader, w: *std.Io.Writer, status: []const u8) void {
        conn.startPhase(self.opts.transfer_timeout_ms);
        w.print("HTTP/1.1 {s}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{status}) catch return;
        w.flush() catch return;
        self.linger(conn, r);
    }

    /// Closing a socket with unread input resets it, and the client may lose the response that says why. So what
    /// the client is still sending is read for a moment (2 s, 64 MB) first.
    fn linger(self: *HttpServer, conn: *Conn, r: *std.Io.Reader) void {
        conn.startPhase(@min(2000, self.opts.transfer_timeout_ms));
        shutdownSocket(self.io, conn.stream, .send);
        _ = r.discardShort(64 * 1024 * 1024) catch {};
    }
};

const shutdownSocket = @import("../core/deadline.zig").shutdownSocket;

/// The address that connected, or null when nobody can say: the connection is over already, or it is of another kind.
/// Asked for here because std.Io says 127.0.0.1 for an address it can't read, which would make it the developer's (H-01).
fn peerAddress(stream: std.Io.net.Stream) ?std.Io.net.IpAddress {
    if (@import("builtin").os.tag == .windows) return stream.socket.address;
    const posix = std.posix;
    var addr: std.Io.Threaded.PosixAddress = undefined;
    var len: posix.socklen_t = @sizeOf(std.Io.Threaded.PosixAddress);
    if (posix.errno(posix.system.getpeername(stream.socket.handle, &addr.any, &len)) != .SUCCESS) return null;
    return switch (addr.any.family) {
        posix.AF.INET, posix.AF.INET6 => std.Io.Threaded.addressFromPosix(&addr),
        else => null,
    };
}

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

    // A client that sends all of a big body before it reads gets the answer too
    const body = try allocator.alloc(u8, 12 * 1024 * 1024);
    defer allocator.free(body);
    @memset(body, 'x');
    const head = "POST /x HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 12582912\r\n\r\n";
    @memcpy(body[0..head.len], head);
    try std.testing.expect(std.mem.startsWith(u8, try testRoundTrip(io, port, body, &buf), "HTTP/1.1 413"));

    // With the connection cap reached, a new connection gets 503 straight away
    srv.opts.max_connections = 0;
    for ([_][]const u8{ "", body }) |sent| {
        const busy = try testRoundTrip(io, port, sent, &buf);
        try std.testing.expect(std.mem.startsWith(u8, busy, "HTTP/1.1 503"));
    }
    try std.testing.expect(srv.refused_connections.load(.acquire) <= 2);

    srv.stop();
    // Wake the accept loop so it sees the stop flag
    _ = testRoundTrip(io, port, "", &buf) catch {};
    t.join();
}

/// For tests: an app that answers at a port of its own, in a thread of its own.
pub const TestServer = struct {
    srv: HttpServer,
    thread: std.Thread,

    pub fn start(self: *TestServer, app: *App, opts: ListenOptions) !u16 {
        self.srv = HttpServer.init(std.testing.allocator, std.testing.io, app, opts);
        self.thread = try std.Thread.spawn(.{}, run, .{&self.srv});
        var waited: usize = 0;
        while (self.srv.bound_port.load(.acquire) == 0 and waited < 500) : (waited += 1) {
            std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return self.srv.bound_port.load(.acquire);
    }

    fn run(s: *HttpServer) void {
        s.listenAndServe() catch {};
    }

    pub fn stop(self: *TestServer) void {
        self.srv.stop();
        var buf: [64]u8 = undefined;
        _ = testRoundTrip(std.testing.io, self.srv.bound_port.load(.acquire), "", &buf) catch {};
        self.thread.join();
    }
};

fn echoPage(_: ?*anyopaque, req: *Request) !Response {
    const body = try std.fmt.allocPrint(req.allocator, "{s} {s} [{s}]", .{ req.method, req.path, req.body });
    return Response.text(req.allocator, 200, body);
}

test "malformed requests are refused and never stop the server (H-37)" {
    const io = std.testing.io;
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    try app.routes.add(.{ .method = "GET", .pattern = "/", .kind = .page, .name = "home", .handler = echoPage });
    var ts: TestServer = undefined;
    const port = try ts.start(&app, .{ .port = 0 });
    defer ts.stop();

    var buf: [4096]u8 = undefined;
    const h = "Host: 127.0.0.1\r\n";
    // Each of the first four used to end the process: an overflow or an assert inside std.http
    for ([_]struct { []const u8, []const u8 }{
        .{ "POST / HTTP/1.1\r\n" ++ h ++ "Transfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\nabc", "HTTP/1.1 400" },
        .{ "POST / HTTP/1.1\r\n" ++ h ++ "Transfer-Encoding: chunked\r\n\r\nfffffffffffffffe\r\nabc", "HTTP/1.1 400" },
        .{ "HEAD / HTTP/1.1\r\n" ++ h ++ "Content-Length: 5\r\n\r\nhelloGET / HTTP/1.0\r\n\r\n", "HTTP/1.1 200" },
        .{ "HEAD / HTTP/1.1\r\n" ++ h ++ "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\nGET / HTTP/1.0\r\n\r\n", "HTTP/1.1 200" },
        .{ "POST / HTTP/1.1\r\n" ++ h ++ "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "HTTP/1.1 400" },
        .{ "POST / HTTP/1.1\r\n" ++ h ++ "Expect: magic\r\nContent-Length: 5\r\n\r\nhello", "HTTP/1.1 417" },
        .{ "NOPE / HTTP/1.1\r\n" ++ h ++ "\r\n", "HTTP/1.1 400" },
    }) |case| {
        const got = try testRoundTrip(io, port, case[0], &buf);
        try std.testing.expect(std.mem.startsWith(u8, got, case[1]));
    }

    // An unknown transfer coding left its body in the buffer, where it was answered as a second request
    const smuggled = try testRoundTrip(io, port, "POST / HTTP/1.1\r\n" ++ h ++ "Transfer-Encoding: gzip\r\n\r\nGET /smuggled HTTP/1.0\r\n\r\n", &buf);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, smuggled, "HTTP/1.1 "));

    // Bodies still arrive whole, and the next request on the connection is read from the right place
    const two = try testRoundTrip(io, port, "GET / HTTP/1.1\r\n" ++ h ++ "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n" ++
        "GET / HTTP/1.1\r\n" ++ h ++ "Content-Length: 2\r\nConnection: close\r\n\r\nhi", &buf);
    try std.testing.expect(std.mem.indexOf(u8, two, "GET / [abcde]") != null);
    try std.testing.expect(std.mem.endsWith(u8, two, "GET / [hi]"));
    const expect = try testRoundTrip(io, port, "GET / HTTP/1.1\r\n" ++ h ++ "Expect: 100-continue\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi", &buf);
    try std.testing.expect(std.mem.startsWith(u8, expect, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200"));
}

fn goNext(_: ?*anyopaque, req: *Request) anyerror!Response {
    const next = req.query("next") orelse "/";
    if (std.mem.eql(u8, next, "/title")) {
        var res = try Response.text(req.allocator, 200, "ok");
        try res.setHeader("X-Title", "\u{10a}Set-Cookie: a=1\u{12f}");
        return res;
    }
    return Response.redirect(req.allocator, if (@import("security.zig").isLocalRedirect(next)) next else "/home", 303);
}

test "an address to go on to stays on one line and on this site, whatever its letters are" {
    const io = std.testing.io;
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    try app.routes.add(.{ .method = "GET", .pattern = "/go", .kind = .endpoint, .name = "go", .handler = goNext });
    try app.routes.add(.{ .method = "GET", .pattern = "/mine", .kind = .page, .name = "mine", .handler = echoPage, .auth_required = true, .auth_redirect = "/p\u{159}ihl\u{e1}sit" });
    var ts: TestServer = undefined;
    const port = try ts.start(&app, .{ .port = 0 });
    defer ts.stop();

    var buf: [4096]u8 = undefined;
    for ([_][2][]const u8{
        .{ "/go?next=/%C4%AF/other.example", "/%C4%AF/other.example" },
        .{ "/go?next=/%C4%8D%C4%8ASet-Cookie:%20a=1", "/%C4%8D%C4%8ASet-Cookie: a=1" },
        .{ "/go?next=%C4%8D%C4%8A", "/home" },
        .{ "/go?next=%C4%AF%C4%AFother.example", "/home" },
        .{ "/go?next=/%0D%0ASet-Cookie:%20a=1", "/home" },
        .{ "/go?next=/%2Fother.example", "/home" },
        .{ "/mine", "/p%C5%99ihl%C3%A1sit" },
    }) |c| {
        var line: [200]u8 = undefined;
        const got = try testRoundTrip(io, port, try std.fmt.bufPrint(&line, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{c[0]}), &buf);
        const head = got[0..std.mem.indexOf(u8, got, "\r\n\r\n").?];
        try std.testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 30"));
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        var found: usize = 0;
        while (lines.next()) |l| {
            try std.testing.expect(!std.ascii.startsWithIgnoreCase(l, "Set-Cookie: a=1"));
            for (l) |b| try std.testing.expect(b >= 0x20 and b < 0x7f);
            if (!std.ascii.startsWithIgnoreCase(l, "location: ")) continue;
            found += 1;
            try std.testing.expectEqualStrings(c[1], l["location: ".len..]);
        }
        try std.testing.expectEqual(@as(usize, 1), found);
    }
    // Any other header has its text in UTF-8, whole: no character of it is cut to one byte
    const titled = try testRoundTrip(io, port, "GET /go?next=/title HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", &buf);
    try std.testing.expect(std.mem.indexOf(u8, titled, "X-Title: \u{10a}Set-Cookie: a=1\u{12f}\r\n") != null);
}

test "stalled connections are closed and free their slot (H-37)" {
    const io = std.testing.io;
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var ts: TestServer = undefined;
    const port = try ts.start(&app, .{ .port = 0, .max_connections = 3, .header_timeout_ms = 200, .transfer_timeout_ms = 200 });
    defer ts.stop();

    // One idle, one that never finishes its head, one that never sends its body: every slot is taken
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var streams: [3]std.Io.net.Stream = undefined;
    for (&streams, [_][]const u8{ "", "GET / HT", "POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nhe" }) |*s, bytes| {
        s.* = try addr.connect(io, .{ .mode = .stream });
        var wbuf: [128]u8 = undefined;
        var w = s.writer(io, &wbuf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }
    defer for (streams) |s| s.close(io);

    var waited: usize = 0;
    while (ts.srv.active_connections.load(.acquire) < 3 and waited < 200) : (waited += 1) io.sleep(.fromMilliseconds(5), .awake) catch {};
    waited = 0;
    while (ts.srv.active_connections.load(.acquire) > 0 and waited < 300) : (waited += 1) io.sleep(.fromMilliseconds(10), .awake) catch {};
    try std.testing.expectEqual(@as(u32, 0), ts.srv.active_connections.load(.acquire));
}

fn deepPage(_: ?*anyopaque, req: *Request) !Response {
    const node = @import("../core/node.zig");
    var n = node.text("leaf");
    for (0..7000) |_| n = node.el("div", &.{}, &.{n});
    const html = try node.render(req.allocator, n);
    return Response.htmlOwned(req.allocator, 200, html);
}

test "a connection without a known address is not served: it could pass for the developer's (H-01)" {
    const io = std.testing.io;
    const posix = std.posix;
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var asked: usize = 0;
    try app.use("count", struct {
        fn count(ctx: ?*anyopaque, req: *Request, next: @import("middleware.zig").NextFn, next_ctx: ?*anyopaque) anyerror!Response {
            @as(*usize, @ptrCast(@alignCast(ctx.?))).* += 1;
            return next(next_ctx, req);
        }
    }.count, &asked);
    var srv = HttpServer.init(std.testing.allocator, io, &app, .{});
    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);

    for ([_]bool{ false, true }) |reset| {
        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        var wbuf: [128]u8 = undefined;
        var w = client.writer(io, &wbuf);
        try w.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        try w.interface.flush();
        if (reset) {
            const now = extern struct { onoff: c_int = 1, seconds: c_int = 0 }{};
            try posix.setsockopt(client.socket.handle, posix.SOL.SOCKET, posix.SO.LINGER, std.mem.asBytes(&now));
            client.close(io);
        }
        defer if (!reset) client.close(io);
        const stream = try listener.accept(io);
        // (the reset may take a moment to arrive)
        var waited: usize = 0;
        while (reset and peerAddress(stream) != null and waited < 400) : (waited += 1) io.sleep(.fromMilliseconds(5), .awake) catch {};
        try std.testing.expectEqual(reset, peerAddress(stream) == null);
        srv.serveStream(stream);
        try std.testing.expectEqual(@as(usize, 1), asked);
    }
}

test "what went wrong in the app or in a service of it is told to the developer, not to a tunnel's visitor" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const rpc = @import("rpc.zig");
    const Split = @import("../service/split.zig").Split;
    const running = @import("../core/running.zig");
    running.io = io;
    defer running.io = null;
    const F = struct {
        fn breaks(_: ?*anyopaque, _: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror!rpc.RpcResult {
            return error.NoPaper;
        }
        fn says(_: ?*anyopaque, _: std.mem.Allocator, _: *Request, _: std.json.Value) anyerror!rpc.RpcResult {
            return .{ .err = .{ .status = 500, .message = "Out of paper" } };
        }
        fn app(service: ?[]const u8) !App {
            var out = App.init(a);
            errdefer out.deinit();
            out.debug = true;
            out.io = io;
            try out.rpc.register(.{ .name = "breaks", .handler = breaks, .service_name = service });
            try out.rpc.register(.{ .name = "says", .handler = says, .service_name = service });
            return out;
        }
    };
    const key = "mesh-secret-0123456789abcdef0123456789";
    var alone = try F.app(null);
    defer alone.deinit();
    var billing = try F.app("billing");
    defer billing.deinit();
    var of_billing = try Split.init(a, &billing, key);
    defer of_billing.deinit();
    try of_billing.attach("billing", null);
    var service: TestServer = undefined;
    const service_port = try service.start(&billing, .{ .port = 0 });
    defer service.stop();
    var main = try F.app("billing");
    defer main.deinit();
    var of_main = try Split.init(a, &main, key);
    defer of_main.deinit();
    var spec: [64]u8 = undefined;
    try of_main.attach(null, try std.fmt.bufPrint(&spec, "billing=http://127.0.0.1:{d}", .{service_port}));

    for ([_]*App{ &alone, &main }) |app| {
        var ts: TestServer = undefined;
        const port = try ts.start(app, .{ .port = 0 });
        defer ts.stop();
        for ([_]struct { []const u8, []const u8, []const u8 }{
            .{ "breaks", "", "{\"error\":\"Internal Server Error: NoPaper\"}" },
            .{ "breaks", "X-Forwarded-For: 192.0.2.7\r\n", "Internal Server Error" },
            // What the app says itself is for everybody
            .{ "says", "", "{\"error\":\"Out of paper\"}" },
            .{ "says", "X-Forwarded-For: 192.0.2.7\r\n", "{\"error\":\"Out of paper\"}" },
        }) |c| {
            var ask: [512]u8 = undefined;
            var body: [64]u8 = undefined;
            const call = try std.fmt.bufPrint(&body, "{{\"fn\":\"{s}\",\"args\":[]}}", .{c[0]});
            var buf: [4096]u8 = undefined;
            const got = try testRoundTrip(io, port, try std.fmt.bufPrint(&ask, "POST /_lyn/rpc HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Lyn-Rpc: 1\r\nContent-Type: application/json\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ c[1], call.len, call }), &buf);
            try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 500"));
            const end = std.mem.indexOf(u8, got, "\r\n\r\n").?;
            try std.testing.expectEqualStrings(c[2], got[end + 4 ..]);
        }
    }
}

test "a page that nests too deep fails with 500 and the server keeps serving (DC-17)" {
    const io = std.testing.io;
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    try app.routes.add(.{ .method = "GET", .pattern = "/deep", .kind = .page, .name = "deep", .handler = deepPage });
    try app.routes.add(.{ .method = "GET", .pattern = "/", .kind = .page, .name = "home", .handler = echoPage });
    var ts: TestServer = undefined;
    const port = try ts.start(&app, .{ .port = 0 });
    defer ts.stop();
    var buf: [4096]u8 = undefined;
    // Used to overflow the connection thread's stack: the whole process stopped (Bus error)
    const deep = try testRoundTrip(io, port, "GET /deep HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, deep, "HTTP/1.1 500"));
    const ok = try testRoundTrip(io, port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
}
