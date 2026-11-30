#!/usr/bin/env python3
"""Opt-in mutation audit of identity recovery, using only native fixture hooks.

This edits task-owned source files temporarily and restores their exact bytes
in finally. Do not register it in CTest or run it alongside another source edit.

ANCHORS RE-POINTED, DETECTION NOT RE-CHECKED (2026-11): the helper rework that added
persistent catalog readiness, boot-keyed failure/deferral records and the signal-admission
gate rewrote code these mutations anchor on. The rollback-order anchor was re-pointed and
every chain (wp4b, machine-first, opus, second, third, rereview) now generates its
mutations, but nobody has re-run the audit to confirm each mutant is still detected by the
current tests. Do that before relying on it; it is not part of CTest or CI.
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
        r"require\(!otherAccountLegacyActive\(session\.uid, session\.home\),\s*"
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
        r"bootstrapSystemService\(targetLabel, daemon, identityDaemon\(false\)\);"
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

    yield "mutable_committed_receipt_digest", "identity_maintenance.hpp", replace_once(
        im, "if (immutableCommittedEntry(i))", "if (true)"
    )
    yield "mutable_committed_journal_digest", "identity_maintenance.hpp", replace_once(
        im,
        "transaction.recover(immutableCommittedEntry, observeCommit);",
        "transaction.recover({}, observeCommit);",
    )
    gate = sources["audio_maintenance.mm"]
    yield "gate_off_legacy_repair_allowed", "audio_maintenance.mm", replace_once(
        gate,
        "!(fixture ? fixture->migrateIdentity : kMigrateIdentity) &&\n        (fs::exists(daemon.parent_path()",
        "(fixture ? fixture->migrateIdentity : kMigrateIdentity) &&\n        (fs::exists(daemon.parent_path()",
    )
    helper = sources["identity_migration.hpp"]
    yield "legacy_helper_retired_after_reload", "identity_migration.hpp", replace_once(
        helper, '[result[@"identityMigrated"] isEqual:@YES] &&', "true &&"
    )
    checked, count = re.subn(
        r"require\(identityLoaded\(targetLabel, daemon, identityDaemon\(false\)\),\s*"
        r'"The committed target broker did not load\."\);',
        "/* accept vanished committed broker */",
        im,
    )
    assert count == 2
    # Remove both exact post-bootstrap checks without touching first admission checks.
    checked, count = re.subn(
        r'require\(identityLoaded\((?:label|session\.domain \+ "/" \+.*?)'
        r',\s*session\.job, (?:job|targetJob)\),\s*"The committed target session did not load\."\);',
        "/* accept vanished committed session */",
        checked,
        flags=re.S,
    )
    assert count == 2
    # The bootstrap helpers now authenticate the loaded definition themselves,
    # so the mutant must also issue the plain unchecked bootstrap there.
    checked, count = re.subn(
        r"bootstrapSystemService\(targetLabel, daemon, identityDaemon\(false\)\);",
        'command({"/bin/launchctl", "bootstrap", "system", daemon.string()}, false);',
        checked,
    )
    assert count == 4
    checked, count = re.subn(
        r"identityBootstrapSession\(\s*session,[^;]*?\);",
        'session.userCommand({"/bin/launchctl", "bootstrap", session.domain, '
        "session.job.string()}, false);",
        checked,
        flags=re.S,
    )
    assert count == 2
    checked += (
        "\n[[maybe_unused]] static const auto keepBootstrapHelper = &identityBootstrapSession;\n"
    )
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
        '[identityPending(@"engine-location-recovery-required") mutableCopy];\n'
        '                    result[@"recoveryAction"] = @"retry-engine-location-rollback";',
        '[identityPending(@"identity-retry-after-repair") mutableCopy];\n'
        '                    result[@"recoveryAction"] = @"retry-engine-location-rollback";',
    )
    yield "gate_off_reload_marker_ignored", "audio_maintenance.mm", replace_once(
        gate,
        "if (!(targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)) &&",
        "if (false && !(targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)) &&",
    )


def third_review_mutations(sources):
    yield from rereview_mutations(sources)
    im = sources["identity_maintenance.hpp"]

    yield "ordinary_journal_misclassified", "identity_maintenance.hpp", replace_once(
        im,
        "return nil; // Ordinary target repair owns its own fixed plan.",
        'if (fs::exists(support / "maintenance.plist")) { NSMutableDictionary* pending=[identityPending(@"engine-location-recovery-required") mutableCopy]; pending[@"recoveryAction"]=@"run-compatible-legacy-repair"; deferral=pending; return nil; } return nil;',
    )
    yield "account_scan_anomalies_block", "identity_maintenance.hpp", replace_once(
        im, "return legacyActive;", "return legacyActive || (warnings && warnings.count);"
    )

    files = sources["maintenance_files.mm"]
    yield "mutable_rollback_edit_not_preserved", "maintenance_files.mm", replace_once(
        files,
        "if (entry.preserveModifiedOnRollback && !current.empty() &&",
        "if (false && entry.preserveModifiedOnRollback && !current.empty() &&",
    )
    yield "rollback_error_prevents_service_restore", "identity_maintenance.hpp", replace_once(
        im,
        'restoreOldJobs();\n        record[@"legacyServicesRestored"] = @YES;\n        saveIdentityRecord(directory, record);\n        if (rollbackFailure)\n            std::rethrow_exception(rollbackFailure);',
        'if (rollbackFailure) std::rethrow_exception(rollbackFailure);\n        restoreOldJobs();\n        record[@"legacyServicesRestored"] = @YES;\n        saveIdentityRecord(directory, record);',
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
        im,
        "const int fd = identityAccountDirectory(session.job.parent_path(), session.uid);",
        'throw std::runtime_error("saved audio session could not be opened"); const int fd = identityAccountDirectory(session.job.parent_path(), session.uid);',
    )
    yield "published_driver_has_no_reload_marker", "identity_maintenance.hpp", replace_once(
        im, 'record[@"driverPromoted"] = @YES;', 'record[@"driverPromoted"] = @NO;'
    )
    changed = im.replace(
        "!fs::exists(oldDaemon) && !fs::exists(bridgeDaemon) &&", "!fs::exists(oldDaemon) &&"
    )
    assert changed != im
    changed = replace_once(
        changed,
        "fs::exists(oldDaemon) || fs::exists(bridgeDaemon) ||",
        "fs::exists(oldDaemon) ||",
    )
    yield "bridge_only_install_never_migrates", "identity_maintenance.hpp", changed
    yield "changed_legacy_reload_has_no_finish_path", "identity_maintenance.hpp", replace_once(
        im,
        "if (!allowActivation)\n                return changed;",
        "if (!allowActivation || fs::exists(reloadMarker))\n                return changed;",
    )


def machine_first_mutations(sources):
    yield from third_review_mutations(sources)
    im = sources["identity_maintenance.hpp"]
    yield "active_dormant_predicate_inverted", "identity_maintenance.hpp", replace_once(
        im, "if (running) {", "if (!running) {"
    )
    yield "machine_receipt_before_commit", "identity_maintenance.hpp", replace_once(
        im,
        'step("identity-committing");',
        'step("identity-committing"); NSMutableArray* early = [NSMutableArray array]; for (const auto& entry : plan) [early addObject:@(audioTreeDigest(entry.target).c_str())]; writeIdentityMachineReceipt(plan, early);',
    )
    # Recreate P3's complete unsafe sequence: observe before journal recovery AND
    # re-hash the current tree instead of retaining the journal's prepared hashes.
    changed = replace_once(
        im,
        "transaction.recover(immutableCommittedEntry, observeCommit);",
        "{ observeCommit(); transaction.recover(immutableCommittedEntry); }",
    )
    changed, count = re.subn(
        r'NSArray\* digests =\s*fs::exists\(journal\).*?record\[@"committedDigests"\];',
        "NSMutableArray* digests = [NSMutableArray array]; for (const auto& entry : plan) [digests addObject:@(audioTreeDigest(entry.target).c_str())];",
        changed,
        flags=re.S,
    )
    assert count == 1
    yield "receipt_before_journal_digest_check", "identity_maintenance.hpp", changed
    start = im.index("bool identityMachineMigrated() {")
    end = im.index("void writeIdentityMachineReceipt", start)
    changed = (
        im[:start]
        + replace_once(
            im[start:end],
            "if (!targetIdentityBuild || !fs::exists(receipt))\n            return false;",
            "if (!targetIdentityBuild) return false; if (!fs::exists(receipt)) return true;",
        )
        + im[end:]
    )
    yield "status_without_receipt_validation", "identity_maintenance.hpp", changed
    yield "status_ignores_target_signatures", "identity_maintenance.hpp", replace_once(
        im,
        "verify(path, identifier, false, true);\n    return [plist(daemon) isEqual:identityDaemon(false)];",
        "if (false) verify(path, identifier, false, true);\n    return [plist(daemon) isEqual:identityDaemon(false)];",
    )
    yield "data_preparation_before_flip", "identity_maintenance.hpp", replace_once(
        im,
        "if (otherLegacy) {",
        "if (otherLegacy) { if (!session.expectedJob && !session.loaded) return preparePassiveIdentityAccount(session, snapshot, userGroup);",
    )
    changed, count = re.subn(
        r"require\(!otherAccountLegacyActive\(session\.uid, session\.home\),\s*"
        r'"Another account needs the legacy identity before activation\."\);',
        "/* omit account check before activation */",
        im,
    )
    assert count == 1
    yield "missing_pre_activation_account_check", "identity_maintenance.hpp", changed
    changed, count = re.subn(
        r'fs::remove\(context\);(?=\s*pruneIdentityRecoveryArtifacts\(\);\s*checkpoint\("identity-machine-committed"\);)',
        "/* leave global login suppressed */",
        im,
    )
    assert count == 2
    yield "post_commit_account_failure_holds_root_context", "identity_maintenance.hpp", changed
    gate = sources["audio_maintenance.mm"]
    for name, start, end in (
        ("other_account_plist_fifo_blocks", "NSDictionary* plist(", "void saveSessionContext("),
        ("other_account_routes_fifo_blocks", "NSData* boundedData(", "NSDictionary* plist("),
    ):
        first = gate.index(start)
        last = gate.index(end, first + len(start))
        block = replace_once(
            gate[first:last],
            "O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC",
            "O_RDONLY | O_NOFOLLOW | O_CLOEXEC",
        )
        yield name, "audio_maintenance.mm", gate[:first] + block + gate[last:]


def opus_review_mutations(sources):
    yield from machine_first_mutations(sources)
    im = sources["identity_maintenance.hpp"]
    yield "fresh_account_requires_finish", "identity_maintenance.hpp", replace_once(
        im, "identityHasLegacyAccountData(session.home) &&", "true &&"
    )
    check = re.search(
        r'require\(!otherAccountLegacyActive\(session\.uid, session\.home\),\s*"Another account needs the legacy identity before activation\."\);',
        im,
    ).group(0)
    moved = replace_once(im, check, "/* late check */")
    moved = replace_once(
        moved, 'step("identity-broker-started");', 'step("identity-broker-started"); ' + check
    )
    yield "account_check_after_driver_publication", "identity_maintenance.hpp", moved
    yield "identity_inventory_failure_ignored", "identity_maintenance.hpp", replace_once(
        im,
        'return legacyActive;\n    } catch (...) {\n        throw std::runtime_error("identity-account-scan-unavailable");',
        "return legacyActive;\n    } catch (...) {\n        return false;",
    )
    yield "external_homes_hide_live_accounts", "identity_maintenance.hpp", replace_once(
        im,
        "for (const auto& user : users) {",
        "for (const auto& user : users) { if (user.home.parent_path() != accounts) continue;",
    )
    yield "legacy_job_blocks_target_repair", "identity_maintenance.hpp", replace_once(
        im,
        "identityTargetOnlyRepair(session, snapshot, deferral);\n            return nil;",
        'throw std::runtime_error("legacy job blocks target repair");\n            return nil;',
    )
    yield "stale_receipt_never_retires", "identity_maintenance.hpp", replace_once(
        im, "fs::remove(machineReceipt);", "/* retain stale proof */"
    )
    service = sources["audio_maintenance_service.hpp"]
    yield "probe_claims_busy", "audio_maintenance_service.hpp", replace_once(
        service, 'if (action == "status")', 'if (action == "status" && !busy.exchange(true))'
    )
    yield "missing_job_engine_skips_other_original", "identity_maintenance.hpp", replace_once(
        im,
        'if (fs::exists(legacy / "Contents/MacOS/LoopZ Engine"))',
        'if (fs::exists(legacy / "Contents/MacOS/LoopZ Engine") && ![record[@"forwardOnly"] isEqual:@YES])',
    )
    yield "observed_commit_never_publishes_receipt", "identity_maintenance.hpp", replace_once(
        im,
        "transaction.recover(immutableCommittedEntry, observeCommit);",
        "transaction.recover(immutableCommittedEntry);",
    )


def second_review_mutations(sources):
    yield from opus_review_mutations(sources)
    im = sources["identity_maintenance.hpp"]
    yield "signed_out_domain_rejected", "identity_maintenance.hpp", replace_once(
        im, "loaded.exitCode == 112 &&", "loaded.exitCode == 999 &&"
    )
    yield "unrelated_process_strictly_validated", "identity_maintenance.hpp", replace_once(
        im,
        "sources.processCandidate(pid) && sources.legacyProcess(pid)",
        "sources.legacyProcess(pid)",
    )
    yield "ordinary_receipt_failure_pins_commit", "identity_maintenance.hpp", replace_once(
        im,
        "return false;\n    }\n}\nfs::path identityAccountFinalization",
        "throw;\n    }\n}\nfs::path identityAccountFinalization",
    )
    gate = sources["audio_maintenance.mm"]
    yield "failed_renewal_claims_verified_proof", "audio_maintenance.mm", replace_once(
        gate,
        "!identityProofRenewalFailed && identityMachineMigrated()",
        "identityMachineMigrated()",
    )
    yield "stale_target_definition_blocks_legacy_epoch", "identity_maintenance.hpp", replace_once(
        im,
        "(fs::exists(daemon) && ![plist(daemon) isEqual:identityDaemon(false)])",
        "fs::exists(daemon)",
    )
    changed = replace_once(
        im,
        "if (!running && fs::exists(user.home) && fs::exists(fs::symlink_status(sessionJob)))",
        "if (!running)",
    )

    yield "every_directory_uid_queries_launchctl", "identity_maintenance.hpp", changed
    yield "malformed_plist_hides_live_job", "identity_maintenance.hpp", replace_once(
        im, "bool legacyJob = true;", "bool legacyJob = false;"
    )


def wp4b_mutations(sources):
    yield from second_review_mutations(sources)
    im = sources["identity_maintenance.hpp"]
    service = sources["audio_maintenance_service.mm"]
    yield "unknown_request_field_accepted", "audio_maintenance_service.mm", replace_once(
        service,
        'return invalid(@"request");\n    id version',
        "/* accept unknown key */;\n    id version",
    )
    yield "numeric_waiver_accepted", "audio_maintenance_service.mm", replace_once(
        service, "CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()", "false"
    )
    first = im.index("NSDictionary* identityConsentPreflight(")
    last = im.index("// Read status through", first)
    yield "required_waiver_ignored", "identity_maintenance.hpp", im[:first] + replace_once(
        im[first:last],
        "if ([waived[kind] isEqual:@YES])",
        "if (false && [waived[kind] isEqual:@YES])",
    ) + im[last:]
    yield "waiver_applied_to_wrong_kind", "identity_maintenance.hpp", replace_once(
        im,
        'if ([session.identityRequest[@"consentWaived"][kind] isEqual:@YES])',
        'if ([session.identityRequest[@"consentWaived"] count])',
    )
    yield "post_start_consent_recheck_removed", "identity_maintenance.hpp", replace_once(
        im,
        "identityRecheckConsent(session, requiredConsent);",
        "/* omit authoritative target-session check */",
    )
    yield "preflight_writes_activation_marker", "identity_maintenance.hpp", replace_once(
        im,
        "// No files changed: v0.2.3 must not inherit a spurious reload marker.",
        "recordPendingActivation(session.uid);",
    )
    first = im.index("void publishIdentityAccountOwner(")
    last = im.index("// Only the console account", first)
    block = im[first:last]
    for name, old, new in (
        ("account_hard_link_chowned", "info.st_nlink == 1 && ", ""),
        ("account_special_file_chowned", "S_ISREG(info.st_mode) &&", ""),
        ("account_symlink_followed", "O_NONBLOCK | O_NOFOLLOW | ", "O_NONBLOCK | "),
        ("account_fifo_blocks", "O_NONBLOCK | ", ""),
    ):
        yield name, "identity_maintenance.hpp", im[:first] + replace_once(block, old, new) + im[
            last:
        ]
    yield "account_job_not_migrated", "identity_maintenance.hpp", replace_once(
        im,
        'for (NSString* key in @[ @"routes", @"backup", @"job" ])',
        'for (NSString* key in @[ @"routes", @"backup" ])',
    )
    yield "account_consent_recheck_removed", "identity_maintenance.hpp", im.replace(
        "identityRecheckConsent(session, required);", "/* omit account consent check */"
    )
    probe = sources["installation_setup.mm"]
    yield "probe_ignores_bridge_only", "installation_setup.mm", replace_once(
        probe, "fs::exists(components.daemon.parent_path() / LOOPZ_ID_LEGACY_BRIDGE_PLIST)", "false"
    )

    yield "legacy_account_consent_context_lost", "identity_maintenance.hpp", replace_once(
        im,
        "        required = identityRequiredConsent(session);",
        "        /* lose reconstructed consent kinds */",
    )
    yield "account_commit_observation_lost", "identity_maintenance.hpp", replace_once(
        im,
        'saveIdentityRecord(directory, record);\n                    checkpoint("identity-data-commit-observed");',
        '/* lose durable commit observation */\n                    checkpoint("identity-data-commit-observed");',
    )

    changed, count = re.subn(
        r'require\(!\[record\[@"job"\] isEqual:@YES\] \|\| jobFd >= 0,\s*"The account session directory is unavailable\."\);',
        "/* allow an unpinned job publication path */",
        im,
    )
    assert count == 1
    yield "account_missing_directory_uses_raw_path", "identity_maintenance.hpp", changed

    yield "no_session_preflight_not_waived", "identity_maintenance.hpp", replace_once(
        im,
        'if (!session.expectedJob || ![evidence[kind] isEqual:@"authorized"])',
        'if (![evidence[kind] isEqual:@"authorized"])',
    )
    yield "account_retry_choice_ignored", "identity_maintenance.hpp", replace_once(
        im,
        'choices[@"loginChoice"] = session.identityRequest[@"loginChoice"];',
        "/* ignore the new explicit login choice */",
    )
    yield "probe_copied_preferences_ignored", "installation_setup.mm", replace_once(
        probe,
        '[targetPreferences[@"LoopZIdentityPreferencesCopiedV1"] isEqual:@YES]',
        'false && [targetPreferences[@"LoopZIdentityPreferencesCopiedV1"] isEqual:@YES]',
    )
    yield "probe_target_session_completion_ignored", "installation_setup.mm", replace_once(
        probe, "!targetJob && !preferencesCopied", "!(targetJob && false) && !preferencesCopied"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", default="build/wp4b-mutations")
    parser.add_argument("--only", action="append", help="Run selected behavior mutants")
    parser.add_argument("--artifacts", default="artifacts/wp4b-mutations")
    options = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    build = (root / options.build).resolve()
    build.relative_to(root / "build")
    artifact = (root / options.artifacts).resolve()
    artifact.relative_to(root / "artifacts")
    artifact.mkdir(parents=True, exist_ok=True)
    directory = root / "native/platform/macos/desktop"
    baselines = {
        name: (directory / name).read_bytes()
        for name in (
            "identity_maintenance.hpp",
            "audio_maintenance_service.hpp",
            "audio_maintenance_service.mm",
            "installation_setup.mm",
            "identity_migration.hpp",
            "audio_maintenance.mm",
            "maintenance_files.mm",
            "identity_account.mm",
        )
    }
    originals = {name: data.decode() for name, data in baselines.items()}
    all_mutations = list(wp4b_mutations(originals))
    report = {
        "sources_sha256": {
            name: hashlib.sha256(data).hexdigest() for name, data in baselines.items()
        },
        "mutations": [],
    }

    def run(args, name, timeout=300):
        with (artifact / name).open("wb") as log:
            try:
                return subprocess.run(
                    args, cwd=root, stdout=log, stderr=subprocess.STDOUT, timeout=timeout
                )
            except subprocess.TimeoutExpired:
                log.write(b"\nfixture timeout: special-file open blocked\n")
                return subprocess.CompletedProcess(args, 124)

    def compile_fixture(name):
        # BSD make compares timestamps at second granularity. Consecutive
        # mutations/restores can otherwise run the preceding mutant binary.
        for path in (
            build
            / "native/platform/macos/desktop/CMakeFiles/loopz_audio_maintenance.dir/audio_maintenance.mm.o",
            build
            / "native/platform/macos/desktop/CMakeFiles/loopz_audio_maintenance.dir/maintenance_files.mm.o",
            build / "native/platform/macos/desktop/libloopz_audio_maintenance.a",
            build
            / "native/platform/macos/desktop/CMakeFiles/loopz_audio_maintenance.dir/audio_maintenance_service.mm.o",
            build / "loopz-audio-maintenance-tests",
            build / "loopz-installation-setup-tests",
            build
            / "native/platform/macos/desktop/CMakeFiles/loopz_desktop_setup.dir/installation_setup.mm.o",
            build / "native/platform/macos/desktop/libloopz_desktop_setup.a",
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
                "loopz-installation-setup-tests",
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
        for name, filename, changed in all_mutations:
            if options.only and name not in options.only:
                continue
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
            command = (
                [str(build / "loopz-installation-setup-tests")]
                if filename == "installation_setup.mm"
                else [str(binary), "--identity-review-fixtures"]
            )
            result = run(command, name + "-test.log", 30)
            evidence = (artifact / (name + "-test.log")).read_text()
            expected = {
                "no_session_preflight_not_waived": "preMigrationConsentRequired",
                "account_retry_choice_ignored": "loginChoice",
                "probe_copied_preferences_ignored": "identityMigrationState.empty",
                "probe_target_session_completion_ignored": "identityMigrationState.empty",
                "account_missing_directory_uses_raw_path": "refusedMissingDirectory",
                "legacy_account_consent_context_lost": "consent-reprompt-expected",
                "account_commit_observation_lost": "committed",
                "unknown_request_field_accepted": "audioMaintenanceRequestFromXPC",
                "numeric_waiver_accepted": "invalid-maintenance-request",
                "required_waiver_ignored": "identityMigrated",
                "waiver_applied_to_wrong_kind": "consent-reprompt-expected",
                "post_start_consent_recheck_removed": "consent-reprompt-expected",
                "preflight_writes_activation_marker": "activation-required.plist",
                "account_hard_link_chowned": "hit && refused",
                "account_special_file_chowned": ("hit && refused", "!ownershipAttempted"),
                "account_symlink_followed": "hit && refused",
                "account_fifo_blocks": "special-file open blocked",
                "account_job_not_migrated": "account target session definition changed",
                "account_consent_recheck_removed": "rejected",
                "probe_ignores_bridge_only": "identity-migration-required",
                "account_rollback_before_legacy_restore": "LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL",
                "approved_context_rolls_back": "identityMigrated",
                "missing_other_account_recheck": "activationRequired",
                "active_dormant_predicate_inverted": "identityMigrated",
                "signed_out_domain_rejected": "identityMigrated",
                "unrelated_process_strictly_validated": "identityMigrated",
                "ordinary_receipt_failure_pins_commit": "transient proof validation failure",
                "failed_renewal_claims_verified_proof": "identityMachineMigrated",
                "stale_target_definition_blocks_legacy_epoch": "identityMigrated",
                "every_directory_uid_queries_launchctl": "lookups == 0",
                "malformed_plist_hides_live_job": "other-account-active",
                "fresh_account_requires_finish": 'result[@"ok"]',
                "account_check_after_driver_publication": "identity-rollback-reload.plist",
                "identity_inventory_failure_ignored": "identity-account-scan-unavailable",
                "external_homes_hide_live_accounts": "other-account-active",
                "legacy_job_blocks_target_repair": "legacy job blocks target repair",
                "stale_receipt_never_retires": "identityMigrated",
                "probe_claims_busy": "busy.load() == inFlight",
                "missing_job_engine_skips_other_original": "rejected",
                "observed_commit_never_publishes_receipt": "targetIdentityVerified",
                "machine_receipt_before_commit": "activationRequired",
                "receipt_before_journal_digest_check": "identity-machine-receipt.plist",
                "status_without_receipt_validation": "identityMachineMigrated",
                "status_ignores_target_signatures": "identityMachineMigrated",
                "data_preparation_before_flip": "verified machine identity receipt",
                "missing_pre_activation_account_check": "f.activations == 0",
                "post_commit_account_failure_holds_root_context": "identity-migration/context.plist",
                "other_account_plist_fifo_blocks": "special-file open blocked",
                "other_account_routes_fifo_blocks": "special-file open blocked",
                "missing_rollback_phase_reset": "identity-rolling-back",
                "activate_before_broker_bootstrap": "LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON",
                "mutable_committed_receipt_digest": "The committed identity tree changed",
                "mutable_committed_journal_digest": "The completed audio update changed before recovery",
                "gate_off_legacy_repair_allowed": "repair-payload-unavailable",
                "legacy_helper_retired_after_reload": "identityHelperRetirementAllowed",
                "committed_bootstrap_not_rechecked": "rejected",
                "prepared_journal_loses_approval": "identityMigrated",
                "orphan_staging_not_cleaned": "exists(orphan)",
                "location_recovery_not_actionable": "engine-location-recovery-required",
                "gate_off_reload_marker_ignored": "legacy-reload-recovery-required",
                "ordinary_journal_misclassified": "f.run()[@",
                "account_scan_anomalies_block": "identityMigrated",
                "mutable_rollback_edit_not_preserved": "legacy session definition changed",
                "rollback_error_prevents_service_restore": "LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL",
                "preference_conflict_never_resolves": "identityAccountAction",
                "newer_target_preference_overwritten": "userChanged",
                "stale_snapshot_blocks_login": "identityLoginSuppressed",
                "prepared_checkpoint_loses_approval": "identityMigrated",
                "recreated_legacy_bundle_blocks_commit": "committed identity tree changed",
                "deleted_committed_job_not_restored": "fs::exists(f.job)",
                "published_driver_has_no_reload_marker": "audioReloadRequired",
                "bridge_only_install_never_migrates": "identityMigrated",
                "changed_legacy_reload_has_no_finish_path": "legacyReloadCompleted",
            }[name]
            entry = {
                "name": name,
                "build_exit": 0,
                "test_exit": result.returncode,
                "detected": result.returncode != 0
                and any(
                    marker in evidence
                    for marker in ((expected,) if isinstance(expected, str) else expected)
                ),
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
