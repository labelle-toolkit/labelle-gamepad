//! Virtual gamepad for the Android emulator run (#20).
//!
//! Creates a real kernel input device through `/dev/uinput`, the way a USB
//! pad appears, so Android's InputReader classifies it (gamepad + joystick
//! sources) and the plugin sees it through its real paths: InputManager
//! enumeration over JNI, then `AInputEvent`s through `core.android`.
//!
//! Built statically for the emulator's native ABI and run as root
//! (`adb root`), since `/dev/uinput` is root-only on Android:
//!
//!   zig build-exe tools/android_uinput_pad.zig -target x86_64-linux-musl -O ReleaseSafe
//!
//! Sequence (stderr reports each step):
//!   create the pad (1209:0001, pid.codes' test id: no key layout of its own,
//!   so Android applies its stock `Generic.kl`, which maps BTN_SOUTH to
//!   BUTTON_A, ABS_X to AXIS_X and ABS_BRAKE to AXIS_BRAKE)
//!   wait PLUG_WAIT_S, so the plugin's re-enumeration finds it
//!   ROUNDS times: press/release BTN_SOUTH, push ABS_X to max and back
//!   pull ABS_BRAKE to BRAKE_PARTIAL (0.40), below the plugin's trigger-latch
//!   threshold, hold it for BRAKE_HOLD_MS, release it (#30)
//!   destroy the pad, wait UNPLUG_WAIT_S for the disconnect to land
//!
//! Plain Linux syscalls only: no libc, no Python on the device.

const std = @import("std");
const linux = std.os.linux;

const EV_SYN: u16 = 0x00;
const EV_KEY: u16 = 0x01;
const EV_ABS: u16 = 0x03;
const SYN_REPORT: u16 = 0;
const BUS_USB: u16 = 0x03;

const BTN_SOUTH: u16 = 0x130;
const BTN_EAST: u16 = 0x131;
const BTN_NORTH: u16 = 0x133;
const BTN_WEST: u16 = 0x134;
const BTN_TL: u16 = 0x136;
const BTN_TR: u16 = 0x137;
const BTN_SELECT: u16 = 0x13a;
const BTN_START: u16 = 0x13b;
const BTN_MODE: u16 = 0x13c;

const ABS_X: u16 = 0x00;
const ABS_Y: u16 = 0x01;
const ABS_RX: u16 = 0x03;
const ABS_RY: u16 = 0x04;
const ABS_BRAKE: u16 = 0x0a;

// <linux/uinput.h>: _IO('U', 1|2) and _IOW('U', 100|101|103, int).
const UI_DEV_CREATE: u32 = 0x5501;
const UI_DEV_DESTROY: u32 = 0x5502;
const UI_SET_EVBIT: u32 = 0x40045564;
const UI_SET_KEYBIT: u32 = 0x40045565;
const UI_SET_ABSBIT: u32 = 0x40045567;

const ABS_CNT = 64;

/// `struct uinput_user_dev` (the legacy setup, written before UI_DEV_CREATE).
const UserDev = extern struct {
    name: [80]u8,
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,
    ff_effects_max: u32,
    absmax: [ABS_CNT]i32,
    absmin: [ABS_CNT]i32,
    absfuzz: [ABS_CNT]i32,
    absflat: [ABS_CNT]i32,
};

/// `struct input_event` on a 64-bit kernel: a 16-byte timeval, then the event.
const InputEvent = extern struct {
    sec: i64 = 0,
    usec: i64 = 0,
    type: u16,
    code: u16,
    value: i32,
};

comptime {
    std.debug.assert(@sizeOf(UserDev) == 1116);
    std.debug.assert(@sizeOf(InputEvent) == 24);
}

const PLUG_WAIT_S = 8;
const ROUNDS = 12;
const PAUSE_MS = 400;
const UNPLUG_WAIT_S = 4;
/// ABS_BRAKE spans 0..BRAKE_MAX; the partial pull reads 102 / 255 = 0.40.
const BRAKE_MAX = 255;
const BRAKE_PARTIAL = 102;
const BRAKE_HOLD_MS = 1500;

