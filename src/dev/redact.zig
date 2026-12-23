//! Takes secrets out of what the profiler keeps: values under names such as `password` or `token`, in JSON that can be read
//! and in text that can't be (JSON that is cut off, a form, an address, the fields of a page), password hashes and signed
//! tokens anywhere, and wherever else a value is repeated that was taken out once.
const std = @import("std");
const request = @import("../http/request.zig");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const mask = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}";
const keys = [_][]const u8{ "password", "passwd", "pwd", "passphrase", "secret", "token", "apikey", "privatekey", "credential", "authorization", "creditcard", "cardnumber", "cvv" };
const hashes = [_][]const u8{ "$2a$", "$2b$", "$2x$", "$2y$", "$argon2", "$pbkdf2", "pbkdf2_sha256$" };

/// Whether a name is one of a secret: `apiKey`, `api_key` and `X-Api-Key` are the same.
pub fn isSecret(name: []const u8) bool {
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    for (name, 0..) |c, i| {
        // (`ssn` is a word of its own: `className` has these letters too)
        if (i + 3 <= name.len and std.ascii.eqlIgnoreCase(name[i .. i + 3], "ssn") and (i == 0 or !std.ascii.isAlphabetic(name[i - 1])) and (i + 3 == name.len or !std.ascii.isLower(name[i + 3]))) return true;
        if (!std.ascii.isAlphanumeric(c)) continue;
        if (n == buf.len) {
            // (a very long name: its end matters as much as its start)
            std.mem.copyForwards(u8, buf[0..64], buf[64..]);
            n = 64;
        }
        buf[n] = std.ascii.toLower(c);
        n += 1;
        for (keys) |k| if (std.mem.endsWith(u8, buf[0..n], k)) return true;
    }
    return false;
}

fn isHash(v: []const u8) bool {
    for (hashes) |h| if (std.mem.startsWith(u8, v, h)) return true;
    return false;
}

/// The values that one request had under secret names.
pub const Secrets = struct {
    /// An arena: nothing is freed
    a: Allocator,
    values: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn remember(self: *Secrets, v: Value) Allocator.Error!void {
        const text = switch (v) {
            .string => |s| if (s.len == 0 or eql(u8, s, mask)) return else s,
            .integer, .float, .number_string => blk: {
                const s = try textOf(self.a, v);
                if (s.len < 4) return;
                break :blk s;
            },
            else => return,
        };
        try self.values.put(self.a, text, {});
    }

    /// Remembers what is under secret names in `v`, at any depth.
    pub fn collect(self: *Secrets, v: Value, key: []const u8) Allocator.Error!void {
        switch (v) {
            .object => |o| for (o.keys(), o.values()) |k, x| try self.collect(x, if (isSecret(key)) key else k),
            .array => |list| for (list.items) |x| try self.collect(x, key),
            else => if (isSecret(key)) try self.remember(v),
        }
    }

    /// Whether this is one of the values, or a password's hash.
    pub fn has(self: *const Secrets, v: Value) Allocator.Error!bool {
        if (v == .array or v == .object or v == .null) return false;
        const text = try textOf(self.a, v);
        return isHash(text) or self.values.contains(text);
    }

    /// With more secrets than this in one request, texts are hidden whole: to look for each in every text takes too long.
    const most = 300;

    /// `text` without the values, as they are or as an address, JSON or HTML has them. (Not those so short that they are in
    /// every text.)
    pub fn forget(self: *const Secrets, text: []const u8) Allocator.Error![]const u8 {
        if (self.values.count() > most) return if (text.len > 0) mask else text;
        var forms: std.ArrayList([]const u8) = .empty;
        for (self.values.keys()) |s| {
            if (s.len < 4) continue;
            const url = try urlEncoded(self.a, s);
            const json = @import("../http/rpc.zig").encodeValue(self.a, s) catch return error.OutOfMemory;
            var html: std.ArrayList(u8) = .empty;
            try @import("../core/node.zig").escapeHtml(self.a, &html, s);
            const plus = try std.mem.replaceOwned(u8, self.a, url, "%20", "+");
            for ([_][]const u8{ s, url, plus, json[1 .. json.len - 1], html.items }) |f| if (std.mem.indexOf(u8, text, f) != null) try forms.append(self.a, f);
        }
        // (the longest first: one may be a part of another)
        std.mem.sort([]const u8, forms.items, {}, struct {
            fn longer(_: void, x: []const u8, y: []const u8) bool {
                return x.len > y.len;
            }
        }.longer);
        var out = text;
        for (forms.items) |f| out = try std.mem.replaceOwned(u8, self.a, out, f, mask);
        return out;
    }

    /// `text`, which nothing could read, without the values and without what stands after a secret name.
    pub fn redact(self: *const Secrets, text: []const u8) Allocator.Error![]const u8 {
        return redactText(self.a, try self.forget(text));
    }

    /// A value as it is shown: without the values, and without the secrets of an address that it is or has in it, such as
    /// the field `next=/reset?token=abc`.
    pub fn shown(self: *const Secrets, text: []const u8) Allocator.Error![]const u8 {
        const t = try self.forget(text);
        if (!try holdsSecret(self.a, t)) return t;
        const out = try redactText(self.a, t);
        return if (try holdsSecret(self.a, out)) mask else out;
    }
};

