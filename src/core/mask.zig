//! The one place that takes secrets out of the messages of errors before Lyn Studio or the Admin Console shows or keeps
//! them: a driver's message can repeat the address it was given, password included. (What the profiler keeps of a request
//! goes through `dev/redact.zig`.)
const std = @import("std");
const env_mod = @import("../config/env.zig");
const running = @import("running.zig");
const texts = @import("texts.zig");

const Allocator = std.mem.Allocator;

pub const text = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}";

const most_characters = 1000;
/// More of a message than this isn't even looked at
const most_bytes = 64 * 1024;
/// What a shell sets to a path, not to a secret, whatever the name looks like
const paths = [_][]const u8{ "PWD", "OLDPWD", "SSH_AUTH_SOCK" };

/// Where the app's settings are, those that are secret among them.
pub const Settings = struct {
    env: ?*const env_mod.Env = null,
    environ: ?*const std.process.Environ.Map = null,

    /// Those of the app that runs in this process.
    pub fn ofApp() Settings {
        return .{ .env = running.env, .environ = running.environ };
    }
};

/// What `secrets` leaves of `said`, at most 1,000 characters of it. (`a` is an arena.)
pub fn message(a: Allocator, settings: Settings, said: []const u8) Allocator.Error![]const u8 {
    return texts.cut(a, try secrets(a, settings, (try texts.start(a, said, most_bytes)).text), most_characters);
}

/// `said` without the user and password of an address (also one that can't be parsed, or without a scheme), the values of
/// `password=` and the like, and the values of secret settings.
pub fn secrets(a: Allocator, settings: Settings, said: []const u8) Allocator.Error![]const u8 {
    const known = try withoutSettings(a, settings, try texts.utf8(a, said));
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < known.len) {
        const from = i;
        while (i < known.len and !std.ascii.isWhitespace(known[i])) i += 1;
        try address(a, &out, known[from..i]);
        while (i < known.len and std.ascii.isWhitespace(known[i])) : (i += 1) try out.append(a, known[i]);
    }
    return withoutValues(a, out.items);
}

/// The values of the settings that are secret, as they are and as an address has them.
fn withoutSettings(a: Allocator, settings: Settings, said: []const u8) Allocator.Error![]const u8 {
    var forms: std.ArrayList([]const u8) = .empty;
    const Sources = struct { keys: []const []const u8, values: []const []const u8 };
    var sources: [2]Sources = .{ .{ .keys = &.{}, .values = &.{} }, .{ .keys = &.{}, .values = &.{} } };
    if (settings.env) |e| sources[0] = .{ .keys = e.vars.keys(), .values = e.vars.values() };
    if (settings.environ) |m| sources[1] = .{ .keys = m.keys(), .values = m.values() };
    for (sources) |s| for (s.keys, s.values) |key, value| {
        // (a shorter one is in every text)
        if (value.len < 4 or !env_mod.Env.isSecretKey(key) or isPath(key, value)) continue;
        for ([_][]const u8{ value, try urlEncoded(a, value) }) |form| if (std.mem.indexOf(u8, said, form) != null) try forms.append(a, form);
    };
    if (forms.items.len == 0) return said;
    // The longest first: one may be a part of another
    std.mem.sort([]const u8, forms.items, {}, struct {
        fn longer(_: void, x: []const u8, y: []const u8) bool {
            return x.len > y.len;
        }
    }.longer);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < said.len) {
        for (forms.items) |form| if (std.mem.startsWith(u8, said[i..], form)) {
            try out.appendSlice(a, text);
            i += form.len;
            continue :outer;
        };
        try out.append(a, said[i]);
        i += 1;
    }
    return out.items;
}

/// Whether a setting is a path of the shell's, or a folder: the app's own is in the message of each error in its files.
fn isPath(key: []const u8, value: []const u8) bool {
    for (paths) |p| if (std.mem.eql(u8, p, key)) return true;
    const drive = value.len > 2 and std.ascii.isAlphabetic(value[0]) and value[1] == ':' and (value[2] == '/' or value[2] == '\\');
    if (value[0] != '/' and !drive) return false;
    if (std.mem.indexOfScalar(u8, value, 0) != null) return false;
    // (no way of its own to the disk: the program of a demo has none, and this is in it. Where nobody can look, it is hidden)
    const io = running.io orelse return false;
    const s = std.Io.Dir.cwd().statFile(io, value, .{}) catch return false;
    return s.kind == .directory;
}

