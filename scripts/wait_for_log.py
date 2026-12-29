#!/usr/bin/env python3
"""Wait for a literal marker in a fresh local build or test log."""
import argparse
import math
import os
from pathlib import Path
import stat
import time


def wait_for_log(path, marker, timeout):
    """Read existing and newly appended bytes, keeping enough for a split marker."""
    deadline = time.monotonic() + timeout
    offset, identity, suffix = 0, None, b""
    while True:
        try:
            with open(path, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NONBLOCK)) as log:
                info = os.fstat(log.fileno())
                if not stat.S_ISREG(info.st_mode):
                    raise ValueError("Expected a regular log file")
                if identity != (info.st_dev, info.st_ino) or info.st_size < offset:
                    identity = info.st_dev, info.st_ino
                    offset, suffix = 0, b""
                log.seek(offset)
                while chunk := log.read(65536):
                    data = suffix + chunk
                    if marker in data:
                        return True
                    offset += len(chunk)
                    suffix = data[-(len(marker) - 1):] if len(marker) > 1 else b""
                    if time.monotonic() >= deadline:
                        return False
        except FileNotFoundError:
            pass
        left = deadline - time.monotonic()
        if left <= 0:
            return False
        time.sleep(min(0.1, left))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("marker", help="Exact text, including any punctuation")
    parser.add_argument("--timeout", type=float, default=300, help="Seconds to wait (default 300)")
    args = parser.parse_args()
    if not args.marker or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("Provide a nonempty marker and a finite positive timeout")
    try:
        if wait_for_log(args.log, args.marker.encode(), args.timeout):
            return
    except (OSError, ValueError) as error:
        parser.error(str(error))
    raise SystemExit(f"Timed out waiting for marker in {args.log}")


if __name__ == "__main__":
    main()
