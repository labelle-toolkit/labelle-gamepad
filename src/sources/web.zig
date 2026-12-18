//! Browser gamepad source: the W3C Gamepad API on wasm
//! (labelle-toolkit/labelle-gamepad#55, was #8).
//!
//! ## How it works
//!
//! * **JavaScript.** `web/gamepad.lib.js` is an Emscripten `--js-library`
//!   (declared as `.web_js` in `plugin.labelle`; labelle-web adds it to the
//!   emcc link). It reads `navigator.getGamepads()` and counts the
//!   `gamepadconnected` / `gamepaddisconnected` events per index. The Zig
//!   side calls it through the `labelle_gamepad_web_*` externs below, so the
//!   game needs no JavaScript of its own.
//! * **Four slots.** The slot is the browser's `Gamepad.index`, which stays
//!   the same while the pad stays connected. Indexes past `MAX_PADS` are
//!   ignored (browsers number from 0 and reuse freed indexes).
//! * **Hotplug by polling.** Each refresh samples every index. A slot whose
//!   presence changed queues one edge. A pad unplugged and plugged back
//!   between two refreshes reads present both times, so the event count from
//!   the JavaScript turns it into a queued disconnect plus a connect. Each
//!   slot keeps its undelivered edges in order (`Pad.queue`), and a connect
//!   carries the name it was detected with. `pollEvents` upholds the edge-ack
//!   invariant (`types.GamepadEvent`): an edge leaves the queue, and the
//!   slot's reported state advances, only when its event was written to
//!   `out`. Only past `EDGE_QUEUE_CAP` undelivered edges, the oldest full
//!   connect/disconnect cycle is dropped; the slot's final state is kept.
//!   When a connect is delivered the slot's button history restarts, so a
//!   button held on a replacement pad still reads as a press.
//! * **Mapping.** Only pads whose `mapping` is `"standard"` are used: the W3C
//!   standard layout maps straight onto the canonical buttons and axes
//!   (`standard_button_map`). A non-standard pad has no known layout. It gets
//!   no connect event and reads idle, and `describe` lists it with
//!   `unavailable_reason = .unsupported`.
//! * **State.** Same model as the other sources: canonical engine numbering
//!   (`mapping.zig`), per-frame snapshot-and-edge buttons, sticks in [-1, 1]
//!   with +Y down (the standard layout already points +Y down), triggers in
//!   [0, 1] (standard buttons 6 and 7), and a trigger past
//!   `TRIGGER_BUTTON_THRESHOLD` also reads as its `*_trigger_2` button. A
//!   digital button reads down at a value of 0.5 or more. No dead zone is
//!   applied, like the other sources.
//! * **Identity.** The name is `Gamepad.id`, and `typeHintFromName` types it.
//!   Browsers expose no stable `guid`.
//! * **Browsers.** A page only sees a pad after the user presses a button on
//!   it while the page has focus (a browser privacy rule). Until then the
//!   source reads no pads.
//!
//! Everything runs on the caller's thread. On other targets the file still
//! compiles (the externs are only referenced on wasm), so its logic is
//! unit-tested on every host against a fake backend.

const builtin = @import("builtin");
const std = @import("std");

const types = @import("../types.zig");
const mapping = @import("../mapping.zig");
const GamepadEvent = types.GamepadEvent;
const GamepadDescription = types.GamepadDescription;
const Button = types.Button;
const Axis = types.Axis;

const is_web = builtin.target.os.tag == .emscripten;

pub const name = "web";

/// Slots tracked: browser gamepad indexes 0..3.
pub const MAX_PADS: u32 = 4;

/// Buttons in the W3C standard layout (0..16).
pub const STANDARD_BUTTONS: u32 = 17;
/// Axes in the W3C standard layout (left x/y, right x/y).
pub const STANDARD_AXES: u32 = 4;
/// Floats one sample holds: the button values, then the axes.
pub const SAMPLE_LEN: u32 = STANDARD_BUTTONS + STANDARD_AXES;

/// What `Backend.sample` reports for an index.
pub const Presence = enum(i32) {
    absent = 0,
    /// Connected, `mapping === "standard"`.
    standard = 1,
    /// Connected, with no known layout.
    nonstandard = 2,
};

const MAX_CANONICAL_BUTTON = mapping.MAX_CANONICAL_BUTTON;
const AXIS_COUNT = mapping.AXIS_COUNT;

