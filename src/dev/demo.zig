//! The page of a demo in Studio's Online Explorer. The component and its example come from a repository, so this is somebody
//! else's code, and nothing of it is compiled or run in this process, or becomes a part of the project:
//!
//! - `lynz demo:render` makes an app of the two, in a new folder of its own among the temporary ones, builds it and asks it
//!   for its page, once. It gets only what it needs of the environment (no `.env`, no keys, no tokens), a time limit and a
//!   limit on what it writes, and whatever it started ends with it;
//! - the program that the demo becomes may do next to nothing (`confine`): no network, no other program, no file of this
//!   computer to read, none to write;
//! - one is made at a time.
//!
//! It is a layer, not a container: Studio asks before it runs what isn't of the default repository, and the browser shows
//! the page in a frame of an origin of its own (`headers`).
const std = @import("std");
const builtin = @import("builtin");
const uikit = @import("../ui/uikit.zig");
const files = @import("../core/files.zig");
const runtime = @import("../runtime/embed.zig");
const sync = @import("../core/sync.zig");
const trace = @import("../core/trace.zig");

const Allocator = std.mem.Allocator;
const Kit = uikit.Kit;

/// Of whatever a demo answers. `sandbox` gives it an origin of its own, also when its address is opened outside the frame.
pub const headers = [_][2][]const u8{
    .{ "Cache-Control", "no-store" },
    .{ "Content-Security-Policy", "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'" },
    .{ "Referrer-Policy", "no-referrer" },
    .{ "X-Content-Type-Options", "nosniff" },
    .{ "X-Frame-Options", "SAMEORIGIN" },
};

/// All of it. The program itself gets `render_ms` of this; the rest is for the compiler.
const build_ms = 300_000;
pub const render_ms = 10_000;
pub const max_page = 5 * 1024 * 1024;
/// How many pages stay in the cache folder
const kept_pages = 20;

/// What `lynz demo:render` finds in the folder.
pub const page_source = "const lyn = @import(\"lyn\");\n\n//lyn:route GET /\npub fn LynStudioDemoPage() lyn.Node {\n    return (<Demo />);\n}\n";

/// What of the environment `lynz` and the compiler get, when it is there.
const passed_on = [_][]const u8{ "PATH", "ZIG", "LYN_ZIG_ROOT", "SYSTEMROOT", "DEVELOPER_DIR", "SDKROOT" };

var building: sync.Mutex = .{};

