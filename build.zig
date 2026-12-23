const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const enable_sqlite = b.option(
        bool,
        "sqlite",
        "Link system libsqlite3 for native SQLite3 database support (default: true)",
    ) orelse true;

    const build_options = b.addOptions();
    build_options.addOption(bool, "enable_sqlite", enable_sqlite);
    build_options.addOption([]const u8, "version", "0.7.1");

    const assets_mod = b.createModule(.{
        .root_source_file = b.path("runtime/assets.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lyn_mod = b.addModule("lyn", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = enable_sqlite,
        .imports = &.{
            .{ .name = "lyn_runtime_assets", .module = assets_mod },
        },
    });
    lyn_mod.addOptions("lyn_build_options", build_options);
    if (enable_sqlite) {
        lyn_mod.linkSystemLibrary("sqlite3", .{});
    }

    const exe = b.addExecutable(.{
        .name = "lynz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = enable_sqlite,
            .imports = &.{
                .{ .name = "lyn", .module = lyn_mod },
            },
        }),
    });
    if (enable_sqlite) {
        exe.root_module.linkSystemLibrary("sqlite3", .{});
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the lynz CLI");
    run_step.dependOn(&run_cmd.step);

    const test_filters = b.option([]const []const u8, "test-filter", "Only the tests of src/, and of `zig build lynz` and `zig build apps`, whose name has this text") orelse &.{};
    const mod_tests = b.addTest(.{
        .root_module = lyn_mod,
        .filters = test_filters,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = enable_sqlite,
            .imports = &.{
                .{ .name = "lyn", .module = lyn_mod },
            },
        }),
    });
    if (enable_sqlite) {
        e2e_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_e2e_tests = b.addRunArtifact(e2e_tests);

    // Server/browser parity: runs the browser runtime in Node (skipped without node)
    const parity_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/parity_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = enable_sqlite,
            .imports = &.{
                .{ .name = "lyn", .module = lyn_mod },
            },
        }),
    });
    if (enable_sqlite) {
        parity_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_parity_tests = b.addRunArtifact(parity_tests);

    // The browser runtime on pages rendered by Zig, in Node (skipped without node)
    const runtime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/runtime_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = enable_sqlite,
            .imports = &.{
                .{ .name = "lyn", .module = lyn_mod },
            },
        }),
    });
    if (enable_sqlite) {
        runtime_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_runtime_tests = b.addRunArtifact(runtime_tests);

    // Random input for the parsers; `zig build fuzz -Dfuzz-rounds=N` for a longer run
    const fuzz_options = b.addOptions();
    fuzz_options.addOption(usize, "rounds", b.option(usize, "fuzz-rounds", "Inputs per parser in the fuzz test (default 500)") orelse 500);
    const fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = enable_sqlite,
            .imports = &.{
                .{ .name = "lyn", .module = lyn_mod },
                .{ .name = "fuzz_options", .module = fuzz_options.createModule() },
            },
        }),
    });
    if (enable_sqlite) {
        fuzz_tests.root_module.linkSystemLibrary("sqlite3", .{});
    }
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);

    // `.lynz` projects as `lynz` turns them into apps: the examples must compile, and tests/lynz/app is rendered and
    // run (in Node) by tests/lynz_test.zig, which also has tests/pages_test.zig: Studio over what tests/lynz/shop answers
    const examples_step = b.step("examples", "Compile the apps of examples/* as lynz builds them");
    for ([_][]const u8{ "site", "taskboard", "roster", "coop", "kanban" }) |name| {
        const app_main = lynzApp(b, exe, b.fmt("examples/{s}", .{name}));
        const app_exe = b.addExecutable(.{ .name = b.fmt("example-{s}", .{name}), .root_module = b.createModule(.{
            .root_source_file = app_main,
            .target = target,
            .optimize = optimize,
            .link_libc = enable_sqlite,
            .imports = &.{.{ .name = "lyn", .module = lyn_mod }},
        }) });
        if (enable_sqlite) app_exe.root_module.linkSystemLibrary("sqlite3", .{});
        examples_step.dependOn(&app_exe.step);
    }
    const lynz_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/lynz_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = enable_sqlite,
            .imports = &.{
                .{ .name = "lyn", .module = lyn_mod },
                .{ .name = "lynz_app", .module = b.createModule(.{
                    .root_source_file = lynzApp(b, exe, "tests/lynz/app"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "lyn", .module = lyn_mod }},
                }) },
                .{ .name = "shop_app", .module = b.createModule(.{
                    .root_source_file = lynzApp(b, exe, "tests/lynz/shop"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "lyn", .module = lyn_mod },
                        .{ .name = "bootstrap", .module = b.createModule(.{
                            .root_source_file = b.path("tests/lynz/shop/app/boot.zig"),
                            .target = target,
                            .optimize = optimize,
                            .imports = &.{.{ .name = "lyn", .module = lyn_mod }},
                        }) },
                    },
                }) },
            },
        }),
    });
    if (enable_sqlite) lynz_tests.root_module.linkSystemLibrary("sqlite3", .{});
    const run_lynz_tests = b.addRunArtifact(lynz_tests);

    // Outgoing TLS, HTTP, S3, mail, OAuth and Redis against fakes in Node (skipped without node)
    const outbound_exe = b.addExecutable(.{ .name = "outbound-test", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/outbound/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = enable_sqlite,
        .imports = &.{.{ .name = "lyn", .module = lyn_mod }},
    }) });
    if (enable_sqlite) outbound_exe.root_module.linkSystemLibrary("sqlite3", .{});
    const outbound_step = b.step("outbound", "Run only the tests of outgoing connections, against fakes on this machine (needs node and openssl)");
    const run_outbound = b.addRunArtifact(outbound_exe);
    run_outbound.addFileArg(b.path("tests/outbound/fakes.mjs"));
    outbound_step.dependOn(&run_outbound.step);

    // `lynz` as its users have it: it makes, builds and serves projects
    const apps_options = b.addOptions();
    apps_options.addOptionPath("lynz", exe.getEmittedBin());
    const apps_tests = b.addTest(.{ .filters = test_filters, .root_module = b.createModule(.{
        .root_source_file = b.path("tests/apps_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = enable_sqlite,
        .imports = &.{
            .{ .name = "lyn", .module = lyn_mod },
            .{ .name = "options", .module = apps_options.createModule() },
        },
    }) });
    if (enable_sqlite) apps_tests.root_module.linkSystemLibrary("sqlite3", .{});
    const run_apps_tests = b.addRunArtifact(apps_tests);
    // (what they start uses the sources of lyn-zig, which the step doesn't know of)
    run_apps_tests.has_side_effects = true;

    const test_step = b.step("test", "Run all Lyn-Zig unit and integration tests");
    test_step.dependOn(&run_apps_tests.step);
    test_step.dependOn(examples_step);
    test_step.dependOn(&run_lynz_tests.step);
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_e2e_tests.step);
    test_step.dependOn(&run_parity_tests.step);
    test_step.dependOn(&run_runtime_tests.step);
    test_step.dependOn(&run_fuzz_tests.step);
    test_step.dependOn(outbound_step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "tools", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/coverage.zig"),
        .target = b.graph.host,
    }) })).step);

    const unit_step = b.step("unit", "Run only the unit tests of src/ (-Dtest-filter=... for some of them)");
    unit_step.dependOn(&run_mod_tests.step);
    const lynz_step = b.step("lynz", "Run only the tests of two .lynz projects, tests/lynz (their browser part needs node)");
    lynz_step.dependOn(&run_lynz_tests.step);

    const apps_step = b.step("apps", "Run only the tests that make, build and serve projects with lynz");
    apps_step.dependOn(&run_apps_tests.step);

    const fuzz_step = b.step("fuzz", "Run only the parser fuzz test");
    fuzz_step.dependOn(&run_fuzz_tests.step);

    const parity_step = b.step("parity", "Run only the server/browser parity test (needs node)");
    parity_step.dependOn(&run_parity_tests.step);

    // `zig build coverage`: the tests once more, each under kcov (Linux, macOS), which notes the lines of src/ they
    // reach; the merged report goes to zig-out/coverage/merged (index.html, coverage.json), and fewer lines than
    // -Dcoverage-min percent is an error (the default: just under what CI reaches). Zig compiles only what is used, so a
    // function nothing calls isn't counted. The step names the lines that no test reached, and with
    // -Dcoverage-since=<commit> those among the lines changed since then once more, with their share.
    const coverage_min = b.option([]const u8, "coverage-min", "The least line coverage of src/ that `zig build coverage` accepts, in percent (default 93.5)") orelse "93.5";
    const coverage_step = b.step("coverage", "Run the tests under kcov and check the line coverage of src/ (needs kcov)");
    const merge = b.addSystemCommand(&.{ "kcov", "--merge", "zig-out/coverage/merged" });
    merge.has_side_effects = true;
    var previous: ?*std.Build.Step = null;
    for ([_]struct { []const u8, *std.Build.Module }{
        .{ "unit", lyn_mod },                      .{ "cli", exe.root_module },
        .{ "e2e", e2e_tests.root_module },         .{ "parity", parity_tests.root_module },
        .{ "runtime", runtime_tests.root_module }, .{ "fuzz", fuzz_tests.root_module },
        .{ "lynz", lynz_tests.root_module },
    }) |entry| {
        // Built by LLVM: kcov reads its debug info (that of Zig's own x86_64 backend gives it no lines)
        const t = .{ entry[0], b.addTest(.{ .name = entry[0], .root_module = entry[1], .use_llvm = true }) };
        const out = b.fmt("zig-out/coverage/{s}", .{t[0]});
        // (kcov wants the folder to be there, and src/ in full)
        const run = b.addSystemCommand(&.{ "sh", "-c", "mkdir -p \"$1\" && exec kcov --clean --include-path=\"$(pwd)/src\" \"$1\" \"$2\"", "kcov", out });
        run.addArtifactArg(t[1]);
        run.has_side_effects = true;
        if (b.graph.host.result.os.tag == .macos) {
            // kcov reads the lines from a .dSYM on macOS
            const dsym = b.addSystemCommand(&.{"dsymutil"});
            dsym.addArtifactArg(t[1]);
            dsym.has_side_effects = true;
            run.step.dependOn(&dsym.step);
        }
        // one at a time: the tests use the same ports and folders
        if (previous) |p| run.step.dependOn(p);
        previous = &run.step;
        merge.addArg(out);
    }
    merge.step.dependOn(previous.?);
    const cov_check = b.addRunArtifact(b.addExecutable(.{ .name = "coverage-check", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/coverage.zig"),
        .target = b.graph.host,
    }) }));
    cov_check.addArg("zig-out/coverage/merged/kcov-merged/coverage.json");
    cov_check.addArg(coverage_min);
    if (b.option([]const u8, "coverage-since", "With `zig build coverage`: say how many of the lines changed since this commit are reached")) |since| {
        const diff = b.addSystemCommand(&.{ "git", "diff", "-U0", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/", since, "--", "src" });
        diff.has_side_effects = true;
        cov_check.addFileArg(diff.captureStdOut(.{}));
    }
    cov_check.has_side_effects = true;
    cov_check.step.dependOn(&merge.step);
    coverage_step.dependOn(&cov_check.step);
}

/// The `main.zig` of the app `lynz compile <project> --app-out` writes for a `.lynz` project.
fn lynzApp(b: *std.Build, lynz: *std.Build.Step.Compile, project: []const u8) std.Build.LazyPath {
    const run = b.addRunArtifact(lynz);
    run.addArg("compile");
    run.addDirectoryArg(b.path(project));
    run.addArg("--lyn-root");
    run.addDirectoryArg(b.path("."));
    run.addArg("--app-out");
    const out = run.addOutputDirectoryArg("app");
    // (a folder argument isn't hashed by its files: run it every time, it takes well under a second)
    run.has_side_effects = true;
    return out.path(b, "main.zig");
}
