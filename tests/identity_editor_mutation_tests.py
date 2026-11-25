#!/usr/bin/env python3
"""Compile behavioral mutations across editor policy, BTM, bridge and login.

Only isolated native fixture executables run. Every changed source is restored
byte-for-byte, including after a failed build or assertion.
"""
import argparse
import difflib
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
DESKTOP = "native/platform/macos/desktop/"
# name -> (source, native fixture target, original, replacement)
MUTATIONS = {
    "helper_failure_uses_completed_notice": (
        "identity_account.mm",
        "identity-editor",
        'if ([state isEqual:@"legacy-items-remain"] &&',
        'if (false && [state isEqual:@"legacy-items-remain"] &&',
    ),
    "remembered_legacy_refusal_retried": (
        "identity_account.mm",
        "identity-editor",
        "observeOnly = observeOnly || refusedBefore;",
        "observeOnly = observeOnly || false;",
    ),
    "legacy_eperm_becomes_failure": (
        "login.mm",
        "login-adapter",
        "error.code == 1 || error.code == kSMErrorJobNotFound || error.code == 113",
        "false || error.code == kSMErrorJobNotFound || error.code == 113",
    ),
    "healthy_completion_keeps_pending": (
        "identity_account.mm",
        "identity-editor",
        'op_.checkpoint(@"E6-retirement-recorded");\n    std::filesystem::remove(op_.pending);',
        'op_.checkpoint(@"E6-retirement-recorded");\n    if (remains) std::filesystem::remove(op_.pending);',
    ),
    "recover_ok_becomes_failed": (
        "identity_account.mm",
        "identity-editor",
        'NSString* state = ok ? @"identity-restored" : result[@"code"] ?: @"failed";',
        'NSString* state = result[@"code"] ?: @"failed";',
    ),
    "rollback_choice_gate_removed": (
        "identity_account.mm",
        "identity-editor",
        "if (failedAttempt && !recovery &&",
        "if (false && failedAttempt && !recovery &&",
    ),
    "rollback_retry_cap_removed": (
        "identity_account.mm",
        "identity-editor",
        'if (failedAttempt && !recovery &&\n        ([failedAttempt[@"attemptCount"] integerValue] >= 2',
        'if (failedAttempt && !recovery &&\n        ([failedAttempt[@"attemptCount"] integerValue] >= 200',
    ),
    "missing_registration_intent": (
        "identity_account.mm",
        "identity-editor",
        'pending_[@"registeredTarget"] = @YES;',
        'pending_[@"registeredTarget"] = @NO;',
    ),
    "login_approval_blocks_flip": (
        "identity_account.mm",
        "identity-editor",
        'if (status == 2) {\n        step(2, @"needs-approval");',
        'if (status == 2) {\n        throw std::runtime_error("approval blocks");\n        step(2, @"needs-approval");',
    ),
    "missing_lsregister_retry": (
        "identity_account.mm",
        "identity-editor",
        "if (status == 0) {",
        "if (false && status == 0) {",
    ),
    "waiver_applies_to_other_kind": (
        "identity_account.mm",
        "identity-editor",
        '![model_[@"consentWaived"][kind] isEqual:@YES])\n            [missing addObject:kind];',
        '![model_[@"consentWaived"] count])\n            [missing addObject:kind];',
    ),
    "consent_gate_removed": (
        "identity_account.mm",
        "identity-editor",
        "if (missing.count) {",
        "if (false && missing.count) {",
    ),
    "notfound_registration_not_rolled_back": (
        "identity_account.mm",
        "identity-editor",
        '|| [pending_[@"targetBefore"] intValue] == 3',
        "|| false",
    ),
    "legacy_login_not_retired": (
        "identity_account.mm",
        "identity-editor",
        "op_.loginChange(true, false);",
        "(void)0;",
    ),
    "final_helper_result_replayed": (
        "identity_account.mm",
        "identity-editor",
        "NSDictionary* result = op_.helper(message);",
        "op_.helper(message);\n    NSDictionary* result = op_.helper(message);",
    ),
    "account_finish_checks_wrong_marker": (
        "identity_account.mm",
        "identity-editor",
        'result[accountFinish ? @"accountDataMigrated" : @"identityMigrated"]',
        'result[accountFinish ? @"identityMigrated" : @"identityMigrated"]',
    ),
    "nonfinal_reply_loses_pending": (
        "identity_account.mm",
        "identity-editor",
        "retireHelper(result);",
        "std::filesystem::remove(op_.pending); pending_ = nil; retireHelper(result);",
    ),
    "retire_without_matching_login_choice": (
        "identity_account.mm",
        "identity-editor",
        "op_.loginStatus(false) != 1",
        "op_.loginStatus(false) == 3",
    ),
    "prepared_recover_admitted": (
        "identity_account.mm",
        "identity-editor",
        'if (recovery && [pending_[@"phase"] isEqual:@"prepared"])',
        'if (false && recovery && [pending_[@"phase"] isEqual:@"prepared"])',
    ),
    "unverified_commit_cancelled_as_prepared": (
        "identity_account.mm",
        "identity-editor",
        'identityEditorMachineVerified(result) ? @"committed" : @"committed-pending-proof"',
        'identityEditorMachineVerified(result) ? @"committed" : @"prepared"',
    ),
    "invalid_pending_not_quarantined": (
        "identity_account.mm",
        "identity-editor",
        "std::filesystem::rename(op_.pending, aside);",
        "(void)aside;",
    ),
    "migration_flag_is_commit_proof": (
        "identity_account.mm",
        "identity-editor",
        '[result[@"identityMachineMigrated"] isEqual:@YES] &&',
        '[result[@"identityMigrated"] isEqual:@YES] &&',
    ),
    "valid_large_pending_quarantined": (
        "identity_account.mm",
        "identity-editor",
        "NSMutableDictionary* editorPending(const std::filesystem::path& path) {"
        + chr(10)
        + "    NSDictionary* value = checkedAccountEngineJob(path, 32 * 1024 * 1024);",
        "NSMutableDictionary* editorPending(const std::filesystem::path& path) {"
        + chr(10)
        + "    NSDictionary* value = checkedAccountEngineJob(path);",
    ),
    "gate_off_login_demands_verifier": (
        "login.mm",
        "login-adapter",
        "if (migrationEnabled && !adapterAvailable(ops, true))",
        "if ((migrationEnabled || ops.installed()) && !adapterAvailable(ops, true))",
    ),
    "login_verifier_not_cached": (
        "login.mm",
        "login-adapter",
        "ops.state->checked = true;",
        "ops.state->checked = false;",
    ),
    "legacy_registration_allowed": (
        "login.mm",
        "login-adapter",
        "(legacy && enabled)",
        "(false && legacy && enabled)",
    ),
    "capture_kind_not_mapped": (
        "login.mm",
        "login-adapter",
        '[kind isEqual:@"application-capture"] ? @"applicationCapture" : kind',
        '[kind isEqual:@"application-capture"] ? @"application-capture" : kind',
    ),
    "login_register_error_ignored": (
        "login.mm",
        "login-adapter",
        "if (!ok && !(error.code == kSMErrorJobNotFound && !enabled))",
        "if (false && !ok && !(error.code == kSMErrorJobNotFound && !enabled))",
    ),
    "bridge_accepts_unknown_fields": (
        "bridge.mm",
        "identity-bridge",
        "body.count != 3 ||",
        "body.count < 3 ||",
    ),
    "bridge_skips_boundary_validator": (
        "bridge.mm",
        "identity-bridge",
        "if (NSDictionary* invalid = validateIdentityMigrationBridgeRequest(body))",
        "if (NSDictionary* invalid = nil)",
    ),
    "gate_off_bridge_adds_state": (
        "bridge.mm",
        "identity-bridge",
        "if (!enabled)\n        return base;",
        "if (false && !enabled)\n        return base;",
    ),
    "gate_off_login_suppressed": (
        "login_main.mm",
        "login-launch",
        "if (migrationEnabled && targetBuild)",
        "if (migrationEnabled || targetBuild)",
    ),
    "root_pending_login_not_suppressed": (
        "login_main.mm",
        "login-launch",
        "if (ops.rootPending())",
        "if (false && ops.rootPending())",
    ),
    "target_login_suppressed_after_commit": (
        "login_main.mm",
        "login-launch",
        "ops.machineReceipt() && (ops.legacyLabel() || ops.legacyAccountJob())",
        "ops.machineReceipt()",
    ),
    "login_receipt_owner_ignored": ("login_main.mm", "login-launch", "info.st_uid == 0", "true"),
    "legacy_login_label_not_recognized": (
        "login_main.mm",
        "login-launch",
        "std::string_view(label) == LOOPZ_ID_LEGACY_LOGIN_JOB_LABEL",
        "std::string_view(label) == LOOPZ_ID_TARGET_LAUNCHD_LABELS_LOGIN",
    ),
    "account_finish_recovery_marker_rejected": (
        "identity_account.mm",
        "identity-editor",
        '(accountFinish && [result[@"identityMigrated"] isEqual:@YES])',
        '(false && accountFinish && [result[@"identityMigrated"] isEqual:@YES])',
    ),
    "setup_retirement_waits_for_login_approval": (
        "identity_account.mm",
        "identity-editor",
        "// Shared Setup retirement never waits for Login Item approval.\n            retireHelper(proof);",
        "// Shared Setup retirement never waits for Login Item approval.\n            (void)proof;",
    ),
    "failed_reply_commit_hint_ignored": (
        "identity_account.mm",
        "identity-editor",
        '!identityEditorMachineVerified(result) && [result[@"identityMigrated"] isEqual:@YES];',
        '[result[@"ok"] isEqual:@YES] && !identityEditorMachineVerified(result) && [result[@"identityMigrated"] isEqual:@YES];',
    ),
}


