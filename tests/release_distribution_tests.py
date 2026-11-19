"""Release publication refuses unnotarized or mismatched artifacts before network use."""

import json
import plistlib
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import publish_release
import notarize_image
import build_release
from types import SimpleNamespace


class DistributionTests(unittest.TestCase):
    def test_release_identity_validation_rejects_stale_or_wrong_builds(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            ids = build_release.loopz_id.TARGET
            bundles = {
                "LoopZ.app": ids["BUNDLES_EDITOR"],
                "LoopZ Engine.app": ids["BUNDLES_ENGINE"],
                "routing-migration/LoopZAudio.driver": ids["BUNDLES_DRIVER_COMBINED"],
            }
            for bundle, identifier in bundles.items():
                info = root / bundle / "Contents/Info.plist"
                info.parent.mkdir(parents=True)
                info.write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))
            valid = {
                "bundleId": ids["BUNDLES_EDITOR"],
                "migrationEnabled": True,
                "targetIdentityBuild": True,
            }
            with patch.object(
                build_release, "run", return_value=SimpleNamespace(stdout=json.dumps(valid))
            ):
                build_release.verify_release_identities(root)
            for field in ("migrationEnabled", "targetIdentityBuild"):
                changed = dict(valid, **{field: False})
                with patch.object(
                    build_release, "run", return_value=SimpleNamespace(stdout=json.dumps(changed))
                ):
                    with self.assertRaisesRegex(ValueError, "does not report target identity"):
                        build_release.verify_release_identities(root)
            (root / "LoopZ.app/Contents/Info.plist").write_bytes(
                plistlib.dumps({"CFBundleIdentifier": "com.lexasoft.loopz.editor"})
            )
            with self.assertRaisesRegex(ValueError, "bundle identity"):
                build_release.verify_release_identities(root)

    def test_packaging_refuses_a_newer_macos_minimum_before_signing(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            build = folder / "build"
            build.mkdir()
            (build / "CMakeCache.txt").write_text("CMAKE_BUILD_TYPE:STRING=Release\n")
            output = folder / "release"
            with patch.object(
                build_release, "run", return_value=SimpleNamespace(stdout="minos 26.0\n")
            ):
                with self.assertRaisesRegex(ValueError, "target macOS 14.2"):
                    build_release.build(build, output, {})
            self.assertFalse(output.exists())

    def test_publish_refuses_unnotarized_image_before_github(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            image = output / "LoopZ.dmg"
            image.write_bytes(b"not a signed release")
            record = {
                "artifact": str(image),
                "commit": "a" * 40,
                "tag": "v" + build_release.VERSION,
                "notarized": False,
            }
            (output / f"LoopZ-{build_release.VERSION}-arm64.json").write_text(json.dumps(record))
            with (
                patch.object(
                    sys,
                    "argv",
                    ["publish", "--tag", "v" + build_release.VERSION, "--output", str(output)],
                ),
                patch.object(subprocess, "check_output", return_value="a" * 40),
                patch.object(subprocess, "run") as run,
            ):
                with self.assertRaisesRegex(SystemExit, "notarized"):
                    publish_release.main()
                run.assert_not_called()

    def test_publish_refuses_artifact_from_another_commit(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            (output / f"LoopZ-{build_release.VERSION}-arm64.json").write_text(
                json.dumps({"commit": "a" * 40})
            )
            with (
                patch.object(
                    sys,
                    "argv",
                    ["publish", "--tag", "v" + build_release.VERSION, "--output", str(output)],
                ),
                patch.object(subprocess, "check_output", return_value="b" * 40),
                patch.object(subprocess, "run") as run,
            ):
                with self.assertRaisesRegex(SystemExit, "another commit"):
                    publish_release.main()
                run.assert_not_called()

    def test_publish_refuses_artifact_from_dirty_sources(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            image = output / "LoopZ.dmg"
            image.write_bytes(b"candidate")
            record = {
                "artifact": str(image),
                "commit": "a" * 40,
                "tag": "v" + build_release.VERSION,
                "notarized": True,
                "sha256": hashlib.sha256(image.read_bytes()).hexdigest(),
                "sourceDirty": True,
                "firstInstallVerified": True,
            }
            (output / f"LoopZ-{build_release.VERSION}-arm64.json").write_text(json.dumps(record))
            with (
                patch.object(
                    sys,
                    "argv",
                    ["publish", "--tag", "v" + build_release.VERSION, "--output", str(output)],
                ),
                patch.object(subprocess, "check_output", return_value="a" * 40),
                patch.object(subprocess, "run") as run,
            ):
                with self.assertRaisesRegex(SystemExit, "notarized"):
                    publish_release.main()
                run.assert_not_called()

    def test_notary_refuses_changed_image_without_submitting(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            image = output / "LoopZ.dmg"
            image.write_bytes(b"changed")
            record = output / "release.json"
            record.write_text(json.dumps({"artifact": str(image), "sha256": "a" * 64}))
            with (
                patch.object(
                    sys,
                    "argv",
                    ["notary", "--record", str(record), "--sha256", "a" * 64, "--submit"],
                ),
                patch.object(notarize_image, "invoke") as invoke,
            ):
                with self.assertRaisesRegex(ValueError, "differs"):
                    notarize_image.main()
                invoke.assert_not_called()


if __name__ == "__main__":
    unittest.main()
