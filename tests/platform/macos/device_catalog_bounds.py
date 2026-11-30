"""Invalid observer requests fail before any native device lookup or IO."""

import sys as _fixture_sys
from pathlib import Path as _FixturePath

_fixture_sys.path.insert(0, str(_FixturePath(__file__).resolve().parents[3] / "scripts"))
import loopz_identities as fixture_ids

import subprocess
import sys

prefix = f"{fixture_ids.LEGACY_PREFIX_PREFIX}device."
for arguments in (
    [],
    ["default"],
    [prefix + "x" * 129],
    [prefix + "same"] * 2,
    [prefix + str(index) for index in range(17)],
):
    result = subprocess.run([sys.argv[1], *arguments], capture_output=True, text=True, timeout=5)
    assert result.returncode == 2 and not result.stdout, (arguments, result)
print("Observer request bounds passed before native queries")
