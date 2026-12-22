//! Mail & Notifications Engine: `.lynz` Node HTML emails, attachments, header-injection guard,
//! SMTP with TLS, the HTTP APIs of Resend, Postmark and Mailgun, mail sent by the queue worker, and a fake for tests.
//! In an app: `try lyn.mail.send(.{ .to = ..., .subject = ..., .text_body = ... })` (docs/mail.md).
const std = @import("std");
const node_mod = @import("../core/node.zig");
const security = @import("../http/security.zig");
const deadline_mod = @import("../core/deadline.zig");
const outbound = @import("../core/outbound.zig");
const client = @import("../http/client.zig");
const running = @import("../core/running.zig");
const queue_mod = @import("../queue/queue.zig");
const sync_mod = @import("../core/sync.zig");
const env_mod = @import("../config/env.zig");

pub const Attachment = struct {
    filename: []const u8,
    content_type: []const u8,
    data: []const u8,
};

pub const Message = struct {
    /// Empty for the mailer's own address (`MAIL_FROM`)
    from: []const u8 = "",
    to: []const u8,
    subject: []const u8,
    text_body: []const u8 = "",
    html_body: []const u8 = "",
    reply_to: ?[]const u8 = null,
    attachments: []const Attachment = &.{},

    /// Rejects CR/LF/NUL injection in header fields, addresses that could add SMTP parameters, and attachment
    /// names or types that could break out of their MIME header (H-28).
    pub fn validateHeaders(self: Message) !void {
        const fields = [_][]const u8{ self.from, self.to, self.subject, self.reply_to orelse "" };
        for (fields) |f| {
            if (std.mem.indexOfAny(u8, f, "\r\n\x00") != null) return error.HeaderInjectionDetected;
        }
        if (self.to.len == 0 or self.from.len == 0) return error.MissingAddress;
        _ = try envelopeAddress(self.from);
        _ = try envelopeAddress(self.to);
        for (self.attachments) |att| try validateAttachment(att);
    }

    pub fn buildMime(self: Message, allocator: std.mem.Allocator) ![]u8 {
        try self.validateHeaders();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.writeMime(allocator, &out);
        return out.toOwnedSlice(allocator);
    }

    /// A boundary derived from the content, so message text can't guess and close it.
    fn boundaryFor(self: Message) [40]u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(self.text_body);
        h.update(self.html_body);
        for (self.attachments) |att| {
            h.update(att.filename);
            h.update(att.data);
        }
        var digest: [32]u8 = undefined;
        h.final(&digest);
        var out: [40]u8 = undefined;
        @memcpy(out[0..8], "lyn-mix-");
        const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
        @memcpy(out[8..40], &hex);
        return out;
    }

    fn writeMime(self: Message, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        const boundary_buf = self.boundaryFor();
        const boundary: []const u8 = &boundary_buf;
        try out.appendSlice(allocator, "From: ");
        try out.appendSlice(allocator, self.from);
        try out.appendSlice(allocator, "\r\nTo: ");
        try out.appendSlice(allocator, self.to);
        try out.appendSlice(allocator, "\r\nSubject: ");
        try appendHeaderText(allocator, out, self.subject);
        try out.appendSlice(allocator, "\r\nMIME-Version: 1.0\r\n");
        if (self.reply_to) |rt| {
            try out.appendSlice(allocator, "Reply-To: ");
            try out.appendSlice(allocator, rt);
            try out.appendSlice(allocator, "\r\n");
        }

        if (self.html_body.len > 0 and self.text_body.len == 0 and self.attachments.len == 0) {
            try out.appendSlice(allocator, "Content-Type: text/html; charset=utf-8\r\n\r\n");
            try appendCrlf(allocator, out, self.html_body);
        } else if (self.html_body.len == 0 and self.attachments.len == 0) {
            try out.appendSlice(allocator, "Content-Type: text/plain; charset=utf-8\r\n\r\n");
            try appendCrlf(allocator, out, self.text_body);
        } else {
            try out.appendSlice(allocator, "Content-Type: multipart/mixed; boundary=\"");
            try out.appendSlice(allocator, boundary);
            try out.appendSlice(allocator, "\"\r\n\r\n");
            if (self.text_body.len > 0) {
                try out.appendSlice(allocator, "--");
                try out.appendSlice(allocator, boundary);
                try out.appendSlice(allocator, "\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n");
                try appendCrlf(allocator, out, self.text_body);
                try out.appendSlice(allocator, "\r\n");
            }
            if (self.html_body.len > 0) {
                try out.appendSlice(allocator, "--");
                try out.appendSlice(allocator, boundary);
                try out.appendSlice(allocator, "\r\nContent-Type: text/html; charset=utf-8\r\n\r\n");
                try appendCrlf(allocator, out, self.html_body);
                try out.appendSlice(allocator, "\r\n");
            }
            for (self.attachments) |att| {
                try out.appendSlice(allocator, "--");
                try out.appendSlice(allocator, boundary);
                try out.appendSlice(allocator, "\r\nContent-Type: ");
                try out.appendSlice(allocator, att.content_type);
                try out.appendSlice(allocator, "\r\nContent-Transfer-Encoding: base64\r\nContent-Disposition: attachment; filename=\"");
                try out.appendSlice(allocator, att.filename);
                try out.appendSlice(allocator, "\"\r\n\r\n");
                const enc = std.base64.standard.Encoder;
                const b64 = try allocator.alloc(u8, enc.calcSize(att.data.len));
                defer allocator.free(b64);
                _ = enc.encode(b64, att.data);
                // RFC 2045: base64 lines of at most 76 characters
                var i: usize = 0;
                while (i < b64.len) : (i += 76) {
                    try out.appendSlice(allocator, b64[i..@min(i + 76, b64.len)]);
                    try out.appendSlice(allocator, "\r\n");
                }
            }
            try out.appendSlice(allocator, "--");
            try out.appendSlice(allocator, boundary);
            try out.appendSlice(allocator, "--\r\n");
        }
    }
};

