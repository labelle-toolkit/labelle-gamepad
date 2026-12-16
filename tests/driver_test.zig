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

test "bridge: tick pumps, the same frame's renderMeshes does not, a paused frame's does" {
    var d = fresh();
    defer d.deinit();
    var g = FakeGame{};

    // Active frame: tick, then render.
    d.bridgeTick(&g, 0.016);
    d.bridgeRender(&g);
    try testing.expectEqual(@as(usize, 1), Src.update_calls);

    // Paused frames: no tick, render only. Each still pumps once.
    d.bridgeRender(&g);
    d.bridgeRender(&g);
    try testing.expectEqual(@as(usize, 3), Src.update_calls);

    // Headless (no render pass): tick alone pumps every frame.
    d.bridgeTick(&g, 0.016);
    d.bridgeTick(&g, 0.016);
    try testing.expectEqual(@as(usize, 5), Src.update_calls);
}

test "bridge: a paused game still sees the reconnect that lifts auto-pause" {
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

    // Paused: the loop skips tick; only the render pass runs.
    Src.connect(0, "Pad", G1);
    d.bridgeRender(&g);
    try testing.expect(!g.paused);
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
