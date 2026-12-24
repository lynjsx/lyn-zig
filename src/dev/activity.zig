//! What Lyn Studio keeps itself so that its Activity pages have something to show: the last mails, and the last run of
//! each scheduled task. In files in the cache folder (`.lyn-cache/studio`), because mail is mostly sent by
//! `lynz queue:work` and tasks run in `lynz schedule:work`, which are other processes than the server.
//!
//! Mails hold sign-in links and people's addresses, so nothing is kept unless all of this is so:
//!
//!  - it isn't production;
//!  - `on.json` says so, for this machine and a time that isn't over. The server writes it when it starts, and each request
//!    that Studio answers makes it last 24 hours from then. A process without `APP_ENV` can't tell where it is, and a
//!    folder copied to a server would go on collecting mail there;
//!  - the process is the app's server or one of its commands (`lynz/serve.zig` sets `running.setActivity`), not a test.
//!
//! Keeping never changes what the app does: every failure here is silent, and no lock is waited for longer than half a second.
//! A store has no state besides its files, so any number of threads and processes may use one folder.
const std = @import("std");
const files_mod = @import("../core/files.zig");
const builtin = @import("builtin");
const mail_mod = @import("../mail/mail.zig");
const rpc = @import("../http/rpc.zig");
const mask = @import("../core/mask.zig");
const texts = @import("../core/texts.zig");
const sync = @import("../core/sync.zig");
const running = @import("../core/running.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const File = std.Io.File;

const seconds = 86_400;
const most_mails = 50;
const most_mail_bytes = 8 * 1024 * 1024;
const most_body_bytes = 256 * 1024;
const most_characters = 1000;
const most_items = 100;
const most_run_bytes = 4 * 1024 * 1024;

/// What Studio says of a run whose process is gone.
pub const died = "The task's process ended before it finished";

/// The name of a task's runs: SHA-1 of its name and which one of that name it is.
pub const Key = [40]u8;

pub const Header = struct { name: []const u8, value: []const u8 };
pub const Attachment = struct { name: []const u8, type: ?[]const u8, bytes: ?u64 };
pub const Status = enum { sent, logged, failed };

/// A kept mail, as its file and `mail/message` have it.
pub const Mail = struct {
    sentAt: i64,
    from: ?[]const u8,
    replyTo: ?[]const u8,
    to: []const []const u8,
    cc: []const []const u8,
    bcc: []const []const u8,
    recipients: u64,
    subject: []const u8,
    transport: []const u8,
    status: Status,
    @"error": ?[]const u8,
    text: ?[]const u8,
    html: ?[]const u8,
    cut: bool,
    headers: []const Header,
    attachments: []const Attachment,
};

/// What the list of mails shows of one.
pub const Summary = struct {
    id: []const u8,
    sentAt: i64,
    to: []const []const u8,
    recipients: u64,
    subject: []const u8,
    transport: []const u8,
    status: Status,
    @"error": ?[]const u8,
};

/// How a message was handed over.
pub const Sending = struct {
    transport: []const u8,
    status: Status,
    /// Microseconds since 1970
    at_us: i64,
    failed: ?[]const u8 = null,
    /// Those of the message that went out besides From, To, Reply-To and Subject
    headers: []const Header = &.{},
};

pub const Outcome = enum { ran, failed };

pub const Last = struct { startedAt: i64, status: Outcome, durationMs: ?f64, @"error": ?[]const u8 };

pub const Known = struct { running: bool = false, last: ?Last = null };

/// A run that goes on: its file, which this process holds locked until it ends. The system gives the lock back when the
/// process dies, so nobody has to guess from a process id.
pub const Mark = struct { file: File, dir: Dir, stamp: Stamp, key: Key };

const Stamp = [25]u8; // <16 digits of microseconds>-<8 random hex digits>

const On = struct { machine: []const u8, until: i64 };

const Kept = struct { at: []const u8, status: Outcome, durationMs: ?f64, @"error": ?[]const u8 };
const KeptRuns = std.StringArrayHashMapUnmanaged(Kept);

pub const Store = struct {
    allocator: Allocator,
    io: std.Io,
    /// `.lyn-cache/studio` of the project
    dir: []const u8,
    production: bool = false,
    /// Whose secrets are taken out of the errors that are kept
    settings: mask.Settings = .{},

    /// Says that Studio is in use here, for the next 24 hours.
    pub fn renew(self: *const Store) void {
        if (self.production) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var name: HostName = undefined;
        const machine = machineName(&name);
        if (machine.len == 0) return;
        const dir = self.folder("", .make) orelse return;
        defer dir.close(self.io);
        const until = self.nowSec() + seconds;
        if (self.readAs(On, a, dir, "on.json", 4096)) |on| {
            // (a page of Studio makes several requests)
            if (std.mem.eql(u8, on.machine, machine) and @abs(on.until -| until) < 60) return;
        }
        self.write(a, dir, "on.json", On{ .machine = machine, .until = until }) catch {};
    }

    /// The store's folder, when this process may keep something now.
    fn keeping(self: *const Store, a: Allocator) ?Dir {
        if (self.production) return null;
        const dir = self.folder("", .trust) orelse return null;
        const on = self.readAs(On, a, dir, "on.json", 4096) orelse {
            dir.close(self.io);
            return null;
        };
        if (on.until <= self.nowSec()) {
            dir.close(self.io);
            self.clearMails(); // nobody looks at them any more
            return null;
        }
        var name: HostName = undefined;
        const machine = machineName(&name);
        if (machine.len > 0 and std.mem.eql(u8, on.machine, machine)) return dir;
        dir.close(self.io);
        return null;
    }

    // Mails ------------------------------------------------------------------------------------------------------------

    /// Keeps a message that the mailer handed to its transport. What is kept of it is cut before anything else is done with
    /// it: were memory to run out here, after the mail went out, its job would send it again.
    pub fn addMail(self: *const Store, m: *const mail_mod.Message, how: Sending) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        self.tryAddMail(arena.allocator(), m, how) catch {};
    }

    fn tryAddMail(self: *const Store, a: Allocator, m: *const mail_mod.Message, how: Sending) !void {
        const above = self.keeping(a) orelse return;
        above.close(self.io);
        const dir = self.folder("mail", .make) orelse return;
        defer dir.close(self.io);
        const text = try texts.start(a, m.text_body, most_body_bytes);
        const html = try texts.start(a, m.html_body, most_body_bytes);
        const headers = try a.alloc(Header, @min(how.headers.len, most_items));
        for (headers, how.headers[0..headers.len]) |*h, given| h.* = .{ .name = try short(a, given.name), .value = try short(a, given.value) };
        const attachments = try a.alloc(Attachment, @min(m.attachments.len, most_items));
        for (attachments, m.attachments[0..attachments.len]) |*o, given| o.* = .{ .name = try short(a, given.filename), .type = try short(a, given.content_type), .bytes = given.data.len };
        const to = [1][]const u8{try short(a, m.to)};
        const name = try std.fmt.allocPrint(a, "{s}.json", .{&self.stampOf(how.at_us)});
        try self.write(a, dir, name, Mail{
            .sentAt = @divFloor(how.at_us, std.time.us_per_s),
            .from = if (m.from.len == 0) null else try short(a, m.from),
            .replyTo = if (m.reply_to) |r| try short(a, r) else null,
            .to = &to,
            .cc = &.{},
            .bcc = &.{},
            .recipients = 1,
            .subject = try short(a, m.subject),
            .transport = how.transport,
            .status = how.status,
            .@"error" = if (how.failed) |why| try self.reason(a, why, "The mail wasn't sent") else null,
            .text = if (text.text.len == 0) null else text.text,
            .html = if (html.text.len == 0) null else html.text,
            .cut = text.cut or html.cut,
            .headers = headers,
            .attachments = attachments,
        });
        _ = try self.prune(a, dir);
    }

    /// The kept mails, newest first, after those that are too old are gone.
    pub fn mails(self: *const Store, a: Allocator) Allocator.Error![]const Summary {
        var out: std.ArrayList(Summary) = .empty;
        const dir = self.folder("mail", .mend) orelse return &.{};
        defer dir.close(self.io);
        for (try self.prune(a, dir)) |name| {
            // (one after the other: together they may have 8 MiB)
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const m = self.readAs(Mail, arena.allocator(), dir, name, most_mail_bytes) orelse continue;
            const to = try a.alloc([]const u8, m.to.len);
            for (to, m.to) |*o, given| o.* = try a.dupe(u8, given);
            try out.append(a, .{
                .id = name[0 .. name.len - ".json".len],
                .sentAt = m.sentAt,
                .to = to,
                .recipients = m.recipients,
                .subject = try a.dupe(u8, m.subject),
                .transport = try a.dupe(u8, m.transport),
                .status = m.status,
                .@"error" = if (m.@"error") |e| try a.dupe(u8, e) else null,
            });
        }
        return out.items;
    }

    /// The mail with this id, compared with those of the list and never made into a file's name.
    pub fn mail(self: *const Store, a: Allocator, id: []const u8) Allocator.Error!?Mail {
        const dir = self.folder("mail", .mend) orelse return null;
        defer dir.close(self.io);
        for (try self.prune(a, dir)) |name| {
            if (std.mem.eql(u8, name[0 .. name.len - ".json".len], id)) return self.readAs(Mail, a, dir, name, most_mail_bytes);
        }
        return null;
    }

    pub fn clearMails(self: *const Store) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const dir = self.folder("mail", .mend) orelse return;
        defer dir.close(self.io);
        for ([_][]const u8{ ".json", ".tmp" }) |end| {
            for (self.names(arena.allocator(), dir, end) catch return) |name| if (isOurs(name)) dir.deleteFile(self.io, name) catch {};
        }
    }

    /// Deletes the mails that are too old, or too many. The server does it when it starts.
    pub fn tidy(self: *const Store) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const dir = self.folder("mail", .mend) orelse return;
        defer dir.close(self.io);
        _ = self.prune(arena.allocator(), dir) catch {};
    }

    /// The names of the mails that stay, newest first.
    fn prune(self: *const Store, a: Allocator, dir: Dir) Allocator.Error![]const []const u8 {
        for (try self.names(a, dir, ".tmp")) |name| {
            if (!isOurs(name)) continue;
            const s = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch continue;
            // Of a process that died while it wrote
            if (@divFloor(s.mtime.nanoseconds, std.time.ns_per_s) < self.nowSec() - 60) dir.deleteFile(self.io, name) catch {};
        }
        var keep: std.ArrayList([]const u8) = .empty;
        var bytes: u64 = 0;
        const oldest = timeOf(self.nowUs() - seconds * std.time.us_per_s);
        const all = try self.names(a, dir, ".json");
        var i = all.len;
        while (i > 0) {
            i -= 1;
            const name = all[i];
            if (!isOurs(name)) continue; // somebody else's, in a cache folder that others use too
            const s = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch continue;
            if (s.kind != .file) continue;
            const wrong = !self.isPossible(name);
            if (!wrong) bytes +|= s.size;
            if (wrong or keep.items.len >= most_mails or bytes > most_mail_bytes or std.mem.order(u8, name, &oldest) == .lt) {
                dir.deleteFile(self.io, name) catch {};
            } else try keep.append(a, name);
        }
        return keep.items;
    }

    // Runs -------------------------------------------------------------------------------------------------------------

    /// Notes that a task starts. `runEnded` takes the answer. Null when nothing is kept.
    pub fn runStarted(self: *const Store, key: *const Key) ?Mark {
        var buf: [16 * 1024]u8 = undefined;
        var small = std.heap.FixedBufferAllocator.init(&buf);
        const above = self.keeping(small.allocator()) orelse return null;
        above.close(self.io);
        const dir = self.folder("runs", .make) orelse return null;
        var m: Mark = .{ .file = undefined, .dir = dir, .stamp = self.stampOf(self.nowUs()), .key = key.* };
        const name = runName(&m.stamp, &m.key);
        m.file = dir.createFile(self.io, &name, .{ .exclusive = true, .read = true, .permissions = only_me }) catch {
            dir.close(self.io);
            return null;
        };
        // Empty: not locked yet. (Studio, which reads the list, may have it for a moment.)
        if (self.takeLock(m.file)) if (m.file.writeStreamingAll(self.io, "1")) |_| return m else |_| {};
        m.file.close(self.io);
        dir.deleteFile(self.io, &name) catch {};
        dir.close(self.io);
        return null;
    }

    /// Notes how a run ended. `tasks` are the keys of all tasks there are: others are forgotten.
    pub fn runEnded(self: *const Store, mark: ?Mark, status: Outcome, duration_ms: f64, failed: ?[]const u8, tasks: []const Key) void {
        const m = mark orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        self.remember(arena.allocator(), m, status, duration_ms, failed, tasks) catch {};
        const name = runName(&m.stamp, &m.key);
        m.file.close(self.io);
        m.dir.deleteFile(self.io, &name) catch {};
        m.dir.close(self.io);
    }

    /// Why something failed, for Studio: the message without secrets, or `none` where it has none.
    pub fn reason(self: *const Store, a: Allocator, said: []const u8, none: []const u8) Allocator.Error![]const u8 {
        const text = try mask.message(a, self.settings, said);
        return if (text.len == 0) none else text;
    }

    /// What is known of each task's runs.
    pub fn runs(self: *const Store, a: Allocator) Allocator.Error!std.StringArrayHashMapUnmanaged(Known) {
        var out: std.StringArrayHashMapUnmanaged(Known) = .empty;
        const dir = self.folder("", .mend) orelse return out;
        defer dir.close(self.io);
        const now = try self.marks(a);
        var kept = try self.lastRuns(a, dir);
        try newest(a, &kept, now.dead);
        for (kept.keys(), kept.values()) |key, r| {
            try out.put(a, key, .{ .last = .{ .startedAt = @divFloor(std.fmt.parseInt(i64, r.at[0..16], 10) catch 0, std.time.us_per_s), .status = r.status, .durationMs = r.durationMs, .@"error" = r.@"error" } });
        }
        for (now.going) |key| {
            const slot = try out.getOrPutValue(a, key, .{});
            slot.value_ptr.running = true;
        }
        return out;
    }

    fn remember(self: *const Store, a: Allocator, m: Mark, status: Outcome, duration_ms: f64, failed: ?[]const u8, tasks: []const Key) !void {
        const dir = self.folder("", .make) orelse return;
        defer dir.close(self.io);
        const lock = try dir.createFile(self.io, "schedule.lock", .{ .truncate = false, .read = true, .permissions = only_me });
        defer lock.close(self.io);
        if (!self.takeLock(lock)) return; // the task isn't held up for longer
        const now = try self.marks(a);
        var kept = try self.lastRuns(a, dir);
        try newest(a, &kept, now.dead);
        var this: KeptRuns = .empty;
        try this.put(a, &m.key, .{ .at = &m.stamp, .status = status, .durationMs = @round(duration_ms * 100) / 100, .@"error" = if (status == .ran) null else try self.reason(a, failed orelse "", "The task failed") });
        try newest(a, &kept, this);
        var there: std.json.ObjectMap = .empty;
        for (tasks) |*key| if (kept.get(key)) |r| {
            var o: std.json.ObjectMap = .empty;
            try o.put(a, "at", .{ .string = r.at });
            try o.put(a, "status", .{ .string = @tagName(r.status) });
            try o.put(a, "durationMs", if (r.durationMs) |ms| .{ .float = ms } else .null);
            try o.put(a, "error", if (r.@"error") |e| .{ .string = e } else .null);
            try there.put(a, key, .{ .object = o });
        };
        try self.write(a, dir, "schedule.json", std.json.Value{ .object = there });
        if (self.folder("runs", .mend)) |in| {
            defer in.close(self.io);
            for (now.files) |name| in.deleteFile(self.io, name) catch {};
        }
        // The locks of tasks that are gone
        for (try self.names(a, dir, turn_end)) |name| {
            const known = for (tasks) |*key| {
                if (std.mem.startsWith(u8, name, key)) break true;
            } else false;
            if (!known) dir.deleteFile(self.io, name) catch {};
        }
    }

    /// The last runs that `schedule.json` has, each looked at by itself: what can't be read isn't there.
    fn lastRuns(self: *const Store, a: Allocator, dir: Dir) Allocator.Error!KeptRuns {
        var out: KeptRuns = .empty;
        const all = self.readAs(std.json.Value, a, dir, "schedule.json", most_run_bytes) orelse return out;
        if (all != .object) return out;
        for (all.object.keys(), all.object.values()) |key, v| {
            const r = typed(Kept, a, v) catch continue;
            if (isStamp(r.at) and self.isPossible(r.at)) try out.put(a, key, r);
        }
        return out;
    }

    const Marks = struct { going: []const []const u8, dead: KeptRuns, files: []const []const u8 };

    /// The runs that have a file: those whose process still holds it, and those whose process is gone.
    fn marks(self: *const Store, a: Allocator) Allocator.Error!Marks {
        var going: std.ArrayList([]const u8) = .empty;
        var gone: std.ArrayList([]const u8) = .empty;
        var dead: KeptRuns = .empty;
        const dir = self.folder("runs", .mend) orelse return .{ .going = &.{}, .dead = dead, .files = &.{} };
        defer dir.close(self.io);
        for (try self.names(a, dir, ".run")) |name| {
            if (name.len != run_name_len or !isStamp(name[0..25]) or name[25] != '-') continue;
            const key = name[26..66];
            // (never one that opening would wait for)
            const kind = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch continue;
            if (kind.kind != .file) continue;
            const f = dir.openFile(self.io, name, .{ .mode = .read_only }) catch continue; // it ended just now
            defer f.close(self.io);
            if (!(f.tryLock(self.io, .shared) catch false)) {
                try going.append(a, key);
                continue;
            }
            // Not one that is about to be locked, nor one that ended just now
            if ((f.length(self.io) catch 0) == 0) continue;
            _ = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch continue;
            try gone.append(a, name);
            if (!self.isPossible(name)) continue;
            var one: KeptRuns = .empty;
            try one.put(a, key, .{ .at = name[0..25], .status = .failed, .durationMs = null, .@"error" = died });
            try newest(a, &dead, one);
        }
        return .{ .going = going.items, .dead = dead, .files = gone.items };
    }

    /// Of each task the run that started last.
    fn newest(a: Allocator, all: *KeptRuns, others: KeptRuns) Allocator.Error!void {
        for (others.keys(), others.values()) |key, r| {
            const slot = try all.getOrPut(a, key);
            if (!slot.found_existing or std.mem.order(u8, r.at, slot.value_ptr.at) == .gt) slot.value_ptr.* = r;
        }
    }

    pub const Turn = union(enum) {
        /// This process has it, until the file is closed or the process ends. (Null: there can't be a file.)
        mine: ?File,
        taken,
    };

    /// One Run now of a task at a time, whichever process it is in.
    pub fn takeTurn(self: *const Store, key: *const Key) Turn {
        const dir = self.folder("", .mend) orelse return .{ .mine = null };
        defer dir.close(self.io);
        // (kept: were it deleted, two processes could lock two files of one name)
        const f = dir.createFile(self.io, key ++ turn_end, .{ .truncate = false, .read = true, .permissions = only_me }) catch return .{ .mine = null };
        if (f.tryLock(self.io, .exclusive) catch {
            f.close(self.io);
            return .{ .mine = null }; // a disk that knows no locks
        }) return .{ .mine = f };
        f.close(self.io);
        return .taken;
    }

    // Files ------------------------------------------------------------------------------------------------------------

    /// What to do with a folder that isn't there, or that others can open.
    const How = enum { trust, mend, make };

    /// A folder of the store: `studio` itself for "", or one in it. Null when it isn't there (`make` makes it), isn't this
    /// user's own (a link leads who knows where), or is open to others (`mend` and `make` close it to them).
    fn folder(self: *const Store, name: []const u8, how: How) ?Dir {
        const io = self.io;
        if (how == .make) {
            if (std.fs.path.dirname(self.dir)) |above| files_mod.makeFolder(io, above, .default_dir) catch return null;
            Dir.cwd().createDir(io, self.dir, only_me_dir) catch {};
        }
        const at = openOwn(io, Dir.cwd(), self.dir, how) orelse return null;
        if (name.len == 0) return at;
        defer at.close(io);
        if (how == .make) at.createDir(io, name, only_me_dir) catch {};
        return openOwn(io, at, name, how);
    }

    /// The names of the folder's files that end like this, in order.
    fn names(self: *const Store, a: Allocator, dir: Dir, end: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| if (std.mem.endsWith(u8, e.name, end)) try out.append(a, try a.dupe(u8, e.name));
        std.mem.sort([]const u8, out.items, {}, struct {
            fn before(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.before);
        return out.items;
    }

    /// The file's JSON when it has this form, else null: another version may have written it, or only half of it.
    fn readAs(self: *const Store, comptime As: type, a: Allocator, dir: Dir, name: []const u8, most: usize) ?As {
        const s = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch return null;
        if (s.kind != .file) return null;
        const text = dir.readFileAlloc(self.io, name, a, .limited(most)) catch return null;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return null;
        return typed(As, a, v) catch null;
    }

    /// Under another name first, so that nobody reads half of it; only this user can read it from its first byte.
    fn write(self: *const Store, a: Allocator, dir: Dir, name: []const u8, value: anytype) !void {
        const json = try rpc.encodeValue(a, value);
        var random: [6]u8 = undefined;
        try self.io.randomSecure(&random);
        const new = std.fmt.bytesToHex(random, .lower) ++ ".tmp";
        const f = try dir.createFile(self.io, new, .{ .exclusive = true, .permissions = only_me });
        errdefer dir.deleteFile(self.io, new) catch {};
        f.writeStreamingAll(self.io, json) catch |err| {
            f.close(self.io);
            return err;
        };
        f.close(self.io);
        try dir.rename(new, dir, name, self.io);
    }

    /// Waits half a second at most, which is enough on a busy computer.
    fn takeLock(self: *const Store, f: File) bool {
        const begun = std.Io.Clock.awake.now(self.io).nanoseconds;
        while (true) {
            if (f.tryLock(self.io, .exclusive) catch return false) return true;
            if (std.Io.Clock.awake.now(self.io).nanoseconds - begun >= 500 * std.time.ns_per_ms) return false;
            sync.sleepMs(5);
        }
    }

    /// A name that sorts by time, and that no other has.
    fn stampOf(self: *const Store, us: i64) Stamp {
        var random: [4]u8 = @splat(0);
        self.io.randomSecure(&random) catch {};
        return timeOf(us) ++ std.fmt.bytesToHex(random, .lower);
    }

    /// False for what was named while the clock was days ahead. It would be the newest until then, and hide what came since.
    fn isPossible(self: *const Store, name: []const u8) bool {
        return std.mem.order(u8, name, &timeOf(self.nowUs() + seconds * std.time.us_per_s)) == .lt;
    }

    pub fn nowUs(self: *const Store) i64 {
        return @intCast(@divFloor(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_us));
    }

    fn nowSec(self: *const Store) i64 {
        return @divFloor(self.nowUs(), std.time.us_per_s);
    }
};

/// What the names of this time (in microseconds) start with.
fn timeOf(us: i64) [17]u8 {
    var out: [17]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{d:0>16}-", .{@as(u64, @intCast(std.math.clamp(us, 0, 9_999_999_999_999_999)))}) catch unreachable;
    return out;
}

/// `v` as this type, and nothing else than it: std.json also takes "5" for a number and [] for a text.
fn typed(comptime As: type, a: Allocator, v: std.json.Value) error{ OutOfMemory, WrongType }!As {
    if (As == std.json.Value) return v;
    if (As == []const u8) return if (v == .string) v.string else error.WrongType;
    switch (@typeInfo(As)) {
        .optional => |o| return if (v == .null) null else try typed(o.child, a, v),
        .bool => return if (v == .bool) v.bool else error.WrongType,
        .int => return if (v == .integer) std.math.cast(As, v.integer) orelse error.WrongType else error.WrongType,
        .float => return switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => error.WrongType,
        },
        .@"enum" => return if (v == .string) std.meta.stringToEnum(As, v.string) orelse error.WrongType else error.WrongType,
        .pointer => |p| {
            if (v != .array) return error.WrongType;
            const out = try a.alloc(p.child, v.array.items.len);
            for (out, v.array.items) |*o, item| o.* = try typed(p.child, a, item);
            return out;
        },
        .@"struct" => |info| {
            if (v != .object) return error.WrongType;
            var out: As = undefined;
            inline for (info.field_names, info.field_types) |name, F| @field(out, name) = try typed(F, a, v.object.get(name) orelse return error.WrongType);
            return out;
        },
        else => comptime unreachable,
    }
}