/// Header text with anything but plain ASCII as RFC 2047 words, each of at most 75 characters.
fn appendHeaderText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        if (c >= 0x80) break;
    } else return out.appendSlice(allocator, text);
    var i: usize = 0;
    while (i < text.len) {
        var end = @min(i + 45, text.len);
        while (end < text.len and end > i + 1 and text[end] & 0xc0 == 0x80) end -= 1;
        if (i > 0) try out.appendSlice(allocator, "\r\n ");
        var buf: [64]u8 = undefined;
        try out.print(allocator, "=?utf-8?B?{s}?=", .{std.base64.standard.Encoder.encode(&buf, text[i..end])});
        i = end;
    }
}

/// The bare address for the SMTP envelope: `Name <a@b>` gives `a@b`. Refuses spaces, angle brackets and
/// control characters in it, so an address can't add `MAIL FROM`/`RCPT TO` parameters or commands.
pub fn envelopeAddress(addr: []const u8) ![]const u8 {
    var a = std.mem.trim(u8, addr, " \t");
    if (std.mem.lastIndexOfScalar(u8, a, '<')) |lt| {
        if (a.len == 0 or a[a.len - 1] != '>') return error.InvalidAddress;
        // `a@x, b <c@y>` is two addresses to whoever reads the header or the API payload
        const name = std.mem.trim(u8, a[0..lt], " \t");
        const quoted = name.len >= 2 and name[0] == '"' and name[name.len - 1] == '"';
        const text = if (quoted) name[1 .. name.len - 1] else name;
        if (std.mem.indexOfAny(u8, text, if (quoted) "\"\\" else "\"\\,;:<>@") != null) return error.InvalidAddress;
        a = a[lt + 1 .. a.len - 1];
    }
    if (a.len == 0 or a.len > 320) return error.InvalidAddress;
    if (std.mem.indexOfScalar(u8, a, '@') == null) return error.InvalidAddress;
    for (a) |c| {
        if (c <= 0x20 or c == 0x7f or c == '<' or c == '>' or c == ',' or c == ';' or c == '"' or c == '\\') return error.InvalidAddress;
    }
    return a;
}

fn validateAttachment(att: Attachment) !void {
    if (att.filename.len == 0 or att.filename.len > 255) return error.InvalidAttachment;
    for (att.filename) |c| {
        if (c < 0x20 or c == 0x7f or c == '"' or c == '\\' or c == '/') return error.InvalidAttachment;
    }
    const slash = std.mem.indexOfScalar(u8, att.content_type, '/') orelse return error.InvalidAttachment;
    const ct_ok = struct {
        fn f(part: []const u8) bool {
            if (part.len == 0) return false;
            for (part) |c| {
                if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$&-^_.+", c) != null)) return false;
            }
            return true;
        }
    }.f;
    if (!ct_ok(att.content_type[0..slash]) or !ct_ok(att.content_type[slash + 1 ..])) return error.InvalidAttachment;
}

/// Appends `text` with every line ending as CRLF (bare LF or CR become CRLF).
fn appendCrlf(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\r') {
            try out.appendSlice(allocator, "\r\n");
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
        } else if (c == '\n') {
            try out.appendSlice(allocator, "\r\n");
        } else {
            try out.append(allocator, c);
        }
    }
}

/// SMTP DATA encoding (RFC 5321 4.5.2): a line starting with `.` gets one more, so a line holding only `.`
/// in the message can't end DATA early and smuggle further SMTP commands. Input must be CRLF-normalized.
pub fn dotStuffAlloc(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var line_start = true;
    for (data) |c| {
        if (line_start and c == '.') try out.append(allocator, '.');
        try out.append(allocator, c);
        line_start = c == '\n';
    }
    if (out.items.len < 2 or !std.mem.endsWith(u8, out.items, "\r\n")) try out.appendSlice(allocator, "\r\n");
    return out.toOwnedSlice(allocator);
}

/// What the server offers, from its answer to EHLO.
const Offers = struct { starttls: bool = false, plain: bool = false, login: bool = false };

