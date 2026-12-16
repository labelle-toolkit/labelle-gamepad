//! Linux gamepad source: udev/evdev **detection + state**.
//!
//! Copied from labelle-core `src/gamepad_source/linux.zig` (labelle-core#33),
//! which core keeps until v4.0.0 (labelle-toolkit/labelle-core#90). In core
//! only the detection half was wired (the engine's hotplug fallback); here
//! the state half drives the plugin's `isButtonDown` / `axisValue` API too,
//! so a Linux game reads its pads with no SDL2.
//!
//! Detection answers "what controllers are plugged in, and when do they
//! appear/disappear?" via libudev hotplug. The state surface (`update` /
//! `isAvailable` / `isButtonDown` / `isButtonPressed` / `axisValue`) follows
//! the plugin's source contract (`../source.zig`): canonical engine
//! numbering, sticks [-1,1], triggers [0,1], synthesized analog-trigger
//! buttons, per-slot snapshot-and-edge model (the same model as the SDL
//! gamepad source). Each tracked pad keeps
//! its evdev fd open; `update()` samples it per frame with one `EVIOCGKEY`
//! bitmap ioctl plus one `EVIOCGABS` per axis (microsecond-class), and
//! throttles the hotplug pump to ~1/s. Everything runs on the caller's
//! thread — no background threads (wasm-class targets have none, and input
//! belongs on the game thread).
//!
//! ## How it works
//!
//! * **libudev** is the system of record for hotplug. At `init()` we create a
//!   udev context, enumerate the existing `input` subsystem, and arm a
//!   `udev_monitor` filtered to `input`. `pollEvents` then non-blockingly
//!   drains the monitor: `add`/`remove` udev actions become
//!   `GamepadEvent{ .connected, .disconnected }`.
//! * **Node de-duplication.** A single physical pad shows up as *both* a
//!   legacy `js*` joydev node and one or more `event*` evdev nodes. We only
//!   ever track `event*` nodes (evdev is the modern API and the one #250 will
//!   read state from); `js*` nodes are dropped outright. Within the `event*`
//!   nodes a single physical pad can still expose several joystick-class nodes
//!   (e.g. a motion-control endpoint alongside the buttons endpoint), so we
//!   also de-dup by the PHYSICAL device: the syspath of the node's HID (else
//!   USB) ancestor. The first usable `event*` node of a physical device wins
//!   and its siblings are dropped. The model GUID is NOT a device identity:
//!   two identical pads share it, and both must get a slot.
//! * **Gamepad filtering.** Only nodes whose udev properties mark them as a
//!   joystick/gamepad (`ID_INPUT_JOYSTICK=1`) are surfaced. Keyboards, mice,
//!   touchpads, power-button "devices", etc. are ignored. `source_class` is
//!   always `.gamepad` for what we emit (d-pad-remote classification is a TV
//!   concern handled by the Android/tvOS sources).
//! * **Stable GUID.** Derived from the evdev `input_id` (bustype, vendor,
//!   product, version) laid out in the same 16-byte little-endian shape SDL
//!   uses, so a controller keeps the same `guid` across reconnects and across
//!   the SDL backend. When vendor+product are all-zero (virtual devices) we
//!   fold a hash of the `phys` topology string into the trailing bytes so two
//!   otherwise-identical virtual pads stay distinguishable.
//! * **Permissions.** Opening `/dev/input/event*` requires the caller to be in
//!   the `input` group or for a `uaccess`/udev rule to have tagged the node for
//!   the logged-in seat. When `open` returns `EACCES` we still *detect* the
//!   device (udev tells us it exists and its identity from properties), but we
//!   record it so `describe()` reports `unavailable_reason == .permission_denied`
//!   and we log a one-time hint pointing at the input group / udev rule.
//!
//! libudev is loaded at runtime via `std.DynLib` (dlopen of `libudev.so.1`)
//! rather than link-time `extern "udev"`. A link-time dependency forces every
//! consumer — including the plain `zig build test` artifact, which links no
//! `-ludev` and isn't built `-fPIC` — to satisfy the symbol, and the contract
//! test force-references this file on a native-Linux host. dlopen keeps the
//! module link-clean everywhere while still using libudev when present at
//! runtime; if the library is absent, hotplug is cleanly disabled.
//!
//! Runtime behavior is covered on Linux CI by the `gamepad-runtime` job:
//! `tools/run_detection_check.sh` creates virtual pads through uinput
//! (`tools/uinput_feeder.py`) and asserts what `tools/evdev_probe.zig` sees
//! through the plugin's public API. The non-Linux fallback below keeps the
//! file compiling (and contract-conformant) on every other target.

const builtin = @import("builtin");
const std = @import("std");

const gamepad = @import("../types.zig");
const mapping = @import("../mapping.zig");
const GamepadEvent = gamepad.GamepadEvent;
const GamepadDescription = gamepad.GamepadDescription;

// Everything real is gated behind a comptime check so the file still
// satisfies the source contract (and reads idle) when it is compiled for a
// non-Linux target (the plugin's tests reference it on every host).
const is_linux = builtin.target.os.tag == .linux;

pub const Source = if (is_linux) LinuxSource else FallbackSource;

/// Non-Linux stand-in so the file type-checks on every host. Never selected
/// by `../source.zig` (that only routes Linux here), but the tests reference
/// this file on every host.
const FallbackSource = struct {
    pub const name = "evdev";
    pub fn init() void {}
    pub fn deinit() void {}
    pub fn pollEvents(out: []GamepadEvent) usize {
        _ = out;
        return 0;
    }
    pub fn describe(out: []GamepadDescription) usize {
        _ = out;
        return 0;
    }
    // State surface no-ops so the file stays contract-conformant
    // when force-referenced on non-Linux hosts.
    pub fn update() void {}
    pub fn isAvailable(slot: u32) bool {
        _ = slot;
        return false;
    }
    pub fn isButtonDown(slot: u32, button: u32) bool {
        _ = slot;
        _ = button;
        return false;
    }
    pub fn isButtonPressed(slot: u32, button: u32) bool {
        _ = slot;
        _ = button;
        return false;
    }
    pub fn axisValue(slot: u32, axis: u32) f32 {
        _ = slot;
        _ = axis;
        return 0;
    }
};

// ── libudev / evdev FFI ────────────────────────────────────────────────
// Minimal hand-written bindings, loaded at RUNTIME via `std.DynLib`
// (dlopen) rather than declared as `extern "udev"`. A link-time
// `extern "udev"` forces a hard dynamic-library dependency that the plain
// `zig build test` artifact can't satisfy (no `-ludev`, no `-fPIC`), and the
// tests reference `LinuxSource.init()` on a native-Linux host — so the
// test build failed to link. dlopen keeps this
// file link-clean on every build (test, cross-compile, backend) while still
// using libudev at runtime when it's present. We avoid `@cImport` so the file
// also parses without libudev headers on the (macOS) build host.

const c = struct {
    pub const udev = opaque {};
    pub const udev_enumerate = opaque {};
    pub const udev_list_entry = opaque {};
    pub const udev_device = opaque {};
    pub const udev_monitor = opaque {};
};