/// The JavaScript side. On wasm it is the `labelle_gamepad_web_*` functions
/// from `web/gamepad.lib.js`; tests install a fake.
pub const Backend = struct {
    /// Write the pad at browser `index` into `out[0..len]` (button values,
    /// then axes, standard layout) and say whether it is there. Writes
    /// nothing for an absent pad.
    sample: *const fn (index: u32, out: [*]f32, len: u32) callconv(.c) i32,
    /// The `gamepadconnected` + `gamepaddisconnected` events seen for `index`
    /// since the last call, then reset to 0.
    take_edges: *const fn (index: u32) callconv(.c) u32,
    /// Write `Gamepad.id` as UTF-8 into `buf` (at most `cap - 1` bytes, then
    /// a NUL) and return the byte count before the NUL.
    id: *const fn (index: u32, buf: [*]u8, cap: u32) callconv(.c) u32,
};

extern fn labelle_gamepad_web_init() void;
extern fn labelle_gamepad_web_sample(index: u32, out: [*]f32, len: u32) i32;
extern fn labelle_gamepad_web_take_edges(index: u32) u32;
extern fn labelle_gamepad_web_id(index: u32, buf: [*]u8, cap: u32) u32;

fn jsSample(index: u32, out: [*]f32, len: u32) callconv(.c) i32 {
    return labelle_gamepad_web_sample(index, out, len);
}
fn jsTakeEdges(index: u32) callconv(.c) u32 {
    return labelle_gamepad_web_take_edges(index);
}
fn jsId(index: u32, buf: [*]u8, cap: u32) callconv(.c) u32 {
    return labelle_gamepad_web_id(index, buf, cap);
}

/// The browser backend on wasm; null elsewhere (the source then reads idle).
fn browserBackend() ?Backend {
    if (comptime !is_web) return null;
    labelle_gamepad_web_init();
    return .{ .sample = &jsSample, .take_edges = &jsTakeEdges, .id = &jsId };
}

/// W3C standard button index → canonical button. Positions are
/// geographic: standard button 0 is the bottom face button. Buttons 6 and
/// 7 (the analog triggers) are not here: `buttonsFrom` derives them from the
/// trigger level.
const standard_button_map = [_]struct { index: u32, button: Button }{
    .{ .index = 0, .button = .right_face_down },
    .{ .index = 1, .button = .right_face_right },
    .{ .index = 2, .button = .right_face_left },
    .{ .index = 3, .button = .right_face_up },
    .{ .index = 4, .button = .left_trigger_1 },
    .{ .index = 5, .button = .right_trigger_1 },
    .{ .index = 8, .button = .middle_left },
    .{ .index = 9, .button = .middle_right },
    .{ .index = 10, .button = .left_thumb },
    .{ .index = 11, .button = .right_thumb },
    .{ .index = 12, .button = .left_face_up },
    .{ .index = 13, .button = .left_face_down },
    .{ .index = 14, .button = .left_face_left },
    .{ .index = 15, .button = .left_face_right },
    .{ .index = 16, .button = .middle },
};

const STANDARD_LEFT_TRIGGER: u32 = 6;
const STANDARD_RIGHT_TRIGGER: u32 = 7;

/// Level at or above which a digital standard button reads down.
const DIGITAL_THRESHOLD: f32 = 0.5;

fn clamp01(v: f32) f32 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, 0.0, 1.0);
}

fn clampStick(v: f32) f32 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, -1.0, 1.0);
}

/// Canonical buttons held in a standard-layout sample, triggers included.
fn buttonsFrom(raw: [SAMPLE_LEN]f32) [MAX_CANONICAL_BUTTON + 1]bool {
    var out: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false);
    for (standard_button_map) |m| {
        if (raw[m.index] >= DIGITAL_THRESHOLD) out[mapping.buttonCode(m.button)] = true;
    }
    if (clamp01(raw[STANDARD_LEFT_TRIGGER]) >= mapping.TRIGGER_BUTTON_THRESHOLD)
        out[mapping.buttonCode(.left_trigger_2)] = true;
    if (clamp01(raw[STANDARD_RIGHT_TRIGGER]) >= mapping.TRIGGER_BUTTON_THRESHOLD)
        out[mapping.buttonCode(.right_trigger_2)] = true;
    return out;
}

