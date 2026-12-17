//! Apple gamepad source: GameController.framework on macOS, iOS and tvOS
//! (labelle-toolkit/labelle-gamepad#5).
//!
//! Ported from labelle-core `src/gamepad_source/ios.zig` and widened to
//! `.macos`. Covers every pad GameController knows: Xbox One / Series,
//! DualShock 4, DualSense, Switch Pro and MFi pads, plus the Siri Remote
//! on tvOS (reported as `.dpad_remote`).
//!
//! ## How it works
//!
//! * **No link-time dependency.** `init()` loads `libobjc` and
//!   `GameController.framework` (which brings Foundation with it) with
//!   `dlopen`, and talks to them through `objc_msgSend`. Like the evdev and
//!   XInput sources, nothing is linked, so the plugin keeps building for
//!   Apple targets from any host with no SDK. If either library or the
//!   `GCController` class is missing, the source reads idle and logs one
//!   warning. The libraries stay loaded for the life of the process
//!   (Objective-C images cannot be unloaded).
//! * **Hotplug by polling.** Each refresh reads `+[GCController
//!   controllers]` and diffs it against the tracked pads, keyed by the
//!   `GCController*` (retained while tracked, so the address is never reused
//!   under us). There is no NSNotificationCenter observer: it needs an
//!   Objective-C block and a run loop the game may not have. `pollEvents`
//!   turns the transitions into `GamepadEvent`s, upholding the edge-ack
//!   invariant (`types.GamepadEvent`): a slot's reported state advances only
//!   when its event was written to `out`.
//! * **Slots.** Up to `MAX_PADS` pads. A new pad takes the lowest free slot;
//!   a slot is free again once its disconnect has been delivered.
//! * **State.** Same model as the other sources: canonical engine numbering
//!   (`mapping.zig`), per-frame snapshot-and-edge buttons, sticks in [-1, 1]
//!   with +Y down (GameController's +Y is up, so it is negated), triggers in
//!   [0, 1], and a trigger past `TRIGGER_BUTTON_THRESHOLD` also reads as its
//!   `*_trigger_2` button. No dead zone is applied. Elements that need a
//!   newer OS (`buttonOptions`, `buttonHome`, the thumbstick buttons) are
//!   checked with `respondsToSelector:` and read as released when absent.
//! * **Siri Remote.** A controller with only the micro profile is a
//!   `.dpad_remote`: its touch surface reads as the d-pad buttons and the
//!   left stick, `buttonA` (click) as `right_face_down`, `buttonX`
//!   (play/pause) as `right_face_left`, and Menu as `middle_right`. Two
//!   system defaults apply: the micro d-pad is relative by default
//!   (`reportsAbsoluteDpadValues` is off, so a touch reads from where the
//!   finger landed), and tvOS keeps Menu for itself (it leaves the app)
//!   unless the game's view controller turns
//!   `controllerUserInteractionEnabled` off. The source changes neither.
//! * **Identity.** GameController gives no stable hardware id, so `guid` is
//!   always null. The name is `vendorName`; `type_hint` comes from
//!   `productCategory` (macOS 11+, iOS 14+) when present, else from
//!   `vendorName`, through `mapping.typeHintFromName`. GameController can
//!   list a controller before it attaches the profile; its connect waits
//!   for the profile (up to `PROFILE_WAIT_FRAMES`), so the event, and the
//!   `ControllerManager` entry made from it, carry the real class.
//!
//! Everything runs on the caller's thread, and every Objective-C call is
//! wrapped in an autorelease pool, so polling each frame does not leak. On
//! other targets the file still compiles (the Objective-C bridge is
//! Apple-only), so its slot, diff, edge and idle logic is unit-tested on every
//! host against a fake `Provider`.
//!
//! GameController discovers pads asynchronously, through the app's main run
//! loop, which every windowed game runs. At launch the list is empty: pads
//! already plugged in arrive a few frames later, as connect events. It
//! reports input only while the app is in the foreground.

const builtin = @import("builtin");
const std = @import("std");

const types = @import("../types.zig");
const mapping = @import("../mapping.zig");
const GamepadEvent = types.GamepadEvent;
const GamepadDescription = types.GamepadDescription;
const Button = types.Button;
const Axis = types.Axis;
const SourceClass = types.SourceClass;
const TypeHint = types.TypeHint;
const NAME_CAPACITY = types.NAME_CAPACITY;

const os_tag = builtin.target.os.tag;
const is_apple = os_tag == .macos or os_tag == .ios or os_tag == .tvos;

pub const name = "apple_gc";

/// Pads tracked at once. GameController itself caps most profiles at 4.
pub const MAX_PADS: u32 = 8;

/// Controllers read from `+[GCController controllers]` per refresh.
pub const LIST_CAPACITY: usize = 32;

/// Frames a new controller with no profile yet waits before its connect is
/// delivered (labelle-gamepad#23). GameController can list a controller
/// before it attaches the profile; the connect event and `ControllerManager`
/// take the class and type hint once, at the connect, so it is held back
/// until a profile shows up. A device that never gets one still connects,
/// as `.unknown`, once this many `update()` frames have passed.
pub const PROFILE_WAIT_FRAMES: u8 = 10;

const MAX_CANONICAL_BUTTON = mapping.MAX_CANONICAL_BUTTON;
const AXIS_COUNT = mapping.AXIS_COUNT;

// ── The provider seam ──────────────────────────────────────────────────

/// A controller's identity: its `GCController*`. Never 0 for a live one.
pub const Handle = usize;

