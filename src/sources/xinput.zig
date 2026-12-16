//! Windows gamepad source: XInput (labelle-toolkit/labelle-gamepad#7).
//!
//! Covers Xbox-protocol pads: Xbox 360, Xbox One / Series (USB, Bluetooth or
//! the wireless adapter), and anything that presents itself as XInput.
//! PlayStation and Switch pads use the SDL2 source (#6), as decided in the
//! Epic (labelle-toolkit/labelle-gamepad#1, Q1).
//!
//! ## How it works
//!
//! * **No link-time dependency.** `init()` loads the XInput DLL at runtime
//!   from System32 (`LoadLibraryExW` with `LOAD_LIBRARY_SEARCH_SYSTEM32`,
//!   so a DLL dropped next to the game is never picked up). It tries
//!   `xinput1_4.dll` (Windows 8+), then `xinput1_3.dll` (DirectX runtime),
//!   then `xinput9_1_0.dll` (Vista+). With none, the source reads idle and
//!   logs one warning.
//! * **Four fixed slots.** XInput numbers pads 0..3; the slot is the XInput
//!   user index, so a pad keeps its slot while it stays connected.
//! * **Hotplug by polling.** XInput has no events. Each refresh calls
//!   `XInputGetState` on every connected slot, and on each empty slot at most
//!   once per `EMPTY_SLOT_PROBE_INTERVAL_NS`: probing an empty slot is
//!   known to be slow (it can take milliseconds), so it is throttled, while
//!   a disconnect is still seen on the next frame. `pollEvents` turns the
//!   connected/disconnected transitions into `GamepadEvent`s, upholding the
//!   edge-ack invariant (`types.GamepadEvent`): a slot's reported state
//!   advances only when its event was written to `out`.
//! * **State.** Same model as the other sources: canonical engine numbering
//!   (`mapping.zig`), per-frame snapshot-and-edge buttons, sticks in [-1, 1]
//!   with +Y down (the evdev and SDL convention; XInput's Y points up, so it
//!   is negated), triggers in [0, 1], and a trigger past
//!   `TRIGGER_BUTTON_THRESHOLD` also reads as its `*_trigger_2` button. No
//!   dead zone is applied, like the other sources. The Guide button is not
//!   in the public XInput API, so `middle` never reads pressed.
//! * **Identity.** XInput gives no device name or vendor id: every pad is
//!   named "XInput controller", typed `.xbox`, with no `guid`.
//!
//! Everything runs on the caller's thread. On other targets the file still
//! compiles (the DLL loading is Windows-only) so its logic is unit-tested on
//! every host against a fake `XInputGetState`.

const builtin = @import("builtin");
const std = @import("std");

const types = @import("../types.zig");
const mapping = @import("../mapping.zig");
const GamepadEvent = types.GamepadEvent;
const GamepadDescription = types.GamepadDescription;
const Button = types.Button;
const Axis = types.Axis;

const is_windows = builtin.target.os.tag == .windows;

pub const name = "xinput";

/// XInput's fixed number of user slots (`XUSER_MAX_COUNT`).
pub const MAX_PADS: u32 = 4;

/// How often an empty slot is probed for a newly connected pad.
pub const EMPTY_SLOT_PROBE_INTERVAL_NS: i128 = 1 * std.time.ns_per_s;

/// Name reported for every pad (XInput exposes none).
pub const PAD_NAME = "XInput controller";

const MAX_CANONICAL_BUTTON = mapping.MAX_CANONICAL_BUTTON;
const AXIS_COUNT = mapping.AXIS_COUNT;

// ── XInput ABI (xinput.h) ──────────────────────────────────────────────

pub const XINPUT_GAMEPAD = extern struct {
    wButtons: u16 = 0,
    bLeftTrigger: u8 = 0,
    bRightTrigger: u8 = 0,
    sThumbLX: i16 = 0,
    sThumbLY: i16 = 0,
    sThumbRX: i16 = 0,
    sThumbRY: i16 = 0,
};

