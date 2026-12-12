#!/usr/bin/env python3
"""Counts marker strings in a raw disk image, the way a forensic examiner
would search unallocated space.

File names are stored differently per file system: UTF-8 (APFS), UTF-16
big-endian (HFS+), UTF-16 little-endian (exFAT, FAT long names), and an
upper-case 8.3 short name (FAT). Each marker is searched in every encoding.

Usage: forensic_scan.py IMAGE '{"content": "...", "name": "...", "decoy": "..."}'
Prints a JSON object with a count per marker.
"""
import json
import sys


def patterns(key, marker):
    found = [marker.encode("utf-8"), marker.encode("utf-16-le"), marker.encode("utf-16-be")]
    if key.startswith("name"):
        # FAT short (8.3) names keep the first 6 characters, upper-cased.
        found.append(marker[:6].upper().encode("ascii"))
    return found


def main():
    image, markers = sys.argv[1], json.loads(sys.argv[2])
    with open(image, "rb") as handle:
        data = handle.read()
    counts = {key: sum(data.count(p) for p in patterns(key, marker)) for key, marker in markers.items()}
    print(json.dumps(counts))


if __name__ == "__main__":
    main()
