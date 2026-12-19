//! The parts of the running app, for code that isn't handed them: the functions of `.lynz` files, job handlers,
//! scheduled tasks. The server of an app (`lynz/serve.zig`) fills this in before it starts and empties it when it ends.
const std = @import("std");

const db_mod = @import("../db/db.zig");
const queue_mod = @import("../queue/queue.zig");
const live_mod = @import("../live/live.zig");
const auth_mod = @import("../auth/auth.zig");

pub var io: ?std.Io = null;
pub var allocator: ?std.mem.Allocator = null;
pub var production: bool = false;
/// The app's `APP_SECRET`, or a random one of this run in development.
pub var secret: []const u8 = "";

var db_ptr: std.atomic.Value(?*db_mod.Connection) = .init(null);
var queue_ptr: std.atomic.Value(?*queue_mod.Queue) = .init(null);
var live_ptr: std.atomic.Value(?*live_mod.LiveHub) = .init(null);
var auth_ptr: std.atomic.Value(?*auth_mod.AuthManager) = .init(null);

pub fn db() ?*db_mod.Connection {
    return db_ptr.load(.acquire);
}

pub fn queue() ?*queue_mod.Queue {
    return queue_ptr.load(.acquire);
}

pub fn live() ?*live_mod.LiveHub {
    return live_ptr.load(.acquire);
}

pub fn auth() ?*auth_mod.AuthManager {
    return auth_ptr.load(.acquire);
}

pub fn setDb(p: ?*db_mod.Connection) void {
    db_ptr.store(p, .release);
}

pub fn setQueue(p: ?*queue_mod.Queue) void {
    queue_ptr.store(p, .release);
}

pub fn setLive(p: ?*live_mod.LiveHub) void {
    live_ptr.store(p, .release);
}

pub fn setAuth(p: ?*auth_mod.AuthManager) void {
    auth_ptr.store(p, .release);
}

/// Seconds since 1970, from the app's clock.
pub fn nowSec() i64 {
    return secondsOf(io orelse return 1700000000);
}

pub fn secondsOf(i: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(i).nanoseconds, std.time.ns_per_s));
}
