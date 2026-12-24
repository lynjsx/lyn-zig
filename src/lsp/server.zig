//! Zero-dependency LSP 3.17 JSON-RPC 2.0 Language Server (`lynz lsp`).
//! Works with VS Code, Neovim, Zed, Helix, and JetBrains editors over stdio.
//! Supports: `initialize`, `didOpen`/`didChange`/`didSave`/`didClose` (real-time diagnostics),
//! `hover`, `completion`, `documentSymbol`, `shutdown`, and `exit`.
//!
//! Diagnostics are Lyn's (the `.lynz` compiler's, and for a page of a project the translation `lynz check`
//! makes) and Zig's: the Zig a page becomes goes to `zig ast-check` (syntax, undeclared names, unused locals) on
//! every change, and on open and save, when that is clean, a background `zig build check` of the project's app
//! adds the type errors (see host_check.zig).
const std = @import("std");
const build_options = @import("lyn_build_options");
const compiler = @import("../compiler/compiler.zig");
const project = @import("../compiler/project.zig");
const host = @import("host_check.zig");
const sync = @import("../core/sync.zig");

/// The general hover text.
const hover_general =
    \\{"contents":{"kind":"markdown","value":"**Lyn-Zig (`.lynz`)**\n\nReactive primitives: `lyn.state()`, `lyn.context()`, `lyn.live()`, `lyn.liveChannel()`, `lyn.liveJob()`, `lyn.call()`, `lyn.fetch()`.\nDirectives: `//lyn:route`, `//lyn:auth`, `//lyn:permission`, `//lyn:admin`, `//lyn:field`, `//lyn:service`, `//lyn:ratelimit`, `//lyn:middleware`."}}
;

/// The byte offset of an LSP position (0-based line, and a character counted in UTF-16 code units) in text, or null.
fn offsetOf(text: []const u8, line: usize, character: usize) ?usize {
    var at: usize = 0;
    var l: usize = 0;
    while (l < line) : (l += 1) {
        at = (std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return null) + 1;
    }
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
    var units: usize = 0;
    var i = at;
    while (i < end and units < character) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        units += if (n == 4) 2 else 1;
        i += n;
    }
    return @min(i, end);
}

const hover_call =
    \\`var saved = lyn.call(save, .{ draft }, .{ .lazy = true });`
    \\
    \\Calls a server function from the browser and keeps `saved.data`, `saved.loading`, `saved.err`, `saved.status` and `saved.code`. It runs when the page loads, or with `.lazy = true` when an event handler calls `saved.run()`.
;

/// Whether offset is on a `lyn.call` (the name, up to its `(`) in text.
fn onLynCall(text: []const u8, offset: usize) bool {
    const needle = "lyn.call";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, needle)) |at| : (from = at + 1) {
        const end = at + needle.len;
        const before_ok = at == 0 or !(std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '_' or text[at - 1] == '.');
        const after_ok = end == text.len or !(std.ascii.isAlphanumeric(text[end]) or text[end] == '_');
        if (before_ok and after_ok and offset >= at and offset <= end) return true;
    }
    return false;
}