/// Whether `value` is or has an address with a secret, in its query (`/reset?token=abc`) or before its host
/// (`https://app:secret@host`), however often it is encoded.
fn holdsSecret(a: Allocator, value: []const u8) Allocator.Error!bool {
    var v = value;
    for (0..4) |_| {
        for (v, 0..) |c, at| switch (c) {
            '=' => {
                const name = nameBefore(v[0..at], "=&?;#");
                if (name.len == at or !oneOf(v[at - name.len - 1], "?&;")) continue;
                const rest = v[at + 1 ..];
                if (rest.len == 0 or oneOf(rest[0], "&;#") or std.ascii.isWhitespace(rest[0]) or std.mem.startsWith(u8, rest, mask)) continue;
                if (isSecret(try percentDecoded(a, name))) return true;
            },
            ':' => if (std.mem.startsWith(u8, v[at..], "://")) if (ofUser(v[at + 3 ..])) |s| {
                if (s.len > 0 and !std.mem.startsWith(u8, v[at + 3 + s.from ..], mask)) return true;
            },
            else => {},
        };
        const plain = try percentDecoded(a, v);
        if (plain.len == v.len) return false;
        v = plain;
    }
    // (encoded more often than any program does: what it says isn't known)
    return true;
}

fn percentDecoded(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) if (std.fmt.charToDigit(s[i + 1], 16) catch null) |high| if (std.fmt.charToDigit(s[i + 2], 16) catch null) |low| {
            out.appendAssumeCapacity((high << 4) | low);
            i += 2;
            continue;
        };
        out.appendAssumeCapacity(s[i]);
    }
    return out.items;
}

