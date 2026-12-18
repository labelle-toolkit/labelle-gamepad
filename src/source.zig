//! Source selection and the source contract.
//!
//! A *source* is one file under `src/sources/` that talks to one platform
//! API. Exactly one source is compiled into a game, chosen at comptime from
//! the build target and the project's `.source` param:
//!
//! | `.source`   | Linux (not Android) | Android       | Windows       | macOS         | iOS, tvOS     | wasm (emscripten) | everything else |
//! |-------------|---------------------|---------------|---------------|---------------|---------------|-------------------|-----------------|
//! | `.auto`     | evdev               | android       | xinput        | apple_gc      | apple_gc      | web               | null            |
//! | `.evdev`    | evdev               | compile error | compile error | compile error | compile error | compile error     | compile error   |
//! | `.android`  | compile error       | android       | compile error | compile error | compile error | compile error     | compile error   |
//! | `.xinput`   | compile error       | compile error | xinput        | compile error | compile error | compile error     | compile error   |
//! | `.apple_gc` | compile error       | compile error | compile error | apple_gc      | apple_gc      | compile error     | compile error   |
//! | `.sdl2`     | sdl2                | compile error | sdl2          | sdl2          | compile error | compile error     | compile error   |
//! | `.web`      | compile error       | compile error | compile error | compile error | compile error | web               | compile error   |
//! | `.none`     | null                | null          | null          | null          | null          | null              | null            |
//!
//! `.sdl2` is opt-in only: SDL2 is loaded at runtime (never linked) and the
//! game ships it. `.auto` never picks it.
//!
//! `.web` (and `.auto` on wasm) is the browser Gamepad API source (#55). Its
//! JavaScript (`web/gamepad.lib.js`) reaches the emcc link through
//! `.web_js` in `plugin.labelle`. A target with no native source (freestanding
//! wasm, other OSes) gets the null source from `.auto`. Android reports
//! `os == .linux` but gets its own source, never evdev.
//!
//! ## The contract
//!
//! A source is a namespace (a file) with these declarations. All run on
//! the game thread; none may block.
//!
//! ```zig
//! pub const name: []const u8;                // shown by describe()/logs
//! pub fn init() void;                        // idempotent; failures degrade to "no pads"
//! pub fn deinit() void;
//! pub fn pollEvents(out: []GamepadEvent) usize;     // drain hotplug edges
//! pub fn describe(out: []GamepadDescription) usize; // diagnostic snapshot
//! pub fn update() void;                      // once per frame: rotate + sample state
//! pub fn isAvailable(slot: u32) bool;
//! pub fn isButtonDown(slot: u32, button: u32) bool;    // canonical codes (mapping.zig)
//! pub fn isButtonPressed(slot: u32, button: u32) bool; // up->down edge of the last update()
//! pub fn axisValue(slot: u32, axis: u32) f32;          // sticks [-1,1], triggers [0,1]
//! ```
//!
//! `pollEvents` must uphold the edge-ack invariant documented on
//! `types.GamepadEvent`.

const std = @import("std");
const builtin = @import("builtin");
const params = @import("plugin_params");

/// Every declaration a source must provide.
pub const required_decls = [_][]const u8{
    "name",
    "init",
    "deinit",
    "pollEvents",
    "describe",
    "update",
    "isAvailable",
    "isButtonDown",
    "isButtonPressed",
    "axisValue",
};

/// Compile error unless `S` implements the whole source contract.
pub fn assertContract(comptime S: type) void {
    inline for (required_decls) |decl| {
        if (!@hasDecl(S, decl))
            @compileError("gamepad source '" ++ @typeName(S) ++ "' is missing `" ++ decl ++ "`");
    }
}

/// The `.source` param the project asked for, as a tag name. `"auto"` when
/// the params module does not declare it.
pub const requested: []const u8 = if (@hasDecl(params, "source")) @tagName(params.source) else "auto";

