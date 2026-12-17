//! Logs what the gamepad plugin reports, to logcat under the tag `gp20`, so
//! the emulator job (#20) can assert on it:
//!
//!   gp20: started
//!   gp20: connected id=0
//!   gp20: pressed id=0 button=right_face_down
//!   gp20: axis id=0 left_x=<v>          (first |left_x| > 0.5)
//!   gp20: disconnected id=0
//!
//! A connect proves the JNI glue registered and enumerated the pad; a press
//! and an axis value prove `core.android` dispatched the pad's input events
//! to the plugin's listener. Written with `__android_log_write` from liblog
//! (the plugin's build hook links it) so nothing depends on how std.log is
//! routed on Android.

const std = @import("std");
const gamepad = @import("gamepad");

pub const game_states = .{"playing"};

extern "log" fn __android_log_write(prio: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;
const ANDROID_LOG_INFO: c_int = 4;

const WATCHED: u32 = 4;

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
    _ = __android_log_write(ANDROID_LOG_INFO, "gp20", line.ptr);
}

pub fn State(comptime EcsBackend: type) type {
    _ = EcsBackend;
    return struct {
        started: bool = false,
        seen: [WATCHED]bool = @splat(false),
        pressed: [WATCHED]bool = @splat(false),
        moved: [WATCHED]bool = @splat(false),
    };
}

pub fn tick(_: anytype, state: anytype, _: anytype, _: f32) void {
    if (!state.started) {
        state.started = true;
        log("started", .{});
    }
    for (0..WATCHED) |i| {
        const id: u32 = @intCast(i);
        const now = gamepad.isAvailable(id);
        if (now != state.seen[i]) {
            log("{s} id={d}", .{ if (now) "connected" else "disconnected", id });
            state.seen[i] = now;
        }
        if (!now) continue;
        if (!state.pressed[i] and gamepad.isButtonPressed(id, .right_face_down)) {
            state.pressed[i] = true;
            log("pressed id={d} button=right_face_down", .{id});
        }
        const x = gamepad.axisValue(id, .left_x);
        if (!state.moved[i] and @abs(x) > 0.5) {
            state.moved[i] = true;
            log("axis id={d} left_x={d:.2}", .{ id, x });
        }
    }
}
