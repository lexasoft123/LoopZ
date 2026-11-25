"""Collector decisions and evidence parsing, with no macOS services or helpers."""

import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import diagnose_identity_migration as diag
import identity_binary_provenance as provenance

DIAGNOSTIC_BINARY = Path(sys.argv.pop(1)) if len(sys.argv) > 1 else None


def envelope(state="awaiting-choices", **result):
    value = {"state": state}
    if result:
        value["result"] = result
    return {"ok": result.get("ok", True), "snapshot": value, "result": value, "log": []}


class FakeRunner:
    def __init__(self, responses):
        self.responses = iter(responses)
        self.calls = []
        self.timeouts = []

    def __call__(self, args, timeout=45):
        self.calls.append(args)
        self.timeouts.append(timeout)
        value, code = ({}, 0)
        if "--identity-drive" in args:
            value, code = next(self.responses)
        elif args[:3] == ["/bin/launchctl", "print", "system"]:
            return self.result(args, "com.lexasoft.loopz.custom", code)
        return self.result(args, json.dumps(value), code)

    @staticmethod
    def result(args, stdout, code):
        return {
            "command": args,
            "start": "2026-11-24T00:00:00+00:00",
            "end": "2026-11-24T00:00:01+00:00",
            "durationMs": 1000,
            "stdout": stdout,
            "stderr": "",
            "exit": code,
        }


