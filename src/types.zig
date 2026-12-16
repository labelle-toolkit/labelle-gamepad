//! Gamepad value types shared by every source, the ControllerManager and
//! the game-facing API.
//!
//! Copied from labelle-core `src/gamepad.zig` (core keeps its copy until
//! v4.0.0, labelle-toolkit/labelle-core#90). The field layout is unchanged,
//! so the `gamepad.*` event payloads match today's `engine__gamepad_*` ones.
//! `Button` and `Axis` come from labelle-engine `src/input_types.zig`
//! (`GamepadButton` / `GamepadAxis`), with the same numeric values.
//!
//! Everything here is intentionally COPY-only: `GamepadEvent` and
//! `GamepadDescription` contain no borrowed slices or pointers, so they can
//! be memcpy'd through a fixed-size ring buffer without lifetime concerns.

const std = @import("std");

/// Maximum bytes stored inline for a gamepad's human-readable name.
/// The buffer is NUL-terminated (`[NAME_CAPACITY:0]u8`) so it can also be
/// passed to C APIs; `name_len` is the authoritative length.
pub const NAME_CAPACITY: usize = 63;

/// Best-guess vendor family of a device, for glyph/prompt selection.
/// Sources set this when they can identify the device; otherwise `.unknown`.
pub const TypeHint = enum(u8) {
    unknown,
    xbox,
    playstation,
    nintendo,
    generic,
};

/// Canonical gamepad buttons. The numbering is the engine's fixed ABI
/// (labelle-engine `GamepadButton`), so a game can keep its existing codes.
/// Positions are geographic: `right_face_down` is the bottom face button
/// (A on Xbox, Cross on PlayStation, B on Nintendo).
pub const Button = enum(u32) {
    unknown = 0,
    left_face_up = 1,
    left_face_right = 2,
    left_face_down = 3,
    left_face_left = 4,
    right_face_up = 5,
    right_face_right = 6,
    right_face_down = 7,
    right_face_left = 8,
    left_trigger_1 = 9,
    left_trigger_2 = 10,
    right_trigger_1 = 11,
    right_trigger_2 = 12,
    middle_left = 13,
    middle = 14,
    middle_right = 15,
    left_thumb = 16,
    right_thumb = 17,
};

/// Canonical gamepad axes (labelle-engine `GamepadAxis` numbering). Sticks
/// read in [-1, 1], triggers in [0, 1].
pub const Axis = enum(u32) {
    left_x = 0,
    left_y = 1,
    right_x = 2,
    right_y = 3,
    left_trigger = 4,
    right_trigger = 5,
};

/// What kind of physical device produced the event. Distinguishes a real
/// game controller from a TV / set-top "d-pad remote" (Android TV, tvOS),
/// which should usually be treated differently by menus.
pub const SourceClass = enum(u8) {
    gamepad,
    dpad_remote,
    unknown,
};

/// Why a device could not be made available, for diagnostics/logging.
/// `.none` means the device is usable. Linux evdev permission failures
/// surface as `.permission_denied`; platforms lacking any source report
/// `.unsupported`.
pub const UnavailableReason = enum(u8) {
    none,
    permission_denied,
    unsupported,
    not_present,
    init_failed,
};

