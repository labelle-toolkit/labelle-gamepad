const std = @import("std");

/// labelle-gamepad: one Zig module, `labelle_gamepad`.
///
/// In a labelle game the generated build.zig fetches it with
/// `plugin_gamepad_dep.module("labelle_gamepad")` (the module name must be
/// `labelle_<plugin name>`) and replaces its `plugin_params` import with the
/// project's resolved `.params`. Standalone, `plugin_params` is
/// `src/default_params.zig`. On Android the generated build also replaces
/// the `labelle-core` import with the game's core, and runs
/// `plugin.hook.zig` to compile the JNI glue into the game.
///
/// Steps:
///   zig build test             run every unit test on the host
///   zig build check -Dtarget=… compile the tests and the probe for another
///                              target (no run). On Android they are
///                              compiled to objects, since only a game links
///                              the NDK and the JNI glue, and the JNI glue
///                              is compiled too when an NDK is found
///                              (-Dandroid_ndk=… or ANDROID_NDK_HOME,
///                              ANDROID_NDK_LATEST_HOME, ANDROID_NDK_ROOT,
///                              ANDROID_NDK). For iOS and tvOS, which
///                              cannot be linked without an Apple SDK, the
///                              tests are compiled to objects and the probe
///                              is skipped; the same for wasm32-emscripten,
///                              which only emcc links.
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
    const ndk_option = b.option([]const u8, "android_ndk", "Android NDK root, to compile-check the JNI glue on Android targets");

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
    const is_android = t.os.tag == .linux and (t.abi == .android or t.abi == .androideabi);
    const needs_libc = t.os.tag == .linux and !is_android;

    // The Android source registers its input listener with labelle-core's
    // `core.android` (v3.1.0+). Only Android imports core, so only Android
    // fetches it. In a game the assembler overrides this import with the
    // game's own core, so both sides share one listener list.
    const core_mod: ?*std.Build.Module = if (is_android) blk: {
        const dep = b.lazyDependency("labelle_core", .{ .target = target, .optimize = optimize }) orelse break :blk null;
        break :blk dep.module("labelle-core");
    } else null;

    const gamepad_mod = b.addModule("labelle_gamepad", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (needs_libc) true else null,
        .imports = &.{
            .{ .name = "plugin_params", .module = params_mod },
        },
    });
    if (core_mod) |m| gamepad_mod.addImport("labelle-core", m);

    // Inline tests of every src/ file (root.zig references them all).
    const unit_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (needs_libc) true else null,
        .imports = &.{
            .{ .name = "plugin_params", .module = params_mod },
        },
    });
    if (core_mod) |m| unit_mod.addImport("labelle-core", m);
    // On Android the Android source references libandroid's `AInputEvent_*`
    // and the JNI glue, which only a game links (`plugin.hook.zig`). There
    // the tests are compiled to objects: analysed and code-generated, not
    // linked.
    const unit_tests = b.addTest(.{ .name = "unit", .root_module = unit_mod, .emit_object = is_android });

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
    if (core_mod) |m| gamepad_test_mod.addImport("labelle-core", m);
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
        .emit_object = is_android,
    });

    const test_step = b.step("test", "Run the unit and API tests");
    if (is_android) {
        // Nothing to run off a device: compile only.
        test_step.dependOn(&unit_tests.step);
        test_step.dependOn(&api_tests.step);
    } else {
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
        test_step.dependOn(&b.addRunArtifact(api_tests).step);
        // The Android JNI glue on the host, against a fake JavaVM/JNIEnv
        // (#29). It needs the NDK's `jni.h`, so it runs when an NDK is found
        // (as on the CI runners) and is skipped otherwise.
        if (androidSysroot(b, ndk_option)) |sysroot| {
            const jni_h = b.addWriteFiles();
            _ = jni_h.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "usr/include/jni.h" }) }, "jni.h");
            const harness_mod = b.createModule(.{
                .root_source_file = b.path("tests/jni_harness_test.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            harness_mod.addIncludePath(b.path("tests/jni_harness/include"));
            harness_mod.addIncludePath(jni_h.getDirectory());
            const c_flags: []const []const u8 = &.{ "-std=c11", "-Wall", "-Werror", "-D__ANDROID__=1" };
            harness_mod.addCSourceFile(.{ .file = b.path("src/sources/android/android_gamepad_jni.c"), .flags = c_flags });
            harness_mod.addCSourceFile(.{ .file = b.path("tests/jni_harness/fake_jni.c"), .flags = c_flags });
            const harness = b.addTest(.{ .name = "jni-harness", .root_module = harness_mod });
            test_step.dependOn(&b.addRunArtifact(harness).step);
        }
    }

    // Runtime probe: the plugin's public API against uinput pads on Linux,
    // and against real or virtual XInput pads on Windows. -Dprobe-source
    // picks the source it is built with, like `.params` in a game. On
    // Android it is an object, for the same reason as the tests.
    const probe_source = b.option(ProbeSource, "probe-source", "`.source` the probe is built with (default auto)") orelse .auto;
    const probe_hidapi = b.option(bool, "probe-hidapi", "`.hidapi` the probe is built with (default false)") orelse false;
    const probe = addProbe(b, "evdev-probe", target, optimize, needs_libc, core_mod, probe_source, probe_hidapi);
    const probe_step = b.step("probe", "Install the runtime probe (Linux uinput check, Windows XInput)");
    if (is_android) {
        probe_step.dependOn(&probe.step);
    } else {
        probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);
    }

    const check_step = b.step("check", "Compile the tests and the probe for -Dtarget without running them");
    // iOS and tvOS executables cannot be linked without an Apple SDK (Zig
    // ships libSystem stubs for macOS only), so there the check compiles
    // the same tests to objects: full semantic analysis, no link. The
    // probe is a desktop tool and is skipped.
    const apple_mobile = t.os.tag == .ios or t.os.tag == .tvos;
    // wasm32-emscripten: a game links with emcc, which also resolves the web
    // source's `labelle_gamepad_web_*` externs from web/gamepad.lib.js. Zig
    // alone cannot, so the check compiles the tests to objects there too.
    const emscripten = t.os.tag == .emscripten;
    if (apple_mobile or emscripten) {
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
            check_step.dependOn(&addProbe(b, "sdl2-probe", target, optimize, needs_libc, core_mod, .sdl2, false).step);
        }
    }

    // The JNI glue is compiled by the game (plugin.hook.zig), against the
    // NDK the backend resolves. Standalone it is compile-checked against an
    // NDK when one is given or found.
    if (is_android) {
        if (androidSysroot(b, ndk_option)) |sysroot| {
            const jni_mod = b.createModule(.{ .target = target, .optimize = optimize });
            jni_mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "usr/include" }) });
            jni_mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "usr/include", ndkTriple(t) }) });
            jni_mod.addCSourceFile(.{
                .file = b.path("src/sources/android/android_gamepad_jni.c"),
                .flags = &.{ "-std=c11", "-Wall", "-Werror" },
            });
            const jni_obj = b.addObject(.{ .name = "android_gamepad_jni", .root_module = jni_mod });
            check_step.dependOn(&jni_obj.step);
        } else if (ndk_option != null) {
            std.debug.panic("-Dandroid_ndk={s}: no NDK sysroot found under it", .{ndk_option.?});
        }
    }
}

