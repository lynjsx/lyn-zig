//! The Online Explorer of Studio's UI kit: components that a repository on GitHub shares, by default
//! `lynjsx/zig-components`.
//!
//! A repository lists them in a `registry.json`, or has a folder for each:
//!
//!     components/<Category>/<Name>/     (or components/<Name>/)
//!       component/<Name>.lynz           what is installed
//!       demo/Demo.lynz                  an example, with a component `Demo`
//!       docs/README.md, faq/FAQ.md, preview/<Name>.svg
//!
//! A branch moves, so what somebody looked at may not be what they install. Each call first asks which commit the branch
//! is at, and reads the files of that commit. `lyn-ui.lock.json` in the project's folder says what was installed:
//! repository, branch, commit, and the SHA-256 of what was read and of what was written. The same commit must give the
//! same bytes.
const std = @import("std");
const uikit = @import("uikit.zig");
const files = @import("../core/files.zig");
const client = @import("../http/client.zig");
const source_file = @import("../compiler/source_file.zig");
const sync = @import("../core/sync.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Kit = uikit.Kit;

pub const default_branch = "main";
pub const lock_file = "lyn-ui.lock.json";
/// The most that is read of one file: a component is a few KB
const max_bytes = 5 * 1024 * 1024;
/// How long a list is kept
const list_sec = 300;
/// How long a branch's commit is: a demo reads two files, which should be of the same one
const commit_sec = 60;

pub const Got = struct { status: u16, body: []const u8 };
pub const FetchFn = *const fn (ctx: ?*anyopaque, a: Allocator, io: std.Io, url: []const u8) anyerror!Got;

/// A page of GitHub. Its redirects aren't followed, so nobody else answers.
fn fetchFromGitHub(_: ?*anyopaque, a: Allocator, io: std.Io, url: []const u8) anyerror!Got {
    const res = try client.get(a, io, url, .{ .timeout_ms = 8_000, .max_response = max_bytes, .headers = &.{
        .{ .name = "User-Agent", .value = "lyn-studio" },
        .{ .name = "Accept", .value = "application/vnd.github+json" },
    } });
    return .{ .status = res.status, .body = res.body };
}

/// A file of a repository, at one commit.
pub const Preview = struct {
    file: []const u8,
    /// "lyn", "markdown" or "bundle"
    kind: []const u8,
    source: []const u8,
    bundle: Value,
    repo: []const u8,
    branch: []const u8,
    commit: []const u8,
    url: []const u8,
    sha256: []const u8,
};

pub const Installed = struct { path: []const u8, commit: []const u8, sha256: []const u8 };

pub const Item = struct {
    name: []const u8,
    version: []const u8 = "1.0.0",
    description: []const u8 = "",
    category: []const u8,
    author: []const u8 = "",
    website: ?[]const u8 = null,
    contributedAt: []const u8 = "",
    tags: []const []const u8 = &.{},
    file: []const u8 = "",
    demo: ?[]const u8 = null,
    docs: ?[]const u8 = null,
    faq: ?[]const u8 = null,
    image: ?[]const u8 = null,
    imageUrl: ?[]const u8 = null,
    kind: []const u8 = "lyn",
    installed: bool = false,
};

/// The components of a repository, as Studio's `ui/remote` gives them.
pub const List = struct {
    repo: []const u8,
    branch: []const u8,
    commit: ?[]const u8,
    /// "registry.json", "github-tree", or "github" for a repository or branch without anything
    source: []const u8,
    empty: bool,
    cached: bool = false,
    categories: []const []const u8,
    tags: []const []const u8,
    items: []Item,
};

pub const Remote = struct {
    allocator: Allocator,
    mu: sync.Mutex = .{},
    commits: std.StringHashMapUnmanaged(Known) = .empty,
    fetch: FetchFn = fetchFromGitHub,
    fetch_ctx: ?*anyopaque = null,

    const Known = struct { sha: []const u8, at: i64 };

    pub fn init(allocator: Allocator) Remote {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Remote) void {
        self.forget();
        self.commits.deinit(self.allocator);
    }

    fn forget(self: *Remote) void {
        var it = self.commits.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.sha);
        }
        self.commits.clearRetainingCapacity();
    }

    fn get(self: *Remote, k: Kit, url: []const u8) !Got {
        var tries: u32 = 0;
        while (true) {
            tries += 1;
            const got = self.fetch(self.fetch_ctx, k.a, k.io, url) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // (no network, or no answer in time: asking again at once doesn't help)
                return k.refusal.no(502, "Could not fetch {s}: {s}", .{ url, @errorName(err) });
            };
            // Another try or two when it is busy
            if (got.status < 502 or got.status > 504 or tries >= 3) return got;
            sync.sleepMs(150 * tries);
        }
    }

    fn json(k: Kit, text: []const u8) !Value {
        return std.json.parseFromSliceLeaky(Value, k.a, text, .{ .duplicate_field_behavior = .use_last }) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else .null;
        };
    }

    /// The commit that a branch is at; one that is given as the branch is itself. Null: there is no such branch, or
    /// nothing in the repository.
    fn commit(self: *Remote, k: Kit, repo: []const u8, branch: []const u8) !?[]const u8 {
        if (isCommit(branch)) return try std.ascii.allocLowerString(k.a, branch);
        const key = try std.fmt.allocPrint(k.a, "{s}@{s}", .{ repo, branch });
        const now = seconds(k.io);
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.commits.get(key)) |c| if (now - c.at < commit_sec) return try k.a.dupe(u8, c.sha);
        }
        const got = try self.get(k, try std.fmt.allocPrint(k.a, "https://api.github.com/repos/{s}/commits/{s}", .{ repo, branch }));
        switch (got.status) {
            404, 409, 422 => return null,
            301, 302, 307, 308 => return k.refusal.no(422, "{s} has moved on GitHub: use its current owner/name", .{repo}),
            403, 429 => return k.refusal.no(502, "GitHub answers no more questions of this computer for now (HTTP {d}): try again later", .{got.status}),
            else => {},
        }
        const sha = textOf(try json(k, got.body), "sha") orelse "";
        // (without it nobody could say later which code was installed)
        if (got.status != 200 or !isCommit(sha)) return k.refusal.no(502, "Could not resolve {s}@{s} to a commit (HTTP {d})", .{ repo, branch, got.status });
        const own = try std.ascii.allocLowerString(k.a, sha);
        self.mu.lock();
        defer self.mu.unlock();
        if (self.commits.count() > 100) self.forget();
        const kept = try self.allocator.dupe(u8, own);
        errdefer self.allocator.free(kept);
        const e = try self.commits.getOrPut(self.allocator, key);
        if (e.found_existing) self.allocator.free(e.value_ptr.sha) else {
            e.key_ptr.* = self.allocator.dupe(u8, key) catch |err| {
                self.commits.removeByPtr(e.key_ptr);
                return err;
            };
        }
        e.value_ptr.* = .{ .sha = kept, .at = now };
        return own;
    }

    /// The components of a repository. A list is kept for five minutes in the project's cache folder.
    pub fn list(self: *Remote, k: Kit, repo_given: []const u8, branch_given: []const u8, refresh: bool) !List {
        const repo, const branch = .{ try validRepo(k, repo_given), try validBranch(k, branch_given) };
        const cfg = try k.config();
        const name = try std.fmt.allocPrint(k.a, "{s}/remote-ui-{s}.json", .{ cfg.cache_dir, &sha256(try std.fmt.allocPrint(k.a, "{s}@{s}", .{ repo, branch })) });
        const kept = try k.path(name);
        const out: List = blk: {
            if (!refresh) if (try readKept(k, kept)) |l| break :blk l;
            const l = try self.readList(k, repo, branch);
            // (a folder that can't be written to is no reason to show nothing)
            files.replace(k.io, kept, try std.json.Stringify.valueAlloc(k.a, l, .{})) catch {};
            break :blk l;
        };
        for (out.items) |*i| i.installed = try k.isInstalled(&cfg, i.name);
        return out;
    }

    fn readKept(k: Kit, path: []const u8) !?List {
        const s = std.Io.Dir.cwd().statFile(k.io, path, .{ .follow_symlinks = false }) catch return null;
        const age = std.Io.Clock.real.now(k.io).nanoseconds - s.mtime.nanoseconds;
        if (s.kind != .file or age < 0 or age > list_sec * std.time.ns_per_s) return null;
        const text = files.read(k.a, k.io, path, max_bytes) catch return null;
        var l = std.json.parseFromSliceLeaky(List, k.a, text, .{ .ignore_unknown_fields = true }) catch return null;
        l.cached = true;
        return l;
    }

    fn readList(self: *Remote, k: Kit, repo: []const u8, branch: []const u8) !List {
        const at = try self.commit(k, repo, branch) orelse return listOf(k.a, repo, branch, null, "github", &.{});
        const registry = try self.get(k, try rawUrl(k.a, repo, at, "registry.json"));
        if (registry.status == 200) {
            const data = try json(k, registry.body);
            const entries: ?[]const Value = switch (data) {
                .array => |x| x.items,
                .object => |o| if (o.get("components")) |c| (if (c == .array) c.array.items else null) else null,
                else => null,
            };
            if (entries) |all| {
                var items: std.ArrayList(Item) = .empty;
                for (all) |e| if (try registered(k.a, e, repo, at)) |i| try items.append(k.a, i);
                return listOf(k.a, repo, branch, at, "registry.json", items.items);
            }
        }
        const got = try self.get(k, try std.fmt.allocPrint(k.a, "https://api.github.com/repos/{s}/git/trees/{s}?recursive=1", .{ repo, at }));
        switch (got.status) {
            200 => {},
            404, 409 => return listOf(k.a, repo, branch, at, "github", &.{}),
            else => return k.refusal.no(502, "Could not query GitHub repository {s} (HTTP {d})", .{ repo, got.status }),
        }
        const tree = try json(k, got.body);
        const nodes = if (tree == .object) tree.object.get("tree") orelse Value.null else Value.null;
        if (nodes != .array) return k.refusal.no(502, "GitHub's list of {s} can't be read", .{repo});
        var paths: std.ArrayList([]const u8) = .empty;
        for (nodes.array.items) |n| if (std.mem.eql(u8, textOf(n, "type") orelse "", "blob")) if (textOf(n, "path")) |p| try paths.append(k.a, p);
        return listOf(k.a, repo, branch, at, "github-tree", try inFolders(k.a, paths.items, repo, at));
    }

    /// A file of a repository, to look at. `branch` can be a commit.
    pub fn preview(self: *Remote, k: Kit, file_given: []const u8, repo_given: []const u8, branch_given: []const u8) !Preview {
        const repo, const branch = .{ try validRepo(k, repo_given), try validBranch(k, branch_given) };
        const file = std.mem.trimStart(u8, file_given, "/");
        if (!isComponent(file) and !(isPath(file) and std.mem.endsWith(u8, file, ".md"))) return k.refusal.no(422, "Invalid remote component file path: '{s}'", .{file});
        const at = try self.commit(k, repo, branch) orelse return k.refusal.no(404, "{s} has no branch or commit '{s}'", .{ repo, branch });
        const url = try rawUrl(k.a, repo, at, file);
        var got = try self.get(k, url);
        if (got.status >= 500) {
            // (the server for plain files is away: the API has them too)
            const other = try self.get(k, try std.fmt.allocPrint(k.a, "https://api.github.com/repos/{s}/contents/{s}?ref={s}", .{ repo, try segments(k.a, file), at }));
            if (other.status == 200) if (textOf(try json(k, other.body), "content")) |c| if (try decoded(k.a, c)) |text| {
                got = .{ .status = 200, .body = text };
            };
        }
        if (got.status != 200) return k.refusal.no(if (got.status == 404) 404 else 502, "Could not fetch {s} from {s} (HTTP {d})", .{ file, repo, got.status });
        if (!std.unicode.utf8ValidateSlice(got.body)) return k.refusal.no(422, "{s} from {s} isn't text", .{ file, repo });
        const is_bundle = std.mem.endsWith(u8, file, ".lyn-ui.json");
        const bundle: Value = if (is_bundle) try json(k, got.body) else .null;
        return .{
            .file = file,
            .kind = if (is_bundle) "bundle" else if (std.mem.endsWith(u8, file, ".md")) "markdown" else "lyn",
            .source = textOf(bundle, "source") orelse got.body,
            .bundle = if (bundle == .object) bundle else .null,
            .repo = repo,
            .branch = branch,
            .commit = at,
            .url = url,
            .sha256 = try k.a.dupe(u8, &sha256(got.body)),
        };
    }

    pub const What = struct { file: []const u8, repo: []const u8, branch: []const u8, commit: ?[]const u8 = null, force: bool = false };

    /// Installs a component of a repository. `commit`: that one, whatever the branch is at by now.
    pub fn install(self: *Remote, k: Kit, what: What) !Installed {
        const file = std.mem.trimStart(u8, what.file, "/");
        if (!isComponent(file)) return k.refusal.no(422, "Only .lynz, .lzig or .lyn-ui.json component files can be installed: '{s}'", .{file});
        const branch = try validBranch(k, what.branch);
        const found = try self.preview(k, file, what.repo, what.commit orelse branch);
        const lock = try k.path(lock_file);
        const before = try readLock(k, lock);
        var it = before.object.get("components").?.object.iterator();
        while (it.next()) |e| {
            const same = for ([_][2][]const u8{ .{ "repo", found.repo }, .{ "file", file }, .{ "commit", found.commit } }) |p| {
                if (!std.mem.eql(u8, textOf(e.value_ptr.*, p[0]) orelse "", p[1])) break false;
            } else true;
            if (same and !std.mem.eql(u8, textOf(e.value_ptr.*, "sourceSha256") orelse "", found.sha256)) {
                return k.refusal.no(409, "{s} from {s}@{s} doesn't match the sha256 in {s}: the download was changed on the way, nothing was installed", .{ file, found.repo, found.commit, lock_file });
            }
        }
        const rel = if (std.mem.eql(u8, found.kind, "bundle"))
            try k.installText(try std.json.Stringify.valueAlloc(k.a, found.bundle, .{}), what.force)
        else blk: {
            const stem = try k.a.dupe(u8, std.fs.path.stem(std.fs.path.basenamePosix(file)));
            if (!uikit.isName(stem)) return k.refusal.no(422, "Invalid component filename: '{s}'", .{file});
            stem[0] = std.ascii.toUpper(stem[0]);
            break :blk try k.installSource(stem, found.source, what.force);
        };
        const written = files.read(k.a, k.io, try k.path(rel), max_bytes) catch |err| return k.refusal.no(500, "{s} can't be read: {s}", .{ rel, @errorName(err) });
        const own = try k.a.dupe(u8, &sha256(written));
        var entry: std.json.ObjectMap = .empty;
        for ([_][2][]const u8{
            .{ "repo", found.repo },           .{ "branch", branch }, .{ "commit", found.commit },                     .{ "file", file }, .{ "url", found.url },
            .{ "sourceSha256", found.sha256 }, .{ "sha256", own },    .{ "installedAt", try iso(k.a, seconds(k.io)) },
        }) |p| try entry.put(k.a, p[0], .{ .string = p[1] });
        record(k, lock, rel, .{ .object = entry }) catch |err| return switch (err) {
            error.Refused, error.OutOfMemory => |e| e,
            else => k.refusal.no(500, "Installed {s}, but could not write {s}: {s}", .{ rel, lock_file, @errorName(err) }),
        };
        return .{ .path = rel, .commit = found.commit, .sha256 = own };
    }
};

