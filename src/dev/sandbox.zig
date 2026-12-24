//! Somebody else's program, kept from this computer: a demo of Studio's Online Explorer while it is compiled, and while it
//! draws its page (`demo.zig`). What such a program may use is a list (`May`), and everything else fails: another program,
//! a file that isn't listed, any connection. macOS has `sandbox-exec` for that; on Linux it is Landlock for the files, and
//! a filter for the calls to the kernel.
//!
//! It is a layer, not a container: Studio still asks before it runs what isn't of the default repository.
const std = @import("std");
const builtin = @import("builtin");
const files = @import("../core/files.zig");
const sync = @import("../core/sync.zig");
const trace = @import("../core/trace.zig");

const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const posix = std.posix;

// --- Processes with limits ----------------------------------------------------------------------------------------------

pub const Limited = struct {
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    ms: u64,
    bytes: usize,
    /// The memory that the program itself may use; what it starts isn't counted
    memory: ?u64 = null,
    /// A process group of its own, which ends as a whole. Not for a program that can't start others: that one ends with
    /// the group that it is in.
    group: bool = true,
};

pub const Done = struct {
    end: enum { ok, failed, time, bytes, memory },
    out: []const u8,
    err: []const u8,
    /// What ended it, when it didn't end by itself
    signal: ?u32 = null,
};

/// Runs a program with a limit on its time, its output and its memory. What it started ends with it; and one of those that
/// left its group, and holds on to the output, isn't waited for.
pub fn limited(a: Allocator, io: std.Io, what: Limited) !Done {
    var child = try std.process.spawn(io, .{ .argv = what.argv, .cwd = .{ .path = what.cwd }, .environ_map = what.env, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .pgid = if (what.group) 0 else null });
    const pid = child.id.?;
    const all = if (what.group) -pid else pid;
    var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
    var fds = [_]posix.pollfd{
        .{ .fd = child.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = child.stderr.?.handle, .events = posix.POLL.IN, .revents = 0 },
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
        _ = posix.poll(&fds, @intCast(@min(left, if (what.memory == null) @as(u64, 1000) else 25))) catch break;
        for (&fds, &texts) |*fd, *text| {
            if (fd.fd < 0 or fd.revents == 0) continue;
            const room = try text.addManyAsSlice(a, 64 * 1024);
            const n = posix.read(fd.fd, room) catch 0;
            text.items.len -= room.len - n;
            if (n == 0) fd.fd = -1; // (poll leaves it out)
            if (text.items.len > what.bytes) stopped = .bytes;
        }
        if (what.memory) |most| if ((memoryOf(pid) orelse 0) > most) {
            stopped = .memory;
        };
    }
    // Its group, which is there also when the program itself is gone
    if (stopped != null) posix.kill(all, .KILL) catch {};
    // (it closed its output and still runs: it has said what it had to say)
    var term: std.process.Child.Term = .{ .exited = 1 };
    if (stopped == null) {
        var late: Late = .{ .pid = all, .ms = @intCast(@min(until -| now(io), 2000)) };
        const t = std.Thread.spawn(.{}, Late.watch, .{&late}) catch null;
        term = child.wait(io) catch .{ .exited = 1 };
        late.over.store(true, .release);
        if (t) |th| th.join();
    } else child.kill(io);
    if (what.group) posix.kill(-pid, .KILL) catch {};
    return .{
        .end = stopped orelse (if (term == .exited and term.exited == 0) .ok else .failed),
        .out = texts[0].items,
        .err = texts[1].items,
        .signal = if (term == .signal) @backingInt(term.signal) else null,
    };
}

const Late = struct {
    pid: posix.pid_t,
    ms: u64,
    over: std.atomic.Value(bool) = .init(false),

    fn watch(self: *Late) void {
        var waited: u64 = 0;
        while (waited < self.ms) : (waited += 20) {
            if (self.over.load(.acquire)) return;
            sync.sleepMs(20);
        }
        if (!self.over.load(.acquire)) posix.kill(self.pid, .KILL) catch {};
    }
};