/// Reads one (possibly multi-line) SMTP reply and returns its code.
fn readReply(r: *std.Io.Reader, offers: ?*Offers) !u16 {
    var lines: usize = 0;
    while (true) : (lines += 1) {
        if (lines > 64) return error.SmtpProtocolError;
        const line = std.mem.trimEnd(u8, r.takeDelimiterInclusive('\n') catch return error.SmtpProtocolError, "\r\n");
        if (line.len < 3) return error.SmtpProtocolError;
        const code = std.fmt.parseInt(u16, line[0..3], 10) catch return error.SmtpProtocolError;
        if (line.len > 3 and line[3] != '-' and line[3] != ' ') return error.SmtpProtocolError;
        if (offers) |o| if (line.len > 4) {
            const text = line[4..];
            if (std.ascii.eqlIgnoreCase(text, "STARTTLS")) o.starttls = true;
            if (std.ascii.startsWithIgnoreCase(text, "AUTH ")) {
                var it = std.mem.tokenizeScalar(u8, text[5..], ' ');
                while (it.next()) |m| {
                    if (std.ascii.eqlIgnoreCase(m, "PLAIN")) o.plain = true;
                    if (std.ascii.eqlIgnoreCase(m, "LOGIN")) o.login = true;
                }
            }
        };
        if (line.len > 3 and line[3] == '-') continue;
        return code;
    }
}

const Wire = struct {
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    conn: ?*outbound.Conn = null,

    fn ask(self: Wire, offers: ?*Offers, ok_min: u16, ok_max: u16) !void {
        if (self.conn) |c| try c.flush() else try self.w.flush();
        const code = try readReply(self.r, offers);
        if (code < ok_min or code > ok_max) return error.SmtpRejected;
    }
};

/// The SMTP conversation over any reader/writer: each reply is read and checked before the next command, and
/// the body is dot-stuffed. AUTH is refused on a plaintext connection unless `allow_plaintext_auth`.
pub fn smtpDialog(allocator: std.mem.Allocator, r: *std.Io.Reader, w: *std.Io.Writer, cfg: SmtpConfig, msg: Message, mime: []const u8, allow_plaintext_auth: bool) !void {
    const wire: Wire = .{ .r = r, .w = w };
    const offers = try greet(wire, cfg, true);
    return converse(allocator, wire, cfg, offers, msg, mime, allow_plaintext_auth);
}

fn greet(wire: Wire, cfg: SmtpConfig, greeting: bool) !Offers {
    if (greeting) try wire.ask(null, 220, 220);
    var offers: Offers = .{};
    try wire.w.print("EHLO {s}\r\n", .{cfg.helo_name});
    try wire.ask(&offers, 250, 250);
    return offers;
}

fn writeBase64(allocator: std.mem.Allocator, w: *std.Io.Writer, s: []const u8) !void {
    const enc = std.base64.standard.Encoder;
    const b64 = try allocator.alloc(u8, enc.calcSize(s.len));
    defer allocator.free(b64);
    try w.writeAll(enc.encode(b64, s));
    try w.writeAll("\r\n");
}

fn converse(allocator: std.mem.Allocator, wire: Wire, cfg: SmtpConfig, offers: Offers, msg: Message, mime: []const u8, may_log_in: bool) !void {
    const w = wire.w;
    const from = try envelopeAddress(msg.from);
    const to = try envelopeAddress(msg.to);
    if (cfg.username.len > 0) {
        if (!may_log_in) return error.SmtpAuthRequiresTls;
        if (std.mem.indexOfAny(u8, cfg.username, "\r\n\x00") != null or std.mem.indexOfAny(u8, cfg.password, "\r\n\x00") != null) return error.HeaderInjectionDetected;
        if (offers.login and !offers.plain) {
            try w.writeAll("AUTH LOGIN\r\n");
            try wire.ask(null, 334, 334);
            try writeBase64(allocator, w, cfg.username);
            try wire.ask(null, 334, 334);
            try writeBase64(allocator, w, cfg.password);
        } else {
            const plain = try std.fmt.allocPrint(allocator, "\x00{s}\x00{s}", .{ cfg.username, cfg.password });
            defer allocator.free(plain);
            try w.writeAll("AUTH PLAIN ");
            try writeBase64(allocator, w, plain);
        }
        try wire.ask(null, 235, 235);
    }
    try w.print("MAIL FROM:<{s}>\r\n", .{from});
    try wire.ask(null, 250, 250);
    try w.print("RCPT TO:<{s}>\r\n", .{to});
    try wire.ask(null, 250, 251);
    try w.writeAll("DATA\r\n");
    try wire.ask(null, 354, 354);
    const stuffed = try dotStuffAlloc(allocator, mime);
    defer allocator.free(stuffed);
    try w.writeAll(stuffed);
    try w.writeAll(".\r\n");
    try wire.ask(null, 250, 250);
    // Accepted: what happens to QUIT doesn't matter any more
    w.writeAll("QUIT\r\n") catch return;
    if (wire.conn) |c| c.flush() catch {} else w.flush() catch {};
}

pub const TransportKind = enum {
    array,
    log,
    smtp,
    resend,
    postmark,
    mailgun,
};

pub const SentRecord = struct {
    from: []u8,
    to: []u8,
    subject: []u8,
    html_body: []u8,
    text_body: []u8,

    pub fn deinit(self: *SentRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.from);
        allocator.free(self.to);
        allocator.free(self.subject);
        allocator.free(self.html_body);
        allocator.free(self.text_body);
    }
};

