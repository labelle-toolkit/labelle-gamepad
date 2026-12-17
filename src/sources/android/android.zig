//! Android gamepad source (labelle-toolkit/labelle-gamepad#4).
//!
//! Merges labelle-android-gamepad (the per-device state, the InputManager JNI
//! glue and the Java shim) with the hotplug registry of labelle-core's
//! `gamepad_source/android.zig`. Nothing here goes through a backend: input
//! arrives through core's generic Android seam, `core.android` (labelle-core
//! v3.1.0, labelle-core#89), which backends feed (labelle-bgfx v0.54.0 offers
//! every `AInputEvent` to its listeners first, labelle-bgfx#295).
//!
//! ## Files
//!
//! | File | What |
//! |------|------|
//! | `android.zig` (this) | the source: hotplug registry, the `core.android` input listener, per-frame state |
//! | `state.zig` | per-device buttons and axes, keycode mapping, axis-routing quirks (pure Zig) |
//! | `android_gamepad_jni.c` | InputManager enumeration, polling and the Java listener binding (JNI) |
//! | `java/com/labelle/gamepad/LabelleInputDeviceListener.java` | the live-hotplug shim (needs APK packaging that does not exist yet) |
//!
//! The C file needs the NDK headers, so it is compiled into the game, not
//! here: the plugin's build hook (`plugin.hook.zig` `postWire`) adds it with
//! `-landroid -llog` on Android targets.
//!
//! ## How it works
//!
//! * **Setup** (`init`, from `Systems.setup`): registers `onInputEvent` with
//!   `core.android.addInputEventListener` and starts the JNI glue with
//!   `core.android.nativeActivity()`. When the activity does not exist yet,
//!   the JNI start is retried on every `pollEvents`.
//! * **Hotplug**: the JNI glue reports gamepad/joystick devices (startup
//!   enumeration, then the Java listener when the APK ships it, else a
//!   throttled re-enumeration from `pollEvents`) through
//!   `labelle_gamepad_android_device_added/_removed`. The registry keeps one
//!   record per Android device id, and `pollEvents` turns its transitions
//!   into `GamepadEvent`s with the edge-ack invariant (`types.GamepadEvent`):
//!   a pad's reported state advances only when its event was written to
//!   `out`, and a connect plus disconnect between two drains still yields
//!   both events, in order.
//! * **Input**: `onInputEvent` takes gamepad KEY events (from a GAMEPAD or
//!   JOYSTICK source) and JOYSTICK MOTION events, feeds them to `state.zig`
//!   and consumes them, so the backend's own handling skips them. BACK from a
//!   pad is consumed too (controllers map B or select to it; unconsumed, it
//!   would quit the activity), the routing labelle-bgfx did itself before
//!   the seam. Other keys (HOME, volume) and touch pass through.
//! * **State**: `update()` copies each pad's canonical buttons and axes once
//!   per frame and derives the press edges. A pad reads idle until its
//!   connect has been delivered by `pollEvents`; a button held at that point
//!   reads as a press on the first frame after.
//! * **Identity**: `slot` is the Android device id (sparse, stable while
//!   connected), `name` is `InputDevice.getName()`, `guid` is a hash of
//!   `InputDevice.getDescriptor()`, `type_hint` comes from the name.
//!
//! ## Threading
//!
//! Input events arrive on the NativeActivity glue thread, which is the game
//! thread. JNI hotplug callbacks may arrive on the main Looper thread, so the
//! registry is guarded by a spinlock (hotplug rate, a few loads and stores).
//!
//! ## Host / cross-compile
//!
//! Everything that touches the NDK, JNI or `labelle-core` is behind
//! `is_android`, so the file compiles on every target and its logic is unit
//! tested on the host by calling the registry and the routing directly.

const std = @import("std");
const builtin = @import("builtin");

const types = @import("../../types.zig");
const mapping = @import("../../mapping.zig");
pub const state = @import("state.zig");

const GamepadEvent = types.GamepadEvent;
const GamepadDescription = types.GamepadDescription;

/// There is no `Os.Tag.android`; Android is an ABI of `.linux`.
pub const is_android = builtin.target.abi == .android or builtin.target.abi == .androideabi;

pub const name = "android";

/// Pads tracked at once (Android exposes a handful of input devices).
pub const MAX_PADS = 8;

/// Without the Java listener, re-enumerate the input devices every this many
/// `pollEvents` calls (about twice a second at 60 fps). Startup enumeration
/// already ran in `init`. With the listener, do the same only while a device
/// refused for lack of a record waits to be offered again.
pub const POLL_EVERY_N_CALLS: u32 = 30;

const MAX_BUTTONS = state.MAX_BUTTONS;
const AXIS_COUNT = state.MAX_AXES;

// ── Android constants (android/input.h, android.view.InputDevice) ──────

pub const SOURCE_DPAD: i32 = 0x00000201;
pub const SOURCE_GAMEPAD: i32 = 0x00000401;
pub const SOURCE_TOUCHSCREEN: i32 = 0x00001002;
pub const SOURCE_JOYSTICK: i32 = 0x01000010;

pub const AINPUT_EVENT_TYPE_KEY: i32 = 1;
pub const AINPUT_EVENT_TYPE_MOTION: i32 = 2;
pub const AKEY_EVENT_ACTION_DOWN: i32 = 0;
pub const AKEY_EVENT_ACTION_UP: i32 = 1;
pub const AKEYCODE_BACK: i32 = 4;
const AKEYCODE_VOLUME_UP: i32 = 24;

/// `AMOTION_EVENT_AXIS_*` ids, in the `state.FA_*` order `applyMotion` takes.
pub const forwarded_axis_ids = [state.FORWARDED_AXIS_COUNT]i32{
    0, // AXIS_X        → FA_X
    1, // AXIS_Y        → FA_Y
    11, // AXIS_Z       → FA_Z
    14, // AXIS_RZ      → FA_RZ
    12, // AXIS_RX      → FA_RX
    13, // AXIS_RY      → FA_RY
    17, // AXIS_LTRIGGER → FA_LTRIGGER
    18, // AXIS_RTRIGGER → FA_RTRIGGER
    22, // AXIS_GAS     → FA_GAS
    23, // AXIS_BRAKE   → FA_BRAKE
    15, // AXIS_HAT_X   → FA_HAT_X
    16, // AXIS_HAT_Y   → FA_HAT_Y
};

