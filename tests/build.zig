const std = @import("std");
const xmake = @import("xmake_tools").xmake;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    var xm = xmake.Xmake.init(b, &target, &optimize);
    const zstd_mod = try xm.addRequires(.{
        .name = "zstd",
        .headers = &.{ "zstd.h", "zdict.h" },
        .defines = &.{"ZSTD_STATIC_LINKING_ONLY"},
    });
    const zlib_mod = try xm.addRequires(.{ .name = "zlib", .headers = &.{"zlib.h"} });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("zstd", zstd_mod);
    mod.addImport("zlib", zlib_mod);

    const exe = b.addExecutable(.{ .name = "test_xmake_tools", .root_module = mod });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the integration test");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);
}
