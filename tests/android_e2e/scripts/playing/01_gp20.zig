//! Logs what the gamepad plugin reports, to logcat under the tag `gp20`, so
//! the emulator job (#20) can assert on it:
//!
//!   started
//!   connected id=<id> name=labelle gp20 virtual pad
//!   pressed id=<id> button=right_face_down
//!   axis id=<id> left_x=<v>          (first |left_x| > 0.5)
//!   trigger id=<id> left_trigger=<v> (first left_trigger > 0.2)
//!   disconnected id=<id>
//!
//! The Android source's controller id is the Android input device id, which
//! is large and not known in advance, so the pad is found through
//! `gamepad.describe()` by the name the uinput pad gives it
//! (`tools/android_uinput_pad.zig`), and the job reads the id from the
//! `connected` line.
//!
//! A connect proves the JNI glue registered and enumerated the pad; a press
//! and an axis value prove `core.android` dispatched the pad's input events
//! to the plugin's listener. The trigger line proves a partial pull on
//! AXIS_BRAKE reads before adaptive routing latches GAS/BRAKE (#30): the pad
//! pulls it to 0.40, below the 0.5 latch threshold. Written with `__android_log_write` from liblog
//! (the plugin's build hook links it) so nothing depends on how std.log is
//! routed on Android.

const std = @import("std");
const gamepad = @import("gamepad");

pub const game_states = .{"playing"};

extern "log" fn __android_log_write(prio: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;
const ANDROID_LOG_INFO: c_int = 4;

/// The name `tools/android_uinput_pad.zig` gives its device.
const PAD_NAME = "labelle gp20 virtual pad";

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
    _ = __android_log_write(ANDROID_LOG_INFO, "gp20", line.ptr);
}

pub fn State(comptime EcsBackend: type) type {
    _ = EcsBackend;
    return struct {
        started: bool = false,
        /// The pad's controller id while it is connected.
        pad: ?u32 = null,
        pressed: bool = false,
        moved: bool = false,
        triggered: bool = false,
    };
}

pub fn tick(_: anytype, state: anytype, _: anytype, _: f32) void {
    if (!state.started) {
        state.started = true;
        log("started", .{});
    }

    if (state.pad) |id| {
        if (!gamepad.isAvailable(id)) {
            log("disconnected id={d}", .{id});
            state.pad = null;
            return;
        }
    } else {
        var descs: [8]gamepad.GamepadDescription = undefined;
        const n = gamepad.describe(&descs);
        for (descs[0..n]) |*d| {
            if (!d.connected or !std.mem.eql(u8, d.nameSlice(), PAD_NAME)) continue;
            // `describe` lists a pad before its connect is delivered;
            // `isAvailable` turns true only after. Adopting it earlier would
            // log a false `disconnected` on the next frame.
            if (!gamepad.isAvailable(d.slot)) continue;
            state.pad = d.slot;
            log("connected id={d} name={s}", .{ d.slot, d.nameSlice() });
            break;
        }
    }

    const id = state.pad orelse return;
    if (!state.pressed and gamepad.isButtonPressed(id, .right_face_down)) {
        state.pressed = true;
        log("pressed id={d} button=right_face_down", .{id});
    }
    const x = gamepad.axisValue(id, .left_x);
    if (!state.moved and @abs(x) > 0.5) {
        state.moved = true;
        log("axis id={d} left_x={d:.2}", .{ id, x });
    }
    const lt = gamepad.axisValue(id, .left_trigger);
    if (!state.triggered and lt > 0.2) {
        state.triggered = true;
        log("trigger id={d} left_trigger={d:.2}", .{ id, lt });
    }
}
