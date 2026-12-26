const std = @import("std");
const manifest = @import("build.zig.zon");

const example_files = [_][]const u8{
    "examples/timer_basic.zig",
    "examples/cross_thread_notify.zig",
    "examples/host_drive.zig",
    "examples/sync_waiter.zig",
};

const doc_build_steps = [_][]const u8{
    "zig build test-fmt\tCheck formatting of Zig sources, examples, tools, and manifests",
    "zig build check-docs\tVerify README.md matches template, examples, and API reflection",
    "zig build docs\tRegenerate README.md from docs/README.template.md, src/root.zig, and examples/*.zig",
    "zig build test --summary all\tRun unit, contract, example, and host docgen tests",
    "zig build test -Doptimize=ReleaseSafe --summary all\tRun test suite under ReleaseSafe",
    "zig build test -Dtsan=true --summary all\tRun test suite under ThreadSanitizer",
    "zig build fuzz --summary all\tRun randomized state-machine fuzz tests",
    "zig build bench\tRun wake_loop microbenchmark",
    "zig build stress -Doptimize=ReleaseFast\tBuild and run native synchronization stress executable",
    "zig build build-tests -Dtarget=<target>\tBuild test and fuzz executables without running them",
    "zig build check-tests -Dtarget=<target>\tCompile tests, fuzz, bench, stress, and examples for a supported target",
};

fn addOhosMutexIncludes(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, sysroot: []const u8) void {
    const triple = ohosTriple(target.result.cpu.arch);
    module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }) });
    module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
}

fn ohosTriple(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .aarch64 => "aarch64-linux-ohos",
        .x86_64 => "x86_64-linux-ohos",
        .arm => "arm-linux-ohos",
        else => std.process.fatal("unsupported OpenHarmony architecture: {s}", .{@tagName(arch)}),
    };
}

