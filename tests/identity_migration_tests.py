#!/usr/bin/env python3
"""Exercise the native maintenance transaction through its private fixture binary.

All paths, launchctl, BTM, preferences, signing and audio adapters are private to
the native fixture; this runner never drives the installed editor or helper.
"""

import json
from pathlib import Path
import plistlib
import subprocess
import sys
import unittest


BINARY = Path(sys.argv.pop(1)).resolve()


def fixture(scenario):
    result = subprocess.run(
        [str(BINARY), "--identity-fixture", scenario],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return json.loads(result.stdout)


class IdentityMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.happy = fixture("happy")

    def require_target(self):
        if not self.happy["targetBuild"]:
            self.skipTest("full migration runs in the target identity build")

    def test_production_gate_remains_closed(self):
        self.assertFalse(self.happy["productionGate"])

    def test_happy_path_and_uid_mapping(self):
        self.require_target()
        result = self.happy
        self.assertTrue(result["result"]["identityMigrated"])
        self.assertEqual(result["mappedSelector"], "io.s-dev.loopz.device.old")
        self.assertEqual(result["driver"], "new-driver")
        self.assertFalse(result["legacyBundle"])
        self.assertFalse(result["legacyJob"])
        self.assertEqual(result["targetLogin"], 1)
        self.assertEqual(result["legacyLogin"], 0)
        self.assertEqual(result["defaultOutput"], "physical-out")
        self.assertTrue(result["legacyPreferences"]["loginChoice"])
        self.assertEqual(
            result["targetPreferences"]["savedMix"]["defaultOutput"],
            "io.s-dev.loopz.device.fixture",
        )
        checkpoints = result["checkpoints"]
        self.assertLess(
            checkpoints.index("identity-account-prepared"),
            checkpoints.index("identity-prepared"),
        )
        self.assertLess(
            checkpoints.index("identity-verified"),
            checkpoints.index("identity-retired"),
        )

    def test_target_bundle_keeps_legacy_registration_lookup_plists(self):
        self.require_target()
        library = BINARY.parent / "LoopZ.app/Contents/Library"
        for folder, filename, label in (
            ("LaunchAgents", "com.lexasoft.loopz.login.plist", "com.lexasoft.loopz.login"),
            ("LaunchDaemons", "com.lexasoft.loopz.setup.plist", "com.lexasoft.loopz.setup"),
        ):
            with self.subTest(filename=filename):
                value = plistlib.loads((library / folder / filename).read_bytes())
                self.assertEqual(value["Label"], label)
                self.assertIn("BundleProgram", value)

    def test_pending_choices_keep_legacy(self):
        self.require_target()
        for scenario, code in (
            ("approval", "repair-payload-unavailable"),
            ("consent-denied", "activation-required"),
            ("consent-not-determined", "activation-required"),
            ("other-account", "repair-payload-unavailable"),
            ("interrupted", "identity-recovered"),
        ):
            with self.subTest(scenario=scenario):
                result = fixture(scenario)
                self.assertFalse(result["result"]["ok"])
                self.assertEqual(result["result"]["code"], code)
                self.assertTrue(result["legacyBundle"])
                self.assertTrue(result["legacyJob"])
                self.assertEqual(result["legacyLogin"], 1)
                self.assertTrue(result["routesPreserved"])
                self.assertEqual(result["driver"], "old-driver")

    def test_verification_failure_rolls_back(self):
        self.require_target()
        result = fixture("rollback")
        self.assertFalse(result["refused"])
        self.assertTrue(result["result"]["activationRequired"])
        self.assertTrue(result["routesPreserved"])
        self.assertEqual(result["targetPreferences"], {})
        self.assertEqual(result["legacyLogin"], 1)

    def test_tampered_job_refused_before_mutation(self):
        self.require_target()
        result = fixture("tampered")
        self.assertTrue(result["refused"])
        self.assertEqual(result["stopCalls"], 0)
        self.assertEqual(result["activationCalls"], 0)

    def test_gate_off_and_idempotent_rerun(self):
        self.require_target()
        off = fixture("gate-off")
        self.assertFalse(off["result"]["ok"])
        self.assertEqual(off["result"]["code"], "repair-payload-unavailable")
        self.assertEqual(off["driver"], "old-driver")
        self.assertEqual(off["stopCalls"], 0)
        self.assertFalse(any(step.startswith("identity-") for step in off["checkpoints"]))
        self.assertEqual(off["targetPreferences"], {})
        self.assertEqual(off["activationCalls"], 0)
        rerun = fixture("rerun")
        self.assertTrue(rerun["result"]["ok"])
        self.assertEqual(rerun["activationCalls"], 1)
        self.assertEqual(rerun["mappedSelector"], "io.s-dev.loopz.device.old")


if __name__ == "__main__":
    unittest.main()