/// The key of each task: it stays the same when another one is added or moved.
pub fn taskKeys(a: Allocator, task_names: []const []const u8) Allocator.Error![]const Key {
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    const out = try a.alloc(Key, task_names.len);
    for (task_names, out) |name, *key| {
        const slot = try seen.getOrPutValue(a, name, 0);
        slot.value_ptr.* += 1;
        var number: [24]u8 = undefined;
        var h = std.crypto.hash.Sha1.init(.{});
        h.update(name);
        h.update(std.fmt.bufPrint(&number, "\n{d}", .{slot.value_ptr.*}) catch unreachable);
        var sum: [20]u8 = undefined;
        h.final(&sum);
        key.* = std.fmt.bytesToHex(sum, .lower);
    }
    return out;
}

const turn_end = ".now";
const run_name_len = 25 + 1 + 40 + ".run".len;

fn runName(stamp: *const Stamp, key: *const Key) [run_name_len]u8 {
    return stamp.* ++ "-".* ++ key.* ++ ".run".*;
}

/// The name of a kept mail, or of one that is being written.
fn isOurs(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, ".json")) return isStamp(name[0 .. name.len - ".json".len]);
    if (!std.mem.endsWith(u8, name, ".tmp") or name.len != 12 + ".tmp".len) return false;
    for (name[0..12]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isStamp(s: []const u8) bool {
    if (s.len != 25 or s[16] != '-') return false;
    for (s[0..16]) |c| if (!std.ascii.isDigit(c)) return false;
    for (s[17..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn short(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return texts.short(a, text, most_characters);
}

const windows = builtin.os.tag == .windows;
const only_me: File.Permissions = if (windows) .default_file else .fromMode(0o600);
const only_me_dir: File.Permissions = if (windows) .default_dir else .fromMode(0o700);

fn openOwn(io: std.Io, in: Dir, name: []const u8, how: Store.How) ?Dir {
    const dir = in.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return null;
    if (isOwn(io, dir, how)) return dir;
    dir.close(io);
    return null;
}

fn isOwn(io: std.Io, dir: Dir, how: Store.How) bool {
    if (windows) return true; // (its folders are the user's by where they are)
    if (ownerOf(dir) != myself()) return false;
    const s = dir.stat(io) catch return false;
    if (s.permissions.toMode() & 0o077 == 0) return true;
    if (how == .trust) return false;
    dir.setPermissions(io, only_me_dir) catch return false;
    return true;
}

const uid_c = struct {
    extern "c" fn geteuid() std.posix.uid_t;
};

fn myself() ?std.posix.uid_t {
    return if (builtin.os.tag == .linux) std.os.linux.geteuid() else uid_c.geteuid();
}

fn ownerOf(dir: Dir) ?std.posix.uid_t {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var s: linux.Statx = undefined;
        return if (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &s)) == .SUCCESS) s.uid else null;
    }
    var s: std.c.Stat = undefined;
    return if (std.c.fstat(dir.handle, &s) == 0) s.uid else null;
}

const HostName = if (windows) [256]u8 else [std.posix.HOST_NAME_MAX]u8;

/// The computer's own name, or "" when it has none.
fn machineName(buf: *HostName) []const u8 {
    if (comptime !windows) return std.posix.gethostname(buf) catch "";
    const name = (running.environ orelse return "").get("COMPUTERNAME") orelse return "";
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

const T = std.testing;

/// A project's cache folder of its own, and a store in it.
const Fixture = struct {
    tmp: T.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    store: Store,

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = T.tmpDir(.{ .iterate = true }), .arena = .init(T.allocator), .path = undefined, .store = undefined };
        const top = try f.tmp.dir.realPathFileAlloc(T.io, ".", f.arena.allocator());
        f.path = try std.fs.path.join(f.arena.allocator(), &.{ top, "the cache's", "studio" });
        f.store = .{ .allocator = T.allocator, .io = T.io, .dir = f.path };
        return f;
    }

    fn deinit(f: *Fixture) void {
        // (a test may have closed them)
        for ([_][]const u8{ "", "/mail", "/runs" }) |sub| {
            var d = Dir.cwd().openDir(T.io, f.at(sub), .{ .iterate = true }) catch continue;
            defer d.close(T.io);
            if (!windows) d.setPermissions(T.io, only_me_dir) catch {};
        }
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn at(f: *Fixture, sub: []const u8) []const u8 {
        return std.mem.concat(f.arena.allocator(), u8, &.{ f.path, sub }) catch unreachable;
    }

    fn add(f: *Fixture, subject: []const u8, seconds_ago: i64) void {
        f.store.addMail(&.{ .from = "shop@x.example", .to = "ann@x.example", .subject = subject, .text_body = "Hi" }, .{ .transport = "log", .status = .logged, .at_us = f.store.nowUs() - seconds_ago * std.time.us_per_s });
    }

    /// The subjects of the kept mails, with commas between them
    fn subjects(f: *Fixture) ![]const u8 {
        const a = f.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (try f.store.mails(a), 0..) |m, i| try out.print(a, "{s}{s}", .{ if (i > 0) "," else "", m.subject });
        return out.items;
    }

    fn put(f: *Fixture, sub: []const u8, text: []const u8) !void {
        try Dir.cwd().writeFile(T.io, .{ .sub_path = f.at(sub), .data = text });
    }

    fn on(f: *Fixture, name: []const u8, until: i64) !void {
        try f.put("/on.json", try rpc.encodeValue(f.arena.allocator(), On{ .machine = name, .until = until }));
    }

    fn untilNow(f: *Fixture) i64 {
        const d = f.store.folder("", .mend).?;
        defer d.close(T.io);
        return f.store.readAs(On, f.arena.allocator(), d, "on.json", 4096).?.until;
    }

    fn keeps(f: *Fixture) bool {
        const d = f.store.keeping(f.arena.allocator()) orelse return false;
        d.close(T.io);
        return true;
    }

    fn mode(f: *Fixture, sub: []const u8) !u32 {
        return (try Dir.cwd().statFile(T.io, f.at(sub), .{ .follow_symlinks = false })).permissions.toMode() & 0o777;
    }

    /// The names in a folder of the store, in order
    fn files(f: *Fixture, sub: []const u8) ![]const []const u8 {
        var d = Dir.cwd().openDir(T.io, f.at(sub), .{ .iterate = true }) catch return &.{};
        defer d.close(T.io);
        return f.store.names(f.arena.allocator(), d, "");
    }

    fn known(f: *Fixture, key: *const Key) !?Known {
        return (try f.store.runs(f.arena.allocator())).get(key);
    }

    fn machine(f: *Fixture) []const u8 {
        const buf = f.arena.allocator().create(HostName) catch unreachable;
        return machineName(buf);
    }
};

const key_a: Key = @splat('a');

test "nothing is kept until somebody looks at Studio, and never in production" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try T.expect(!f.keeps());
    f.add("early", 0);
    f.store.clearMails();
    f.store.tidy();
    try T.expect(f.store.runStarted(&key_a) == null and (try f.store.runs(a)).count() == 0 and (try f.store.mails(a)).len == 0);
    try T.expectError(error.FileNotFound, f.tmp.dir.statFile(T.io, "the cache's", .{})); // asking makes no folder
    f.store.renew();
    try T.expect(f.keeps());
    f.add("kept", 0);
    f.store.production = true;
    try T.expect(!f.keeps());
    f.add("real", 0);
    try T.expect(f.store.runStarted(&key_a) == null);
    try Dir.cwd().deleteFile(T.io, f.at("/on.json"));
    f.store.renew();
    try T.expectError(error.FileNotFound, Dir.cwd().statFile(T.io, f.at("/on.json"), .{}));
    f.store.production = false;
    try T.expect(!f.keeps());
    try T.expectEqualStrings("kept", try f.subjects());
}

