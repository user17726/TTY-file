#!/usr/bin/env bash
# Offset-start test with a logged null-modem bridge.
#
# Simulates the real-world flow: the receiver is started first, the sender
# joins a few seconds later (random offset, as requested). Every byte that
# enters either "serial port" is recorded in two log files.
#
# Usage: run_offset_test.sh [bridge options...]
# Creates $WORK/{payload.bin, out/, ttyUSB0, ttyACM0, port-a.log, port-b.log}
# and keeps the logs in /tmp/ttyxfer-logs for inspection.
set -u
cd "$(dirname "$0")/.."
SCRIPT=./tty-file-transfer.sh

BRIDGE_OPTS=()
while (($#)); do
    BRIDGE_OPTS+=("$1"); shift
done

WORK=$(mktemp -d)
LOGDIR=/tmp/ttyxfer-logs
mkdir -p "$LOGDIR"
trap 'kill $BRIDGE_PID $RX_PID 2>/dev/null; rm -rf "$WORK"' EXIT

python3 test/log_bridge.py "${BRIDGE_OPTS[@]}" --log-a "$LOGDIR/port-a.log" \
    --log-b "$LOGDIR/port-b.log" > "$WORK/ptys.txt" &
BRIDGE_PID=$!
for ((i = 0; i < 50; i++)); do
    [[ -f "$WORK/ptys.txt" && $(wc -l < "$WORK/ptys.txt") -ge 2 ]] && break
    sleep 0.1
done
PTY1=$(sed -n 1p "$WORK/ptys.txt")
PTY2=$(sed -n 2p "$WORK/ptys.txt")
ln -s "$PTY1" "$WORK/ttyUSB0"
ln -s "$PTY2" "$WORK/ttyACM0"
echo "[offset-test] ports: $WORK/ttyUSB0 -> $PTY1 (sender side)"
echo "[offset-test]         $WORK/ttyACM0 -> $PTY2 (receiver side)"
echo "[offset-test] logs:   $LOGDIR/port-a.log, $LOGDIR/port-b.log"

head -c 5000 /dev/urandom > "$WORK/payload.bin"
mkdir -p "$WORK/out"

"$SCRIPT" -d "$WORK/ttyACM0" -r receive -o "$WORK/out" -v \
    > "$LOGDIR/receiver.log" 2>&1 &
RX_PID=$!

DELAY=$((4 + RANDOM % 5))
echo "[offset-test] starting sender in ${DELAY}s (random offset)..."
sleep "$DELAY"

if ! "$SCRIPT" -d "$WORK/ttyUSB0" -r send -f "$WORK/payload.bin" -v \
    > "$LOGDIR/sender.log" 2>&1; then
    echo "[offset-test] SENDER FAILED"; cat "$LOGDIR/sender.log"; cat "$LOGDIR/receiver.log"; exit 1
fi
wait $RX_PID || { echo "[offset-test] RECEIVER FAILED"; cat "$LOGDIR/receiver.log"; exit 1; }

if cmp -s "$WORK/payload.bin" "$WORK/out/payload.bin"; then
    echo "[offset-test] PASS (payload identical, sender started ${DELAY}s late)"
else
    echo "[offset-test] FAIL: payload differs"
    cat "$LOGDIR/sender.log"; cat "$LOGDIR/receiver.log"
    exit 1
fi
