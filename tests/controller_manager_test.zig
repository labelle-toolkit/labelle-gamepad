//! ControllerManager unit tests, copied from labelle-engine
//! `test/controller_manager_test.zig` (the UNIT layer; the engine's
//! integration layer through `Game.tick` is covered here by
//! `driver_test.zig`). Only the imports changed.

const std = @import("std");
const testing = std.testing;
const gamepad = @import("gamepad");

const Manager = gamepad.ControllerManager(8, 8);
const ManagerEvent = gamepad.ManagerEvent;
const GamepadEvent = gamepad.GamepadEvent;

// ── helpers ─────────────────────────────────────────────────────────────

fn connectedGuid(slot: u32, name: []const u8, guid: [16]u8) GamepadEvent {
    var ev = GamepadEvent.connected(slot, name);
    ev.guid = guid;
    return ev;
}

const G1: [16]u8 = .{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 };
const G2: [16]u8 = .{ 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2 };

/// Drain the manager and count events by tag.
const Counts = struct {
    available: usize = 0,
    removed: usize = 0,
    joined: usize = 0,
    lost: usize = 0,
    restored: usize = 0,
    last_joined_player: u32 = 0,
    last_joined_controller: u32 = 0,
    last_lost_player: u32 = 0,
    last_restored_player: u32 = 0,
    last_restored_controller: u32 = 0,
    last_available_controller: u32 = 0,
};

fn drain(m: *Manager) Counts {
    var buf: [Manager.event_capacity]ManagerEvent = undefined;
    const n = m.drainEvents(&buf);
    var c = Counts{};
    for (buf[0..n]) |ev| switch (ev) {
        .controller_available => |x| {
            c.available += 1;
            c.last_available_controller = x.controller_id;
        },
        .controller_removed => c.removed += 1,
        .player_joined => |x| {
            c.joined += 1;
            c.last_joined_player = x.player;
            c.last_joined_controller = x.controller_id;
        },
        .player_controller_lost => |x| {
            c.lost += 1;
            c.last_lost_player = x.player;
        },
        .player_controller_restored => |x| {
            c.restored += 1;
            c.last_restored_player = x.player;
            c.last_restored_controller = x.controller_id;
        },
    };
    return c;
}

// ── Unassigned pool ──────────────────────────────────────────────────────

test "a connect lands in the unassigned pool and fires controller_available" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(0, "Pad A"));

    const c = drain(&m);
    try testing.expectEqual(@as(usize, 1), c.available);
    try testing.expectEqual(@as(u32, 0), c.last_available_controller);
    try testing.expectEqual(@as(usize, 1), m.availableCount());
    try testing.expect(m.isAvailable(0));
    // Unassigned → no player.
    try testing.expectEqual(gamepad.NO_PLAYER, m.playerFor(0));
}

test "unplugging a pooled (unassigned) controller fires controller_removed" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(0, "Pad A"));
    _ = drain(&m);

    m.onDisconnected(0);
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 1), c.removed);
    try testing.expectEqual(@as(usize, 0), m.availableCount());
}

test "availableControllers snapshots the pool" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(0, "A"));
    m.onConnected(GamepadEvent.connected(5, "B"));
    _ = drain(&m);

    var snap: [4]gamepad.ControllerInfo = undefined;
    const n = m.availableControllers(&snap);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("A", snap[0].nameSlice());
    try testing.expectEqual(@as(u32, 5), snap[1].controller_id);
}

// ── Assignment API ─────────────────────────────────────────────────────────

test "assign binds a pooled controller to a player and fires player_joined" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(2, "Pad"));
    _ = drain(&m);

    try m.assign(2, 0);
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 1), c.joined);
    try testing.expectEqual(@as(u32, 0), c.last_joined_player);
    try testing.expectEqual(@as(u32, 2), c.last_joined_controller);

    // Bidirectional query + pool removal.
    try testing.expectEqual(@as(u32, 0), m.playerFor(2));
    try testing.expectEqual(@as(u32, 2), m.controllerFor(0));
    try testing.expect(!m.isAvailable(2));
    try testing.expect(m.isPlayerActive(0));
}

test "assigning an unavailable controller errors" {
    var m = Manager.init(.{});
    try testing.expectError(error.ControllerNotAvailable, m.assign(9, 0));
}

test "assigning to an out-of-range player errors" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(0, "P"));
    _ = drain(&m);
    try testing.expectError(error.PlayerOutOfRange, m.assign(0, 999));
}

test "unassign releases the controller back to the pool" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(1, "P"));
    _ = drain(&m);
    try m.assign(1, 0);
    _ = drain(&m);

    m.unassign(0);
    const c = drain(&m);
    // Released controller re-enters the pool with a fresh availability.
    try testing.expectEqual(@as(usize, 1), c.available);
    try testing.expect(m.isAvailable(1));
    try testing.expect(!m.isPlayerActive(0));
    try testing.expectEqual(gamepad.NO_PLAYER, m.playerFor(1));
}