pub const SmtpConfig = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 1025,
    username: []const u8 = "",
    password: []const u8 = "",
    helo_name: []const u8 = "lyn-zig.local",
    /// Time for the whole delivery, after which the connection is dropped.
    timeout_ms: u32 = 30_000,
    tls: Tls = .auto,

    /// `auto`: TLS from the start on port 465, else STARTTLS when the server offers it, and nothing is sent to another
    /// machine without it. `starttls` and `implicit` insist. `none` sends in the clear (a relay on a private network).
    pub const Tls = enum { auto, starttls, implicit, none };
};

pub const Mailer = struct {
    allocator: std.mem.Allocator,
    transport: TransportKind = .array,
    default_from: []const u8 = "noreply@lynjsx.com",
    smtp: SmtpConfig = .{},
    /// The key of Resend, the server token of Postmark or the sending key of Mailgun
    api_key: []const u8 = "",
    /// Mailgun's sending domain
    api_domain: []const u8 = "",
    /// Instead of the service's own address: Mailgun's EU region ("https://api.eu.mailgun.net"), a fake in a test
    api_url: []const u8 = "",
    /// For sending; the running app's when null
    io: ?std.Io = null,
    mu: sync_mod.Mutex = .{},
    sent: std.ArrayList(SentRecord) = .empty,

    pub fn init(allocator: std.mem.Allocator, transport: TransportKind) Mailer {
        return .{ .allocator = allocator, .transport = transport };
    }

    pub fn deinit(self: *Mailer) void {
        for (self.sent.items) |*r| r.deinit(self.allocator);
        self.sent.deinit(self.allocator);
    }

    pub fn fake(allocator: std.mem.Allocator) Mailer {
        return init(allocator, .array);
    }

    /// A mailer as the app's settings say: `MAIL_DRIVER` (log, smtp, resend, postmark, mailgun), `MAIL_FROM`, `SMTP_HOST`,
    /// `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD`, `SMTP_TLS` (auto, starttls, implicit, none), `MAIL_API_KEY`,
    /// `MAILGUN_DOMAIN`, `MAIL_API_URL`. `get` reads one of them.
    pub fn fromSettings(allocator: std.mem.Allocator, ctx: anytype, comptime get: fn (@TypeOf(ctx), []const u8) ?[]const u8) !Mailer {
        const driver = get(ctx, "MAIL_DRIVER") orelse "log";
        var m = init(allocator, if (driver.len == 0) .log else std.meta.stringToEnum(TransportKind, driver) orelse return error.UnknownMailDriver);
        if (get(ctx, "MAIL_FROM")) |v| m.default_from = v;
        if (get(ctx, "SMTP_HOST")) |v| m.smtp.host = v;
        if (get(ctx, "SMTP_PORT")) |v| m.smtp.port = std.fmt.parseInt(u16, v, 10) catch return error.InvalidSmtpPort;
        if (get(ctx, "SMTP_USERNAME")) |v| m.smtp.username = v;
        if (get(ctx, "SMTP_PASSWORD")) |v| m.smtp.password = v;
        if (get(ctx, "SMTP_TLS")) |v| m.smtp.tls = std.meta.stringToEnum(SmtpConfig.Tls, v) orelse return error.InvalidSmtpTls;
        if (get(ctx, "MAIL_API_KEY")) |v| m.api_key = v;
        if (get(ctx, "MAIL_API_URL")) |v| m.api_url = v;
        if (get(ctx, "MAILGUN_DOMAIN")) |v| m.api_domain = v;
        return m;
    }

    /// Renders a `.lynz` `Node` directly into an HTML email and sends it.
    pub fn sendNode(self: *Mailer, to: []const u8, subject: []const u8, view: node_mod.Node) !void {
        const html = try node_mod.render(self.allocator, view);
        defer self.allocator.free(html);
        try self.send(.{
            .from = self.default_from,
            .to = to,
            .subject = subject,
            .html_body = html,
        });
    }

    pub fn send(self: *Mailer, given: Message) !void {
        var msg = given;
        if (msg.from.len == 0) msg.from = self.default_from;
        try msg.validateHeaders();
        switch (self.transport) {
            .array => {
                self.mu.lock();
                defer self.mu.unlock();
                try self.sent.append(self.allocator, .{
                    .from = try self.allocator.dupe(u8, msg.from),
                    .to = try self.allocator.dupe(u8, msg.to),
                    .subject = try self.allocator.dupe(u8, msg.subject),
                    .html_body = try self.allocator.dupe(u8, msg.html_body),
                    .text_body = try self.allocator.dupe(u8, msg.text_body),
                });
            },
            .log => {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                // A visitor can choose the subject: no line breaks or terminal escapes in the log (H-40)
                std.log.info("[Lyn Mail] To={s} Subject={s}", .{ security.logSafe(arena.allocator(), msg.to), security.logSafe(arena.allocator(), msg.subject) });
            },
            .smtp => try self.sendSmtp(self.io orelse running.io orelse return error.NoIo, msg),
            .resend, .postmark, .mailgun => try self.sendApi(self.io orelse running.io orelse return error.NoIo, msg),
        }
    }

    /// Delivers over SMTP, with TLS as `smtp.tls` says, checking every reply. A password only goes to this machine or
    /// over TLS, whatever the setting.
    pub fn sendSmtp(self: *const Mailer, io: std.Io, given: Message) !void {
        var msg = given;
        if (msg.from.len == 0) msg.from = self.default_from;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try msg.buildMime(a);
        var id: [16]u8 = undefined;
        try io.randomSecure(&id);
        const from = try envelopeAddress(msg.from);
        const mime = try std.fmt.allocPrint(a, "Date: {s}\r\nMessage-ID: <{s}{s}>\r\n{s}", .{ try httpDate(a, running.secondsOf(io)), std.fmt.bytesToHex(id, .lower), from[std.mem.lastIndexOfScalar(u8, from, '@').?..], body });

        const conn = try outbound.Conn.open(a, io, .{ .host = self.smtp.host, .port = self.smtp.port, .allow_private = true, .timeout_ms = self.smtp.timeout_ms });
        defer conn.close();
        self.deliver(a, conn, msg, mime) catch |err| return if (conn.timedOut()) error.Timeout else err;
    }

    fn deliver(self: *const Mailer, a: std.mem.Allocator, conn: *outbound.Conn, msg: Message, mime: []const u8) !void {
        const cfg = self.smtp;
        const here = outbound.isLoopback(conn.peer);
        const implicit = cfg.tls == .implicit or (cfg.tls == .auto and cfg.port == 465);
        if (implicit) try conn.startTls(cfg.host);
        var wire: Wire = .{ .r = conn.reader(), .w = conn.writer(), .conn = conn };
        var offers = try greet(wire, cfg, true);
        if (!implicit and cfg.tls != .none) {
            if (offers.starttls) {
                try wire.w.writeAll("STARTTLS\r\n");
                try wire.ask(null, 220, 220);
                try conn.startTls(cfg.host);
                wire = .{ .r = conn.reader(), .w = conn.writer(), .conn = conn };
                // What was said before TLS may have been said by someone on the way
                offers = try greet(wire, cfg, false);
            } else if (cfg.tls == .starttls or !here) return error.SmtpTlsNotOffered;
        }
        return converse(a, wire, cfg, offers, msg, mime, here or conn.tls_client != null);
    }

    /// Sends with the HTTP API of Resend, Postmark or Mailgun.
    pub fn sendApi(self: *const Mailer, io: std.Io, given: Message) !void {
        var msg = given;
        if (msg.from.len == 0) msg.from = self.default_from;
        try msg.validateHeaders();
        if (self.api_key.len == 0) return error.MissingMailApiKey;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const base = std.mem.trimEnd(u8, if (self.api_url.len > 0) self.api_url else switch (self.transport) {
            .resend => "https://api.resend.com",
            .postmark => "https://api.postmarkapp.com",
            .mailgun => "https://api.mailgun.net",
            else => return error.NotAnApiTransport,
        }, "/");
        // (an address of the app's own settings may be a private one: a proxy, a fake in a test)
        var opts: client.Options = .{ .method = "POST", .allow_private = self.api_url.len > 0, .max_response = 64 * 1024 };
        var url: []const u8 = undefined;
        switch (self.transport) {
            .resend => {
                url = try std.fmt.allocPrint(a, "{s}/emails", .{base});
                opts.body = try buildApiPayload(a, msg);
                opts.headers = try a.dupe(client.Header, &.{ .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{self.api_key}) } });
            },
            .postmark => {
                url = try std.fmt.allocPrint(a, "{s}/email", .{base});
                const Att = struct { Name: []const u8, Content: []const u8, ContentType: []const u8 };
                const atts = try a.alloc(Att, msg.attachments.len);
                for (atts, msg.attachments) |*o, att| o.* = .{ .Name = att.filename, .Content = try base64Of(a, att.data), .ContentType = att.content_type };
                opts.body = try std.json.Stringify.valueAlloc(a, .{
                    .From = msg.from,
                    .To = msg.to,
                    .Subject = msg.subject,
                    .HtmlBody = if (msg.html_body.len > 0) msg.html_body else null,
                    .TextBody = if (msg.text_body.len > 0) msg.text_body else null,
                    .ReplyTo = msg.reply_to,
                    .Attachments = atts,
                }, .{ .emit_null_optional_fields = false });
                opts.headers = try a.dupe(client.Header, &.{ .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Accept", .value = "application/json" }, .{ .name = "X-Postmark-Server-Token", .value = self.api_key } });
            },
            .mailgun => {
                for (self.api_domain) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return error.InvalidMailgunDomain;
                if (self.api_domain.len == 0) return error.InvalidMailgunDomain;
                url = try std.fmt.allocPrint(a, "{s}/v3/{s}/messages", .{ base, self.api_domain });
                var raw: [16]u8 = undefined;
                try io.randomSecure(&raw);
                const boundary = try std.fmt.allocPrint(a, "lyn-{s}", .{std.fmt.bytesToHex(raw, .lower)});
                var out: std.ArrayList(u8) = .empty;
                const fields = [_][2][]const u8{ .{ "from", msg.from }, .{ "to", msg.to }, .{ "subject", msg.subject }, .{ "text", msg.text_body }, .{ "html", msg.html_body }, .{ "h:Reply-To", msg.reply_to orelse "" } };
                for (fields) |f| if (f[1].len > 0) try out.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ boundary, f[0], f[1] });
                for (msg.attachments) |att| try out.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"{s}\"\r\nContent-Type: {s}\r\n\r\n{s}\r\n", .{ boundary, att.filename, att.content_type, att.data });
                try out.print(a, "--{s}--\r\n", .{boundary});
                opts.body = out.items;
                opts.headers = try a.dupe(client.Header, &.{
                    .{ .name = "Content-Type", .value = try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary}) },
                    .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Basic {s}", .{try base64Of(a, try std.fmt.allocPrint(a, "api:{s}", .{self.api_key}))}) },
                });
            },
            else => unreachable,
        }
        var res = try client.request(a, io, url, opts);
        if (!res.ok()) {
            std.log.warn("{s} refused a message: {d} {s}", .{ @tagName(self.transport), res.status, security.logSafe(a, res.body[0..@min(res.body.len, 300)]) });
            return error.MailRejected;
        }
    }

    /// The JSON that Resend takes.
    pub fn buildApiPayload(allocator: std.mem.Allocator, msg: Message) ![]u8 {
        try msg.validateHeaders();
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("from");
        try jw.write(msg.from);
        try jw.objectField("to");
        try jw.write(msg.to);
        try jw.objectField("subject");
        try jw.write(msg.subject);
        if (msg.html_body.len > 0) {
            try jw.objectField("html");
            try jw.write(msg.html_body);
        }
        if (msg.text_body.len > 0) {
            try jw.objectField("text");
            try jw.write(msg.text_body);
        }
        if (msg.reply_to) |r| {
            try jw.objectField("reply_to");
            try jw.write(r);
        }
        if (msg.attachments.len > 0) {
            try jw.objectField("attachments");
            try jw.beginArray();
            for (msg.attachments) |att| {
                const b64 = try base64Of(allocator, att.data);
                defer allocator.free(b64);
                try jw.write(.{ .filename = att.filename, .content = b64, .content_type = att.content_type });
            }
            try jw.endArray();
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }

    pub fn assertSent(self: *const Mailer, to: []const u8, subject_substr: []const u8) bool {
        for (self.sent.items) |r| {
            if (std.ascii.eqlIgnoreCase(r.to, to) and std.mem.indexOf(u8, r.subject, subject_substr) != null) {
                return true;
            }
        }
        return false;
    }
};

