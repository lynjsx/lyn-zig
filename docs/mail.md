# Mail & `.lynz` Component HTML Emails (`src/mail/mail.zig`)

Lyn-Zig's `Mailer` supports rendering `.lynz` `Node` trees directly to HTML emails, RFC MIME multipart attachments, CRLF header-injection defense, test fakes (`Mailer.fake()`), pure-Zig TCP SMTP, and HTTP API drivers (Resend, Postmark, Mailgun).

## Rendering a `.lynz` Component as an HTML Email

```zig
var mailer = lyn.mail.Mailer.init(allocator, .smtp);
defer mailer.deinit();
mailer.default_from = "team@lynjsx.com";
mailer.smtp = .{ .host = "127.0.0.1", .port = 1025 };

const body = lyn.node.el("main", &.{}, &.{
    lyn.node.el("h1", &.{}, &.{lyn.node.text("Welcome to Lyn-Zig")}),
    lyn.node.el("p", &.{}, &.{lyn.node.text("Your native Zig app is live.")}),
});

try mailer.sendNode("ada@example.com", "Welcome aboard!", body);
```

## Attachments, MIME & Header-Injection Security

`Message.validateHeaders()` rejects any `\r` or `\n` in `from`, `to`, `subject`, or `reply_to` with `error.HeaderInjectionDetected`. `Message.buildMime()` encodes attachments as Base64 `multipart/mixed`.

## Testing Emails with `Mailer.fake()`

```zig
var mailer = lyn.mail.Mailer.fake(allocator);
defer mailer.deinit();

try mailer.send(.{
    .from = "noreply@lynjsx.com",
    .to = "user@example.com",
    .subject = "Invoice #42",
    .text_body = "Paid in full.",
});
try std.testing.expect(mailer.assertSent("user@example.com", "Invoice #42"));
```

## HTTP API Drivers (Resend / Postmark / Mailgun)

Build standard JSON API payloads via `lyn.mail.Mailer.buildApiPayload(allocator, msg)` for zero-dep HTTPS delivery over `std.http.Client`.