/// Classify a device from its `InputDevice.getSources()` bitmask. A real
/// controller (gamepad or joystick bits) wins over a bare d-pad; a device
/// with only the d-pad (TV remote, set-top box) is `.dpad_remote`.
pub fn classifySources(sources: i32) types.SourceClass {
    if ((sources & SOURCE_GAMEPAD) == SOURCE_GAMEPAD) return .gamepad;
    if ((sources & SOURCE_JOYSTICK) == SOURCE_JOYSTICK) return .gamepad;
    if ((sources & SOURCE_DPAD) == SOURCE_DPAD) return .dpad_remote;
    return .unknown;
}

/// True when an input event's source is a controller.
pub fn fromPad(source: i32) bool {
    return (source & SOURCE_GAMEPAD) == SOURCE_GAMEPAD or
        (source & SOURCE_JOYSTICK) == SOURCE_JOYSTICK;
}

/// Hash a device descriptor (stable per physical device) into a 16-byte
/// reconnection key. Identity, not crypto.
pub fn descriptorGuid(descriptor: []const u8) [16]u8 {
    var out: [16]u8 = undefined;
    const lo = std.hash.Wyhash.hash(0x9E3779B97F4A7C15, descriptor);
    const hi = std.hash.Wyhash.hash(0xC2B2AE3D27D4EB4F, descriptor);
    std.mem.writeInt(u64, out[0..8], lo, .little);
    std.mem.writeInt(u64, out[8..16], hi, .little);
    return out;
}

// ── Input routing (pure; the listener applies the result) ──────────────

pub const KeyRoute = enum {
    /// Not ours: the backend handles it.
    pass,
    /// A controller button went down: apply it and consume.
    press,
    /// A controller button went up: apply it and consume.
    release,
    /// From a controller, no state change, but consume it (BACK, or a key
    /// action other than down/up for a mapped button).
    consume,
};

/// What the listener does with a KEY event. `registered` is true when the
/// event's device id is a connected pad in the hotplug registry: BACK is
/// consumed only then, so a combo device whose keys carry the GAMEPAD source
/// bit (some TV remotes, keyboard-gamepads) keeps the system BACK.
pub fn routeKey(source: i32, keycode: i32, action: i32, registered: bool) KeyRoute {
    if (!fromPad(source)) return .pass;
    if (keycode == AKEYCODE_BACK) return if (registered) .consume else .pass;
    if (state.keycodeToButton(keycode) == null) return .pass; // HOME, volume, …
    return switch (action) {
        AKEY_EVENT_ACTION_DOWN => .press,
        AKEY_EVENT_ACTION_UP => .release,
        else => .consume,
    };
}

/// True when a MOTION event carries controller axes (sticks, triggers, hat).
pub fn routeMotion(source: i32) bool {
    return (source & SOURCE_JOYSTICK) == SOURCE_JOYSTICK;
}

// ── Hotplug registry + per-frame state ─────────────────────────────────

const Pad = struct {
    // Registry (any thread, under `lock`).
    in_use: bool = false,
    device_id: i32 = 0,
    /// Live: the JNI glue reports the device present.
    connected: bool = false,
    /// What `pollEvents` last delivered for this pad (edge-ack state).
    reported: bool = false,
    /// Live transitions not delivered yet: 0, 1 or 2. Always `reported`
    /// toggled `pending` times equals `connected`; past 2 a full cycle is
    /// folded away (2 is kept for an even count, 1 for an odd one).
    pending: u8 = 0,
    name: [types.NAME_CAPACITY:0]u8 = @splat(0),
    name_len: u8 = 0,
    guid: ?[16]u8 = null,
    source_class: types.SourceClass = .unknown,
    type_hint: types.TypeHint = .unknown,

    // Frame state (written by `update`, under `lock`).
    was_live: bool = false,
    prev_buttons: [MAX_BUTTONS]bool = @splat(false),
    cur_buttons: [MAX_BUTTONS]bool = @splat(false),
    axes: [AXIS_COUNT]f32 = @splat(0),

    fn nameSlice(self: *const Pad) []const u8 {
        return self.name[0..self.name_len];
    }

    fn setName(self: *Pad, text: []const u8) void {
        const n = @min(text.len, types.NAME_CAPACITY);
        @memcpy(self.name[0..n], text[0..n]);
        @memset(self.name[n..], 0);
        self.name_len = @intCast(n);
    }

    fn toggle(self: *Pad, now_connected: bool) void {
        if (self.connected == now_connected) return;
        self.connected = now_connected;
        self.pending = if (self.pending == 2) 1 else self.pending + 1;
    }

    /// Nothing left to deliver and not present: the record can be reused.
    fn idle(self: *const Pad) bool {
        return !self.connected and !self.reported and self.pending == 0;
    }
};

var pads: [MAX_PADS]Pad = @splat(.{});
var lock: state.SpinLock = .{};
var initialized: bool = false;
/// The JNI glue's discovery is ready (`labelle_gamepad_android_init`
/// returned 1): polling and the listener can run.
var jni_started: bool = false;
/// Setup was attempted at least once, so `deinit` must shut the glue down
/// even when it never became ready (a partial setup holds global refs).
var jni_attempted: bool = false;
/// `pollEvents` calls left before the next setup retry (#29).
var setup_countdown: u32 = 0;
/// The one-time "setup failed, retrying" warning was logged.
var setup_failure_warned: bool = false;
var poll_countdown: u32 = 0;
/// `pollEvents` calls that found no activity yet, up to the warning (#22).
var activity_missing_calls: u32 = 0;

/// How many `pollEvents` calls (frames) may pass with no activity before
/// the one-time warning: about 10 s at 60 fps, far past any real startup.
const ACTIVITY_WARN_AFTER_CALLS: u32 = 600;

/// Count one call that found no activity. True exactly once, on the call
/// that reaches `ACTIVITY_WARN_AFTER_CALLS`.
fn activityMissing() bool {
    if (activity_missing_calls > ACTIVITY_WARN_AFTER_CALLS) return false;
    activity_missing_calls += 1;
    return activity_missing_calls == ACTIVITY_WARN_AFTER_CALLS;
}
/// Set when `deviceAdded` refused a device because every record was taken.
/// The JNI glue leaves a refused device unknown and only a re-enumeration
/// offers it again, so `pollDue` keeps polling while this is set, even with
/// the Java listener active (its callbacks never repeat an add).
var refused_pending = std.atomic.Value(bool).init(false);

/// Device ids already warned about as refused (no free record), so the
/// warning comes once per device and not on every re-enumeration (#24). An
/// id leaves the set when it gets a record, or when `deviceRemoved` reports
/// it. The JNI glue only reports devices it had reported as added, which a
/// refused one never was, so a refused device that goes away usually stays
/// in the set. So that such stale ids can't fill it for good, a new id
/// replaces a stored one in turn once it is full. Android doesn't reuse
/// device ids, so a stale id costs nothing else; at worst a device still
/// refused after 32 newer refusals is warned about once more. Guarded by
/// `lock`.
var refused_warned: [MAX_REFUSED_WARNED]i32 = undefined;
var refused_warned_len: usize = 0;
/// The entry the next id replaces when the set is full.
var refused_warned_next: usize = 0;
const MAX_REFUSED_WARNED = 32;
/// Test seam: refusal warnings that would have been logged.
var test_refused_warnings: u32 = 0;

