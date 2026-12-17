//! The per-frame driver, end to end with a scripted source and a fake game:
//! the plugin's counterpart of the engine's `Game.tick` integration tests
//! for gamepad events and the ControllerManager.

const std = @import("std");
const testing = std.testing;
const gamepad = @import("gamepad");
const fake = @import("fake_game.zig");

const FakeGame = fake.FakeGame;
const Src = fake.ScriptedSource;
const Driver = gamepad.driver.Driver(Src, gamepad.ControllerManager(8, 4));

const G1: [16]u8 = @splat(1);

fn fresh() Driver {
    Src.reset();
    return .{};
}

test "a connect emits gamepad.connected with the engine payload, then controller_available" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    Src.connect(2, "Xbox Wireless Controller", G1);
    d.pump(&g, 0.016);

    const c = g.last(.gamepad__connected).?;
    try testing.expectEqual(@as(u32, 2), c.id);
    try testing.expectEqualStrings("Xbox Wireless Controller", c.nameSlice());
    try testing.expectEqual(@as(?[16]u8, G1), c.guid);
    try testing.expectEqual(gamepad.SourceClass.gamepad, c.source_class);
    try testing.expectEqual(gamepad.TypeHint.xbox, c.type_hint);

    const a = g.last(.gamepad__controller_available).?;
    try testing.expectEqual(@as(u32, 2), a.controller_id);
    try testing.expectEqualStrings("Xbox Wireless Controller", a.nameSlice());
    try testing.expectEqual(@as(usize, 1), Src.init_calls);
}

test "a disconnect emits gamepad.disconnected and, for a pooled pad, controller_removed" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    Src.connect(0, "Pad", null);
    d.pump(&g, 0.016);
    g.clear();

    Src.disconnect(0);
    d.pump(&g, 0.016);
    try testing.expectEqual(@as(u32, 0), g.last(.gamepad__disconnected).?.id);
    try testing.expectEqual(@as(u32, 0), g.last(.gamepad__controller_removed).?.controller_id);
}

test "more hotplug edges than one drain buffer all arrive in one pump" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    for (0..gamepad.driver.drain_capacity + 4) |i| {
        if (i % 2 == 0) Src.connect(1, "P", null) else Src.disconnect(1);
    }
    d.pump(&g, 0.016);
    try testing.expectEqual(@as(usize, gamepad.driver.drain_capacity + 4), g.count(.gamepad__connected) + g.count(.gamepad__disconnected));
}

test "assign emits player_joined on the next pump" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    Src.connect(3, "Pad", G1);
    d.pump(&g, 0.016);
    g.clear();

    try d.manager.assign(3, 0);
    d.pump(&g, 0.016);
    const j = g.last(.gamepad__player_joined).?;
    try testing.expectEqual(@as(u32, 0), j.player);
    try testing.expectEqual(@as(u32, 3), j.controller_id);
}

test "opt-in auto-pause: a real loss pauses, a same-guid replug resumes" {
    var d = fresh();
    defer d.deinit();
    d.auto_pause_on_lost = true;
    d.manager.config.debounce_lost_seconds = 0.2;
    var g = FakeGame{};

    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try d.manager.assign(0, 0);
    d.pump(&g, 0.016);
    g.clear();

    g.clock = 1.0;
    d.pump(&g, 0.016); // the manager's clock now reads 1.0
    Src.disconnect(0);
    g.clock = 1.05;
    d.pump(&g, 0.016);
    try testing.expect(!g.paused); // still inside the debounce window
    g.clock = 1.5;
    d.pump(&g, 0.016);
    try testing.expectEqual(@as(u32, 0), g.last(.gamepad__player_controller_lost).?.player);
    try testing.expect(g.paused);

    Src.connect(1, "Pad", G1); // replug lands on another slot
    d.pump(&g, 0.016);
    const r = g.last(.gamepad__player_controller_restored).?;
    try testing.expectEqual(@as(u32, 0), r.player);
    try testing.expectEqual(@as(u32, 1), r.controller_id);
    try testing.expect(!g.paused);
}

test "auto-pause is off by default" {
    var d = fresh();
    defer d.deinit();
    d.manager.config.debounce_lost_seconds = 0;
    var g = FakeGame{};

    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try d.manager.assign(0, 0);
    Src.disconnect(0);
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_lost) != null);
    try testing.expect(!g.paused);
}

test "bridge: tick pumps, the same frame's renderMeshes does not, a time-scale-0 frame's does" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    // Running frame (dt * time_scale > 0): tick, then render.
    d.bridgeTick(&g, 0.016);
    d.bridgeRender(&g);
    try testing.expectEqual(@as(usize, 1), Src.update_calls);

    // time_scale == 0: the loop skips tick, render only. Each still pumps once.
    d.bridgeRender(&g);
    d.bridgeRender(&g);
    try testing.expectEqual(@as(usize, 3), Src.update_calls);

    // Headless (no render pass): tick alone pumps every frame.
    d.bridgeTick(&g, 0.016);
    d.bridgeTick(&g, 0.016);
    try testing.expectEqual(@as(usize, 5), Src.update_calls);
}