fn listOf(a: Allocator, repo: []const u8, branch: []const u8, at: ?[]const u8, source: []const u8, items: []Item) !List {
    var categories: std.ArrayList([]const u8) = .empty;
    var tags: std.ArrayList([]const u8) = .empty;
    for (items) |i| {
        try addOnce(a, &categories, i.category);
        for (i.tags) |t| try addOnce(a, &tags, try std.ascii.allocLowerString(a, std.mem.trim(u8, t, " ")));
    }
    for ([_][][]const u8{ categories.items, tags.items }) |l| std.mem.sort([]const u8, l, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.f);
    return .{ .repo = repo, .branch = branch, .commit = at, .source = source, .empty = items.len == 0, .categories = categories.items, .tags = tags.items, .items = items };
}

fn addOnce(a: Allocator, out: *std.ArrayList([]const u8), text: []const u8) !void {
    if (text.len == 0) return;
    for (out.items) |o| if (std.mem.eql(u8, o, text)) return;
    try out.append(a, text);
}

/// The lock file, or a new one. One that can't be read is never written over: it says what was installed.
fn readLock(k: Kit, path: []const u8) !Value {
    var fresh: std.json.ObjectMap = .empty;
    try fresh.put(k.a, "lockfileVersion", .{ .integer = 1 });
    try fresh.put(k.a, "components", .{ .object = .empty });
    if (files.kindOf(k.io, path) == null) return .{ .object = fresh };
    const text = files.read(k.a, k.io, path, max_bytes) catch "";
    var lock = try Remote.json(k, text);
    if (lock == .object) if (lock.object.getPtr("components")) |c| {
        if (c.* == .array and c.array.items.len == 0) c.* = .{ .object = .empty };
        if (c.* == .object) return lock;
    };
    return k.refusal.no(409, "{s} is not a Lyn UI lock file", .{lock_file});
}

