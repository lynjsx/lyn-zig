//! Connections to other servers: names are looked up here and the checked address is the one connected to (so a name
//! can't change between the check and the use), private networks are refused unless asked for, everything has a time
//! limit, and TLS always checks the certificate.
const std = @import("std");
const builtin = @import("builtin");
const deadline_mod = @import("deadline.zig");
const sync = @import("sync.zig");

const net = std.Io.net;
const tls = std.crypto.tls;

/// A PEM file with certificate authorities to trust besides the system's own (a company's own CA; `LYN_CA_FILE` in
/// the app's .env). Set it before the first connection.
pub var extra_ca_file: ?[]const u8 = null;

var ca_mu: sync.Mutex = .{};
var ca_lock: std.Io.RwLock = .init;
var ca_bundle: std.crypto.Certificate.Bundle = .empty;
var ca_loaded = false;

fn caBundle(io: std.Io) !*std.crypto.Certificate.Bundle {
    ca_mu.lock();
    defer ca_mu.unlock();
    if (!ca_loaded) {
        const now = std.Io.Clock.real.now(io);
        ca_bundle.rescan(std.heap.smp_allocator, io, now) catch |err| {
            if (extra_ca_file == null) return err;
        };
        if (extra_ca_file) |p| try ca_bundle.addCertsFromFilePath(std.heap.smp_allocator, io, now, std.Io.Dir.cwd(), p);
        ca_loaded = true;
    }
    return &ca_bundle;
}

/// Forgets the loaded certificate authorities (after changing `extra_ca_file`).
pub fn reloadCertificates() void {
    ca_mu.lock();
    defer ca_mu.unlock();
    ca_bundle.deinit(std.heap.smp_allocator);
    ca_bundle = .empty;
    ca_loaded = false;
}

/// Whether `addr` is on the public internet: not this machine, a private network, a cloud's metadata service, or one
/// of the ranges kept for documentation, tunnels and tests.
pub fn isPublic(addr: net.IpAddress) bool {
    switch (addr) {
        .ip4 => |a| return publicV4(a.bytes),
        .ip6 => |a| {
            const b = a.bytes;
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) return publicV4(b[12..16].*);
            if (b[0] & 0xe0 != 0x20) return false; // only 2000::/3 is handed out (so no ::1, fc00::, fe80::, ff00::)
            if (b[0] == 0x20 and b[1] == 0x02) return false; // 6to4 carries an IPv4 address
            if (b[0] == 0x20 and b[1] == 0x01 and b[2] < 2) return false; // 2001::/23: Teredo and other special uses
            if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0d and b[3] == 0xb8) return false;
            if (b[0] == 0x3f and b[1] == 0xff and b[2] < 0x10) return false;
            return true;
        },
    }
}

fn publicV4(b: [4]u8) bool {
    return switch (b[0]) {
        0, 10, 127 => false,
        100 => b[1] & 0xc0 != 64,
        169 => b[1] != 254,
        172 => b[1] & 0xf0 != 16,
        192 => !(b[1] == 168 or (b[1] == 0 and (b[2] == 0 or b[2] == 2)) or (b[1] == 88 and b[2] == 99)),
        198 => !(b[1] == 18 or b[1] == 19 or (b[1] == 51 and b[2] == 100)),
        203 => !(b[1] == 0 and b[2] == 113),
        else => b[0] < 224,
    };
}

pub fn isLoopback(addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1,
    };
}

pub const Target = struct {
    /// A name or an IP address, without brackets.
    host: []const u8,
    port: u16,
    /// Also addresses of this machine and of private networks. Only for addresses the app's own settings give.
    allow_private: bool = false,
    /// For everything from looking up the name to the last byte.
    timeout_ms: u32 = 30_000,
};

const Link = struct { stream: net.Stream, peer: net.IpAddress };
const Dialed = anyerror!Link;

fn dialNow(io: std.Io, t: Target, done: *std.atomic.Value(bool)) Dialed {
    defer done.store(true, .release);
    const host = std.mem.trim(u8, t.host, "[]");
    if (net.IpAddress.parse(host, t.port)) |addr| {
        if (!t.allow_private and !isPublic(addr)) return error.PrivateAddress;
        return .{ .stream = try addr.connect(io, .{ .mode = .stream }), .peer = addr };
    } else |_| {}
    const name = net.HostName.init(host) catch return error.InvalidHost;
    // `127.1`, `0x7f000001` and `2130706433` are addresses to some resolvers: the result is checked anyway
    var buf: [32]net.HostName.LookupResult = undefined;
    var found: std.Io.Queue(net.HostName.LookupResult) = .init(&buf);
    var canonical: [net.HostName.max_len]u8 = undefined;
    try name.lookup(io, &found, .{ .port = t.port, .canonical_name_buffer = &canonical });
    var last: anyerror = error.UnknownHostName;
    while (found.getOne(io)) |r| switch (r) {
        .address => |addr| {
            if (!t.allow_private and !isPublic(addr)) {
                last = error.PrivateAddress;
                continue;
            }
            if (addr.connect(io, .{ .mode = .stream })) |s| return .{ .stream = s, .peer = addr } else |err| {
                if (err == error.Canceled) return err;
                last = err;
            }
        },
        .canonical_name => {},
    } else |err| if (err == error.Canceled) return err;
    return last;
}

