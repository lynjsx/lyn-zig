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