/// True when `device_id`'s refusal should be warned about: the first time
/// for that id. Caller holds `lock`.
fn firstRefusalLocked(device_id: i32) bool {
    for (refused_warned[0..refused_warned_len]) |id| if (id == device_id) return false;
    if (refused_warned_len < refused_warned.len) {
        refused_warned[refused_warned_len] = device_id;
        refused_warned_len += 1;
    } else {
        refused_warned[refused_warned_next] = device_id;
        refused_warned_next = (refused_warned_next + 1) % refused_warned.len;
    }
    return true;
}

/// Forget a refused id, so a later refusal warns again. Caller holds `lock`.
fn forgetRefusalLocked(device_id: i32) void {
    for (refused_warned[0..refused_warned_len], 0..) |id, i| if (id == device_id) {
        refused_warned_len -= 1;
        refused_warned[i] = refused_warned[refused_warned_len];
        return;
    };
}

fn findLocked(device_id: i32) ?*Pad {
    for (&pads) |*p| {
        if (p.in_use and p.device_id == device_id) return p;
    }
    return null;
}

fn slotPadLocked(slot: u32) ?*Pad {
    return findLocked(@bitCast(slot));
}

/// Connected now, and the connect of THIS connection delivered. After a
/// same-id reconnect, `reported` still acknowledges the old connection
/// while `pending` holds the undelivered disconnect and connect, so the pad
/// stays idle until both are drained.
fn live(p: *const Pad) bool {
    return p.connected and p.reported and p.pending == 0;
}

/// True when `device_id` is a connected pad in the registry.
fn isRegistered(device_id: i32) bool {
    lock.lock();
    defer lock.unlock();
    const p = findLocked(device_id) orelse return false;
    return p.connected;
}

/// The JNI glue found a gamepad/joystick device (`device_added`). Any
/// thread. Re-reporting a connected device refreshes its identity only.
/// Returns false when every record is taken: the glue then does not mark the
/// device as known, so its next re-enumeration offers it again.
///
/// The state record is created under the registry lock, before the pad
/// reads as connected: an input event that sees the pad registered always
/// finds its record (lock order registry → state, as in `update`).
pub fn deviceAdded(device_id: i32, sources: i32, name_text: []const u8, descriptor: []const u8) bool {
    lock.lock();
    defer lock.unlock();
    const p = findLocked(device_id) orelse blk: {
        for (&pads) |*q| {
            if (!q.in_use or q.idle()) {
                q.* = .{ .in_use = true, .device_id = device_id };
                break :blk q;
            }
        }
        break :blk null;
    } orelse {
        if (firstRefusalLocked(device_id)) {
            if (builtin.is_test)
                test_refused_warnings += 1
            else
                std.log.scoped(.gamepad).warn("android: more than {d} controllers, device {d} ignored for now", .{ MAX_PADS, device_id });
        }
        refused_pending.store(true, .release);
        return false;
    };
    forgetRefusalLocked(device_id);
    p.setName(name_text);
    // No descriptor, no identity: an empty one would give every such
    // pad the same reconnect key.
    p.guid = if (descriptor.len == 0) null else descriptorGuid(descriptor);
    p.source_class = classifySources(sources);
    p.type_hint = mapping.typeHintFromName(p.nameSlice());
    state.setDeviceQuirkByName(device_id, name_text);
    p.toggle(true);
    return true;
}

/// The JNI glue lost a device (`device_removed`). Any thread. The state
/// record goes under the registry lock too, so a re-add of the same id
/// racing this call cannot lose its fresh record.
pub fn deviceRemoved(device_id: i32) void {
    lock.lock();
    defer lock.unlock();
    forgetRefusalLocked(device_id);
    const p = findLocked(device_id) orelse return;
    p.toggle(false);
    state.removeDevice(device_id);
}

// ── Platform layer (Android only) ──────────────────────────────────────

/// labelle-core's generic Android seam. Imported only on Android: the plugin
/// has no build dependency on core elsewhere. In a game the assembler injects
/// the game's own core under `labelle-core`; standalone, build.zig wires the
/// pinned v3.1.0.
///
/// Public for `root.android_core`, which games check against their own
/// `core.android` at compile time (#22). An empty struct when this file is
/// compiled for another OS (its tests); it is only the active source on
/// Android.
pub const core_android = if (is_android) blk: {
    const core = @import("labelle-core");
    if (!@hasDecl(core, "android"))
        @compileError("labelle-gamepad: the Android source needs labelle-core >= 3.1.0 (`core.android`)");
    break :blk core.android;
} else struct {};

const ndk = if (is_android) struct {
    const AInputEvent = core_android.AInputEvent;
    extern fn AInputEvent_getType(event: *AInputEvent) i32;
    extern fn AInputEvent_getSource(event: *AInputEvent) i32;
    extern fn AInputEvent_getDeviceId(event: *AInputEvent) i32;
    extern fn AKeyEvent_getAction(event: *AInputEvent) i32;
    extern fn AKeyEvent_getKeyCode(event: *AInputEvent) i32;
    extern fn AMotionEvent_getAxisValue(event: *AInputEvent, axis: i32, pointer_index: usize) f32;
    extern fn AMotionEvent_getHistorySize(event: *AInputEvent) usize;
    extern fn AMotionEvent_getHistoricalAxisValue(event: *AInputEvent, axis: i32, pointer_index: usize, history_index: usize) f32;

    // android_gamepad_jni.c
    extern fn labelle_gamepad_android_init(activity: ?*const anyopaque) c_int;
    extern fn labelle_gamepad_android_poll() c_int;
    extern fn labelle_gamepad_android_listener_active() c_int;
    extern fn labelle_gamepad_android_shutdown() void;
} else struct {};

comptime {
    if (is_android) {
        @export(&deviceAddedC, .{ .name = "labelle_gamepad_android_device_added" });
        @export(&deviceRemovedC, .{ .name = "labelle_gamepad_android_device_removed" });
    }
}

fn deviceAddedC(
    device_id: i32,
    sources: i32,
    name_ptr: [*]const u8,
    name_len: usize,
    descriptor_ptr: [*]const u8,
    descriptor_len: usize,
) callconv(.c) c_int {
    return @intFromBool(deviceAdded(device_id, sources, name_ptr[0..name_len], descriptor_ptr[0..descriptor_len]));
}

