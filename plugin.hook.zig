//! labelle-gamepad native build hook (labelle-assembler#518).
//!
//! The assembler copies this file next to a game's generated `build.zig` as
//! `plugin_gamepad_build_hook.zig` and calls `postWire(b, ctx)` once the
//! game artifact is assembled, with
//! `ctx = .{ .artifact, .module, .plugin_dep, .target, .optimize }`.
//!
//! Only Android needs it: the Android source (`src/sources/android/`) walks
//! Android's InputManager through JNI in C, which needs the NDK headers. The
//! backend's own hook gives the game artifact the NDK sysroot (its libc
//! file), so the C file is compiled into the game here instead of in this
//! package, and the game links `libandroid` (the `AInputEvent_*` functions)
//! and `liblog`. Every other target is left untouched.
//!
//! Like every staged hook, this file imports nothing from the package: it
//! reaches the C file through `ctx.plugin_dep`.

const std = @import("std");

pub fn postWire(b: *std.Build, ctx: anytype) void {
    _ = b;
    const t = ctx.target.result;
    const is_android = t.os.tag == .linux and (t.abi == .android or t.abi == .androideabi);
    if (!is_android) return;

    // The JNI glue includes <jni.h> and <android/*.h> from the NDK sysroot,
    // which the backend's hook installs on the game artifact as its libc.
    ctx.module.link_libc = true;
    ctx.module.addCSourceFile(.{
        .file = ctx.plugin_dep.path("src/sources/android/android_gamepad_jni.c"),
        .flags = &.{"-std=c11"},
    });
    ctx.artifact.root_module.linkSystemLibrary("android", .{});
    ctx.artifact.root_module.linkSystemLibrary("log", .{});
}