fn urlEncoded(a: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

/// A word without what an address in it has before its last `@` (`S3cr/et@1` is a password somebody has):
/// `redis://app:secret@host`, and `app:secret@host` as many clients are given it. `ann@x.example` has no password and stays.
fn address(a: Allocator, out: *std.ArrayList(u8), word: []const u8) Allocator.Error!void {
    const at = std.mem.lastIndexOfScalar(u8, word, '@') orelse return out.appendSlice(a, word);
    const before = word[0..at];
    if (std.mem.indexOf(u8, before, "://")) |scheme| {
        for ([_][]const u8{ before[0 .. scheme + 3], text, word[at..] }) |part| try out.appendSlice(a, part);
        return;
    }
    // The first colon with something behind it; not one after a closing quote, as in {"id":7,"to":"ann@x.example"}
    var next = std.mem.indexOfScalar(u8, before, ':');
    while (next) |colon| : (next = std.mem.indexOfScalarPos(u8, before, colon + 1, ':')) {
        if (colon + 1 == at or quoteEnds(before[colon -| 8..colon])) continue;
        const user = if (std.mem.lastIndexOfAny(u8, before[0..colon], "\"'`(<[{=,;")) |sign| sign + 1 else 0;
        for ([_][]const u8{ before[0..user], text, word[at..] }) |part| try out.appendSlice(a, part);
        return;
    }
    try out.appendSlice(a, word);
}

/// Whether `s` ends with a quote that closes: one at the start, or after a sign (`dsn=':secret@host'`), opens.
fn quoteEnds(s: []const u8) bool {
    if (s.len == 0 or (s[s.len - 1] != '"' and s[s.len - 1] != '\'')) return false;
    const name = std.mem.trimEnd(u8, s, "\"'\\"); // (also \", in JSON that is a text of other JSON)
    return name.len > 0 and std.mem.indexOfScalar(u8, "(<[{=,;:`", name[name.len - 1]) == null;
}

/// `said` without what stands after `password=`, `passwd=` and `pwd=`.
fn withoutValues(a: Allocator, said: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var kept: usize = 0;
    var i: usize = 0;
    while (i < said.len) {
        const value = valueAt(said, i) orelse {
            i += 1;
            continue;
        };
        try out.appendSlice(a, said[kept..value.from]);
        try out.appendSlice(a, text);
        kept = value.to;
        i = value.to;
    }
    if (kept == 0) return said;
    try out.appendSlice(a, said[kept..]);
    return out.items;
}

/// The value of the `password=` that starts at `i`, if one does.
fn valueAt(said: []const u8, i: usize) ?struct { from: usize, to: usize } {
    if (i > 0 and (std.ascii.isAlphanumeric(said[i - 1]) or said[i - 1] == '_')) return null;
    const name = for ([_][]const u8{ "password", "passwd", "pwd" }) |n| {
        if (std.ascii.startsWithIgnoreCase(said[i..], n)) break n;
    } else return null;
    var at = i + name.len;
    while (at < said.len and std.ascii.isWhitespace(said[at])) at += 1;
    if (at == said.len or said[at] != '=') return null;
    at += 1;
    while (at < said.len and std.ascii.isWhitespace(said[at])) at += 1;
    if (at == said.len) return null;
    if (said[at] == '"' or said[at] == '\'') {
        const close = std.mem.indexOfScalarPos(u8, said, at + 1, said[at]);
        return .{ .from = at, .to = if (close) |c| c + 1 else said.len };
    }
    var end = at;
    while (end < said.len and !std.ascii.isWhitespace(said[end]) and std.mem.indexOfScalar(u8, ";,&)", said[end]) == null) end += 1;
    return if (end == at) null else .{ .from = at, .to = end };
}

const T = std.testing;

test "secrets in the messages of errors (lyn-php's cases)" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = text;
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "nothing to hide: a@x.example", "nothing to hide: a@x.example" },
        .{ "redis://app:S3cr/et@1@cache:6379/0 is down", "redis://" ++ m ++ "@cache:6379/0 is down" },
        .{ "redis://app@cache", "redis://" ++ m ++ "@cache" },
        .{ "REDISS+SRV://u:p@h and mysql://v:q@i", "REDISS+SRV://" ++ m ++ "@h and mysql://" ++ m ++ "@i" },
        .{ "https://shop.example/path?x=1", "https://shop.example/path?x=1" },
        .{ "host=db;password=S3cr;user=x", "host=db;password=" ++ m ++ ";user=x" },
        .{ "Password = \"a b;c\" next", "Password = " ++ m ++ " next" },
        .{ "pwd='it' x", "pwd=" ++ m ++ " x" },
        .{ "passwd=\"never closed", "passwd=" ++ m },
        .{ "(using password: YES)", "(using password: YES)" },
        .{ "password= ;x password=) password=", "password= ;x password=) password=" },
        .{ "mypassword=x my_pwd=y pwd =\tz&", "mypassword=x my_pwd=y pwd =\t" ++ m ++ "&" },
        .{ "caf\xe9 redis://a:b@c", "caf\u{fffd} redis://" ++ m ++ "@c" },
        // Without a scheme, as many clients are given it
        .{ "dial app:S3cr/et@1@cache.internal: refused", "dial " ++ m ++ "@cache.internal: refused" },
        .{ "(app:S3cr/et@1@cache.internal:6379/0)", "(" ++ m ++ "@cache.internal:6379/0)" },
        .{ "dsn=app:S3cr@db/shop,next", "dsn=" ++ m ++ "@db/shop,next" },
        .{ "for ':S3cr@cache'\tand `u:p@h`", "for '" ++ m ++ "@cache'\tand `" ++ m ++ "@h`" },
        .{ "jdbc:mysql://u:p@h", "jdbc:mysql://" ++ m ++ "@h" },
        .{ "{\"dsn\":\"app:S3cr@db\",\"to\":\"x\"}", "{\"dsn\":\"" ++ m ++ "@db\",\"to\":\"x\"}" },
        .{ "{\"to\":\"ann@x.example\"}", "{\"to\":\"ann@x.example\"}" },
        // A colon after a closing quote is JSON's
        .{ "{\"id\":7,\"to\":\"ann@x.example\"}", "{\"id\":7,\"to\":\"ann@x.example\"}" },
        .{ "{\"id\":7,\"ok\":true,\"to\":\"ann@x.example\",\"cc\":\"bob@y.example\"}", "{\"id\":7,\"ok\":true,\"to\":\"ann@x.example\",\"cc\":\"bob@y.example\"}" },
        .{ "{\\\"id\\\":7,\\\"to\\\":\\\"ann@x.example\\\"}", "{\\\"id\\\":7,\\\"to\\\":\\\"ann@x.example\\\"}" },
        .{ "{\"full name\":7,\"to\":\"ann@x.example\"}", "{\"full name\":7,\"to\":\"ann@x.example\"}" },
        .{ "{\"url\":\"app:s3cret@host\"}", "{\"url\":\"" ++ m ++ "@host\"}" },
        .{ "{\"id\":7,\"url\":\"app:S3cr/et@1@host\"}", "{\"id\":7,\"url\":\"" ++ m ++ "@host\"}" },
        .{ "{\"id\":7,\"url\":\":S3cr@host\"}", "{\"id\":7,\"url\":\"" ++ m ++ "@host\"}" },
        .{ "{\\\"id\\\":7,\\\"url\\\":\\\":S3cr@host\\\"}", "{\\\"id\\\":7,\\\"url\\\":\\\"" ++ m ++ "@host\\\"}" },
        .{ "app:S3cr/et@1@host", m ++ "@host" },
        .{ "corp\\:S3cr@host", m ++ "@host" },
        .{ "to: ann@x.example, npm:@scope/x, @1:2, 12:30 @ home, a:b", "to: ann@x.example, npm:@scope/x, @1:2, 12:30 @ home, a:b" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try T.expectEqualStrings(c[1], try message(a, .{}, c[0]));
    }
    // Cut after it is masked: half a secret would be one too
    const long = try message(a, .{}, &(@as([985]u8, @splat('x')) ++ " redis://app:".* ++ @as([50]u8, @splat('s')) ++ "@h".*));
    try T.expect(std.mem.indexOf(u8, long, "ss") == null);
    try T.expectEqual(1001, try std.unicode.utf8CountCodepoints(long));
    // Of a message of many megabytes only the start is looked at, and long words take no time
    const huge = try a.alloc(u8, 5 << 20);
    for ([_][]const u8{ "a:", "a-", "\":\"", "@", "://", "password=" }) |word| {
        for (huge, 0..) |*c, i| c.* = word[i % word.len];
        huge[60_000] = '@';
        const clock = std.Io.Clock.awake;
        const before = clock.now(T.io);
        _ = try message(a, .{}, huge);
        try T.expect(@divTrunc(clock.now(T.io).nanoseconds - before.nanoseconds, std.time.ns_per_ms) < 2000);
    }
}