/// Which GameController profile a controller exposes.
pub const Profile = enum { none, extended, micro };

/// One controller's elements in GameController's terms (+Y up). Elements
/// the controller or OS lacks stay released.
pub const RawState = struct {
    a: bool = false,
    b: bool = false,
    x: bool = false,
    y: bool = false,
    left_shoulder: bool = false,
    right_shoulder: bool = false,
    left_thumb: bool = false,
    right_thumb: bool = false,
    options: bool = false,
    menu: bool = false,
    home: bool = false,
    dpad_up: bool = false,
    dpad_down: bool = false,
    dpad_left: bool = false,
    dpad_right: bool = false,
    left_x: f32 = 0,
    left_y: f32 = 0,
    right_x: f32 = 0,
    right_y: f32 = 0,
    left_trigger: f32 = 0,
    right_trigger: f32 = 0,
};

/// What a controller says about itself, read once when it is tracked.
pub const Info = struct {
    profile: Profile = .none,
    /// `vendorName`, e.g. "Xbox Wireless Controller".
    name: [NAME_CAPACITY]u8 = @splat(0),
    name_len: usize = 0,
    /// `productCategory`, e.g. "DualSense" (empty before macOS 11 / iOS 14).
    category: [NAME_CAPACITY]u8 = @splat(0),
    category_len: usize = 0,

    pub fn nameSlice(self: *const Info) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn categorySlice(self: *const Info) []const u8 {
        return self.category[0..self.category_len];
    }
    pub fn setName(self: *Info, text: []const u8) void {
        self.name_len = copyInto(&self.name, text);
    }
    pub fn setCategory(self: *Info, text: []const u8) void {
        self.category_len = copyInto(&self.category, text);
    }
};

fn copyInto(buf: *[NAME_CAPACITY]u8, text: []const u8) usize {
    const n = @min(text.len, NAME_CAPACITY);
    @memcpy(buf[0..n], text[0..n]);
    return n;
}

/// Everything the source needs from GameController. The real one is the
/// Objective-C bridge below; tests install a fake.
pub const Provider = struct {
    /// Write the connected controllers into `out`, each with one reference
    /// the caller owns (drop it with `release`). Returns how many are
    /// connected, which may exceed `out.len`.
    list: *const fn (out: []Handle) usize,
    /// Drop a reference returned by `list`.
    release: *const fn (h: Handle) void,
    /// Profile, name and category of a controller.
    info: *const fn (h: Handle, out: *Info) void,
    /// Current element values of a controller.
    read: *const fn (h: Handle, out: *RawState) void,
};

// ── Mapping ────────────────────────────────────────────────────────────

/// GameController element → canonical button. GameController names the
/// face buttons by position (`buttonA` is the bottom one on every pad),
/// like the canonical numbering.
const button_map = [_]struct { field: []const u8, button: Button }{
    .{ .field = "dpad_up", .button = .left_face_up },
    .{ .field = "dpad_right", .button = .left_face_right },
    .{ .field = "dpad_down", .button = .left_face_down },
    .{ .field = "dpad_left", .button = .left_face_left },
    .{ .field = "y", .button = .right_face_up },
    .{ .field = "b", .button = .right_face_right },
    .{ .field = "a", .button = .right_face_down },
    .{ .field = "x", .button = .right_face_left },
    .{ .field = "left_shoulder", .button = .left_trigger_1 },
    .{ .field = "right_shoulder", .button = .right_trigger_1 },
    .{ .field = "options", .button = .middle_left },
    .{ .field = "home", .button = .middle },
    .{ .field = "menu", .button = .middle_right },
    .{ .field = "left_thumb", .button = .left_thumb },
    .{ .field = "right_thumb", .button = .right_thumb },
};

/// Canonical buttons held in `raw`, triggers included.
fn buttonsFrom(raw: RawState) [MAX_CANONICAL_BUTTON + 1]bool {
    var out: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false);
    inline for (button_map) |m| {
        if (@field(raw, m.field)) out[mapping.buttonCode(m.button)] = true;
    }
    if (triggerValue(raw.left_trigger) >= mapping.TRIGGER_BUTTON_THRESHOLD)
        out[mapping.buttonCode(.left_trigger_2)] = true;
    if (triggerValue(raw.right_trigger) >= mapping.TRIGGER_BUTTON_THRESHOLD)
        out[mapping.buttonCode(.right_trigger_2)] = true;
    return out;
}

fn stickValue(v: f32) f32 {
    return std.math.clamp(v, -1.0, 1.0);
}

fn triggerValue(v: f32) f32 {
    return std.math.clamp(v, 0.0, 1.0);
}

/// Canonical axes for `raw`. Y is negated: GameController's +Y is up, the
/// canonical +Y is down.
fn axesFrom(raw: RawState) [AXIS_COUNT]f32 {
    var out: [AXIS_COUNT]f32 = @splat(0);
    out[mapping.axisCode(.left_x)] = stickValue(raw.left_x);
    out[mapping.axisCode(.left_y)] = -stickValue(raw.left_y);
    out[mapping.axisCode(.right_x)] = stickValue(raw.right_x);
    out[mapping.axisCode(.right_y)] = -stickValue(raw.right_y);
    out[mapping.axisCode(.left_trigger)] = triggerValue(raw.left_trigger);
    out[mapping.axisCode(.right_trigger)] = triggerValue(raw.right_trigger);
    return out;
}

/// `.gamepad` for the extended profile, `.dpad_remote` for a micro-only
/// controller (the Siri Remote).
fn classify(profile: Profile) SourceClass {
    return switch (profile) {
        .extended => .gamepad,
        .micro => .dpad_remote,
        .none => .unknown,
    };
}

