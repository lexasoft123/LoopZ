#!/usr/bin/env python3
"""Opt-in regression mutations in private copies; no installs or live HAL calls."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import shlex
import subprocess

ROOT = Path(__file__).resolve().parents[1]
DESKTOP = ROOT / "native/platform/macos/desktop"
INVENTORY = ROOT / "native/platform/macos/device_inventory.mm"


def replace(source, old, new):
    assert source.count(old) == 1, (old, source.count(old))
    return source.replace(old, new, 1)


def absolute_includes(source, parent, overrides=None):
    overrides = overrides or {}

    def include(match):
        path = (parent / match[1]).resolve()
        return '#include "' + str(overrides.get(path, path)) + '"'

    return re.sub(r'#include "([^"]+)"', include, source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/caveats2-mutations")
    parser.add_argument(
        "--browser", action="store_true", help="Also mutation-check the real headless UI fixture"
    )
    parser.add_argument(
        "--browser-only",
        action="store_true",
        help="Run only browser mutations after a completed native audit",
    )
    parser.add_argument("--filter", help="Run only cases matching this regular expression")
    args = parser.parse_args()
    args.browser = args.browser or args.browser_only
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    build = ROOT / "build/caveats-current"
    common = [
        "/usr/bin/clang++",
        "-std=c++20",
        "-fobjc-arc",
        "-fblocks",
        "-mmacosx-version-min=14.2",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-UNDEBUG",
        "-I" + str(ROOT / "native/include"),
        "-I" + str(ROOT / "native/platform/macos/include"),
        "-I" + str(ROOT / "vendor/zcore/zcore/include"),
        "-I" + str(DESKTOP),
    ]
    results = []

    def run(name, command, mutation, cwd=None):
        folder = output / name
        folder.mkdir(exist_ok=True)
        completed = subprocess.run(command, capture_output=True, text=True, timeout=90, cwd=cwd)
        (folder / "run.log").write_text(completed.stdout + completed.stderr)
        assert (completed.returncode != 0) == mutation, (name, completed.returncode)
        results.append({"name": name, "mutationRejected": mutation, "exit": completed.returncode})
        print(name, completed.returncode, flush=True)

    def compile_and_run(name, command, mutation, arguments=()):
        folder = output / name
        completed = subprocess.run(command, capture_output=True, text=True, timeout=90)
        (folder / "build.log").write_text(completed.stdout + completed.stderr)
        assert completed.returncode == 0, (name, completed.stderr)
        run(name, [str(folder / "fixture"), *arguments], mutation)

    inventory = INVENTORY.read_text()
    fake_path = ROOT / "tests/editor/device_inventory_notifications_tests.mm"
    fake = fake_path.read_text()
    inventory_variants = [
        ("inventory-baseline", inventory, False),
        ("idle-reads-again", replace(inventory, "if (cached_ && !dirty_)", "if (false)"), True),
        (
            "ignore-system-notifications",
            replace(inventory, "if (generation != observedChanges_)", "if (false)"),
            True,
        ),
        (
            "ignore-device-notifications",
            replace(inventory, "if (cached.observed != revision)", "if (!cached.observed)"),
            True,
        ),
        (
            "discard-unchanged-device-cache",
            replace(inventory, "if (cached.observed != revision)", "if (true)"),
            True,
        ),
    ]
    inventory_variants += [
        (
            "background-idle-reads-again",
            replace(inventory, "(!cached_ || dirty_)", "(!cached_ || true)"),
            True,
        ),
        (
            "recycled-object-keeps-stale-uid",
            replace(
                inventory,
                "if (!cached.info.uid.empty() && admittedUid != cached.info.uid)",
                "if (false)",
            ),
            True,
        ),
    ]
    inventory_variants += [
        (
            "lose-failure-retry",
            replace(inventory, "if (retryAt_ && now >= retryAt_)", "if (false)"),
            True,
        ),
        (
            "lose-exponential-backoff",
            replace(inventory, "std::min<uint64_t>(retryDelay_ * 2, 30000)", "uint64_t{2000}"),
            True,
        ),
        (
            "retry-keeps-native-cache",
            replace(inventory, "nativeInvalidate_();", "(void)nativeInvalidate_;"),
            True,
        ),
        (
            "local-write-keeps-native-cache",
            replace(
                inventory,
                "nativeInvalidateTarget_(uid);",
                "(void)uid;",
            ),
            True,
        ),
        (
            "bad-listener-hides-healthy-devices",
            replace(
                inventory,
                "retryNeeded = true;",
                "throw;",
            ),
            True,
        ),
        (
            "inspect-private-capture-aggregates",
            replace(inventory, "|| privateAggregate(object)", "|| false"),
            True,
        ),
    ]
    inventory_variants += [
        (
            "write-invalidates-all-devices",
            replace(
                inventory,
                "nativeInvalidateTarget_(uid);",
                "(static_cast<void>(uid), nativeInvalidate_());",
            ),
            True,
        ),
        (
            "notifications-discard-inflight-results",
            replace(
                inventory,
                "if (async_ && discardInFlight)",
                "if (async_ && (discardInFlight || true))",
            ),
            True,
        ),
        (
            "notifications-lose-followup",
            replace(
                inventory, "dirty_ = completed->revision != refreshRevision_;", "dirty_ = false;"
            ),
            True,
        ),
        (
            "notification-keeps-long-backoff",
            replace(
                inventory,
                "retryDelay_ = 2000; // A real change starts a fresh failure-recovery budget.",
                "/* retain old failure budget */",
            ),
            True,
        ),
        (
            "invalidate-resets-backoff",
            replace(
                inventory,
                "void DeviceInventory::invalidate() noexcept {",
                "void DeviceInventory::invalidate() noexcept { retryDelay_ = 2000;",
            ),
            True,
        ),
        (
            "leak-native-listeners-on-teardown",
            replace(
                inventory,
                "~NativeMetadata() {\n        remove(systemWatches_);",
                "~NativeMetadata() {\n        /* lose native system listener removal */",
            ),
            True,
        ),
    ]
    inventory_variants += [
        (
            "expected-mismatch-keeps-stale-cache",
            inventory.replace("throw DeviceBufferValueChanged(", "throw std::runtime_error("),
            True,
        ),
        (
            "catalog-failure-loses-target-invalidation",
            replace(
                inventory,
                "std::set<std::string> invalidated;\n        {\n            std::lock_guard lock(invalidationMutex_);\n            invalidated.swap(invalidatedUids_);\n        }",
                "",
            ).replace(
                "// The picker uses counts",
                "std::set<std::string> invalidated; { std::lock_guard lock(invalidationMutex_); invalidated.swap(invalidatedUids_); }\n        // The picker uses counts",
            ),
            True,
        ),
        (
            "service-restart-keeps-dead-listeners",
            replace(
                inventory,
                "return changes_->restarted.load() + resetListeners_.load();",
                "return resetListeners_.load();",
            ),
            True,
        ),
        (
            "retry-keeps-dead-listeners",
            replace(inventory, "resetListeners_.fetch_add(1);", "/* keep dead listeners */"),
            True,
        ),
        (
            "desktop-loses-safety-refresh",
            replace(
                inventory,
                "safetyEnabled_(safety == SafetyRefresh::DesktopIdle)",
                "safetyEnabled_((void(safety), false))",
            ),
            True,
        ),
        (
            "aggregate-privacy-fails-open",
            replace(
                inventory,
                'throw std::runtime_error("Aggregate device privacy metadata is unavailable");',
                "return false;",
            ),
            True,
        ),
        (
            "soft-refresh-hides-usable-cache",
            replace(
                inventory,
                '@(cacheUsableDuringRefresh_ && [cached_[@"devicesFresh"] isEqual:@YES])',
                "@NO",
            ),
            True,
        ),
    ]
    inventory_variants += [
        (
            "desktop-probe-forces-idle-metadata",
            replace(inventory, "if (safetyMismatch_ && safetyMismatch_())", "if (true)"),
            True,
        ),
        (
            "desktop-probe-loses-catalog-recovery",
            replace(inventory, "if (safetyMismatch_ && safetyMismatch_())", "if (false)"),
            True,
        ),
        (
            "desktop-probe-loses-default-recovery",
            replace(
                inventory,
                "input != observedDefaultInput_ || output != observedDefaultOutput_ ||",
                "false ||",
            ),
            True,
        ),
    ]
    notification_link = shlex.split(
        (build / "tests/editor/CMakeFiles/loopz-device-notification-tests.dir/link.txt").read_text()
    )
    notification_archives = [
        str((build / "tests/editor" / token).resolve())
        for token in notification_link
        if token.endswith(".a")
    ]
    inventory_variants += [
        ("v2-rejects-notification-refresh", inventory, True),
        (
            "missing-input-property-hides-device",
            replace(
                inventory,
                "if (!AudioObjectHasProperty(object, &address))\n        return 0;",
                'if (!AudioObjectHasProperty(object, &address))\n        throw std::runtime_error("Missing property");',
            ),
            True,
        ),
        (
            "dead-device-remains-available",
            replace(
                inventory,
                "if (read(object, kAudioDevicePropertyDeviceIsAlive, alive) && !alive)",
                "if (read(object, kAudioDevicePropertyDeviceIsAlive, alive) && false)",
            ),
            True,
        ),
    ]
    for name, source, mutation in [] if args.browser_only else inventory_variants:
        if args.filter and not re.search(args.filter, name):
            continue
        folder = output / name
        folder.mkdir(exist_ok=True)
        candidate = folder / "inventory.mm"
        candidate.write_text(absolute_includes(source, INVENTORY.parent))
        fixture = folder / "fixture.mm"
        fixture.write_text(absolute_includes(fake, fake_path.parent, {INVENTORY: candidate}))
        extra = []
        if name == "v2-rejects-notification-refresh":
            settings_path = ROOT / "native/platform/macos/device_settings.mm"
            settings_candidate = folder / "settings.mm"
            settings_candidate.write_text(
                absolute_includes(
                    replace(
                        settings_path.read_text(),
                        'if (![self.latest[@"devicesFresh"] boolValue])',
                        'if (![self.latest[@"devicesFresh"] boolValue] || [self.latest[@"devicesRefreshing"] boolValue])',
                    ),
                    settings_path.parent,
                )
            )
            extra = [str(settings_candidate)]
        compile_and_run(
            name,
            common
            + [str(fixture)]
            + extra
            + notification_archives
            + [
                "-framework",
                "Foundation",
                "-framework",
                "CoreAudio",
                "-framework",
                "CoreFoundation",
                "-framework",
                "AudioToolbox",
                "-o",
                str(folder / "fixture"),
            ],
            mutation,
        )

    maintenance_path = DESKTOP / "audio_maintenance.mm"
    header_path = DESKTOP / "audio_maintenance.hpp"
    injection_path = DESKTOP / "audio_maintenance_testing.hpp"
    fixture_path = ROOT / "tests/editor/audio_maintenance_tests.mm"
    maintenance, header = maintenance_path.read_text(), header_path.read_text()
    variants = [
        ("maintenance-baseline", maintenance, header, False),
        (
            "lose-rollback-result",
            replace(
                maintenance,
                "throw AudioMaintenanceRolledBack(cause.what());",
                "throw std::runtime_error(cause.what());",
            ),
            header,
            True,
        ),
        (
            "rollback-claims-success",
            maintenance,
            replace(header, '@"ok" : @NO,', '@"ok" : @YES,'),
            True,
        ),
        (
            "rollback-loses-code",
            maintenance,
            replace(header, '@"audio-update-rolled-back"', '@"audio-maintenance-failed"'),
            True,
        ),
        (
            "repair-loses-verification-result",
            replace(
                maintenance,
                '@"code" : @"audio-components-verified",',
                '@"code" : @"audio-components-unknown",',
            ),
            header,
            True,
        ),
    ]
    libraries = [
        build / "native/platform/macos/desktop/libloopz_audio_maintenance.a",
        build / "native/platform/macos/desktop/libloopz_desktop_session.a",
        build / "native/platform/macos/libloopz_route_store.a",
        build / "native/core/libloopz_core.a",
        build / "cmake/zcore/zcore/libzcore_routing.a",
        build / "cmake/zcore/zcore/libzcore_routing_callback.a",
        build / "cmake/zcore/zcore/libzdsp_runtime.a",
    ]
    variants += [
        (
            "unbounded-restore-diagnostic",
            replace(maintenance, "data.length <= 24576", "data.length <= 4000000"),
            header,
            True,
        ),
        (
            "lose-restore-check-diagnostics",
            replace(
                maintenance, "lastDiagnostic = diagnosticJSON(diagnostic);", 'lastDiagnostic = "";'
            ),
            header,
            True,
        ),
        (
            "lose-last-source-errors",
            replace(maintenance, '@"sources" : sources,', '@"sources" : @[], '),
            header,
            True,
        ),
        ("claim-consent-rollback-before-recovery", maintenance, header, True),
        (
            "lose-consent-rollback-certification",
            replace(
                maintenance,
                "consent.rollbackCompleted = true;",
                "consent.rollbackCompleted = false;",
            ),
            header,
            True,
        ),
    ]
    variants += [
        (
            "unbounded-raw-rollback-cause",
            maintenance,
            replace(header, "std::min<size_t>(bytes.size(), 24576)", "bytes.size()"),
            True,
        ),
        (
            "invalid-utf8-becomes-nil-reply",
            maintenance,
            replace(header, "if (!value)", "if (false)"),
            True,
        ),
        (
            "malformed-restore-fields-escape",
            replace(
                maintenance,
                "if (!validRestoreStatus(state) || !validRestoreStatus(expected, false))",
                "if (validRestoreStatus(state) && validRestoreStatus(expected, false) && false)",
            ),
            header,
            True,
        ),
        ("raw-diagnostic-in-main-status", maintenance, header, True),
        (
            "lose-permission-recovery-instruction",
            maintenance,
            replace(header, '@"detail" : permissionChanged', '@"detail" : false'),
            True,
        ),
    ]
    variants += [
        (
            "diagnostic-splits-utf8",
            maintenance,
            replace(
                header,
                "while (length && (static_cast<unsigned char>(bytes[length]) & 0xc0) == 0x80)",
                "while (false)",
            ),
            True,
        ),
        (
            "detail-splits-surrogate",
            maintenance,
            replace(
                header,
                "return [value substringToIndex:end];",
                "return [value substringToIndex:(void(end), limit)];",
            ),
            True,
        ),
    ]
    for name, source, hpp, mutation in [] if args.browser_only else variants:
        if args.filter and not re.search(args.filter, name):
            continue
        folder = output / name
        folder.mkdir(exist_ok=True)
        overrides = {
            header_path: folder / header_path.name,
            injection_path: folder / injection_path.name,
        }
        overrides[header_path].write_text(hpp)
        overrides[injection_path].write_text(
            absolute_includes(injection_path.read_text(), DESKTOP, overrides)
        )
        candidate = folder / "maintenance.mm"
        candidate.write_text(absolute_includes(source, DESKTOP, overrides))
        fixture = folder / "fixture.mm"
        fixture.write_text(
            absolute_includes(fixture_path.read_text(), fixture_path.parent, overrides)
        )
        service = (DESKTOP / "audio_maintenance_service.mm").read_text()
        if name == "claim-consent-rollback-before-recovery":
            service = replace(service, "consent && consent->rollbackCompleted", "consent")
        if name == "raw-diagnostic-in-main-status":
            service = replace(
                service,
                'const bool restoration = cause.find("Restore diagnostic:") != std::string::npos;',
                "const bool restoration = false;",
            )
        service_path = folder / "service.mm"
        service_path.write_text(absolute_includes(service, DESKTOP, overrides))
        command = common + [
            str(fixture),
            str(candidate),
            str(service_path),
            str(DESKTOP / "identity_account.mm"),
        ]
        command += [str(path) for path in libraries]
        for framework in ["Foundation", "Security", "CoreAudio", "ServiceManagement"]:
            command += ["-framework", framework]
        command += ["-o", str(folder / "fixture")]
        compile_and_run(name, command, mutation)

    settings_path = ROOT / "native/platform/macos/device_settings.mm"
    settings_fixture = ROOT / "tests/editor/device_settings_tests.mm"
    settings = settings_path.read_text()
    link_tokens = shlex.split(
        (build / "tests/editor/CMakeFiles/loopz-device-settings-tests.dir/link.txt").read_text()
    )
    archives = [
        str((build / "tests/editor" / token).resolve())
        for token in link_tokens
        if token.endswith(".a")
    ]
    settings_variants = [
        ("settings-backoff-baseline", settings, False),
        (
            "settings-writes-every-two-seconds",
            replace(settings, "if (now < writeRetryAt[uid])", "if (false)"),
            True,
        ),
    ]
    settings_variants += [
        (
            "explicit-v2-keeps-write-backoff",
            replace(
                settings,
                "self.writeRetryAt.erase(uid);\n            self.writeRetryDelay.erase(uid);",
                "(void)uid; /* preserve old backoff */",
            ),
            True,
        ),
    ]
    for name, source, mutation in [] if args.browser_only else settings_variants:
        if args.filter and not re.search(args.filter, name):
            continue
        folder = output / name
        folder.mkdir(exist_ok=True)
        candidate = folder / "settings.mm"
        candidate.write_text(absolute_includes(source, settings_path.parent))
        fixture = folder / "fixture.mm"
        fixture.write_text(absolute_includes(settings_fixture.read_text(), settings_fixture.parent))
        command = common + [str(fixture), str(candidate)] + archives
        for framework in ["Foundation", "CoreAudio", "CoreFoundation", "AudioToolbox"]:
            command += ["-framework", framework]
        command += ["-o", str(folder / "fixture")]
        compile_and_run(name, command, mutation)

    runtime_path = ROOT / "native/platform/macos/engine_runtime.cpp"
    runtime_fixture = ROOT / "tests/platform/macos/engine_runtime_tests.cpp"
    runtime = runtime_path.read_text()
    runtime_link = shlex.split(
        (build / "tests/CMakeFiles/loopz-engine-runtime-tests.dir/link.txt").read_text()
    )
    runtime_archives = [
        str((build / "tests" / token).resolve()) for token in runtime_link if token.endswith(".a")
    ]
    runtime_variants = [
        ("engine-recovery-baseline", runtime, False),
        (
            "engine-notifications-force-inventory",
            replace(runtime, ": InventoryRefresh::Observe);", ": InventoryRefresh::Force);"),
            True,
        ),
    ]
    runtime_variants += [
        ("settings-notifications-force-retry", runtime, True),
        (
            "engine-settings-clock-ignored",
            replace(
                runtime,
                "self.options.deviceSettingsClock ? self.options.deviceSettingsClock()\n                                                              : now",
                "now",
            ),
            True,
        ),
    ]
    for name, source, mutation in [] if args.browser_only else runtime_variants:
        if args.filter and not re.search(args.filter, name):
            continue
        folder = output / name
        folder.mkdir(exist_ok=True)
        candidate = folder / "runtime.cpp"
        candidate.write_text(source)
        fixture = folder / "fixture.cpp"
        fixture.write_text(runtime_fixture.read_text())
        extra = []
        if name == "settings-notifications-force-retry":
            settings_candidate = folder / "settings.mm"
            settings_candidate.write_text(
                absolute_includes(
                    replace(
                        settings,
                        "if (refresh == InventoryRefresh::Force)",
                        "if ((void(refresh), true))",
                    ),
                    settings_path.parent,
                )
            )
            extra = [str(settings_candidate)]
        command = common + [str(fixture), str(candidate)] + extra + runtime_archives
        for framework in [
            "Foundation",
            "CoreAudio",
            "CoreFoundation",
            "AudioToolbox",
            "AppKit",
            "AVFoundation",
        ]:
            command += ["-framework", framework]
        command += ["-o", str(folder / "fixture")]
        compile_and_run(name, command, mutation, ["--recovery-inventory"])

    bridge_path = DESKTOP / "bridge.mm"
    bridge = bridge_path.read_text()
    bridge_variants = [
        ("bridge-inventory-baseline", bridge, False),
        (
            "bridge-discards-desktop-inventory",
            replace(
                bridge,
                "? [hardware mutableCopy]",
                "? (state->inventory.snapshot(now), [hardware mutableCopy])",
            ),
            True,
        ),
    ]
    for name, source, mutation in [] if args.browser_only else bridge_variants:
        if args.filter and not re.search(args.filter, name):
            continue
        folder = output / name
        destination = folder / "native/platform/macos/desktop/bridge.mm"
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(source)
        run(
            name,
            [
                "python3",
                str(ROOT / "tests/install_caveats_contract_tests.py"),
                "--root",
                str(folder),
                "DispatchContracts.test_engine_hardware_skips_desktop_inventory",
            ],
            mutation,
        )

    # The actual rendering/localization regression runs against isolated source
    # trees, using the pinned worktree dependencies read-only.
    jsx = (ROOT / "interface/src/AudioSetup.jsx").read_text()
    copy_variants = [
        ("copy-baseline", jsx, False),
        (
            "restore-migration-jargon",
            jsx.replace(
                "LoopZ keeps using the current audio engine for this setup. You do not need to do anything.",
                "Engine migration is pending consent verification.",
            ),
            True,
        ),
        ("expand-technical-details", replace(jsx, "<details>", "<details open>"), True),
        (
            "lose-retained-state-after-relaunch",
            replace(
                jsx, "(needsActivation && state.installation?.updateAvailable === true)", "false"
            ),
            True,
        ),
    ]
    for name, source, mutation in [] if args.browser_only else copy_variants:
        if args.filter and not re.search(args.filter, name):
            continue
        folder = output / name
        folder.mkdir(exist_ok=True)
        shutil.copytree(ROOT / "interface/src", folder / "src", dirs_exist_ok=True)
        (folder / "src/AudioSetup.jsx").write_text(source)
        shutil.copy(ROOT / "interface/package.json", folder / "package.json")
        (folder / "tests").mkdir(exist_ok=True)
        shutil.copy(
            ROOT / "interface/tests/audio-setup.test.mjs", folder / "tests/audio-setup.test.mjs"
        )
        dependencies = folder / "node_modules"
        if not dependencies.exists():
            dependencies.symlink_to(ROOT / "interface/node_modules", target_is_directory=True)
        run(name, ["node", "--test", str(folder / "tests/audio-setup.test.mjs")], mutation)
    if args.browser:
        browser_variants = [
            ("browser-baseline", jsx, False),
            (
                "retained-update-claims-new-components",
                replace(jsx, "? retainedActivation", "? false"),
                True,
            ),
            (
                "retry-session-after-retained-update",
                replace(jsx, "if (result.componentsReplaced !== false)", "if (true)"),
                True,
            ),
            (
                "unreplaced-update-claims-success",
                replace(
                    jsx,
                    "result.componentsReplaced === false &&\n                !result.activationRequired",
                    "false",
                ),
                True,
            ),
        ]
        for name, source, mutation in browser_variants:
            if args.filter and not re.search(args.filter, name):
                continue
            folder = output / name
            folder.mkdir(exist_ok=True)
            shutil.copytree(ROOT / "interface/src", folder / "src", dirs_exist_ok=True)
            (folder / "src/AudioSetup.jsx").write_text(source)
            mark = folder / "src/components/LoopZMark.jsx"
            mark.write_text(
                mark.read_text().replace(
                    '"../../../branding/mark.js"', json.dumps(str(ROOT / "branding/mark.js"))
                )
            )
            shutil.copy(ROOT / "interface/package.json", folder / "package.json")
            (folder / "tests").mkdir(exist_ok=True)
            for filename in ["audio-maintenance.browser.mjs", "fixtures.mjs"]:
                content = (ROOT / "interface/tests" / filename).read_text()
                content = content.replace("../artifacts/", str(folder / "captures") + "/")
                (folder / "tests" / filename).write_text(content)
            if not (folder / "node_modules").exists():
                (folder / "node_modules").symlink_to(
                    ROOT / "interface/node_modules", target_is_directory=True
                )
            built = subprocess.run(
                ["node", str(ROOT / "interface/scripts/build.mjs")],
                cwd=folder,
                capture_output=True,
                text=True,
                timeout=30,
            )
            (folder / "build.log").write_text(built.stdout + built.stderr)
            assert built.returncode == 0, (name, built.stderr)
            run(
                name,
                ["node", str(folder / "tests/audio-maintenance.browser.mjs")],
                mutation,
                cwd=folder,
            )
    source_hashes = {
        str(path.relative_to(ROOT)): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in [maintenance_path, header_path, INVENTORY, fixture_path, fake_path]
    }
    (output / "result.json").write_text(
        json.dumps({"results": results, "sourceSHA256": source_hashes}, indent=2) + "\n"
    )
    print(
        "PASS:", sum(item["mutationRejected"] for item in results), "mutations rejected", flush=True
    )


if __name__ == "__main__":
    main()
