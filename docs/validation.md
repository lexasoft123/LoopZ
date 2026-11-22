# LoopZ feasibility validation gates

Status is recorded separately for automated tests, installed tests and hardware
tests. A compiled executable or synthetic signal is not proof of app capture,
microphone authorization, clock stability or installed operation.

| Gate | Pass condition |
| --- | --- |
| Independent dependency build | Build and verify pinned source hashes without the SingZ or singz-ui sibling directories |
| DSP | Actual zdsp graph mixes three stereo buses, contains nonfinite input and limits peaks at both rates |
| Buffer transport | Two readers receive the same frames; overwritten frames become zero; concurrent and cross-process operations preserve channel pairing |
| Driver publication | Installed stable UID is visible to Core Audio; both streams open at the negotiated format |
| Installation and updates | Fresh install, helper update and driver update work without a Core Audio restart or reboot; default device selections and an unrelated hardware audio stream remain intact |
| Installed bridge | Sandboxed coreaudiod and the per-user helper exchange protocol-checked memory through launchd |
| Two consumers | Two independent probe processes each observe 440 Hz left and 880 Hz right at >0.07 amplitude and cross-channel amplitude <0.01 |
| Failure silence | With the helper stopped or killed, both channels have RMS <1e-6 after the 250 ms heartbeat bound |
| Real sources | Selected application and authorized microphone each produce independently identifiable captured signals; no synthetic substitution |
| Pass-through | Audio written to the virtual output appears once at virtual input; it is not recursively recaptured |
| Background | Helper launched in its installed identity works without a UI; restart and consent denial/revocation fail clearly |
| Independent monitor | Hardware callback reads the virtual timeline using hardware timestamps; automated runs write zeros to the physical output |
| Sustained run | At least two physical hours with independent source/monitor clocks; no cumulative delay growth, missed driver frames after warmup, or unbounded memory growth |
| Latency | Measure end-to-end latency at both rates; initial target <150 ms excluding client processing; record buffer settings and hardware |
| Compatibility | Oldest promised OS and current OS; each promised CPU architecture; recording and calling clients |

The feasibility device is one stereo device, one app capture, one microphone,
one monitor and at least two recording clients. More devices, native
multichannel app capture, arbitrary channel mapping and hot structural edits
are outside this milestone. Supported maximum concurrency for the complete
release must be chosen from measured results.

Core tests simulate rate mismatch; they do not constitute a physical drift or
two-hour test. Installed tests require a driver installation and may require
Core Audio to reload drivers. Permission prompts require the user's response.

## Measurement boundaries

Core/DSP tests and the core-only CI matrix require no audio devices or privacy
grants. Installed tests reuse the approved helper and change source, block,
lookback and driver settings through existing controls. Rebuilding or
reinstalling that helper is a separate setup step. Keep its signed identity
stable for future builds; certificate staging is described in
[installation](install.md). First-time grants, revoked grants and access to a
new protected resource can still require user action. A timeout alone is not
proof that a consent dialog is visible or that permission is off.

The installed timestamped fixture combines 1100/2200 Hz stereo carriers with
channel-specific, host-time-coded markers. The output callback generates the
marker from its Core Audio host timestamp. Each recording client correlates
every complete one-second window against the input callback host timestamps
with a 1 ms delay search grid. A pass requires both carriers, channel identity,
marker correlation above 0.75, delay below 150 ms, and a delay range no greater
than 2 ms. Hardware sample-counter discontinuities and an overrun of the fixed
analysis queue fail the run. This measures the digital route's timestamp
delay. It excludes acoustic microphone latency and external client buffering.

The sustained controller separately requires zero post-warmup increments in
app/microphone history misses, driver/monitor misses, source discontinuities,
monitor timestamp errors and scheduler late frames. It requires a successful
helper exit, nonzero app/mic source samples and callbacks, and no fatal output.
Observed resident-memory range after the first minute must stay within 16 MiB
for each process. A short rehearsal cannot establish a long-term memory bound.
Microphone/monitor clock diagnostics record measured rates and anchor ages;
the app marker alone does not validate the independent microphone clock.