/// Vendor family. `productCategory` (macOS 11+, iOS 14+) is trusted when
/// present: a non-brand category such as "MFi" or "HID" is `.generic`, so a
/// third-party pad whose `vendorName` is just "Wireless Controller" is not
/// taken for a PlayStation pad. `vendorName` is used only when there is no
/// category (older OS). A remote, or a device with neither string, that
/// matches no family is `.unknown`.
fn typeHintFor(info: *const Info) TypeHint {
    const text = if (info.category_len > 0) info.categorySlice() else info.nameSlice();
    const hint = mapping.typeHintFromName(text);
    if (hint != .generic and hint != .unknown) return hint;
    return if (info.profile == .extended) .generic else .unknown;
}

// ── Objective-C bridge (Apple only) ────────────────────────────────────

const Id = ?*anyopaque;
const SEL = ?*anyopaque;

const Objc = struct {
    const objc_path = "/usr/lib/libobjc.A.dylib";
    const gc_path = "/System/Library/Frameworks/GameController.framework/GameController";

    var loaded: bool = false;
    var msg_send: *const fn () callconv(.c) void = undefined;
    var pool_push: *const fn () callconv(.c) ?*anyopaque = undefined;
    var pool_pop: *const fn (?*anyopaque) callconv(.c) void = undefined;
    var cls_controller: Id = null;

    /// Every selector used, named by its Objective-C spelling.
    const Sels = struct {
        controllers: SEL,
        count: SEL,
        @"objectAtIndex:": SEL,
        @"respondsToSelector:": SEL,
        retain: SEL,
        release: SEL,
        extendedGamepad: SEL,
        microGamepad: SEL,
        vendorName: SEL,
        productCategory: SEL,
        UTF8String: SEL,
        buttonA: SEL,
        buttonB: SEL,
        buttonX: SEL,
        buttonY: SEL,
        leftShoulder: SEL,
        rightShoulder: SEL,
        leftTrigger: SEL,
        rightTrigger: SEL,
        leftThumbstickButton: SEL,
        rightThumbstickButton: SEL,
        buttonMenu: SEL,
        buttonOptions: SEL,
        buttonHome: SEL,
        dpad: SEL,
        leftThumbstick: SEL,
        rightThumbstick: SEL,
        up: SEL,
        down: SEL,
        left: SEL,
        right: SEL,
        xAxis: SEL,
        yAxis: SEL,
        isPressed: SEL,
        value: SEL,
    };
    var sel: Sels = undefined;

    /// `objc_msgSend` cast to one call signature. It is variadic in C, so
    /// every shape gets its own typed pointer.
    fn send(comptime R: type, obj: Id, s: SEL) R {
        const f: *const fn (Id, SEL) callconv(.c) R = @ptrCast(msg_send);
        return f(obj, s);
    }
    fn send1(comptime R: type, comptime A: type, obj: Id, s: SEL, a: A) R {
        const f: *const fn (Id, SEL, A) callconv(.c) R = @ptrCast(msg_send);
        return f(obj, s, a);
    }

    fn load() bool {
        if (comptime !is_apple) return false;
        if (loaded) return true;
        var objc_lib = std.DynLib.open(objc_path) catch return false;
        _ = std.DynLib.open(gc_path) catch return false;
        const get_class = objc_lib.lookup(*const fn ([*:0]const u8) callconv(.c) Id, "objc_getClass") orelse return false;
        const register = objc_lib.lookup(*const fn ([*:0]const u8) callconv(.c) SEL, "sel_registerName") orelse return false;
        msg_send = objc_lib.lookup(@TypeOf(msg_send), "objc_msgSend") orelse return false;
        pool_push = objc_lib.lookup(@TypeOf(pool_push), "objc_autoreleasePoolPush") orelse return false;
        pool_pop = objc_lib.lookup(@TypeOf(pool_pop), "objc_autoreleasePoolPop") orelse return false;
        cls_controller = get_class("GCController") orelse return false;
        inline for (@typeInfo(Sels).@"struct".field_names) |field| {
            @field(sel, field) = register(field);
        }
        // The handles are deliberately never closed: Objective-C images
        // cannot be unloaded.
        loaded = true;
        return true;
    }

    fn responds(obj: Id, s: SEL) bool {
        return send1(u8, SEL, obj, sel.@"respondsToSelector:", s) != 0;
    }

    /// `[[obj element] isPressed]`, or false when `obj` lacks `element`.
    fn pressed(obj: Id, element: SEL, optional: bool) bool {
        if (optional and !responds(obj, element)) return false;
        const input = send(Id, obj, element) orelse return false;
        return send(u8, input, sel.isPressed) != 0;
    }

    /// `[[obj element] value]` of a button input.
    fn buttonValue(obj: Id, element: SEL) f32 {
        const input = send(Id, obj, element) orelse return 0;
        return send(f32, input, sel.value);
    }

    /// `[[[obj stick] axis] value]` of a direction pad.
    fn stickAxis(obj: Id, stick: SEL, axis: SEL) f32 {
        const pad = send(Id, obj, stick) orelse return 0;
        const input = send(Id, pad, axis) orelse return 0;
        return send(f32, input, sel.value);
    }

    fn readDpad(profile: Id, out: *RawState) void {
        const pad = send(Id, profile, sel.dpad) orelse return;
        out.dpad_up = pressed(pad, sel.up, false);
        out.dpad_down = pressed(pad, sel.down, false);
        out.dpad_left = pressed(pad, sel.left, false);
        out.dpad_right = pressed(pad, sel.right, false);
    }

    fn list(out: []Handle) usize {
        const pool = pool_push();
        defer pool_pop(pool);
        const arr = send(Id, cls_controller, sel.controllers) orelse return 0;
        const total = send(usize, arr, sel.count);
        const n = @min(total, out.len);
        for (0..n) |i| {
            const ctrl = send1(Id, usize, arr, sel.@"objectAtIndex:", i);
            _ = send(Id, ctrl, sel.retain);
            out[i] = @intFromPtr(ctrl);
        }
        return total;
    }

    fn release(h: Handle) void {
        const pool = pool_push();
        defer pool_pop(pool);
        send(void, @ptrFromInt(h), sel.release);
    }

    fn info(h: Handle, out: *Info) void {
        const pool = pool_push();
        defer pool_pop(pool);
        const ctrl: Id = @ptrFromInt(h);
        out.* = .{};
        out.profile = if (send(Id, ctrl, sel.extendedGamepad) != null)
            .extended
        else if (send(Id, ctrl, sel.microGamepad) != null)
            .micro
        else
            .none;
        if (send(Id, ctrl, sel.vendorName)) |s| {
            if (send(?[*:0]const u8, s, sel.UTF8String)) |c| out.setName(std.mem.span(c));
        }
        if (responds(ctrl, sel.productCategory)) {
            if (send(Id, ctrl, sel.productCategory)) |s| {
                if (send(?[*:0]const u8, s, sel.UTF8String)) |c| out.setCategory(std.mem.span(c));
            }
        }
    }

    fn read(h: Handle, out: *RawState) void {
        const pool = pool_push();
        defer pool_pop(pool);
        const ctrl: Id = @ptrFromInt(h);
        out.* = .{};
        if (send(Id, ctrl, sel.extendedGamepad)) |p| {
            out.a = pressed(p, sel.buttonA, false);
            out.b = pressed(p, sel.buttonB, false);
            out.x = pressed(p, sel.buttonX, false);
            out.y = pressed(p, sel.buttonY, false);
            out.left_shoulder = pressed(p, sel.leftShoulder, false);
            out.right_shoulder = pressed(p, sel.rightShoulder, false);
            out.left_thumb = pressed(p, sel.leftThumbstickButton, true);
            out.right_thumb = pressed(p, sel.rightThumbstickButton, true);
            out.menu = pressed(p, sel.buttonMenu, true);
            out.options = pressed(p, sel.buttonOptions, true);
            out.home = pressed(p, sel.buttonHome, true);
            readDpad(p, out);
            out.left_x = stickAxis(p, sel.leftThumbstick, sel.xAxis);
            out.left_y = stickAxis(p, sel.leftThumbstick, sel.yAxis);
            out.right_x = stickAxis(p, sel.rightThumbstick, sel.xAxis);
            out.right_y = stickAxis(p, sel.rightThumbstick, sel.yAxis);
            out.left_trigger = buttonValue(p, sel.leftTrigger);
            out.right_trigger = buttonValue(p, sel.rightTrigger);
        } else if (send(Id, ctrl, sel.microGamepad)) |p| {
            // Siri Remote: touch surface as d-pad and left stick.
            out.a = pressed(p, sel.buttonA, false);
            out.x = pressed(p, sel.buttonX, false);
            out.menu = pressed(p, sel.buttonMenu, true);
            readDpad(p, out);
            out.left_x = stickAxis(p, sel.dpad, sel.xAxis);
            out.left_y = stickAxis(p, sel.dpad, sel.yAxis);
        }
    }

    const provider: Provider = .{ .list = &list, .release = &release, .info = &info, .read = &read };
};