/// The bytes of memory that a process uses. Null when nobody says: it is gone.
fn memoryOf(pid: posix.pid_t) ?u64 {
    if (comptime builtin.os.tag == .macos) {
        // (struct rusage_info_v0 of <sys/resource.h>)
        const Usage = extern struct { uuid: [16]u8, times: [5]u64, wired: u64, resident: u64, footprint: u64, proc: [2]u64 };
        const c = struct {
            extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, into: *Usage) c_int;
        };
        var u: Usage = undefined;
        return if (c.proc_pid_rusage(pid, 0, &u) == 0) @max(u.resident, u.footprint) else null;
    }
    if (comptime builtin.os.tag == .linux) {
        var name: [40]u8 = undefined;
        var buf: [200]u8 = undefined;
        const f = linux.open(std.fmt.bufPrintSentinel(&name, "/proc/{d}/statm", .{pid}, 0) catch return null, .{ .CLOEXEC = true }, 0);
        if (linux.errno(f) != .SUCCESS) return null;
        defer _ = linux.close(@intCast(f));
        const n = linux.read(@intCast(f), &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return null;
        // "size resident shared ...", in pages
        var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
        _ = it.next();
        const pages = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
        return pages *| std.heap.pageSize();
    }
    return null;
}

// --- The sandbox --------------------------------------------------------------------------------------------------------

/// What a program may use.
pub const May = struct {
    /// The program itself: the only one there is for it
    run: []const u8,
    /// Files, and folders with all that is in them
    read: []const []const u8 = &.{},
    /// Folders that are its own
    write: []const []const u8 = &.{},
    seconds: u64,
    /// The largest file it can make
    file: u64 = 0,
    /// Linux: all the memory that it can ask for
    memory: ?u64 = null,
    /// The compiler: a big program of this computer's, with threads and files. Anything else gets what it needs to
    /// compute, and to write to the pipes it was given.
    compiler: bool = false,
};

/// Where a sandbox fails, for the person who has to do something about it. (One process has one.)
pub var failed_at: []const u8 = "";

/// This process becomes a program that can do no more than `may` says, and none of it can be lifted again. Only comes back
/// when that doesn't work.
pub fn become(a: Allocator, io: std.Io, may: May, argv: []const []const u8, env: *const std.process.Environ.Map) anyerror {
    limits(may) catch |err| return err;
    switch (builtin.os.tag) {
        .macos => {
            const head = [_][]const u8{ "/usr/bin/sandbox-exec", "-p", profile(a, may) catch |err| return err, may.run };
            const all = std.mem.concat(a, []const u8, &.{ &head, argv }) catch |err| return err;
            return std.process.replace(io, .{ .argv = all, .environ_map = env });
        },
        .linux => return onLinux(a, io, may, argv, env),
        else => return error.NoSandbox,
    }
}

fn limits(may: May) !void {
    for ([_]struct { posix.rlimit_resource, ?u64 }{
        .{ .CPU, may.seconds },
        .{ .FSIZE, may.file },
        .{ .CORE, 0 },
        // (macOS doesn't keep this one, and `limited` looks at the memory there)
        .{ .AS, if (builtin.os.tag == .linux) may.memory else null },
    }) |l| if (l[1]) |n| try posix.setrlimit(l[0], .{ .cur = @intCast(n), .max = @intCast(n) });
}

// --- macOS

/// Folders of the system's own libraries, which every program has.
const libraries = " (subpath \"/usr/lib\") (subpath \"/System/Library\") (subpath \"/System/Cryptexes\")";