test "it keeps for a day after the last look, on this machine" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.renew();
    const until = f.untilNow();
    try T.expect(@abs(until - f.store.nowSec() - seconds) <= 2);
    // A page of Studio makes several requests: the file is written once a minute at most
    try f.on(f.machine(), until - 30);
    f.store.renew();
    try T.expectEqual(until - 30, f.untilNow());
    // (a clock that was wrong is put right too)
    for ([_]i64{ until - 90, until + 9_000_000, std.math.maxInt(i64), std.math.minInt(i64) }) |odd| {
        try f.on(f.machine(), odd);
        f.store.renew();
        try T.expect(@abs(f.untilNow() - until) <= 5);
    }
    f.add("Hello", 0);
    try T.expectEqualStrings("Hello", try f.subjects());
    try f.on(f.machine(), f.store.nowSec());
    try T.expect(!f.keeps());
    try T.expectEqual(0, (try f.files("/mail")).len); // nobody looks at them any more
    f.store.renew();
    f.add("old", seconds + 1);
    f.add("yesterday", seconds - 100);
    f.add("tomorrow", -500);
    try T.expectEqualStrings("tomorrow,yesterday", try f.subjects());
    // Sent while the clock was days ahead: it would be the newest until then
    f.add("next week", -7 * seconds);
    try T.expectEqualStrings("tomorrow,yesterday", try f.subjects());
    try T.expectEqual(2, (try f.files("/mail")).len);

    // The folder copied to a server without APP_ENV, or shared with another container: nothing is kept, nothing deleted
    try f.on("another.example", f.store.nowSec() + 1000);
    try T.expect(!f.keeps());
    f.add("elsewhere", 0);
    try T.expectEqualStrings("tomorrow,yesterday", try f.subjects());
    const now = f.store.nowSec();
    for ([_][]const u8{
        "",                                                                                                                     "x",                                                                                    "[]", "{}", "null", "{\"until\":9999999999}", "{\"machine\":5,\"until\":9999999999}", "{\"machine\":null,\"until\":9999999999}",
        try std.fmt.allocPrint(f.arena.allocator(), "{{\"machine\":\"{s}\",\"until\":\"{d}\"}}", .{ f.machine(), now + 1000 }), try std.fmt.allocPrint(f.arena.allocator(), "{{\"machine\":\"{s}\"}}", .{f.machine()}),
    }) |broken| {
        try f.put("/on.json", broken);
        errdefer std.debug.print("on.json with {s}\n", .{broken});
        try T.expect(!f.keeps());
    }
    f.store.renew();
    try T.expect(f.keeps());
}