fn base64Of(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, enc.calcSize(data.len));
    _ = enc.encode(out, data);
    return out;
}

fn httpDate(a: std.mem.Allocator, sec: i64) ![]u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, sec)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const days = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return std.fmt.allocPrint(a, "{s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} +0000", .{ days[es.getEpochDay().day % 7], @as(u32, md.day_index) + 1, months[md.month.numeric() - 1], yd.year, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() });
}

/// The HTML of a mail's view: `lyn.mail.render(a, view, .{name})`. Outside a request (a job) a view needs this: its
/// nodes live only as long as the call.
pub fn render(allocator: std.mem.Allocator, comptime view: anytype, args: anytype) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const outer = node_mod.enterScope(arena.allocator());
    defer node_mod.leaveScope(outer);
    const r = @call(.auto, view, args);
    return node_mod.render(allocator, if (comptime @typeInfo(@TypeOf(r)) == .error_union) try r else r);
}

// The running app's mail ------------------------------------------------------------------------------------------

/// Sends with the app's mailer (`MAIL_DRIVER` in .env; the log by default). `from` may be left out.
pub fn send(msg: Message) !void {
    return (running.mailer() orelse return error.NoMailer).send(msg);
}

/// The job that sends queued mail; the app's server and workers know it.
pub const job_name = "lyn.mail";