/// A value that is no list or object as text.
pub fn textOf(a: Allocator, v: Value) Allocator.Error![]const u8 {
    return switch (v) {
        .string, .number_string => |s| s,
        .integer => |n| std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |f| std.fmt.allocPrint(a, "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        else => "",
    };
}

fn urlEncoded(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

fn oneOf(c: u8, set: []const u8) bool {
    return std.mem.indexOfScalar(u8, set, c) != null;
}

/// How long a value is at the start of `rest`: up to one of `ends` or a space, or to its closing quote.
fn valueLength(rest: []const u8, ends: []const u8) usize {
    if (rest.len > 0 and (rest[0] == '"' or rest[0] == '\'')) {
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (rest[i] == '\\') i += 1 else if (rest[i] == rest[0]) return i + 1;
        }
        return rest.len;
    }
    for (rest, 0..) |c, i| if (oneOf(c, ends) or std.ascii.isWhitespace(c)) return i;
    return rest.len;
}

/// The name that ends `before`: in quotes (`"api key"`), or a word after one of `stops`.
fn nameBefore(before: []const u8, stops: []const u8) []const u8 {
    if (before.len > 0 and oneOf(before[before.len - 1], "\"'")) {
        const inside = before[0 .. before.len - 1];
        return if (std.mem.lastIndexOfAny(u8, inside, "\"'")) |i| inside[i + 1 ..] else inside;
    }
    var i = before.len;
    while (i > 0 and !oneOf(before[i - 1], stops) and !std.ascii.isWhitespace(before[i - 1])) i -= 1;
    return before[i..];
}

const Span = struct { from: usize, len: usize };

fn startsWithIgnoreCase(text: []const u8, start: []const u8) bool {
    return text.len >= start.len and std.ascii.eqlIgnoreCase(text[0..start.len], start);
}

fn isName(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// The password in `name:password@host`, the start of `rest`.
fn ofUser(rest: []const u8) ?Span {
    const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?# \n\"'") orelse rest.len];
    const end = std.mem.lastIndexOfScalar(u8, host, '@') orelse host.len;
    const colon = std.mem.indexOfScalar(u8, host[0..end], ':') orelse return null;
    const value = host[colon + 1 .. end];
    // (without the @, which may be cut off: a port is digits, and [::1] is an address)
    if (end == host.len) {
        if (host[0] == '[') return null;
        for (value) |c| {
            if (!std.ascii.isDigit(c)) break;
        } else return null;
    }
    return .{ .from = colon + 1, .len = value.len };
}

/// A text that is read from its start to its end once: what was looked for already isn't looked for again, so that a long
/// text takes no more time than its length. (`a:a:a:...` took half a minute for 24 KB.)
const Reader = struct {
    a: Allocator,
    text: []const u8,
    /// Up to here no value has an address with a secret in it, no `eyJ` starts a token, and `open` was looked for
    checked: usize = 0,
    no_token: usize = 0,
    seen: usize = 0,
    /// The `<` of the tag that isn't closed at `seen`
    open: ?usize = null,
    /// Where these come next, from the place asked for last
    next: [marks.len]?struct { from: usize, at: ?usize } = @splat(null),

    const marks = [_][]const u8{ ">", "value=", "content=", "\r\n\r\n", "\n\n", "\n--" };

    /// The next `mark` from `from` on. (`from` only grows.)
    fn find(self: *Reader, comptime mark: []const u8, from: usize) ?usize {
        const i = comptime for (marks, 0..) |m, n| {
            if (eql(u8, m, mark)) break n;
        } else unreachable;
        if (self.next[i]) |n| if (n.from <= from and (n.at == null or n.at.? >= from)) return n.at;
        const at = std.mem.indexOfPos(u8, self.text, from, mark);
        self.next[i] = .{ .from = from, .at = at };
        return at;
    }

    /// Where the tag begins that `at` is in.
    fn tagAt(self: *Reader, at: usize) ?usize {
        for (self.text[self.seen..at], self.seen..) |c, i| {
            if (c == '<') self.open = i else if (c == '>') self.open = null;
        }
        self.seen = at;
        return self.open;
    }

    fn holds(self: *Reader, from: usize, len: usize) Allocator.Error!bool {
        if (from < self.checked) return false;
        const value = self.text[from .. from + len];
        self.checked = from + len;
        return std.mem.indexOfScalar(u8, value, '%') != null and try holdsSecret(self.a, try percentDecoded(self.a, value));
    }
};

/// What to take out from `at` on, if anything.
fn secretAt(r: *Reader, at: usize) Allocator.Error!?Span {
    const text = r.text;
    const before = text[0..at];
    const rest = text[at..];
    switch (text[at]) {
        ':' => {
            if (std.mem.startsWith(u8, rest, "://")) {
                // https://name:password@host
                const s = ofUser(rest[3..]) orelse return null;
                return .{ .from = at + 3 + s.from, .len = s.len };
            }
            const name = nameBefore(std.mem.trimEnd(u8, before, " \t\r\n"), ",{}[]();=<>:");
            const value = std.mem.trimStart(u8, rest[1..], " \t\r\n");
            const from = text.len - value.len;
            // Where a list or an object ends isn't known, and arguments go by position: all that follows goes
            if (value.len > 0 and oneOf(value[0], "{[") and (eql(u8, name, "args") or isSecret(name))) return .{ .from = from, .len = value.len };
            if (!isSecret(name)) return null;
            // ("Bearer x" is one value)
            const scheme: usize = if (startsWithIgnoreCase(value, "bearer ")) 7 else if (startsWithIgnoreCase(value, "basic ")) 6 else 0;
            return .{ .from = from, .len = scheme + valueLength(value[scheme..], ",}]{[;") };
        },
        '=' => {
            const raw = nameBefore(before, "=&?;<>,({#");
            const name = request.urlDecode(r.a, raw) catch raw;
            if (eql(u8, name, "name") or eql(u8, name, "id")) return ofField(r, at);
            if (!isSecret(name) and at + 1 < r.checked) return null;
            const long = valueLength(rest[1..], "&;<>");
            return if (isSecret(name) or try r.holds(at + 1, long)) .{ .from = at + 1, .len = long } else null;
        },
        '$', 'p' => return if (isHash(rest)) .{ .from = at, .len = valueLength(rest, "\"'<>&,") } else null,
        'e' => {
            if (at < r.no_token or !std.mem.startsWith(u8, rest, "eyJ") or (at > 0 and isName(before[at - 1]))) return null;
            var long: usize = 0;
            while (long < rest.len and (std.ascii.isAlphanumeric(rest[long]) or oneOf(rest[long], "-_."))) long += 1;
            if (std.mem.countScalar(u8, rest[0..long], '.') >= 2) return .{ .from = at, .len = long };
            r.no_token = at + long;
            return null;
        },
        else => return null,
    }
}

fn redactText(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var kept: usize = 0; // (up to here it is in `out`)
    var at: usize = 0;
    var reader: Reader = .{ .a = a, .text = text };
    while (at < text.len) {
        const s = try secretAt(&reader, at) orelse {
            at += 1;
            continue;
        };
        if (s.len == 0 or s.from < kept) {
            at += 1;
            continue;
        }
        const value = text[s.from .. s.from + s.len];
        try out.appendSlice(a, text[kept..s.from]);
        const quote: []const u8 = if (value.len > 1 and oneOf(value[0], "\"'")) value[0..1] else "";
        try out.appendSlice(a, quote);
        try out.appendSlice(a, mask);
        if (quote.len > 0 and value[value.len - 1] == quote[0]) try out.appendSlice(a, quote);
        kept = s.from + s.len;
        at = kept;
    }
    if (kept == 0) return text;
    try out.appendSlice(a, text[kept..]);
    return out.items;
}

/// The value of a field with a secret name, whose `name=` ends at `at`: of a page (`<input name="token" value="...">`), or of a
/// form with files, where it stands after an empty line and before the next `--`.
fn ofField(r: *Reader, at: usize) ?Span {
    const text = r.text;
    const long = valueLength(text[at + 1 ..], ">;");
    if (!isSecret(std.mem.trim(u8, text[at + 1 ..][0..long], "\"'"))) return null;
    const after = at + 1 + long;
    if (r.tagAt(at) != null) {
        // (before the name or after it: before it, it is out already when it is a secret that is known)
        const tag_end = r.find(">", after) orelse text.len;
        var from: ?usize = null;
        inline for (.{ "value=", "content=" }) |k| if (r.find(k, after)) |i| if (i + k.len <= tag_end) {
            from = @min(from orelse text.len, i + k.len);
        };
        const f = from orelse return null;
        return .{ .from = f, .len = valueLength(text[f..tag_end], ">") };
    }
    const crlf = r.find("\r\n\r\n", after);
    const lf = r.find("\n\n", after);
    const from = @min(if (crlf) |i| i + 4 else text.len, if (lf) |i| i + 2 else text.len);
    if (crlf == null and lf == null) return null;
    const end = r.find("\n--", from) orelse text.len;
    return .{ .from = from, .len = std.mem.trimEnd(u8, text[from..end], if (end < text.len) "\r" else "").len };
}

const T = std.testing;

fn parsed(a: Allocator, json: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, json, .{});
}

test "names of secrets" {
    for ([_][]const u8{ "password", "Password2", "user[password]", "apiKey", "api_key", "X-Api-Key", "csrf-token", "ssn", "user_ssn", "SSN2", "private.key", "cardNumber", "credentials", &(@as([200]u8, @splat('x')) ++ "password".* ++ @as([200]u8, @splat('y'))) }) |n| {
        errdefer std.debug.print("{s}\n", .{n});
        try T.expect(isSecret(n));
    }
    for ([_][]const u8{ "", "className", "class_name", "pass", "key", "author", "\u{e9}\u{1fad6}", "session", "ss", "note" }) |n| {
        errdefer std.debug.print("{s}\n", .{n});
        try T.expect(!isSecret(n));
    }
}

test "secrets in text that nothing can read" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const none: Secrets = .{ .a = arena.allocator() };
    for ([_][2][]const u8{
        .{ "{\"email\":\"a@x.test\",\"password\":\"hunter2", "{\"email\":\"a@x.test\",\"password\":\"" ++ mask },
        .{ "{\"password\" : \"hun\\\"ter2\",}", "{\"password\" : \"" ++ mask ++ "\",}" },
        .{ "{\"pwd\":12345,\"n\":7", "{\"pwd\":" ++ mask ++ ",\"n\":7" },
        .{ "{\"tokens\":[\"one\",\"hunter2\"],\"x\":", "{\"tokens\":" ++ mask },
        .{ "{\"fn\":\"sign_in\",\"args\":[\"me\",\"hunter2\"]", "{\"fn\":\"sign_in\",\"args\":" ++ mask },
        .{ "email=a%40x.test&user%5Bpassword%5D=hunter2&page=2", "email=a%40x.test&user%5Bpassword%5D=" ++ mask ++ "&page=2" },
        .{ "/next?access_token=hunter2", "/next?access_token=" ++ mask },
        .{ "http://localhost/reset?token=hunter2#top", "http://localhost/reset?token=" ++ mask },
        .{ "connect to postgres://ann:hunter2@db.test:5432/x failed", "connect to postgres://ann:" ++ mask ++ "@db.test:5432/x failed" },
        .{ "https://ann:hunter2", "https://ann:" ++ mask },
        .{ "https://lyn.test:8443/a?b=c http://[::1]:80 http://a:", "https://lyn.test:8443/a?b=c http://[::1]:80 http://a:" },
        .{ "Authorization: Bearer hunter2\nx: y", "Authorization: " ++ mask ++ "\nx: y" },
        .{ "password: hunter2, name: Ann", "password: " ++ mask ++ ", name: Ann" },
        .{ "key: eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJl done", "key: " ++ mask ++ " done" },
        .{ "x $2y$04$abcdefghijk y pbkdf2_sha256$1$aa$bb", "x " ++ mask ++ " y " ++ mask },
        .{ "<input type=\"hidden\" name=\"csrf_token\" value=\"hunter2\"><meta name='api-key' content='hunter2'><b>Hi</b>", "<input type=\"hidden\" name=\"csrf_token\" value=\"" ++ mask ++ "\"><meta name='api-key' content='" ++ mask ++ "'><b>Hi</b>" },
        .{ "<input name=\"csrf_token\"><b>Hi</b> value=\"7\"", "<input name=\"csrf_token\"><b>Hi</b> value=\"7\"" },
        .{ "--b\r\nContent-Disposition: form-data; name=\"password\"\r\nContent-Type: text/plain\r\n\r\nhunter2\r\n--b--\r\n", "--b\r\nContent-Disposition: form-data; name=\"password\"\r\nContent-Type: text/plain\r\n\r\n" ++ mask ++ "\r\n--b--\r\n" },
        .{ "name=\"password\"\n\nhunter2", "name=\"password\"\n\n" ++ mask },
        .{ "name=\"password\" hunter", "name=\"password\" hunter" },
        // What isn't one stays
        .{ "note: a = b\nplain text \u{2615}, a password is needed", "note: a = b\nplain text \u{2615}, a password is needed" },
        .{ "a.eyJ.b eyJ.x \u{e9}:\u{1fad6} = $2 $20 \"", "a.eyJ.b eyJ.x \u{e9}:\u{1fad6} = $2 $20 \"" },
        .{ "password=", "password=" },
        .{ "token:", "token:" },
        .{ "", "" },
        .{ "name=", "name=" },
        .{ "\xff\xfe password=\xff", "\xff\xfe password=" ++ mask },
        .{ "a:b:password: x", "a:b:password: " ++ mask },
        // In an address inside an address, however often it is encoded
        .{ "/login?next=%2Freset%3Ftoken%3Dabc&b=2", "/login?next=" ++ mask ++ "&b=2" },
        .{ "/login?next=%252Fx%253Fa%253D1%2526token%253Dabc", "/login?next=" ++ mask },
        .{ "/login?next=/x?a=1%26token=abc&b=2", "/login?next=" ++ mask ++ "&b=2" },
        .{ "u=http%3A%2F%2Fa%3Apw%40h%2F next=/x?token=abc", "u=" ++ mask ++ " next=/x?token=" ++ mask },
        .{ "/login?next=%2Fx%3Fpage%3D2&a=100%25&b=a%&c=%2Ftoken%3Dabc&d=%2Fx%3Ftoken%3D", "/login?next=%2Fx%3Fpage%3D2&a=100%25&b=a%&c=%2Ftoken%3Dabc&d=%2Fx%3Ftoken%3D" },
    }) |c| try T.expectEqualStrings(c[1], try none.redact(c[0]));
    // Cut off anywhere, it doesn't show the start of a secret that began
    const all = "\u{e9} {\"password\":\"hunter2-Zo\u{eb}\\\" x\"} &token=hunter2-\u{e9}&b='\u{1fad6}' <input name='pwd' value='hunter2'> https://a:hunter2@b";
    for (0..all.len) |i| try T.expect(std.mem.indexOf(u8, try none.redact(all[0..i]), "hunter2") == null);
}

