const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Shipped artifacts default to ReleaseFast. Tests default to ReleaseSafe
    // so safety checks stay observable.
    const optimize = b.option(std.lang.Optimize, "optimize", "Library optimization mode (default: fast)") orelse .fast;
    const test_optimize = b.option(std.lang.Optimize, "test-optimize", "Test optimization mode (default: safe)") orelse .safe;

    const lib_mod = b.addModule("thunderstralloc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    _ = lib_mod;

    // Unit tests compile the library sources directly in test mode.
    const unit_tests = b.addTest(.{
        .name = "thunderstralloc-zig-unit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = test_optimize,
        }),
    });
    const install_unit = b.addInstallArtifact(unit_tests, .{
        .dest_dir = .{ .override = .{ .custom = "libexec/thunderstralloc" } },
    });
    b.getInstallStep().dependOn(&install_unit.step);

    const run_unit = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_unit.step);
}
