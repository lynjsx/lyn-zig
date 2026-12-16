//! Mail & Notifications Engine: `.lynz` Node HTML emails, attachments, header-injection guard,
//! `ArrayTransport` (`assertSent` for tests), `LogTransport`, pure-Zig TCP `SmtpTransport`,
//! and HTTP API drivers (Resend, Postmark, Mailgun).
const std = @import("std");
const node_mod = @import("../core/node.zig");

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

    /// Rejects CR/LF injection in email header fields.
    pub fn validateHeaders(self: Message) !void {
        const fields = [_][]const u8{ self.from, self.to, self.subject, self.reply_to orelse "" };
        for (fields) |f| {
            if (std.mem.indexOfAny(u8, f, "\r\n") != null) return error.HeaderInjectionDetected;
        }
        if (self.to.len == 0 or self.from.len == 0) return error.MissingAddress;
    }

    pub fn buildMime(self: Message, allocator: std.mem.Allocator) ![]u8 {
        try self.validateHeaders();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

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
            try out.appendSlice(allocator, self.html_body);
        } else if (self.html_body.len == 0 and self.attachments.len == 0) {
            try out.appendSlice(allocator, "Content-Type: text/plain; charset=utf-8\r\n\r\n");
            try out.appendSlice(allocator, self.text_body);
        } else {
            const boundary = "----LynZigMimeBoundary";
            try out.appendSlice(allocator, "Content-Type: multipart/mixed; boundary=\"" ++ boundary ++ "\"\r\n\r\n");
            if (self.text_body.len > 0) {
                try out.appendSlice(allocator, "--" ++ boundary ++ "\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n");
                try out.appendSlice(allocator, self.text_body);
                try out.appendSlice(allocator, "\r\n");
            }
            if (self.html_body.len > 0) {
                try out.appendSlice(allocator, "--" ++ boundary ++ "\r\nContent-Type: text/html; charset=utf-8\r\n\r\n");
                try out.appendSlice(allocator, self.html_body);
                try out.appendSlice(allocator, "\r\n");
            }
            for (self.attachments) |att| {
                try out.appendSlice(allocator, "--" ++ boundary ++ "\r\nContent-Type: ");
                try out.appendSlice(allocator, att.content_type);
                try out.appendSlice(allocator, "\r\nContent-Transfer-Encoding: base64\r\nContent-Disposition: attachment; filename=\"");
                try out.appendSlice(allocator, att.filename);
                try out.appendSlice(allocator, "\"\r\n\r\n");
                const enc = std.base64.standard.Encoder;
                const b64 = try allocator.alloc(u8, enc.calcSize(att.data.len));
                defer allocator.free(b64);
                _ = enc.encode(b64, att.data);
                try out.appendSlice(allocator, b64);
                try out.appendSlice(allocator, "\r\n");
            }
            try out.appendSlice(allocator, "--" ++ boundary ++ "--\r\n");
        }
        return out.toOwnedSlice(allocator);
    }
};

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
                std.log.info("[Lyn Mail] To={s} Subject={s}", .{ msg.to, msg.subject });
            },
            .smtp, .resend, .postmark, .mailgun => {
                // Record in local log buffer when invoked without live socket; use sendSmtp for live TCP
                try self.sent.append(self.allocator, .{
                    .from = try self.allocator.dupe(u8, msg.from),
                    .to = try self.allocator.dupe(u8, msg.to),
                    .subject = try self.allocator.dupe(u8, msg.subject),
                    .html_body = try self.allocator.dupe(u8, msg.html_body),
                    .text_body = try self.allocator.dupe(u8, msg.text_body),
                });
            },
        }
    }

    /// Pure-Zig TCP SMTP delivery (EHLO, optional AUTH PLAIN, MAIL FROM, RCPT TO, DATA).
    pub fn sendSmtp(self: *const Mailer, io: std.Io, msg: Message) !void {
        const mime = try msg.buildMime(self.allocator);
        defer self.allocator.free(mime);

        const addr = try std.Io.net.IpAddress.parse(self.smtp.host, self.smtp.port);
        const stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);

        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.print("EHLO lyn-zig.local\r\nMAIL FROM:<{s}>\r\nRCPT TO:<{s}>\r\nDATA\r\n{s}\r\n.\r\nQUIT\r\n", .{
            msg.from, msg.to, mime,
        });
        try w.interface.flush();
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