var one_at_a_time: sync.Mutex = .{};

/// Adds an entry to the lock file as it is now: another install may have added its own since this one began.
fn record(k: Kit, path: []const u8, key: []const u8, entry: Value) !void {
    one_at_a_time.lock();
    defer one_at_a_time.unlock();
    var lock = try readLock(k, path);
    const all = &lock.object.getPtr("components").?.object;
    try all.put(k.a, key, entry);
    const Sorter = struct {
        keys: []const []const u8,
        pub fn lessThan(self: @This(), x: usize, y: usize) bool {
            return std.mem.lessThan(u8, self.keys[x], self.keys[y]);
        }
    };
    all.sort(Sorter{ .keys = all.keys() });
    try files.replace(k.io, path, try std.fmt.allocPrint(k.a, "{s}\n", .{try std.json.Stringify.valueAlloc(k.a, lock, .{ .whitespace = .indent_4 })}));
}

fn textOf(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const t = v.object.get(key) orelse return null;
    return if (t == .string) t.string else null;
}

/// Text, or a number as text. Anything else is as if it weren't there.
fn said(a: Allocator, v: Value, key: []const u8) !?[]const u8 {
    if (v != .object) return null;
    return switch (v.object.get(key) orelse return null) {
        .string, .number_string => |s| s,
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        else => null,
    };
}

