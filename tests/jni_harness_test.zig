//! Host tests of the Android JNI glue (`src/sources/android/android_gamepad_jni.c`)
//! against a fake JavaVM/JNIEnv (`tests/jni_harness/fake_jni.c`): a setup that
//! fails part way can run again (#29), reports whether discovery is ready, and
//! leaves no extra global refs behind.
const std = @import("std");
const testing = std.testing;

extern var fake_fail_attach: c_int;
extern var fake_fail_input_device: c_int;
extern var fake_fail_system_service: c_int;
extern var fake_shim_present: c_int;
extern var fake_live_global_refs: c_int;
extern var fake_registrations: c_int;
extern var fake_unregistrations: c_int;
extern var fake_devices_added: c_int;
extern fn fake_jni_reset() ?*const anyopaque;

extern fn labelle_gamepad_android_init(activity: ?*const anyopaque) c_int;
extern fn labelle_gamepad_android_shutdown() void;

test "jni: no activity is not ready" {
    _ = fake_jni_reset();
    try testing.expectEqual(@as(c_int, 0), labelle_gamepad_android_init(null));
}

test "jni: a full setup is ready and enumerates the pad" {
    const activity = fake_jni_reset();
    try testing.expectEqual(@as(c_int, 1), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 1), fake_devices_added);
    // InputDevice class + InputManager; no shim, so no listener refs.
    try testing.expectEqual(@as(c_int, 2), fake_live_global_refs);
    labelle_gamepad_android_shutdown();
    try testing.expectEqual(@as(c_int, 0), fake_live_global_refs);
}

test "jni: a failed thread attach is not ready, and a retry succeeds (#29)" {
    const activity = fake_jni_reset();
    fake_fail_attach = 1;
    try testing.expectEqual(@as(c_int, 0), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 0), fake_live_global_refs);
    fake_fail_attach = 0;
    try testing.expectEqual(@as(c_int, 1), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 1), fake_devices_added);
    labelle_gamepad_android_shutdown();
    try testing.expectEqual(@as(c_int, 0), fake_live_global_refs);
}

test "jni: no InputManager is not ready; the retry keeps the cached class, no leak (#29)" {
    const activity = fake_jni_reset();
    fake_fail_system_service = 1;
    try testing.expectEqual(@as(c_int, 0), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 1), fake_live_global_refs); // the InputDevice class
    try testing.expectEqual(@as(c_int, 0), fake_devices_added);
    fake_fail_system_service = 0;
    try testing.expectEqual(@as(c_int, 1), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 2), fake_live_global_refs); // not 3
    try testing.expectEqual(@as(c_int, 1), fake_devices_added);
    labelle_gamepad_android_shutdown();
    try testing.expectEqual(@as(c_int, 0), fake_live_global_refs);
}

test "jni: no InputDevice class is not ready; the retry keeps the InputManager, no leak (#29)" {
    const activity = fake_jni_reset();
    fake_fail_input_device = 1;
    try testing.expectEqual(@as(c_int, 0), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 1), fake_live_global_refs); // the InputManager
    fake_fail_input_device = 0;
    try testing.expectEqual(@as(c_int, 1), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 2), fake_live_global_refs);
    try testing.expectEqual(@as(c_int, 1), fake_devices_added);
    labelle_gamepad_android_shutdown();
    try testing.expectEqual(@as(c_int, 0), fake_live_global_refs);
}

test "jni: with the shim, a retry registers the listener once (#29)" {
    const activity = fake_jni_reset();
    fake_shim_present = 1;
    fake_fail_input_device = 1; // the listener registers, but setup is not ready
    try testing.expectEqual(@as(c_int, 0), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 1), fake_registrations);
    fake_fail_input_device = 0;
    try testing.expectEqual(@as(c_int, 1), labelle_gamepad_android_init(activity));
    try testing.expectEqual(@as(c_int, 1), fake_registrations);
    // InputManager, listener, handler, InputDevice class.
    try testing.expectEqual(@as(c_int, 4), fake_live_global_refs);
    labelle_gamepad_android_shutdown();
    try testing.expectEqual(@as(c_int, 1), fake_unregistrations);
    try testing.expectEqual(@as(c_int, 0), fake_live_global_refs);
}