The controller requests a control-thread telemetry checkpoint after both recording
clients finish and before stopping the helper. Error deltas run from warmup to
that checkpoint, covering the complete recording interval and client exit churn.
Later increments are reported separately as `postCheckpointCounterIncrements`;
they are not automatically attributed to shutdown. The final helper exit and
stopped event must still succeed. Optional app-only comparisons disable both the
microphone and monitor and do not certify those paths. The churn rehearsal opens
and closes an additional one-second recording client every ten seconds while
the two continuous clients keep recording.

Each run now keeps private copies of its probe and source bundle, seals and
verifies the source bundle locally, and records the executable snapshot hashes.
Later client launches use those same copies. A concurrent rebuild can no longer
remove the probe needed for client churn. The installed helper, broker and
driver remain separately hash-recorded; installing updates during a run is
still outside this validation workflow.

The optional 64/128-frame render experiment is restricted to app-only
device-stream capture. Its controller also requires positive minimum source
availability margin and publication slack, zero missed publication deadlines,
and an exact match between requested and started block sizes. Source lookback
must be at least one render block and a multiple of that block. Driver build 3
accepts source metadata in 64-frame steps while keeping the independent driver
read queue on its existing 256-frame grid. The driver metadata and helper's
actual lookback are configured together; neither is substituted for measured
marker delay. Smaller-block tests do not certify microphone or monitor latency.

Core tests compare the actual zdsp graph rendered in 64/128-frame calls with
the same samples rendered in 256-frame calls, at both sample rates. They cover
limiting, nonfinite-input containment, output buffer boundaries, and a full
4096-frame capture append followed by a smaller history read. Synthetic probe
tests detect a 4 ms marker delay using the same 1 ms search resolution as the
installed measurements. These tests cannot replace installed timing evidence.

Failure-to-silence observations contain callback receipt timestamps and block
peaks. They support the 250 ms silence bound, with callback-block uncertainty;
they do not identify the exact time of the last nonzero sample.

## Installer checks

The updater serializes privileged transactions with a root-owned lock, validates
the complete sealed driver bundle, snapshots the package into a private
directory and prepares sibling replacements with rollback copies. Active LoopZ
IO or its capture engine prevents an update. It restarts only its own broker.
A signed helper control query verifies a real driver attachment without mapping
audio memory or starting capture.

The independent hardware guard writes zeros, checks timestamp/sample continuity
and total frame coverage, and must remain alive through final update checks.
Only the installer's explicit stop can pass it; expiry is a failed check.
Service PID/start time, all three default device UIDs, the resident driver
directory inode and its complete bundle hashes must remain unchanged.

Failure-injection tests cover promotion failure after a backup rename,
restoration failure with backup retention, failed fresh installation, missing
targets with symlinked parents, concurrent installer locks, manifest traversal,
extra files, incompatible protocol, resource-level driver differences, changed
defaults/service identity, and broker-stop failure during rollback. These tests
use temporary destinations and do not mutate the installed system.

## Identity migration smoke test

`loopz-webkit-migration-smoke-*` (`tests/editor/webkit_migration_smoke_tests.mm`,
scenario scripts in `tests/editor/migration_smoke/`) walks the whole migration the
way a user does and clicks every control by its accessible name. It exists because
earlier fixtures replaced the production adapters and missed real defects (an Ask
now that did nothing, an app-audio kind spelling mismatch, a recovery dead end).

Real: the built interface bundle in a real `WKWebView`; `LZBridge` (`bridge.mm`);
`IdentityEditorMigration` (`identity_account.mm`); the `login.mm` adapter
(`makeIdentityEditorOperations`, including its kind translation); the consent
request and decoder (`makeMigrationConsentRequest`, `decodeMigrationConsent`); the
real helper request boundary (`validateAudioMaintenanceRequest`); the AppLog and the
Logs panel; the saved graph (`routes.json`), the pending record and the support
directory, all on disk under a private temp root.

