//! The per-frame driver: source → events → ControllerManager → events.
//!
//! One `pump(game)` per frame:
//!   1. drains the source's hotplug edges and emits `gamepad.connected` /
//!      `gamepad.disconnected` (the payloads of today's
//!      `engine__gamepad_connected` / `engine__gamepad_disconnected`),
//!   2. feeds the same edges to the ControllerManager,
//!   3. calls `Source.update()` so button/axis state and the
//!      `isButtonPressed` edges are fresh for this frame, then records
//!      which buttons are down on each slot, for the `isButtonReleased`
//!      edge (down at the previous update, up at this one; #45),
//!   4. advances the manager's debounce clock and emits its player-level
//!      events (`gamepad.controller_available`, `gamepad.player_joined`, …),
//!      applying the opt-in auto-pause.
//!
//! The driver is generic over the source and the manager so the tests can
//! run it with a scripted source and a fake game. The `game` argument is
//! duck-typed: it is a pointer to anything with
//! `emitEngineEvent(comptime tag, payload)` (the engine's generic, comptime-
//! gated event emit; it folds away when no flow listens to `tag`). The
//! optional `setPaused(bool)`, `isPaused() bool` and `elapsedSeconds() f64`
//! are used when present. Nothing here imports labelle-engine.
//!
//! ## When it runs
//!
//! Input must keep flowing on every frame, whatever the game's clock does
//! (pause menus, slow motion, and the auto-pause that lifts on reconnect).
//! The engine's always-run plugin phase, `Systems.frameBegin`, is not
//! released yet (labelle-toolkit/labelle-engine#957). Until it is, the
//! plugin bridges with the hooks that exist today. The generated loop runs,
//! per frame, `Systems.tick` only when `scaled_dt = dt * time_scale > 0`
//! (the gate is the time scale, NOT the paused flag: a game paused with
//! `setPaused(true)` at time_scale 1 still ticks plugins), then `g.tick`,
//! then the render pass with `Systems.renderMeshes`, which runs every
//! rendered frame. So `bridgeTick` always pumps and marks the frame, and
//! `bridgeRender` pumps only when no tick ran this frame, i.e. when the
//! time scale is 0. The source is pumped once per frame. The first
//! `frameBegin` call switches the bridge off for good.
//!
//! TODO(labelle-toolkit/labelle-engine#957): once every supported engine
//! calls `Systems.frameBegin`, drop the `tick`/`renderMeshes` bridge.

const std = @import("std");
const types = @import("types.zig");
const cm = @import("controller_manager.zig");
const mapping = @import("mapping.zig");

/// Hotplug edges drained per `pollEvents` call. The driver keeps draining
/// while a call fills the buffer, up to `max_drain_rounds` calls a frame.
pub const drain_capacity = 16;
pub const max_drain_rounds = 4;

/// Slots whose button state the driver records for `isButtonReleased`
/// (#45): the most any source tracks (the Linux source's 32). A slot at or
/// past this never reports a release.
pub const released_slots = 32;

/// One bit per canonical button code (0..`MAX_CANONICAL_BUTTON`).
const ButtonMask = u32;

comptime {
    if (mapping.MAX_CANONICAL_BUTTON >= @bitSizeOf(ButtonMask))
        @compileError("canonical button codes no longer fit the driver's button mask");
}