/// The HTML of the example's component `Demo`. `lynz` is the program that serves the project (null: nobody said).
pub fn page(k: Kit, lynz: ?[]const u8, environ: ?*const std.process.Environ.Map, component: []const u8, example: []const u8, title: []const u8) ![]const u8 {
    const a = k.a;
    const cfg = try k.config();
    const demos = try k.path(try std.fmt.allocPrint(a, "{s}/studio-demos", .{cfg.cache_dir}));
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ @import("lyn_build_options").version, component, example, title }) |part| {
        h.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, part.len)));
        h.update(part);
    }
    const key = std.fmt.bytesToHex(h.finalResult(), .lower);
    const kept = try std.fmt.allocPrint(a, "{s}/{s}.html", .{ demos, key[0..32] });
    if (files.kindOf(k.io, kept) == .file) if (files.read(a, k.io, kept, 2 * max_page)) |html| return html else |_| {};

    for (try uikit.componentsOf(a, example)) |c| {
        if (std.mem.eql(u8, c, "Demo")) break;
    } else return k.refusal.no(500, "The demo has no component Demo", .{});
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return k.refusal.no(500, "A demo is somebody else's program, and on this system lynz can't keep it from the network and your files: look at its source, or run it on macOS or Linux.", .{});
    const exe = lynz orelse return k.refusal.no(500, "Demos are made by lynz: start the app with lynz serve.", .{});
    if (!building.tryLock()) return k.refusal.no(500, "Another demo is being made. Try again in a moment.", .{});
    defer building.unlock();

    const cwd = std.Io.Dir.cwd();
    const dir = try newFolder(k);
    defer cwd.deleteTree(k.io, dir) catch {};
    const name = try std.json.Stringify.valueAlloc(a, .{ .name = title, .navigation = "mpa" }, .{});
    for ([_][2][]const u8{
        .{ "lyn.json", name },
        .{ "ui/components/component.lynz", component },
        .{ "ui/components/demo.lynz", example },
        .{ "ui/pages/index.lynz", page_source },
    }) |f| try files.replace(k.io, try std.fs.path.join(a, &.{ dir, f[0] }), f[1]);
    // (what the compiler keeps, so that the next demo takes seconds)
    const cache = try k.path(try std.fmt.allocPrint(a, "{s}/demo-zig", .{cfg.cache_dir}));
    try cwd.createDirPath(k.io, cache);
    const real_cache = try cwd.realPathFileAlloc(k.io, cache, a);

    var env = std.process.Environ.Map.init(a);
    if (environ) |given| for (passed_on) |key_| if (given.get(key_)) |v| try env.put(key_, v);
    for ([_][]const u8{ "HOME", "TMPDIR" }) |key_| try env.put(key_, dir);
    try env.put("LANG", "C.UTF-8");
    try env.put("ZIG_GLOBAL_CACHE_DIR", real_cache);
    const done = try limited(a, k.io, .{ .argv = &.{ exe, "demo:render", dir, "--cache", real_cache }, .cwd = dir, .env = &env, .ms = build_ms, .bytes = max_page });
    // (what a program says of itself names its folder)
    const said = try std.mem.replaceOwned(u8, a, std.mem.trim(u8, done.err, " \r\n"), dir, "");
    switch (done.end) {
        .time => return k.refusal.no(500, "The demo took longer than {d} seconds, so it was stopped", .{build_ms / 1000}),
        .bytes => return k.refusal.no(500, "The demo wrote more than {d} MB, so it was stopped", .{max_page / 1024 / 1024}),
        .failed => return k.refusal.no(500, "{s}", .{if (said.len > 0) said else "The demo doesn't work, and says nothing about it"}),
        .ok => {},
    }
    const html = try selfContained(a, done.out);
    files.replace(k.io, kept, html) catch {};
    forgetOld(k, demos);
    return html;
}

/// A folder that nobody else can look into, with a name that nobody else knows.
fn newFolder(k: Kit) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const tmp = @import("../core/running.zig").setting("TMPDIR") orelse "/tmp";
    var random: [12]u8 = undefined;
    try k.io.randomSecure(&random);
    const dir = try std.fmt.allocPrint(k.a, "{s}/lyn-demo-{s}", .{ std.mem.trimEnd(u8, tmp, "/"), &std.fmt.bytesToHex(random, .lower) });
    cwd.createDir(k.io, dir, @fromBackingInt(0o700)) catch |err| return k.refusal.no(500, "There is no folder for the demo: {s}", .{@errorName(err)});
    // (macOS's /tmp is a link, and what limits the demo goes by real paths)
    return cwd.realPathFileAlloc(k.io, dir, k.a);
}

/// The page with its script in it: the frame has another origin, and needs nothing of the app.
fn selfContained(a: Allocator, given: []const u8) ![]const u8 {
    var html = given;
    if (std.mem.indexOf(u8, html, " data-lyn-runtime")) |mark| if (std.mem.lastIndexOf(u8, html[0..mark], "<script")) |start| {
        if (std.mem.indexOfPos(u8, html, mark, "</script>")) |end| {
            const js = try std.mem.replaceOwned(u8, a, runtime.coreScript(), "</script", "<\\/script");
            html = try std.mem.concat(a, u8, &.{ html[0..start], "<script data-lyn-runtime>", js, html[end..] });
        }
    };
    const at = std.mem.indexOf(u8, html, "<body>") orelse return html;
    return std.mem.concat(a, u8, &.{ html[0..at], "<body style=\"margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif\">", html[at + "<body>".len ..] });
}

