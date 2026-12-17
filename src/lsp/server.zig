//! Zero-dependency LSP 3.17 JSON-RPC 2.0 Language Server (`lynz lsp`).
//! Works with VS Code, Neovim, Zed, Helix, and JetBrains editors over stdio.
//! Supports: `initialize`, `didOpen`/`didChange`/`didSave`/`didClose` (real-time diagnostics),
//! `hover`, `completion`, `documentSymbol`, `shutdown`, and `exit`.
const std = @import("std");
const compiler = @import("../compiler/compiler.zig");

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
                \\{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".",":","<","@"]},"documentSymbolProvider":true},"serverInfo":{"name":"lynz-lsp","version":"0.2.0"}}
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
            return try self.buildResponse(allocator, id_val,
                \\{"contents":{"kind":"markdown","value":"**Lyn-Zig (`.lynz`)**\n\nReactive primitives: `lyn.state()`, `lyn.context()`, `lyn.live()`, `lyn.call()`.\nDirectives: `//lyn:route`, `//lyn:auth`, `//lyn:permission`, `//lyn:admin`, `//lyn:service`, `//lyn:ratelimit`."}}
            );
        }

        if (std.mem.eql(u8, method, "textDocument/completion")) {
            return try self.buildResponse(allocator, id_val,
                \\{"isIncomplete":false,"items":[{"label":"lyn.state","kind":3,"detail":"Reactive component state"},{"label":"lyn.context","kind":3,"detail":"Cross-island shared context"},{"label":"lyn.live","kind":3,"detail":"Realtime DB/channel subscription"},{"label":"lyn.call","kind":3,"detail":"Reactive fetch/upload wrapper with $progress"},{"label":"//lyn:route","kind":14,"detail":"Route directive (page or endpoint)"},{"label":"//lyn:admin","kind":14,"detail":"Expose panel in /_lyn/admin"},{"label":"//lyn:permission","kind":14,"detail":"Declare Granular RBAC Permission Object"},{"label":"//lyn:service","kind":14,"detail":"Assign RPC to microservice split group"},{"label":"isAllowed","kind":3,"detail":"Check RBAC permission in SSR & browser"}]}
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