fn pathAt(a: Allocator, v: Value, key: []const u8, comptime ok: fn ([]const u8) bool) !?[]const u8 {
    const p = std.mem.trimStart(u8, try said(a, v, key) orelse return null, "/");
    return if (ok(p)) p else null;
}

/// An item of a `registry.json`. Null for one without a component's file.
fn registered(a: Allocator, e: Value, repo: []const u8, at: []const u8) !?Item {
    const file = try pathAt(a, e, "file", isComponent) orelse return null;
    const by: Value = if (e.object.get("contributor")) |c| c else .null;
    var tags: std.ArrayList([]const u8) = .empty;
    if (e.object.get("tags")) |t| if (t == .array) for (t.array.items) |x| if (x == .string and x.string.len > 0) try tags.append(a, x.string);
    const website = try said(a, by, "website") orelse try said(a, e, "website") orelse "";
    const image = try pathAt(a, e, "image", isImage);
    return .{
        .name = try said(a, e, "name") orelse stemOf(file),
        .version = try said(a, e, "version") orelse "1.0.0",
        .description = try said(a, e, "description") orelse "",
        .category = try said(a, e, "category") orelse "General",
        .author = try said(a, by, "name") orelse try said(a, e, "author") orelse ownerOf(repo),
        .website = if (isWeb(website)) website else null,
        .contributedAt = try said(a, by, "date") orelse try said(a, e, "contributedAt") orelse try said(a, e, "date") orelse "",
        .tags = tags.items,
        .file = file,
        .demo = try pathAt(a, e, "demo", isAsset),
        .docs = try pathAt(a, e, "docs", isAsset),
        .faq = try pathAt(a, e, "faq", isAsset),
        .image = image,
        .imageUrl = if (image) |i| try rawUrl(a, repo, at, i) else null,
        .kind = kindOfFile(file),
    };
}

