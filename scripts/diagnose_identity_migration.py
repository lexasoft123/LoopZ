#!/usr/bin/env python3
"""Run on the affected Mac as its signed-in user; diagnostic app must already be installed.

Uses only the production diagnostic CLI. Never invokes sudo, asks for TCC access,
edits consent, installs anything, or signals Core Audio. An allow-activation call
authorizes the app's existing helper activation (which can interrupt all audio).
"""

import argparse
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import time

APP = Path("/Applications/LoopZ.app")
PREFIXES = ("com.lexasoft.loopz", "io.s-dev.loopz")
KINDS = ("microphone", "application-capture")
DEFAULTS = ("defaultInput", "defaultOutput", "defaultSystemOutput")
UNCERTAIN = {
    "maintenance-timeout",
    "maintenance-interrupted",
    "helper-unavailable",
    "identity-driver-failed",
    "identity-editor-failed",
}
MAX_ACTIVATIONS = 3
# The helper allows ten minutes for HAL readiness; the app transport allows
# fifteen for that wait plus rollback. Retain the client's authoritative reply.
DRIVE_TIMEOUT_SECONDS = 1080
LOG_PREDICATE = (
    '(process == "LoopZSetup" OR process == "launchd" OR process == "smd" '
    'OR process == "tccd" OR process == "coreaudiod" OR process BEGINSWITH "LoopZ") '
    'AND (subsystem CONTAINS[c] "loopz" OR eventMessage CONTAINS[c] "loopz") '
    'AND NOT (subsystem BEGINSWITH "com.apple.security" OR process == "securityd")'
)


def utcnow():
    return datetime.now(timezone.utc)


def json_value(text):
    """Accept exactly one JSON document; incidental stdout is an evidence failure."""
    try:
        return json.loads(text)
    except (ValueError, TypeError):
        return None


class CommandRunner:
    def __call__(self, args, timeout=45):
        start = utcnow()
        monotonic = time.monotonic()
        try:
            result = subprocess.run(
                list(map(str, args)), capture_output=True, text=True, timeout=timeout
            )
            code, stdout, stderr = result.returncode, result.stdout, result.stderr
        except subprocess.TimeoutExpired as error:
            code = 124
            stdout = error.stdout or ""
            stderr = error.stderr or ""
            if isinstance(stdout, bytes):
                stdout = stdout.decode(errors="replace")
            if isinstance(stderr, bytes):
                stderr = stderr.decode(errors="replace")
            stderr += "\nCollector timeout; helper outcome is uncertain; do not retry.\n"
        except OSError as error:
            code, stdout, stderr = 127, "", str(error)
        return {
            "command": list(map(str, args)),
            "start": start.isoformat(),
            "end": utcnow().isoformat(),
            "durationMs": round((time.monotonic() - monotonic) * 1000),
            "exit": code,
            "stdout": stdout,
            "stderr": stderr,
        }


def inventory(root):
    """Metadata only, never follow symlinks or read support-file payloads."""
    result = []
    if not root.exists():
        return [{"path": str(root), "missing": True}]

    def failed(error):
        result.append({"path": str(error.filename), "error": str(error)})

    for directory, directories, files in os.walk(root, onerror=failed, followlinks=False):
        for name in sorted(directories + files):
            path = Path(directory) / name
            try:
                info = path.lstat()
                result.append(
                    {
                        "path": str(path),
                        "size": info.st_size,
                        "mode": stat.filemode(info.st_mode),
                    }
                )
            except OSError as error:
                failed(error)
    return result


