const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .baseline },
    });
    const optimize = b.standardOptimizeOption(.{});

    // strip release binaries. the linker keeps full debug info by default even
    // under ReleaseFast, which bloats the artifacts.
    const strip = b.option(bool, "strip", "Strip debug information from the executable") orelse false;

    const run_step = b.step("run", "Run lantern");
    const test_step = b.step("test", "Run unit tests");
    const integration_step = b.step("test-integration", "Run PTY integration tests");
    const test_all_step = b.step("test-all", "Run all tests");

    // main executable
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });

    // nanosvg rasterizes SVG sent as kitty graphics (src/svg.zig)
    exe_mod.addIncludePath(b.path("vendor"));
    exe_mod.addCSourceFile(.{ .file = b.path("vendor/nanosvg.c"), .flags = &.{"-fno-sanitize=undefined"} });

    // zlib stream writer for o=z image transmissions (src/kitty.zig)
    exe_mod.addCSourceFile(.{ .file = b.path("vendor/lzdeflate.c"), .flags = &.{"-fno-sanitize=undefined"} });

    // libghostty-vt is the terminal emulation core
    if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        exe_mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
    }

    const exe = b.addExecutable(.{
        .name = "lantern",
        .root_module = exe_mod,
        // ghostty-vt's generated uucode tables crash the x86_64 self-hosted
        // backend, ghostty uses LLVM for the same reason
        .use_llvm = true,
    });
    b.installArtifact(exe);

    // run
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // unit tests (in-process, no tty needed)
    const unit_tests = b.addTest(.{ .root_module = exe_mod, .use_llvm = true });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    test_step.dependOn(&run_unit_tests.step);

    // integration tests, drive the real binary through a real pty
    const test_opts = b.addOptions();
    test_opts.addOptionPath("exe_path", exe.getEmittedBin());

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("test/integration.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    integration_mod.addOptions("build_options", test_opts);
    // the integration test also drives the process and pty directly, so it
    // needs the posix shim from src/. its module root is test/, which can't
    // reach ../src, so expose the shim as a module import.
    integration_mod.addImport("lantern-sys", b.createModule(.{
        .root_source_file = b.path("src/sys.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }));
    // the tests render captured client output through a terminal emulator to
    // check what a user would actually see
    if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        integration_mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
    }

    const integration_tests = b.addTest(.{ .root_module = integration_mod, .use_llvm = true });
    const run_integration_tests = b.addRunArtifact(integration_tests);
    integration_step.dependOn(&run_integration_tests.step);

    test_all_step.dependOn(test_step);
    test_all_step.dependOn(integration_step);

    // benchmark for the viewport render hot path (no tty needed)
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/render.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_mod.addImport("lantern-sys", b.createModule(.{
        .root_source_file = b.path("src/sys.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }));
    if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
    })) |dep| {
        bench_mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
    }
    const bench_exe = b.addExecutable(.{
        .name = "lantern-bench",
        .root_module = bench_mod,
        .use_llvm = true,
    });
    const bench_run = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run the render microbenchmark");
    bench_step.dependOn(&bench_run.step);
}
