const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lyn_dep = b.dependency("lyn", .{ .target = target, .optimize = optimize });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "lyn", .module = lyn_dep.module("lyn") }},
    });
    const exe = b.addExecutable(.{ .name = "challenge", .root_module = mod });
    b.installArtifact(exe);
    const gmod = b.createModule(.{ .root_source_file = b.path("src/gentest.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "lyn", .module = lyn_dep.module("lyn") }} });
    const gexe = b.addExecutable(.{ .name = "gentest", .root_module = gmod });
    const gstep = b.step("gentest", "Compile lynz-generated Zig");
    gstep.dependOn(&b.addInstallArtifact(gexe, .{}).step);
}
