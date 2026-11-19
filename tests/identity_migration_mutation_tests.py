#!/usr/bin/env python3
"""Opt-in mutation audit of identity recovery, using only native fixture hooks.

This edits task-owned source files temporarily and restores their exact bytes
in finally. Do not register it in CTest or run it alongside another source edit.
"""

import argparse
import difflib
import hashlib
import json
from pathlib import Path
import re
import subprocess
import time


def replace_once(text, old, new):
    assert text.count(old) == 1, old
    return text.replace(old, new, 1)


def mutations(source):
    boundary = source.index("// Every side effect follows a durable context")
    prefix, catch = source[:boundary], source[boundary:]
    swap = replace_once(catch, "restoreOldJobs();", "/* delayed legacy restore */")
    swap = replace_once(
        swap, "fs::remove(context);", "restoreOldJobs();\n        fs::remove(context);"
    )
    yield "account_rollback_before_legacy_restore", prefix + swap

    start = source.index("// No files/jobs changed: keep approval")
    remove = source.index("fs::remove(context);", start)
    yield "approved_context_rolls_back", source[:remove] + source[remove:].replace(
        "fs::remove(context);", "/* lose approval-preserving resume */", 1
    )

    recheck, count = re.subn(
        r"require\(!otherAccountUsesLegacyIdentity\(session\.home\),\s*"
        r'"Another account needs the legacy identity\."\);',
        "/* omit late account admission recheck */",
        source,
    )
    assert count == 1
    yield "missing_other_account_recheck", recheck

    yield "missing_rollback_phase_reset", prefix + replace_once(
        catch, 'step("identity-rolling-back");', "/* retain stale committing phase */"
    )

    begin = source.index('step("identity-promoted");')
    tail = source[begin:]
    match = re.search(
        r'command\(\{"/bin/launchctl", "bootstrap", "system", daemon\.string\(\)\}\);'
        r'.*?step\("identity-broker-started"\);',
        tail,
        re.S,
    )
    assert match
    block = match.group(0)
    tail = tail[: match.start()] + tail[match.end() :]
    tail = replace_once(
        tail, 'step("identity-activated");', 'step("identity-activated");\n' + block
    )
    yield "activate_before_broker_bootstrap", source[:begin] + tail


def rereview_mutations(sources):
    im = sources["identity_maintenance.hpp"]
    for name, changed in mutations(im):
        yield name, "identity_maintenance.hpp", changed
    yield "retained_defaults_block_migrated_account", "identity_maintenance.hpp", replace_once(
        im,
        "!identityAccountDataCommitted(account.path()) &&",
        "(!identityAccountDataCommitted(account.path()) || fs::exists(account.path())) &&",
    )
    yield "passive_account_never_prepares", "identity_maintenance.hpp", replace_once(
        im, "if (!session.expectedJob && !session.loaded) {", "if (false) {"
    )
    yield "mutable_committed_receipt_digest", "identity_maintenance.hpp", replace_once(
        im, "if (immutableCommittedEntry(i))", "if (true)"
    )
    yield "mutable_committed_journal_digest", "identity_maintenance.hpp", replace_once(
        im, "transaction.recover(immutableCommittedEntry);", "transaction.recover();"
    )
    gate = sources["audio_maintenance.mm"]
    yield "gate_off_legacy_repair_allowed", "audio_maintenance.mm", replace_once(
        gate,
        "if (targetIdentityBuild &&\n        (fs::exists(daemon.parent_path()",
        "if (targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity) &&\n        (fs::exists(daemon.parent_path()",
    )
    helper = sources["identity_migration.hpp"]
    yield "legacy_helper_retired_after_reload", "identity_migration.hpp", replace_once(
        helper, '[result[@"identityMigrated"] isEqual:@YES] &&', "true &&"
    )
    checked, count = re.subn(
        r"            require\(identityLoaded\(targetLabel, daemon, identityDaemon\(false\)\),\s*"
        r'"The committed target broker did not load\."\);',
        "/* accept vanished committed broker */",
        im,
    )
    assert count == 1
    checked, count = re.subn(
        r'                require\(identityLoaded\(session\.domain \+ "/" \+.*?'
        r'"The committed target session did not load\."\);',
        "/* accept vanished committed session */",
        checked,
        flags=re.S,
    )
    assert count == 1
    yield "committed_bootstrap_not_rechecked", "identity_maintenance.hpp", checked
    yield "prepared_journal_loses_approval", "identity_maintenance.hpp", replace_once(
        im,
        'if (([record[@"phase"] isEqual:@"identity-account-prepared"] ||',
        'if (false && ([record[@"phase"] isEqual:@"identity-account-prepared"] ||',
    )
    yield "orphan_staging_not_cleaned", "identity_maintenance.hpp", replace_once(
        im, "fs::remove_all(entry.path());", "/* leave orphan staging */"
    )
    yield "location_recovery_not_actionable", "identity_maintenance.hpp", replace_once(
        im,
        'identityPending(@"engine-location-recovery-required")',
        'identityPending(@"identity-retry-after-repair")',
    )
    yield "gate_off_reload_marker_ignored", "audio_maintenance.mm", replace_once(
        gate,
        "if (!(targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)) &&",
        "if (false && !(targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)) &&",
    )


