//! In-process Domain Event Bus (`EventBus`) and Real-Time Broadcast Hub (`BroadcastHub`) over SSE/WS.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;
const sync_mod = @import("../core/sync.zig");
const live_mod = @import("../live/live.zig");

pub const ChannelRule = live_mod.ChannelRule;
pub const ChannelGuardFn = live_mod.ChannelGuardFn;

pub const EventListenerFn = *const fn (ctx: ?*anyopaque, event_name: []const u8, payload_json: []const u8) void;

pub const ListenerEntry = struct {
    event_name: []const u8,
    callback: EventListenerFn,
    ctx: ?*anyopaque = null,
};

pub const DispatchedEvent = struct {
    name: []u8,
    payload: []u8,

    pub fn deinit(self: *DispatchedEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.payload);
    }
};

/// Thread-safe. Listeners run on the dispatching thread without the lock held; register them before serving.
pub const EventBus = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    listeners: std.ArrayList(ListenerEntry) = .empty,
    faked: bool = false,
    /// For tests: all events after `fake()`, otherwise the last `max_recorded`.
    recorded: std.ArrayList(DispatchedEvent) = .empty,

    pub const max_recorded = 256;

    pub fn init(allocator: std.mem.Allocator) EventBus {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *EventBus) void {
        self.listeners.deinit(self.allocator);
        for (self.recorded.items) |*r| r.deinit(self.allocator);
        self.recorded.deinit(self.allocator);
    }

    pub fn listen(self: *EventBus, event_name: []const u8, cb: EventListenerFn, ctx: ?*anyopaque) !void {
        try self.listeners.append(self.allocator, .{ .event_name = event_name, .callback = cb, .ctx = ctx });
    }

    pub fn fake(self: *EventBus) void {
        self.faked = true;
    }

    pub fn dispatch(self: *EventBus, event_name: []const u8, payload_json: []const u8) !void {
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (!self.faked and self.recorded.items.len >= max_recorded) {
                var old = self.recorded.orderedRemove(0);
                old.deinit(self.allocator);
            }
            const name = try self.allocator.dupe(u8, event_name);
            errdefer self.allocator.free(name);
            const payload = try self.allocator.dupe(u8, payload_json);
            errdefer self.allocator.free(payload);
            try self.recorded.append(self.allocator, .{ .name = name, .payload = payload });
        }
        if (self.faked) return;
        for (self.listeners.items) |l| {
            if (std.mem.eql(u8, l.event_name, "*") or std.mem.eql(u8, l.event_name, event_name)) {
                l.callback(l.ctx, event_name, payload_json);
            }
        }
    }

    pub fn assertDispatched(self: *EventBus, event_name: []const u8) bool {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.recorded.items) |r| {
            if (std.mem.eql(u8, r.name, event_name)) return true;
        }
        return false;
    }
};

pub const BroadcastMessage = struct {
    channel: []u8,
    event: []u8,
    data: []u8,

    pub fn deinit(self: *BroadcastMessage, allocator: std.mem.Allocator) void {
        allocator.free(self.channel);
        allocator.free(self.event);
        allocator.free(self.data);
    }
};

