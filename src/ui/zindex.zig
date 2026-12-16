//! Semantic Z-Index Stacking Layer Manager with SSR + browser parity.
//! Mirrors `runtime/zig.js` (`__pe.zig.zIndex*`) and `phpeir/src/Ui/ZIndex.php`.
const std = @import("std");

pub const Layer = enum(usize) {
    base = 0,
    sticky = 1,
    dropdown = 2,
    overlay = 3,
    drawer = 4,
    modal = 5,
    popover = 6,
    toast = 7,
    tooltip = 8,

    pub fn baseValue(self: Layer) i32 {
        return switch (self) {
            .base => 0,
            .sticky => 100,
            .dropdown => 200,
            .overlay => 300,
            .drawer => 400,
            .modal => 500,
            .popover => 600,
            .toast => 700,
            .tooltip => 800,
        };
    }

    pub fn fromName(name: []const u8) Layer {
        if (std.ascii.eqlIgnoreCase(name, "sticky")) return .sticky;
        if (std.ascii.eqlIgnoreCase(name, "dropdown")) return .dropdown;
        if (std.ascii.eqlIgnoreCase(name, "overlay")) return .overlay;
        if (std.ascii.eqlIgnoreCase(name, "drawer")) return .drawer;
        if (std.ascii.eqlIgnoreCase(name, "modal")) return .modal;
        if (std.ascii.eqlIgnoreCase(name, "popover")) return .popover;
        if (std.ascii.eqlIgnoreCase(name, "toast")) return .toast;
        if (std.ascii.eqlIgnoreCase(name, "tooltip")) return .tooltip;
        return .base;
    }
};

pub const ZIndex = struct {
    stacks: [9]i32 = @splat(0),

    pub fn init() ZIndex {
        return .{};
    }

    pub fn value(layer: Layer, offset: i32) i32 {
        return layer.baseValue() + offset;
    }

    pub fn valueByName(name: []const u8, offset: i32) i32 {
        return Layer.fromName(name).baseValue() + offset;
    }

    pub fn next(self: *ZIndex, layer: Layer) i32 {
        const idx = @intFromEnum(layer);
        self.stacks[idx] += 1;
        return layer.baseValue() + self.stacks[idx];
    }

    pub fn current(self: *const ZIndex, layer: Layer) i32 {
        const idx = @intFromEnum(layer);
        return layer.baseValue() + self.stacks[idx];
    }

    pub fn release(self: *ZIndex, layer: Layer) i32 {
        const idx = @intFromEnum(layer);
        if (self.stacks[idx] > 0) self.stacks[idx] -= 1;
        return layer.baseValue() + self.stacks[idx];
    }

    pub fn reset(self: *ZIndex) void {
        self.stacks = @splat(0);
    }
};

test "semantic z-index stacking layers" {
    var z = ZIndex.init();
    try std.testing.expectEqual(@as(i32, 500), ZIndex.value(.modal, 0));
    try std.testing.expectEqual(@as(i32, 501), z.next(.modal));
    try std.testing.expectEqual(@as(i32, 502), z.next(.modal));
    try std.testing.expectEqual(@as(i32, 502), z.current(.modal));
    try std.testing.expectEqual(@as(i32, 501), z.release(.modal));
    try std.testing.expectEqual(@as(i32, 800), ZIndex.valueByName("tooltip", 0));
    z.reset();
    try std.testing.expectEqual(@as(i32, 500), z.current(.modal));
}
