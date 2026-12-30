#!/usr/bin/env bash
# Runs the transfer script end-to-end over a virtual null-modem (pty pair).
# Usage: run_test.sh <name> [bridge options...] [script options...]
# Extra script options are passed to BOTH sides.
set -u
cd "$(dirname "$0")/.."
SCRIPT=./tty-file-transfer.sh

NAME=$1; shift
BRIDGE_OPTS=()
SCRIPT_OPTS=()
while (($#)); do
    case $1 in
        --corrupt-after|--corrupt-len|--drop-after|--drop-len)
            BRIDGE_OPTS+=("$1" "$2"); shift 2 ;;
        *) SCRIPT_OPTS+=("$1"); shift ;;
    esac
done

WORK=$(mktemp -d)
trap 'kill $BRIDGE_PID 2>/dev/null; rm -rf "$WORK"' EXIT

python3 test/pty_bridge.py "${BRIDGE_OPTS[@]}" > "$WORK/ptys.txt" &
BRIDGE_PID=$!
for ((i = 0; i < 50; i++)); do
    [[ -f "$WORK/ptys.txt" && $(wc -l < "$WORK/ptys.txt") -ge 2 ]] && break
    sleep 0.1
done
TTY1=$(sed -n 1p "$WORK/ptys.txt")
TTY2=$(sed -n 2p "$WORK/ptys.txt")
echo "[test] bridge devices: $TTY1 $TTY2"

head -c 200000 /dev/urandom > "$WORK/payload.bin"
mkdir -p "$WORK/rx"

"$SCRIPT" -d "$TTY2" -r receive -o "$WORK/rx" "${SCRIPT_OPTS[@]}" > "$WORK/rx.log" 2>&1 &
RX_PID=$!
sleep 0.3
if ! "$SCRIPT" -d "$TTY1" -r send -f "$WORK/payload.bin" "${SCRIPT_OPTS[@]}" > "$WORK/tx.log" 2>&1; then
    echo "[test:$NAME] SENDER FAILED"; cat "$WORK/tx.log"; cat "$WORK/rx.log"; exit 1
fi
wait $RX_PID || { echo "[test:$NAME] RECEIVER FAILED"; cat "$WORK/rx.log"; exit 1; }

if cmp -s "$WORK/payload.bin" "$WORK/rx/payload.bin"; then
    echo "[test:$NAME] PASS"
else
    echo "[test:$NAME] FAIL: payload differs"
    cat "$WORK/tx.log"; cat "$WORK/rx.log"
    exit 1
fi