/// Canonical axes for a standard-layout sample. The standard layout already
/// has +Y down, the canonical direction.
fn axesFrom(raw: [SAMPLE_LEN]f32) [AXIS_COUNT]f32 {
    var out: [AXIS_COUNT]f32 = @splat(0);
    const a = STANDARD_BUTTONS;
    out[mapping.axisCode(.left_x)] = clampStick(raw[a + 0]);
    out[mapping.axisCode(.left_y)] = clampStick(raw[a + 1]);
    out[mapping.axisCode(.right_x)] = clampStick(raw[a + 2]);
    out[mapping.axisCode(.right_y)] = clampStick(raw[a + 3]);
    out[mapping.axisCode(.left_trigger)] = clamp01(raw[STANDARD_LEFT_TRIGGER]);
    out[mapping.axisCode(.right_trigger)] = clamp01(raw[STANDARD_RIGHT_TRIGGER]);
    return out;
}

// ── State ──────────────────────────────────────────────────────────────

/// Undelivered hotplug edges a slot holds before it drops the oldest full
/// connect/disconnect cycle. Even, so a dropped pair keeps the queue
/// alternating.
pub const EDGE_QUEUE_CAP: usize = 8;

/// One undelivered hotplug edge. A connect keeps the identity the pad had
/// when it was detected, so it survives a later unplug or replacement.
const Edge = struct {
    connecting: bool,
    name: [types.NAME_CAPACITY:0]u8 = @splat(0),
    name_len: u8 = 0,

    fn nameSlice(e: *const Edge) []const u8 {
        return e.name[0..e.name_len];
    }
};

const Pad = struct {
    /// Live: the last sample found a standard-layout pad at this index.
    connected: bool = false,
    /// The last sample found a pad with no known layout.
    nonstandard: bool = false,
    /// What `pollEvents` last delivered for this slot (edge-ack state).
    reported: bool = false,
    /// Undelivered edges, oldest first. They alternate, starting from
    /// `!reported`, and the last one matches `connected`.
    queue: [EDGE_QUEUE_CAP]Edge = @splat(.{ .connecting = false }),
    queue_len: usize = 0,
    /// Latest raw sample; zero while not connected.
    raw: [SAMPLE_LEN]f32 = @splat(0),
    pad_name: [types.NAME_CAPACITY:0]u8 = @splat(0),
    name_len: u8 = 0,
    prev_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    cur_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    axes: [AXIS_COUNT]f32 = @splat(0),

    fn nameSlice(p: *const Pad) []const u8 {
        return p.pad_name[0..p.name_len];
    }

    /// Queue an edge; a connect takes the slot's current name. Past
    /// `EDGE_QUEUE_CAP`, the oldest two edges (one full cycle) go first.
    fn push(p: *Pad, connecting: bool) void {
        if (p.queue_len == EDGE_QUEUE_CAP) {
            std.mem.copyForwards(Edge, p.queue[0 .. EDGE_QUEUE_CAP - 2], p.queue[2..EDGE_QUEUE_CAP]);
            p.queue_len -= 2;
        }
        var e = Edge{ .connecting = connecting };
        if (connecting) {
            e.name = p.pad_name;
            e.name_len = p.name_len;
        }
        p.queue[p.queue_len] = e;
        p.queue_len += 1;
    }

    /// Drop the oldest edge after it was delivered.
    fn popFront(p: *Pad) void {
        std.mem.copyForwards(Edge, p.queue[0 .. p.queue_len - 1], p.queue[1..p.queue_len]);
        p.queue_len -= 1;
    }
};

var pads: [MAX_PADS]Pad = @splat(.{});
var backend: ?Backend = null;
var initialized: bool = false;

pub fn init() void {
    if (initialized) return;
    initialized = true;
    if (backend != null) return; // a test installed a fake
    backend = browserBackend();
}

pub fn deinit() void {
    backend = null;
    pads = @splat(.{});
    initialized = false;
    polled_since_update = false;
}

/// Read `Gamepad.id` into the slot's name.
fn readName(b: Backend, p: *Pad, index: u32) void {
    const cap: u32 = types.NAME_CAPACITY + 1;
    const n = b.id(index, &p.pad_name, cap);
    p.name_len = @intCast(@min(n, types.NAME_CAPACITY));
    @memset(p.pad_name[p.name_len..], 0);
}