test "only this user can read the files, and a link leads nowhere" {
    if (windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    f.store.renew();
    f.add("one", 0);
    const mark = f.store.runStarted(&key_a);
    try T.expectEqual(0o600, try f.mode(try std.fmt.allocPrint(f.arena.allocator(), "/runs/{s}", .{(try f.files("/runs"))[0]})));
    f.store.runEnded(mark, .ran, 1, null, &.{key_a});
    const turn = f.store.takeTurn(&key_a);
    turn.mine.?.close(T.io);
    for ([_][]const u8{ "", "/mail", "/runs" }) |sub| try T.expectEqual(0o700, try f.mode(sub));
    for ([_][]const u8{ "/on.json", "/schedule.json", "/schedule.lock", "/" ++ key_a ++ turn_end }) |sub| try T.expectEqual(0o600, try f.mode(sub));
    for (try f.files("/mail")) |name| try T.expectEqual(0o600, try f.mode(try std.fmt.allocPrint(f.arena.allocator(), "/mail/{s}", .{name})));
    // Opened up by somebody (a chmod -R, an archive): others could have changed on.json. Closed before anything more is kept
    for ([_][]const u8{ "", "/mail" }) |sub| {
        var d = try Dir.cwd().openDir(T.io, f.at(sub), .{ .iterate = true });
        defer d.close(T.io);
        try d.setPermissions(T.io, .fromMode(0o755));
    }
    try T.expect(!f.keeps());
    f.store.renew();
    try T.expect(f.keeps());
    f.add("two", 0);
    for ([_][]const u8{ "", "/mail" }) |sub| try T.expectEqual(0o700, try f.mode(sub));

    // In place of a folder, a link could send the mails anywhere
    try f.tmp.dir.createDir(T.io, "elsewhere", only_me_dir);
    var g = try Fixture.init();
    defer g.deinit();
    try g.tmp.dir.createDir(T.io, "elsewhere", only_me_dir);
    try g.tmp.dir.createDir(T.io, "the cache's", .default_dir);
    try g.tmp.dir.symLink(T.io, "../elsewhere", "the cache's/studio", .{ .is_directory = true });
    g.store.renew();
    g.add("lost", 0);
    try T.expect(g.store.runStarted(&key_a) == null);
    try T.expect((g.store.takeTurn(&key_a)).mine == null);
    try g.tmp.dir.deleteFile(T.io, "the cache's/studio");
    g.store.renew();
    try g.tmp.dir.symLink(T.io, "../../elsewhere", "the cache's/studio/mail", .{ .is_directory = true });
    g.add("lost", 0);
    var there = try g.tmp.dir.openDir(T.io, "elsewhere", .{ .iterate = true });
    defer there.close(T.io);
    try T.expectEqual(0, (try g.store.names(g.arena.allocator(), there, "")).len);
}

test "a folder that can't be written: the app doesn't notice" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.tmp.dir.writeFile(T.io, .{ .sub_path = "file", .data = "" });
    const good = f.store.dir;
    for ([_][]const u8{ "/../../file", "/../../file/deeper" }) |sub| {
        f.store.dir = f.at(sub);
        f.store.renew();
        f.add("lost", 0);
        const mark = f.store.runStarted(&key_a);
        try T.expect(mark == null);
        f.store.runEnded(mark, .ran, 1, null, &.{});
        try T.expect((try f.store.mails(a)).len == 0 and (try f.store.runs(a)).count() == 0);
    }
    f.store.dir = good;
    if (windows or myself() == 0) return; // (no such mode, or a user it doesn't hold for)
    f.store.renew();
    f.add("first", 0);
    f.store.runEnded(f.store.runStarted(&key_a), .ran, 1, null, &.{key_a});
    for ([_][]const u8{ "/mail", "/runs", "" }) |sub| {
        var d = try Dir.cwd().openDir(T.io, f.at(sub), .{ .iterate = true });
        defer d.close(T.io);
        try d.setPermissions(T.io, .fromMode(0o500));
    }
    f.add("second", 0);
    f.store.runEnded(f.store.runStarted(&key_a), .failed, 1, "x", &.{key_a});
    f.store.clearMails();
    try T.expect((f.store.takeTurn(&key_a)).mine == null);
    try f.on(f.machine(), f.store.nowSec() + 100); // (a file that is there can still be written)
    f.store.renew();
    try T.expect(f.keeps());
    try T.expectEqualStrings("first", try f.subjects());
    try T.expectEqual(.ran, (try f.known(&key_a)).?.last.?.status);
    // No lock, no change
    for ([_][]const u8{ "", "/runs" }) |sub| {
        var d = try Dir.cwd().openDir(T.io, f.at(sub), .{ .iterate = true });
        defer d.close(T.io);
        try d.setPermissions(T.io, only_me_dir);
    }
    var lock = try Dir.cwd().openFile(T.io, f.at("/schedule.lock"), .{});
    try lock.setPermissions(T.io, .fromMode(0o400));
    lock.close(T.io);
    f.store.runEnded(f.store.runStarted(&key_a), .failed, 1, "x", &.{key_a});
    try T.expectEqual(.ran, (try f.known(&key_a)).?.last.?.status);
}