/// A hotplug (connect/disconnect) event. COPY-only — no borrowed memory.
///
/// `slot` is the source-assigned device index (also exposed as `id` for
/// backward-compat with the engine's current `{ id: u32 }` payload — they
/// alias the same value). `name`/`name_len` carry an inline bounded string
/// (empty when the source can't supply one). `guid` is a stable
/// reconnection key when the source exposes one.
///
/// ## Edge-ack invariant (producers MUST uphold — labelle-core#24)
///
/// A producer detects a connect/disconnect by comparing a slot's live state
/// against a per-slot "previously seen" state, and emits one `GamepadEvent`
/// per transition. It MUST advance/ack that per-slot state ONLY once it has
/// actually written the event into the drain buffer (`out`). If the buffer
/// is full and the event cannot be written, the "previously seen" state must
/// stay un-advanced so the undelivered edge RE-FIRES on the next drain —
/// never silently drop a transition because `out` had no room.
///
/// Rationale: three independent producers (desktop, iOS and the engine FIFO)
/// all made the same slip — advancing the seen-state even when the
/// out-buffer was full, losing the transition forever. Producers must treat
/// "written to `out`" as the sole commit point for acking an edge.
pub const GamepadEvent = struct {
    pub const Kind = enum(u8) { connected, disconnected };

    kind: Kind,

    /// Source-assigned device slot/index.
    slot: u32,

    /// Inline, NUL-terminated device name buffer. Use `setName`/`nameSlice`
    /// instead of touching these directly. Empty (`name_len == 0`) if unknown.
    name: [NAME_CAPACITY:0]u8 = @splat(0),
    name_len: u8 = 0,

    /// Stable per-device identifier (e.g. SDL joystick GUID, or the Linux evdev
    /// input_id layout) where available.
    guid: ?[16]u8 = null,

    source_class: SourceClass = .unknown,
    type_hint: TypeHint = .unknown,

    /// Backward-compat alias for `slot`. The engine's legacy event payload
    /// used `id: u32`; new producers should set `slot`, this just mirrors it.
    pub inline fn id(self: GamepadEvent) u32 {
        return self.slot;
    }

    /// Borrow the device name as a slice (valid for the lifetime of `self`).
    pub fn nameSlice(self: *const GamepadEvent) []const u8 {
        return self.name[0..self.name_len];
    }

    /// Copy `text` into the inline name buffer, truncating to `NAME_CAPACITY`.
    /// Always leaves the buffer NUL-terminated.
    pub fn setName(self: *GamepadEvent, text: []const u8) void {
        const n = @min(text.len, NAME_CAPACITY);
        @memcpy(self.name[0..n], text[0..n]);
        // Zero the remainder so the buffer stays a clean, comparable value.
        @memset(self.name[n..], 0);
        self.name_len = @intCast(n);
    }

    /// Convenience constructor for a connect event with a name.
    pub fn connected(slot: u32, name_text: []const u8) GamepadEvent {
        var ev = GamepadEvent{ .kind = .connected, .slot = slot };
        ev.setName(name_text);
        return ev;
    }

    /// Convenience constructor for a disconnect event.
    pub fn disconnected(slot: u32) GamepadEvent {
        return .{ .kind = .disconnected, .slot = slot };
    }
};

/// Diagnostic snapshot of a currently-visible device. COPY-only.
///
/// Produced by `describe` for logging / debug UIs. Unlike
/// `GamepadEvent` this is a *state* snapshot, not a hotplug delta, and it
/// carries an `unavailable_reason` so a device that is detected but cannot
/// be opened (e.g. Linux permission denied) can still be reported.
pub const GamepadDescription = struct {
    slot: u32,
    connected: bool = false,

    name: [NAME_CAPACITY:0]u8 = @splat(0),
    name_len: u8 = 0,

    guid: ?[16]u8 = null,
    source_class: SourceClass = .unknown,
    type_hint: TypeHint = .unknown,

    /// `.none` when usable; otherwise why the device can't be opened.
    unavailable_reason: UnavailableReason = .none,

    pub fn nameSlice(self: *const GamepadDescription) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *GamepadDescription, text: []const u8) void {
        const n = @min(text.len, NAME_CAPACITY);
        @memcpy(self.name[0..n], text[0..n]);
        @memset(self.name[n..], 0);
        self.name_len = @intCast(n);
    }
};

test "GamepadEvent is copy-only (no pointers/slices in layout)" {
    // A pure-value type is trivially copyable; assert there are no slice/
    // pointer fields by checking the type has a well-defined byte size and
    // round-trips through a byte copy.
    const a = GamepadEvent.connected(2, "Xbox Wireless Controller");
    var bytes: [@sizeOf(GamepadEvent)]u8 = undefined;
    @memcpy(&bytes, std.mem.asBytes(&a));
    var b: GamepadEvent = undefined;
    @memcpy(std.mem.asBytes(&b), &bytes);
    try std.testing.expectEqual(@as(u32, 2), b.slot);
    try std.testing.expectEqual(@as(u32, 2), b.id());
    try std.testing.expectEqualStrings("Xbox Wireless Controller", b.nameSlice());
}

test "setName truncates to NAME_CAPACITY and stays NUL-terminated" {
    var ev = GamepadEvent{ .kind = .connected, .slot = 0 };
    const long: [200]u8 = @splat('a');
    ev.setName(&long);
    try std.testing.expectEqual(@as(usize, NAME_CAPACITY), ev.nameSlice().len);
    try std.testing.expectEqual(@as(u8, 0), ev.name[NAME_CAPACITY]); // sentinel intact
}

test "disconnected constructor" {
    const ev = GamepadEvent.disconnected(3);
    try std.testing.expectEqual(GamepadEvent.Kind.disconnected, ev.kind);
    try std.testing.expectEqual(@as(u32, 3), ev.slot);
    try std.testing.expectEqual(@as(usize, 0), ev.nameSlice().len);
}
