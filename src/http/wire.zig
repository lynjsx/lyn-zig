//! HTTP/1.1 message framing, checked by the server itself before `std.http` acts on it (H-37).
//! `std.http.Server` accepts framing that a proxy in front may read differently (Content-Length next to
//! Transfer-Encoding, `+5`, `1_0`, bare LF) and its chunked reader overflows on a chunk size near 2^64, which
//! stops the whole process in safe builds. So the head is validated here, and bodies are read here.
const std = @import("std");
const security = @import("security.zig");

pub const max_header_count: usize = 100;
/// Chunk extensions and trailers carry no data for the application: together they may use this many bytes.
const max_chunk_overhead: usize = 16 * 1024;

pub const Framing = struct {
    content_length: ?u64 = null,
    chunked: bool = false,

    pub fn hasBody(self: Framing) bool {
        return self.chunked or (self.content_length orelse 0) > 0;
    }
};

pub const HeadError = error{ BadRequest, TooManyHeaders };

/// Checks a whole request head (request line, headers, blank line) and returns how its body is framed.
/// Refused: lines that don't end in CRLF, control characters, header names that aren't tokens (also
/// `Name :`), folded lines, more than one Host or Content-Length, a Content-Length that isn't plain digits,
/// and any Transfer-Encoding other than a single `chunked` on HTTP/1.1 without Content-Length.
pub fn checkHead(head: []const u8) HeadError!Framing {
    if (!std.mem.endsWith(u8, head, "\r\n\r\n")) return error.BadRequest;
    var lines = std.mem.splitSequence(u8, head[0 .. head.len - 4], "\r\n");

    const request_line = lines.first();
    for (request_line) |c| if (c < 0x20 or c == 0x7f) return error.BadRequest;
    if (std.mem.countScalar(u8, request_line, ' ') != 2) return error.BadRequest;
    const http_1_1 = std.mem.endsWith(u8, request_line, " HTTP/1.1");
    if (!http_1_1 and !std.mem.endsWith(u8, request_line, " HTTP/1.0")) return error.BadRequest;

    var framing: Framing = .{};
    var transfer_encoding = false;
    var hosts: usize = 0;
    var count: usize = 0;
    while (lines.next()) |line| {
        count += 1;
        if (count > max_header_count) return error.TooManyHeaders;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadRequest;
        const name = line[0..colon];
        if (!security.isToken(name)) return error.BadRequest;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        for (value) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return error.BadRequest;

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (framing.content_length != null or value.len == 0 or value.len > 18) return error.BadRequest;
            var n: u64 = 0;
            for (value) |c| {
                if (!std.ascii.isDigit(c)) return error.BadRequest;
                n = n * 10 + (c - '0');
            }
            framing.content_length = n;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (transfer_encoding or !http_1_1 or !std.ascii.eqlIgnoreCase(value, "chunked")) return error.BadRequest;
            transfer_encoding = true;
        } else if (std.ascii.eqlIgnoreCase(name, "host")) {
            hosts += 1;
            if (hosts > 1) return error.BadRequest;
        }
    }
    if (transfer_encoding and framing.content_length != null) return error.BadRequest;
    framing.chunked = transfer_encoding;
    return framing;
}

pub const BodyError = error{ BadRequest, TooLarge, ReadFailed, EndOfStream, OutOfMemory };

/// Told how many body bytes have arrived, so the server can move the connection's deadline.
pub const Progress = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, received: usize) void = null,

    fn report(self: Progress, received: usize) void {
        if (self.func) |f| f(self.ctx, received);
    }
};

/// Reads a request body of at most `limit` bytes. Memory grows with what has arrived, never with what the
/// client announced.
pub fn readBody(allocator: std.mem.Allocator, reader: *std.Io.Reader, framing: Framing, limit: usize, progress: Progress) BodyError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (!framing.chunked) {
        const len = framing.content_length orelse 0;
        if (len > limit) return error.TooLarge;
        try readInto(allocator, reader, &out, @intCast(len), progress);
        return out.toOwnedSlice(allocator);
    }

    var overhead: usize = 0;
    while (true) {
        const size = try readChunkSize(reader, &overhead);
        if (size == 0) break;
        if (size > limit - out.items.len) return error.TooLarge;
        try readInto(allocator, reader, &out, @intCast(size), progress);
        if (try reader.takeByte() != '\r' or try reader.takeByte() != '\n') return error.BadRequest;
    }
    // Trailers are read and dropped: an application never sees a header that arrived after its checks ran
    while (try skipLine(reader, &overhead) > 0) {}
    return out.toOwnedSlice(allocator);
}

fn readInto(allocator: std.mem.Allocator, reader: *std.Io.Reader, out: *std.ArrayList(u8), len: usize, progress: Progress) BodyError!void {
    var left = len;
    while (left > 0) {
        const n = @min(left, 8192);
        try reader.readSliceAll(try out.addManyAsSlice(allocator, n));
        left -= n;
        progress.report(out.items.len);
    }
}

