//! The names of new migrations. `lynz make:migration`, `make:model`, `make:crud` and Studio take them from here.
const std = @import("std");

pub const Stamp = [17]u8;

/// `2026_12_22_101112`, in UTC: migrations run in the order of their names.
pub fn stamp(sec: u64) Stamp {
    const es: std.time.epoch.EpochSeconds = .{ .secs = sec };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    var buf: Stamp = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}_{d:0>2}_{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{ yd.year, md.month.numeric(), @as(u32, md.day_index) + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch unreachable;
    return buf;
}

/// The second that a name says, also in the older form `20261222_101112`. Null for others, like `001_create_users`.
fn secondOf(name: []const u8) ?u64 {
    var n: [6]u32 = undefined;
    var at: usize = 0;
    for (&n, [_]u8{ 4, 2, 2, 2, 2, 2 }, 0..) |*part, len, i| {
        // (a _ after the year, the month and the day, or only after the day)
        if (i > 0 and i < 4 and at < name.len and name[at] == '_') at += 1;
        if (at + len > name.len) return null;
        for (name[at..][0..len]) |c| if (!std.ascii.isDigit(c)) return null;
        part.* = std.fmt.parseInt(u32, name[at..][0..len], 10) catch return null;
        at += len;
    }
    if (at < name.len and std.ascii.isDigit(name[at])) return null;
    if (n[0] < 1970 or n[0] > 9000 or n[1] < 1 or n[1] > 12 or n[2] < 1 or n[3] > 23 or n[4] > 59 or n[5] > 59) return null;
    var days: u64 = n[2] - 1;
    for (1970..n[0]) |y| days += std.time.epoch.getDaysInYear(@intCast(y));
    for (1..n[1]) |m| days += std.time.epoch.getDaysInMonth(@intCast(n[0]), @fromBackingInt(@intCast(m)));
    return days * std.time.s_per_day + n[3] * 3600 + n[4] * 60 + n[5];
}

/// The name of a new migration in this folder begins with this: the time now, or the second after the newest one that is
/// there, so that it runs after it.
pub fn next(io: std.Io, folder: []const u8, at: u64) Stamp {
    var sec = at;
    var d = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return stamp(sec);
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| if (secondOf(e.name)) |s| {
        if (s >= sec) sec = s + 1;
    };
    return stamp(sec);
}

pub fn now(io: std.Io) u64 {
    return @intCast(@max(0, @divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s)));
}

test "a new migration comes after the ones that are there" {
    const T = std.testing;
    try T.expectEqualStrings("2026_12_24_231527", &stamp(1798154127));
    for ([_]struct { []const u8, ?u64 }{
        .{ "2026_12_24_231527_create_notes.sql", 1798154127 }, .{ "20261224_231527_create_notes.sql", 1798154127 },
        .{ "001_create_users.sql", null },                     .{ "2026_13_24_231527_x.sql", null },
        .{ "2026_12_24_2315271.sql", null },                   .{ "notes.sql", null },
        .{ "", null },                                         .{ "1970_01_01_000000", 0 },
    }) |c| try T.expectEqual(c[1], secondOf(c[0]));
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(T.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer T.allocator.free(dir);
    try T.expectEqualStrings("2026_12_24_231527", &next(T.io, dir, 1798154127));
    try T.expectEqualStrings("2026_12_24_231527", &next(T.io, "/no/such/folder", 1798154127));
    try tmp.dir.writeFile(T.io, .{ .sub_path = "001_create_users.sql", .data = "" });
    try tmp.dir.writeFile(T.io, .{ .sub_path = "2026_12_24_235959_a.sql", .data = "" });
    try tmp.dir.writeFile(T.io, .{ .sub_path = "20250101_000000_b.sql", .data = "" });
    try T.expectEqualStrings("2026_12_25_000000", &next(T.io, dir, 1798154127));
    try T.expect(std.mem.lessThan(u8, "20261224_231527", "2026_12_24_231527"));
}