const KEYS = [_]u16{ BTN_SOUTH, BTN_EAST, BTN_NORTH, BTN_WEST, BTN_TL, BTN_TR, BTN_SELECT, BTN_START, BTN_MODE };
const STICKS = [_]u16{ ABS_X, ABS_Y, ABS_RX, ABS_RY };

fn fail(what: []const u8, rc: usize) noreturn {
    std.debug.print("uinput-pad: {s} failed: {s}\n", .{ what, @tagName(linux.errno(rc)) });
    linux.exit(1);
}

fn check(what: []const u8, rc: usize) void {
    if (linux.errno(rc) != .SUCCESS) fail(what, rc);
}

fn ioctl(fd: i32, request: u32, arg: usize) void {
    check("ioctl", linux.ioctl(fd, request, arg));
}

fn emit(fd: i32, ev_type: u16, code: u16, value: i32) void {
    const events = [_]InputEvent{
        .{ .type = ev_type, .code = code, .value = value },
        .{ .type = EV_SYN, .code = SYN_REPORT, .value = 0 },
    };
    const bytes = std.mem.asBytes(&events);
    const rc = linux.write(fd, bytes.ptr, bytes.len);
    check("write event", rc);
}

fn sleepMs(ms: u64) void {
    const req: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&req, null);
}

pub fn main() void {
    const open_rc = linux.open("/dev/uinput", .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, 0);
    check("open /dev/uinput (run as root)", open_rc);
    const fd: i32 = @intCast(open_rc);

    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    for (KEYS) |k| ioctl(fd, UI_SET_KEYBIT, k);
    ioctl(fd, UI_SET_EVBIT, EV_ABS);
    for (STICKS) |a| ioctl(fd, UI_SET_ABSBIT, a);
    ioctl(fd, UI_SET_ABSBIT, ABS_BRAKE);

    var dev = std.mem.zeroes(UserDev);
    const name = "labelle gp20 virtual pad";
    @memcpy(dev.name[0..name.len], name);
    dev.bustype = BUS_USB;
    dev.vendor = 0x1209;
    dev.product = 0x0001;
    dev.version = 0x0110;
    for (STICKS) |a| {
        dev.absmin[a] = -32768;
        dev.absmax[a] = 32767;
        dev.absfuzz[a] = 16;
        dev.absflat[a] = 128;
    }
    dev.absmin[ABS_BRAKE] = 0;
    dev.absmax[ABS_BRAKE] = BRAKE_MAX;
    const dev_bytes = std.mem.asBytes(&dev);
    check("write uinput_user_dev", linux.write(fd, dev_bytes.ptr, dev_bytes.len));
    ioctl(fd, UI_DEV_CREATE, 0);
    std.debug.print("uinput-pad: created 1209:0001\n", .{});

    sleepMs(PLUG_WAIT_S * 1000);
    for (0..ROUNDS) |round| {
        std.debug.print("uinput-pad: round {d}: press BTN_SOUTH, push ABS_X\n", .{round});
        emit(fd, EV_KEY, BTN_SOUTH, 1);
        sleepMs(PAUSE_MS);
        emit(fd, EV_KEY, BTN_SOUTH, 0);
        sleepMs(PAUSE_MS);
        emit(fd, EV_ABS, ABS_X, 32767);
        sleepMs(PAUSE_MS);
        emit(fd, EV_ABS, ABS_X, 0);
        sleepMs(PAUSE_MS);
    }
    std.debug.print("uinput-pad: partial ABS_BRAKE pull ({d}/{d})\n", .{ BRAKE_PARTIAL, BRAKE_MAX });
    emit(fd, EV_ABS, ABS_BRAKE, BRAKE_PARTIAL);
    sleepMs(BRAKE_HOLD_MS);
    emit(fd, EV_ABS, ABS_BRAKE, 0);
    sleepMs(PAUSE_MS);

    ioctl(fd, UI_DEV_DESTROY, 0);
    _ = linux.close(fd);
    std.debug.print("uinput-pad: destroyed\n", .{});
    sleepMs(UNPLUG_WAIT_S * 1000);
}
