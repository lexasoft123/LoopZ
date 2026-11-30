#!/usr/bin/env python3
"""Fail if a configured packaging plist kept an unsubstituted identity or an empty string."""
import re
import sys
from pathlib import Path


# The driver template deliberately ships no icon file.
ALLOWED_EMPTY_KEYS = {"CFBundleIconFile"}


def problems(directory):
    found = []
    plists = sorted(Path(directory).glob("*.plist"))
    if not plists:
        found.append(f"{directory}: no configured plists found")
    for path in plists:
        text = path.read_text()
        if "@LOOPZ_ID_" in text:
            found.append(f"{path.name}: unsubstituted @LOOPZ_ID_ placeholder")
        for match in re.finditer(
            r"(?:<key>([^<]*)</key>\s*)?(?:<string>\s*</string>|<string\s*/>)", text
        ):
            if match.group(1) not in ALLOWED_EMPTY_KEYS:
                found.append(f"{path.name}: empty <string> for key {match.group(1)!r}")
    return found


def main(argv):
    if len(argv) != 2:
        print("usage: check_configured_plists.py <configured-packaging-dir>", file=sys.stderr)
        return 2
    found = problems(argv[1])
    for line in found:
        print(line, file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
