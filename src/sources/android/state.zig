//! Android gamepad STATE: per-device buttons and axes, fed by the input
//! listener (`android.zig`) and read by the source once per frame.
//!
//! Moved from labelle-android-gamepad `src/android_gamepad_state.zig`
//! (labelle-assembler#250, #314) into the plugin (labelle-gamepad#4). The
//! mapping, the quirk table and the adaptive trigger routing are unchanged.
//! What changed in the move:
//!
//!   * the canonical numbering comes from `mapping.zig` (same values),
//!   * the C ABI exports moved to `android.zig` (the plugin's own symbol
//!     names, so they never clash with labelle-android-gamepad's copy that
//!     older backends still link),
//!   * `snapshot` replaces `newFrame` and the per-query `buttonPressed`: the source
//!     copies a device's canonical buttons and axes once per frame and
//!     derives press edges itself, like the other sources,
//!   * a button pressed and released between two frames still reads down
//!     for one frame (`pressed_latch`), and an analog trigger past
//!     `mapping.TRIGGER_BUTTON_THRESHOLD` also reads as its `*_trigger_2`
//!     button, as on every other source.
//!
//! The listener forwards the *raw* Android data here:
//!
//!   applyKey(device_id, keycode, down)
//!   applyMotion(device_id, axes)   // axes indexed by FA_*
//!
//! This module:
//!   1. ingests the forwarded events (`applyKey` / `applyMotion`),
//!   2. accumulates per-device button/axis state, keyed by Android device id,
//!   3. maps the raw Android codes to the canonical `Button` / `Axis`
//!      numbering,
//!   4. applies a small Unreal/Unity-style quirk table (sane defaults +
//!      per-device-name axis-routing overrides) for the handful of common pads
//!      that disagree on right-stick / trigger axis routing.
//!
//! ## Slot model
//!
//! The hotplug registry (`android.zig`) reports `.slot` = the **Android
//! device id** (`InputDevice.getId()` / `AInputEvent_getDeviceId()`). Device
//! ids are sparse (not 0..3), so we keep a small fixed table of `Device`
//! records and look one up (or allocate it) by device id.
//!
//! ## Threading
//!
//! Input events arrive on the NativeActivity glue thread; the JNI hotplug
//! callbacks (`setDeviceQuirkByName` / `removeDevice`) may arrive on the main
//! Looper thread. A tiny spinlock guards the table; each critical section
//! is a handful of loads and stores.
//!
//! ## Host / cross-compile
//!
//! Pure Zig with no `extern`: host-testable on every target.

const std = @import("std");
const mapping = @import("../../mapping.zig");

// ── Canonical numbering (mapping.zig / types.zig) ──────────────────────────
pub const MAX_BUTTONS: usize = mapping.MAX_CANONICAL_BUTTON + 1; // Button range [0, 17]
pub const MAX_AXES: usize = mapping.AXIS_COUNT; // Axis range [0, 5] (LX, LY, RX, RY, LT, RT)

const BTN_LEFT_FACE_UP = mapping.buttonCode(.left_face_up);
const BTN_LEFT_FACE_RIGHT = mapping.buttonCode(.left_face_right);
const BTN_LEFT_FACE_DOWN = mapping.buttonCode(.left_face_down);
const BTN_LEFT_FACE_LEFT = mapping.buttonCode(.left_face_left);
const BTN_RIGHT_FACE_UP = mapping.buttonCode(.right_face_up);
const BTN_RIGHT_FACE_RIGHT = mapping.buttonCode(.right_face_right);
const BTN_RIGHT_FACE_DOWN = mapping.buttonCode(.right_face_down);
const BTN_RIGHT_FACE_LEFT = mapping.buttonCode(.right_face_left);
const BTN_LEFT_TRIGGER_1 = mapping.buttonCode(.left_trigger_1);
const BTN_LEFT_TRIGGER_2 = mapping.buttonCode(.left_trigger_2);
const BTN_RIGHT_TRIGGER_1 = mapping.buttonCode(.right_trigger_1);
const BTN_RIGHT_TRIGGER_2 = mapping.buttonCode(.right_trigger_2);
const BTN_MIDDLE_LEFT = mapping.buttonCode(.middle_left);
const BTN_MIDDLE = mapping.buttonCode(.middle);
const BTN_MIDDLE_RIGHT = mapping.buttonCode(.middle_right);
const BTN_LEFT_THUMB = mapping.buttonCode(.left_thumb);
const BTN_RIGHT_THUMB = mapping.buttonCode(.right_thumb);

const AXIS_LEFT_X = mapping.axisCode(.left_x);
const AXIS_LEFT_Y = mapping.axisCode(.left_y);
const AXIS_RIGHT_X = mapping.axisCode(.right_x);
const AXIS_RIGHT_Y = mapping.axisCode(.right_y);
const AXIS_LEFT_TRIGGER = mapping.axisCode(.left_trigger);
const AXIS_RIGHT_TRIGGER = mapping.axisCode(.right_trigger);

// ── Android AKEYCODE_* gamepad constants (android/keycodes.h) ───────────────
const AKEYCODE_DPAD_UP = 19;
const AKEYCODE_DPAD_DOWN = 20;
const AKEYCODE_DPAD_LEFT = 21;
const AKEYCODE_DPAD_RIGHT = 22;
const AKEYCODE_DPAD_CENTER = 23;
const AKEYCODE_BUTTON_A = 96;
const AKEYCODE_BUTTON_B = 97;
// const AKEYCODE_BUTTON_C = 98; // no canonical mapping
const AKEYCODE_BUTTON_X = 99;
const AKEYCODE_BUTTON_Y = 100;
// const AKEYCODE_BUTTON_Z = 101; // no canonical mapping
const AKEYCODE_BUTTON_L1 = 102;
const AKEYCODE_BUTTON_R1 = 103;
const AKEYCODE_BUTTON_L2 = 104;
const AKEYCODE_BUTTON_R2 = 105;
const AKEYCODE_BUTTON_THUMBL = 106;
const AKEYCODE_BUTTON_THUMBR = 107;
const AKEYCODE_BUTTON_START = 108;
const AKEYCODE_BUTTON_SELECT = 109;
const AKEYCODE_BUTTON_MODE = 110;