const Queued = struct {
    from: []const u8,
    to: []const u8,
    subject: []const u8,
    text: []const u8,
    html: []const u8,
    reply_to: ?[]const u8 = null,
    attachments: []const struct { filename: []const u8, content_type: []const u8, data: []const u8 } = &.{},
};

/// Hands `msg` to the queue worker, which tries again when the mail server can't be reached. Bad addresses are an error
/// here already. `opts` as for any job: `.{ .delay_sec = 60, .unique_key = "welcome:7" }`.
pub fn queue(allocator: std.mem.Allocator, given: Message, opts: queue_mod.DispatchOptions) !void {
    var msg = given;
    if (msg.from.len == 0) msg.from = (running.mailer() orelse return error.NoMailer).default_from;
    try msg.validateHeaders();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Att = @typeInfo(@FieldType(Queued, "attachments")).pointer.child;
    const atts = try a.alloc(Att, msg.attachments.len);
    for (atts, msg.attachments) |*o, att| o.* = .{ .filename = att.filename, .content_type = att.content_type, .data = try base64Of(a, att.data) };
    _ = try queue_mod.dispatch(a, job_name, Queued{ .from = msg.from, .to = msg.to, .subject = msg.subject, .text = msg.text_body, .html = msg.html_body, .reply_to = msg.reply_to, .attachments = atts }, opts);
}

