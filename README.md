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
| Android | InputManager (JNI) for hotplug, `AInputEvent`s through `core.android` for state | this repo, see [Android](#android) |
| everything else | null source (no controllers) | native sources below |

> Native sources land one at a time:
> Apple GameController ([#5](https://github.com/labelle-toolkit/labelle-gamepad/issues/5)),
> SDL2 ([#6](https://github.com/labelle-toolkit/labelle-gamepad/issues/6))
> and web ([#8](https://github.com/labelle-toolkit/labelle-gamepad/issues/8)).
> Until a target's source ships, that target uses the null source: the game
> builds and runs and sees no controller.

## Declare the plugin

In `project.labelle`:

```zig
.plugins = .{
    .{
        .name = "gamepad", // must be "gamepad"
        .repo = "github.com/labelle-toolkit/labelle-gamepad",
        .version = "0.2.0",
        .params = .{ .max_players = 4 }, // optional
    },
},
```

The name must be `gamepad`: the generated build looks the module up as
`labelle_gamepad`, and flows see the events as `gamepad.<event>`.

### Params

| Param         | Type | Default | Meaning |
|---------------|------|---------|---------|
| `source`      | enum | `.auto` | Which platform source to compile in. `.auto` picks the native source for the target (evdev on desktop Linux, the Android source on Android, XInput on Windows, the null source where none exists yet). `.none` compiles the null source everywhere. `.evdev` forces the Linux source, `.android` the Android one and `.xinput` the Windows one; each is a compile error on other targets. |
| `hidapi`      | bool | `false` | SDL2 HIDAPI drivers for PlayStation and Switch pads. Only the SDL2 source (#6) reads it. |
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
udev rule shipped in [`share/udev/99-labelle-gamepads.rules`](share/udev/99-labelle-gamepads.rules)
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
not readable. PlayStation and Switch pads need the SDL2 source
([#6](https://github.com/labelle-toolkit/labelle-gamepad/issues/6)).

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

## Develop

Zig 0.17.1.

```sh
zig build test --summary all            # unit + API tests on the host
zig build check -Dtarget=x86_64-windows # compile the tests and probe for another target
zig build check -Dtarget=aarch64-linux-android -Dandroid_ndk=$ANDROID_NDK_HOME # also the JNI glue
sudo tools/run_detection_check.sh       # Linux: evdev at runtime with uinput pads
zig build probe && zig-out/bin/evdev-probe # Windows: watch XInput pads for 16 s
python tools/xinput_feeder.py           # Windows: virtual pads for the probe (ViGEmBus + vgamepad)
```

CI runs the tests on Linux, macOS and Windows, the compile check for Linux
(glibc, musl, Android, with the JNI glue against the runner's NDK), Windows
and macOS targets, and the uinput runtime check on Linux. Nothing runs the
Android source on a device or an emulator yet.