/// Sample every index. Updates `connected`, `nonstandard`, `raw`, the name
/// and the edge queue only; `update()` derives the state.
fn refresh() void {
    const b = backend orelse return;
    for (&pads, 0..) |*p, i| {
        const index: u32 = @intCast(i);
        var raw: [SAMPLE_LEN]f32 = @splat(0);
        const presence = std.enums.fromInt(Presence, b.sample(index, &raw, SAMPLE_LEN)) orelse .absent;
        const edges = b.take_edges(index);
        const ok = presence == .standard;
        const was_known = p.connected or p.nonstandard;
        p.nonstandard = presence == .nonstandard;
        // The name first: a connect queued below takes it.
        if (presence == .absent) {
            p.name_len = 0;
            @memset(&p.pad_name, 0);
        } else if (!was_known or edges > 0) {
            readName(b, p, index);
        }
        if (ok != p.connected) {
            p.connected = ok;
            p.push(ok);
        } else if (ok and edges >= 2) {
            // Unplugged and plugged back between two samples: still present,
            // but the game must see the disconnect and the new connect.
            p.push(false);
            p.push(true);
        }
        if (ok) p.raw = raw else p.raw = @splat(0);
    }
}

/// True from a `pollEvents` until the next `update`, which then reuses
/// that refresh instead of sampling again (as in the XInput source, #26).
var polled_since_update: bool = false;

/// Drain hotplug edges: every undelivered edge of every slot, in order. An
/// edge leaves its slot's queue only when its event fits in `out`, so an
/// edge that doesn't fit re-fires next call.
pub fn pollEvents(out: []GamepadEvent) usize {
    if (!initialized) init();
    refresh();
    polled_since_update = true;
    var written: usize = 0;
    for (&pads, 0..) |*p, i| {
        while (p.queue_len > 0) {
            if (written == out.len) return written;
            const slot: u32 = @intCast(i);
            const e = &p.queue[0];
            if (e.connecting) {
                var ev = GamepadEvent.connected(slot, e.nameSlice());
                ev.source_class = .gamepad;
                ev.type_hint = mapping.typeHintFromName(e.nameSlice());
                out[written] = ev;
                // A new pad in the slot: its held buttons are new presses,
                // never a continuation of the previous pad's.
                p.prev_buttons = @splat(false);
                p.cur_buttons = @splat(false);
            } else {
                out[written] = GamepadEvent.disconnected(slot);
            }
            written += 1;
            p.reported = e.connecting;
            p.popFront();
        }
    }
    return written;
}

/// Snapshot of the pads the page sees: the standard-layout ones, and the
/// non-standard ones with `unavailable_reason = .unsupported`. Samples
/// first, so it is current before the first frame; the hotplug edge-ack
/// state is left to `pollEvents`.
pub fn describe(out: []GamepadDescription) usize {
    if (!initialized) init();
    refresh();
    var n: usize = 0;
    for (&pads, 0..) |*p, i| {
        if (n == out.len) break;
        if (!p.connected and !p.nonstandard) continue;
        var d = GamepadDescription{
            .slot = @intCast(i),
            .connected = true,
            .source_class = .gamepad,
            .type_hint = mapping.typeHintFromName(p.nameSlice()),
            .unavailable_reason = if (p.connected) .none else .unsupported,
        };
        d.setName(p.nameSlice());
        out[n] = d;
        n += 1;
    }
    return n;
}

/// Once per frame: rotate the edge snapshots, sample, and derive canonical
/// buttons and axes. A pad reads idle until its connect has been delivered
/// by `pollEvents`.
pub fn update() void {
    if (!initialized) init();
    for (&pads) |*p| p.prev_buttons = p.cur_buttons;
    if (!polled_since_update) refresh();
    polled_since_update = false;
    for (&pads) |*p| {
        const raw: [SAMPLE_LEN]f32 = if (live(p)) p.raw else @splat(0);
        p.cur_buttons = buttonsFrom(raw);
        p.axes = axesFrom(raw);
    }
}