Faked: `SMAppService` (a subclass), the privileged helper (helper-shaped replies from
`tests/editor/fixtures/identity-editor-helper-replies.json`), the Engine signature check
and launch plus TCC answers (the JSON the Engine prints), the Engine session (records,
never runs launchctl), the Core Audio inventory (injected through `LZBridge`'s fixture
initializer), System Settings and URL opens, the release-check network request, and
the install probe's identity state (the real probe reports it only in a target-identity
build).

Enforced boundaries. Reaching any of these from code that is linked into the smoke
binary ends the process with exit status 70 before the real action, and each has been
shown by a mutation that bypasses the injection (artifacts, `mutation-d1` to `d4`):
every real `SMAppService` factory; opening System Settings or any URL other than the two
Privacy panes; the release check and release page; the `AVCaptureDevice` microphone
prompt and status read; `requestAudioMaintenance` (the helper's XPC); the production
factories `productionMigrationConsentRequest`, `productionMicrophoneSetup`,
`productionInstallationProbe` and `productionSessionHost` (all overloads), `makeSessionHost`
and `sessionCommand` (the real `session_host.mm` and `session_process.cpp` are not
linked at all); `posix_spawn`/`posix_spawnp`; and the hardware Core Audio entry points
(`AudioObject*`, `AudioDevice*`, `AudioHardware*`, `AudioComponent*`, `AudioUnit*`,
`AudioOutputUnit*`). Their denials live in `tests/editor/migration_smoke/denied_*.{mm,cpp}`;
`loopz-webkit-migration-smoke-denials` checks the built binary with `nm` and fails if it
imports a launch or hardware-audio entry point that is not denied. The production
consent and install-probe code under test is compiled unchanged through
`real_microphone_setup.mm` and `real_installation_setup.mm`, with only the launching
factories renamed.

Not enforced, and therefore not claimed: calls that system frameworks make inside the
process (WebKit, Foundation, AppKit) are not intercepted; file system access is not
blocked (the home guard only DETECTS a change after the run, and only for LoopZ-owned
app data in the real home: its support and log directories, the installed editor's cache,
and preference, cache, saved-state and login-agent entries named for either LoopZ
identity or for the test binary); the TCC database, launchd and the installed app are not
observed; the helper's implementation is linked (for its request validator) but its entry
points are never called. A clean run is evidence that no enforced boundary was reached,
not proof that nothing real was touched.

Scenarios: the legacy happy path; every consent outcome per kind; the waiver path;
login-item approval, Keep it off and the login-unavailable banner; the retirement-pending
banner and its retry on relaunch; the setup helper's approval sheet; helper timeout with
recover and with relaunch (which must land on Recover); dormant and second accounts;
records left by an earlier build; a prepared update whose saved mix can no longer be read at
launch (Start over must be the working exit); a control sweep (login switch, privacy panes,
Start over, the disabled Start over on recovery, the failure alert's Retry); and tour-defer, which
proves the first-run welcome card never covers the update screens at 1080x650 and 680x860
(empty store, store with the tour pending, tour seen) and comes back afterwards unless seen.
Every scenario runs in en, ru and zh. Invariants checked in every state: no
filesystem path, bundle or launchd identifier, or raw native code or detail anywhere
on the page outside the Logs panel (sampled every 40 ms and at every settled screen; a
sampling check, so a detail shown for less than the interval can be missed); every
screen that takes over the workspace has at least one enabled forward or exit control,
where the login switch, Show logs and the System Settings openers do not count, and a
forward control is not just enabled markup: every click goes through the real bridge and
native must ACCEPT the action it sends (a top-level `ok:false` reply such as
`invalid-identity-transition` fails the click). A forward control declares itself in
markup (`data-act`, never its translated label, so en, ru and zh are checked identically; the
login switch, Show logs and the Settings openers carry none). A screen counts as proven (not a
dead end) only when a control INSIDE the migration screen sent, since the click, exactly the
ordered, completed and native-accepted identity requests that are expected for that (screen,
`data-act`, kind, saved phase): Continue on the sheet prepares; Update continues, or
recovers when the saved record is interrupted (its phase is read from the real pending file);
an Allow or Skip asks or waives for exactly its own kind; Keep it off sends the login choice
and then continue; Retry repeats the one request that failed (the interface re-sends only that
request, never a whole batch), so a Retry whose last request did not fail fails. A control without
`data-act` inside the screen may not send any identity request; the one exception is the login
switch, which on a prepared update sends exactly one login choice and never proves a screen. A
control is judged by what it was when it was clicked, because a click that changes screens unmounts
or reuses the node. No request, a missing
continuation, an extra or reordered request, another control's action, or a control missing from
the table fails the click, and clicks that send nothing record nothing: closing the Logs panel,
Show logs, a draft switch and a terminal Done never prove a screen. At the end of every run
each settled blocking screen the scenario visited must be proven, so a screen whose only
enabled control always fails, or does nothing, cannot pass. The driver's own rules are tested
in a Node VM (`interface/tests/migration-smoke-driver.test.mjs`, in en, ru and zh). A busy
screen may disable everything except Show logs but must offer Show logs and must leave
the busy state; Cancel stays enabled while macOS is asking. An informational banner
must not take over the workspace. Controls are found by accessible name, must be
unique, enabled and hit-testable, and are clicked through the page; every enabled control
of an update screen must be uncovered once scrolled into view. Not exercised: real
SMAppService/BTM behaviour, the production Engine validate/launch lambdas, and installed,
hardware and real-TCC acceptance.

A tripwire ends the process with exit status 70 (a crash would make macOS write a report
into ~/Library). Run with `LOOPZ_SMOKE_ARTIFACTS=<dir>` to write screenshots.

## Helper migration replay

`loopz-identity-macbook-replay` (`loopz-audio-maintenance-tests --macbook-replay`, target
build with migration on; other builds print a skip) is the helper-side counterpart. It runs
the real privileged transaction (`maintainAudioComponents`, the identity journal, account
defaults and rollback) against a private fake root laid out like a migrated-in-place 0.2.4
machine: legacy-labelled user session job running the Engine from
`/Library/Application Support/LoopZ`, legacy broker daemon running, legacy and new setup
helpers registered through SMAppService, optionally the leftover legacy bridge daemon.

Faked: launchctl only through the maintenance command seam (`FakeLaunchd` prints macOS 27
text and exit codes: `113 Could not find service`, `Boot-out failed: 3: No such process`,
`Bootstrap failed: 5: Input/output error`, SMAppService `Submitted` jobs, and the
asynchronous teardown in which launchd still lists a booted-out job), code signing, Core
Audio, and SMAppService login statuses. The user-context `asuser`/`sudo` prefix is not
exercised. Journal-write fault injection is compiled only into the test library
`loopz_audio_maintenance_faults` (`LOOPZ_IDENTITY_FAULT_INJECTION`); the production library
linked into LoopZSetup has no such seam.

It replays the 2026-11-22 hardware sequence (Continue without, then with, activation), each
bootout site answering ESRCH, a real bootout failure at each legacy site and during rollback,
a target job that refuses to stop (its files are never rolled back under it and no
second session starts), a restoring bootstrap that finds another job on its label, login
start-up after every no-work exit and after a failed or interrupted journal write, an injected failure and a crash at every checkpoint
followed by relaunch, and both states the failed build could have left behind. The
hardware log does not name the failing job, so these replay plausible causes; they do not
prove which one occurred. After every failure it asserts that the services that
were running run again from byte-identical files with the defaults restored, or that the
committed migration finishes forward. It is not hardware evidence: real launchd timing,
BTM retirement and installed-binary behaviour still need the owner's machine.
