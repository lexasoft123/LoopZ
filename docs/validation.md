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

`loopz-identity-binary-provenance` now checks the actual built editor and
production helper bytes on every macOS CTest run. Normal builds must contain
neither `--identity-drive` nor either diagnostic entry-point/resume symbol;
`release-target-diag` must contain the command marker. Both variants reject
`identityContextWrite` and journal-fault markers in the helper. The normal DMG
packager repeats this check before signing and refuses a diagnostic build unless
explicit `--diagnostic` packaging was requested. The collector tests inject each
driver/fault marker as a mutation positive control, so a broken absence detector
cannot silently pass. These checks prove binary separation, not installed
migration behavior. `loopz-identity-diagnostic-collector` runs stdlib fake-runner
tests of bounded retries, waiver policy, log/cause timing, hypothesis classification,
default/liveness reporting, and recovery; no real helper or launchd mutation runs.

For diagnostic acceptance, configure/build `release-target-diag`, list tests
first, then run the identity/migration/maintenance/signature/provenance set with
the real-launchd exclusions (those three tests start real launchd jobs):

```sh
ctest --test-dir build/release-target-diag -N
ctest --test-dir build/release-target-diag -N -R 'identity|migration|maintenance|signature|provenance' -E '^loopz-(routing-service-process|session-process|editor-service-process)$'
ctest --test-dir build/release-target-diag --output-on-failure --parallel 2 -R 'identity|migration|maintenance|signature|provenance' -E '^loopz-(routing-service-process|session-process|editor-service-process)$'
```

Verify all eight signed components from the diagnostic DMG, its target identity
info, driver marker presence, normal release-target marker absence, and helper
fault-seam absence separately. Never run the collector as part of CTest: it
mutates the actual installed migration state. A signed diagnostic DMG without
notarization or affected-Mac acceptance is not a release.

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

## Slow macOS audio client initialization

A Core Audio client can spend tens of seconds initializing its device/object map before its first property read returns. The diagnostic checker warms that client once, emits `ready <elapsedMs>`, and remains alive for all catalog, driver-query and defaults requests in one maintenance operation. A timeout resumes the pending frame instead of replacing the child. The ten-minute readiness clock starts at the first Core Audio wait and resets at an actual reload signal. Fresh validation/restore clients receive an initialization allowance derived from the checker’s observed ready elapsed time, plus their useful window and overhead, capped by the remaining 840-second work ceiling and a 660-second child ceiling; the XPC cap remains 900 seconds. The helper reports `maintenancePhase: audio-restarting` after a reload or a readiness wait of at least three seconds; stage-specific elapsed/deadline/budget fields stay readable without clearing between reads. Ordinary snapshot exchanges retain their 30-second maximum and 15-second pending-frame re-waits. Terminal budget failure retires the framing; one pre-reload checker exit permits one fresh persistent child, with repeated exits fatal. Timer ticks never replace a child.

Validation emits `core-audio-ready` before starting its useful validation window. The parent has an independent bounded process deadline; device visibility, graph acknowledgement, consent and exclusive broker ownership remain required. The catalog channel fixture exercises delayed readiness, a never-ready child, pending-frame reuse and the validation clock without opening audio. The helper replay also runs a private fake validation child through the real argument/response mapping.

The older restart-review replay advances the request clock to 9:50 and runs two 30-second clients with floor budgets; it does not report a corresponding checker startup sample. The P5-F real-channel test below separately proves post-signal sample scaling. The review set also covers non-activating failures without restart markers, rollback observation failures, three-second interrupted-intent recovery without changing the fake Core Audio generation, and actual shared-channel framing/sequence checks. Captured macOS 27 AirPlay launchd/signature fixtures exercise the production matchers, wrong path/signature/platform/PID/start identity, replacement before signal, and TERM-to-KILL escalation. Session timeout tests spawn a private grandchild and require the owned process group to terminate; an asynchronous reaper handles a child not reaped within two seconds. No real launchd or Core Audio process is used by these fixtures.

