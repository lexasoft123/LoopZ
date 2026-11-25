#!/usr/bin/env python3
"""Build a signed, self-contained DMG. Python is a build tool, never shipped."""
import os

# Release packaging must use the same generated identities as release-target.
if __name__ == "__main__":
    os.environ["LOOPZ_IDENTITY_SET"] = "target"

import loopz_identities as loopz_id
from loopz_recognition import pin_clause
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

from desktop_install import requirement
from distribution_signing import require_distribution_signature
from stage_signed import ROOT, certificate_password, signing_environment
from identity_binary_provenance import verify as verify_binary_provenance

VERSION = "0.2.4"
TEAM = loopz_id.TEAM_ID


def run(args, **kwargs):
    result = subprocess.run(
        list(map(str, args)), capture_output=True, text=True, timeout=180, **kwargs
    )
    if result.returncode:
        raise RuntimeError(f"Release operation failed: {Path(str(args[0])).name}")
    return result


def sign(path, identifier, environment, engine=False):
    args = [
        "/usr/bin/codesign",
        "--force",
        "--sign",
        environment["LOOPZ_ENGINE_SIGNING_IDENTITY"],
        "--keychain",
        environment["LOOPZ_ENGINE_SIGNING_KEYCHAIN"],
        "--options",
        "runtime",
        "--timestamp",
        "--identifier",
        identifier,
    ]
    if engine:
        args += ["--entitlements", ROOT / "packaging/entitlements.engine.plist"]
    run([*args, path], env=environment)
    require_distribution_signature(path, identifier, requirement(identifier), engine=engine)


def verify_release_identities(build_dir):
    app = build_dir / "LoopZ.app"
    bundles = {
        app: loopz_id.TARGET["BUNDLES_EDITOR"],
        build_dir / "LoopZ Engine.app": loopz_id.TARGET["BUNDLES_ENGINE"],
        build_dir
        / "routing-migration/LoopZAudio.driver": loopz_id.TARGET["BUNDLES_DRIVER_COMBINED"],
    }
    for bundle, expected in bundles.items():
        with (bundle / "Contents/Info.plist").open("rb") as plist:
            if plistlib.load(plist).get("CFBundleIdentifier") != expected:
                raise ValueError("Release bundle identity does not match the target set")
    identity = json.loads(run([app / "Contents/MacOS/LoopZ", "--identity-info"]).stdout)
    if identity != {
        "bundleId": loopz_id.TARGET["BUNDLES_EDITOR"],
        "migrationEnabled": True,
        "targetIdentityBuild": True,
    }:
        raise ValueError("Release editor does not report target identity migration enabled")