fn dial(io: std.Io, t: Target, spent_ms: *u32) !Link {
    var done: std.atomic.Value(bool) = .init(false);
    // (no thread to spare: connect here, with only the system's own time limit)
    var f = io.concurrent(dialNow, .{ io, t, &done }) catch return dialNow(io, t, &done);
    while (!done.load(.acquire)) {
        if (spent_ms.* >= t.timeout_ms) {
            if (f.cancel(io)) |l| l.stream.close(io) else |_| {}
            return error.Timeout;
        }
        const step: u32 = if (spent_ms.* < 50) 1 else 10;
        sync.sleepMs(step);
        spent_ms.* += step;
    }
    return f.await(io);
}

/// One connection, plain or TLS. Keep it at one address: `open` gives it on the heap.
pub const Conn = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    /// The address it goes to
    peer: net.IpAddress,
    deadline: deadline_mod.SocketDeadline,
    buf: []u8,
    sr: net.Stream.Reader,
    sw: net.Stream.Writer,
    tls_client: ?tls.Client = null,

    const size = tls.Client.min_buffer_len;

    pub fn open(allocator: std.mem.Allocator, io: std.Io, t: Target) !*Conn {
        var spent: u32 = 0;
        const link = try dial(io, t, &spent);
        const stream = link.stream;
        errdefer stream.close(io);
        const self = try allocator.create(Conn);
        errdefer allocator.destroy(self);
        const buf = try allocator.alloc(u8, size * 5);
        errdefer allocator.free(buf);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .peer = link.peer,
            .deadline = .{ .io = io, .stream = stream, .ms = @max(t.timeout_ms -| spent, 1) },
            .buf = buf,
            .sr = stream.reader(io, buf[0..size]),
            .sw = stream.writer(io, buf[size .. size * 2]),
        };
        try self.deadline.start();
        return self;
    }

    /// Turns the connection into a TLS one, with a certificate for `host` that a known authority signed.
    pub fn startTls(self: *Conn, host: []const u8) !void {
        // What came before the handshake was sent in the clear by anyone on the way: it must not count as encrypted
        if (self.sr.interface.bufferedLen() != 0) return error.TlsUnexpectedMessage;
        const bundle = try caBundle(self.io);
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        try self.io.randomSecure(&entropy);
        self.tls_client = tls.Client.init(&self.sr.interface, &self.sw.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = std.heap.smp_allocator, .io = self.io, .lock = &ca_lock, .bundle = bundle } },
            .read_buffer = self.buf[size * 2 .. size * 4],
            .write_buffer = self.buf[size * 4 ..],
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(self.io),
        }) catch |err| return if (self.timedOut()) error.Timeout else err;
    }

    pub fn reader(self: *Conn) *std.Io.Reader {
        return if (self.tls_client) |*c| &c.reader else &self.sr.interface;
    }

    pub fn writer(self: *Conn) *std.Io.Writer {
        return if (self.tls_client) |*c| &c.writer else &self.sw.interface;
    }

    pub fn flush(self: *Conn) !void {
        if (self.tls_client) |*c| try c.writer.flush();
        try self.sw.interface.flush();
    }

    pub fn timedOut(self: *const Conn) bool {
        return self.deadline.expired.load(.acquire);
    }

    pub fn close(self: *Conn) void {
        if (self.tls_client) |*c| {
            c.end() catch {};
            self.sw.interface.flush() catch {};
        }
        _ = self.deadline.stop();
        self.stream.close(self.io);
        self.allocator.free(self.buf);
        self.allocator.destroy(self);
    }
};

test "private, local and special addresses are not public" {
    const no = [_][]const u8{
        "127.0.0.1",       "10.1.2.3",    "172.16.0.1",  "172.31.255.255",   "192.168.1.1",          "169.254.169.254",
        "100.64.0.1",      "0.0.0.0",     "224.0.0.1",   "255.255.255.255",  "198.18.0.1",           "192.0.2.1",
        "::1",             "::",          "fe80::1",     "fc00::1",          "fd12::1",              "ff02::1",
        "::ffff:10.0.0.1", "64:ff9b::a00:1", "2002:a00:1::", "2001::1",      "2001:db8::1",          "::ffff:127.0.0.1",
    };
    for (no) |s| try std.testing.expect(!isPublic(try net.IpAddress.parse(s, 80)));
    const yes = [_][]const u8{ "1.1.1.1", "172.32.0.1", "100.128.0.1", "192.0.3.1", "2606:4700::1111", "::ffff:8.8.8.8" };
    for (yes) |s| try std.testing.expect(isPublic(try net.IpAddress.parse(s, 80)));
    for ([_][]const u8{ "127.0.0.1", "localhost", "[::1]", "169.254.169.254" }) |h|
        try std.testing.expectError(error.PrivateAddress, Conn.open(std.testing.allocator, std.testing.io, .{ .host = h, .port = 9 }));
}
