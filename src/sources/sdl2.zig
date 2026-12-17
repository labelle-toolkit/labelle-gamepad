//! Opt-in desktop gamepad source: SDL2's GameController API, loaded at
//! runtime (labelle-toolkit/labelle-gamepad#6).
//!
//! Selected only with `.params = .{ .source = .sdl2 }`, on Windows, desktop
//! Linux and macOS. It covers what the native sources leave out, mainly
//! PlayStation and Switch pads on Windows, where `.auto` is XInput (Epic
//! labelle-toolkit/labelle-gamepad#1, Q1). Moved from labelle-sdl-gamepad,
//! with two changes from the Epic (Q2):
//!
//! * **No link-time dependency.** `init()` loads SDL2 at runtime and
//!   resolves every function it uses; with no SDL2, or one missing a symbol,
//!   the source reads idle and logs one warning. The game ships SDL2 itself:
//!   `SDL2.dll` next to the executable (or in System32; the current
//!   directory is never searched), `libSDL2-2.0.so.0` on Linux, and
//!   on macOS `SDL2.framework` in the app bundle's `Contents/Frameworks`
//!   or `libSDL2-2.0.0.dylib` next to the executable (then
//!   `/Library/Frameworks` and Homebrew's `/opt/homebrew/lib` and
//!   `/usr/local/lib`; never the current directory).
//! * **Event-free.** The source never calls `SDL_PollEvent`, so it can run
//!   next to a backend that owns SDL's event loop (the SDL render backend),
//!   as long as that backend uses the same dynamically loaded SDL2: a
//!   statically linked SDL is a second, separate SDL instance.
//!   Each refresh calls `SDL_GameControllerUpdate` (which also runs SDL's
//!   device detection), then diffs the attached joysticks by instance id:
//!   new game controllers are opened into the lowest free slot, and slots
//!   whose controller reports detached are closed. When no SDL video
//!   subsystem is up, nobody else drains SDL's queue, so the source flushes
//!   the joystick and controller events itself to keep it bounded.
//!
//! Slots, edges and state follow the XInput source: connect and disconnect
//! become `GamepadEvent`s with the edge-ack invariant, undelivered
//! transitions are kept per slot, and a pad reads idle until its connect is
//! delivered. Buttons use the physical layout (the bottom face button is
//! `right_face_down` whatever its label), sticks are in [-1, 1] with +Y down
//! (SDL's own convention), triggers in [0, 1], and a trigger past
//! `TRIGGER_BUTTON_THRESHOLD` also reads as its `*_trigger_2` button. Names,
//! the type hint and SDL's 16-byte joystick GUID come from SDL.
//!
//! `.hidapi = true` turns on SDL's HIDAPI drivers (raw-HID decoding of
//! Switch and some PlayStation pads). It is off by default because its
//! device init can block for seconds on connect. On Windows, with no SDL
//! window, the source also turns off SDL's RawInput driver: it is fed by
//! window messages nobody pumps in event-free mode, so Xbox pads would
//! never update; SDL then reads them through XInput. The source also sets
//! `SDL_GAMECONTROLLER_USE_BUTTON_LABELS` to "0", so HIDAPI Nintendo pads
//! keep positional face buttons. Hints are only set
//! when the source is the first to start SDL's joystick subsystem. If the
//! host started it in label mode (SDL's default), Nintendo pads are read
//! with A/B and X/Y swapped back to positions (#27).
//!
//! Opening a controller can take SDL a while: on Windows, connecting a
//! DirectInput pad (a DualShock 4, say) re-enumerates devices, which was
//! measured at up to ~0.3 s in the frame that sees it. Steady-state frames
//! cost about 0.3 ms.
//!
//! Everything runs on the caller's thread. On every target the file
//! compiles, and its logic is unit-tested on every host against a fake SDL.

const builtin = @import("builtin");
const std = @import("std");
const params = @import("plugin_params");

const types = @import("../types.zig");
const mapping = @import("../mapping.zig");
const GamepadEvent = types.GamepadEvent;
const GamepadDescription = types.GamepadDescription;
const Button = types.Button;
const Axis = types.Axis;

pub const name = "sdl2";

/// Controllers tracked at once.
pub const MAX_PADS: u32 = 8;

/// `.hidapi` param: SDL's HIDAPI drivers on (see the file comment).
pub const hidapi: bool = if (@hasDecl(params, "hidapi")) params.hidapi else false;

const MAX_CANONICAL_BUTTON = mapping.MAX_CANONICAL_BUTTON;
const AXIS_COUNT = mapping.AXIS_COUNT;

const os = builtin.target.os.tag;
const is_windows = os == .windows;

/// Targets that may select this source (`source.zig`).
pub fn supported(comptime target_os: std.Target.Os.Tag, comptime abi: std.Target.Abi) bool {
    return switch (target_os) {
        .windows, .macos => true,
        .linux => abi != .android and abi != .androideabi,
        else => false,
    };
}

// ── SDL2 ABI (SDL.h, SDL_gamecontroller.h) ─────────────────────────────

const SDL_INIT_VIDEO: u32 = 0x00000020;
const SDL_INIT_JOYSTICK: u32 = 0x00000200;
const SDL_INIT_GAMECONTROLLER: u32 = 0x00002000;
const SDL_INIT_EVENTS: u32 = 0x00004000;
const SUBSYSTEMS = SDL_INIT_GAMECONTROLLER | SDL_INIT_JOYSTICK;

/// Event types the joystick and game controller subsystems push:
/// SDL_JOYAXISMOTION (0x600) through the controller sensor and touchpad
/// events (0x65x).
const SDL_JOYSTICK_EVENTS_FIRST: u32 = 0x600;
const SDL_JOYSTICK_EVENTS_LAST: u32 = 0x6FF;

pub const SDL_CONTROLLER_BUTTON_A: c_int = 0;
pub const SDL_CONTROLLER_BUTTON_B: c_int = 1;
pub const SDL_CONTROLLER_BUTTON_X: c_int = 2;
pub const SDL_CONTROLLER_BUTTON_Y: c_int = 3;
pub const SDL_CONTROLLER_BUTTON_BACK: c_int = 4;
pub const SDL_CONTROLLER_BUTTON_GUIDE: c_int = 5;
pub const SDL_CONTROLLER_BUTTON_START: c_int = 6;
pub const SDL_CONTROLLER_BUTTON_LEFTSTICK: c_int = 7;
pub const SDL_CONTROLLER_BUTTON_RIGHTSTICK: c_int = 8;
pub const SDL_CONTROLLER_BUTTON_LEFTSHOULDER: c_int = 9;
pub const SDL_CONTROLLER_BUTTON_RIGHTSHOULDER: c_int = 10;
pub const SDL_CONTROLLER_BUTTON_DPAD_UP: c_int = 11;
pub const SDL_CONTROLLER_BUTTON_DPAD_DOWN: c_int = 12;
pub const SDL_CONTROLLER_BUTTON_DPAD_LEFT: c_int = 13;
pub const SDL_CONTROLLER_BUTTON_DPAD_RIGHT: c_int = 14;

pub const SDL_CONTROLLER_AXIS_LEFTX: c_int = 0;
pub const SDL_CONTROLLER_AXIS_LEFTY: c_int = 1;
pub const SDL_CONTROLLER_AXIS_RIGHTX: c_int = 2;
pub const SDL_CONTROLLER_AXIS_RIGHTY: c_int = 3;
pub const SDL_CONTROLLER_AXIS_TRIGGERLEFT: c_int = 4;
pub const SDL_CONTROLLER_AXIS_TRIGGERRIGHT: c_int = 5;

pub const Controller = opaque {};
pub const JoystickGUID = extern struct { data: [16]u8 };

/// The SDL2 functions the source uses, resolved by name at `init()`.
/// Field names are the exported symbol names.
pub const Api = struct {
    SDL_SetHint: *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    SDL_InitSubSystem: *const fn (u32) callconv(.c) c_int,
    SDL_QuitSubSystem: *const fn (u32) callconv(.c) void,
    SDL_WasInit: *const fn (u32) callconv(.c) u32,
    SDL_FlushEvents: *const fn (u32, u32) callconv(.c) void,
    SDL_GameControllerUpdate: *const fn () callconv(.c) void,
    SDL_NumJoysticks: *const fn () callconv(.c) c_int,
    SDL_IsGameController: *const fn (c_int) callconv(.c) c_int,
    SDL_JoystickGetDeviceInstanceID: *const fn (c_int) callconv(.c) i32,
    SDL_JoystickGetDeviceGUID: *const fn (c_int) callconv(.c) JoystickGUID,
    SDL_GameControllerOpen: *const fn (c_int) callconv(.c) ?*Controller,
    SDL_GameControllerClose: *const fn (*Controller) callconv(.c) void,
    SDL_GameControllerGetAttached: *const fn (*Controller) callconv(.c) c_int,
    SDL_GameControllerName: *const fn (*Controller) callconv(.c) ?[*:0]const u8,
    SDL_GameControllerGetButton: *const fn (*Controller, c_int) callconv(.c) u8,
    SDL_GameControllerGetAxis: *const fn (*Controller, c_int) callconv(.c) i16,
    SDL_GetHint: *const fn ([*:0]const u8) callconv(.c) ?[*:0]const u8,
    SDL_GameControllerMapping: *const fn (*Controller) callconv(.c) ?[*:0]u8,
    SDL_GameControllerGetBindForButton: *const fn (*Controller, c_int) callconv(.c) ButtonBind,
    SDL_free: *const fn (?*anyopaque) callconv(.c) void,
    /// SDL 2.0.12+. Optional: an older SDL has no controller types and no
    /// label mode, so nothing needs swapping.
    SDL_GameControllerGetType: ?*const fn (*Controller) callconv(.c) c_int = null,
};