fn stringField(v: std.json.Value, name: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const field = v.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

fn documentUri(message: std.json.ObjectMap) ?[]const u8 {
    const params = message.get("params") orelse return null;
    if (params != .object) return null;
    return stringField(params.object.get("textDocument") orelse return null, "uri");
}

/// A semantic check to run: a copy of the page as it was saved, and Lyn's and `zig ast-check`'s diagnostics of it
const SemanticJob = struct {
    arena: std.heap.ArenaAllocator,
    uri: []const u8,
    text: []const u8,
    generation: u64,
    fast: []const host.Diag,

    fn destroy(job: *SemanticJob) void {
        var ar = job.arena;
        ar.deinit();
    }
};

/// The publishDiagnostics notification of `diags` for `uri`.
fn renderDiagnostics(allocator: std.mem.Allocator, uri: []const u8, diags: []const host.Diag) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(allocator);
    errdefer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("method");
    try jw.write("textDocument/publishDiagnostics");
    try jw.objectField("params");
    try jw.beginObject();
    try jw.objectField("uri");
    try jw.write(uri);
    try jw.objectField("diagnostics");
    try jw.beginArray();
    for (diags) |d| {
        try jw.beginObject();
        try jw.objectField("range");
        try jw.write(.{ .start = .{ .line = d.line, .character = d.col }, .end = .{ .line = d.line, .character = @max(d.end_col, d.col + 1) } });
        try jw.objectField("severity");
        try jw.write(d.severity);
        try jw.objectField("code");
        try jw.write(d.code);
        try jw.objectField("source");
        try jw.write(d.source);
        try jw.objectField("message");
        try jw.write(d.message);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try jw.endObject();
    return w.toOwnedSlice();
}

pub const LspServer = struct {
    allocator: std.mem.Allocator,
    documents: std.StringHashMapUnmanaged([]u8) = .empty,
    shutdown_requested: bool = false,

    /// With an Io (`initHost`), pages are also checked by Zig: `zig ast-check` on each change
    io: ?std.Io = null,
    host_opts: host.Options = .{},
    /// The lyn-zig checkout a project's app builds against: with it, a background `zig build check` on open and
    /// save adds Zig's type errors
    lyn_root: ?[]const u8 = null,
    zig_missing_logged: bool = false,
    /// Set by runStdio: more input is already waiting, so a didChange leaves Zig's check to the newer text
    input_pending: bool = false,
    /// Where runStdio writes, shared with the semantic check's thread
    out: ?*std.Io.Writer = null,
    out_mu: sync.Mutex = .{},
    /// Each document's edit count (the semantic check publishes only for the text it checked), and the check
    state_mu: sync.Mutex = .{},
    generations: std.StringHashMapUnmanaged(u64) = .empty,
    semantic_busy: bool = false,
    semantic_queued: ?*SemanticJob = null,

    pub fn init(allocator: std.mem.Allocator) LspServer {
        return .{ .allocator = allocator };
    }

    /// A server that also asks Zig: `environ` gives ZIG (the zig executable) and TMPDIR; `lyn_root` (may be null)
    /// turns on the semantic check.
    pub fn initHost(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map, lyn_root: ?[]const u8) LspServer {
        var opts: host.Options = .{};
        if (environ) |e| {
            if (e.get("ZIG")) |z| opts.zig_exe = z;
            opts.tmp_dir = e.get("TMPDIR") orelse e.get("TEMP") orelse e.get("TMP") orelse opts.tmp_dir;
        }
        return .{ .allocator = allocator, .io = io, .host_opts = opts, .lyn_root = lyn_root };
    }

    pub fn deinit(self: *LspServer) void {
        var it = self.documents.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.documents.deinit(self.allocator);
        self.state_mu.lock();
        var git = self.generations.keyIterator();
        while (git.next()) |k| self.allocator.free(k.*);
        self.generations.deinit(self.allocator);
        if (self.semantic_queued) |j| j.destroy();
        self.semantic_queued = null;
        self.state_mu.unlock();
    }

    /// Processes a single JSON-RPC 2.0 message body and returns an optional JSON response/notification payload.
    pub fn handleMessage(self: *LspServer, allocator: std.mem.Allocator, raw_json: []const u8) !?[]u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;

        const obj = parsed.value.object;
        const method_val = obj.get("method") orelse return null;
        if (method_val != .string) return null;
        const method = method_val.string;
        const id_val = obj.get("id");

        if (std.mem.eql(u8, method, "initialize")) {
            return try self.buildResponse(allocator, id_val,
                \\{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".",":","<","@"]},"documentSymbolProvider":true},"serverInfo":{"name":"lynz-lsp","version":"0.7.2"}}
            );
        }

        if (std.mem.eql(u8, method, "shutdown")) {
            self.shutdown_requested = true;
            return try self.buildResponse(allocator, id_val, "null");
        }

        if (std.mem.eql(u8, method, "textDocument/didOpen") or std.mem.eql(u8, method, "textDocument/didChange")) {
            const params = obj.get("params") orelse return null;
            if (params != .object) return null;
            const td = params.object.get("textDocument") orelse return null;
            const uri = stringField(td, "uri") orelse return null;
            var text: []const u8 = "";
            if (stringField(td, "text")) |t| {
                text = t;
            } else if (params.object.get("contentChanges")) |cc| {
                if (cc == .array and cc.array.items.len > 0) text = stringField(cc.array.items[0], "text") orelse "";
            }
            try self.storeDoc(uri, text);
            const is_open = std.mem.eql(u8, method, "textDocument/didOpen");
            // Typing fast: Zig's check waits for the newest text, already waiting to be read
            const ask_zig = is_open or !self.input_pending;
            return try self.publishDiagnosticsNotification(allocator, uri, text, ask_zig, is_open);
        }

        if (std.mem.eql(u8, method, "textDocument/didSave")) {
            const uri = documentUri(obj) orelse return null;
            if (obj.get("params")) |params| if (params == .object) if (params.object.get("text")) |t| if (t == .string) try self.storeDoc(uri, t.string);
            const text = self.documents.get(uri) orelse return null;
            return try self.publishDiagnosticsNotification(allocator, uri, text, true, true);
        }

        if (std.mem.eql(u8, method, "textDocument/didClose")) {
            const uri = documentUri(obj) orelse return null;
            if (self.documents.fetchRemove(uri)) |old| {
                self.allocator.free(old.key);
                self.allocator.free(old.value);
            }
            // What was shown for it goes, and a semantic check still running for it publishes nothing
            self.state_mu.lock();
            if (self.generations.getPtr(uri)) |g| g.* += 1;
            self.state_mu.unlock();
            return try renderDiagnostics(allocator, uri, &.{});
        }

        if (std.mem.eql(u8, method, "textDocument/hover")) {
            if (self.hoverOnLynCall(obj)) {
                var w: std.Io.Writer.Allocating = .init(allocator);
                defer w.deinit();
                var jw: std.json.Stringify = .{ .writer = &w.writer };
                try jw.write(.{ .contents = .{ .kind = "markdown", .value = hover_call } });
                return try self.buildResponse(allocator, id_val, w.written());
            }
            return try self.buildResponse(allocator, id_val, hover_general);
        }

        if (std.mem.eql(u8, method, "textDocument/completion")) {
            return try self.buildResponse(allocator, id_val,
                \\{"isIncomplete":false,"items":[{"label":"lyn.state","kind":3,"detail":"Reactive component state"},{"label":"lyn.context","kind":3,"detail":"Cross-island shared context"},{"label":"lyn.live","kind":3,"detail":"Realtime DB/channel subscription"},{"label":"lyn.liveChannel","kind":3,"detail":"Realtime channel value"},{"label":"lyn.liveJob","kind":3,"detail":"Progress of a queued job"},{"label":"lyn.call","kind":3,"detail":"Server function call with loading, err and data"},{"label":"lyn.fetch","kind":3,"detail":"HTTP request with loading, err, progress and data"},{"label":"lyn.navigate","kind":3,"detail":"Go to a page, in an event handler"},{"label":"lyn.title","kind":3,"detail":"Title of the page"},{"label":"lyn.meta","kind":3,"detail":"Meta tag of the page"},{"label":"//lyn:route","kind":14,"detail":"Route directive (page or endpoint)"},{"label":"//lyn:admin","kind":14,"detail":"Expose panel in /_lyn/admin"},{"label":"//lyn:field","kind":14,"detail":"A field of the panel's form in /_lyn/admin"},{"label":"//lyn:permission","kind":14,"detail":"Declare Granular RBAC Permission Object"},{"label":"//lyn:service","kind":14,"detail":"Assign RPC to microservice split group"},{"label":"isAllowed","kind":3,"detail":"Check RBAC permission in SSR & browser"}]}
            );
        }

        if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
            const uri = documentUri(obj) orelse return try self.buildResponse(allocator, id_val, "[]");
            const text = self.documents.get(uri) orelse return try self.buildResponse(allocator, id_val, "[]");
            var compiled = try compiler.compileSource(allocator, text, uri);
            defer compiled.deinit();

            var w: std.Io.Writer.Allocating = .init(allocator);
            defer w.deinit();
            var jw: std.json.Stringify = .{ .writer = &w.writer };
            try jw.beginArray();
            for (compiled.functions.items) |f| {
                if (f.name.len == 0) continue; // `pub fn` and no more yet: an editor refuses the whole outline for it
                const ln = if (f.line > 0) f.line - 1 else 0;
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(f.name);
                try jw.objectField("kind");
                try jw.write(@as(u32, if (f.is_component) 5 else 12)); // Class vs Function
                try jw.objectField("range");
                try jw.write(.{ .start = .{ .line = ln, .character = @as(usize, 0) }, .end = .{ .line = ln, .character = f.name.len } });
                try jw.objectField("selectionRange");
                try jw.write(.{ .start = .{ .line = ln, .character = @as(usize, 0) }, .end = .{ .line = ln, .character = f.name.len } });
                try jw.endObject();
            }
            try jw.endArray();
            const syms_json = try w.toOwnedSlice();
            defer allocator.free(syms_json);
            return try self.buildResponse(allocator, id_val, syms_json);
        }

        return null;
    }

    /// Runs the stdio LSP event loop using LSP `Content-Length` framing.
    pub fn runStdio(self: *LspServer, io: std.Io) !void {
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var stdin_r: std.Io.File.Reader = .init(.stdin(), io, &rbuf);
        var stdout_w: std.Io.File.Writer = .init(.stdout(), io, &wbuf);
        try self.serve(&stdin_r.interface, &stdout_w.interface);
    }

    /// The event loop over any reader and writer: messages until the input ends or `exit` after `shutdown`.
    pub fn serve(self: *LspServer, in: *std.Io.Reader, out: *std.Io.Writer) !void {
        self.out_mu.lock();
        self.out = out;
        self.out_mu.unlock();
        defer {
            self.out_mu.lock();
            self.out = null;
            self.out_mu.unlock();
        }

        while (true) {
            var content_len: usize = 0;
            while (true) {
                const line_opt = in.takeDelimiter('\n') catch return;
                const line = line_opt orelse return;
                const trimmed = std.mem.trimEnd(u8, line, "\r\n");
                if (trimmed.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
                    const num_s = std.mem.trim(u8, trimmed[15..], " \t");
                    content_len = std.fmt.parseInt(usize, num_s, 10) catch 0;
                }
            }
            if (content_len == 0 or content_len > 16 * 1024 * 1024) break;

            const body = try self.allocator.alloc(u8, content_len);
            defer self.allocator.free(body);
            in.readSliceAll(body) catch return;

            self.input_pending = in.bufferedLen() > 0;
            if (try self.handleMessage(self.allocator, body)) |reply| {
                defer self.allocator.free(reply);
                self.out_mu.lock();
                defer self.out_mu.unlock();
                try out.print("Content-Length: {d}\r\n\r\n{s}", .{ reply.len, reply });
                try out.flush();
            }
            if (self.shutdown_requested and std.mem.indexOf(u8, body, "\"exit\"") != null) break;
        }
    }

    /// Whether a hover request points at a `lyn.call` in a document the server holds.
    fn hoverOnLynCall(self: *const LspServer, message: std.json.ObjectMap) bool {
        const uri = documentUri(message) orelse return false;
        const text = self.documents.get(uri) orelse return false;
        const params = message.get("params") orelse return false;
        const pos = params.object.get("position") orelse return false;
        if (pos != .object) return false;
        const line = pos.object.get("line") orelse return false;
        const character = pos.object.get("character") orelse return false;
        if (line != .integer or character != .integer or line.integer < 0 or character.integer < 0) return false;
        const offset = offsetOf(text, @intCast(line.integer), @intCast(character.integer)) orelse return false;
        return onLynCall(text, offset);
    }

    fn storeDoc(self: *LspServer, uri: []const u8, text: []const u8) !void {
        {
            self.state_mu.lock();
            defer self.state_mu.unlock();
            if (self.generations.getPtr(uri)) |g| {
                g.* += 1;
            } else {
                const k = try self.allocator.dupe(u8, uri);
                errdefer self.allocator.free(k);
                try self.generations.put(self.allocator, k, 1);
            }
        }
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        if (self.documents.getPtr(uri)) |existing| {
            self.allocator.free(existing.*);
            existing.* = copy;
            return;
        }
        const kcopy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(kcopy);
        try self.documents.put(self.allocator, kcopy, copy);
    }

    /// Lyn's diagnostics of a page, and Zig's (`ask_zig`: `zig ast-check`) when the server has an Io. With
    /// `semantic` (open, save) and nothing found, a background `zig build check` follows.
    fn publishDiagnosticsNotification(self: *LspServer, allocator: std.mem.Allocator, uri: []const u8, text: []const u8, ask_zig: bool, semantic: bool) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const diags = try host.utf16Columns(arena, text, try self.fastDiagnostics(arena, uri, text, ask_zig));
        if (semantic and ask_zig) self.startSemantic(uri, text, diags);
        return renderDiagnostics(allocator, uri, diags);
    }

    /// Lyn's compiler, then (with an Io) the page's Zig as `zig ast-check` sees it
    fn fastDiagnostics(self: *LspServer, arena: std.mem.Allocator, uri: []const u8, text: []const u8, ask_zig: bool) ![]const host.Diag {
        var out: std.ArrayList(host.Diag) = .empty;
        var compiled = try compiler.compileSource(arena, text, uri);
        defer compiled.deinit();
        for (compiled.diagnostics.items) |d| {
            const ln = if (d.line > 0) d.line - 1 else 0;
            const ch = if (d.col > 0) d.col - 1 else 0;
            try out.append(arena, .{
                .line = ln,
                .col = ch,
                .end_col = ch + 1,
                .severity = if (d.severity == .err) 1 else 2,
                .code = try arena.dupe(u8, d.code),
                .source = "lynz",
                .message = try arena.dupe(u8, d.message),
            });
        }
        const io = self.io orelse return out.items;
        if (!ask_zig) return out.items;
        // Code Lyn can't read is no Zig yet: what Zig would say of it follows from Lyn's error
        if (compiled.hasErrors()) return out.items;
        // The project's other files as the editor has them
        var open: std.ArrayList(host.Open) = .empty;
        var docs = self.documents.iterator();
        while (docs.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, uri)) continue;
            const p = (host.uriPath(arena, e.key_ptr.*) catch null) orelse continue;
            try open.append(arena, .{ .path = p, .text = e.value_ptr.* });
        }
        const outcome = host.check(arena, io, self.host_opts, uri, text, open.items) catch return out.items;
        if (outcome.zig_missing and !self.zig_missing_logged) {
            self.zig_missing_logged = true;
            std.debug.print("lynz lsp: could not run `{s}` (set ZIG to the zig executable): Zig's own errors are not checked\n", .{self.host_opts.zig_exe});
        }
        add: for (outcome.diags) |d| {
            for (out.items) |o| if (o.line == d.line and std.mem.eql(u8, o.message, d.message)) continue :add;
            try out.append(arena, d);
        }
        return out.items;
    }

    /// Queues `zig build check` of the page's project (one at a time; the newest waiting one replaces an older)
    fn startSemantic(self: *LspServer, uri: []const u8, text: []const u8, fast: []const host.Diag) void {
        if (self.io == null or self.lyn_root == null or self.out == null) return;
        for (fast) |d| if (d.severity == 1) return; // the errors found already come first
        const job = self.makeJob(uri, text, fast) catch return;
        self.state_mu.lock();
        if (self.semantic_busy) {
            if (self.semantic_queued) |old| old.destroy();
            self.semantic_queued = job;
            self.state_mu.unlock();
            return;
        }
        self.semantic_busy = true;
        self.state_mu.unlock();
        const t = std.Thread.spawn(.{}, semanticWorker, .{ self, job }) catch {
            self.state_mu.lock();
            self.semantic_busy = false;
            self.state_mu.unlock();
            job.destroy();
            return;
        };
        t.detach();
    }

    fn makeJob(self: *LspServer, uri: []const u8, text: []const u8, fast: []const host.Diag) !*SemanticJob {
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer ar.deinit();
        const a = ar.allocator();
        const copy = try a.alloc(host.Diag, fast.len);
        for (fast, 0..) |d, i| {
            copy[i] = d;
            copy[i].code = try a.dupe(u8, d.code);
            copy[i].message = try a.dupe(u8, d.message);
        }
        self.state_mu.lock();
        const generation = self.generations.get(uri) orelse 0;
        self.state_mu.unlock();
        const job = try a.create(SemanticJob);
        job.* = .{ .arena = undefined, .uri = try a.dupe(u8, uri), .text = try a.dupe(u8, text), .generation = generation, .fast = copy };
        job.arena = ar;
        return job;
    }

    fn semanticWorker(self: *LspServer, first: *SemanticJob) void {
        var job = first;
        while (true) {
            self.runSemantic(job);
            job.destroy();
            self.state_mu.lock();
            if (self.semantic_queued) |next| {
                self.semantic_queued = null;
                self.state_mu.unlock();
                job = next;
                continue;
            }
            self.semantic_busy = false;
            self.state_mu.unlock();
            return;
        }
    }

    fn runSemantic(self: *LspServer, job: *SemanticJob) void {
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const io = self.io orelse return;
        const found = host.semanticCheck(a, io, self.host_opts, self.lyn_root orelse return, build_options.enable_sqlite, job.uri, job.text) catch return;
        if (found.len == 0) return;
        self.state_mu.lock();
        const now = self.generations.get(job.uri) orelse 0;
        self.state_mu.unlock();
        if (now != job.generation) return; // the page changed since: its next save checks it again
        var all: std.ArrayList(host.Diag) = .empty;
        all.appendSlice(a, job.fast) catch return;
        all.appendSlice(a, host.utf16Columns(a, job.text, found) catch return) catch return;
        const note = renderDiagnostics(a, job.uri, all.items) catch return;
        self.out_mu.lock();
        defer self.out_mu.unlock();
        const w = self.out orelse return;
        w.print("Content-Length: {d}\r\n\r\n{s}", .{ note.len, note }) catch return;
        w.flush() catch return;
    }

    fn buildResponse(self: *const LspServer, allocator: std.mem.Allocator, id_val: ?std.json.Value, result_json: []const u8) ![]u8 {
        _ = self;
        if (id_val) |iv| {
            return switch (iv) {
                .integer => |n| std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ n, result_json }),
                .string => |s| std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"result\":{s}}}", .{ s, result_json }),
                else => std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{s}}}", .{result_json}),
            };
        }
        return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{s}}}", .{result_json});
    }
};

