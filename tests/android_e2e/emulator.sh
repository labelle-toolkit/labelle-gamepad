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
  if adb logcat -d -s gp20:I | grep -q 'gp20: started'; then started=1; break; fi
  sleep 2
done
if [ "$started" != 1 ]; then
  adb logcat -d > "$logs/logcat.txt" || true
  echo "gp20: the game never logged 'started'"
  grep -E 'AndroidRuntime|FATAL|libc|labelle|bgfx|gamepad' "$logs/logcat.txt" | tail -60 || true
  exit 1
fi

adb push "$pad" /data/local/tmp/uinput_pad >/dev/null
adb shell chmod 755 /data/local/tmp/uinput_pad
adb shell /data/local/tmp/uinput_pad
sleep 2

adb exec-out screencap -p > "$logs/screen.png" || true
adb logcat -d > "$logs/logcat.txt"
adb logcat -d -s gp20:I > "$logs/gp20.txt"
cat "$logs/gp20.txt"

fail=0
expect() {
  if grep -qE "$1" "$logs/gp20.txt"; then echo "PASS $2"; else echo "FAIL $2"; fail=1; fi
}
expect 'gp20: connected id=0' 'JNI glue registered and enumerated the pad (connect)'
expect 'gp20: pressed id=0 button=right_face_down' 'a pad key reached gamepad.* through the core.android listener'
expect 'gp20: axis id=0 left_x=0\.[5-9]|left_x=1\.00' 'a pad axis reached gamepad.*'
expect 'gp20: disconnected id=0' 'unplugging the pad disconnects it'
if [ "$fail" != 0 ]; then
  grep -E 'gamepad|labelle|AndroidRuntime|FATAL' "$logs/logcat.txt" | tail -80 || true
fi
exit "$fail"
