const std = @import("std");
pub const xmake = @import("src/xmake.zig");
pub const translate_c = @import("translate_c");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const translate_c_dep = b.dependency("translate_c", .{});
    const translate_c_mod = b.createModule(.{
        .root_source_file = translate_c_dep.path("build.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });

    const mod = b.addModule("xmake_tools", .{
        .root_source_file = b.path("src/xmake.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "translate_c", .module = translate_c_mod }},
    });

    _ = mod;

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/xmake.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "translate_c", .module = translate_c_mod }},
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run xmake-tools unit tests");
    test_step.dependOn(&run_tests.step);

    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon" }),
        .check = true,
    });
    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
}
