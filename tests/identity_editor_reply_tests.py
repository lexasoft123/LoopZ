#!/usr/bin/env python3
"""Compare checked-in editor reply snapshots with real helper fixture results."""
import argparse
import json
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument("helper")
parser.add_argument("snapshots", type=Path)
parser.add_argument("--write", action="store_true")
args = parser.parse_args()
result = subprocess.run(
    [args.helper, "--identity-editor-replies"],
    capture_output=True,
    text=True,
    check=True,
    timeout=45,
)
actual = json.loads(result.stdout)
assert actual["account-finish-success"]["accountDataMigrated"] is True
assert "identityMigrated" not in actual["account-finish-success"]
assert actual["account-waiver-required"]["consentWaiverRequired"] is True
if args.write:
    args.snapshots.parent.mkdir(parents=True, exist_ok=True)
    args.snapshots.write_text(json.dumps(actual, indent=2, sort_keys=True) + "\n")
else:
    expected = json.loads(args.snapshots.read_text())
    assert (
        actual == expected
    ), "Helper wire reply snapshots changed; regenerate from the target fixture"
print("PASS: actual helper migrate/account-finish/idempotent/deferred/status wire replies")