/// Map an Android keycode to a canonical `GamepadButton` index, or null if it
/// has no canonical equivalent (e.g. BUTTON_C/Z, DPAD_CENTER).
///
/// The Android → Standard Gamepad mapping follows Google's recommended layout
/// (developer.android.com "Handle controller actions"): BUTTON_A is the
/// bottom face, B the right, X the left, Y the top — same physical positions
/// the engine's canonical numbering names `right_face_*`.
pub fn keycodeToButton(keycode: i32) ?u32 {
    return switch (keycode) {
        AKEYCODE_DPAD_UP => BTN_LEFT_FACE_UP,
        AKEYCODE_DPAD_DOWN => BTN_LEFT_FACE_DOWN,
        AKEYCODE_DPAD_LEFT => BTN_LEFT_FACE_LEFT,
        AKEYCODE_DPAD_RIGHT => BTN_LEFT_FACE_RIGHT,
        AKEYCODE_BUTTON_A => BTN_RIGHT_FACE_DOWN,
        AKEYCODE_BUTTON_B => BTN_RIGHT_FACE_RIGHT,
        AKEYCODE_BUTTON_X => BTN_RIGHT_FACE_LEFT,
        AKEYCODE_BUTTON_Y => BTN_RIGHT_FACE_UP,
        AKEYCODE_BUTTON_L1 => BTN_LEFT_TRIGGER_1,
        AKEYCODE_BUTTON_R1 => BTN_RIGHT_TRIGGER_1,
        AKEYCODE_BUTTON_L2 => BTN_LEFT_TRIGGER_2,
        AKEYCODE_BUTTON_R2 => BTN_RIGHT_TRIGGER_2,
        AKEYCODE_BUTTON_THUMBL => BTN_LEFT_THUMB,
        AKEYCODE_BUTTON_THUMBR => BTN_RIGHT_THUMB,
        AKEYCODE_BUTTON_START => BTN_MIDDLE_RIGHT,
        AKEYCODE_BUTTON_SELECT => BTN_MIDDLE_LEFT,
        AKEYCODE_BUTTON_MODE => BTN_MIDDLE,
        else => null,
    };
}

// ── Forwarded-axis indices (the `axes` layout `applyMotion` takes) ─────────
// A backend fills its forwarded axis buffer in this order.
pub const FA_X = 0;
pub const FA_Y = 1;
pub const FA_Z = 2;
pub const FA_RZ = 3;
pub const FA_RX = 4;
pub const FA_RY = 5;
pub const FA_LTRIGGER = 6;
pub const FA_RTRIGGER = 7;
pub const FA_GAS = 8;
pub const FA_BRAKE = 9;
pub const FA_HAT_X = 10;
pub const FA_HAT_Y = 11;
pub const FORWARDED_AXIS_COUNT = 12;

// ── Quirk table (Unreal/Unity model: sane defaults + name overrides) ────────
//
// Android does NOT standardise which MotionEvent axis carries the right stick
// or the analog triggers — it varies by HID descriptor. The Google-recommended
// default is right-stick on Z/RZ and triggers on LTRIGGER/RTRIGGER, and that's
// what the vast majority of modern pads report, so it's our default `Quirk`.
//
// A few common families disagree; we keep a SMALL name-keyed override table
// (NOT a full SDL_GameControllerDB). Matching is a case-insensitive substring
// on `InputDevice.getName()`.
pub const RightStickSource = enum {
    z_rz, // AXIS_Z → right X, AXIS_RZ → right Y (default; Xbox, DualShock/Sense, most)
    rx_ry, // AXIS_RX → right X, AXIS_RY → right Y (some older / generic HID pads)
};

pub const TriggerSource = enum {
    ltrigger_rtrigger, // AXIS_LTRIGGER / AXIS_RTRIGGER (default; Xbox-style)
    z_rz, // AXIS_Z (L2) / AXIS_RZ (R2) — pads that publish triggers as Z/RZ
    gas_brake, // AXIS_GAS (R2) / AXIS_BRAKE (L2) — DualShock-family on some Android
};

pub const Quirk = struct {
    right_stick: RightStickSource = .z_rz,
    triggers: TriggerSource = .ltrigger_rtrigger,
};

const QuirkEntry = struct {
    /// Case-insensitive substring matched against InputDevice.getName().
    name_substr: []const u8,
    quirk: Quirk,
};

/// Small, deliberately short override table. Add entries only for pads
/// verified on-device to deviate from the Google default. Order matters:
/// first substring match wins.
const quirk_table = [_]QuirkEntry{
    // Xbox One / Series controllers report the standard layout already, but
    // pin it explicitly so a future default change can't silently move them.
    .{ .name_substr = "Xbox", .quirk = .{ .right_stick = .z_rz, .triggers = .ltrigger_rtrigger } },
    // Sony DualShock 4 / DualSense over Android: right stick on Z/RZ, but the
    // analog triggers commonly arrive on GAS (R2) / BRAKE (L2).
    .{ .name_substr = "DualSense", .quirk = .{ .right_stick = .z_rz, .triggers = .gas_brake } },
    .{ .name_substr = "DualShock", .quirk = .{ .right_stick = .z_rz, .triggers = .gas_brake } },
    .{ .name_substr = "Wireless Controller", .quirk = .{ .right_stick = .z_rz, .triggers = .gas_brake } },
    // Nintendo Switch Pro / 8BitDo in Android mode: right stick on Z/RZ, and
    // ZL/ZR (L2/R2) are digital BUTTON_L2/R2 keys with no analog axis (AOSP
    // Vendor_057e_Product_2009.kl, Vendor_2dc8_Product_6101.kl). Triggers must
    // NOT share Z/RZ with the stick, so they keep the default pair (which also
    // lets adaptive routing pick GAS/BRAKE on a variant that reports those).
    .{ .name_substr = "Pro Controller", .quirk = .{ .right_stick = .z_rz, .triggers = .ltrigger_rtrigger } },
    .{ .name_substr = "8BitDo", .quirk = .{ .right_stick = .z_rz, .triggers = .ltrigger_rtrigger } },
    // Generic/older HID gamepads that route the right stick onto RX/RY.
    .{ .name_substr = "Generic", .quirk = .{ .right_stick = .rx_ry, .triggers = .ltrigger_rtrigger } },
};