/// `1*HEXDIG [ chunk-ext ] CRLF`, at most 8 digits (4 GiB, far over any body limit).
fn readChunkSize(reader: *std.Io.Reader, overhead: *usize) BodyError!u64 {
    var size: u64 = 0;
    var digits: usize = 0;
    while (true) {
        const c = try reader.takeByte();
        if (std.fmt.charToDigit(c, 16)) |d| {
            digits += 1;
            if (digits > 8) return error.BadRequest;
            size = size * 16 + d;
            continue;
        } else |_| {}
        if (digits == 0) return error.BadRequest;
        switch (c) {
            '\r' => if (try reader.takeByte() != '\n') return error.BadRequest,
            ';', ' ', '\t' => _ = try skipLine(reader, overhead),
            else => return error.BadRequest,
        }
        return size;
    }
}

/// Reads through CRLF and returns the length of the line before it.
fn skipLine(reader: *std.Io.Reader, overhead: *usize) BodyError!usize {
    var len: usize = 0;
    while (true) {
        const c = try reader.takeByte();
        if (c == '\r') {
            if (try reader.takeByte() != '\n') return error.BadRequest;
            return len;
        }
        if ((c < 0x20 and c != '\t') or c == 0x7f) return error.BadRequest;
        len += 1;
        overhead.* += 1;
        if (overhead.* > max_chunk_overhead) return error.BadRequest;
    }
}

fn expectHead(want: HeadError!Framing, head: []const u8) !void {
    const got = checkHead(head);
    if (want) |w| try std.testing.expectEqual(w, try got) else |e| try std.testing.expectError(e, got);
}

test "request framing that another server could read differently is refused (H-37)" {
    try expectHead(.{}, "GET / HTTP/1.1\r\nHost: a\r\n\r\n");
    try expectHead(.{ .content_length = 5 }, "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\n");
    try expectHead(.{ .chunked = true }, "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: Chunked\r\n\r\n");
    for ([_][]const u8{
        "POST / HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n",
        "POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n",
        "POST / HTTP/1.1\r\nContent-Length: +5\r\n\r\n",
        "POST / HTTP/1.1\r\nContent-Length: 0_5\r\n\r\n",
        "POST / HTTP/1.1\r\nContent-Length: 5, 5\r\n\r\n",
        "POST / HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n",
        "POST / HTTP/1.1\r\nContent-Length : 5\r\n\r\n",
        "POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n",
        "POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n",
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
        "POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",
        "GET / HTTP/1.1\r\nX: a\r\n folded\r\n\r\n",
        "GET / HTTP/1.1\r\nX: a\nContent-Length: 5\r\n\r\n",
        "GET / HTTP/1.1\r\nX: a\x00b\r\n\r\n",
        "GET /\x1b[31m HTTP/1.1\r\n\r\n",
        "GET / HTTP/1.1\n\n",
        "GET /a b HTTP/1.1\r\n\r\n",
    }) |bad| try expectHead(error.BadRequest, bad);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    try many.appendSlice(std.testing.allocator, "GET / HTTP/1.1\r\n");
    for (0..max_header_count + 1) |_| try many.appendSlice(std.testing.allocator, "X: a\r\n");
    try many.appendSlice(std.testing.allocator, "\r\n");
    try expectHead(error.TooManyHeaders, many.items);
}

fn readTest(bytes: []const u8, framing: Framing, limit: usize) BodyError![]u8 {
    var r: std.Io.Reader = .fixed(bytes);
    return readBody(std.testing.allocator, &r, framing, limit, .{});
}

test "chunked bodies are decoded with exact framing and no overflow (H-37)" {
    const chunked: Framing = .{ .chunked = true };
    const ok = try readTest("5;ext=1\r\nhello\r\n1\r\n!\r\n0\r\nX-Trailer: 1\r\n\r\n", chunked, 100);
    defer std.testing.allocator.free(ok);
    try std.testing.expectEqualStrings("hello!", ok);
    for ([_][]const u8{
        "ffffffffffffffff\r\nabc", "fffffffffffffffe\r\nabc", "-1\r\na\r\n", "0x5\r\nhello\r\n", "\r\n", "5\nhello\r\n0\r\n\r\n",
        "5\r\nhelloXX0\r\n\r\n",
    }) |bad| try std.testing.expectError(error.BadRequest, readTest(bad, chunked, 100));
    try std.testing.expectError(error.TooLarge, readTest("ffffffff\r\nabc", chunked, 100));
    try std.testing.expectError(error.TooLarge, readTest("3\r\nabc\r\n3\r\nabc\r\n0\r\n\r\n", chunked, 5));
    try std.testing.expectError(error.EndOfStream, readTest("5\r\nhe", chunked, 100));
    try std.testing.expectError(error.BadRequest, readTest("1;" ++ @as([20000]u8, @splat('x')) ++ "\r\na\r\n0\r\n\r\n", chunked, 100));
    try std.testing.expectError(error.TooLarge, readTest("abc", .{ .content_length = 999 }, 100));
}
