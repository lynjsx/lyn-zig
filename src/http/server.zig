//! Native multi-threaded HTTP/1.1 TCP Server powered by Zig 0.17 `std.Io.net` + `std.http.Server`.
const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const App = @import("app.zig").App;

pub const ListenOptions = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    max_body_bytes: usize = 32 * 1024 * 1024,
};

pub const HttpServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *App,
    opts: ListenOptions,
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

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

        while (!self.stop_flag.load(.acquire)) {
            const stream = tcp_server.accept(self.io) catch |err| {
                if (self.stop_flag.load(.acquire)) break;
                std.log.err("HTTP accept error: {s}", .{@errorName(err)});
                continue;
            };
            // Spawn connection worker thread so concurrent SSE/API/page requests never block each other
            const thread = std.Thread.spawn(.{}, handleConnection, .{ self, stream }) catch {
                self.serveStream(stream);
                continue;
            };
            thread.detach();
        }
    }

    fn handleConnection(self: *HttpServer, stream: std.Io.net.Stream) void {
        self.serveStream(stream);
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

            // Long-lived live SSE push stream for HMR (Accept: text/event-stream on GET /_lyn/hmr)
            if (self.app.hmr_stream) |hs| {
                if (std.ascii.eqlIgnoreCase(req.method, "GET") and std.mem.eql(u8, req.path, hs.prefix)) {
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

            // Read request body if Content-Length or chunked encoding present
            if (http_req.head.content_length != null or http_req.head.transfer_encoding != .none) {
                var body_buf: [8192]u8 = undefined;
                if (http_req.readerExpectContinue(&body_buf)) |body_reader| {
                    const body_bytes = body_reader.allocRemaining(arena, .limited(self.opts.max_body_bytes)) catch "";
                    req.body = body_bytes;
                } else |_| {}
            }

            var res = self.app.handle(&req) catch |err| blk: {
                const msg = if (self.app.debug or self.app.hot)
                    std.fmt.allocPrint(arena, "Internal Server Error: {s}", .{@errorName(err)}) catch "Internal Server Error"
                else
                    "Internal Server Error";
                break :blk Response.text(arena, 500, msg) catch break;
            };
            defer res.deinit();

            var extra_headers: std.ArrayList(std.http.Header) = .empty;
            for (res.headers.items) |h| {
                extra_headers.append(arena, .{ .name = h.name, .value = h.value }) catch {};
            }

            const status_enum: std.http.Status = @enumFromInt(res.status);
            http_req.respond(res.body, .{
                .status = status_enum,
                .keep_alive = http_req.head.keep_alive,
                .extra_headers = extra_headers.items,
            }) catch break;

            if (!http_req.head.keep_alive) break;
        }
    }
};

fn formatRemoteIp(allocator: std.mem.Allocator, addr: std.Io.net.IpAddress) ![]u8 {
    return switch (addr) {
        .ip4 => |ip4| std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{
            ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3],
        }),
        .ip6 => try allocator.dupe(u8, "::1"),
    };
}

test "http server initializes cleanly" {
    var app = App.init(std.testing.allocator);
    defer app.deinit();
    var srv = HttpServer.init(std.testing.allocator, std.testing.io, &app, .{ .port = 0 });
    srv.stop();
    try std.testing.expect(srv.stop_flag.load(.acquire));
}
