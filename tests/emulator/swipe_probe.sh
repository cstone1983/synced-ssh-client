#!/usr/bin/env bash
# Temporary: see swipe_probe_test.dart.
set -uo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
source "$OUT/env"
dev=emulator-5554
adb -s $dev wait-for-device
until [ "$(adb -s $dev shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done
adb -s $dev shell settings put system screen_off_timeout 1800000
adb -s $dev shell svc power stayon true
adb -s $dev shell wm dismiss-keyguard || true
adb -s $dev shell settings put global hide_error_dialogs 1 || true
adb -s $dev logcat -c || true
cd "$repo/app"; flutter pub get >/dev/null
log="$OUT/probe.log"; : > "$log"
timeout 25m flutter test integration_test/swipe_probe_test.dart -d $dev --reporter expanded --dart-define=SYNC_PIN="$SYNC_PIN" > "$log" 2>&1 &
pid=$!
while kill -0 $pid 2>/dev/null; do
  sleep 5
  if grep -q START "$log" && [ $(( $(date +%s) - $(stat -c %Y "$log") )) -gt 90 ]; then
    echo "##### STUCK"; tail -5 "$log"
    p=$(adb -s $dev shell pidof dev.sshsync.sshsync.dev | tr -d '\r'); echo "app pid: $p"
    adb -s $dev shell dumpsys activity processes | grep -A45 "ProcessRecord.*sshsync.dev" | grep -iE "ProcessRecord|adj|frozen|state|anr|crash" | head -20
    adb -s $dev shell dumpsys activity activities | grep -iE "resumed|sshsync" | head -12
    adb -s $dev logcat -d -t 400 | grep -iE "$p|sshsync|flutter|ActivityManager|ANR|freez" | tail -120
    adb -s $dev root; sleep 4; adb -s $dev wait-for-device
    echo "##### NATIVE STACKS"
    adb -s $dev shell "debuggerd -b $p" | grep -A28 -E "sysTid=$p|name.*(raster|\.ui|1\.io|DartWorker)|\"(1\.|main|dev\.ssh)" | head -190
    echo "##### JAVA MAIN"
    adb -s $dev shell "debuggerd -j $p" | grep -A40 '"main"' | head -60
    kill $pid; pkill -f swipe_probe_test; break
  fi
done
echo "##### TEST LOG"; grep -E "START|PASS|FAIL|NOTE|round" "$log" | tail -80
exit 0