test "LSP 3.17 initialize, real-time diagnostics, completion, and documentSymbol" {
    const allocator = std.testing.allocator;
    var lsp = LspServer.init(allocator);
    defer lsp.deinit();

    const init_reply = (try lsp.handleMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
    defer allocator.free(init_reply);
    try std.testing.expect(std.mem.indexOf(u8, init_reply, "\"lynz-lsp\"") != null);

    const open_msg =
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///app/ui/Index.lynz","text":"pub fn Index() lyn.Node { return (<div html={raw}><span>bad</span></div>); }"}}}
    ;
    const diag_reply = (try lsp.handleMessage(allocator, open_msg)).?;
    defer allocator.free(diag_reply);
    try std.testing.expect(std.mem.indexOf(u8, diag_reply, "LYNZ002") != null);

    const sym_reply = (try lsp.handleMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///app/ui/Index.lynz\"}}}")).?;
    defer allocator.free(sym_reply);
    try std.testing.expect(std.mem.indexOf(u8, sym_reply, "\"Index\"") != null);

    // Half-written: `pub fn` without a name yet
    const half =
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///app/ui/Half.lynz","text":"pub fn save() !i64 { return 1; }\n\npub fn "}}}
    ;
    if (try lsp.handleMessage(allocator, half)) |r| allocator.free(r);
    const half_reply = (try lsp.handleMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///app/ui/Half.lynz\"}}}")).?;
    defer allocator.free(half_reply);
    try std.testing.expect(std.mem.indexOf(u8, half_reply, "\"save\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, half_reply, "\"name\":\"\"") == null);
}

test "LSP: lyn.call is offered, compiles without a diagnostic, and has a hover" {
    const allocator = std.testing.allocator;
    var lsp = LspServer.init(allocator);
    defer lsp.deinit();
    const completion = (try lsp.handleMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/completion\",\"params\":{}}")).?;
    defer allocator.free(completion);
    for ([_][]const u8{ "lyn.state", "lyn.call", "lyn.fetch", "lyn.liveJob", "lyn.navigate" }) |label| {
        const quoted = try std.fmt.allocPrint(allocator, "\"{s}\"", .{label});
        defer allocator.free(quoted);
        try std.testing.expect(std.mem.indexOf(u8, completion, quoted) != null);
    }
    const open_msg =
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///app/ui/pages/p.lynz","text":"const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var v = lyn.call(load);\n    return (<p>{v.data}</p>);\n}\n"}}}
    ;
    const diag_reply = (try lsp.handleMessage(allocator, open_msg)).?;
    defer allocator.free(diag_reply);
    try std.testing.expect(std.mem.indexOf(u8, diag_reply, "LYNZ") == null);

    const hover = struct {
        fn at(l: *LspServer, line: usize, character: usize) ![]u8 {
            const msg = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":\"file:///app/ui/pages/p.lynz\"}},\"position\":{{\"line\":{d},\"character\":{d}}}}}}}", .{ line, character });
            defer std.testing.allocator.free(msg);
            return (try l.handleMessage(std.testing.allocator, msg)).?;
        }
    };
    const on_call = try hover.at(&lsp, 2, 17);
    defer allocator.free(on_call);
    try std.testing.expect(std.mem.indexOf(u8, on_call, "saved.loading") != null);
    const elsewhere = try hover.at(&lsp, 1, 3);
    defer allocator.free(elsewhere);
    try std.testing.expect(std.mem.indexOf(u8, elsewhere, "saved.loading") == null);
}

test {
    _ = host;
}

/// A project in a temporary folder with one page: the LSP's view of it (`text` sent with didOpen).
const HostFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    uri: []u8,
    lsp: LspServer,

    const page_rel = "ui/pages/index.lynz";
    const clean =
        \\const lyn = @import("lyn");
        \\pub fn total(a: i64) i64 {
        \\    const doubled = a * 2;
        \\    return doubled + 1;
        \\}
        \\pub fn Index() lyn.Node {
        \\    var n = lyn.state(0);
        \\    return (
        \\        <main>
        \\            <button onClick={() => n += 1}>Clicked {n} times</button>
        \\            <p>{total(2)}</p>
        \\        </main>
        \\    );
        \\}
        \\
    ;

    fn init(self: *HostFixture) !void {
        const a = std.testing.allocator;
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io, "ui/pages");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "lyn.json", .data = "{\"sourceDir\":\"ui\"}" });
        try self.tmp.dir.writeFile(io, .{ .sub_path = page_rel, .data = clean });
        const rel_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        defer a.free(rel_root);
        self.root = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_root, a);
        errdefer a.free(self.root);
        self.uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ self.root, page_rel });
        self.lsp = LspServer.initHost(a, io, null, null);
        self.lsp.host_opts.tmp_dir = self.root;
    }

    fn deinit(self: *HostFixture) void {
        self.lsp.deinit();
        std.testing.allocator.free(self.uri);
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The diagnostics published for `text`, parsed (the caller deinits)
    fn open(self: *HostFixture, text: []const u8) !std.json.Parsed(std.json.Value) {
        const a = std.testing.allocator;
        var w: std.Io.Writer.Allocating = .init(a);
        defer w.deinit();
        var jw: std.json.Stringify = .{ .writer = &w.writer };
        try jw.write(.{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = self.uri, .languageId = "lynz", .version = 1, .text = text } } });
        const reply = (try self.lsp.handleMessage(a, w.written())).?;
        defer a.free(reply);
        return std.json.parseFromSlice(std.json.Value, a, reply, .{});
    }
};

