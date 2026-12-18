# labelle-gamepad

Gamepad support for labelle games: one plugin that owns every gamepad
source, so core, engine and backends know nothing about gamepads.

A game that wants a gamepad declares this plugin. A game that does not has no
gamepad. The design, the owner's decisions and the release plan are in the
Epic, [#1](https://github.com/labelle-toolkit/labelle-gamepad/issues/1).

## Platforms

| Target | Source | Status |
|--------|--------|--------|
| Linux (desktop) | evdev + libudev (`dlopen`), no SDL2 | this repo, see [docs/gamepad-linux.md](docs/gamepad-linux.md) |
| Windows | XInput (`xinput1_4.dll`, loaded at runtime): Xbox-class pads, up to 4 | this repo, see [Windows](#windows) |
| macOS (11+) | GameController.framework (loaded at runtime): Xbox, PlayStation, Switch Pro and MFi pads, up to 8 | this repo, see [Apple](#apple-macos-ios-tvos) |
| iOS, tvOS | same GameController source, plus the Siri Remote as `.dpad_remote` | this repo, compile-checked in CI |
| Android | InputManager (JNI) for hotplug, `AInputEvent`s through `core.android` for state | this repo, see [Android](#android) |
| Windows, Linux, macOS (opt-in) | SDL2 GameController (loaded at runtime): PlayStation, Switch and anything SDL maps, up to 8 | this repo, see [SDL2](#sdl2-opt-in) |
| Web (wasm) | browser Gamepad API, pads with the standard layout, up to 4 | this repo, see [Web](#web-wasm) |
| everything else | null source (no controllers) | |

> A target with no native source uses the null source: the game builds and
> runs and sees no controller.

## Declare the plugin

In `project.labelle`:

```zig
.plugins = .{
    .{
        .name = "gamepad", // must be "gamepad"
        .repo = "github.com/labelle-toolkit/labelle-gamepad",
        .version = "0.5.1",
        .params = .{ .max_players = 4 }, // optional
    },
},
```

The name must be `gamepad`: the generated build looks the module up as
`labelle_gamepad`, and flows see the events as `gamepad.<event>`.

### Params

| Param         | Type | Default | Meaning |
|---------------|------|---------|---------|
| `source`      | enum | `.auto` | Which platform source to compile in. `.auto` picks the native source for the target (evdev on desktop Linux, the Android source on Android, XInput on Windows, GameController on macOS, iOS and tvOS, the browser Gamepad API on wasm, the null source where none exists). `.none` compiles the null source everywhere. `.evdev` forces the Linux source, `.android` the Android one, `.xinput` the Windows one, `.apple_gc` the Apple one and `.web` the browser one; each is a compile error on other targets. `.sdl2` is the opt-in [SDL2 source](#sdl2-opt-in) on Windows, desktop Linux and macOS; `.auto` never picks it. |
| `hidapi`      | bool | `false` | SDL2 HIDAPI drivers for PlayStation and Switch pads. Off by default: on connect, its device init can block for seconds. Only the SDL2 source reads it. |
| `max_players` | i64  | `8`     | Player slots in the ControllerManager, 1 to 64. |

The assembler validates `.params` against `.params_schema` in
[`plugin.labelle`](plugin.labelle), so a typo or an unknown source fails at
`labelle generate` with the list of allowed values.

## Read input

```zig
const gamepad = @import("gamepad");

pub fn tick(game: anytype, _: anytype, _: anytype, _: f32) void {
    if (gamepad.isButtonPressed(0, .right_face_down)) jump(game);
    const x = gamepad.axisValue(0, .left_x); // sticks [-1, 1], triggers [0, 1]
    if (gamepad.isButtonDown(0, .left_trigger_2)) aim(game, x);
}
```

| Call | Replaces |
|------|----------|
| `gamepad.isAvailable(id)` | `game.isGamepadAvailable(id)` |
| `gamepad.isButtonDown(id, button)` | `game.isGamepadButtonDown(id, button)` |
| `gamepad.isButtonPressed(id, button)` | `game.isGamepadButtonPressed(id, button)` |
| `gamepad.isButtonReleased(id, button)` | new: the frame the button goes up (no engine equivalent) |
| `gamepad.axisValue(id, axis)` | `game.getGamepadAxisValue(id, axis)` |
| `gamepad.describe(&buf)` | `Input.describeGamepads(&buf)` |

`id` is the controller id, the same value as `gamepad.connected.id`.
`gamepad.Button` and `gamepad.Axis` keep the engine's `GamepadButton` and
`GamepadAxis` names and numbers. Positions are geographic: `right_face_down`
is the bottom face button (A on Xbox, Cross on PlayStation).

## Players

The ControllerManager maps controllers to players. It moved here from the
engine, with the same behaviour: an unassigned pool, a debounce window
before a disconnect counts as a loss, and a replug with the same GUID
restores the same player.

| Call | Replaces |
|------|----------|
| `gamepad.players.assign(controller, player)` | `game.assignController(controller, player)` |
| `gamepad.players.unassign(player)` | `game.unassignPlayer(player)` |
| `gamepad.players.playerFor(controller)` | `game.playerForController(controller)` |
| `gamepad.players.controllerFor(player)` | `game.controllerForPlayer(player)` |
| `gamepad.players.setAutoPauseOnLost(true)` | `game.setAutoPauseOnControllerLost(true)` |
| `gamepad.players.manager()` | `game.controllerManager()` |

Also: `availableControllers`, `autoBindFreeSlots`, `joinOnButton`,
`isPlayerActive`, `isPlayerWaiting` and `configure` (debounce window).
Events caused by these calls are emitted on the next frame.

## Events

Flows and hooks listen to `gamepad.<event>`. Each event keeps the payload
fields of the `engine.*` event it replaces, so migrating is a rename.

| Event | Replaces | Payload |
|-------|----------|---------|
| `gamepad.connected` | `engine.gamepad_connected` | `id`, `name`/`name_len` (read with `nameSlice()`), `guid`, `source_class`, `type_hint` |
| `gamepad.disconnected` | `engine.gamepad_disconnected` | `id` |
| `gamepad.controller_available` | `engine.controller_available` | `controller_id`, `name`/`name_len`, `guid`, `source_class`, `type_hint` |
| `gamepad.controller_removed` | `engine.controller_removed` | `controller_id` |
| `gamepad.player_joined` | `engine.player_joined` | `player`, `controller_id` |
| `gamepad.player_controller_lost` | `engine.player_controller_lost` | `player` |
| `gamepad.player_controller_restored` | `engine.player_controller_restored` | `player`, `controller_id` |

## How it runs

The plugin pumps its source once per frame: it drains hotplug edges, emits
the events, samples button and axis state, and advances the
ControllerManager. Input must keep flowing on every frame, so the pump
belongs in the engine's always-run `Systems.frameBegin` phase
([labelle-engine#957](https://github.com/labelle-toolkit/labelle-engine/issues/957)).
Until an engine release calls it, the plugin uses `Systems.tick`, which the
generated loop calls when `dt * time_scale > 0` (the paused flag does not
stop it), and `Systems.renderMeshes` on frames where `tick` did not run,
i.e. at time scale 0 (it draws nothing there). Once `frameBegin` is called,
the plugin uses only that.

The plugin talks to the game through `anytype` and imports no engine.
Desktop sources load their platform libraries at runtime, with no build
dependency. Android is the exception, see [Android](#android).

## Linux

The evdev source needs no build dependency: libudev is loaded at runtime.
To read a pad, the user needs access to `/dev/input/event*`. Install the
udev rule shipped in [`share/udev/70-labelle-gamepads.rules`](share/udev/70-labelle-gamepads.rules)
or join the `input` group. A pad the game can see but not open still fires
`gamepad.connected`, and `gamepad.describe` reports it as
`.permission_denied`. Details, Flatpak and troubleshooting:
[docs/gamepad-linux.md](docs/gamepad-linux.md).

## Windows

The XInput source needs no build dependency: it loads `xinput1_4.dll`
(else `xinput1_3.dll`, else `xinput9_1_0.dll`) from System32 at runtime.
It sees Xbox-protocol pads (Xbox 360, Xbox One and Series over USB,
Bluetooth or the wireless adapter) in XInput's four slots, 0 to 3. XInput
has no hotplug events, so the source polls: connected slots every frame,
empty slots once a second. It gives no device name, so every pad reports
as "XInput controller", type `.xbox`, with no `guid`. The Guide button is
not readable. PlayStation and Switch pads need the [SDL2 source](#sdl2-opt-in).

## SDL2 (opt-in)

`.params = .{ .source = .sdl2 }` reads controllers through SDL2's
GameController API, on Windows, desktop Linux and macOS. It is how a
Windows game sees PlayStation and Switch pads.

- **No build dependency.** SDL2 (2.0.6 or newer) is loaded at runtime; the
  game ships it: `SDL2.dll` next to the executable (or in System32; the
  current directory is never searched), `libSDL2-2.0.so.0` on Linux, and
  on macOS `SDL2.framework` in the app bundle's `Contents/Frameworks` or
  `libSDL2-2.0.0.dylib` next to the executable (then `/Library/Frameworks`
  and Homebrew's `/opt/homebrew/lib` and `/usr/local/lib`; never the
  current directory). Without it the source
  logs one warning and sees no controller.
- **Event-free.** It never calls `SDL_PollEvent`, so it can run next to the
  SDL render backend, which owns SDL's event loop. This only holds when the
  backend uses the same dynamically loaded SDL2; a statically linked SDL is
  a second, separate SDL instance. It detects hotplug by diffing SDL's
  joystick list every frame.
- **On Windows without an SDL window**, it turns off SDL's RawInput driver,
  which is fed by window messages nobody pumps here; SDL then reads Xbox
  pads through XInput.
- Names, type hints and SDL's joystick GUID come from SDL. The bottom face
  button is `right_face_down` on every pad, whatever is printed on it.
- `.hidapi = true` turns on SDL's HIDAPI drivers (raw-HID Switch and
  PlayStation decoding). It is off by default because device init can
  block for seconds on connect.
- Opening a controller can stall one frame: on Windows, connecting a
  DirectInput pad (a DualShock 4) took up to ~0.3 s while SDL re-enumerated
  devices. Steady-state frames cost about 0.3 ms.

## Apple (macOS, iOS, tvOS)

The GameController source needs no build dependency: it loads `libobjc`
and `GameController.framework` at runtime and talks to them through
`objc_msgSend`, so the plugin still builds for Apple targets from any host.
It sees every pad GameController supports: Xbox One and Series, DualShock 4,
DualSense, Switch Pro and MFi pads, up to 8 at a time; a new pad takes the
lowest free slot. Hotplug is found by polling `[GCController controllers]`
each frame, with no notification observer. The name is the pad's
`vendorName`, the type comes from its `productCategory` (macOS 11+, iOS 14+)
or name, and there is no `guid` (GameController exposes no stable id). The
Home button reads as `.middle` where the OS reports it (macOS 11+, iOS 14+).
On tvOS the Siri Remote reports `source_class = .dpad_remote`: its touch
surface reads as the d-pad and the left stick, the click as
`right_face_down`, play/pause as `right_face_left` and Menu as
`middle_right`.

GameController discovers pads and delivers their input through the app's
main run loop, which every windowed game runs. A game gets pad input only
while it is in the foreground; in the background its pads read at rest.
(The macOS probe turns on `shouldMonitorBackgroundEvents` so it can run from
a terminal; the source does not.)

## Android

The Android source needs labelle-core 3.1.0 or later (`core.android`) and a
backend that offers its input events to `core.android` listeners
(labelle-bgfx 0.54.0 or later). It lives in
[`src/sources/android/`](src/sources/android), merged from
labelle-android-gamepad:

- **Hotplug** comes from Android's InputManager, through JNI
  (`android_gamepad_jni.c`): the pads present at startup, then live changes.
  Live changes use the Java listener
  (`java/com/labelle/gamepad/LabelleInputDeviceListener.java`) when the APK
  ships it; no packaging step ships it yet, so the source re-enumerates the
  devices about twice a second instead.
- **State** comes from the raw `AInputEvent`s. The plugin registers a
  listener with `core.android.addInputEventListener` in `Systems.setup`, and
  the backend offers it every event first. The listener takes controller
  buttons and stick, trigger and hat motion, and consumes them, so the
  backend's own handling skips them. It also consumes BACK from a
  controller (many map B or select to it), so it does not quit the game.
  Touch, keyboards, the system BACK, HOME and volume keys pass through.
- `id` is the Android device id: sparse, stable while the pad stays
  connected. The name is `InputDevice.getName()`, the `guid` a hash of
  `InputDevice.getDescriptor()`, and the type is guessed from the name. A
  few pads route their right stick or triggers to other axes; a small quirk
  table and a trigger-axis detector handle the common ones.

The C file needs the NDK headers, so the game compiles it:
[`plugin.hook.zig`](plugin.hook.zig) adds it to Android builds, with
`-landroid -llog`. In a game, the assembler gives the plugin the game's own
labelle-core, so the listener lands in the list the backend dispatches.
Standalone, `build.zig` fetches labelle-core 3.1.0 for Android targets only.

## Web (wasm)

The web source ([`src/sources/web.zig`](src/sources/web.zig)) reads the
browser's Gamepad API through a small JavaScript library,
[`web/gamepad.lib.js`](web/gamepad.lib.js). `plugin.labelle` declares it as
`.web_js`, and labelle-web adds it to the emcc link, so a game needs no
JavaScript of its own.

**Toolchain for wasm builds.** Use **labelle-web 0.9.0** (the `web` platform
provider) and **labelle-assembler 0.151.0** or later. Older combinations fail
in one of two ways, depending on the assembler:

- **Assembler 0.151.0 or later** collects `.web_js` on every wasm build,
  whatever `.source` is, so `.source = .none` does not help. Without the
  labelle-web provider, `labelle generate` stops with
  `PluginWebJsNeedsPlatformProvider`. With labelle-web older than 0.9.0, which
  has no `link` stage, the build stops at configure with a `@compileError`.
  The only fix is labelle-web 0.9.0 or later.
- **Assembler older than 0.151.0** ignores `.web_js`, so the library never
  reaches the link. With `.source = .auto` or `.web`, the wasm link fails on
  the undefined `labelle_gamepad_web_*` symbols. Here `.source = .none` works
  around it (no controllers on the web). Upgrading the toolchain fixes it.

- **Slots** are the browser's `Gamepad.index`, 0 to 3, stable while the pad
  stays connected.
- **Layout:** only pads the browser reports with `mapping: "standard"` are
  used. The W3C standard layout maps straight onto the canonical buttons and
  axes, so sticks read with +Y down and the triggers (standard buttons 6
  and 7) read in [0, 1]. A pad with no known layout gets no connect event and
  reads idle, and `describe` lists it with `unavailable_reason = .unsupported`.
- **Hotplug** is polled once per frame, and the `gamepadconnected` /
  `gamepaddisconnected` events catch a pad unplugged and plugged back
  between two frames.
- **Identity:** the name is `Gamepad.id`, and the type is guessed from it.
  Browsers give no stable `guid`.
- **Browsers** show a pad to a page only after the user presses a button on
  it while the page has focus.

Rumble (`vibrationActuator`) is not supported.

## Develop

Zig 0.17.1.

```sh
zig build test --summary all            # unit + API tests on the host
zig build check -Dtarget=x86_64-windows # compile the tests and probe for another target
zig build check -Dtarget=aarch64-linux-android -Dandroid_ndk=$ANDROID_NDK_HOME # also the JNI glue
sudo tools/run_detection_check.sh       # Linux: evdev at runtime with uinput pads
zig build probe && zig-out/bin/evdev-probe # Windows, macOS: watch XInput / GameController pads for 16 s
python tools/xinput_feeder.py           # Windows: virtual pads for the probe (ViGEmBus + vgamepad)
zig build probe -Dprobe-source=sdl2     # the probe on the SDL2 source (put SDL2.dll in zig-out/bin)
python tools/xinput_feeder.py --ds4     # pad B as a DualShock 4, for the SDL2 source
```

CI runs the tests on Linux, macOS and Windows (with an NDK on the host, they
include the Android JNI glue's setup against a fake JNIEnv,
`tests/jni_harness_test.zig`), the compile check for Linux
(glibc, musl, Android, with the JNI glue against the runner's NDK), Windows,
macOS, iOS, tvOS and wasm32-emscripten targets, the web source's JavaScript
under Node against a fake `navigator` (`tests/web/gamepad_lib_test.mjs`), and
the uinput runtime check on Linux. iOS and tvOS cannot be linked without an
Apple SDK, and only emcc links wasm32-emscripten, so their checks compile the
tests to objects; Android's does too, since only a game links the NDK. For Android,
CI also builds a minimal bgfx game with this plugin (`android-apk`,
`tests/android_e2e/run.py`) and runs it on an x86_64 emulator
(`android-emulator`, `tests/android_e2e/emulator.sh`): a uinput pad is created
in the emulator, and the job checks that the game sees it connect, a button,
an axis and the disconnect. The Java hotplug shim is not covered by that run.