// ── State ──────────────────────────────────────────────────────────────

const Pad = struct {
    /// The tracked controller (one reference held); 0 when disconnected.
    handle: Handle = 0,
    /// Live: the controller is in `+[GCController controllers]`.
    connected: bool = false,
    /// What `pollEvents` last delivered for this slot (edge-ack state).
    reported: bool = false,
    /// Live transitions not delivered yet: 0, 1 or 2 (a connect then a
    /// disconnect while `out` had no room). Always `reported` toggled
    /// `pending` times equals `connected`, except while `waiting`. A slot is
    /// reused only once this is 0, so it never goes past 2.
    pending: u8 = 0,
    /// Connected with no profile yet: `update()` frames left before its
    /// connect edge is queued anyway (`PROFILE_WAIT_FRAMES`). While nonzero,
    /// the connect is held back from `pending`, so the event carries the
    /// real class once the profile attaches.
    waiting: u8 = 0,
    class: SourceClass = .unknown,
    type_hint: TypeHint = .unknown,
    name: [NAME_CAPACITY]u8 = @splat(0),
    name_len: usize = 0,
    /// Latest sample; zero while disconnected.
    raw: RawState = .{},
    prev_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    cur_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    axes: [AXIS_COUNT]f32 = @splat(0),

    fn nameSlice(self: *const Pad) []const u8 {
        return self.name[0..self.name_len];
    }
};

var pads: [MAX_PADS]Pad = @splat(.{});
var provider: ?Provider = null;
var initialized: bool = false;

pub fn init() void {
    if (initialized) return;
    initialized = true;
    if (provider != null) return; // a test installed a fake
    if (!Objc.load()) {
        if (comptime is_apple)
            std.log.scoped(.gamepad).warn("GameController.framework not available; Apple gamepads disabled", .{});
        return;
    }
    provider = Objc.provider;
}

