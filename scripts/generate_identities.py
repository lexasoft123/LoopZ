#!/usr/bin/env python3
"""Generate language bindings for the explicitly recorded LoopZ identities.

identity/loopz-identities.json holds three value sets:
  current  - what this build shipped/ships today (selected by default);
  target   - the io.s-dev.loopz* values, derived mechanically from current;
  legacy   - a frozen record of the shipped com.lexasoft.loopz* values.
LOOPZ_IDENTITY_SET (cmake option / environment) selects which of current and
target the unprefixed bindings expose; recognition code always also accepts legacy.
"""
import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "identity/loopz-identities.json"
GOLDEN = ROOT / "identity/legacy.golden.json"
GROUPS = (
    "identifiers",
    "bundles",
    "launchd_labels",
    "launchd_plists",
    "mach_services",
    "core_audio",
    "defaults_suites",
    "defaults",
    "device_names",
)
LEGACY_ROOT = "com.lexasoft.loopz"
TARGET_ROOT = "io.s-dev.loopz"
# The editor application (and its defaults domain) is exactly the bare root.
TARGET_EXACT = {"com.lexasoft.loopz.editor": TARGET_ROOT}
# Core Audio UIDs are persistent data keys that other apps, aggregate devices and saved mixes
# store. Whether the target set renames them is one switch (owner decision: keep legacy).
UID_GENERATION_KEY = "target_core_audio_uid_generation"
UID_GENERATIONS = ("legacy", "target")
UID_NAMES = (
    "CORE_AUDIO_DEVICE_UID_PREFIX",
    "CORE_AUDIO_LEGACY_DEVICE_UID",
    "CORE_AUDIO_LEGACY_MODEL_UID",
    "CORE_AUDIO_MODEL_UID",
)


def derive_target(value):
    """Mechanical current -> target mapping for one value."""
    if value in TARGET_EXACT:
        return TARGET_EXACT[value]
    if value == LEGACY_ROOT or value.startswith(LEGACY_ROOT + "."):
        return TARGET_ROOT + value[len(LEGACY_ROOT) :]
    return value


def uid_generation(data):
    return data.get(UID_GENERATION_KEY)


def expected_target(data, name, current_value):
    """Target value for one identity; the UID names follow the generation switch."""
    if name in UID_NAMES and uid_generation(data) == "legacy":
        return current_value
    return derive_target(current_value)


def normalized(data):
    """Copy of data whose four target Core Audio UID values are derived from the single switch."""
    data = json.loads(json.dumps(data))
    if uid_generation(data) not in UID_GENERATIONS:
        return data  # validate() reports the key itself
    try:
        current = flatten(data, "current")
    except ValueError:
        return data  # validate() reports the collision
    for name in UID_NAMES:
        key = name[len("CORE_AUDIO_") :].lower()
        data["target"]["core_audio"][key] = expected_target(data, name, current[name])
    return data


def flatten(data, which):
    values = {}
    for group in GROUPS:
        prefix = "" if group == "identifiers" else group.upper() + "_"
        for key, value in data[which][group].items():
            name = prefix + key.upper()
            if name in values:
                raise ValueError(f"identity key collision in {which}: {name}")
            values[name] = value
    return values