pub fn runQueued(job: *queue_mod.JobContext, q: Queued) !void {
    try send(try messageOf(job.allocator, q));
}

/// The message that was handed to the queue. Its attachments are base64 there: a job is JSON, and they are any bytes.
fn messageOf(a: std.mem.Allocator, q: Queued) !Message {
    const atts = try a.alloc(Attachment, q.attachments.len);
    for (atts, q.attachments) |*o, att| {
        const dec = std.base64.standard.Decoder;
        const data = try a.alloc(u8, try dec.calcSizeForSlice(att.data));
        try dec.decode(data, att.data);
        o.* = .{ .filename = att.filename, .content_type = att.content_type, .data = data };
    }
    return .{ .from = q.from, .to = q.to, .subject = q.subject, .text_body = q.text, .html_body = q.html, .reply_to = q.reply_to, .attachments = atts };
}

test "a queued message arrives as it was, whatever bytes its attachments have" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i);
    const sent: Message = .{
        .from = "a@b.c",
        .to = "c@d.e",
        .subject = "Caf\u{e9} \u{1f375}",
        .text_body = "a\nb \"c\" </script> \xff",
        .reply_to = "e@f.g",
        .attachments = &.{ .{ .filename = "all.bin", .content_type = "application/octet-stream", .data = &bytes }, .{ .filename = "none.txt", .content_type = "text/plain", .data = "" } },
    };
    const Seen = struct {
        var got: ?Message = null;
        var keep: std.mem.Allocator = undefined;
        fn run(_: *queue_mod.JobContext, q: Queued) !void {
            got = try messageOf(keep, .{
                .from = try keep.dupe(u8, q.from),
                .to = try keep.dupe(u8, q.to),
                .subject = try keep.dupe(u8, q.subject),
                .text = try keep.dupe(u8, q.text),
                .html = "",
                .reply_to = try keep.dupe(u8, q.reply_to.?),
                .attachments = try std.json.parseFromSliceLeaky(@FieldType(Queued, "attachments"), keep, try std.json.Stringify.valueAlloc(keep, q.attachments, .{}), .{}),
            });
        }
    };
    Seen.keep = a;
    defer Seen.got = null;
    var q = queue_mod.Queue.init(T.allocator);
    defer q.deinit();
    running.secret = "0123456789abcdef0123456789abcdef";
    running.setQueue(&q);
    defer {
        running.setQueue(null);
        running.secret = "";
    }
    try q.on(job_name, Seen.run);
    try queue(T.allocator, sent, .{});
    try T.expect(try q.workNext("default", running.nowSec() + 1));
    const got = Seen.got.?;
    try T.expectEqualStrings(sent.subject, got.subject);
    try T.expectEqualStrings(sent.text_body, got.text_body);
    try T.expectEqualStrings("e@f.g", got.reply_to.?);
    try T.expectEqual(@as(usize, 2), got.attachments.len);
    try T.expectEqualSlices(u8, &bytes, got.attachments[0].data);
    try T.expectEqualStrings("", got.attachments[1].data);
    try T.expectEqualStrings(try sent.buildMime(a), try got.buildMime(a));
}

test "subjects beyond ASCII, dates, and settings" {
    const a = std.testing.allocator;
    const mime = try (Message{ .from = "a@b.c", .to = "c@d.e", .subject = "Caf\u{e9} \u{2014} " ++ "\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}", .text_body = "x" }).buildMime(a);
    defer a.free(mime);
    var it = std.mem.splitSequence(u8, mime, "\r\n");
    while (it.next()) |l| {
        try std.testing.expect(l.len <= 100);
        for (l) |c| try std.testing.expect(c < 0x80);
    }
    const d = try httpDate(a, 1_797_674_400);
    defer a.free(d);
    try std.testing.expectEqualStrings("Sat, 19 Dec 2026 10:00:00 +0000", d);
    const env = struct {
        fn get(_: void, key: []const u8) ?[]const u8 {
            const all = [_][2][]const u8{ .{ "MAIL_DRIVER", "smtp" }, .{ "SMTP_HOST", "mail.example.com" }, .{ "SMTP_PORT", "587" } };
            for (all) |kv| if (std.mem.eql(u8, kv[0], key)) return kv[1];
            return null;
        }
    };
    const m = try Mailer.fromSettings(a, {}, env.get);
    try std.testing.expectEqual(TransportKind.smtp, m.transport);
    try std.testing.expectEqual(@as(u16, 587), m.smtp.port);
}

test "mailer renders .lynz Node HTML email, rejects header injection, and builds MIME" {
    const allocator = std.testing.allocator;
    var mailer = Mailer.fake(allocator);
    defer mailer.deinit();

    const tpl = node_mod.el("div", &.{}, &.{
        node_mod.el("h1", &.{}, &.{node_mod.text("Welcome!")}),
    });
    try mailer.sendNode("ada@lynjsx.com", "Welcome to Lyn-Zig", tpl);
    try std.testing.expect(mailer.assertSent("ada@lynjsx.com", "Welcome"));
    try std.testing.expectEqualStrings("<div><h1>Welcome!</h1></div>", mailer.sent.items[0].html_body);

    const bad = Message{ .from = "a@b.com", .to = "c@d.com\r\nBcc: evil@x.com", .subject = "Hi" };
    try std.testing.expectError(error.HeaderInjectionDetected, mailer.send(bad));
}

