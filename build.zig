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
    build_options.addOption([]const u8, "version", "0.2.0");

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

    const mod_tests = b.addTest(.{
        .root_module = lyn_mod,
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

    const test_step = b.step("test", "Run all Lyn-Zig unit and integration tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_e2e_tests.step);
    test_step.dependOn(&run_parity_tests.step);
    test_step.dependOn(&run_runtime_tests.step);
    test_step.dependOn(&run_fuzz_tests.step);

    const fuzz_step = b.step("fuzz", "Run only the parser fuzz test");
    fuzz_step.dependOn(&run_fuzz_tests.step);

    const parity_step = b.step("parity", "Run only the server/browser parity test (needs node)");
    parity_step.dependOn(&run_parity_tests.step);
}
