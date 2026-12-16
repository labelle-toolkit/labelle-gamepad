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
///   zig build check -Dtarget=… compile the tests for another target (no run)
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const params_mod = b.createModule(.{
        .root_source_file = b.path("src/default_params.zig"),
        .target = target,
        .optimize = optimize,
    });

    const gamepad_mod = b.addModule("labelle_gamepad", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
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
            .imports = &.{
                .{ .name = "plugin_params", .module = params_mod },
            },
        }),
    });

    // Black-box tests through the public module, the way a game sees it.
    const api_tests = b.addTest(.{
        .name = "api",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gamepad", .module = gamepad_mod },
            },
        }),
    });

    const test_step = b.step("test", "Run the unit and API tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(api_tests).step);

    const check_step = b.step("check", "Compile the tests for -Dtarget without running them");
    check_step.dependOn(&unit_tests.step);
    check_step.dependOn(&api_tests.step);
}