fn diagsOf(p: std.json.Parsed(std.json.Value)) []std.json.Value {
    return p.value.object.get("params").?.object.get("diagnostics").?.array.items;
}

fn startOf(d: std.json.Value) struct { line: i64, character: i64 } {
    const s = d.object.get("range").?.object.get("start").?.object;
    return .{ .line = s.get("line").?.integer, .character = s.get("character").?.integer };
}

test "LSP asks Zig: a clean page gives nothing, an undefined name and a trailing + are errors at their lines" {
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var clean = try fx.open(HostFixture.clean);
    defer clean.deinit();
    if (fx.lsp.zig_missing_logged) return error.SkipZigTest; // no zig on the PATH
    try std.testing.expectEqual(@as(usize, 0), diagsOf(clean).len);

    // (a) a name declared nowhere, in a server function and in markup
    const undefined_src = try std.mem.replaceOwned(u8, std.testing.allocator, HostFixture.clean, "const doubled = a * 2;", "const doubled = nosuchvar * 2;");
    defer std.testing.allocator.free(undefined_src);
    var und = try fx.open(undefined_src);
    defer und.deinit();
    try std.testing.expectEqual(@as(usize, 1), diagsOf(und).len);
    const d = diagsOf(und)[0];
    try std.testing.expectEqual(@as(i64, 2), startOf(d).line);
    try std.testing.expectEqual(@as(i64, 20), startOf(d).character);
    try std.testing.expectEqual(@as(i64, 1), d.object.get("severity").?.integer);
    try std.testing.expectEqualStrings("use of undeclared identifier 'nosuchvar'", d.object.get("message").?.string);

    const in_markup = try std.mem.replaceOwned(u8, std.testing.allocator, HostFixture.clean, "<p>{total(2)}</p>", "<p>{totl(2)}</p>");
    defer std.testing.allocator.free(in_markup);
    var mk = try fx.open(in_markup);
    defer mk.deinit();
    try std.testing.expect(diagsOf(mk).len >= 1);
    try std.testing.expectEqual(@as(i64, 10), startOf(diagsOf(mk)[0]).line);
    try std.testing.expect(std.mem.indexOf(u8, diagsOf(mk)[0].object.get("message").?.string, "totl") != null);

    // (b) a trailing +
    const plus_src = try std.mem.replaceOwned(u8, std.testing.allocator, HostFixture.clean, "const doubled = a * 2;", "const doubled = a * 2 +;");
    defer std.testing.allocator.free(plus_src);
    var plus = try fx.open(plus_src);
    defer plus.deinit();
    try std.testing.expectEqual(@as(usize, 1), diagsOf(plus).len);
    try std.testing.expectEqual(@as(i64, 2), startOf(diagsOf(plus)[0]).line);
    // (Zig: "binary operator '+' has whitespace on one side, but not the other")
    try std.testing.expect(std.mem.indexOf(u8, diagsOf(plus)[0].object.get("message").?.string, "'+'") != null);
    try std.testing.expectEqual(@as(i64, 26), startOf(diagsOf(plus)[0]).character);

    // Back to the clean page: nothing again
    var again = try fx.open(HostFixture.clean);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(again).len);
}