def pending_record(path, uid):
    """Read only this user's bounded regular pending record, without following links."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != uid
            or info.st_nlink != 1
            or info.st_size > 1024 * 1024
        ):
            raise ValueError("Unsafe or oversized user pending record")
        with os.fdopen(fd, "rb", closefd=False) as stream:
            value = plistlib.load(stream)
        if not isinstance(value, dict):
            raise ValueError("Pending record is not a dictionary")
        return value
    finally:
        os.close(fd)


def recorded_choices(record):
    if record.get("loginChoice") not in ("on", "off"):
        raise ValueError("A persisted explicit loginChoice is required; no choice is invented")
    waived = record.get("consentWaived", {})
    if not isinstance(waived, dict):
        raise ValueError("Invalid persisted waivers")
    return record["loginChoice"], [kind for kind in KINDS if waived.get(kind) is True]


def labels_in(text):
    return sorted(set(re.findall(r"(?:com\.lexasoft|io\.s-dev)\.loopz[\w.-]*", text)))


def launch_fields(text):
    fields = {}
    for field in ("state", "pid", "path", "program", "last exit code", "last terminating signal"):
        match = re.search(r"^\s*" + re.escape(field) + r"\s*=\s*(.+)$", text, re.M)
        if match:
            fields[field] = match[1].strip()
    return fields


def legacy_running(launch):
    for target, observation in launch.get("jobs", {}).items():
        if (
            target.endswith("/com.lexasoft.loopz.session")
            and observation.get("exit") == 0
            and observation.get("fields", {}).get("state") == "running"
            and observation.get("fields", {}).get("pid", "").isdigit()
            and int(observation["fields"]["pid"]) > 0
        ):
            return True
    return False


def audio_defaults(audio):
    """Core Audio's public system_profiler default flags, keyed by device UID/name."""
    found = {key: [] for key in DEFAULTS}
    flags = {
        "coreaudio_default_audio_input_device": "defaultInput",
        "coreaudio_default_audio_output_device": "defaultOutput",
        "coreaudio_default_audio_system_device": "defaultSystemOutput",
        "coreaudio_default_system_output_device": "defaultSystemOutput",
    }

    def visit(value):
        if isinstance(value, dict):
            identifier = value.get("coreaudio_device_uid") or value.get("_name")
            for flag, key in flags.items():
                if value.get(flag) in (True, "spaudio_yes", "Yes", "yes") and identifier:
                    found[key].append(identifier)
            for child in value.values():
                visit(child)
        elif isinstance(value, list):
            for child in value:
                visit(child)

    visit(audio)
    return {key: values[0] for key, values in found.items() if len(values) == 1}


def helper_result(envelope):
    if not isinstance(envelope, dict):
        return {}
    result = envelope.get("result", {})
    if not isinstance(result, dict):
        return {}
    nested = result.get("result", result)
    return nested if isinstance(nested, dict) else {}


def valid_envelope(envelope):
    return (
        isinstance(envelope, dict)
        and type(envelope.get("ok")) is bool
        and isinstance(envelope.get("snapshot"), dict)
        and isinstance(envelope.get("result"), dict)
    )


def migration_complete(envelope):
    snapshot = envelope.get("snapshot", {}) if isinstance(envelope, dict) else {}
    result = helper_result(envelope)
    return (
        machine_migrated(envelope)
        or snapshot.get("state") == "complete"
        or (
            result.get("ok") is True
            and (
                result.get("identityMigrated") is True or result.get("accountDataMigrated") is True
            )
            and not result.get("activationRequired")
            and not result.get("identityMigrationPending")
        )
    )


def machine_migrated(envelope):
    if not isinstance(envelope, dict):
        return False
    values = [envelope, envelope.get("snapshot"), envelope.get("result"), helper_result(envelope)]
    return any(
        isinstance(value, dict)
        and value.get("identityMachineMigrated") is True
        and value.get("targetIdentityVerified") is True
        for value in values
    )


def migrated_jobs(launch, uid):
    jobs = launch.get("jobs", {})
    required = ("system/io.s-dev.loopz.routing", f"gui/{uid}/io.s-dev.loopz.session")
    target_running = all(
        jobs.get(label, {}).get("exit") == 0
        and jobs[label].get("fields", {}).get("state") == "running"
        and str(jobs[label].get("fields", {}).get("pid", "")).isdigit()
        and int(jobs[label]["fields"]["pid"]) > 0
        for label in required
    )
    legacy = [
        label
        for label, observation in jobs.items()
        if "/com.lexasoft." in label and observation.get("exit") == 0
    ]
    return {
        "targetJobsRunning": target_running,
        "legacyJobsLoaded": legacy,
        "noLegacyJobsLoaded": not legacy,
    }


def audio_client_summary(observation):
    return {key: observation.get(key) for key in ("time", "processes", "airPlayRegistrationCount")}


def uncertain(attempt):
    if (
        attempt.get("action") == "status"
        and attempt["command"]["exit"] == 0
        and valid_envelope(attempt.get("json"))
        and attempt["json"].get("ok") is True
    ):
        # Status observes a persisted previous failure; it sends no mutation.
        # A new explicit recover is allowed to resolve that durable record.
        return False
    return (
        attempt["command"]["exit"] in (124, 127)
        or not valid_envelope(attempt.get("json"))
        or helper_result(attempt["json"]).get("code") in UNCERTAIN
    )