pub fn Driver(comptime Source: type, comptime Manager: type) type {
    return struct {
        const Self = @This();

        pub const SourceType = Source;
        pub const ManagerType = Manager;

        comptime {
            // One poll round adds at most `drain_capacity` manager events,
            // and `advance` at most one loss per player; both are drained
            // before the next batch can arrive.
            if (Manager.event_capacity < drain_capacity + Manager.capacity_players)
                @compileError("ControllerManager event buffer is smaller than one pump round");
        }

        manager: Manager = Manager.init(.{}),
        /// Opt-in: a real `player_controller_lost` pauses the game, and it
        /// resumes once every player has a controller again. Off by default.
        auto_pause_on_lost: bool = false,
        /// True while a pause is in effect that THIS driver started. A
        /// reconnect only lifts a pause the driver owns, never a pause the
        /// game set itself.
        auto_paused: bool = false,
        source_ready: bool = false,
        /// Set by the first `frameBegin`; turns the tick/renderMeshes bridge off.
        frame_begin_seen: bool = false,
        /// `bridgeTick` pumped this frame; `bridgeRender` clears it.
        ticked_this_frame: bool = false,
        /// Fallback clock for games without `elapsedSeconds()`.
        fallback_clock: f64 = 0,
        /// Buttons down on each slot at the previous and at the latest
        /// `Source.update()`, for `isButtonReleased` (#45). Cleared on every
        /// hotplug edge for the slot, so a disconnect, or a new pad in a
        /// reused slot, never reads as a release.
        down_prev: [released_slots]ButtonMask = @splat(0),
        down_now: [released_slots]ButtonMask = @splat(0),

        pub fn init(self: *Self) void {
            if (self.source_ready) return;
            Source.init();
            self.source_ready = true;
        }

        pub fn deinit(self: *Self) void {
            if (self.source_ready) Source.deinit();
            self.* = .{};
        }

        /// The engine's always-run phase (labelle-engine#957). Once seen,
        /// it is the only pump.
        pub fn frameBegin(self: *Self, game: anytype, dt: f32) void {
            self.frame_begin_seen = true;
            self.pump(game, dt);
        }

        /// Bridge pump from `Systems.tick`, which the generated loop calls
        /// only when `dt * time_scale > 0` (it still runs while the paused
        /// flag is set). Pumps, and tells `bridgeRender` this frame is done.
        pub fn bridgeTick(self: *Self, game: anytype, dt: f32) void {
            if (self.frame_begin_seen) return;
            self.ticked_this_frame = true;
            self.pump(game, dt);
        }

        /// Bridge pump from `Systems.renderMeshes` (every rendered frame).
        /// Pumps only when `bridgeTick` did not run this frame (time scale
        /// 0), so a frozen game still sees hotplug and input.
        pub fn bridgeRender(self: *Self, game: anytype) void {
            if (self.frame_begin_seen) return;
            if (self.ticked_this_frame) {
                self.ticked_this_frame = false;
                return;
            }
            self.pump(game, 0);
        }

        /// One full frame of work. See the module doc.
        pub fn pump(self: *Self, game: anytype, dt: f32) void {
            self.init();

            // Stamp this frame's disconnects with this frame's time, not
            // the previous pump's: after a long frame the debounce window
            // must still start when the disconnect was seen.
            const t = self.now(game, dt);
            self.manager.setNow(t);

            // Events queued by the players API since the last pump.
            self.drainManager(game);

            // Drain the manager after every poll round, so one round's
            // edges (at most `drain_capacity` manager events) can never
            // overflow its fixed event buffer.
            var buf: [drain_capacity]types.GamepadEvent = undefined;
            var round: usize = 0;
            while (round < max_drain_rounds) : (round += 1) {
                const n = Source.pollEvents(&buf);
                for (buf[0..n]) |ev| self.handleHotplug(game, ev);
                self.drainManager(game);
                if (n < buf.len) break;
            }

            Source.update();
            self.sampleButtons();

            self.manager.advance(t);
            self.drainManager(game);
        }

        /// True only on the update where `button` (a canonical code) went
        /// from down to up on `slot`: the mirror of `Source.isButtonPressed`.
        /// A press and release that both fall between two updates is not
        /// seen, as with `isButtonDown`.
        pub fn isButtonReleased(self: *const Self, slot: u32, button: u32) bool {
            if (slot >= released_slots or button > mapping.MAX_CANONICAL_BUTTON) return false;
            const bit = @as(ButtonMask, 1) << @intCast(button);
            return self.down_prev[slot] & bit != 0 and self.down_now[slot] & bit == 0;
        }

        /// Shift this update's button state into `down_prev` and read the
        /// new one. A slot with no controller reads nothing down and keeps
        /// no previous state, so losing a pad never reads as a release.
        fn sampleButtons(self: *Self) void {
            for (&self.down_prev, &self.down_now, 0..) |*prev, *cur, i| {
                const slot: u32 = @intCast(i);
                if (!Source.isAvailable(slot)) {
                    prev.* = 0;
                    cur.* = 0;
                    continue;
                }
                prev.* = cur.*;
                var mask: ButtonMask = 0;
                var code: u32 = 0;
                while (code <= mapping.MAX_CANONICAL_BUTTON) : (code += 1) {
                    if (Source.isButtonDown(slot, code)) mask |= @as(ButtonMask, 1) << @intCast(code);
                }
                cur.* = mask;
            }
        }

        fn forgetButtons(self: *Self, slot: u32) void {
            if (slot >= released_slots) return;
            self.down_prev[slot] = 0;
            self.down_now[slot] = 0;
        }

        fn handleHotplug(self: *Self, game: anytype, ev: types.GamepadEvent) void {
            // Whatever the slot held belongs to the pad that left or to
            // nothing; the next update starts it from scratch.
            self.forgetButtons(ev.slot);
            switch (ev.kind) {
                .connected => {
                    emit(game, "gamepad__connected", .{
                        .id = ev.slot,
                        .name = ev.name,
                        .name_len = ev.name_len,
                        .guid = ev.guid,
                        .source_class = ev.source_class,
                        .type_hint = ev.type_hint,
                    });
                    self.manager.onConnected(ev);
                },
                .disconnected => {
                    emit(game, "gamepad__disconnected", .{ .id = ev.slot });
                    self.manager.onDisconnected(ev.slot);
                },
            }
        }

        /// Pull the manager's pending player-level events and emit each one,
        /// applying the opt-in auto-pause. Called every pump, so events from
        /// `players.assign` and friends go out on the next frame.
        pub fn drainManager(self: *Self, game: anytype) void {
            var evbuf: [Manager.event_capacity]cm.ManagerEvent = undefined;
            const m = self.manager.drainEvents(&evbuf);
            for (evbuf[0..m]) |mev| {
                switch (mev) {
                    .controller_available => |c| emit(game, "gamepad__controller_available", .{
                        .controller_id = c.controller_id,
                        .name = c.name,
                        .name_len = c.name_len,
                        .guid = c.guid,
                        .source_class = c.source_class,
                        .type_hint = c.type_hint,
                    }),
                    .controller_removed => |c| emit(game, "gamepad__controller_removed", .{
                        .controller_id = c.controller_id,
                    }),
                    .player_joined => |p| emit(game, "gamepad__player_joined", .{
                        .player = p.player,
                        .controller_id = p.controller_id,
                    }),
                    .player_controller_lost => |p| {
                        emit(game, "gamepad__player_controller_lost", .{ .player = p.player });
                        // Pause only a running game, and remember that we
                        // did: a pause the game already had is not ours.
                        // Needs both `setPaused` and `isPaused`: without the
                        // accessor a manual pause can't be told apart, so
                        // auto-pause stays off rather than risk lifting it.
                        if (comptime canAutoPause(@TypeOf(game))) {
                            if (self.auto_pause_on_lost and !self.auto_paused and !isPaused(game)) {
                                setPaused(game, true);
                                self.auto_paused = true;
                            }
                        }
                    },
                    .player_controller_restored => |p| {
                        emit(game, "gamepad__player_controller_restored", .{
                            .player = p.player,
                            .controller_id = p.controller_id,
                        });
                    },
                }
            }
            self.reconcileAutoPause(game);
        }

        /// Lift the driver's own pause once NO player is still waiting: with
        /// several lost pads the game stays paused until the last one is
        /// back. Checked after every drain, not only on
        /// `player_controller_restored`, because `players.assign` (a
        /// replacement pad) and `players.unassign` also end the wait without
        /// a restored event. If the game already resumed itself, the pause
        /// is no longer ours: forget it, so a later pause menu is never
        /// lifted by a reconnect.
        fn reconcileAutoPause(self: *Self, game: anytype) void {
            if (!self.auto_paused) return;
            if (comptime !canAutoPause(@TypeOf(game))) return;
            if (!isPaused(game)) {
                self.auto_paused = false;
                return;
            }
            if (!self.anyPlayerWaiting()) {
                setPaused(game, false);
                self.auto_paused = false;
            }
        }

        /// `true` when any active player's controller is absent
        /// (debouncing or lost).
        pub fn anyPlayerWaiting(self: *const Self) bool {
            var p: u32 = 0;
            while (p < Manager.capacity_players) : (p += 1) {
                if (self.manager.isPlayerWaiting(p)) return true;
            }
            return false;
        }

        /// The debounce clock (read once per pump): the game's pause-aware gameplay clock when it
        /// has one (a debounce window then holds behind a pause menu, as in
        /// the engine), else the sum of the `dt`s the pump was given.
        fn now(self: *Self, game: anytype, dt: f32) f64 {
            const G = GameType(@TypeOf(game));
            if (comptime @hasDecl(G, "elapsedSeconds")) return game.elapsedSeconds();
            self.fallback_clock += dt;
            return self.fallback_clock;
        }
    };
}

fn GameType(comptime P: type) type {
    return switch (@typeInfo(P)) {
        .pointer => |ptr| ptr.child,
        else => P,
    };
}

fn emit(game: anytype, comptime tag: []const u8, payload: anytype) void {
    const G = GameType(@TypeOf(game));
    if (comptime @hasDecl(G, "emitEngineEvent")) game.emitEngineEvent(tag, payload);
}

fn setPaused(game: anytype, paused: bool) void {
    const G = GameType(@TypeOf(game));
    if (comptime @hasDecl(G, "setPaused")) game.setPaused(paused);
}

/// Auto-pause needs to both set and read the pause, so it can tell its own
/// pause from the game's.
fn canAutoPause(comptime P: type) bool {
    const G = GameType(P);
    return @hasDecl(G, "setPaused") and @hasDecl(G, "isPaused");
}

fn isPaused(game: anytype) bool {
    const G = GameType(@TypeOf(game));
    if (comptime @hasDecl(G, "isPaused")) return game.isPaused();
    return false;
}