/// Resolve the quirk for a device name. Defaults when nothing matches.
pub fn quirkForName(name: []const u8) Quirk {
    for (quirk_table) |entry| {
        if (containsIgnoreCase(name, entry.name_substr)) return entry.quirk;
    }
    return .{};
}

/// ASCII case-insensitive substring test (same heuristic as the iOS bridge).
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (lower(haystack[i + j]) != lower(needle[j])) break;
        }
        if (j == needle.len) return true;
    }
    return false;
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// Resolve a canonical `GamepadAxis` value to its raw forwarded-axis index,
/// honoring the device quirk. Returns the index into `forwarded_axis[]`.
pub fn axisToForwardedIndex(axis: u32, quirk: Quirk) ?u32 {
    return switch (axis) {
        AXIS_LEFT_X => FA_X,
        AXIS_LEFT_Y => FA_Y,
        AXIS_RIGHT_X => switch (quirk.right_stick) {
            .z_rz => FA_Z,
            .rx_ry => FA_RX,
        },
        AXIS_RIGHT_Y => switch (quirk.right_stick) {
            .z_rz => FA_RZ,
            .rx_ry => FA_RY,
        },
        AXIS_LEFT_TRIGGER => switch (quirk.triggers) {
            .ltrigger_rtrigger => FA_LTRIGGER,
            .z_rz => FA_Z,
            .gas_brake => FA_BRAKE, // L2 → BRAKE
        },
        AXIS_RIGHT_TRIGGER => switch (quirk.triggers) {
            .ltrigger_rtrigger => FA_RTRIGGER,
            .z_rz => FA_RZ,
            .gas_brake => FA_GAS, // R2 → GAS
        },
        else => null,
    };
}

// ── Per-device state table ──────────────────────────────────────────────────

const MAX_DEVICES = 8;

const Device = struct {
    active: bool = false,
    device_id: i32 = 0,
    /// Effective button state queried by the engine: the OR of the raw keycode
    /// state (`key_down`) and the hat-axis-derived dpad state. Recomputed on
    /// every key/motion event so the press latch sees both.
    buttons_down: [MAX_BUTTONS]bool = @splat(false),
    /// Raw `AKEYCODE_*`-driven button state (one bit per canonical button).
    /// Kept separate from `buttons_down` so a zero-valued hat motion event
    /// cannot clobber a dpad press that arrived as a keycode, and vice-versa.
    key_down: [MAX_BUTTONS]bool = @splat(false),
    /// Buttons that went down since the last `snapshot`. A press and release
    /// between two frames still reads down for one frame instead of being
    /// lost. Cleared by `snapshot`.
    pressed_latch: [MAX_BUTTONS]bool = @splat(false),
    /// Raw forwarded axis snapshot, indexed by FA_*.
    forwarded_axis: [FORWARDED_AXIS_COUNT]f32 = @splat(0),
    quirk: Quirk = .{},
    /// Adaptive trigger routing, latched from observed input. The name-based
    /// quirk picks a *default* trigger axis pair, but Android trigger-axis
    /// routing is fragmented even within a single controller family — e.g. an
    /// "Xbox Wireless Controller" was observed on-device (#314 / SM-T505)
    /// reporting its triggers on GAS/BRAKE while the name quirk assumed
    /// LTRIGGER/RTRIGGER, so `getGamepadAxisValue(.left/.right_trigger)` read 0
    /// despite full pulls. The first time we see real signal on either the
    /// LTRIGGER/RTRIGGER pair or the GAS/BRAKE pair we latch that choice and it
    /// overrides the quirk for trigger reads. Null until observed (→ quirk
    /// default). Only distinguishes those two pairs; an explicit `.z_rz`
    /// trigger quirk stays on the quirk and is never auto-flipped.
    trigger_override: ?TriggerSource = null,

    /// Recompute `buttons_down` from the two input sources. Non-dpad buttons
    /// mirror `key_down`; the four dpad buttons additionally OR in the hat axis
    /// (`FA_HAT_X`/`FA_HAT_Y`), since many pads (e.g. Xbox over Android) report
    /// the dpad as a HAT MotionEvent rather than `AKEYCODE_DPAD_*` keys. The
    /// `*_trigger_2` buttons also OR in their analog trigger at or past
    /// `mapping.TRIGGER_BUTTON_THRESHOLD`, so the press latch catches a pull
    /// that is released again before the next snapshot.
    fn recompute(self: *Device) void {
        const before = self.buttons_down;
        self.buttons_down = self.key_down;
        const hx = self.forwarded_axis[FA_HAT_X];
        const hy = self.forwarded_axis[FA_HAT_Y];
        // HAT axes are -1 / 0 / +1; treat anything past the deadzone as pressed.
        if (hx < -HAT_DEADZONE) self.buttons_down[BTN_LEFT_FACE_LEFT] = true;
        if (hx > HAT_DEADZONE) self.buttons_down[BTN_LEFT_FACE_RIGHT] = true;
        if (hy < -HAT_DEADZONE) self.buttons_down[BTN_LEFT_FACE_UP] = true;
        if (hy > HAT_DEADZONE) self.buttons_down[BTN_LEFT_FACE_DOWN] = true;
        const q = self.effectiveQuirk();
        if (self.forwarded_axis[axisToForwardedIndex(AXIS_LEFT_TRIGGER, q).?] >= mapping.TRIGGER_BUTTON_THRESHOLD)
            self.buttons_down[BTN_LEFT_TRIGGER_2] = true;
        if (self.forwarded_axis[axisToForwardedIndex(AXIS_RIGHT_TRIGGER, q).?] >= mapping.TRIGGER_BUTTON_THRESHOLD)
            self.buttons_down[BTN_RIGHT_TRIGGER_2] = true;
        for (&self.pressed_latch, self.buttons_down, before) |*latch, now, was| {
            if (now and !was) latch.* = true;
        }
    }

    /// Latch the trigger axis pair from observed signal. Only runs for pads
    /// whose quirk leaves triggers at the `.ltrigger_rtrigger` default — the
    /// genuinely ambiguous case (unknown pads, plus families like Xbox that the
    /// table assumes use LTRIGGER/RTRIGGER but which some firmwares route to
    /// GAS/BRAKE). An *explicit* `.gas_brake` or `.z_rz` quirk is hardware we
    /// already know, so we trust it and never auto-flip it — that also stops a
    /// stray LTRIGGER/RTRIGGER reading from clobbering a known `.gas_brake` pad.
    ///
    /// The LTRIGGER/RTRIGGER and GAS/BRAKE axes all rest at 0 and pull toward
    /// +1, so a plain magnitude threshold can't false-latch a resting axis. The
    /// first pair to cross the threshold wins; LTRIGGER/RTRIGGER is preferred
    /// when both somehow report (it's the canonical pair). Once latched we never
    /// re-evaluate, so a mid-session stray reading can't flip the routing.
    fn observeTriggerRouting(self: *Device) void {
        if (self.trigger_override != null) return;
        if (self.quirk.triggers != .ltrigger_rtrigger) return; // trust explicit quirks
        const fa = &self.forwarded_axis;
        const lr = @max(@abs(fa[FA_LTRIGGER]), @abs(fa[FA_RTRIGGER]));
        const gb = @max(@abs(fa[FA_GAS]), @abs(fa[FA_BRAKE]));
        if (lr > TRIGGER_OBSERVE_THRESHOLD) {
            self.trigger_override = .ltrigger_rtrigger;
        } else if (gb > TRIGGER_OBSERVE_THRESHOLD) {
            self.trigger_override = .gas_brake;
        }
    }

    /// The quirk to use for *reads*, with the observed trigger override applied.
    /// Copies the device quirk and overrides only `triggers`, so new `Quirk`
    /// fields keep the device's configured value instead of silently defaulting.
    ///
    /// Before a latch, a pad on the `.ltrigger_rtrigger` default reads
    /// GAS/BRAKE *provisionally* while LTRIGGER/RTRIGGER are both at rest and
    /// GAS/BRAKE carry input past `TRIGGER_REST_DEADZONE` (#30). A pad that
    /// really reports on GAS/BRAKE then gets a light first pull (say 0.4 on
    /// BRAKE) instead of 0 until it crosses the latch threshold. Any input on
    /// LTRIGGER/RTRIGGER keeps the default pair, and explicit `.gas_brake` /
    /// `.z_rz` quirks are untouched, as the latch is.
    fn effectiveQuirk(self: *const Device) Quirk {
        var q = self.quirk;
        if (self.trigger_override) |t| {
            q.triggers = t;
        } else if (q.triggers == .ltrigger_rtrigger) {
            const fa = &self.forwarded_axis;
            const lr = @max(@abs(fa[FA_LTRIGGER]), @abs(fa[FA_RTRIGGER]));
            const gb = @max(@abs(fa[FA_GAS]), @abs(fa[FA_BRAKE]));
            if (lr <= TRIGGER_REST_DEADZONE and gb > TRIGGER_REST_DEADZONE) q.triggers = .gas_brake;
        }
        return q;
    }
};

