# Mail & Component HTML Emails

## What You'll Learn

Transactional emails — welcome messages, password resets, weekly digests, and invoice receipts — should use the exact same XSS-safe `lyn.Node` templating you already know, work without installing external mail libraries, and be easy to test without spamming real inboxes.

In this guide you will learn:

1. How to build MIME emails (plain text, HTML, multipart mixed, and base64 attachments) with `lyn.mail.Message`.
2. How to render `.lynz` `lyn.Node` trees straight into HTML emails using `mailer.sendNode(...)`.
3. How Lyn-Zig blocks **CRLF Email Header Injection** automatically (`validateHeaders`).
4. How `MAIL_DRIVER` chooses between the log, SMTP over TLS, Resend, Postmark and Mailgun.
5. How to test email delivery cleanly using `Mailer.fake(allocator)` and `mailer.assertSent(...)`, and how to queue mail with `lyn.mail.queue`.

### Plain-English Mental Model: Why Header Validation & MIME Matter

- **MIME (Multipurpose Internet Mail Extensions)**: Email protocols are older than HTML. When you send an email with both plain text and HTML — or with a PDF/CSV attachment — `Message.buildMime` wraps each part inside a `multipart/mixed` boundary and base64-encodes binary attachments so every mail client (Gmail, Apple Mail, Thunderbird) displays them cleanly.
- **Header Injection**: If an attacker passes `"victim@example.com\r\nBcc: attacker@evil.com"` as a recipient or subject, a naive mailer would inject an extra `Bcc:` header. `Message.validateHeaders()` scans `from`, `to`, `subject`, and `reply_to` for any `\r`, `\n` or NUL byte and fails immediately with `error.HeaderInjectionDetected`.
- **SMTP smuggling**: In SMTP, a line holding only `.` means "end of message". If a body line is just `.`, a naive mailer ends the message early and the rest of the body is read as new SMTP commands. `sendSmtp` "dot-stuffs" the body (a line starting with `.` gets one more `.`), so the message always ends where Lyn says it does.

---

## Mail in a `lynz` Project

A mail is a component, rendered with `lyn.mail.render` and queued with `lyn.mail.queue`:

```zig
pub fn sendWelcome(allocator: std.mem.Allocator, to: []const u8, name: []const u8) !void {
    const html = try lyn.mail.render(allocator, WelcomeMail, .{name});
    try lyn.mail.queue(allocator, .{ .to = to, .subject = "Welcome", .html_body = html }, .{});
}

fn WelcomeMail(name: []const u8) lyn.Node {
    return (<p>Hello {name}</p>);
}
```

A worker sends it ([Queue](queue.md)), and tries again when the mail server is down. `lyn.mail.send(msg)` sends at once; `lynz make:mail Welcome` writes a mail of its own file.

`.env` says how it goes out:

```bash
MAIL_DRIVER=smtp            # log (default: only writes a line to the log), smtp, resend, postmark, mailgun
MAIL_FROM="My App <noreply@myapp.example>"

SMTP_HOST=smtp.provider.example
SMTP_PORT=587
SMTP_USERNAME=me
SMTP_PASSWORD=secret
SMTP_TLS=auto               # auto, starttls, implicit, none

MAIL_API_KEY=secret         # resend, postmark, mailgun
MAILGUN_DOMAIN=mg.myapp.example
MAIL_API_URL=               # only for another address, such as https://api.eu.mailgun.net
```

