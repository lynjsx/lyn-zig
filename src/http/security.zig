//! Security helpers shared by the HTTP layer, dev tooling and output code (common hardening baseline H-01..H-35).
//! Production detection, the local-dev request gate, header-value checks, local redirects, JSON-in-<script>
//! escaping, secret strength, and client-IP resolution behind trusted proxies.
const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const isLoopbackAddress = @import("request.zig").isLoopbackAddress;

/// Minimum length (bytes) of any signing/encryption secret: session HMAC, API tokens, storage URLs, service mesh.
pub const min_secret_len: usize = 32;

pub const SecretError = error{WeakSecret};

/// Refuses secrets shorter than `min_secret_len` bytes (H-03). Call before keeping a secret.
pub fn requireSecret(secret: []const u8) SecretError!void {
    if (secret.len < min_secret_len) return error.WeakSecret;
}

fn isOneOf(value: []const u8, names: []const []const u8) bool {
    const v = std.mem.trim(u8, value, " \t\r\n");
    for (names) |n| if (std.ascii.eqlIgnoreCase(v, n)) return true;
    return false;
}

/// Whether a value of `LYN_ENV` or `APP_ENV` means production: `production` and `prod`, and every name that isn't one of
/// `development`, `dev`, `local`, `test` and `testing` (`staging`, or a misspelled `prodution`), in any case of the
/// letters. Nothing, or an empty value, doesn't.
pub fn isProductionValue(value: ?[]const u8) bool {
    return !isOneOf(value orelse return false, &.{ "", "development", "dev", "local", "test", "testing" });
}

/// Whether a value counts as production only because nobody knows the name.
pub fn isUnknownStage(value: ?[]const u8) bool {
    return isProductionValue(value) and !isOneOf(value.?, &.{ "production", "prod" });
}

/// Whether `LYN_ENV` or `APP_ENV` in the process environment means production (H-02).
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

/// A Host header (or a name with a port) of this computer: localhost, *.localhost or a loopback address like 127.0.0.1
/// and [::1], with any port. Compared whole: `127.evil.example` and `localhost.evil.example` are somebody's names.
pub fn isLoopbackHost(host: []const u8) bool {
    const name = nameOf(host) orelse return false;
    if (isThisComputer(name)) return true;
    if (name.len <= ".localhost".len or !std.ascii.endsWithIgnoreCase(name, ".localhost")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._", c) == null) return false;
    return true;
}

fn isThisComputer(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "localhost") or isLoopbackAddress(name);
}

/// The name or address in `localhost:80`, `127.0.0.1:80`, `[::1]:80` or `::1`; null for anything more or less.
fn nameOf(text: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0) return null;
    var name = t;
    var port: []const u8 = "";
    if (t[0] == '[') {
        const close = std.mem.indexOfScalar(u8, t, ']') orelse return null;
        name = t[1..close];
        if (std.mem.indexOfScalar(u8, name, ':') == null) return null;
        port = t[close + 1 ..];
        if (port.len > 0 and port[0] != ':') return null;
    } else if (std.mem.countScalar(u8, t, ':') == 1) {
        const colon = std.mem.indexOfScalar(u8, t, ':').?;
        name = t[0..colon];
        port = t[colon..];
    }
    if (port.len > 0) for (port[1..]) |c| if (!std.ascii.isDigit(c)) return null;
    return name;
}

/// Under which names, besides this computer's own, Studio or the Admin Console may be opened (`LYN_STUDIO_HOSTS`,
/// `LYN_ADMIN_HOSTS`: names with commas between them). An address can't be rebound to another computer, a name can.
pub const Names = struct {
    any_address: bool = false,
    allowed: ?[]const u8 = null,
    /// The same, as the app's code lists them
    also: []const []const u8 = &.{},

    pub fn accept(self: Names, host: []const u8) bool {
        if (isLoopbackHost(host)) return true;
        const name = nameOf(host) orelse return false;
        if (self.any_address) if (std.Io.net.IpAddress.parse(name, 0)) |_| return true else |_| {};
        return self.lists(host);
    }

    pub fn lists(self: Names, host: []const u8) bool {
        const name = nameOf(host) orelse return false;
        var it = std.mem.splitScalar(u8, self.allowed orelse "", ',');
        while (it.next()) |one| if (is(one, name)) return true;
        for (self.also) |one| if (is(one, name)) return true;
        return false;
    }

    fn is(one: []const u8, name: []const u8) bool {
        const n = nameOf(one) orelse return false;
        return n.len > 0 and std.ascii.eqlIgnoreCase(n, name);
    }

    pub fn any(self: Names) bool {
        return self.also.len > 0 or std.mem.trim(u8, self.allowed orelse "", " ,\t").len > 0;
    }
};