test "a value that is an address keeps no secret, however often it is encoded" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const none: Secrets = .{ .a = arena.allocator() };
    for ([_][2][]const u8{
        .{ "/reset?token=abc", "/reset?token=" ++ mask },
        .{ "%2Freset%3Ftoken%3Dabc", mask },
        .{ "%252Freset%253Ftoken%253Dabc", mask },
        .{ "%25252Freset%25253Ftoken%25253Dabc", mask },
        .{ "http://a:pw@h/", "http://a:" ++ mask ++ "@h/" },
        .{ "http%3A%2F%2Fa%3Apw%40h%2F", mask },
        .{ "/x?token=a&next=%2Fy%3Ftoken%3Dz", "/x?token=" ++ mask ++ "&next=" ++ mask },
        .{ "%2525252525252525", mask },
        // What isn't one stays
        .{ "/x?page=2", "/x?page=2" },
        .{ "%2Fx%3Fpage%3D2", "%2Fx%3Fpage%3D2" },
        .{ "100%25 of a%", "100%25 of a%" },
        .{ "the password: is said here, token=abc", "the password: is said here, token=abc" },
        .{ "/x?token=&http://h:80/", "/x?token=&http://h:80/" },
        .{ "", "" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try T.expectEqualStrings(c[1], try none.shown(c[0]));
    }
}

test "a long text takes no more time than its length" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none: Secrets = .{ .a = a };
    const text = try a.alloc(u8, 400_000);
    const clock = std.Io.Clock.awake;
    for ([_][]const u8{ "a:\"", "a:", "x:y@", "a=", "a=%41", "a", " :", "\":", "\"=", "://", "eyJ-", "-eyJ.", "name=token ", "name=\"token\";", "<name=token ", "<p id=token>", "%25", "?a=%3F", "password", "$2a", ":[", "a:'" }) |word| {
        errdefer std.debug.print("{s}\n", .{word});
        for (text, 0..) |*c, i| c.* = word[i % word.len];
        const before = clock.now(T.io);
        _ = try none.redact(text);
        _ = try none.shown(text);
        try T.expect(@divTrunc(clock.now(T.io).nanoseconds - before.nanoseconds, std.time.ns_per_ms) < 3000);
    }
    // And one with very many secrets
    var s: Secrets = .{ .a = a };
    for (0..Secrets.most + 1) |i| {
        try T.expectEqualStrings("a page", try s.forget("a page"));
        try s.collect(.{ .string = try std.fmt.allocPrint(a, "hunter{d}", .{i}) }, "password");
    }
    try T.expectEqualStrings(mask, try s.forget("a page"));
    try T.expectEqualStrings("", try s.forget(""));
}