test "files that are broken, or somebody else's, are passed over and replaced" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.renew();
    f.store.runEnded(f.store.runStarted(&key_a), .ran, 2.5, null, &.{key_a});
    const last = (try f.known(&key_a)).?.last.?;
    try T.expect(last.status == .ran and last.durationMs.? == 2.5 and last.@"error" == null and @abs(last.startedAt - f.store.nowSec()) < 60);
    for ([_][]const u8{ "", "{", "null", "5", "\"x\"", "[]" }) |text| {
        try f.put("/schedule.json", text);
        try T.expectEqual(0, (try f.store.runs(a)).count());
    }
    const good = "{\"at\":\"1797000000000000-0a0a0a0a\",\"status\":\"failed\",\"durationMs\":1,\"error\":\"why\"}";
    for ([_][2][]const u8{
        .{ "\"1797000000000000-0a0a0a0a\"", "\"x\"" },   .{ "\"1797000000000000-0a0a0a0a\"", "5" },     .{ "\"failed\"", "\"running\"" }, .{ "\"failed\"", "null" },
        .{ "\"durationMs\":1", "\"durationMs\":\"5\"" }, .{ "\"durationMs\":1", "\"durationMs\":[1]" }, .{ "\"why\"", "5" },              .{ "\"why\"", "[]" },
        .{ "\"at\"", "\"at2\"" },                        .{ "\"status\"", "\"state\"" },                .{ "\"durationMs\"", "\"ms\"" },  .{ "\"error\"", "\"problem\"" },
    }) |wrong| {
        const bad = try std.mem.replaceOwned(u8, a, good, wrong[0], wrong[1]);
        try f.put("/schedule.json", try std.fmt.allocPrint(a, "{{\"{s}\":{s},\"ok\":{s},\"list\":[],\"text\":\"x\"}}", .{ key_a, bad, good }));
        const runs = try f.store.runs(a);
        errdefer std.debug.print("{s}\n", .{bad});
        try T.expectEqual(1, runs.count());
        try T.expectEqualStrings("why", runs.get("ok").?.last.?.@"error".?);
    }
    // Something that can't be replaced is in its place: what was to be written doesn't stay beside it
    try Dir.cwd().deleteFile(T.io, f.at("/schedule.json"));
    try Dir.cwd().createDir(T.io, f.at("/schedule.json"), .default_dir);
    f.store.runEnded(f.store.runStarted(&key_a), .ran, 1, null, &.{key_a});
    try T.expectEqual(0, (try f.store.runs(a)).count());
    for (try f.files("")) |name| try T.expect(!std.mem.endsWith(u8, name, ".tmp"));
    try Dir.cwd().deleteDir(T.io, f.at("/schedule.json"));
    f.store.runEnded(f.store.runStarted(&key_a), .failed, 1, "redis://app:S3cr/et@1@cache is down", &.{key_a});
    try T.expectEqualStrings("redis://" ++ mask.text ++ "@cache is down", (try f.known(&key_a)).?.last.?.@"error".?);

    // Files of another kind in the folders
    f.add("good", 0);
    const id = (try f.store.mails(a))[0].id;
    const one = try Dir.cwd().readFileAlloc(T.io, f.at(try std.fmt.allocPrint(a, "/mail/{s}.json", .{id})), a, .limited(100_000));
    for ([_][]const u8{ "/runs/x.run", "/runs/readme.txt", "/mail/readme.txt", "/runs/1111111111111111-0a0a0a0a-short.run", "/runs/1111111111111111-0a0a0a0a=" ++ key_a ++ ".run" }) |sub| try f.put(sub, "x");
    const stamp = f.store.stampOf(f.store.nowUs());
    for ([_][]const u8{
        "",                                                                             "x",
        "[]",                                                                           "5",
        "{\"sentAt\":1}",                                                               try std.mem.replaceOwned(u8, a, one, "[\"ann@x.example\"]", "\"ann@x.example\""),
        try std.mem.replaceOwned(u8, a, one, "\"html\":null", "\"html\":[]"),           try std.mem.replaceOwned(u8, a, one, "\"cut\"", "\"cut2\""),
        try std.mem.replaceOwned(u8, a, one, "\"logged\"", "\"lost\""),                 try std.mem.replaceOwned(u8, a, one, "\"recipients\":1", "\"recipients\":-1"),
        try std.mem.replaceOwned(u8, a, one, "\"recipients\":1", "\"recipients\":1.5"),
    }, 0..) |text, i| {
        try T.expect(!std.mem.eql(u8, text, one));
        try f.put(try std.fmt.allocPrint(a, "/mail/{s}-000000{d:0>2}.json", .{ stamp[0..16], i }), text);
    }
    try T.expectEqualStrings("good", try f.subjects());
    try T.expectEqual(1, (try f.store.runs(a)).count());
    if (!windows) {
        // Neither is a link read, nor deleted by somebody's file limit
        try Dir.cwd().symLink(T.io, f.at("/on.json"), f.at("/mail/9999999999999999-0a0a0a0a.json"), .{});
        try T.expectEqualStrings("good", try f.subjects());
    }

    // What a process left that died while it wrote: gone after a minute, not at once (it may still be writing)
    try f.put("/mail/0123456789ab.tmp", "x");
    try f.put("/mail/ba9876543210.tmp", "x");
    var old = try Dir.cwd().openFile(T.io, f.at("/mail/ba9876543210.tmp"), .{ .mode = .read_write });
    try old.setTimestamps(T.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, f.store.nowSec() - 90) * std.time.ns_per_s } } });
    old.close(T.io);
    f.store.tidy();
    try T.expectError(error.FileNotFound, Dir.cwd().statFile(T.io, f.at("/mail/ba9876543210.tmp"), .{}));
    _ = try Dir.cwd().statFile(T.io, f.at("/mail/0123456789ab.tmp"), .{});
    f.store.clearMails();
    try T.expectEqual(1, (try f.files("/mail")).len);
    try T.expectEqualStrings("readme.txt", (try f.files("/mail"))[0]);
}

