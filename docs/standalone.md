# Standalone Native Zig Binaries

Because Lyn-Zig embeds the entire minified browser runtime (`runtime/dist/*`) via `@embedFile`, your compiled `ReleaseFast` Zig executable is a single self-contained binary with zero Node.js and zero external runtime dependencies.

## Embedding `lyn.App` & `lyn.HttpServer`

```zig
const std = @import("std");
const lyn = @import("lyn");

fn indexPage(_: ?*anyopaque, req: *lyn.Request) !lyn.Response {
    var pg = lyn.Page.init(req.allocator);
    defer pg.deinit();
    pg.setTitle("Native Zig Production App");
    const body = try lyn.node.render(req.allocator, lyn.node.el("main", &.{}, &.{
        lyn.node.el("h1", &.{}, &.{lyn.node.text("Hello from native Zig!")}),
    }));
    defer req.allocator.free(body);
    return lyn.Response.htmlOwned(req.allocator, 200, try pg.renderDocument(req.allocator, body));
}

pub fn main(init: std.process.Init) !void {
    var app = lyn.App.init(init.gpa);
    defer app.deinit();

    var sec: lyn.middleware.SecurityHeaders = .{};
    try app.use("SecurityHeaders", lyn.middleware.SecurityHeaders.handle, &sec);
    try app.routes.addPage("/", "Index", indexPage, null);

    var srv = lyn.HttpServer.init(init.gpa, init.io, &app, .{ .host = "0.0.0.0", .port = 8080 });
    try srv.listenAndServe();
}
```

## Production Release Build

```bash
./bin/lynz check
./bin/lynz cache
zig build -Doptimize=ReleaseFast
./zig-out/bin/lynz serve --port 8080
```
