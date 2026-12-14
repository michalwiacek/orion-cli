const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "orion",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();

    const run_step = b.step("run", "Run the CLI");
    run_step.dependOn(&run_exe.step);

    const test_step = b.step("test", "Run all test suites");
    const test_roots = [_][]const u8{
        "src/openapi_loader_integration_test.zig",
        "src/cli_e2e_integration_test.zig",
        "src/auth_integration_test.zig",
    };
    for (test_roots) |root| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(root),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
