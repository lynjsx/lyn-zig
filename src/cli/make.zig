//! `lynz make:model`, `make:migration`, `make:crud`, `make:job` and `make:mail`: files that work as they are written,
//! and the lines in the app's setup (`"bootstrap"` in lyn.json) that make them part of the app.
const std = @import("std");
const project = @import("../compiler/project.zig");

const Field = struct {
    name: []const u8,
    kind: Kind,

    const Kind = enum { string, text, int, float, bool };

    fn zigType(f: Field) []const u8 {
        return switch (f.kind) {
            .string, .text => "[]const u8",
            .int => "i64",
            .float => "f64",
            .bool => "bool",
        };
    }

    fn sqlType(f: Field) []const u8 {
        return switch (f.kind) {
            .string, .text => "TEXT NOT NULL DEFAULT ''",
            .int, .bool => "INTEGER NOT NULL DEFAULT 0",
            .float => "REAL NOT NULL DEFAULT 0",
        };
    }

    fn valueTag(f: Field) []const u8 {
        return switch (f.kind) {
            .string, .text => "text",
            .int => "int",
            .float => "float",
            .bool => "bool_val",
        };
    }
};

const Make = struct {
    a: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    out: *std.Io.Writer,
    force: bool,
    cfg: *const project.ProjectConfig,

    fn path(self: *const Make, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.a, &.{ self.dir, rel });
    }

    fn read(self: *const Make, rel: []const u8) !?[]u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, try self.path(rel), self.a, .limited(1024 * 1024)) catch |err| if (err == error.FileNotFound) null else err;
    }

    /// False when the file is there already and `--force` wasn't given: nothing is overwritten by surprise.
    fn write(self: *const Make, rel: []const u8, text: []const u8) !bool {
        const full = try self.path(rel);
        if (!self.force) if (std.Io.Dir.cwd().access(self.io, full, .{})) |_| {
            try self.out.print("{s} exists: not changed (--force overwrites it)\n", .{rel});
            return false;
        } else |_| {};
        if (std.fs.path.dirname(full)) |d| try std.Io.Dir.cwd().createDirPath(self.io, d);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = text });
        try self.out.print("Created {s}\n", .{rel});
        return true;
    }

    /// The path of the setup file, made when the project has none.
    fn setupFile(self: *const Make) ![]const u8 {
        // (read again: the first of two files made together adds it)
        const cfg = try project.ProjectConfig.loadOrDefault(self.a, self.io, self.dir);
        if (cfg.bootstrap) |b| return b;
        const rel = boot_file;
        if (try self.read(rel) == null) {
            const full = try self.path(rel);
            try std.Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(full).?);
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = setup_template });
            try self.out.print("Created {s}\n", .{rel});
        }
        const json = try self.read("lyn.json") orelse "{}\n";
        const brace = std.mem.indexOfScalar(u8, json, '{') orelse return error.InvalidLynJson;
        const empty = for (json[brace + 1 ..]) |c| {
            if (c == '}') break true;
            if (!std.ascii.isWhitespace(c)) break false;
        } else return error.InvalidLynJson;
        const next = try std.fmt.allocPrint(self.a, "{s}\n  \"bootstrap\": \"{s}\"{s}{s}", .{ json[0 .. brace + 1], rel, if (empty) "\n" else ",", json[brace + 1 ..] });
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try self.path("lyn.json"), .data = next });
        try self.out.print("lyn.json: \"bootstrap\": \"{s}\"\n", .{rel});
        return rel;
    }

    /// Adds `pub const <name> = @import("<file>");` to the setup file and, for a job, the line that registers it. Says
    /// what to do by hand when the file isn't written the usual way.
    fn join(self: *const Make, name: []const u8, rel_file: []const u8, is_job: bool) !void {
        const setup = try self.setupFile();
        var text: []const u8 = try self.read(setup) orelse return error.BootstrapNotFound;
        const dir = std.fs.path.dirname(setup) orelse "";
        const from = if (std.mem.startsWith(u8, rel_file, dir) and dir.len > 0) rel_file[dir.len + 1 ..] else rel_file;
        const import = try std.fmt.allocPrint(self.a, "pub const {s} = @import(\"{s}\");\n", .{ name, from });
        const anchor = "const lyn = @import(\"lyn\");\n";
        if (std.mem.indexOf(u8, text, import[0 .. import.len - 1]) == null) {
            const at = (std.mem.indexOf(u8, text, anchor) orelse return self.byHand(setup, import)) + anchor.len;
            text = try std.mem.concat(self.a, u8, &.{ text[0..at], import, text[at..] });
        }
        const line = try std.fmt.allocPrint(self.a, "s.queue.on({s}.name, {s}.run);", .{ name, name });
        if (is_job and std.mem.indexOf(u8, text, line) == null) {
            const head = "pub fn setup(s: ";
            const at = blk: {
                const i = std.mem.indexOf(u8, text, head) orelse return self.byHand(setup, try std.fmt.allocPrint(self.a, "{s}    try {s}\n", .{ import, line }));
                break :blk (std.mem.indexOfPos(u8, text, i, "{\n") orelse return self.byHand(setup, line)) + 2;
            };
            text = try std.fmt.allocPrint(self.a, "{s}    try {s}\n{s}", .{ text[0..at], line, text[at..] });
            // `s` is used now
            if (std.mem.indexOf(u8, text, "    _ = s;")) |i| {
                const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse (text.len - 1);
                text = try std.mem.concat(self.a, u8, &.{ text[0..i], text[end + 1 ..] });
            }
        }
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try self.path(setup), .data = text });
        try self.out.print("{s}: {s} is part of the app\n", .{ setup, name });
    }

    fn byHand(self: *const Make, setup: []const u8, lines: []const u8) !void {
        try self.out.print("Add this to {s} yourself:\n{s}\n", .{ setup, lines });
    }

    fn migration(self: *const Make, name: []const u8, table: ?[]const u8, fields: []const Field) !void {
        // Only the date orders them: two people who each add one don't both get 004
        var sec: u64 = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
        // (two made in one second would run in the order of their names)
        while (try self.migrationWith(&stamp(sec), true)) sec += 1;
        const rel = try std.fmt.allocPrint(self.a, "{s}/{s}_{s}.sql", .{ self.cfg.migrations_dir, stamp(sec), name });
        var sql: std.ArrayList(u8) = .empty;
        if (table) |t| {
            try sql.print(self.a, "-- up\nCREATE TABLE {s} (\n    id INTEGER PRIMARY KEY AUTOINCREMENT,\n", .{t});
            for (fields) |f| try sql.print(self.a, "    {s} {s},\n", .{ f.name, f.sqlType() });
            try sql.print(self.a, "    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n\n-- down\nDROP TABLE {s};\n", .{t});
        } else try sql.appendSlice(self.a, "-- up\n-- (the change, in SQL)\n\n-- down\n-- (what undoes it: lynz migrate:rollback runs this)\n");
        _ = try self.write(rel, sql.items);
    }

    fn stamp(sec: u64) [15]u8 {
        const es: std.time.epoch.EpochSeconds = .{ .secs = sec };
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        const ds = es.getDaySeconds();
        var buf: [15]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "{d:0>4}{d:0>2}{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{ yd.year, md.month.numeric(), @as(u32, md.day_index) + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch unreachable;
        return buf;
    }

    /// Whether there is a migration whose file name starts or ends like this.
    fn migrationWith(self: *const Make, part: []const u8, at_start: bool) !bool {
        var d = std.Io.Dir.cwd().openDir(self.io, try self.path(self.cfg.migrations_dir), .{ .iterate = true }) catch return false;
        defer d.close(self.io);
        var it = d.iterate();
        while (try it.next(self.io)) |e| if (if (at_start) std.mem.startsWith(u8, e.name, part) else std.mem.endsWith(u8, e.name, part)) return true;
        return false;
    }

    fn model(self: *const Make, name: []const u8, table: []const u8, fields: []const Field) !void {
        const a = self.a;
        var t: std.ArrayList(u8) = .empty;
        try t.print(a, "const std = @import(\"std\");\nconst lyn = @import(\"lyn\");\n\n/// A row of `{s}`.\npub const Row = struct {{\n    id: i64,\n", .{table});
        for (fields) |f| try t.print(a, "    {s}: {s},\n", .{ f.name, f.zigType() });
        try t.appendSlice(a, "    created_at: []const u8,\n};\n\n/// What the app may write.\npub const Fields = struct {\n");
        for (fields) |f| try t.print(a, "    {s}: {s},\n", .{ f.name, f.zigType() });
        try t.print(a, "}};\n\npub const repo: lyn.db.ModelRepo = .{{\n    .table_name = \"{s}\",\n    .fillable = &columns,\n}};\n\nconst columns = [_][]const u8{{", .{table});
        for (fields, 0..) |f, i| try t.print(a, "{s}\"{s}\"", .{ if (i > 0) ", " else " ", f.name });
        try t.appendSlice(a, " };\n\nfn values(f: Fields) [columns.len]lyn.db.Value {\n    return .{\n");
        for (fields) |f| try t.print(a, "        .{{ .{s} = f.{s} }},\n", .{ f.valueTag(), f.name });
        try t.appendSlice(a,
            \\    };
            \\}
            \\
            \\/// Every row, by id. In a server function, `allocator` is the request's.
            \\pub fn list(allocator: std.mem.Allocator) ![]Row {
            \\    var res = try repo.all(allocator);
            \\    defer res.deinit();
            \\    return res.as(Row, allocator);
            \\}
            \\
            \\pub fn create(allocator: std.mem.Allocator, f: Fields) !i64 {
            \\    return repo.create(allocator, &columns, &values(f));
            \\}
            \\
            \\/// False when there is no such row.
            \\pub fn update(allocator: std.mem.Allocator, id: i64, f: Fields) !bool {
            \\    return repo.update(allocator, id, &columns, &values(f));
            \\}
            \\
            \\pub fn remove(id: i64) !void {
            \\    _ = try repo.softDelete(id);
            \\}
            \\
        );
        const rel = try std.fmt.allocPrint(a, "app/models/{s}.zig", .{name});
        _ = try self.write(rel, t.items);
        try self.join(name, rel, false);
    }

    fn crud(self: *const Make, name: []const u8, table: []const u8, fields: []const Field) !void {
        const a = self.a;
        var t: std.ArrayList(u8) = .empty;
        try t.print(a, "const std = @import(\"std\");\nconst lyn = @import(\"lyn\");\nconst {s} = @import(\"bootstrap\").{s};\n\n", .{ name, name });
        try t.print(a, "// //lyn:auth: only signed-in users get past these lines. Use //lyn:permission {s}.manage to let in fewer\n\n", .{table});
        // Numbers come from text fields: the server reads them, so "abc" is refused there
        try t.print(a, "//lyn:auth\npub fn save{s}(allocator: std.mem.Allocator, id: i64", .{name});
        for (fields) |f| try t.print(a, ", {s}: {s}", .{ f.name, if (f.kind == .bool) "bool" else "[]const u8" });
        try t.print(a, ") ![]{s}.Row {{\n", .{name});
        for (fields) |f| if (f.kind == .string or f.kind == .text) try t.print(a, "    if ({s}.len > {d}) return error.TooLong;\n", .{ f.name, @as(u32, if (f.kind == .string) 255 else 20_000) });
        try t.print(a, "    const fields: {s}.Fields = .{{\n", .{name});
        for (fields) |f| switch (f.kind) {
            .int => try t.print(a, "        .{s} = if ({s}.len == 0) 0 else try std.fmt.parseInt(i64, {s}, 10),\n", .{ f.name, f.name, f.name }),
            .float => try t.print(a, "        .{s} = if ({s}.len == 0) 0 else try std.fmt.parseFloat(f64, {s}),\n", .{ f.name, f.name, f.name }),
            else => try t.print(a, "        .{s} = {s},\n", .{ f.name, f.name }),
        };
        try t.print(a, "    }};\n    if (id == 0) {{\n        _ = try {s}.create(allocator, fields);\n    }} else if (!try {s}.update(allocator, id, fields)) return error.NotFound;\n    return {s}.list(allocator);\n}}\n\n", .{ name, name, name });
        try t.print(a, "//lyn:auth\npub fn remove{s}(allocator: std.mem.Allocator, id: i64) ![]{s}.Row {{\n    try {s}.remove(id);\n    return {s}.list(allocator);\n}}\n\n", .{ name, name, name, name });

        try t.print(a, "//lyn:route GET /{s}\n//lyn:auth\npub fn {s}Page(allocator: std.mem.Allocator) !lyn.Node {{\n    var rows = lyn.state(try {s}.list(allocator));\n    var editing = lyn.state(0);\n", .{ table, name, name });
        for (fields) |f| try t.print(a, "    var {s} = lyn.state({s});\n", .{ f.name, if (f.kind == .bool) "false" else "\"\"" });
        try t.print(a, "    lyn.title(\"{s}\");\n    return (\n        <main>\n            <h1>{s}</h1>\n            <form onSubmit={{(e) => {{ e.preventDefault(); rows = save{s}(editing", .{ table, table, name });
        for (fields) |f| try t.print(a, ", {s}", .{f.name});
        try t.appendSlice(a, "); editing = 0;");
        for (fields) |f| try t.print(a, " {s} = {s};", .{ f.name, if (f.kind == .bool) "false" else "\"\"" });
        try t.appendSlice(a, " }}>\n");
        for (fields) |f| {
            try t.print(a, "                <label>{s} ", .{f.name});
            switch (f.kind) {
                .bool => try t.print(a, "<input type=\"checkbox\" checked={{{s}}} onChange={{(e) => {s} = e.target.checked}} />", .{ f.name, f.name }),
                .text => try t.print(a, "<textarea value={{{s}}} onInput={{(e) => {s} = e.target.value}}></textarea>", .{ f.name, f.name }),
                else => try t.print(a, "<input {s}value={{{s}}} onInput={{(e) => {s} = e.target.value}} />", .{ if (f.kind == .string) "" else "inputmode=\"decimal\" ", f.name, f.name }),
            }
            try t.appendSlice(a, "</label>\n");
        }
        try t.appendSlice(a, "                <button type=\"submit\">{if (editing == 0) \"Add\" else \"Save\"}</button>\n            </form>\n            <table>\n                <thead><tr>");
        for (fields) |f| try t.print(a, "<th>{s}</th>", .{f.name});
        try t.appendSlice(a, "<th></th></tr></thead>\n                <tbody>{lyn.map(rows, (r) => <tr key={r.id}>");
        for (fields) |f| switch (f.kind) {
            .bool => try t.print(a, "<td>{{if (r.{s}) \"yes\" else \"no\"}}</td>", .{f.name}),
            else => try t.print(a, "<td>{{r.{s}}}</td>", .{f.name}),
        };
        try t.appendSlice(a, "<td><button type=\"button\" onClick={() => { editing = r.id;");
        for (fields) |f| switch (f.kind) {
            .int, .float => try t.print(a, " {s} = \"\" ++ r.{s};", .{ f.name, f.name }),
            else => try t.print(a, " {s} = r.{s};", .{ f.name, f.name }),
        };
        try t.print(a, " }}}}>Edit</button> <button type=\"button\" onClick={{() => rows = remove{s}(r.id)}}>Delete</button></td></tr>)}}</tbody>\n            </table>\n        </main>\n    );\n}}\n", .{name});
        if (try self.write(try std.fmt.allocPrint(a, "{s}/{s}.lynz", .{ self.cfg.pages_dir orelse self.cfg.sources_dir, table }), t.items))
            try self.out.print("Next: lynz migrate, then open /{s}. Its functions and page ask for a signed-in user (//lyn:auth).\n", .{table});
    }

    fn job(self: *const Make, name: []const u8, snake: []const u8) !void {
        const rel = try std.fmt.allocPrint(self.a, "app/jobs/{s}.zig", .{name});
        _ = try self.write(rel, try std.fmt.allocPrint(self.a,
            \\const std = @import("std");
            \\const lyn = @import("lyn");
            \\
            \\pub const name = "{s}";
            \\
            \\/// What the job needs to know. Kept as JSON until it runs: numbers and text, no pointers to live things.
            \\pub const Args = struct {{ id: i64 }};
            \\
            \\/// Runs in `lynz queue:work`. An error makes it run again, up to three times in all.
            \\pub fn run(job: *lyn.queue.JobContext, args: Args) !void {{
            \\    std.log.info("{{s}}: {{d}}", .{{ name, args.id }});
            \\    try job.progress(100, "Done", null);
            \\}}
            \\
            \\/// Queues one. The result is for `lyn.liveJob(ref)` in a component, which follows it.
            \\pub fn dispatch(allocator: std.mem.Allocator, args: Args) ![]u8 {{
            \\    return lyn.queue.dispatch(allocator, name, args, .{{}});
            \\}}
            \\
        , .{snake}));
        try self.join(name, rel, true);
    }

    fn mail(self: *const Make, name: []const u8) !void {
        const rel = try std.fmt.allocPrint(self.a, "app/mail/{s}.zig", .{name});
        _ = try self.write(rel, try std.fmt.allocPrint(self.a,
            \\const std = @import("std");
            \\const lyn = @import("lyn");
            \\
            \\const el = lyn.node.el;
            \\const text = lyn.node.text;
            \\
            \\/// Text in it is escaped, whatever a visitor typed.
            \\pub fn view(name: []const u8) lyn.Node {{
            \\    return el("main", &.{{}}, &.{{
            \\        el("h1", &.{{}}, &.{{text("{s}")}}),
            \\        el("p", &.{{}}, &.{{ text("Hello "), text(name) }}),
            \\    }});
            \\}}
            \\
            \\/// Queues the mail: `lynz queue:work` sends it, as MAIL_DRIVER in .env says.
            \\pub fn send(allocator: std.mem.Allocator, to: []const u8, name: []const u8) !void {{
            \\    const html = try lyn.mail.render(allocator, view, .{{name}});
            \\    defer allocator.free(html);
            \\    try lyn.mail.queue(allocator, .{{ .to = to, .subject = "{s}", .html_body = html }}, .{{}});
            \\}}
            \\
        , .{ name, name }));
        try self.join(name, rel, false);
    }
};

