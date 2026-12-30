#!/usr/bin/env python3
"""Virtual null-modem bridge between two PTYs for testing tty-file-transfer.sh.

Prints the two slave device names (one per line), then pumps bytes between
them in both directions. Optional corruption of the sender->receiver stream
simulates line errors.
"""
import argparse
import os
import pty
import sys
import threading
import time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--corrupt-after", type=int, default=0,
                    help="flip bits in a window of the sender->receiver stream")
    ap.add_argument("--corrupt-len", type=int, default=0)
    ap.add_argument("--drop-after", type=int, default=0,
                    help="drop a window of the sender->receiver stream")
    ap.add_argument("--drop-len", type=int, default=0)
    ap.add_argument("--rate", type=int, default=80000,
                    help="max bytes/sec per direction, emulating a fast serial line")
    args = ap.parse_args()

    m1, s1 = pty.openpty()
    m2, s2 = pty.openpty()

    state = {"count": 0}
    lock = threading.Lock()

    def mangle(d):
        with lock:
            start = state["count"]
            state["count"] += len(d)
        end = start + len(d)
        b = bytearray(d)
        if args.corrupt_after and not (end <= args.corrupt_after
                                       or start >= args.corrupt_after + args.corrupt_len):
            for i in range(len(b)):
                pos = start + i
                if args.corrupt_after <= pos < args.corrupt_after + args.corrupt_len:
                    b[i] ^= 0xFF
        if args.drop_after and not (end <= args.drop_after
                                    or start >= args.drop_after + args.drop_len):
            keep = bytearray()
            for i in range(len(b)):
                pos = start + i
                if not (args.drop_after <= pos < args.drop_after + args.drop_len):
                    keep.append(b[i])
            b = keep
        return bytes(b)

    def write_all(fd, data):
        while data:
            n = os.write(fd, data)
            data = data[n:]

    def pump(src, dst, do_mangle):
        try:
            while True:
                d = os.read(src, 4096)
                if not d:
                    break
                if do_mangle:
                    d = mangle(d)
                if d:
                    write_all(dst, d)
                    time.sleep(len(d) / args.rate)
        except OSError:
            pass

    threading.Thread(target=pump, args=(m1, m2, True), daemon=True).start()
    threading.Thread(target=pump, args=(m2, m1, False), daemon=True).start()

    print(os.ttyname(s1), flush=True)
    print(os.ttyname(s2), flush=True)
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