/// Text for `sandbox-exec`. Only what is listed is allowed.
pub fn profile(a: Allocator, may: May) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a,
        \\(version 1)
        \\(deny default)
        \\(allow process-exec (literal {0s}))
        \\(allow file-read-metadata)
        \\(allow sysctl-read)
        \\(allow process-info* signal (target self))
        \\(allow file-read* file-map-executable (literal {0s}){1s})
        \\(allow file-read* (literal "/") (subpath "/private/var/db/dyld") (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom")
    , .{ try quoted(a, may.run), libraries });
    for ([_][]const []const u8{ may.read, may.write }) |list| for (list) |p| try out.print(a, " (subpath {s})", .{try quoted(a, p)});
    try out.appendSlice(a, ")\n");
    // (a compiler has libraries of its own, among the folders that it reads)
    if (may.compiler) {
        try out.appendSlice(a, "(allow file-map-executable");
        for (may.read) |p| try out.print(a, " (subpath {s})", .{try quoted(a, p)});
        try out.appendSlice(a, ")\n");
    }
    if (may.write.len > 0) {
        try out.appendSlice(a, "(allow file-write* (literal \"/dev/null\")");
        for (may.write) |p| try out.print(a, " (subpath {s})", .{try quoted(a, p)});
        try out.appendSlice(a, ")\n");
    }
    return out.items;
}

/// A path in quotes.
fn quoted(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (path) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
    return out.items;
}

// --- Linux

fn onLinux(a: Allocator, io: std.Io, may: May, argv: []const []const u8, env: *const std.process.Environ.Map) anyerror {
    if (comptime builtin.os.tag != .linux) return error.NoSandbox;
    // All that needs memory comes first: afterwards there is only one call left to make
    const run = a.dupeSentinel(u8, may.run, 0) catch |err| return err;
    const args = a.allocSentinel(?[*:0]const u8, argv.len + 1, null) catch |err| return err;
    args[0] = run;
    for (argv, args[1..]) |from, *to| to.* = (a.dupeSentinel(u8, from, 0) catch |err| return err).ptr;
    const vars = a.allocSentinel(?[*:0]const u8, env.count(), null) catch |err| return err;
    for (env.keys(), env.values(), vars) |k, v, *to| to.* = (std.fmt.allocPrintSentinel(a, "{s}={s}", .{ k, v }, 0) catch |err| return err).ptr;

    onlyTheseFiles(a, io, may) catch |err| return err;
    const filter = filterOf(may.compiler, linux.getpid()) orelse return no("the machine");
    const program: extern struct { len: c_ushort, filter: [*]const Bpf } = .{ .len = @intCast(filter.n), .filter = &filter.rules };
    if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &program)) != .SUCCESS) return no("seccomp");
    return switch (linux.errno(linux.execve(run, args, vars))) {
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOEXEC => error.InvalidExe,
        else => error.Unexpected,
    };
}

fn no(where: []const u8) error{NoSandbox} {
    failed_at = where;
    return error.NoSandbox;
}

/// The rights of Landlock, by their bits. Each version of it knows more of them; one it doesn't know can't be refused.
const right = struct {
    const execute: u64 = 1 << 0;
    const write_file: u64 = 1 << 1;
    const read_file: u64 = 1 << 2;
    const read_dir: u64 = 1 << 3;
    const remove_dir: u64 = 1 << 4;
    const remove_file: u64 = 1 << 5;
    const make_dir: u64 = 1 << 7;
    const make_file: u64 = 1 << 8;
    const make_link: u64 = 1 << 12;
    const first_version: u64 = (1 << 13) - 1;
    /// Moving a file to another folder: without version 2 that never works, and a compiler does it
    const refer: u64 = 1 << 13;
    const truncate: u64 = 1 << 14;
    const ioctl_dev: u64 = 1 << 15;
    /// Those that a file can have; the rest is about what is in a folder
    const of_file = execute | write_file | read_file | truncate | ioctl_dev;
    /// To make files and folders, move them and take them away. No devices, sockets and pipes with names
    const own = write_file | read_file | read_dir | remove_dir | remove_file | make_dir | make_file | make_link | refer | truncate;
};

fn handledBy(version: usize) u64 {
    return right.first_version | (if (version >= 2) right.refer else 0) | (if (version >= 3) right.truncate else 0) | (if (version >= 5) right.ioctl_dev else 0);
}