// ── Debounced-lost (engine-owned, the headline TV feature) ─────────────────

test "a transient drop within the debounce window does NOT fire lost" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0.2 });
    m.onConnected(connectedGuid(0, "Pad", G1));
    _ = drain(&m);
    try m.assign(0, 0);
    _ = drain(&m);

    // Drop at t=0, reconnect at t=0.1 (inside the 0.2s window).
    m.advance(0.0);
    m.onDisconnected(0);
    m.advance(0.1);
    m.onConnected(connectedGuid(0, "Pad", G1)); // same guid

    const c = drain(&m);
    // No lost (debounce never expired); a restored fires so a prompt can
    // clear, but crucially NEVER the {lost, restored} churn pair.
    try testing.expectEqual(@as(usize, 0), c.lost);
    try testing.expectEqual(@as(usize, 1), c.restored);
    try testing.expectEqual(@as(u32, 0), m.controllerFor(0)); // rebound
    try testing.expect(!m.isPlayerWaiting(0));
}

test "a drop past the debounce window fires player_controller_lost" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0.2 });
    m.onConnected(connectedGuid(0, "Pad", G1));
    _ = drain(&m);
    try m.assign(0, 0);
    _ = drain(&m);

    m.advance(0.0);
    m.onDisconnected(0);
    // Clock crosses the deadline with no reconnect.
    m.advance(0.5);

    const c = drain(&m);
    try testing.expectEqual(@as(usize, 1), c.lost);
    try testing.expectEqual(@as(u32, 0), c.last_lost_player);
    try testing.expect(m.isPlayerWaiting(0));
    try testing.expectEqual(gamepad.NO_CONTROLLER, m.controllerFor(0));
}

test "debounce disabled (0s) reports lost immediately on disconnect" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0 });
    m.onConnected(connectedGuid(0, "Pad", G1));
    _ = drain(&m);
    try m.assign(0, 0);
    _ = drain(&m);

    m.advance(0.0);
    m.onDisconnected(0);
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 1), c.lost);
}

// ── Identity-based resume (guid) ──────────────────────────────────────────

test "a same-guid replug after a real loss restores the SAME player" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0.2 });
    m.onConnected(connectedGuid(3, "Pad", G1));
    _ = drain(&m);
    try m.assign(3, 1); // player 1
    _ = drain(&m);

    m.advance(0.0);
    m.onDisconnected(3);
    m.advance(1.0); // truly lost
    try testing.expectEqual(@as(usize, 1), drain(&m).lost);

    // Replug on a DIFFERENT slot (Linux returns a new js* index) but same guid.
    m.onConnected(connectedGuid(9, "Pad", G1));
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 1), c.restored);
    try testing.expectEqual(@as(u32, 1), c.last_restored_player);
    try testing.expectEqual(@as(u32, 9), c.last_restored_controller);
    // Player 1 now backed by the new slot; no new pool entry.
    try testing.expectEqual(@as(u32, 9), m.controllerFor(1));
    try testing.expectEqual(@as(u32, 1), m.playerFor(9));
    try testing.expectEqual(@as(usize, 0), m.availableCount());
}

test "a different-guid controller after a loss does NOT hijack the player; it pools" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0.2 });
    m.onConnected(connectedGuid(0, "Pad1", G1));
    _ = drain(&m);
    try m.assign(0, 0);
    _ = drain(&m);

    m.advance(0.0);
    m.onDisconnected(0);
    m.advance(1.0);
    _ = drain(&m);

    // A genuinely different device (G2) connects — guid match fails, so it
    // must NOT steal player 0; it joins the pool instead.
    m.onConnected(connectedGuid(7, "Pad2", G2));
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 0), c.restored);
    try testing.expectEqual(@as(usize, 1), c.available);
    try testing.expect(m.isPlayerWaiting(0)); // still waiting
}

// ── no-guid heuristic resume (no stable key) ──────────────────────────────

test "with no guid, the next controller resumes the most-recently-vacated player" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0.2 });
    // Two players, neither with a guid (e.g. iOS).
    m.onConnected(GamepadEvent.connected(0, "P0"));
    m.onConnected(GamepadEvent.connected(1, "P1"));
    _ = drain(&m);
    try m.assign(0, 0);
    try m.assign(1, 1);
    _ = drain(&m);

    // Player 0 vacates first (t=0), player 1 vacates later (t=0.1).
    m.advance(0.0);
    m.onDisconnected(0);
    m.advance(0.1);
    m.onDisconnected(1);
    m.advance(1.0); // both lost
    _ = drain(&m);

    // Next no-guid controller resumes the MOST-recently-vacated → player 1.
    m.onConnected(GamepadEvent.connected(4, "new"));
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 1), c.restored);
    try testing.expectEqual(@as(u32, 1), c.last_restored_player);
    try testing.expectEqual(@as(u32, 4), m.controllerFor(1));
    // Player 0 still waiting.
    try testing.expect(m.isPlayerWaiting(0));
}