/// Function-pointer table for the libudev symbols we use, populated by
/// `dlopen`+`dlsym` at `init()`. Kept as `?fn` pointers so a missing symbol
/// (or a missing library) cleanly disables the source instead of failing to
/// link. Only referenced from Linux-target code paths.
const Udev = struct {
    handle: std.DynLib,

    udev_new: *const fn () callconv(.c) ?*c.udev,
    udev_unref: *const fn (*c.udev) callconv(.c) ?*c.udev,

    udev_enumerate_new: *const fn (*c.udev) callconv(.c) ?*c.udev_enumerate,
    udev_enumerate_add_match_subsystem: *const fn (*c.udev_enumerate, [*:0]const u8) callconv(.c) c_int,
    udev_enumerate_scan_devices: *const fn (*c.udev_enumerate) callconv(.c) c_int,
    udev_enumerate_get_list_entry: *const fn (*c.udev_enumerate) callconv(.c) ?*c.udev_list_entry,
    udev_enumerate_unref: *const fn (*c.udev_enumerate) callconv(.c) ?*c.udev_enumerate,

    udev_list_entry_get_next: *const fn (*c.udev_list_entry) callconv(.c) ?*c.udev_list_entry,
    udev_list_entry_get_name: *const fn (*c.udev_list_entry) callconv(.c) ?[*:0]const u8,

    udev_device_new_from_syspath: *const fn (*c.udev, [*:0]const u8) callconv(.c) ?*c.udev_device,
    udev_device_get_devnode: *const fn (*c.udev_device) callconv(.c) ?[*:0]const u8,
    udev_device_get_property_value: *const fn (*c.udev_device, [*:0]const u8) callconv(.c) ?[*:0]const u8,
    udev_device_get_action: *const fn (*c.udev_device) callconv(.c) ?[*:0]const u8,
    udev_device_get_sysname: *const fn (*c.udev_device) callconv(.c) ?[*:0]const u8,
    udev_device_get_syspath: *const fn (*c.udev_device) callconv(.c) ?[*:0]const u8,
    udev_device_get_parent_with_subsystem_devtype: *const fn (*c.udev_device, [*:0]const u8, ?[*:0]const u8) callconv(.c) ?*c.udev_device,
    udev_device_get_driver: *const fn (*c.udev_device) callconv(.c) ?[*:0]const u8,
    udev_device_unref: *const fn (*c.udev_device) callconv(.c) ?*c.udev_device,

    udev_monitor_new_from_netlink: *const fn (*c.udev, [*:0]const u8) callconv(.c) ?*c.udev_monitor,
    udev_monitor_filter_add_match_subsystem_devtype: *const fn (*c.udev_monitor, [*:0]const u8, ?[*:0]const u8) callconv(.c) c_int,
    udev_monitor_enable_receiving: *const fn (*c.udev_monitor) callconv(.c) c_int,
    udev_monitor_get_fd: *const fn (*c.udev_monitor) callconv(.c) c_int,
    udev_monitor_receive_device: *const fn (*c.udev_monitor) callconv(.c) ?*c.udev_device,
    udev_monitor_unref: *const fn (*c.udev_monitor) callconv(.c) ?*c.udev_monitor,

    /// dlopen libudev and resolve every symbol. Returns null when the library
    /// is absent or any symbol is missing (older/stripped builds).
    fn load() ?Udev {
        // Without a system dlopen, std.DynLib is Zig's minimal ELF loader,
        // which does not process relocations: libudev would "load" and then
        // crash (or silently find nothing). Refuse instead.
        if (comptime !has_system_dlopen) return null;
        // libudev.so.1 is the stable runtime SONAME; the unversioned
        // libudev.so only ships with -dev packages.
        var handle = std.DynLib.open("libudev.so.1") catch
            std.DynLib.open("libudev.so") catch return null;
        errdefer handle.close();

        var u: Udev = undefined;
        u.handle = handle;
        const udev_info = @typeInfo(Udev).@"struct";
        inline for (udev_info.field_names, udev_info.field_types) |field_name, FieldType| {
            if (comptime std.mem.eql(u8, field_name, "handle")) continue;
            @field(u, field_name) = handle.lookup(FieldType, field_name) orelse return null;
        }
        return u;
    }
};

/// Linux `struct input_id` (linux/input.h). Returned by `EVIOCGID`.
const input_id = extern struct {
    bustype: u16,
    vendor: u16,
    product: u16,
    version: u16,
};

// `_IOR('E', 0x02, struct input_id)` and `_IOC(_IOC_READ, 'E', 0x06, len)`.
// Encoded directly so we don't need the `<sys/ioctl.h>` macros.
const EVIOCGID: u32 = 0x80084502; // _IOR('E', 0x02, struct input_id) — 8 bytes
fn EVIOCGNAME(comptime len: u32) u32 {
    // _IOC(_IOC_READ=2, type='E', nr=0x06, size=len)
    return (2 << 30) | (@as(u32, 'E') << 8) | (0x06 << 0) | (len << 16);
}

/// Linux `struct input_absinfo` (linux/input.h). Returned by `EVIOCGABS`;
/// `value` is the CURRENT axis position, `minimum`/`maximum`/`flat` describe
/// the range, so one ioctl per axis yields both the sample and the
/// normalization parameters.
const input_absinfo = extern struct {
    value: i32,
    minimum: i32,
    maximum: i32,
    fuzz: i32,
    flat: i32,
    resolution: i32,
};

/// Key-state bitmap size for `EVIOCGKEY`: KEY_CNT (0x300) bits.
const KEY_BITMAP_BYTES: u32 = 0x300 / 8;

/// `_IOC(_IOC_READ, 'E', 0x18, len)` — current key/button state bitmap.
const EVIOCGKEY_IOCTL: u32 = (2 << 30) | (@as(u32, 'E') << 8) | 0x18 | (KEY_BITMAP_BYTES << 16);

/// `_IOR('E', 0x40 + abs, struct input_absinfo)` — per-axis state + range.
fn EVIOCGABS(abs_code: u32) u32 {
    return (2 << 30) | (@sizeOf(input_absinfo) << 16) | (@as(u32, 'E') << 8) | (0x40 + abs_code);
}

// ── Canonical numbering (engine ABI) ────────────────────────────────────
// The plugin's canonical codes (`../types.zig` `Button` / `Axis`), spelled as
// `u32` constants the way core had them. A comptime check below keeps the
// two in sync.

pub const Button = struct {
    pub const left_face_up: u32 = 1;
    pub const left_face_right: u32 = 2;
    pub const left_face_down: u32 = 3;
    pub const left_face_left: u32 = 4;
    pub const right_face_up: u32 = 5;
    pub const right_face_right: u32 = 6;
    pub const right_face_down: u32 = 7;
    pub const right_face_left: u32 = 8;
    pub const left_trigger_1: u32 = 9;
    pub const left_trigger_2: u32 = 10;
    pub const right_trigger_1: u32 = 11;
    pub const right_trigger_2: u32 = 12;
    pub const middle_left: u32 = 13;
    pub const middle: u32 = 14;
    pub const middle_right: u32 = 15;
    pub const left_thumb: u32 = 16;
    pub const right_thumb: u32 = 17;
};

pub const Axis = struct {
    pub const left_x: u32 = 0;
    pub const left_y: u32 = 1;
    pub const right_x: u32 = 2;
    pub const right_y: u32 = 3;
    pub const left_trigger: u32 = 4;
    pub const right_trigger: u32 = 5;
};

const MAX_CANONICAL_BUTTON: u32 = mapping.MAX_CANONICAL_BUTTON;
const AXIS_COUNT: usize = mapping.AXIS_COUNT;

/// Trigger-axis level (normalized 0..1) at/above which the synthesized
/// analog-trigger button reads pressed.
pub const TRIGGER_BUTTON_THRESHOLD: f32 = mapping.TRIGGER_BUTTON_THRESHOLD;

