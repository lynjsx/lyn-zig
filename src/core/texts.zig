//! Texts of any origin, made fit to be shown: valid UTF-8, and cut without half a character at the end.
const std = @import("std");
const rpc = @import("../http/rpc.zig");

const Allocator = std.mem.Allocator;
const more = "\u{2026}";

/// `text` with the replacement character for each byte that isn't UTF-8. (It may be `text` itself.)
pub fn utf8(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return if (std.unicode.utf8ValidateSlice(text)) text else rpc.wellFormedUtf8(a, text);
}

/// The start of a text of any origin and size: valid UTF-8, at most `bytes` of it, then an ellipsis when there was more.
/// The rest is never looked at, so a mail of many megabytes costs no more memory than what is kept of it.
pub fn start(a: Allocator, text: []const u8, bytes: usize) Allocator.Error!struct { text: []const u8, cut: bool } {
    // (4: a character that is cut there is behind the limit)
    const first = try utf8(a, text[0..@min(text.len, bytes + 4)]);
    return .{ .text = try cutBytes(a, first, bytes), .cut = text.len > bytes or first.len > bytes };
}

/// At most `characters` of a UTF-8 text, then an ellipsis when there was more.
pub fn cut(a: Allocator, text: []const u8, characters: usize) Allocator.Error![]const u8 {
    if (text.len <= characters) return text;
    var i: usize = 0;
    for (0..characters) |_| {
        if (i >= text.len) return text;
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
    return if (i >= text.len) text else std.mem.concat(a, u8, &.{ text[0..i], more });
}

/// At most `bytes` of a UTF-8 text, then an ellipsis when there was more.
pub fn cutBytes(a: Allocator, text: []const u8, bytes: usize) Allocator.Error![]const u8 {
    if (text.len <= bytes) return text;
    var end = bytes;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1; // in the middle of a character
    return std.mem.concat(a, u8, &.{ text[0..end], more });
}

/// `text` as it can stand in the sentence of an answer: its first `characters`.
pub fn short(a: Allocator, text: []const u8, characters: usize) Allocator.Error![]const u8 {
    return cut(a, (try start(a, text, 4 * characters)).text, characters); // (4 bytes at most for each)
}

const T = std.testing;

test "texts are cut between two characters, and what isn't UTF-8 is replaced" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, usize, []const u8 }{ .{ "", 5, "" }, .{ "abc", 3, "abc" }, .{ "ab", 1, "a\u{2026}" }, .{ "\u{e9}\u{e9}", 1, "\u{e9}\u{2026}" }, .{ "\u{e9}\u{e9}", 2, "\u{e9}\u{e9}" }, .{ "\u{1f600}", 1, "\u{1f600}" }, .{ "ab", 0, "\u{2026}" }, .{ "a\nb\n", 3, "a\nb\u{2026}" } }) |c| {
        try T.expectEqualStrings(c[2], try cut(a, c[0], c[1]));
    }
    for ([_]struct { []const u8, usize, []const u8 }{ .{ "", 5, "" }, .{ "abc", 3, "abc" }, .{ "ab", 1, "a\u{2026}" }, .{ "\u{e9}\u{e9}", 1, "\u{2026}" }, .{ "\u{e9}\u{e9}", 3, "\u{e9}\u{2026}" }, .{ "\u{1f600}", 3, "\u{2026}" }, .{ "a", 0, "\u{2026}" } }) |c| {
        try T.expectEqualStrings(c[2], try cutBytes(a, c[0], c[1]));
    }
    try T.expectEqualStrings("\u{fffd}a\u{fffd}", try utf8(a, "\xffa\xe9"));
    try T.expectEqualStrings("a\x00", try utf8(a, "a\x00"));

    const whole = try start(a, "\u{e9}\u{e9}", 4);
    try T.expect(!whole.cut);
    // The character that the limit falls into isn't looked at as half a one
    const some = try start(a, "abc\u{e9}\u{e9}\u{e9}", 4);
    try T.expect(some.cut);
    try T.expectEqualStrings("abc\u{2026}", some.text);
    // Three bytes stand for each one that isn't UTF-8: that counts too
    const odd = try start(a, "\xff\xff\xff\xff", 4);
    try T.expect(odd.cut);
    try T.expectEqualStrings("\u{fffd}\u{2026}", odd.text);
    const faces = std.mem.asBytes(&@as([3000][4]u8, @splat("\u{1f600}".*)));
    try T.expectEqualStrings(try std.mem.concat(a, u8, &.{ faces[0..4000], "\u{2026}" }), try short(a, faces, 1000));
}