/// `SDL_GameControllerButtonBind`: what the active mapping binds a
/// controller button to (a joystick button, axis or hat).
pub const ButtonBind = extern struct {
    bind_type: c_int = 0,
    value: [2]c_int = .{ 0, 0 },

    fn eql(a: ButtonBind, b: ButtonBind) bool {
        return a.bind_type == b.bind_type and a.value[0] == b.value[0] and a.value[1] == b.value[1];
    }
};

pub const SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO: c_int = 5;
pub const SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_JOYCON_LEFT: c_int = 11;
pub const SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_JOYCON_RIGHT: c_int = 12;
pub const SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_JOYCON_PAIR: c_int = 13;

// ── Mapping ────────────────────────────────────────────────────────────

/// SDL button → canonical button, physical positions (A is the bottom face
/// button on every pad SDL maps, whatever is printed on it).
const button_map = [_]struct { sdl: c_int, button: Button }{
    .{ .sdl = SDL_CONTROLLER_BUTTON_DPAD_UP, .button = .left_face_up },
    .{ .sdl = SDL_CONTROLLER_BUTTON_DPAD_RIGHT, .button = .left_face_right },
    .{ .sdl = SDL_CONTROLLER_BUTTON_DPAD_DOWN, .button = .left_face_down },
    .{ .sdl = SDL_CONTROLLER_BUTTON_DPAD_LEFT, .button = .left_face_left },
    .{ .sdl = SDL_CONTROLLER_BUTTON_Y, .button = .right_face_up },
    .{ .sdl = SDL_CONTROLLER_BUTTON_B, .button = .right_face_right },
    .{ .sdl = SDL_CONTROLLER_BUTTON_A, .button = .right_face_down },
    .{ .sdl = SDL_CONTROLLER_BUTTON_X, .button = .right_face_left },
    .{ .sdl = SDL_CONTROLLER_BUTTON_LEFTSHOULDER, .button = .left_trigger_1 },
    .{ .sdl = SDL_CONTROLLER_BUTTON_RIGHTSHOULDER, .button = .right_trigger_1 },
    .{ .sdl = SDL_CONTROLLER_BUTTON_BACK, .button = .middle_left },
    .{ .sdl = SDL_CONTROLLER_BUTTON_GUIDE, .button = .middle },
    .{ .sdl = SDL_CONTROLLER_BUTTON_START, .button = .middle_right },
    .{ .sdl = SDL_CONTROLLER_BUTTON_LEFTSTICK, .button = .left_thumb },
    .{ .sdl = SDL_CONTROLLER_BUTTON_RIGHTSTICK, .button = .right_thumb },
};

/// SDL axis → canonical axis. SDL's +Y is already down.
const axis_map = [_]struct { sdl: c_int, axis: Axis }{
    .{ .sdl = SDL_CONTROLLER_AXIS_LEFTX, .axis = .left_x },
    .{ .sdl = SDL_CONTROLLER_AXIS_LEFTY, .axis = .left_y },
    .{ .sdl = SDL_CONTROLLER_AXIS_RIGHTX, .axis = .right_x },
    .{ .sdl = SDL_CONTROLLER_AXIS_RIGHTY, .axis = .right_y },
    .{ .sdl = SDL_CONTROLLER_AXIS_TRIGGERLEFT, .axis = .left_trigger },
    .{ .sdl = SDL_CONTROLLER_AXIS_TRIGGERRIGHT, .axis = .right_trigger },
};

/// A raw SDL axis sample, normalized: sticks to [-1, 1] (each sign by its
/// own magnitude, so both ends are exact and 0 stays 0), triggers to [0, 1].
pub fn normalizeAxis(raw: i16, is_trigger: bool) f32 {
    const v: f32 = @floatFromInt(raw);
    if (is_trigger) return if (v <= 0) 0 else @min(v / 32767.0, 1.0);
    if (v >= 0) return @min(v / 32767.0, 1.0);
    return @max(v / 32768.0, -1.0);
}

fn isTrigger(a: Axis) bool {
    return a == .left_trigger or a == .right_trigger;
}

// ── Runtime loading ────────────────────────────────────────────────────

const win = struct {
    const HMODULE = *opaque {};
    /// The application directory, System32 and `AddDllDirectory` paths;
    /// never the current directory.
    const LOAD_LIBRARY_SEARCH_DEFAULT_DIRS: u32 = 0x00001000;
    extern "kernel32" fn LoadLibraryExW(file_name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?HMODULE;
    extern "kernel32" fn GetProcAddress(module: HMODULE, proc: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn FreeLibrary(module: HMODULE) callconv(.winapi) i32;
};

/// Library names tried in order, per OS.
const lib_names = libNames(os);

/// On macOS every entry is absolute or `@executable_path`-relative: dlopen
/// resolves a bare leaf name through the current directory (for an
/// unrestricted process) and a relative path with a slash against it, so a
/// file in the launch directory could stand in for SDL2. The app's own copy
/// comes first, so a system-wide SDL2 never shadows it. Homebrew's prefixes
/// are not on dyld's default fallback path, so they are listed explicitly:
/// /opt/homebrew on Apple Silicon, /usr/local on Intel. `DYLD_LIBRARY_PATH`
/// still overrides any of these by leaf name.
fn libNames(comptime target_os: std.Target.Os.Tag) []const [:0]const u8 {
    return switch (target_os) {
        .windows => &.{"SDL2.dll"},
        .macos => &.{
            "@executable_path/../Frameworks/SDL2.framework/SDL2",
            "@executable_path/libSDL2-2.0.0.dylib",
            "/Library/Frameworks/SDL2.framework/SDL2",
            "/opt/homebrew/lib/libSDL2-2.0.0.dylib",
            "/usr/local/lib/libSDL2-2.0.0.dylib",
        },
        else => &.{ "libSDL2-2.0.so.0", "libSDL2-2.0.so", "libSDL2.so" },
    };
}

/// A real dlopen exists (see `linux.zig`: without libc, or on static musl,
/// std.DynLib is Zig's ELF loader, which can't load SDL2).
const can_dlopen = switch (os) {
    .macos => true,
    .linux => builtin.link_libc and !(builtin.abi.isMusl() and builtin.link_mode == .static) and
        builtin.abi != .android and builtin.abi != .androideabi,
    else => false,
};

const Library = if (is_windows) win.HMODULE else if (can_dlopen) std.DynLib else void;

/// What `init` logs when SDL2 cannot be loaded (#25). A Linux build with
/// no real dlopen (no libc, or static musl) can never load SDL2, so it says
/// that instead of sending the user to look for a missing library, as the
/// evdev source does for libudev.
fn missingSdlMessage(comptime target_os: std.Target.Os.Tag, comptime dlopen: bool) []const u8 {
    if (target_os == .linux and !dlopen)
        return "this build cannot dlopen SDL2 (no libc, or static musl); SDL2 gamepads disabled. Build against glibc or dynamic musl.";
    return "SDL2 not found (or too old: 2.0.6+ needed); SDL2 gamepads disabled";
}

const Loaded = struct { api: Api, lib: Library };

fn resolve(lib: anytype, comptime lookup: anytype) ?Api {
    var out: Api = undefined;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names, info.field_types) |field_name, FieldType| {
        switch (@typeInfo(FieldType)) {
            // An optional symbol may be missing from an older SDL.
            .optional => |o| @field(out, field_name) = lookup(lib, o.child, field_name),
            else => @field(out, field_name) = lookup(lib, FieldType, field_name) orelse return null,
        }
    }
    return out;
}

fn winLookup(module: win.HMODULE, comptime T: type, comptime sym: [:0]const u8) ?T {
    const p = win.GetProcAddress(module, sym) orelse return null;
    return @ptrCast(@alignCast(p));
}

fn dynLookup(lib: *std.DynLib, comptime T: type, comptime sym: [:0]const u8) ?T {
    return lib.lookup(T, sym);
}

fn loadSdl() ?Loaded {
    if (comptime is_windows) {
        inline for (lib_names) |lib_name| {
            const wide = comptime std.unicode.utf8ToUtf16LeStringLiteral(lib_name);
            if (win.LoadLibraryExW(wide.ptr, null, win.LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)) |module| {
                if (resolve(module, winLookup)) |api| return .{ .api = api, .lib = module };
                _ = win.FreeLibrary(module);
            }
        }
        return null;
    } else if (comptime can_dlopen) {
        for (lib_names) |lib_name| {
            var lib = std.DynLib.open(lib_name) catch continue;
            if (resolve(&lib, dynLookup)) |api| return .{ .api = api, .lib = lib };
            lib.close();
        }
        return null;
    } else return null;
}

fn unloadSdl(lib: *Library) void {
    if (comptime is_windows) {
        _ = win.FreeLibrary(lib.*);
    } else if (comptime can_dlopen) {
        lib.close();
    }
}

// ── State ──────────────────────────────────────────────────────────────

const Pad = struct {
    /// Open controller; null while the slot is free.
    controller: ?*Controller = null,
    /// SDL joystick instance id of `controller`.
    instance_id: i32 = -1,
    /// What `pollEvents` last delivered for this slot (edge-ack state).
    reported: bool = false,
    /// Open/close transitions not delivered yet: 0, 1 or 2. `reported`
    /// toggled `pending` times equals "controller is open"; past 2 a full
    /// cycle is folded away, keeping the parity.
    pending: u8 = 0,
    name_buf: [types.NAME_CAPACITY]u8 = undefined,
    name_len: usize = 0,
    guid: ?[16]u8 = null,
    /// The face swap SDL's label mode applies to this pad (#27), on or off.
    label_swap: FaceSwap = .none,
    /// The label swap follows the hint live: the Switch HIDAPI driver
    /// re-reads it through a hint callback. A database mapping is chosen
    /// once, when SDL loads it.
    label_live: bool = false,
    /// The face swap in effect: SDL reports this pad by label.
    face: FaceSwap = .none,
    /// What the mapping bound A, B, X and Y to when `label_swap` was worked
    /// out. A host can install another mapping while the pad is open
    /// (`SDL_GameControllerAddMapping` re-applies it to open controllers);
    /// when these change, `label_swap` is worked out again.
    face_binds: [4]ButtonBind = @splat(.{}),
    prev_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    cur_buttons: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false),
    axes: [AXIS_COUNT]f32 = @splat(0),

    fn nameSlice(p: *const Pad) []const u8 {
        return p.name_buf[0..p.name_len];
    }

    fn toggled(p: *Pad) void {
        p.pending = if (p.pending == 2) 1 else p.pending + 1;
    }
};

