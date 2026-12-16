//! Test doubles: a game that records the events the plugin emits, and a
//! scripted source.
//!
//! `FakeGame.emitEngineEvent` mirrors the engine's: the tag must be a field
//! of `GameEvents` (here built from the plugin's `Events`, named exactly as
//! the assembler names them, `gamepad__<event>`), and the anonymous payload
//! is copied field by field into the declared payload type. A payload that
//! does not match the declared event fails to compile, as it would in a game.

const std = @import("std");
const gamepad = @import("gamepad");

pub const GameEvents = union(enum) {
    gamepad__connected: gamepad.Events.connected,
    gamepad__disconnected: gamepad.Events.disconnected,
    gamepad__controller_available: gamepad.Events.controller_available,
    gamepad__controller_removed: gamepad.Events.controller_removed,
    gamepad__player_joined: gamepad.Events.player_joined,
    gamepad__player_controller_lost: gamepad.Events.player_controller_lost,
    gamepad__player_controller_restored: gamepad.Events.player_controller_restored,
};

pub const FakeGame = struct {
    events: [256]GameEvents = undefined,
    len: usize = 0,
    paused: bool = false,
    clock: f64 = 0,

    pub fn emitEngineEvent(self: *FakeGame, comptime tag: []const u8, payload: anytype) void {
        if (comptime !@hasField(GameEvents, tag)) return; // engine: folds away
        const P = @FieldType(GameEvents, tag);
        var typed: P = undefined;
        const info = @typeInfo(P).@"struct";
        inline for (info.field_names, info.field_attrs) |name, attrs| {
            if (comptime @hasField(@TypeOf(payload), name)) {
                @field(typed, name) = @field(payload, name);
            } else if (comptime attrs.default_value_ptr != null) {
                @field(typed, name) = @as(*const @FieldType(P, name), @ptrCast(@alignCast(attrs.default_value_ptr.?))).*;
            } else {
                @compileError("missing field '" ++ name ++ "' for " ++ tag);
            }
        }
        self.events[self.len] = @unionInit(GameEvents, tag, typed);
        self.len += 1;
    }

    pub fn setPaused(self: *FakeGame, paused: bool) void {
        self.paused = paused;
    }

    pub fn isPaused(self: *const FakeGame) bool {
        return self.paused;
    }

    pub fn elapsedSeconds(self: *const FakeGame) f64 {
        return self.clock;
    }

    pub fn clear(self: *FakeGame) void {
        self.len = 0;
    }

    pub fn count(self: *const FakeGame, comptime tag: std.meta.Tag(GameEvents)) usize {
        var n: usize = 0;
        for (self.events[0..self.len]) |ev| {
            if (ev == tag) n += 1;
        }
        return n;
    }

    pub fn last(self: *const FakeGame, comptime tag: std.meta.Tag(GameEvents)) ?@FieldType(GameEvents, @tagName(tag)) {
        var i = self.len;
        while (i > 0) {
            i -= 1;
            if (self.events[i] == tag) return @field(self.events[i], @tagName(tag));
        }
        return null;
    }
};

/// A source driven by the test: queue hotplug edges with `connect` /
/// `disconnect`, set held buttons and axes with `hold` / `setAxis`.
pub const ScriptedSource = struct {
    pub const name = "scripted";
    pub const SLOTS = 8;

    var queue: [128]gamepad.GamepadEvent = undefined;
    var queued: usize = 0;
    var present: [SLOTS]bool = @splat(false);
    var held: [SLOTS][gamepad.mapping.MAX_CANONICAL_BUTTON + 1]bool = @splat(@splat(false));
    var prev: [SLOTS][gamepad.mapping.MAX_CANONICAL_BUTTON + 1]bool = @splat(@splat(false));
    var cur: [SLOTS][gamepad.mapping.MAX_CANONICAL_BUTTON + 1]bool = @splat(@splat(false));
    var axes: [SLOTS][gamepad.mapping.AXIS_COUNT]f32 = @splat(@splat(0));
    pub var init_calls: usize = 0;
    pub var update_calls: usize = 0;

    pub fn reset() void {
        queued = 0;
        present = @splat(false);
        held = @splat(@splat(false));
        prev = @splat(@splat(false));
        cur = @splat(@splat(false));
        axes = @splat(@splat(0));
        init_calls = 0;
        update_calls = 0;
    }

    pub fn connect(slot: u32, dev_name: []const u8, guid: ?[16]u8) void {
        var ev = gamepad.GamepadEvent.connected(slot, dev_name);
        ev.guid = guid;
        ev.source_class = .gamepad;
        ev.type_hint = gamepad.typeHintFromName(dev_name);
        queue[queued] = ev;
        queued += 1;
        present[slot] = true;
    }

    pub fn disconnect(slot: u32) void {
        queue[queued] = gamepad.GamepadEvent.disconnected(slot);
        queued += 1;
        present[slot] = false;
        held[slot] = @splat(false);
    }

    pub fn hold(slot: u32, button: gamepad.Button, down: bool) void {
        held[slot][@backingInt(button)] = down;
    }

    pub fn setAxis(slot: u32, axis: gamepad.Axis, v: f32) void {
        axes[slot][@backingInt(axis)] = v;
    }

    pub fn init() void {
        init_calls += 1;
    }

    pub fn deinit() void {}

    pub fn pollEvents(out: []gamepad.GamepadEvent) usize {
        const n = @min(out.len, queued);
        @memcpy(out[0..n], queue[0..n]);
        // Edge-ack: only what was written leaves the queue.
        std.mem.copyForwards(gamepad.GamepadEvent, queue[0 .. queued - n], queue[n..queued]);
        queued -= n;
        return n;
    }

    pub fn describe(out: []gamepad.GamepadDescription) usize {
        var n: usize = 0;
        for (present, 0..) |p, slot| {
            if (!p or n >= out.len) continue;
            out[n] = .{ .slot = @intCast(slot), .connected = true };
            n += 1;
        }
        return n;
    }

    pub fn update() void {
        update_calls += 1;
        prev = cur;
        cur = held;
    }

    pub fn isAvailable(slot: u32) bool {
        return slot < SLOTS and present[slot];
    }

    pub fn isButtonDown(slot: u32, button: u32) bool {
        if (slot >= SLOTS or button > gamepad.mapping.MAX_CANONICAL_BUTTON) return false;
        return cur[slot][button];
    }

    pub fn isButtonPressed(slot: u32, button: u32) bool {
        if (slot >= SLOTS or button > gamepad.mapping.MAX_CANONICAL_BUTTON) return false;
        return cur[slot][button] and !prev[slot][button];
    }

    pub fn axisValue(slot: u32, axis: u32) f32 {
        if (slot >= SLOTS or axis >= gamepad.mapping.AXIS_COUNT) return 0;
        return axes[slot][axis];
    }
};
