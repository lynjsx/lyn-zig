# Mail & Component HTML Emails

## What You'll Learn

Transactional emails — welcome messages, password resets, weekly digests, and invoice receipts — should use the exact same XSS-safe `lyn.Node` templating you already know, work without installing external mail libraries, and be easy to test without spamming real inboxes.

In this guide you will learn:

1. How to build MIME emails (plain text, HTML, multipart mixed, and base64 attachments) with `lyn.mail.Message`.
2. How to render `.lynz` `lyn.Node` trees straight into HTML emails using `mailer.sendNode(...)`.
3. How Lyn-Zig blocks **CRLF Email Header Injection** automatically (`validateHeaders`).
4. How to switch between all 6 `TransportKind` drivers (`array`, `log`, `smtp`, `resend`, `postmark`, `mailgun`).
5. How to test email delivery cleanly using `Mailer.fake(allocator)` and `mailer.assertSent(...)`, and how to dispatch mail asynchronously via `lyn.queue.Queue`.

### Plain-English Mental Model: Why Header Validation & MIME Matter

- **MIME (Multipurpose Internet Mail Extensions)**: Email protocols are older than HTML. When you send an email with both plain text and HTML — or with a PDF/CSV attachment — `Message.buildMime` wraps each part inside a `multipart/mixed` boundary and base64-encodes binary attachments so every mail client (Gmail, Apple Mail, Thunderbird) displays them cleanly.
- **Header Injection**: If an attacker passes `"victim@example.com\r\nBcc: attacker@evil.com"` as a recipient or subject, a naive mailer would inject an extra `Bcc:` header. `Message.validateHeaders()` scans `from`, `to`, `subject`, and `reply_to` for any `\r` or `\n` byte and fails immediately with `error.HeaderInjectionDetected`.

---

## Step 1: Sending a Component HTML Email (`sendNode`)

Because `.lynz` components compile to `lyn.Node` trees, you can reuse your UI helpers to build transactional HTML emails with automatic XSS escaping:

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn welcomeEmailView(user_name: []const u8, verify_url: []const u8) lyn.Node {
    return lyn.node.el("div", &.{lyn.Attr.str("style", "font-family:sans-serif;max-width:600px;margin:0 auto")}, &.{
        lyn.node.el("h1", &.{}, &.{lyn.node.text("Welcome, "), lyn.node.text(user_name), lyn.node.text("!")}),
        lyn.node.el("p", &.{}, &.{lyn.node.text("Click below to confirm your email address:")}),
        lyn.node.el("p", &.{}, &.{
            lyn.node.el("a", &.{lyn.Attr.str("href", verify_url)}, &.{lyn.node.text("Verify Account")}),
        }),
    });
}

pub fn sendWelcome(allocator: std.mem.Allocator, email: []const u8, name: []const u8) !void {
    var mailer = lyn.mail.Mailer.init(allocator, .log);
    defer mailer.deinit();
    mailer.default_from = "noreply@myapp.example";

    const view = welcomeEmailView(name, "https://myapp.example/verify?tok=abc123");
    try mailer.sendNode(email, "Welcome to MyApp", view);
}
```

Notice that `lyn.node.render` automatically HTML-escapes `user_name` and runs `safeUrl()` on `verify_url` before sending!

---

## Step 2: Sending MIME Emails with Attachments & Live TCP SMTP

For invoices or reports, attach files with `lyn.mail.Attachment` and deliver via `sendSmtp` (pure-Zig TCP SMTP over `std.Io.net`, great with local Mailpit/MailHog on `127.0.0.1:1025` or an SMTP relay):

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn sendInvoice(allocator: std.mem.Allocator, io: std.Io, csv_bytes: []const u8) !void {
    var mailer = lyn.mail.Mailer.init(allocator, .smtp);
    defer mailer.deinit();
    mailer.smtp = .{
        .host = "127.0.0.1",
        .port = 1025,
    };

    const msg = lyn.mail.Message{
        .from = "billing@myapp.example",
        .to = "ada@lynjsx.com",
        .reply_to = "support@myapp.example",
        .subject = "Your December Invoice",
        .text_body = "Your invoice CSV is attached.",
        .html_body = "<p>Your <strong>invoice CSV</strong> is attached.</p>",
        .attachments = &.{
            .{
                .filename = "invoice-2026-12.csv",
                .content_type = "text/csv",
                .data = csv_bytes,
            },
        },
    };

    // Pure-Zig TCP SMTP (EHLO -> MAIL FROM -> RCPT TO -> DATA -> QUIT)
    try mailer.sendSmtp(io, msg);
}
```

### Building JSON Payloads for HTTP Email APIs (Resend / Postmark / Mailgun)

Many modern deployments prefer sending email over HTTPS APIs instead of raw port 25/587 SMTP. `Mailer.buildApiPayload` validates headers and outputs a clean JSON body ready for Resend, Postmark, or Mailgun:

```zig
const json_body = try lyn.mail.Mailer.buildApiPayload(allocator, msg);
defer allocator.free(json_body);
// {"from":"billing@myapp.example","to":"ada@lynjsx.com","subject":"...","html":"...","text":"..."}
```

---

## Step 3: Testing Emails with `Mailer.fake` & `assertSent`

Never hit real SMTP servers in unit tests. `Mailer.fake(allocator)` uses `.array` transport to capture every sent message in `mailer.sent`:

```zig
test "welcome email renders escaped HTML and rejects CRLF injection" {
    const allocator = std.testing.allocator;
    var mailer = lyn.mail.Mailer.fake(allocator);
    defer mailer.deinit();
    mailer.default_from = "noreply@lynjsx.com";

    const view = welcomeEmailView("Ada <Admin>", "https://lynjsx.com/confirm");
    try mailer.sendNode("ada@lynjsx.com", "Welcome to Lyn-Zig", view);

    try std.testing.expect(mailer.assertSent("ada@lynjsx.com", "Welcome"));
    try std.testing.expect(std.mem.indexOf(u8, mailer.sent.items[0].html_body, "Ada &lt;Admin&gt;") != null);

    // Header injection attempt is rejected immediately
    const malicious = lyn.mail.Message{
        .from = "noreply@lynjsx.com",
        .to = "victim@example.com\r\nBcc: spy@evil.com",
        .subject = "Hello",
    };
    try std.testing.expectError(error.HeaderInjectionDetected, mailer.send(malicious));
}
```

---

## Step 4: Offloading Mail to the Background Queue

Sending SMTP or HTTP API emails synchronously inside a `POST /register` request makes sign-up feel sluggish (and fails the registration if the mail provider hiccups). Instead, enqueue a job on `lyn.queue.Queue` (see [Durable Job Queue](queue.md)) with `.max_attempts = 5` so temporary mail outages retry automatically with exponential backoff.

---

## Complete API Reference (`src/mail/mail.zig`)

### `TransportKind`

| Variant | Behavior |
| --- | --- |
| `.array` | Stores every `SentRecord` in `mailer.sent` in memory (used by `Mailer.fake`). |
| `.log` | Writes `[Lyn Mail] To=... Subject=...` via `std.log.info` (great for local development). |
| `.smtp` | Pure-Zig TCP SMTP delivery via `mailer.sendSmtp(io, msg)` (configure `mailer.smtp`). |
| `.resend` | HTTP API driver using `Mailer.buildApiPayload` and `mailer.api_key`. |
| `.postmark` | HTTP API driver using `Mailer.buildApiPayload` and `mailer.api_key`. |
| `.mailgun` | HTTP API driver using `Mailer.buildApiPayload` and `mailer.api_key`. |

### `Message` & `Mailer` Methods

| Method | Signature | Purpose |
| --- | --- | --- |
| `Message.validateHeaders()` | `!void` | Rejects empty `from`/`to` (`error.MissingAddress`) and `\r`/`\n` (`error.HeaderInjectionDetected`). |
| `Message.buildMime(allocator)` | `![]u8` | Builds RFC-compliant plain, HTML, or `multipart/mixed` MIME message with base64 attachments. |
| `Mailer.init(allocator, transport)` | `Mailer` | Creates a mailer instance; always pair with `defer mailer.deinit();`. |
| `Mailer.fake(allocator)` | `Mailer` | Shorthand for `Mailer.init(allocator, .array)`. |
| `Mailer.sendNode(to, subject, view)` | `!void` | Renders a `lyn.Node` into escaped HTML and sends it using `default_from`. |
| `Mailer.send(msg)` | `!void` | Validates headers and dispatches according to `self.transport`. |
| `Mailer.sendSmtp(io, msg)` | `!void` | Connects over TCP (`smtp.host`:`smtp.port`) and transmits raw MIME via SMTP. |
| `Mailer.buildApiPayload(allocator, msg)` | `![]u8` | Serializes `from`, `to`, `subject`, `html`, and `text` as JSON. |
| `Mailer.assertSent(to, subject_substr)` | `bool` | Case-insensitive `to` check plus `subject` substring check for tests. |

---

## Where Does Each Line Run?

| Feature | Runs On | Notes |
| --- | --- | --- |
| `Message`, `Mailer`, `sendNode`, `sendSmtp`, `buildApiPayload` | Native Zig Server ONLY | Never shipped to browser JS. |
| Triggering email from UI | Browser button -> Server RPC / Endpoint -> `Queue` -> `Mailer` | Keeps SMTP credentials and API keys strictly server-side. |

### What Reaches the Browser (Security)

- `mailer.api_key` and `mailer.smtp.password` stay inside `.env` and Zig memory — never expose them in `lyn.state()` or `lyn.context()`.
- `Message.validateHeaders()` runs automatically on `send()`, `buildMime()`, and `buildApiPayload()`, closing header-injection attacks even when subjects include user-supplied names.

---

## Common Mistakes & Troubleshooting

### 1. Getting `error.HeaderInjectionDetected` when user names contain newlines

Trim `\r` and `\n` from user-provided strings before interpolating them into `msg.subject` or `msg.to`.

### 2. Getting `error.MissingAddress`

Both `msg.from` and `msg.to` must be non-empty. When using `mailer.sendNode(...)`, `from` automatically uses `mailer.default_from` (which defaults to `"noreply@lynjsx.com"` — override it to your domain).

### 3. Forgetting `defer mailer.deinit();`

`Mailer` duplicates and stores sent records in `self.sent`. Always add `defer mailer.deinit();` so `zig build test` passes with zero leaks.

---

## Try It Yourself

1. Write a `sendPasswordReset` function that renders a `lyn.Node` email containing a reset link and sends it via `Mailer.fake`.
2. Assert in a Zig test that `mailer.assertSent("student@uni.edu", "Reset")` returns `true` and that `Message.buildMime` includes `Content-Transfer-Encoding: base64` when an attachment is added.
3. Run `zig build test`.

## Next Steps

- [Durable Job Queue & Live Progress](queue.md) — send emails asynchronously with retries.
- [Scheduled Tasks & Cron](schedule.md) — schedule daily or weekly email digests.
- [Testing & Headless Browser E2E](testing.md) — combine `Mailer.fake` with `AppTester`.