/// The source for a target (`os`, `abi`) given the requested `.source`
/// param. Takes the two target fields rather than a whole `std.Target` so
/// the table is unit-testable for every target from any host.
pub fn select(comptime os: std.Target.Os.Tag, comptime abi: std.Target.Abi, comptime request: []const u8) type {
    const desktop_linux = os == .linux and abi != .android and abi != .androideabi;
    const apple = os == .macos or os == .ios or os == .tvos;
    if (std.mem.eql(u8, request, "none")) return @import("sources/null.zig");
    const android = os == .linux and (abi == .android or abi == .androideabi);
    if (std.mem.eql(u8, request, "auto")) {
        if (desktop_linux) return @import("sources/linux.zig").Source;
        if (android) return @import("sources/android/android.zig");
        if (os == .windows) return @import("sources/xinput.zig");
        if (apple) return @import("sources/apple_gc.zig");
        if (os == .emscripten) return @import("sources/web.zig");
        return @import("sources/null.zig");
    }
    if (std.mem.eql(u8, request, "web")) {
        if (os != .emscripten) @compileError("labelle-gamepad: `.source = .web` is for wasm (emscripten) only; use `.auto`");
        return @import("sources/web.zig");
    }
    if (std.mem.eql(u8, request, "apple_gc")) {
        if (!apple) @compileError("labelle-gamepad: `.source = .apple_gc` is for macOS, iOS and tvOS only; use `.auto`");
        return @import("sources/apple_gc.zig");
    }
    if (std.mem.eql(u8, request, "xinput")) {
        if (os != .windows) @compileError("labelle-gamepad: `.source = .xinput` is Windows-only; use `.auto`");
        return @import("sources/xinput.zig");
    }
    if (std.mem.eql(u8, request, "android")) {
        if (!android) @compileError("labelle-gamepad: `.source = .android` is Android-only; use `.auto`");
        return @import("sources/android/android.zig");
    }
    if (std.mem.eql(u8, request, "sdl2")) {
        if (!@import("sources/sdl2.zig").supported(os, abi))
            @compileError("labelle-gamepad: `.source = .sdl2` needs Windows, desktop Linux or macOS");
        return @import("sources/sdl2.zig");
    }
    if (std.mem.eql(u8, request, "evdev")) {
        if (!desktop_linux) @compileError("labelle-gamepad: `.source = .evdev` is Linux-only; use `.auto`");
        return @import("sources/linux.zig").Source;
    }
    @compileError("labelle-gamepad: unknown `.source = ." ++ request ++ "`");
}

/// The source compiled into this build.
pub const Active = select(builtin.target.os.tag, builtin.target.abi, requested);

comptime {
    assertContract(Active);
}

const null_source = @import("sources/null.zig");
const linux_source = @import("sources/linux.zig").Source;
const xinput_source = @import("sources/xinput.zig");
const android_source = @import("sources/android/android.zig");
const sdl2_source = @import("sources/sdl2.zig");
const apple_gc_source = @import("sources/apple_gc.zig");
const web_source = @import("sources/web.zig");

test "select: .none is the null source on every target" {
    try std.testing.expect(select(.linux, .gnu, "none") == null_source);
    try std.testing.expect(select(.windows, .gnu, "none") == null_source);
    try std.testing.expect(select(.macos, .none, "none") == null_source);
    try std.testing.expect(select(.linux, .android, "none") == null_source);
}

test "select: .auto and .evdev pick evdev on desktop Linux, never on Android" {
    try std.testing.expect(select(.linux, .gnu, "auto") == linux_source);
    try std.testing.expect(select(.linux, .musl, "auto") == linux_source);
    try std.testing.expect(select(.linux, .gnu, "evdev") == linux_source);
    try std.testing.expect(select(.linux, .android, "auto") != linux_source);
}

test "select: .auto and .xinput pick xinput on Windows" {
    try std.testing.expect(select(.windows, .gnu, "auto") == xinput_source);
    try std.testing.expect(select(.windows, .msvc, "auto") == xinput_source);
    try std.testing.expect(select(.windows, .gnu, "xinput") == xinput_source);
    try std.testing.expect(select(.linux, .gnu, "auto") != xinput_source);
}