def validate(data, golden):
    """Return a list of human-readable problems with the identity source."""
    problems = []
    data = normalized(data)
    if uid_generation(data) not in UID_GENERATIONS:
        problems.append(f"{UID_GENERATION_KEY} must be one of {', '.join(UID_GENERATIONS)}")
    try:
        current = flatten(data, "current")
        target = flatten(data, "target")
    except ValueError as error:
        return [str(error)]
    reserved = {"TEAM_ID"} | {
        "REQUIREMENT_TEMPLATES_" + k.upper() for k in data["requirement_templates"]
    }
    for name in sorted(reserved & set(current)):
        problems.append(f"identity key collides with a shared value: {name}")
    legacy = data["legacy"]
    legacy_names = {"LEGACY_" + key for key in legacy}
    for name in sorted(legacy_names & set(current)):
        problems.append(f"identity key collides with a legacy binding: {name}")
    for name in sorted(set(current) - set(target)):
        problems.append(f"target value missing for current identity: {name}")
    for name in sorted(set(target) - set(current)):
        problems.append(f"target value without a current identity: {name}")
    for name in sorted(set(current) & set(target)):
        expected = expected_target(data, name, current[name])
        if target[name] != expected:
            problems.append(f"target value for {name} is {target[name]!r}, expected {expected!r}")
    # Two different current ids must not collapse into one target id.
    by_target = {}
    for name, value in current.items():
        if name in target:
            by_target.setdefault(target[name], set()).add(value)
    for value, origins in by_target.items():
        if len(origins) > 1:
            problems.append(
                f"distinct current values map to one target {value!r}: {sorted(origins)}"
            )
    if golden is None:
        problems.append("legacy golden file is missing")
    elif legacy != golden.get("legacy"):
        changed = sorted(
            key
            for key in set(legacy) | set(golden.get("legacy", {}))
            if legacy.get(key) != golden.get("legacy", {}).get(key)
        )
        problems.append(
            "frozen legacy values changed vs identity/legacy.golden.json: " + ", ".join(changed)
        )
    p1 = data["p1_installed_policies"]
    template = data["requirement_templates"]["developer_id"]
    if golden is not None and p1 != golden.get("p1_installed_policies"):
        problems.append("p1_installed_policies changed vs identity/legacy.golden.json")
    for key, legacy_key in (
        ("broker_requirement", "ROUTING_BROKER"),
        ("engine_requirement", "ENGINE"),
    ):
        expected = template.format(identifier=legacy["%s" % legacy_key], team_id=data["team_id"])
        if p1.get(key) != expected:
            problems.append(
                f"p1_installed_policies.{key} is not the single-identifier legacy requirement"
            )
    legacy_map = data["legacy_map"]
    declared = set(data["declared_current_differences"])
    # The legacy record, the name->legacy mapping and every identity outside the old namespace
    # are frozen by the golden file: editing them needs a deliberate golden update.
    if golden is not None:
        if legacy_map != golden.get("legacy_map"):
            changed = sorted(
                key
                for key in set(legacy_map) | set(golden.get("legacy_map", {}))
                if legacy_map.get(key) != golden.get("legacy_map", {}).get(key)
            )
            problems.append(
                "legacy_map changed vs identity/legacy.golden.json: " + ", ".join(changed)
            )
        unprefixed = {name: value for name, value in current.items() if name not in legacy_map}
        frozen = golden.get("invariant", {})
        if unprefixed != frozen:
            changed = sorted(
                key
                for key in set(unprefixed) | set(frozen)
                if unprefixed.get(key) != frozen.get(key)
            )
            problems.append(
                "identities outside the legacy map changed vs identity/legacy.golden.json: "
                + ", ".join(changed)
            )
    for name in sorted(set(legacy_map) - set(current)):
        problems.append(f"legacy_map names an unknown identity: {name}")
    for name, legacy_key in sorted(legacy_map.items()):
        if name not in current:
            continue
        if legacy_key not in legacy:
            problems.append(f"legacy_map[{name}] names missing legacy key {legacy_key}")
        elif legacy[legacy_key] != current[name] and name not in declared:
            problems.append(f"current {name} differs from legacy without being declared")
    for name, value in sorted(current.items()):
        if name not in legacy_map and (value == LEGACY_ROOT or value.startswith(LEGACY_ROOT + ".")):
            problems.append(
                f"identity {name} has a com.lexasoft.loopz value but no legacy_map entry"
            )
    for name in sorted(declared - set(current)):
        problems.append(f"declared difference names an unknown identity: {name}")
    for name in sorted(declared):
        if name in legacy_map and name in current and legacy.get(legacy_map[name]) == current[name]:
            problems.append(f"declared difference {name} does not differ from legacy")
    return problems


def clause(values):
    values = list(dict.fromkeys(values))
    parts = [f'identifier "{value}"' for value in values]
    return parts[0] if len(parts) == 1 else "(" + " or ".join(parts) + ")"