fn configureOhosMutex(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, sysroot_opt: ?[]const u8) void {
    const abi = target.result.abi;
    if (abi != .ohos and abi != .ohoseabi) return;
    const sysroot = sysroot_opt orelse std.process.fatal("OpenHarmony builds require -Dohos-sysroot=<path-to-sdk-native-sysroot>", .{});
    addOhosMutexIncludes(b, module, target, sysroot);
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/ohos_pthread.h"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = false,
    });
    const triple = ohosTriple(target.result.cpu.arch);
    bindings.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }) });
    bindings.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
    module.addImport("ohos_pthread", bindings.createModule());
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ohos_sysroot = b.option([]const u8, "ohos-sysroot", "OpenHarmony native sysroot directory for OHOS targets");
    const ohos_clang = b.option([]const u8, "ohos-clang", "OpenHarmony SDK Clang wrapper for linking standalone OHOS stress executables");
    const tsan = b.option(bool, "tsan", "Build tests and stress executable with ThreadSanitizer") orelse false;
    const is_ohos = target.result.abi == .ohos or target.result.abi == .ohoseabi;
    const needs_libc = target.result.os.tag != .windows;

    // Standalone low-level sync/waiter/clock module (no Loop/Notifier/Timer).
    const wake_native = b.addModule("wake_native", .{
        .root_source_file = b.path("src/sync.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = needs_libc,
        .sanitize_thread = if (tsan) true else null,
    });
    if (is_ohos) configureOhosMutex(b, wake_native, target, ohos_sysroot);

    // Full wake_loop module importing wake_native alongside Loop, Notifier, and Timer.
    const wake_loop = b.addModule("wake_loop", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = needs_libc,
        .sanitize_thread = if (tsan) true else null,
        .imports = &.{.{ .name = "wake_native", .module = wake_native }},
    });

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = if (tsan) true else null,
            .imports = &.{
                .{ .name = "wake_loop", .module = wake_loop },
                .{ .name = "wake_native", .module = wake_native },
            },
        }),
    });
    const run_tests = b.addRunArtifact(tests);

    const fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fuzz_tests.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = if (tsan) true else null,
            .imports = &.{.{ .name = "wake_loop", .module = wake_loop }},
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz_tests);
    b.step("fuzz", "Run randomized state-machine fuzz tests").dependOn(&run_fuzz.step);

    const bench_native_mod = b.createModule(.{
        .root_source_file = b.path("src/sync.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = needs_libc,
    });
    if (is_ohos) configureOhosMutex(b, bench_native_mod, target, ohos_sysroot);
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = needs_libc,
        .imports = &.{.{ .name = "wake_native", .module = bench_native_mod }},
    });
    const bench_exe = b.addExecutable(.{
        .name = "wake_loop_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "wake_loop", .module = bench_mod }},
        }),
    });
    b.step("bench", "Run wake_loop microbenchmark").dependOn(&b.addRunArtifact(bench_exe).step);

    const stress_mod = b.createModule(.{
        .root_source_file = b.path("src/stress.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = if (tsan) true else null,
        .pic = if (is_ohos) true else null,
        .imports = &.{.{ .name = "wake_loop", .module = wake_loop }},
    });
    if (is_ohos) {
        if (ohos_sysroot) |sysroot| addOhosMutexIncludes(b, stress_mod, target, sysroot);
        stress_mod.addCSourceFile(.{ .file = b.path("src/ohos_stress_statx.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror", "-O2" } });
    }
    const stress_exe = b.addExecutable(.{
        .name = "wake_loop_stress",
        .root_module = stress_mod,
    });
    const stress_step = b.step("stress", "Run wake_loop native synchronization stress executable");
    const build_stress_step = b.step("build-stress", "Build wake_loop stress executable without running it");
    if (is_ohos) {
        if (ohos_clang) |clang| {
            const stress_obj = b.addObject(.{
                .name = "wake_loop_stress",
                .root_module = stress_mod,
            });
            const link = b.addSystemCommand(&.{clang});
            link.addArgs(&.{ "-O2", "-o" });
            const linked = link.addOutputFileArg("wake_loop_stress");
            link.addFileArg(stress_obj.getEmittedBin());
            link.addArgs(&.{ "-lm", "-pthread" });
            const install_stress = b.addInstallBinFile(linked, "wake_loop_stress");
            build_stress_step.dependOn(&install_stress.step);
            stress_step.dependOn(&install_stress.step);
        } else {
            const fail_missing = b.addFail("OpenHarmony stress executable linking requires -Dohos-clang=<path-to-sdk-clang>");
            build_stress_step.dependOn(&fail_missing.step);
            stress_step.dependOn(&fail_missing.step);
        }
    } else {
        stress_step.dependOn(&b.addRunArtifact(stress_exe).step);
        build_stress_step.dependOn(&stress_exe.step);
    }

    const exe_ext = if (target.result.os.tag == .windows) ".exe" else "";
    const build_tests_step = b.step("build-tests", "Build test and fuzz executables without running them");
    build_tests_step.dependOn(&b.addInstallArtifact(tests, .{ .dest_sub_path = b.fmt("test{s}", .{exe_ext}) }).step);
    build_tests_step.dependOn(&b.addInstallArtifact(fuzz_tests, .{ .dest_sub_path = b.fmt("fuzz_test{s}", .{exe_ext}) }).step);

    const check_tests_step = b.step("check-tests", "Compile tests, fuzz, bench, stress, and examples for the selected -Dtarget");
    check_tests_step.dependOn(&tests.step);
    check_tests_step.dependOn(&fuzz_tests.step);
    check_tests_step.dependOn(&bench_exe.step);
    check_tests_step.dependOn(&stress_exe.step);

    const test_target_step = b.step("test-target", "Run unit, contract, fuzz, and example tests for the selected -Dtarget");
    test_target_step.dependOn(&run_tests.step);
    test_target_step.dependOn(&run_fuzz.step);

    for (example_files, 0..) |rel_path, idx| {
        const ex_exe = b.addExecutable(.{
            .name = b.fmt("wake_loop_example_{d}", .{idx}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(rel_path),
                .target = target,
                .optimize = optimize,
                .sanitize_thread = if (tsan) true else null,
                .imports = &.{.{ .name = "wake_loop", .module = wake_loop }},
            }),
        });
        const ex_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(rel_path),
                .target = target,
                .optimize = optimize,
                .sanitize_thread = if (tsan) true else null,
                .imports = &.{.{ .name = "wake_loop", .module = wake_loop }},
            }),
        });
        test_target_step.dependOn(&b.addRunArtifact(ex_test).step);
        check_tests_step.dependOn(&ex_exe.step);
        check_tests_step.dependOn(&ex_test.step);
    }

    // Host documentation generator & drift check (mirrors hyper_value).
    const doc_opts = b.addOptions();
    doc_opts.addOption([]const u8, "pkg_name", @tagName(manifest.name));
    doc_opts.addOption([]const u8, "pkg_version", manifest.version);
    doc_opts.addOption([]const u8, "min_zig_version", manifest.minimum_zig_version);
    doc_opts.addOption([]const []const u8, "build_steps", &doc_build_steps);
    const build_meta = doc_opts.createModule();

    const host_needs_libc = b.graph.host.result.os.tag != .windows;
    const host_wake_native = b.createModule(.{
        .root_source_file = b.path("src/sync.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = host_needs_libc,
    });
    const host_wake_loop = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = host_needs_libc,
        .imports = &.{.{ .name = "wake_native", .module = host_wake_native }},
    });
    const docgen_exe = b.addExecutable(.{
        .name = "wake_loop_docgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docgen.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "wake_loop", .module = host_wake_loop },
                .{ .name = "build_meta", .module = build_meta },
            },
        }),
    });
    const docgen_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docgen.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "wake_loop", .module = host_wake_loop },
                .{ .name = "build_meta", .module = build_meta },
            },
        }),
    });
    const run_docgen_tests = b.addRunArtifact(docgen_tests);
    b.step("test-docgen", "Run host documentation generator unit tests").dependOn(&run_docgen_tests.step);

    const test_step = b.step("test", "Run target tests, fuzz, examples, and host docgen tests");
    test_step.dependOn(test_target_step);
    test_step.dependOn(&run_docgen_tests.step);

    const run_docs = b.addRunArtifact(docgen_exe);
    b.step("docs", "Regenerate README.md from docs/README.template.md, code reflection, and examples").dependOn(&run_docs.step);

    const run_check_docs = b.addRunArtifact(docgen_exe);
    run_check_docs.addArg("--check");
    b.step("check-docs", "Verify README.md matches docs/README.template.md, code reflection, and examples").dependOn(&run_check_docs.step);

    const fmt_paths: []const std.Build.LazyPath = &.{
        b.path("src"),
        b.path("examples"),
        b.path("tools"),
        b.path("build.zig"),
        b.path("build.zig.zon"),
    };
    b.step("fmt", "Format wake_loop Zig sources").dependOn(&b.addFmt(.{ .paths = fmt_paths, .check = false }).step);
    b.step("test-fmt", "Check formatting of wake_loop Zig sources").dependOn(&b.addFmt(.{ .paths = fmt_paths, .check = true }).step);
}
