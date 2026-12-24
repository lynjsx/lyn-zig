//! Full Hot Module Reloading (HMR) Engine for Lyn-Zig (`src/dev/hmr.zig`).
//! Matches `phpeir/src/Dev/Hmr.php` + `phpeir/hmr/` (`watch.go` + `hub.go`) and `runtime/hmr.js` 100%:
//!   - Recursive directory scanner watching `.lynz`/`.zig` (code) and `.css` (styles)
//!   - Content-hashed fingerprinting (`mtime:size:sha256_16hex`) with recent-save re-hashing
//!   - Computes exact sorted `changed` relative file paths and `{ lag, scan, settle }` timing ms
//!   - Dual-mode `GET /_lyn/hmr`:
//!       * `Accept: text/event-stream` (default push mode): long-lived SSE stream pushing
//!         `retry: 1000` + `data: {"code":"...","css":"...","changed":[...],"timing":{...}}\n\n`
//!         the moment a file changes, with `: ping\n\n` heartbeats
//!       * JSON polling fallback (or `--poll` mode): returns `{"code":"...","css":"..."}`
//!   - Background watcher thread automatically recompiles `.lynz` files and records compile errors
//!     so `runtime/hmr.js` displays its error overlay and clears it the moment the fix is saved.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const security = @import("../http/security.zig");
const project_mod = @import("../compiler/project.zig");
const source_file = @import("../compiler/source_file.zig");

pub const PATH = "/_lyn/hmr";
pub const MAX_FILES: usize = 5000;
const RECENT_NS: i96 = 3 * std.time.ns_per_s;

pub const Timing = struct {
    lag: f64 = 0,
    scan: f64 = 0,
    settle: f64 = 0,
};

pub const Fingerprint = struct {
    code: [16]u8,
    css: [16]u8,
    changed: std.ArrayList([]u8) = .empty,
    timing: ?Timing = null,

    pub fn deinit(self: *Fingerprint, allocator: std.mem.Allocator) void {
        for (self.changed.items) |c| allocator.free(c);
        self.changed.deinit(allocator);
    }

    pub fn clone(self: *const Fingerprint, allocator: std.mem.Allocator) !Fingerprint {
        var copy = Fingerprint{
            .code = self.code,
            .css = self.css,
            .timing = self.timing,
        };
        errdefer copy.deinit(allocator);
        for (self.changed.items) |c| {
            try copy.changed.append(allocator, try allocator.dupe(u8, c));
        }
        return copy;
    }

    pub fn toJson(self: *const Fingerprint, allocator: std.mem.Allocator, include_changed: bool) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("code");
        try jw.write(self.code[0..]);
        try jw.objectField("css");
        try jw.write(self.css[0..]);
        if (include_changed and self.changed.items.len > 0) {
            try jw.objectField("changed");
            try jw.write(self.changed.items);
        }
        if (include_changed) {
            if (self.timing) |t| {
                try jw.objectField("timing");
                try jw.write(.{ .lag = t.lag, .scan = t.scan, .settle = t.settle });
            }
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }
};

const CachedHash = struct {
    mtime_ns: i96,
    size: u64,
    hash_hex: [16]u8,
};

pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    code: [16]u8,
    css: [16]u8,
    files: std.StringHashMapUnmanaged([]u8) = .empty, // full_path -> "mtime:size:hash"
    newest_mtime_ns: i96 = 0,

    pub fn deinit(self: *Snapshot) void {
        var it = self.files.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.files.deinit(self.allocator);
    }
};