test "LSP semantic check: zig build check of the project finds a type error of the saved page" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const typed = try std.mem.replaceOwned(u8, a, HostFixture.clean, "const doubled = a * 2;", "const doubled: []const u8 = a * 2;");
    defer a.free(typed);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = HostFixture.page_rel, .data = typed });
    // ast-check finds nothing in it: only the semantic check can
    var fast = try fx.open(typed);
    defer fast.deinit();
    if (fx.lsp.zig_missing_logged) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 0), diagsOf(fast).len);

    const lyn_root = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    defer a.free(lyn_root);
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const found = try host.semanticCheck(ar.allocator(), io, fx.lsp.host_opts, lyn_root, build_options.enable_sqlite, fx.uri, typed);
    try std.testing.expect(found.len >= 1);
    try std.testing.expectEqual(@as(usize, 2), found[0].line);
    try std.testing.expect(std.mem.indexOf(u8, found[0].message, "expected type") != null);
    // what isn't on disk is not checked (the lines would not match)
    try std.testing.expectEqual(@as(usize, 0), (try host.semanticCheck(ar.allocator(), io, fx.lsp.host_opts, lyn_root, build_options.enable_sqlite, fx.uri, HostFixture.clean)).len);
}

/// A didOpen/didChange/didSave/didClose message for `uri` (the caller frees)
fn docMessage(method: []const u8, uri: []const u8, text: ?[]const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    if (std.mem.eql(u8, method, "textDocument/didChange")) {
        try jw.write(.{ .jsonrpc = "2.0", .method = method, .params = .{ .textDocument = .{ .uri = uri, .version = 2 }, .contentChanges = .{.{ .text = text.? }} } });
    } else if (text) |t| {
        try jw.write(.{ .jsonrpc = "2.0", .method = method, .params = .{ .textDocument = .{ .uri = uri, .languageId = "lynz", .version = 1, .text = t } } });
    } else {
        try jw.write(.{ .jsonrpc = "2.0", .method = method, .params = .{ .textDocument = .{ .uri = uri } } });
    }
    return w.toOwnedSlice();
}

