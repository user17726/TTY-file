#!/usr/bin/env bash
#
# tty-file-transfer.sh - reliable file transfer between two machines over a
# serial TTY (/dev/ttyUSB*, /dev/ttyACM*, ...), half-duplex safe.
#
# Features:
#   * interactive device and role (send/receive) selection
#   * adaptive baud-rate negotiation: both sides exchange a fixed 256-byte
#     test pattern at each candidate speed and agree on the highest stable
#     baud (max 921600). All control/protocol traffic always runs at 600 baud.
#   * optional AES-256 encryption with a shared key. The key itself is never
#     transmitted; both sides prove they hold the same key via a hash check.
#   * optional par2 error correction (redundancy in percent, 0 = disabled)
#   * end-to-end verification: the receiver reports the hash of everything;
#     on mismatch a binary search narrows the damage down to ~256 bytes and
#     only that part is re-sent.
#
# The protocol is strictly turn-based (one side talks, the other listens),
# so it works over half-duplex links.
#
# Requirements: bash 4+, coreutils (stty, dd, sha256sum, timeout, stat, tr),
# awk. Optional: openssl (encryption), par2 (error correction).

set -u
set -o pipefail

VERSION="1.0.0"
PROTOCOL="TXF1"

CONTROL_BAUD=600
HARD_MAX_BAUD=921600
LADDER=(300 600 1200 2400 4800 9600 19200 38400 57600 115200 230400 460800 921600)

TEST_BLOCK_BYTES=256
MIN_RESEND_BLOCK=256
LINE_TIMEOUT=30
WAIT_TIMEOUT=3600
TURNAROUND_MS=150

DEVICE=""
ROLE=""
VERBOSE=0
SRC_FILE=""
OUT_DIR="."
KEY=""
ENC=0
ENC_SET=0
PAR2_PCT=0
PAR2_SET=0
FORCE_BAUD=0
MAX_BAUD=$HARD_MAX_BAUD
DATA_BAUD=""
PROBE_FAIL_REASON=""
FD_OPEN=0
TMPD=""
TEST_FILE=""
TEST_SHA=""
PAR2_FILES=()
MANIFEST=""

info() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

usage() {
    cat <<EOF
tty-file-transfer.sh $VERSION - file transfer over a serial TTY

Usage:
  $0 [options]

Options:
  -d DEVICE   Serial device (e.g. /dev/ttyUSB0). Interactive menu if omitted.
  -r ROLE     "send" or "receive" (recv/s/rx etc. also work). Interactive menu if omitted.
  -f FILE     File to send (sender only).
  -o DIR      Output directory (receiver only, default: .)
  -e          Encrypt the transfer (AES-256-CBC). Both sides must use it.
  -k KEY      Shared key. If omitted: \$TTYXFER_KEY env var, else prompt.
  -p PCT      par2 redundancy in percent, 0 disables it (sender only).
  -b BAUD     Skip baud negotiation and use BAUD directly.
  -B BAUD     Maximum baud for negotiation (default: $HARD_MAX_BAUD).
  -w SECONDS  How long the receiver waits for a sender (default: $WAIT_TIMEOUT).
  -v          Verbose: log every protocol message (for diagnosing).
  -h          Show this help.

Interactive examples:
  $0                 (menu-driven on both machines)

Non-interactive examples:
  sender:   $0 -d /dev/ttyUSB0 -r send -f backup.tar.gz -e -k s3cret -p 10
  receiver: $0 -d /dev/ttyUSB0 -r receive -o /tmp/incoming -e -k s3cret
EOF
}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