fn deviceRemovedC(device_id: i32) callconv(.c) void {
    deviceRemoved(device_id);
}

/// The `core.android` input listener. True consumes the event: later
/// listeners and the backend's own handling skip it.
fn onInputEvent(event: *core_android.AInputEvent) bool {
    const etype = ndk.AInputEvent_getType(event);
    const source = ndk.AInputEvent_getSource(event);
    const device_id = ndk.AInputEvent_getDeviceId(event);
    if (etype == AINPUT_EVENT_TYPE_KEY) {
        const keycode = ndk.AKeyEvent_getKeyCode(event);
        switch (routeKey(source, keycode, ndk.AKeyEvent_getAction(event), isRegistered(device_id))) {
            .pass => return false,
            .press => state.applyKey(device_id, keycode, true),
            .release => state.applyKey(device_id, keycode, false),
            .consume => {},
        }
        return true;
    }
    if (etype == AINPUT_EVENT_TYPE_MOTION and routeMotion(source)) {
        applyMotionSamples(device_id, ndk.AMotionEvent_getHistorySize(event), NdkMotion{ .event = event });
        return true;
    }
    return false;
}

/// Reads one `AMotionEvent`'s samples for `applyMotionSamples`.
const NdkMotion = struct {
    event: *core_android.AInputEvent,

    fn axis(self: NdkMotion, axis_id: i32, history: ?usize) f32 {
        return if (history) |h|
            ndk.AMotionEvent_getHistoricalAxisValue(self.event, axis_id, 0, h)
        else
            ndk.AMotionEvent_getAxisValue(self.event, axis_id, 0);
    }
};

/// Feed every sample of one motion event to the state, oldest first: the
/// `history` batched samples, then the current one (labelle-gamepad#31).
/// Android batches joystick samples into one MotionEvent, so a hat or
/// analog-trigger press and release can both sit in its history; reading
/// only the current sample would never show the press, and `pressed_latch`
/// could not keep it. `reader.axis(axis_id, history_index_or_null)` returns
/// a sample's value (null = the current sample).
fn applyMotionSamples(device_id: i32, history: usize, reader: anytype) void {
    var axes: [state.FORWARDED_AXIS_COUNT]f32 = undefined;
    for (0..history) |h| {
        for (&axes, forwarded_axis_ids) |*v, axis_id| v.* = reader.axis(axis_id, h);
        state.applyMotion(device_id, axes);
    }
    for (&axes, forwarded_axis_ids) |*v, axis_id| v.* = reader.axis(axis_id, null);
    state.applyMotion(device_id, axes);
}

/// Start the JNI glue once the activity exists. Cheap when already started.
/// A setup that fails (no attached thread, no `InputDevice`, no
/// `InputManager`) is retried every `POLL_EVERY_N_CALLS` calls instead of
/// leaving discovery off for the session (#29).
fn startJni() void {
    if (comptime is_android) {
        if (jni_started) return;
        if (!setupDue()) return;
        const activity = core_android.nativeActivity() orelse {
            // bgfx sets the activity on the game's labelle-core. Still none
            // long after startup means this plugin was built against its
            // own copy of labelle-core (the build did not pass it the
            // game's core), so its input listener sits on a `core.android`
            // nobody dispatches to: no gamepad input will ever arrive.
            if (activityMissing()) std.log.scoped(.gamepad).warn(
                "android: no activity on this plugin's labelle-core after {d} frames; it is likely not the game's labelle-core, so no gamepad input can arrive (check that the build gives the gamepad plugin the game's labelle-core)",
                .{ACTIVITY_WARN_AFTER_CALLS},
            );
            return;
        };
        jni_attempted = true;
        if (ndk.labelle_gamepad_android_init(activity) != 0) {
            jni_started = true;
            poll_countdown = POLL_EVERY_N_CALLS;
            return;
        }
        if (setupFailed()) std.log.scoped(.gamepad).warn(
            "android: controller discovery could not be set up (JNI attach, InputDevice or InputManager failed); retrying every {d} frames",
            .{POLL_EVERY_N_CALLS},
        );
    }
}

/// One `startJni` call's retry gate: true when a setup attempt may run now.
/// The first attempt is immediate; after a failure, `setupFailed` makes the
/// next `POLL_EVERY_N_CALLS` calls skip it.
fn setupDue() bool {
    if (setup_countdown > 0) {
        setup_countdown -= 1;
        return false;
    }
    return true;
}

/// Record a failed setup attempt. True the first time, for the warning.
fn setupFailed() bool {
    setup_countdown = POLL_EVERY_N_CALLS;
    if (setup_failure_warned) return false;
    setup_failure_warned = true;
    return true;
}

/// Re-enumerate every `POLL_EVERY_N_CALLS` calls when `pollDue` says so.
fn pollJni() void {
    if (comptime is_android) {
        if (!jni_started) return;
        const listener_active = ndk.labelle_gamepad_android_listener_active() != 0;
        if (pollDue(listener_active))
            pollDone(listener_active, ndk.labelle_gamepad_android_poll() != 0);
    }
}

/// One `pollEvents` tick of the re-enumeration throttle. True when the JNI
/// glue should re-enumerate now: every `POLL_EVERY_N_CALLS` calls without the
/// Java listener, and with it only while a refused device waits. Clears the
/// refusal it is about to retry: a device refused again sets it again.
fn pollDue(listener_active: bool) bool {
    if (listener_active and !refused_pending.load(.acquire)) return false;
    if (poll_countdown > 0) {
        poll_countdown -= 1;
        return false;
    }
    poll_countdown = POLL_EVERY_N_CALLS;
    refused_pending.store(false, .release);
    return true;
}

/// After a poll `pollDue` allowed: with the Java listener, a scan that did
/// not complete may not have offered the refused device again, so ask for
/// another one. Only ever sets the flag, so it cannot hide a refusal that
/// happened meanwhile.
fn pollDone(listener_active: bool, complete: bool) void {
    if (listener_active and !complete) refused_pending.store(true, .release);
}

// ── The source contract ────────────────────────────────────────────────

pub fn init() void {
    if (initialized) return;
    initialized = true;
    if (comptime is_android) {
        core_android.addInputEventListener(&onInputEvent) catch {
            std.log.scoped(.gamepad).warn("android: core.android has no room for another input listener; controller input disabled", .{});
        };
        startJni();
    }
}

pub fn deinit() void {
    if (comptime is_android) {
        if (initialized) core_android.removeInputEventListener(&onInputEvent);
        if (jni_attempted) ndk.labelle_gamepad_android_shutdown();
    }
    jni_started = false;
    jni_attempted = false;
    setup_countdown = 0;
    setup_failure_warned = false;
    initialized = false;
    poll_countdown = 0;
    activity_missing_calls = 0;
    refused_pending.store(false, .release);
    lock.lock();
    pads = @splat(.{});
    refused_warned_len = 0;
    refused_warned_next = 0;
    test_refused_warnings = 0;
    lock.unlock();
    state.reset();
}