test "the values of secret settings, those that are paths apart" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = env_mod.Env.init(a);
    try env.parse("MAIL_PASSWORD=\"hunter 2/x\"\nAPI_TOKEN=abc\nSHOP_NAME=Lynx\nEMPTY_SECRET=\nLONG_SECRET=hunter 2/xyz\n");
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(T.io, ".", a);
    var environ = std.process.Environ.Map.init(a);
    for ([_][2][]const u8{ .{ "SSH_AUTH_SOCK", "/tmp/agent.42" }, .{ "AUTH_DIR", folder }, .{ "AUTH_FILE", "/no/such/folder" }, .{ "GITHUB_TOKEN", "ghp_1234" }, .{ "HOME", "/home/ann" } }) |s| try environ.put(s[0], s[1]);
    const settings: Settings = .{ .env = &env, .environ = &environ };
    try T.expectEqualStrings(text ++ "/app/boot.zig", try message(a, settings, try std.fmt.allocPrint(a, "{s}/app/boot.zig", .{folder})));
    running.io = T.io;
    defer running.io = null;
    try T.expectEqualStrings("535 " ++ text ++ " or " ++ text ++ " refused at Lynx, abc", try message(a, settings, "535 hunter 2/x or hunter%202%2Fx refused at Lynx, abc"));
    try T.expectEqualStrings(text ++ ", " ++ text ++ "z", try message(a, settings, "hunter 2/xyz, hunter 2/xz"));
    try T.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/app/boot.zig: /tmp/agent.42 {s} {s} /home/ann", .{ folder, text, text }), try message(a, settings, try std.fmt.allocPrint(a, "{s}/app/boot.zig: /tmp/agent.42 /no/such/folder ghp_1234 /home/ann", .{folder})));
    // Those of the app that runs
    running.env = &env;
    defer running.env = null;
    try T.expectEqualStrings("no " ++ text, try message(a, .ofApp(), "no hunter 2/x"));
}