/// Trigger-pair latch threshold. The trigger axes span [0, 1]; half-travel is
/// well clear of rest noise and below a deliberate pull.
const TRIGGER_OBSERVE_THRESHOLD: f32 = 0.5;

/// Below this a trigger axis counts as at rest for the provisional GAS/BRAKE
/// read before the latch (#30): clear of resting noise, far below any pull
/// a game acts on.
const TRIGGER_REST_DEADZONE: f32 = 0.05;

/// Hat axis press threshold. The hat reports discrete -1/0/+1, so any
/// non-trivial deadzone works; 0.5 rejects noise without missing real presses.
const HAT_DEADZONE: f32 = 0.5;

/// Minimal test-and-set spinlock. The shared table is touched from two
/// threads — the input listener and the JNI hotplug callbacks on one side,
/// the per-frame `snapshot` on the other — but each critical
/// section is a handful of field stores/loads, and the event rate is at most a
/// few per frame. Zig 0.16's `std.Io.Mutex` needs an `Io` instance to lock,
/// which we don't have at this layer; a tiny atomic spinlock is the right tool
/// for a microsecond-scale section and stays dependency-free across targets.
pub const SpinLock = struct {
    flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn lock(self: *SpinLock) void {
        while (self.flag.swap(true, .acquire)) {
            std.atomic.spinLoopHint();
        }
    }
    pub fn unlock(self: *SpinLock) void {
        self.flag.store(false, .release);
    }
};

const Table = struct {
    devices: [MAX_DEVICES]Device = @splat(.{}),
    mutex: SpinLock = .{},

    fn find(self: *Table, device_id: i32) ?*Device {
        for (&self.devices) |*d| {
            if (d.active and d.device_id == device_id) return d;
        }
        return null;
    }

    /// Find an existing record for `device_id` or allocate a free slot for it.
    /// Returns null only when the table is full (8 simultaneous pads).
    fn findOrAlloc(self: *Table, device_id: i32) ?*Device {
        if (self.find(device_id)) |d| return d;
        for (&self.devices) |*d| {
            if (!d.active) {
                d.* = .{ .active = true, .device_id = device_id };
                return d;
            }
        }
        return null;
    }
};

var table: Table = .{};

// ── Records follow the hotplug registry ────────────────────────────────────
//
// A record exists only between a connect and a disconnect reported by the
// hotplug registry (`android.zig`): `setDeviceQuirkByName` (on connect) is
// the only allocator, `removeDevice` (on disconnect) frees it. Input for any
// other device id is dropped: trailing key-ups and motion that Android sends
// after a removal, input from a pad the registry had no room for, or from a
// device the enumeration never saw. If input could allocate, such ids would
// fill the table with records nothing ever frees, and every later pad would
// read idle even though its connect was emitted.

/// Register a connected device (or refresh it) and set its axis-routing
/// quirk from `InputDevice.getName()`. The only call that allocates a record.
pub fn setDeviceQuirkByName(device_id: i32, name: []const u8) void {
    table.mutex.lock();
    defer table.mutex.unlock();
    if (table.findOrAlloc(device_id)) |d| {
        d.quirk = quirkForName(name);
    }
}

/// Forget a device id (on disconnect), clearing any state so a later reconnect
/// of the same id starts fresh.
pub fn removeDevice(device_id: i32) void {
    table.mutex.lock();
    defer table.mutex.unlock();
    if (table.find(device_id)) |d| d.* = .{};
}

