//! The parts of the running app, for code that isn't handed them: the functions of `.lynz` files, job handlers,
//! scheduled tasks. The server of an app (`lynz/serve.zig`) fills this in before it starts and empties it when it ends.
const std = @import("std");

const db_mod = @import("../db/db.zig");
const queue_mod = @import("../queue/queue.zig");
const live_mod = @import("../live/live.zig");
const mail_mod = @import("../mail/mail.zig");
const cache_mod = @import("../cache/cache.zig");
const env_mod = @import("../config/env.zig");
const auth_mod = @import("../auth/auth.zig");
const activity_mod = @import("../dev/activity.zig");

pub var io: ?std.Io = null;
pub var allocator: ?std.mem.Allocator = null;
pub var production: bool = false;
/// The app's `APP_SECRET`, or a random one of this run in development.
pub var secret: []const u8 = "";

var db_ptr: std.atomic.Value(?*db_mod.Connection) = .init(null);
var queue_ptr: std.atomic.Value(?*queue_mod.Queue) = .init(null);
var live_ptr: std.atomic.Value(?*live_mod.LiveHub) = .init(null);
var auth_ptr: std.atomic.Value(?*auth_mod.AuthManager) = .init(null);

var mail_ptr: std.atomic.Value(?*mail_mod.Mailer) = .init(null);
var cache_ptr: std.atomic.Value(?*cache_mod.Cache) = .init(null);
var activity_ptr: std.atomic.Value(?*const activity_mod.Store) = .init(null);

/// What keeps the last mails and runs for Studio: in the app's server and its commands in development, else null.
pub fn activity() ?*const activity_mod.Store {
    return activity_ptr.load(.acquire);
}

pub fn setActivity(p: ?*const activity_mod.Store) void {
    activity_ptr.store(p, .release);
}

pub fn mailer() ?*mail_mod.Mailer {
    return mail_ptr.load(.acquire);
}

pub fn cache() ?*cache_mod.Cache {
    return cache_ptr.load(.acquire);
}

pub fn setMailer(p: ?*mail_mod.Mailer) void {
    mail_ptr.store(p, .release);
}

pub fn setCache(p: ?*cache_mod.Cache) void {
    cache_ptr.store(p, .release);
}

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

pub var env: ?*const env_mod.Env = null;
pub var environ: ?*const std.process.Environ.Map = null;

/// A setting of the app: from the environment of the process, else from `.env`. Empty counts as not set.
pub fn setting(key: []const u8) ?[]const u8 {
    const v = blk: {
        if (environ) |m| if (m.get(key)) |v| break :blk v;
        break :blk (env orelse return null).get(key) orelse return null;
    };
    return if (v.len == 0) null else v;
}

/// Seconds since 1970, from the app's clock.
pub fn nowSec() i64 {
    return secondsOf(io orelse return 1700000000);
}

/// The number that the system gives this process.
pub fn processId() u64 {
    return switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

/// Milliseconds since 1970, also in a program that gave no `io`.
pub fn milliseconds() i64 {
    const any = io orelse std.Io.Threaded.global_single_threaded.io();
    return @intCast(@divTrunc(std.Io.Clock.real.now(any).nanoseconds, std.time.ns_per_ms));
}

pub fn secondsOf(i: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(i).nanoseconds, std.time.ns_per_s));
}
