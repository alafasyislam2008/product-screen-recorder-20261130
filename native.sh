#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${PRODUCT_URL:?Missing PRODUCT_URL}" "${EXPECT_TEXT:?Missing EXPECT_TEXT}" "${RECIPIENT_CERT:?Missing RECIPIENT_CERT}"
[[ "$PRODUCT_URL" == https://* ]] || exit 2
root="$PWD"
scratch="$(mktemp -d)"
cd "$scratch"
rec=""
device=""
cleanup() {
  if [[ -n "$rec" ]]; then kill -INT "$rec" 2>/dev/null || true; wait "$rec" || true; fi
  if [[ -n "$device" ]]; then xcrun simctl shutdown "$device" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT
for app in /Applications/Xcode_27.2*.app /Applications/Xcode_27.0*.app /Applications/Xcode.app; do
  [[ -d "$app" ]] || continue
  export DEVELOPER_DIR="$app/Contents/Developer"
  xcrun simctl list devices available -j > devices.json
  device="$(python3 -c 'import json; d=json.load(open("devices.json"))["devices"];print(next((x["udid"] for os in ["27-2","27-0"] for x in d.get("com.apple.CoreSimulator.SimRuntime.iOS-"+os,[]) if x["name"]=="iPhone 18 Pro Max" and x["isAvailable"]),""))')"
  [[ -z "$device" ]] || break
done
[[ -n "$device" ]] || { echo "Matching simulator unavailable"; exit 3; }
# The ephemeral, erased simulator has no accounts or notification grants.
xcrun simctl shutdown "$device" 2>/dev/null || true
xcrun simctl erase "$device"
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
xcrun simctl status_bar "$device" override --time '9:41' --dataNetwork wifi --wifiBars 3 --cellularBars 4 --batteryState charged --batteryLevel 100
xcrun simctl ui "$device" appearance light
curl -fsSL --retry 2 https://github.com/mobile-dev-inc/Maestro/releases/download/cli-2.12.1/maestro.zip -o m.zip
unzip -qo m.zip
cli="$(find . -path '*/bin/maestro' -type f | head -1)"
chmod +x "$cli"
xcrun simctl openurl "$device" "$PRODUCT_URL"
export MAESTRO_CLI_NO_ANALYTICS=1
# Keep all Maestro logs on the ephemeral machine, including failure screenshots.
if ! "$cli" --device "$device" test -e EXPECT_TEXT="$EXPECT_TEXT" "$root/ready.yaml" > ready.log 2>&1; then echo "Safari readiness check failed"; exit 4; fi
xcrun simctl io "$device" recordVideo --codec=hevc capture.mov >rec.log 2>&1 &
rec=$!
sleep 1
if ! "$cli" --device "$device" test -e TAP_TEXT="${TAP_TEXT:-a^}" "$root/gestures.yaml" >gesture.log 2>&1; then echo "Gesture flow failed"; exit 5; fi
sleep 1
kill -INT "$rec"; wait "$rec"; rec=""
command -v ffmpeg >/dev/null || brew install ffmpeg
ffmpeg -nostdin -v error -i capture.mov -map 0:v:0 -c:v copy -tag:v hvc1 -movflags +faststart capture.mp4
xcodebuild -version > provenance.txt
python3 -c 'import sys,json; print(next(os for os,ds in json.load(open("devices.json"))["devices"].items() if any(d["udid"]==sys.argv[1] for d in ds)))' "$device" >> provenance.txt
printf 'Device: iPhone 18 Pro Max (Apple Simulator)\n' >> provenance.txt
ffprobe -v error -show_streams -show_format -of json capture.mp4 > probe.json
python3 -c 'import json; v=json.load(open("probe.json"))["streams"][0]; assert (v["width"],v["height"])==(1320,2868) and float(v["duration"])>1'
tar -cf capture.tar capture.mp4 provenance.txt probe.json
printf '%s\n' "$RECIPIENT_CERT" > recipient.pem
mkdir -p "$root/sealed"
"$(brew --prefix openssl@3)/bin/openssl" cms -encrypt -aes-256-gcm -binary -outform DER -in capture.tar -out "$root/sealed/recording.p7m" recipient.pem
