//! Gamepad runtime probe: the Linux uinput runtime check, on Windows a
//! manual check of the XInput source against real or virtual pads, and on
//! macOS a manual check of the GameController source.
//!
//! Adapted from labelle-core `src/evdev_probe_main.zig` (labelle-core#33).
//! The core probe called the source directly; this one goes through the
//! plugin's public module the way a game does: `Systems.frameBegin` pumps the
//! source every poll tick, hotplug arrives as `gamepad.connected` /
//! `gamepad.disconnected` events on a stand-in game, and state is read with
//! `gamepad.isButtonPressed` / `gamepad.axisValue`. It runs for ~16 seconds
//! and prints one machine-greppable line per observation:
//!
//!   EVENT kind=connected slot=0 guid=<32 hex> name=Virtual Pad A
//!   EVENT kind=disconnected slot=0
//!   STATE slot=0 btn=7 pressed
//!   STATE slot=0 axis=0 val=1.00
//!   DESCRIBE slot=0 guid=<32 hex> name=...
//!   TIMING pump calls=N avg_ns=... max_ns=...
//!
//! STATE button lines are press edges; axis lines print when a value moves by
//! more than 0.5 from the last printed value. Driven by
//! `tools/uinput_feeder.py` and asserted by `tools/run_detection_check.sh`.
//! Works on any Linux with `/dev/uinput`, including stock WSL2. On Windows
//! the same binary watches the XInput source (`SOURCE xinput`). On macOS it
//! watches the GameController source (`SOURCE apple_gc`) and runs the main
//! run loop between polls, as a windowed game does, because GameController
//! discovers pads and delivers their input through it.

const std = @import("std");
const builtin = @import("builtin");
const gamepad = @import("gamepad");

const RUN_NS: u64 = 16 * std.time.ns_per_s;
const POLL_NS: u64 = 50 * std.time.ns_per_ms;
const MAX_SLOTS: u32 = 8;

const win = struct {
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) i32;
    extern "kernel32" fn QueryPerformanceFrequency(freq: *i64) callconv(.winapi) i32;
};

/// CoreFoundation's run loop, loaded at runtime like the sources load
/// their libraries (macOS only).
const cf = struct {
    const RunInMode = *const fn (mode: ?*const anyopaque, seconds: f64, return_after_source: u8) callconv(.c) i32;
    var run_in_mode: ?RunInMode = null;
    var default_mode: ?*const anyopaque = null;

    fn load() void {
        var lib = std.DynLib.open("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation") catch return;
        run_in_mode = lib.lookup(RunInMode, "CFRunLoopRunInMode");
        // `kCFRunLoopDefaultMode` is a `CFStringRef` variable.
        const mode_ptr = lib.lookup(*const ?*const anyopaque, "kCFRunLoopDefaultMode") orelse return;
        default_mode = mode_ptr.*;
    }
};

/// `+[GCController setShouldMonitorBackgroundEvents:YES]` (macOS 11.3+).
/// GameController sends input only to the foreground app, and this CLI
/// probe has no window, so without it a pad would connect while its buttons
/// and axes stay at rest. Probe only: a game gets input while it is in the
/// foreground, which is what players expect. Call after `Systems.setup`,
/// which loads GameController.framework.
fn monitorBackgroundEvents() void {
    var lib = std.DynLib.open("/usr/lib/libobjc.A.dylib") catch return;
    const get_class = lib.lookup(*const fn ([*:0]const u8) callconv(.c) ?*anyopaque, "objc_getClass") orelse return;
    const register = lib.lookup(*const fn ([*:0]const u8) callconv(.c) ?*anyopaque, "sel_registerName") orelse return;
    const msg_send = lib.lookup(*const fn () callconv(.c) void, "objc_msgSend") orelse return;
    const cls = get_class("GCController") orelse return;
    const setter = register("setShouldMonitorBackgroundEvents:");
    // `(id, SEL, SEL) -> BOOL` and `(id, SEL, BOOL) -> void`.
    const responds: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) u8 = @ptrCast(msg_send);
    const set_bool: *const fn (?*anyopaque, ?*anyopaque, u8) callconv(.c) void = @ptrCast(msg_send);
    if (responds(cls, register("respondsToSelector:"), setter) == 0) {
        std.debug.print("NOTE background monitoring unavailable (macOS < 11.3): keep the probe focused\n", .{});
        return;
    }
    set_bool(cls, setter, 1);
    std.debug.print("NOTE GameController background events on\n", .{});
}