/// Drain hotplug edges: every undelivered transition of every pad, in
/// order. A pad's delivered state advances only when its event fits in
/// `out`, so an edge that doesn't fit re-fires next call.
pub fn pollEvents(out: []GamepadEvent) usize {
    if (!initialized) init();
    startJni();
    pollJni();
    lock.lock();
    defer lock.unlock();
    var written: usize = 0;
    for (&pads) |*p| {
        if (!p.in_use) continue;
        while (p.pending > 0) : (p.pending -= 1) {
            if (written == out.len) return written;
            const slot: u32 = @bitCast(p.device_id);
            const connecting = !p.reported;
            if (connecting) {
                // A new lifetime: drop the frame history of the last one.
                // The same id can drop and regain its sources between two
                // update() calls, and a button held then must still read as
                // a press on the new connection's first frame.
                p.was_live = false;
                p.prev_buttons = @splat(false);
                p.cur_buttons = @splat(false);
                p.axes = @splat(0);
                var ev = GamepadEvent.connected(slot, p.nameSlice());
                ev.guid = p.guid;
                ev.source_class = p.source_class;
                ev.type_hint = p.type_hint;
                out[written] = ev;
            } else {
                out[written] = GamepadEvent.disconnected(slot);
            }
            written += 1;
            p.reported = connecting;
        }
        if (p.idle()) p.in_use = false;
    }
    return written;
}

/// Snapshot of the controllers the JNI glue reports present, including
/// ones whose connect is not delivered yet.
pub fn describe(out: []GamepadDescription) usize {
    if (!initialized) init();
    lock.lock();
    defer lock.unlock();
    var n: usize = 0;
    for (&pads) |*p| {
        if (n == out.len) break;
        if (!p.in_use or !p.connected) continue;
        var d = GamepadDescription{
            .slot = @bitCast(p.device_id),
            .connected = true,
            .guid = p.guid,
            .source_class = p.source_class,
            .type_hint = p.type_hint,
        };
        d.setName(p.nameSlice());
        out[n] = d;
        n += 1;
    }
    return n;
}

/// Once per frame: copy each pad's canonical state and rotate the press
/// edges. A pad reads idle until its connect is delivered; on the first
/// frame after, a held button reads as a press.
pub fn update() void {
    if (!initialized) init();
    lock.lock();
    defer lock.unlock();
    for (&pads) |*p| {
        if (!p.in_use) continue;
        const is_live = live(p);
        if (is_live) {
            const snap = state.snapshot(@bitCast(p.device_id));
            p.prev_buttons = if (p.was_live) p.cur_buttons else @splat(false);
            p.cur_buttons = snap.buttons;
            p.axes = snap.axes;
        } else {
            p.prev_buttons = @splat(false);
            p.cur_buttons = @splat(false);
            p.axes = @splat(0);
        }
        p.was_live = is_live;
    }
}

pub fn isAvailable(slot: u32) bool {
    lock.lock();
    defer lock.unlock();
    const p = slotPadLocked(slot) orelse return false;
    return live(p);
}

pub fn isButtonDown(slot: u32, button: u32) bool {
    if (button >= MAX_BUTTONS) return false;
    lock.lock();
    defer lock.unlock();
    const p = slotPadLocked(slot) orelse return false;
    return live(p) and p.cur_buttons[button];
}

pub fn isButtonPressed(slot: u32, button: u32) bool {
    if (button >= MAX_BUTTONS) return false;
    lock.lock();
    defer lock.unlock();
    const p = slotPadLocked(slot) orelse return false;
    return live(p) and p.cur_buttons[button] and !p.prev_buttons[button];
}

pub fn axisValue(slot: u32, axis: u32) f32 {
    if (axis >= AXIS_COUNT) return 0;
    lock.lock();
    defer lock.unlock();
    const p = slotPadLocked(slot) orelse return 0;
    return if (live(p)) p.axes[axis] else 0;
}

// ── Tests (every host: the registry and routing, no JNI) ───────────────

const testing = std.testing;

const AKEYCODE_BUTTON_A: i32 = 96;
const AKEYCODE_BUTTON_B: i32 = 97;
const PAD_SOURCES: i32 = SOURCE_GAMEPAD | SOURCE_JOYSTICK;

fn btn(b: types.Button) u32 {
    return mapping.buttonCode(b);
}

fn ax(a: types.Axis) u32 {
    return mapping.axisCode(a);
}

fn fresh() void {
    deinit();
    init();
}

fn drain() usize {
    var evs: [8]GamepadEvent = undefined;
    return pollEvents(&evs);
}

test "android: the source satisfies the contract and reads idle with no pads" {
    fresh();
    defer deinit();
    update();
    try testing.expectEqual(@as(usize, 0), drain());
    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 0), describe(&descs));
    try testing.expect(!isAvailable(0));
    try testing.expect(!isButtonDown(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.left_x)));
}

test "android: classifySources and fromPad" {
    try testing.expectEqual(types.SourceClass.gamepad, classifySources(SOURCE_GAMEPAD));
    try testing.expectEqual(types.SourceClass.gamepad, classifySources(SOURCE_JOYSTICK));
    try testing.expectEqual(types.SourceClass.gamepad, classifySources(SOURCE_GAMEPAD | SOURCE_DPAD));
    try testing.expectEqual(types.SourceClass.dpad_remote, classifySources(SOURCE_DPAD));
    try testing.expectEqual(types.SourceClass.unknown, classifySources(0x00000101)); // keyboard
    try testing.expect(fromPad(SOURCE_GAMEPAD | SOURCE_DPAD));
    try testing.expect(fromPad(SOURCE_JOYSTICK));
    try testing.expect(!fromPad(SOURCE_DPAD));
    try testing.expect(!fromPad(SOURCE_TOUCHSCREEN));
}

test "android: descriptorGuid is stable and distinguishes devices" {
    try testing.expectEqual(descriptorGuid("aa:bb"), descriptorGuid("aa:bb"));
    try testing.expect(!std.mem.eql(u8, &descriptorGuid("aa:bb"), &descriptorGuid("cc:dd")));
}