// ── Event ingestion (called from the input listener) ─────────────────────────

/// Apply a forwarded KEY event. Dropped unless `device_id` is connected.
pub fn applyKey(device_id: i32, keycode: i32, down: bool) void {
    const btn = keycodeToButton(keycode) orelse return;
    table.mutex.lock();
    defer table.mutex.unlock();
    if (table.find(device_id)) |d| {
        if (btn < MAX_BUTTONS) {
            d.key_down[btn] = down;
            d.recompute();
        }
    }
}

/// Apply a forwarded MOTION (axis snapshot) event. `axes` is indexed by FA_*.
/// Dropped unless `device_id` is connected.
pub fn applyMotion(device_id: i32, axes: [FORWARDED_AXIS_COUNT]f32) void {
    table.mutex.lock();
    defer table.mutex.unlock();
    if (table.find(device_id)) |d| {
        d.forwarded_axis = axes;
        d.observeTriggerRouting();
        d.recompute();
    }
}

// ── State queries (called by the source, on the game thread) ────────────────

pub fn connected(device_id: u32) bool {
    table.mutex.lock();
    defer table.mutex.unlock();
    return table.find(@bitCast(device_id)) != null;
}

pub fn buttonDown(device_id: u32, button: u32) bool {
    if (button >= MAX_BUTTONS) return false;
    table.mutex.lock();
    defer table.mutex.unlock();
    const d = table.find(@bitCast(device_id)) orelse return false;
    return d.buttons_down[button];
}

pub fn axisValue(device_id: u32, axis: u32) f32 {
    if (axis >= MAX_AXES) return 0;
    table.mutex.lock();
    defer table.mutex.unlock();
    const d = table.find(@bitCast(device_id)) orelse return 0;
    const fi = axisToForwardedIndex(axis, d.effectiveQuirk()) orelse return 0;
    return d.forwarded_axis[fi];
}

/// One frame of canonical state for a device: what the source copies in
/// `update()`.
pub const Snapshot = struct {
    buttons: [MAX_BUTTONS]bool = @splat(false),
    axes: [MAX_AXES]f32 = @splat(0),
};

/// The canonical buttons and axes of `device_id` for this frame, honoring
/// its quirk and the observed trigger routing. A button that went down since
/// the last call reads down even if it was already released; that includes
/// an analog trigger pulled past `mapping.TRIGGER_BUTTON_THRESHOLD` (see
/// `Device.recompute`). Idle when the device has no record. Clears the
/// press latch, so call it once per device per frame.
pub fn snapshot(device_id: u32) Snapshot {
    table.mutex.lock();
    defer table.mutex.unlock();
    var out: Snapshot = .{};
    const d = table.find(@bitCast(device_id)) orelse return out;
    for (&out.buttons, d.buttons_down, d.pressed_latch) |*b, down, latched| b.* = down or latched;
    d.pressed_latch = @splat(false);
    const q = d.effectiveQuirk();
    for (&out.axes, 0..) |*v, axis| {
        const fi = axisToForwardedIndex(@intCast(axis), q) orelse continue;
        v.* = d.forwarded_axis[fi];
    }
    return out;
}

/// Forget every device. For `deinit` and tests.
pub fn reset() void {
    table.mutex.lock();
    defer table.mutex.unlock();
    table.devices = @splat(.{});
}

// ── Tests (host-runnable: pure mapping + quirk + state logic, no backend) ───

test "keycodeToButton maps face/dpad/shoulder/thumb/middle correctly" {
    try std.testing.expectEqual(@as(?u32, BTN_RIGHT_FACE_DOWN), keycodeToButton(AKEYCODE_BUTTON_A));
    try std.testing.expectEqual(@as(?u32, BTN_RIGHT_FACE_RIGHT), keycodeToButton(AKEYCODE_BUTTON_B));
    try std.testing.expectEqual(@as(?u32, BTN_RIGHT_FACE_LEFT), keycodeToButton(AKEYCODE_BUTTON_X));
    try std.testing.expectEqual(@as(?u32, BTN_RIGHT_FACE_UP), keycodeToButton(AKEYCODE_BUTTON_Y));
    try std.testing.expectEqual(@as(?u32, BTN_LEFT_FACE_UP), keycodeToButton(AKEYCODE_DPAD_UP));
    try std.testing.expectEqual(@as(?u32, BTN_LEFT_TRIGGER_1), keycodeToButton(AKEYCODE_BUTTON_L1));
    try std.testing.expectEqual(@as(?u32, BTN_RIGHT_TRIGGER_2), keycodeToButton(AKEYCODE_BUTTON_R2));
    try std.testing.expectEqual(@as(?u32, BTN_LEFT_THUMB), keycodeToButton(AKEYCODE_BUTTON_THUMBL));
    try std.testing.expectEqual(@as(?u32, BTN_MIDDLE_RIGHT), keycodeToButton(AKEYCODE_BUTTON_START));
    try std.testing.expectEqual(@as(?u32, BTN_MIDDLE), keycodeToButton(AKEYCODE_BUTTON_MODE));
}

test "keycodeToButton ignores non-canonical codes" {
    try std.testing.expectEqual(@as(?u32, null), keycodeToButton(98)); // BUTTON_C
    try std.testing.expectEqual(@as(?u32, null), keycodeToButton(101)); // BUTTON_Z
    try std.testing.expectEqual(@as(?u32, null), keycodeToButton(AKEYCODE_DPAD_CENTER));
    try std.testing.expectEqual(@as(?u32, null), keycodeToButton(0));
}

test "default quirk routes right stick to Z/RZ and triggers to L/RTRIGGER" {
    const q = Quirk{};
    try std.testing.expectEqual(@as(?u32, FA_Z), axisToForwardedIndex(AXIS_RIGHT_X, q));
    try std.testing.expectEqual(@as(?u32, FA_RZ), axisToForwardedIndex(AXIS_RIGHT_Y, q));
    try std.testing.expectEqual(@as(?u32, FA_X), axisToForwardedIndex(AXIS_LEFT_X, q));
    try std.testing.expectEqual(@as(?u32, FA_LTRIGGER), axisToForwardedIndex(AXIS_LEFT_TRIGGER, q));
    try std.testing.expectEqual(@as(?u32, FA_RTRIGGER), axisToForwardedIndex(AXIS_RIGHT_TRIGGER, q));
}