/// Plain sleep with no `Io`: nanosleep on Linux, `Sleep` on Windows, and on
/// macOS the main run loop for the same time. No-op on other hosts, where
/// the probe has nothing to watch anyway.
fn sleepPoll() void {
    if (comptime builtin.target.os.tag == .macos) {
        if (cf.run_in_mode) |run| {
            if (cf.default_mode) |mode| {
                _ = run(mode, @as(f64, @floatFromInt(POLL_NS)) / std.time.ns_per_s, 0);
                return;
            }
        }
        const ts: std.c.timespec = .{ .sec = 0, .nsec = POLL_NS };
        _ = std.c.nanosleep(&ts, null);
    } else if (comptime builtin.target.os.tag == .linux) {
        const ts: std.os.linux.timespec = .{ .sec = 0, .nsec = POLL_NS };
        _ = std.os.linux.nanosleep(&ts, null);
    } else if (comptime builtin.target.os.tag == .windows) {
        win.Sleep(@intCast(POLL_NS / std.time.ns_per_ms));
    }
}

fn nowNs() u64 {
    if (comptime builtin.target.os.tag == .macos) {
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    } else if (comptime builtin.target.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    } else if (comptime builtin.target.os.tag == .windows) {
        var count: i64 = 0;
        var freq: i64 = 1;
        _ = win.QueryPerformanceCounter(&count);
        _ = win.QueryPerformanceFrequency(&freq);
        return @intCast(@divTrunc(@as(i128, count) * std.time.ns_per_s, freq));
    }
    return 0;
}

fn guidHex(guid: ?[16]u8, buf: *[32]u8) []const u8 {
    const g = guid orelse return "none";
    const hex = "0123456789abcdef";
    for (g, 0..) |b, i| {
        buf[i * 2] = hex[b >> 4];
        buf[i * 2 + 1] = hex[b & 0xf];
    }
    return buf;
}

/// Stand-in for the engine's `Game`: prints the hotplug events the plugin
/// emits, in the core probe's EVENT format.
const ProbeGame = struct {
    pub fn emitEngineEvent(_: *ProbeGame, comptime tag: []const u8, payload: anytype) void {
        if (comptime std.mem.eql(u8, tag, "gamepad__connected")) {
            var hexbuf: [32]u8 = undefined;
            const len = @min(payload.name_len, gamepad.NAME_CAPACITY);
            std.debug.print("EVENT kind=connected slot={d} guid={s} name={s}\n", .{
                payload.id, guidHex(payload.guid, &hexbuf), payload.name[0..len],
            });
        } else if (comptime std.mem.eql(u8, tag, "gamepad__disconnected")) {
            std.debug.print("EVENT kind=disconnected slot={d}\n", .{payload.id});
        }
    }
};

pub fn main() void {
    std.debug.print("SOURCE {s}\n", .{gamepad.source_name});
    if (comptime builtin.target.os.tag == .macos) cf.load();
    var game = ProbeGame{};
    gamepad.Systems.setup(&game);
    if (comptime builtin.target.os.tag == .macos) monitorBackgroundEvents();
    defer gamepad.Systems.deinit();

    var last_axes: [MAX_SLOTS][gamepad.mapping.AXIS_COUNT]f32 = @splat(@splat(0));

    var calls: u64 = 0;
    var total_ns: u64 = 0;
    var max_ns: u64 = 0;

    var elapsed: u64 = 0;
    while (elapsed < RUN_NS) : (elapsed += POLL_NS) {
        const t0 = nowNs();
        gamepad.Systems.frameBegin(&game, @as(f32, @floatFromInt(POLL_NS)) / std.time.ns_per_s);
        const dt = nowNs() - t0;
        calls += 1;
        total_ns += dt;
        if (dt > max_ns) max_ns = dt;

        var slot: u32 = 0;
        while (slot < MAX_SLOTS) : (slot += 1) {
            if (!gamepad.isAvailable(slot)) continue;
            for (std.enums.values(gamepad.Button)) |btn| {
                if (btn == .unknown) continue;
                if (gamepad.isButtonPressed(slot, btn)) {
                    std.debug.print("STATE slot={d} btn={d} pressed\n", .{ slot, @backingInt(btn) });
                }
            }
            for (std.enums.values(gamepad.Axis)) |axis| {
                const i = @backingInt(axis);
                const v = gamepad.axisValue(slot, axis);
                if (@abs(v - last_axes[slot][i]) > 0.5) {
                    std.debug.print("STATE slot={d} axis={d} val={d:.2}\n", .{ slot, i, v });
                    last_axes[slot][i] = v;
                }
            }
        }
        sleepPoll();
    }

    // Final snapshot: after the feeder has destroyed every pad this should
    // print nothing; a non-empty list means slots were not freed.
    var descs: [16]gamepad.GamepadDescription = undefined;
    const dn = gamepad.describe(&descs);
    for (descs[0..dn]) |*d| {
        var hexbuf: [32]u8 = undefined;
        std.debug.print("DESCRIBE slot={d} guid={s} name={s}\n", .{
            d.slot, guidHex(d.guid, &hexbuf), d.nameSlice(),
        });
    }

    if (calls > 0) {
        std.debug.print("TIMING pump calls={d} avg_ns={d} max_ns={d}\n", .{ calls, total_ns / calls, max_ns });
    }
}