/// The components of a repository without a `registry.json`, by the folders its files are in.
fn inFolders(a: Allocator, paths: []const []const u8, repo: []const u8, at: []const u8) ![]Item {
    const site = try std.fmt.allocPrint(a, "https://github.com/{s}", .{ownerOf(repo)});
    var found: std.StringArrayHashMapUnmanaged(Item) = .empty;
    var alone: std.ArrayList(Item) = .empty;
    for (paths) |path| {
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |p| try parts.append(a, p);
        const p = parts.items;
        // components/<Category>/<Name>/<section>/..., components/<Name>/<section>/... or <Name>/<section>/...
        const in = p.len > 0 and std.mem.eql(u8, p[0], "components");
        const at_name: ?usize = if (in and p.len >= 5 and plain(p[1]) and plain(p[2]) and isSection(p[3])) 2 else if (in and p.len >= 4 and plain(p[1]) and isSection(p[2])) 1 else if (!in and p.len >= 3 and plain(p[0]) and isSection(p[1])) 0 else null;
        const n = at_name orelse {
            if (!isComponent(path)) continue;
            const category = if (p.len >= 2) try words(a, p[p.len - 2]) else "General";
            try alone.append(a, .{
                .name = stemOf(path),
                .description = try std.fmt.allocPrint(a, "Component from {s} ({s})", .{ repo, path }),
                .author = ownerOf(repo),
                .website = site,
                .tags = try a.dupe([]const u8, &.{ try std.ascii.allocLowerString(a, category), kindOfFile(path) }),
                .category = category,
                .file = path,
                .kind = kindOfFile(path),
            });
            continue;
        };
        const category = if (n == 2) try words(a, p[1]) else "Components";
        const e = try found.getOrPut(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ category, p[n] }));
        if (!e.found_existing) e.value_ptr.* = .{ .name = p[n], .category = category };
        const item = e.value_ptr;
        const what = p[n + 1];
        if (std.mem.eql(u8, what, "component")) {
            if (isComponent(path) and item.file.len == 0) item.file = path;
        } else if (std.mem.eql(u8, what, "preview")) {
            if (isImage(path) and item.image == null) {
                item.image = path;
                item.imageUrl = try rawUrl(a, repo, at, path);
            }
        } else if (isAsset(path)) {
            const slot = if (std.mem.eql(u8, what, "demo")) &item.demo else if (std.mem.eql(u8, what, "docs")) &item.docs else &item.faq;
            if (slot.* == null) slot.* = path;
        }
    }
    var out: std.ArrayList(Item) = .empty;
    for (found.values()) |i| if (i.file.len > 0) {
        var item = i;
        item.description = try std.fmt.allocPrint(a, "Component package from {s}", .{repo});
        item.author = ownerOf(repo);
        item.website = site;
        item.kind = kindOfFile(i.file);
        var tags: std.ArrayList([]const u8) = .empty;
        try tags.appendSlice(a, &.{ try std.ascii.allocLowerString(a, i.category), item.kind });
        for ([_][]const u8{ "demo", "docs", "faq" }, [_]?[]const u8{ i.demo, i.docs, i.faq }) |t, there| if (there != null) try tags.append(a, t);
        item.tags = tags.items;
        try out.append(a, item);
    };
    try out.appendSlice(a, alone.items);
    return out.items;
}

fn isSection(s: []const u8) bool {
    for ([_][]const u8{ "component", "demo", "docs", "faq", "preview" }) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

fn plain(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return s.len > 0;
}

/// `data-tables` as `Data Tables`.
fn words(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, "-_");
    while (it.next()) |w| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.append(a, std.ascii.toUpper(w[0]));
        try out.appendSlice(a, w[1..]);
    }
    return out.items;
}

fn ownerOf(repo: []const u8) []const u8 {
    return repo[0 .. std.mem.indexOfScalar(u8, repo, '/') orelse repo.len];
}

fn stemOf(file: []const u8) []const u8 {
    const base = std.fs.path.basenamePosix(file);
    for ([_][]const u8{".lyn-ui.json"} ++ source_file.endings) |end| if (std.mem.endsWith(u8, base, end)) return base[0 .. base.len - end.len];
    return base;
}

fn kindOfFile(file: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, file, ".lyn-ui.json")) "bundle" else "lyn";
}

fn validRepo(k: Kit, given: []const u8) ![]const u8 {
    const repo = std.mem.trim(u8, given, " \t\r\n");
    var parts = std.mem.splitScalar(u8, repo, '/');
    var n: usize = 0;
    var ok = repo.len <= 200;
    while (parts.next()) |p| : (n += 1) {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) ok = false;
        for (p) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_.-", c) == null) {
            ok = false;
        };
    }
    if (!ok or n != 2) return k.refusal.no(422, "Invalid GitHub repository format '{s}' (expected owner/repo)", .{repo});
    return repo;
}

fn validBranch(k: Kit, given: []const u8) ![]const u8 {
    const b = std.mem.trim(u8, given, " \t\r\n");
    var ok = b.len > 0 and b.len <= 250 and std.mem.indexOf(u8, b, "..") == null and b[0] != '/' and b[b.len - 1] != '/';
    for (b) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_./-", c) == null) {
        ok = false;
    };
    if (!ok) return k.refusal.no(422, "Invalid branch name: '{s}'", .{b});
    return b;
}

pub fn isCommit(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isPath(f: []const u8) bool {
    if (f.len == 0 or f.len > 500 or f[0] == '/' or std.mem.indexOf(u8, f, "..") != null) return false;
    for (f) |c| if (c < 0x20 or c == 0x7f or c == '\\') return false;
    return true;
}

fn isComponent(f: []const u8) bool {
    return isPath(f) and (source_file.is(f) or std.mem.endsWith(u8, f, ".lyn-ui.json"));
}

fn isAsset(f: []const u8) bool {
    return isComponent(f) or (isPath(f) and std.mem.endsWith(u8, f, ".md"));
}

fn isImage(f: []const u8) bool {
    if (!isPath(f)) return false;
    for ([_][]const u8{ ".svg", ".png", ".jpg", ".jpeg", ".webp" }) |e| if (std.ascii.endsWithIgnoreCase(f, e)) return true;
    return false;
}

/// An address that a link may lead to: anyone can contribute to the repository.
fn isWeb(url: []const u8) bool {
    const rest = for ([_][]const u8{ "https://", "http://" }) |s| {
        if (std.mem.startsWith(u8, url, s)) break url[s.len..];
    } else return false;
    if (rest.len == 0 or (!std.ascii.isAlphanumeric(rest[0]) and rest[0] < 0x80)) return false;
    for (url) |c| if (c <= 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "<>\"'`\\", c) != null) return false;
    return true;
}