/// Landlock says which files there are for this process.
fn onlyTheseFiles(a: Allocator, io: std.Io, may: May) !void {
    if (comptime builtin.os.tag != .linux) return;
    const version = linux.syscall3(.landlock_create_ruleset, 0, 0, 1);
    if (linux.errno(version) != .SUCCESS) return no("Landlock");
    if (may.compiler and version < 2) return no("Landlock 2");
    const handled = handledBy(version);
    // Files, TCP (version 4), and signals and sockets with names in memory (version 6)
    const refused = [3]u64{ handled, 0b11, 0b11 };
    const size: usize = if (version >= 6) 24 else if (version >= 4) 16 else 8;
    const set = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&refused), size, 0);
    if (linux.errno(set) != .SUCCESS) return no("landlock_create_ruleset");

    const reads = right.read_file | right.read_dir;
    try allow(a, io, set, may.run, right.execute | right.read_file, true);
    for (may.read) |p| try allow(a, io, set, p, reads, false);
    // (what starts a program that has libraries is a program too)
    if (may.compiler) for ([_][]const u8{ "/lib", "/lib64", "/usr/lib", "/usr/lib64", "/nix/store", "/gnu/store", "/etc/ld.so.cache", "/dev/urandom" }) |p| try allow(a, io, set, p, reads | right.execute, false);
    if (may.compiler) try allow(a, io, set, "/dev/null", right.read_file | right.write_file, false);
    for (may.write) |p| try allow(a, io, set, p, handled & right.own, true);

    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) return no("no_new_privs");
    if (linux.errno(linux.syscall2(.landlock_restrict_self, set, 0)) != .SUCCESS) return no("landlock_restrict_self");
    _ = linux.close(@intCast(set));
}

/// `needed`: without it nothing works. Another path may not be there.
fn allow(a: Allocator, io: std.Io, set: usize, path: []const u8, rights: u64, needed: bool) !void {
    const at = linux.open(try a.dupeSentinel(u8, path, 0), .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(at) != .SUCCESS) return if (needed) no("a folder that it needs") else {};
    defer _ = linux.close(@intCast(at));
    const s = std.Io.Dir.cwd().statFile(io, path, .{}) catch return if (needed) no("a folder that it needs") else {};
    const Rule = extern struct { allowed: u64 align(4), fd: i32 };
    const rule: Rule = .{ .allowed = if (s.kind == .directory) rights else rights & right.of_file, .fd = @intCast(at) };
    if (linux.errno(linux.syscall4(.landlock_add_rule, set, 1, @intFromPtr(&rule), 0)) != .SUCCESS) return no("landlock_add_rule");
}

const Bpf = extern struct { code: u16, yes: u8 = 0, no: u8 = 0, k: u32 };

/// The calls of a program that computes and writes. It opens nothing, so there is no call for that, and starts nothing.
/// (`execve` begins it: Landlock says that it is the only one. The kernel needs `restart_syscall` for itself.)
const computes = [_][]const u8{
    "write",        "writev",          "mmap",            "munmap",      "mprotect", "mremap", "madvise",       "brk",          "futex",           "exit",      "exit_group",
    "rt_sigaction", "rt_sigprocmask",  "rt_sigreturn",    "sigaltstack", "gettid",   "getpid", "clock_gettime", "clock_getres", "clock_nanosleep", "nanosleep", "getrandom",
    "arch_prctl",   "set_tid_address", "restart_syscall", "execve",
};

/// What a compiler has no use for, and what leads out of here: connections (also those that `io_uring` makes), other
/// processes, and the kernel's settings.
const leads_out = [_][]const u8{
    "socket",        "socketpair",       "connect",           "bind",            "listen",        "accept",            "accept4",           "io_uring_setup", "io_uring_enter", "io_uring_register",
    "fork",          "vfork",            "execveat",          "kill",            "tkill",         "rt_sigqueueinfo",   "rt_tgsigqueueinfo", "pidfd_open",     "pidfd_getfd",    "pidfd_send_signal",
    "ptrace",        "process_vm_readv", "process_vm_writev", "process_madvise", "mount",         "umount2",           "pivot_root",        "chroot",         "setns",          "unshare",
    "fsopen",        "fsmount",          "move_mount",        "open_tree",       "mount_setattr", "open_by_handle_at", "name_to_handle_at", "fanotify_init",  "keyctl",         "add_key",
    "request_key",   "bpf",              "perf_event_open",   "userfaultfd",     "kexec_load",    "kexec_file_load",   "init_module",       "finit_module",   "delete_module",  "reboot",
    "swapon",        "swapoff",          "acct",              "quotactl",        "syslog",        "settimeofday",      "clock_settime",     "adjtimex",       "clock_adjtime",  "sethostname",
    "setdomainname", "shmget",           "shmat",             "msgget",          "semget",        "mq_open",
};