pub const XINPUT_STATE = extern struct {
    dwPacketNumber: u32 = 0,
    Gamepad: XINPUT_GAMEPAD = .{},
};

const ERROR_SUCCESS: u32 = 0;

pub const XINPUT_GAMEPAD_DPAD_UP: u16 = 0x0001;
pub const XINPUT_GAMEPAD_DPAD_DOWN: u16 = 0x0002;
pub const XINPUT_GAMEPAD_DPAD_LEFT: u16 = 0x0004;
pub const XINPUT_GAMEPAD_DPAD_RIGHT: u16 = 0x0008;
pub const XINPUT_GAMEPAD_START: u16 = 0x0010;
pub const XINPUT_GAMEPAD_BACK: u16 = 0x0020;
pub const XINPUT_GAMEPAD_LEFT_THUMB: u16 = 0x0040;
pub const XINPUT_GAMEPAD_RIGHT_THUMB: u16 = 0x0080;
pub const XINPUT_GAMEPAD_LEFT_SHOULDER: u16 = 0x0100;
pub const XINPUT_GAMEPAD_RIGHT_SHOULDER: u16 = 0x0200;
pub const XINPUT_GAMEPAD_A: u16 = 0x1000;
pub const XINPUT_GAMEPAD_B: u16 = 0x2000;
pub const XINPUT_GAMEPAD_X: u16 = 0x4000;
pub const XINPUT_GAMEPAD_Y: u16 = 0x8000;

/// `DWORD XInputGetState(DWORD dwUserIndex, XINPUT_STATE *pState)`.
pub const GetStateFn = *const fn (user_index: u32, state: *XINPUT_STATE) callconv(if (is_windows) .winapi else .c) u32;

/// XInput button bit → canonical button. Positions are geographic: A is the
/// bottom face button, so it is `right_face_down`.
const button_map = [_]struct { bit: u16, button: Button }{
    .{ .bit = XINPUT_GAMEPAD_DPAD_UP, .button = .left_face_up },
    .{ .bit = XINPUT_GAMEPAD_DPAD_RIGHT, .button = .left_face_right },
    .{ .bit = XINPUT_GAMEPAD_DPAD_DOWN, .button = .left_face_down },
    .{ .bit = XINPUT_GAMEPAD_DPAD_LEFT, .button = .left_face_left },
    .{ .bit = XINPUT_GAMEPAD_Y, .button = .right_face_up },
    .{ .bit = XINPUT_GAMEPAD_B, .button = .right_face_right },
    .{ .bit = XINPUT_GAMEPAD_A, .button = .right_face_down },
    .{ .bit = XINPUT_GAMEPAD_X, .button = .right_face_left },
    .{ .bit = XINPUT_GAMEPAD_LEFT_SHOULDER, .button = .left_trigger_1 },
    .{ .bit = XINPUT_GAMEPAD_RIGHT_SHOULDER, .button = .right_trigger_1 },
    .{ .bit = XINPUT_GAMEPAD_BACK, .button = .middle_left },
    .{ .bit = XINPUT_GAMEPAD_START, .button = .middle_right },
    .{ .bit = XINPUT_GAMEPAD_LEFT_THUMB, .button = .left_thumb },
    .{ .bit = XINPUT_GAMEPAD_RIGHT_THUMB, .button = .right_thumb },
};

/// Canonical buttons held in `pad`, triggers included.
fn buttonsFrom(pad: XINPUT_GAMEPAD) [MAX_CANONICAL_BUTTON + 1]bool {
    var out: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false);
    for (button_map) |m| {
        if (pad.wButtons & m.bit != 0) out[mapping.buttonCode(m.button)] = true;
    }
    if (triggerValue(pad.bLeftTrigger) >= mapping.TRIGGER_BUTTON_THRESHOLD)
        out[mapping.buttonCode(.left_trigger_2)] = true;
    if (triggerValue(pad.bRightTrigger) >= mapping.TRIGGER_BUTTON_THRESHOLD)
        out[mapping.buttonCode(.right_trigger_2)] = true;
    return out;
}

