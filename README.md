# TTY-file

Reliable file transfer between two machines over a serial TTY
(`/dev/ttyUSB*`, `/dev/ttyACM*`, ...), designed to also work over
**half-duplex** links.

## Features

- **Interactive device and role selection** – lists all serial devices,
  choose send or receive.
- **Adaptive baud-rate negotiation** – both sides agree on the timing of the
  session, then the sender probes candidate speeds by sending a fixed
  256-byte test pattern (never random, always identical). All control and
  negotiation traffic always runs at **600 baud**. If a pattern arrives
  intact the baud goes up, if it arrives damaged it goes down again
  (exponential climb + binary search over the ladder). The ceiling is
  **921600 baud**.
- **Optional par2 error correction** – the sender picks a redundancy
  percentage (0 = disabled). Recovery files are transferred ahead of the
  payload so the receiver can repair damage locally instead of
  re-transferring.
- **Optional encryption** – AES-256-CBC (openssl, PBKDF2). Both sides agree
  on a shared key; the key itself is never sent over the wire, both sides
  only prove they hold the same key via a hash check.
- **End-to-end verification with binary-search repair** – when the transfer
  finishes, the receiver reports the hash of everything. On mismatch both
  sides recursively compare hashes of halves until the damaged part is
  narrowed down to ~256 bytes, and only that part is re-sent.
- **Half-duplex safe** – the protocol is strictly turn-based: one side
  transmits while the other listens, with turnaround pauses around every
  direction change. There are no simultaneous transmissions.

## Requirements

- bash 4+, GNU coreutils (`stty`, `dd`, `sha256sum`, `timeout`, `stat`, `tr`,
  `head`, `tail`, `od`), `awk`
- optional: `openssl` (for encryption), `par2` (for error correction)

## Usage

Interactive (recommended for the first run, on both machines):

```console
$ ./tty-file-transfer.sh
```

Non-interactive:

```console
# sender
$ ./tty-file-transfer.sh -d /dev/ttyUSB0 -r send -f backup.tar.gz -e -k s3cret -p 10

# receiver
$ ./tty-file-transfer.sh -d /dev/ttyUSB0 -r receive -o /tmp/incoming -e -k s3cret
```

Options:

| Option | Meaning |
| ------ | ------- |
| `-d DEVICE` | Serial device (interactive menu if omitted) |
| `-r ROLE` | `send` or `receive` |
| `-f FILE` | File to send (sender) |
| `-o DIR` | Output directory (receiver, default `.`) |
| `-e` | Encrypt the transfer (both sides must agree) |
| `-k KEY` | Shared key; falls back to `$TTYXFER_KEY`, then to a prompt |
| `-p PCT` | par2 redundancy percent, `0` disables (sender only) |
| `-b BAUD` | Skip probing and force a baud rate |
| `-B BAUD` | Upper limit for probing (default 921600) |
| `-w SECONDS` | How long the receiver waits for a sender (default 3600) |

## How it works

All protocol messages are plain ASCII lines terminated by `\n`. Every line
read is performed with `dd` (never with bash's `read`, which over-reads into
an internal buffer and would desynchronize the stream), and any bytes that
run past a line terminator are kept in a pushback buffer so line reads and
raw binary reads share the stream safely.

1. `HELLO` / `HELLOACK` – both sides agree on protocol version and whether
   encryption is used (600 baud).
2. `KEYCHECK` – hash-based proof that both sides hold the same key.
3. `PROBE <baud>` – the sender proposes a speed, then sends the fixed
   256-byte test pattern at that speed. Both sides fall back to 600 baud and
   compare hashes (`PROBEOK` / `PROBEFAIL`). The ladder is climbed
   (300 → 600 → 1200 → ... → 921600) until a probe fails, then binary
   searched between the last good and first bad speed.
4. `BAUD` / `FILES` – the agreed data baud and the number of files.
5. `FILE <size> <sha256> <enc> <par2%> <kind> <wire-name> <output-name>` –
   header per file, followed by a pure one-way raw byte stream at the data
   baud. The receiver knows the exact size in advance, so no per-chunk
   handshake is needed.
6. Verification – the receiver compares the SHA-256 of everything received.
   On mismatch it first tries a local `par2 repair` (if par2 was used), then
   falls back to the binary search: hash halves recursively, narrow down to
   ≤ 256 bytes, `RESEND <offset> <len>`, patch the file, re-hash.
7. `FINAL` – hash over the manifest of all files as a last cross-check,
   then `END`.

### Notes for Android / Termux

Running the sender on a phone (Termux, USB-OTG serial adapter) works, but:

- **USB devices can vanish mid-session** (`I/O error` / `device disappeared`).
  Android suspends USB ports aggressively: disable battery optimization for
  Termux, run `termux-wake-lock`, and keep the screen on during transfers.
- Baud-rate switching on the phone's adapter can glitch once; the probing
  retries each failed probe once before falling back to a lower speed.
- At low negotiated speeds (600/1200 baud ≈ 60–120 bytes/s) large files take
  hours; the script prints a warning when it settles that low. If you know
  a working speed, skip probing with `-b <baud>`.

## Failure modes

- **Bit corruption** (the normal serial failure): repaired by par2 or the
  binary-search resend.
- **Lost bytes** (stream shift, e.g. buffer overrun): cannot be repaired by
  hash comparison (everything after the gap is shifted). The receiver
  detects the stall, aborts cleanly and recommends a lower baud rate.

## Testing

`test/pty_bridge.py` creates a virtual null-modem between two PTYs
(optionally corrupting or dropping a byte window to simulate line errors),
and `test/run_test.sh` runs a full transfer over it:

```console
$ test/run_test.sh plain -b 115200
$ test/run_test.sh corrupt -b 115200 --corrupt-after 50000 --corrupt-len 600
```

`test/mockbin/par2` is a stand-in for the real `par2` binary so the par2
create/repair paths can be exercised on machines where par2 is not
installed:

```console
$ PATH="$PWD/test/mockbin:$PATH" test/run_test.sh par2 -b 115200 -p 10 \
    --corrupt-after 250000 --corrupt-len 600
```

## Status

Working and covered by the PTY tests: probing, transfer, encryption,
corruption repair (binary-search resend), par2 create/repair (against the
mock), drop detection with clean abort. Untested against real hardware.
