"""Consent argument rejection is capture-free: no valid request is executed."""

import subprocess
import sys

engine = sys.argv[1]
for mode in (
    "--permission-status",
    "--request-microphone",
    "--verify-application-capture",
    "--application-capture-test-source",
):
    for rest in ([mode], ["--tone"], ["--routing-document", "/never-open.json"]):
        result = subprocess.run([engine, mode, *rest], capture_output=True, text=True, timeout=5)
        assert result.returncode == 2, (mode, rest, result)
        assert not result.stdout, result.stdout
        assert "Consent commands require exactly one mode" in result.stderr, result.stderr
# An internal source with /dev/null stdin cannot prepare an audio unit.
result = subprocess.run(
    [engine, "--application-capture-test-source"],
    stdin=subprocess.DEVNULL,
    capture_output=True,
    text=True,
    timeout=5,
)
assert result.returncode == 2 and not result.stdout, result
print("Consent modes reject conflicting arguments before IO; unarmed source is silent")
