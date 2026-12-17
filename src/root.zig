//! labelle-gamepad: the plugin that owns gamepad support for labelle games.
//!
//! Declare it in `project.labelle` and import it by its plugin name:
//!
//! ```zig
//! const gamepad = @import("gamepad");
//!
//! if (gamepad.isButtonPressed(0, .right_face_down)) jump();
//! const x = gamepad.axisValue(0, .left_x);
//! try gamepad.players.assign(controller_id, 0);
//! ```
//!
//! Flows and scripts listen to `gamepad.connected`, `gamepad.player_joined`
//! and the other `Events` below. Core, engine and backends know nothing
//! about this plugin. See the Epic: labelle-toolkit/labelle-gamepad#1.
//!
//! All state is process-global (one gamepad subsystem per game) and must be
//! touched from the game thread only.

const std = @import("std");
const params = @import("plugin_params");

pub const types = @import("types.zig");
pub const mapping = @import("mapping.zig");
pub const controller_manager = @import("controller_manager.zig");
pub const source = @import("source.zig");
pub const driver = @import("driver.zig");

// ── Types ────────────────────────────────────────────────────────────────

pub const Button = types.Button;
pub const Axis = types.Axis;
pub const GamepadEvent = types.GamepadEvent;
pub const GamepadDescription = types.GamepadDescription;
pub const TypeHint = types.TypeHint;
pub const SourceClass = types.SourceClass;
pub const UnavailableReason = types.UnavailableReason;
pub const NAME_CAPACITY = types.NAME_CAPACITY;
pub const typeHintFromName = mapping.typeHintFromName;

pub const ControllerManager = controller_manager.ControllerManager;
pub const ControllerInfo = controller_manager.ControllerInfo;
pub const ManagerEvent = controller_manager.ManagerEvent;
pub const NO_PLAYER = controller_manager.NO_PLAYER;
pub const NO_CONTROLLER = controller_manager.NO_CONTROLLER;

// ── Configuration (from `.params` in project.labelle) ───────────────────

/// The source compiled into this build (see `source.zig` for the table).
pub const ActiveSource = source.Active;

/// `ActiveSource.name`: `"none"` for the null source.
pub const source_name: []const u8 = ActiveSource.name;

/// The `core.android` the Android source listens on, or null when the active
/// source is not the Android one (any other OS, or Android with
/// `.source = .none`). A game checks at compile time that it is its own
/// labelle-core's seam (#22):
///
///     const gamepad = @import("gamepad");
///     comptime {
///         if (gamepad.android_core) |c| if (c != @import("labelle-core").android)
///             @compileError("labelle-gamepad is not on the game's labelle-core");
///     }
///
/// A different `core.android` (the plugin's own copy) compiles fine but never
/// receives an input event, so this is the only check that catches it before
/// the game runs.
pub const android_core: ?type = if (@hasDecl(ActiveSource, "core_android")) ActiveSource.core_android else null;

/// Player slots in the ControllerManager (`.max_players`, default 8).
pub const max_players: usize = blk: {
    const n: i64 = if (@hasDecl(params, "max_players")) params.max_players else 8;
    if (n < 1 or n > 64) @compileError("labelle-gamepad: `.max_players` must be in 1..64");
    break :blk @intCast(n);
};

/// Controllers tracked in the unassigned pool (the engine's default).
pub const max_controllers: usize = 8;

/// `.hidapi`: SDL2 HIDAPI drivers for PlayStation / Switch pads. Read by the
/// SDL2 source (labelle-toolkit/labelle-gamepad#6); no other source uses it.
pub const hidapi: bool = if (@hasDecl(params, "hidapi")) params.hidapi else false;

pub const PlayersManager = ControllerManager(max_controllers, max_players);
pub const Driver = driver.Driver(ActiveSource, PlayersManager);

var state: Driver = .{};

// ── Game-facing API ──────────────────────────────────────────────────────
//
// `id` is the controller id: the source's slot, as carried by
// `gamepad.connected.id`. State reflects the last frame pump.

