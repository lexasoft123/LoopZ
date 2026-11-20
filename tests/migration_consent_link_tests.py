#!/usr/bin/env python3
"""Gate-on acceptance guard: the shipped editor must not resolve WP5 to a stub."""
import argparse
import subprocess


def permitted(symbols, gate_on, allow_stub):
    if not gate_on:
        return True
    matches = [
        line
        for line in symbols.splitlines()
        if line.strip().endswith("productionMigrationConsentRequestEv")
        and "(undefined)" not in line
    ]
    strong = len(matches) == 1 and "weak" not in matches[0]
    return strong or (allow_stub and len(matches) == 1 and "weak" in matches[0])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("--migration-enabled", choices=("ON", "OFF"), required=True)
    parser.add_argument("--allow-stub", choices=("ON", "OFF"), default="OFF")
    args = parser.parse_args()
    weak = "(__TEXT,__text) weak external __ZN5loopz5macos33productionMigrationConsentRequestEv"
    strong = weak.replace("weak ", "")
    assert not permitted(weak, True, False)
    assert permitted(strong, True, False)
    assert not permitted("", True, False)
    assert not permitted("", True, True)
    assert permitted(strong + chr(10) + weak + "ENKlambda", True, False)
    assert permitted(weak, True, True)
    assert permitted(weak, False, False)
    symbols = subprocess.check_output(["/usr/bin/nm", "-m", args.binary], text=True)
    gate_on, allow_stub = args.migration_enabled == "ON", args.allow_stub == "ON"
    if not permitted(symbols, gate_on, allow_stub):
        raise SystemExit(
            "Gate-ON editor links the weak/missing WP5 consent stub; merge WP5 or explicitly set LOOPZ_ALLOW_MIGRATION_CONSENT_STUB=ON for isolated development"
        )
    if gate_on and allow_stub:
        print("EXPLICIT DEVELOPMENT EXCEPTION: LOOPZ_ALLOW_MIGRATION_CONSENT_STUB=ON")
    else:
        print("PASS: consent linkage gate policy")


if __name__ == "__main__":
    main()