comptime {
    for (std.enums.values(gamepad.Button)) |b| {
        if (b == .unknown) continue;
        if (@field(Button, @tagName(b)) != @backingInt(b))
            @compileError("linux.zig Button." ++ @tagName(b) ++ " drifted from types.Button");
    }
    for (std.enums.values(gamepad.Axis)) |a| {
        if (@field(Axis, @tagName(a)) != @backingInt(a))
            @compileError("linux.zig Axis." ++ @tagName(a) ++ " drifted from types.Axis");
    }
}

// ── Kernel evdev codes (linux/input-event-codes.h) ─────────────────────

const KEY_BTN_SOUTH: u16 = 0x130; // geographic bottom face button
const KEY_BTN_EAST: u16 = 0x131;
const KEY_BTN_NORTH: u16 = 0x133;
const KEY_BTN_WEST: u16 = 0x134;
const KEY_BTN_TL: u16 = 0x136;
const KEY_BTN_TR: u16 = 0x137;
const KEY_BTN_TL2: u16 = 0x138; // digital trigger click (pads without analog)
const KEY_BTN_TR2: u16 = 0x139;
const KEY_BTN_SELECT: u16 = 0x13a;
const KEY_BTN_START: u16 = 0x13b;
const KEY_BTN_MODE: u16 = 0x13c;
const KEY_BTN_THUMBL: u16 = 0x13d;
const KEY_BTN_THUMBR: u16 = 0x13e;
const KEY_BTN_DPAD_UP: u16 = 0x220;
const KEY_BTN_DPAD_DOWN: u16 = 0x221;
const KEY_BTN_DPAD_LEFT: u16 = 0x222;
const KEY_BTN_DPAD_RIGHT: u16 = 0x223;

const ABS_X: u32 = 0x00;
const ABS_Y: u32 = 0x01;
const ABS_Z: u32 = 0x02; // left trigger on xpad-class pads
const ABS_RX: u32 = 0x03;
const ABS_RY: u32 = 0x04;
const ABS_RZ: u32 = 0x05; // right trigger on xpad-class pads
const ABS_HAT0X: u32 = 0x10; // d-pad as a hat (common on real pads)
const ABS_HAT0Y: u32 = 0x11;

/// Kernel button code → canonical button. Geographic (physical-position)
/// mapping per the Linux gamepad spec: BTN_SOUTH is the bottom face button
/// regardless of vendor labels — the same physical-layout convention
/// the SDL source uses. The `xpad` driver is the known exception, see
/// `faceKeyToCanonical`.
fn keyCodeToCanonical(code: u16) ?u32 {
    return switch (code) {
        KEY_BTN_SOUTH => Button.right_face_down,
        KEY_BTN_EAST => Button.right_face_right,
        KEY_BTN_NORTH => Button.right_face_up,
        KEY_BTN_WEST => Button.right_face_left,
        KEY_BTN_TL => Button.left_trigger_1,
        KEY_BTN_TR => Button.right_trigger_1,
        KEY_BTN_TL2 => Button.left_trigger_2,
        KEY_BTN_TR2 => Button.right_trigger_2,
        KEY_BTN_SELECT => Button.middle_left,
        KEY_BTN_MODE => Button.middle,
        KEY_BTN_START => Button.middle_right,
        KEY_BTN_THUMBL => Button.left_thumb,
        KEY_BTN_THUMBR => Button.right_thumb,
        KEY_BTN_DPAD_UP => Button.left_face_up,
        KEY_BTN_DPAD_DOWN => Button.left_face_down,
        KEY_BTN_DPAD_LEFT => Button.left_face_left,
        KEY_BTN_DPAD_RIGHT => Button.left_face_right,
        else => null,
    };
}

/// Every kernel button code `update()` samples from the EVIOCGKEY bitmap.
const tracked_key_codes = [_]u16{
    KEY_BTN_SOUTH,      KEY_BTN_EAST,    KEY_BTN_NORTH,     KEY_BTN_WEST,
    KEY_BTN_TL,         KEY_BTN_TR,      KEY_BTN_TL2,       KEY_BTN_TR2,
    KEY_BTN_SELECT,     KEY_BTN_START,   KEY_BTN_MODE,      KEY_BTN_THUMBL,
    KEY_BTN_THUMBR,     KEY_BTN_DPAD_UP, KEY_BTN_DPAD_DOWN, KEY_BTN_DPAD_LEFT,
    KEY_BTN_DPAD_RIGHT,
};

const AxisMap = struct { abs: u32, canonical: u32, is_trigger: bool };
const axis_map = [_]AxisMap{
    .{ .abs = ABS_X, .canonical = Axis.left_x, .is_trigger = false },
    .{ .abs = ABS_Y, .canonical = Axis.left_y, .is_trigger = false },
    .{ .abs = ABS_RX, .canonical = Axis.right_x, .is_trigger = false },
    .{ .abs = ABS_RY, .canonical = Axis.right_y, .is_trigger = false },
    .{ .abs = ABS_Z, .canonical = Axis.left_trigger, .is_trigger = true },
    .{ .abs = ABS_RZ, .canonical = Axis.right_trigger, .is_trigger = true },
};

/// Normalize a raw axis sample using its `input_absinfo` range: sticks to
/// [-1, 1], triggers to [0, 1]. A degenerate range (max == min) yields 0.
fn normalizeAxis(ai: input_absinfo, is_trigger: bool) f32 {
    // <= (not ==) so a corrupt descriptor with maximum < minimum yields a safe
    // neutral 0 instead of an inverted/garbage value (and never divides by 0).
    if (ai.maximum <= ai.minimum) return 0;
    const range: f32 = @floatFromInt(ai.maximum - ai.minimum);
    const v: f32 = @floatFromInt(ai.value - ai.minimum);
    const unit = v / range; // 0..1
    return if (is_trigger) unit else unit * 2.0 - 1.0;
}

/// `keyCodeToCanonical`, for a pad whose driver may break the gamepad spec.
///
/// The kernel's `xpad` driver (Xbox, Xbox 360, Xbox One/Series pads over
/// USB) reports the X button, on the left, as `BTN_X`, and Y, on top, as
/// `BTN_Y`. `input-event-codes.h` defines `BTN_X` as `BTN_NORTH` and
/// `BTN_Y` as `BTN_WEST`, so read by position they come out swapped (#14).
/// SDL's database fixes the same pads with `x:b2,y:b3`. The XInput source
/// reads X as `right_face_left` and Y as `right_face_up`; this keeps a pad
/// the same on both.
fn faceKeyToCanonical(code: u16, xpad: bool) ?u32 {
    if (xpad) switch (code) {
        KEY_BTN_NORTH => return Button.right_face_left,
        KEY_BTN_WEST => return Button.right_face_up,
        else => {},
    };
    return keyCodeToCanonical(code);
}

/// The input node is driven by `xpad`: the driver bound to its USB
/// interface, as udev reports it.
fn isXpadDriver(driver: ?[]const u8) bool {
    return std.mem.eql(u8, driver orelse return false, "xpad");
}

fn bitmapHas(bits: []const u8, code: u16) bool {
    const byte = code / 8;
    if (byte >= bits.len) return false;
    return (bits[byte] >> @intCast(code % 8)) & 1 == 1;
}

// ── Implementation ─────────────────────────────────────────────────────

const RING_CAPACITY = 64;
const MAX_TRACKED = 32;