/// A file's path in an address. Its name is encoded: a `?` or `#` in one would end the path, and another file be read.
fn segments(a: Allocator, file: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (file) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~/", c) != null) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

fn rawUrl(a: Allocator, repo: []const u8, at: []const u8, file: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "https://raw.githubusercontent.com/{s}/{s}/{s}", .{ repo, at, try segments(a, file) });
}

fn decoded(a: Allocator, base64: []const u8) !?[]const u8 {
    const dec = std.base64.standard.decoderWithIgnore("\r\n ");
    const out = try a.alloc(u8, dec.calcSizeUpperBound(base64.len));
    return out[0 .. dec.decode(out, base64) catch return null];
}

pub fn sha256(text: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

fn seconds(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

/// 2026-12-22T10:11:12Z
fn iso(a: Allocator, unix: i64) ![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, unix)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ yd.year, md.month.numeric(), @as(u32, md.day_index) + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() });
}

const T = std.testing;

/// GitHub as the tests have it: what it answers for each address. Anything else is a 404.
pub const FakeGitHub = struct {
    pages: []const Page,
    asked: std.atomic.Value(usize) = .init(0),

    pub const Page = struct { []const u8, u16, []const u8 };

    pub fn fetch(ctx: ?*anyopaque, a: Allocator, _: std.Io, url: []const u8) anyerror!Got {
        const self: *FakeGitHub = @ptrCast(@alignCast(ctx.?));
        _ = self.asked.fetchAdd(1, .monotonic);
        for (self.pages) |p| if (std.mem.endsWith(u8, url, p[0])) {
            if (p[1] == 0) return error.ConnectionRefused;
            return .{ .status = p[1], .body = try a.dupe(u8, p[2]) };
        };
        return .{ .status = 404, .body = "404: Not Found" };
    }

    pub fn attach(self: *FakeGitHub, r: *Remote) void {
        r.fetch = fetch;
        r.fetch_ctx = self;
    }
};

pub const test_sha = "0123456789abcdef0123456789abcdef01234567";
const card = "const lyn = @import(\"lyn\");\n\npub fn Card(title: []const u8) lyn.Node {\n    return (<article>{title}</article>);\n}\n";

test "a repository's components from its registry.json, kept for a while" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    var r = Remote.init(T.allocator);
    defer r.deinit();
    var hub: FakeGitHub = .{ .pages = &.{
        .{ "/repos/lynjsx/zig-components/commits/main", 200, "{\"sha\":\"" ++ test_sha ++ "\"}" },
        .{
            "/registry.json", 200,
            \\{"components":[
            \\  {"name":"Card","file":"/components/Cards/Card/component/Card.lynz","version":2,"category":"Cards","tags":["Card","x",7],"demo":"a/Demo.lynz","docs":"../x.md","image":"a/C ard?.svg","contributor":{"name":"Zoë","website":"javascript:alert(1)","date":"2026-12-01"}},
            \\  {"name":"B","file":"B.lyn-ui.json","website":"https://example.com/a","author":"b"},
            \\  {"name":"bad","file":"../../etc/passwd.lynz"}, {"file":"x.sh"}, 7, null
            \\]}
        },
    } };
    hub.attach(&r);
    const l = try r.list(kit, " lynjsx/zig-components ", "main", false);
    try T.expectEqualStrings("registry.json", l.source);
    try T.expectEqualStrings(test_sha, l.commit.?);
    try T.expectEqual(@as(usize, 2), l.items.len);
    try T.expect(!l.cached and !l.empty);
    const c = l.items[0];
    try T.expectEqualStrings("2", c.version);
    try T.expectEqualStrings("Zoë", c.author);
    try T.expectEqual(null, c.website);
    try T.expectEqual(null, c.docs);
    try T.expectEqual(@as(usize, 2), c.tags.len);
    try T.expect(std.mem.endsWith(u8, c.imageUrl.?, "/" ++ test_sha ++ "/a/C%20ard%3F.svg"));
    try T.expect(!c.installed);
    try T.expectEqualStrings("https://example.com/a", l.items[1].website.?);
    try T.expectEqualStrings("bundle", l.items[1].kind);
    try T.expectEqual(@as(usize, 2), l.tags.len);
    // The second time without asking, and with what is installed by now
    const asked = hub.asked.load(.monotonic);
    _ = try kit.installSource("Card", card, false);
    const again = try r.list(kit, "lynjsx/zig-components", "main", false);
    try T.expect(again.cached and again.items[0].installed);
    try T.expectEqual(asked, hub.asked.load(.monotonic));
    try T.expect(!(try r.list(kit, "lynjsx/zig-components", "main", true)).cached);
}