/// A stick sample in [-1, 1]. -32768 clamps to -1 so both ends match.
fn stickValue(raw: i16) f32 {
    const v: f32 = @as(f32, @floatFromInt(raw)) / 32767.0;
    return std.math.clamp(v, -1.0, 1.0);
}

/// A trigger sample in [0, 1].
fn triggerValue(raw: u8) f32 {
    return @as(f32, @floatFromInt(raw)) / 255.0;
}

/// Canonical axes for `pad`. Y is negated: XInput's +Y is up, the
/// canonical +Y is down.
fn axesFrom(pad: XINPUT_GAMEPAD) [AXIS_COUNT]f32 {
    var out: [AXIS_COUNT]f32 = @splat(0);
    out[mapping.axisCode(.left_x)] = stickValue(pad.sThumbLX);
    out[mapping.axisCode(.left_y)] = -stickValue(pad.sThumbLY);
    out[mapping.axisCode(.right_x)] = stickValue(pad.sThumbRX);
    out[mapping.axisCode(.right_y)] = -stickValue(pad.sThumbRY);
    out[mapping.axisCode(.left_trigger)] = triggerValue(pad.bLeftTrigger);
    out[mapping.axisCode(.right_trigger)] = triggerValue(pad.bRightTrigger);
    return out;
}

// ── Runtime loading (Windows) ──────────────────────────────────────────