/// Keeps the pages that were made last. Another one is made again when somebody looks at it.
fn forgetOld(k: Kit, demos: []const u8) void {
    const Made = struct { name: []const u8, at: i96 };
    var all: std.ArrayList(Made) = .empty;
    var d = std.Io.Dir.cwd().openDir(k.io, demos, .{ .iterate = true }) catch return;
    defer d.close(k.io);
    var it = d.iterate();
    while (it.next(k.io) catch return) |e| {
        const s = d.statFile(k.io, e.name, .{ .follow_symlinks = false }) catch continue;
        all.append(k.a, .{ .name = k.a.dupe(u8, e.name) catch return, .at = s.mtime.nanoseconds }) catch return;
    }
    std.mem.sort(Made, all.items, {}, struct {
        fn f(_: void, x: Made, y: Made) bool {
            return x.at > y.at;
        }
    }.f);
    for (all.items, 0..) |m, i| if (i >= kept_pages) d.deleteFile(k.io, m.name) catch {};
}

// --- Processes with limits ----------------------------------------------------------------------------------------------

pub const Limited = struct {
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    ms: u64,
    bytes: usize,
    /// A process group of its own, which ends as a whole. Not for a program that can't start others: that one ends with
    /// the group that it is in.
    group: bool = true,
};

pub const Done = struct { end: enum { ok, failed, time, bytes }, out: []const u8, err: []const u8 };