pub const Watcher = struct {
    allocator: std.mem.Allocator,
    base_dir: []u8,
    code_dirs: std.ArrayList([]u8) = .empty,
    css_dirs: std.ArrayList([]u8) = .empty,
    hashes: std.StringHashMapUnmanaged(CachedHash) = .empty,
    /// The files of the code folders that count
    code_exts: []const []const u8 = &(source_file.endings ++ [_][]const u8{".zig"}),

    pub fn init(allocator: std.mem.Allocator, base_dir: []const u8) !Watcher {
        return .{
            .allocator = allocator,
            .base_dir = try allocator.dupe(u8, base_dir),
        };
    }

    pub fn deinit(self: *Watcher) void {
        self.allocator.free(self.base_dir);
        for (self.code_dirs.items) |d| self.allocator.free(d);
        self.code_dirs.deinit(self.allocator);
        for (self.css_dirs.items) |d| self.allocator.free(d);
        self.css_dirs.deinit(self.allocator);
        var it = self.hashes.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.hashes.deinit(self.allocator);
    }

    pub fn addCodeDir(self: *Watcher, dir: []const u8) !void {
        try self.code_dirs.append(self.allocator, try self.allocator.dupe(u8, dir));
    }

    pub fn addCssDir(self: *Watcher, dir: []const u8) !void {
        try self.css_dirs.append(self.allocator, try self.allocator.dupe(u8, dir));
    }

    pub fn scan(self: *Watcher, io: std.Io) !Snapshot {
        const now_ns = std.Io.Clock.real.now(io).nanoseconds;
        var files: std.StringHashMapUnmanaged([]u8) = .empty;
        errdefer {
            var it = files.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                self.allocator.free(e.value_ptr.*);
            }
            files.deinit(self.allocator);
        }

        var code_entries: std.ArrayList([]u8) = .empty;
        defer {
            for (code_entries.items) |e| self.allocator.free(e);
            code_entries.deinit(self.allocator);
        }
        var css_entries: std.ArrayList([]u8) = .empty;
        defer {
            for (css_entries.items) |e| self.allocator.free(e);
            css_entries.deinit(self.allocator);
        }

        var newest_ns: i96 = 0;

        for (self.code_dirs.items) |dir_path| {
            try self.scanDir(io, dir_path, self.code_exts, now_ns, &files, &code_entries, &newest_ns);
        }
        for (self.css_dirs.items) |dir_path| {
            try self.scanDir(io, dir_path, &.{".css"}, now_ns, &files, &css_entries, &newest_ns);
        }

        // Prune removed files from hash cache
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);
        var hit = self.hashes.keyIterator();
        while (hit.next()) |k| {
            if (!files.contains(k.*)) try stale.append(self.allocator, k.*);
        }
        for (stale.items) |sk| {
            if (self.hashes.fetchRemove(sk)) |old| self.allocator.free(old.key);
        }

        return Snapshot{
            .allocator = self.allocator,
            .code = hashEntries(code_entries.items),
            .css = hashEntries(css_entries.items),
            .files = files,
            .newest_mtime_ns = newest_ns,
        };
    }

    fn scanDir(
        self: *Watcher,
        io: std.Io,
        root: []const u8,
        exts: []const []const u8,
        now_ns: i96,
        files: *std.StringHashMapUnmanaged([]u8),
        out: *std.ArrayList([]u8),
        newest_ns: *i96,
    ) !void {
        var dir_h = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
        defer dir_h.close(io);

        var walker = try dir_h.walk(self.allocator);
        defer walker.deinit();

        var count: usize = 0;
        while (try walker.next(io)) |entry| {
            if (count >= MAX_FILES) break;
            if (entry.kind == .directory) {
                if (isSkippedDir(entry.basename)) walker.leave(io);
                continue;
            }
            if (entry.kind != .file) continue;
            if (!hasMatchingExt(entry.basename, exts)) continue;
            if (pathHasSkippedDir(entry.path)) continue;

            const full = try std.fs.path.join(self.allocator, &.{ root, entry.path });
            defer self.allocator.free(full);

            const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
            const mtime_ns = st.mtime.nanoseconds;
            const size = st.size;
            if (mtime_ns > newest_ns.*) newest_ns.* = mtime_ns;

            var hash_hex: [16]u8 = undefined;
            const cached = self.hashes.get(full);
            const is_recent = (now_ns - mtime_ns) < RECENT_NS;
            if (cached == null or cached.?.mtime_ns != mtime_ns or cached.?.size != size or is_recent) {
                hash_hex = hashFileContent(self.allocator, io, full);
                if (self.hashes.getPtr(full)) |ptr| {
                    ptr.* = .{ .mtime_ns = mtime_ns, .size = size, .hash_hex = hash_hex };
                } else {
                    const kcopy = try self.allocator.dupe(u8, full);
                    errdefer self.allocator.free(kcopy);
                    try self.hashes.put(self.allocator, kcopy, .{
                        .mtime_ns = mtime_ns,
                        .size = size,
                        .hash_hex = hash_hex,
                    });
                }
            } else {
                hash_hex = cached.?.hash_hex;
            }

            const stamp = try std.fmt.allocPrint(self.allocator, "{d}:{d}:{s}", .{ mtime_ns, size, hash_hex[0..] });
            errdefer self.allocator.free(stamp);
            const entry_line = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ full, stamp });
            try out.append(self.allocator, entry_line);

            if (files.fetchRemove(full)) |old| {
                self.allocator.free(old.key);
                self.allocator.free(old.value);
            }
            const fkey = try self.allocator.dupe(u8, full);
            errdefer self.allocator.free(fkey);
            try files.put(self.allocator, fkey, stamp);
            count += 1;
        }
    }

    /// Computes sorted relative paths that were added, modified, or removed between snapshots.
    pub fn diffChanged(self: *const Watcher, allocator: std.mem.Allocator, before: *const Snapshot, after: *const Snapshot) !std.ArrayList([]u8) {
        var changed: std.ArrayList([]u8) = .empty;
        errdefer {
            for (changed.items) |c| allocator.free(c);
            changed.deinit(allocator);
        }

        var ait = after.files.iterator();
        while (ait.next()) |e| {
            const prev = before.files.get(e.key_ptr.*);
            if (prev == null or !std.mem.eql(u8, prev.?, e.value_ptr.*)) {
                try changed.append(allocator, try relativeDisplay(allocator, e.key_ptr.*, self.base_dir));
            }
        }
        var bit = before.files.iterator();
        while (bit.next()) |e| {
            if (!after.files.contains(e.key_ptr.*)) {
                try changed.append(allocator, try relativeDisplay(allocator, e.key_ptr.*, self.base_dir));
            }
        }

        std.mem.sort([]u8, changed.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        return changed;
    }
};

