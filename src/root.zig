//! Lyn-Zig: Zero-dependency full-stack JSX-in-Zig reactive web framework.
const std = @import("std");
pub const build_options = @import("lyn_build_options");
pub const version = build_options.version;

pub const runtime = @import("runtime/embed.zig");
pub const trace = @import("core/trace.zig");
pub const sync = @import("core/sync.zig");
pub const node = @import("core/node.zig");
pub const page = @import("core/page.zig");
pub const context = @import("core/context.zig");
pub const files = @import("core/files.zig");
pub const running = @import("core/running.zig");
pub const texts = @import("core/texts.zig");
pub const mask = @import("core/mask.zig");
pub const whence = @import("core/whence.zig");
pub const zindex = @import("ui/zindex.zig");

pub const request = @import("http/request.zig");
pub const response = @import("http/response.zig");
pub const router = @import("http/router.zig");
pub const middleware = @import("http/middleware.zig");
pub const rpc = @import("http/rpc.zig");
pub const app = @import("http/app.zig");
pub const server = @import("http/server.zig");
pub const http = @import("http/client.zig");
pub const outbound = @import("core/outbound.zig");
pub const wire = @import("http/wire.zig");
pub const security = @import("http/security.zig");
pub const fields = @import("http/fields.zig");

pub const jsx_parser = @import("compiler/jsx_parser.zig");
pub const directives = @import("compiler/directives.zig");
pub const compiler = @import("compiler/compiler.zig");
pub const project = @import("compiler/project.zig");
pub const zexpr = @import("compiler/zexpr.zig");
pub const codegen = @import("compiler/codegen.zig");
pub const graph = @import("compiler/graph.zig");
pub const lynz = @import("lynz/lynz.zig");

pub const env = @import("config/env.zig");
pub const validator = @import("validation/validator.zig");
pub const db = @import("db/db.zig");
pub const inspect = @import("db/inspect.zig");

pub const permissions = @import("auth/permissions.zig");
pub const auth = @import("auth/auth.zig");
pub const cache = @import("cache/cache.zig");
pub const storage = @import("storage/storage.zig");
pub const mail = @import("mail/mail.zig");
pub const queue = @import("queue/queue.zig");
pub const schedule = @import("schedule/schedule.zig");
pub const live = @import("live/live.zig");
pub const events = @import("events/events.zig");
pub const service = @import("service/mesh.zig");
pub const split = @import("service/split.zig");

pub const admin = @import("admin/admin.zig");
pub const hmr = @import("dev/hmr.zig");
pub const profiler = @import("dev/profiler.zig");
pub const redact = @import("dev/redact.zig");
pub const placeholders = @import("dev/placeholders.zig");
pub const dev_pages = @import("dev/pages.zig");
pub const people = @import("dev/people.zig");
pub const activity = @import("dev/activity.zig");
pub const studio_tasks = @import("dev/tasks.zig");
pub const studio_demo = @import("dev/demo.zig");
pub const demo_rules = @import("dev/demo_rules.zig");
pub const sandbox = @import("dev/sandbox.zig");
pub const studio = @import("dev/studio.zig");
pub const studio_contract = @import("dev/contract.zig");
pub const lsp = @import("lsp/server.zig");
pub const uikit = @import("ui/uikit.zig");
pub const ui_remote = @import("ui/remote.zig");
pub const crud = @import("ui/crud.zig");
pub const demo = @import("demo/demo_runtime.zig");
pub const testing = @import("testing/tester.zig");
pub const cli = @import("cli/cli.zig");

/// The page a component is rendered for (see docs/pages.md)
pub const title = lynz.title;
pub const meta = lynz.meta;
pub const currentRequest = lynz.currentRequest;
pub const serverContext = lynz.serverContext;

pub const Node = node.Node;
pub const Attr = node.Attr;
pub const Page = page.Page;
pub const ZIndex = zindex.ZIndex;
pub const Request = request.Request;
pub const Response = response.Response;
pub const UploadedFile = request.UploadedFile;
pub const App = app.App;
pub const HttpServer = server.HttpServer;

test {
    std.testing.refAllDecls(@This());
}

test "every file with tests is run" {
    const T = std.testing;
    const run = @import("builtin").test_functions;
    // Only when all of them were asked for: with a filter, a file whose tests it leaves out isn't in the program
    if (run.len < 200) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = T.io;
    var asked: std.ArrayList(u8) = .empty; // what build.zig and the tests that it lists name
    try asked.appendSlice(a, try std.Io.Dir.cwd().readFileAlloc(io, "build.zig", a, .limited(1 << 20)));
    var missing: usize = 0;
    for ([_][]const u8{ "tests", "src" }) |top| {
        var dir = try std.Io.Dir.cwd().openDir(io, top, .{ .iterate = true });
        defer dir.close(io);
        var tested: std.ArrayList([2][]const u8) = .empty;
        var walker = try dir.walk(a);
        while (try walker.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.path, ".zig")) continue;
            const text = try dir.readFileAlloc(io, e.path, a, .limited(4 << 20));
            if (top[0] == 't') try asked.appendSlice(a, text);
            if (std.mem.startsWith(u8, text, "test ") or std.mem.indexOf(u8, text, "\ntest \"") != null) try tested.append(a, .{ try a.dupe(u8, e.path), text });
        }
        try T.expect(tested.items.len > 5);
        for (tested.items) |f| {
            const found = if (top[0] == 't') for ([_][]const u8{ "\"tests/", "@import(\"" }) |before| {
                if (std.mem.indexOf(u8, asked.items, try std.mem.concat(a, u8, &.{ before, f[0], "\")" })) != null) break true;
            } else false else for (run) |t| {
                const module = try a.dupe(u8, f[0][0 .. f[0].len - ".zig".len]);
                std.mem.replaceScalar(u8, module, std.fs.path.sep, '.');
                if (std.mem.startsWith(u8, t.name, try std.fmt.allocPrint(a, "{s}.test.", .{module}))) break true;
            } else false;
            if (found) continue;
            missing += 1;
            std.debug.print("no test of {s}/{s} is run: name it in build.zig, or in a file that is run\n", .{ top, f[0] });
        }
    }
    try T.expectEqual(0, missing);
}
