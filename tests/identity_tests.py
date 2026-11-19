"""Identity source, golden anchors and recognition helpers (legacy, current and target sets)."""

import sys as _sys
from pathlib import Path as _Path

_sys.path.insert(0, str(_Path(__file__).resolve().parents[1] / "scripts"))
import generate_identities as generator
import loopz_identities as ids
import loopz_recognition as recognition

import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SOURCE = json.loads(generator.SOURCE.read_text())
GOLDEN = json.loads(generator.GOLDEN.read_text())


def mutated(change):
    data = copy.deepcopy(SOURCE)
    change(data)
    return generator.validate(data, GOLDEN)


class GoldenLiterals(unittest.TestCase):
    """Literal anchors: a typo in the JSON and in a derived value cannot cancel out."""

    def test_legacy_values_are_the_shipped_ones(self):
        legacy = SOURCE["legacy"]
        self.assertEqual(legacy["EDITOR"], "com.lexasoft.loopz.editor")
        self.assertEqual(legacy["ENGINE"], "com.lexasoft.loopz.engine")
        self.assertEqual(legacy["ROUTING_BROKER"], "com.lexasoft.loopz.routing.broker")
        self.assertEqual(legacy["DEVICE_PREFIX"], "com.lexasoft.loopz.device.")
        self.assertEqual(legacy["DEVICE_MODEL_V2"], "com.lexasoft.loopz.device.model.v2")
        self.assertEqual(legacy["AUDIO_FEASIBILITY_V1"], "com.lexasoft.loopz.audio.feasibility.v1")
        self.assertEqual(legacy["EDITOR_CONTROL"], "com.lexasoft.loopz.editor.control")
        self.assertEqual(legacy["ROUTING_PLIST"], "com.lexasoft.loopz.routing.plist")
        self.assertEqual(SOURCE["team_id"], "USJ7H3X44X")
        self.assertEqual(SOURCE["current"]["core_audio"]["legacy_box_uid"], "LoopZAudioBox_UID")

    def test_target_values_are_the_final_decision(self):
        target = generator.flatten(generator.normalized(SOURCE), "target")
        self.assertEqual(target["BUNDLES_EDITOR"], "io.s-dev.loopz")
        self.assertEqual(target["DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN"], "io.s-dev.loopz")
        self.assertEqual(target["BUNDLES_ENGINE"], "io.s-dev.loopz.engine")
        self.assertEqual(target["BUNDLES_ROUTING_BROKER"], "io.s-dev.loopz.routing.broker")
        self.assertEqual(target["BUNDLES_SETUP_HELPER"], "io.s-dev.loopz.setup")
        # The Core Audio UIDs follow the generation switch (UidGeneration below).
        generation = SOURCE["target_core_audio_uid_generation"]
        self.assertIn(generation, ("legacy", "target"))
        root = OLD if generation == "legacy" else NEW
        self.assertEqual(target["CORE_AUDIO_DEVICE_UID_PREFIX"], root + ".device.")
        self.assertEqual(target["CORE_AUDIO_MODEL_UID"], root + ".device.model.v2")
        self.assertEqual(target["MACH_SERVICES_EDITOR_CONTROL"], "io.s-dev.loopz.editor.control")
        self.assertEqual(target["LAUNCHD_LABELS_ROUTING_DAEMON"], "io.s-dev.loopz.routing")
        self.assertEqual(target["EDITOR_CLIENT"], "io.s-dev.loopz.editor.client")
        self.assertEqual(target["PREFIX_PREFIX"], "io.s-dev.loopz.")
        # Not identities of the product namespace: unchanged.
        self.assertEqual(target["CORE_AUDIO_LEGACY_BOX_UID"], "LoopZAudioBox_UID")
        self.assertEqual(target["DEFAULTS_CHOSEN_APPLICATIONS"], "ChosenApplications")
        self.assertEqual(SOURCE["team_id"], "USJ7H3X44X")

    def test_shipped_current_set_still_equals_legacy(self):
        current = generator.flatten(SOURCE, "current")
        for name, legacy_key in SOURCE["legacy_map"].items():
            self.assertEqual(current[name], SOURCE["legacy"][legacy_key], name)
        self.assertEqual(SOURCE["declared_current_differences"], [])

    def test_source_validates_and_bindings_are_fresh(self):
        self.assertEqual(generator.validate(SOURCE, GOLDEN), [])
        for path, content in generator.outputs(SOURCE).items():
            self.assertEqual(path.read_text(), content, str(path))