var pads: [MAX_PADS]Pad = @splat(.{});
var sdl_api: ?Api = null;
var sdl_lib: ?Library = null;
var started: bool = false;
var initialized: bool = false;

pub fn init() void {
    if (initialized) return;
    initialized = true;
    if (sdl_api == null) {
        const loaded = loadSdl() orelse {
            if (comptime supported(os, builtin.abi))
                std.log.scoped(.gamepad).warn(comptime missingSdlMessage(os, can_dlopen), .{});
            return;
        };
        sdl_api = loaded.api;
        sdl_lib = loaded.lib;
    }
    const sdl = sdl_api.?;
    if (sdl.SDL_WasInit(SDL_INIT_JOYSTICK) == 0) {
        _ = sdl.SDL_SetHint("SDL_JOYSTICK_HIDAPI", if (hidapi) "1" else "0");
        // `button_map` is positional, but SDL defaults this hint to "1":
        // HIDAPI Nintendo pads then report A/B and X/Y by their printed
        // labels, swapping the face buttons.
        _ = sdl.SDL_SetHint("SDL_GAMECONTROLLER_USE_BUTTON_LABELS", "0");
        // SDL's RawInput driver (Xbox pads on Windows) is fed by window
        // messages, which only SDL's video event loop pumps. Without it,
        // Xbox pads plugged in later are never seen and the state of those
        // present at start never changes; with RawInput off, SDL reads them
        // through XInput instead.
        if (rawinputOff(os, sdl.SDL_WasInit(SDL_INIT_VIDEO) != 0))
            _ = sdl.SDL_SetHint("SDL_JOYSTICK_RAWINPUT", "0");
        // GAMECONTROLLER implies EVENTS, and starting EVENTS installs SDL's
        // SIGINT/SIGTERM handlers (SDL_QuitInit), which only queue an
        // SDL_QUIT that this event-free source never reads: Ctrl+C and
        // SIGTERM would stop ending the game. SDL reads this hint when
        // EVENTS starts, so set it only when we are the one starting it; a
        // host app that already runs SDL keeps its own signal setup.
        if (sdl.SDL_WasInit(SDL_INIT_EVENTS) == 0 and sdl.SDL_WasInit(SDL_INIT_VIDEO) == 0)
            _ = sdl.SDL_SetHint("SDL_NO_SIGNAL_HANDLERS", "1");
    }
    if (sdl.SDL_InitSubSystem(SUBSYSTEMS) != 0) {
        std.log.scoped(.gamepad).warn("SDL_InitSubSystem(GAMECONTROLLER) failed; SDL2 gamepads disabled", .{});
        return;
    }
    started = true;
}

pub fn deinit() void {
    if (sdl_api) |sdl| {
        for (&pads) |*p| {
            if (p.controller) |c| sdl.SDL_GameControllerClose(c);
        }
        if (started) sdl.SDL_QuitSubSystem(SUBSYSTEMS);
    }
    if (sdl_lib) |*l| unloadSdl(l);
    sdl_lib = null;
    sdl_api = null;
    pads = @splat(.{});
    started = false;
    initialized = false;
    polled_since_update = false;
}

/// The RawInput joystick driver is turned off when SDL's video event loop
/// is not running (Windows only; the hint does nothing elsewhere).
fn rawinputOff(target_os: std.Target.Os.Tag, video_running: bool) bool {
    return target_os == .windows and !video_running;
}

const LabelSwap = struct { swap: FaceSwap = .none, live: bool = false };

/// Whether, and how, SDL reports this controller's face buttons by their
/// printed labels (#27). That happens for Nintendo pads when
/// `SDL_GAMECONTROLLER_USE_BUTTON_LABELS` is on, which is SDL's default: it
/// stays on when a host app started the joystick subsystem before us
/// without setting it. The hint is read, never changed: it is process-wide
/// and the host's.
///
/// The hint alone is not enough: SDL applies it only through its own
/// mappings, and a host may install another one (`SDL_GAMECONTROLLERCONFIG`,
/// `SDL_GameControllerAddMapping`). So the active mapping must be one that
/// applies labels too (`standardFaces`); swapping a positional host
/// mapping would swap its buttons twice. `live`: the swap follows the hint
/// from frame to frame (`currentSwap`).
fn labelSwap(sdl: Api, c: *Controller, guid: [16]u8) LabelSwap {
    const get_type = sdl.SDL_GameControllerGetType orelse return .{};
    if (!isNintendoType(get_type(c))) return .{};
    const raw = sdl.SDL_GameControllerMapping(c) orelse return .{};
    defer sdl.SDL_free(raw);
    const config = std.mem.span(raw);
    // A database label variant is active only because the hint was on when
    // SDL loaded it; it stays in force whatever the hint says later.
    if (std.mem.indexOf(u8, config, "hint:SDL_GAMECONTROLLER_USE_BUTTON_LABELS") != null)
        return .{ .swap = .nintendo };
    // `SDL_IsJoystickHIDAPI`: byte 14 of a HIDAPI device's GUID is 'h'.
    if (guid[14] != 'h' or !standardFaces(config)) return .{};
    return .{ .swap = if (isGameCubeFormFactor(guid)) .gamecube else .nintendo, .live = true };
}