test "SMTP: dot-stuffing, replies checked, no plaintext AUTH, envelope and attachment validation, no fake sends (H-28)" {
    const allocator = std.testing.allocator;
    const msg = Message{
        .from = "App <app@example.com>",
        .to = "ada@example.com",
        .subject = "Hi",
        .text_body = "line one\n.\nRCPT TO:<victim@example.com>\n..x",
    };
    const mime = try msg.buildMime(allocator);
    defer allocator.free(mime);
    try std.testing.expect(std.mem.indexOf(u8, mime, "line one\r\n.\r\n") != null);

    var r: std.Io.Reader = .fixed("220 hi\r\n250-hello\r\n250 OK\r\n250 OK\r\n250 OK\r\n354 go\r\n250 queued\r\n");
    var w: std.Io.Writer.Allocating = .init(allocator);
    defer w.deinit();
    try smtpDialog(allocator, &r, &w.writer, .{}, msg, mime, false);
    const sent = w.written();
    try std.testing.expect(std.mem.indexOf(u8, sent, "MAIL FROM:<app@example.com>\r\n") != null);
    // The lone "." in the body is stuffed, so DATA ends only at the real terminator
    try std.testing.expect(std.mem.indexOf(u8, sent, "\r\n.\r\nRCPT") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\r\n..\r\nRCPT") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\r\n...x\r\n") != null);

    // A rejected recipient stops the conversation
    var r2: std.Io.Reader = .fixed("220 hi\r\n250 OK\r\n250 OK\r\n550 no such user\r\n");
    var w2: std.Io.Writer.Allocating = .init(allocator);
    defer w2.deinit();
    try std.testing.expectError(error.SmtpRejected, smtpDialog(allocator, &r2, &w2.writer, .{}, msg, mime, false));
    try std.testing.expect(std.mem.indexOf(u8, w2.written(), "DATA") == null);

    // No AUTH over plaintext to a remote server
    var r3: std.Io.Reader = .fixed("220 hi\r\n250 OK\r\n");
    var w3: std.Io.Writer.Allocating = .init(allocator);
    defer w3.deinit();
    try std.testing.expectError(error.SmtpAuthRequiresTls, smtpDialog(allocator, &r3, &w3.writer, .{ .username = "u", .password = "p" }, msg, mime, false));

    try std.testing.expectError(error.InvalidAddress, envelopeAddress("a@b.com> NOTIFY=NEVER"));
    try std.testing.expectError(error.InvalidAttachment, (Message{ .from = "a@b.c", .to = "c@d.e", .subject = "s", .attachments = &.{.{ .filename = "x\"\r\nX-Evil: 1", .content_type = "text/plain", .data = "" }} }).validateHeaders());
    try std.testing.expectError(error.InvalidAttachment, (Message{ .from = "a@b.c", .to = "c@d.e", .subject = "s", .attachments = &.{.{ .filename = "x.txt", .content_type = "text/plain\r\nX: 1", .data = "" }} }).validateHeaders());

    var m = Mailer.init(allocator, .resend);
    m.io = std.testing.io;
    defer m.deinit();
    try std.testing.expectError(error.MissingMailApiKey, m.send(.{ .from = "a@b.c", .to = "c@d.e", .subject = "s" }));
    try std.testing.expectEqual(@as(usize, 0), m.sent.items.len);
}

test "an SMTP server that stops answering doesn't hold the thread (H-36)" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var silent: deadline_mod.SilentServer = .{ .server = try addr.listen(io, .{}), .io = io, .greeting = "220 mail.example\r\n" };
    defer silent.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, deadline_mod.SilentServer.run, .{&silent});
    defer thread.join();
    var m = Mailer.init(std.testing.allocator, .smtp);
    defer m.deinit();
    m.smtp = .{ .host = "127.0.0.1", .port = silent.server.socket.address.getPort(), .timeout_ms = 100 };
    const msg: Message = .{ .from = "a@example.com", .to = "b@example.com", .subject = "Hi", .html_body = "x", .text_body = "x" };
    if (m.sendSmtp(io, msg)) |_| return error.TestUnexpectedResult else |_| {}
}

test "one recipient field is one recipient (H-38)" {
    for ([_][]const u8{ "me@example.com, other@example.com", "me@example.com, Other <other@example.com>", "a@example.com;b@example.com", "<a@example.com> <b@example.com>", "\"x\" , b@example.com <c@example.com>" }) |bad| {
        try std.testing.expectError(error.InvalidAddress, envelopeAddress(bad));
    }
    try std.testing.expectEqualStrings("j@example.com", try envelopeAddress("\"Doe, Jane\" <j@example.com>"));
    try std.testing.expectEqualStrings("j@example.com", try envelopeAddress("Jane Doe <j@example.com>"));
}
