//! Zero-dependency LSP 3.17 JSON-RPC 2.0 Language Server (`lynz lsp`).
//! Works with VS Code, Neovim, Zed, Helix, and JetBrains editors over stdio.
//! Supports: `initialize`, `didOpen`/`didChange`/`didSave`/`didClose` (real-time diagnostics),
//! `hover`, `completion`, `documentSymbol`, `shutdown`, and `exit`.
const std = @import("std");
const compiler = @import("../compiler/compiler.zig");
const codegen = @import("../compiler/codegen.zig");

/// The general hover text.
const hover_general =
    \\{"contents":{"kind":"markdown","value":"**Lyn-Zig (`.lynz`)**\n\nReactive primitives: `lyn.state()`, `lyn.context()`, `lyn.live()`, `lyn.liveChannel()`.\nDirectives: `//lyn:route`, `//lyn:auth`, `//lyn:permission`, `//lyn:admin`, `//lyn:service`, `//lyn:ratelimit`."}}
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

pub const LspServer = struct {
    allocator: std.mem.Allocator,
    documents: std.StringHashMapUnmanaged([]u8) = .empty,
    shutdown_requested: bool = false,

    pub fn init(allocator: std.mem.Allocator) LspServer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LspServer) void {
        var it = self.documents.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.documents.deinit(self.allocator);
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
                \\{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".",":","<","@"]},"documentSymbolProvider":true},"serverInfo":{"name":"lynz-lsp","version":"0.4.0"}}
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
            return try self.publishDiagnosticsNotification(allocator, uri, text);
        }

        if (std.mem.eql(u8, method, "textDocument/didClose")) {
            const uri = documentUri(obj) orelse return null;
            if (self.documents.fetchRemove(uri)) |old| {
                self.allocator.free(old.key);
                self.allocator.free(old.value);
            }
            return null;
        }

        if (std.mem.eql(u8, method, "textDocument/hover")) {
            // On existing code that uses lyn.call: what LYNZ013 says about it
            if (self.hoverOnLynCall(obj)) {
                var w: std.Io.Writer.Allocating = .init(allocator);
                defer w.deinit();
                var jw: std.json.Stringify = .{ .writer = &w.writer };
                try jw.write(.{ .contents = .{ .kind = "markdown", .value = "**`lyn.call` is not supported in browser code** (`" ++ codegen.code_structure ++ "`)\n\n" ++ codegen.call_unsupported } });
                return try self.buildResponse(allocator, id_val, w.written());
            }
            return try self.buildResponse(allocator, id_val, hover_general);
        }

        if (std.mem.eql(u8, method, "textDocument/completion")) {
            return try self.buildResponse(allocator, id_val,
                \\{"isIncomplete":false,"items":[{"label":"lyn.state","kind":3,"detail":"Reactive component state"},{"label":"lyn.context","kind":3,"detail":"Cross-island shared context"},{"label":"lyn.live","kind":3,"detail":"Realtime DB/channel subscription"},{"label":"lyn.liveChannel","kind":3,"detail":"Realtime channel value"},{"label":"//lyn:route","kind":14,"detail":"Route directive (page or endpoint)"},{"label":"//lyn:admin","kind":14,"detail":"Expose panel in /_lyn/admin"},{"label":"//lyn:permission","kind":14,"detail":"Declare Granular RBAC Permission Object"},{"label":"//lyn:service","kind":14,"detail":"Assign RPC to microservice split group"},{"label":"isAllowed","kind":3,"detail":"Check RBAC permission in SSR & browser"}]}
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

        while (true) {
            var content_len: usize = 0;
            while (true) {
                const line_opt = stdin_r.interface.takeDelimiter('\n') catch return;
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
            stdin_r.interface.readSliceAll(body) catch return;

            if (try self.handleMessage(self.allocator, body)) |reply| {
                defer self.allocator.free(reply);
                try stdout_w.interface.print("Content-Length: {d}\r\n\r\n{s}", .{ reply.len, reply });
                try stdout_w.interface.flush();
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

    fn publishDiagnosticsNotification(self: *LspServer, allocator: std.mem.Allocator, uri: []const u8, text: []const u8) ![]u8 {
        _ = self;
        var compiled = try compiler.compileSource(allocator, text, uri);
        defer compiled.deinit();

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
        for (compiled.diagnostics.items) |d| {
            const ln = if (d.line > 0) d.line - 1 else 0;
            const ch = if (d.col > 0) d.col - 1 else 0;
            try jw.beginObject();
            try jw.objectField("range");
            try jw.write(.{ .start = .{ .line = ln, .character = ch }, .end = .{ .line = ln, .character = ch + 1 } });
            try jw.objectField("severity");
            try jw.write(@as(u8, if (d.severity == .err) 1 else 2));
            try jw.objectField("code");
            try jw.write(d.code);
            try jw.objectField("source");
            try jw.write("lynz");
            try jw.objectField("message");
            try jw.write(d.message);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try jw.endObject();
        return w.toOwnedSlice();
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
}

test "LSP: lyn.call is not offered, is reported as LYNZ013 as lynz check does, and its hover says why" {
    const allocator = std.testing.allocator;
    var lsp = LspServer.init(allocator);
    defer lsp.deinit();

    const completion = (try lsp.handleMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/completion\",\"params\":{}}")).?;
    defer allocator.free(completion);
    try std.testing.expect(std.mem.indexOf(u8, completion, "lyn.call") == null);
    try std.testing.expect(std.mem.indexOf(u8, completion, "\"lyn.state\"") != null);

    // Line 3 (0-based 2) is `    var v = lyn.call(load);`: lyn.call starts at character 12
    const open_msg =
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///app/ui/pages/p.lynz","text":"const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var v = lyn.call(load);\n    return (<p>{v}</p>);\n}\n"}}}
    ;
    const diag_reply = (try lsp.handleMessage(allocator, open_msg)).?;
    defer allocator.free(diag_reply);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, diag_reply, .{});
    defer parsed.deinit();
    const diags = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
    var found = false;
    for (diags) |d| {
        if (!std.mem.eql(u8, d.object.get("code").?.string, "LYNZ013")) continue;
        found = true;
        try std.testing.expectEqualStrings(codegen.call_unsupported, d.object.get("message").?.string);
        const start = d.object.get("range").?.object.get("start").?.object;
        try std.testing.expectEqual(@as(i64, 2), start.get("line").?.integer);
        try std.testing.expectEqual(@as(i64, 12), start.get("character").?.integer);
        try std.testing.expectEqual(@as(i64, 1), d.object.get("severity").?.integer);
    }
    try std.testing.expect(found);

    // The same file through codegen (`lynz compile`, and `lynz check` with the project): the same line, column and text
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const src = "const lyn = @import(\"lyn\");\npub fn P() lyn.Node {\n    var v = lyn.call(load);\n    return (<p>{v}</p>);\n}\n";
    const gen = try codegen.generate(arena.allocator(), &.{.{ .path = "p.lynz", .rel = "pages/p.lynz", .src = src }});
    var in_gen = false;
    for (gen.diagnostics) |d| {
        if (std.mem.eql(u8, d.message, codegen.call_unsupported) and d.line == 3 and d.col == 13) in_gen = true;
    }
    try std.testing.expect(in_gen);

    const hover = struct {
        fn at(l: *LspServer, line: usize, character: usize) ![]u8 {
            const msg = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":\"file:///app/ui/pages/p.lynz\"}},\"position\":{{\"line\":{d},\"character\":{d}}}}}}}", .{ line, character });
            defer std.testing.allocator.free(msg);
            return (try l.handleMessage(std.testing.allocator, msg)).?;
        }
    };
    const on_call = try hover.at(&lsp, 2, 17);
    defer allocator.free(on_call);
    try std.testing.expect(std.mem.indexOf(u8, on_call, "not supported in browser code") != null);
    try std.testing.expect(std.mem.indexOf(u8, on_call, "call the server function in an event handler") != null);
    const elsewhere = try hover.at(&lsp, 1, 3);
    defer allocator.free(elsewhere);
    try std.testing.expect(std.mem.indexOf(u8, elsewhere, "not supported") == null);
    try std.testing.expect(std.mem.indexOf(u8, elsewhere, "lyn.call") == null);
}