/// Identity + live state of a tracked device.
const Tracked = struct {
    /// udev `sysname`, e.g. "event7" — our stable per-node key for matching
    /// the `remove` action back to the slot we assigned on `add`.
    sysname: [31:0]u8 = @splat(0),
    sysname_len: u8 = 0,
    slot: u32 = 0,
    guid: [16]u8 = @splat(0),
    /// Physical-device identity (`physicalKey`); 0 = unknown.
    device_key: u64 = 0,
    name: [gamepad.NAME_CAPACITY:0]u8 = @splat(0),
    name_len: u8 = 0,
    unavailable_reason: gamepad.UnavailableReason = .none,
    in_use: bool = false,
    /// Driven by `xpad`, which reports X/Y as NORTH/WEST (#14).
    xpad: bool = false,

    /// Open evdev fd for state sampling, kept for the device's
    /// whole tracked lifetime. -1 when the node couldn't be opened
    /// (permission_denied etc.) — detection still works, state reads false/0.
    fd: i32 = -1,
    /// Snapshot-and-edge button state, canonical-indexed (the SDL source's
    /// model): `prev` is last frame's snapshot, `cur` is this frame's.
    prev_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    cur_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    /// Normalized axis values (sticks [-1,1], triggers [0,1]).
    axes: [AXIS_COUNT]f32 = @splat(0),

    fn sysnameSlice(self: *const Tracked) []const u8 {
        return self.sysname[0..self.sysname_len];
    }
    fn setSysname(self: *Tracked, text: []const u8) void {
        const n = @min(text.len, 31);
        @memcpy(self.sysname[0..n], text[0..n]);
        @memset(self.sysname[n..], 0);
        self.sysname_len = @intCast(n);
    }
    fn closeFd(self: *Tracked) void {
        if (self.fd >= 0) {
            _ = std.os.linux.close(self.fd);
            self.fd = -1;
        }
    }
};

