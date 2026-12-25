#!/bin/bash
# android-host-test.sh [folder] [test name]
# Runs the tests of Apps/Android/core that talk to a real host, against a dry-run one on this Mac.
# See android-host.sh for HOST_APP. Without permission to record the screen the desktop test fails.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-$PWD/build/android} STATE=$(mktemp -d)
mkdir -p "$OUT"
trap 'kill "$(cat "$STATE/pid")" 2>/dev/null; cp "$STATE/host.log" "$OUT/"; rm -rf "$STATE"' EXIT
eval "$(scripts/android-host.sh "$STATE" "${PORT:-47932}")"
export KADA_OUT=$OUT
Apps/Android/gradlew -p Apps/Android :core:test --tests "*HostTest.${2:-*}" --console=plain