fn sameBinds(a: [4]ButtonBind, b: [4]ButtonBind) bool {
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

fn faceBinds(sdl: Api, c: *Controller) [4]ButtonBind {
    var out: [4]ButtonBind = undefined;
    for (&out, [_]c_int{ SDL_CONTROLLER_BUTTON_A, SDL_CONTROLLER_BUTTON_B, SDL_CONTROLLER_BUTTON_X, SDL_CONTROLLER_BUTTON_Y }) |*o, b|
        o.* = sdl.SDL_GameControllerGetBindForButton(c, b);
    return out;
}

/// Work out `p`'s label swap from its active mapping, and remember the face
/// bindings it was worked out from.
fn resolveLabelSwap(sdl: Api, p: *Pad, c: *Controller) void {
    const ls = labelSwap(sdl, c, p.guid orelse @splat(0));
    p.label_swap = ls.swap;
    p.label_live = ls.live;
    p.face_binds = faceBinds(sdl, c);
}

/// The face swap in effect on `p` now.
fn currentSwap(sdl: Api, p: *const Pad) FaceSwap {
    if (!p.label_live) return p.label_swap;
    return if (labelHintOn(sdl.SDL_GetHint("SDL_GAMECONTROLLER_USE_BUTTON_LABELS"))) p.label_swap else .none;
}

/// `IsGameCubeFormFactor` in SDL's `SDL_hidapi_switch.c`: pads shaped like a
/// GameCube controller, whose label mode swaps only B and X. Vendor and
/// product are the GUID's 16-bit words 2 and 4, little-endian.
fn isGameCubeFormFactor(guid: [16]u8) bool {
    const vendor = std.mem.readInt(u16, guid[4..6], .little);
    const product = std.mem.readInt(u16, guid[8..10], .little);
    return (vendor == 0x0e6f and product == 0x0185) or // PDP Wired Fight Pad Pro
        (vendor == 0x20d6 and product == 0xa711); // PowerA Core (Plus) Wired
}

/// SDL's label mode reaches a pad's face buttons in two ways (`labelSwap`):
/// - SDL's controller database gives Nintendo pads a label and a positional
///   variant, told apart by a `hint:` field; the label variant carries
///   `hint:SDL_GAMECONTROLLER_USE_BUTTON_LABELS`. Any other mapping on a
///   non-HIDAPI pad, a host's included, is taken as written.
/// - The Switch HIDAPI driver swaps the joystick buttons themselves, under
///   any mapping, following the hint live. SDL's own mapping for it has the
///   standard face layout (`a:b0,b:b1,x:b2,y:b3`); a host mapping with
///   another face layout has already chosen where each button goes, so it
///   is left alone.
fn standardFaces(config: []const u8) bool {
    var seen: u4 = 0;
    var fields = std.mem.splitScalar(u8, config, ',');
    while (fields.next()) |field| {
        for ([_][]const u8{ "a:b0", "b:b1", "x:b2", "y:b3" }, 0..) |face, k| {
            if (std.mem.eql(u8, field, face)) seen |= @as(u4, 1) << @intCast(k);
        }
    }
    return seen == 0b1111;
}

/// `SDL_GetStringBoolean(hint, SDL_TRUE)`: unset or empty means on; a
/// value starting with '0' ("0", "00", "0false") or "false" (any case)
/// means off; anything else means on.
fn labelHintOn(hint: ?[*:0]const u8) bool {
    const v = std.mem.span(hint orelse return true);
    if (v.len == 0) return true;
    return !(v[0] == '0' or std.ascii.eqlIgnoreCase(v, "false"));
}

fn isNintendoType(t: c_int) bool {
    return switch (t) {
        SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO,
        SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_JOYCON_LEFT,
        SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_JOYCON_RIGHT,
        SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_JOYCON_PAIR,
        => true,
        else => false,
    };
}

/// The SDL button a labelled Nintendo pad reports for the position `sdl`
/// names: its A is on the right, B at the bottom, X on top, Y on the left.
/// The inverse of `RemapButton` in SDL's `SDL_hidapi_switch.c` (it is its
/// own inverse).
fn positionalFace(swap: FaceSwap, sdl: c_int) c_int {
    return switch (swap) {
        .none => sdl,
        .nintendo => switch (sdl) {
            SDL_CONTROLLER_BUTTON_A => SDL_CONTROLLER_BUTTON_B,
            SDL_CONTROLLER_BUTTON_B => SDL_CONTROLLER_BUTTON_A,
            SDL_CONTROLLER_BUTTON_X => SDL_CONTROLLER_BUTTON_Y,
            SDL_CONTROLLER_BUTTON_Y => SDL_CONTROLLER_BUTTON_X,
            else => sdl,
        },
        // A GameCube-shaped pad: the big A stays; B and X trade places.
        .gamecube => switch (sdl) {
            SDL_CONTROLLER_BUTTON_B => SDL_CONTROLLER_BUTTON_X,
            SDL_CONTROLLER_BUTTON_X => SDL_CONTROLLER_BUTTON_B,
            else => sdl,
        },
    };
}

/// How the face buttons SDL reports differ from their positions (#27):
/// the inverse of the swap SDL's label mode applies.
const FaceSwap = enum { none, nintendo, gamecube };

fn slotForInstance(id: i32) ?usize {
    for (pads, 0..) |p, i| {
        if (p.controller != null and p.instance_id == id) return i;
    }
    return null;
}

/// Lowest free slot, preferring one with no undelivered edge, so a new pad
/// does not inherit a slot whose disconnect the game has not seen yet.
fn freeSlot() ?usize {
    var fallback: ?usize = null;
    for (pads, 0..) |p, i| {
        if (p.controller != null) continue;
        if (p.pending == 0 and !p.reported) return i;
        if (fallback == null) fallback = i;
    }
    return fallback;
}

/// Pump SDL's controller state and device detection, close detached pads
/// and open new ones. Hotplug state only; `update()` derives the frame.
fn refresh() void {
    if (!started) return;
    const sdl = sdl_api.?;
    sdl.SDL_GameControllerUpdate();
    if (sdl.SDL_WasInit(SDL_INIT_VIDEO) == 0)
        sdl.SDL_FlushEvents(SDL_JOYSTICK_EVENTS_FIRST, SDL_JOYSTICK_EVENTS_LAST);

    for (&pads) |*p| {
        const c = p.controller orelse continue;
        if (sdl.SDL_GameControllerGetAttached(c) != 0) continue;
        sdl.SDL_GameControllerClose(c);
        p.controller = null;
        p.instance_id = -1;
        p.toggled();
    }

    const n = sdl.SDL_NumJoysticks();
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        if (sdl.SDL_IsGameController(i) == 0) continue;
        const id = sdl.SDL_JoystickGetDeviceInstanceID(i);
        if (id < 0 or slotForInstance(id) != null) continue;
        const slot = freeSlot() orelse return;
        const c = sdl.SDL_GameControllerOpen(i) orelse continue;
        const p = &pads[slot];
        p.controller = c;
        p.instance_id = id;
        // A new controller starts from rest: nothing carried over from the
        // slot's previous controller, so a button held on both still reads
        // as a press on the new one.
        p.prev_buttons = @splat(false);
        p.cur_buttons = @splat(false);
        p.axes = @splat(0);
        const label: []const u8 = if (sdl.SDL_GameControllerName(c)) |s| std.mem.span(s) else "";
        p.name_len = @min(label.len, p.name_buf.len);
        @memcpy(p.name_buf[0..p.name_len], label[0..p.name_len]);
        const g = sdl.SDL_JoystickGetDeviceGUID(i).data;
        p.guid = if (std.mem.allEqual(u8, &g, 0)) null else g;
        resolveLabelSwap(sdl, p, c);
        p.toggled();
    }
}

/// True from a `pollEvents` until the next `update`, which then reuses
/// that refresh instead of pumping again (#26).
var polled_since_update: bool = false;

/// Drain hotplug edges: every undelivered transition of every slot, in
/// order. A slot's delivered state advances only when its event fits in
/// `out`, so an edge that doesn't fit re-fires next call.
pub fn pollEvents(out: []GamepadEvent) usize {
    if (!initialized) init();
    refresh();
    polled_since_update = true;
    var written: usize = 0;
    for (&pads, 0..) |*p, i| {
        while (p.pending > 0) : (p.pending -= 1) {
            if (written == out.len) return written;
            const slot: u32 = @intCast(i);
            const connecting = !p.reported;
            if (connecting) {
                var ev = GamepadEvent.connected(slot, p.nameSlice());
                ev.guid = p.guid;
                ev.source_class = .gamepad;
                ev.type_hint = mapping.typeHintFromName(p.nameSlice());
                out[written] = ev;
            } else {
                out[written] = GamepadEvent.disconnected(slot);
            }
            written += 1;
            p.reported = connecting;
        }
    }
    return written;
}

/// Snapshot of the open controllers, current even before the first frame.
/// The hotplug edge-ack state is left to `pollEvents`.
pub fn describe(out: []GamepadDescription) usize {
    if (!initialized) init();
    refresh();
    var n: usize = 0;
    for (&pads, 0..) |*p, i| {
        if (n == out.len) break;
        if (p.controller == null) continue;
        var d = GamepadDescription{
            .slot = @intCast(i),
            .connected = true,
            .guid = p.guid,
            .source_class = .gamepad,
            .type_hint = mapping.typeHintFromName(p.nameSlice()),
        };
        d.setName(p.nameSlice());
        out[n] = d;
        n += 1;
    }
    return n;
}

