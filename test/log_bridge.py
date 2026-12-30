#!/usr/bin/env python3
"""Logging null-modem bridge between two PTYs for tty-file-transfer.sh.

Like pty_bridge.py, but records every chunk that enters either "serial
port" with a timestamp into two log files, so you can see exactly what
each side sent and received. Chunks are logged as a short hex+ASCII
preview; bulk data is truncated in the log.

Prints the two slave device names (one per line), then pumps bytes
between them in both directions.
"""
import argparse
import os
import pty
import sys
import threading
import time


def preview(d, limit=48):
    if len(d) > limit:
        cut = d[:limit]
        more = " ...(+%d bytes)" % (len(d) - limit)
    else:
        cut, more = d, ""
    hx = " ".join("%02x" % b for b in cut)
    txt = "".join(chr(b) if 32 <= b < 127 else "." for b in cut)
    return "%s%s | %s" % (hx, more, txt)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rate", type=int, default=80000,
                    help="max bytes/sec per direction, emulating a serial line")
    ap.add_argument("--log-a", help="log file for bytes entering port A")
    ap.add_argument("--log-b", help="log file for bytes entering port B")
    ap.add_argument("--inject-a", default="",
                    help="bytes to push into port A shortly after start (stale-sender emulation), e.g. $'garbage\\n'")
    ap.add_argument("--inject-b", default="",
                    help="bytes to push into port B shortly after start")
    ap.add_argument("--inject-delay", type=float, default=1.0)
    args = ap.parse_args()

    m1, s1 = pty.openpty()
    m2, s2 = pty.openpty()

    logs = {}
    if args.log_a:
        logs[m1] = open(args.log_a, "a", buffering=1)
    if args.log_b:
        logs[m2] = open(args.log_b, "a", buffering=1)
    lock = threading.Lock()

    def write_all(fd, data):
        while data:
            n = os.write(fd, data)
            data = data[n:]

    def pump(src, dst):
        log = logs.get(src)
        try:
            while True:
                d = os.read(src, 4096)
                if not d:
                    break
                if log:
                    with lock:
                        log.write("%010.3f  %5d B  %s\n"
                                  % (time.monotonic(), len(d), preview(d)))
                write_all(dst, d)
                time.sleep(len(d) / args.rate)
        except OSError:
            pass

    threading.Thread(target=pump, args=(m1, m2), daemon=True).start()
    threading.Thread(target=pump, args=(m2, m1), daemon=True).start()

    print(os.ttyname(s1), flush=True)
    print(os.ttyname(s2), flush=True)

    if args.inject_a or args.inject_b:
        def inject():
            time.sleep(args.inject_delay)
            for target, payload in ((m1, args.inject_a), (m2, args.inject_b)):
                if not payload:
                    continue
                write_all(target, payload.encode())
                with lock:
                    log = logs.get(target)
                    if log:
                        log.write("%010.3f  INJECT  %s\n"
                                  % (time.monotonic(), preview(payload.encode())))
        threading.Thread(target=inject, daemon=True).start()

    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