/// Runs a program with a time limit and a limit on its output. What it started ends with it; and one of those that left its
/// group, and holds on to the output, isn't waited for.
pub fn limited(a: Allocator, io: std.Io, what: Limited) !Done {
    var child = try std.process.spawn(io, .{ .argv = what.argv, .cwd = .{ .path = what.cwd }, .environ_map = what.env, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .pgid = if (what.group) 0 else null });
    const pid = child.id.?;
    const all = if (what.group) -pid else pid;
    var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
    var fds = [_]std.posix.pollfd{
        .{ .fd = child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = child.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const now = struct {
        fn f(i: std.Io) u64 {
            return @intCast(@divTrunc(std.Io.Clock.awake.now(i).nanoseconds, std.time.ns_per_ms));
        }
    }.f;
    const until = now(io) + what.ms;
    var stopped: ?@FieldType(Done, "end") = null;
    while (stopped == null and (fds[0].fd >= 0 or fds[1].fd >= 0)) {
        const left = until -| now(io);
        if (left == 0) {
            stopped = .time;
            break;
        }
        _ = std.posix.poll(&fds, @intCast(@min(left, 1000))) catch break;
        for (&fds, &texts) |*fd, *text| {
            if (fd.fd < 0 or fd.revents == 0) continue;
            const room = try text.addManyAsSlice(a, 64 * 1024);
            const n = std.posix.read(fd.fd, room) catch 0;
            text.items.len -= room.len - n;
            if (n == 0) fd.fd = -1; // (poll leaves it out)
            if (text.items.len > what.bytes) stopped = .bytes;
        }
    }
    // Its group, which is there also when the program itself is gone
    if (stopped != null) std.posix.kill(all, .KILL) catch {};
    // (it closed its output and still runs: it has said what it had to say)
    var term: std.process.Child.Term = .{ .exited = 1 };
    if (stopped == null) {
        var late: Late = .{ .pid = all, .ms = @intCast(@min(until -| now(io), 2000)) };
        const t = std.Thread.spawn(.{}, Late.watch, .{&late}) catch null;
        term = child.wait(io) catch .{ .exited = 1 };
        late.over.store(true, .release);
        if (t) |th| th.join();
    } else child.kill(io);
    if (what.group) std.posix.kill(-pid, .KILL) catch {};
    return .{ .end = stopped orelse (if (term == .exited and term.exited == 0) .ok else .failed), .out = texts[0].items, .err = texts[1].items };
}

const Late = struct {
    pid: std.posix.pid_t,
    ms: u64,
    over: std.atomic.Value(bool) = .init(false),

    fn watch(self: *Late) void {
        var waited: u64 = 0;
        while (waited < self.ms) : (waited += 20) {
            if (self.over.load(.acquire)) return;
            sync.sleepMs(20);
        }
        if (!self.over.load(.acquire)) std.posix.kill(self.pid, .KILL) catch {};
    }
};

// --- What a demo's program may do ------------------------------------------------------------------------------------------

/// Text for `sandbox-exec`: a path in quotes.
fn quoted(a: Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (path) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
    return out.items;
}

/// macOS: only what is listed is allowed. That is the program itself and the system's libraries; no network, no other
/// program, no file of the person's, and nothing to write to but the pipes it was given.
pub fn renderProfile(a: Allocator, exe: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\(version 1)
        \\(deny default)
        \\(allow process-exec (literal {0s}))
        \\(allow file-read-metadata)
        \\(allow file-read* (literal {0s}) (literal "/") (subpath "/usr/lib") (subpath "/System/Library") (subpath "/System/Cryptexes") (subpath "/private/var/db/dyld") (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom"))
        \\(allow file-map-executable (literal {0s}) (subpath "/usr/lib") (subpath "/System/Library") (subpath "/System/Cryptexes"))
        \\(allow sysctl-read)
        \\(allow process-info* (target self))
        \\(allow signal (target self))
        \\
    , .{try quoted(a, exe)});
}

/// macOS: the compiler may read what the system has, and in the folders of people only what is given;
/// it writes to `writes` only, and asks nobody on the network. (A source can have the compiler put any file into the
/// program.)
pub fn buildProfile(a: Allocator, homes: []const []const u8, reads: []const []const u8, writes: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "(version 1)\n(allow default)\n(deny network*)\n(deny file-write*)\n(allow file-write* (literal \"/dev/null\") (literal \"/dev/tty\")");
    for (writes) |w| try out.print(a, " (subpath {s})", .{try quoted(a, w)});
    try out.appendSlice(a, ")\n");
    try out.appendSlice(a, "(deny file-read-data");
    for (homes) |h| try out.print(a, " (subpath {s})", .{try quoted(a, h)});
    try out.appendSlice(a, ")\n(allow file-read-data");
    for (reads) |r| try out.print(a, " (subpath {s})", .{try quoted(a, r)});
    for (writes) |w| try out.print(a, " (subpath {s})", .{try quoted(a, w)});
    try out.appendSlice(a, ")\n");
    try out.appendSlice(a, "(deny file-read-data (regex #\"/\\.env[^/]*$\"))\n");
    return out.items;
}

const linux = std.os.linux;

/// `lynz demo:run <program>`: becomes the demo's program, with limits that it can't lift again. Only comes back when that
/// doesn't work.
pub fn runConfined(a: Allocator, io: std.Io, exe: []const u8, env: *const std.process.Environ.Map) anyerror!void {
    const posix = std.posix;
    const Limit = struct {
        fn set(what: posix.rlimit_resource, n: u64) !void {
            try posix.setrlimit(what, .{ .cur = @intCast(n), .max = @intCast(n) });
        }
    };
    try Limit.set(.CPU, render_ms / 1000);
    try Limit.set(.FSIZE, 0);
    try Limit.set(.CORE, 0);
    var argv: std.ArrayList([]const u8) = .empty;
    switch (builtin.os.tag) {
        .macos => try argv.appendSlice(a, &.{ "/usr/bin/sandbox-exec", "-p", try renderProfile(a, exe) }),
        .linux => {
            try Limit.set(.AS, 2 << 30);
            try confineLinux(a, exe);
        },
        else => return error.Unsupported,
    }
    try argv.appendSlice(a, &.{ exe, "--render", "/" });
    return std.process.replace(io, .{ .argv = argv.items, .environ_map = env });
}

/// Linux: Landlock says which files it may use (its own program, to read and run), and seccomp which calls the kernel
/// answers: none for a network, another process, or tracing one.
fn confineLinux(a: Allocator, exe: []const u8) !void {
    if (comptime builtin.os.tag != .linux) return;
    const check = struct {
        fn f(rc: usize) !usize {
            return if (linux.errno(rc) == .SUCCESS) rc else error.NoSandbox;
        }
    }.f;
    _ = try check(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0));

    // Every right on files of the first version of Landlock, which all later ones have
    const execute: u64 = 1 << 0;
    const read_file: u64 = 1 << 2;
    var handled: u64 = (1 << 13) - 1;
    const rules = try check(linux.syscall3(.landlock_create_ruleset, @intFromPtr(&handled), @sizeOf(u64), 0));
    const file = try check(linux.open(try a.dupeSentinel(u8, exe, 0), .{ .PATH = true, .CLOEXEC = true }, 0));
    const Rule = extern struct { allowed: u64 align(4), fd: i32 };
    var rule: Rule = .{ .allowed = execute | read_file, .fd = @intCast(file) };
    _ = try check(linux.syscall4(.landlock_add_rule, rules, 1, @intFromPtr(&rule), 0));
    _ = try check(linux.syscall2(.landlock_restrict_self, rules, 0));

    const filter = comptime seccompFilter() orelse return error.NoSandbox;
    const Program = extern struct { len: c_ushort, filter: [*]const Bpf };
    const program: Program = .{ .len = filter.len, .filter = filter.ptr };
    _ = try check(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &program));
}