def third_review_mutations(sources):
    yield from rereview_mutations(sources)
    im = sources["identity_maintenance.hpp"]
    yield "defaults_only_empty_plan_rejected", "identity_maintenance.hpp", replace_once(
        im, "if (!plan.empty()) {", "{ /* wrongly construct even an empty plan */"
    )
    yield "passive_flags_never_refreshed", "identity_maintenance.hpp", replace_once(
        im,
        'if (!fs::exists(directory / "maintenance.plist") && ![record[@"committed"] isEqual:@YES]) {',
        'if (false && !fs::exists(directory / "maintenance.plist") && ![record[@"committed"] isEqual:@YES]) {',
    )
    yield "ordinary_target_repair_checks_other_accounts", "identity_maintenance.hpp", replace_once(
        im,
        "if (!legacyInstalled && !passiveData)",
        "if (false && !legacyInstalled && !passiveData)",
    )
    yield "ordinary_journal_misclassified", "identity_maintenance.hpp", replace_once(
        im,
        "// Ordinary target repair must not depend on another account's data.",
        'if (fs::exists(support / "maintenance.plist")) { NSMutableDictionary* pending=[identityPending(@"engine-location-recovery-required") mutableCopy]; pending[@"recoveryAction"]=@"run-compatible-legacy-repair"; deferral=pending; return nil; }',
    )
    yield "account_scan_anomalies_block", "identity_maintenance.hpp", replace_once(
        im, "return legacyAccount;", "return legacyAccount || (warnings && warnings.count);"
    )
    yield "restored_passive_account_ignored", "identity_maintenance.hpp", replace_once(
        im, "if (!legacyInstalled && passiveData)", "if (false && !legacyInstalled && passiveData)"
    )
    files = sources["maintenance_files.mm"]
    yield "mutable_rollback_edit_not_preserved", "maintenance_files.mm", replace_once(
        files,
        "if (entry.preserveModifiedOnRollback && !current.empty() &&",
        "if (false && entry.preserveModifiedOnRollback && !current.empty() &&",
    )
    yield "rollback_error_prevents_service_restore", "identity_maintenance.hpp", replace_once(
        im,
        "restoreOldJobs();\n        if (rollbackFailure)\n            std::rethrow_exception(rollbackFailure);",
        "if (rollbackFailure) std::rethrow_exception(rollbackFailure);\n        restoreOldJobs();",
    )
    prefs = sources["identity_account.mm"]
    yield "preference_conflict_never_resolves", "identity_account.mm", replace_once(
        prefs, "return true;\n}\n} // namespace", "return false;\n}\n} // namespace"
    )
    yield "newer_target_preference_overwritten", "identity_account.mm", replace_once(
        prefs,
        "continue; // A later target edit wins during prepare and rollback.",
        "/* overwrite the newer target value */",
    )
    helper = sources["identity_migration.hpp"]
    yield "stale_snapshot_blocks_login", "identity_migration.hpp", replace_once(
        helper,
        "return rootTransactionPending;",
        "return rootTransactionPending || accountSnapshotPending;",
    )
    changed, count = re.subn(r' \|\|\s*\[record\[@"phase"\] isEqual:@"identity-prepared"\]', "", im)
    assert count == 1
    yield "prepared_checkpoint_loses_approval", "identity_maintenance.hpp", changed
    yield "recreated_legacy_bundle_blocks_commit", "identity_maintenance.hpp", replace_once(
        im, " && plan[index].target != legacy", ""
    )
    yield "deleted_committed_job_not_restored", "identity_maintenance.hpp", replace_once(
        im, "if (!fs::exists(session.job)) {", "if (false && !fs::exists(session.job)) {"
    )
    yield "published_driver_has_no_reload_marker", "identity_maintenance.hpp", replace_once(
        im, 'record[@"driverPromoted"] = @YES;', 'record[@"driverPromoted"] = @NO;'
    )
    changed = im.replace(
        "!fs::exists(oldDaemon) && !fs::exists(bridgeDaemon) &&", "!fs::exists(oldDaemon) &&"
    )
    assert changed != im
    yield "bridge_only_install_never_migrates", "identity_maintenance.hpp", changed
    yield "changed_legacy_reload_has_no_finish_path", "identity_maintenance.hpp", replace_once(
        im,
        "if (!allowActivation)\n                return changed;",
        "if (!allowActivation || fs::exists(reloadMarker))\n                return changed;",
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", default="build/identity-third-review-mutations")
    options = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    build = (root / options.build).resolve()
    build.relative_to(root / "build")
    artifact = root / "artifacts/rename-p3-third-review-mutations"
    artifact.mkdir(parents=True, exist_ok=True)
    directory = root / "native/platform/macos/desktop"
    baselines = {
        name: (directory / name).read_bytes()
        for name in (
            "identity_maintenance.hpp",
            "identity_migration.hpp",
            "audio_maintenance.mm",
            "maintenance_files.mm",
            "identity_account.mm",
        )
    }
    originals = {name: data.decode() for name, data in baselines.items()}
    report = {
        "sources_sha256": {
            name: hashlib.sha256(data).hexdigest() for name, data in baselines.items()
        },
        "mutations": [],
    }

    def run(args, name, timeout=300):
        with (artifact / name).open("wb") as log:
            return subprocess.run(
                args, cwd=root, stdout=log, stderr=subprocess.STDOUT, timeout=timeout
            )

    def compile_fixture(name):
        # BSD make compares timestamps at second granularity. Consecutive
        # mutations/restores can otherwise run the preceding mutant binary.
        for path in (
            build
            / "native/platform/macos/desktop/CMakeFiles/loopz_audio_maintenance.dir/audio_maintenance.mm.o",
            build
            / "native/platform/macos/desktop/CMakeFiles/loopz_audio_maintenance.dir/maintenance_files.mm.o",
            build / "native/platform/macos/desktop/libloopz_audio_maintenance.a",
            build / "loopz-audio-maintenance-tests",
            build
            / "tests/editor/CMakeFiles/loopz-audio-maintenance-tests.dir/audio_maintenance_tests.mm.o",
            build
            / "tests/editor/CMakeFiles/loopz-audio-maintenance-tests.dir/__/__/native/platform/macos/desktop/identity_account.mm.o",
        ):
            path.unlink(missing_ok=True)
        result = run(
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
        )
        if result.returncode:
            raise RuntimeError(f"{name}: compile failure is not a detected behavior mutation")

    # The two independent guards must each reject an ON/current build. Remove
    # one at a time and require its negative check to turn red.
    cmake_file = root / "CMakeLists.txt"
    cmake_original = cmake_file.read_text()
    header_file = directory / "identity_migration.hpp"
    header_original = originals["identity_migration.hpp"]
    guard = (
        'if(LOOPZ_MIGRATE_IDENTITY AND NOT LOOPZ_IDENTITY_SET STREQUAL "target")\n'
        '  message(FATAL_ERROR "LOOPZ_MIGRATE_IDENTITY requires LOOPZ_IDENTITY_SET=target")\n'
        "endif()\n"
    )
    configure_guard = [
        "cmake",
        "-S",
        ".",
        "-B",
        str(build / "guard-probe"),
        "-DLOOPZ_IDENTITY_SET=current",
        "-DLOOPZ_MIGRATE_IDENTITY=ON",
    ]
    probe = artifact / "gate-probe.mm"
    probe.write_text('#include "native/platform/macos/desktop/identity_migration.hpp"\n')
    compile_guard = [
        "/usr/bin/clang++",
        "-x",
        "objective-c++",
        "-std=c++20",
        "-fsyntax-only",
        "-DLOOPZ_MIGRATE_IDENTITY=1",
        "-I",
        str(root),
        str(probe),
    ]
    try:
        for name, path, original, removed, command, expected in (
            (
                "configure_gate_removed",
                cmake_file,
                cmake_original,
                guard,
                configure_guard,
                "requires LOOPZ_IDENTITY_SET=target",
            ),
            (
                "static_assert_removed",
                header_file,
                header_original,
                "static_assert(!kMigrateIdentity || targetIdentityBuild);\n",
                compile_guard,
                "static assertion failed",
            ),
        ):
            baseline = run(command, name + "-baseline.log")
            if (
                baseline.returncode == 0
                or expected not in (artifact / (name + "-baseline.log")).read_text()
            ):
                raise AssertionError(f"{name}: baseline did not reject the invalid build")
            try:
                path.write_text(replace_once(original, removed, ""))
                mutant = run(command, name + "-mutant.log")
            finally:
                path.write_text(original)
            # The guard check is now red: it expected rejection but got success.
            detected = mutant.returncode == 0
            report.setdefault("guard_mutations", []).append(
                {
                    "name": name,
                    "baseline_exit": baseline.returncode,
                    "mutant_exit": mutant.returncode,
                    "detected": detected,
                }
            )
            if not detected:
                raise AssertionError(f"{name}: invalid build still failed for another reason")
        configured = run(
            [
                "cmake",
                "-S",
                ".",
                "-B",
                str(build),
                "-DCMAKE_BUILD_TYPE=Release",
                "-DLOOPZ_IDENTITY_SET=target",
                "-DLOOPZ_MIGRATE_IDENTITY=OFF",
            ],
            "configure.log",
        )
        configured.check_returncode()
        compile_fixture("baseline")
        binary = build / "loopz-audio-maintenance-tests"
        run([str(binary), "--identity-review-fixtures"], "baseline-test.log", 30).check_returncode()
        for name, filename, changed in third_review_mutations(originals):
            started = time.monotonic()
            source = directory / filename
            original = originals[filename]
            source.write_text(changed)
            (artifact / (name + ".patch")).write_text(
                "".join(
                    difflib.unified_diff(
                        original.splitlines(True),
                        changed.splitlines(True),
                        fromfile="baseline",
                        tofile=name,
                    )
                )
            )
            compile_fixture(name)
            result = run([str(binary), "--identity-review-fixtures"], name + "-test.log", 30)
            evidence = (artifact / (name + "-test.log")).read_text()
            expected = {
                "account_rollback_before_legacy_restore": "LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL",
                "approved_context_rolls_back": "identityMigrated",
                "missing_other_account_recheck": "activationRequired",
                "missing_rollback_phase_reset": "identity-rolling-back",
                "activate_before_broker_bootstrap": "LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON",
                "retained_defaults_block_migrated_account": "identityMigrated",
                "passive_account_never_prepares": "accountDataMigrated",
                "mutable_committed_receipt_digest": "The committed identity tree changed",
                "mutable_committed_journal_digest": "The completed audio update changed before recovery",
                "gate_off_legacy_repair_allowed": "repair-payload-unavailable",
                "legacy_helper_retired_after_reload": "identityHelperRetirementAllowed",
                "committed_bootstrap_not_rechecked": "rejected",
                "prepared_journal_loses_approval": "identityMigrated",
                "orphan_staging_not_cleaned": "exists(orphan)",
                "location_recovery_not_actionable": "engine-location-recovery-required",
                "gate_off_reload_marker_ignored": "legacy-reload-recovery-required",
                "defaults_only_empty_plan_rejected": "Invalid audio maintenance plan",
                "passive_flags_never_refreshed": "The saved mix could not be opened safely",
                "ordinary_target_repair_checks_other_accounts": "f.run()[@",
                "ordinary_journal_misclassified": "f.run()[@",
                "account_scan_anomalies_block": "identityMigrated",
                "restored_passive_account_ignored": "accountDataMigrated",
                "mutable_rollback_edit_not_preserved": "legacy session definition changed",
                "rollback_error_prevents_service_restore": "LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL",
                "preference_conflict_never_resolves": "identityAccountAction",
                "newer_target_preference_overwritten": "userChanged",
                "stale_snapshot_blocks_login": "identityLoginSuppressed",
                "prepared_checkpoint_loses_approval": "identityMigrated",
                "recreated_legacy_bundle_blocks_commit": "committed identity tree changed",
                "deleted_committed_job_not_restored": "saved audio session could not be opened",
                "published_driver_has_no_reload_marker": "audioReloadRequired",
                "bridge_only_install_never_migrates": "identityMigrated",
                "changed_legacy_reload_has_no_finish_path": "legacyReloadCompleted",
            }[name]
            entry = {
                "name": name,
                "build_exit": 0,
                "test_exit": result.returncode,
                "detected": result.returncode != 0 and expected in evidence,
                "failure_evidence": evidence.strip(),
                "seconds": round(time.monotonic() - started, 2),
            }
            report["mutations"].append(entry)
            print(json.dumps(entry), flush=True)
            for filename, data in baselines.items():
                (directory / filename).write_bytes(data)
            if not entry["detected"]:
                raise AssertionError(f"{name} survived")
    finally:
        for filename, data in baselines.items():
            (directory / filename).write_bytes(data)
        report["source_restored"] = all(
            (directory / name).read_bytes() == data for name, data in baselines.items()
        )
        (artifact / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    compile_fixture("restored")
    run([str(binary), "--identity-review-fixtures"], "restored-test.log", 30).check_returncode()


if __name__ == "__main__":
    main()
