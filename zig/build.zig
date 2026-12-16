const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Shipped artifacts default to fast. Tests and the contract runner
    // default to safe so safety checks stay observable.
    const optimize = b.option(std.lang.Optimize, "optimize", "Library optimization mode (default: fast)") orelse .fast;
    const test_optimize = b.option(std.lang.Optimize, "test-optimize", "Test optimization mode (default: safe)") orelse .safe;

    const public = b.addModule("thunderstralloc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The benchmark is a separate consumer of the shipped (fast) module. It
    // links libc for the c_allocator control and the thread CPU clock.
    const bench = b.addExecutable(.{
        .name = "thunderstralloc-bench-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "thunderstralloc", .module = public }},
        }),
    });
    b.installArtifact(bench);
    const bench_module = bench.root_module;
    // The runner and its tests see only the public module, built for tests.
    const public_for_tests = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = test_optimize,
    });

    const libexec: std.Build.Step.InstallArtifact.Options = .{
        .dest_dir = .{ .override = .{ .custom = "libexec/thunderstralloc" } },
    };

    const unit_tests = b.addTest(.{
        .name = "zig-unit-thunderstralloc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = test_optimize,
        }),
    });
    b.getInstallStep().dependOn(&b.addInstallArtifact(unit_tests, libexec).step);

    const runner_module = b.createModule(.{
        .root_source_file = b.path("contract/main.zig"),
        .target = target,
        .optimize = test_optimize,
        .imports = &.{.{ .name = "thunderstralloc", .module = public_for_tests }},
    });
    const runner = b.addExecutable(.{ .name = "thunderstralloc-contract-zig", .root_module = runner_module });
    b.installArtifact(runner);

    const runner_tests = b.addTest(.{ .name = "zig-unit-contract", .root_module = runner_module });
    b.getInstallStep().dependOn(&b.addInstallArtifact(runner_tests, libexec).step);

    // The allocation recorder: a static library whose only interface is
    // include/thunderstralloc_analysis.h. It needs no libc. Applications
    // link it into position-independent executables, so it must be PIC.
    const analysis = b.addLibrary(.{
        .name = "thunderstralloc_analysis",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("analysis/abi.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        }),
    });
    analysis.link_function_sections = true;
    analysis.link_data_sections = true;
    analysis.installHeader(b.path("../include/thunderstralloc_analysis.h"), "thunderstralloc_analysis.h");
    b.installArtifact(analysis);

    // Recorder tests call the exported C functions.
    const analysis_tests = b.addTest(.{
        .name = "zig-unit-analysis",
        .root_module = b.createModule(.{
            .root_source_file = b.path("analysis/abi.zig"),
            .target = target,
            .optimize = test_optimize,
        }),
    });
    b.getInstallStep().dependOn(&b.addInstallArtifact(analysis_tests, libexec).step);

    // Builds and installs only the recorder library and its header.
    const analysis_step = b.step("analysis", "Install only the recorder library and header");
    analysis_step.dependOn(&b.addInstallArtifact(analysis, .{}).step);

    // The recording adapter reaches the recorder only through the C header
    // and the static library, never the recorder's Zig source.
    bench_module.addImport("thunderstralloc_record", recordModule(b, analysis, target, optimize));
    const record_tests = b.addTest(.{
        .name = "zig-unit-record",
        .root_module = recordModule(b, analysis, target, test_optimize),
    });
    b.getInstallStep().dependOn(&b.addInstallArtifact(record_tests, libexec).step);

    // The advisor's program replay, tested on its own.
    const bench_tests = b.addTest(.{
        .name = "zig-unit-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/program.zig"),
            .target = target,
            .optimize = test_optimize,
            .link_libc = true,
        }),
    });
    b.getInstallStep().dependOn(&b.addInstallArtifact(bench_tests, libexec).step);

    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);
    test_step.dependOn(&b.addRunArtifact(record_tests).step);
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(runner_tests).step);
    test_step.dependOn(&b.addRunArtifact(analysis_tests).step);
}

fn recordModule(b: *std.Build, analysis: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const header = b.addTranslateC(.{
        .root_source_file = b.path("../include/thunderstralloc_analysis.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    const module = b.createModule(.{
        .root_source_file = b.path("record/recording.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "tsa_c", .module = header.createModule() }},
    });
    module.linkLibrary(analysis);
    return module;
}
