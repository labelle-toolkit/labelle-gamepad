#!/usr/bin/env bash
# Run the e2e game on a booted emulator and assert on its log (#20).
#
#   tests/android_e2e/emulator.sh <gp20.apk> <android_uinput_pad binary> <log dir>
#
# Never point this at a physical device: it needs `adb root` and creates a
# kernel input device. It refuses anything that is not an emulator.
set -euo pipefail
apk=$1 pad=$2 logs=$3
pkg=com.labelle.validate.gamepad
mkdir -p "$logs"

# What a failed run shows: the app's own log lines and, after a native crash,
# the whole tombstone (debuggerd's `F DEBUG` lines: signal, registers,
# backtrace), which logcat filters by tag would otherwise cut to frame #00.
crash_report() {
  grep -E " ($(adb shell pidof -s "$pkg" 2>/dev/null || echo none)) |F DEBUG|AndroidRuntime|labelle|bgfx|gamepad|gp20" "$1/logcat.txt" \
    | grep -v 'Access denied finding property' | tail -150 || true
  adb shell 'ls -t /data/tombstones 2>/dev/null | head -1' | tr -d '\r' | while read -r t; do
    [ -n "$t" ] && adb shell cat "/data/tombstones/$t" | head -120
  done || true
  if grep -q 'F DEBUG.*libndk_translation' "$1/logcat.txt"; then
    echo "gp20: the crash is inside the emulator's ARM translator (libndk_translation)," \
      "not in the game: this image cannot run an instruction of the arm64 APK"
  fi
}

# Any step that fails under `set -e` (install, the pad's open/ioctl) still
# leaves the full logcat and the crash report in the uploaded logs.
on_error() {
  adb logcat -d > "$logs/logcat.txt" 2>/dev/null || true
  echo "gp20: a step failed (line $1); logcat saved"
  crash_report "$logs"
}
trap 'on_error $LINENO' ERR

serial=$(adb get-serialno)
case "$serial" in
  emulator-*) ;;
  *) echo "gp20: refusing to run on '$serial': emulators only"; exit 1 ;;
esac

adb root >/dev/null
adb wait-for-device
adb shell getprop ro.product.cpu.abilist | sed 's/^/gp20: abilist /'
adb install -r "$apk"
adb logcat -c
adb shell am start -S -n "$pkg/labelle.android.LabelleActivity"

started=0
for _ in $(seq 1 90); do
  # A dead emulator makes adb wait for a device forever: bound each call,
  # and stop as soon as the device is gone.
  if ! timeout 20 adb get-state >/dev/null 2>&1; then
    echo "gp20: the emulator went away while the game was starting (see the emulator's own log above)"
    exit 1
  fi
  # `-v raw`: the message alone, no tag column (threadtime pads the tag).
  if timeout 20 adb logcat -d -v raw -s gp20:I | grep -qx 'started'; then started=1; break; fi
  sleep 2
done
if [ "$started" != 1 ]; then
  timeout 60 adb logcat -d > "$logs/logcat.txt" || true
  echo "gp20: the game never logged 'started'"
  crash_report "$logs"
  exit 1
fi

adb push "$pad" /data/local/tmp/uinput_pad >/dev/null
adb shell chmod 755 /data/local/tmp/uinput_pad
adb shell /data/local/tmp/uinput_pad
sleep 2

adb exec-out screencap -p > "$logs/screen.png" || true
adb logcat -d > "$logs/logcat.txt"
adb logcat -d -v raw -s gp20:I > "$logs/gp20.txt"
cat "$logs/gp20.txt"

# The Android source's controller id is the Android input device id: read it
# from the connect line rather than assuming one.
id=$(sed -n 's/^connected id=\([0-9][0-9]*\) name=labelle gp20 virtual pad$/\1/p' "$logs/gp20.txt" | head -n 1)
fail=0
expect() {
  if grep -qxE "$1" "$logs/gp20.txt"; then echo "PASS $2"; else echo "FAIL $2"; fail=1; fi
}
if [ -n "$id" ]; then
  echo "PASS JNI glue registered and enumerated the pad (connect, id $id)"
  expect "pressed id=$id button=right_face_down" 'a pad key reached gamepad.* through the core.android listener'
  expect "axis id=$id left_x=(0\.[5-9][0-9]|1\.00)" 'a pad axis reached gamepad.*'
  expect "trigger id=$id left_trigger=0\.(3[5-9]|4[0-5])" 'a partial BRAKE pull reads as the left trigger before the latch (#30)'
  expect "disconnected id=$id" 'unplugging the pad disconnects it'
else
  echo "FAIL JNI glue registered and enumerated the pad (no connect line)"
  fail=1
fi
if [ "$fail" != 0 ]; then
  crash_report "$logs"
fi
exit "$fail"