/// What the server publishes for a message, parsed (the caller deinits)
fn send(lsp: *LspServer, method: []const u8, uri: []const u8, text: ?[]const u8) !std.json.Parsed(std.json.Value) {
    const a = std.testing.allocator;
    const msg = try docMessage(method, uri, text);
    defer a.free(msg);
    const reply = (try lsp.handleMessage(a, msg)).?;
    defer a.free(reply);
    return std.json.parseFromSlice(std.json.Value, a, reply, .{});
}

fn messageOf(d: std.json.Value) []const u8 {
    return d.object.get("message").?.string;
}

test "LSP asks Zig: the other files of the project as the editor has them, also before they are saved" {
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    try fx.tmp.dir.createDirPath(io, "ui/components");
    const badge = "const lyn = @import(\"lyn\");\npub fn Badge(label: []const u8) lyn.Node {\n    return (<span>{label}</span>);\n}\n";
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "ui/components/Badge.lzig", .data = badge });
    const uses = try std.mem.replaceOwned(u8, a, HostFixture.clean, "<p>{total(2)}</p>", "<Badge label=\"a\" /><Pill label=\"b\" /><Fresh />");
    defer a.free(uses);

    // What only looks like a source, on the disk and in the editor: nobody reads it
    const junk = "const lyn = @import(\"lyn\");\npub fn Junk() lyn.Node {\n    return (<b>x</i>);\n}\n";
    try fx.tmp.dir.createDirPath(io, "ui/folder.lynz");
    for ([_][]const u8{ "ui/components/Junk.lzig.txt", "ui/Junk.zig.orig", "ui/README.md" }) |file| try fx.tmp.dir.writeFile(io, .{ .sub_path = file, .data = junk });
    for ([_][]const u8{ "ui/notes.md", "ui/components/Junk.lynz~", "uix/Junk.lynz", "ui.lynz", "lib/ui/Junk.lzig" }) |file| {
        const uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fx.root, file });
        defer a.free(uri);
        var d = try send(&fx.lsp, "textDocument/didOpen", uri, junk);
        d.deinit();
    }

    // Pill is in no file yet: a mistake Lyn finds in the project (and so Zig isn't asked)
    var before = try fx.open(uses);
    defer before.deinit();
    if (fx.lsp.zig_missing_logged) return error.SkipZigTest;
    try std.testing.expect(diagsOf(before).len >= 1);
    try std.testing.expectEqualStrings("lynz", diagsOf(before)[0].object.get("source").?.string);
    try std.testing.expect(std.mem.indexOf(u8, messageOf(diagsOf(before)[0]), "<Pill>") != null);
    try std.testing.expectEqual(@as(i64, 10), startOf(diagsOf(before)[0]).line);

    // Badge.lzig gets Pill in the editor, and a new file, not saved, has Fresh
    const badge_uri = try std.fmt.allocPrint(a, "file://{s}/ui/components/Badge.lzig", .{fx.root});
    defer a.free(badge_uri);
    const fresh_uri = try std.fmt.allocPrint(a, "file://{s}/ui/components/Fresh.lzig", .{fx.root});
    defer a.free(fresh_uri);
    var b1 = try send(&fx.lsp, "textDocument/didOpen", badge_uri, badge ++ "pub fn Pill(label: []const u8) lyn.Node {\n    return (<b>{label}</b>);\n}\n");
    defer b1.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(b1).len);
    var f1 = try send(&fx.lsp, "textDocument/didOpen", fresh_uri, "const lyn = @import(\"lyn\");\npub fn Fresh() lyn.Node {\n    return (<i>new</i>);\n}\n");
    defer f1.deinit();
    var after = try fx.open(uses);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(after).len);

    // A second Badge, which only the editor has: both files say so
    const twin_uri = try std.fmt.allocPrint(a, "file://{s}/ui/components/Badge.lynz", .{fx.root});
    defer a.free(twin_uri);
    var twin = try send(&fx.lsp, "textDocument/didOpen", twin_uri, badge);
    defer twin.deinit();
    var other = try send(&fx.lsp, "textDocument/didOpen", badge_uri, badge);
    defer other.deinit();
    for ([_]std.json.Parsed(std.json.Value){ twin, other }) |d| {
        try std.testing.expectEqual(@as(usize, 1), diagsOf(d).len);
        for ([_][]const u8{ "Badge.lynz", "Badge.lzig" }) |file| try std.testing.expect(std.mem.indexOf(u8, messageOf(diagsOf(d)[0]), file) != null);
    }
    var c0 = try send(&fx.lsp, "textDocument/didClose", twin_uri, null);
    defer c0.deinit();

    // Closed without saving: what is on disk counts again
    var c1 = try send(&fx.lsp, "textDocument/didClose", badge_uri, null);
    defer c1.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(c1).len);
    var c2 = try send(&fx.lsp, "textDocument/didClose", fresh_uri, null);
    defer c2.deinit();
    var closed = try fx.open(uses);
    defer closed.deinit();
    try std.testing.expect(diagsOf(closed).len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, messageOf(diagsOf(closed)[0]), "<Pill>") != null);
}

