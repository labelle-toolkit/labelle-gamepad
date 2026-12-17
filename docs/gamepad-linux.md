# Linux gamepads (evdev source)

On desktop Linux, `.source = .auto` (the default) compiles in the plugin's
evdev source, `src/sources/linux.zig`. It was moved here from labelle-core's
`gamepad_source/linux.zig`, together with this page and the udev rule (both
from labelle-assembler). The source:

- enumerates the controllers already plugged in at startup,
- watches **libudev** for hotplug `add`/`remove` events, which become
  `gamepad.connected` / `gamepad.disconnected` (each controller has a stable
  16-byte GUID derived from the device's `input_id`, so a replug restores the
  same player), and
- reads button and axis **state** from each pad's `/dev/input/event*` node
  every frame (one `EVIOCGKEY` plus one `EVIOCGABS` per axis), which is what
  `gamepad.isButtonDown`, `isButtonPressed` and `axisValue` return.

No SDL2 is involved. Only evdev `event*` nodes are used; the legacy joydev
`js*` nodes are ignored. When one pad exposes several joystick-class nodes,
they are merged by physical device (their shared HID or USB parent), so two
identical pads still get two slots. Each frame the plugin polls the udev monitor socket
with a zero timeout (it never blocks) and then reads the state of each open
pad. Everything runs on the game thread.

Button positions are geographic (the Linux gamepad spec): `BTN_SOUTH` is
`right_face_down`. A d-pad reported as a hat (`ABS_HAT0X/Y`) reads as the
`left_face_*` buttons, and an analog trigger past 0.5 also reads as its
`*_trigger_2` button.

One driver breaks the spec: `xpad` (Xbox, Xbox 360 and Xbox One/Series pads
over USB) reports the X button, on the left, as `BTN_X`, which the kernel
defines as `BTN_NORTH`, and Y, on top, as `BTN_Y` (`BTN_WEST`). For pads
whose USB interface is bound to `xpad`, the source reads those two the other
way round, so X is `right_face_left` and Y `right_face_up`, as on Windows.

## Build requirement: none

libudev is **not** a build-time dependency. The source loads it at
**runtime** with `dlopen` (`libudev.so.1`), so a game's build does not link
`-ludev` and you do not need `libudev-dev`. On Linux the plugin's module links
libc, so `std.DynLib` uses the system `dlopen`.

A **static musl** build (for example `-Dtarget=x86_64-linux-musl`) has no
system `dlopen`: Zig's fallback loader cannot load libudev. The source then
logs a warning and reports no controllers. Build Linux games against glibc
(the default `x86_64-linux-gnu`) or dynamic musl to get gamepads.

## Runtime requirement

Virtually every desktop Linux system ships `libudev.so.1` (it is part of
systemd / eudev). If it is missing, the source **degrades gracefully**: it
logs a warning and reports no controllers. The game still runs.

## Runtime permissions

Reading from `/dev/input/event*` requires permission. By default these nodes
are owned by `root:input` with `0660` mode, so a process can open them only if
the user is in the `input` group **or** a udev rule has tagged the node for the
active login session (`uaccess`).

When the source hits `EACCES` opening a controller node it still *detects*
the device (libudev tells us it exists and its identity), so
`gamepad.connected` still fires. But `gamepad.describe()` reports it with
`unavailable_reason == .permission_denied`, a one-time hint is logged, and its
buttons and axes read idle until permissions are fixed.

### Option A: udev `uaccess` rule (recommended)

Install the rule shipped with this plugin so the logged-in user automatically
gets access to any joystick/gamepad node, no group membership or re-login
required:

```sh
sudo cp share/udev/70-labelle-gamepads.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=input
```

Then replug the controller (or re-trigger udev as above). The `uaccess` tag
grants access to whoever is logged in at the seat, which is the modern
systemd-logind approach and survives across users.

The file name matters: systemd applies `uaccess` in `73-seat-late.rules`, and
udev runs rule files in name order, so the rule must sort before `73`. Earlier
versions shipped it as `99-labelle-gamepads.rules`, which tagged the node too
late to grant anything. If you installed that file, remove it
(`sudo rm /etc/udev/rules.d/99-labelle-gamepads.rules`) and install the `70-`
one.

Recent systemd versions already tag joystick nodes `uaccess` in their own
`70-uaccess.rules`. On those, pads may work without this rule; it does no harm
there.

### Option B: input group

```sh
sudo usermod -aG input "$USER"
```

Log out and back in (group membership is applied at login) and replug the
controller.

## Flatpak

Sandboxed Flatpak builds must request raw input-device access in the manifest:

```yaml
finish-args:
  - --device=input    # /dev/input/event* for the evdev source
```

`--device=input` (added in flatpak 1.11) exposes the input device nodes inside
the sandbox. Without it the source sees no controllers. `--device=all` also
works but is broader than needed.

## Testing without hardware

`tools/run_detection_check.sh` (run as root on Linux, including WSL2) creates
two virtual pads through `/dev/uinput` with `tools/uinput_feeder.py`, and
`tools/evdev_probe.zig` watches them through the plugin's public API. It
checks connects and disconnects, GUID stability across a replug, distinct
slots, button and axis state on both pads at once, and that no state bleeds
from one pad to the other. CI runs it in the `gamepad-runtime` job. It needs
`python3-evdev`.

Things only real hardware can confirm: vendor drivers that swap face buttons,
and Bluetooth reconnect timing.