/// Why a request was refused by `devRequestRefusal`.
pub const DevRefusal = enum { not_loopback_peer, proxied, foreign_host, cross_site };

/// The gate in front of Studio, the dev Admin mode, dev quick-login and HMR (H-01): only the developer, at this
/// computer. Returns null when allowed, which takes all of:
/// - the address that connected is loopback. Not the one that `App.trusted_proxies` takes from a header; and without a
///   known address nobody can say who it is;
/// - no header names somebody elsewhere (see `elsewhereHeader`): a tunnel or a proxy on this computer connects from
///   127.0.0.1 too, for visitors anywhere;
/// - the Host header is a name of this computer (DNS rebinding), and the browser does not say cross-site.
/// What passes on no address can't be told from a browser here: raw TCP (`ssh -R`, `ngrok tcp`, a port forwarded in a
/// router), and a proxy that isn't set to send X-Forwarded-For, such as nginx with only `proxy_pass`.
pub fn devRequestRefusal(req: *const Request) ?DevRefusal {
    return devRequestRefusalAs(req, .{});
}

/// The same, for pages that may be opened under more names than localhost.
pub fn devRequestRefusalAs(req: *const Request, names: Names) ?DevRefusal {
    if (!isLoopbackAddress(req.peer_ip orelse req.remote_ip)) return .not_loopback_peer;
    if (elsewhereHeaderAs(req, names) != null) return .proxied;
    // A browser always sends Host, so DNS rebinding is caught here; a request with no Host at all can only come
    // from a non-browser client that already runs on this machine (the loopback peer check above).
    if (!isHostAccepted(req, names)) return .foreign_host;
    if (isCrossSite(req)) return .cross_site;
    for (req.headers.items) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "origin")) continue;
        if (!names.accept(hostOfOrigin(h.value) orelse return .cross_site)) return .cross_site;
    }
    return null;
}

/// Every Host header is a name that these are.
pub fn isHostAccepted(req: *const Request, names: Names) bool {
    for (req.headers.items) |h| if (std.ascii.eqlIgnoreCase(h.name, "host") and !names.accept(h.value)) return false;
    return true;
}

/// The browser says that another site made the request, or a word that no browser says.
pub fn isCrossSite(req: *const Request) bool {
    for (req.headers.items) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "sec-fetch-site")) continue;
        const v = std.mem.trim(u8, h.value, " \t");
        for ([_][]const u8{ "same-origin", "same-site", "none" }) |ok| {
            if (std.ascii.eqlIgnoreCase(v, ok)) break;
        } else return true;
    }
    return false;
}

/// The request comes from the page itself: `Sec-Fetch-Site`, when it is sent, says so, and so does `Origin`.
pub fn isOwnPage(req: *const Request) bool {
    for (req.headers.items) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "sec-fetch-site")) continue;
        const v = std.mem.trim(u8, h.value, " \t");
        if (!std.ascii.eqlIgnoreCase(v, "same-origin") and !std.ascii.eqlIgnoreCase(v, "none")) return false;
    }
    return isOwnOrigin(req);
}