test "the runs of each task: going on, ended, and those whose process is gone" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.renew();
    // Names that look like another task's number aren't mixed up
    const keys = try taskKeys(a, &.{ "a", "a", "a\n2", "7" });
    for (keys, 0..) |*x, i| for (keys[i + 1 ..]) |*y| try T.expect(!std.mem.eql(u8, x, y));
    const first = f.store.runStarted(&keys[0]);
    const again = f.store.runStarted(&keys[0]);
    try T.expect(first != null and again != null); // a task that may overlap can run twice
    try T.expect((try f.known(&keys[0])).?.running and (try f.known(&keys[0])).?.last == null);
    f.store.runEnded(again, .ran, 12.345, null, keys);
    var k = (try f.known(&keys[0])).?;
    try T.expect(k.running and k.last.?.status == .ran and @abs(k.last.?.durationMs.? - 12.35) < 0.011);
    // The one that started first ends last: the last run is still the one that started last
    f.store.runEnded(first, .failed, 99, "late", keys);
    k = (try f.known(&keys[0])).?;
    try T.expect(!k.running and k.last.?.status == .ran);
    // Tasks that are gone are forgotten, their files too
    (f.store.takeTurn(&keys[0])).mine.?.close(T.io);
    f.store.runEnded(f.store.runStarted(&keys[3]), .failed, 1, "", keys);
    try T.expectEqualStrings("The task failed", (try f.known(&keys[3])).?.last.?.@"error".?);
    try T.expectEqual(2, (try f.store.runs(a)).count());
    f.store.runEnded(f.store.runStarted(&keys[2]), .ran, 1, null, keys[1..]);
    try T.expect((try f.known(&keys[0])) == null and (try f.known(&keys[3])) != null and (try f.known(&keys[2])) != null);
    for (try f.files("")) |name| try T.expect(!std.mem.startsWith(u8, name, &keys[0]));

    // A file that isn't locked yet: its process is just starting. One with something in it: its process is gone
    const stamp = f.store.stampOf(f.store.nowUs());
    try f.put(try std.fmt.allocPrint(a, "/runs/{s}", .{&runName(&stamp, &keys[1])}), "");
    try T.expect((try f.known(&keys[1])) == null);
    try f.put(try std.fmt.allocPrint(a, "/runs/{s}", .{&runName(&stamp, &keys[1])}), "1");
    k = (try f.known(&keys[1])).?;
    try T.expect(!k.running and k.last.?.status == .failed and k.last.?.durationMs == null);
    try T.expectEqualStrings(died, k.last.?.@"error".?);
    try T.expectEqual(1, (try f.files("/runs")).len); // looking changes nothing
    f.store.runEnded(f.store.runStarted(&keys[2]), .ran, 1, null, keys);
    try T.expectEqual(0, (try f.files("/runs")).len); // the next run tidies up
    try T.expectEqualStrings(died, (try f.known(&keys[1])).?.last.?.@"error".?);

    // Runs of when the clock was days ahead: neither is the last one until then
    const ahead = f.store.stampOf(f.store.nowUs() + 7 * seconds * std.time.us_per_s);
    try f.put(try std.fmt.allocPrint(a, "/runs/{s}", .{&runName(&ahead, &keys[1])}), "1");
    try f.put("/schedule.json", try std.fmt.allocPrint(a, "{{\"{s}\":{{\"at\":\"{s}\",\"status\":\"failed\",\"durationMs\":1,\"error\":\"x\"}}}}", .{ &keys[2], &ahead }));
    try T.expectEqual(0, (try f.store.runs(a)).count());
    f.store.runEnded(f.store.runStarted(&keys[2]), .ran, 1, null, keys);
    try T.expect((try f.known(&keys[1])) == null and (try f.known(&keys[2])).?.last.?.status == .ran);
    try T.expectEqual(0, (try f.files("/runs")).len);
}