const win = struct {
    const HMODULE = *opaque {};
    const LOAD_LIBRARY_SEARCH_SYSTEM32: u32 = 0x00000800;
    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?HMODULE;
    extern "kernel32" fn GetProcAddress(module: HMODULE, proc: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn FreeLibrary(module: HMODULE) callconv(.winapi) i32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
};

/// DLLs tried in order. All export `XInputGetState`.
const dll_names = [_][:0]const u16{
    std.unicode.utf8ToUtf16LeStringLiteral("xinput1_4.dll"),
    std.unicode.utf8ToUtf16LeStringLiteral("xinput1_3.dll"),
    std.unicode.utf8ToUtf16LeStringLiteral("xinput9_1_0.dll"),
};

const Loaded = struct { get_state: GetStateFn, module: ?*anyopaque };

fn loadXInput() ?Loaded {
    if (comptime !is_windows) return null;
    for (dll_names) |dll| {
        const module = win.LoadLibraryExW(dll.ptr, null, win.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse continue;
        if (win.GetProcAddress(module, "XInputGetState")) |p| {
            return .{ .get_state = @ptrCast(@alignCast(p)), .module = module };
        }
        _ = win.FreeLibrary(module);
    }
    return null;
}

fn unloadXInput(module: ?*anyopaque) void {
    if (comptime !is_windows) return;
    if (module) |m| _ = win.FreeLibrary(@ptrCast(m));
}

fn systemNowNs() i128 {
    if (comptime is_windows) return @as(i128, win.GetTickCount64()) * std.time.ns_per_ms;
    return 0;
}

// ── State ──────────────────────────────────────────────────────────────

const Pad = struct {
    /// Live: the last `XInputGetState` for this slot succeeded.
    connected: bool = false,
    /// What `pollEvents` last delivered for this slot (edge-ack state).
    reported: bool = false,
    /// Live transitions not delivered yet: 0, 1 or 2 (a connect then a
    /// disconnect, or the reverse, while `out` had no room). Always
    /// `reported` toggled `pending` times equals `connected`; past 2 a full
    /// cycle is folded away (2 is kept for an even count, 1 for an odd one).
    pending: u8 = 0,
    /// Latest raw sample; zero while disconnected.
    raw: XINPUT_GAMEPAD = .{},
    /// Earliest time an empty slot is probed again.
    next_probe_ns: i128 = 0,
    prev_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    cur_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    axes: [AXIS_COUNT]f32 = @splat(0),
};

var pads: [MAX_PADS]Pad = @splat(.{});
var get_state: ?GetStateFn = null;
var dll_module: ?*anyopaque = null;
var now_fn: *const fn () i128 = &systemNowNs;
var initialized: bool = false;

pub fn init() void {
    if (initialized) return;
    initialized = true;
    if (get_state != null) return; // a test installed a fake
    const loaded = loadXInput() orelse {
        if (comptime is_windows)
            std.log.scoped(.gamepad).warn("no XInput DLL found in System32; Windows gamepads disabled", .{});
        return;
    };
    get_state = loaded.get_state;
    dll_module = loaded.module;
}

pub fn deinit() void {
    unloadXInput(dll_module);
    dll_module = null;
    get_state = null;
    pads = @splat(.{});
    now_fn = &systemNowNs;
    initialized = false;
    polled_since_update = false;
}

/// Sample every connected slot and probe the empty slots that are due.
/// Updates `connected` and `raw` only; `update()` derives the state.
fn refresh() void {
    const gs = get_state orelse return;
    const now = now_fn();
    for (&pads, 0..) |*p, i| {
        if (!p.connected and now < p.next_probe_ns) continue;
        var st: XINPUT_STATE = .{};
        const ok = gs(@intCast(i), &st) == ERROR_SUCCESS;
        if (ok != p.connected) {
            p.connected = ok;
            p.pending = if (p.pending == 2) 1 else p.pending + 1;
        }
        if (ok) {
            p.raw = st.Gamepad;
        } else {
            p.raw = .{};
            p.next_probe_ns = now + EMPTY_SLOT_PROBE_INTERVAL_NS;
        }
    }
}

/// True from a `pollEvents` until the next `update`, which then reuses
/// that refresh instead of pumping again (#26).
var polled_since_update: bool = false;

/// Drain hotplug edges: every undelivered transition of every slot, in
/// order. A slot's delivered state advances only when its event fits in
/// `out`, so an edge that doesn't fit re-fires next call; a pad that
/// connects and disconnects before the drain still yields both events.
pub fn pollEvents(out: []GamepadEvent) usize {
    if (!initialized) init();
    refresh();
    polled_since_update = true;
    var written: usize = 0;
    for (&pads, 0..) |*p, i| {
        while (p.pending > 0) : (p.pending -= 1) {
            if (written == out.len) return written;
            const slot: u32 = @intCast(i);
            const connecting = !p.reported;
            if (connecting) {
                var ev = GamepadEvent.connected(slot, PAD_NAME);
                ev.source_class = .gamepad;
                ev.type_hint = .xbox;
                out[written] = ev;
            } else {
                out[written] = GamepadEvent.disconnected(slot);
            }
            written += 1;
            p.reported = connecting;
        }
    }
    return written;
}

/// Snapshot of the connected pads. Samples the slots first (like the evdev
/// source), so it is current even before the first frame; the hotplug
/// edge-ack state (`reported`) is left to `pollEvents`.
pub fn describe(out: []GamepadDescription) usize {
    if (!initialized) init();
    refresh();
    var n: usize = 0;
    for (&pads, 0..) |*p, i| {
        if (n == out.len) break;
        if (!p.connected) continue;
        var d = GamepadDescription{
            .slot = @intCast(i),
            .connected = true,
            .source_class = .gamepad,
            .type_hint = .xbox,
        };
        d.setName(PAD_NAME);
        out[n] = d;
        n += 1;
    }
    return n;
}

/// Once per frame: rotate the edge snapshots, sample the pads, and derive
/// canonical buttons and axes. A pad reads idle until its connect has been
/// delivered by `pollEvents`: a pad first sampled here (its probe fell due
/// between `pollEvents` and `update`) is not known to the game yet, so its
/// held buttons wait, and read as press edges on the first frame after the
/// connect is delivered.
pub fn update() void {
    if (!initialized) init();
    for (&pads) |*p| p.prev_buttons = p.cur_buttons;
    // The driver drains `pollEvents` right before `update`, so one refresh
    // per frame is enough (#26): reuse it, and refresh here only when the
    // game calls `update` without a drain.
    if (!polled_since_update) refresh();
    polled_since_update = false;
    for (&pads) |*p| {
        const raw: XINPUT_GAMEPAD = if (live(p)) p.raw else .{};
        p.cur_buttons = buttonsFrom(raw);
        p.axes = axesFrom(raw);
    }
}

/// Connected now, and every edge of the slot delivered: a pad unplugged
/// and plugged back between two drains (a disconnect and a connect both
/// pending) reads idle until the game has received both.
fn live(p: *const Pad) bool {
    return p.connected and p.reported and p.pending == 0;
}

pub fn isAvailable(slot: u32) bool {
    if (slot >= MAX_PADS) return false;
    return live(&pads[slot]);
}

pub fn isButtonDown(slot: u32, button: u32) bool {
    if (slot >= MAX_PADS or button > MAX_CANONICAL_BUTTON) return false;
    const p = &pads[slot];
    return live(p) and p.cur_buttons[button];
}

pub fn isButtonPressed(slot: u32, button: u32) bool {
    if (slot >= MAX_PADS or button > MAX_CANONICAL_BUTTON) return false;
    const p = &pads[slot];
    return live(p) and p.cur_buttons[button] and !p.prev_buttons[button];
}

pub fn axisValue(slot: u32, axis: u32) f32 {
    if (slot >= MAX_PADS or axis >= AXIS_COUNT) return 0;
    const p = &pads[slot];
    return if (live(p)) p.axes[axis] else 0;
}

// ── Tests (every host, against a fake XInputGetState) ──────────────────

const testing = std.testing;

const Fake = struct {
    var present: [MAX_PADS]bool = @splat(false);
    var state: [MAX_PADS]XINPUT_GAMEPAD = @splat(.{});
    var calls: [MAX_PADS]u32 = @splat(0);
    var now: i128 = 0;

    fn getState(i: u32, out: *XINPUT_STATE) callconv(if (is_windows) .winapi else .c) u32 {
        calls[i] += 1;
        if (!present[i]) return 1167; // ERROR_DEVICE_NOT_CONNECTED
        out.* = .{ .dwPacketNumber = calls[i], .Gamepad = state[i] };
        return ERROR_SUCCESS;
    }
    fn clock() i128 {
        return now;
    }
    fn install() void {
        deinit();
        present = @splat(false);
        state = @splat(.{});
        calls = @splat(0);
        now = 0;
        get_state = &getState;
        now_fn = &clock;
        init();
    }
};

/// Deliver pending hotplug edges, as the driver does before `update()`.
fn drain() usize {
    var evs: [8]GamepadEvent = undefined;
    return pollEvents(&evs);
}

fn btn(b: Button) u32 {
    return mapping.buttonCode(b);
}

fn ax(a: Axis) u32 {
    return mapping.axisCode(a);
}

test "xinput: a drain then an update sample each pad once per frame (#26)" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isAvailable(0));

    // A frame as the driver runs it: one pollEvents, then update.
    Fake.state[0].wButtons = XINPUT_GAMEPAD_A;
    const before = Fake.calls[0];
    try testing.expectEqual(@as(usize, 0), drain());
    update();
    try testing.expectEqual(before + 1, Fake.calls[0]);
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));

    // An update with no drain before it still samples.
    update();
    try testing.expectEqual(before + 2, Fake.calls[0]);
}

