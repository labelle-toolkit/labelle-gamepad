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
///                              ANDROID_NDK)
///   zig build probe            install zig-out/bin/evdev-probe, the runtime
///                              probe: Linux uinput check
///                              (tools/run_detection_check.sh), and on
///                              Windows the XInput source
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
    }

    // Runtime probe: the plugin's public API against uinput pads on Linux,
    // and against real or virtual XInput pads on Windows.
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("tools/evdev_probe.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gamepad", .module = gamepad_mod },
        },
    });
    // Android: an object, for the same reason as the tests.
    const probe = if (is_android)
        b.addObject(.{ .name = "evdev-probe", .root_module = probe_mod })
    else
        b.addExecutable(.{ .name = "evdev-probe", .root_module = probe_mod });
    const probe_step = b.step("probe", "Install the runtime probe (Linux uinput check, Windows XInput)");
    if (is_android) {
        probe_step.dependOn(&probe.step);
    } else {
        probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);
    }

    const check_step = b.step("check", "Compile the tests and the probe for -Dtarget without running them");
    check_step.dependOn(&unit_tests.step);
    check_step.dependOn(&api_tests.step);
    check_step.dependOn(&probe.step);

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