/// `Origin`, when it is sent and says something, has the host and port of `Host`: another program of this computer has
/// a page at another port.
pub fn isOwnOrigin(req: *const Request) bool {
    for (req.headers.items) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "origin") or std.mem.eql(u8, h.value, "null")) continue;
        const from = hostOfOrigin(h.value) orelse return false;
        const default: []const u8 = if (std.ascii.startsWithIgnoreCase(h.value, "https:")) "443" else "80";
        const host = req.header("host") orelse return false;
        if (!std.ascii.eqlIgnoreCase(nameOf(from) orelse return false, nameOf(host) orelse return false)) return false;
        if (!std.mem.eql(u8, portOf(from) orelse default, portOf(host) orelse default)) return false;
    }
    return true;
}

fn hostOfOrigin(origin: []const u8) ?[]const u8 {
    const end = std.mem.indexOf(u8, origin, "://") orelse return null;
    return origin[end + 3 ..];
}

fn portOf(host: []const u8) ?[]const u8 {
    const h = std.mem.trim(u8, host, " \t");
    const name = hostWithoutPort(h);
    if (name.len == h.len or name.len + 1 == h.len) return null;
    return h[name.len + 1 ..];
}

pub fn isDevRequestAllowed(req: *const Request) bool {
    return devRequestRefusal(req) == null;
}

/// Whether a development server may tell this visitor what went wrong (an error's name and message, paths, source lines):
/// only the developer, at this computer. A link on another site, or a sign-in that comes back from its provider, opens in
/// the developer's own browser as well, and that site can't read the page.
pub fn mayReadErrors(req: *const Request) bool {
    const why = devRequestRefusal(req) orelse return true;
    return why == .cross_site and req.header("origin") == null and std.ascii.eqlIgnoreCase(req.header("sec-fetch-mode") orelse "", "navigate");
}

/// What everybody else is told, on a page of a development server.
pub const where_errors_are = "The developer finds what went wrong in the terminal of this server, or here at localhost in a browser on the same computer.";

/// The 403 for a request that `devRequestRefusal` refuses: `{"error": what}`, and which header told, if one did.
pub fn devRefusalResponse(req: *const Request, what: []const u8) !Response {
    return devRefusalResponseAs(req, .{}, what);
}

pub fn devRefusalResponseAs(req: *const Request, names: Names, what: []const u8) !Response {
    const text = try devRefusalText(req.allocator, req, names, what);
    defer req.allocator.free(text);
    return Response.jsonValue(req.allocator, 403, .{ .@"error" = text });
}

/// `what`, and which header told that the visitor is elsewhere, if one did.
pub fn devRefusalText(allocator: std.mem.Allocator, req: *const Request, names: Names, what: []const u8) ![]u8 {
    const name = elsewhereHeaderAs(req, names) orelse return allocator.dupe(u8, what);
    return std.fmt.allocPrint(allocator, "{s}. This request came through a proxy or tunnel (its header {s} names something else than this computer): open it at localhost, on the port that lynz serve shows", .{ what, name[0..@min(name.len, 64)] });
}

/// The name of the first header that says the request was made for somebody elsewhere, or null. Every address in the
/// headers that tunnels and proxies send has to be this computer's, and one that can't be read is not. Each header of a
/// name counts, not only the first. Headers never make a visitor local, only less so.
pub fn elsewhereHeader(req: *const Request) ?[]const u8 {
    return elsewhereHeaderAs(req, .{});
}

fn elsewhereHeaderAs(req: *const Request, names: Names) ?[]const u8 {
    for (req.headers.items) |h| {
        const value = std.mem.trim(u8, h.value, " \t");
        if (value.len == 0) continue;
        const local = if (nameEndsWith(h.name, "forwarded") and h.name.len == "forwarded".len)
            isLocalForwarded(req, names, value)
        else if (nameEndsWith(h.name, "forwarded-host")) blk: {
            // A tunnel that asks for localhost says here which name the visitor used
            var parts = std.mem.splitScalar(u8, value, ',');
            while (parts.next()) |part| {
                const p = unquoted(part);
                if (p.len > 0 and !isNameOf(req, names, p)) break :blk false;
            }
            break :blk true;
        } else for (address_headers) |end| {
            if (nameEndsWith(h.name, end)) break allLocal(value, isLocalHop);
        } else true;
        if (!local) return h.name;
    }
    return null;
}