def outputs(data=None, root=ROOT):
    data = normalized(data or json.loads(SOURCE.read_text()))
    shared = {"TEAM_ID": data["team_id"]}
    shared.update(
        {
            "REQUIREMENT_TEMPLATES_" + key.upper(): value
            for key, value in data["requirement_templates"].items()
        }
    )
    current = {**flatten(data, "current"), **shared}
    target = {**flatten(data, "target"), **shared}
    legacy = {"LEGACY_" + key: value for key, value in data["legacy"].items()}
    # The io.s-dev.loopz spelling of the Core Audio UIDs whatever the generation switch says:
    # recognition always accepts it, so switching the key later needs no recognition change.
    mechanical = {name: derive_target(current[name]) for name in UID_NAMES}
    names = sorted(current)
    legacy_names = sorted(legacy)
    p1_policies = data["p1_installed_policies"]
    legacy_map = data["legacy_map"]
    pinned = sorted(legacy_map)

    def pin(name, which):
        """identifier clause accepting the active set's value first, then legacy and target."""
        return clause([which[name], data["legacy"][legacy_map[name]], target[name]])

    h = [
        "// Generated by scripts/generate_identities.py; do not edit.",
        "#pragma once",
        "// clang-format off",
        "// LOOPZ_ID_<KEY> is the active set: current by default, target when the build defines",
        "// LOOPZ_IDENTITY_SET_TARGET. LOOPZ_ID_CURRENT_/TARGET_<KEY> expose either set explicitly",
        "// (preprocessor only); LOOPZ_ID_LEGACY_<KEY> is the frozen shipped record.",
        "// LOOPZ_ID_PIN_<KEY> is a code-signing identifier clause accepting legacy AND target ids (active first).",
        "",
    ]
    for name in names:
        h.append(f"#define LOOPZ_ID_CURRENT_{name} {json.dumps(current[name], ensure_ascii=True)}")
    for name in names:
        h.append(f"#define LOOPZ_ID_TARGET_{name} {json.dumps(target[name], ensure_ascii=True)}")
    h.append(f"#define LOOPZ_ID_TARGET_UID_GENERATION {json.dumps(uid_generation(data))}")
    h += [
        f"#define LOOPZ_ID_MECHANICAL_TARGET_{name} {json.dumps(mechanical[name], ensure_ascii=True)}"
        for name in UID_NAMES
    ]
    h.append("#if defined(LOOPZ_IDENTITY_SET_TARGET)")
    h += [f"#define LOOPZ_ID_{name} LOOPZ_ID_TARGET_{name}" for name in names]
    h.append("#else")
    h += [f"#define LOOPZ_ID_{name} LOOPZ_ID_CURRENT_{name}" for name in names]
    h.append("#endif")
    h += [
        f"#define LOOPZ_ID_{name} {json.dumps(legacy[name], ensure_ascii=True)}"
        for name in legacy_names
    ]
    # Exact requirement strings of installed P1/pre-P2 policies (accepted, never written).
    h += [
        f"#define LOOPZ_ID_P1_{key.upper()} {json.dumps(value, ensure_ascii=True)}"
        for key, value in p1_policies.items()
    ]
    h.append("#if defined(LOOPZ_IDENTITY_SET_TARGET)")
    h += [
        f"#define LOOPZ_ID_PIN_{name} {json.dumps(pin(name, target), ensure_ascii=True)}"
        for name in pinned
    ]
    h.append("#else")
    h += [
        f"#define LOOPZ_ID_PIN_{name} {json.dumps(pin(name, current), ensure_ascii=True)}"
        for name in pinned
    ]
    h.append("#endif")
    # X-macro tables pairing every named component identity with its frozen legacy value, so
    # recognition helpers need no hand-maintained lists.
    for group in ("bundles", "launchd_labels", "launchd_plists", "mach_services"):
        prefix = group.upper() + "_"
        rows = [
            f"X({key}, LOOPZ_ID_{prefix}{key.upper()}, LOOPZ_ID_LEGACY_{legacy_map[prefix + key.upper()]}, LOOPZ_ID_TARGET_{prefix}{key.upper()})"
            for key in data["current"][group]
            if prefix + key.upper() in legacy_map
        ]
        h.append(f"#define LOOPZ_ID_PAIRS_{group.upper()}(X) \\")
        h.append(" \\\n".join("    " + row for row in rows))
    h += ["", "#ifdef __cplusplus", "namespace loopz::macos::identities {"]
    h += [f"inline constexpr char {name}[] = LOOPZ_ID_{name};" for name in names + legacy_names]
    h += ["} // namespace loopz::macos::identities", "#endif", "// clang-format on", ""]

    def mapping(values):
        return "{" + ", ".join(f"{key!r}: {values[key]!r}" for key in sorted(values)) + "}"

    py = [
        "# Generated by scripts/generate_identities.py; do not edit.",
        "# fmt: off",
        "import os",
        "",
        f"CURRENT = {mapping(current)}",
        f"TARGET = {mapping(target)}",
        f"TARGET_UID_GENERATION = {uid_generation(data)!r}",
        f"MECHANICAL_TARGET = {mapping(mechanical)}",
        f"LEGACY = {mapping(legacy)}",
        f"LEGACY_MAP = {mapping(legacy_map)}",
        "IDENTITY_SET = os.environ.get('LOOPZ_IDENTITY_SET', 'current') or 'current'",
        "if IDENTITY_SET not in ('current', 'target'):",
        "    raise ValueError('LOOPZ_IDENTITY_SET must be current or target')",
        "ACTIVE = TARGET if IDENTITY_SET == 'target' else CURRENT",
        "globals().update(ACTIVE)",
        "globals().update(LEGACY)",
        f"P1_BROKER_REQUIREMENT = {p1_policies['broker_requirement']!r}",
        f"P1_ENGINE_REQUIREMENT = {p1_policies['engine_requirement']!r}",
        "",
        "",
        "def pin(name):",
        '    """identifier clause accepting legacy and target identities of name (active listed first)."""',
        "    values = list(dict.fromkeys([ACTIVE[name], LEGACY[f'LEGACY_{LEGACY_MAP[name]}'], TARGET[name]]))",
        "    parts = [f'identifier \"{value}\"' for value in values]",
        "    return parts[0] if len(parts) == 1 else '(' + ' or '.join(parts) + ')'",
        "",
    ]
    cmake = ["# Generated by scripts/generate_identities.py; do not edit."]
    cmake.append('if(NOT DEFINED LOOPZ_IDENTITY_SET OR LOOPZ_IDENTITY_SET STREQUAL "")')
    cmake.append('  set(LOOPZ_IDENTITY_SET "current")')
    cmake.append("endif()")
    cmake.append(
        'if(NOT LOOPZ_IDENTITY_SET STREQUAL "current" AND NOT LOOPZ_IDENTITY_SET STREQUAL "target")'
    )
    cmake.append('  message(FATAL_ERROR "LOOPZ_IDENTITY_SET must be current or target")')
    cmake.append("endif()")
    cmake += [f"set(LOOPZ_ID_CURRENT_{name} {json.dumps(current[name])})" for name in names]
    cmake += [f"set(LOOPZ_ID_TARGET_{name} {json.dumps(target[name])})" for name in names]
    cmake.append(f"set(LOOPZ_ID_TARGET_UID_GENERATION {json.dumps(uid_generation(data))})")
    cmake += [f"set(LOOPZ_ID_{name} {json.dumps(legacy[name])})" for name in legacy_names]
    cmake.append('if(LOOPZ_IDENTITY_SET STREQUAL "target")')
    cmake += [f"  set(LOOPZ_ID_{name} ${{LOOPZ_ID_TARGET_{name}}})" for name in names]
    cmake.append("else()")
    cmake += [f"  set(LOOPZ_ID_{name} ${{LOOPZ_ID_CURRENT_{name}}})" for name in names]
    cmake += ["endif()", ""]
    return {
        root / "native/platform/macos/include/loopz/macos/identities.hpp": "\n".join(h),
        root / "scripts/loopz_identities.py": "\n".join(py),
        root / "cmake/loopz-identities.cmake": "\n".join(cmake),
    }


def with_uid_generation(data, generation):
    """Copy of data with ONLY the switch changed (the target UID values follow it)."""
    data = json.loads(json.dumps(data))
    data[UID_GENERATION_KEY] = generation
    return data


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--source", type=Path, default=SOURCE, help="identity JSON (tests)")
    parser.add_argument("--output-root", type=Path, default=ROOT, help="root of generated files")
    args = parser.parse_args()
    data = json.loads(args.source.read_text())
    golden = json.loads(GOLDEN.read_text()) if GOLDEN.exists() else None
    problems = validate(data, golden)
    if problems:
        print("Identity source is invalid:\n  " + "\n  ".join(problems), file=sys.stderr)
        return 1
    stale = []
    for path, content in outputs(data, args.output_root).items():
        if args.check:
            if not path.exists() or path.read_text() != content:
                stale.append(str(path.relative_to(args.output_root)))
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)
    if stale:
        print("Generated identity files are stale: " + ", ".join(stale), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