const Bpf = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };

/// What a program needs that computes, and writes to its pipes. (`execve` begins it: Landlock says that it is the only one.)
const allowed_calls = [_][]const u8{
    "read",            "write",          "readv",          "writev",        "pread64",       "preadv",       "preadv2",         "close",         "lseek",
    "mmap",            "munmap",         "mprotect",       "mremap",        "madvise",       "brk",          "futex",           "exit",          "exit_group",
    "rt_sigaction",    "rt_sigprocmask", "rt_sigreturn",   "sigaltstack",   "gettid",        "getpid",       "getppid",         "clock_gettime", "clock_getres",
    "clock_nanosleep", "nanosleep",      "getrandom",      "open",          "openat",        "stat",         "fstat",           "newfstatat",    "statx",
    "access",          "faccessat",      "faccessat2",     "readlink",      "readlinkat",    "getcwd",       "prlimit64",       "getrlimit",     "set_tid_address",
    "set_robust_list", "rseq",           "arch_prctl",     "membarrier",    "sched_yield",   "sched_getaffinity", "poll",       "ppoll",         "fcntl",
    "uname",           "sysinfo",        "getuid",         "geteuid",       "getgid",        "getegid",      "execve",          "dup",           "restart_syscall",
};

/// A program for the kernel's packet filter, which gets each call. Null for a machine whose numbers aren't here.
fn seccompFilter() ?[]const Bpf {
    @setEvalBranchQuota(1_000_000);
    const load = 0x20; // BPF_LD | BPF_W | BPF_ABS
    const equal = 0x15; // BPF_JMP | BPF_JEQ | BPF_K
    const any_bit = 0x45; // BPF_JMP | BPF_JSET | BPF_K
    const answer = 0x06; // BPF_RET | BPF_K
    const allow = 0x7fff_0000;
    const refuse = 0x0005_0000 | 1; // EPERM
    const absent = 0x0005_0000 | 38; // ENOSYS
    const machine: u32 = switch (builtin.cpu.arch) {
        .x86_64 => 0xc000_003e,
        .aarch64 => 0xc000_00b7,
        else => return null,
    };
    var out: []const Bpf = &.{
        .{ .code = load, .k = 4 }, // the machine: another one has other numbers
        .{ .code = equal, .jt = 1, .k = machine },
        .{ .code = answer, .k = 0x8000_0000 }, // the end of the process
        .{ .code = load, .k = 0 }, // the call
        // (a C library takes clone when there is no clone3; the flags of that one can be read here)
        .{ .code = equal, .jf = 1, .k = @intFromEnum(linux.SYS.clone3) },
        .{ .code = answer, .k = absent },
        // clone makes a thread or a process: only a thread is allowed
        .{ .code = equal, .jf = 4, .k = @intFromEnum(linux.SYS.clone) },
        .{ .code = load, .k = 16 },
        .{ .code = any_bit, .jf = 1, .k = 0x0001_0000 }, // CLONE_THREAD
        .{ .code = answer, .k = allow },
        .{ .code = answer, .k = refuse },
    };
    for (allowed_calls) |name| if (@hasField(linux.SYS, name)) {
        out = out ++ [_]Bpf{ .{ .code = equal, .jf = 1, .k = @intFromEnum(@field(linux.SYS, name)) }, .{ .code = answer, .k = allow } };
    };
    return out ++ [_]Bpf{.{ .code = answer, .k = refuse }};
}