pub fn deinit() void {
    if (provider) |p| {
        // Each `release` runs in its own autorelease pool (see `Objc`).
        for (&pads) |*pad| if (pad.handle != 0) p.release(pad.handle);
    }
    provider = null;
    pads = @splat(.{});
    initialized = false;
}

fn bumpPending(p: *Pad) void {
    p.pending = if (p.pending == 2) 1 else p.pending + 1;
}

fn slotOf(h: Handle) ?usize {
    for (&pads, 0..) |*p, i| {
        if (p.connected and p.handle == h) return i;
    }
    return null;
}

/// Lowest slot with no pad and no undelivered edge.
fn freeSlot() ?usize {
    for (&pads, 0..) |*p, i| {
        if (!p.connected and p.pending == 0) return i;
    }
    return null;
}

/// Read a controller's profile, name and category into its slot.
fn identify(prov: Provider, h: Handle, p: *Pad) void {
    var info: Info = .{};
    prov.info(h, &info);
    p.class = classify(info.profile);
    p.type_hint = typeHintFor(&info);
    p.name_len = copyInto(&p.name, info.nameSlice());
}

/// Diff `+[GCController controllers]` against the tracked pads, and with
/// `sample` read every tracked pad's elements. Updates `connected`,
/// `handle`, identity and `raw` only; `update()` derives the state.
fn refresh(sample: bool) void {
    const prov = provider orelse return;
    var buf: [LIST_CAPACITY]Handle = undefined;
    const total = prov.list(&buf);
    const listed = buf[0..@min(total, buf.len)];

    // Disconnects. With more controllers than fit in `buf`, a pad missing
    // from it may just be past the end, so none is dropped this time.
    if (total <= buf.len) {
        for (&pads) |*p| {
            if (!p.connected) continue;
            if (std.mem.indexOfScalar(Handle, listed, p.handle) != null) continue;
            prov.release(p.handle);
            p.handle = 0;
            p.connected = false;
            p.raw = .{};
            if (p.waiting > 0) {
                // Its connect was never queued: nothing to report.
                p.waiting = 0;
                continue;
            }
            bumpPending(p);
        }
    }

    // Connects, and sampling.
    for (listed) |h| {
        if (slotOf(h)) |i| {
            prov.release(h); // already holds one
            const p = &pads[i];
            // A profile can attach just after the controller is listed:
            // until one shows up, ask again on every refresh.
            if (p.class == .unknown) identify(prov, h, p);
            if (p.waiting > 0) {
                // Queue the held-back connect once the profile is known, or
                // as `.unknown` when the wait runs out (only `update()`
                // counts frames).
                if (p.class != .unknown) {
                    p.waiting = 0;
                } else if (sample) {
                    p.waiting -= 1;
                }
                if (p.waiting == 0) bumpPending(p);
            }
            if (sample) prov.read(h, &p.raw);
            continue;
        }
        const i = freeSlot() orelse {
            prov.release(h); // every slot busy: ignored until one frees
            continue;
        };
        const p = &pads[i];
        identify(prov, h, p);
        p.handle = h;
        p.connected = true;
        p.raw = .{};
        // A reused slot still holds the last pad's snapshots: drained twice
        // with no update() between, the new pad would read them as its own
        // and lose its first press.
        p.prev_buttons = @splat(false);
        p.cur_buttons = @splat(false);
        p.axes = @splat(0);
        if (sample) prov.read(h, &p.raw);
        if (p.class == .unknown) {
            p.waiting = PROFILE_WAIT_FRAMES;
        } else {
            bumpPending(p);
        }
    }
}