test "a task has one turn at a time" {
    var f = try Fixture.init();
    defer f.deinit();
    try T.expect((f.store.takeTurn(&key_a)).mine == null); // no folder: the server's own list has to do
    f.store.renew();
    const one = f.store.takeTurn(&key_a);
    try T.expect(f.store.takeTurn(&key_a) == .taken);
    const other: Key = @splat('b');
    (f.store.takeTurn(&other)).mine.?.close(T.io);
    one.mine.?.close(T.io);
    (f.store.takeTurn(&key_a)).mine.?.close(T.io);
}

test "what is kept of a mail, and of how many" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.renew();
    const long = std.mem.asBytes(&@as([1200][2]u8, @splat("\u{e9}".*)));
    const text = try a.alloc(u8, 262_143 + 4 + 8);
    @memset(text, 'x');
    @memcpy(text[262_143..], "\u{1f600} the end");
    const html = try a.alloc(u8, 300 * 1024);
    @memset(html, 'h');
    var attachments: [120]mail_mod.Attachment = @splat(.{ .filename = "f.txt", .content_type = "text/plain", .data = "secret content" });
    attachments[0].filename = long;
    var headers: [120]Header = @splat(.{ .name = "X-H", .value = "v" });
    headers[0].value = long;
    f.store.addMail(&.{ .to = "Ann <ann@x.example>", .subject = long, .text_body = text, .html_body = html, .reply_to = "desk@x.example", .attachments = &attachments }, .{
        .transport = "smtp",
        .status = .failed,
        .at_us = f.store.nowUs(),
        .failed = "smtp://app:S3cr/et@1@mail.internal: password=S3cr/et@1 refused",
        .headers = &headers,
    });
    const list = try f.store.mails(a);
    try T.expectEqual(1, list.len);
    const m = (try f.store.mail(a, list[0].id)).?;
    const cut = try std.mem.concat(a, u8, &.{ long[0..2000], "\u{2026}" });
    try T.expectEqualStrings(cut, m.subject);
    try T.expectEqualStrings(cut, list[0].subject);
    try T.expect(m.cut and m.from == null and m.recipients == 1 and m.cc.len == 0 and m.bcc.len == 0);
    try T.expectEqualStrings("desk@x.example", m.replyTo.?);
    try T.expectEqual(262_143 + 3, m.text.?.len); // cut before the character that doesn't fit whole
    try T.expectEqual(262_144 + 3, m.html.?.len);
    try T.expect(m.headers.len == 100 and m.attachments.len == 100 and m.attachments[1].bytes.? == 14);
    try T.expectEqualStrings(cut, m.headers[0].value);
    try T.expectEqualStrings(cut, m.attachments[0].name);
    try T.expectEqualStrings("smtp://" ++ mask.text ++ "@mail.internal: password=" ++ mask.text ++ " refused", m.@"error".?);
    const file = try Dir.cwd().readFileAlloc(T.io, f.at(try std.fmt.allocPrint(a, "/mail/{s}.json", .{list[0].id})), a, .unlimited);
    for ([_][]const u8{ "secret content", "S3cr" }) |bad| try T.expect(std.mem.indexOf(u8, file, bad) == null);

    // Exactly the limit is whole; bytes that aren't UTF-8 are replaced, and an empty text is none
    f.store.addMail(&.{ .from = "a@b.c", .to = "x@y.z", .subject = "", .text_body = html[0..262_144], .html_body = "" }, .{ .transport = "log", .status = .logged, .at_us = f.store.nowUs() });
    const whole = (try f.store.mail(a, (try f.store.mails(a))[0].id)).?;
    try T.expect(!whole.cut and whole.text.?.len == 262_144 and whole.html == null and whole.@"error" == null and whole.subject.len == 0);
    f.store.addMail(&.{ .from = "a@b.c", .to = "x@y.z", .subject = "\xff", .text_body = "caf\xe9 \x00", .html_body = "<p>\xff</p>" }, .{ .transport = "log", .status = .logged, .at_us = f.store.nowUs() });
    const odd = (try f.store.mail(a, (try f.store.mails(a))[0].id)).?;
    try T.expectEqualStrings("caf\u{fffd} \x00", odd.text.?);
    try T.expectEqualStrings("<p>\u{fffd}</p>", odd.html.?);
    // Of many megabytes only the start is ever copied
    const huge = try a.alloc(u8, 12_000_000);
    @memset(huge, 0xff);
    var small = std.testing.FailingAllocator.init(T.allocator, .{});
    f.store.allocator = small.allocator();
    f.store.addMail(&.{ .from = "a@b.c", .to = "x@y.z", .subject = "huge", .text_body = huge, .html_body = huge }, .{ .transport = "log", .status = .logged, .at_us = f.store.nowUs(), .failed = huge });
    f.store.allocator = T.allocator;
    try T.expect(small.allocated_bytes < 20 << 20);
    const big = (try f.store.mail(a, (try f.store.mails(a))[0].id)).?;
    try T.expect(big.cut and big.text.?.len == 262_146 and std.unicode.utf8ValidateSlice(big.text.?) and (try std.unicode.utf8CountCodepoints(big.@"error".?)) == 1001);

    // 50 at most, the newest first; 8 MiB in all
    f.store.clearMails();
    for (1..61) |i| f.add(try std.fmt.allocPrint(a, "Mail {d}", .{i}), 0);
    const fifty = try f.store.mails(a);
    try T.expectEqual(50, fifty.len);
    try T.expectEqualStrings("Mail 60", fifty[0].subject);
    try T.expectEqualStrings("Mail 11", fifty[49].subject);
    try T.expectEqual(50, (try f.files("/mail")).len);
    for (1..21) |i| f.store.addMail(&.{ .from = "a@b.c", .to = "x@y.z", .subject = try std.fmt.allocPrint(a, "Big {d}", .{i}), .text_body = html[0..262_144], .html_body = html[0..262_144] }, .{ .transport = "log", .status = .logged, .at_us = f.store.nowUs() });
    const some = try f.store.mails(a);
    try T.expectEqual(15, some.len);
    try T.expectEqualStrings("Big 6", some[14].subject);
    // An id is one of the list's, never a path
    for ([_][]const u8{ "", "../on", "../../../.env", "/etc/passwd", "0", "*", "x\x00", " ", "\xff" }) |id| try T.expect((try f.store.mail(a, id)) == null);
    for ([_][2][]const u8{ .{ "", ".json" }, .{ " ", "" }, .{ "./", "" }, .{ "", "\x00" } }) |around| {
        try T.expect((try f.store.mail(a, try std.mem.concat(a, u8, &.{ around[0], some[0].id, around[1] }))) == null);
    }
}