def command(arguments, destination):
    result = subprocess.run(arguments, cwd=ROOT, capture_output=True, timeout=180)
    destination.write_bytes(result.stdout + result.stderr)
    return result.returncode


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--build", type=Path, default=ROOT / "build/release")
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/wp6-review-mutations")
    parser.add_argument("--only", nargs="+", choices=sorted(MUTATIONS))
    args = parser.parse_args()
    if args.only:
        selected = {name: MUTATIONS[name] for name in args.only}
        MUTATIONS.clear()
        MUTATIONS.update(selected)
    args.output.mkdir(parents=True, exist_ok=True)
    sources = {name: ROOT / DESKTOP / name for name, *_ in MUTATIONS.values()}
    originals = {name: path.read_bytes() for name, path in sources.items()}
    targets = sorted({target for _, target, *_ in MUTATIONS.values()})
    results, restored = [], {}

    def build_fixture(target, source, log):
        full_target = "loopz-" + target + "-tests"
        objects = args.build / "tests/editor/CMakeFiles" / (full_target + ".dir")
        for obj in objects.rglob(source + ".o"):
            obj.unlink()  # Force every mutant to compile despite timestamp coalescing.
        return command(
            ["cmake", "--build", str(args.build), "--target", full_target, "--parallel", "4"], log
        )

    def test_fixture(target, log):
        return command([str(args.build / ("loopz-" + target + "-tests"))], log)

    try:
        for target in targets:
            source = next(name for name, t, *_ in MUTATIONS.values() if t == target)
            assert build_fixture(target, source, args.output / f"baseline-{target}-build.log") == 0
            assert test_fixture(target, args.output / f"baseline-{target}-test.log") == 0
        for name, (source, target, old, new) in MUTATIONS.items():
            text = originals[source].decode()
            assert text.count(old) == 1, (name, text.count(old))
            mutant = text.replace(old, new, 1)
            (args.output / f"{name}.patch").write_text(
                "".join(
                    difflib.unified_diff(
                        text.splitlines(True), mutant.splitlines(True), fromfile=source, tofile=name
                    )
                )
            )
            sources[source].write_text(mutant)
            built = build_fixture(target, source, args.output / f"{name}-build.log")
            tested = test_fixture(target, args.output / f"{name}-test.log") if built == 0 else None
            detected = built == 0 and tested != 0
            results.append(
                {
                    "name": name,
                    "source": source,
                    "target": target,
                    "build": built,
                    "test": tested,
                    "detected": detected,
                }
            )
            print(f"{name}: {'detected' if detected else 'FAILED'}", flush=True)
            sources[source].write_bytes(originals[source])
    finally:
        for source, path in sources.items():
            path.write_bytes(originals[source])
        for target in targets:
            source = next(name for name, t, *_ in MUTATIONS.values() if t == target)
            built = build_fixture(target, source, args.output / f"restored-{target}-build.log")
            tested = (
                test_fixture(target, args.output / f"restored-{target}-test.log")
                if built == 0
                else None
            )
            restored[target] = {"build": built, "test": tested}
        hashes = {
            name: {
                "before": hashlib.sha256(originals[name]).hexdigest(),
                "after": hashlib.sha256(path.read_bytes()).hexdigest(),
            }
            for name, path in sources.items()
        }
        (args.output / "report.json").write_text(
            json.dumps({"sources": hashes, "mutations": results, "restored": restored}, indent=2)
            + "\n"
        )
    assert all(h["before"] == h["after"] for h in hashes.values())
    assert all(r["build"] == r["test"] == 0 for r in restored.values())
    assert len(results) == len(MUTATIONS) and all(row["detected"] for row in results)


if __name__ == "__main__":
    main()
