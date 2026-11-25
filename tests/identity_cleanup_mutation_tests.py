#!/usr/bin/env python3
"""Opt-in WP4c behavioral mutations; restores exact source bytes in finally.

Run alone: this temporarily edits the task-owned identity/recovery sources.
All executable checks use private fixtures, never installed jobs/audio devices.

STALE ANCHORS (2026-11): the helper rework that added persistent catalog readiness,
boot-keyed failure/deferral records and the signal-admission gate rewrote code that
several mutations here anchor on. The generator aborts with an AssertionError at the
first anchor that no longer matches (the 'finish_reloads_twice' anchor was re-pointed;
a later 'audioReloaded' anchor still needs it). Re-anchor each mutation to the current
source before relying on this audit; it is not part of CTest or CI.
"""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess


def replace_once(source, before, after):
    assert source.count(before) == 1, before
    return source.replace(before, after, 1)


def mutations(source):
    yield "session_stop_not_durable", replace_once(
        source,
        'step("identity-user-stopping");',
        "/* omit durable pre-bootout intent */",
    )
    yield "bad_session_strands_brokers", replace_once(
        source,
        "const auto restoreOldJobs = [&] {",
        """const auto restoreOldJobs = [&] {
        require(!oldJob || [plist(session.job) isEqual:oldJob], "session mismatch before brokers");""",
    )
    yield "default_timeout_repeats_rollback", replace_once(
        source,
        """} catch (const std::exception&) {
        return false;
    }
}
void retryIdentityDefaults""",
        """} catch (const std::exception&) {
        throw;
    }
}
void retryIdentityDefaults""",
    )
    yield "finish_reloads_twice", replace_once(
        source,
        'const bool freshReload = ![pending[@"audioReloaded"] isEqual:@YES];',
        "const bool freshReload = true;",
    )
    yield "reload_bound_to_initiating_account", replace_once(
        source,
        "// This restores machine-wide bytes and defaults, not account state.",
        """require([pending[@"uid"] isEqual:@(session.uid)], "wrong recovery account");
        // This restores machine-wide bytes and defaults, not account state.""",
    )
    yield "location_rollback_demands_legacy_payload", replace_once(
        source,
        "AudioInstallTransaction transaction(support, plan);",
        """require(fs::exists(payload / "legacy-repair-payload"), "missing legacy payload");
    AudioInstallTransaction transaction(support, plan);""",
    )
    yield "location_context_loses_loaded_intent", replace_once(
        source,
        'checkpoint("identity-location-files-recovered");',
        """fs::remove(context);
    checkpoint("identity-location-files-recovered");""",
    )
    yield "legacy_setup_job_not_retired", replace_once(
        source,
        'const auto label = std::string("system/") + LOOPZ_ID_LEGACY_SETUP;',
        """return;
    const auto label = std::string("system/") + LOOPZ_ID_LEGACY_SETUP;""",
    )
    yield "stale_machine_files_never_removed", replace_once(
        source,
        "void cleanIdentityMachineRemnants() {",
        "void cleanIdentityMachineRemnants() { return;",
    )
    yield "missing_plist_hides_loaded_broker", replace_once(
        source,
        "identityMachineRecordValid(plist(receipt)) && identityLegacyBrokersAbsent()",
        "identityMachineRecordValid(plist(receipt)) && (true || identityLegacyBrokersAbsent())",
    )

    yield "location_user_job_requires_root", replace_once(
        source,
        "entry.target == session.job || entry.target == legacy,\n                               session.uid",
        "entry.target == legacy,\n                               session.uid",
    )
    yield "location_failure_leaves_broker_stopped", replace_once(
        source,
        "restoreIdentityLocationBroker();",
        "/* omit independent broker restoration on failure */",
    )
    yield "cleanup_without_verified_receipt", replace_once(
        source,
        'require(identityMachineRecordShapeValid(proof), "Invalid machine identity receipt.");',
        'require(true, "Invalid machine identity receipt.");',
    )
    yield "default_retry_waits_fifteen_seconds", replace_once(
        source,
        "const auto budget = afterActivation ? 15s : 0s;",
        "const auto budget = afterActivation ? 15s : 15s;",
    )
    yield "default_retry_ignores_user_choice", replace_once(
        source,
        "if (![current[key] isEqual:before[key]] &&",
        "if (false && ![current[key] isEqual:before[key]] &&",
    )
    yield "default_debt_never_expires", replace_once(
        source,
        "constexpr NSTimeInterval defaultsRetention = 7 * 24 * 60 * 60;",
        "constexpr NSTimeInterval defaultsRetention = 7000 * 24 * 60 * 60;",
    )
    yield "default_debt_renewal_extends_expiry", replace_once(
        source,
        'if (!pending[@"committedAt"] && fs::exists(support / "identity-machine-receipt.plist")) {',
        'if (fs::exists(support / "identity-machine-receipt.plist")) {',
    )
    yield "corrupt_default_marker_blocks_maintenance", replace_once(
        source,
        "identityDefaultsQuarantined = true;\n        return nil;",
        "identityDefaultsQuarantined = true;\n        throw;",
    )
    yield "default_retry_repeats_within_request", replace_once(
        source,
        "if (!afterActivation && identityDefaultsAttempted)",
        "if (false && !afterActivation && identityDefaultsAttempted)",
    )
    yield "cleanup_consumes_unverified_activation", replace_once(
        source,
        "if (activationVerified) {",
        "if (activationVerified || true) {",
    )
    yield "untrusted_cleanup_becomes_fatal", replace_once(
        source,
        "identityMachineCleanupPending = true;",
        "throw;",
    )
    yield "broker_rescue_loses_journal_retry", replace_once(
        source,
        'if (![journal[@"phase"] isEqual:@"committed"] && !fs::exists(backup) &&',
        'if (false && ![journal[@"phase"] isEqual:@"committed"] && !fs::exists(backup) &&',
    )
    yield "missing_default_device_blocks_recovery", replace_once(
        source,
        "require([catalog[key] isKindOfClass:NSString.class],",
        "require([catalog[key] isKindOfClass:NSString.class] && [catalog[key] length],",
    )
    yield "cleanup_ignores_component_ownership", replace_once(
        source,
        "validateInstalledEntry(entry.target, false, 0);",
        "(void)entry;",
    )

    yield "reload_keeps_stale_default_fallback", replace_once(
        source,
        'pending[@"fallback"] = identityDefaultSelections(afterActivation[@"fallback"]);',
        "/* omit the saved post-reload default fallback */",
    )
    yield "early_retry_starves_activation_restore", replace_once(
        source,
        "if (!afterActivation && identityDefaultsAttempted)",
        "if (identityDefaultsAttempted)",
    )
    yield "activation_restore_has_no_discovery_window", replace_once(
        source,
        "const auto budget = afterActivation ? 15s : 0s;",
        "const auto budget = afterActivation ? 0s : 0s;",
    )
    yield "crash_retry_discards_post_reload_fallback", replace_once(
        source,
        'if (fs::exists(reload) && [plist(reload, 32 * 1024 * 1024)[@"audioReloaded"] isEqual:@YES])',
        'if (false && fs::exists(reload) && [plist(reload, 32 * 1024 * 1024)[@"audioReloaded"] isEqual:@YES])',
    )
    yield "uncommitted_default_debt_never_expires", replace_once(
        source,
        '[identityRecoveryNow() timeIntervalSinceDate:pending[@"created"]] >= defaultsRetention ||',
        "false ||",
    )
    yield "quarantine_cancels_current_rollback_restore", replace_once(
        source,
        "if (!create || fs::exists(fs::symlink_status(marker)))",
        "if (!create || identityDefaultsQuarantined || fs::exists(fs::symlink_status(marker)))",
    )
    yield "stopped_broker_started_by_recovery", replace_once(
        source,
        'pending[@"brokerRestoreOwed"] ?: @(brokerWasLoaded);',
        'pending[@"brokerRestoreOwed"] ?: @YES;',
    )
    yield "failing_retry_interrupts_working_broker", replace_once(
        source,
        'if (brokerWasLoaded && ![pending[@"brokerStopCompleted"] isEqual:@YES]) {',
        "if (brokerWasLoaded) {",
    )
    yield "diagnostic_retention_has_no_cap", replace_once(
        source, "if (index >= 5 || expired) {", "if (expired) {"
    )
    yield "diagnostic_retention_has_no_expiry", replace_once(
        source,
        "const bool expired =\n                    commit &&",
        "const bool expired =\n                    false && commit &&",
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", default="build/target")
    parser.add_argument("--artifacts", default="artifacts/wp4c-mutations")
    parser.add_argument("--only", action="append")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    build = (root / args.build).resolve()
    build.relative_to(root / "build")
    artifact = (root / args.artifacts).resolve()
    artifact.relative_to(root / "artifacts")
    artifact.mkdir(parents=True, exist_ok=True)
    header = root / "native/platform/macos/desktop/identity_maintenance.hpp"
    files = root / "native/platform/macos/desktop/maintenance_files.mm"
    baselines = {header: header.read_bytes(), files: files.read_bytes()}
    baseline = baselines[header]
    selected = [(name, header, changed) for name, changed in mutations(baseline.decode())]
    selected.append(
        (
            "old_backup_and_rescue_cannot_coexist",
            files,
            replace_once(
                baselines[files].decode(),
                "current == oldHashes_[i], // A verified rescue may already be old.",
                "(entry.preserveModifiedOnRollback && current == oldHashes_[i]),",
            ),
        )
    )
    if args.only:
        assert set(args.only) <= {name for name, _, _ in selected}
        selected = [(name, path, changed) for name, path, changed in selected if name in args.only]
    report = {
        "source_sha256": hashlib.sha256(baseline).hexdigest(),
        "maintenance_sha256": hashlib.sha256(baselines[files]).hexdigest(),
        "mutations": [],
    }

    def run(command, name, timeout=180):
        with (artifact / name).open("wb") as log:
            return subprocess.run(
                command, cwd=root, stdout=log, stderr=subprocess.STDOUT, timeout=timeout
            )

    def compile_fixture(name):
        # Force recompilation even under make's timestamp granularity.
        for unit in ("audio_maintenance", "maintenance_files"):
            (
                build
                / "native/platform/macos/desktop/CMakeFiles/loopz_audio_maintenance.dir"
                / (unit + ".mm.o")
            ).unlink(missing_ok=True)
        run(
            [
                "cmake",
                "--build",
                str(build),
                "--target",
                "loopz-audio-maintenance-tests",
                "--parallel",
                "4",
            ],
            name + "-build.log",
        ).check_returncode()

    try:
        compile_fixture("baseline")
        run(
            [str(build / "loopz-audio-maintenance-tests"), "--identity-cleanup-fixtures"],
            "baseline-test.log",
        ).check_returncode()
        for name, path, changed in selected:
            path.write_text(changed)
            compile_fixture(name)  # A compile failure never counts as detection.
            result = run(
                [str(build / "loopz-audio-maintenance-tests"), "--identity-cleanup-fixtures"],
                name + "-test.log",
            )
            evidence = (artifact / (name + "-test.log")).read_text()
            entry = {
                "name": name,
                "test_exit": result.returncode,
                "detected": result.returncode != 0,
                "evidence": evidence[-2500:],
            }
            report["mutations"].append(entry)
            print(json.dumps(entry), flush=True)
            assert entry["detected"], name
            for path, original in baselines.items():
                path.write_bytes(original)
    finally:
        for path, original in baselines.items():
            path.write_bytes(original)
        report["source_restored"] = all(
            path.read_bytes() == original for path, original in baselines.items()
        )
        (artifact / "report.json").write_text(json.dumps(report, indent=2) + "\n")
        compile_fixture("restored")
    run(
        [str(build / "loopz-audio-maintenance-tests"), "--identity-cleanup-fixtures"],
        "restored-test.log",
    ).check_returncode()


if __name__ == "__main__":
    main()