/// Drain hotplug edges: every undelivered transition of every slot, in
/// order. A slot's delivered state advances only when its event fits in
/// `out`, so an edge that doesn't fit re-fires next call; a pad that
/// connects and disconnects before the drain still yields both events.
pub fn pollEvents(out: []GamepadEvent) usize {
    if (!initialized) init();
    refresh(false);
    var written: usize = 0;
    for (&pads, 0..) |*p, i| {
        while (p.pending > 0) : (p.pending -= 1) {
            if (written == out.len) return written;
            const slot: u32 = @intCast(i);
            const connecting = !p.reported;
            if (connecting) {
                var ev = GamepadEvent.connected(slot, p.nameSlice());
                ev.source_class = p.class;
                ev.type_hint = p.type_hint;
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

/// Snapshot of the connected pads. Diffs the controller list first, so it
/// matches what GameController lists right now, even before the first
/// frame. GameController finds pads asynchronously, so at launch that list
/// is empty and pads already plugged in show up a few frames later (as
/// connect events too). The hotplug edge-ack state (`reported`) is left to
/// `pollEvents`.
pub fn describe(out: []GamepadDescription) usize {
    if (!initialized) init();
    refresh(false);
    var n: usize = 0;
    for (&pads, 0..) |*p, i| {
        if (n == out.len) break;
        if (!p.connected) continue;
        var d = GamepadDescription{
            .slot = @intCast(i),
            .connected = true,
            .source_class = p.class,
            .type_hint = p.type_hint,
        };
        d.setName(p.nameSlice());
        out[n] = d;
        n += 1;
    }
    return n;
}

/// Once per frame: rotate the edge snapshots, sample the pads, and derive
/// canonical buttons and axes. A pad reads idle until its connect has been
/// delivered by `pollEvents`: a pad first seen here is not known to the
/// game yet, so its held buttons wait, and read as press edges on the first
/// frame after the connect is delivered.
pub fn update() void {
    if (!initialized) init();
    for (&pads) |*p| p.prev_buttons = p.cur_buttons;
    refresh(true);
    for (&pads) |*p| {
        const raw: RawState = if (live(p)) p.raw else .{};
        p.cur_buttons = buttonsFrom(raw);
        p.axes = axesFrom(raw);
    }
}

/// Connected now, and its connect delivered.
fn live(p: *const Pad) bool {
    return p.connected and p.reported;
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

// ── Tests (every host, against a fake Provider) ────────────────────────

const testing = std.testing;
const cm = @import("../controller_manager.zig");

const Fake = struct {
    const N = 16;
    /// Controllers in `+[GCController controllers]` order; handle = index + 1.
    var present: [N]bool = @splat(false);
    var profile: [N]Profile = @splat(.extended);
    var names: [N][]const u8 = @splat("");
    var categories: [N][]const u8 = @splat("");
    var state: [N]RawState = @splat(.{});
    /// References held by the source, per controller.
    var refs: [N]i32 = @splat(0);
    var reads: [N]u32 = @splat(0);

    fn list(out: []Handle) usize {
        var total: usize = 0;
        for (present, 0..) |on, i| {
            if (!on) continue;
            if (total < out.len) {
                out[total] = i + 1;
                refs[i] += 1;
            }
            total += 1;
        }
        return total;
    }
    fn release(h: Handle) void {
        refs[h - 1] -= 1;
    }
    fn info(h: Handle, out: *Info) void {
        out.* = .{ .profile = profile[h - 1] };
        out.setName(names[h - 1]);
        out.setCategory(categories[h - 1]);
    }
    fn read(h: Handle, out: *RawState) void {
        reads[h - 1] += 1;
        out.* = state[h - 1];
    }
    fn install() void {
        deinit();
        present = @splat(false);
        profile = @splat(.extended);
        names = @splat("");
        categories = @splat("");
        state = @splat(.{});
        refs = @splat(0);
        reads = @splat(0);
        provider = .{ .list = &list, .release = &release, .info = &info, .read = &read };
        init();
    }
    /// Every reference taken was dropped.
    fn balanced() bool {
        for (refs) |r| if (r != 0) return false;
        return true;
    }
};

/// Deliver pending hotplug edges, as the driver does before `update()`.
fn drain() usize {
    var evs: [16]GamepadEvent = undefined;
    return pollEvents(&evs);
}

fn btn(b: Button) u32 {
    return mapping.buttonCode(b);
}

fn ax(a: Axis) u32 {
    return mapping.axisCode(a);
}

test "apple_gc: every element maps to its canonical button" {
    inline for (button_map) |m| {
        var raw: RawState = .{};
        @field(raw, m.field) = true;
        const held = buttonsFrom(raw);
        for (held, 0..) |down, code| {
            try testing.expectEqual(code == mapping.buttonCode(m.button), down);
        }
    }
    try testing.expect(buttonsFrom(.{ .a = true })[btn(.right_face_down)]);
    try testing.expect(buttonsFrom(.{ .y = true })[btn(.right_face_up)]);
    try testing.expect(buttonsFrom(.{ .home = true })[btn(.middle)]);
}

test "apple_gc: sticks in [-1, 1] with +Y down, triggers in [0, 1]" {
    const a = axesFrom(.{ .left_x = 1, .left_y = 1, .right_x = -1, .right_y = -1, .left_trigger = 1, .right_trigger = 0 });
    try testing.expectEqual(@as(f32, 1), a[ax(.left_x)]);
    try testing.expectEqual(@as(f32, -1), a[ax(.left_y)]); // stick pushed up
    try testing.expectEqual(@as(f32, -1), a[ax(.right_x)]);
    try testing.expectEqual(@as(f32, 1), a[ax(.right_y)]); // stick pulled down
    try testing.expectEqual(@as(f32, 1), a[ax(.left_trigger)]);
    try testing.expectEqual(@as(f32, 0), a[ax(.right_trigger)]);
    const clamped = axesFrom(.{ .left_x = 1.5, .right_trigger = -0.2 });
    try testing.expectEqual(@as(f32, 1), clamped[ax(.left_x)]);
    try testing.expectEqual(@as(f32, 0), clamped[ax(.right_trigger)]);
}

test "apple_gc: a trigger past the threshold also reads as its button" {
    try testing.expect(buttonsFrom(.{ .left_trigger = 0.8 })[btn(.left_trigger_2)]);
    try testing.expect(!buttonsFrom(.{ .left_trigger = 0.3 })[btn(.left_trigger_2)]);
    try testing.expect(buttonsFrom(.{ .right_trigger = 1 })[btn(.right_trigger_2)]);
}

test "apple_gc: class from the profile, type hint from category then name" {
    try testing.expectEqual(SourceClass.gamepad, classify(.extended));
    try testing.expectEqual(SourceClass.dpad_remote, classify(.micro));
    try testing.expectEqual(SourceClass.unknown, classify(.none));

    var i: Info = .{ .profile = .extended };
    i.setName("Wireless Controller");
    i.setCategory("DualSense");
    try testing.expectEqual(TypeHint.playstation, typeHintFor(&i));
    i.setName("Xbox Wireless Controller");
    i.setCategory("");
    try testing.expectEqual(TypeHint.xbox, typeHintFor(&i));
    i.setName("Pro Controller");
    i.setCategory("Switch Pro Controller");
    try testing.expectEqual(TypeHint.nintendo, typeHintFor(&i));
    i.setName("Some MFi Pad");
    i.setCategory("MFi");
    try testing.expectEqual(TypeHint.generic, typeHintFor(&i));
    // A non-brand category wins over a name that looks like PlayStation.
    i.setName("Wireless Controller");
    i.setCategory("MFi");
    try testing.expectEqual(TypeHint.generic, typeHintFor(&i));
    // With no category (before macOS 11 / iOS 14) the name decides.
    i.setCategory("");
    try testing.expectEqual(TypeHint.playstation, typeHintFor(&i));
    var remote: Info = .{ .profile = .micro };
    remote.setName("Remote");
    remote.setCategory("Siri Remote");
    try testing.expectEqual(TypeHint.unknown, typeHintFor(&remote));
}

test "apple_gc: connect and disconnect become events, with edge-ack" {
    Fake.install();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    Fake.present[5] = true;
    Fake.names[5] = "DualSense Wireless Controller";
    Fake.categories[5] = "DualSense";
    // No room: the edge is not lost, it re-fires on the next drain.
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(u32, 0), evs[0].slot); // lowest free slot
    try testing.expectEqualStrings("DualSense Wireless Controller", evs[0].nameSlice());
    try testing.expectEqual(TypeHint.playstation, evs[0].type_hint);
    try testing.expectEqual(SourceClass.gamepad, evs[0].source_class);
    try testing.expectEqual(@as(?[16]u8, null), evs[0].guid);
    try testing.expect(isAvailable(0));
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs)); // delivered once

    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs));
    try testing.expectEqual(@as(u32, 0), descs[0].slot);
    try testing.expectEqualStrings("DualSense Wireless Controller", descs[0].nameSlice());

    Fake.present[5] = false;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(u32, 0), evs[0].slot);
    try testing.expect(!isAvailable(0));
    try testing.expectEqual(@as(usize, 0), describe(&descs));
    try testing.expect(Fake.balanced());
}

