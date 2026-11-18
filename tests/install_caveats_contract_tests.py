#!/usr/bin/env python3
"""Bind tested dispatch wrappers to their GUI entry points and removal guidance.

These structural checks complement the native off-main and transport fixtures;
no application is launched and no installed state is inspected or changed.
"""

import argparse
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


def body(source, marker):
    start = source.index("{", source.index(marker))
    depth = 1
    end = start + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


class DispatchContracts(unittest.TestCase):
    def test_gui_startup_uses_the_off_main_verifier(self):
        source = (ROOT / "native/platform/macos/desktop/main.mm").read_text()
        startup = body(source, "- (void)applicationDidFinishLaunching:")
        self.assertIn("loopzValidateDesktopBundleAsync(loopzValidateDesktopBundle", startup)
        self.assertNotIn("if (!loopzValidateDesktopBundle())", startup)
        self.assertIn("[self openVerifiedEditor:valid]", startup)

    def test_status_does_not_queue_behind_the_maintenance_it_observes(self):
        source = (ROOT / "native/platform/macos/desktop/bridge.mm").read_text()
        status = body(source, 'if ([action isEqual:@"status"])')
        self.assertIn("dispatch_get_global_queue", status)
        self.assertNotIn("state->setupQueue", status)
        self.assertIn("requestAudioMaintenance(action)", status)

    def test_manual_removal_covers_legacy_bridge_and_separate_layout_boundary(self):
        source = (ROOT / "docs/uninstall.md").read_text()
        self.assertIn("sudo rm -f /Library/LaunchDaemons/com.lexasoft.loopz.bridge.plist", source)
        self.assertIn("/Library/Audio/Plug-Ins/HAL/LoopZRoutingAudio.driver", source)

    def test_obsolete_activation_message_is_removed(self):
        copy = json.loads((ROOT / "interface/src/locales/copy.json").read_text())
        self.assertNotIn(
            "Audio components installed. Choose Finish audio setup to activate the driver.", copy
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=ROOT)
    options, rest = parser.parse_known_args()
    ROOT = options.root
    unittest.main(argv=[__file__, *rest])