/// Once per frame: rotate the edge snapshots, pump SDL, and read buttons
/// and axes. A pad reads idle until its connect has been delivered, so a
/// held button reads as a press only once the game knows the controller.
pub fn update() void {
    if (!initialized) init();
    for (&pads) |*p| p.prev_buttons = p.cur_buttons;
    // The driver drains `pollEvents` right before `update`, so one refresh
    // per frame is enough (#26): reuse it, and refresh here only when the
    // game calls `update` without a drain.
    if (!polled_since_update) refresh();
    polled_since_update = false;
    for (&pads) |*p| {
        p.cur_buttons = @splat(false);
        p.axes = @splat(0);
        if (!live(p)) continue;
        const sdl = sdl_api.?;
        const c = p.controller.?;
        // Re-read every frame: the mapping and the hint may change while the
        // pad is open. Four by-value binding reads; the mapping string is
        // only fetched again when a binding moved.
        if (!sameBinds(faceBinds(sdl, c), p.face_binds)) resolveLabelSwap(sdl, p, c);
        p.face = currentSwap(sdl, p);
        for (button_map) |m| {
            const code = positionalFace(p.face, m.sdl);
            if (sdl.SDL_GameControllerGetButton(c, code) != 0) p.cur_buttons[mapping.buttonCode(m.button)] = true;
        }
        for (axis_map) |m| {
            p.axes[mapping.axisCode(m.axis)] = normalizeAxis(sdl.SDL_GameControllerGetAxis(c, m.sdl), isTrigger(m.axis));
        }
        if (p.axes[mapping.axisCode(.left_trigger)] >= mapping.TRIGGER_BUTTON_THRESHOLD)
            p.cur_buttons[mapping.buttonCode(.left_trigger_2)] = true;
        if (p.axes[mapping.axisCode(.right_trigger)] >= mapping.TRIGGER_BUTTON_THRESHOLD)
            p.cur_buttons[mapping.buttonCode(.right_trigger_2)] = true;
    }
}

/// Open now, and every edge of the slot delivered: a reused slot whose old
/// disconnect (and new connect) are still pending reads idle.
fn live(p: *const Pad) bool {
    return p.controller != null and p.reported and p.pending == 0;
}

pub fn isAvailable(slot: u32) bool {
    if (slot >= MAX_PADS) return false;
    return live(&pads[slot]);
}

pub fn isButtonDown(slot: u32, button: u32) bool {
    if (slot >= MAX_PADS or button > MAX_CANONICAL_BUTTON) return false;
    const p = &pads[slot];
    return live(p) and p.cur_buttons[button];
}

pub fn isButtonPressed(slot: u32, button: u32) bool {
    if (slot >= MAX_PADS or button > MAX_CANONICAL_BUTTON) return false;
    const p = &pads[slot];
    return live(p) and p.cur_buttons[button] and !p.prev_buttons[button];
}

pub fn axisValue(slot: u32, axis: u32) f32 {
    if (slot >= MAX_PADS or axis >= AXIS_COUNT) return 0;
    const p = &pads[slot];
    return if (live(p)) p.axes[axis] else 0;
}

// ── Tests (every host, against a fake SDL) ─────────────────────────────

const testing = std.testing;

const Fake = struct {
    const Device = struct {
        /// Ever plugged: an entry is never reused, since open controllers
        /// point at it (as a real SDL handle outlives its device).
        used: bool = false,
        present: bool = false,
        id: i32 = 0,
        is_gc: bool = true,
        label: [:0]const u8 = "Fake Pad",
        controller_type: c_int = 0,
        /// Null: SDL's controller-database entry, whose label or positional
        /// variant is picked by the hint when the pad opens, as SDL picks it
        /// when it loads the database.
        mapping: ?[:0]const u8 = null,
        guid: [16]u8 = @splat(0),
        buttons: [15]u8 = @splat(0),
        axes: [6]i16 = @splat(0),
    };
    var devices: [10]Device = @splat(.{});
    var next_id: i32 = 0;
    var open_count: i32 = 0;
    var flushes: u32 = 0;
    var gc_updates: u32 = 0;
    var video: bool = false;
    var hint: [2]u8 = .{ 0, 0 };
    var labels_hint: u8 = 0;
    /// The labels hint as a host app left it (null: never set).
    var host_labels: ?[*:0]const u8 = null;
    /// A host app already started SDL's joystick subsystem.
    var host_joystick: bool = false;
    var with_get_type: bool = true;
    var no_signals_hint: u8 = 0;
    var init_rc: c_int = 0;

    fn plug(label: [:0]const u8) *Device {
        for (&devices) |*d| {
            if (d.used) continue;
            d.* = .{ .used = true, .present = true, .id = next_id, .label = label };
            next_id += 1;
            return d;
        }
        unreachable;
    }
    /// The `index`-th present device (SDL's device index).
    fn byIndex(index: c_int) ?*Device {
        var k: c_int = 0;
        for (&devices) |*d| {
            if (!d.present) continue;
            if (k == index) return d;
            k += 1;
        }
        return null;
    }
    fn dev(c: *Controller) *Device {
        return @ptrCast(@alignCast(c));
    }

    fn setHint(key: [*:0]const u8, v: [*:0]const u8) callconv(.c) c_int {
        const n = std.mem.span(key);
        if (std.mem.eql(u8, n, "SDL_JOYSTICK_HIDAPI")) hint[0] = v[0];
        if (std.mem.eql(u8, n, "SDL_GAMECONTROLLER_USE_BUTTON_LABELS")) labels_hint = v[0];
        if (std.mem.eql(u8, n, "SDL_NO_SIGNAL_HANDLERS")) no_signals_hint = v[0];
        return 1;
    }
    fn initSub(_: u32) callconv(.c) c_int {
        return init_rc;
    }
    fn quitSub(_: u32) callconv(.c) void {}
    fn wasInit(flags: u32) callconv(.c) u32 {
        // Like SDL: video implies events.
        var up: u32 = if (video) SDL_INIT_VIDEO | SDL_INIT_EVENTS else 0;
        if (host_joystick) up |= SDL_INIT_JOYSTICK;
        return flags & up;
    }
    fn getHint(key: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
        if (!std.mem.eql(u8, std.mem.span(key), "SDL_GAMECONTROLLER_USE_BUTTON_LABELS")) return null;
        return switch (labels_hint) {
            0 => host_labels,
            '0' => "0",
            else => "1",
        };
    }
    var mapping_frees: u32 = 0;
    fn getMapping(c: *Controller) callconv(.c) ?[*:0]u8 {
        return @constCast(dev(c).mapping.?.ptr);
    }
    fn sdlFree(_: ?*anyopaque) callconv(.c) void {
        mapping_frees += 1;
    }
    /// The binding of a face button in the device's mapping string
    /// (`a:b1` → joystick button 1).
    fn getBind(c: *Controller, button: c_int) callconv(.c) ButtonBind {
        const key: []const u8 = switch (button) {
            SDL_CONTROLLER_BUTTON_A => "a:b",
            SDL_CONTROLLER_BUTTON_B => "b:b",
            SDL_CONTROLLER_BUTTON_X => "x:b",
            SDL_CONTROLLER_BUTTON_Y => "y:b",
            else => return .{},
        };
        var fields = std.mem.splitScalar(u8, dev(c).mapping orelse return .{}, ',');
        while (fields.next()) |field| {
            if (!std.mem.startsWith(u8, field, key)) continue;
            const n = std.fmt.parseInt(c_int, field[key.len..], 10) catch continue;
            return .{ .bind_type = 1, .value = .{ n, 0 } };
        }
        return .{};
    }
    fn getType(c: *Controller) callconv(.c) c_int {
        return dev(c).controller_type;
    }
    fn flush(_: u32, _: u32) callconv(.c) void {
        flushes += 1;
    }
    fn gcUpdate() callconv(.c) void {
        gc_updates += 1;
    }
    fn numJoysticks() callconv(.c) c_int {
        var n: c_int = 0;
        for (devices) |d| n += @intFromBool(d.present);
        return n;
    }
    fn isGc(i: c_int) callconv(.c) c_int {
        return @intFromBool((byIndex(i) orelse return 0).is_gc);
    }
    fn instanceId(i: c_int) callconv(.c) i32 {
        return (byIndex(i) orelse return -1).id;
    }
    fn deviceGuid(i: c_int) callconv(.c) JoystickGUID {
        return .{ .data = (byIndex(i) orelse return .{ .data = @splat(0) }).guid };
    }
    fn open(i: c_int) callconv(.c) ?*Controller {
        open_count += 1;
        const d = byIndex(i) orelse return null;
        if (d.mapping == null) d.mapping = if (labelHintOn(getHint("SDL_GAMECONTROLLER_USE_BUTTON_LABELS")))
            "030000007e0500000920000000007701,Fake Pad,a:b1,b:b0,x:b3,y:b2,hint:SDL_GAMECONTROLLER_USE_BUTTON_LABELS:=1,"
        else
            "030000007e0500000920000000007701,Fake Pad,a:b0,b:b1,x:b2,y:b3,hint:!SDL_GAMECONTROLLER_USE_BUTTON_LABELS:=1,";
        return @ptrCast(d);
    }
    fn close(_: *Controller) callconv(.c) void {
        open_count -= 1;
    }
    fn attached(c: *Controller) callconv(.c) c_int {
        return @intFromBool(dev(c).present);
    }
    fn gcName(c: *Controller) callconv(.c) ?[*:0]const u8 {
        return dev(c).label.ptr;
    }
    fn getButton(c: *Controller, b: c_int) callconv(.c) u8 {
        return dev(c).buttons[@intCast(b)];
    }
    fn getAxis(c: *Controller, a: c_int) callconv(.c) i16 {
        return dev(c).axes[@intCast(a)];
    }

    fn install() void {
        installWith(0, false);
    }

    /// `with_video`: a host app already runs SDL video when `init()` runs.
    fn installWith(rc: c_int, with_video: bool) void {
        installSetup(.{ .rc = rc, .video = with_video });
    }

    const Setup = struct {
        rc: c_int = 0,
        video: bool = false,
        /// A host app started SDL's joystick subsystem before `init()`,
        /// leaving the labels hint at `host_labels` (null: never set).
        host_joystick: bool = false,
        host_labels: ?[*:0]const u8 = null,
        /// SDL exports `SDL_GameControllerGetType` (2.0.12+).
        get_type: bool = true,
    };

    fn installSetup(s: Setup) void {
        deinit();
        devices = @splat(.{});
        next_id = 0;
        open_count = 0;
        flushes = 0;
        gc_updates = 0;
        video = s.video;
        hint = .{ 0, 0 };
        labels_hint = 0;
        host_joystick = s.host_joystick;
        host_labels = s.host_labels;
        with_get_type = s.get_type;
        mapping_frees = 0;
        no_signals_hint = 0;
        init_rc = s.rc;
        sdl_api = .{
            .SDL_SetHint = &setHint,
            .SDL_InitSubSystem = &initSub,
            .SDL_QuitSubSystem = &quitSub,
            .SDL_WasInit = &wasInit,
            .SDL_FlushEvents = &flush,
            .SDL_GameControllerUpdate = &gcUpdate,
            .SDL_NumJoysticks = &numJoysticks,
            .SDL_IsGameController = &isGc,
            .SDL_JoystickGetDeviceInstanceID = &instanceId,
            .SDL_JoystickGetDeviceGUID = &deviceGuid,
            .SDL_GameControllerOpen = &open,
            .SDL_GameControllerClose = &close,
            .SDL_GameControllerGetAttached = &attached,
            .SDL_GameControllerName = &gcName,
            .SDL_GameControllerGetButton = &getButton,
            .SDL_GameControllerGetAxis = &getAxis,
            .SDL_GetHint = &getHint,
            .SDL_GameControllerMapping = &getMapping,
            .SDL_GameControllerGetBindForButton = &getBind,
            .SDL_free = &sdlFree,
            .SDL_GameControllerGetType = if (with_get_type) &getType else null,
        };
        init();
    }
};