const T = std.testing;

/// `lynz`, as a script that does what the test wants to see handled.
fn fake(box: *uikit.Sandbox, script: []const u8) ![]const u8 {
    const a = box.arena.allocator();
    try box.put("lynz", try std.mem.concat(a, u8, &.{ "#!/bin/sh\n", script }));
    const at = try std.Io.Dir.cwd().realPathFileAlloc(T.io, try std.fs.path.join(a, &.{ box.dir, "lynz" }), a);
    if (std.posix.system.chmod(try a.dupeSentinel(u8, at, 0), 0o755) != 0) return error.Chmod;
    return at;
}

const demo_source = "const lyn = @import(\"lyn\");\npub fn Demo() lyn.Node {\n    return (<b>x</b>);\n}\n";

test "a demo is made in a folder of its own, without the app's environment, once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    const a = box.arena.allocator();
    var env = std.process.Environ.Map.init(T.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("APP_KEY", "4711-app-key");
    try env.put("AWS_SECRET_ACCESS_KEY", "4711-aws");
    const lynz = try fake(&box,
        \\echo "<html><body><p>`env | sort | tr '\n' ' '`</p><p>$*</p><p>`cat ui/components/component.lynz ui/components/demo.lynz | tr '<' '['`</p>"
        \\echo '<script src="/_lyn/lyn.js?v=1" data-lyn-runtime></script></body></html>'
        \\ls -ld . | cut -c1-10
        \\date +%N >> "$4/runs"
        \\
    );
    const html = try page(k, lynz, &env, "// the component\n", demo_source, "Card \"</script>\"");
    try T.expect(std.mem.indexOf(u8, html, "4711") == null);
    for ([_][]const u8{ "PATH=/usr/bin:/bin", "HOME=", "ZIG_GLOBAL_CACHE_DIR=", "demo:render ", "// the component", "drwx------", "<body style=\"margin:0;" }) |x| try T.expect(std.mem.indexOf(u8, html, x) != null);
    try T.expect(std.mem.indexOf(u8, html, "src=\"/_lyn") == null and std.mem.indexOf(u8, html, "<script data-lyn-runtime>") != null);
    // Made already: nothing runs for it (and another title is another page)
    try T.expectEqualStrings(html, try page(k, null, null, "// the component\n", demo_source, "Card \"</script>\""));
    _ = try page(k, lynz, &env, "// the component\n", demo_source, "Another");
    try T.expectEqual(@as(usize, 2), std.mem.count(u8, try box.read(".lyn-cache/demo-zig/runs"), "\n"));
    // Nothing of it stays in the temporary folder
    const start = std.mem.indexOf(u8, html, "HOME=").? + 5;
    const dir = html[start..std.mem.indexOfScalarPos(u8, html, start, ' ').?];
    try T.expectEqual(null, files.kindOf(T.io, dir));

    // The newest pages are kept
    for (0..kept_pages + 4) |i| try box.put(try std.fmt.allocPrint(a, ".lyn-cache/studio-demos/{d}.html", .{i}), "x");
    _ = try page(k, lynz, &env, "// a third one\n", demo_source, "Third");
    var d = try std.Io.Dir.cwd().openDir(T.io, try std.fs.path.join(a, &.{ box.dir, ".lyn-cache/studio-demos" }), .{ .iterate = true });
    defer d.close(T.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(T.io)) |_| n += 1;
    try T.expectEqual(@as(usize, kept_pages), n);
}