test "xinput: every button bit maps to its canonical button" {
    for (button_map) |m| {
        const held = buttonsFrom(.{ .wButtons = m.bit });
        for (held, 0..) |down, code| {
            try testing.expectEqual(code == mapping.buttonCode(m.button), down);
        }
    }
    // A is the bottom face button, Y the top one.
    try testing.expect(buttonsFrom(.{ .wButtons = XINPUT_GAMEPAD_A })[btn(.right_face_down)]);
    try testing.expect(buttonsFrom(.{ .wButtons = XINPUT_GAMEPAD_Y })[btn(.right_face_up)]);
    try testing.expect(!buttonsFrom(.{ .wButtons = 0xffff })[btn(.middle)]);
}

test "xinput: sticks in [-1, 1] with +Y down, triggers in [0, 1]" {
    const a = axesFrom(.{ .sThumbLX = 32767, .sThumbLY = 32767, .sThumbRX = -32768, .sThumbRY = -32768, .bLeftTrigger = 255, .bRightTrigger = 0 });
    try testing.expectEqual(@as(f32, 1), a[ax(.left_x)]);
    try testing.expectEqual(@as(f32, -1), a[ax(.left_y)]); // stick pushed up
    try testing.expectEqual(@as(f32, -1), a[ax(.right_x)]);
    try testing.expectEqual(@as(f32, 1), a[ax(.right_y)]); // stick pulled down
    try testing.expectEqual(@as(f32, 1), a[ax(.left_trigger)]);
    try testing.expectEqual(@as(f32, 0), a[ax(.right_trigger)]);
    const centered = axesFrom(.{});
    for (centered) |v| try testing.expectEqual(@as(f32, 0), v);
}