test "a value that was taken out once is taken out wherever it is repeated" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Secrets = .{ .a = a };
    const secret = "hunter2-Zo\u{eb} \"x\" & y";
    try s.collect(try parsed(a, "{\"user\":{\"Token\":{\"value\":\"in there\"}},\"pwd\":[12345,4321,7,null,true,\"\"],\"cvv\":\"123\",\"name\":\"Ann\",\"deep\":[[[{\"secret\":\"far down\"}]]],\"passwd\":1234.5}"), "");
    try s.collect(.{ .string = secret }, "password");
    for ([_][]const u8{ secret, "hunter2-Zo%C3%AB%20%22x%22%20%26%20y", "hunter2-Zo%C3%AB+%22x%22+%26+y", "hunter2-Zo\u{eb} \\\"x\\\" & y", "hunter2-Zo\u{eb} &quot;x&quot; &amp; y" }) |form| {
        const text = try std.fmt.allocPrint(a, "no {s}, or {s}", .{ form, form });
        try T.expectEqualStrings("no " ++ mask ++ ", or " ++ mask, try s.forget(text));
    }
    try T.expectEqualStrings(mask ++ ", " ++ mask ++ ", " ++ mask ++ ", " ++ mask ++ ", 123, 7, Ann, true", try s.forget("in there, far down, 12345, 4321, 123, 7, Ann, true"));
    for ([_]Value{ .{ .string = "123" }, .{ .integer = 12345 }, .{ .float = 1234.5 }, .{ .string = "$2b$12$x" } }) |v| try T.expect(try s.has(v));
    for ([_]Value{ .{ .integer = 7 }, .{ .string = "" }, .null, .{ .bool = true }, .{ .array = .init(a) }, .{ .object = .empty } }) |v| try T.expect(!try s.has(v));
}
