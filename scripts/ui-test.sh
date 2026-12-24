#!/bin/bash
# ui-test.sh <simulator id> <screenshot folder> [test name]
# HOST_APP=<path to KadaRemote.app> uses the Mac app as the host instead of kadactl.
# Runs the iOS UI tests against a dry-run host on this Mac: its screen is shared,
# but nothing is clicked or typed on it.
set -euo pipefail
cd "$(dirname "$0")/.."
SIM=$1 SHOTS=$2 PORT=${PORT:-47931} STATE=$(mktemp -d)
KADACTL=Packages/KadaKit/.build-release/release/kadactl
mkdir -p "$SHOTS"
start_host() {
    if [ -n "${HOST_APP:-}" ]; then
        "$HOST_APP/Contents/MacOS/KadaRemote" -directory "$STATE" -port "$PORT" -hosting YES -dryRun YES -allowTerminal YES -keepsTerminals YES >> "$SHOTS/host.log" 2>&1 < /dev/null &
    else
        "$KADACTL" host --port "$PORT" --dry-run --terminal --keep-terminals --dir "$STATE" >> "$SHOTS/host.log" 2>&1 < /dev/null &
    fi
    echo $! > "$STATE/pid"
}
rm -f "$SHOTS/host.log" "$SHOTS/restart"
start_host
# A test asks for the host to crash and come back by leaving this file.
(while sleep 0.3; do
    [ -e "$SHOTS/restart" ] || continue
    kill -9 "$(cat "$STATE/pid")"; sleep 3; start_host; rm "$SHOTS/restart"
done) 2>/dev/null & WATCH=$!
trap 'kill $WATCH "$(cat "$STATE/pid")" 2>/dev/null; rm -rf "$STATE" "$HOME/Downloads/kada-ui-test.bin"' EXIT
for _ in $(seq 100); do grep -q 配对码 "$SHOTS/host.log" && break; sleep 0.1; done
CODE=$(sed -n 's/.*配对码 \(....\) \(....\).*/\1\2/p' "$SHOTS/host.log" | head -1)
LINK=$(sed -n 's/^配对链接 //p' "$SHOTS/host.log" | head -1)
export TEST_RUNNER_KADA_ADDRESS=127.0.0.1:$PORT TEST_RUNNER_KADA_CODE=$CODE TEST_RUNNER_KADA_LINK=$LINK TEST_RUNNER_KADA_SHOTS=$SHOTS
# Every run starts unpaired. The sample file is what the download test fetches.
xcrun simctl uninstall "$SIM" com.kadaliao.kadaremote
# A new simulator covers its first keyboard with an introduction to slide typing.
xcrun simctl spawn "$SIM" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
SAMPLE=~/Downloads/kada-ui-test.bin
head -c 30000000 /dev/urandom > "$SAMPLE"
ONLY=(); [ -n "${3:-}" ] && ONLY=(-only-testing:"KadaRemote-iOSUITests/DesktopTests/$3")
xcodebuild test-without-building -skipPackagePluginValidation -project KadaRemote.xcodeproj -scheme KadaRemote-iOS -destination "id=$SIM" -derivedDataPath build/dd ${ONLY[@]+"${ONLY[@]}"} 2>&1 |
    grep -E "error:|Test Case.*(passed|failed|skipped)|\*\* TEST" || true