test "xinput: a trigger past the threshold also reads as its button" {
    try testing.expect(buttonsFrom(.{ .bLeftTrigger = 200 })[btn(.left_trigger_2)]);
    try testing.expect(!buttonsFrom(.{ .bLeftTrigger = 100 })[btn(.left_trigger_2)]);
    try testing.expect(buttonsFrom(.{ .bRightTrigger = 255 })[btn(.right_trigger_2)]);
}

test "xinput: connect and disconnect become events, with edge-ack" {
    Fake.install();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    Fake.present[2] = true;
    Fake.now += EMPTY_SLOT_PROBE_INTERVAL_NS; // let the empty slots be probed
    // No room: the edge is not lost, it re-fires on the next drain.
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(u32, 2), evs[0].slot);
    try testing.expectEqualStrings(PAD_NAME, evs[0].nameSlice());
    try testing.expectEqual(types.TypeHint.xbox, evs[0].type_hint);
    try testing.expectEqual(types.SourceClass.gamepad, evs[0].source_class);
    try testing.expect(isAvailable(2));
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs)); // delivered once

    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs));
    try testing.expectEqual(@as(u32, 2), descs[0].slot);

    // A disconnect is seen at once, with no throttle.
    Fake.present[2] = false;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(u32, 2), evs[0].slot);
    try testing.expect(!isAvailable(2));
    try testing.expectEqual(@as(usize, 0), describe(&descs));
}

test "xinput: describe is current before the first frame and keeps hotplug edges" {
    Fake.install();
    defer deinit();

    Fake.present[3] = true;
    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs)); // no frame yet
    try testing.expectEqual(@as(u32, 3), descs[0].slot);

    // The connect edge describe saw is still delivered once.
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);

    // A disconnect between frames shows in describe, and its edge still fires.
    Fake.present[3] = false;
    try testing.expectEqual(@as(usize, 0), describe(&descs));
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
}

test "xinput: a connect that did not fit is still delivered after a quick unplug" {
    Fake.install();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    Fake.present[0] = true;
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0])); // no room
    Fake.present[0] = false;
    // Room for one: the pending connect comes first, the disconnect waits.
    try testing.expectEqual(@as(usize, 1), pollEvents(evs[0..1]));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    // Both edges in one drain, in order.
    Fake.now += EMPTY_SLOT_PROBE_INTERVAL_NS;
    Fake.present[0] = true;
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    Fake.present[0] = false;
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[1].kind);
    try testing.expect(!isAvailable(0));
}