An Apple AirPlay helper can accumulate duplicate registrations across Core Audio replacements; see the [matching public report](https://github.com/openai/codex/issues/58484). Before an explicitly authorized Core Audio reload, LoopZ best-effort restarts only the exact root-owned, Apple-signed platform AirPlay helper tied to its system launchd label. SIGTERM has a two-second grace period, followed by SIGKILL and a one-second exit check; identity is rechecked before each signal. A failed or unverified AirPlay restart logs a warning and cannot block migration indefinitely. An existing AirPlay stream is interrupted, as it also is by the chosen Core Audio restart. No separate restart is performed during ordinary updates that preserve Core Audio, or for an isolated LoopZ driver host.

The collector records AirPlay PID/age, Core Audio PID, and registration-log counts for the current Core Audio lifetime around every action. Log-event counts are not live plug-in counts. Its three-activation cap is a developer-tool safety limit, not a helper security boundary. Verified machine migration with a pending account record drives one Continue without activation to finish retirement, records complete/legacy-items-remain/retirement-pending/failed and per-item retirement evidence plus receipt metadata, and never invokes recovery over that verified migration. Post-migration checks inspect target jobs, remaining legacy jobs, defaults and a read-only catalog timing.


### P5-E timing and restart-failure review

The pure timeout policy uses checker-ready milliseconds `r`, clamped to 0–600000:
`init = max(60000, 1.5*r + 10000)`; each child gets
`max(0, min(init + useful + 10000, remainingRequest, 660000))` milliseconds.
With a 25-second useful window and 840 seconds left, exact budgets for ready
at 20/120/300/590 seconds are 95/225/495/660 seconds. The helper records the
actual post-signal checker handshake / responsiveness wait elapsed value; a production-channel replay
asserts 120 seconds maps to 225 seconds, rather than a fixture-only constant.
After a late 590-second wait, actual remaining time caps any new client at 250
seconds. Useful validation still starts only at `core-audio-ready`.

P5-F corrects admission to use fixed floors rather than the startup cost of
old Core Audio: `20s respawn + 60s responsiveness floor + 3*95s client floors +
15s defaults observation = 380s`. A pre-reload startup of r seconds plus o seconds
of other work is admitted when `840-r-o >= 380`, equivalently `r+o <= 460`.
The old r-dependent gate incorrectly required roughly `r <= (510-o)/2.5` and
could refuse the AirPlay cure forever. It is superseded.

Ordering is verified Core Audio identity -> fixed-floor admission -> verified
best-effort AirPlay reset -> final identity recheck -> durable signal intent ->
final identity/admission check -> signal. On a time refusal the AirPlay reset
is still attempted exactly once before returning; its failed identity/signing
checks remain nonfatal and never authorize a Core Audio signal. The root-owned
`audio-restart-deferrals.plist` stores only bootSession and a counter capped at 2.
The first refusal is retryable audio-not-ready; the second says restartRequired
with cause "Core Audio stays too slow to restart; restart your Mac". Neither
creates audio-restart-failed.plist. A successful reload or a new boot clears this
counter. Restored legacy/graph/default flags remain independent and truthful;
a no-reload deferral can preserve defaults even while advising a Mac restart.

The old HAL's readiness sample is discarded at signal. Only a newly initialized
post-signal checker or the measured post-signal responsiveness wait scales child
budgets. A retained old checker cannot reuse its old ready elapsed as a new
sample. Before any reload, children use floors. The real-channel replay covers
old readiness 300s, a replacement checker ready 120s, and exactly 225s for validation.
An actual signal resets the ten-minute readiness clock. Staging/signature work
consumes the request ceiling, while a shortened request wait uses deadline wording.

Normal work stops at 840 seconds. Rollback command timeouts use remaining time
to 880 seconds minus a 3-second process cleanup reserve, preserving 20 seconds
before the 900-second transport deadline. Each command retains its tighter
existing maximum (launchctl 10 seconds, catalog channel 30 seconds, session
ordinary 70 seconds / audio child 660 seconds). The owned process group is killed
on timeout, with up to 2 seconds to reap and a 100-millisecond synchronous fallback
if a reaper thread cannot be allocated. No new command is launched without
positive headroom. Fixed retry sleeps can add at most 500 milliseconds at each
of three bootstrap attempts after a deadline; they cannot launch more commands.
There is no finite wall-time guarantee for synchronous filesystem, fsync or
Security.framework calls blocked inside the OS. That is the remaining worst case:
the XPC client must retain its uncertain-outcome handling at 900 seconds and
must not resend a mutation. These local checks do not prove behavior of a
hung filesystem or Security server.

Root restart-failure and pre-signal intent records carry a helper-read
`kern.bootsessionuuid`. Same-boot process replacement cannot refund a failed
reload. A previous-boot failure is retired (logged); an identity reload debt is
marked consumed, never killed again to settle that old debt. Legacy pre-field
markers use protected file modification time versus kernel boot time, with a
conservative same-boot fallback if that cannot be established. A same-boot legacy record is immediately upgraded with the current boot UUID, so a future-dated mtime cannot bind every later boot. Two interrupted
intents exhaust the one automatic retry and return restartRequired with truthful
legacy/graph flags. Possibly signalled inherited intent is retained if its
process dies or changes during a retry recheck.

Validation receives a stdin liveness pipe and explicitly enables its parent
watch before HAL initialization. A helper crash closes the writer; the child
exits on EOF/HUP (100ms observation interval), independently of its orphan alarm.
Hermetic session tests cover direct parent death and deterministic readiness
before a grandchild timeout. Real sudo/launchctl-asuser process-group behavior,
stdin inheritance and launchd cleanup are NOT verified here and remain hardware
acceptance items. The fallback path for resource-exhausted thread creation is
code-reviewed, not a simulated kernel thread-allocation failure.

P5-E replay covers pre-reload refusal, post-AirPlay admission, exact child budget
wiring, restore-at-ceiling flags, exhausted interrupted intents, unavailable
process markers in two boots, retained-context activation refusal, changed/dying
process intent preservation, and independent Core/AirPlay/alive recheck seams.
Compiled private mutations of the admission, boot-identity, child-budget and rollback-flag fixes and of each recheck must fail these tests.
Run the interface suite with the exact rebuilt editor fixture executable:
`LOOPZ_IDENTITY_EDITOR_TESTS=$PWD/build/release-target-diag/loopz-identity-editor-tests npm test --prefix interface`.


### P5-F regression scope

Admission replays exercise 20/120/200/300/340/590s pre-reload waits through the
maintenance entry point. The first five fit the 380s floor in the fake request;
590s refuses with one AirPlay reset, no Core signal/failure marker, and a durable
count. A second refusal guides restart, success resets the count, and a new boot
starts from one again. Final-gate time refusal restores the prior uncertain
intent rather than consuming another interruption attempt. A driver promoted
before an independent Core Audio replacement retains its legacy reload debt.

Legacy-marker tests inject boottime and use real file mtimes on either side,
including a future-dated old marker, then switch boot UUIDs. Account diagnostic
progress hashes canonical pending/receipt contents excluding dates/timestamps,
elapsed/duration counters, rather than inode/mtime or arbitrary result text.
An atomic re-save with a new inode but identical semantic content is not progress.
The hashes are local comparison evidence; receipt contents are not added to the
collector report. The collector still retains receipt metadata only.

Both helper spawn families set Darwin POSIX_SPAWN_CLOEXEC_DEFAULT with explicit
stdio actions. Raw non-CLOEXEC pipe descriptors intentionally left open by tests
cannot leak into a session or catalog child, closing the concurrent pipe/fcntl
inheritance window. The actual validation Engine is tested with a closed parent
stdin pipe: it exits 125 without a core-audio-ready event; an immediate watcher
check precedes the first HAL call in the source. The test does not instrument
HAL entry itself. Real launchctl-asuser -> sudo stdin/process-group behavior
remains an unverified hardware item, and the 660s orphan alarm remains a fallback.


### P5-G: settle-aware reset guidance

The 380s floor is unchanged:20s respawn +60s responsiveness + three 95s client
floors +15s defaults. This assumes post-reset clients initialize in roughly
60–95s or less; there is NO hardware evidence for that assumption yet. It is a
bounded admission opportunity, not a promise that the AirPlay reset cures all
Core Audio startup problems. Remaining 840s work /880s command headroom /900s
transport bounds and the synchronous-OS-call caveat above are unchanged.

The root boot-keyed guidance record now stores boot-relative monotonic
airPlayResetAt and deferredAt milliseconds (production mach_continuous_time,
including sleep). A new request within 300s of the last reset attempt returns
"Audio is still settling ... try again in about N minutes" before starting a
catalog client, without resetting AirPlay or advancing the count. The first
refusal also says to wait about 5 min. An unfinished count 0/1 expires after 1 h;
other-work refusals do not extend the last counted deferral's age. A count 2
restart verdict is terminal for that boot: repeated Repair requests are cheap
read-only guidance, with no additional client or reset, even after cooldown.
This terminal rule takes precedence over count expiry; reboot re-arms it.

Only refusals dominated by measured pre-reload audio wait (r>o) advance the
restart bound. Cause text reports both r and other work o in milliseconds.
Audio wait accounting covers channel readiness/exchange and fixture reads,
excluding nested double counting; it is bounded by elapsed request time.
Other-work refusals remain retryable with a counter that does not advance.
Their reset attempts still share the same 5 min cooldown.

Corrupt or unexpected guidance becomes conservative current-boot count 2 and a
typed audio-not-ready reply, without an AirPlay reset. A protected invalid file
is normalized with the current boot UUID, so even future-dated mtime cannot
bind unknown corrupt contents across every boot. Clearly older files are
retired by boottime before parsing; changed boot UUID is checked before count
validation. Unsafe/unwritable files cannot force a signal. Post-signal cleanup
is best-effort and logged; failure never turns a good reload into a helper error.

Tests cover the 5 min wait and exact remaining-minute cause, no probe/reset/count
on an early retry, a counted refusal after settling, no reset after count 2,
1 h unfinished-count expiry, r+o=460/461 boundaries, count 3/corrupt guidance,
boot replacement, and injected post-signal clear failure. The final-gate case
runs twice after cooldown. Both Core replacement after the first gate and
replacement during rollback retain legacy reload debt; a stored expected Core
identity keeps the same check meaningful across recovery. A control removes
only the original classifier, and another removes only the post-rollback check.

Diagnostic content evidence keeps lastResult.code/ok/boolean flags and drops
cause/detail text. Timestamp and error-text churn cannot create account progress.
JSON validity is checked before serialization; scalar/NaN plists yield no hash.
Interrupted file reads retry EINTR, and missing/unreadable files use distinct
sentinels. These tests concern semantic comparison, not a root authorization
boundary. Real audio settling duration, the post-reset floor assumption, boot
behavior and the launchctl-asuser/sudo stdin chain still require hardware.


### P5-H: total refusal and reset budgets

The same root guidance record now keeps refusals (0..3) and resets (0..2) for
the boot/success epoch. Unlike the audio-dominant count, these totals do not
decay after an hour. Three refusals of any dominance return restartRequired
with "LoopZ could not finish within the time limit three times; restart your
Mac and open LoopZ again". Only two AirPlay reset attempts are reserved; the
third refusal does not reset. The older count 2 audio-too-slow path and five-minute
settle window remain. Successful Core signal or new boot clears the totals.

airPlayResetAt and the reset reservation are saved BEFORE the external reset
attempt. A throw after the reset cannot leave an unrecorded immediate retry.
Failure to persist guidance logs a warning and returns typed restart guidance;
it never permits an unreserved reset. The singular countdown is "about 1 minute".

For this one guidance name, lstat classification precedes content validation.
Unsafe entries (symlink, multiple hard links, owner/mode/type mismatch) are removed
with unlinkat against the verified root-owned parent; empty directories use
AT_REMOVEDIR. No shared inode is chowned/chmodded, no symlink is followed, and no
recursive removal occurs. Remaining hard-link/symlink targets retain their bytes,
owner and mode. Failed removal remains typed guidance; earlier-boot mtime or boot
UUID retirement still runs before trust validation, so stale guidance is logically
retired even if its unlink fails. A forward wall-clock step can retire guidance
early: accepted, it can refund AirPlay guidance/reset budget, but cannot itself
authorize a Core signal or refund consumed reload proof.

Record read-modify-write relies on the existing exclusive .install.lock held
through the whole maintenance request (flock LOCK_EX|LOCK_NB and the lease until
return), not on atomic plist replacement alone. This serializes requests across
helper processes. Other actors cannot rename entries in the root-owned parent;
raising a hard-link count is handled by removing only the helper's own name.

Tests cover three other-work and mixed refusals, exactly two AirPlay signals,
the third no-reset verdict/full flags, pre-reset durable reservation, hard link,
symlink, wrong mode/injected owner within/across boots, and unlink failure across
boot change. Generic replay retries now model settled user actions 301s apart;
all cooldown/boundary tests override the clock explicitly. A real persistent
catalog exchange is charged 500s and must classify as audio-dominant; removing
perform() accounting fails a compiled control. Mach scaling tests use injected
numer/denom values and bracket the actual production clock by mach_continuous_time.
The real kern.boottime/kern.bootsessionuuid helper paths remain unexercised by
the hermetic adapters; fixtures cover their decisions. No reboot/hardware proof
is implied. The unverified 380s post-reset initialization assumption still applies.
