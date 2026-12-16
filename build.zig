const std = @import("std");

/// labelle-gamepad: one Zig module, `labelle_gamepad`.
///
/// In a labelle game the generated build.zig fetches it with
/// `plugin_gamepad_dep.module("labelle_gamepad")` (the module name must be
/// `labelle_<plugin name>`) and replaces its `plugin_params` import with the
/// project's resolved `.params`. Standalone, `plugin_params` is
/// `src/default_params.zig`.
///
/// Steps:
///   zig build test             run every unit test on the host
///   zig build check -Dtarget=… compile the tests and the probe for another
///                              target (no run)
///   zig build probe            install zig-out/bin/evdev-probe, the runtime
///                              probe: Linux uinput check
///                              (tools/run_detection_check.sh), and on
///                              Windows the XInput source
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const params_mod = b.createModule(.{
        .root_source_file = b.path("src/default_params.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The Linux evdev source loads libudev with dlopen. With libc linked,
    // std.DynLib uses the system dlopen; without it Zig falls back to its
    // minimal ELF loader, which cannot load libudev. Game binaries on Linux
    // link libc anyway. Android (abi .android) has its own source.
    const t = target.result;
    const needs_libc = t.os.tag == .linux and t.abi != .android and t.abi != .androideabi;

    const gamepad_mod = b.addModule("labelle_gamepad", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (needs_libc) true else null,
        .imports = &.{
            .{ .name = "plugin_params", .module = params_mod },
        },
    });

    // Inline tests of every src/ file (root.zig references them all).
    const unit_tests = b.addTest(.{
        .name = "unit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = if (needs_libc) true else null,
            .imports = &.{
                .{ .name = "plugin_params", .module = params_mod },
            },
        }),
    });

    // Black-box tests through the public module, the way a game sees it,
    // built with `.source = .none` (tests/test_params.zig) so they never
    // depend on the controllers attached to the host.
    const test_params_mod = b.createModule(.{
        .root_source_file = b.path("tests/test_params.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gamepad_test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (needs_libc) true else null,
        .imports = &.{
            .{ .name = "plugin_params", .module = test_params_mod },
        },
    });
    const api_tests = b.addTest(.{
        .name = "api",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gamepad", .module = gamepad_test_mod },
            },
        }),
    });

    const test_step = b.step("test", "Run the unit and API tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(api_tests).step);

    // Runtime probe: the plugin's public API against uinput pads on Linux,
    // and against real or virtual XInput pads on Windows.
    const probe = b.addExecutable(.{
        .name = "evdev-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/evdev_probe.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gamepad", .module = gamepad_mod },
            },
        }),
    });
    const probe_step = b.step("probe", "Install the runtime probe (Linux uinput check, Windows XInput)");
    probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);

    const check_step = b.step("check", "Compile the tests and the probe for -Dtarget without running them");
    check_step.dependOn(&unit_tests.step);
    check_step.dependOn(&api_tests.step);
    check_step.dependOn(&probe.step);
}
