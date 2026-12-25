#!/usr/bin/env bash
# Runs on the CI runner once the emulator is up (start_servers.sh first).
# Runs the deep dive on the sideloaded build, then the Pro checks on the
# Play build, and writes the summary. Exit code: summarize.py's verdict.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
OUT="${OUT:-$here/out}"
# shellcheck disable=SC1091
source "$OUT/env"
dev="${EMULATOR:-emulator-5554}"

adb -s "$dev" wait-for-device
until [ "$(adb -s "$dev" shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done
for k in window_animation_scale transition_animation_scale animator_duration_scale; do
  adb -s "$dev" shell settings put global "$k" 0
done
adb -s "$dev" shell settings put system screen_off_timeout 1800000
adb -s "$dev" shell svc power stayon true
adb -s "$dev" shell input keyevent KEYCODE_WAKEUP
adb -s "$dev" shell wm dismiss-keyguard || true
adb -s "$dev" shell settings put system accelerometer_rotation 0
adb -s "$dev" shell settings put system user_rotation 0
# The emulator's own launcher sometimes stops answering on slow CI; its
# "isn't responding" box would sit over the app. Hide those boxes.
adb -s "$dev" shell settings put global hide_error_dialogs 1 || true
adb -s "$dev" logcat -c || true

cd "$repo/app"
flutter pub get >/dev/null

run_suite() {  # name, test file, extra flutter args...
  local name="$1" file="$2"; shift 2
  [[ " ${SUITES:-main vpn pro} " == *" $name "* ]] || return 0
  echo "::group::$name"
  timeout 100m flutter test "$file" -d "$dev" --reporter expanded \
    --dart-define=SYNC_PIN="$SYNC_PIN" "$@" 2>&1 | tee "$OUT/$name-test.log"
  local rc=${PIPESTATUS[0]}
  echo "::endgroup::"
  echo "$rc" > "$OUT/$name-exit"
  adb -s "$dev" logcat -d > "$OUT/$name-logcat.txt" 2>/dev/null || true
  # The app gone before the test ended: say why in this log too.
  if grep -q "did not complete" "$OUT/$name-test.log"; then
    echo "The app stopped before the test was done. What Android logged about it:"
    grep -aE "FATAL|Fatal signal|AndroidRuntime|has died|Force stopping|Killing [0-9]+:dev\.sshsync|am_kill|am_crash|lowmemorykiller|DEBUG +:|Abort message|ANR in" "$OUT/$name-logcat.txt" | tail -60
  fi
  adb -s "$dev" logcat -c || true
}

run_suite main integration_test/deep_dive_test.dart
run_suite vpn integration_test/vpn_test.dart
run_suite pro integration_test/pro_gating_test.dart --dart-define=STORE=play --dart-define=PRO_ENFORCE=true

curl -s http://127.0.0.1:9100/log > "$OUT/control-requests.json" || true
for c in sshd-test inner-test sshsync-test; do docker logs "$c" > "$OUT/docker-$c.log" 2>&1 || true; done

python3 "$here/summarize.py" "$OUT"
