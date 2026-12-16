//! Embedded minified browser runtime assets for Lyn-Zig.
//! Compiled into the native binary via @embedFile; zero Node.js required at runtime.

pub const lyn_js: []const u8 = @embedFile("dist/lyn.js");
pub const blocks_js: []const u8 = @embedFile("dist/blocks.js");
pub const call_js: []const u8 = @embedFile("dist/call.js");
pub const components_js: []const u8 = @embedFile("dist/components.js");
pub const context_js: []const u8 = @embedFile("dist/context.js");
pub const hmr_js: []const u8 = @embedFile("dist/hmr.js");
pub const live_js: []const u8 = @embedFile("dist/live.js");
pub const nav_js: []const u8 = @embedFile("dist/nav.js");
pub const server_js: []const u8 = @embedFile("dist/server.js");
pub const zig_json: []const u8 = @embedFile("dist/zig.json");
pub const manifest_json: []const u8 = @embedFile("dist/manifest.json");