test "select: .auto and .android pick the android source on Android only" {
    try std.testing.expect(select(.linux, .android, "auto") == android_source);
    try std.testing.expect(select(.linux, .androideabi, "auto") == android_source);
    try std.testing.expect(select(.linux, .android, "android") == android_source);
    try std.testing.expect(select(.linux, .gnu, "auto") != android_source);
}

test "select: .sdl2 is opt-in on Windows, desktop Linux and macOS" {
    try std.testing.expect(select(.windows, .gnu, "sdl2") == sdl2_source);
    try std.testing.expect(select(.linux, .gnu, "sdl2") == sdl2_source);
    try std.testing.expect(select(.macos, .none, "sdl2") == sdl2_source);
    try std.testing.expect(select(.windows, .gnu, "auto") != sdl2_source);
    try std.testing.expect(select(.linux, .gnu, "auto") != sdl2_source);
    try std.testing.expect(select(.linux, .android, "auto") != sdl2_source);
}

test "the sdl2 source satisfies the contract on every host" {
    comptime assertContract(sdl2_source);
    try std.testing.expectEqualStrings("sdl2", sdl2_source.name);
}

test "select: .auto and .apple_gc pick GameController on macOS, iOS and tvOS" {
    try std.testing.expect(select(.macos, .none, "auto") == apple_gc_source);
    try std.testing.expect(select(.ios, .none, "auto") == apple_gc_source);
    try std.testing.expect(select(.ios, .simulator, "auto") == apple_gc_source);
    try std.testing.expect(select(.tvos, .none, "auto") == apple_gc_source);
    try std.testing.expect(select(.macos, .none, "apple_gc") == apple_gc_source);
    try std.testing.expect(select(.ios, .none, "apple_gc") == apple_gc_source);
    try std.testing.expect(select(.linux, .gnu, "auto") != apple_gc_source);
}

test "select: .auto and .web pick the browser source on wasm (emscripten)" {
    try std.testing.expect(select(.emscripten, .none, "auto") == web_source);
    try std.testing.expect(select(.emscripten, .none, "web") == web_source);
    try std.testing.expect(select(.emscripten, .none, "none") == null_source);
    try std.testing.expect(select(.linux, .gnu, "auto") != web_source);
}

test "select: .auto falls back to the null source where no native source exists" {
    try std.testing.expect(select(.freestanding, .none, "auto") == null_source);
    try std.testing.expect(select(.wasi, .musl, "auto") == null_source);
}

test "the web source satisfies the contract on every host" {
    comptime assertContract(web_source);
    try std.testing.expectEqualStrings("web", web_source.name);
    _ = @import("sources/web.zig");
}

test "the null source satisfies the contract and reads idle" {
    comptime assertContract(null_source);
    null_source.init();
    defer null_source.deinit();
    null_source.update();
    var evs: [4]@import("types.zig").GamepadEvent = undefined;
    try std.testing.expectEqual(@as(usize, 0), null_source.pollEvents(&evs));
    var descs: [4]@import("types.zig").GamepadDescription = undefined;
    try std.testing.expectEqual(@as(usize, 0), null_source.describe(&descs));
    try std.testing.expect(!null_source.isAvailable(0));
    try std.testing.expect(!null_source.isButtonDown(0, 7));
    try std.testing.expect(!null_source.isButtonPressed(0, 7));
    try std.testing.expectEqual(@as(f32, 0), null_source.axisValue(0, 0));
}

test "the xinput source satisfies the contract on every host" {
    comptime assertContract(xinput_source);
    try std.testing.expectEqualStrings("xinput", xinput_source.name);
}

test "the apple_gc source satisfies the contract on every host" {
    comptime assertContract(apple_gc_source);
    try std.testing.expectEqualStrings("apple_gc", apple_gc_source.name);
}

test "the evdev source satisfies the contract on every host" {
    comptime assertContract(linux_source);
    try std.testing.expectEqualStrings("evdev", linux_source.name);
    _ = @import("sources/linux.zig");
}

test "the android source satisfies the contract on every host" {
    comptime assertContract(android_source);
    try std.testing.expectEqualStrings("android", android_source.name);
    _ = @import("sources/android/android.zig");
    _ = @import("sources/android/state.zig");
}