// ── Opt-in policy helpers ──────────────────────────────────────────────────

test "autoBindFreeSlots binds every pooled controller to a free player" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(0, "A"));
    m.onConnected(GamepadEvent.connected(1, "B"));
    _ = drain(&m);

    const n = m.autoBindFreeSlots();
    try testing.expectEqual(@as(usize, 2), n);
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 2), c.joined);
    try testing.expectEqual(@as(u32, 0), m.playerFor(0));
    try testing.expectEqual(@as(u32, 1), m.playerFor(1));
    try testing.expectEqual(@as(usize, 0), m.availableCount());
}

test "joinOnButton binds one pooled controller to the next free slot" {
    var m = Manager.init(.{});
    m.onConnected(GamepadEvent.connected(0, "A"));
    m.onConnected(GamepadEvent.connected(1, "B"));
    _ = drain(&m);

    // Player 0 already taken by A.
    try m.assign(0, 0);
    _ = drain(&m);

    const joined = m.joinOnButton(1);
    try testing.expect(joined != null);
    try testing.expectEqual(@as(u32, 1), joined.?); // next free slot
    try testing.expectEqual(@as(u32, 1), m.playerFor(1));
    try testing.expectEqual(@as(?u32, null), m.joinOnButton(99)); // not available
}

// ── Review fixes (labelle-gamepad#9) ────────────────────────────────────────

test "a second pad with the same guid does not steal a live player; it pools" {
    var m = Manager.init(.{});
    m.onConnected(connectedGuid(0, "Pad", G1));
    _ = drain(&m);
    try m.assign(0, 0);
    _ = drain(&m);

    // Same model, same guid, on another slot, while slot 0 is still live.
    m.onConnected(connectedGuid(1, "Pad", G1));
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 0), c.restored);
    try testing.expectEqual(@as(usize, 1), c.available);
    try testing.expectEqual(@as(u32, 0), m.controllerFor(0));
    try testing.expect(m.isAvailable(1));
    try m.assign(1, 1);
    try testing.expectEqual(@as(u32, 1), m.controllerFor(1));
}

test "a no-guid pad does not take a player that waits for a known guid" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0 });
    m.onConnected(connectedGuid(0, "Pad", G1));
    _ = drain(&m);
    try m.assign(0, 0);
    m.onDisconnected(0);
    _ = drain(&m);

    m.onConnected(GamepadEvent.connected(3, "Other"));
    const c = drain(&m);
    try testing.expectEqual(@as(usize, 0), c.restored);
    try testing.expectEqual(@as(usize, 1), c.available);
    try testing.expect(m.isPlayerWaiting(0));
}

test "equal vacate times: disconnect order picks the most recent player" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0.2 });
    m.onConnected(GamepadEvent.connected(0, "P0"));
    m.onConnected(GamepadEvent.connected(1, "P1"));
    try m.assign(0, 0);
    try m.assign(1, 1);
    _ = drain(&m);

    // Player 1 then player 0 drop between the same two clock ticks.
    m.advance(0.5);
    m.onDisconnected(1);
    m.onDisconnected(0);
    m.onConnected(GamepadEvent.connected(4, "new"));
    const c = drain(&m);
    try testing.expectEqual(@as(u32, 0), c.last_restored_player);
}

test "a heuristic restore refreshes the whole controller snapshot" {
    var m = Manager.init(.{ .debounce_lost_seconds = 0 });
    var xbox = GamepadEvent.connected(0, "Xbox Wireless Controller");
    xbox.type_hint = .xbox;
    m.onConnected(xbox);
    try m.assign(0, 0);
    m.onDisconnected(0);
    _ = drain(&m);

    var ps = GamepadEvent.connected(2, "DualSense Wireless Controller");
    ps.type_hint = .playstation;
    m.onConnected(ps);
    try testing.expectEqual(@as(u32, 2), m.controllerFor(0));
    _ = drain(&m);

    m.unassign(0);
    var pool: [4]gamepad.ControllerInfo = undefined;
    try testing.expectEqual(@as(usize, 1), m.availableControllers(&pool));
    try testing.expectEqual(@as(u32, 2), pool[0].controller_id);
    try testing.expectEqualStrings("DualSense Wireless Controller", pool[0].nameSlice());
    try testing.expectEqual(gamepad.TypeHint.playstation, pool[0].type_hint);
}