test "several at once: no run is lost, no mail, and nobody waits for long" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    f.store.renew();
    const keys = try taskKeys(a, &.{ "0", "1", "2", "3", "4", "5", "6", "7" });
    const Each = struct {
        fn run(store: *const Store, all: []const Key, n: usize) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            // (until its run is noted: on a busy computer a lock can take longer than it is waited for)
            for (0..200) |i| {
                store.runEnded(store.runStarted(&all[n]), .ran, @floatFromInt(i), null, all);
                if (i >= 5 and (store.runs(arena.allocator()) catch return).contains(&all[n])) break;
            }
            for (0..12) |i| {
                var subject: [20]u8 = undefined;
                store.addMail(&.{ .from = "a@b.c", .to = "x@y.z", .subject = std.fmt.bufPrint(&subject, "{d}-{d}", .{ n, i }) catch return, .text_body = "x" }, .{ .transport = "log", .status = .logged, .at_us = store.nowUs() });
                if (i % 4 == 0) _ = store.mails(arena.allocator()) catch return;
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, n| t.* = try std.Thread.spawn(.{}, Each.run, .{ &f.store, keys, n });
    for (threads) |t| t.join();
    const runs = try f.store.runs(a);
    try T.expectEqual(8, runs.count());
    for (runs.values()) |r| try T.expect(!r.running and r.last.?.status == .ran);
    const mails = try f.store.mails(a);
    try T.expectEqual(50, mails.len);
    for (mails, 0..) |x, i| for (mails[i + 1 ..]) |y| try T.expect(!std.mem.eql(u8, x.subject, y.subject));
    for (try f.files("/mail")) |name| try T.expect(std.mem.endsWith(u8, name, ".json"));

    // Held for good by one that hangs: the task isn't held up, and what it did isn't noted
    const lock = try Dir.cwd().openFile(T.io, f.at("/schedule.lock"), .{ .mode = .read_write, .lock = .exclusive });
    const before = f.store.nowUs();
    f.store.runEnded(f.store.runStarted(&keys[0]), .failed, 1, "x", keys);
    try T.expect(f.store.nowUs() - before < 3 * std.time.us_per_s);
    try T.expectEqual(.ran, (try f.known(&keys[0])).?.last.?.status);
    // Held for a moment: what it did is noted all the same
    const mark = f.store.runStarted(&keys[0]);
    const other = try std.Thread.spawn(.{}, struct {
        fn free(held: File) void {
            sync.sleepMs(200);
            held.close(T.io);
        }
    }.free, .{lock});
    f.store.runEnded(mark, .failed, 1, "x", keys);
    other.join();
    try T.expectEqual(.failed, (try f.known(&keys[0])).?.last.?.status);
}

test "without memory at any step, nothing leaks and nothing is left half written" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.renew();
    var n: usize = 0;
    while (true) : (n += 1) {
        var failing = std.testing.FailingAllocator.init(T.allocator, .{ .fail_index = n });
        f.store.allocator = failing.allocator();
        f.store.renew();
        f.add("one", 0);
        f.store.runEnded(f.store.runStarted(&key_a), .failed, 1, "why", &.{key_a});
        f.store.tidy();
        if (f.store.mails(f.arena.allocator())) |_| {} else |_| {}
        f.store.clearMails();
        f.store.allocator = T.allocator;
        try T.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) break;
    }
    try T.expect(n > 3);
    for ([_][]const u8{ "", "/mail", "/runs" }) |sub| for (try f.files(sub)) |name| try T.expect(!std.mem.endsWith(u8, name, ".tmp"));
    f.add("last", 0);
    try T.expectEqualStrings("last", try f.subjects());
}