/// A program for the kernel, which runs it at each call.
const Filter = struct {
    rules: [256]Bpf = undefined,
    n: usize = 0,

    const allowed = 0x7fff_0000;
    const refused = 0x0005_0000 | 1; // EPERM
    const absent = 0x0005_0000 | 38; // ENOSYS
    const the_end = 0x8000_0000; // of the process
    // What the kernel gives it: the call, the machine, ..., the arguments. (Both machines have the low half first.)
    const at_call = 0;
    const at_machine = 4;

    fn add(self: *Filter, code: u16, k: u32, yes: u8, no_: u8) void {
        self.rules[self.n] = .{ .code = code, .yes = yes, .no = no_, .k = k };
        self.n += 1;
    }

    fn load(self: *Filter, at: u32) void {
        self.add(0x20, at, 0, 0); // BPF_LD | BPF_W | BPF_ABS
    }

    fn answer(self: *Filter, what: u32) void {
        self.add(0x06, what, 0, 0); // BPF_RET | BPF_K
    }

    /// Goes on `yes` rules later when what was loaded is `k`, or else `no_` later.
    fn equal(self: *Filter, k: u32, yes: u8, no_: u8) void {
        self.add(0x15, k, yes, no_); // BPF_JMP | BPF_JEQ | BPF_K
    }

    fn anyBit(self: *Filter, k: u32, yes: u8, no_: u8) void {
        self.add(0x45, k, yes, no_); // BPF_JMP | BPF_JSET | BPF_K
    }

    fn atLeast(self: *Filter, k: u32, yes: u8, no_: u8) void {
        self.add(0x35, k, yes, no_); // BPF_JMP | BPF_JGE | BPF_K
    }

    fn argument(i: u32) u32 {
        return 16 + 8 * i;
    }

    /// The answer to each of the calls that this machine has.
    fn each(self: *Filter, comptime names: []const []const u8, what: u32) void {
        inline for (names) |name| if (@hasField(linux.SYS, name)) {
            self.equal(@backingInt(@field(linux.SYS, name)), 0, 1);
            self.answer(what);
        };
    }
};

/// Null for a machine whose numbers aren't here.
fn filterOf(compiler: bool, pid: posix.pid_t) ?Filter {
    @setEvalBranchQuota(1_000_000);
    const machine: u32 = switch (builtin.cpu.arch) {
        .x86_64 => 0xc000_003e,
        .aarch64 => 0xc000_00b7,
        else => return null,
    };
    var f: Filter = .{};
    f.load(Filter.at_machine); // (a 32-bit program has other numbers)
    f.equal(machine, 1, 0);
    f.answer(Filter.the_end);
    f.load(Filter.at_call);
    if (compiler) {
        // (the same calls once more, for programs with short pointers)
        f.atLeast(0x4000_0000, 0, 1);
        f.answer(Filter.refused);
        f.each(&leads_out, Filter.refused);
        // clone makes a thread or a process, and only a thread is allowed. A C library takes it when there is no clone3,
        // whose flags can't be read here
        f.each(&.{"clone3"}, Filter.absent);
        f.equal(@backingInt(linux.SYS.clone), 0, 4);
        f.load(Filter.argument(0));
        f.anyBit(0x0001_0000, 0, 1); // CLONE_THREAD
        f.answer(Filter.allowed);
        f.answer(Filter.refused);
    } else f.each(&computes, Filter.allowed);
    // abort() signals itself
    f.equal(@backingInt(linux.SYS.tgkill), 0, 4);
    f.load(Filter.argument(0));
    f.equal(@intCast(pid), 0, 1);
    f.answer(Filter.allowed);
    f.answer(Filter.refused);
    // Its own limits may be read, and nobody's set
    f.equal(@backingInt(linux.SYS.prlimit64), 0, 6);
    f.load(Filter.argument(2));
    f.equal(0, 0, 3);
    f.load(Filter.argument(2) + 4);
    f.equal(0, 0, 1);
    f.answer(Filter.allowed);
    f.answer(Filter.refused);
    f.answer(if (compiler) Filter.allowed else Filter.refused);
    return f;
}

