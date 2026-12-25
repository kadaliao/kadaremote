#!/bin/bash
# android-host.sh <folder> [port]
# Starts a dry-run host for the Android tests: its screen is shared, but nothing is clicked or
# typed on this Mac. State and log go to <folder>. Prints what the tests need to know.
#
# HOST_APP=<path to KadaRemote.app> runs the Mac app instead of kadactl. It is opened as an app
# of its own, so its permission to record the screen counts and not that of this shell.
# (-reopened keeps it from showing a window.)
set -euo pipefail
cd "$(dirname "$0")/.."
DIR=$1 PORT=${2:-47932}
KADACTL=Packages/KadaKit/.build-release/release/kadactl
mkdir -p "$DIR"
: > "$DIR/host.log"
if [ -n "${HOST_APP:-}" ]; then
    open -n -g --stdout "$DIR/host.log" --stderr "$DIR/host.log" "$HOST_APP" --args \
        -directory "$DIR" -port "$PORT" -hosting YES -dryRun YES -allowTerminal YES -keepsTerminals NO -reopened 1
else
    "$KADACTL" host --port "$PORT" --dry-run --terminal --dir "$DIR" >> "$DIR/host.log" 2>&1 < /dev/null &
fi
for _ in $(seq 150); do grep -q 配对链接 "$DIR/host.log" && break; sleep 0.1; done
lsof -nP -t -iTCP:"$PORT" -sTCP:LISTEN > "$DIR/pid"
CODE=$(sed -n 's/.*配对码 \(....\) \(....\).*/\1\2/p' "$DIR/host.log" | tail -1)
LINK=$(sed -n 's/^配对链接 //p' "$DIR/host.log" | tail -1)
printf 'export KADA_ADDRESS=%s KADA_CODE=%s KADA_LINK=%q\n' "127.0.0.1:$PORT" "$CODE" "$LINK"