const LinuxSource = struct {
    pub const name = "evdev";

    /// Runtime-resolved libudev entry points (null when libudev is absent).
    var udev_api: ?Udev = null;
    var udev_ctx: ?*c.udev = null;
    var monitor: ?*c.udev_monitor = null;
    var monitor_fd: c_int = -1;

    // Fixed-size SPSC-ish ring (std.BoundedArray was removed in Zig 0.16).
    var ring: [RING_CAPACITY]GamepadEvent = undefined;
    var ring_head: usize = 0; // next read
    var ring_tail: usize = 0; // next write
    var ring_count: usize = 0;

    var tracked: [MAX_TRACKED]Tracked = @splat(.{});

    /// Monotonic timestamp of the last hotplug pump done by `update()`.
    /// Hotplug detection is deliberately throttled there (a controller
    /// appearing ~a second late is invisible to a player), so the steady
    /// state per-frame cost is the state ioctls alone. `pollEvents` — the
    /// explicit detection call — always pumps immediately.
    var last_pump_ns: i128 = 0;

    var initialized: bool = false;
    var perm_hint_logged: bool = false;

    pub fn init() void {
        if (initialized) return;
        initialized = true;

        const u = Udev.load() orelse {
            if (comptime !has_system_dlopen) {
                std.log.scoped(.gamepad).warn("this build cannot dlopen libudev (no libc, or static musl); " ++
                    "Linux gamepads disabled. Build against glibc or dynamic musl.", .{});
            } else {
                std.log.scoped(.gamepad).warn("libudev not available; Linux gamepad hotplug disabled", .{});
            }
            return;
        };
        udev_api = u;

        const ctx = u.udev_new() orelse {
            std.log.scoped(.gamepad).warn("udev_new() failed; Linux gamepad hotplug disabled", .{});
            udev_api.?.handle.close();
            udev_api = null;
            return;
        };
        udev_ctx = ctx;

        armMonitor(ctx);
        enumerateExisting(ctx);
    }

    pub fn deinit() void {
        if (udev_api) |*u| {
            if (monitor) |m| {
                _ = u.udev_monitor_unref(m);
                monitor = null;
                monitor_fd = -1;
            }
            if (udev_ctx) |ctx| {
                _ = u.udev_unref(ctx);
                udev_ctx = null;
            }
            u.handle.close();
            udev_api = null;
        }
        ring_head = 0;
        ring_tail = 0;
        ring_count = 0;
        for (&tracked) |*t| {
            t.closeFd();
            t.* = .{};
        }
        last_pump_ns = 0;
        initialized = false;
    }

    /// Drain pending hotplug events. Pulls fresh udev monitor events into the
    /// ring, then copies up to `out.len` of them out.
    pub fn pollEvents(out: []GamepadEvent) usize {
        if (!initialized) init();
        pumpMonitor();

        var written: usize = 0;
        while (written < out.len and ring_count > 0) : (written += 1) {
            out[written] = ring[ring_head];
            ring_head = (ring_head + 1) % RING_CAPACITY;
            ring_count -= 1;
        }
        return written;
    }

    /// Diagnostic snapshot of currently-tracked devices, including ones that
    /// were detected but couldn't be opened (permission_denied).
    pub fn describe(out: []GamepadDescription) usize {
        if (!initialized) init();
        pumpMonitor();

        var n: usize = 0;
        for (&tracked) |*t| {
            if (n >= out.len) break;
            if (!t.in_use) continue;
            var d = GamepadDescription{
                .slot = t.slot,
                .connected = true,
                .guid = t.guid,
                .source_class = .gamepad,
                .type_hint = .unknown,
                .unavailable_reason = t.unavailable_reason,
            };
            d.setName(t.name[0..t.name_len]);
            out[n] = d;
            n += 1;
        }
        return n;
    }

    // ── State surface ──────────────────────────────────────────────────
    // Same model as the SDL source: per-frame snapshot-and-edge
    // model, canonical engine numbering, sticks [-1,1],
    // triggers [0,1], synthesized analog-trigger buttons. All on the
    // caller's thread — no background threads (wasm and friends don't
    // have them, and input must be sampled on the game thread anyway).

    /// How often `update()` pumps the udev hotplug monitor. State sampling
    /// itself runs every call; only hotplug detection is throttled.
    pub const HOTPLUG_PUMP_INTERVAL_NS: i128 = 1 * std.time.ns_per_s;

    /// Per-frame state refresh: rotate the edge snapshots and sample every
    /// open pad via two ioctl families — one `EVIOCGKEY` (all buttons in a
    /// single bitmap) plus one `EVIOCGABS` per axis. ~7 microsecond-class
    /// syscalls per connected pad per frame; pads that couldn't be opened
    /// (permission_denied) are skipped and read as idle.
    pub fn update() void {
        if (!initialized) init();

        const now = nowNs();
        if (now - last_pump_ns >= HOTPLUG_PUMP_INTERVAL_NS) {
            last_pump_ns = now;
            pumpMonitor();
        }

        for (&tracked) |*t| {
            if (!t.in_use) continue;
            t.prev_buttons = t.cur_buttons;
            if (t.fd < 0) {
                @memset(&t.cur_buttons, false);
                @memset(&t.axes, 0);
                continue;
            }
            sampleButtons(t);
            sampleAxes(t);
            // Synthesized analog-trigger buttons (parity with the SDL source):
            // a trigger past the threshold also reads as its button. OR'd on
            // top so pads that report digital BTN_TL2/TR2 keep working.
            if (t.axes[Axis.left_trigger] >= TRIGGER_BUTTON_THRESHOLD)
                t.cur_buttons[Button.left_trigger_2] = true;
            if (t.axes[Axis.right_trigger] >= TRIGGER_BUTTON_THRESHOLD)
                t.cur_buttons[Button.right_trigger_2] = true;
        }
    }

    /// True if a readable controller occupies `slot`.
    pub fn isAvailable(slot: u32) bool {
        if (!initialized) init();
        if (slot >= MAX_TRACKED) return false;
        return tracked[slot].in_use;
    }

    /// True while canonical `button` is held on `slot` (as of the last update()).
    pub fn isButtonDown(slot: u32, button: u32) bool {
        if (slot >= MAX_TRACKED or button > MAX_CANONICAL_BUTTON) return false;
        const t = &tracked[slot];
        return t.in_use and t.cur_buttons[button];
    }

    /// True only on the update() where `button` transitioned up -> down.
    pub fn isButtonPressed(slot: u32, button: u32) bool {
        if (slot >= MAX_TRACKED or button > MAX_CANONICAL_BUTTON) return false;
        const t = &tracked[slot];
        return t.in_use and t.cur_buttons[button] and !t.prev_buttons[button];
    }

    /// Normalized canonical axis value: sticks [-1,1], triggers [0,1].
    pub fn axisValue(slot: u32, axis: u32) f32 {
        if (slot >= MAX_TRACKED or axis >= AXIS_COUNT) return 0;
        const t = &tracked[slot];
        return if (t.in_use) t.axes[axis] else 0;
    }

    fn sampleButtons(t: *Tracked) void {
        @memset(&t.cur_buttons, false);
        // Zero-initialised: if the kernel underfills the bitmap (older/quirky
        // drivers can write fewer bytes than KEY_BITMAP_BYTES), the untouched
        // tail reads as "not pressed" rather than uninitialised stack garbage.
        var bits: [KEY_BITMAP_BYTES]u8 = @splat(0);
        const rc = std.os.linux.ioctl(t.fd, EVIOCGKEY_IOCTL, @intFromPtr(&bits));
        if (std.os.linux.errno(rc) != .SUCCESS) return;
        for (tracked_key_codes) |code| {
            if (bitmapHas(&bits, code)) {
                if (faceKeyToCanonical(code, t.xpad)) |canonical| t.cur_buttons[canonical] = true;
            }
        }
    }

    fn sampleAxes(t: *Tracked) void {
        for (axis_map) |am| {
            var ai: input_absinfo = undefined;
            const rc = std.os.linux.ioctl(t.fd, EVIOCGABS(am.abs), @intFromPtr(&ai));
            if (std.os.linux.errno(rc) != .SUCCESS) continue;
            t.axes[am.canonical] = normalizeAxis(ai, am.is_trigger);
        }
        // D-pad as a hat (ABS_HAT0X/Y) — common on real pads (xpad). OR'd
        // into the dpad canonical buttons alongside BTN_DPAD_*.
        var hx: input_absinfo = undefined;
        if (std.os.linux.errno(std.os.linux.ioctl(t.fd, EVIOCGABS(ABS_HAT0X), @intFromPtr(&hx))) == .SUCCESS) {
            if (hx.value < 0) t.cur_buttons[Button.left_face_left] = true;
            if (hx.value > 0) t.cur_buttons[Button.left_face_right] = true;
        }
        var hy: input_absinfo = undefined;
        if (std.os.linux.errno(std.os.linux.ioctl(t.fd, EVIOCGABS(ABS_HAT0Y), @intFromPtr(&hy))) == .SUCCESS) {
            if (hy.value < 0) t.cur_buttons[Button.left_face_up] = true;
            if (hy.value > 0) t.cur_buttons[Button.left_face_down] = true;
        }
    }

    fn nowNs() i128 {
        // Zero-init so a (practically impossible) clock_gettime failure returns
        // 0 rather than reading an uninitialised timespec.
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
    }

    // ── internals ──────────────────────────────────────────────────────

    fn armMonitor(ctx: *c.udev) void {
        const u = if (udev_api) |*api| api else return;
        const m = u.udev_monitor_new_from_netlink(ctx, "udev") orelse return;
        _ = u.udev_monitor_filter_add_match_subsystem_devtype(m, "input", null);
        if (u.udev_monitor_enable_receiving(m) < 0) {
            _ = u.udev_monitor_unref(m);
            return;
        }
        monitor = m;
        monitor_fd = u.udev_monitor_get_fd(m);
    }

    fn enumerateExisting(ctx: *c.udev) void {
        const u = if (udev_api) |*api| api else return;
        const en = u.udev_enumerate_new(ctx) orelse return;
        defer _ = u.udev_enumerate_unref(en);
        _ = u.udev_enumerate_add_match_subsystem(en, "input");
        if (u.udev_enumerate_scan_devices(en) < 0) return;

        var entry = u.udev_enumerate_get_list_entry(en);
        while (entry) |e| : (entry = u.udev_list_entry_get_next(e)) {
            const syspath = u.udev_list_entry_get_name(e) orelse continue;
            const dev = u.udev_device_new_from_syspath(ctx, syspath) orelse continue;
            defer _ = u.udev_device_unref(dev);
            handleDevice(dev, .connected);
        }
    }

    /// Non-blocking drain of the udev monitor fd. We `poll()` with a 0 timeout
    /// so this never stalls the frame.
    fn pumpMonitor() void {
        const u = if (udev_api) |*api| api else return;
        const m = monitor orelse return;
        if (monitor_fd < 0) return;

        while (true) {
            // Edge-ack (types.GamepadEvent): never consume a udev event we
            // cannot queue. With the ring full, leave the rest in the
            // monitor socket until `pollEvents` has delivered the backlog.
            if (ring_count >= RING_CAPACITY) return;
            var pfd = [_]std.posix.pollfd{.{
                .fd = monitor_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, 0) catch return;
            if (ready == 0) return; // nothing pending
            if (pfd[0].revents & std.posix.POLL.IN == 0) return;

            const dev = u.udev_monitor_receive_device(m) orelse return;
            defer _ = u.udev_device_unref(dev);

            const action_c = u.udev_device_get_action(dev) orelse continue;
            const action = std.mem.span(action_c);
            if (std.mem.eql(u8, action, "add")) {
                handleDevice(dev, .connected);
            } else if (std.mem.eql(u8, action, "remove")) {
                handleDevice(dev, .disconnected);
            }
            // "change"/"bind"/etc. carry no connect/disconnect semantics here.
        }
    }

    /// Classify a udev device and, if it's a gamepad event node, push the
    /// matching connect/disconnect event + update the tracked table.
    fn handleDevice(dev: *c.udev_device, kind: GamepadEvent.Kind) void {
        const u = if (udev_api) |*api| api else return;
        const sysname_c = u.udev_device_get_sysname(dev) orelse return;
        const sysname = std.mem.span(sysname_c);

        // Only ever track evdev `event*` nodes; drop the duplicate legacy
        // `js*` joydev nodes for the same physical device.
        if (!std.mem.startsWith(u8, sysname, "event")) return;

        // Gamepad filter: udev marks joysticks/gamepads with ID_INPUT_JOYSTICK=1.
        if (!hasProp(u, dev, "ID_INPUT_JOYSTICK", "1")) return;

        switch (kind) {
            .connected => onConnect(u, dev, sysname),
            .disconnected => onDisconnect(sysname),
        }
    }

    fn onConnect(u: *const Udev, dev: *c.udev_device, sysname: []const u8) void {
        // Already tracked under this exact node? (re-enumerate / duplicate add)
        if (findBySysname(sysname) != null) return;

        // Resolve identity first so we can de-dup by device GUID below: a single
        // physical pad can expose multiple joystick-class `event*` nodes, and we
        // want exactly one tracked slot per physical device.
        var id: input_id = .{ .bustype = 0, .vendor = 0, .product = 0, .version = 0 };
        var name_buf: [gamepad.NAME_CAPACITY]u8 = undefined;
        var dev_name: []const u8 = "";
        var reason: gamepad.UnavailableReason = .none;

        // Identity: try to open the node for EVIOCGID/EVIOCGNAME. The fd is
        // KEPT for the device's tracked lifetime so `update()` can sample
        // state from it — it's closed on disconnect/deinit, or
        // below if the slot table is full / the node is a duplicate. On
        // EACCES we fall back to udev properties (which don't need an open
        // fd) and mark the device permission_denied so describe() reports
        // it; state reads stay false/0 for that pad. With no devnode at all
        // there's nothing to open and the node is unusable.
        var keep_fd: i32 = -1;
        const devnode = u.udev_device_get_devnode(dev);
        if (devnode) |dn| {
            const path = std.mem.span(dn);
            if (std.posix.openatZ(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0)) |fd| {
                keep_fd = @intCast(fd);
                readId(fd, &id);
                dev_name = readName(fd, &name_buf);
            } else |err| switch (err) {
                error.AccessDenied => {
                    reason = .permission_denied;
                    logPermissionHintOnce(path);
                },
                else => {
                    reason = .init_failed;
                },
            }
        } else {
            // No `/dev/input/event*` node exists for this device; we can detect
            // it via udev but can never open/read it.
            reason = .not_present;
        }

        // Backfill any identity fields the evdev ioctls didn't supply (open
        // failed entirely, or EVIOCGID/EVIOCGNAME returned empty) from udev
        // properties, which don't require an open fd.
        fillFromProperties(u, dev, &id, &name_buf, &dev_name);

        const guid = makeGuid(id, devPhys(u, dev));

        // De-dup by physical device: if another `event*` node of the same
        // physical pad is already tracked, keep the first and drop this one.
        // Two identical pads share `guid` but not `device_key`.
        const device_key = physicalKey(u, dev);
        if (findByDeviceKey(device_key) != null) {
            if (keep_fd >= 0) _ = std.os.linux.close(keep_fd);
            return;
        }

        const slot_idx = allocSlot() orelse {
            std.log.scoped(.gamepad).warn("gamepad track table full ({d}); ignoring {s}", .{ MAX_TRACKED, sysname });
            if (keep_fd >= 0) _ = std.os.linux.close(keep_fd);
            return;
        };
        const t = &tracked[slot_idx];
        t.* = .{};
        t.in_use = true;
        t.setSysname(sysname);
        // Dense slot ids with lowest-free reuse (the table index), matching
        // the SDL source's contract — games query slots 0..MAX-1, so a
        // monotonically growing id would walk out of its query range.
        t.slot = @intCast(slot_idx);
        t.unavailable_reason = reason;
        t.guid = guid;
        t.device_key = device_key;
        t.fd = keep_fd;
        t.xpad = isXpad(u, dev);

        const n = @min(dev_name.len, gamepad.NAME_CAPACITY);
        @memcpy(t.name[0..n], dev_name[0..n]);
        @memset(t.name[n..], 0);
        t.name_len = @intCast(n);

        var ev = GamepadEvent{
            .kind = .connected,
            .slot = t.slot,
            .guid = t.guid,
            .source_class = .gamepad,
            .type_hint = typeHintFor(id),
        };
        ev.setName(t.name[0..t.name_len]);
        pushEvent(ev);
    }

    fn onDisconnect(sysname: []const u8) void {
        const idx = findBySysname(sysname) orelse return;
        const t = &tracked[idx];
        var ev = GamepadEvent{
            .kind = .disconnected,
            .slot = t.slot,
            .guid = t.guid,
            .source_class = .gamepad,
        };
        ev.setName(t.name[0..t.name_len]);
        pushEvent(ev);
        t.closeFd();
        t.* = .{}; // free the slot
    }

    fn readId(fd: std.posix.fd_t, out: *input_id) void {
        const rc = std.os.linux.ioctl(fd, EVIOCGID, @intFromPtr(out));
        if (std.os.linux.errno(rc) != .SUCCESS) out.* = .{ .bustype = 0, .vendor = 0, .product = 0, .version = 0 };
    }

    fn readName(fd: std.posix.fd_t, buf: *[gamepad.NAME_CAPACITY]u8) []const u8 {
        const rc = std.os.linux.ioctl(fd, EVIOCGNAME(gamepad.NAME_CAPACITY), @intFromPtr(buf));
        // EVIOCGNAME returns the byte length (incl. NUL) on success, <0 on error.
        const signed: isize = @bitCast(rc);
        if (signed <= 0) return "";
        var len: usize = @intCast(signed);
        if (len > gamepad.NAME_CAPACITY) len = gamepad.NAME_CAPACITY;
        // Trim a trailing NUL the kernel includes in the count.
        if (len > 0 and buf[len - 1] == 0) len -= 1;
        return buf[0..len];
    }

    /// Backfill identity fields from udev properties. Only fills a field the
    /// evdev ioctls left at its zero/empty default, so this is safe to call
    /// unconditionally after a (possibly partial) open: it never clobbers a
    /// value the kernel already gave us, but it does rescue the case where the
    /// open succeeded yet `EVIOCGID`/`EVIOCGNAME` returned nothing.
    fn fillFromProperties(u: *const Udev, dev: *c.udev_device, id: *input_id, buf: *[gamepad.NAME_CAPACITY]u8, dev_name: *[]const u8) void {
        // ID_VENDOR_ID / ID_MODEL_ID are 4-digit hex strings when present.
        if (id.vendor == 0) {
            if (getProp(u, dev, "ID_VENDOR_ID")) |v| id.vendor = parseHex16(v);
        }
        if (id.product == 0) {
            if (getProp(u, dev, "ID_MODEL_ID")) |v| id.product = parseHex16(v);
        }
        if (id.bustype == 0) {
            if (getProp(u, dev, "ID_BUS")) |v| id.bustype = busTypeFromString(v);
        }
        if (dev_name.len == 0) {
            if (getProp(u, dev, "ID_MODEL")) |v| {
                const n = @min(v.len, gamepad.NAME_CAPACITY);
                @memcpy(buf[0..n], v[0..n]);
                dev_name.* = buf[0..n];
            }
        }
    }

    fn devPhys(u: *const Udev, dev: *c.udev_device) []const u8 {
        return getProp(u, dev, "ID_PATH") orelse "";
    }

    // ── udev property helpers ─────────────────────────────────────────

    fn getProp(u: *const Udev, dev: *c.udev_device, key: [*:0]const u8) ?[]const u8 {
        const v = u.udev_device_get_property_value(dev, key) orelse return null;
        return std.mem.span(v);
    }

    fn hasProp(u: *const Udev, dev: *c.udev_device, key: [*:0]const u8, expect: []const u8) bool {
        const v = getProp(u, dev, key) orelse return false;
        return std.mem.eql(u8, v, expect);
    }

    // ── tracked-table helpers ─────────────────────────────────────────

    fn findBySysname(sysname: []const u8) ?usize {
        for (&tracked, 0..) |*t, i| {
            if (t.in_use and std.mem.eql(u8, t.sysnameSlice(), sysname)) return i;
        }
        return null;
    }

    /// Find a tracked slot on the same physical device (`physicalKey`).
    /// Used to drop the second/third `event*` node a single physical pad can
    /// expose so we keep exactly one slot per device. Key 0 means "no
    /// physical identity" and never matches, so pads we cannot place (e.g.
    /// uinput virtual pads) each keep their own slot.
    fn findByDeviceKey(key: u64) ?usize {
        if (key == 0) return null;
        for (&tracked, 0..) |*t, i| {
            if (t.in_use and t.device_key == key) return i;
        }
        return null;
    }

    /// Hash of the syspath of the node's nearest HID ancestor, else its USB
    /// ancestor: every input node of one physical pad shares it, two pads
    /// never do. 0 when the node has neither (virtual devices).
    fn physicalKey(u: *const Udev, dev: *c.udev_device) u64 {
        const subsystems = [_][*:0]const u8{ "hid", "usb" };
        for (subsystems) |sub| {
            const parent = u.udev_device_get_parent_with_subsystem_devtype(dev, sub, null) orelse continue;
            const path = u.udev_device_get_syspath(parent) orelse continue;
            return deviceKeyFromSyspath(std.mem.span(path));
        }
        return 0;
    }

    fn isXpad(u: *const Udev, dev: *c.udev_device) bool {
        const intf = u.udev_device_get_parent_with_subsystem_devtype(dev, "usb", "usb_interface") orelse return false;
        const driver = u.udev_device_get_driver(intf) orelse return false;
        return isXpadDriver(std.mem.span(driver));
    }

    fn allocSlot() ?usize {
        for (&tracked, 0..) |*t, i| {
            if (!t.in_use) return i;
        }
        return null;
    }

    fn pushEvent(ev: GamepadEvent) void {
        if (ring_count == RING_CAPACITY) {
            // Drop the oldest to make room — hotplug deltas are rare enough
            // that this only bites a caller that never drains.
            ring_head = (ring_head + 1) % RING_CAPACITY;
            ring_count -= 1;
        }
        ring[ring_tail] = ev;
        ring_tail = (ring_tail + 1) % RING_CAPACITY;
        ring_count += 1;
    }

    fn logPermissionHintOnce(path: []const u8) void {
        if (perm_hint_logged) return;
        perm_hint_logged = true;
        std.log.scoped(.gamepad).warn(
            "permission denied opening {s}: add your user to the 'input' group " ++
                "or install a udev rule (e.g. 99-labelle-gamepads.rules with uaccess). " ++
                "Device is detected but cannot be read.",
            .{path},
        );
    }
};

// ── GUID + type-hint derivation (pure, host-testable) ──────────────────

/// Non-zero key for a physical device's syspath (0 is "unknown").
fn deviceKeyFromSyspath(path: []const u8) u64 {
    if (path.len == 0) return 0;
    const h = std.hash.Fnv1a_64.hash(path);
    return if (h == 0) 1 else h;
}

/// Whether `std.DynLib` is the system `dlopen` for this build. It mirrors
/// std's own choice: without libc, or on static musl, DynLib is Zig's
/// minimal ELF loader, which cannot load libudev (no relocations).
fn systemDlopen(link_libc: bool, abi: std.Target.Abi, link_mode: std.builtin.LinkMode) bool {
    if (!link_libc) return false;
    if (abi.isMusl() and link_mode == .static) return false;
    return true;
}

const has_system_dlopen = systemDlopen(builtin.link_libc, builtin.abi, builtin.link_mode);

/// Build the 16-byte SDL-compatible GUID layout from an `input_id`.
/// Layout (little-endian u16s): bustype, 0, vendor, 0, product, 0, version, 0.
/// When vendor and product are both zero (e.g. virtual/uinput devices), fold a
/// FNV-1a hash of `phys` into the trailing 8 bytes so distinct virtual pads
/// don't collide on an all-zero GUID.
fn makeGuid(id: input_id, phys: []const u8) [16]u8 {
    var guid: [16]u8 = @splat(0);
    std.mem.writeInt(u16, guid[0..2], id.bustype, .little);
    std.mem.writeInt(u16, guid[4..6], id.vendor, .little);
    std.mem.writeInt(u16, guid[8..10], id.product, .little);
    std.mem.writeInt(u16, guid[12..14], id.version, .little);

    if (id.vendor == 0 and id.product == 0 and phys.len != 0) {
        const h = std.hash.Fnv1a_64.hash(phys);
        std.mem.writeInt(u64, guid[8..16], h, .little);
        // Re-stamp bustype so the discriminator still leads with bus.
        std.mem.writeInt(u16, guid[0..2], id.bustype, .little);
    }
    return guid;
}

/// Best-guess vendor family from the USB/BT vendor id for glyph selection.
fn typeHintFor(id: input_id) gamepad.TypeHint {
    return switch (id.vendor) {
        0x045e => .xbox, // Microsoft
        0x054c => .playstation, // Sony
        0x057e => .nintendo, // Nintendo
        0 => .unknown,
        else => .generic,
    };
}

fn parseHex16(s: []const u8) u16 {
    return std.fmt.parseInt(u16, s, 16) catch 0;
}

fn busTypeFromString(s: []const u8) u16 {
    // linux/input.h BUS_* constants for the common transports udev reports.
    if (std.mem.eql(u8, s, "usb")) return 0x03; // BUS_USB
    if (std.mem.eql(u8, s, "bluetooth")) return 0x05; // BUS_BLUETOOTH
    return 0;
}

// ── Pure-logic tests (run on any host via `zig build test`) ────────────

test "makeGuid encodes input_id in SDL little-endian layout" {
    const id = input_id{ .bustype = 0x03, .vendor = 0x045e, .product = 0x028e, .version = 0x0110 };
    const g = makeGuid(id, "");
    try std.testing.expectEqual(@as(u16, 0x03), std.mem.readInt(u16, g[0..2], .little));
    try std.testing.expectEqual(@as(u16, 0x045e), std.mem.readInt(u16, g[4..6], .little));
    try std.testing.expectEqual(@as(u16, 0x028e), std.mem.readInt(u16, g[8..10], .little));
    try std.testing.expectEqual(@as(u16, 0x0110), std.mem.readInt(u16, g[12..14], .little));
}

test "makeGuid is stable for the same identity (reconnect key)" {
    const id = input_id{ .bustype = 0x03, .vendor = 0x045e, .product = 0x028e, .version = 0x0110 };
    try std.testing.expectEqual(makeGuid(id, "usb-0000:00:14.0-1"), makeGuid(id, "usb-0000:00:14.0-1"));
}

test "makeGuid distinguishes virtual devices by phys when vid/pid are zero" {
    const id = input_id{ .bustype = 0x06, .vendor = 0, .product = 0, .version = 0 };
    const a = makeGuid(id, "virtual/0");
    const b = makeGuid(id, "virtual/1");
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "typeHintFor maps known vendors" {
    try std.testing.expectEqual(gamepad.TypeHint.xbox, typeHintFor(.{ .bustype = 3, .vendor = 0x045e, .product = 0, .version = 0 }));
    try std.testing.expectEqual(gamepad.TypeHint.playstation, typeHintFor(.{ .bustype = 3, .vendor = 0x054c, .product = 0, .version = 0 }));
    try std.testing.expectEqual(gamepad.TypeHint.nintendo, typeHintFor(.{ .bustype = 3, .vendor = 0x057e, .product = 0, .version = 0 }));
    try std.testing.expectEqual(gamepad.TypeHint.generic, typeHintFor(.{ .bustype = 3, .vendor = 0x1234, .product = 0, .version = 0 }));
    try std.testing.expectEqual(gamepad.TypeHint.unknown, typeHintFor(.{ .bustype = 0, .vendor = 0, .product = 0, .version = 0 }));
}

test "busTypeFromString maps udev ID_BUS strings" {
    try std.testing.expectEqual(@as(u16, 0x03), busTypeFromString("usb"));
    try std.testing.expectEqual(@as(u16, 0x05), busTypeFromString("bluetooth"));
    try std.testing.expectEqual(@as(u16, 0), busTypeFromString("i2c"));
}

test "keyCodeToCanonical: geographic face buttons + the full button set" {
    try std.testing.expectEqual(@as(?u32, Button.right_face_down), keyCodeToCanonical(KEY_BTN_SOUTH));
    try std.testing.expectEqual(@as(?u32, Button.right_face_right), keyCodeToCanonical(KEY_BTN_EAST));
    try std.testing.expectEqual(@as(?u32, Button.right_face_up), keyCodeToCanonical(KEY_BTN_NORTH));
    try std.testing.expectEqual(@as(?u32, Button.right_face_left), keyCodeToCanonical(KEY_BTN_WEST));
    try std.testing.expectEqual(@as(?u32, Button.left_face_up), keyCodeToCanonical(KEY_BTN_DPAD_UP));
    try std.testing.expectEqual(@as(?u32, Button.middle), keyCodeToCanonical(KEY_BTN_MODE));
    try std.testing.expectEqual(@as(?u32, null), keyCodeToCanonical(0x100)); // BTN_0: unmapped
    // Every tracked code maps somewhere (the sample loop relies on it).
    for (tracked_key_codes) |code| try std.testing.expect(keyCodeToCanonical(code) != null);
}

test "faceKeyToCanonical: xpad's X (BTN_X = NORTH) and Y (BTN_Y = WEST) read by position (#14)" {
    // xpad: the X button (left) arrives as BTN_X, the Y button (top) as BTN_Y.
    try std.testing.expectEqual(@as(?u32, Button.right_face_left), faceKeyToCanonical(KEY_BTN_NORTH, true));
    try std.testing.expectEqual(@as(?u32, Button.right_face_up), faceKeyToCanonical(KEY_BTN_WEST, true));
    // A and B, and every other button, are as for any pad.
    try std.testing.expectEqual(@as(?u32, Button.right_face_down), faceKeyToCanonical(KEY_BTN_SOUTH, true));
    try std.testing.expectEqual(@as(?u32, Button.right_face_right), faceKeyToCanonical(KEY_BTN_EAST, true));
    try std.testing.expectEqual(keyCodeToCanonical(KEY_BTN_TL), faceKeyToCanonical(KEY_BTN_TL, true));
    // Other drivers follow the gamepad spec.
    try std.testing.expectEqual(@as(?u32, Button.right_face_up), faceKeyToCanonical(KEY_BTN_NORTH, false));
    try std.testing.expectEqual(@as(?u32, Button.right_face_left), faceKeyToCanonical(KEY_BTN_WEST, false));

    try std.testing.expect(isXpadDriver("xpad"));
    try std.testing.expect(!isXpadDriver("usbhid"));
    try std.testing.expect(!isXpadDriver("xpadneo"));
    try std.testing.expect(!isXpadDriver(null));
}

test "normalizeAxis: sticks to [-1,1], triggers to [0,1], degenerate range to 0" {
    const stick = input_absinfo{ .value = 32767, .minimum = -32768, .maximum = 32767, .fuzz = 0, .flat = 0, .resolution = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), normalizeAxis(stick, false), 0.001);
    const centered = input_absinfo{ .value = 0, .minimum = -32768, .maximum = 32767, .fuzz = 0, .flat = 0, .resolution = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), normalizeAxis(centered, false), 0.001);
    const stick_min = input_absinfo{ .value = -32768, .minimum = -32768, .maximum = 32767, .fuzz = 0, .flat = 0, .resolution = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), normalizeAxis(stick_min, false), 0.001);
    const trig = input_absinfo{ .value = 255, .minimum = 0, .maximum = 255, .fuzz = 0, .flat = 0, .resolution = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), normalizeAxis(trig, true), 0.001);
    const trig_rest = input_absinfo{ .value = 0, .minimum = 0, .maximum = 255, .fuzz = 0, .flat = 0, .resolution = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), normalizeAxis(trig_rest, true), 0.001);
    const broken = input_absinfo{ .value = 7, .minimum = 5, .maximum = 5, .fuzz = 0, .flat = 0, .resolution = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), normalizeAxis(broken, false), 0.001);
}