/// The file of the app's setup in projects that have none.
pub const boot_file = "app/boot.zig";

pub const setup_template =
    \\const lyn = @import("lyn");
    \\
    \\/// Runs when the app starts, in every process of it: the server, `lynz queue:work`, `lynz schedule:work`, a test.
    \\/// Users, jobs, scheduled tasks and middlewares are told to the app here (docs/projects.md).
    \\pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    \\    _ = s; // (remove this line when you use s)
    \\}
    \\
;

fn snakeOf(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c) and i > 0 and !std.ascii.isUpper(name[i - 1])) try out.append(a, '_');
        try out.append(a, std.ascii.toLower(c));
    }
    return out.items;
}

fn tableOf(a: std.mem.Allocator, snake: []const u8) ![]const u8 {
    if (snake.len > 1 and snake[snake.len - 1] == 'y' and std.mem.indexOfScalar(u8, "aeiou", snake[snake.len - 2]) == null)
        return std.fmt.allocPrint(a, "{s}ies", .{snake[0 .. snake.len - 1]});
    for ([_][]const u8{ "s", "x", "ch", "sh" }) |e| if (std.mem.endsWith(u8, snake, e)) return std.fmt.allocPrint(a, "{s}es", .{snake});
    return std.fmt.allocPrint(a, "{s}s", .{snake});
}