test "a demo that doesn't work says why, and one is made at a time" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var box: uikit.Sandbox = undefined;
    const k = try box.init();
    defer box.deinit();
    try box.expectRefused(500, "no component Demo", page(k, null, null, "", "pub fn Other() void {}\n", ""));
    try box.expectRefused(500, "lynz serve", page(k, null, null, "", demo_source, ""));
    try box.expectRefused(500, "/ui/components/demo.lynz:3: it's broken", page(k, try fake(&box, "echo \"$2/ui/components/demo.lynz:3: it's broken\" >&2; exit 1\n"), null, "", demo_source, ""));
    try box.expectRefused(500, "says nothing", page(k, try fake(&box, "exit 3\n"), null, "", demo_source, ""));
    try box.expectRefused(500, "more than 5 MB", page(k, try fake(&box, "exec yes 'a long line of text that comes again and again'\n"), null, "", demo_source, ""));
    building.lock();
    defer building.unlock();
    try box.expectRefused(500, "Another demo", page(k, "/nonexistent/lynz", null, "", demo_source, ""));
}

test "a program with limits: its time, its output, and whatever it started" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(T.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const sh = struct {
        fn f(al: Allocator, e: *const std.process.Environ.Map, script: []const u8, ms: u64, group: bool) !Done {
            return limited(al, T.io, .{ .argv = &.{ "/bin/sh", "-c", script }, .cwd = "/", .env = e, .ms = ms, .bytes = 100_000, .group = group });
        }
    }.f;
    const began = trace.microseconds();
    const both = try sh(a, &env, "echo out; echo err >&2", 5000, true);
    try T.expect(both.end == .ok and std.mem.eql(u8, both.out, "out\n") and std.mem.eql(u8, both.err, "err\n"));
    try T.expectEqual(.failed, (try sh(a, &env, "exit 2", 5000, true)).end);
    try T.expectEqual(.time, (try sh(a, &env, "sleep 100", 200, true)).end);
    try T.expectEqual(.time, (try sh(a, &env, "exec sleep 100", 200, false)).end);
    try T.expectEqual(.bytes, (try sh(a, &env, "exec yes", 5000, false)).end);
    // It closes its output and goes on: it has nothing more to say
    try T.expectEqual(.failed, (try sh(a, &env, "exec >&- 2>&-; exec sleep 100", 5000, true)).end);
    // What it leaves behind ends too
    const left = try sh(a, &env, "sleep 100 >/dev/null 2>&1 & echo $!", 5000, true);
    try T.expectEqual(.ok, left.end);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, left.out, "\n"), 10);
    for (0..200) |_| {
        if (std.posix.system.kill(pid, @fromBackingInt(0)) != 0) break;
        sync.sleepMs(10);
    } else return error.StillThere;
    // A child in a session of its own, with the output still open: nobody waits for it
    const away = try sh(a, &env, "perl -e 'use POSIX; exit if fork; setsid(); print \"$$\\n\"; $|=1; print \"\"; sleep 30' ", 500, true);
    if (std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, away.out, "\n"), 10)) |p| std.posix.kill(p, .KILL) catch {} else |_| {}
    try T.expect((trace.microseconds() - began) / 1000 < 15_000);
}

test "what the sandboxes say" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try renderProfile(a, "/tmp/a \"b\"\\c");
    try T.expect(std.mem.indexOf(u8, r, "(deny default)") != null and std.mem.indexOf(u8, r, "(allow process-exec (literal \"/tmp/a \\\"b\\\"\\\\c\"))") != null);
    const b = try buildProfile(a, &.{"/Users"}, &.{"/Users/x/lyn"}, &.{"/private/tmp/d"});
    for ([_][]const u8{ "(deny network*)", "(deny file-write*)", "(deny file-read-data (subpath \"/Users\"))", "(subpath \"/Users/x/lyn\") (subpath \"/private/tmp/d\"))" }) |x| try T.expect(std.mem.indexOf(u8, b, x) != null);
}