test "bridge: a game paused by auto-pause still ticks plugins and sees the reconnect" {
    var d = fresh();
    defer d.deinit();
    d.auto_pause_on_lost = true;
    d.manager.config.debounce_lost_seconds = 0;
    var g = FakeGame{};

    Src.connect(0, "Pad", G1);
    d.bridgeTick(&g, 0.016);
    d.bridgeRender(&g);
    try d.manager.assign(0, 0);
    Src.disconnect(0);
    d.bridgeTick(&g, 0.016);
    d.bridgeRender(&g);
    try testing.expect(g.paused);

    // setPaused(true) leaves time_scale at 1, so the generated loop keeps
    // calling Systems.tick: the reconnect arrives through bridgeTick.
    Src.connect(0, "Pad", G1);
    d.bridgeTick(&g, 0.016);
    d.bridgeRender(&g);
    try testing.expect(!g.paused);
}

test "bridge: at time scale 0 the render pass alone delivers the reconnect" {
    var d = fresh();
    defer d.deinit();
    d.auto_pause_on_lost = true;
    d.manager.config.debounce_lost_seconds = 0;
    var g = FakeGame{};

    Src.connect(0, "Pad", G1);
    d.bridgeTick(&g, 0.016);
    try d.manager.assign(0, 0);
    Src.disconnect(0);
    d.bridgeTick(&g, 0.016);
    d.bridgeRender(&g);
    try testing.expect(g.paused);

    // The game also froze its clock: no tick, only render.
    Src.connect(0, "Pad", G1);
    d.bridgeRender(&g);
    try testing.expect(!g.paused);
}

test "auto-pause never lifts a pause the game set itself" {
    var d = fresh();
    defer d.deinit();
    d.auto_pause_on_lost = true;
    var g = FakeGame{};

    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try d.manager.assign(0, 0);
    d.pump(&g, 0.016);

    g.paused = true; // pause menu
    // A blip inside the debounce window: restored fires, lost never does.
    Src.disconnect(0);
    d.pump(&g, 0.016);
    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_restored) != null);
    try testing.expect(g.paused);

    // A real loss while the menu is open, then the replug.
    d.manager.config.debounce_lost_seconds = 0;
    Src.disconnect(0);
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_lost) != null);
    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try testing.expect(g.paused);
}

/// A lost player 0 under auto-pause: connect, assign, real loss.
fn lostAndAutoPaused(d: *Driver, g: *FakeGame) !void {
    d.auto_pause_on_lost = true;
    d.manager.config.debounce_lost_seconds = 0;
    Src.connect(0, "Pad", G1);
    d.pump(g, 0.016);
    try d.manager.assign(0, 0);
    d.pump(g, 0.016);
    Src.disconnect(0);
    d.pump(g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_lost) != null);
    try testing.expect(g.paused);
}

test "auto-pause lifts when the lost player gets a replacement pad via players.assign" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};
    try lostAndAutoPaused(&d, &g);

    const G2: [16]u8 = @splat(2);
    Src.connect(1, "Other", G2); // different guid: pooled, not restored
    d.pump(&g, 0.016);
    try testing.expect(g.paused);
    try d.manager.assign(1, 0);
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_joined) != null);
    try testing.expect(!g.paused);
}

test "auto-pause lifts when the lost player is removed via players.unassign" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};
    try lostAndAutoPaused(&d, &g);

    d.manager.unassign(0);
    d.pump(&g, 0.016);
    try testing.expect(!g.paused);
}

test "a pause the game takes after resuming itself is not lifted by the reconnect" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};
    try lostAndAutoPaused(&d, &g);

    g.paused = false; // the player resumes from the pause screen
    d.pump(&g, 0.016);
    g.paused = true; // ...and later opens the pause menu
    d.pump(&g, 0.016);
    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_restored) != null);
    try testing.expect(g.paused);
}

test "a game with setPaused but no isPaused never gets auto-paused or unpaused" {
    const NoIsPaused = struct {
        paused: bool = false,
        pub fn setPaused(self: *@This(), p: bool) void {
            self.paused = p;
        }
    };
    var d = fresh();
    defer d.deinit();
    d.auto_pause_on_lost = true;
    d.manager.config.debounce_lost_seconds = 0;
    var g = NoIsPaused{};

    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try d.manager.assign(0, 0);
    d.pump(&g, 0.016);
    Src.disconnect(0);
    d.pump(&g, 0.016);
    try testing.expect(!g.paused); // loss does not pause
    g.paused = true; // a manual pause
    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try testing.expect(g.paused); // the reconnect leaves it alone
}

test "a disconnect is stamped with the frame that saw it, even after a hitch" {
    var d = fresh();
    defer d.deinit();
    d.manager.config.debounce_lost_seconds = 0.2;
    var g = FakeGame{};

    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try d.manager.assign(0, 0);
    d.pump(&g, 0.016);
    g.clear();

    // A 2-second hitch, and the disconnect is seen on the frame after it.
    g.clock = 2.0;
    Src.disconnect(0);
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_lost) == null);
    g.clock = 2.1;
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_lost) == null);
    g.clock = 2.25;
    d.pump(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_controller_lost) != null);
}