test "xinput: a pad found by update() reads idle until its connect is delivered" {
    Fake.install();
    defer deinit();

    _ = drain(); // t=0: every slot probed, all empty
    // The pad arrives and the empty-slot probe falls due between
    // pollEvents and update: update() samples it first.
    Fake.present[1] = true;
    Fake.state[1] = .{ .wButtons = XINPUT_GAMEPAD_A, .sThumbLX = 32767 };
    Fake.now += EMPTY_SLOT_PROBE_INTERVAL_NS;
    update();
    try testing.expect(!isAvailable(1));
    try testing.expect(!isButtonDown(1, btn(.right_face_down)));
    try testing.expect(!isButtonPressed(1, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(1, ax(.left_x)));

    // Next frame: the connect is delivered, then the held A is a press.
    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isAvailable(1));
    try testing.expect(isButtonPressed(1, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 1), axisValue(1, ax(.left_x)));
}

test "xinput: a pad re-plugged between two drains reads idle until both edges are delivered" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    _ = drain();
    update();
    try testing.expect(isAvailable(0));

    // Unplug and plug back before the next drain.
    Fake.present[0] = false;
    update(); // disconnect seen
    Fake.present[0] = true;
    Fake.state[0] = .{ .wButtons = XINPUT_GAMEPAD_A, .sThumbLX = 32767 };
    Fake.now += EMPTY_SLOT_PROBE_INTERVAL_NS;
    update(); // connect seen: reported is still true, two edges pending
    try testing.expect(!isAvailable(0));
    try testing.expect(!isButtonDown(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.left_x)));

    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[1].kind);
    update();
    try testing.expect(isAvailable(0));
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
}

test "xinput: empty slots are probed at most once per interval" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    update(); // t=0: every slot probed once
    for (0..10) |_| update(); // same instant: only the connected slot is read
    try testing.expectEqual(@as(u32, 11), Fake.calls[0]);
    for (1..MAX_PADS) |i| try testing.expectEqual(@as(u32, 1), Fake.calls[i]);

    Fake.now += EMPTY_SLOT_PROBE_INTERVAL_NS;
    update();
    for (1..MAX_PADS) |i| try testing.expectEqual(@as(u32, 2), Fake.calls[i]);
}

test "xinput: button down and pressed edges, axes, across updates" {
    Fake.install();
    defer deinit();

    Fake.present[1] = true;
    Fake.state[1] = .{ .wButtons = XINPUT_GAMEPAD_A, .sThumbLX = 32767 };
    _ = drain();
    update();
    try testing.expect(isButtonDown(1, btn(.right_face_down)));
    try testing.expect(isButtonPressed(1, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 1), axisValue(1, ax(.left_x)));

    update(); // still held: down, but no new press edge
    try testing.expect(isButtonDown(1, btn(.right_face_down)));
    try testing.expect(!isButtonPressed(1, btn(.right_face_down)));

    Fake.state[1] = .{};
    update();
    try testing.expect(!isButtonDown(1, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(1, ax(.left_x)));

    // Out-of-range queries read idle.
    try testing.expect(!isAvailable(MAX_PADS));
    try testing.expect(!isButtonDown(1, MAX_CANONICAL_BUTTON + 1));
    try testing.expectEqual(@as(f32, 0), axisValue(1, AXIS_COUNT));
}

test "xinput: a disconnected pad reads idle" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    Fake.state[0] = .{ .wButtons = XINPUT_GAMEPAD_B, .bRightTrigger = 255 };
    _ = drain();
    update();
    try testing.expect(isButtonDown(0, btn(.right_face_right)));
    Fake.present[0] = false;
    update();
    try testing.expect(!isAvailable(0));
    try testing.expect(!isButtonDown(0, btn(.right_face_right)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.right_trigger)));
}

test "xinput: without XInput the source reads idle" {
    deinit();
    defer deinit();
    // Off Windows nothing loads; on Windows this exercises the real loader,
    // so only the idle-without-pads half is asserted.
    if (comptime !is_windows) {
        init();
        update();
        var evs: [4]GamepadEvent = undefined;
        try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
        try testing.expect(!isAvailable(0));
    }
}