/// A name of this computer, or the same one that `Host` has and that may be used.
fn isNameOf(req: *const Request, names: Names, name: []const u8) bool {
    if (isLoopbackHost(name)) return true;
    const host = req.header("host") orelse return false;
    return names.accept(host) and std.ascii.eqlIgnoreCase(nameOf(name) orelse return false, nameOf(host) orelse return false);
}

/// How the names of the headers end that hold the visitor's address: X-Forwarded-For, X-Original-Forwarded-For, X-Real-IP,
/// CF-Connecting-IP, True-Client-IP, X-Client-IP, X-Cluster-Client-IP, Fly-Client-IP...
const address_headers = [_][]const u8{ "forwarded-for", "real-ip", "connecting-ip", "client-ip" };

/// X_Forwarded_For and X.Forwarded.For are X-Forwarded-For to servers that fold names.
fn nameEndsWith(name: []const u8, end: []const u8) bool {
    if (name.len < end.len) return false;
    for (name[name.len - end.len ..], end) |c, e| {
        if ((if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else '-') != e) return false;
    }
    return true;
}

/// Every part of a list with commas; an empty one says nothing.
fn allLocal(list: []const u8, isLocal: *const fn ([]const u8) bool) bool {
    var parts = std.mem.splitScalar(u8, list, ',');
    while (parts.next()) |part| {
        const p = unquoted(part);
        if (p.len > 0 and !isLocal(p)) return false;
    }
    return true;
}

fn unquoted(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len < 2 or t[0] != '"' or t[t.len - 1] != '"') return t;
    return std.mem.trim(u8, t[1 .. t.len - 1], " \t");
}

/// One address of this computer, maybe with a port. Two addresses, `unknown`, `_hidden` and an open quote are not.
fn isLocalHop(hop: []const u8) bool {
    return isThisComputer(nameOf(hop) orelse return false);
}

/// One `name=value` of Forwarded, the value without its quotes. Null when there is anything else: nobody can say then
/// what a proxy wrote, and what the visitor.
fn forwardedPair(text: []const u8) ?struct { name: []const u8, value: []const u8 } {
    const eq = std.mem.indexOfScalar(u8, text, '=') orelse return null;
    const name = std.mem.trim(u8, text[0..eq], " \t");
    const value = unquoted(text[eq + 1 ..]);
    if (!isToken(name) or std.mem.indexOfAny(u8, value, "\" \t\\") != null) return null;
    return .{ .name = name, .value = value };
}

