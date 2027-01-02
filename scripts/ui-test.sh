#!/bin/bash
# ui-test.sh <simulator id> <screenshot folder> [test name]
# HOST_APP=<path to KadaRemote.app> uses the Mac app as the host instead of kadactl.
# Runs the iOS UI tests against a dry-run host on this Mac: its screen is shared,
# but nothing is clicked or typed on it.
set -euo pipefail
cd "$(dirname "$0")/.."
# A code pairs only once and every test wants to start unpaired, so each gets a host of its own.
if [ -z "${3:-}" ]; then
    for TEST in $(sed -n 's/.*func \(test[A-Za-z]*\)().*/\1/p' Apps/iOSUITests/DesktopTests.swift); do "$0" "$1" "$2" "$TEST"; done
    exit
fi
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
# The same host, as if it were far away.
scripts/slow-link.py $((PORT + 2)) "$PORT" 1500000 & SLOW=$!
trap 'kill $WATCH $SLOW "$(cat "$STATE/pid")" 2>/dev/null; rm -rf "$STATE" "$HOME/Downloads/kada-ui-test.bin" "$HOME/Downloads/kada-ui-test.jpg"' EXIT
for _ in $(seq 100); do grep -q 配对码 "$SHOTS/host.log" && break; sleep 0.1; done
CODE=$(sed -n 's/.*配对码 \(....\) \(....\).*/\1\2/p' "$SHOTS/host.log" | head -1)
LINK=$(sed -n 's/^配对链接 //p' "$SHOTS/host.log" | head -1)
export TEST_RUNNER_KADA_ADDRESS=127.0.0.1:$PORT TEST_RUNNER_KADA_CODE=$CODE TEST_RUNNER_KADA_LINK=$LINK TEST_RUNNER_KADA_SHOTS=$SHOTS
TEST_RUNNER_KADA_SLOW_LINK=$(sed -E "s/([?&])a=[^&]*/\1a=127.0.0.1/; s/([?&])p=[^&]*/\1p=$((PORT + 2))/" <<< "$LINK"); export TEST_RUNNER_KADA_SLOW_LINK
# Every run starts unpaired. The sample files are what the download tests fetch.
xcrun simctl uninstall "$SIM" com.kadaliao.kadaremote
# A new simulator covers its first keyboard with an introduction to slide typing.
xcrun simctl spawn "$SIM" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true
SAMPLE=~/Downloads/kada-ui-test.bin
head -c 30000000 /dev/urandom > "$SAMPLE"
sips -s format jpeg -s formatOptions 90 -Z 4000 /System/Library/CoreServices/DefaultDesktop.heic --out ~/Downloads/kada-ui-test.jpg > /dev/null
xcodebuild test-without-building -skipPackagePluginValidation -project KadaRemote.xcodeproj -scheme KadaRemote-iOS -destination "id=$SIM" -derivedDataPath build/dd -only-testing:"KadaRemote-iOSUITests/DesktopTests/$3" 2>&1 |
    grep -E "error:|picture after|Test Case.*(passed|failed|skipped)|\*\* TEST" || true