def step_evidence(lines):
    events = []
    cause, ended = None, None
    for line in lines:
        if isinstance(line, dict):
            message, timestamp = line.get("message", ""), line.get("timeMs")
        elif isinstance(line, str):
            message = line
            timestamp = None
            match = re.match(r"(\d{4}-\d\d-\d\dT[\d:.]+Z)", line)
            if match:
                timestamp = (
                    datetime.fromisoformat(match[1].replace("Z", "+00:00")).timestamp() * 1000
                )
        else:
            continue
        if not isinstance(message, str):
            continue
        step = re.search(r"identity step: ([\w-]+)", message)
        prestep = re.search(r"identity prestep: ([\w-]+) \+(\d+) ms", message)
        failure = re.search(
            r"identity migration failed after step ([\w-]+): (.*); rolling back", message
        )
        if prestep:
            if cause is None:
                ended = "prestep:" + prestep[1]
            events.append(
                {"prestep": prestep[1], "elapsedFromStartMs": int(prestep[2]), "timeMs": timestamp}
            )
        if step:
            if cause is None:
                ended = step[1]
            events.append({"step": step[1], "timeMs": timestamp})
        if failure:
            ended, cause = failure[1], failure[2]
            events.append({"failedAfter": ended, "cause": cause, "timeMs": timestamp})
        maintenance_failure = re.search(r"(?:^|helper: )maintenance failed: (.*)", message)
        if maintenance_failure and cause is None:
            cause = maintenance_failure[1]
            events.append({"failedAfter": ended, "cause": cause, "timeMs": timestamp})
    # Helper logs can also appear in app files; deduplicate before timing them.
    unique = {json.dumps(event, sort_keys=True): event for event in events}
    events = sorted(unique.values(), key=lambda event: event["timeMs"] or 0)
    for before, after in zip(events, events[1:]):
        if before["timeMs"] is not None and after["timeMs"] is not None:
            before["elapsedToNextMs"] = round(after["timeMs"] - before["timeMs"])
    return {"endedAfter": ended, "cause": cause, "events": events}


def hypothesis_verdict(evidence):
    step, cause = evidence.get("endedAfter"), evidence.get("cause") or ""
    match = None
    if step == "identity-user-started" and any(
        text in cause
        for text in (
            "validation device",
            "validation graph",
            "not discovered the new audio driver",
            "Audio maintenance: launchctl failed",
        )
    ):
        match = "H1"
    if "saved audio graph is still reconnecting" in cause:
        match = {"identity-activated": "H2", "identity-user-started": "H3"}.get(step)
    if any(text in cause for text in ("original audio device", "original audio selection")):
        match = "H4"
    if any(
        text in cause
        for text in (
            "Core Audio changed during identity verification",
            "Another account needs the legacy identity",
            "active user changed",
        )
    ):
        match = "H5"
    result = {
        hypothesis: {
            "verdict": (
                "supported"
                if hypothesis == match
                else "refuted as the immediate cause" if match else "unresolved"
            ),
            "evidence": f"last step={step or 'unobserved'}; cause={cause or 'unobserved'}",
        }
        for hypothesis in ("H1", "H2", "H3", "H4", "H5")
    }
    named = {
        "ready-timeout": any(
            text in cause.lower()
            for text in ("initializ", "catalog checker response timed out", "audio-not-ready")
        ),
        "AirPlay-accumulation": (evidence.get("airPlayRegistrationCount") or 0) > 64,
        "validation-conflict": step in ("identity-activated", "identity-user-started")
        and any(
            text in cause.lower()
            for text in ("validation", "not discovered the new audio driver", "exclusive helper")
        ),
    }
    for name, supported in named.items():
        result[name] = {
            "verdict": "supported" if supported else "unresolved",
            "evidence": f"last step={step or 'unobserved'}; cause={cause or 'unobserved'}; AirPlay registrations={evidence.get('airPlayRegistrationCount', 'unobserved')}",
        }
    return result


