//! Mail & Notifications Engine: `.lynz` Node HTML emails, attachments, header-injection guard,
//! `ArrayTransport` (`assertSent` for tests), `LogTransport`, pure-Zig TCP `SmtpTransport`,
//! and HTTP API drivers (Resend, Postmark, Mailgun).
const std = @import("std");
const node_mod = @import("../core/node.zig");
const security = @import("../http/security.zig");
const deadline_mod = @import("../core/deadline.zig");

pub const Attachment = struct {
    filename: []const u8,
    content_type: []const u8,
    data: []const u8,
};

pub const Message = struct {
    from: []const u8,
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
        try out.appendSlice(allocator, self.subject);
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

/// Reads one (possibly multi-line) SMTP reply and returns its code.
fn readReply(r: *std.Io.Reader) !u16 {
    var lines: usize = 0;
    while (true) : (lines += 1) {
        if (lines > 64) return error.SmtpProtocolError;
        const line = r.takeDelimiterInclusive('\n') catch return error.SmtpProtocolError;
        if (line.len < 4) return error.SmtpProtocolError;
        const code = std.fmt.parseInt(u16, line[0..3], 10) catch return error.SmtpProtocolError;
        if (line[3] == '-') continue;
        return code;
    }
}

fn expectReply(r: *std.Io.Reader, ok_min: u16, ok_max: u16) !void {
    const code = try readReply(r);
    if (code < ok_min or code > ok_max) return error.SmtpRejected;
}

/// The SMTP conversation over any reader/writer: each reply is read and checked before the next command, and
/// the body is dot-stuffed. AUTH is refused on a plaintext connection unless the server is on loopback
/// (`allow_plaintext_auth`): STARTTLS is not implemented.
pub fn smtpDialog(allocator: std.mem.Allocator, r: *std.Io.Reader, w: *std.Io.Writer, cfg: SmtpConfig, msg: Message, mime: []const u8, allow_plaintext_auth: bool) !void {
    const from = try envelopeAddress(msg.from);
    const to = try envelopeAddress(msg.to);
    try expectReply(r, 220, 220);
    try w.print("EHLO {s}\r\n", .{cfg.helo_name});
    try w.flush();
    try expectReply(r, 250, 250);
    if (cfg.username.len > 0) {
        if (!allow_plaintext_auth) return error.SmtpAuthRequiresTls;
        if (std.mem.indexOfAny(u8, cfg.username, "\r\n\x00") != null or std.mem.indexOfAny(u8, cfg.password, "\r\n\x00") != null) return error.HeaderInjectionDetected;
        const plain = try std.fmt.allocPrint(allocator, "\x00{s}\x00{s}", .{ cfg.username, cfg.password });
        defer allocator.free(plain);
        const enc = std.base64.standard.Encoder;
        const b64 = try allocator.alloc(u8, enc.calcSize(plain.len));
        defer allocator.free(b64);
        _ = enc.encode(b64, plain);
        try w.print("AUTH PLAIN {s}\r\n", .{b64});
        try w.flush();
        try expectReply(r, 235, 235);
    }
    try w.print("MAIL FROM:<{s}>\r\n", .{from});
    try w.flush();
    try expectReply(r, 250, 250);
    try w.print("RCPT TO:<{s}>\r\n", .{to});
    try w.flush();
    try expectReply(r, 250, 251);
    try w.writeAll("DATA\r\n");
    try w.flush();
    try expectReply(r, 354, 354);
    const stuffed = try dotStuffAlloc(allocator, mime);
    defer allocator.free(stuffed);
    try w.writeAll(stuffed);
    try w.writeAll(".\r\n");
    try w.flush();
    try expectReply(r, 250, 250);
    try w.writeAll("QUIT\r\n");
    try w.flush();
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
};

pub const Mailer = struct {
    allocator: std.mem.Allocator,
    transport: TransportKind = .array,
    default_from: []const u8 = "noreply@lynjsx.com",
    smtp: SmtpConfig = .{},
    api_key: []const u8 = "",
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

    pub fn send(self: *Mailer, msg: Message) !void {
        try msg.validateHeaders();
        switch (self.transport) {
            .array => {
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
            // These used to record the message and report success without sending it (H-28)
            .smtp => return error.UseSendSmtp,
            .resend, .postmark, .mailgun => return error.TransportNotImplemented,
        }
    }

    /// Pure-Zig TCP SMTP delivery (EHLO, AUTH PLAIN on loopback only, MAIL FROM, RCPT TO, DATA), checking
    /// every server reply. Plaintext only: use a local relay (or a loopback TLS tunnel) for remote servers.
    pub fn sendSmtp(self: *const Mailer, io: std.Io, msg: Message) !void {
        const mime = try msg.buildMime(self.allocator);
        defer self.allocator.free(mime);

        const addr = try std.Io.net.IpAddress.parse(self.smtp.host, self.smtp.port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        // A server that stops answering must not hold the thread (H-36)
        var deadline: deadline_mod.SocketDeadline = .{ .io = io, .stream = stream, .ms = self.smtp.timeout_ms };
        try deadline.start();
        defer _ = deadline.stop();

        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        const loopback = std.mem.startsWith(u8, self.smtp.host, "127.") or std.mem.eql(u8, self.smtp.host, "::1");
        try smtpDialog(self.allocator, &r.interface, &w.interface, self.smtp, msg, mime, loopback);
    }

    /// Builds JSON payload compatible with Resend / Postmark HTTP APIs.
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
    defer m.deinit();
    try std.testing.expectError(error.TransportNotImplemented, m.send(.{ .from = "a@b.c", .to = "c@d.e", .subject = "s" }));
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