/// `<ndk>/toolchains/llvm/prebuilt/<host>/sysroot`, from `-Dandroid_ndk` or
/// the usual environment variables. Null when none points at an NDK.
fn androidSysroot(b: *std.Build, option: ?[]const u8) ?[]const u8 {
    const host = switch (b.graph.host.result.os.tag) {
        .macos => "darwin-x86_64", // also on Apple silicon
        .windows => "windows-x86_64",
        else => "linux-x86_64",
    };
    // An explicit -Dandroid_ndk is the only candidate, so a wrong path fails
    // instead of silently falling back to the environment.
    const from_env = [_]?[]const u8{
        b.graph.environ_map.get("ANDROID_NDK_HOME"),
        b.graph.environ_map.get("ANDROID_NDK_LATEST_HOME"),
        b.graph.environ_map.get("ANDROID_NDK_ROOT"),
        b.graph.environ_map.get("ANDROID_NDK"),
    };
    const candidates: []const ?[]const u8 = if (option) |o| &.{o} else &from_env;
    for (candidates) |c| {
        const root = c orelse continue;
        if (root.len == 0) continue;
        const sysroot = b.pathJoin(&.{ root, "toolchains/llvm/prebuilt", host, "sysroot" });
        const jni_h = b.pathJoin(&.{ sysroot, "usr/include/jni.h" });
        std.Io.Dir.cwd().access(b.graph.io, jni_h, .{}) catch continue;
        return sysroot;
    }
    return null;
}

/// The NDK's per-arch include directory name.
fn ndkTriple(t: std.Target) []const u8 {
    return switch (t.cpu.arch) {
        .aarch64 => "aarch64-linux-android",
        .arm, .thumb => "arm-linux-androideabi",
        .x86_64 => "x86_64-linux-android",
        .x86 => "i686-linux-android",
        else => "aarch64-linux-android",
    };
}

/// `.source` values the probe can be built with: the plugin's `Source`
/// param. An enum, so `-Dprobe-source` rejects anything else at configure
/// time instead of writing it into the generated params file.
const ProbeSource = enum { auto, none, evdev, xinput, apple_gc, sdl2, android, web };

/// The probe executable, against a `plugin_params` built from `source` and
/// `hidapi`. On Android an object (only a game links the NDK and the JNI
/// glue), with `core_mod` as its `labelle-core`.
fn addProbe(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    needs_libc: bool,
    core_mod: ?*std.Build.Module,
    source: ProbeSource,
    hidapi: bool,
) *std.Build.Step.Compile {
    const params = b.addWriteFiles().add(b.fmt("{s}_params.zig", .{name}), b.fmt(
        "pub const Source = enum {{ auto, none, evdev, xinput, apple_gc, sdl2, android, web }};\n" ++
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
    if (core_mod) |m| mod.addImport("labelle-core", m);
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("tools/evdev_probe.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gamepad", .module = mod }},
    });
    if (core_mod != null) return b.addObject(.{ .name = name, .root_module = probe_mod });
    return b.addExecutable(.{ .name = name, .root_module = probe_mod });
}