test "android: key routing takes controller buttons and BACK, passes the rest" {
    try testing.expectEqual(KeyRoute.press, routeKey(PAD_SOURCES, AKEYCODE_BUTTON_A, AKEY_EVENT_ACTION_DOWN, true));
    try testing.expectEqual(KeyRoute.release, routeKey(PAD_SOURCES, AKEYCODE_BUTTON_A, AKEY_EVENT_ACTION_UP, true));
    try testing.expectEqual(KeyRoute.consume, routeKey(PAD_SOURCES, AKEYCODE_BUTTON_A, 2, true)); // ACTION_MULTIPLE
    // BACK from a pad would quit the activity: consumed, no button.
    try testing.expectEqual(KeyRoute.consume, routeKey(SOURCE_GAMEPAD, AKEYCODE_BACK, AKEY_EVENT_ACTION_DOWN, true));
    // …but only from a registered pad: a combo device keeps the system BACK.
    try testing.expectEqual(KeyRoute.pass, routeKey(SOURCE_GAMEPAD, AKEYCODE_BACK, AKEY_EVENT_ACTION_DOWN, false));
    // The system BACK and keyboard keys stay with the backend.
    try testing.expectEqual(KeyRoute.pass, routeKey(0x00000101, AKEYCODE_BACK, AKEY_EVENT_ACTION_DOWN, true));
    try testing.expectEqual(KeyRoute.pass, routeKey(0x00000101, AKEYCODE_BUTTON_A, AKEY_EVENT_ACTION_DOWN, false));
    // Unmapped keys from a pad (volume, HOME) pass through.
    try testing.expectEqual(KeyRoute.pass, routeKey(PAD_SOURCES, AKEYCODE_VOLUME_UP, AKEY_EVENT_ACTION_DOWN, true));
}

test "android: motion routing takes joystick axes only" {
    try testing.expect(routeMotion(SOURCE_JOYSTICK));
    try testing.expect(!routeMotion(SOURCE_TOUCHSCREEN));
    try testing.expect(!routeMotion(SOURCE_GAMEPAD));
}

test "android: forwarded axis ids follow the state module's FA_* order" {
    try testing.expectEqual(@as(i32, 0), forwarded_axis_ids[state.FA_X]);
    try testing.expectEqual(@as(i32, 11), forwarded_axis_ids[state.FA_Z]);
    try testing.expectEqual(@as(i32, 14), forwarded_axis_ids[state.FA_RZ]);
    try testing.expectEqual(@as(i32, 17), forwarded_axis_ids[state.FA_LTRIGGER]);
    try testing.expectEqual(@as(i32, 22), forwarded_axis_ids[state.FA_GAS]);
    try testing.expectEqual(@as(i32, 16), forwarded_axis_ids[state.FA_HAT_Y]);
}

test "android: connect and disconnect become events, with edge-ack" {
    fresh();
    defer deinit();

    _ = deviceAdded(9, PAD_SOURCES, "Xbox Wireless Controller", "desc-9");
    var evs: [4]GamepadEvent = undefined;
    // No room: the edge is not lost, it re-fires on the next drain.
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    try testing.expect(!isAvailable(9));
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(u32, 9), evs[0].slot);
    try testing.expectEqualStrings("Xbox Wireless Controller", evs[0].nameSlice());
    try testing.expectEqual(types.TypeHint.xbox, evs[0].type_hint);
    try testing.expectEqual(types.SourceClass.gamepad, evs[0].source_class);
    try testing.expectEqual(descriptorGuid("desc-9"), evs[0].guid.?);
    try testing.expect(isAvailable(9));
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs)); // delivered once

    // Re-reporting a connected pad is not a new connect.
    _ = deviceAdded(9, PAD_SOURCES, "Xbox Wireless Controller", "desc-9");
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs));
    try testing.expectEqual(@as(u32, 9), descs[0].slot);

    deviceRemoved(9);
    try testing.expect(!isAvailable(9));
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(u32, 9), evs[0].slot);
    try testing.expectEqual(@as(usize, 0), describe(&descs));
}

test "android: a quick plug and unplug still yields both events, in order" {
    fresh();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    _ = deviceAdded(4, PAD_SOURCES, "Pad", "d4");
    deviceRemoved(4);
    // Room for one: the connect comes first, the disconnect waits.
    try testing.expectEqual(@as(usize, 1), pollEvents(evs[0..1]));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
    try testing.expect(!isAvailable(4));

    // Both edges in one drain.
    _ = deviceAdded(4, PAD_SOURCES, "Pad", "d4");
    deviceRemoved(4);
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[1].kind);
}

test "android: a missing activity warns once, after ACTIVITY_WARN_AFTER_CALLS calls (#22)" {
    fresh();
    defer deinit();

    var fired: u32 = 0;
    var fired_at: u32 = 0;
    for (1..ACTIVITY_WARN_AFTER_CALLS * 3) |call| {
        if (activityMissing()) {
            fired += 1;
            fired_at = @intCast(call);
        }
    }
    try testing.expectEqual(@as(u32, 1), fired);
    try testing.expectEqual(ACTIVITY_WARN_AFTER_CALLS, fired_at);

    // deinit starts the count over.
    deinit();
    try testing.expect(!activityMissing());
}

test "android: core_android is labelle-core's android seam on Android, empty elsewhere (#22)" {
    // A game compares this against its own `@import("labelle-core").android`;
    // here the plugin's import is the one build.zig wired.
    if (comptime is_android) {
        try testing.expect(core_android == @import("labelle-core").android);
    } else {
        try testing.expect(!@hasDecl(core_android, "AInputEvent"));
        try testing.expect(!@hasDecl(core_android, "nativeActivity"));
    }
}

test "android: a refused device is warned about once per id, again after it is removed (#24)" {
    fresh();
    defer deinit();

    for (0..MAX_PADS) |i| try testing.expect(deviceAdded(@intCast(i), PAD_SOURCES, "Pad", "d"));

    // Every re-enumeration offers the 9th pad again: one warning only.
    for (0..5) |_| try testing.expect(!deviceAdded(100, PAD_SOURCES, "Extra", "e"));
    try testing.expectEqual(@as(u32, 1), test_refused_warnings);

    // Another refused device gets its own warning.
    try testing.expect(!deviceAdded(101, PAD_SOURCES, "Extra 2", "f"));
    try testing.expectEqual(@as(u32, 2), test_refused_warnings);

    // Removed, then refused again: warned again.
    deviceRemoved(100);
    try testing.expect(!deviceAdded(100, PAD_SOURCES, "Extra", "e"));
    try testing.expectEqual(@as(u32, 3), test_refused_warnings);
}

