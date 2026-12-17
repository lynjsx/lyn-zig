//! Security helpers shared by the HTTP layer, dev tooling and output code (common hardening baseline H-01..H-35).
//! Production detection, the local-dev request gate, header-value checks, local redirects, JSON-in-<script>
//! escaping, secret strength, and client-IP resolution behind trusted proxies.
const std = @import("std");
const Request = @import("request.zig").Request;

/// Minimum length (bytes) of any signing/encryption secret: session HMAC, API tokens, storage URLs, service mesh.
pub const min_secret_len: usize = 32;

pub const SecretError = error{WeakSecret};

/// Refuses secrets shorter than `min_secret_len` bytes (H-03). Call before keeping a secret.
pub fn requireSecret(secret: []const u8) SecretError!void {
    if (secret.len < min_secret_len) return error.WeakSecret;
}

/// `LYN_ENV` / `APP_ENV` value means production ("production" or "prod", case-insensitive).
pub fn isProductionValue(value: ?[]const u8) bool {
    const v = std.mem.trim(u8, value orelse return false, " \t\r\n");
    return std.ascii.eqlIgnoreCase(v, "production") or std.ascii.eqlIgnoreCase(v, "prod");
}

/// Production is explicit (H-02): `LYN_ENV` or `APP_ENV` set to production in the process environment.
pub fn isProductionEnv(environ: ?*const std.process.Environ.Map) bool {
    const m = environ orelse return false;
    return isProductionValue(m.get("LYN_ENV")) or isProductionValue(m.get("APP_ENV"));
}

/// Strips the port from a Host header value: "localhost:8080" -> "localhost", "[::1]:8080" -> "[::1]".
pub fn hostWithoutPort(host: []const u8) []const u8 {
    const h = std.mem.trim(u8, host, " \t");
    if (h.len > 0 and h[0] == '[') {
        const close = std.mem.indexOfScalar(u8, h, ']') orelse return h;
        return h[0 .. close + 1];
    }
    if (std.mem.lastIndexOfScalar(u8, h, ':')) |c| {
        if (std.mem.indexOfScalar(u8, h[0..c], ':') == null) return h[0..c];
    }
    return h;
}

/// Host header names a loopback host: localhost, *.localhost, 127.0.0.1, [::1] (any port).
pub fn isLoopbackHost(host: []const u8) bool {
    const h = hostWithoutPort(host);
    if (h.len == 0) return false;
    return std.ascii.eqlIgnoreCase(h, "localhost") or
        std.ascii.endsWithIgnoreCase(h, ".localhost") or
        std.mem.eql(u8, h, "127.0.0.1") or
        std.mem.eql(u8, h, "[::1]");
}

/// Why a request was refused by `devRequestRefusal`.
pub const DevRefusal = enum { not_loopback_peer, proxied, foreign_host, cross_site };

/// The gate in front of Studio, the dev Admin mode, dev quick-login and HMR (H-01). Allowed only when:
/// the real socket peer is loopback, no proxy forwarding headers are present (a local reverse proxy makes every
/// peer 127.0.0.1), the Host header is a loopback name (DNS rebinding), and the browser does not say cross-site.
/// Returns null when allowed.
pub fn devRequestRefusal(req: *const Request) ?DevRefusal {
    if (!req.isLoopback()) return .not_loopback_peer;
    const proxy_headers = [_][]const u8{ "x-forwarded-for", "x-real-ip", "forwarded", "x-forwarded-host" };
    for (proxy_headers) |h| if (req.header(h) != null) return .proxied;
    // A browser always sends Host, so DNS rebinding is caught here; a request with no Host at all can only come
    // from a non-browser client that already runs on this machine (the loopback peer check above).
    if (req.header("host")) |host| {
        if (!isLoopbackHost(host)) return .foreign_host;
    }
    if (req.header("sec-fetch-site")) |sfs| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, sfs, " "), "cross-site")) return .cross_site;
    }
    if (req.header("origin")) |origin| {
        if (!std.mem.eql(u8, origin, "null")) {
            const scheme_end = std.mem.indexOf(u8, origin, "://") orelse return .cross_site;
            if (!isLoopbackHost(origin[scheme_end + 3 ..])) return .cross_site;
        } else return .cross_site;
    }
    return null;
}

pub fn isDevRequestAllowed(req: *const Request) bool {
    return devRequestRefusal(req) == null;
}

/// A header value the framework may write: no CR, LF or NUL (H-08).
pub fn isSafeHeaderValue(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\r\n\x00") == null;
}