/// Connected now, and every edge of the slot delivered.
fn live(p: *const Pad) bool {
    return p.connected and p.reported and p.queue_len == 0;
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

// ── Tests (every host, against a fake backend) ─────────────────────────

const testing = std.testing;

const Fake = struct {
    var presence: [MAX_PADS]Presence = @splat(.absent);
    var raw: [MAX_PADS][SAMPLE_LEN]f32 = @splat(@splat(0));
    var edges: [MAX_PADS]u32 = @splat(0);
    var ids: [MAX_PADS][]const u8 = @splat("");
    var samples: [MAX_PADS]u32 = @splat(0);

    fn sample(index: u32, out: [*]f32, len: u32) callconv(.c) i32 {
        samples[index] += 1;
        if (presence[index] == .absent) return 0;
        @memcpy(out[0..len], raw[index][0..len]);
        return @backingInt(presence[index]);
    }
    fn takeEdges(index: u32) callconv(.c) u32 {
        defer edges[index] = 0;
        return edges[index];
    }
    fn id(index: u32, buf: [*]u8, cap: u32) callconv(.c) u32 {
        const s = ids[index];
        const n: u32 = @intCast(@min(s.len, cap - 1));
        @memcpy(buf[0..n], s[0..n]);
        buf[n] = 0;
        return n;
    }
    /// Plug a pad in at `index`, as the browser would report it.
    fn plug(index: u32, p: Presence, pad_id: []const u8) void {
        presence[index] = p;
        ids[index] = pad_id;
        edges[index] += 1;
    }
    fn unplug(index: u32) void {
        presence[index] = .absent;
        raw[index] = @splat(0);
        edges[index] += 1;
    }
    fn install() void {
        deinit();
        presence = @splat(.absent);
        raw = @splat(@splat(0));
        edges = @splat(0);
        ids = @splat("");
        samples = @splat(0);
        backend = .{ .sample = &sample, .take_edges = &takeEdges, .id = &id };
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

/// A standard sample with standard button `index` at `value`.
fn withButton(index: u32, value: f32) [SAMPLE_LEN]f32 {
    var r: [SAMPLE_LEN]f32 = @splat(0);
    r[index] = value;
    return r;
}

test "web: every standard button maps to its canonical button" {
    for (standard_button_map) |m| {
        const held = buttonsFrom(withButton(m.index, 1));
        for (held, 0..) |down, code| {
            try testing.expectEqual(code == mapping.buttonCode(m.button), down);
        }
    }
    // Standard button 0 is the bottom face button, 3 the top one, 12..15 the d-pad.
    try testing.expect(buttonsFrom(withButton(0, 1))[btn(.right_face_down)]);
    try testing.expect(buttonsFrom(withButton(3, 1))[btn(.right_face_up)]);
    try testing.expect(buttonsFrom(withButton(12, 1))[btn(.left_face_up)]);
    try testing.expect(buttonsFrom(withButton(15, 1))[btn(.left_face_right)]);
    try testing.expect(buttonsFrom(withButton(16, 1))[btn(.middle)]);
    // Every canonical button but `unknown` is reachable.
    var seen: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false);
    for (standard_button_map) |m| seen[btn(m.button)] = true;
    seen[btn(.left_trigger_2)] = true;
    seen[btn(.right_trigger_2)] = true;
    for (seen[1..]) |s| try testing.expect(s);
}

test "web: a digital button reads down at 0.5, a half-pressed one does not" {
    try testing.expect(buttonsFrom(withButton(0, 0.5))[btn(.right_face_down)]);
    try testing.expect(!buttonsFrom(withButton(0, 0.4))[btn(.right_face_down)]);
}

test "web: sticks in [-1, 1] with +Y down, triggers in [0, 1]" {
    var r: [SAMPLE_LEN]f32 = @splat(0);
    r[STANDARD_BUTTONS + 0] = 1;
    r[STANDARD_BUTTONS + 1] = -1; // pushed up
    r[STANDARD_BUTTONS + 2] = -2; // out of range: clamped
    r[STANDARD_BUTTONS + 3] = std.math.nan(f32);
    r[STANDARD_LEFT_TRIGGER] = 0.75;
    r[STANDARD_RIGHT_TRIGGER] = 1.5;
    const a = axesFrom(r);
    try testing.expectEqual(@as(f32, 1), a[ax(.left_x)]);
    try testing.expectEqual(@as(f32, -1), a[ax(.left_y)]);
    try testing.expectEqual(@as(f32, -1), a[ax(.right_x)]);
    try testing.expectEqual(@as(f32, 0), a[ax(.right_y)]);
    try testing.expectEqual(@as(f32, 0.75), a[ax(.left_trigger)]);
    try testing.expectEqual(@as(f32, 1), a[ax(.right_trigger)]);
}

test "web: a trigger past the threshold also reads as its button" {
    try testing.expect(buttonsFrom(withButton(STANDARD_LEFT_TRIGGER, 0.6))[btn(.left_trigger_2)]);
    try testing.expect(!buttonsFrom(withButton(STANDARD_LEFT_TRIGGER, 0.3))[btn(.left_trigger_2)]);
    try testing.expect(buttonsFrom(withButton(STANDARD_RIGHT_TRIGGER, 1))[btn(.right_trigger_2)]);
}

test "web: connect and disconnect become events, with edge-ack" {
    Fake.install();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    Fake.plug(2, .standard, "Xbox 360 Controller (XInput STANDARD GAMEPAD)");
    // No room: the edge is not lost, it re-fires on the next drain.
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(u32, 2), evs[0].slot);
    try testing.expectEqualStrings("Xbox 360 Controller (XInput STANDARD GAMEPAD)", evs[0].nameSlice());
    try testing.expectEqual(types.TypeHint.xbox, evs[0].type_hint);
    try testing.expectEqual(types.SourceClass.gamepad, evs[0].source_class);
    try testing.expect(isAvailable(2));
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs)); // delivered once

    Fake.unplug(2);
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(u32, 2), evs[0].slot);
    try testing.expect(!isAvailable(2));
}