test "android: refused ids whose removal never arrives can't fill the warned set for good (#24)" {
    fresh();
    defer deinit();
    for (0..MAX_PADS) |i| try testing.expect(deviceAdded(@intCast(i), PAD_SOURCES, "Pad", "d"));

    // More refused devices than the set holds, none reported as removed
    // (the JNI glue never reports a device it never added).
    const n = MAX_REFUSED_WARNED + 1;
    for (0..n) |k| _ = deviceAdded(@intCast(1000 + k), PAD_SOURCES, "Extra", "e");
    try testing.expectEqual(@as(u32, n), test_refused_warnings);

    // The newest one still warns only once on a re-enumeration ...
    _ = deviceAdded(@intCast(1000 + n - 1), PAD_SOURCES, "Extra", "e");
    try testing.expectEqual(@as(u32, n), test_refused_warnings);
    // ... and the oldest, replaced to make room, warns once more.
    _ = deviceAdded(1000, PAD_SOURCES, "Extra", "e");
    try testing.expectEqual(@as(u32, n + 1), test_refused_warnings);
}

test "android: a hat press and release batched into one motion event is still a press" {
    fresh();
    defer deinit();

    _ = deviceAdded(5, PAD_SOURCES, "Generic USB Gamepad", "d5");
    try testing.expectEqual(@as(usize, 1), drain());
    update();

    // One event: history = [hat right], current = [hat centred].
    const Batched = struct {
        fn axis(_: @This(), axis_id: i32, history: ?usize) f32 {
            if (axis_id != forwarded_axis_ids[state.FA_HAT_X]) return 0;
            return if (history) |_| 1 else 0;
        }
    };
    applyMotionSamples(5, 1, Batched{});
    update();
    try testing.expect(isButtonPressed(5, btn(.left_face_right)));
    // The next frame sees the release the event ended on.
    update();
    try testing.expect(!isButtonDown(5, btn(.left_face_right)));
    try testing.expect(!isButtonPressed(5, btn(.left_face_right)));
}

test "android: input reads idle until the connect is delivered, then a held button is a press" {
    fresh();
    defer deinit();

    _ = deviceAdded(3, PAD_SOURCES, "Generic USB Gamepad", "d3");
    state.applyKey(3, AKEYCODE_BUTTON_A, true);
    var axes: [state.FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[state.FA_X] = 1;
    state.applyMotion(3, axes);
    update();
    try testing.expect(!isAvailable(3));
    try testing.expect(!isButtonDown(3, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(3, ax(.left_x)));

    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isAvailable(3));
    try testing.expect(isButtonDown(3, btn(.right_face_down)));
    try testing.expect(isButtonPressed(3, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 1), axisValue(3, ax(.left_x)));

    update(); // still held: down, no new press
    try testing.expect(isButtonDown(3, btn(.right_face_down)));
    try testing.expect(!isButtonPressed(3, btn(.right_face_down)));

    state.applyKey(3, AKEYCODE_BUTTON_A, false);
    update();
    try testing.expect(!isButtonDown(3, btn(.right_face_down)));

    // A tap between two frames is still seen once.
    state.applyKey(3, AKEYCODE_BUTTON_B, true);
    state.applyKey(3, AKEYCODE_BUTTON_B, false);
    update();
    try testing.expect(isButtonPressed(3, btn(.right_face_right)));
    update();
    try testing.expect(!isButtonDown(3, btn(.right_face_right)));

    // Out-of-range queries read idle.
    try testing.expect(!isButtonDown(3, MAX_BUTTONS));
    try testing.expectEqual(@as(f32, 0), axisValue(3, AXIS_COUNT));
}

test "android: a same-id reconnect reads idle until both edges are drained" {
    fresh();
    defer deinit();

    _ = deviceAdded(13, PAD_SOURCES, "Pad", "d13");
    _ = drain();
    state.applyKey(13, AKEYCODE_BUTTON_A, true);
    update();
    try testing.expect(isButtonDown(13, btn(.right_face_down)));

    deviceRemoved(13);
    try testing.expect(deviceAdded(13, PAD_SOURCES, "Pad", "d13"));
    // Disconnect and connect not delivered: nothing of the old connection shows.
    try testing.expect(!isAvailable(13));
    try testing.expect(!isButtonDown(13, btn(.right_face_down)));
    update();
    try testing.expect(!isButtonDown(13, btn(.right_face_down)));
    try testing.expectEqual(@as(usize, 2), drain());
    try testing.expect(isAvailable(13));
}

test "android: a pad with no descriptor has no guid" {
    fresh();
    defer deinit();

    _ = deviceAdded(14, PAD_SOURCES, "Pad", "");
    var evs: [1]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(@as(?[16]u8, null), evs[0].guid);
}

test "android: a pad's state record exists as soon as it is registered" {
    fresh();
    defer deinit();

    try testing.expect(deviceAdded(15, PAD_SOURCES, "Pad", "d15"));
    try testing.expect(isRegistered(15));
    try testing.expect(state.connected(15));
    deviceRemoved(15);
    try testing.expect(!isRegistered(15));
    try testing.expect(!state.connected(15));
}

test "android: a pad that drops and regains its sources between two updates starts from idle" {
    fresh();
    defer deinit();

    _ = deviceAdded(12, PAD_SOURCES, "Pad", "d12");
    _ = drain();
    state.applyKey(12, AKEYCODE_BUTTON_A, true);
    var axes: [state.FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[state.FA_X] = 1;
    state.applyMotion(12, axes);
    update();
    try testing.expect(isButtonPressed(12, btn(.right_face_down)));

    // Same id: sources lost and regained with no update() between. The
    // caller drains until empty: the disconnect, then the new connect.
    deviceRemoved(12);
    try testing.expect(deviceAdded(12, PAD_SOURCES, "Pad", "d12"));
    var evs: [1]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    // None of the old connection's state shows, and A held on the new
    // connection is a press on its first frame.
    try testing.expect(!isButtonDown(12, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(12, ax(.left_x)));
    state.applyKey(12, AKEYCODE_BUTTON_A, true);
    update();
    try testing.expect(isButtonDown(12, btn(.right_face_down)));
    try testing.expect(isButtonPressed(12, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(12, ax(.left_x)));
}

test "android: a disconnected pad reads idle and its state is dropped" {
    fresh();
    defer deinit();

    _ = deviceAdded(2, PAD_SOURCES, "Pad", "d2");
    _ = drain();
    state.applyKey(2, AKEYCODE_BUTTON_A, true);
    update();
    try testing.expect(isButtonDown(2, btn(.right_face_down)));

    deviceRemoved(2);
    update();
    try testing.expect(!isAvailable(2));
    try testing.expect(!isButtonDown(2, btn(.right_face_down)));
    try testing.expect(!state.connected(2));
}

test "android: more pads than records are ignored, freed records are reused" {
    fresh();
    defer deinit();

    for (0..MAX_PADS + 1) |i| _ = deviceAdded(@intCast(100 + i), PAD_SOURCES, "Pad", "d");
    var evs: [MAX_PADS + 2]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, MAX_PADS), pollEvents(&evs));
    try testing.expect(!isAvailable(100 + MAX_PADS));

    deviceRemoved(100);
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs)); // frees the record
    _ = deviceAdded(200, PAD_SOURCES, "Pad", "d");
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expect(isAvailable(200));
}