/// Text from a request as it may appear in a log line or on a terminal (H-40): control characters, DEL and
/// non-ASCII bytes become `\\xNN`, at most 512 bytes are kept. Returns "?" when out of memory.
pub fn logSafe(allocator: std.mem.Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s[0..@min(s.len, 512)]) |c| {
        if (c >= 0x20 and c < 0x7f) {
            out.append(allocator, c) catch return "?";
        } else {
            out.print(allocator, "\\x{x:0>2}", .{c}) catch return "?";
        }
    }
    if (s.len > 512) out.appendSlice(allocator, "...") catch return "?";
    return out.toOwnedSlice(allocator) catch "?";
}

/// A header/cookie name: RFC 7230 token characters only.
pub fn isToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
        if (!ok) return false;
    }
    return true;
}

/// A redirect target on this origin (H-09): starts with a single "/" and is not "//host" or "/\host", and has no
/// scheme, control characters or backslashes that browsers would normalise into another host.
pub fn isLocalRedirect(location: []const u8) bool {
    if (location.len == 0 or location[0] != '/') return false;
    if (location.len >= 2 and (location[1] == '/' or location[1] == '\\')) return false;
    for (location) |c| {
        if (c < 0x20 or c == 0x7f or c == '\\') return false;
    }
    return true;
}

/// Appends JSON for embedding inside an HTML <script> element (H-27): `<`, `>`, `&` and U+2028/U+2029 become
/// \u escapes, which only occur inside JSON strings in valid JSON, so the value parses the same.
pub fn appendScriptJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), json: []const u8) !void {
    var i: usize = 0;
    while (i < json.len) : (i += 1) {
        const c = json[i];
        switch (c) {
            '<' => try out.appendSlice(allocator, "\\u003c"),
            '>' => try out.appendSlice(allocator, "\\u003e"),
            '&' => try out.appendSlice(allocator, "\\u0026"),
            0xE2 => {
                if (i + 2 < json.len and json[i + 1] == 0x80 and (json[i + 2] == 0xA8 or json[i + 2] == 0xA9)) {
                    try out.appendSlice(allocator, if (json[i + 2] == 0xA8) "\\u2028" else "\\u2029");
                    i += 2;
                } else try out.append(allocator, c);
            },
            else => try out.append(allocator, c),
        }
    }
}

pub fn scriptJsonAlloc(allocator: std.mem.Allocator, json: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendScriptJson(allocator, &out, json);
    return out.toOwnedSlice(allocator);
}

/// Copies `s` replacing invalid UTF-8 sequences with U+FFFD, so std.json writes a string (not an array of numbers).
pub fn sanitizeUtf8Alloc(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        }
        try out.appendSlice(allocator, s[i .. i + n]);
        i += n;
    }
    return out.toOwnedSlice(allocator);
}

/// Compares two secrets in constant time (for equal lengths; the length itself is not secret here because both
/// sides are first reduced to SHA-256 digests).
pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    var da: [32]u8 = undefined;
    var db: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(a, &da, .{});
    std.crypto.hash.sha2.Sha256.hash(b, &db, .{});
    return std.crypto.timing_safe.eql([32]u8, da, db);
}

/// Resolves the client IP from `X-Forwarded-For` only when the socket peer is a configured trusted proxy (H-12):
/// walks the list right to left and returns the first address that is not itself a trusted proxy.
pub fn clientIpFromForwarded(peer: []const u8, xff: ?[]const u8, trusted_proxies: []const []const u8) []const u8 {
    if (!isTrustedProxy(peer, trusted_proxies)) return peer;
    const list = xff orelse return peer;
    var end: usize = list.len;
    while (end > 0) {
        const start = if (std.mem.lastIndexOfScalar(u8, list[0..end], ',')) |c| c + 1 else 0;
        const ip = std.mem.trim(u8, list[start..end], " \t");
        if (ip.len > 0 and !isTrustedProxy(ip, trusted_proxies)) return ip;
        if (start == 0) break;
        end = start - 1;
    }
    return peer;
}

/// Room for what `rateLimitAddress` returns.
pub const rate_key_len: usize = 64;

/// The part of a client address to count attempts by: an IPv4 address as it is, an IPv6 address by its /64 (one
/// customer has the whole /64, and could use a new address for each attempt), an IPv4-mapped one as IPv4 (H-45).
pub fn rateLimitAddress(buf: *[rate_key_len]u8, ip: []const u8) []const u8 {
    const no_zone = if (std.mem.indexOfScalar(u8, ip, '%')) |z| ip[0..z] else ip;
    if (std.mem.indexOfScalar(u8, no_zone, ':') == null) return ip;
    const addr = std.Io.net.Ip6Address.parse(no_zone, 0) catch return ip;
    const b = addr.bytes;
    if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) {
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ b[12], b[13], b[14], b[15] }) catch ip;
    }
    return std.fmt.bufPrint(buf, "{x:0>4}:{x:0>4}:{x:0>4}:{x:0>4}::/64", .{
        std.mem.readInt(u16, b[0..2], .big), std.mem.readInt(u16, b[2..4], .big),
        std.mem.readInt(u16, b[4..6], .big), std.mem.readInt(u16, b[6..8], .big),
    }) catch ip;
}

