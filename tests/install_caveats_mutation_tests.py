#!/usr/bin/env python3
"""Opt-in mutation checks using private compiled copies, never live OS services.

Source files and the index are never edited. Each variant must compile, then
fail its regression fixture; artifacts preserve the exact source and output.
"""

import argparse
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
DESKTOP = ROOT / "native/platform/macos/desktop"


def replace_once(text, old, new):
    assert text.count(old) == 1, old
    return text.replace(old, new, 1)


def variants(source):
    replacements = [
        (
            "break-v1-wire-contract",
            'xpc_dictionary_set_uint64(value, "version", 1)',
            'xpc_dictionary_set_uint64(value, "version", 2)',
        ),
        (
            "skip_health_probe",
            'ops.exchange(@"status", launchDeadline, 0, [] {})',
            '@{@"ok" : @YES}',
        ),
        (
            "skip_registration_recovery",
            "ensureRegistration(ops, fingerprint, true, registeredThisCall)",
            "ensureRegistration(ops, fingerprint, false, registeredThisCall)",
        ),
        ("no_retry_after_recovery", "attempt < 2; ++attempt", "attempt < 1; ++attempt"),
        (
            "throttle_deadline_too_short",
            "constexpr double launchDeadline = 15.0",
            "constexpr double launchDeadline = 3.0",
        ),
        (
            "recover_fresh_registration",
            "attempt == 1 || registeredThisCall || justApproved",
            "attempt == 1 || (registeredThisCall && false) || justApproved",
        ),
        (
            "recover_immediately_after_approval",
            "attempt == 1 || registeredThisCall || justApproved",
            "attempt == 1 || registeredThisCall || (justApproved && false)",
        ),
        (
            "forget_recovery_across_calls",
            "ops.state->recoveredFingerprints.insert(key).second",
            "(ops.state->recoveredFingerprints.insert(key), true)",
        ),
        ("lose_approval_result", '@"code" : @"approval-required",', '@"code" : @"unavailable",'),
        ("skip_progress_probe", 'if (![action isEqual:@"status"]) {', "if (false) {"),
        (
            "long_deadline_before_progress",
            "static_cast<int64_t>(startTimeout * NSEC_PER_SEC)",
            "static_cast<int64_t>((startTimeout + 150) * NSEC_PER_SEC)",
        ),
        (
            "omit_operation_deadline_extension",
            "static_cast<int64_t>(operationTimeout * NSEC_PER_SEC)",
            "static_cast<int64_t>((operationTimeout * 0 + startTimeout) * NSEC_PER_SEC)",
        ),
        (
            "sent_nil_claims_unavailable",
            "value = result->value ?: (mutating ? uncertainMaintenance() : helperUnavailable());",
            "value = result->value ?: helperUnavailable();",
        ),
        (
            "sent_without_progress_claims_unavailable",
            "value = mutating ? uncertainMaintenance(timeout && inFlight) : helperUnavailable();",
            "value = (mutating && inFlight) ? uncertainMaintenance(timeout && inFlight) : helperUnavailable();",
        ),
        (
            "lose_inflight_timeout_distinction",
            "uncertainMaintenance(timeout && inFlight)",
            "uncertainMaintenance(timeout)",
        ),
        ("untrusted_nonroot_reply", "peerUID != 0", "peerUID == UINT32_MAX"),
        (
            "shorten_update_unregister_wait",
            "ops.waitForUnregister(done, 15.0)",
            "ops.waitForUnregister(done, 5.0)",
        ),
        (
            "lose_stopping_diagnosis",
            '@"code" : @"helper-stopping",',
            '@"code" : @"helper-unavailable",',
        ),
        (
            "hide_registration_error",
            '@"code" : @"helper-registration-failed",',
            '@"code" : @"helper-unavailable",',
        ),
        (
            "hide_app_identity_error",
            '@"code" : @"app-registration-failed",',
            '@"code" : @"helper-unavailable",',
        ),
        (
            "hide_incomplete_payload",
            '@"code" : @"incomplete-app",',
            '@"code" : @"helper-unavailable",',
        ),
        (
            "lose_failed_state_reset",
            "~PhaseReset() {\n            maintaining.store(false);\n        }",
            "~PhaseReset() {}",
        ),
        ("ignore_install_lock", "if (ops.busy())", "if (false)"),
        (
            "lose_fingerprint_refresh",
            "(force || ![ops.savedFingerprint() isEqual:fingerprint])",
            "(force)",
        ),
    ]
    yield "lose_denied_approval_fingerprint", replace_once(
        source,
        "ops.saveFingerprint(fingerprint);\n        observeApproval(*ops.state, SMAppServiceStatusRequiresApproval);",
        "observeApproval(*ops.state, SMAppServiceStatusRequiresApproval);",
    )
    yield "lose_denied_approval_transition", replace_once(
        source,
        "observeApproval(*ops.state, SMAppServiceStatusRequiresApproval);",
        "/* omit pending approval transition */",
    )
    for name, old, new in replacements:
        # Both stopping paths must retain the same actionable code.
        if name == "lose_stopping_diagnosis":
            assert source.count(old) == 2
            yield name, source.replace(old, new)
        else:
            yield name, replace_once(source, old, new)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/install-caveats-mutations")
    options = parser.parse_args()
    output = options.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    compiler = [
        "/usr/bin/clang++",
        "-std=c++20",
        "-fobjc-arc",
        "-mmacosx-version-min=14.2",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-UNDEBUG",
        "-I" + str(ROOT / "native/include"),
        "-I" + str(ROOT / "native/platform/macos/include"),
        "-I" + str(DESKTOP),
        "-I" + str(ROOT / "vendor/zcore/zcore/include"),
    ]
    results = []

    def check(name, source, fixture, code, frameworks, *, mutation=True, target=False):
        folder = output / name
        folder.mkdir(exist_ok=True)
        candidate = folder / source
        candidate.write_text(code)
        command = compiler + (["-DLOOPZ_IDENTITY_SET_TARGET=1"] if target else [])
        command += [str(ROOT / fixture), str(candidate)]
        for framework in frameworks:
            command += ["-framework", framework]
        command += ["-o", str(folder / "fixture")]
        build = subprocess.run(command, capture_output=True, text=True, timeout=60)
        (folder / "build.log").write_text(build.stdout + build.stderr)
        assert build.returncode == 0, (name, build.stderr)
        try:
            run = subprocess.run(
                [str(folder / "fixture")], capture_output=True, text=True, timeout=4
            )
            (folder / "run.log").write_text(run.stdout + run.stderr)
            rejected = run.returncode != 0
            status = run.returncode
        except subprocess.TimeoutExpired:
            assert mutation, name
            rejected, status = True, "timeout"
        assert rejected == mutation, (name, "survived" if mutation else "baseline failed")
        results.append({"name": name, "rejected": rejected, "exit": status})
        print(name, status, flush=True)

    client = (DESKTOP / "audio_maintenance_client.mm").read_text()
    fixture = "tests/editor/audio_maintenance_client_tests.mm"
    frameworks = ["Foundation", "ServiceManagement", "CoreServices"]
    check("baseline-current", "client.mm", fixture, client, frameworks, mutation=False)
    check("baseline-target", "client.mm", fixture, client, frameworks, mutation=False, target=True)
    for name, variant in variants(client):
        check(name, "client.mm", fixture, variant, frameworks)
    resource = (DESKTOP / "resources.mm").read_text()
    check(
        "signature-check-on-main",
        "resources.mm",
        "tests/editor/desktop_resource_tests.mm",
        replace_once(
            resource,
            "dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{",
            "dispatch_async(dispatch_get_main_queue(), ^{",
        ),
        ["AppKit", "WebKit", "Security"],
    )
    installation = (DESKTOP / "installation_setup.mm").read_text()
    check(
        "lose-persisted-activation-marker",
        "installation.mm",
        "tests/editor/installation_setup_tests.mm",
        replace_once(
            installation,
            'fs::exists(paths.support / "activation-required.plist")',
            "false",
        ),
        ["Foundation", "Security"],
    )
    # Run the actual JS regression suite against private module copies.
    original_module = (ROOT / "interface/src/installation.js").read_text()
    original_module = replace_once(
        original_module, 'from "./i18n.js"', f'from "{(ROOT / "interface/src/i18n.js").as_uri()}"'
    )
    activation_start = original_module.index("    if (state.installation?.activationRequired")
    activation_end = original_module.index("    if (\n        state.connected", activation_start)
    activation = original_module[activation_start:activation_end]
    before = original_module[:activation_start] + original_module[activation_end:]
    pos = before.index("    for (const status of")
    js_variants = [
        (
            "lose-activation-banner",
            replace_once(
                original_module, "state.installation?.activationRequired === true", "false"
            ),
        ),
        ("activation-hides-damage", before[:pos] + activation + before[pos:]),
    ]
    for name, module in js_variants:
        candidate = output / (name + ".mjs")
        candidate.write_text(module)
        suite = (ROOT / "interface/tests/installation.test.mjs").read_text()
        for relative in ("../src/model.js", "./fixtures.mjs"):
            uri = (ROOT / "interface/tests" / relative).resolve().as_uri()
            suite = replace_once(suite, f'"{relative}"', f'"{uri}"')
        suite = replace_once(suite, '"../src/installation.js"', f'"{candidate.as_uri()}"')
        test = output / (name + ".test.mjs")
        test.write_text(suite)
        run = subprocess.run(
            ["node", "--test", str(test)], capture_output=True, text=True, timeout=10
        )
        (output / (name + ".log")).write_text(run.stdout + run.stderr)
        assert run.returncode != 0, name
        results.append({"name": name, "rejected": True, "exit": run.returncode})

    # Bind native wrapper tests to the actual main/bridge call sites; also
    # mutation-check the requested documentation and orphan-copy fixes.
    contract_files = [
        "native/platform/macos/desktop/main.mm",
        "native/platform/macos/desktop/bridge.mm",
        "docs/uninstall.md",
        "interface/src/locales/copy.json",
    ]
    original = {name: (ROOT / name).read_text() for name in contract_files}
    main = original[contract_files[0]]
    start = main.index("    loopzValidateDesktopBundleAsync(loopzValidateDesktopBundle,")
    end = main.index("\n}", start)
    bridge = original[contract_files[1]]
    status_start = bridge.index('if ([action isEqual:@"status"])')
    status_end = bridge.index("if (state->installingAudio.exchange", status_start)
    status = bridge[status_start:status_end]
    contract_variants = [
        (
            "sync-gui-startup",
            contract_files[0],
            main[:start]
            + "    if (!loopzValidateDesktopBundle()) [NSApp terminate:nil];"
            + main[end:],
        ),
        (
            "status-blocked-on-setup",
            contract_files[1],
            bridge[:status_start]
            + status.replace(
                "dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)", "state->setupQueue"
            )
            + bridge[status_end:],
        ),
        (
            "omit-legacy-bridge-cleanup",
            contract_files[2],
            original[contract_files[2]].replace(
                "   sudo rm -f /Library/LaunchDaemons/com.lexasoft.loopz.bridge.plist\n", ""
            ),
        ),
        (
            "omit-separate-driver-boundary",
            contract_files[2],
            original[contract_files[2]].replace(
                "/Library/Audio/Plug-Ins/HAL/LoopZRoutingAudio.driver", "separate driver"
            ),
        ),
        (
            "restore-orphan-copy",
            contract_files[3],
            original[contract_files[3]].replace(
                "{",
                '{"Audio components installed. Choose Finish audio setup to activate the driver.": ["ru", "zh"],',
                1,
            ),
        ),
    ]
    for name, changed_file, content in contract_variants:
        folder = output / name
        for file, source in original.items():
            candidate = folder / file
            candidate.parent.mkdir(parents=True, exist_ok=True)
            candidate.write_text(content if file == changed_file else source)
        run = subprocess.run(
            [
                "python3",
                str(ROOT / "tests/install_caveats_contract_tests.py"),
                "--root",
                str(folder),
            ],
            capture_output=True,
            text=True,
            timeout=10,
        )
        (folder / "run.log").write_text(run.stdout + run.stderr)
        assert run.returncode != 0, name
        results.append({"name": name, "rejected": True, "exit": run.returncode})
    (output / "result.json").write_text(json.dumps(results, indent=2) + "\n")
    print("PASS:", len(results) - 2, "mutations rejected; current and target baselines passed")


if __name__ == "__main__":
    main()