sanitize_name() {
    local n
    n=$(printf '%s' "$1" | tr -c 'A-Za-z0-9._+=-' '_')
    while [[ $n == .* ]]; do n=${n#.}; done
    [[ -z $n || $n == .* ]] && n="file"
    printf '%s' "$n"
}

keycheck_hash() {
    printf 'TTYXFER-KEYCHECK|%s' "$KEY" | sha256sum | awk '{print $1}'
}

sha_of() { sha256sum "$1" | awk '{print $1}'; }

# sha256 of a byte range of a file
hash_range() { # file off len
    local f=$1 off=$2 len=$3
    if (( len <= 0 )); then
        printf 'EMPTY'
        return
    fi
    dd if="$f" bs=65536 skip="$off" count="$len" iflag=skip_bytes,count_bytes 2>/dev/null \
        | sha256sum | awk '{print $1}'
}

# sleep long enough for nbytes to leave the wire at baud, plus turnaround
tx_wait() { # nbytes baud
    local ms
    ms=$(( ($1 * 10 * 1000) / $2 ))
    ms=$(( ms * 115 / 100 + TURNAROUND_MS + 50 ))
    sleep "$(printf '%d.%03d' $((ms / 1000)) $((ms % 1000)))"
}

data_timeout() { # bytes baud -> seconds
    echo $(( 15 + ($1 * 12) / $2 ))
}

flush_input() { # discard noise bytes left over from a data phase
    : > "$PB"
    local i
    for i in 1 2 3; do
        timeout 0.5 dd bs=65536 count=1 <&3 >/dev/null 2>/dev/null || break
        sleep 0.1
    done
}

setup_tty() { # baud
    local attempt baud=$1
    for attempt in 1 2 3 4 5; do
        if stty -F "$DEVICE" "$baud" cs8 -cstopb -parenb -parodd clocal \
            -crtscts -ixon -ixoff -ixany raw -echo min 1 time 0 2>/dev/null; then
            (( attempt > 1 )) && (( VERBOSE )) && \
                printf '[%s]   %s baud: configured on attempt %d\n' \
                    "$(date +%H:%M:%S)" "$baud" "$attempt" >&2
            return 0
        fi
        sleep 0.3
    done
    die "Failed to configure $DEVICE at $baud baud (tried 5 times)."
}

send_line() {
    (( VERBOSE )) && printf '>> TX: %s\n' "$*" >&2
    if ! printf '%s\n' "$*" >&3; then
        die "Writing to $DEVICE failed - the device probably disappeared (unplugged or suspended by the OS)."
    fi
}

# All reads from the device go through dd only: bash's `read` builtin
# over-reads into an internal buffer, which would desynchronize the stream
# when interleaved with the dd based binary reads of the data phase.
# Byte bursts that run past a line terminator are kept in a pushback file
# and consumed by the next read, so line reads and binary reads share the
# stream without losing bytes.

pb_size() { stat -c %s "$PB" 2>/dev/null || echo 0; }

pb_prepend() { # restore pushback saved while assembling a line
    if [[ -s $TMPD/pb-line ]]; then
        cat "$TMPD/pb-line" "$PB" > "$TMPD/pb-new" 2>/dev/null
        mv "$TMPD/pb-new" "$PB"
        : > "$TMPD/pb-line"
    fi
}

# Read one newline-terminated line from the device into REPLY_LINE.
read_line() { # timeout -> REPLY_LINE
    local t=${1:-$LINE_TIMEOUT} f="$TMPD/line.raw"
    local deadline=$(( SECONDS + t ))
    pb_prepend
    : > "$f"
    while :; do
        if [[ -s $PB ]]; then
            cat "$PB" >> "$f"
            : > "$PB"
        fi
        if (( $(stat -c %s "$f") > 4096 )); then
            warn "Discarded unreasonably long line (noise without newline)."
            : > "$f"
        fi
        (( $(wc -l < "$f") > 0 )) && break
        timeout 3 dd bs=256 count=1 <&3 >>"$f" 2>/dev/null
        if ! (( $(wc -l < "$f") > 0 )) && (( SECONDS >= deadline )); then
            [[ -s $f ]] && { cp "$f" "$TMPD/pb-line"; }
            return 1
        fi
    done
    REPLY_LINE=$(head -n 1 "$f")
    REPLY_LINE=${REPLY_LINE%$'\r'}
    local len
    len=$(head -n 1 "$f" | wc -c)
    tail -c +$((len + 1)) "$f" > "$PB" 2>/dev/null
    return 0
}

read_bytes() { # count outfile timeout
    local count=$1 out=$2 t=$3
    local need=$count pb take
    : > "$out"
    pb=$(pb_size)
    if (( pb > 0 )); then
        take=$pb
        (( take > need )) && take=$need
        dd if="$PB" bs="$take" count=1 2>/dev/null >>"$out"
        if (( pb > take )); then
            tail -c +$((take + 1)) "$PB" > "$TMPD/pb-new" 2>/dev/null \
                && mv "$TMPD/pb-new" "$PB"
        else
            : > "$PB"
        fi
        need=$((need - take))
        (( need == 0 )) && { [[ $(stat -c %s "$out") -eq $count ]]; return; }
    fi
    timeout "$t" dd bs="$need" count=1 iflag=fullblock <&3 >>"$out" 2>/dev/null
    [[ $(stat -c %s "$out" 2>/dev/null || echo 0) -eq $count ]]
}

# ---------------------------------------------------------------------------
# setup
# ---------------------------------------------------------------------------

check_deps() {
    local c
    for c in stty dd sha256sum timeout stat tr awk; do
        command -v "$c" >/dev/null 2>&1 || die "Missing required tool: $c"
    done
}

open_device() {
    [[ -c $DEVICE || -p $DEVICE ]] || die "Not a character device: $DEVICE"
    exec 3<> "$DEVICE" || die "Cannot open $DEVICE"
    FD_OPEN=1
}

make_test_pattern() {
    TEST_FILE="$TMPD/test-pattern.bin"
    local i
    : > "$TEST_FILE"
    for ((i = 0; i < TEST_BLOCK_BYTES; i++)); do
        printf "\\$(printf '%03o' "$i")" >> "$TEST_FILE"
    done
    [[ $(stat -c %s "$TEST_FILE") -eq $TEST_BLOCK_BYTES ]] \
        || die "Test pattern generation failed."
    TEST_SHA=$(sha_of "$TEST_FILE")
}

prompt_key() {
    if [[ -n ${TTYXFER_KEY:-} ]]; then
        KEY=$TTYXFER_KEY
        return
    fi
    if [[ ! -t 0 ]]; then
        die "Encryption is enabled but no key given (use -k or \$TTYXFER_KEY)."
    fi
    local k1 k2
    while :; do
        read -r -s -p "Shared encryption key: " k1; echo
        read -r -s -p "Repeat the key:        " k2; echo
        [[ -n $k1 && $k1 == "$k2" ]] && break
        echo "Keys are empty or do not match, try again."
    done
    KEY=$k1
}

choose_device() {
    shopt -s nullglob
    local -a devs=() d
    for d in /dev/ttyUSB* /dev/ttyACM*; do devs+=("$d"); done
    for d in /dev/serial/by-id/*; do devs+=("$d"); done
    shopt -u nullglob
    if (( ${#devs[@]} == 0 )); then
        read -r -p "No /dev/ttyUSB* or /dev/ttyACM* found. Enter device path: " DEVICE
        return
    fi
    echo "Available serial devices:"
    local i=1
    for d in "${devs[@]}"; do printf '  %2d) %s\n' "$i" "$d"; i=$((i + 1)); done
    while :; do
        read -r -p "Select device [1-${#devs[@]}]: " sel
        if [[ $sel =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#devs[@]} )); then
            DEVICE=${devs[sel - 1]}
            return
        fi
    done
}

choose_role() {
    if [[ ! -t 0 ]]; then
        die "Role missing: use -r send or -r receive."
    fi
    echo "What should this side do?"
    read -r -p "  1) send a file  2) receive a file [1/2]: " sel
    case $sel in
        1) ROLE=send ;;
        2) ROLE=receive ;;
        *) die "Invalid selection." ;;
    esac
}

choose_transfer_options() {
    if [[ ! -t 0 ]]; then
        return
    fi
    if (( ! ENC_SET )); then
        local a
        read -r -p "Encrypt the transfer? [y/N]: " a
        [[ $a =~ ^[Yy] ]] && { ENC=1; ENC_SET=1; }
    fi
    if [[ $ROLE == send && ! PAR2_SET ]]; then
        local p
        read -r -p "par2 error correction redundancy in percent (0 = off) [0]: " p
        [[ $p =~ ^[0-9]+$ ]] && PAR2_PCT=$p || PAR2_PCT=0
    fi
}

parse_args() {
    local opt
    while getopts ":d:r:f:o:k:b:B:p:w:evh" opt; do
        case $opt in
            d) DEVICE=$OPTARG ;;
            r) ROLE=$OPTARG ;;
            f) SRC_FILE=$OPTARG ;;
            o) OUT_DIR=$OPTARG ;;
            k) KEY=$OPTARG ;;
            e) ENC=1; ENC_SET=1 ;;
            v) VERBOSE=1 ;;
            p) PAR2_PCT=$OPTARG; PAR2_SET=1 ;;
            b) FORCE_BAUD=$OPTARG ;;
            B) MAX_BAUD=$OPTARG ;;
            w) WAIT_TIMEOUT=$OPTARG ;;
            h) usage; exit 0 ;;
            \?) die "Unknown option: -$OPTARG" ;;
            :)  die "Option -$OPTARG needs a value" ;;
        esac
    done
    (( MAX_BAUD > HARD_MAX_BAUD )) && MAX_BAUD=$HARD_MAX_BAUD
    [[ $PAR2_PCT =~ ^[0-9]+$ ]] || die "par2 redundancy must be 0-100."
    (( PAR2_PCT <= 100 )) || die "par2 redundancy must be 0-100."
    if (( FORCE_BAUD > 0 )); then
        local ok=0 b
        for b in "${LADDER[@]}"; do [[ $b == "$FORCE_BAUD" ]] && ok=1; done
        (( ok )) || die "Unsupported baud $FORCE_BAUD. Supported: ${LADDER[*]}"
    fi
}

# ---------------------------------------------------------------------------
# baud probing (control channel stays at 600 baud)
# ---------------------------------------------------------------------------

PROBE_COUNT=0

probe_baud() { # sender side; baud -> 0 pass, 1 fail, 2 out of budget
    local baud=$1 round attempt acked=0
    PROBE_FAIL_REASON=""
    for round in 1 2; do
        PROBE_COUNT=$((PROBE_COUNT + 1))
        (( PROBE_COUNT > 30 )) && return 2
        acked=0
        for attempt in 1 2; do
            send_line "PROBE $baud"
            if read_line 20 && [[ $REPLY_LINE == "PROBEACK $baud" ]]; then
                acked=1
                break
            fi
            sleep 1
        done
        if (( ! acked )); then
            PROBE_FAIL_REASON="no acknowledgement from the receiver"
            if (( round == 2 )); then
                return 1
            fi
            info "  $baud baud: probe failed, retrying..."
            sleep 1
            continue
        fi
        setup_tty "$baud"
        cat "$TEST_FILE" >&3
        tx_wait "$TEST_BLOCK_BYTES" "$baud"
        setup_tty "$CONTROL_BAUD"
        send_line "PROBEEND"
        if read_line 30 && [[ $REPLY_LINE == "PROBEOK $TEST_SHA" ]]; then
            return 0
        fi
        PROBE_FAIL_REASON="the test pattern arrived damaged at $baud baud"
        if (( round == 2 )); then
            return 1
        fi
        info "  $baud baud: probe failed, retrying..."
        sleep 1
    done
}

handle_probe() { # receiver side; arg: "PROBE <baud>"
    local baud=${1#PROBE }
    local ack="PROBEACK $baud"
    send_line "$ack"
    tx_wait $(( ${#ack} + 1 )) "$CONTROL_BAUD"
    setup_tty "$baud"
    local tf="$TMPD/probe-in.bin"
    rm -f "$tf"
    read_bytes "$TEST_BLOCK_BYTES" "$tf" 30 || true
    local got
    got=$(sha_of "$tf" 2>/dev/null)
    setup_tty "$CONTROL_BAUD"
    while read_line 30; do
        [[ $REPLY_LINE == "PROBEEND" ]] && break
    done
    if [[ $got == "$TEST_SHA" ]]; then
        send_line "PROBEOK $got"
    else
        send_line "PROBEFAIL $got"
    fi
}

negotiate_baud() { # sender side
    if (( FORCE_BAUD > 0 )); then
        send_line "BAUD $FORCE_BAUD"
        read_line 30 && [[ $REPLY_LINE == "BAUDACK $FORCE_BAUD" ]] \
            || die "Receiver did not accept fixed baud $FORCE_BAUD."
        DATA_BAUD=$FORCE_BAUD
        info "Using fixed baud rate: $DATA_BAUD"
        return
    fi
    info "Probing baud rates (control channel stays at $CONTROL_BAUD baud)..."
    probe_baud "$CONTROL_BAUD" || die "Link check failed even at $CONTROL_BAUD baud."
    local good_i=1 bad_i=-1 i
    for ((i = 2; i < ${#LADDER[@]}; i++)); do
        (( LADDER[i] > MAX_BAUD )) && break
        if probe_baud "${LADDER[i]}"; then
            good_i=$i
            info "  ${LADDER[i]} baud: OK"
        else
            info "  ${LADDER[i]} baud: FAILED (${PROBE_FAIL_REASON:-unknown reason})"
            bad_i=$i
            break
        fi
    done
    if (( bad_i > 0 )); then
        while (( bad_i - good_i > 1 )); do
            local mid=$(((good_i + bad_i) / 2))
            if probe_baud "${LADDER[mid]}"; then
                good_i=$mid
                info "  ${LADDER[mid]} baud: OK"
            else
                info "  ${LADDER[mid]} baud: FAILED (${PROBE_FAIL_REASON:-unknown reason})"
                bad_i=$mid
            fi
        done
    fi
    DATA_BAUD=${LADDER[good_i]}
    send_line "BAUD $DATA_BAUD"
    read_line 30 && [[ $REPLY_LINE == "BAUDACK $DATA_BAUD" ]] \
        || die "Receiver did not confirm baud $DATA_BAUD."
    info "Agreed data baud rate: $DATA_BAUD"
    (( DATA_BAUD <= 1200 )) && warn "Speed is only $DATA_BAUD baud (~$((DATA_BAUD / 10)) bytes/s); large files will take a very long time."
}

# ---------------------------------------------------------------------------
# data phase
# ---------------------------------------------------------------------------

stream_file() { # sender: staged path
    dd if="$1" bs=1048576 2>/dev/null >&3
}

receive_stream() { # receiver: out path expected size (pure raw stream)
    local path=$1 size=$2 remaining=$size len before after got
    : > "$path"
    while (( remaining > 0 )); do
        len=$remaining
        (( len > 65536 )) && len=65536
        before=$(stat -c %s "$path")
        timeout "$(data_timeout "$len" "$DATA_BAUD")" \
            dd bs="$len" count=1 iflag=fullblock <&3 >>"$path" 2>/dev/null
        after=$(stat -c %s "$path")
        got=$((after - before))
        if (( got < len )); then
            die "Data stream stalled at $after/$size bytes (link dropped bytes). Retry with a lower baud rate."
        fi
        remaining=$((remaining - got))
    done
}

binary_search_fix() { # receiver: received path total size; ends after one resend
    local path=$1 size=$2
    local lo=0 len=$size guard=0
    while :; do
        (( guard++ > 200 )) && die "Binary search failed to converge."
        if (( len <= MIN_RESEND_BLOCK )); then
            info "Damaged block found at offset $lo ($len bytes), requesting retransmission."
            local msg="RESEND $lo $len"
            send_line "$msg"
            tx_wait $(( ${#msg} + 1 )) "$CONTROL_BAUD"
            setup_tty "$DATA_BAUD"
            read_line 30 || die "Timed out waiting for retransmission."
            [[ $REPLY_LINE =~ ^R\ ([0-9]+)$ ]] || die "Protocol error on resend: $REPLY_LINE"
            local rlen=${BASH_REMATCH[1]} tf="$TMPD/resend.bin"
            rm -f "$tf"
            read_bytes "$rlen" "$tf" "$(data_timeout "$rlen" "$DATA_BAUD")" \
                || die "Retransmission read failed."
            read_line 30 || die "Timed out waiting for retransmission end."
            setup_tty "$CONTROL_BAUD"
            flush_input
            dd if="$tf" of="$path" bs=65536 seek="$lo" conv=notrunc oflag=seek_bytes 2>/dev/null \
                || die "Failed to patch received file."
            return
        fi
        local half=$((len / 2))
        local mysha
        mysha=$(hash_range "$path" "$lo" "$half")
        local tries=0 answered=0
        while (( ! answered )); do
            send_line "QSHA $lo $half $mysha"
            if read_line 30 && [[ $REPLY_LINE == RANGE-MATCH || $REPLY_LINE == RANGE-DIFF ]]; then
                answered=1
                if [[ $REPLY_LINE == RANGE-DIFF ]]; then
                    len=$half
                else
                    lo=$((lo + half)); len=$((len - half))
                fi
            fi
            (( tries++ > 5 )) && die "No valid range hash answer."
        done
    done
}

verify_file() { # receiver: path size sha kind wire
    local path=$1 size=$2 sha=$3 kind=$4 wire=$5
    local rounds=0 par2_tried=0 mysha
    while :; do
        mysha=$(sha_of "$path" 2>/dev/null)
        if [[ $mysha == "$sha" ]]; then
            send_line "RESULT PASS"
            return 0
        fi
        if [[ $kind == data && $par2_tried -eq 0 && ${PAR2_PCT_PEER:-0} -gt 0 ]] \
            && command -v par2 >/dev/null 2>&1 && [[ -f "$OUT_DIR/$wire.par2" ]]; then
            par2_tried=1
            info "Hash mismatch, attempting par2 repair..."
            if (cd "$OUT_DIR" && par2 repair -q -q "$wire.par2" >/dev/null 2>&1); then
                info "par2 repair succeeded."
                continue
            fi
            warn "par2 repair failed, falling back to binary-search resend."
        fi
        rounds=$((rounds + 1))
        (( rounds > 80 )) && { send_line "RESULT FAIL $mysha"; die "Too many repair rounds, giving up."; }
        info "Hash mismatch (round $rounds), running binary search..."
        send_line "RESULT FAIL $mysha"
        binary_search_fix "$path" "$size"
    done
}

transfer_one() { # sender: wire outname kind encflag staged-path
    local wire=$1 outname=$2 kind=$3 encflag=$4 path=$5
    local size sha
    size=$(stat -c %s "$path") || die "Cannot stat $path."
    sha=$(sha_of "$path")
    send_line "FILE $size $sha $encflag $PAR2_PCT $kind $wire $outname"
    read_line 30 && [[ $REPLY_LINE == "FILEACK" ]] \
        || die "Receiver did not accept the file header."
    setup_tty "$DATA_BAUD"
    tx_wait 2 "$DATA_BAUD"
    stream_file "$path"
    tx_wait 8 "$DATA_BAUD"
    setup_tty "$CONTROL_BAUD"
    flush_input
    send_line "TXDONE"
    verify_sender_loop "$path" "$size"
    MANIFEST+="$wire:$size:$sha"$'\n'
    info "Sent $wire ($size bytes), verified OK."
}

verify_sender_loop() { # sender: staged path size
    local path=$1 size=$2 rounds=0
    while :; do
        read_line 900 || die "Timed out waiting for the receiver's verification."
        case $REPLY_LINE in
            RESULT\ PASS*)
                return 0
                ;;
            RESULT\ FAIL*)
                rounds=$((rounds + 1))
                (( rounds > 80 )) && die "Too many repair rounds, giving up."
                ;;
            QSHA\ *)
                local -a q
                read -r -a q <<<"$REPLY_LINE"
                local mine
                mine=$(hash_range "$path" "${q[1]}" "${q[2]}")
                if [[ $mine == "${q[3]}" ]]; then
                    send_line "RANGE-MATCH"
                else
                    send_line "RANGE-DIFF"
                fi
                ;;
            RESEND\ *)
                local -a r
                read -r -a r <<<"$REPLY_LINE"
                setup_tty "$DATA_BAUD"
                tx_wait 2 "$DATA_BAUD"
                send_line "R ${r[2]}"
                dd if="$path" bs=65536 skip="${r[1]}" count="${r[2]}" \
                    iflag=skip_bytes,count_bytes 2>/dev/null >&3
                send_line "RDONE"
                tx_wait 6 "$DATA_BAUD"
                setup_tty "$CONTROL_BAUD"
                ;;
            *)
                warn "Unexpected control message: $REPLY_LINE"
                ;;
        esac
    done
}

handle_file() { # receiver; arg: full FILE line
    local -a f
    read -r -a f <<<"$REPLY_LINE"
    (( ${#f[@]} >= 8 )) || die "Protocol error in file header: $REPLY_LINE"
    local size=${f[1]} sha=${f[2]} senc=${f[3]} spct=${f[4]} kind=${f[5]}
    local wire outname
    wire=$(sanitize_name "${f[6]}")
    outname=$(sanitize_name "${f[7]}")
    [[ $size =~ ^[0-9]+$ && $sha =~ ^[0-9a-f]{64}$ ]] \
        || die "Protocol error in file header: $REPLY_LINE"
    local path="$OUT_DIR/$wire"
    send_line "FILEACK"
    tx_wait 9 "$CONTROL_BAUD"
    setup_tty "$DATA_BAUD"
    info "Receiving $wire ($size bytes) at $DATA_BAUD baud..."
    receive_stream "$path" "$size"
    setup_tty "$CONTROL_BAUD"
    while :; do
        read_line 60 || die "Timed out waiting for TXDONE."
        [[ $REPLY_LINE == "TXDONE" ]] && break
    done
    flush_input
    [[ $kind == data ]] && PAR2_PCT_PEER=$spct
    verify_file "$path" "$size" "$sha" "$kind" "$wire"
    if [[ $kind == data && $senc == 1 ]]; then
        TTYXFER_KEY="$KEY" openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
            -salt -pass env:TTYXFER_KEY -in "$path" -out "$OUT_DIR/$outname" \
            || die "Decryption failed (wrong key?)."
        rm -f "$path"
        info "Decrypted to $OUT_DIR/$outname"
    elif [[ $kind == data ]]; then
        info "Received $OUT_DIR/$outname"
    fi
    MANIFEST+="$wire:$size:$sha"$'\n'
}

# ---------------------------------------------------------------------------
# session
# ---------------------------------------------------------------------------

handshake() { # sender
    local tries=0 max=30
    while :; do
        send_line "HELLO $PROTOCOL $ENC"
        if read_line 3; then
            case $REPLY_LINE in
                HELLOACK\ *)
                    local rac=${REPLY_LINE#HELLOACK }
                    (( rac == ENC )) || die "Encryption mismatch: sender=$ENC receiver=$rac. Rerun both sides with matching -e."
                    break
                    ;;
            esac
        fi
        tries=$((tries + 1))
        if (( tries >= max )); then
            die "No receiver answered after $((max * 4))s. On the other machine run: $0 -d <device> -r receive (and check the cable, device path and baud support)."
        fi
        (( tries % 5 == 0 )) && info "No answer yet, calling receiver ($tries/$max)..."
        sleep 1
    done
}

keycheck_exchange() { # sender
    send_line "KEYCHECK $(keycheck_hash)"
    read_line 30 && [[ $REPLY_LINE == "KEYOK" ]] \
        || die "The receiver's key does not match this sender's key."
    info "Encryption keys verified."
}

prepare_payload() { # sender
    [[ -f $SRC_FILE ]] || die "File not found: $SRC_FILE"
    OUTNAME=$(sanitize_name "$(basename "$SRC_FILE")")
    if (( ENC )); then
        DATA_WIRE="ttyxfer-data.bin"
        STAGED="$TMPD/$DATA_WIRE"
        TTYXFER_KEY="$KEY" openssl enc -aes-256-cbc -pbkdf2 -iter 200000 \
            -salt -pass env:TTYXFER_KEY -in "$SRC_FILE" -out "$STAGED" \
            || die "Encryption failed."
    else
        DATA_WIRE=$OUTNAME
        STAGED="$TMPD/$DATA_WIRE"
        cp -- "$SRC_FILE" "$STAGED" || die "Cannot stage the file."
    fi
    PAR2_FILES=()
    if (( PAR2_PCT > 0 )); then
        command -v par2 >/dev/null 2>&1 \
            || die "par2 is not installed. Use -p 0 or install par2."
        info "Creating par2 recovery data (${PAR2_PCT}%)..."
        (cd "$TMPD" && par2 create -q -r "$PAR2_PCT" "$DATA_WIRE" >/dev/null 2>&1) \
            || die "par2 create failed."
        local p
        for p in "$TMPD/$DATA_WIRE.par2" "$TMPD/$DATA_WIRE".vol*.par2; do
            [[ -f $p ]] && PAR2_FILES+=("$p")
        done
        (( ${#PAR2_FILES[@]} > 0 )) || die "par2 produced no recovery files."
    fi
}

run_sender() {
    open_device
    setup_tty "$CONTROL_BAUD"
    info "Calling receiver on $DEVICE at $CONTROL_BAUD baud..."
    handshake
    (( ENC )) && keycheck_exchange
    negotiate_baud
    prepare_payload
    local total=$(( ${#PAR2_FILES[@]} + 1 ))
    send_line "FILES $total"
    read_line 30 && [[ $REPLY_LINE == "FILESACK" ]] \
        || die "Receiver did not accept the file count."
    local pf
    for pf in "${PAR2_FILES[@]}"; do
        transfer_one "$(basename "$pf")" "$(basename "$pf")" par2 0 "$pf"
    done
    transfer_one "$DATA_WIRE" "$OUTNAME" data "$ENC" "$STAGED"
    local msha
    msha=$(printf '%s' "$MANIFEST" | sha256sum | awk '{print $1}')
    send_line "FINAL $msha"
    read_line 60 && [[ $REPLY_LINE == "FINALOK" ]] \
        || die "Receiver's final hash over everything did not match: ${REPLY_LINE#FINALBAD }"
    send_line "END"
    read_line 30 && [[ $REPLY_LINE == "ENDACK" ]]
    info "Done. $total file(s) transferred and verified at $DATA_BAUD baud."
}

run_receiver() {
    mkdir -p "$OUT_DIR" || die "Cannot create output directory $OUT_DIR."
    open_device
    setup_tty "$CONTROL_BAUD"
    info "Waiting for a sender on $DEVICE at $CONTROL_BAUD baud (up to ${WAIT_TIMEOUT}s)..."
    local deadline=$(( $(date +%s) + WAIT_TIMEOUT ))
    local nfiles=0 done_files=0
    PAR2_PCT_PEER=0
    MANIFEST=""
    while :; do
        local left=$(( deadline - $(date +%s) ))
        (( left <= 0 )) && die "Timed out waiting for a sender."
        local chunk=30
        (( chunk > left )) && chunk=$left
        if ! read_line "$chunk"; then
            info "Still waiting for a sender on $DEVICE ($left s left). Start the sender with: $0 -d <device> -r send"
            continue
        fi
        case $REPLY_LINE in
            HELLO\ $PROTOCOL\ *)
                local senc=${REPLY_LINE##* }
                if (( senc != ENC )); then
                    send_line "HELLOACK $ENC"
                    send_line "ABORT encryption-mismatch"
                    die "Encryption mismatch: sender=$senc receiver=$ENC. Rerun both sides with matching -e."
                fi
                send_line "HELLOACK $ENC"
                ;;
            ABORT*)
                die "Sender aborted: ${REPLY_LINE#ABORT }"
                ;;
            KEYCHECK\ *)
                if (( ENC )); then
                    if [[ $(keycheck_hash) == "${REPLY_LINE#KEYCHECK }" ]]; then
                        send_line "KEYOK"
                        info "Encryption keys verified."
                    else
                        send_line "KEYMISMATCH"
                        die "The sender's key does not match this receiver's key."
                    fi
                else
                    send_line "KEYMISMATCH"
                    die "Sender is encrypting but this receiver has no key."
                fi
                ;;
            PROBE\ *)
                handle_probe "$REPLY_LINE"
                ;;
            BAUD\ *)
                DATA_BAUD=${REPLY_LINE#BAUD }
                send_line "BAUDACK $DATA_BAUD"
                info "Agreed data baud rate: $DATA_BAUD"
                ;;
            FILES\ *)
                nfiles=${REPLY_LINE#FILES }
                send_line "FILESACK"
                ;;
            FILE\ *)
                handle_file "$REPLY_LINE"
                done_files=$((done_files + 1))
                ;;
            FINAL\ *)
                local msha
                msha=$(printf '%s' "$MANIFEST" | sha256sum | awk '{print $1}')
                if [[ $msha == "${REPLY_LINE#FINAL }" ]]; then
                    send_line "FINALOK"
                    info "Final hash over all $done_files file(s) verified."
                else
                    send_line "FINALBAD $msha"
                    die "Final hash over everything did not match."
                fi
                ;;
            END)
                send_line "ENDACK"
                info "Done. Received $done_files file(s) at $DATA_BAUD baud."
                return
                ;;
            "")
                if [[ ${GARBAGE_WARNED:-0} == 0 ]]; then
                    GARBAGE_WARNED=1
                    warn "Received unparseable binary input on $DEVICE. Check baud rate and wiring (TX/RX crossed, GND shared), or run both sides with -v."
                fi
                ;;
            *)
                warn "Ignoring unexpected message: $REPLY_LINE"
                warn "Hint: unparseable input usually means a baud-rate or wiring mismatch (TX/RX must be crossed, GND shared), or the peer is not running this script."
                ;;
        esac
    done
}

cleanup() {
    (( FD_OPEN )) && exec 3>&- 3<&- 2>/dev/null
    if [[ -n ${DEVICE:-} && -c ${DEVICE:-} ]]; then
        stty -F "$DEVICE" sane 2>/dev/null
    fi
    [[ -n ${TMPD:-} ]] && rm -rf "$TMPD"
}

main() {
    parse_args "$@"
    check_deps
    TMPD=$(mktemp -d) || die "Cannot create a temp directory."
    PB="$TMPD/pushback.bin"
    make_test_pattern
    [[ -z $DEVICE ]] && choose_device
    [[ -z $ROLE ]] && choose_role
    case $ROLE in
        send | s | tx) ROLE=send ;;
        receive | recv | r | rx) ROLE=receive ;;
        *) die "Role must be 'send' or 'receive' (recv also works)." ;;
    esac
    choose_transfer_options
    if [[ $ROLE == send ]]; then
        [[ -z $SRC_FILE ]] && { [[ -t 0 ]] && read -r -p "File to send: " SRC_FILE || die "Missing file: use -f FILE."; }
        [[ -f $SRC_FILE ]] || die "File not found: $SRC_FILE"
    else
        [[ $OUT_DIR == "." && -t 0 ]] && read -r -p "Output directory [.]: " OUT_DIR
        [[ -z $OUT_DIR ]] && OUT_DIR=.
    fi
    [[ $ENC == 1 && -z $KEY ]] && prompt_key
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $ROLE == send ]]; then
        run_sender
    else
        run_receiver
    fi
}

main "$@"