class Collector:
    def __init__(self, output, runner=None, home=None, uid=None):
        self.output = output
        self.run = runner or CommandRunner()
        self.home = home or Path.home()
        self.uid = os.getuid() if uid is None else uid
        self.logs = self.home / "Library/Logs/LoopZ"
        self.support = self.home / "Library/Application Support/LoopZ"
        self.executable = APP / "Contents/MacOS/LoopZ"
        self.attempts = []
        self.activations = 0
        self.observation_errors = []

    def command(self, args, timeout=45):
        return self.run(list(map(str, args)), timeout=timeout)

    def launch_state(self):
        domains, jobs = {}, {}
        labels = {
            prefix + suffix
            for prefix in PREFIXES
            for suffix in (".session", ".routing", ".setup", ".login")
        }
        for domain in ("system", f"gui/{self.uid}"):
            domains[domain] = self.command(["/bin/launchctl", "print", domain])
            labels.update(labels_in(domains[domain]["stdout"]))
        # Every observed label is queried in both domains, including absent jobs.
        for domain in domains:
            for label in sorted(labels):
                target = f"{domain}/{label}"
                result = self.command(["/bin/launchctl", "print", target])
                result["fields"] = launch_fields(result["stdout"])
                jobs[target] = result
        return {"domains": domains, "jobs": jobs}

    def audio_state(self):
        result = self.command(["/usr/sbin/system_profiler", "SPAudioDataType", "-json"], timeout=90)
        result["json"] = json_value(result["stdout"])
        result["defaults"] = audio_defaults(result["json"])
        # A successful device read lets a default that is absent on both sides (for example no
        # input device on a Mac mini) count as verified unchanged; an unreadable read does not.
        result["readOk"] = bool(
            result["exit"] == 0
            and isinstance(result["json"], dict)
            and result["json"].get("SPAudioDataType")
        )
        return result

    def between(self):
        return {
            "time": utcnow().isoformat(),
            "launchctl": self.launch_state(),
            "audio": self.audio_state(),
            "coreAudio": self.core_audio_state(),
            "audioClients": self.audio_client_state(),
        }

    def audio_client_state(self):
        result = self.command(["/bin/ps", "-axo", "pid=,etime=,lstart=,comm="])
        processes = []
        selected = []
        for line in result["stdout"].splitlines():
            fields = line.split(None, 7)
            if len(fields) != 8 or fields[7] not in (
                "/usr/sbin/coreaudiod",
                "/usr/libexec/AirPlayXPCHelper",
            ):
                continue
            try:
                started = datetime.strptime(
                    " ".join(fields[2:7]), "%a %b %d %H:%M:%S %Y"
                ).astimezone()
                processes.append(
                    {
                        "pid": int(fields[0]),
                        "elapsed": fields[1],
                        "started": started.isoformat(),
                        "command": fields[7],
                    }
                )
                selected.append(line)
            except ValueError:
                continue
        result["stdout"] = "\n".join(selected)
        core = next((item for item in processes if item["command"] == "/usr/sbin/coreaudiod"), None)
        observation = {
            "time": utcnow().isoformat(),
            "processes": processes,
            "command": result,
            "airPlayRegistrationCount": None,
        }
        if core:
            start = datetime.fromisoformat(core["started"]).astimezone(timezone.utc)
            logs = self.command(
                [
                    "/usr/bin/log",
                    "show",
                    "--style",
                    "ndjson",
                    "--timezone",
                    "UTC",
                    "--start",
                    start.strftime("%Y-%m-%d %H:%M:%S"),
                    "--info",
                    "--predicate",
                    'process == "coreaudiod" AND eventMessage CONTAINS "Registering remote driver with bundle id com.apple.AirPlayXPCHelper"',
                ],
                timeout=90,
            )
            count = 0
            for line in logs["stdout"].splitlines():
                value = json_value(line)
                if (
                    isinstance(value, dict)
                    and value.get("processID") == core["pid"]
                    and "Registering remote driver with bundle id com.apple.AirPlayXPCHelper"
                    in value.get("eventMessage", "")
                ):
                    count += 1
            observation["airPlayRegistrationCount"] = count if logs["exit"] == 0 else None
            observation["registrationLog"] = logs
        return observation

    def core_audio_state(self):
        result = self.command(["/bin/ps", "-axo", "pid=,pcpu=,comm="])
        processes = []
        selected = []
        for line in result["stdout"].splitlines():
            fields = line.split(None, 2)
            if len(fields) != 3 or fields[2] != "/usr/sbin/coreaudiod":
                continue
            selected.append(line)
            try:
                processes.append(
                    {"pid": int(fields[0]), "cpuPercent": float(fields[1]), "command": fields[2]}
                )
            except ValueError:
                continue
        result["stdout"] = "\n".join(selected)
        return {"time": utcnow().isoformat(), "processes": processes, "command": result}

    def log_offsets(self):
        result = {}
        for path in [*self.logs.glob("app-*.log"), self.logs / "engine.log"]:
            try:
                info = path.stat()
                result[str(path)] = (info.st_ino, info.st_size)
            except OSError:
                pass
        return result

    def new_logs(self, offsets, tail=False):
        result = {}
        for path in sorted({*self.logs.glob("app-*.log"), self.logs / "engine.log"}):
            try:
                info = path.stat()
                inode, offset = offsets.get(str(path), (None, 0))
                offset = offset if inode == info.st_ino and offset <= info.st_size else 0
                if tail:
                    offset = max(0, info.st_size - 65536)
                with path.open("rb") as stream:
                    stream.seek(offset)
                    result[str(path)] = stream.read().decode(errors="replace")
            except OSError as error:
                result[str(path)] = f"UNOBSERVABLE: {error}"
        return result

    def state(self):
        state = self.between()
        for name, flag in (
            ("identity", "--identity-info"),
            ("installation", "--installation-status"),
            ("routing", "--routing-status"),
        ):
            state[name] = self.command([self.executable, flag], timeout=90)
            state[name]["json"] = json_value(state[name]["stdout"])
        state["identityStatus"] = self.command(
            [self.executable, "--audio-maintenance", "identity-status"], timeout=150
        )
        state["identityStatus"]["json"] = json_value(state["identityStatus"]["stdout"])
        state["signature"] = self.command(["/usr/bin/codesign", "-dv", "--verbose=4", APP])
        state["verifySignature"] = self.command(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", APP]
        )
        state["version"] = self.command(
            ["/usr/bin/plutil", "-convert", "json", "-o", "-", APP / "Contents/Info.plist"]
        )
        state["processes"] = self.command(["/bin/ps", "-axo", "pid,ppid,uid,etime,command"])
        state["processes"]["stdout"] = "\n".join(
            line for line in state["processes"]["stdout"].splitlines() if "loopz" in line.lower()
        )
        state["files"] = {
            str(root): inventory(root)
            for root in (
                Path("/Library/Application Support/LoopZ"),
                self.support,
                Path("/Library/Audio/Plug-Ins/HAL"),
            )
        }
        state["logTail"] = self.new_logs({}, tail=True)
        try:
            state["pending"] = pending_record(
                self.support / "identity-account-pending.plist", self.uid
            )
        except (OSError, ValueError, plistlib.InvalidFileException) as error:
            state["pendingError"] = str(error)
        # Preserve app-reported permission evidence only; never access a TCC DB.
        routing = state["routing"]["json"]
        state["tccReportedByApp"] = (
            routing.get("runtime", {}).get("permissions", {}) if isinstance(routing, dict) else {}
        )
        return state

    def drive(self, action, *, activation=False, retry=False, login=None, kind=None):
        if action == "ask" or (kind is not None and kind not in KINDS):
            raise ValueError("Prompting or unknown consent kind refused")
        if activation:
            if self.activations >= MAX_ACTIVATIONS:
                raise ValueError("Activation attempt cap reached")
        args = [self.executable, "--identity-drive", action]
        if activation:
            args.append("--allow-activation")
        if retry:
            if not activation:
                raise ValueError("Retry requires explicit activation")
            args.append("--retry-failed-attempt")
        if login is not None:
            args += ["--login", login]
        if kind is not None:
            args += ["--kind", kind]
        offsets = self.log_offsets()
        core_before = self.core_audio_state() if activation else None
        clients_before = self.audio_client_state()
        result = self.command(args, timeout=DRIVE_TIMEOUT_SECONDS)
        clients_after = self.audio_client_state()
        core_after = self.core_audio_state() if activation else None
        envelope = json_value(result["stdout"])
        if activation and (
            not valid_envelope(envelope) or envelope.get("helperInvoked") is not False
        ):
            self.activations += (
                1  # Uncertain transmission counts conservatively; known refusal does not.
            )
        logs = self.new_logs(offsets)
        start = datetime.fromisoformat(result["start"]).astimezone(timezone.utc)
        end = datetime.fromisoformat(result["end"]).astimezone(timezone.utc)
        unified = self.command(
            [
                "/usr/bin/log",
                "show",
                "--style",
                "ndjson",
                "--timezone",
                "UTC",
                "--start",
                start.strftime("%Y-%m-%d %H:%M:%S"),
                "--end",
                (end.replace(microsecond=0) + timedelta(seconds=1)).strftime("%Y-%m-%d %H:%M:%S"),
                "--info",
                "--debug",
                "--predicate",
                LOG_PREDICATE,
            ],
            timeout=90,
        )
        lines = [line for content in logs.values() for line in content.splitlines()]
        if isinstance(envelope, dict) and isinstance(envelope.get("log"), list):
            lines += envelope["log"]
        evidence = step_evidence(lines)
        evidence["airPlayRegistrationCount"] = clients_after.get("airPlayRegistrationCount")
        attempt = {
            "action": action,
            "allowActivation": activation,
            "command": result,
            "json": envelope,
            "logs": logs,
            "unifiedLog": unified,
            "steps": evidence,
            "hypotheses": hypothesis_verdict(evidence),
            "audioClientsBefore": clients_before,
            "audioClientsAfter": clients_after,
        }
        if activation:
            attempt["coreAudioBefore"] = core_before
            attempt["coreAudioAfter"] = core_after
        self.attempts.append(attempt)
        self.save_attempt(attempt)
        return attempt

    def save_attempt(self, attempt):
        directory = self.output / f"{len(self.attempts):02d}-{attempt['action']}"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "stdout.jsonl").write_text(attempt["command"]["stdout"])
        (directory / "stderr-progress.jsonl").write_text(attempt["command"]["stderr"])
        (directory / "evidence.json").write_text(json.dumps(attempt, indent=2, default=str) + "\n")

    def sequence(self, record):
        login, waived = recorded_choices(record)
        status = self.drive("status")
        if uncertain(status) or status["command"]["exit"]:
            return "Diagnostic status unavailable; no mutation attempted"
        if migration_complete(status["json"]):
            return "Already complete"
        snapshot = status["json"].get("snapshot", {})
        if snapshot.get("state") == "recovery-required" or record.get("phase") == "requesting":
            recovered = self.drive("recover")
            if migration_complete(recovered["json"]):
                return "Migration complete during recovery"
            if uncertain(recovered):
                return "Initial recovery uncertain; stopped"
            if (
                recovered["command"]["exit"]
                and recovered["json"].get("snapshot", {}).get("pendingPhase") != "prepared"
            ):
                return "Initial recovery refused; stopped"
        prepared = self.drive("prepare", login=login)
        if uncertain(prepared) or prepared["command"]["exit"]:
            return "Prepare refused or uncertain"
        for kind in waived:
            attempt = self.drive("waive", kind=kind)
            if uncertain(attempt) or attempt["command"]["exit"]:
                return f"Recorded waiver refused: {kind}"
        attempt = self.drive("continue")
        if (
            helper_result(attempt["json"]).get("ok") is True
            and helper_result(attempt["json"]).get("legacyReloadCompleted") is True
        ):
            attempt = self.drive("continue")
        if migration_complete(attempt["json"]):
            return "Migration complete without activation"
        if (
            uncertain(attempt)
            or helper_result(attempt["json"]).get("code") != "activation-required"
        ):
            return "No-activation continue did not request activation; stopped"
        action = "continue"
        for _ in range(MAX_ACTIVATIONS):
            attempt["between"] = self.between()
            attempt = self.drive(
                action, activation=True, retry=action == "continue" and self.activations > 0
            )
            if migration_complete(attempt["json"]):
                return "Migration complete"
            if uncertain(attempt):
                return "Helper outcome uncertain; no retry while it may still be active"
            result = helper_result(attempt["json"])
            if result.get("ok") is True and result.get("legacyReloadCompleted") is True:
                # A pre-existing reload debt was completed, not a new failed
                # migration. Continue from prepared without wasting a recovery.
                action = "continue"
                continue
            if action == "continue" and not (
                result.get("rollbackCompleted") or result.get("code") == "audio-update-rolled-back"
            ):
                return "Activation ended without confirmed rollback; stopped"
            action = "recover" if action == "continue" else "continue"
        return "Bounded options exhausted"

    def collect(self):
        self.output.mkdir(parents=True, exist_ok=False)
        report = {
            "started": utcnow().isoformat(),
            "activationCap": MAX_ACTIVATIONS,
            "attempts": self.attempts,
        }
        try:
            report["before"] = self.state()
            record = report["before"].get("pending", {})
            status = report["before"].get("identityStatus")
            if status is not None and (
                status.get("exit") != 0
                or not isinstance(status.get("json"), dict)
                or status["json"].get("ok") is not True
            ):
                raise ValueError("Identity status is uncertain; no mutation or recovery attempted")
            report["decision"] = (
                "Already machine migrated"
                if machine_migrated(report["before"].get("identityStatus", {}).get("json"))
                else self.sequence(record)
            )
            if record and machine_migrated(report["before"].get("identityStatus", {}).get("json")):
                attempt = self.drive(
                    "continue"
                )  # Account retirement only; never activation/recover.
                value = helper_result(attempt["json"])
                state = attempt["json"].get("snapshot", {}).get("state")
                classification = (
                    "complete"
                    if state == "complete"
                    else (
                        "legacy-items-remain"
                        if state in ("leftover-legacy", "legacy-items-remain")
                        or value.get("legacyItemsRemain")
                        else (
                            "retirement-pending"
                            if state == "retirement-pending" or value.get("retirementPending")
                            else "failed"
                        )
                    )
                )
                if uncertain(attempt) or (
                    attempt["json"].get("helperInvoked") is not True
                    and attempt["json"].get("accountStateAdvanced") is not True
                ):
                    classification = "failed"
                report["accountRetirement"] = {
                    "classification": classification,
                    "helperInvoked": attempt["json"].get("helperInvoked"),
                    "accountStateAdvanced": attempt["json"].get("accountStateAdvanced"),
                    "legacyRetirement": value.get(
                        "legacyRetirement",
                        attempt["json"].get("snapshot", {}).get("legacyRetirement"),
                    ),
                }
        except (OSError, ValueError, plistlib.InvalidFileException) as error:
            report["decision"] = f"Stopped: {error}"
            report["collectorError"] = str(error)
        finally:
            report["after"] = self.state()
            if "accountRetirement" in report:
                receipt = self.support / "identity-account-retirement.plist"
                try:
                    info = receipt.lstat()
                    report["accountRetirement"]["receipt"] = {
                        "exists": True,
                        "size": info.st_size,
                        "uid": info.st_uid,
                        "mode": oct(info.st_mode),
                        "mtimeNs": info.st_mtime_ns,
                    }
                except FileNotFoundError:
                    report["accountRetirement"]["receipt"] = {"exists": False}
            report["machineMigrated"] = any(
                migration_complete(attempt["json"]) for attempt in self.attempts
            ) or machine_migrated(report["after"].get("identityStatus", {}).get("json"))
            # Last mutation only: never recover over an uncertain in-flight call.
            # Recovery is bounded too and shares the global activation budget.
            if report["machineMigrated"]:
                report["postMigration"] = migrated_jobs(report["after"]["launchctl"], self.uid)
                report["postMigration"]["catalog"] = self.command(
                    [
                        APP / "Contents/Resources/AudioComponents/loopz-routing-install-check",
                        "--snapshot",
                    ],
                    timeout=650,
                )
                report["postMigration"]["audioClients"] = self.audio_client_state()
                catalog = report["postMigration"]["catalog"]
                report["postMigration"]["catalogResponsive"] = catalog["exit"] == 0 and isinstance(
                    json_value(catalog["stdout"]), dict
                )
                report["decision"] = (
                    "Migrated, legacy retirement pending"
                    if not report["postMigration"]["noLegacyJobsLoaded"]
                    else "Migrated; target jobs and legacy retirement checked"
                )
            elif not legacy_running(report["after"]["launchctl"]):
                identity_status = report["after"].get("identityStatus", {})
                if (
                    identity_status.get("exit") != 0
                    or not isinstance(identity_status.get("json"), dict)
                    or identity_status["json"].get("ok") is not True
                    or any(uncertain(attempt) for attempt in self.attempts)
                ):
                    report["finalRecovery"] = "Refused while a helper outcome is uncertain"
                else:
                    recovery = self.drive("recover", activation=self.activations < MAX_ACTIVATIONS)
                    report["finalRecovery"] = recovery
                    report["afterRecovery"] = self.state()
            before = report.get("before", {}).get("audio", {}).get("defaults", {})
            final = report.get("afterRecovery", report["after"])
            after = final["audio"]["defaults"]
            report["defaultsBefore"] = before
            report["defaultsAfter"] = after
            report["defaultsChanged"] = {
                key: {"before": before.get(key), "after": after.get(key)}
                for key in DEFAULTS
                if before.get(key) != after.get(key)
            }
            before_files = {
                entry["path"]: entry
                for entries in report.get("before", {}).get("files", {}).values()
                for entry in entries
            }
            after_files = {
                entry["path"]: entry
                for entries in final.get("files", {}).values()
                for entry in entries
            }
            report["fileMetadataChanges"] = {
                path: {"before": before_files.get(path), "after": after_files.get(path)}
                for path in sorted(before_files.keys() | after_files.keys())
                if before_files.get(path) != after_files.get(path)
            }
            report["unchangedFileMetadataEntries"] = sum(
                before_files.get(path) == after_files.get(path) for path in before_files
            )
            read_ok = bool(
                report.get("before", {}).get("audio", {}).get("readOk", True)
                and final["audio"].get("readOk", True)
            )
            report["defaultsAbsentOnBothSides"] = [
                key for key in DEFAULTS if key not in before and key not in after
            ]
            report["defaultsFullyObserved"] = bool(read_ok and before and set(before) == set(after))
            report["legacySessionRunning"] = legacy_running(final["launchctl"])
            report["activationAttempts"] = self.activations
            report["finished"] = utcnow().isoformat()
            report["failed"] = bool(
                report.get("collectorError")
                or report.get("accountRetirement", {}).get("classification") == "failed"
                or report["defaultsChanged"]
                or not report["defaultsFullyObserved"]
                or (not report["machineMigrated"] and not report["legacySessionRunning"])
                or (report["machineMigrated"] and not report["postMigration"]["targetJobsRunning"])
                or (report["machineMigrated"] and not report["postMigration"]["catalogResponsive"])
                or not report["machineMigrated"]
            )
            (self.output / "findings.json").write_text(
                json.dumps(report, indent=2, default=str) + "\n"
            )
            (self.output / "findings.md").write_text(markdown(report))
        return 1 if report["failed"] else 0


