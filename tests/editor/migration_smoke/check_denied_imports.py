"""Static proof that the migration smoke binary cannot reach a real launch or Core Audio edge.

Run on the built executable (ctest loopz-webkit-migration-smoke-denials). It checks, with nm:
  1. no forbidden entry point is IMPORTED from a system library: process launch
     (posix_spawn, posix_spawnp, fork, vfork, exec*, popen, system, NSTask) and the hardware
     Core Audio families (AudioObject*, AudioDevice*, AudioHardware*, AudioComponent*,
     AudioOutputUnit*, AudioUnit*). Calls from code linked into the binary can only bind to the
     denials in denied_system_edges.cpp. (System frameworks inside the process are not covered.)
  2. every SMOKE_DENY(name) in denied_system_edges.cpp is DEFINED in the binary;
  3. the production launch/probe factories are defined (by denied_production.mm).
A new launch or hardware import therefore fails this test until it is denied on purpose.
"""

import re
import subprocess
import sys
from pathlib import Path

binary, denied_source = sys.argv[1], Path(sys.argv[2])
FORBIDDEN = re.compile(
    r"^_(posix_spawn|posix_spawnp|fork|vfork|execv|execve|execvp|execl|execle|execlp|popen|system"
    r"|Audio(Object|Device|Hardware|Component|OutputUnit|Unit)\w*)$|^_OBJC_CLASS_\$_NSTask$"
)


def nm(*flags):
    return subprocess.run(
        ["/usr/bin/nm", *flags, binary], check=True, capture_output=True, text=True
    ).stdout.splitlines()


imports = {line.strip() for line in nm("-u")}
leaks = sorted(name for name in imports if FORBIDDEN.match(name))
assert not leaks, f"the smoke binary imports launch/hardware entry points: {leaks}"

defined = set()
for line in nm("-g", "-U"):
    parts = line.split()
    if len(parts) == 3 and parts[1] in ("T", "t"):
        defined.add(parts[2])
denied = re.findall(r"^SMOKE_DENY\((\w+)\)$", denied_source.read_text(), re.M)
assert denied, "no SMOKE_DENY entries found"
missing = [name for name in denied if "_" + name not in defined]
assert not missing, f"denial stubs are not defined in the binary: {missing}"

for needle in (
    "productionMigrationConsentRequest",
    "productionMicrophoneSetup",
    "productionInstallationProbe",
    "productionSessionHost",
    "sessionCommand",
    "makeSessionHost",
):
    found = [name for name in defined if needle in name and name.startswith("__ZN5loopz5macos")]
    assert found, f"the production factory {needle} must be defined (as a denial)"
print(f"PASS: {len(denied)} entry points denied, no launch or hardware imports, factories denied")
