"""Windows runtime check for the XInput source, with no physical pad.

Creates two virtual Xbox 360 pads through ViGEmBus (the `vgamepad` Python
package, which bundles the ViGEm client) and drives them on a fixed timeline.
Run it next to the probe, which watches the plugin's public API:

    zig build probe
    python tools/xinput_feeder.py & zig-out/bin/evdev-probe

Expected probe lines, in order: two `EVENT kind=connected` (slots 0 and 1),
`STATE slot=0 btn=7 pressed` (A), `STATE slot=0 axis=1 val=-1.00` (left
stick up: +Y is down), `STATE slot=1 btn=12 pressed` and `axis=5 val=1.00`
(right trigger), `STATE slot=1 btn=1 pressed` (d-pad up), then two
`EVENT kind=disconnected`. Needs the ViGEmBus driver and `pip install
vgamepad`; neither is used by the plugin itself.

With `--ds4`, pad B is a virtual DualShock 4 instead, for the opt-in SDL2
source (XInput does not see it; SDL2 does, as a PlayStation pad):

    zig build probe -Dprobe-source=sdl2   # and put SDL2.dll in zig-out/bin
    python tools/xinput_feeder.py --ds4 & zig-out/bin/evdev-probe

The probe lines are the same, with pad B named by SDL.
"""
import sys
import time
import vgamepad as vg

DS4 = "--ds4" in sys.argv[1:]

T0 = time.monotonic()
def at(t):
    d = T0 + t - time.monotonic()
    if d > 0:
        time.sleep(d)
def log(msg):
    print(f"FEED t={time.monotonic() - T0:5.2f} {msg}", flush=True)

def press_dpad_up(pad, down):
    if isinstance(pad, vg.VDS4Gamepad):
        pad.directional_pad(direction=vg.DS4_DPAD_DIRECTIONS.DS4_BUTTON_DPAD_NORTH if down
                            else vg.DS4_DPAD_DIRECTIONS.DS4_BUTTON_DPAD_NONE)
    elif down:
        pad.press_button(button=vg.XUSB_BUTTON.XUSB_GAMEPAD_DPAD_UP)
    else:
        pad.release_button(button=vg.XUSB_BUTTON.XUSB_GAMEPAD_DPAD_UP)
    pad.update()

at(2.0); a = vg.VX360Gamepad(); a.update(); log("plug A (Xbox 360)")
at(4.0); b = vg.VDS4Gamepad() if DS4 else vg.VX360Gamepad(); b.update(); log("plug B (" + ("DualShock 4" if DS4 else "Xbox 360") + ")")
at(5.0); a.press_button(button=vg.XUSB_BUTTON.XUSB_GAMEPAD_A); a.update(); log("A: press A")
at(6.0); a.release_button(button=vg.XUSB_BUTTON.XUSB_GAMEPAD_A); a.update(); log("A: release A")
at(7.0); a.left_joystick_float(x_value_float=0.0, y_value_float=1.0); a.update(); log("A: left stick up")
at(8.0); a.left_joystick_float(x_value_float=0.0, y_value_float=0.0); a.update(); log("A: left stick center")
at(9.0); b.right_trigger_float(value_float=1.0); b.update(); log("B: right trigger full")
at(10.0); b.right_trigger_float(value_float=0.0); b.update(); log("B: right trigger off")
at(10.5); press_dpad_up(b, True); log("B: press dpad up")
at(11.0); press_dpad_up(b, False); log("B: release dpad up")
at(11.5); del b; log("unplug B")
at(13.0); del a; log("unplug A")
at(14.0); log("done")
