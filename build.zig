const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("terasering", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run all tests");
    const mod_tests = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);

    const imports: []const std.Build.Module.Import = &.{.{ .name = "terasering", .module = mod }};

    // Conformance runner over the SPEC vector files (SPEC section 7.1).
    const conformance_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    test_step.dependOn(&b.addRunArtifact(conformance_tests).step);

    const report = b.addExecutable(.{
        .name = "conformance",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/conformance_report.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.step("conformance", "Print the conformance report").dependOn(&b.addRunArtifact(report).step);

    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("tests") },
        .check = true,
    }).step);
}
