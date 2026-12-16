//! Black-box tests through the public `gamepad` module, the way a game
//! imports it. Built with the default params (src/default_params.zig), so
//! the active source is `.auto`: evdev on a Linux host, the null source
//! elsewhere. CI hosts have no pads, so every query reads idle.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const gamepad = @import("gamepad");
const fake = @import("fake_game.zig");

test {
    _ = @import("controller_manager_test.zig");
    _ = @import("driver_test.zig");
}

test "default params: auto source, 8 players, no hidapi" {
    const expected = if (builtin.os.tag == .linux) "evdev" else "none";
    try testing.expectEqualStrings(expected, gamepad.source_name);
    try testing.expectEqual(@as(usize, 8), gamepad.max_players);
    try testing.expectEqual(@as(usize, 8), gamepad.PlayersManager.capacity_players);
    try testing.expect(!gamepad.hidapi);
}

test "API reads idle with no pads attached" {
    try testing.expect(!gamepad.isAvailable(0));
    try testing.expect(!gamepad.isButtonDown(0, .right_face_down));
    try testing.expect(!gamepad.isButtonPressed(0, .middle_right));
    try testing.expectEqual(@as(f32, 0), gamepad.axisValue(0, .left_x));
    var descs: [4]gamepad.GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 0), gamepad.describe(&descs));
}

test "Systems run a whole game lifecycle against the active source" {
    var g = fake.FakeGame{};
    gamepad.Systems.setup(&g);
    defer gamepad.Systems.deinit();
    gamepad.Systems.tick(&g, 0.016);
    gamepad.Systems.renderMeshes(&g);
    gamepad.Systems.renderMeshes(&g); // paused frame
    gamepad.Systems.frameBegin(&g, 0.016);
    if (std.mem.eql(u8, gamepad.source_name, "none")) try testing.expectEqual(@as(usize, 0), g.len);
}

test "players API round-trips through the shared manager" {
    defer gamepad.Systems.deinit(); // resets the global state
    var info = gamepad.GamepadEvent.connected(4, "Pad");
    info.guid = @splat(9);
    gamepad.players.manager().onConnected(info);

    var pool: [4]gamepad.ControllerInfo = undefined;
    try testing.expectEqual(@as(usize, 1), gamepad.players.availableControllers(&pool));
    try gamepad.players.assign(4, 1);
    try testing.expectEqual(@as(u32, 1), gamepad.players.playerFor(4));
    try testing.expectEqual(@as(u32, 4), gamepad.players.controllerFor(1));
    try testing.expect(gamepad.players.isPlayerActive(1));
    try testing.expect(!gamepad.players.isPlayerWaiting(1));
    try testing.expectError(error.PlayerOutOfRange, gamepad.players.assign(4, gamepad.max_players));

    // The next frame pump emits the join.
    var g = fake.FakeGame{};
    gamepad.Systems.tick(&g, 0.016);
    try testing.expect(g.last(.gamepad__player_joined) != null);

    gamepad.players.unassign(1);
    try testing.expectEqual(gamepad.NO_PLAYER, gamepad.players.playerFor(4));
}

test "Events keep the engine__* payload fields" {
    // The seven engine events this plugin replaces, with their fields
    // (labelle-engine src/root.zig `Events`). A flow that read a field of
    // `engine.<event>` reads the same field of `gamepad.<event>`.
    const expected = .{
        .{ "connected", .{ "id", "name", "name_len", "guid", "source_class", "type_hint" } },
        .{ "disconnected", .{"id"} },
        .{ "controller_available", .{ "controller_id", "name", "name_len", "guid", "source_class", "type_hint" } },
        .{ "controller_removed", .{"controller_id"} },
        .{ "player_joined", .{ "player", "controller_id" } },
        .{ "player_controller_lost", .{"player"} },
        .{ "player_controller_restored", .{ "player", "controller_id" } },
    };
    inline for (expected) |entry| {
        const T = @field(gamepad.Events, entry[0]);
        const fields = @typeInfo(T).@"struct".field_names;
        try testing.expectEqual(entry[1].len, fields.len);
        inline for (entry[1], 0..) |name, i| try testing.expectEqualStrings(name, fields[i]);
    }
    // No `player_left`: today there are exactly these seven.
    try testing.expect(!@hasDecl(gamepad.Events, "player_left"));
}

test "Button and Axis enums keep the engine's numbering" {
    try testing.expectEqual(@as(u32, 7), @backingInt(gamepad.Button.right_face_down));
    try testing.expectEqual(@as(u32, 15), @backingInt(gamepad.Button.middle_right));
    try testing.expectEqual(@as(u32, 4), @backingInt(gamepad.Axis.left_trigger));
}