pub const HmrHub = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io = null,
    poll_only: bool = false,
    scan_mu: @import("../core/sync.zig").Mutex = .{},
    heartbeat_ms: u64 = 15_000,
    scan_interval_ms: u64 = 80,
    settle_ms: u64 = 25,

    mu: std.Io.Mutex = .init,
    seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    last: Fingerprint,
    last_error: ?[]u8 = null,
    watcher: ?Watcher = null,
    watcher_thread: ?std.Thread = null,
    recompile_project_root: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: ?std.Io) HmrHub {
        return .{
            .allocator = allocator,
            .io = io,
            .last = .{
                .code = "0000000000000000".*,
                .css = "0000000000000000".*,
            },
        };
    }

    pub fn deinit(self: *HmrHub) void {
        self.stopWatcher();
        self.last.deinit(self.allocator);
        if (self.last_error) |e| self.allocator.free(e);
        if (self.watcher) |*w| w.deinit();
        if (self.recompile_project_root) |r| self.allocator.free(r);
    }

    /// Configures watched project directories and captures the initial snapshot fingerprint.
    pub fn watchProject(self: *HmrHub, io: std.Io, project_root: []const u8, sources_sub: []const u8, public_sub: []const u8) !void {
        self.io = io;
        var w = try Watcher.init(self.allocator, project_root);
        errdefer w.deinit();

        const code_dir = try std.fs.path.join(self.allocator, &.{ project_root, sources_sub });
        defer self.allocator.free(code_dir);
        try w.addCodeDir(code_dir);

        const css_dir = try std.fs.path.join(self.allocator, &.{ project_root, public_sub });
        defer self.allocator.free(css_dir);
        try w.addCssDir(css_dir);

        var snap = try w.scan(io);
        defer snap.deinit();

        self.lock();
        defer self.unlock();
        self.last.code = snap.code;
        self.last.css = snap.css;
        if (self.watcher) |*old| old.deinit();
        self.watcher = w;
        if (self.recompile_project_root) |old_r| self.allocator.free(old_r);
        self.recompile_project_root = try self.allocator.dupe(u8, project_root);
    }

    /// Starts the background filesystem watcher thread for live HMR push & auto-recompilation.
    pub fn startWatcher(self: *HmrHub) !void {
        if (self.watcher == null or self.io == null) return;
        self.stop_flag.store(false, .release);
        self.watcher_thread = try std.Thread.spawn(.{}, watcherLoop, .{self});
    }

    pub fn stopWatcher(self: *HmrHub) void {
        self.stop_flag.store(true, .release);
        if (self.watcher_thread) |t| {
            t.join();
            self.watcher_thread = null;
        }
    }

    /// Performs a single synchronous scan against `prev` snapshot, updates `last`, recompiles `.lynz`
    /// if code changed, and publishes the new fingerprint if anything changed.
    pub fn pollOnce(self: *HmrHub, io: std.Io, prev: *Snapshot) !bool {
        const w = &(self.watcher orelse return false);
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        var next = try w.scan(io);

        if (std.mem.eql(u8, &prev.code, &next.code) and std.mem.eql(u8, &prev.css, &next.css)) {
            next.deinit();
            return false;
        }

        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        const scan_ms = @as(f64, @floatFromInt(@max(t1 - t0, 0))) / 1_000_000.0;

        // Short settle wait so rapid editor atomic save/rename settles into one push
        if (self.settle_ms > 0) {
            io.sleep(.fromMilliseconds(@intCast(self.settle_ms)), .awake) catch {};
            const settled = try w.scan(io);
            next.deinit();
            next = settled;
        }

        const code_changed = !std.mem.eql(u8, &prev.code, &next.code);
        const changed = try w.diffChanged(self.allocator, prev, &next);

        // Recompile `.lynz` project automatically when code files changed
        if (code_changed) {
            if (self.recompile_project_root) |root| {
                self.recompileProject(io, root);
            }
        }

        const now_real = std.Io.Clock.real.now(io).nanoseconds;
        const lag_ms = if (next.newest_mtime_ns > 0 and now_real > next.newest_mtime_ns)
            @as(f64, @floatFromInt(now_real - next.newest_mtime_ns)) / 1_000_000.0
        else
            scan_ms;

        var fp = Fingerprint{
            .code = next.code,
            .css = next.css,
            .changed = changed,
            .timing = .{ .lag = lag_ms, .scan = scan_ms, .settle = @floatFromInt(self.settle_ms) },
        };
        self.publishOwned(&fp);

        prev.deinit();
        prev.* = next;
        return true;
    }

    fn recompileProject(self: *HmrHub, io: std.Io, root: []const u8) void {
        var scan_res = project_mod.ProjectScan.scan(self.allocator, io, root) catch |err| {
            self.setError(@errorName(err));
            return;
        };
        defer scan_res.deinit();

        if (scan_res.hasErrors()) {
            const msg = project_mod.formatDiagnostics(self.allocator, scan_res.diagnostics.items, .text) catch "Compile error";
            defer self.allocator.free(msg);
            self.setError(msg);
            return;
        }

        self.clearError();
    }

    fn watcherLoop(self: *HmrHub) void {
        const io = self.io orelse return;
        const w = &(self.watcher orelse return);
        var prev = w.scan(io) catch return;
        defer prev.deinit();

        while (!self.stop_flag.load(.acquire)) {
            _ = self.pollOnce(io, &prev) catch {};
            io.sleep(.fromMilliseconds(@intCast(self.scan_interval_ms)), .awake) catch break;
        }
    }

    pub fn publish(self: *HmrHub, code: [16]u8, css: [16]u8, changed: []const []const u8) !void {
        var fp = Fingerprint{ .code = code, .css = css };
        errdefer fp.deinit(self.allocator);
        for (changed) |c| try fp.changed.append(self.allocator, try self.allocator.dupe(u8, c));
        self.publishOwned(&fp);
    }

    fn publishOwned(self: *HmrHub, fp: *Fingerprint) void {
        self.lock();
        defer self.unlock();
        self.last.deinit(self.allocator);
        self.last = fp.*;
        _ = self.seq.fetchAdd(1, .acq_rel);
    }

    pub fn setError(self: *HmrHub, msg: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.last_error) |old| self.allocator.free(old);
        self.last_error = self.allocator.dupe(u8, msg) catch null;
    }

    pub fn clearError(self: *HmrHub) void {
        self.lock();
        defer self.unlock();
        if (self.last_error) |old| {
            self.allocator.free(old);
            self.last_error = null;
        }
    }

    pub fn currentErrorCopy(self: *HmrHub, allocator: std.mem.Allocator) !?[]u8 {
        self.lock();
        defer self.unlock();
        if (self.last_error) |e| return try allocator.dupe(u8, e);
        return null;
    }

    pub fn latestJson(self: *HmrHub, allocator: std.mem.Allocator, include_changed: bool) ![]u8 {
        self.lock();
        defer self.unlock();
        return self.last.toJson(allocator, include_changed);
    }

    /// Standard HTTP handler for `GET /_lyn/hmr` (polling JSON fallback, OPTIONS, HEAD, 405).
    /// When `Accept: text/event-stream` is handled by `HttpServer`, `streamSse()` streams live events.
    pub fn handleHttp(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *HmrHub = @ptrCast(@alignCast(raw_ctx.?));
        // Development tooling: local requests only (H-01), same gate as Studio
        if (!security.isDevRequestAllowed(req)) {
            return security.devRefusalResponse(req, "Lyn HMR is restricted to localhost in development mode");
        }
        if (std.ascii.eqlIgnoreCase(req.method, "OPTIONS")) {
            var res = Response.noContent(req.allocator);
            try res.setHeader("Cache-Control", "no-store");
            return res;
        }
        if (!std.ascii.eqlIgnoreCase(req.method, "GET") and !std.ascii.eqlIgnoreCase(req.method, "HEAD")) {
            var res = try Response.text(req.allocator, 405, "Method Not Allowed");
            try res.setHeader("Allow", "GET, HEAD, OPTIONS");
            return res;
        }

        // In poll mode (or when no background watcher is running), refresh fingerprint on demand
        if (self.watcher != null and self.watcher_thread == null) {
            if (self.io) |io| {
                const w = &self.watcher.?;
                // The scan updates the watcher's own state, and every open tab asks for one
                self.scan_mu.lock();
                var snap = w.scan(io) catch null;
                self.scan_mu.unlock();
                if (snap) |*s| {
                    defer s.deinit();
                    self.lock();
                    self.last.code = s.code;
                    self.last.css = s.css;
                    self.unlock();
                }
            }
        }

        const json = try self.latestJson(req.allocator, false);
        defer req.allocator.free(json);

        // If client explicitly requests EventSource stream in single-shot tests (without live socket)
        const wants_sse = !self.poll_only and if (req.header("accept")) |acc|
            std.mem.indexOf(u8, acc, "text/event-stream") != null
        else
            false;

        if (wants_sse) {
            const payload = try std.fmt.allocPrint(req.allocator, "retry: 1000\ndata: {s}\n\n", .{json});
            defer req.allocator.free(payload);
            var res = try Response.sse(req.allocator, payload);
            try res.setHeader("X-Accel-Buffering", "no");
            try res.setHeader("X-Content-Type-Options", "nosniff");
            return res;
        }

        var res = try Response.jsonRaw(req.allocator, 200, json);
        try res.setHeader("Cache-Control", "no-store");
        try res.setHeader("X-Content-Type-Options", "nosniff");
        return res;
    }

    /// Long-lived live SSE streaming handler invoked directly by `HttpServer` when a browser's
    /// `EventSource('/_lyn/hmr')` connects with `Accept: text/event-stream`!
    pub fn streamSse(self: *HmrHub, io: std.Io, http_req: *std.http.Server.Request) !void {
        var send_buf: [4096]u8 = undefined;
        var resp = try http_req.respondStreaming(&send_buf, .{
            .respond_options = .{
                .status = .ok,
                .keep_alive = false,
                .transfer_encoding = .none,
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/event-stream; charset=utf-8" },
                    .{ .name = "Cache-Control", .value = "no-store" },
                    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
                    .{ .name = "X-Accel-Buffering", .value = "no" },
                },
            },
        });

        var last_seen = self.seq.load(.acquire);
        const first_json = try self.latestJson(self.allocator, false);
        defer self.allocator.free(first_json);

        try resp.writer.print("retry: 1000\ndata: {s}\n\n", .{first_json});
        try resp.writer.flush();
        try resp.flush();

        var idle_ms: u64 = 0;
        const step_ms: u64 = 30;
        while (!self.stop_flag.load(.acquire)) {
            io.sleep(.fromMilliseconds(@intCast(step_ms)), .awake) catch break;
            idle_ms += step_ms;

            const cur_seq = self.seq.load(.acquire);
            if (cur_seq != last_seen) {
                last_seen = cur_seq;
                idle_ms = 0;
                const next_json = self.latestJson(self.allocator, true) catch break;
                defer self.allocator.free(next_json);
                resp.writer.print("data: {s}\n\n", .{next_json}) catch break;
                resp.writer.flush() catch break;
                resp.flush() catch break;
            } else if (idle_ms >= self.heartbeat_ms) {
                idle_ms = 0;
                resp.writer.writeAll(": ping\n\n") catch break;
                resp.writer.flush() catch break;
                resp.flush() catch break;
            }
        }
    }

    fn lock(self: *HmrHub) void {
        if (self.io) |io| self.mu.lockUncancelable(io);
    }

    fn unlock(self: *HmrHub) void {
        if (self.io) |io| self.mu.unlock(io);
    }
};