const T = std.testing;

test "a program with limits: its time, its output, its memory, and whatever it started" {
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
    try T.expect(both.end == .ok and std.mem.eql(u8, both.out, "out\n") and std.mem.eql(u8, both.err, "err\n") and both.signal == null);
    try T.expectEqual(.failed, (try sh(a, &env, "exit 2", 5000, true)).end);
    const crashed = try sh(a, &env, "kill -SEGV $$", 5000, true);
    try T.expect(crashed.end == .failed and crashed.signal.? == 11);
    try T.expectEqual(.time, (try sh(a, &env, "sleep 100", 200, true)).end);
    try T.expectEqual(.time, (try sh(a, &env, "exec sleep 100", 200, false)).end);
    try T.expectEqual(.bytes, (try sh(a, &env, "exec yes", 5000, false)).end);
    // It closes its output and goes on: it has nothing more to say
    try T.expectEqual(.failed, (try sh(a, &env, "exec >&- 2>&-; exec sleep 100", 5000, true)).end);
    // What it leaves behind ends too
    const left = try sh(a, &env, "sleep 100 >/dev/null 2>&1 & echo $!", 5000, true);
    try T.expectEqual(.ok, left.end);
    const pid = try std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, left.out, "\n"), 10);
    for (0..200) |_| {
        if (posix.system.kill(pid, @fromBackingInt(0)) != 0) break;
        sync.sleepMs(10);
    } else return error.StillThere;
    // A child in a session of its own, with the output still open: nobody waits for it
    const away = try sh(a, &env, "perl -e 'use POSIX; exit if fork; setsid(); print \"$$\\n\"; $|=1; print \"\"; sleep 30' ", 500, true);
    if (std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, away.out, "\n"), 10)) |p| posix.kill(p, .KILL) catch {} else |_| {}
    try T.expect((trace.microseconds() - began) / 1000 < 15_000);

    // Memory: what it uses counts, and it ends when that is too much
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return;
    try T.expect(memoryOf(@intCast(posix.system.getpid())).? > 1024 * 1024);
    try T.expectEqual(null, memoryOf(std.math.maxInt(i32) - 1));
    const hungry: Limited = .{ .argv = &.{ "/usr/bin/perl", "-e", "my $x = 'x' x (200 << 20); print length($x); $| = 1; print ''; sleep 30;" }, .cwd = "/", .env = &env, .ms = 20_000, .bytes = 1000, .memory = 100 << 20, .group = false };
    try T.expectEqual(.memory, (try limited(a, T.io, hungry)).end);
}

test "what the sandbox says on macOS: a list, and nothing by default" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const has = struct {
        fn f(text: []const u8, want: []const u8) !void {
            if (std.mem.indexOf(u8, text, want) == null) {
                std.debug.print("no {s} in:\n{s}\n", .{ want, text });
                return error.Missing;
            }
        }
    }.f;
    const draws = try profile(a, .{ .run = "/tmp/a \"b\"\\c", .seconds = 1 });
    try has(draws, "(deny default)");
    try has(draws, "(allow process-exec (literal \"/tmp/a \\\"b\\\"\\\\c\"))");
    for ([_][]const u8{ "file-write", "network", "allow default", "/Users" }) |x| try T.expect(std.mem.indexOf(u8, draws, x) == null);
    const compiles = try profile(a, .{ .run = "/opt/zig/zig", .read = &.{ "/opt/zig/lib", "/Users/x/lyn/src" }, .write = &.{"/private/tmp/d"}, .seconds = 1, .compiler = true });
    try has(compiles, "(literal \"/dev/urandom\") (subpath \"/opt/zig/lib\") (subpath \"/Users/x/lyn/src\") (subpath \"/private/tmp/d\"))");
    try has(compiles, "(allow file-write* (literal \"/dev/null\") (subpath \"/private/tmp/d\"))");
    try T.expect(std.mem.indexOf(u8, compiles, "network") == null and std.mem.indexOf(u8, compiles, "allow default") == null);
}

