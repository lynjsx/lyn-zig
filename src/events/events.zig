//! In-process Domain Event Bus (`EventBus`) and Real-Time Broadcast Hub (`BroadcastHub`) over SSE/WS.
const std = @import("std");
const Request = @import("../http/request.zig").Request;
const Response = @import("../http/response.zig").Response;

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

pub const EventBus = struct {
    allocator: std.mem.Allocator,
    listeners: std.ArrayList(ListenerEntry) = .empty,
    faked: bool = false,
    recorded: std.ArrayList(DispatchedEvent) = .empty,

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
        try self.recorded.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, event_name),
            .payload = try self.allocator.dupe(u8, payload_json),
        });
        if (self.faked) return;
        for (self.listeners.items) |l| {
            if (std.mem.eql(u8, l.event_name, "*") or std.mem.eql(u8, l.event_name, event_name)) {
                l.callback(l.ctx, event_name, payload_json);
            }
        }
    }

    pub fn assertDispatched(self: *const EventBus, event_name: []const u8) bool {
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

pub const BroadcastHub = struct {
    allocator: std.mem.Allocator,
    messages: std.ArrayList(BroadcastMessage) = .empty,
    allowed_origins: []const []const u8 = &.{},

    pub fn init(allocator: std.mem.Allocator) BroadcastHub {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BroadcastHub) void {
        for (self.messages.items) |*m| m.deinit(self.allocator);
        self.messages.deinit(self.allocator);
    }

    pub fn publish(self: *BroadcastHub, channel: []const u8, event: []const u8, data_json: []const u8) !void {
        if (self.messages.items.len >= 512) {
            var old = self.messages.orderedRemove(0);
            old.deinit(self.allocator);
        }
        try self.messages.append(self.allocator, .{
            .channel = try self.allocator.dupe(u8, channel),
            .event = try self.allocator.dupe(u8, event),
            .data = try self.allocator.dupe(u8, data_json),
        });
    }

    pub fn handleSse(raw_ctx: ?*anyopaque, req: *Request) anyerror!Response {
        const self: *BroadcastHub = @ptrCast(@alignCast(raw_ctx.?));
        const ch = req.query("channel") orelse "public";
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(req.allocator);
        for (self.messages.items) |m| {
            if (std.mem.eql(u8, m.channel, ch)) {
                try out.appendSlice(req.allocator, "event: ");
                try out.appendSlice(req.allocator, m.event);
                try out.appendSlice(req.allocator, "\ndata: ");
                try out.appendSlice(req.allocator, m.data);
                try out.appendSlice(req.allocator, "\n\n");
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
    try hub.publish("chat", "msg", "{\"text\":\"hi\"}");
    var req = try Request.init(allocator, "GET", "/_lyn/events?channel=chat");
    defer req.deinit();
    var res = try BroadcastHub.handleSse(&hub, &req);
    defer res.deinit();
    try std.testing.expect(std.mem.indexOf(u8, res.body, "event: msg") != null);
}