fn nameOk(s: []const u8) bool {
    if (s.len == 0 or s.len > 60 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn fieldOf(arg: []const u8) !Field {
    const colon = std.mem.indexOfScalar(u8, arg, ':') orelse arg.len;
    const name = arg[0..colon];
    const kind = if (colon == arg.len) .string else std.meta.stringToEnum(Field.Kind, arg[colon + 1 ..]) orelse return error.UnknownType;
    if (!nameOk(name) or std.zig.Token.getKeyword(name) != null or std.zig.primitives.isPrimitive(name)) return error.BadName;
    for (name) |c| if (std.ascii.isUpper(c)) return error.BadName;
    // Names the generated code has for something else, and the columns every table gets
    for ([_][]const u8{ "id", "created_at", "rows", "editing", "allocator", "fields", "std", "lyn", "columns", "values", "repo", "list" }) |t| if (std.mem.eql(u8, t, name)) return error.BadName;
    return .{ .name = name, .kind = kind };
}

pub fn run(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var words: std.ArrayList([]const u8) = .empty;
    var force = false;
    for (args) |w| {
        if (std.mem.eql(u8, w, "--force")) force = true else if (!std.mem.startsWith(u8, w, "--")) try words.append(a, w);
    }
    const what = std.meta.stringToEnum(enum { model, migration, crud, job, mail }, cmd["make:".len..]) orelse {
        try out.print("Unknown command: {s} (make:model, make:migration, make:crud, make:job, make:mail)\n", .{cmd});
        return 1;
    };
    if (words.items.len == 0 or !nameOk(words.items[0])) {
        try out.print("Usage: lynz {s} {s}{s} [--force]\n", .{ cmd, if (what == .migration) "create_notes" else "Note", switch (what) {
            .model, .migration, .crud => " [title:string body:text count:int price:float done:bool]",
            else => "",
        } });
        return 1;
    }
    var fields: std.ArrayList(Field) = .empty;
    for (words.items[1..]) |w| {
        const f = fieldOf(w) catch |err| {
            try out.print("{s}: {s}\n", .{ w, if (err == error.UnknownType) "the type is string, text, int, float or bool" else "a field can't be called that (lower case letters, digits and _; no Zig word; id and created_at are there already)" });
            return 1;
        };
        for (fields.items) |g| if (std.mem.eql(u8, g.name, f.name)) {
            try out.print("{s} is there twice\n", .{f.name});
            return 1;
        };
        try fields.append(a, f);
    }
    const cfg = try project.ProjectConfig.loadOrDefault(a, io, dir);
    for (cfg.problems.items) |p| try out.print("{s}\n", .{p.message});
    for (cfg.notices.items) |n| try out.print("{s}\n", .{n});
    const m: Make = .{ .a = a, .io = io, .dir = dir, .out = out, .force = force, .cfg = &cfg };
    const given = words.items[0];
    if (what == .migration) {
        const snake = try snakeOf(a, given);
        const table: ?[]const u8 = if (std.mem.startsWith(u8, snake, "create_") and snake.len > 7) snake[7..] else null;
        try m.migration(snake, table, fields.items);
        return 0;
    }
    const name = try a.dupe(u8, given);
    name[0] = std.ascii.toUpper(name[0]);
    const snake = try snakeOf(a, name);
    const table = try tableOf(a, snake);
    switch (what) {
        .model, .crud => {
            if (fields.items.len == 0) try fields.append(a, .{ .name = "title", .kind = .string });
            const mig = try std.fmt.allocPrint(a, "create_{s}", .{table});
            // (made twice, it doesn't create the table twice)
            if (!try m.migrationWith(try std.fmt.allocPrint(a, "_{s}.sql", .{mig}), false)) try m.migration(mig, table, fields.items);
            try m.model(name, table, fields.items);
            if (what == .crud) try m.crud(name, table, fields.items);
        },
        .job => try m.job(name, snake),
        .mail => try m.mail(name),
        .migration => unreachable,
    }
    return 0;
}

test "make: names, and files that join the app's setup once" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("order_items", try tableOf(a, try snakeOf(a, "OrderItem")));
    try t.expectEqualStrings("categories", try tableOf(a, "category"));
    try t.expectEqualStrings("boxes", try tableOf(a, "box"));
    for ([_][]const u8{ "id:int", "a:blob", "const", "x;DROP", "Title", "u8" }) |bad| if (fieldOf(bad)) |_| return error.TestUnexpectedResult else |_| {};

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "lyn.json", .data = "{\n  \"sources\": \"ui\"\n}\n" });
    var w: std.Io.Writer.Allocating = .init(a);
    try t.expectEqual(@as(u8, 0), try run(a, t.io, dir, "make:job", &.{"SendReport"}, &w.writer));
    try t.expectEqual(@as(u8, 0), try run(a, t.io, dir, "make:crud", &.{ "Note", "title:string", "done:bool" }, &w.writer));
    const again = w.written().len;
    try t.expectEqual(@as(u8, 0), try run(a, t.io, dir, "make:job", &.{"SendReport"}, &w.writer));
    try t.expect(std.mem.indexOf(u8, w.written()[again..], "exists: not changed") != null);
    const setup = try tmp.dir.readFileAlloc(t.io, "app/boot.zig", a, .limited(10_000));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, setup, "try s.queue.on(SendReport.name, SendReport.run);"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, setup, "pub const Note = @import(\"models/Note.zig\");"));
    try t.expect(std.mem.indexOf(u8, setup, "_ = s;") == null);
    const cfg = try tmp.dir.readFileAlloc(t.io, "lyn.json", a, .limited(10_000));
    try t.expectEqualStrings("app/boot.zig", (try std.json.parseFromSliceLeaky(struct { bootstrap: []const u8, sources: []const u8 }, a, cfg, .{})).bootstrap);
    try t.expectEqual(@as(u8, 1), try run(a, t.io, dir, "make:model", &.{"../evil"}, &w.writer));
}
