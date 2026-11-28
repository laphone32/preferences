"""Convert `sbx ls --format json` (stdin) to TSV lines: name, status, host, guest.

Mount entries look like "HOST[:GUEST][:ro|rw]"; a bare HOST is mounted at the same path.
A sandbox without mounts still gets one line (empty host/guest) so its status is known.
"""

import json
import sys


def sandboxes(data):
    if isinstance(data, list):
        return data
    if isinstance(data, dict):
        for value in data.values():
            if isinstance(value, list):
                return value
    return []


def parse_mount(spec):
    parts = spec.split(":")
    if len(parts) > 1 and parts[-1] in ("ro", "rw"):
        parts.pop()
    host = parts[0]
    guest = parts[1] if len(parts) > 1 and parts[1] else host
    return host, guest


def main():
    data = json.load(sys.stdin)
    for sb in sandboxes(data):
        if not isinstance(sb, dict) or not sb.get("name"):
            continue
        name, status = sb["name"], str(sb.get("status", ""))
        mounts = [m for m in sb.get("mounts") or [] if isinstance(m, str) and m]
        if not mounts:
            print(f"{name}\t{status}\t\t")
        for spec in mounts:
            host, guest = parse_mount(spec)
            print(f"{name}\t{status}\t{host}\t{guest}")


if __name__ == "__main__":
    main()