/// True if a controller occupies `id`.
pub fn isAvailable(id: u32) bool {
    return ActiveSource.isAvailable(id);
}

/// True while `button` is held on controller `id`.
pub fn isButtonDown(id: u32, button: Button) bool {
    return ActiveSource.isButtonDown(id, mapping.buttonCode(button));
}

/// True only on the frame `button` went from up to down on controller `id`.
pub fn isButtonPressed(id: u32, button: Button) bool {
    return ActiveSource.isButtonPressed(id, mapping.buttonCode(button));
}

/// True only on the frame `button` went from down to up on controller `id`
/// (#45). Losing the controller, or a new one taking its slot, is not a
/// release.
pub fn isButtonReleased(id: u32, button: Button) bool {
    return state.isButtonReleased(id, mapping.buttonCode(button));
}

/// Normalized axis value: sticks in [-1, 1], triggers in [0, 1].
pub fn axisValue(id: u32, axis: Axis) f32 {
    return ActiveSource.axisValue(id, mapping.axisCode(axis));
}

/// Diagnostic snapshot of the controllers the source can see, including
/// ones it detected but cannot read (see `GamepadDescription.unavailable_reason`).
/// Returns the number written to `out`.
pub fn describe(out: []GamepadDescription) usize {
    state.init();
    return ActiveSource.describe(out);
}

/// Player ↔ controller mapping (the engine's `assignController` family).
/// Events from these calls are emitted on the next frame pump.
pub const players = struct {
    pub const AssignError = PlayersManager.AssignError;

    /// Bind the unassigned `controller` to `player`. Emits
    /// `gamepad.player_joined`.
    pub fn assign(controller: u32, player: u32) AssignError!void {
        return state.manager.assign(controller, player);
    }

    /// Release `player`'s controller back to the unassigned pool.
    pub fn unassign(player: u32) void {
        state.manager.unassign(player);
    }

    /// The player `controller` is bound to, or `NO_PLAYER`.
    pub fn playerFor(controller: u32) u32 {
        return state.manager.playerFor(controller);
    }

    /// The controller backing `player`, or `NO_CONTROLLER`.
    pub fn controllerFor(player: u32) u32 {
        return state.manager.controllerFor(player);
    }

    pub fn isPlayerActive(player: u32) bool {
        return state.manager.isPlayerActive(player);
    }

    /// True while `player`'s controller is gone (debouncing or lost).
    pub fn isPlayerWaiting(player: u32) bool {
        return state.manager.isPlayerWaiting(player);
    }

    /// Snapshot of the unassigned pool. Returns the number written.
    pub fn availableControllers(out: []ControllerInfo) usize {
        return state.manager.availableControllers(out);
    }

    /// Opt-in policy: bind every pooled controller to the next free player.
    pub fn autoBindFreeSlots() usize {
        return state.manager.autoBindFreeSlots();
    }

    /// Opt-in policy ("press A to join"): bind `controller` to the next
    /// free player. Returns that player, or null.
    pub fn joinOnButton(controller: u32) ?u32 {
        return state.manager.joinOnButton(controller);
    }

    /// Opt-in: pause the game on a real `player_controller_lost`, resume
    /// when no player is waiting any more (the pad came back, or
    /// `assign`/`unassign` resolved the player). Only a pause the plugin
    /// started is ever lifted. Needs a game with both `setPaused` and
    /// `isPaused` (the engine's `Game` has both); otherwise a no-op.
    /// Off by default.
    pub fn setAutoPauseOnLost(enabled: bool) void {
        state.auto_pause_on_lost = enabled;
    }

    /// Debounce window and other manager settings.
    pub fn configure(config: controller_manager.Config) void {
        state.manager.config = config;
    }

    /// The manager itself, for anything the helpers above do not cover.
    pub fn manager() *PlayersManager {
        return &state.manager;
    }
};

