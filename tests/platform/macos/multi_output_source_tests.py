"""The dual-output fixture rejects invalid requests before acquiring IO."""

import sys as _fixture_sys
from pathlib import Path as _FixturePath

_fixture_sys.path.insert(0, str(_FixturePath(__file__).resolve().parents[3] / "scripts"))
import loopz_identities as fixture_ids

import subprocess
import sys

base = [
    "--device-a",
    f"{fixture_ids.LEGACY_PREFIX_PREFIX}device.missing-a",
    "--device-b",
    f"{fixture_ids.LEGACY_PREFIX_PREFIX}device.missing-b",
]
for arguments in [
    [],
    ["--device-a", "default", "--device-b", "default"],
    ["--device-a", "BuiltInSpeakerDevice", "--device-b", "BuiltInMicrophoneDevice"],
    [*base, "--seconds", "0"],
    [*base, "--seconds", "2"],
    [*base, "--seconds", "86401"],
    [*base, "--seconds", "nan"],
    [*base, "--signal", "unknown"],
    [*base, "--signal", "marker"],
    [*base, "--seconds", "999999999999999999999999"],
    [*base, "--auto-start-b-ms", "30001"],
    [*base, "--buffer-frames", "0"],
    [*base, "--buffer-frames", "16"],
    [*base, "--buffer-frames", "96"],
    [*base, "--buffer-frames", "4096"],
    [*base, "--buffer-b-frames", "0"],
    [*base, "--buffer-b-frames", "96"],
    [*base, "--buffer-b-frames", "999999999999999999999"],
    [*base, "--device-b"],
    base,
]:
    result = subprocess.run(
        [sys.argv[1], "--multi-output-source", *arguments],
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert result.returncode == 2, (arguments, result.returncode, result.stderr)
    assert not result.stdout, (arguments, result.stdout)
print("Multi-output fixture bounds and virtual-only guard passed without IO")