/// Channels are deny-by-default like `LiveHub` (H-19): register `channel(pattern, guard, ctx)` rules; a request
/// for a channel no rule matches gets 403. Thread-safe.
pub const BroadcastHub = struct {
    allocator: std.mem.Allocator,
    mu: sync_mod.Mutex = .{},
    messages: std.ArrayList(BroadcastMessage) = .empty,
    rules: std.ArrayList(ChannelRule) = .empty,
    allowed_origins: []const []const u8 = &.{},

    pub fn init(allocator: std.mem.Allocator) BroadcastHub {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BroadcastHub) void {
        for (self.messages.items) |*m| m.deinit(self.allocator);
        self.messages.deinit(self.allocator);
        self.rules.deinit(self.allocator);
    }

    /// Allows subscribing to channels matching `pattern` (`"chat"`, `"room:*"`), optionally behind a guard.
    pub fn channel(self: *BroadcastHub, pattern: []const u8, guard: ?ChannelGuardFn, ctx: ?*anyopaque) !void {
        self.mu.lock();
        defer self.mu.unlock();
        try self.rules.append(self.allocator, .{ .pattern = pattern, .guard = guard, .ctx = ctx });
    }

    pub fn authorize(self: *BroadcastHub, req: *const Request, ch_name: []const u8) bool {
        self.mu.lock();
        const rules = self.rules.items;
        var matched: ?ChannelRule = null;
        for (rules) |rule| {
            if (live_mod.patternMatches(rule.pattern, ch_name)) {
                matched = rule;
                break;
            }
        }
        self.mu.unlock();
        const rule = matched orelse return false;
        if (rule.guard) |g| return g(rule.ctx, req, ch_name);
        return true;
    }

    /// Event names can't hold CR/LF (they would forge SSE fields); data with newlines is sent as several
    /// `data:` lines, which SSE joins back.
    pub fn publish(self: *BroadcastHub, channel_name: []const u8, event: []const u8, data_json: []const u8) !void {
        if (std.mem.indexOfAny(u8, event, "\r\n\x00") != null or std.mem.indexOfAny(u8, channel_name, "\r\n\x00") != null) return error.InvalidEventName;
        self.mu.lock();
        defer self.mu.unlock();
        if (self.messages.items.len >= 512) {
            var old = self.messages.orderedRemove(0);
            old.deinit(self.allocator);
        }
        try self.messages.append(self.allocator, .{
            .channel = try self.allocator.dupe(u8, channel_name),
            .event = try self.allocator.dupe(u8, event),
            .data = try self.allocator.dupe(u8, data_json),
        });
    }

    pub fn handleSse(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *BroadcastHub = @ptrCast(@alignCast(raw_ctx.?));
        const ch = req.query("channel") orelse return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing channel query param\"}");
        if (ch.len == 0) return Response.jsonRaw(req.allocator, 400, "{\"error\":\"Missing channel query param\"}");
        if (!self.authorize(req, ch)) return Response.jsonRaw(req.allocator, 403, "{\"error\":\"Forbidden broadcast channel\"}");
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(req.allocator);
        self.mu.lock();
        defer self.mu.unlock();
        for (self.messages.items) |m| {
            if (std.mem.eql(u8, m.channel, ch)) {
                try out.appendSlice(req.allocator, "event: ");
                try out.appendSlice(req.allocator, m.event);
                try out.append(req.allocator, '\n');
                var lines = std.mem.splitAny(u8, m.data, "\r\n");
                while (lines.next()) |line| {
                    try out.appendSlice(req.allocator, "data: ");
                    try out.appendSlice(req.allocator, line);
                    try out.append(req.allocator, '\n');
                }
                try out.append(req.allocator, '\n');
            }
        }
        return Response.sse(req.allocator, out.items);
    }
};

fn onOrderCreated(ctx: ?*anyopaque, _: []const u8, _: []const u8) void {
    const p: *usize = @ptrCast(@alignCast(ctx.?));
    p.* += 1;
}

test "EventBus dispatch/fake and BroadcastHub SSE stream" {
    const allocator = std.testing.allocator;
    var bus = EventBus.init(allocator);
    defer bus.deinit();
    var hits: usize = 0;
    try bus.listen("order.created", onOrderCreated, &hits);
    try bus.dispatch("order.created", "{\"id\":1}");
    try std.testing.expectEqual(@as(usize, 1), hits);
    try std.testing.expect(bus.assertDispatched("order.created"));

    var hub = BroadcastHub.init(allocator);
    defer hub.deinit();
    try hub.channel("chat", null, null);
    try hub.publish("chat", "msg", "{\"text\":\"hi\"}");
    var req = try Request.init(allocator, "GET", "/_lyn/events?channel=chat");
    defer req.deinit();
    var res = try BroadcastHub.handleSse(&hub, &req);
    defer res.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res.body, "event: msg") != null);
}

fn denyAll(_: ?*anyopaque, _: *const Request, _: []const u8) bool {
    return false;
}

test "BroadcastHub channels are deny-by-default and SSE frames can't be forged (H-19)" {
    const allocator = std.testing.allocator;
    var hub = BroadcastHub.init(allocator);
    defer hub.deinit();
    try hub.publish("private:42", "secret", "{\"x\":1}");
    try hub.channel("public", null, null);
    try hub.channel("room:*", denyAll, null);

    inline for (.{ "/_lyn/events?channel=private:42", "/_lyn/events?channel=room:1", "/_lyn/events" }, .{ 403, 403, 400 }) |url, want| {
        var req = try Request.init(allocator, "GET", url);
        defer req.deinit();
        var res = try BroadcastHub.handleSse(&hub, &req);
        defer res.deinit();
        try std.testing.expectEqual(@as(u16, want), res.status);
    }

    try std.testing.expectError(error.InvalidEventName, hub.publish("public", "msg\ndata: forged", "{}"));
    try hub.publish("public", "msg", "line1\n\nevent: forged\ndata: x");
    var req = try Request.init(allocator, "GET", "/_lyn/events?channel=public");
    defer req.deinit();
    var res = try BroadcastHub.handleSse(&hub, &req);
    defer res.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\nevent: forged") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "data: event: forged\n") != null);
}

test "events are recorded without growing for ever, and from several threads (H-36)" {
    var bus = EventBus.init(std.heap.smp_allocator);
    defer bus.deinit();
    const Worker = struct {
        fn run(b: *EventBus) void {
            for (0..1000) |_| b.dispatch("order.created", "{}") catch {};
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{&bus});
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, EventBus.max_recorded), bus.recorded.items.len);
}