test "LSP asks Zig: a page in no project, a page outside its project's sources, a page Lyn rejects" {
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const und = try std.mem.replaceOwned(u8, a, HostFixture.clean, "const doubled = a * 2;", "const doubled = nosuchvar * 2;");
    defer a.free(und);

    // No lyn.json above it: the page alone, still checked by Zig
    try fx.tmp.dir.deleteFile(io, "lyn.json");
    var lone = try fx.open(und);
    defer lone.deinit();
    if (fx.lsp.zig_missing_logged) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 1), diagsOf(lone).len);
    try std.testing.expectEqual(@as(i64, 2), startOf(diagsOf(lone)[0]).line);
    var lone_clean = try fx.open(HostFixture.clean);
    defer lone_clean.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(lone_clean).len);

    // A project, and a file next to lyn.json, not under its sources
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lyn.json", .data = "{\"sourceDir\":\"ui\"}" });
    const outside = try std.fmt.allocPrint(a, "file://{s}/scratch.lynz", .{fx.root});
    defer a.free(outside);
    var out = try send(&fx.lsp, "textDocument/didOpen", outside, und);
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 1), diagsOf(out).len);
    try std.testing.expectEqualStrings("zig", diagsOf(out)[0].object.get("source").?.string);

    // What Lyn rejects (here the compiler of one file already) is shown alone: Zig isn't asked about it
    const bad = try std.mem.replaceOwned(u8, a, HostFixture.clean, "<p>{total(2)}</p>", "<p>{nosuch}</div>");
    defer a.free(bad);
    var rejected = try fx.open(bad);
    defer rejected.deinit();
    try std.testing.expect(diagsOf(rejected).len >= 1);
    for (diagsOf(rejected)) |d| try std.testing.expectEqualStrings("lynz", d.object.get("source").?.string);
}

test "LSP asks Zig: columns in UTF-16, Windows line endings, a big page" {
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = std.testing.allocator;

    // é is 2 bytes and 1 unit, 🙂 4 bytes and 2 units: nosuch starts at unit 29, not at byte 32
    const wide = try std.mem.replaceOwned(u8, a, HostFixture.clean, "<p>{total(2)}</p>", "<p>{\"h\u{e9}llo \u{1F642}\"} {nosuch}</p>");
    defer a.free(wide);
    var w = try fx.open(wide);
    defer w.deinit();
    if (fx.lsp.zig_missing_logged) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 1), diagsOf(w).len);
    try std.testing.expectEqual(@as(i64, 10), startOf(diagsOf(w)[0]).line);
    try std.testing.expectEqual(@as(i64, 29), startOf(diagsOf(w)[0]).character);
    const end = diagsOf(w)[0].object.get("range").?.object.get("end").?.object.get("character").?.integer;
    try std.testing.expectEqual(@as(i64, 35), end);

    // CRLF: the same lines and columns
    const und = try std.mem.replaceOwned(u8, a, HostFixture.clean, "const doubled = a * 2;", "const doubled = nosuchvar * 2;");
    defer a.free(und);
    const crlf = try std.mem.replaceOwned(u8, a, und, "\n", "\r\n");
    defer a.free(crlf);
    var c = try fx.open(crlf);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), diagsOf(c).len);
    try std.testing.expectEqual(@as(i64, 2), startOf(diagsOf(c)[0]).line);
    try std.testing.expectEqual(@as(i64, 20), startOf(diagsOf(c)[0]).character);

    // 3000 more lines before it: the error moves with them
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(a);
    try big.appendSlice(a, "const lyn = @import(\"lyn\");\n");
    for (0..3000) |i| try big.print(a, "pub fn filler{d}() i64 {{ return {d}; }}\n", .{ i, i });
    try big.appendSlice(a, und["const lyn = @import(\"lyn\");\n".len..]);
    var bg = try fx.open(big.items);
    defer bg.deinit();
    try std.testing.expectEqual(@as(usize, 1), diagsOf(bg).len);
    try std.testing.expectEqual(@as(i64, 3002), startOf(diagsOf(bg)[0]).line);
}

test "LSP asks Zig: without zig, or with a zig that hangs, Lyn's own diagnostics still come" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const und = try std.mem.replaceOwned(u8, a, HostFixture.clean, "const doubled = a * 2;", "const doubled = nosuchvar * 2;");
    defer a.free(und);
    const bad = try std.mem.replaceOwned(u8, a, HostFixture.clean, "<p>{total(2)}</p>", "<p>{nosuch}</div>");
    defer a.free(bad);

    // ZIG names nothing that runs: logged once, nothing of Zig's
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("ZIG", "/nonexistent/lyn-test/zig");
    try env.put("TMPDIR", fx.root);
    var missing = LspServer.initHost(a, io, &env, null);
    defer missing.deinit();
    try std.testing.expectEqualStrings("/nonexistent/lyn-test/zig", missing.host_opts.zig_exe);
    try std.testing.expectEqualStrings(fx.root, missing.host_opts.tmp_dir);
    var m1 = try send(&missing, "textDocument/didOpen", fx.uri, und);
    defer m1.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(m1).len);
    try std.testing.expect(missing.zig_missing_logged);
    var m2 = try send(&missing, "textDocument/didChange", fx.uri, bad);
    defer m2.deinit();
    try std.testing.expect(diagsOf(m2).len >= 1);

    // A zig that never answers is stopped after the timeout
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "slow-zig", .data = "#!/bin/sh\nexec sleep 30\n" });
    const slow_path = try std.fmt.allocPrint(a, "{s}/slow-zig", .{fx.root});
    defer a.free(slow_path);
    try std.Io.Dir.cwd().setFilePermissions(io, slow_path, .fromMode(0o755), .{});
    var slow = LspServer.initHost(a, io, null, null);
    defer slow.deinit();
    slow.host_opts = .{ .zig_exe = slow_path, .tmp_dir = fx.root, .timeout_ms = 300 };
    const t0 = std.Io.Clock.awake.now(io);
    var s1 = try send(&slow, "textDocument/didOpen", fx.uri, und);
    defer s1.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(s1).len);
    try std.testing.expect(t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 10_000);
    try std.testing.expect(!slow.zig_missing_logged);
}

