"""Opt-in, capture-free consent mutation audit; always restores source bytes.

Run after the normal build/tests, with no concurrent rebuild of this worktree:
  python3 tests/platform/macos/consent_mutation_tests.py --build build/release
The audit executes only native consent and anonymous runtime fixtures (synthetic audio in memory).
It never runs the real application-capture command, even for parser mutations.
"""

import argparse
import hashlib
import difflib
import shutil
import time
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[3]
PROBE = "native/platform/macos/application_capture_permission.mm"
SPAWN = "native/platform/macos/desktop/session_process.cpp"
SETUP = "native/platform/macos/desktop/microphone_setup.mm"
LIVE = "native/platform/macos/editor/runtime_operations.mm"
MUTATIONS = [
    (
        "live_session_claims_authorization_without_proof",
        LIVE,
        "@(permissionName(liveApplicationCapturePermission()))",
        '@"authorized"',
    ),
    (
        "cached_status_ignores_consent_change",
        LIVE,
        "token && token == cache->token && microphone == cache->microphone &&\n                        application == cache->application",
        "token && token == cache->token",
    ),
    (
        "denied_reported_authorized",
        PROBE,
        "return ApplicationCapturePermission::Denied;",
        "return ApplicationCapturePermission::Authorized;",
    ),
    (
        "unknown_signal_reported_authorized",
        PROBE,
        "e.tapStarted && e.sourceStarted && e.knownSignal",
        "e.tapStarted && e.sourceStarted",
    ),
    (
        "source_started_after_failed_tap",
        PROBE,
        "if (evidence.tapStarted)\n        evidence.sourceStarted = probe.startSource();",
        "if (true)\n        evidence.sourceStarted = probe.startSource();",
    ),
    (
        "conflicting_consent_modes_accepted",
        PROBE,
        "if (argc != 2)",
        "if (argc < 2)",
    ),
    (
        "spawn_responsibility_inherited",
        SPAWN,
        "disclaim(&attributes, true)",
        "disclaim(&attributes, false)",
    ),
    (
        "sealed_target_pin_accepts_legacy",
        SETUP,
        '"identifier \\"" LOOPZ_ID_TARGET_BUNDLES_ENGINE',
        '"identifier \\"" LOOPZ_ID_CURRENT_BUNDLES_ENGINE',
    ),
]


# Each malformed response has valid launch metadata and otherwise-valid
# semantics, so its corresponding guard mutation reaches a distinct assertion.
MUTATIONS += [
    (
        "decoder_status_evidence_disagreement",
        SETUP,
        'if (![value[@"applicationCapture"] isEqual:status] ||\n            response.exitCode',
        "if (response.exitCode",
    ),
    (
        "decoder_numeric_boolean",
        SETUP,
        'for (NSString* name in @[ @"tapStarted", @"sourceStarted", @"knownSignal", @"denied" ])\n            if (![value[name] isKindOfClass:NSNumber.class] ||\n                CFGetTypeID((__bridge CFTypeRef)value[name]) != CFBooleanGetTypeID())',
        'for (NSString* name in @[ @"tapStarted", @"sourceStarted", @"knownSignal", @"denied" ])\n            if (![value[name] isKindOfClass:NSNumber.class])',
    ),
    (
        "decoder_extra_field",
        SETUP,
        "[value count] != 7 ||",
        "",
    ),
    (
        "decoder_boolean_version",
        SETUP,
        '            CFGetTypeID((__bridge CFTypeRef)value[@"version"]) == CFBooleanGetTypeID() ||\n',
        "",
    ),
    (
        "decoder_exit_code_disagreement",
        SETUP,
        '            response.exitCode != ([status isEqual:@"authorized"] ? 0 : 1) ||\n',
        "",
    ),
    (
        "decoder_unknown_kind",
        SETUP,
        'throw std::invalid_argument("Unknown migration consent kind.");',
        "return @{};",
    ),
    (
        "decoder_empty_response_defaults",
        SETUP,
        '} else if ([kind isEqual:@"applicationCapture"]) {\n',
        '} else if ([kind isEqual:@"applicationCapture"]) {\n        if (response.output == "{}") return @{};\n',
    ),
]