def markdown(report):
    lines = ["# LoopZ identity migration diagnosis", ""]
    if report.get("defaultsChanged") or (
        not report.get("machineMigrated") and not report.get("legacySessionRunning")
    ):
        lines += ["# FAILURE: AUDIO DEFAULTS CHANGED OR LEGACY SESSION IS NOT RUNNING", ""]
    elif report.get("machineMigrated") and report.get("failed"):
        lines += ["# FAILURE: POST-MIGRATION AUDIO VERIFICATION IS INCOMPLETE", ""]
    if not report.get("defaultsFullyObserved"):
        lines += ["**FAILURE: audio default selections could not be verified.**", ""]
    lines += [
        report.get("decision", "No decision recorded"),
        "",
        f"Activation attempts: {report.get('activationAttempts', 0)}/{MAX_ACTIVATIONS}.",
        "",
        "## Timeline",
        "",
    ]
    for attempt in report["attempts"]:
        command, evidence = attempt["command"], attempt["steps"]
        lines += [
            f"- {command['start']} → {command['end']}: {attempt['action']} activate={attempt['allowActivation']}, {command['durationMs']} ms, exit {command['exit']}; ended after {evidence['endedAfter'] or 'unobserved'}; cause: {evidence['cause'] or 'not reported'}."
        ]
        if attempt["allowActivation"]:
            lines += [
                f"  - Core Audio before: {json.dumps(attempt.get('coreAudioBefore', {}).get('processes', []))}; after: {json.dumps(attempt.get('coreAudioAfter', {}).get('processes', []))}. CPU is a shared system-service observation."
            ]
        lines += [
            f"  - Audio clients before: {json.dumps(audio_client_summary(attempt.get('audioClientsBefore', {})))}; after: {json.dumps(audio_client_summary(attempt.get('audioClientsAfter', {})))}."
        ]
        for event in evidence["events"]:
            if "elapsedToNextMs" in event:
                lines += [
                    f"  - {event.get('step', event.get('prestep', event.get('failedAfter')))}: {event['elapsedToNextMs']} ms to next observed event."
                ]
        for hypothesis, verdict in attempt["hypotheses"].items():
            lines += [f"  - {hypothesis}: {verdict['verdict']} ({verdict['evidence']})."]
    unchanged = [
        key
        for key in DEFAULTS
        if key in report.get("defaultsBefore", {}) and key not in report.get("defaultsChanged", {})
    ]
    lines += [
        "",
        "## Preservation",
        "",
        f"Unchanged default selections: {', '.join(unchanged) or 'unverified'}.",
        f"Default selections absent on both sides (no such default device): {', '.join(report.get('defaultsAbsentOnBothSides', [])) or 'none'}.",
        f"Default selection differences: {json.dumps(report.get('defaultsChanged', {}))}.",
        f"Legacy session running at end: {report.get('legacySessionRunning', False)}.",
        f"Unchanged listed file metadata entries: {report.get('unchangedFileMetadataEntries', 0)}; changed entries: {len(report.get('fileMetadataChanges', {}))} (names/sizes/modes only, see findings.json).",
        f"Machine migrated: {report.get('machineMigrated', False)}; target jobs running: {report.get('postMigration', {}).get('targetJobsRunning')}; remaining legacy jobs: {json.dumps(report.get('postMigration', {}).get('legacyJobsLoaded', []))}; catalog duration: {report.get('postMigration', {}).get('catalog', {}).get('durationMs')} ms.",
        "The legacy-session assertion applies only before machine migration. Legacy retirement pending is reported separately and never triggers recovery over a verified migration. The three-activation cap is a developer-collector limit, not a helper security boundary.",
        "",
        "## Observation limits",
        "",
        "No sudo, TCC database access, installation, reboot, or direct Core Audio restart was performed. Activation was requested only through the production helper contract. Permission evidence is the app's report, not a TCC attribution proof. Default selections use public system_profiler UID fields where available, otherwise device names; same-name hardware changes cannot be distinguished without UIDs. File metadata equality does not prove byte equality. Root-only journal/support entries and restricted unified-log events may be unavailable; raw command exits/stderr and inventory errors are retained in findings.json. H1-H5 verdicts identify the immediate logged failure path; they do not prove exclusive Engine ownership or TCC attribution.",
        "",
    ]
    for attempt in report["attempts"]:
        if attempt["unifiedLog"]["exit"]:
            lines += [
                f"Unified log unavailable for {attempt['action']}: {attempt['unifiedLog']['stderr']}"
            ]
    if "finalRecovery" in report:
        recovery = report["finalRecovery"]
        lines += [
            "",
            f"Final recovery: {recovery if isinstance(recovery, str) else json.dumps(recovery.get('json'))}",
        ]
    return "\n".join(lines) + "\n"


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()
    if sys.platform != "darwin" or os.getuid() == 0:
        raise SystemExit("Run on the affected Mac as its signed-in non-root user")
    output = Path.home() / "Library/Logs/LoopZ" / utcnow().strftime("diagnose-%Y%m%dT%H%M%S.%fZ")
    os.umask(0o077)
    collector = Collector(output)
    code = collector.collect()
    print(output)
    raise SystemExit(code)


if __name__ == "__main__":
    main()