fn isSkippedDir(name: []const u8) bool {
    const skipped = [_][]const u8{ "node_modules", "vendor", ".git", "storage", ".lyn-cache", ".zig-cache", "zig-out" };
    for (skipped) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

fn pathHasSkippedDir(rel_path: []const u8) bool {
    var segs = std.mem.splitScalar(u8, rel_path, '/');
    while (segs.next()) |seg| {
        if (isSkippedDir(seg)) return true;
    }
    return false;
}

fn hasMatchingExt(name: []const u8, exts: []const []const u8) bool {
    for (exts) |e| {
        if (name.len >= e.len and std.ascii.eqlIgnoreCase(name[name.len - e.len ..], e)) return true;
    }
    return false;
}

fn hashFileContent(allocator: std.mem.Allocator, io: std.Io, path: []const u8) [16]u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch {
        return "unreadable000000".*;
    };
    defer allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const full_hex = std.fmt.bytesToHex(digest, .lower);
    return full_hex[0..16].*;
}

fn hashEntries(entries: [][]u8) [16]u8 {
    std.mem.sort([]u8, entries, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (entries, 0..) |e, idx| {
        if (idx > 0) hasher.update("\n");
        hasher.update(e);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const full_hex = std.fmt.bytesToHex(digest, .lower);
    return full_hex[0..16].*;
}

fn relativeDisplay(allocator: std.mem.Allocator, full: []const u8, base: []const u8) ![]u8 {
    if (base.len > 0 and std.mem.startsWith(u8, full, base)) {
        var rem = full[base.len..];
        while (rem.len > 0 and rem[0] == '/') rem = rem[1..];
        return allocator.dupe(u8, rem);
    }
    return allocator.dupe(u8, full);
}

var tmp_paths: std.ArrayList([]u8) = .empty;

/// Test helper: tmp_root ++ suffix (freed by `freeTmpPaths`).
fn pathJoinTmp(allocator: std.mem.Allocator, root: []const u8, suffix: []const u8) ![]const u8 {
    const p = try std.mem.concat(allocator, u8, &.{ root, suffix });
    try tmp_paths.append(allocator, p);
    return p;
}

fn freeTmpPaths(allocator: std.mem.Allocator) void {
    for (tmp_paths.items) |p| allocator.free(p);
    tmp_paths.deinit(allocator);
    tmp_paths = .empty;
}

test "HMR watcher detects .lynz code edits and .css-only edits separately with exact fingerprints" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Isolated temp project (a unique directory per run, so parallel CI jobs never share it)
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root_owned = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer allocator.free(tmp_root_owned);
    defer freeTmpPaths(allocator);
    const tmp_root = tmp_root_owned;

    try std.Io.Dir.cwd().createDirPath(io, try pathJoinTmp(allocator, tmp_root, "/ui/pages"));
    try std.Io.Dir.cwd().createDirPath(io, try pathJoinTmp(allocator, tmp_root, "/public"));
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try pathJoinTmp(allocator, tmp_root, "/ui/pages/index.lynz"),
        .data = "pub fn Index() lyn.Node { return (<h1>v1</h1>); }\n",
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try pathJoinTmp(allocator, tmp_root, "/public/app.css"),
        .data = "body{color:black}\n",
    });

    var hub = HmrHub.init(allocator, io);
    defer hub.deinit();
    hub.settle_ms = 0; // instant in unit test
    try hub.watchProject(io, tmp_root, "ui", "public");

    const init_code = hub.last.code;
    const init_css = hub.last.css;
    var snap = try hub.watcher.?.scan(io);
    defer snap.deinit();

    // 1. Edit CSS only -> css fingerprint changes, code fingerprint stays identical!
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try pathJoinTmp(allocator, tmp_root, "/public/app.css"),
        .data = "body{color:amber}\n",
    });
    try std.testing.expect(try hub.pollOnce(io, &snap));
    try std.testing.expectEqualSlices(u8, &init_code, &hub.last.code);
    try std.testing.expect(!std.mem.eql(u8, &init_css, &hub.last.css));
    try std.testing.expectEqual(@as(usize, 1), hub.last.changed.items.len);
    try std.testing.expectEqualStrings("public/app.css", hub.last.changed.items[0]);

    // 2. Edit .lynz code -> code fingerprint changes, css fingerprint stays identical!
    const css_after_step1 = hub.last.css;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try pathJoinTmp(allocator, tmp_root, "/ui/pages/index.lynz"),
        .data = "pub fn Index() lyn.Node { return (<h1>v2</h1>); }\n",
    });
    try std.testing.expect(try hub.pollOnce(io, &snap));
    try std.testing.expect(!std.mem.eql(u8, &init_code, &hub.last.code));
    try std.testing.expectEqualSlices(u8, &css_after_step1, &hub.last.css);
    try std.testing.expectEqualStrings("ui/pages/index.lynz", hub.last.changed.items[0]);

    // 3. JSON polling response matches runtime/hmr.js schema {"code":"...","css":"..."}
    var poll_req = try Request.init(allocator, "GET", "/_lyn/hmr");
    defer poll_req.deinit();
    poll_req.remote_ip = "127.0.0.1";
    var poll_res = try HmrHub.handleHttp(&hub, &poll_req);
    defer poll_res.deinit();
    try std.testing.expectEqual(@as(u16, 200), poll_res.status);
    try std.testing.expect(std.mem.indexOf(u8, poll_res.body, "\"code\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, poll_res.body, "\"css\":\"") != null);

    // 4. SSE Accept header returns retry: 1000 + default data: event matching EventSource.onmessage
    var sse_req = try Request.init(allocator, "GET", "/_lyn/hmr");
    defer sse_req.deinit();
    sse_req.remote_ip = "127.0.0.1";
    try sse_req.addHeader("Accept", "text/event-stream");
    var sse_res = try HmrHub.handleHttp(&hub, &sse_req);
    defer sse_res.deinit();
    try std.testing.expect(std.mem.startsWith(u8, sse_res.body, "retry: 1000\ndata: {"));

    // 5. Invalid .lynz triggers error state for browser overlay, and fixing clears it!
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try pathJoinTmp(allocator, tmp_root, "/ui/pages/index.lynz"),
        .data = "pub fn Index() lyn.Node { return (<div html={x}><span>bad</span></div>); }\n",
    });
    try std.testing.expect(try hub.pollOnce(io, &snap));
    const err_opt = try hub.currentErrorCopy(allocator);
    defer if (err_opt) |e| allocator.free(e);
    try std.testing.expect(err_opt != null);
    try std.testing.expect(std.mem.indexOf(u8, err_opt.?, "LYNZ002") != null);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try pathJoinTmp(allocator, tmp_root, "/ui/pages/index.lynz"),
        .data = "pub fn Index() lyn.Node { return (<div html={x}></div>); }\n",
    });
    try std.testing.expect(try hub.pollOnce(io, &snap));
    try std.testing.expect((try hub.currentErrorCopy(allocator)) == null);

    // 6. The other extension is source too, a new name is a change, and a name that only looks like one isn't
    for ([_]struct { []const u8, bool }{ .{ "/ui/Card.lzig", true }, .{ "/ui/Card.lzig.txt", false }, .{ "/ui/Card.lzig~", false } }) |c| {
        const before = hub.last.code;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try pathJoinTmp(allocator, tmp_root, c[0]), .data = "pub fn Card() lyn.Node { return (<b>x</b>); }\n" });
        try std.testing.expectEqual(c[1], try hub.pollOnce(io, &snap));
        try std.testing.expectEqual(c[1], !std.mem.eql(u8, &before, &hub.last.code));
    }
    const lzig = hub.last.code;
    try std.Io.Dir.cwd().rename(try pathJoinTmp(allocator, tmp_root, "/ui/Card.lzig"), std.Io.Dir.cwd(), try pathJoinTmp(allocator, tmp_root, "/ui/Card.lynz"), io);
    try std.testing.expect(try hub.pollOnce(io, &snap));
    try std.testing.expect(!std.mem.eql(u8, &lzig, &hub.last.code));
}

test "HMR endpoint is local-only (H-01)" {
    const allocator = std.testing.allocator;
    var hub = HmrHub.init(allocator, null);
    defer hub.deinit();
    var remote = try Request.init(allocator, "GET", "/_lyn/hmr");
    defer remote.deinit();
    remote.remote_ip = "203.0.113.5";
    var r1 = try HmrHub.handleHttp(&hub, &remote);
    defer r1.deinit();
    try std.testing.expectEqual(@as(u16, 403), r1.status);
    var rebind = try Request.init(allocator, "GET", "/_lyn/hmr");
    defer rebind.deinit();
    rebind.remote_ip = "127.0.0.1";
    try rebind.addHeader("Host", "evil.example");
    var r2 = try HmrHub.handleHttp(&hub, &rebind);
    defer r2.deinit();
    try std.testing.expectEqual(@as(u16, 403), r2.status);
    var local = try Request.init(allocator, "GET", "/_lyn/hmr");
    defer local.deinit();
    local.remote_ip = "127.0.0.1";
    try local.addHeader("Host", "localhost:8080");
    var r3 = try HmrHub.handleHttp(&hub, &local);
    defer r3.deinit();
    try std.testing.expectEqual(@as(u16, 200), r3.status);
}
