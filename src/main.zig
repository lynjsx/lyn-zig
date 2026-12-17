const std = @import("std");
const lyn = @import("lyn");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buf);

    const code = try lyn.cli.runWithEnv(gpa, init.io, args, &stdout_w.interface, init.environ_map);
    try stdout_w.interface.flush();

    if (code != 0) {
        std.process.exit(code);
    }
}