fn drain() usize {
    var evs: [16]GamepadEvent = undefined;
    return pollEvents(&evs);
}

fn btn(b: Button) u32 {
    return mapping.buttonCode(b);
}

fn ax(a: Axis) u32 {
    return mapping.axisCode(a);
}

test "sdl2: a Linux build that cannot dlopen says so instead of 'SDL2 not found' (#25)" {
    const static = comptime missingSdlMessage(.linux, false);
    try testing.expect(std.mem.indexOf(u8, static, "cannot dlopen SDL2") != null);
    try testing.expect(std.mem.indexOf(u8, static, "not found") == null);
    const dynamic = comptime missingSdlMessage(.linux, true);
    try testing.expect(std.mem.startsWith(u8, dynamic, "SDL2 not found"));
    try testing.expect(std.mem.startsWith(u8, comptime missingSdlMessage(.windows, false), "SDL2 not found"));
    try testing.expect(std.mem.startsWith(u8, comptime missingSdlMessage(.macos, true), "SDL2 not found"));
}

test "sdl2: supported only on desktop targets" {
    try testing.expect(supported(.windows, .gnu));
    try testing.expect(supported(.macos, .none));
    try testing.expect(supported(.linux, .gnu));
    try testing.expect(!supported(.linux, .android));
    try testing.expect(!supported(.emscripten, .none));
    try testing.expect(!supported(.ios, .none));
}

test "sdl2: macOS loads the bundled SDL2 first and never a cwd-relative path" {
    const names = libNames(.macos);
    try testing.expect(std.mem.startsWith(u8, names[0], "@executable_path/../Frameworks/"));
    var homebrew_arm = false;
    var homebrew_intel = false;
    var seen_system = false;
    for (names) |n| {
        const bundled = std.mem.startsWith(u8, n, "@executable_path/");
        // Absolute or bundle-relative only: no leaf names, no relative paths.
        try testing.expect(bundled or n[0] == '/');
        // Every bundle-relative entry precedes every system-wide one.
        if (bundled) try testing.expect(!seen_system) else seen_system = true;
        if (std.mem.startsWith(u8, n, "/opt/homebrew/lib/")) homebrew_arm = true;
        if (std.mem.startsWith(u8, n, "/usr/local/lib/")) homebrew_intel = true;
    }
    try testing.expect(homebrew_arm and homebrew_intel);
}

test "sdl2: a drain then an update pump SDL once per frame (#26)" {
    Fake.install();
    defer deinit();

    const pad = Fake.plug("Pad");
    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isAvailable(0));

    // A frame as the driver runs it: one pollEvents, then update.
    pad.buttons[@intCast(SDL_CONTROLLER_BUTTON_A)] = 1;
    const before = Fake.gc_updates;
    try testing.expectEqual(@as(usize, 0), drain());
    update();
    try testing.expectEqual(before + 1, Fake.gc_updates);
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));

    // An update with no drain before it still pumps.
    update();
    try testing.expectEqual(before + 2, Fake.gc_updates);
}

test "sdl2: every SDL button maps to its physical canonical button" {
    var seen: [MAX_CANONICAL_BUTTON + 1]bool = @splat(false);
    for (button_map) |m| {
        const code = mapping.buttonCode(m.button);
        try testing.expect(!seen[code]);
        seen[code] = true;
    }
    // Every canonical button but the two synthesized triggers has a source.
    for (seen, 0..) |s, code| {
        if (code == 0 or code == btn(.left_trigger_2) or code == btn(.right_trigger_2)) continue;
        try testing.expect(s);
    }
}

test "sdl2: axes normalize with exact ends; triggers rest at 0" {
    try testing.expectEqual(@as(f32, 0), normalizeAxis(0, false));
    try testing.expectEqual(@as(f32, 1), normalizeAxis(32767, false));
    try testing.expectEqual(@as(f32, -1), normalizeAxis(-32768, false));
    try testing.expectEqual(@as(f32, 1), normalizeAxis(32767, true));
    try testing.expectEqual(@as(f32, 0), normalizeAxis(-5000, true));
}

test "sdl2: pads present at start connect, with name, type and guid" {
    Fake.install();
    defer deinit();

    const d = Fake.plug("DualSense Wireless Controller");
    d.guid[0] = 0x05;
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(@as(u32, 0), evs[0].slot);
    try testing.expectEqualStrings("DualSense Wireless Controller", evs[0].nameSlice());
    try testing.expectEqual(types.TypeHint.playstation, evs[0].type_hint);
    try testing.expectEqual(types.SourceClass.gamepad, evs[0].source_class);
    try testing.expectEqual(@as(u8, 0x05), evs[0].guid.?[0]);
    try testing.expectEqual(@as(usize, 0), pollEvents(&evs));

    var descs: [4]GamepadDescription = undefined;
    try testing.expectEqual(@as(usize, 1), describe(&descs));
    try testing.expectEqualStrings("DualSense Wireless Controller", descs[0].nameSlice());
}

test "sdl2: hotplug by diffing, lowest free slot, joysticks that are not controllers skipped" {
    Fake.install();
    defer deinit();

    const a = Fake.plug("Pad A");
    const stick = Fake.plug("Flight Stick");
    stick.is_gc = false;
    const b = Fake.plug("Pad B");
    try testing.expectEqual(@as(usize, 2), drain());
    try testing.expect(slotForInstance(a.id).? == 0 and slotForInstance(b.id).? == 1);

    a.present = false; // unplug A: slot 0 frees
    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(@as(u32, 0), evs[0].slot);
    try testing.expectEqual(@as(i32, 1), Fake.open_count); // A's handle closed

    const c = Fake.plug("Pad C"); // takes the freed slot 0
    try testing.expectEqual(@as(usize, 1), pollEvents(&evs));
    try testing.expectEqual(@as(u32, 0), evs[0].slot);
    try testing.expectEqualStrings("Pad C", evs[0].nameSlice());
    try testing.expectEqual(@as(usize, 0), slotForInstance(c.id).?);
}