test "web: a replug between two samples yields a disconnect and a connect" {
    Fake.install();
    defer deinit();

    Fake.plug(0, .standard, "054c-0ce6-DualSense Wireless Controller");
    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isAvailable(0));

    // Out and back in before the next frame: present both times.
    Fake.unplug(0);
    Fake.plug(0, .standard, "Xbox Wireless Controller");
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[1].kind);
    // The new pad's name and type.
    try testing.expectEqualStrings("Xbox Wireless Controller", evs[1].nameSlice());
    try testing.expectEqual(types.TypeHint.xbox, evs[1].type_hint);
    try testing.expect(isAvailable(0));
}

test "web: a connect that did not fit is still delivered after a quick unplug" {
    Fake.install();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    Fake.plug(1, .standard, "Xbox Wireless Controller");
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0])); // no room
    Fake.unplug(1);
    try testing.expectEqual(@as(usize, 1), pollEvents(evs[0..1]));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    // The connect keeps the identity it was detected with, after the unplug.
    try testing.expectEqualStrings("Xbox Wireless Controller", evs[0].nameSlice());
    try testing.expectEqual(types.TypeHint.xbox, evs[0].type_hint);
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
    try testing.expect(!isAvailable(1));
}

test "web: a held connect keeps its pad's identity when another pad replaces it first" {
    Fake.install();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    Fake.plug(0, .standard, "054c-0ce6-DualSense Wireless Controller");
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0])); // no room
    Fake.unplug(0);
    Fake.plug(0, .standard, "Xbox Wireless Controller");
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0])); // still no room
    try testing.expectEqual(@as(usize, 3), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqualStrings("054c-0ce6-DualSense Wireless Controller", evs[0].nameSlice());
    try testing.expectEqual(types.TypeHint.playstation, evs[0].type_hint);
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[1].kind);
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[2].kind);
    try testing.expectEqualStrings("Xbox Wireless Controller", evs[2].nameSlice());
    try testing.expect(isAvailable(0));
}

test "web: undelivered edges across several samples are all delivered, in order" {
    Fake.install();
    defer deinit();

    Fake.plug(2, .standard, "pad");
    try testing.expectEqual(@as(usize, 1), drain());
    update();

    var evs: [8]GamepadEvent = undefined;
    // Disconnect, reconnect, disconnect over three samples with no room.
    Fake.unplug(2);
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    Fake.plug(2, .standard, "pad");
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    Fake.unplug(2);
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    try testing.expectEqual(@as(usize, 3), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[1].kind);
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[2].kind);
    try testing.expect(!isAvailable(2));
}