test "bitmapHas reads evdev key bitmaps bit-correctly" {
    var bits: [KEY_BITMAP_BYTES]u8 = @splat(0);
    bits[KEY_BTN_SOUTH / 8] |= @as(u8, 1) << @intCast(KEY_BTN_SOUTH % 8);
    try std.testing.expect(bitmapHas(&bits, KEY_BTN_SOUTH));
    try std.testing.expect(!bitmapHas(&bits, KEY_BTN_EAST));
    try std.testing.expect(!bitmapHas(&bits, 0x2ff)); // last valid code, unset
    try std.testing.expect(!bitmapHas(bits[0..1], 0x130)); // out-of-range slice
}

test "findByDeviceKey dedupes event nodes of one physical pad, not two identical pads" {
    for (&LinuxSource.tracked) |*t| t.* = .{};
    defer {
        for (&LinuxSource.tracked) |*t| t.* = .{};
    }

    // Two identical Xbox pads: same model GUID, different USB ports.
    const guid = makeGuid(.{ .bustype = 3, .vendor = 0x045e, .product = 0x028e, .version = 0x0110 }, "");
    const port1 = deviceKeyFromSyspath("/sys/devices/pci0000:00/0000:00:14.0/usb1/1-1/1-1:1.0");
    const port2 = deviceKeyFromSyspath("/sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/1-2:1.0");
    LinuxSource.tracked[0] = .{ .in_use = true, .slot = 0, .guid = guid, .device_key = port1 };

    // A sibling node of the first pad collides...
    try std.testing.expect(LinuxSource.findByDeviceKey(port1) != null);
    // ...the second pad, same model, does not.
    try std.testing.expectEqual(@as(?usize, null), LinuxSource.findByDeviceKey(port2));
    // Key 0 ("no physical identity") never matches.
    try std.testing.expectEqual(@as(?usize, null), LinuxSource.findByDeviceKey(0));
    try std.testing.expectEqual(@as(u64, 0), deviceKeyFromSyspath(""));
}

test "libudev is only dlopen'd where std.DynLib is the system dlopen" {
    try std.testing.expect(systemDlopen(true, .gnu, .dynamic));
    try std.testing.expect(systemDlopen(true, .musl, .dynamic));
    try std.testing.expect(!systemDlopen(true, .musl, .static));
    try std.testing.expect(!systemDlopen(false, .gnu, .dynamic));
    try std.testing.expect(!systemDlopen(false, .musl, .static));
    // The decision must agree with std's own DynLib choice for this build.
    if (comptime is_linux) {
        const elf_loader = comptime std.mem.endsWith(u8, @typeName(@FieldType(std.DynLib, "inner")), "ElfDynLib");
        comptime std.debug.assert(elf_loader == !has_system_dlopen);
    }
}
