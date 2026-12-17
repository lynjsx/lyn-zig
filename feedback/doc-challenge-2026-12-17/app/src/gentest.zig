const std = @import("std");
const lyn = @import("lyn");
const gen = @import("gen_notes.zig");
pub fn main() !void {
    const n = gen.Index();
    _ = n;
}