test "web: past the queue cap the oldest full cycle goes, and the final state holds" {
    Fake.install();
    defer deinit();

    var evs: [16]GamepadEvent = undefined;
    // EDGE_QUEUE_CAP + 1 edges with no room: connect, disconnect, ... connect.
    var k: usize = 0;
    while (k < EDGE_QUEUE_CAP + 1) : (k += 1) {
        if (k % 2 == 0) Fake.plug(0, .standard, "pad") else Fake.unplug(0);
        try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    }
    const n = pollEvents(&evs);
    try testing.expectEqual(EDGE_QUEUE_CAP - 1, n);
    for (evs[0..n], 0..) |ev, j| {
        const want: GamepadEvent.Kind = if (j % 2 == 0) .connected else .disconnected;
        try testing.expectEqual(want, ev.kind);
    }
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[n - 1].kind);
    update();
    try testing.expect(isAvailable(0));
}

test "web: a button held on a replacement pad reads as a press" {
    Fake.install();
    defer deinit();

    Fake.plug(1, .standard, "first pad");
    Fake.raw[1] = withButton(0, 1);
    _ = drain();
    update();
    try testing.expect(isButtonPressed(1, btn(.right_face_down)));
    _ = drain();
    update();
    try testing.expect(!isButtonPressed(1, btn(.right_face_down))); // held

    // Swapped for another pad between frames, the same button held on it.
    Fake.unplug(1);
    Fake.plug(1, .standard, "second pad");
    Fake.raw[1] = withButton(0, 1);
    try testing.expectEqual(@as(usize, 2), drain());
    update();
    try testing.expect(isButtonDown(1, btn(.right_face_down)));
    try testing.expect(isButtonPressed(1, btn(.right_face_down)));
}

test "web: a non-standard pad gets no events, reads idle and is described as unsupported" {
    Fake.install();
    defer deinit();

    Fake.plug(3, .nonstandard, "Unknown Joystick (Vendor: 1234 Product: 5678)");
    Fake.raw[3] = withButton(0, 1);
    try testing.expectEqual(@as(usize, 0), drain());
    update();
    try testing.expect(!isAvailable(3));
    try testing.expect(!isButtonDown(3, btn(.right_face_down)));

    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs));
    try testing.expectEqual(@as(u32, 3), descs[0].slot);
    try testing.expectEqual(types.UnavailableReason.unsupported, descs[0].unavailable_reason);
    try testing.expectEqualStrings("Unknown Joystick (Vendor: 1234 Product: 5678)", descs[0].nameSlice());
}

test "web: buttons, press edges and axes through the frame loop" {
    Fake.install();
    defer deinit();

    Fake.plug(0, .standard, "pad");
    _ = drain();
    update();

    Fake.raw[0] = withButton(0, 1);
    Fake.raw[0][STANDARD_BUTTONS + 0] = 0.5;
    _ = drain();
    update();
    try testing.expect(isButtonDown(0, btn(.right_face_down)));
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0.5), axisValue(0, ax(.left_x)));

    _ = drain();
    update();
    try testing.expect(isButtonDown(0, btn(.right_face_down)));
    try testing.expect(!isButtonPressed(0, btn(.right_face_down))); // held, no new edge

    // Out-of-range queries read idle.
    try testing.expect(!isButtonDown(MAX_PADS, btn(.right_face_down)));
    try testing.expect(!isButtonDown(0, MAX_CANONICAL_BUTTON + 1));
    try testing.expectEqual(@as(f32, 0), axisValue(0, AXIS_COUNT));
}

test "web: a pad held at connect reads idle until its connect is delivered" {
    Fake.install();
    defer deinit();

    _ = drain();
    Fake.plug(1, .standard, "pad");
    Fake.raw[1] = withButton(0, 1);
    update(); // sampled here first, connect not delivered yet
    try testing.expect(!isAvailable(1));
    try testing.expect(!isButtonDown(1, btn(.right_face_down)));

    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isButtonPressed(1, btn(.right_face_down)));
}

test "web: a drain then an update sample each index once per frame" {
    Fake.install();
    defer deinit();

    _ = drain();
    update();
    const before = Fake.samples[0];
    _ = drain();
    update();
    try testing.expectEqual(before + 1, Fake.samples[0]);
    update(); // no drain before it: samples again
    try testing.expectEqual(before + 2, Fake.samples[0]);
}

test "web: off wasm, with no backend, the source reads idle" {
    deinit();
    defer deinit();
    init();
    try testing.expectEqual(@as(usize, 0), drain());
    update();
    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 0), describe(&descs));
    try testing.expect(!isAvailable(0));
}