test "a repository without a list has its components in folders" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    var r = Remote.init(T.allocator);
    defer r.deinit();
    var hub: FakeGitHub = .{ .pages = &.{
        .{ "/commits/main", 200, "{\"sha\":\"" ++ test_sha ++ "\"}" },
        .{
            "?recursive=1", 200,
            \\{"tree":[
            \\ {"type":"blob","path":"components/data-tables/Grid/component/Grid.lynz"}, {"type":"blob","path":"components/data-tables/Grid/demo/Demo.lynz"},
            \\ {"type":"blob","path":"components/data-tables/Grid/docs/README.md"}, {"type":"blob","path":"components/data-tables/Grid/faq/FAQ.md"}, {"type":"blob","path":"components/data-tables/Grid/preview/Grid.PNG"},
            \\ {"type":"blob","path":"components/Bell/component/Bell.lyn-ui.json"}, {"type":"blob","path":"Hat/component/Hat.lzig"}, {"type":"blob","path":"Hat/component/Other.lynz"},
            \\ {"type":"blob","path":"components/Empty/demo/Demo.lynz"}, {"type":"tree","path":"Tree.lynz"}, {"type":"blob","path":"loose/One.lynz"}, {"type":"blob","path":"Top.lzig"}, {"type":"blob","path":"README.md"}, 7,
            \\ {"type":"blob","path":"components/a.b/component/Dot.lynz"}, {"type":"blob","path":"components/Set/Deep/extra/Far.lynz"}, {"type":"blob","path":"lib/parts/Bolt.lynz"}
            \\]}
        },
    } };
    hub.attach(&r);
    const l = try r.list(kit, "acme/ui", "main", false);
    try T.expectEqualStrings("github-tree", l.source);
    try T.expectEqual(@as(usize, 8), l.items.len);
    const g = l.items[0];
    try T.expectEqualStrings("Grid", g.name);
    try T.expectEqualStrings("Data Tables", g.category);
    try T.expectEqualStrings("https://github.com/acme", g.website.?);
    try T.expectEqual(@as(usize, 5), g.tags.len);
    try T.expect(g.demo != null and g.docs != null and g.faq != null and g.image != null and g.imageUrl != null);
    try T.expectEqualStrings("bundle", l.items[1].kind);
    try T.expectEqualStrings("Hat/component/Hat.lzig", l.items[2].file);
    try T.expectEqualStrings("Loose", l.items[3].category);
    try T.expectEqualStrings("General", l.items[4].category);
    try T.expectEqualStrings("Top", l.items[4].name);
    // Folders that aren't named that way: each file is a component of its own
    for (l.items[5..], [_][2][]const u8{ .{ "Dot", "Component" }, .{ "Far", "Extra" }, .{ "Bolt", "Parts" } }) |x, want| {
        try T.expectEqualStrings(want[0], x.name);
        try T.expectEqualStrings(want[1], x.category);
        try T.expect(x.demo == null and x.file.len > 0);
    }
}

test "GitHub away, busy, or saying nonsense: a text, and nothing is written" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    const at: FakeGitHub.Page = .{ "/commits/main", 200, "{\"sha\":\"" ++ test_sha ++ "\"}" };
    const Case = struct { pages: []const FakeGitHub.Page, status: u16, words: []const u8 };
    for ([_]Case{
        .{ .pages = &.{.{ "/commits/main", 0, "" }}, .status = 502, .words = "ConnectionRefused" },
        .{ .pages = &.{.{ "/commits/main", 403, "{\"message\":\"API rate limit exceeded\"}" }}, .status = 502, .words = "try again later" },
        .{ .pages = &.{.{ "/commits/main", 503, "" }}, .status = 502, .words = "HTTP 503" },
        .{ .pages = &.{.{ "/commits/main", 301, "" }}, .status = 422, .words = "moved" },
        .{ .pages = &.{.{ "/commits/main", 200, "<html>" }}, .status = 502, .words = "commit" },
        .{ .pages = &.{.{ "/commits/main", 200, "{\"sha\":\"../../x\"}" }}, .status = 502, .words = "commit" },
        .{ .pages = &.{ at, .{ "?recursive=1", 200, "nope" } }, .status = 502, .words = "can't be read" },
        .{ .pages = &.{ at, .{ "?recursive=1", 200, "{\"tree\":7}" } }, .status = 502, .words = "can't be read" },
        .{ .pages = &.{ at, .{ "?recursive=1", 500, "" } }, .status = 502, .words = "HTTP 500" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.words});
        var r = Remote.init(T.allocator);
        defer r.deinit();
        var hub: FakeGitHub = .{ .pages = c.pages };
        hub.attach(&r);
        try box.expectRefused(c.status, c.words, r.list(kit, "acme/ui", "main", false));
    }
    var r = Remote.init(T.allocator);
    defer r.deinit();
    var hub: FakeGitHub = .{ .pages = &.{} };
    hub.attach(&r);
    // No such repository, or nothing in it
    const none = try r.list(kit, "acme/ui", "main", false);
    try T.expect(none.empty and none.commit == null);
    var bare: FakeGitHub = .{ .pages = &.{ at, .{ "/registry.json", 200, "nonsense" } } };
    bare.attach(&r);
    try T.expect((try r.list(kit, "acme/ui", "main", true)).empty);
    try box.expectRefused(404, "no branch", blk: {
        hub.attach(&r);
        break :blk r.preview(kit, "A.lynz", "acme/ui", "other");
    });
    for ([_][]const u8{ "acme", "acme/ui/x", "../ui", "acme/", "a b/c", "acme/ui?x", "" }) |bad| try box.expectRefused(422, "repository", r.list(kit, bad, "main", false));
    for ([_][]const u8{ "", "a..b", "a b", "x?y", "/x", "a\x00" }) |bad| try box.expectRefused(422, "branch", r.list(kit, "acme/ui", bad, false));
    for ([_][]const u8{ "", "a.sh", "../A.lynz", "a\\A.lynz", "a\n.lynz" }) |bad| try box.expectRefused(422, "file path", r.preview(kit, bad, "acme/ui", "main"));
}