test "rx_ry quirk reroutes right stick" {
    const q = Quirk{ .right_stick = .rx_ry };
    try std.testing.expectEqual(@as(?u32, FA_RX), axisToForwardedIndex(AXIS_RIGHT_X, q));
    try std.testing.expectEqual(@as(?u32, FA_RY), axisToForwardedIndex(AXIS_RIGHT_Y, q));
}

test "gas_brake quirk maps triggers to GAS/BRAKE" {
    const q = Quirk{ .triggers = .gas_brake };
    try std.testing.expectEqual(@as(?u32, FA_BRAKE), axisToForwardedIndex(AXIS_LEFT_TRIGGER, q));
    try std.testing.expectEqual(@as(?u32, FA_GAS), axisToForwardedIndex(AXIS_RIGHT_TRIGGER, q));
}

test "quirkForName matches known families and defaults otherwise" {
    try std.testing.expectEqual(TriggerSource.gas_brake, quirkForName("Sony DualSense Wireless Controller").triggers);
    try std.testing.expectEqual(RightStickSource.rx_ry, quirkForName("Generic USB Gamepad").right_stick);
    try std.testing.expectEqual(TriggerSource.ltrigger_rtrigger, quirkForName("Nintendo Switch Pro Controller").triggers);
    try std.testing.expectEqual(RightStickSource.z_rz, quirkForName("8BitDo SN30 Pro").right_stick);
    // Unknown → defaults.
    const def = quirkForName("Totally Unknown Pad");
    try std.testing.expectEqual(RightStickSource.z_rz, def.right_stick);
    try std.testing.expectEqual(TriggerSource.ltrigger_rtrigger, def.triggers);
}

test "state: key apply, query, edge detection, and removal" {
    // Isolate from any other test touching the module-global table.
    table = .{};
    const id: i32 = 42;
    const uid: u32 = @bitCast(id);

    try std.testing.expect(!connected(uid));
    setDeviceQuirkByName(id, "Pad"); // connect
    try std.testing.expect(connected(uid));
    applyKey(id, AKEYCODE_BUTTON_A, true);
    try std.testing.expect(buttonDown(uid, BTN_RIGHT_FACE_DOWN));

    try std.testing.expect(snapshot(uid).buttons[BTN_RIGHT_FACE_DOWN]);

    applyKey(id, AKEYCODE_BUTTON_A, false);
    try std.testing.expect(!buttonDown(uid, BTN_RIGHT_FACE_DOWN));

    removeDevice(id);
    try std.testing.expect(!connected(uid));
}

test "state: axis snapshot honors the device quirk" {
    table = .{};
    const id: i32 = 7;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Generic USB Gamepad"); // rx_ry

    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_RX] = 0.5;
    axes[FA_RY] = -0.25;
    axes[FA_Z] = 0.9; // would be right-X under default quirk; must be ignored here
    applyMotion(id, axes);

    try std.testing.expectEqual(@as(f32, 0.5), axisValue(uid, AXIS_RIGHT_X));
    try std.testing.expectEqual(@as(f32, -0.25), axisValue(uid, AXIS_RIGHT_Y));
}

test "state: adaptive trigger routing latches GAS/BRAKE over the name quirk" {
    // Reproduces #314: an "Xbox Wireless Controller" whose name quirk defaults
    // to LTRIGGER/RTRIGGER but which actually reports triggers on GAS/BRAKE.
    table = .{};
    const id: i32 = 10;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Xbox Wireless Controller"); // → triggers .ltrigger_rtrigger

    // Before any input, reads fall back to the quirk axes (LTRIGGER/RTRIGGER),
    // which are idle — so triggers read 0 (the buggy pre-fix behaviour).
    try std.testing.expectEqual(@as(f32, 0), axisValue(uid, AXIS_LEFT_TRIGGER));

    // A motion event carries the real triggers on GAS (R2) / BRAKE (L2).
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_BRAKE] = 1.0; // left trigger fully pulled
    axes[FA_GAS] = 0.8; // right trigger pulled
    applyMotion(id, axes);

    // The state module observes the GAS/BRAKE signal and latches gas_brake, so
    // the engine-facing trigger reads now resolve to the correct axes.
    try std.testing.expectEqual(@as(f32, 1.0), axisValue(uid, AXIS_LEFT_TRIGGER));
    try std.testing.expectEqual(@as(f32, 0.8), axisValue(uid, AXIS_RIGHT_TRIGGER));

    // Latch is sticky: a later frame where GAS/BRAKE return to rest keeps the
    // routing (so a released trigger reads 0 from GAS/BRAKE, not the quirk axis).
    var rest: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    rest[FA_LTRIGGER] = 0.3; // stray reading on the quirk axis must NOT leak through
    applyMotion(id, rest);
    try std.testing.expectEqual(@as(f32, 0), axisValue(uid, AXIS_LEFT_TRIGGER));
}

test "state: a partial GAS/BRAKE pull reads before the latch (#30)" {
    table = .{};
    const id: i32 = 12;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Xbox Wireless Controller"); // → triggers .ltrigger_rtrigger

    // A light brake (0.4), below the 0.5 latch threshold: it reads now.
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_BRAKE] = 0.4;
    applyMotion(id, axes);
    try std.testing.expectEqual(@as(f32, 0.4), axisValue(uid, AXIS_LEFT_TRIGGER));
    try std.testing.expectEqual(@as(f32, 0), axisValue(uid, AXIS_RIGHT_TRIGGER));
    try std.testing.expectEqual(@as(f32, 0.4), snapshot(uid).axes[AXIS_LEFT_TRIGGER]);
    // Provisional only: nothing latched yet.
    try std.testing.expect(table.find(id).?.trigger_override == null);

    // Released: both pairs at rest read 0 either way.
    applyMotion(id, @splat(0));
    try std.testing.expectEqual(@as(f32, 0), axisValue(uid, AXIS_LEFT_TRIGGER));

    // A full pull still latches, as before.
    axes[FA_BRAKE] = 0.9;
    applyMotion(id, axes);
    try std.testing.expectEqual(TriggerSource.gas_brake, table.find(id).?.trigger_override.?);
}