class ParsingTests(unittest.TestCase):
    def test_prestep_catalog_timeout_is_visible_without_a_transaction_step(self):
        result = diag.step_evidence(
            [
                {"timeMs": 100, "message": "identity prestep: legacy-reload-recorded +3500 ms"},
                {
                    "timeMs": 110,
                    "message": "identity prestep: legacy-reload-responsive-catalog +3510 ms",
                },
                {
                    "timeMs": 20110,
                    "message": "maintenance failed: The catalog checker response timed out.",
                },
            ]
        )
        self.assertEqual(result["endedAfter"], "prestep:legacy-reload-responsive-catalog")
        self.assertEqual(result["cause"], "The catalog checker response timed out.")
        self.assertEqual(result["events"][1]["elapsedFromStartMs"], 3510)
        self.assertEqual(result["events"][1]["elapsedToNextMs"], 20000)

    def test_choices_reuse_only_true_named_waivers(self):
        self.assertEqual(
            diag.recorded_choices(
                {
                    "loginChoice": "off",
                    "consentWaived": {
                        "microphone": True,
                        "application-capture": 1,
                        "unknown": True,
                    },
                }
            ),
            ("off", ["microphone"]),
        )
        with self.assertRaises(ValueError):
            diag.recorded_choices({})

    def test_cause_and_timing_survive_rollback_steps(self):
        lines = [
            {"timeMs": 100, "message": "identity step: identity-activated"},
            {"timeMs": 2100, "message": "identity step: identity-user-started"},
            {
                "timeMs": 27100,
                "message": "identity migration failed after step identity-user-started: The validation device was not visible in the public audio catalog.; rolling back",
            },
            {"timeMs": 28100, "message": "identity step: identity-rolling-back"},
        ]
        result = diag.step_evidence(lines + lines)
        self.assertEqual(result["endedAfter"], "identity-user-started")
        self.assertEqual(len(result["events"]), 4)
        self.assertEqual(result["events"][1]["elapsedToNextMs"], 25000)
        self.assertEqual(diag.hypothesis_verdict(result)["H1"]["verdict"], "supported")

    def test_each_hypothesis_requires_cause_and_step(self):
        for hypothesis, step, cause in (
            (
                "H2",
                "identity-activated",
                "The saved audio graph is still reconnecting. Restore diagnostic: x",
            ),
            ("H3", "identity-user-started", "The saved audio graph is still reconnecting."),
            ("H4", "identity-user-started", "The original audio selection is still reconnecting."),
            ("H5", "identity-user-started", "Core Audio changed during identity verification."),
        ):
            with self.subTest(hypothesis=hypothesis):
                verdict = diag.hypothesis_verdict({"endedAfter": step, "cause": cause})
                self.assertEqual(verdict[hypothesis]["verdict"], "supported")
                self.assertEqual(
                    sum(value["verdict"] == "supported" for value in verdict.values()), 1
                )
        self.assertTrue(
            all(value["verdict"] == "unresolved" for value in diag.hypothesis_verdict({}).values())
        )

    def test_timestamped_app_lines(self):
        evidence = diag.step_evidence(
            [
                "2026-11-24T00:00:01.000Z [info] helper: identity step: identity-activated",
                "2026-11-24T00:00:26.000Z [error] helper: identity migration failed after step identity-activated: The saved audio graph is still reconnecting.; rolling back",
            ]
        )
        self.assertEqual(evidence["events"][0]["elapsedToNextMs"], 25000)

    def test_default_device_flags(self):
        audio = {
            "SPAudioDataType": [
                {
                    "_items": [
                        {"_name": "mic", "coreaudio_default_audio_input_device": "spaudio_yes"},
                        {
                            "_name": "speaker",
                            "coreaudio_default_audio_output_device": "spaudio_yes",
                            "coreaudio_default_system_output_device": "spaudio_yes",
                        },
                    ]
                }
            ]
        }
        self.assertEqual(
            diag.audio_defaults(audio),
            {"defaultInput": "mic", "defaultOutput": "speaker", "defaultSystemOutput": "speaker"},
        )
        self.assertEqual(diag.audio_defaults(None), {})

    def test_launchctl_liveness_requires_exact_legacy_job(self):
        text = "\tstate = running\n\tpid = 432\n\tpath = /tmp/job\n\tlast exit code = 1\n"
        observation = {"exit": 0, "fields": diag.launch_fields(text)}
        self.assertTrue(
            diag.legacy_running({"jobs": {"gui/501/com.lexasoft.loopz.session": observation}})
        )
        self.assertFalse(
            diag.legacy_running({"jobs": {"gui/501/io.s-dev.loopz.session": observation}})
        )
        self.assertFalse(
            diag.legacy_running({"jobs": {"gui/501/com.lexasoft.loopz.session.stale": observation}})
        )

    def test_pending_file_refuses_symlink(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "record"
            path.write_bytes(plistlib.dumps({"loginChoice": "on"}))
            link = Path(temporary) / "link"
            link.symlink_to(path)
            with self.assertRaises(OSError):
                diag.pending_record(link, diag.os.getuid())

    def test_legacy_reload_is_not_migration_success(self):
        self.assertFalse(
            diag.migration_complete(envelope("failed", ok=True, legacyReloadCompleted=True))
        )
        self.assertTrue(
            diag.migration_complete(envelope("complete", ok=True, identityMigrated=True))
        )
        self.assertTrue(
            diag.migration_complete(
                envelope(
                    "retirement-pending",
                    ok=False,
                    code="legacy-helper-retirement-pending",
                    identityMachineMigrated=True,
                    targetIdentityVerified=True,
                )
            )
        )
        self.assertFalse(
            diag.migration_complete(
                envelope(
                    "retirement-pending",
                    ok=False,
                    identityMachineMigrated=True,
                    targetIdentityVerified=False,
                )
            )
        )

    def test_named_initialization_and_airplay_classifiers(self):
        result = diag.hypothesis_verdict(
            {
                "cause": "Core Audio did not finish initializing within 10 minutes",
                "airPlayRegistrationCount": 4096,
            }
        )
        self.assertEqual(result["ready-timeout"]["verdict"], "supported")
        self.assertEqual(result["AirPlay-accumulation"]["verdict"], "supported")

    def test_failure_banner_and_observation_limits(self):
        text = diag.markdown(
            {
                "attempts": [],
                "defaultsChanged": {"defaultOutput": {}},
                "legacySessionRunning": False,
            }
        )
        self.assertIn("FAILURE: AUDIO DEFAULTS CHANGED", text)
        self.assertIn("H1-H5", text)


class DecisionTests(unittest.TestCase):
    def test_no_activation_reload_completion_continues_once(self):
        collector, runner = self.collector(
            [
                (envelope(), 0),
                (envelope(), 0),
                (envelope("failed", ok=True, legacyReloadCompleted=True), 0),
                (envelope("failed", ok=False, code="activation-required"), 1),
                (envelope("complete", ok=True, identityMigrated=True), 0),
            ]
        )
        self.assertEqual(collector.sequence({"loginChoice": "on"}), "Migration complete")
        actions = [args[2:] for args in runner.calls if "--identity-drive" in args]
        self.assertEqual(
            actions[-3:], [["continue"], ["continue"], ["continue", "--allow-activation"]]
        )
        self.assertEqual(collector.activations, 1)

    def test_verified_machine_with_retirement_pending_never_recovers(self):
        collector, runner = self.collector(
            [
                (
                    envelope(
                        "retirement-pending",
                        ok=False,
                        code="legacy-helper-retirement-pending",
                        identityMachineMigrated=True,
                        targetIdentityVerified=True,
                    ),
                    1,
                )
            ]
        )
        defaults = {key: key for key in diag.DEFAULTS}
        before = {
            "pending": {"loginChoice": "on"},
            "launchctl": {"jobs": {}},
            "audio": {"defaults": defaults},
        }
        jobs = {
            label: {"exit": 0, "fields": {"state": "running", "pid": "123"}}
            for label in (
                "system/io.s-dev.loopz.routing",
                f"gui/{collector.uid}/io.s-dev.loopz.session",
                "system/com.lexasoft.loopz.setup",
            )
        }
        after = {"launchctl": {"jobs": jobs}, "audio": {"defaults": defaults}}
        with patch.object(collector, "state", side_effect=[before, after]):
            self.assertEqual(collector.collect(), 0)
        report = json.loads((collector.output / "findings.json").read_text())
        self.assertTrue(report["machineMigrated"])
        self.assertIn("retirement pending", report["decision"])
        self.assertNotIn("finalRecovery", report)
        self.assertFalse(report["legacySessionRunning"])
        self.assertTrue(report["postMigration"]["targetJobsRunning"])
        self.assertFalse(report["postMigration"]["noLegacyJobsLoaded"])
        self.assertNotIn(
            "LEGACY SESSION IS NOT RUNNING", (collector.output / "findings.md").read_text()
        )
        self.assertEqual(
            [args[2] for args in runner.calls if "--identity-drive" in args], ["status"]
        )

    def test_default_absent_on_both_sides_is_verified_only_after_a_successful_read(self):
        # A Mac without an input device has no defaultInput before or after the update.
        # That is verified-unchanged when the device list was read, unverifiable when not.
        outputs = {"defaultOutput": "speakers", "defaultSystemOutput": "speakers"}
        for read_ok, defaults_after, expected in (
            (True, dict(outputs), True),
            (False, dict(outputs), False),
            (True, {}, False),
            (True, dict(outputs, defaultInput="mic"), False),
        ):
            with self.subTest(read_ok=read_ok, defaults_after=sorted(defaults_after)):
                collector, _runner = self.collector(
                    [(envelope("complete", ok=True, identityMachineMigrated=True), 0)]
                )
                jobs = {
                    label: {"exit": 0, "fields": {"state": "running", "pid": "123"}}
                    for label in (
                        "system/io.s-dev.loopz.routing",
                        f"gui/{collector.uid}/io.s-dev.loopz.session",
                    )
                }
                before = {
                    "pending": {},
                    "launchctl": {"jobs": {}},
                    "audio": {"defaults": dict(outputs), "readOk": read_ok},
                }
                after = {
                    "launchctl": {"jobs": jobs},
                    "audio": {"defaults": defaults_after, "readOk": read_ok},
                }
                with patch.object(collector, "state", side_effect=[before, after]):
                    collector.collect()
                report = json.loads((collector.output / "findings.json").read_text())
                text = (collector.output / "findings.md").read_text()
                self.assertEqual(report["defaultsFullyObserved"], expected)
                if expected:
                    self.assertEqual(report["defaultsAbsentOnBothSides"], ["defaultInput"])
                    self.assertNotIn("could not be verified", text)
                    self.assertIn("absent on both sides", text)
                else:
                    self.assertIn("audio default selections could not be verified", text)

    def test_verified_pending_account_advances_without_helper_or_recovery(self):
        for state, classification in (
            ("complete", "complete"),
            ("leftover-legacy", "legacy-items-remain"),
            ("retirement-pending", "retirement-pending"),
            ("failed", "failed"),
        ):
            with self.subTest(state=state):
                reply = envelope(
                    state,
                    ok=state == "complete",
                    identityMachineMigrated=True,
                    legacyRetirement={"setup": {"status": "unregistered"}},
                )
                reply.update(helperInvoked=False, accountStateAdvanced=True)
                collector, runner = self.collector([(reply, 0 if state == "complete" else 1)])
                defaults = {key: key for key in diag.DEFAULTS}
                status = {
                    "exit": 0,
                    "json": envelope(
                        "committed",
                        ok=True,
                        identityMachineMigrated=True,
                        targetIdentityVerified=True,
                    ),
                }
                before = {
                    "pending": {"loginChoice": "on"},
                    "identityStatus": status,
                    "launchctl": {"jobs": {}},
                    "audio": {"defaults": defaults},
                }
                after = dict(before, pending={})
                collector.support.mkdir(parents=True)
                receipt = collector.support / "identity-account-retirement.plist"
                receipt.write_bytes(b"receipt contents must never be collected")
                with patch.object(collector, "state", side_effect=[before, after]):
                    collector.collect()
                report = json.loads((collector.output / "findings.json").read_text())
                self.assertEqual(report["accountRetirement"]["classification"], classification)
                self.assertFalse(report["accountRetirement"]["helperInvoked"])
                self.assertTrue(report["accountRetirement"]["accountStateAdvanced"])
                self.assertEqual(
                    report["accountRetirement"]["legacyRetirement"],
                    {"setup": {"status": "unregistered"}},
                )
                self.assertTrue(report["accountRetirement"]["receipt"]["exists"])
                self.assertNotIn("receipt contents", json.dumps(report))
                self.assertEqual(
                    [args[2:] for args in runner.calls if "--identity-drive" in args],
                    [["continue"]],
                )
                self.assertEqual(collector.activations, 0)
                self.assertNotIn("finalRecovery", report)

    def test_verified_account_stale_or_uncertain_reply_is_failed_without_recovery(self):
        for uncertain in (False, True):
            with self.subTest(uncertain=uncertain):
                reply = envelope("complete", ok=True, identityMachineMigrated=True)
                reply.update(helperInvoked=False, accountStateAdvanced=False)
                if uncertain:
                    reply["result"] = {"ok": False, "code": "maintenance-timeout"}
                collector, runner = self.collector([(reply, 1)])
                defaults = {key: key for key in diag.DEFAULTS}
                status = {
                    "exit": 0,
                    "json": envelope(
                        "committed",
                        ok=True,
                        identityMachineMigrated=True,
                        targetIdentityVerified=True,
                    ),
                }
                before = {
                    "pending": {"loginChoice": "on"},
                    "identityStatus": status,
                    "launchctl": {"jobs": {}},
                    "audio": {"defaults": defaults},
                }
                with patch.object(collector, "state", side_effect=[before, before]):
                    collector.collect()
                report = json.loads((collector.output / "findings.json").read_text())
                self.assertEqual(report["accountRetirement"]["classification"], "failed")
                self.assertEqual(
                    [args[2:] for args in runner.calls if "--identity-drive" in args],
                    [["continue"]],
                )
                self.assertNotIn("finalRecovery", report)

    def test_airplay_pid_age_and_registration_count_for_every_action(self):
        collector, runner = self.collector([(envelope(), 0)])
        original = collector.run

        def fake(args, timeout=45):
            if args == ["/bin/ps", "-axo", "pid=,etime=,lstart=,comm="]:
                return FakeRunner.result(
                    args,
                    "37060 06:00:00 Tue Nov 24 00:00:00 2026 /usr/sbin/coreaudiod\n99638 00:10:00 Tue Nov 24 05:50:00 2026 /usr/libexec/AirPlayXPCHelper\n",
                    0,
                )
            if args[:3] == ["/usr/bin/log", "show", "--style"] and "--end" not in args:
                return FakeRunner.result(
                    args,
                    "\n".join(
                        json.dumps(
                            {
                                "processID": pid,
                                "eventMessage": "Registering remote driver with bundle id com.apple.AirPlayXPCHelper",
                            }
                        )
                        for pid in [37060, 37060, 123]
                    ),
                    0,
                )
            return original(args, timeout=timeout)

        collector.run = fake
        attempt = collector.drive("prepare", login="on")
        for key in ("audioClientsBefore", "audioClientsAfter"):
            self.assertEqual(attempt[key]["airPlayRegistrationCount"], 2)
            self.assertEqual(attempt[key]["processes"][1]["pid"], 99638)
            self.assertEqual(attempt[key]["processes"][1]["elapsed"], "00:10:00")

    def collector(self, responses):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        runner = FakeRunner(responses)
        return diag.Collector(root / "out", runner=runner, home=root, uid=501), runner

    def test_bounded_order_and_only_recorded_waiver(self):
        preflight = envelope(
            "activation-required", ok=False, code="activation-required", activationRequired=True
        )
        rollback = envelope(
            "activation-required",
            ok=False,
            code="activation-required",
            rollbackCompleted=True,
            activationRequired=True,
        )
        recovered = envelope("failed", ok=True, legacyReloadCompleted=True)
        collector, runner = self.collector(
            [
                (envelope(), 0),
                (envelope(), 0),
                (envelope(), 0),
                (preflight, 1),
                (rollback, 1),
                (recovered, 0),
                (rollback, 1),
            ]
        )
        collector.sequence({"loginChoice": "off", "consentWaived": {"microphone": True}})
        actions = [args[2] for args in runner.calls if "--identity-drive" in args]
        self.assertEqual(
            actions, ["status", "prepare", "waive", "continue", "continue", "recover", "continue"]
        )
        self.assertEqual(collector.activations, 3)
        with self.assertRaisesRegex(ValueError, "cap"):
            collector.drive("recover", activation=True)
        self.assertTrue(all("ask" not in args for args in runner.calls))
        self.assertIn(
            "--predicate", next(args for args in runner.calls if args[0] == "/usr/bin/log")
        )

    def test_stop_on_first_completion(self):
        collector, runner = self.collector(
            [
                (envelope(), 0),
                (envelope(), 0),
                (envelope("complete", ok=True, identityMigrated=True), 0),
            ]
        )
        collector.sequence({"loginChoice": "on"})
        self.assertEqual(collector.activations, 0)
        self.assertEqual(len(collector.attempts), 3)

    def test_uncertain_call_is_never_retried(self):
        collector, runner = self.collector(
            [
                (envelope(), 0),
                (envelope(), 0),
                (envelope("recovery-required", ok=False, code="maintenance-timeout"), 1),
            ]
        )
        self.assertIn("stopped", collector.sequence({"loginChoice": "on"}))
        self.assertEqual(collector.activations, 0)

    def test_prepare_or_unrecorded_consent_refusal_stops(self):
        collector, runner = self.collector(
            [
                (envelope(), 0),
                (envelope("approval-required", ok=False, code="approval-required"), 1),
            ]
        )
        self.assertIn("Prepare refused", collector.sequence({"loginChoice": "on"}))
        self.assertEqual(len(collector.attempts), 2)

    def test_missing_diagnostic_cli_does_not_mutate(self):
        collector, runner = self.collector([(None, 2)])
        collector.sequence({"loginChoice": "on"})
        self.assertEqual(len(collector.attempts), 1)

    def test_existing_recovery_is_resolved_before_prepare_without_activation(self):
        status = envelope("recovery-required", ok=False, code="maintenance-timeout")
        status["ok"] = True  # A successful status read of an earlier uncertain result.
        status["snapshot"]["pendingPhase"] = "requesting"
        recovered = envelope("identity-recovered", ok=False, code="identity-recovered")
        recovered["snapshot"]["pendingPhase"] = "prepared"
        collector, runner = self.collector(
            [
                (status, 0),
                (recovered, 1),
                (envelope(), 0),
                (envelope("complete", ok=True, identityMigrated=True), 0),
            ]
        )
        collector.sequence({"phase": "requesting", "loginChoice": "on"})
        actions = [args[2:] for args in runner.calls if "--identity-drive" in args]
        self.assertEqual(
            actions, [["status"], ["recover"], ["prepare", "--login", "on"], ["continue"]]
        )
        self.assertEqual(collector.activations, 0)

    def test_initial_recovery_uncertainty_stops_before_prepare(self):
        collector, runner = self.collector(
            [
                (envelope("recovery-required"), 0),
                (envelope("recovery-required", ok=False, code="maintenance-timeout"), 1),
            ]
        )
        self.assertIn("Initial recovery uncertain", collector.sequence({"loginChoice": "on"}))
        self.assertEqual(len(collector.attempts), 2)
        self.assertEqual(collector.activations, 0)

    def test_recovery_prelude_and_reload_progress_share_three_activation_cap(self):
        status = envelope("recovery-required")
        recovered = envelope()
        recovered["snapshot"]["pendingPhase"] = "prepared"
        preflight = envelope("activation-required", ok=False, code="activation-required")
        rollback = envelope(
            "activation-required", ok=False, code="activation-required", rollbackCompleted=True
        )
        reload_done = envelope("failed", ok=True, legacyReloadCompleted=True)
        collector, runner = self.collector(
            [
                (status, 0),
                (recovered, 0),
                (envelope(), 0),
                (preflight, 1),
                (reload_done, 0),
                (rollback, 1),
                (reload_done, 0),
            ]
        )
        collector.sequence({"loginChoice": "on", "phase": "requesting"})
        actions = [args[2] for args in runner.calls if "--identity-drive" in args]
        self.assertEqual(
            actions, ["status", "recover", "prepare", "continue", "continue", "continue", "recover"]
        )
        self.assertEqual(collector.activations, 3)
        with self.assertRaisesRegex(ValueError, "cap"):
            collector.drive("continue", activation=True)

    def test_activation_captures_core_audio_pid_cpu_before_and_after(self):
        collector, runner = self.collector([(envelope(), 0)])
        original = collector.run
        samples = iter(
            [
                "373 7.0 /usr/sbin/coreaudiod\n55 99.0 /tmp/not-coreaudio\n",
                "444 155.2 /usr/sbin/coreaudiod\n",
            ]
        )

        def fake(args, timeout=45):
            if args == ["/bin/ps", "-axo", "pid=,pcpu=,comm="]:
                return FakeRunner.result(args, next(samples), 0)
            return original(args, timeout=timeout)

        collector.run = fake
        attempt = collector.drive("continue", activation=True)
        self.assertEqual(attempt["coreAudioBefore"]["processes"][0]["pid"], 373)
        self.assertEqual(attempt["coreAudioBefore"]["processes"][0]["cpuPercent"], 7.0)
        self.assertEqual(attempt["coreAudioAfter"]["processes"][0]["pid"], 444)
        self.assertEqual(attempt["coreAudioAfter"]["processes"][0]["cpuPercent"], 155.2)
        self.assertEqual(collector.activations, 1)

    def test_driver_wait_outlives_the_app_restart_operation(self):
        collector, runner = self.collector([(envelope(), 0)])
        collector.drive("continue", activation=True)
        allowance = next(
            timeout
            for args, timeout in zip(runner.calls, runner.timeouts)
            if "--identity-drive" in args
        )
        # A 12-minute operation must reach the app's reply, with room for its
        # 15-minute transport deadline and launch acknowledgement as well.
        self.assertGreater(allowance, 900 + 15)

    def test_malformed_stdout_envelope_does_not_authorize_mutation(self):
        collector, runner = self.collector([({}, 0)])
        collector.sequence({"loginChoice": "on"})
        self.assertEqual(len(collector.attempts), 1)

    def test_timeout_output_is_retained_and_uncertain(self):
        with patch.object(
            subprocess,
            "run",
            side_effect=subprocess.TimeoutExpired(
                ["app"], 240, output=b"partial", stderr=b"progress"
            ),
        ):
            result = diag.CommandRunner()(["app"], timeout=240)
        self.assertEqual(result["exit"], 124)
        self.assertEqual(result["stdout"], "partial")
        self.assertIn("progress", result["stderr"])
        self.assertIn("uncertain", result["stderr"])

    def test_all_discovered_labels_are_queried_in_both_domains(self):
        collector, runner = self.collector([])
        state = collector.launch_state()
        self.assertIn("system/com.lexasoft.loopz.custom", state["jobs"])
        self.assertIn("gui/501/com.lexasoft.loopz.custom", state["jobs"])

    def test_prompting_action_is_rejected_before_runner(self):
        collector, runner = self.collector([])
        with self.assertRaises(ValueError):
            collector.drive("ask", kind="microphone")
        self.assertEqual(runner.calls, [])

    def test_post_state_failure_runs_one_final_recovery_with_shared_cap(self):
        collector, runner = self.collector([(envelope("recovery-required", ok=False), 1)])
        state = {
            "identityStatus": {"exit": 0, "json": {"ok": True}},
            "launchctl": {"jobs": {}},
            "audio": {"defaults": {key: key for key in diag.DEFAULTS}},
        }
        with (
            patch.object(collector, "state", return_value=state),
            patch.object(collector, "sequence", return_value="exhausted"),
            patch.object(collector, "between", return_value=state),
        ):
            collector.activations = 3
            self.assertEqual(collector.collect(), 1)
        self.assertEqual(collector.activations, 3)
        self.assertEqual(
            [args[2:] for args in runner.calls if "--identity-drive" in args], [["recover"]]
        )
        self.assertTrue((collector.output / "findings.md").exists())

    def test_uncertain_identity_status_never_recovers(self):
        for status in ({}, {"exit": 124, "json": {}}, {"exit": 1, "json": {"ok": False}}):
            with self.subTest(status=status):
                collector, runner = self.collector([])
                state = {
                    "identityStatus": status,
                    "launchctl": {"jobs": {}},
                    "audio": {"defaults": {key: key for key in diag.DEFAULTS}},
                }
                with (
                    patch.object(collector, "state", return_value=state),
                    patch.object(collector, "sequence", return_value="uncertain"),
                ):
                    self.assertEqual(collector.collect(), 1)
                self.assertFalse(any("--identity-drive" in args for args in runner.calls))

    def test_stale_refused_activation_does_not_consume_cap(self):
        value = envelope("update-rolled-back", ok=False, code="identity-helper-not-invoked")
        value["helperInvoked"] = False
        collector, runner = self.collector([(value, 1)])
        collector.activations = 1
        collector.drive("continue", activation=True, retry=True)
        self.assertEqual(collector.activations, 1)
        self.assertTrue(any("--retry-failed-attempt" in args for args in runner.calls))

    def test_changed_defaults_fail_even_when_migration_completed(self):
        collector, runner = self.collector(
            [(envelope("complete", ok=True, identityMigrated=True), 0)]
        )
        jobs = {
            "gui/501/com.lexasoft.loopz.session": {
                "exit": 0,
                "fields": {"state": "running", "pid": "123"},
            }
        }
        before = {
            "pending": {"loginChoice": "on"},
            "launchctl": {"jobs": jobs},
            "audio": {"defaults": {key: key for key in diag.DEFAULTS}},
        }
        after = {
            "launchctl": {"jobs": jobs},
            "audio": {"defaults": dict(before["audio"]["defaults"], defaultOutput="changed")},
        }
        with patch.object(collector, "state", side_effect=[before, after]):
            self.assertEqual(collector.collect(), 1)
        report = json.loads((collector.output / "findings.json").read_text())
        self.assertEqual(
            report["defaultsChanged"],
            {"defaultOutput": {"before": "defaultOutput", "after": "changed"}},
        )
        self.assertIn(
            "FAILURE: AUDIO DEFAULTS CHANGED", (collector.output / "findings.md").read_text()
        )
        self.assertEqual(len(collector.attempts), 1)

    def test_uncertain_outcome_suppresses_final_recovery(self):
        collector, runner = self.collector(
            [(envelope("recovery-required", ok=False, code="maintenance-timeout"), 1)]
        )
        state = {
            "pending": {"loginChoice": "on"},
            "launchctl": {"jobs": {}},
            "audio": {"defaults": {key: key for key in diag.DEFAULTS}},
        }
        with patch.object(collector, "state", return_value=state):
            self.assertEqual(collector.collect(), 1)
        report = json.loads((collector.output / "findings.json").read_text())
        self.assertIn("uncertain", report["finalRecovery"])
        self.assertEqual(len(collector.attempts), 1)


class ProvenanceTests(unittest.TestCase):
    def test_each_injected_driver_marker_is_detected_in_release(self):
        with tempfile.TemporaryDirectory() as temporary:
            editor, helper = Path(temporary) / "editor", Path(temporary) / "helper"
            helper.write_bytes(b"production helper")
            for marker in provenance.DRIVER_MARKERS:
                editor.write_bytes(b"binary" + marker)
                with self.assertRaisesRegex(ValueError, "Release editor"):
                    provenance.verify(editor, helper)

    def test_fault_detector_positive_control_and_diagnostic_presence(self):
        with tempfile.TemporaryDirectory() as temporary:
            editor, helper = Path(temporary) / "editor", Path(temporary) / "helper"
            editor.write_bytes(b"--identity-drive")
            helper.write_bytes(b"normal helper")
            provenance.verify(editor, helper, diagnostic=True)
            for marker in provenance.FAULT_MARKERS:
                helper.write_bytes(b"binary" + marker)
                with self.assertRaisesRegex(ValueError, "fault-injection"):
                    provenance.verify(editor, helper, diagnostic=True)


@unittest.skipUnless(DIAGNOSTIC_BINARY, "requires a built diagnostic editor")
class DiagnosticCLITests(unittest.TestCase):
    def invoke(self, *arguments):
        self.assertNotEqual(str(DIAGNOSTIC_BINARY), "/Applications/LoopZ.app/Contents/MacOS/LoopZ")
        result = subprocess.run(
            [str(DIAGNOSTIC_BINARY), "--identity-drive", *arguments],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(result.stdout.splitlines()), 1)
        return json.loads(result.stdout)["result"]["code"]

    def test_ask_always_refused(self):
        self.assertEqual(
            self.invoke("ask", "--kind", "microphone"), "diagnostic-consent-prompt-refused"
        )

    def test_status_and_mutations_refuse_uninstalled_bundle(self):
        for arguments in (
            ("status",),
            ("prepare", "--login", "on"),
            ("continue", "--allow-activation"),
            ("continue", "--allow-activation", "--retry-failed-attempt"),
            ("recover", "--allow-activation"),
            ("waive", "--kind", "microphone"),
        ):
            with self.subTest(arguments=arguments):
                self.assertIn(
                    self.invoke(*arguments), ("wrong-location", "diagnostic-root-refused")
                )

    def test_irrelevant_duplicate_missing_and_consent_evidence_flags_refused(self):
        for arguments in (
            ("waive",),
            ("prepare",),
            ("status", "--allow-activation"),
            ("continue", "--retry-failed-attempt"),
            ("continue", "--allow-activation", "--retry-failed-attempt", "--retry-failed-attempt"),
            ("prepare", "--login", "on", "--login", "off"),
            ("continue", "--consent", "authorized"),
            ("waive", "--kind", "unknown"),
        ):
            with self.subTest(arguments=arguments):
                self.assertEqual(self.invoke(*arguments), "invalid-identity-request")


if __name__ == "__main__":
    unittest.main()
