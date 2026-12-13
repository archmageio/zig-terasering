const std = @import("std");

// Zig 0.17.1 parses `minimum_zig_version` in build.zig.zon but does not
// enforce it, so the build checks the compiler itself: 0.17.x, patch 1 or later, no pre-release builds.
comptime {
    const v = @import("builtin").zig_version;
    if (v.major != 0 or v.minor != 17 or v.patch < 1 or v.pre != null) {
        @compileError("terasering requires Zig 0.17.1 (0.17.x, patch 1 or later)");
    }
}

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

    // spec_checks: SPEC 7.4 wrap test and SPEC 5.1 allocation count check.
    // examples: the code shown in README.md.
    for ([_][]const u8{ "tests/spec_checks.zig", "tests/examples.zig" }) |path| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // SPEC 3.5 and 4.6: each program must end in a panic with this message.
    const panic_cases = [_]struct { name: []const u8, message: []const u8 }{
        .{ .name = "double_deinit_arena", .message = "terasering: double release of Arena" },
        .{ .name = "double_deinit_pool", .message = "terasering: double release of Pool" },
        .{ .name = "use_after_deinit_arena", .message = "terasering: use of Arena after release" },
        .{ .name = "use_after_deinit_pool", .message = "terasering: use of Pool after release" },
    };
    for (panic_cases) |case| {
        const exe = b.addExecutable(.{
            .name = case.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/panic/{s}.zig", .{case.name})),
                .target = target,
                .optimize = optimize,
                .imports = imports,
            }),
        });
        const run = b.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .signal = .ABRT } });
        run.expectStdErrMatch(case.message);
        test_step.dependOn(&run.step);
    }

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