test "state: resting noise on GAS/BRAKE does not move the triggers off the default (#30)" {
    table = .{};
    const id: i32 = 13;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad");
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_GAS] = 0.03; // within the rest deadzone
    axes[FA_RTRIGGER] = 0.02;
    applyMotion(id, axes);
    try std.testing.expectEqual(@as(f32, 0.02), axisValue(uid, AXIS_RIGHT_TRIGGER));
}

test "state: input on LTRIGGER/RTRIGGER keeps the default pair before the latch (#30)" {
    table = .{};
    const id: i32 = 14;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad");
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_LTRIGGER] = 0.3; // a partial pull on the default pair
    axes[FA_BRAKE] = 0.4; // and something on BRAKE
    applyMotion(id, axes);
    try std.testing.expectEqual(@as(f32, 0.3), axisValue(uid, AXIS_LEFT_TRIGGER));
}

test "state: explicit trigger quirks ignore the provisional GAS/BRAKE read (#30)" {
    table = .{};
    const id: i32 = 15;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad");
    table.find(id).?.quirk = .{ .right_stick = .rx_ry, .triggers = .z_rz };
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_Z] = 0.2; // the real left trigger
    axes[FA_BRAKE] = 0.4; // must not take over
    applyMotion(id, axes);
    try std.testing.expectEqual(@as(f32, 0.2), axisValue(uid, AXIS_LEFT_TRIGGER));
}

test "state: trigger routing stays on the quirk when LTRIGGER/RTRIGGER are real" {
    table = .{};
    const id: i32 = 11;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad"); // connect
    // Default quirk (unknown name) → ltrigger_rtrigger.
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_LTRIGGER] = 0.9;
    axes[FA_RTRIGGER] = 0.7;
    applyMotion(id, axes);
    try std.testing.expectEqual(@as(f32, 0.9), axisValue(uid, AXIS_LEFT_TRIGGER));
    try std.testing.expectEqual(@as(f32, 0.7), axisValue(uid, AXIS_RIGHT_TRIGGER));
}

test "state: explicit gas_brake quirk is never auto-overridden by stray LTRIGGER" {
    // DualSense → explicit gas_brake. A stray reading on LTRIGGER/RTRIGGER must
    // NOT flip it to ltrigger_rtrigger (the real triggers live on GAS/BRAKE).
    table = .{};
    const ds: i32 = 20;
    const ds_uid: u32 = @bitCast(ds);
    setDeviceQuirkByName(ds, "Sony DualSense Wireless Controller"); // gas_brake
    var stray: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    stray[FA_LTRIGGER] = 1.0; // stray/garbage on the unused axis
    stray[FA_BRAKE] = 0.6; // the real left trigger
    applyMotion(ds, stray);
    // Reads still resolve via gas_brake → left trigger from BRAKE, not LTRIGGER.
    try std.testing.expectEqual(@as(f32, 0.6), axisValue(ds_uid, AXIS_LEFT_TRIGGER));

    // An explicit z_rz trigger quirk is also never auto-flipped.
    const zt: i32 = 21;
    const zt_uid: u32 = @bitCast(zt);
    setDeviceQuirkByName(zt, "Pad");
    table.find(zt).?.quirk = .{ .right_stick = .rx_ry, .triggers = .z_rz };
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_LTRIGGER] = 1.0; // stray on LTRIGGER must not override z_rz
    axes[FA_Z] = 0.4; // real left trigger on Z
    applyMotion(zt, axes);
    try std.testing.expectEqual(@as(f32, 0.4), axisValue(zt_uid, AXIS_LEFT_TRIGGER));
}

test "state: Switch Pro / 8BitDo right stick does not read as triggers" {
    table = .{};
    const names = [_][]const u8{ "Nintendo Switch Pro Controller", "8BitDo SN30 Pro" };
    for (names, 0..) |name, i| {
        const id: i32 = 30 + @as(i32, @intCast(i));
        const uid: u32 = @bitCast(id);
        setDeviceQuirkByName(id, name);
        // Right stick fully right and down (Z/RZ), triggers untouched.
        var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
        axes[FA_Z] = 1.0;
        axes[FA_RZ] = 1.0;
        applyMotion(id, axes);
        try std.testing.expectEqual(@as(f32, 1.0), axisValue(uid, AXIS_RIGHT_X));
        try std.testing.expectEqual(@as(f32, 1.0), axisValue(uid, AXIS_RIGHT_Y));
        try std.testing.expectEqual(@as(f32, 0), axisValue(uid, AXIS_LEFT_TRIGGER));
        try std.testing.expectEqual(@as(f32, 0), axisValue(uid, AXIS_RIGHT_TRIGGER));
        const snap = snapshot(uid);
        try std.testing.expect(!snap.buttons[BTN_LEFT_TRIGGER_2]);
        try std.testing.expect(!snap.buttons[BTN_RIGHT_TRIGGER_2]);
    }
}

test "state: hat axis synthesizes dpad buttons" {
    table = .{};
    const id: i32 = 9;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad"); // connect

    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    // Hat pushed up-left (X = -1, Y = -1).
    axes[FA_HAT_X] = -1;
    axes[FA_HAT_Y] = -1;
    applyMotion(id, axes);
    try std.testing.expect(buttonDown(uid, BTN_LEFT_FACE_LEFT));
    try std.testing.expect(buttonDown(uid, BTN_LEFT_FACE_UP));
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_RIGHT));
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_DOWN));
    try std.testing.expect(snapshot(uid).buttons[BTN_LEFT_FACE_UP]);

    // Hat pushed down-right.
    axes[FA_HAT_X] = 1;
    axes[FA_HAT_Y] = 1;
    applyMotion(id, axes);
    try std.testing.expect(buttonDown(uid, BTN_LEFT_FACE_RIGHT));
    try std.testing.expect(buttonDown(uid, BTN_LEFT_FACE_DOWN));
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_LEFT));

    // Hat centered → all dpad released.
    axes[FA_HAT_X] = 0;
    axes[FA_HAT_Y] = 0;
    applyMotion(id, axes);
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_LEFT));
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_RIGHT));
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_UP));
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_DOWN));
}