/// Forwarded (RFC 7239): each proxy on the way says for whom, and it is this computer; and so is the `host` that the
/// visitor asked for, when it is said. Separators in quotes count too, so that a quote which the visitor left open can't
/// hide what the proxy wrote after it; and a header that isn't made of names and values says nothing good.
fn isLocalForwarded(req: *const Request, names: Names, value: []const u8) bool {
    var elements = std.mem.splitScalar(u8, value, ',');
    while (elements.next()) |element| {
        if (std.mem.trim(u8, element, " \t").len == 0) continue;
        var said = false;
        var pairs = std.mem.splitScalar(u8, element, ';');
        while (pairs.next()) |pair| {
            if (std.mem.trim(u8, pair, " \t").len == 0) continue;
            const p = forwardedPair(pair) orelse return false;
            if (std.ascii.eqlIgnoreCase(p.name, "host") and !isNameOf(req, names, p.value)) return false;
            if (!std.ascii.eqlIgnoreCase(p.name, "for")) continue;
            if (!isLocalHop(p.value)) return false;
            said = true;
        }
        if (!said) return false;
    }
    return true;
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
    for ([_]?[]const u8{ null, "", "  ", "development", "dev", " Local ", "TEST", "testing\r" }) |v| {
        try std.testing.expect(!isProductionValue(v));
        try std.testing.expect(!isUnknownStage(v));
    }
    // A name that nobody knows is production, and is told
    for ([_][]const u8{ "staging", "prodution", "live", "develop", "production# live" }) |v| {
        try std.testing.expect(isProductionValue(v));
        try std.testing.expect(isUnknownStage(v));
    }
    try std.testing.expect(!isUnknownStage(" PROD "));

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
    // (a browser leaves tabs and lines out of an address, so each of these would be //evil.example)
    for ([_][]const u8{ "/\t/evil.example", "/\n/evil.example", "/\r/evil.example", "/\x00/evil.example", "/\t\\evil.example", "\t//evil.example", "/\\/evil.example", "\\\\evil.example", "" }) |away| {
        std.testing.expect(!isLocalRedirect(away)) catch |err| {
            std.debug.print("{f} counts as an address of this app\n", .{std.ascii.hexEscape(away, .lower)});
            return err;
        };
    }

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

test "addresses and names of this computer (H-01)" {
    for ([_][]const u8{ "127.0.0.1", "127.8.9.10", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1", "::FFFF:7f00:1", " 127.0.0.1\t" }) |ip| {
        errdefer std.debug.print("{s}\n", .{ip});
        try std.testing.expect(isLoopbackAddress(ip));
    }
    for ([_][]const u8{
        "",            "128.0.0.1",         "10.0.0.1",    "0.0.0.0",     "::",                  "::2",              "::ffff:10.0.0.1",
        "::127.0.0.1", "1::1",              "2001:db8::1", "127.1",       "127.0.0.1.evil.test", "127.evil.example", "127.0.0.256",
        "0177.0.0.1",  "127.0.0.01",        "127.0.0.+1",  "127.0.0.1_0", "0x7f.0.0.1",          "2130706433",       "127.0.0.0/8",
        "::1%lo0",     "::ffff:127.0.0.01", "unknown",     "[::1]",       "127.0.0.1\x00",       "\xff",             "127.0.0.1 127.0.0.1",
    }) |ip| {
        errdefer std.debug.print("{s}\n", .{ip});
        try std.testing.expect(!isLoopbackAddress(ip));
    }
    for ([_][]const u8{ "localhost", "LOCALHOST:8080", "localhost:", "app.localhost", "a-b.c_d.LocalHost:80", "127.0.0.1:80", "127.0.0.2", "[::1]", "[::1]:80", "::1" }) |host| {
        errdefer std.debug.print("{s}\n", .{host});
        try std.testing.expect(isLoopbackHost(host));
    }
    for ([_][]const u8{
        "",          ":80",                 ".localhost",    "[]",             "[::1",             "[::1]x",              "[::1]:x",              "[127.0.0.1]",
        "evil.test", "localhost.evil.test", "evillocalhost", "localhost:x",    "127.evil.example", "localhost@evil.test", "evil.test/.localhost", "192.168.1.5",
        "0.0.0.0",   "[2001:db8::1]",       "localhost\x00", "\xff.localhost", "localhost:80:80",
    }) |host| {
        errdefer std.debug.print("{s}\n", .{host});
        try std.testing.expect(!isLoopbackHost(host));
    }
}

test "a visitor is local only when every header of a tunnel or proxy says so (H-01)" {
    const T = struct {
        const H = [2][]const u8;
        fn refusal(peer: []const u8, headers: []const H) !?DevRefusal {
            var req = try Request.init(std.testing.allocator, "GET", "/_lyn/studio");
            defer req.deinit();
            req.remote_ip = peer;
            for (headers) |h| try req.addHeader(h[0], h[1]);
            return devRequestRefusal(&req);
        }
        fn expect(want: ?DevRefusal, peer: []const u8, headers: []const H) !void {
            errdefer std.debug.print("from {s}: {f}\n", .{ peer, std.json.fmt(headers, .{}) });
            try std.testing.expectEqual(want, try refusal(peer, headers));
        }
    };
    // What reaches the app for visitors of a tunnel or a proxy that asks for localhost
    for ([_][]const T.H{
        &.{.{ "X-Forwarded-For", "203.0.113.9" }},
        &.{.{ "x-forwarded-for", "2001:db8::7" }},
        &.{.{ "X-Real-IP", "203.0.113.9" }},
        &.{.{ "CF-Connecting-IP", "203.0.113.9" }},
        &.{.{ "True-Client-IP", "203.0.113.9" }},
        &.{.{ "X-Client-IP", "203.0.113.9" }},
        &.{.{ "X-Cluster-Client-IP", "203.0.113.9" }},
        &.{.{ "Fly-Client-IP", "203.0.113.9" }},
        // The visitor wrote the first of two, or the tunnel did
        &.{ .{ "X-Forwarded-For", "127.0.0.1" }, .{ "X-Forwarded-For", "203.0.113.9" } },
        &.{ .{ "X-Forwarded-For", "203.0.113.9" }, .{ "X-Forwarded-For", "127.0.0.1" } },
        &.{ .{ "X-Forwarded-For", "" }, .{ "X-Forwarded-For", "203.0.113.9" } },
        &.{ .{ "X-Forwarded-For", "127.0.0.1" }, .{ "CF-Connecting-IP", "203.0.113.9" } },
        &.{ .{ "X-Forwarded-For", "127.0.0.1" }, .{ "X_Forwarded.For", "203.0.113.9" } },
        &.{ .{ "X-Forwarded-For", "127.0.0.1" }, .{ "X-Original-Forwarded-For", "203.0.113.9" } },
        // A list, and what is no address
        &.{.{ "X-Forwarded-For", "127.0.0.1, 203.0.113.9" }},
        &.{.{ "X-Forwarded-For", "203.0.113.9:4000, 127.0.0.1" }},
        &.{.{ "X-Forwarded-For", "127.0.0.1:80 203.0.113.9" }},
        &.{.{ "X-Forwarded-For", "127.0.0.1:x" }},
        &.{.{ "X-Forwarded-For", "[127.0.0.1" }},
        &.{.{ "X-Forwarded-For", "127.evil.example" }},
        &.{.{ "X-Forwarded-For", "app.localhost" }},
        &.{.{ "X-Forwarded-For", "unknown" }},
        &.{.{ "X-Forwarded-For", "\xff" }},
        &.{.{ "Forwarded", "for=127.0.0.1, for=\"[2001:db8::7]:4711\";proto=https" }},
        &.{.{ "forwarded", "proto=https; For = 203.0.113.9" }},
        &.{.{ "Forwarded", "for=_hidden" }},
        &.{.{ "Forwarded", "for=127.0.0.1 203.0.113.9" }},
        &.{.{ "Forwarded", "for=127.0.0.1;for=203.0.113.9" }},
        &.{.{ "Forwarded", "for=\"127.0.0.1\"x" }},
        // A quote that the visitor left open doesn't swallow what the proxy adds
        &.{.{ "Forwarded", "for=\"127.0.0.1:, for=\"203.0.113.9:4711\"" }},
        &.{.{ "Forwarded", "for=127.0.0.1;by=\", for=203.0.113.9" }},
        &.{.{ "Forwarded", "for=\"127.0.0.1" }},
        // More than names and values: what the proxy wrote can't be told from what the visitor did
        &.{.{ "Forwarded", "for=127.0.0.1;proto=https for=203.0.113.9" }},
        &.{.{ "Forwarded", "for=127.0.0.1;by=\"x\" for=203.0.113.9" }},
        &.{.{ "Forwarded", "for=127.0.0.1;by=\"\\\"; for=203.0.113.9\"" }},
        &.{.{ "Forwarded", "for=127.0.0.1; by 203.0.113.9" }},
        &.{.{ "Forwarded", "for=127.0.0.1;203.0.113.9" }},
        &.{.{ "Forwarded", "for=127.0.0.1;b\"y=x" }},
        &.{.{ "Forwarded", "for=127.0.0.1;ext=\"a, for=203.0.113.9" }},
        &.{.{ "Forwarded", "for=\"\"" }},
        // It doesn't say for whom
        &.{.{ "Forwarded", "proto=https;host=localhost" }},
        &.{.{ "Forwarded", "for=127.0.0.1, proto=https;by=10.0.0.1" }},
        &.{.{ "Forwarded", "for=" }},
        // Only the name that the visitor used
        &.{.{ "X-Forwarded-Host", "abc.example-tunnel.dev" }},
        &.{ .{ "X-Forwarded-For", "127.0.0.1" }, .{ "X-Forwarded-Host", "localhost, abc.example-tunnel.dev" } },
        &.{ .{ "Host", "localhost" }, .{ "Forwarded", "for=127.0.0.1;host=abc.example-tunnel.dev" } },
        &.{ .{ "Host", "abc.example-tunnel.dev" }, .{ "X-Forwarded-Host", "abc.example-tunnel.dev" } },
    }) |headers| {
        try T.expect(.proxied, "127.0.0.1", headers);
    }
    // The developer, also through a proxy on this computer. No header makes anybody else local
    for ([_][]const T.H{
        &.{},
        &.{ .{ "Host", "localhost:8080" }, .{ "Origin", "http://localhost:8080" }, .{ "Sec-Fetch-Site", "same-origin" } },
        &.{.{ "Host", "[::1]:8080" }},
        &.{ .{ "Host", "localhost" }, .{ "X-Forwarded-For", "127.0.0.1" }, .{ "X-Forwarded-Host", "localhost:8080" }, .{ "X-Forwarded-Proto", "http" } },
        &.{ .{ "Host", "app.localhost" }, .{ "Forwarded", "for = \"[::1]:4711\" ; proto=http , For=127.0.0.1;by=\"10.0.0.1\"," }, .{ "X-Real-IP", "::1" } },
        &.{ .{ "Host", "localhost" }, .{ "X-Forwarded-For", "::1, , \"127.0.0.1:9000\"" }, .{ "Via", "1.1 local" } },
        &.{ .{ "Host", "localhost" }, .{ "Forwarded", ";for=127.0.0.1; ;proto=https;secret=_a.b-c;host=\"localhost:8080\";" } },
        &.{ .{ "Host", "localhost" }, .{ "X-Forwarded-For", "" }, .{ "X-Real-IP", " " }, .{ "X-Forwarded-For-Note", "203.0.113.9" } },
    }) |headers| {
        try T.expect(null, "127.0.0.1", headers);
        try T.expect(null, "::ffff:127.0.0.1", headers);
        for ([_][]const u8{ "192.168.1.20", "2001:db8::7", "", "unknown" }) |peer| try T.expect(.not_loopback_peer, peer, headers);
    }
    // Each Host header counts, whatever the server makes of two
    try T.expect(.foreign_host, "127.0.0.1", &.{ .{ "Host", "localhost" }, .{ "Host", "evil.example" } });
    for ([_][]const u8{ "evil.example", "127.evil.example", "local\x00host", "\xff", "" }) |host| try T.expect(.foreign_host, "127.0.0.1", &.{.{ "Host", host }});
    for ([_]T.H{ .{ "Sec-Fetch-Site", "cross-site" }, .{ "Origin", "null" }, .{ "Origin", "\xff" }, .{ "Origin", "https://localhost.evil.example" } }) |h| try T.expect(.cross_site, "127.0.0.1", &.{h});

    var req = try Request.init(std.testing.allocator, "GET", "/");
    defer req.deinit();
    try std.testing.expectEqual(@as(?DevRefusal, .not_loopback_peer), devRequestRefusal(&req)); // nobody said who connected

    // The refusal names the header, and not all of a long name
    var plain = try devRefusalResponse(&req, "No");
    defer plain.deinit();
    try std.testing.expectEqual(@as(u16, 403), plain.status);
    try std.testing.expectEqualStrings("{\"error\":\"No\"}", plain.body);
    try req.addHeader("Fly-Client-IP", "<203.0.113.9>");
    var named = try devRefusalResponse(&req, "No");
    defer named.deinit();
    try std.testing.expect(std.mem.indexOf(u8, named.body, "(its header Fly-Client-IP names") != null);
    try std.testing.expect(std.mem.indexOf(u8, named.body, "203.0.113.9") == null);
    req.headers.items[0].name = @as([5000]u8, @splat('a')) ++ "-client-ip";
    var long = try devRefusalResponse(&req, "No");
    defer long.deinit();
    try std.testing.expect(long.body.len < 300);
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