fn isTrustedProxy(ip: []const u8, trusted: []const []const u8) bool {
    for (trusted) |t| {
        if (std.mem.eql(u8, t, ip)) return true;
        // Prefix form "10.0." trusts a range.
        if (t.len > 0 and (t[t.len - 1] == '.' or t[t.len - 1] == ':') and std.mem.startsWith(u8, ip, t)) return true;
    }
    return false;
}

test "security helpers: production, hosts, redirects, script JSON, secrets, proxies" {
    const a = std.testing.allocator;
    try std.testing.expect(isProductionValue("Production"));
    try std.testing.expect(isProductionValue("prod"));
    try std.testing.expect(!isProductionValue("local"));
    try std.testing.expect(!isProductionValue(null));

    try std.testing.expect(isLoopbackHost("localhost:8080"));
    try std.testing.expect(isLoopbackHost("[::1]:8080"));
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(!isLoopbackHost("evil.example:8080"));
    try std.testing.expect(!isLoopbackHost("127.0.0.1.evil.example"));

    try std.testing.expect(isLocalRedirect("/dashboard?x=1"));
    try std.testing.expect(!isLocalRedirect("//evil.example/x"));
    try std.testing.expect(!isLocalRedirect("/\\evil.example"));
    try std.testing.expect(!isLocalRedirect("https://evil.example"));
    try std.testing.expect(!isLocalRedirect("/a\r\nSet-Cookie: x=1"));

    const sj = try scriptJsonAlloc(a, "{\"u\":\"</script><b>&\u{2028}\"}");
    defer a.free(sj);
    try std.testing.expectEqualStrings("{\"u\":\"\\u003c/script\\u003e\\u003cb\\u003e\\u0026\\u2028\"}", sj);

    try std.testing.expectError(error.WeakSecret, requireSecret("short"));
    try requireSecret("0123456789abcdef0123456789abcdef");

    try std.testing.expectEqualStrings("203.0.113.9", clientIpFromForwarded("127.0.0.1", "203.0.113.9, 10.0.0.2", &.{ "127.0.0.1", "10.0." }));
    try std.testing.expectEqualStrings("198.51.100.1", clientIpFromForwarded("198.51.100.1", "203.0.113.9", &.{"127.0.0.1"}));

    var kb: [rate_key_len]u8 = undefined;
    try std.testing.expectEqualStrings("203.0.113.9", rateLimitAddress(&kb, "203.0.113.9"));
    try std.testing.expectEqualStrings("203.0.113.9", rateLimitAddress(&kb, "::ffff:203.0.113.9"));
    try std.testing.expectEqualStrings("2001:0db8:0001:0002::/64", rateLimitAddress(&kb, "2001:db8:1:2:aaaa::1"));
    try std.testing.expectEqualStrings("2001:0db8:0001:0002::/64", rateLimitAddress(&kb, "2001:db8:1:2:bbbb::2"));
    try std.testing.expectEqualStrings("not an address", rateLimitAddress(&kb, "not an address"));

    const fixed = try sanitizeUtf8Alloc(a, "a\xffb");
    defer a.free(fixed);
    try std.testing.expectEqualStrings("a\u{FFFD}b", fixed);
    try std.testing.expect(constantTimeEql("same", "same"));
    try std.testing.expect(!constantTimeEql("same", "diff"));
}

/// True when `full_path` (after resolving symlinks) is inside `root` (after resolving symlinks) (H-10/H-30).
/// A missing file returns false.
pub fn pathWithinRoot(io: std.Io, allocator: std.mem.Allocator, root: []const u8, full_path: []const u8) bool {
    const real_root = std.Io.Dir.cwd().realPathFileAlloc(io, root, allocator) catch return false;
    defer allocator.free(real_root);
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, full_path, allocator) catch return false;
    defer allocator.free(real);
    if (!std.mem.startsWith(u8, real, real_root)) return false;
    return real.len == real_root.len or real[real_root.len] == std.fs.path.sep or
        (real_root.len > 0 and real_root[real_root.len - 1] == std.fs.path.sep);
}