test "LSP asks Zig: a change with newer input waiting is left to that input; close clears" {
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = std.testing.allocator;
    const und = try std.mem.replaceOwned(u8, a, HostFixture.clean, "const doubled = a * 2;", "const doubled = nosuchvar * 2;");
    defer a.free(und);
    var first = try fx.open(HostFixture.clean);
    defer first.deinit();
    if (fx.lsp.zig_missing_logged) return error.SkipZigTest;

    fx.lsp.input_pending = true;
    var skipped = try send(&fx.lsp, "textDocument/didChange", fx.uri, und);
    defer skipped.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(skipped).len);
    fx.lsp.input_pending = false;
    var checked = try send(&fx.lsp, "textDocument/didChange", fx.uri, und);
    defer checked.deinit();
    try std.testing.expectEqual(@as(usize, 1), diagsOf(checked).len);

    const gen = fx.lsp.generations.get(fx.uri).?;
    var closed = try send(&fx.lsp, "textDocument/didClose", fx.uri, null);
    defer closed.deinit();
    try std.testing.expectEqual(@as(usize, 0), diagsOf(closed).len);
    try std.testing.expectEqualStrings(fx.uri, closed.value.object.get("params").?.object.get("uri").?.string);
    try std.testing.expect(fx.lsp.generations.get(fx.uri).? > gen);
    try std.testing.expect(fx.lsp.documents.get(fx.uri) == null);
}

/// Waits (up to 5 minutes) until the semantic check's thread is done
fn waitSemantic(lsp: *LspServer) !void {
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        lsp.state_mu.lock();
        const busy = lsp.semantic_busy;
        lsp.state_mu.unlock();
        if (!busy) return;
        std.testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    return error.Timeout;
}

test "LSP semantic check on save: in the background, the newest save wins, an older text is never published" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fx: HostFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const lyn_root = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    defer a.free(lyn_root);
    fx.lsp.lyn_root = lyn_root;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    fx.lsp.out = &out.writer;
    defer fx.lsp.out = null;

    const typed = try std.mem.replaceOwned(u8, a, HostFixture.clean, "const doubled = a * 2;", "const doubled: []const u8 = a * 2;");
    defer a.free(typed);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = HostFixture.page_rel, .data = typed });
    var opened = try fx.open(typed);
    defer opened.deinit();
    if (fx.lsp.zig_missing_logged) {
        try waitSemantic(&fx.lsp);
        return error.SkipZigTest;
    }
    try std.testing.expectEqual(@as(usize, 0), diagsOf(opened).len);
    // Saved twice while the first check runs: the second waits, and replaces any other waiting one
    var s1 = try send(&fx.lsp, "textDocument/didSave", fx.uri, null);
    defer s1.deinit();
    var s2 = try send(&fx.lsp, "textDocument/didSave", fx.uri, null);
    defer s2.deinit();
    try waitSemantic(&fx.lsp);
    fx.lsp.out_mu.lock();
    const written = try a.dupe(u8, out.written());
    fx.lsp.out_mu.unlock();
    defer a.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "expected type") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"line\":2") != null);

    // Changed after the save: the check of the saved text publishes nothing
    out.clearRetainingCapacity();
    var s3 = try send(&fx.lsp, "textDocument/didSave", fx.uri, null);
    defer s3.deinit();
    fx.lsp.input_pending = true; // (Lyn's check only: quick)
    var changed = try send(&fx.lsp, "textDocument/didChange", fx.uri, HostFixture.clean);
    defer changed.deinit();
    fx.lsp.input_pending = false;
    try waitSemantic(&fx.lsp);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);

    // A save with the text in it, and a page with an error found already: no semantic check
    const und = try std.mem.replaceOwned(u8, a, HostFixture.clean, "const doubled = a * 2;", "const doubled = nosuchvar * 2;");
    defer a.free(und);
    const save_msg = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"text\":{f}}}}}", .{ fx.uri, std.json.fmt(und, .{}) });
    defer a.free(save_msg);
    const r = (try fx.lsp.handleMessage(a, save_msg)).?;
    defer a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "nosuchvar") != null);
    try std.testing.expect(!fx.lsp.semantic_busy);
}

test "LSP serve: framed messages in, framed answers out, until exit" {
    const a = std.testing.allocator;
    var lsp = LspServer.init(a);
    defer lsp.deinit();
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":\"one\",\"method\":\"initialize\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///x/p.lynz\",\"text\":\"pub fn Index() lyn.Node { return (<div html={raw}><span>bad</span></div>); }\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"textDocument/hover\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/hover\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\"}",
    };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(a);
    for (msgs) |m| try input.print(a, "Content-Length: {d}\r\nContent-Type: application/vscode-jsonrpc\r\n\r\n{s}", .{ m.len, m });
    var in: std.Io.Reader = .fixed(input.items);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try lsp.serve(&in, &out.writer);
    const got = out.written();
    try std.testing.expect(std.mem.indexOf(u8, got, "\"id\":\"one\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "LYNZ002") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"id\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"id\":3,\"result\":null") != null);
    // nothing after exit
    try std.testing.expect(std.mem.indexOf(u8, got, "\"id\":4") == null);
    try std.testing.expect(lsp.out == null);

    // A broken header or an empty body ends the loop
    var lsp2 = LspServer.init(a);
    defer lsp2.deinit();
    var in2: std.Io.Reader = .fixed("Content-Length: nope\r\n\r\n{}");
    var out2: std.Io.Writer.Allocating = .init(a);
    defer out2.deinit();
    try lsp2.serve(&in2, &out2.writer);
    try std.testing.expectEqual(@as(usize, 0), out2.written().len);
    var in3: std.Io.Reader = .fixed("Content-Length: 50\r\n\r\n{}");
    try lsp2.serve(&in3, &out2.writer);
    try std.testing.expectEqual(@as(usize, 0), out2.written().len);
}