test "apple_gc: the Siri Remote is a dpad_remote and reads through the micro profile" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    Fake.profile[0] = .micro;
    Fake.names[0] = "Remote";
    Fake.state[0] = .{ .a = true, .dpad_up = true, .left_y = 1 };
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(SourceClass.dpad_remote, evs[0].source_class);
    try testing.expectEqual(TypeHint.unknown, evs[0].type_hint);
    update();
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
    try testing.expect(isButtonDown(0, btn(.left_face_up)));
    try testing.expectEqual(@as(f32, -1), axisValue(0, ax(.left_y)));
}

test "apple_gc: a profile that attaches after the connect is picked up" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    Fake.profile[0] = .none;
    Fake.names[0] = "Xbox Wireless Controller";
    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs));
    try testing.expectEqual(SourceClass.unknown, descs[0].source_class);

    // The extended profile shows up before the connect is drained: the
    // event already carries it.
    Fake.profile[0] = .extended;
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(SourceClass.gamepad, evs[0].source_class);
    try testing.expectEqual(TypeHint.xbox, evs[0].type_hint);

    // A known profile is not read again.
    Fake.profile[0] = .micro;
    try testing.expectEqual(@as(usize, 1), describe(&descs));
    try testing.expectEqual(SourceClass.gamepad, descs[0].source_class);
}

test "apple_gc: a pad listed before its profile reaches ControllerManager with its real class (#23)" {
    Fake.install();
    defer deinit();
    var manager = cm.ControllerManager(MAX_PADS, 4).init(.{});
    var evs: [4]GamepadEvent = undefined;

    Fake.present[0] = true;
    Fake.profile[0] = .none;
    Fake.names[0] = "Xbox Wireless Controller";

    // Frames go by with no profile: the connect is held back, and the pad
    // reads idle (the game does not know it yet).
    for (0..3) |_| {
        try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
        update();
    }
    try testing.expect(!isAvailable(0));

    // The profile attaches: the next drain delivers the connect with it,
    // and the manager keeps that identity.
    Fake.profile[0] = .extended;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(SourceClass.gamepad, evs[0].source_class);
    try testing.expectEqual(TypeHint.xbox, evs[0].type_hint);
    manager.onConnected(evs[0]);
    var infos: [4]cm.ControllerInfo = undefined;
    try testing.expectEqual(@as(usize, 1), manager.availableControllers(&infos));
    try testing.expectEqual(SourceClass.gamepad, infos[0].source_class);
    try testing.expectEqual(TypeHint.xbox, infos[0].type_hint);
    update();
    try testing.expect(isAvailable(0));
}

test "apple_gc: a pad that never gets a profile still connects, as unknown, after the wait" {
    Fake.install();
    defer deinit();
    var evs: [4]GamepadEvent = undefined;

    Fake.present[0] = true;
    Fake.profile[0] = .none;
    for (0..PROFILE_WAIT_FRAMES) |_| {
        try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
        update();
    }
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(SourceClass.unknown, evs[0].source_class);
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
}

test "apple_gc: a pad unplugged while it waits for a profile reports nothing" {
    Fake.install();
    defer deinit();
    var evs: [4]GamepadEvent = undefined;

    Fake.present[0] = true;
    Fake.profile[0] = .none;
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
    update();
    Fake.present[0] = false;
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
    for (0..PROFILE_WAIT_FRAMES + 1) |_| update();
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));
    try testing.expect(Fake.balanced());

    // The slot is free again: the next pad takes slot 0.
    Fake.present[1] = true;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(@as(u32, 0), evs[0].slot);
}