test "sdl2: a connect that did not fit survives a quick unplug, in order" {
    Fake.install();
    defer deinit();

    var evs: [4]GamepadEvent = undefined;
    const a = Fake.plug("Pad A");
    try testing.expectEqual(@as(usize, 0), pollEvents(evs[0..0]));
    a.present = false;
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[1].kind);
    try testing.expect(!isAvailable(0));
}

test "sdl2: buttons, press edges, axes and synthesized triggers" {
    Fake.install();
    defer deinit();

    const a = Fake.plug("Pad A");
    a.buttons[@intCast(SDL_CONTROLLER_BUTTON_A)] = 1;
    a.axes[@intCast(SDL_CONTROLLER_AXIS_LEFTY)] = -32768; // stick up
    a.axes[@intCast(SDL_CONTROLLER_AXIS_TRIGGERRIGHT)] = 32767;
    _ = drain();
    update();
    try testing.expect(isAvailable(0));
    try testing.expect(isButtonDown(0, btn(.right_face_down)));
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
    try testing.expect(isButtonDown(0, btn(.right_trigger_2)));
    try testing.expectEqual(@as(f32, -1), axisValue(0, ax(.left_y)));
    try testing.expectEqual(@as(f32, 1), axisValue(0, ax(.right_trigger)));

    update();
    try testing.expect(!isButtonPressed(0, btn(.right_face_down))); // still held

    a.buttons = @splat(0);
    a.axes = @splat(0);
    update();
    try testing.expect(!isButtonDown(0, btn(.right_face_down)));
    try testing.expect(!isButtonDown(0, btn(.right_trigger_2)));
    try testing.expectEqual(@as(f32, 0), axisValue(0, ax(.left_y)));

    try testing.expect(!isAvailable(MAX_PADS));
    try testing.expect(!isButtonDown(0, MAX_CANONICAL_BUTTON + 1));
    try testing.expectEqual(@as(f32, 0), axisValue(0, AXIS_COUNT));
}

test "sdl2: a pad found by update() reads idle until its connect is delivered" {
    Fake.install();
    defer deinit();

    _ = drain();
    const a = Fake.plug("Pad A");
    a.buttons[@intCast(SDL_CONTROLLER_BUTTON_A)] = 1;
    update(); // opened here, before pollEvents delivered it
    try testing.expect(!isAvailable(0));
    try testing.expect(!isButtonPressed(0, btn(.right_face_down)));
    try testing.expectEqual(@as(usize, 1), drain());
    update();
    try testing.expect(isButtonPressed(0, btn(.right_face_down)));
}

test "sdl2: a pad in a reused slot reads idle until both pending edges are delivered" {
    Fake.install();
    defer deinit();

    var full: [MAX_PADS]*Fake.Device = undefined;
    for (&full) |*d| d.* = Fake.plug("Pad");
    try testing.expectEqual(@as(usize, MAX_PADS), drain());
    update(); // end the frame: the next update samples on its own

    // Every slot is taken: unplug slot 3's pad and plug a new one before
    // the drain, so the new pad reuses slot 3 with its disconnect pending.
    full[3].present = false;
    const fresh = Fake.plug("Fresh Pad");
    fresh.buttons[@intCast(SDL_CONTROLLER_BUTTON_A)] = 1;
    update();
    try testing.expectEqual(@as(usize, 3), slotForInstance(fresh.id).?);
    try testing.expect(!isAvailable(3));
    try testing.expect(!isButtonDown(3, btn(.right_face_down)));

    var evs: [4]GamepadEvent = undefined;
    try testing.expectEqual(@as(usize, 2), pollEvents(&evs));
    try testing.expectEqual(GamepadEvent.Kind.disconnected, evs[0].kind);
    try testing.expectEqual(GamepadEvent.Kind.connected, evs[1].kind);
    try testing.expectEqualStrings("Fresh Pad", evs[1].nameSlice());
    update();
    try testing.expect(isAvailable(3));
    try testing.expect(isButtonPressed(3, btn(.right_face_down)));
}

test "sdl2: a pad reusing a slot gets no buttons from the slot's previous pad" {
    Fake.install();
    defer deinit();

    var full: [MAX_PADS]*Fake.Device = undefined;
    for (&full) |*d| d.* = Fake.plug("Pad");
    full[3].buttons[@intCast(SDL_CONTROLLER_BUTTON_A)] = 1;
    try testing.expectEqual(@as(usize, MAX_PADS), drain());
    update();
    try testing.expect(isButtonDown(3, btn(.right_face_down)));

    // Swap slot 3's pad for one also holding A; both edges are delivered in
    // the same drain, before the next update.
    full[3].present = false;
    const fresh = Fake.plug("Fresh Pad");
    fresh.buttons[@intCast(SDL_CONTROLLER_BUTTON_A)] = 1;
    try testing.expectEqual(@as(usize, 2), drain());
    try testing.expectEqual(@as(usize, 3), slotForInstance(fresh.id).?);
    update();
    try testing.expect(isButtonPressed(3, btn(.right_face_down)));
}

test "sdl2: event-free; flushes SDL's queue only when no video subsystem owns it" {
    Fake.install();
    defer deinit();

    update();
    try testing.expectEqual(@as(u32, 1), Fake.flushes);
    Fake.video = true; // the SDL render backend drains its own queue
    update();
    try testing.expectEqual(@as(u32, 1), Fake.flushes);
}

/// The canonical button that reads down while only SDL button `sdl` is
/// pressed on slot 0's pad, or null if none does.
fn faceFor(pad: *Fake.Device, sdl: c_int) ?Button {
    pad.buttons = @splat(0);
    pad.buttons[@intCast(sdl)] = 1;
    update();
    defer pad.buttons = @splat(0);
    var found: ?Button = null;
    for ([_]Button{ .right_face_up, .right_face_right, .right_face_down, .right_face_left }) |b| {
        if (isButtonDown(0, btn(b))) {
            if (found != null) return null;
            found = b;
        }
    }
    return found;
}

test "sdl2: the labels hint reads like SDL_GetStringBoolean, defaulting to on (#27)" {
    try testing.expect(labelHintOn(null));
    try testing.expect(labelHintOn("1"));
    try testing.expect(labelHintOn("true"));
    try testing.expect(!labelHintOn("0"));
    try testing.expect(!labelHintOn("false"));
    try testing.expect(!labelHintOn("FALSE"));
    // SDL looks at the first byte only: anything starting with '0' is off.
    try testing.expect(!labelHintOn("00"));
    try testing.expect(!labelHintOn("0false"));
    try testing.expect(labelHintOn(""));
}

test "sdl2: a host that started SDL in label mode gets positional Nintendo face buttons (#27)" {
    Fake.installSetup(.{ .host_joystick = true });
    defer deinit();
    // The host's process-wide hint is left alone.
    try testing.expectEqual(@as(u8, 0), Fake.labels_hint);

    const pro = Fake.plug("Nintendo Switch Pro Controller");
    pro.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    try testing.expectEqual(@as(usize, 1), drain());
    // By label: SDL's A is Nintendo's A, on the right; B at the bottom.
    try testing.expectEqual(Button.right_face_down, faceFor(pro, SDL_CONTROLLER_BUTTON_B).?);
    try testing.expectEqual(Button.right_face_right, faceFor(pro, SDL_CONTROLLER_BUTTON_A).?);
    try testing.expectEqual(Button.right_face_up, faceFor(pro, SDL_CONTROLLER_BUTTON_X).?);
    try testing.expectEqual(Button.right_face_left, faceFor(pro, SDL_CONTROLLER_BUTTON_Y).?);
    // Other buttons are not touched.
    pro.buttons[@intCast(SDL_CONTROLLER_BUTTON_START)] = 1;
    update();
    try testing.expect(isButtonDown(0, btn(.middle_right)));
}

test "sdl2: label-mode swapping is limited to Nintendo pads, and off when the host turned labels off (#27)" {
    // An Xbox pad under the host's label mode keeps SDL's positions.
    Fake.installSetup(.{ .host_joystick = true });
    const xbox = Fake.plug("Xbox Controller");
    xbox.controller_type = 1; // SDL_CONTROLLER_TYPE_XBOX360
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(xbox, SDL_CONTROLLER_BUTTON_A).?);
    deinit();

    // The host set the hint to "0": SDL already reports positions.
    Fake.installSetup(.{ .host_joystick = true, .host_labels = "0" });
    var pro = Fake.plug("Nintendo Switch Pro Controller");
    pro.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(pro, SDL_CONTROLLER_BUTTON_A).?);
    deinit();

    // We started SDL and set the hint to "0" ourselves.
    Fake.install();
    try testing.expectEqual(@as(u8, '0'), Fake.labels_hint);
    pro = Fake.plug("Joy-Con (L/R)");
    pro.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_JOYCON_PAIR;
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(pro, SDL_CONTROLLER_BUTTON_A).?);
    deinit();

    // An SDL older than 2.0.12 has no controller types and no label mode.
    Fake.installSetup(.{ .host_joystick = true, .get_type = false });
    defer deinit();
    pro = Fake.plug("Nintendo Switch Pro Controller");
    pro.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(pro, SDL_CONTROLLER_BUTTON_A).?);
}