// ── Events ───────────────────────────────────────────────────────────────
//
// Flows listen to these as `gamepad.<event>`. Each one replaces an
// `engine__*` event with the same payload fields (labelle-engine
// `src/root.zig` `Events`), so a migration is a rename. The assembler reads
// this block from this file's AST: keep every event an inline struct here.

pub const Events = struct {
    /// A controller connected (replaces `engine.gamepad_connected`).
    /// `name` is stored inline because events are copied and dispatched
    /// later; read it with `nameSlice()`.
    pub const connected = struct {
        id: u32,
        name: [types.NAME_CAPACITY:0]u8 = @splat(0),
        name_len: u8 = 0,
        guid: ?[16]u8 = null,
        source_class: types.SourceClass = .unknown,
        type_hint: types.TypeHint = .unknown,

        pub fn nameSlice(self: *const connected) []const u8 {
            const len = @min(self.name_len, types.NAME_CAPACITY);
            return self.name[0..len];
        }
    };

    /// A controller disconnected (replaces `engine.gamepad_disconnected`).
    pub const disconnected = struct {
        id: u32,
    };

    /// A connected controller entered the unassigned pool: the game's cue
    /// to decide whether it becomes a player
    /// (replaces `engine.controller_available`).
    pub const controller_available = struct {
        controller_id: u32,
        name: [types.NAME_CAPACITY:0]u8 = @splat(0),
        name_len: u8 = 0,
        guid: ?[16]u8 = null,
        source_class: types.SourceClass = .unknown,
        type_hint: types.TypeHint = .unknown,

        pub fn nameSlice(self: *const controller_available) []const u8 {
            const len = @min(self.name_len, types.NAME_CAPACITY);
            return self.name[0..len];
        }
    };

    /// An unassigned controller left the pool
    /// (replaces `engine.controller_removed`).
    pub const controller_removed = struct {
        controller_id: u32,
    };

    /// The game assigned a controller to a player
    /// (replaces `engine.player_joined`).
    pub const player_joined = struct {
        player: u32,
        controller_id: u32,
    };

    /// A player's controller has been gone longer than the debounce window
    /// (replaces `engine.player_controller_lost`).
    pub const player_controller_lost = struct {
        player: u32,
    };

    /// A waiting player got a controller back
    /// (replaces `engine.player_controller_restored`).
    pub const player_controller_restored = struct {
        player: u32,
        controller_id: u32,
    };
};

// ── Systems (called by the engine's SystemRegistry) ─────────────────────

pub const Systems = struct {
    pub fn setup(game: anytype) void {
        _ = game;
        state.init();
    }

    /// The engine's always-run phase (labelle-toolkit/labelle-engine#957).
    /// Once an engine calls it, `tick`/`renderMeshes` stop pumping.
    pub fn frameBegin(game: anytype, dt: f32) void {
        state.frameBegin(game, dt);
    }

    /// TODO(labelle-toolkit/labelle-engine#957): bridge until `frameBegin`
    /// ships. The generated loop calls it when `dt * time_scale > 0`; the
    /// paused flag does not stop it.
    pub fn tick(game: anytype, dt: f32) void {
        state.bridgeTick(game, dt);
    }

    /// TODO(labelle-toolkit/labelle-engine#957): bridge until `frameBegin`
    /// ships. Runs every rendered frame and pumps only when `tick` did not
    /// (time scale 0), so input and hotplug never stop. Draws nothing.
    pub fn renderMeshes(game: anytype) void {
        state.bridgeRender(game);
    }

    pub fn deinit() void {
        state.deinit();
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = types;
    _ = mapping;
    _ = controller_manager;
    _ = source;
    _ = driver;
}

test "android_core is null unless the Android source is active (#22)" {
    const builtin = @import("builtin");
    const on_android = builtin.os.tag == .linux and (builtin.abi == .android or builtin.abi == .androideabi);
    if (comptime on_android and @hasDecl(ActiveSource, "core_android")) {
        try std.testing.expect(android_core.? == @import("labelle-core").android);
    } else {
        try std.testing.expect(android_core == null);
    }
}