test "apple_gc: several pads take the lowest free slots, freed after the disconnect is delivered" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    Fake.present[1] = true;
    Fake.present[2] = true;
    try testing.expectEqual(@as(usize, 3), drain());

    // The middle pad leaves; its disconnect is not delivered yet, so a new
    // pad must not take its slot.
    Fake.present[1] = false;
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    Fake.present[3] = true;
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(u32, 1), evs[0].slot);
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[1].kind);
    try testing.expectEqual(@as(u32, 3), evs[1].slot);

    // Now slot 1 is free again.
    Fake.present[4] = true;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(@as(u32, 1), evs[0].slot);
    try testing.expect(!Fake.balanced()); // four pads still held
    deinit();
    try testing.expect(Fake.balanced());
}

test "apple_gc: more pads than slots are ignored until a slot frees" {
    Fake.install();
    defer deinit();

    for (0..MAX_PADS + 2) |i| Fake.present[i] = true;
    try testing.expectEqual(@as(usize, MAX_PADS), drain());
    Fake.present[0] = false;
    var evs: [4]GamepadEvent = undefined;
    // The disconnect frees slot 0 only once delivered; the next refresh
    // gives it to a waiting pad.
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(u32, 0), evs[0].slot);
    deinit();
    try testing.expect(Fake.balanced());
}

test "apple_gc: describe is current before the first frame and keeps hotplug edges" {
    Fake.install();
    defer deinit();

    Fake.present[3] = true;
    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs)); // no frame yet

    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);

    Fake.present[3] = false;
    try testing.expectEqual(@as(usize, 0), describe(&descs));
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
}

test "apple_gc: a connect that did not fit is still delivered after a quick unplug" {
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
    Fake.present[0] = true;
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    Fake.present[0] = false;
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[1].kind);
    try testing.expect(!isAvailable(0));
    try testing.expect(Fake.balanced());
}

test "apple_gc: a pad found by update() reads idle until its connect is delivered" {
    Fake.install();
    defer deinit();

    _ = drain();
    // The pad arrives between pollEvents and update: update() sees it first.
    Fake.present[1] = true;
    Fake.state[1] = .{ .a = true, .left_x = 1 };
    update();
    try testing.expect(!isAvailable(0));
    try testing.expect(!isButtonDown(0, btn(.right_face_down)));
    try testing.expect(!isButtonPressed(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.left_x)));

    // Next frame: the connect is delivered, then the held A is a press.
    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isAvailable(0));
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 1), axisValue(0, ax(.left_x)));
}

test "apple_gc: a pad reusing a slot between two drains starts from idle" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    Fake.state[0] = .{ .a = true, .left_x = 1 };
    _ = drain();
    update();
    try testing.expect(isButtonDown(0, btn(.right_face_down)));

    // The caller drains until empty before update(): the first call
    // delivers A's disconnect, the second gives slot 0 to B and its connect.
    Fake.present[0] = false;
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    Fake.present[1] = true;
    Fake.state[1] = .{ .a = true };
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(u32, 0), evs[0].slot);
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    // B shows none of A's state, and its held A is a press on its first frame.
    try testing.expect(!isButtonDown(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.left_x)));
    update();
    try testing.expect(isButtonDown(0, btn(.right_face_down)));
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.left_x)));
}

test "apple_gc: only update() samples the elements" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    _ = drain();
    var descs: [4]GamepadDescription = undefined;
    _ = describe(&descs);
    try testing.expectEqual(@as(u32, 0), Fake.reads[0]);
    update();
    try testing.expectEqual(@as(u32, 1), Fake.reads[0]);
}

test "apple_gc: button down and pressed edges, axes, across updates" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    Fake.state[0] = .{ .a = true, .left_x = 1 };
    _ = drain();
    update();
    try testing.expect(isButtonDown(0, btn(.right_face_down)));
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 1), axisValue(0, ax(.left_x)));

    update(); // still held: down, but no new press edge
    try testing.expect(isButtonDown(0, btn(.right_face_down)));
    try testing.expect(!isButtonPressed(0, btn(.right_face_down)));

    Fake.state[0] = .{};
    update();
    try testing.expect(!isButtonDown(0, btn(.right_face_down)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.left_x)));

    // Out-of-range queries read idle.
    try testing.expect(!isAvailable(MAX_PADS));
    try testing.expect(!isButtonDown(0, MAX_CANONICAL_BUTTON + 1));
    try testing.expectEqual(@as(f32, 0), axisValue(0, AXIS_COUNT));
}

test "apple_gc: a disconnected pad reads idle" {
    Fake.install();
    defer deinit();

    Fake.present[0] = true;
    Fake.state[0] = .{ .b = true, .right_trigger = 1 };
    _ = drain();
    update();
    try testing.expect(isButtonDown(0, btn(.right_face_right)));
    Fake.present[0] = false;
    update();
    try testing.expect(!isAvailable(0));
    try testing.expect(!isButtonDown(0, btn(.right_face_right)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.right_trigger)));
    try testing.expect(Fake.balanced());
}

test "apple_gc: the real bridge loads on Apple hosts and reads idle elsewhere" {
    deinit();
    defer deinit();
    init();
    update();
    var evs: [16]GamepadEvent = undefined;
    const n = pollEvents(&evs);
    var descs: [16]GamepadDescription = undefined;
    const d = describe(&descs);
    if (comptime !is_apple) {
        try testing.expectEqual(@as(usize, 0), n);
        try testing.expectEqual(@as(usize, 0), d);
        try testing.expect(!isAvailable(0));
    } else {
        // On a Mac the real GameController runs: whatever is attached, every
        // connect is delivered and describe agrees with it.
        try testing.expect(provider != null);
        try testing.expect(d <= n);
    }
}