class GeneratorChecks(unittest.TestCase):
    def test_key_collision_is_rejected(self):
        problems = mutated(
            lambda data: data["current"]["identifiers"].update({"BUNDLES_EDITOR": "x"})
        )
        self.assertTrue(any("collision" in problem for problem in problems), problems)

    def test_missing_target_is_rejected(self):
        problems = mutated(lambda data: data["target"]["bundles"].pop("engine"))
        self.assertTrue(any("target value missing" in problem for problem in problems), problems)

    def test_non_mechanical_target_is_rejected(self):
        problems = mutated(
            lambda data: data["target"]["bundles"].update({"engine": "io.s-dev.loopz.core"})
        )
        self.assertTrue(any("expected" in problem for problem in problems), problems)

    def test_colliding_targets_are_rejected(self):
        def change(data):
            data["current"]["identifiers"]["ROOT_ALIAS"] = "com.lexasoft.loopz"
            data["target"]["identifiers"]["ROOT_ALIAS"] = "io.s-dev.loopz"
            data["legacy"]["ROOT_ALIAS"] = "com.lexasoft.loopz"
            data["legacy_map"]["ROOT_ALIAS"] = "ROOT_ALIAS"

        golden = copy.deepcopy(GOLDEN)
        golden["legacy"]["ROOT_ALIAS"] = "com.lexasoft.loopz"
        data = copy.deepcopy(SOURCE)
        change(data)
        problems = generator.validate(data, golden)
        self.assertTrue(any("map to one target" in problem for problem in problems), problems)

    def test_legacy_drift_is_rejected(self):
        problems = mutated(lambda data: data["legacy"].update({"EDITOR": "com.lexasoft.loopz.app"}))
        self.assertTrue(
            any("frozen legacy values changed" in problem for problem in problems), problems
        )

    def test_undeclared_current_difference_is_rejected_and_declaring_it_is_accepted(self):
        def change(data):
            data["current"]["bundles"]["engine"] = "com.lexasoft.loopz.engine2"
            data["target"]["bundles"]["engine"] = "io.s-dev.loopz.engine2"

        problems = mutated(change)
        self.assertTrue(any("without being declared" in problem for problem in problems), problems)

        def declared(data):
            change(data)
            data["declared_current_differences"].append("BUNDLES_ENGINE")

        self.assertEqual(mutated(declared), [])

    def test_prefixed_value_needs_a_legacy_entry(self):
        problems = mutated(lambda data: data["legacy_map"].pop("BUNDLES_ENGINE"))
        self.assertTrue(any("no legacy_map entry" in problem for problem in problems), problems)

    def test_unprefixed_identity_is_frozen(self):
        def change(data):
            for which in ("current", "target"):
                data[which]["core_audio"]["legacy_box_uid"] = "ChangedAudioBox_UID"

        problems = mutated(change)
        self.assertTrue(
            any("outside the legacy map changed" in problem for problem in problems), problems
        )

    def test_moving_an_identity_out_of_the_old_namespace_is_rejected(self):
        def change(data):
            for which, value in (
                ("current", "org.example.engine"),
                ("target", "org.example.engine"),
            ):
                data[which]["bundles"]["engine"] = value
            data["legacy_map"].pop("BUNDLES_ENGINE")

        problems = mutated(change)
        self.assertTrue(any("legacy_map changed" in problem for problem in problems), problems)
        self.assertTrue(
            any("outside the legacy map changed" in problem for problem in problems), problems
        )

    def test_legacy_map_entry_cannot_be_dropped_or_retargeted(self):
        problems = mutated(lambda data: data["legacy_map"].update({"BUNDLES_ENGINE": "EDITOR"}))
        self.assertTrue(any("legacy_map changed" in problem for problem in problems), problems)

    def test_mapped_identity_outside_the_old_prefix_must_match_legacy(self):
        def change(data):
            data["current"]["bundles"]["engine"] = "org.example.engine"
            data["target"]["bundles"]["engine"] = "org.example.engine"

        problems = mutated(change)
        self.assertTrue(any("without being declared" in problem for problem in problems), problems)


