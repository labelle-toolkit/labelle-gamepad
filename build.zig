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
///                              target (no run). For iOS and tvOS, which
///                              cannot be linked without an Apple SDK, the
///                              tests are compiled to objects and the probe
///                              is skipped.
///   zig build probe            install zig-out/bin/evdev-probe, the runtime
///                              probe: Linux uinput check
///                              (tools/run_detection_check.sh), on Windows
///                              the XInput source, and on macOS the
///                              GameController source. -Dprobe-source=sdl2
///                              (and -Dprobe-hidapi) builds it against
///                              another source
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

    _ = b.addModule("labelle_gamepad", .{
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
    // and against real or virtual XInput pads on Windows. -Dprobe-source
    // picks the source it is built with, like `.params` in a game.
    const probe_source = b.option(ProbeSource, "probe-source", "`.source` the probe is built with (default auto)") orelse .auto;
    const probe_hidapi = b.option(bool, "probe-hidapi", "`.hidapi` the probe is built with (default false)") orelse false;
    const probe = addProbe(b, "evdev-probe", target, optimize, needs_libc, probe_source, probe_hidapi);
    const probe_step = b.step("probe", "Install the runtime probe (Linux uinput check, Windows XInput)");
    probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);

    const check_step = b.step("check", "Compile the tests and the probe for -Dtarget without running them");
    // iOS and tvOS executables cannot be linked without an Apple SDK (Zig
    // ships libSystem stubs for macOS only), so there the check compiles
    // the same tests to objects: full semantic analysis, no link. The
    // probe is a desktop tool and is skipped.
    const apple_mobile = t.os.tag == .ios or t.os.tag == .tvos;
    if (apple_mobile) {
        const unit_obj = b.addTest(.{
            .name = "unit",
            .root_module = unit_tests.root_module,
            .emit_object = true,
        });
        const api_obj = b.addTest(.{
            .name = "api",
            .root_module = api_tests.root_module,
            .emit_object = true,
        });
        check_step.dependOn(&unit_obj.step);
        check_step.dependOn(&api_obj.step);
    } else {
        check_step.dependOn(&unit_tests.step);
        check_step.dependOn(&api_tests.step);
        check_step.dependOn(&probe.step);
        // The opt-in SDL2 source, compiled with its real loader where it is
        // selectable. Same rule as `sdl2.supported` in src/sources/sdl2.zig.
        const sdl2_target = switch (t.os.tag) {
            .windows, .macos => true,
            .linux => t.abi != .android and t.abi != .androideabi,
            else => false,
        };
        if (sdl2_target) {
            check_step.dependOn(&addProbe(b, "sdl2-probe", target, optimize, needs_libc, .sdl2, false).step);
        }
    }
}

/// `.source` values the probe can be built with: the plugin's `Source`
/// param. An enum, so `-Dprobe-source` rejects anything else at configure
/// time instead of writing it into the generated params file.
const ProbeSource = enum { auto, none, evdev, xinput, apple_gc, sdl2 };

/// The probe executable, against a `plugin_params` built from `source` and
/// `hidapi`.
fn addProbe(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    needs_libc: bool,
    source: ProbeSource,
    hidapi: bool,
) *std.Build.Step.Compile {
    const params = b.addWriteFiles().add(b.fmt("{s}_params.zig", .{name}), b.fmt(
        "pub const Source = enum {{ auto, none, evdev, xinput, apple_gc, sdl2 }};\n" ++
            "pub const source: Source = .{t};\n" ++
            "pub const hidapi: bool = {};\n" ++
            "pub const max_players: i64 = 8;\n",
        .{ source, hidapi },
    ));
    const params_mod = b.createModule(.{ .root_source_file = params, .target = target, .optimize = optimize });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (needs_libc) true else null,
        .imports = &.{.{ .name = "plugin_params", .module = params_mod }},
    });
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/evdev_probe.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "gamepad", .module = mod }},
        }),
    });
}