def build(build_dir, output, config, diagnostic=False):
    cache = (build_dir / "CMakeCache.txt").read_text()
    if "CMAKE_BUILD_TYPE:STRING=Release" not in cache:
        raise ValueError("Distribution requires a Release build")
    diagnostic_build = "LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER:BOOL=ON" in cache
    if diagnostic_build != diagnostic:
        raise ValueError(
            "Diagnostic builds require explicit --diagnostic packaging; never ship them"
        )
    binaries = [
        "LoopZ.app/Contents/MacOS/LoopZ",
        "LoopZ.app/Contents/MacOS/LoopZLogin",
        "LoopZ Engine.app/Contents/MacOS/LoopZ Engine",
        "LoopZSetup",
        "routing-migration/LoopZAudio.driver/Contents/MacOS/LoopZAudio",
        "loopz-routing-broker",
        "loopz-config",
        "loopz-routing-install-check",
    ]
    for binary in binaries:
        metadata = run(["/usr/bin/xcrun", "vtool", "-show-build", build_dir / binary]).stdout
        if not any(line.strip() == "minos 14.2" for line in metadata.splitlines()):
            raise ValueError("Every shipped executable must target macOS 14.2")
    if (
        "LOOPZ_IDENTITY_SET:STRING=target" not in cache
        or "LOOPZ_MIGRATE_IDENTITY:BOOL=ON" not in cache
    ):
        raise ValueError("Distribution requires the release-target preset")
    verify_binary_provenance(
        build_dir / "LoopZ.app/Contents/MacOS/LoopZ", build_dir / "LoopZSetup", diagnostic
    )
    verify_release_identities(build_dir)
    architecture = run(
        ["/usr/bin/lipo", "-archs", build_dir / "LoopZ.app/Contents/MacOS/LoopZ"]
    ).stdout.strip()
    if architecture not in ("arm64", "x86_64"):
        raise ValueError("Release builds must contain exactly one supported architecture")
    tag = f"v{VERSION}"
    if json.loads((ROOT / "interface/package.json").read_text())["version"] != VERSION:
        raise ValueError("Release versions disagree")
    output.mkdir(parents=True, exist_ok=True)
    suffix = "-diag" if diagnostic else ""
    dmg = output / f"LoopZ-{VERSION}{suffix}-macOS-{architecture}.dmg"
    if dmg.exists():
        raise ValueError("Refusing to replace an existing release artifact")
    certificate = Path(config["certificateFile"]).expanduser().resolve()
    password_store = Path(config.get("passwordStore", "")).expanduser()
    with tempfile.TemporaryDirectory(prefix="loopz-release-", dir=output) as temporary:
        root = Path(temporary)
        image = root / "image"
        image.mkdir()
        app = image / "LoopZ.app"
        shutil.copytree(build_dir / "LoopZ.app", app)
        audio = app / "Contents/Resources/AudioComponents"
        audio.mkdir(parents=True)
        helper = app / "Contents/Library/Helpers/LoopZSetup"
        helper.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(build_dir / "LoopZSetup", helper)
        shutil.copytree(build_dir / "LoopZ Engine.app", audio / "LoopZ Engine.app")
        shutil.copytree(
            build_dir / "routing-migration/LoopZAudio.driver", audio / "LoopZAudio.driver"
        )
        for name in ("loopz-routing-broker", "loopz-config", "loopz-routing-install-check"):
            shutil.copy2(build_dir / name, audio / name)
        broker_requirement = (
            f"anchor apple generic and {pin_clause(loopz_id.BUNDLES_ROUTING_BROKER)} and "
            f'certificate leaf[subject.OU] = "{TEAM}" and '
            "certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        )
        engine_requirement = (
            f"anchor apple generic and {pin_clause(loopz_id.BUNDLES_ENGINE)} and "
            f'certificate leaf[subject.OU] = "{TEAM}" and '
            "certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        )
        pin = json.dumps({"protocol": 2, "brokerRequirement": broker_requirement}, indent=2) + "\n"
        (audio / "routing-service.json").write_text(pin)
        resources = audio / "LoopZAudio.driver/Contents/Resources"
        resources.mkdir(exist_ok=True)
        (resources / "routing-service.json").write_text(pin)
        daemon = {
            "AssociatedBundleIdentifiers": [loopz_id.BUNDLES_EDITOR],
            "Label": loopz_id.LAUNCHD_LABELS_ROUTING_DAEMON,
            "ProgramArguments": [
                "/Library/Application Support/LoopZ/loopz-routing-broker",
                "--engine-requirement",
                engine_requirement,
            ],
            "MachServices": {loopz_id.MACH_SERVICES_ROUTING_AUDIO_SERVER_PLUGIN: True},
            "KeepAlive": True,
            "RunAtLoad": True,
            "ProcessType": "Background",
            "ThrottleInterval": 3,
        }
        (audio / loopz_id.LAUNCHD_PLISTS_ROUTING_DAEMON).write_bytes(plistlib.dumps(daemon))
        components = {
            helper: loopz_id.BUNDLES_SETUP_HELPER,
            app / "Contents/MacOS/LoopZLogin": loopz_id.BUNDLES_LOGIN_ITEM,
            audio / "LoopZ Engine.app": loopz_id.BUNDLES_ENGINE,
            audio / "LoopZAudio.driver": loopz_id.BUNDLES_DRIVER_COMBINED,
            audio / "loopz-routing-broker": loopz_id.BUNDLES_ROUTING_BROKER,
            audio / "loopz-config": loopz_id.BUNDLES_CONFIG,
            audio / "loopz-routing-install-check": loopz_id.ROUTING_INSTALL_CHECK,
        }
        with signing_environment(certificate, certificate_password(password_store)) as environment:
            for path, identifier in components.items():
                sign(path, identifier, environment, engine=identifier.endswith(".engine"))
            sign(app, loopz_id.BUNDLES_EDITOR, environment)
            # Read-only end-to-end payload validation. No admin prompt or installation.
            run([helper, "--verify-payload"])
            (image / "Applications").symlink_to("/Applications")
            (image / "Read me.txt").write_text(
                ("DEVELOPER DIAGNOSTIC BUILD — NOT A RELEASE\n\n" if diagnostic else "")
                + "LoopZ 0.2.4 for macOS 14.2 or later\n\n"
                "Drag LoopZ to Applications, then open it. On a fresh Mac, choose\n"
                "Settings > Install audio components and authorize macOS once.\n"
                "The driver and background service stay installed separately.\n"
                "Python, Node.js and developer tools are not required to use LoopZ.\n\n"
                "Existing LoopZ installations keep their driver and audio defaults.\n"
                "Use Settings > Audio components to update or repair them.\n\n"
                "https://github.com/lexasoft123/LoopZ\n"
            )
            run(
                [
                    "/usr/bin/hdiutil",
                    "create",
                    "-volname",
                    f"LoopZ {VERSION}",
                    "-srcfolder",
                    image,
                    "-format",
                    "UDZO",
                    "-ov",
                    dmg,
                ]
            )
            run(
                [
                    "/usr/bin/codesign",
                    "--sign",
                    environment["LOOPZ_ENGINE_SIGNING_IDENTITY"],
                    "--keychain",
                    environment["LOOPZ_ENGINE_SIGNING_KEYCHAIN"],
                    "--timestamp",
                    dmg,
                ],
                env=environment,
            )
        record = {
            "version": VERSION,
            "tag": tag,
            "architecture": architecture,
            "minimumMacOS": "14.2",
            "artifact": str(dmg.resolve()),
            "sha256": hashlib.sha256(dmg.read_bytes()).hexdigest(),
            "createdAt": datetime.now(timezone.utc).isoformat(),
            "notarized": False,
            "diagnosticOnly": diagnostic,
            "payloadVerified": True,
            "pythonRequiredByUser": False,
            "firstInstallVerified": False,
            "commit": run(["git", "rev-parse", "HEAD"]).stdout.strip(),
            "sourceDirty": bool(run(["git", "status", "--porcelain"]).stdout.strip()),
        }
        (output / f"LoopZ-{VERSION}{suffix}-{architecture}.json").write_text(
            json.dumps(record, indent=2) + "\n"
        )
        print(json.dumps(record, indent=2))
        return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, default=ROOT / "build/release-target")
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/release-0.2.4")
    parser.add_argument("--config", type=Path, default=ROOT / ".local/macos-signing.json")
    parser.add_argument(
        "--diagnostic", action="store_true", help="Explicitly package a developer diagnostic build"
    )
    args = parser.parse_args()
    build(
        args.build.resolve(),
        args.output.resolve(),
        json.loads(args.config.read_text()),
        args.diagnostic,
    )


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError):
        raise SystemExit(
            "Release packaging failed. No installed components were changed."
        ) from None