test "a burst of hotplug edges reaches the game as manager events too" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    // 64 edges in one pump (the most `max_drain_rounds` rounds take):
    // 32 connects and 32 disconnects of pooled pads. Each one produces a
    // manager event, 64 in all: more than the manager's 40-event buffer
    // holds, so the driver must drain it between rounds.
    for (0..32) |_| {
        Src.connect(1, "P", null);
        Src.disconnect(1);
    }
    d.pump(&g, 0.016);
    try testing.expectEqual(@as(usize, 32), g.count(.gamepad__controller_available));
    try testing.expectEqual(@as(usize, 32), g.count(.gamepad__controller_removed));
}

test "frameBegin takes over: the bridge stops pumping once it is seen" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    d.frameBegin(&g, 0.016);
    d.bridgeTick(&g, 0.016);
    d.bridgeRender(&g);
    try testing.expectEqual(@as(usize, 1), Src.update_calls);
}

test "button edges: pressed fires on one pump only, down holds" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    Src.connect(0, "Pad", null);
    d.pump(&g, 0.016);
    Src.hold(0, .right_face_down, true);
    d.pump(&g, 0.016);
    try testing.expect(Src.isButtonPressed(0, 7));
    try testing.expect(Src.isButtonDown(0, 7));
    d.pump(&g, 0.016);
    try testing.expect(!Src.isButtonPressed(0, 7));
    try testing.expect(Src.isButtonDown(0, 7));
}

const A: u32 = @backingInt(gamepad.Button.right_face_down);
const B: u32 = @backingInt(gamepad.Button.left_face_up);

test "released fires on the pump where a held button goes up, and only then (#45)" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    Src.connect(0, "Pad", null);
    d.pump(&g, 0.016);
    try testing.expect(!d.isButtonReleased(0, A));

    Src.hold(0, .right_face_down, true);
    Src.hold(0, .left_face_up, true);
    d.pump(&g, 0.016);
    try testing.expect(!d.isButtonReleased(0, A)); // the press frame
    d.pump(&g, 0.016);
    try testing.expect(!d.isButtonReleased(0, A)); // held

    Src.hold(0, .right_face_down, false);
    d.pump(&g, 0.016);
    try testing.expect(d.isButtonReleased(0, A));
    try testing.expect(!d.isButtonReleased(0, B)); // still held
    try testing.expect(!d.isButtonReleased(1, A)); // another slot

    d.pump(&g, 0.016);
    try testing.expect(!d.isButtonReleased(0, A)); // one frame only

    Src.hold(0, .left_face_up, false);
    d.pump(&g, 0.016);
    try testing.expect(d.isButtonReleased(0, B));
}

test "a pad unplugged with a button held is not a release (#45)" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    Src.connect(2, "Pad", null);
    Src.hold(2, .right_face_down, true);
    d.pump(&g, 0.016);
    d.pump(&g, 0.016);

    Src.disconnect(2);
    d.pump(&g, 0.016);
    try testing.expect(!d.isButtonReleased(2, A));
    d.pump(&g, 0.016);
    try testing.expect(!d.isButtonReleased(2, A));
}

test "a new pad in a reused slot does not inherit the old pad's release (#45)" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    Src.connect(1, "Old pad", null);
    Src.hold(1, .right_face_down, true);
    d.pump(&g, 0.016);
    d.pump(&g, 0.016);

    // The old pad leaves and a new one takes slot 1 before the next pump:
    // the source reads the slot as present the whole time.
    Src.disconnect(1);
    Src.connect(1, "New pad", null);
    d.pump(&g, 0.016);
    try testing.expect(!d.isButtonReleased(1, A));

    // The new pad's own press and release are seen.
    Src.hold(1, .right_face_down, true);
    d.pump(&g, 0.016);
    Src.hold(1, .right_face_down, false);
    d.pump(&g, 0.016);
    try testing.expect(d.isButtonReleased(1, A));
}

test "released is false for an out-of-range slot or button (#45)" {
    var d = fresh();
    defer d.deinit();
    try testing.expect(!d.isButtonReleased(gamepad.driver.released_slots, A));
    try testing.expect(!d.isButtonReleased(0, gamepad.mapping.MAX_CANONICAL_BUTTON + 1));
}

test "a game without emitEngineEvent/setPaused/elapsedSeconds still drives the manager" {
    const Bare = struct { unused: u8 = 0 };
    var d = fresh();
    defer d.deinit();
    d.manager.config.debounce_lost_seconds = 0.05;
    var g = Bare{};

    Src.connect(0, "Pad", G1);
    d.pump(&g, 0.016);
    try d.manager.assign(0, 0);
    Src.disconnect(0);
    d.pump(&g, 0.016);
    try testing.expect(d.manager.bindings[0].debouncing);
    try testing.expect(!d.manager.bindings[0].lost);
    // The fallback clock sums dt: 0.1 s later the debounce has expired.
    d.pump(&g, 0.1);
    try testing.expect(d.manager.bindings[0].lost);
}