test "an install is of one commit, and the lock file says which" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    var r = Remote.init(T.allocator);
    defer r.deinit();
    const api_text = "eyJzY2hlbWEiOiJseW4tdWkvdjEiLCJuYW1lIjoiVGlsZSIsInNvdXJjZSI6ImNvbnN0IGx5biA9\nIEBpbXBvcnQoXCJseW5cIik7XG5wdWIgZm4gVGlsZSgpIGx5bi5Ob2RlIHsgcmV0dXJuICg8Yj54PC9iPik7IH1cbiJ9\n";
    var hub: FakeGitHub = .{ .pages = &.{
        .{ "/commits/main", 200, "{\"sha\":\"" ++ test_sha ++ "\"}" },
        .{ test_sha ++ "/ui/card.lynz", 200, card },
        .{ test_sha ++ "/Broken.lynz", 200, "const lyn = @import(\"lyn\");\npub fn Broken() lyn.Node { return (<p>); }" },
        .{ test_sha ++ "/Bin.lynz", 200, "\xff\xfe" },
        .{ test_sha ++ "/a-b.lynz", 200, card },
        .{ test_sha ++ "/README.md", 200, "# Hi" },
    } };
    hub.attach(&r);
    const md = try r.preview(kit, "README.md", "acme/ui", "main");
    try T.expectEqualStrings("markdown", md.kind);
    try box.expectRefused(422, "Only", r.install(kit, .{ .file = "README.md", .repo = "acme/ui", .branch = "main" }));
    try box.expectRefused(422, "compile", r.install(kit, .{ .file = "Broken.lynz", .repo = "acme/ui", .branch = "main" }));
    try box.expectRefused(422, "text", r.install(kit, .{ .file = "Bin.lynz", .repo = "acme/ui", .branch = "main" }));
    try box.expectRefused(422, "filename", r.install(kit, .{ .file = "a-b.lynz", .repo = "acme/ui", .branch = "main" }));
    try T.expectEqual(null, files.kindOf(T.io, try kit.path(lock_file)));

    const one = try r.install(kit, .{ .file = "/ui/card.lynz", .repo = "acme/ui", .branch = "main" });
    try T.expectEqualStrings("ui/components/Card.lynz", one.path);
    try T.expectEqualStrings(card, try box.read("ui/components/Card.lynz"));
    try T.expectEqualStrings(&sha256(card), one.sha256);
    const lock = try std.json.parseFromSliceLeaky(Value, kit.a, try box.read(lock_file), .{});
    const e = lock.object.get("components").?.object.get("ui/components/Card.lynz").?.object;
    try T.expectEqualStrings(test_sha, e.get("commit").?.string);
    try T.expectEqualStrings("main", e.get("branch").?.string);
    try T.expectEqual(@as(usize, 20), e.get("installedAt").?.string.len);
    // Twice: only when it is asked for
    try box.expectRefused(409, "already there", r.install(kit, .{ .file = "ui/card.lynz", .repo = "acme/ui", .branch = "main" }));
    _ = try r.install(kit, .{ .file = "ui/card.lynz", .repo = "acme/ui", .branch = "gone", .commit = test_sha, .force = true });
    // The same commit with other bytes
    var changed: FakeGitHub = .{ .pages = &.{.{ "/ui/card.lynz", 200, card ++ "// and more\n" }} };
    changed.attach(&r);
    try box.expectRefused(409, "sha256", r.install(kit, .{ .file = "ui/card.lynz", .repo = "acme/ui", .branch = "main", .commit = test_sha, .force = true }));
    // The file server is away, and the API has the bundle
    const body = try std.fmt.allocPrint(kit.a, "{{\"content\":{s}}}", .{try std.json.Stringify.valueAlloc(kit.a, @as([]const u8, api_text), .{})});
    var away: FakeGitHub = .{ .pages = &.{ .{ "raw.githubusercontent.com/acme/ui/" ++ test_sha ++ "/Tile.lyn-ui.json", 503, "" }, .{ "/contents/Tile.lyn-ui.json?ref=" ++ test_sha, 200, body } } };
    away.attach(&r);
    const tile = try r.install(kit, .{ .file = "Tile.lyn-ui.json", .repo = "acme/ui", .branch = "main", .commit = test_sha });
    try T.expectEqualStrings("ui/components/Tile.lynz", tile.path);
    // A repository may use the other extension: the file gets the project's
    var lzig: FakeGitHub = .{ .pages = &.{.{ test_sha ++ "/Sign.lzig", 200, "const lyn = @import(\"lyn\");\npub fn Sign() lyn.Node { return (<b>x</b>); }" }} };
    lzig.attach(&r);
    try T.expectEqualStrings("ui/components/Sign.lynz", (try r.install(kit, .{ .file = "Sign.lzig", .repo = "acme/ui", .branch = "main", .commit = test_sha })).path);
    // A lock file of somebody else is left alone
    away.attach(&r);
    try box.put(lock_file, "not mine");
    try box.expectRefused(409, "lock file", r.install(kit, .{ .file = "Tile.lyn-ui.json", .repo = "acme/ui", .branch = "main", .commit = test_sha, .force = true }));
    try T.expectEqualStrings("not mine", try box.read(lock_file));
}

test "several installs at once all end up in the lock file" {
    var box: uikit.Sandbox = undefined;
    const kit = try box.init();
    defer box.deinit();
    const Worker = struct {
        fn run(dir: []const u8, n: usize) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var refusal: uikit.Refusal = .{ .a = a };
            const k: Kit = .{ .a = a, .io = T.io, .dir = dir, .refusal = &refusal };
            const key = std.fmt.allocPrint(a, "ui/components/C{d}.lynz", .{n}) catch return;
            record(k, k.path(lock_file) catch return, key, .{ .object = .empty }) catch return;
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Worker.run, .{ kit.dir, i });
    for (threads) |t| t.join();
    const lock = try std.json.parseFromSliceLeaky(Value, kit.a, try box.read(lock_file), .{});
    try T.expectEqual(@as(usize, 8), lock.object.get("components").?.object.count());
}