In development, **Activity → Sent Mail** in [Lyn Studio](studio.md#live-events-scheduled-tasks-and-mail) shows the last mails with their text and HTML, also those that failed, that only went to the log or that a worker sent.

`auto` uses TLS from the start on port 465 and STARTTLS elsewhere. A server on another machine that offers no TLS is refused (`error.SmtpTlsNotOffered`) unless you write `SMTP_TLS=none`, and a password is never sent without TLS except to this machine.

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

## Step 2: Sending MIME Emails with Attachments

For invoices or reports, attach files with `lyn.mail.Attachment`. This example uses a `Mailer` of its own with a local Mailpit/MailHog on `127.0.0.1:1025`; in a `lynz` project give the same message to `lyn.mail.send` or `lyn.mail.queue`.

A server that stops answering gives an error after 30 seconds (`smtp.timeout_ms`).

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn sendInvoice(allocator: std.mem.Allocator, io: std.Io, csv_bytes: []const u8) !void {
    var mailer = lyn.mail.Mailer.init(allocator, .smtp);
    defer mailer.deinit();
    mailer.smtp = .{
        .host = "127.0.0.1", // a name or an address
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

    // Every server reply is checked: a rejected recipient returns error.SmtpRejected.
    mailer.io = io;
    try mailer.send(msg);
}
```

Addresses may use the `Name <user@example.com>` form. The address part must not contain spaces, `<`, `>`, `,`, `;`, quotes or backslashes (`error.InvalidAddress`), so it can't add extra SMTP parameters. Each field holds **one** address: `a@x.com, b@y.com` is refused, so a form field can't add recipients. Put a name with a comma or other special characters in quotes (`"Doe, Jane" <jane@x.com>`). Attachment file names can't contain quotes, slashes or control characters, and `content_type` must look like `type/subtype` (`error.InvalidAttachment`).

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

## Step 4: Testing a Project's Mail

```zig
t.host.mailer.transport = .array; // keep the mails instead of sending them
_ = try t.runJobs(&.{"default"}); // also sends the queued ones
try std.testing.expect(t.host.mailer.assertSent("ada@x.test", "Welcome"));
```

`t` is the app of `lyn.testing.start` ([Testing](testing.md)).

---

## Complete API Reference (`src/mail/mail.zig`)

### `TransportKind`

| Variant | Behavior |
| --- | --- |
| `.array` | Stores every `SentRecord` in `mailer.sent` in memory (used by `Mailer.fake`). |
| `.log` | Writes `[Lyn Mail] To=... Subject=...` via `std.log.info` (great for local development). |
| `.smtp` | SMTP with STARTTLS or TLS (configure `mailer.smtp`), AUTH PLAIN or LOGIN. |
| `.resend` | Resend's HTTPS API (`mailer.api_key`). |
| `.postmark` | Postmark's HTTPS API (`mailer.api_key` is the server token). |
| `.mailgun` | Mailgun's HTTPS API (`mailer.api_key`, `mailer.api_domain`). |

### `Message` & `Mailer` Methods

| Method | Signature | Purpose |
| --- | --- | --- |
| `Message.validateHeaders()` | `!void` | Rejects empty `from`/`to` (`error.MissingAddress`), `\r`/`\n`/NUL (`error.HeaderInjectionDetected`), bad envelope addresses (`error.InvalidAddress`) and bad attachment names/types (`error.InvalidAttachment`). |
| `Message.buildMime(allocator)` | `![]u8` | Builds RFC-compliant plain, HTML, or `multipart/mixed` MIME message with base64 attachments (CRLF line endings, 76-character base64 lines, a boundary derived from the content). |
| `Mailer.init(allocator, transport)` | `Mailer` | Creates a mailer instance; always pair with `defer mailer.deinit();`. |
| `Mailer.fake(allocator)` | `Mailer` | Shorthand for `Mailer.init(allocator, .array)`. |
| `Mailer.sendNode(to, subject, view)` | `!void` | Renders a `lyn.Node` into escaped HTML and sends it using `default_from`. |
| `Mailer.send(msg)` | `!void` | Validates headers and sends as the transport says. An empty `from` becomes `default_from`. |
| `lyn.mail.send(msg)` | `!void` | The same, with the running app's mailer. |
| `lyn.mail.queue(allocator, msg, opts)` | `!void` | Queues the message for a worker; `opts` are those of `lyn.queue.dispatch`. |
| `lyn.mail.render(allocator, view, args)` | `![]u8` | The HTML of a component, for `html_body`. |
| `Mailer.sendSmtp(io, msg)` | `!void` | Connects to `smtp.host`:`smtp.port` as `smtp.tls` says, checks the certificate and every reply, and dot-stuffs the body. |
| `lyn.mail.envelopeAddress(addr)` | `![]const u8` | Returns the bare `user@host` part of `Name <user@host>`, or `error.InvalidAddress`. |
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

### 3. No mail arrives, and no error

`MAIL_DRIVER` is not set, so mails only go to the log. A queued mail also needs a worker: see `lynz queue:status` and `lynz queue:failed`.

### 4. `error.SmtpTlsNotOffered` or `error.SmtpAuthRequiresTls`

The server is on another machine and offers no TLS, so the mail or the password would travel in clear text. Use the provider's TLS port (465 or 587), or `SMTP_TLS=none` for a relay without a password on a private network.

### 5. Forgetting `defer mailer.deinit();`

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