UID_VALUES = {
    "legacy": {
        "device_uid_prefix": "com.lexasoft.loopz.device.",
        "model_uid": "com.lexasoft.loopz.device.model.v2",
        "legacy_device_uid": "com.lexasoft.loopz.audio.feasibility.v1",
        "legacy_model_uid": "com.lexasoft.loopz.audio.model.v1",
    },
    "target": {
        "device_uid_prefix": "io.s-dev.loopz.device.",
        "model_uid": "io.s-dev.loopz.device.model.v2",
        "legacy_device_uid": "io.s-dev.loopz.audio.feasibility.v1",
        "legacy_model_uid": "io.s-dev.loopz.audio.model.v1",
    },
}


class UidGeneration(unittest.TestCase):
    """The single Core Audio UID switch, exercised in both positions."""

    def variant(self, generation):
        return generator.with_uid_generation(SOURCE, generation)

    def test_committed_key_and_bindings_agree(self):
        # The owner decision is KEEP ("legacy"); the suite also runs with the key flipped, so it
        # asserts agreement between the key, the source values and the generated bindings.
        generation = SOURCE[generator.UID_GENERATION_KEY]
        self.assertIn(generation, ("legacy", "target"))
        self.assertEqual(ids.TARGET_UID_GENERATION, generation)
        for key, value in UID_VALUES[generation].items():
            self.assertEqual(
                generator.flatten(generator.normalized(SOURCE), "target")[
                    "CORE_AUDIO_" + key.upper()
                ],
                value,
            )
            self.assertEqual(ids.TARGET["CORE_AUDIO_" + key.upper()], value)
            # The shipped (current) set never moves.
            self.assertEqual(SOURCE["current"]["core_audio"][key], UID_VALUES["legacy"][key])

    def test_both_generations_validate_and_generate_distinct_bindings(self):
        for generation in ("legacy", "target"):
            data = self.variant(generation)
            self.assertEqual(generator.validate(data, GOLDEN), [], generation)
            for key, value in UID_VALUES[generation].items():
                derived = generator.flatten(generator.normalized(data), "target")
                self.assertEqual(derived["CORE_AUDIO_" + key.upper()], value, (generation, key))
                # The shipped (current) set never moves.
                self.assertEqual(data["current"]["core_audio"][key], UID_VALUES["legacy"][key], key)
            header = generator.outputs(data)[
                generator.ROOT / "native/platform/macos/include/loopz/macos/identities.hpp"
            ]
            self.assertIn(f'#define LOOPZ_ID_TARGET_UID_GENERATION "{generation}"', header)
            self.assertIn(
                f'#define LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX "{UID_VALUES[generation]["device_uid_prefix"]}"',
                header,
            )
            # Recognition always has the io spelling, whatever the switch says.
            self.assertIn(
                f'#define LOOPZ_ID_MECHANICAL_TARGET_CORE_AUDIO_MODEL_UID "{UID_VALUES["target"]["model_uid"]}"',
                header,
            )

    def test_flipping_only_the_key_is_sufficient_and_overrides_stale_values(self):
        # The target UID values are not in the JSON at all: nothing else needs editing.
        for key in UID_VALUES["legacy"]:
            self.assertNotIn(key, SOURCE["target"]["core_audio"])
        # A hand-written stale value cannot make the build disagree with the key.
        for generation in ("legacy", "target"):
            data = self.variant(generation)
            data["target"]["core_audio"]["device_uid_prefix"] = "org.example.device."
            self.assertEqual(generator.validate(data, GOLDEN), [])
            derived = generator.flatten(generator.normalized(data), "target")
            self.assertEqual(
                derived["CORE_AUDIO_DEVICE_UID_PREFIX"], UID_VALUES[generation]["device_uid_prefix"]
            )

    def test_cli_generate_and_check_with_only_the_key_flipped(self):
        script = str(generator.ROOT / "scripts/generate_identities.py")
        for generation in ("legacy", "target"):
            with tempfile.TemporaryDirectory() as tmp:
                copy = json.loads(generator.SOURCE.read_text())  # untouched except the key
                copy[generator.UID_GENERATION_KEY] = generation
                source = Path(tmp) / "identities.json"
                source.write_text(json.dumps(copy, indent=2))
                root = Path(tmp) / "out"
                args = [sys.executable, script, "--source", str(source), "--output-root", str(root)]
                for extra in ([], ["--check"]):
                    result = subprocess.run(args + extra, capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, (generation, extra, result.stderr))
                header = (
                    root / "native/platform/macos/include/loopz/macos/identities.hpp"
                ).read_text()
                self.assertIn(
                    f'LOOPZ_ID_TARGET_CORE_AUDIO_MODEL_UID "{UID_VALUES[generation]["model_uid"]}"',
                    header,
                )
                # A stale output is detected by --check.
                (root / "cmake/loopz-identities.cmake").write_text("stale")
                result = subprocess.run(args + ["--check"], capture_output=True, text=True)
                self.assertEqual(result.returncode, 1, generation)

    def test_missing_or_unknown_switch_is_rejected(self):
        for change in (
            lambda data: data.pop(generator.UID_GENERATION_KEY),
            lambda data: data.update({generator.UID_GENERATION_KEY: "both"}),
        ):
            problems = mutated(change)
            self.assertTrue(any("must be one of" in problem for problem in problems), problems)

    def test_only_the_four_uid_values_follow_the_switch(self):
        legacy = generator.flatten(generator.normalized(self.variant("legacy")), "target")
        target = generator.flatten(generator.normalized(self.variant("target")), "target")
        differing = {name for name in legacy if legacy[name] != target[name]}
        self.assertEqual(differing, set(generator.UID_NAMES))

    def test_recognition_accepts_both_spellings_in_either_position(self):
        # Regenerate the bindings for each key value in a scratch tree and run the real recognition
        # module against them: com and io UIDs are recognised and canonicalised either way.
        script = str(generator.ROOT / "scripts/generate_identities.py")
        probe = (
            "import json, loopz_recognition as r, loopz_identities as i\n"
            "u = ['com.lexasoft.loopz.device.x', 'io.s-dev.loopz.device.x',\n"
            "     'com.lexasoft.loopz.audio.feasibility.v1', 'io.s-dev.loopz.audio.feasibility.v1']\n"
            "m = ['com.lexasoft.loopz.device.model.v2', 'io.s-dev.loopz.device.model.v2']\n"
            "print(json.dumps([[r.is_loopz_device_uid(x) for x in u],\n"
            "  [r.is_loopz_model_uid(x) for x in m], i.TARGET_UID_GENERATION,\n"
            "  r.canonical_device_uid('com.lexasoft.loopz.device.x'),\n"
            "  r.canonical_device_uid('io.s-dev.loopz.device.x')]))\n"
        )
        for generation in ("legacy", "target"):
            with tempfile.TemporaryDirectory() as tmp:
                copy = json.loads(generator.SOURCE.read_text())
                copy[generator.UID_GENERATION_KEY] = generation
                source = Path(tmp) / "identities.json"
                source.write_text(json.dumps(copy))
                subprocess.run(
                    [sys.executable, script, "--source", str(source), "--output-root", tmp],
                    check=True,
                )
                shutil.copy(generator.ROOT / "scripts/loopz_recognition.py", Path(tmp) / "scripts")
                env = {k: v for k, v in os.environ.items() if k != "LOOPZ_IDENTITY_SET"}
                result = subprocess.run(
                    [sys.executable, "-c", probe],
                    cwd=Path(tmp) / "scripts",
                    env={**env, "PYTHONPATH": str(Path(tmp) / "scripts")},
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                devices, models, reported, from_com, from_io = json.loads(result.stdout)
                self.assertEqual(devices, [True] * 4, generation)
                self.assertEqual(models, [True, True], generation)
                self.assertEqual(reported, generation)
                # Active set is current (legacy prefix) in this scratch import: both normalise to it.
                self.assertEqual(from_com, from_io, generation)
        for key, value in UID_VALUES["target"].items():
            self.assertEqual(ids.MECHANICAL_TARGET["CORE_AUDIO_" + key.upper()], value)


# Literal values of both generations, deliberately independent of the selected set: every
# test below must pass in the current build AND in the target build.
OLD = "com.lexasoft.loopz"
NEW = "io.s-dev.loopz"


class Recognition(unittest.TestCase):
    def test_device_uid_accepted_in_both_generations_in_every_build(self):
        for uid in (
            f"{OLD}.device.abc123",
            f"{NEW}.device.abc123",
            f"{OLD}.audio.feasibility.v1",
            f"{NEW}.audio.feasibility.v1",
            f"{OLD}.device.model.v2",
            f"{NEW}.device.model.v2",
        ):
            self.assertTrue(recognition.is_loopz_device_uid(uid), uid)
        for uid in (f"{OLD}.device.abc", f"{NEW}.device.abc"):
            self.assertTrue(recognition.has_loopz_device_prefix(uid), uid)
        for uid in (f"{OLD}.audio.feasibility.v1", f"{NEW}.audio.feasibility.v1"):
            self.assertTrue(recognition.is_single_device_uid(uid), uid)
            self.assertFalse(recognition.has_loopz_device_prefix(uid), uid)
        for uid in (
            "BuiltInSpeakerDevice",
            "",
            None,
            "com.lexasoft.other.device.x",
            "io.s-dev.loopzz.device.x",
        ):
            self.assertFalse(recognition.is_loopz_device_uid(uid), uid)

    def test_saved_uid_of_either_generation_is_written_back_active(self):
        active_prefix = ids.CORE_AUDIO_DEVICE_UID_PREFIX
        for uid in (f"{OLD}.device.abc123", f"{NEW}.device.abc123"):
            self.assertEqual(recognition.canonical_device_uid(uid), active_prefix + "abc123")
            self.assertTrue(recognition.same_device_uid(uid, active_prefix + "abc123"))
        self.assertTrue(recognition.same_device_uid(f"{OLD}.device.abc123", f"{NEW}.device.abc123"))
        self.assertFalse(
            recognition.same_device_uid(f"{OLD}.device.abc123", f"{NEW}.device.abd123")
        )
        for uid in (f"{OLD}.audio.feasibility.v1", f"{NEW}.audio.feasibility.v1"):
            self.assertEqual(recognition.canonical_loopz_uid(uid), ids.CORE_AUDIO_LEGACY_DEVICE_UID)
        self.assertEqual(
            recognition.canonical_device_uid("BuiltInSpeakerDevice"), "BuiltInSpeakerDevice"
        )

    def test_model_uid_is_the_routing_model_of_either_generation(self):
        self.assertTrue(recognition.is_loopz_model_uid(f"{OLD}.device.model.v2"))
        self.assertTrue(recognition.is_loopz_model_uid(f"{NEW}.device.model.v2"))
        self.assertFalse(recognition.is_loopz_model_uid(f"{OLD}.audio.model.v1"))
        self.assertFalse(recognition.is_loopz_model_uid(f"{NEW}.audio.model.v1"))

    def test_bundle_ids_of_either_generation_include_the_exact_root(self):
        for identifier in (
            f"{OLD}.editor",
            f"{OLD}.engine",
            f"{NEW}",
            f"{NEW}.engine",
            f"{NEW}.routing.broker",
        ):
            self.assertTrue(recognition.is_loopz_bundle_id(identifier), identifier)
        self.assertTrue(recognition.is_engine_bundle_id(f"{OLD}.engine"))
        self.assertTrue(recognition.is_engine_bundle_id(f"{NEW}.engine"))
        self.assertFalse(recognition.is_engine_bundle_id(f"{NEW}.editor"))
        for other in (
            "io.s-dev.loopzz",
            "com.lexasoft.loopzer",
            "com.apple.audio.coreaudiod",
            "",
            None,
        ):
            self.assertFalse(recognition.is_loopz_bundle_id(other), other)

    def test_component_kind_and_names_cover_both_generations(self):
        self.assertEqual(recognition.component_kind(f"{OLD}.engine"), "engine")
        self.assertEqual(recognition.component_kind(f"{NEW}.engine"), "engine")
        self.assertEqual(recognition.component_kind(f"{OLD}.editor"), "editor")
        self.assertEqual(recognition.component_kind(NEW), "editor")
        self.assertIsNone(recognition.component_kind("com.apple.finder"))
        labels = recognition.launchd_labels("routing_daemon")
        self.assertEqual(labels[0], ids.LAUNCHD_LABELS_ROUTING_DAEMON)
        self.assertEqual(set(labels), {f"{OLD}.routing", f"{NEW}.routing"})
        self.assertEqual(
            set(recognition.launchd_plist_names("legacy_bridge")),
            {f"{OLD}.bridge.plist", f"{NEW}.bridge.plist"},
        )
        self.assertEqual(
            set(recognition.mach_service_names("editor_control")),
            {f"{OLD}.editor.control", f"{NEW}.editor.control"},
        )
        self.assertEqual(recognition.mach_service_names("unknown"), ())

    def test_pins_accept_both_generations_in_every_build(self):
        for identifier, other in ((f"{OLD}.engine", f"{NEW}.engine"), (NEW, f"{OLD}.editor")):
            for clause in (recognition.pin_clause(identifier), recognition.pin_clause(other)):
                self.assertTrue(clause.startswith("(identifier "), clause)
                self.assertIn(f'identifier "{identifier}"', clause)
                self.assertIn(f'identifier "{other}"', clause)
        self.assertEqual(recognition.pin_clause("private.fixture"), 'identifier "private.fixture"')
        for name in SOURCE["legacy_map"]:
            clause = ids.pin(name)
            self.assertIn(ids.LEGACY["LEGACY_" + SOURCE["legacy_map"][name]], clause)
            self.assertIn(ids.TARGET[name], clause)
            if name in generator.UID_NAMES:
                continue  # Core Audio UIDs are data keys, not signing identifiers.
            self.assertTrue(clause.startswith("("), name)

    def test_every_generated_pin_matches_the_runtime_rule_and_compiles(self):
        csreq = shutil.which("csreq")
        for name in SOURCE["legacy_map"]:
            if name in generator.UID_NAMES:
                continue  # Core Audio UIDs are data keys, not signing identifiers.
            clause = ids.pin(name)
            self.assertEqual(clause, recognition.pin_clause(ids.ACTIVE[name]), name)
            self.assertIn(ids.ACTIVE[name], clause)
            legacy = ids.LEGACY["LEGACY_" + SOURCE["legacy_map"][name]]
            self.assertIn(legacy, clause)
            self.assertTrue(clause.startswith("("), name)
            if csreq:
                requirement = (
                    f"anchor apple generic and {clause} and "
                    f'certificate leaf[subject.OU] = "{ids.TEAM_ID}" and '
                    "certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
                )
                result = subprocess.run(
                    [csreq, "-r=" + requirement, "-t"], capture_output=True, text=True
                )
                self.assertEqual(result.returncode, 0, (requirement, result.stderr))


if __name__ == "__main__":
    unittest.main()