EXPECTED = {
    "decoder_status_evidence_disagreement": "Consent fixture failed: status-evidence disagreement",
    "decoder_numeric_boolean": "Consent fixture failed: numeric boolean",
    "decoder_extra_field": "Consent fixture failed: extra field",
    "decoder_boolean_version": "Consent fixture failed: boolean version",
    "decoder_exit_code_disagreement": "Consent fixture failed: exit-code disagreement",
    "decoder_unknown_kind": "Consent fixture failed: unknown kind",
    "decoder_empty_response_defaults": "Consent fixture failed: empty response",
    "live_session_claims_authorization_without_proof": 'before[@"runtime"][@"permissions"][@"applicationCapture"]',
    "cached_status_ignores_consent_change": 'isEqual:@"authorized"',
    "denied_reported_authorized": "applicationCapturePermission({true, true, true, true}) == Permission::Denied",
    "unknown_signal_reported_authorized": "applicationCapturePermission(evidence) ==",
    "source_started_after_failed_tap": "order ==",
    "conflicting_consent_modes_accepted": "consentCommand(3, argv) == ConsentCommand::Invalid",
    "spawn_responsibility_inherited": "childPid > 0 && childPid == responsiblePid",
    "sealed_target_pin_accepts_legacy": 'identifier \\"io.s-dev.loopz.engine\\" and anchor apple generic',
}


def run(arguments, log, timeout=180):
    with log.open("w") as stream:
        return subprocess.run(
            arguments,
            cwd=ROOT,
            stdout=stream,
            stderr=subprocess.STDOUT,
            timeout=timeout,
            check=False,
        ).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=Path("artifacts/wp5-mutations"))
    args = parser.parse_args()
    build = (ROOT / args.build).resolve()
    output = (ROOT / args.output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    original = {name: (ROOT / name).read_bytes() for _, name, _, _ in MUTATIONS}
    results = []
    restored = False
    report = {}
    try:
        for name, file, before, after in MUTATIONS:
            source = original[file].decode()
            assert source.count(before) == 1, (name, before, source.count(before))
            try:
                # macOS make can compare mtimes at one-second granularity.
                # Rewrite every restored input after the prior object timestamp;
                # otherwise a different mutant may execute stale object code.
                time.sleep(1.1)
                for restored_file, data in original.items():
                    (ROOT / restored_file).write_bytes(data)
                mutated = source.replace(before, after)
                (ROOT / file).write_text(mutated)
                (output / f"{name}.patch").write_text(
                    "".join(
                        difflib.unified_diff(
                            source.splitlines(True),
                            mutated.splitlines(True),
                            fromfile=file,
                            tofile=file,
                        )
                    )
                )
                target = (
                    "loopz-editor-service-tests" if file == LIVE else "loopz-microphone-setup-tests"
                )
                compiled = run(
                    [
                        "cmake",
                        "--build",
                        str(build),
                        "--target",
                        target,
                        "--parallel",
                        "4",
                    ],
                    output / f"{name}-build.log",
                )
                assert compiled == 0, (name, "did not compile")
                build_log = (output / f"{name}-build.log").read_text()
                assert any(
                    "Building " in line and f"{Path(file).name}.o" in line
                    for line in build_log.splitlines()
                ), (name, "mutated input was not recompiled")
                shutil.copy2(build / target, output / f"{name}-fixture")
                result = run([str(build / target)], output / f"{name}-test.log", 20)
                assert result != 0, (name, "mutation survived")
                # Require an intended fixture assertion, never count an unknown
                # crash, launch timeout, compile error or privacy prompt as proof.
                failure = (output / f"{name}-test.log").read_text()
                assert "Assertion failed:" in failure and EXPECTED[name] in failure, (name, failure)
                results.append(
                    {
                        "mutation": name,
                        "compiled": True,
                        "input_recompiled": True,
                        "exit": result,
                        "expected_assertion": EXPECTED[name],
                        "detected": True,
                        "fixture_sha256": hashlib.sha256((build / target).read_bytes()).hexdigest(),
                    }
                )
            finally:
                (ROOT / file).write_bytes(original[file])
        restored = all((ROOT / file).read_bytes() == data for file, data in original.items())
        assert restored
    finally:
        time.sleep(1.1)
        for file, data in original.items():
            (ROOT / file).write_bytes(data)
        restored = all((ROOT / file).read_bytes() == data for file, data in original.items())
        rebuilt = run(
            [
                "cmake",
                "--build",
                str(build),
                "--target",
                "loopz-microphone-setup-tests",
                "loopz-editor-service-tests",
                "--parallel",
                "4",
            ],
            output / "restored-build.log",
        )
        baseline = (
            run([str(build / "loopz-microphone-setup-tests")], output / "restored-test.log", 20)
            if rebuilt == 0
            else None
        )
        live_baseline = (
            run([str(build / "loopz-editor-service-tests")], output / "restored-live-test.log", 30)
            if rebuilt == 0
            else None
        )
        report.update(
            restored_live_test_exit=live_baseline,
            source_restored=restored,
            restored_build_exit=rebuilt,
            restored_test_exit=baseline,
            source_sha256={
                file: hashlib.sha256(data).hexdigest() for file, data in original.items()
            },
            mutations=results,
        )
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    assert rebuilt == baseline == live_baseline == 0
    print(
        f"Detected {len(results)}/{len(MUTATIONS)} mutations; restored sources and baseline passed"
    )


if __name__ == "__main__":
    main()