test "android: late input after removal does not leak state records" {
    fresh();
    defer deinit();

    // MAX_PADS pads come and go; Android delivers a trailing key-up and
    // motion for each after its removal callback.
    var axes: [state.FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[state.FA_X] = 0.5;
    for (0..MAX_PADS) |i| {
        const id: i32 = @intCast(300 + i);
        _ = deviceAdded(id, PAD_SOURCES, "Pad", "d");
        state.applyKey(id, AKEYCODE_BUTTON_A, true);
        deviceRemoved(id);
        state.applyKey(id, AKEYCODE_BUTTON_A, false);
        state.applyMotion(id, axes);
    }
    _ = drain();

    // A new pad still reads its input.
    _ = deviceAdded(400, PAD_SOURCES, "Pad", "d400");
    _ = drain();
    state.applyKey(400, AKEYCODE_BUTTON_A, true);
    update();
    try testing.expect(isAvailable(400));
    try testing.expect(isButtonDown(400, btn(.right_face_down)));
}

test "android: a 9th pad's input does not take a record, and it is accepted later" {
    fresh();
    defer deinit();

    for (0..MAX_PADS) |i| try testing.expect(deviceAdded(@intCast(500 + i), PAD_SOURCES, "Pad", "d"));
    _ = drain();
    // The 9th pad is refused (the glue will offer it again), its input dropped.
    try testing.expect(!deviceAdded(600, PAD_SOURCES, "Ninth", "d600"));
    state.applyKey(600, AKEYCODE_BUTTON_A, true);

    // One pad leaves; the 9th pad keeps sending input meanwhile.
    deviceRemoved(500);
    _ = drain();
    state.applyKey(600, AKEYCODE_BUTTON_A, false);
    state.applyKey(600, AKEYCODE_BUTTON_A, true);
    try testing.expect(!state.connected(600));

    // A newly plugged pad takes the free record and reads input.
    try testing.expect(deviceAdded(700, PAD_SOURCES, "Pad", "d700"));
    _ = drain();
    state.applyKey(700, AKEYCODE_BUTTON_A, true);
    update();
    try testing.expect(isButtonDown(700, btn(.right_face_down)));

    // The 9th pad, offered again once a record is free, is accepted.
    deviceRemoved(501);
    _ = drain();
    try testing.expect(deviceAdded(600, PAD_SOURCES, "Ninth", "d600"));
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqualStrings("Ninth", evs[0].nameSlice());
}

test "android: with the Java listener, a refused device makes the glue re-enumerate" {
    fresh();
    defer deinit();

    // With the listener and nothing refused, never poll.
    for (0..2 * POLL_EVERY_N_CALLS) |_| try testing.expect(!pollDue(true));

    for (0..MAX_PADS) |i| try testing.expect(deviceAdded(@intCast(800 + i), PAD_SOURCES, "Pad", "d"));
    _ = drain();
    try testing.expect(!deviceAdded(900, PAD_SOURCES, "Ninth", "d900"));

    // A refusal makes polling due (throttled), so the glue offers it again.
    var polls: usize = 0;
    for (0..POLL_EVERY_N_CALLS + 1) |_| polls += @intFromBool(pollDue(true));
    try testing.expectEqual(@as(usize, 1), polls);

    // Still full: the retried add is refused again and polling stays due.
    try testing.expect(!deviceAdded(900, PAD_SOURCES, "Ninth", "d900"));
    deviceRemoved(800);
    _ = drain();
    polls = 0;
    for (0..POLL_EVERY_N_CALLS + 1) |_| polls += @intFromBool(pollDue(true));
    try testing.expectEqual(@as(usize, 1), polls);

    // That retry finds a free record; with nothing refused, polling stops.
    try testing.expect(deviceAdded(900, PAD_SOURCES, "Ninth", "d900"));
    for (0..2 * POLL_EVERY_N_CALLS) |_| try testing.expect(!pollDue(true));
}

test "android: a failed JNI setup is retried every POLL_EVERY_N_CALLS calls (#29)" {
    deinit();
    defer deinit();
    // The first attempt runs at once.
    try testing.expect(setupDue());
    // It failed: warn once, then skip the next POLL_EVERY_N_CALLS calls.
    try testing.expect(setupFailed());
    for (0..POLL_EVERY_N_CALLS) |_| try testing.expect(!setupDue());
    try testing.expect(setupDue());
    // Failing again retries on the same cadence, without a second warning.
    try testing.expect(!setupFailed());
    var attempts: usize = 0;
    for (0..3 * (POLL_EVERY_N_CALLS + 1)) |_| {
        if (setupDue()) {
            attempts += 1;
            _ = setupFailed();
        }
    }
    try testing.expectEqual(@as(usize, 3), attempts);
}

test "android: deinit clears the setup retry state (#29)" {
    deinit();
    _ = setupFailed();
    jni_attempted = true;
    deinit();
    try testing.expect(setupDue());
    try testing.expect(!jni_attempted);
    try testing.expect(setupFailed()); // warns again in a new session
    deinit();
}

test "android: without the Java listener, re-enumerate every POLL_EVERY_N_CALLS calls" {
    fresh();
    defer deinit();

    var polls: usize = 0;
    for (0..3 * POLL_EVERY_N_CALLS + 3) |_| polls += @intFromBool(pollDue(false));
    try testing.expectEqual(@as(usize, 3), polls);
}

test "android: with the Java listener, an incomplete scan keeps the retry going" {
    fresh();
    defer deinit();

    for (0..MAX_PADS) |i| try testing.expect(deviceAdded(@intCast(820 + i), PAD_SOURCES, "Pad", "d"));
    _ = drain();
    try testing.expect(!deviceAdded(920, PAD_SOURCES, "Ninth", "d920"));

    // The retry scan fails: polling stays due (after the throttle).
    try testing.expect(pollDue(true));
    pollDone(true, false);
    var polls: usize = 0;
    for (0..POLL_EVERY_N_CALLS + 1) |_| polls += @intFromBool(pollDue(true));
    try testing.expectEqual(@as(usize, 1), polls);

    // A complete scan that accepted everything stops it.
    pollDone(true, true);
    for (0..2 * POLL_EVERY_N_CALLS) |_| try testing.expect(!pollDue(true));

    // Without the listener the result changes nothing: polling is periodic.
    pollDone(false, false);
    try testing.expect(!refused_pending.load(.acquire));
}