test "state: hat motion does not clobber a keycode dpad press (and vice-versa)" {
    table = .{};
    const id: i32 = 3;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad"); // connect

    // Dpad-up via keycode (pads that report dpad as AKEYCODE_DPAD_*).
    applyKey(id, AKEYCODE_DPAD_UP, true);
    try std.testing.expect(buttonDown(uid, BTN_LEFT_FACE_UP));

    // A centered-hat motion event (e.g. a stick wiggle) must NOT clear it.
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_X] = 0.7; // left stick moved; hat stays centered
    applyMotion(id, axes);
    try std.testing.expect(buttonDown(uid, BTN_LEFT_FACE_UP));

    // Releasing the key clears it.
    applyKey(id, AKEYCODE_DPAD_UP, false);
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_FACE_UP));
}

test "out-of-range button/axis queries are safe" {
    table = .{};
    try std.testing.expect(!buttonDown(1, 999));
    try std.testing.expectEqual(@as(f32, 0), axisValue(1, 999));
}

test "snapshot: a press released before the frame still reads down once" {
    table = .{};
    const id: i32 = 5;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad"); // connect
    applyKey(id, AKEYCODE_BUTTON_A, true);
    applyKey(id, AKEYCODE_BUTTON_A, false);
    try std.testing.expect(!buttonDown(uid, BTN_RIGHT_FACE_DOWN));
    try std.testing.expect(snapshot(uid).buttons[BTN_RIGHT_FACE_DOWN]); // latched
    try std.testing.expect(!snapshot(uid).buttons[BTN_RIGHT_FACE_DOWN]); // latch cleared

    // Held across frames: down in every snapshot.
    applyKey(id, AKEYCODE_BUTTON_A, true);
    try std.testing.expect(snapshot(uid).buttons[BTN_RIGHT_FACE_DOWN]);
    try std.testing.expect(snapshot(uid).buttons[BTN_RIGHT_FACE_DOWN]);
}

test "snapshot: canonical axes and the trigger_2 threshold" {
    table = .{};
    const id: i32 = 6;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad"); // connect
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_X] = -1;
    axes[FA_Y] = 0.5;
    axes[FA_Z] = 0.25;
    axes[FA_RZ] = -0.25;
    axes[FA_LTRIGGER] = 0.75;
    axes[FA_RTRIGGER] = 0.25;
    applyMotion(id, axes);
    const snap = snapshot(uid);
    try std.testing.expectEqual(@as(f32, -1), snap.axes[AXIS_LEFT_X]);
    try std.testing.expectEqual(@as(f32, 0.5), snap.axes[AXIS_LEFT_Y]);
    try std.testing.expectEqual(@as(f32, 0.25), snap.axes[AXIS_RIGHT_X]);
    try std.testing.expectEqual(@as(f32, -0.25), snap.axes[AXIS_RIGHT_Y]);
    try std.testing.expectEqual(@as(f32, 0.75), snap.axes[AXIS_LEFT_TRIGGER]);
    try std.testing.expect(snap.buttons[BTN_LEFT_TRIGGER_2]);
    try std.testing.expect(!snap.buttons[BTN_RIGHT_TRIGGER_2]);

    // Unknown devices read idle.
    const idle = snapshot(99);
    for (idle.buttons) |b| try std.testing.expect(!b);
    for (idle.axes) |v| try std.testing.expectEqual(@as(f32, 0), v);
}

test "snapshot: an analog trigger pulled and released between snapshots is a press" {
    table = .{};
    const id: i32 = 7;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad"); // connect
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_RTRIGGER] = 0.9; // past the threshold…
    applyMotion(id, axes);
    axes[FA_RTRIGGER] = 0; // …and back before the next snapshot
    applyMotion(id, axes);
    const snap = snapshot(uid);
    try std.testing.expect(snap.buttons[BTN_RIGHT_TRIGGER_2]);
    try std.testing.expectEqual(@as(f32, 0), snap.axes[AXIS_RIGHT_TRIGGER]);
    try std.testing.expect(!snapshot(uid).buttons[BTN_RIGHT_TRIGGER_2]);

    // Analog and digital L2 are OR-ed: releasing one keeps the other down.
    applyKey(id, AKEYCODE_BUTTON_L2, true);
    axes[FA_LTRIGGER] = 1;
    applyMotion(id, axes);
    applyKey(id, AKEYCODE_BUTTON_L2, false);
    try std.testing.expect(buttonDown(uid, BTN_LEFT_TRIGGER_2));
    axes[FA_LTRIGGER] = 0;
    applyMotion(id, axes);
    try std.testing.expect(!buttonDown(uid, BTN_LEFT_TRIGGER_2));
}

test "reset forgets every device" {
    table = .{};
    setDeviceQuirkByName(1, "Pad");
    reset();
    try std.testing.expect(!connected(1));
}

test "input never allocates: a late event after removal leaves no record" {
    table = .{};
    const id: i32 = 12;
    const uid: u32 = @bitCast(id);
    setDeviceQuirkByName(id, "Pad");
    applyKey(id, AKEYCODE_BUTTON_A, true);
    removeDevice(id);
    // Android's trailing key-up and motion after the removal callback.
    applyKey(id, AKEYCODE_BUTTON_A, false);
    var axes: [FORWARDED_AXIS_COUNT]f32 = @splat(0);
    axes[FA_X] = 0.5;
    applyMotion(id, axes);
    try std.testing.expect(!connected(uid));
}

test "input never allocates: unknown ids cannot fill the table" {
    table = .{};
    // Input from MAX_DEVICES + 1 ids nobody connected (gone pads, a pad the
    // registry had no room for)…
    var i: i32 = 0;
    while (i < MAX_DEVICES + 1) : (i += 1) {
        applyKey(1000 + i, AKEYCODE_BUTTON_A, true);
        try std.testing.expect(!connected(@bitCast(1000 + i)));
    }
    // …and a pad that connects afterwards still gets a record and reads input.
    setDeviceQuirkByName(7, "Pad");
    applyKey(7, AKEYCODE_BUTTON_A, true);
    try std.testing.expect(buttonDown(7, BTN_RIGHT_FACE_DOWN));
}