test "sdl2: a host's own Nintendo mapping is taken as written, under label mode too (#27)" {
    Fake.installSetup(.{ .host_joystick = true });
    defer deinit();

    // A positional mapping the host installed (no `hint:` field) on a
    // non-HIDAPI pad: SDL's label mode never touched it.
    const host = Fake.plug("Nintendo Switch Pro Controller");
    host.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    host.mapping = "030000007e0500000920000000007701,Pro,a:b0,b:b1,x:b2,y:b3,";
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(host, SDL_CONTROLLER_BUTTON_A).?);
    try testing.expectEqual(Button.right_face_up, faceFor(host, SDL_CONTROLLER_BUTTON_Y).?);
    // `faceFor` reads slot 0: unplug each pad before the next.
    host.present = false;
    _ = drain();

    // A HIDAPI pad (GUID byte 14 'h') under SDL's own standard mapping: the
    // driver swapped the buttons by label, so they are swapped back.
    const sdl_hid = Fake.plug("Nintendo Switch Pro Controller");
    sdl_hid.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    sdl_hid.guid[14] = 'h';
    sdl_hid.mapping = "0300000000000000000000000000680,*,a:b0,b:b1,back:b4,x:b2,y:b3,";
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(sdl_hid, SDL_CONTROLLER_BUTTON_B).?);
    sdl_hid.present = false;
    _ = drain();

    // A HIDAPI pad whose host mapping already moved the face buttons.
    const host_hid = Fake.plug("Nintendo Switch Pro Controller");
    host_hid.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    host_hid.guid[14] = 'h';
    host_hid.mapping = "0300000000000000000000000000680,Pro,a:b1,b:b0,x:b3,y:b2,";
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(host_hid, SDL_CONTROLLER_BUTTON_A).?);

    // Every mapping string SDL handed out was freed.
    try testing.expectEqual(@as(u32, 3), Fake.mapping_frees);
}

test "sdl2: standardFaces (#27)" {
    try testing.expect(standardFaces("g,n,a:b0,b:b1,x:b2,y:b3,"));
    try testing.expect(standardFaces("g,n,x:b2,back:b4,a:b0,y:b3,b:b1"));
    try testing.expect(!standardFaces("g,n,a:b0,b:b1,x:b3,y:b2,"));
    try testing.expect(!standardFaces("g,n,a:b10,b:b1,x:b2,y:b3,"));
    try testing.expect(!standardFaces("g,n,a:b0,b:b1,x:b2,"));
}

/// A HIDAPI GUID (byte 14 'h') for `vendor`:`product`.
fn hidapiGuid(vendor: u16, product: u16) [16]u8 {
    var g: [16]u8 = @splat(0);
    std.mem.writeInt(u16, g[4..6], vendor, .little);
    std.mem.writeInt(u16, g[8..10], product, .little);
    g[14] = 'h';
    return g;
}

test "sdl2: a GameCube-shaped HIDAPI pad has only B and X swapped back (#27)" {
    try testing.expect(isGameCubeFormFactor(hidapiGuid(0x0e6f, 0x0185)));
    try testing.expect(isGameCubeFormFactor(hidapiGuid(0x20d6, 0xa711)));
    try testing.expect(!isGameCubeFormFactor(hidapiGuid(0x057e, 0x2009)));

    Fake.installSetup(.{ .host_joystick = true });
    defer deinit();
    const pdp = Fake.plug("PDP Wired Fight Pad Pro");
    pdp.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    pdp.guid = hidapiGuid(0x0e6f, 0x0185);
    pdp.mapping = "0300000000000000000000000000680,*,a:b0,b:b1,x:b2,y:b3,";
    _ = drain();
    // The big central A is reported as A and is the bottom position.
    try testing.expectEqual(Button.right_face_down, faceFor(pdp, SDL_CONTROLLER_BUTTON_A).?);
    // SDL's label mode moved B and X: read back by position.
    try testing.expectEqual(Button.right_face_left, faceFor(pdp, SDL_CONTROLLER_BUTTON_B).?);
    try testing.expectEqual(Button.right_face_right, faceFor(pdp, SDL_CONTROLLER_BUTTON_X).?);
    try testing.expectEqual(Button.right_face_up, faceFor(pdp, SDL_CONTROLLER_BUTTON_Y).?);
}

test "sdl2: a positional mapping the host installs while the pad is open is taken as written (#27)" {
    Fake.installSetup(.{ .host_joystick = true });
    defer deinit();
    const pro = Fake.plug("Nintendo Switch Pro Controller");
    pro.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    _ = drain();
    // Opened on the database label variant: swapped back.
    try testing.expectEqual(Button.right_face_down, faceFor(pro, SDL_CONTROLLER_BUTTON_B).?);
    const frees = Fake.mapping_frees;

    // The host installs a positional mapping; SDL re-applies it to the
    // open controller (`SDL_GameControllerAddMapping`).
    pro.mapping = "030000007e0500000920000000007701,Pro,a:b0,b:b1,x:b2,y:b3,";
    try testing.expectEqual(Button.right_face_down, faceFor(pro, SDL_CONTROLLER_BUTTON_A).?);
    try testing.expectEqual(Button.right_face_up, faceFor(pro, SDL_CONTROLLER_BUTTON_Y).?);
    // The mapping string was fetched once for the change, not every frame.
    try testing.expectEqual(frees + 1, Fake.mapping_frees);
}

test "sdl2: a HIDAPI pad follows a hint change while open; a database mapping keeps its variant (#27)" {
    Fake.installSetup(.{ .host_joystick = true });
    defer deinit();
    const hid = Fake.plug("Nintendo Switch Pro Controller");
    hid.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    hid.guid = hidapiGuid(0x057e, 0x2009);
    hid.mapping = "0300000000000000000000000000680,*,a:b0,b:b1,x:b2,y:b3,";
    _ = drain();
    try testing.expectEqual(Button.right_face_down, faceFor(hid, SDL_CONTROLLER_BUTTON_B).?);
    // The host turns labels off: SDL's driver reports positions at once.
    Fake.host_labels = "0";
    try testing.expectEqual(Button.right_face_down, faceFor(hid, SDL_CONTROLLER_BUTTON_A).?);
    Fake.host_labels = null;
    try testing.expectEqual(Button.right_face_down, faceFor(hid, SDL_CONTROLLER_BUTTON_B).?);
    hid.present = false;
    _ = drain();

    // A database label variant stays in force after the hint changes.
    const db = Fake.plug("Nintendo Switch Pro Controller");
    db.controller_type = SDL_CONTROLLER_TYPE_NINTENDO_SWITCH_PRO;
    _ = drain();
    Fake.host_labels = "0";
    try testing.expectEqual(Button.right_face_down, faceFor(db, SDL_CONTROLLER_BUTTON_B).?);
}

test "sdl2: the hidapi hint follows the param; deinit closes every controller" {
    Fake.install();
    try testing.expectEqual(@as(u8, if (hidapi) '1' else '0'), Fake.hint[0]);
    // Positional face buttons on Nintendo pads too.
    try testing.expectEqual(@as(u8, '0'), Fake.labels_hint);
    _ = Fake.plug("Pad A");
    _ = Fake.plug("Pad B");
    _ = drain();
    try testing.expectEqual(@as(i32, 2), Fake.open_count);
    deinit();
    try testing.expectEqual(@as(i32, 0), Fake.open_count);
}

test "sdl2: SDL's signal handlers are off only when we start SDL ourselves" {
    Fake.install();
    try testing.expectEqual(@as(u8, '1'), Fake.no_signals_hint);
    Fake.installWith(0, true); // a host app owns SDL video (and events)
    defer deinit();
    try testing.expectEqual(@as(u8, 0), Fake.no_signals_hint);
}

test "sdl2: RawInput is turned off on Windows only without SDL video" {
    try testing.expect(rawinputOff(.windows, false));
    try testing.expect(!rawinputOff(.windows, true));
    try testing.expect(!rawinputOff(.linux, false));
    try testing.expect(!rawinputOff(.macos, false));
}

test "sdl2: a failed SDL init reads idle" {
    Fake.installWith(-1, false);
    defer deinit();
    _ = Fake.plug("Pad A");
    try testing.expectEqual(@as(usize, 0), drain());
    try testing.expect(!isAvailable(0));
}