test "what the kernel's filter answers on Linux" {
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    // The kernel's own reading of such a program, for the few instructions that are used here
    const run = struct {
        fn f(filter: *const Filter, call: usize, machine: u32, args: [6]u64) !u32 {
            var data: [16]u32 = @splat(0);
            data[0] = @intCast(call);
            data[1] = machine;
            for (args, 0..) |arg, i| {
                data[4 + 2 * i] = @truncate(arg);
                data[5 + 2 * i] = @truncate(arg >> 32);
            }
            var at: usize = 0;
            var x: u32 = 0;
            while (at < filter.n) {
                const r = filter.rules[at];
                at += 1;
                switch (r.code) {
                    0x20 => x = data[r.k / 4],
                    0x06 => return r.k,
                    0x15 => at += if (x == r.k) r.yes else r.no,
                    0x35 => at += if (x >= r.k) r.yes else r.no,
                    0x45 => at += if (x & r.k != 0) r.yes else r.no,
                    else => return error.Unknown,
                }
            }
            return error.NoAnswer;
        }
    }.f;
    const here: u32 = if (builtin.cpu.arch == .x86_64) 0xc000_003e else 0xc000_00b7;
    const none: [6]u64 = @splat(0);
    const S = linux.SYS;
    const draws = filterOf(false, 4711).?;
    const compiles = filterOf(true, 4711).?;
    for ([_]*const Filter{ &draws, &compiles }) |f| {
        // Another machine's numbers, a connection, another process
        try T.expectEqual(Filter.the_end, try run(f, @backingInt(S.write), 0x4000_0003, none));
        for ([_]S{ .socket, .connect, .bind, .socketpair, .io_uring_setup, .kill, .tkill, .ptrace, .process_vm_readv, .pidfd_open, .unshare, .mount, .bpf, .execveat }) |c| try T.expectEqual(Filter.refused, try run(f, @backingInt(c), here, none));
        try T.expectEqual(Filter.allowed, try run(f, @backingInt(S.write), here, none));
        try T.expectEqual(Filter.allowed, try run(f, @backingInt(S.tgkill), here, .{ 4711, 1, 6, 0, 0, 0 }));
        try T.expectEqual(Filter.refused, try run(f, @backingInt(S.tgkill), here, .{ 1, 1, 9, 0, 0, 0 }));
        try T.expectEqual(Filter.allowed, try run(f, @backingInt(S.prlimit64), here, .{ 0, 3, 0, 0x7fff_0000_1000, 0, 0 }));
        for ([_]u64{ 0x7fff_0000_1000, 0x7fff_0000_0000 }) |new| try T.expectEqual(Filter.refused, try run(f, @backingInt(S.prlimit64), here, .{ 0, 3, new, 0, 0, 0 }));
        if (builtin.cpu.arch == .x86_64) try T.expectEqual(Filter.refused, try run(f, 0x4000_0000 + 41, here, none));
    }
    // The program that draws opens nothing and has one thread
    for ([_]S{ .openat, .openat2, .clone, .clone3, .unlinkat, .renameat2, .fcntl, .memfd_create, .seccomp, .prctl }) |c| try T.expectEqual(Filter.refused, try run(&draws, @backingInt(c), here, none));
    // The compiler has threads and files, and starts nothing
    try T.expectEqual(Filter.allowed, try run(&compiles, @backingInt(S.openat), here, none));
    try T.expectEqual(Filter.absent, try run(&compiles, @backingInt(S.clone3), here, none));
    try T.expectEqual(Filter.allowed, try run(&compiles, @backingInt(S.clone), here, .{ 0x0001_0f00, 0, 0, 0, 0, 0 }));
    try T.expectEqual(Filter.refused, try run(&compiles, @backingInt(S.clone), here, .{ 17, 0, 0, 0, 0, 0 }));
}
