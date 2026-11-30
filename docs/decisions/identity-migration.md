# Identity migration transaction (rename phase 3)

Status: revised fixture implementation awaiting re-review. `kMigrateIdentity` remains **false**.
P4 owns the identity flip and gate decision. The default build still writes P1
identities. [Identity recognition](identity-recognition.md) defines accepted
versus written identities and frozen installed policies.

The P4 helper contract at the end supersedes the P3 consent and account-admission
policy below; the production migration gate remains off.

## Admission and preflight

An explicit maintenance request in a target identity build can enter migration.
A compiled gate has a native-only override for private temporary-directory
fixtures; requests, preferences and environment variables cannot enable it.
Gate-off disables the identity transaction, defaults transfer and BTM migration.
Recognition is intentionally broader than the original P2 implementation:
`Session::inspect` accepts both exact known session labels/MachServices in every
build. Thus gate-off is not a claim of literal byte-for-byte P2 behavior. Written
identity values in the default build remain unchanged.

The editor first updates/registers the target Setup service and requires observed
enabled status. The helper copies and verifies the sealed app before working.
Original jobs must match known definitions and complete loaded path/program/argv;
unsafe ownership, links, signature failures and unknown definitions are refused.
The target stage requires exact target identifiers, publisher team OU and the
Developer ID marker. Runtime pins continue to accept both generations and exact
frozen P1 policies. Prototype bridge cdhash pins admit exact escaped identifiers.

Before stopping a job or publishing a component, maintenance verifies the target
Engine from the protected snapshot, checks required consent, and requires an
explicit activation choice. Missing consent returns `consent-reprompt-expected`,
`preMigrationConsentRequired: true`, and `requiredConsent`. A missing activation
choice returns `activation-required` without writing the activation marker;
it does not stop/restart the working session or broker. The marker is reserved
for a driver publication or reload that actually occurred. This lets a user
return to v0.2.3 after preflight without inheriting an unnecessary audio restart.

The Engine's current `--permission-status` command reports microphone permission
only. There is no supported read-only application-capture consent query in this
contract. Production therefore fails closed for application-capture migration.
**P4/P5 must supply an explicit pre-migration consent step**: launch the verified
target Engine at an accepted stable location, request consent only after the user
chooses it, and verify required capture consent before migration. Maintenance
never copies, reads, edits or deletes TCC rows. Fixtures inject positive/negative
consent evidence; a fixture grant is not installed consent acceptance.

## Account coordination and compatible repair

The root install lock serializes shared transactions. A pending file journal
belongs to its recorded account and must recover before another account can
change shared components. Other-account detection includes legacy session jobs,
graphs containing legacy device references, and a legacy
defaults plist even when no Session directory exists. A root-owned per-account
`identity-account-receipts/<account-name>.plist` records the exact home whose data
migration committed. A legacy session job always retains the legacy dependency;
without a job, retained legacy data counts only until this receipt exists.
An unreadable inventory/account, odd entry, malformed job, or unknown target job
path is skipped and reported through `identityAccountScanWarnings`; it does not
prevent this account's Repair. A positively recognized legacy account still
defers shared migration. The warnings do not claim that skipped accounts migrated.

Per the review decision, **shared migration is deferred while any
other account is legacy**. Neither account may win by flipping the shared driver
under the other. Accounts with session jobs leave their state unchanged in this
case. An inactive account with neither a session job nor a running session may
prepare **its own** data: defaults-only snapshot commands copy preferences, and a
separate fixed per-account journal maps existing primary/backup graphs without starting
jobs, registering Login Items, or changing shared components. Commit creates its
root-owned receipt. With no graph files, defaults copy and receipt publication
complete without constructing a file transaction. Before a new file transaction,
file-presence flags are refreshed; deleting a mix between attempts cannot leave
stale flags permanently blocking the receipt. Thus B with only legacy app data can prepare, A with a legacy
session can then migrate, and B can finish shared setup on a later request; the
retained legacy defaults plist does not make B legacy forever. This data-only
preparation assumes the rollout prerequisite that retained legacy readers have
P2 dual-identity recognition; P4 must establish that minimum installed reader
version before enabling the gate. A pre-P2 editor/Engine cannot safely consume
mapped UIDs. Two accounts with legacy session jobs still defer deterministically.
Coordinating those active accounts and packaging a legacy repair payload remain P4 prerequisites.

A deferred request may use ordinary maintenance only when Engine, broker and
driver payload identities match the retained legacy generation, with exact
signature checks. The current target package has no legacy repair payload, so it
returns `repair-payload-unavailable`, a `deferredReason`, and an actionable detail
instructing the user to use a compatible legacy build. It never falls through to
writing target-signed components while retaining legacy job labels/MachServices.
This payload admission rule also applies when the migration gate is **off**;
gate-off target builds refuse legacy repairs rather than publishing a mixed set.
The matching-legacy policy and ordinary maintenance in the current identity
build are covered separately from the unavailable target-payload case.

Fresh/migrated target accounts take ordinary Repair before legacy admission or
other-account scans. A restored inactive account with legacy data can prepare
its own data even when no other account remains legacy. Ordinary repair contexts
record `transactionKind: audio-repair`; Engine-location contexts use
`engine-location`, with legacy version/job/target metadata accepted for older
journals. An ordinary target repair journal is recovered by ordinary maintenance,
not redirected to a legacy build.

A stale Engine-location `maintenance-session.plist` without its journal is
validated and removed before identity admission. A real location journal retains
its own recovery path and compatible-payload requirements; identity migration
never resumes the location plan as an identity plan. The target package does not
contain that legacy recovery payload. It explicitly reports
`repair-payload-unavailable`, `deferredReason: engine-location-recovery-required`,
and `recoveryAction: run-compatible-legacy-repair`. P5 must explain that the user
must recover the interrupted location update with a matching legacy build first;
repeated Repair in this target package cannot resolve it. This is an explicit
P4 packaging limitation, not a claim that target Repair recovered the old plan.

## Preferences and Login Items

Root publishes user graphs/jobs through pinned account directories. A fixed
`--identity-account` command from the verified snapshot runs in the account's
context. Preferences do not require a Session job/directory. The target domain
is `io.s-dev.loopz`, as specified by the identity source.

The durable per-account snapshot records only keys introduced by migration.
Repeated prepare merges those keys with the live domain; unrelated writes such
as window frames survive. Rollback restores only still-owned values and preserves
later user changes. When an owned key differs from both the original and copied
values, the newer target value wins during prepare and rollback. A completed
rollback clears its snapshot, so the next prepare converges. Login suppression
uses an active root transaction, not the mere existence of a stale preferences
snapshot. Legacy defaults are
retained, including after component retirement. Graph primary/backup selections
and runtime hardware intent map legacy LoopZ UIDs while physical UIDs,
application selectors and names remain unchanged.

The abstract fixture BTM adapter supports registration status 2, preserves an
approved target registration across retries, and retires the old item only after
target enablement and committed verification. Both registrations may temporarily
exist; target login startup is suppressed while a root publication transaction
is pending. A stale preferences snapshot alone cannot disable background login. Legacy alias status 0 is not
authoritative proof that login startup was disabled: an adapter lacking positive
lookup/choice evidence returns `legacy-login-choice-required` and preserves the
choice instead of assuming it was off.

**Review item 11 is intentionally not implemented as snapshot BTM registration.**
The local SDK's `SMAppService.h` states that agent plists belong to the calling
app, and `BundleProgram` is app-relative. Registering from a disposable snapshot
would bind a Login Item to an app that is deleted at the end of maintenance.
Snapshot execution is therefore restricted to `prepare-defaults`,
`rollback-defaults` and `commit-defaults`; it never calls SMAppService. Production
returns `btm-migration-preflight-required` (or its compatible-repair deferral)
until P4 supplies a stable verified installed-app execution/authenticated IPC
contract. Sealed legacy plist aliases remain lookup inputs, not items to register.
Real cross-bundle-ID BTM lookup, overlapping registrations at login/reboot, and
retirement are installed P4 acceptance prerequisites. The gate stays off.

## Ordering and crash recovery

The protected `identity-migration/context.plist` records account/known-plan flags,
not arbitrary destinations. `AudioInstallTransaction` owns hashed old/new trees
and its separate journal. Replacements are broker/config/checker/pin/plist,
Engine, driver, primary/backup graphs, then the user job. The broker is bootstrapped
and its complete argv verified **before** explicit driver activation. Graph,
hardware/default and consent checks precede delayed legacy retirement.

| Durable state or side effect                                                     | Recovery                                                                                                                                                                                                                                                                                                                                                                                                          |
| -------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Snapshot/account-preparing/account-prepared, no file journal                     | Re-snapshot live intent and continue with the existing approved account item; never unregister approval or stop jobs as a recovery action.                                                                                                                                                                                                                                                                        |
| Account-prepared or identity-prepared plus prepared file journal, before bootout | Discard only unpublished staging through journal recovery, preserve the approved item, and continue without recovery bootouts.                                                                                                                                                                                                                                                                                    |
| Approval still pending                                                           | Keep the account snapshot/item; report pending/compatible-repair availability with legacy services untouched.                                                                                                                                                                                                                                                                                                     |
| Prepared/user-stopped/brokers-stopped                                            | Recover staged files and restore originally loaded legacy jobs.                                                                                                                                                                                                                                                                                                                                                   |
| Each changing/backup/publish window                                              | Progress is durable before either rename. Root files remain hash checked; a newer user graph/job is moved beside its original as `<filename>.identity-edit-<UUID>` through a pinned directory before restoring the legacy snapshot. Results report `preservedUserEdits`. Remaining root restores are attempted even if one file fails, and legacy service restoration is attempted before returning that failure. |
| Activating/activated                                                             | Record possible activation before the OS call. Failure restores files/services and records an explicit legacy reload requirement. A ten-minute catalog-readiness deadline instead retains `audioRestartFailed`, the failed Core Audio process identity and the cause: repeat requests cannot reload that process. After an independently observed Core Audio restart, finish catalog/default recovery without another helper reload.                                                                                                                                                                                                                                                                                 |
| User-started/verified/retired                                                    | Stop known target jobs, reverse files, then restore legacy services **before** account rollback, even if that rollback throws/conflicts.                                                                                                                                                                                                                                                                          |
| Identity-committing, file commit digest fails                                    | Save identity-rolling-back and clear commit evidence durably before reverse renames. Missing journal alone never proves commit.                                                                                                                                                                                                                                                                                   |
| File journal observed committed                                                  | Persist `commitObserved` and target digests before journal cleanup. Recovery may use this durable observation receipt, never journal absence.                                                                                                                                                                                                                                                                     |
| Committed recovery after reboot                                                  | Verify root component digests; accept mutable graph/known job rewrites; validate persisted target definitions/argv, bootstrap missing broker/session jobs and recheck that they loaded before account retirement.                                                                                                                                                                                                 |
| Account rollback unavailable                                                     | Legacy services are already restored; retain the user snapshot for genuine I/O/BTM failure and report account-rollback-pending. A newer preference value is preserved, not an endless conflict.                                                                                                                                                                                                                   |

Legacy reload intent is saved as `reloadAttempted`, `reloadAttemptedAt`, `reloadAttempts` and the old Core Audio PID/start identity immediately before signaling, after AirPlay reset and the final identity checks. `audioReloaded` is synced immediately after the signal succeeds, before new-process observation or signature checks. A known pre-signal failure downgrades the intent; an interrupted intent waits three seconds. If that same verified, non-zombie process is still running, SIGKILL cannot have taken effect: allow one retry, with a maximum of two interrupted intents. A different process consumes observation debt without another signal. Exhausting the interrupted-intent retry limit produces an explicit restart instruction, rather than an indefinite “still restarting” cause. A changed installed driver/broker invalidates all intent, failure and observation fields only after the existing explicit verified-recovery admission; that is a new payload debt, not reuse of the old reload allowance. These are marker attributes, not new journal phases.

`audio-not-ready` never carries `rollbackCompleted`, `activationRequired` or `audioReloadRequired`. A restart failure marker is written only after this request actually signaled Core Audio; `audioServiceSignalled` records that observation. A restored failure with that marker carries `restartRequired: true`, `legacyServicesRestored: true`, `savedGraphPreserved: true`, and `audioDefaultsPreserved: false`. Reading an existing marker preserves its restart requirement without repeating the signal. If nothing was signaled, no marker is created and `restartRequired` is absent: retry later is safe. Ordinary rollback still attempts defaults restoration and reports its actual result. A failed defaults observation retains recovery metadata when it is needed. Rollback observation timeouts cannot bypass marker publication or the restored-state reply.

If Core Audio is absent when rollback finishes, ordinary `processUnavailable` or identity `restartProcessUnavailable` retains the failed-reload marker using the last known identity. The first later verified process is bound to that marker without another reload; only a subsequent independent process change clears it. This conservatively avoids refunding a signal whose replacement could not be observed. A marker for an already independently replaced process is removed before non-activating repair, so stale marker presence cannot manufacture `restartRequired` on a new failure.

Readiness starts at the first Core Audio wait and restarts its ten-minute clock after a successful reload signal. Fresh validation/restore clients have an independent initialization floor: `min(max(remainingRestart, 60 s), 120 s)`, plus useful validation (1–25 s) and 10 s overhead, clamped to remaining request work. Audio work has an 840-second ceiling from request entry; the XPC operation cap remains 900 seconds. At checker-ready +590 s, each 25-second validation receives exactly 95 seconds, enough for a 30-second client warmup. An already responsive checker gets a separate at-most-60-second operation window; ordinary per-exchange waits remain at most 30 seconds, with 15-second re-waits on the same pending frame. Terminal budget failure retires the child/framing. A pre-reload checker that exits after the reload may be replaced once; timeouts never trigger replacement and repeated exits fail.

The five status fields remain `maintenancePhase: "audio-restarting"`, `audioRestartElapsedMs`, `audioRestartStartedMs`, `audioRestartDeadlineMs`, and `audioRestartBudgetMs`. The deadline/budget describe the current checker or child-client window, not the whole XPC action; a child window can follow the ten-minute checker window. Publish only after an actual reload or an initialization wait of at least three seconds, retain the phase through request completion, and clear it on exit. Consumers must use the returned budget rather than assume 600000 for every stage.

The diagnostic driver accepts `--retry-failed-attempt` only with `--allow-activation`, mapping to `retryFailedAttempt: true`. Continue/recover results are accepted only when a process-local mutation transmission sequence advanced during that invocation; an old account `lastResult` is not a new helper reply. The envelope exposes `helperInvoked`; a known refused/stale attempt does not consume the collector's activation cap, while an uncertain transmission does. Failed or timed-out identity-status is uncertain and never authorizes collector recovery.

`legacyServicesRestored` is saved before optional defaults work, so retrying rollback does not stop a legacy session that has already been restored. If a later selection cannot safely be identified as an OS fallback, preserve it and return `audioDefaultsRestorationCancelled: true`, `audioDefaultsPreserved: false` and the `audio-default-restoration-cancelled` notice.

`maintenancePhase: audio-restarting` is ephemeral helper status, not a new journal phase. The existing activating/rolling-back phases retain their replay order. A readiness timeout preserves the saved graph and restores legacy files/jobs before replying `audio-not-ready`; defaults remain pending when the catalog cannot be observed.

Publishing driver files followed by a crash/reboot can load the target driver
before the activation call. The driver publication callback durably records
`driverPromoted` before its rename, and rollback requires explicit reload whenever
this flag or possible activation is recorded. Context publication syncs both the
replacement file and its parent directory before proceeding to the driver rename. An actual/possible activation also leaves Core Audio potentially
on the target driver. Recovery records both `activation-required.plist` and an
identity rollback reload marker containing the account, original catalog, and
restored driver/broker digests. It restores physical defaults only and does not
wait for legacy virtual UIDs. The result has `activationRequired`,
`audioReloadRequired`, and `audioDefaultsPreserved: false`. A later explicit
Finish audio setup validates the restored bytes, reloads that driver, restores
the saved selections, and clears the marker. There is no automatic Core Audio
restart during update or rollback.

## Evidence boundary

Native fixtures drive the actual private file transaction and maintenance entry
point. Commands, signing, catalog, defaults, BTM and activation are injected;
Python checks inspect their resulting state. Review regressions cover approval
between runs (re-registration would still require approval), concurrent defaults,
account rollback failure, commit-digest failure followed by failed service
restoration, post-activation rollback/reload, stale location context, missing
sessions, other-account routes/defaults, late admission changes, and rebooted
committed jobs. The opt-in mutation runner edits/restores task-owned source
files and proves 33 behavior mutations fail, including account rollback before
service restoration, approval lost during recovery, omitted account recheck,
omitted rollback-phase reset, activation before broker bootstrap, nonconverging
account admission, mutable committed digests, gate-off legacy repair, premature
helper retirement, unchecked bootstrap, prepared-journal approval loss, orphan
staging, and missing actionable recovery states.

These checks do not prove installed launchd/BTM/TCC behavior, Developer ID signing,
real driver reload/rollback, hardware/audio continuity, third-party selections or
release readiness. Those remain separate acceptance work before P4 enables the
gate. No UI is added in P3.

## Re-review recovery boundaries

Committed receipts validate only the root component entries. Saved mixes and the
user session job may be rewritten after commit while account retirement is
pending, so both receipt validation and committed-journal cleanup exempt those
entries from digest equality. The retired user-owned `/Applications/LoopZ Engine.app`
may be recreated and is likewise excluded from immutable commit proof. A deleted
canonical target session job is recreated in its pinned directory before loaded
argv verification/bootstrap; a recreated user Engine is preserved. The session definition and full loaded argv are
still validated against the fixed target job before it is bootstrapped. Root
broker/Engine/driver/policy/plist mutations remain failures. Setup retires the
legacy helper only after `identityMigrated` and `targetIdentityVerified` are both
true with no activation or migration pending; successful legacy reload does not
qualify.

When there is no file journal, protected orphan `.maintenance-<UUID>` staging is
removed before identity admission. A rollback reload marker is surfaced even
with the gate off (`legacy-reload-recovery-required`); a changed driver/broker
returns `legacy-reload-state-changed` and an explicit recovery action while
retaining the snapshot, instead of throwing on every request. The state supplies
`activationRequired` and `recoveryAction: finish-verified-legacy-reload`. On an
explicit Finish request, exact legacy identifier/team/Developer ID signatures
and the known legacy job definition must pass before updated byte digests are
accepted and reloaded. Untrusted changes keep the original snapshot and perform
no activation. Successful explicit reload clears the marker. Neither state
permits automatic activation or helper retirement. Bridge-only legacy installs
are eligible for migration; rollback reload validates their legacy bridge broker
instead of requiring a routing broker that did not exist.

One low-priority limitation is retained explicitly: if the original physical
default device is unplugged during rollback, the current default-restoration
routine can time out after 15 seconds and leave the root rollback context for a
later retry. Its saved catalog and restored legacy files/jobs are preserved, but
a request may repeat rollback until that device reconnects. Separating pending
physical-default restoration from the root transaction requires a new durable
retry/result contract and belongs in P4 before gate enablement; installed unplug
and reconnect acceptance has not been performed. This limitation is not covered
by a claim of successful rollback/default restoration.

One additional low-priority limitation remains before P4: legacy Setup helper
retirement currently runs only on the single successful maintenance reply that
contains both `identityMigrated` and `targetIdentityVerified`. If that XPC request
times out after 150 seconds despite a committed migration, or unregister returns
`legacy-helper-retirement-pending`, a later ordinary Repair reply does not carry
that migration proof and does not retry retirement. P4 needs durable helper
retirement intent tied to a verified root migration receipt and a retry on later
trusted results. A per-account data receipt alone is insufficient proof for
retiring a machine helper. This phase does not claim helper retirement converges
in those exact timeout/unregister-failure scenarios.

## Machine receipt publication and probe contract (P4a review)

File commit is durable before `commitObserved` is recorded. A crash or transient
receipt-write failure in the following window retains the root context and file
journal: there is no machine proof yet, and login suppression remains fail-closed.
The initiating account must run Recover; its next request verifies the journal's
prepared root hashes and exact target signatures, republishes the machine receipt,
and clears the root context before retrying account finalization. Journal absence
is accepted only with the durable observed digests; it is never commit proof by
itself. Fixtures cover both interruption and a transient publication failure.
After a verified machine receipt exists, another account can complete root cleanup
without changing the initiating account's home.

The existing helper `status` action is a cheap, immediate protocol acknowledgement
and never acquires the work queue's busy flag or hashes installed components.
Full `identityMachineMigrated`/`targetIdentityVerified` proof is available through
the separate authenticated `identity-status` action and maintenance replies. The
editor retirement integration belongs to WP6; no client behavior is changed here.

## P4 helper request and account-finish contract

The authenticated XPC dictionary uses `version: 1` and an `action`. Existing
`install`, `update`, `repair`, `activate`, `status` and `identity-status` actions
remain recognized. `migrate` and `identity-account-finish` require an explicit
`loginChoice` of `on` or `off`. Optional `loginObserved` is `enabled`,
`requires-approval`, `not-registered` or `unavailable`; it records editor-owned
BTM observations and never blocks the helper transaction. `allowActivation`
is a Boolean; `activate` also supplies explicit activation authorization.
Unknown fields, kinds, types and enum values return
`invalid-maintenance-request`, `field` and a useful `detail` before work starts.
The two status actions accept only version and action.

`consent` is a dictionary keyed by `microphone` and `application-capture`. Each
value is `authorized`, `denied`, `not-determined`, `restricted`, `unverified` or
`timed-out`. `consentWaived` uses those same keys and strict Boolean values.
Only a true waiver for a kind actually required by the saved graph or old runtime
can bypass that kind's missing evidence. Effective waivers are echoed in the
result. A waiver for another kind never supplies missing authorization.

The request's positive evidence permits preparation; it cannot replace the
authoritative re-check after `identity-user-started` and before retirement or
commit. The helper reads `--routing-status` through the real loaded target
session's editor-control service, with the exact target session definition
verified. Microphone requires `runtime.permissions.microphone == authorized`.
Application capture requires `runtime.permissions.applicationCapture ==
authorized` plus restored application sources. Until WP5 supplies that Engine
field, production application capture fails closed without an explicit waiver.
An absent session, failed query, missing field or denial cannot prove consent.
Helper-spawned `--permission-status` is never used for identity migration: TCC
can attribute that subprocess to the helper. No TCC database access or mutation
is part of this contract. Installed attribution and silent capture verification
still require the T3/T4 hardware acceptance evidence.

`identity-account-finish` requires verified machine proof and touches only the
console account's home and its root-owned per-account journal/receipt. It maps
graphs under the UID KEEP policy, rewrites an existing session job to the target
label and Mach service, transfers defaults through the account-context signed
process, starts that account's target session and re-checks required consent.
Data-only accounts lacking a session cannot supply live evidence and therefore
need explicit waivers for any required kinds. The P3 `identity-account-data`
journal covers graph and session publication; interruption recovery reverses
uncommitted files or finishes committed metadata. No shared component changes
or Core Audio reload occur. Receipts bind both home and uid and record the login
choice; SMAppService registration and legacy Login Item retirement remain
editor-owned WP6 work. Ordinary Repair continues to own shared component repair
and is not silently replaced by account finish.

`login-item-approval-required` refers only to the target Login Item;
`approval-required` remains reserved for approval of the privileged Setup helper.
`other-account-active` and `account-finish-required` include `detail` and
`otherAccountsLegacyActive` (short account names). The installation probe also
recognizes bridge-only legacy installs. Its `account-finish-required` state is
advisory; only the helper's verified machine receipt authorizes account work.

Older P3 per-account journals lack the request and consent-state fields. Recovery
binds the validated account request, restores files first, then reconstructs
required kinds from the saved graph before checking evidence or publishing a
receipt. A missing field never implies authorization. The upgrade checkpoints
and the window between file commit and durable commit observation are covered
by interruption fixtures; commit observation is saved before journal cleanup.

## WP4b review follow-up contract and recorded lows

If a required kind is not waived and no saved session job will start, preflight
returns `consent-reprompt-expected`, `preMigrationConsentRequired: true`,
`consentWaiverRequired: true` and `requiredConsentWaivers` (the non-waived kinds).
Editor-supplied `authorized` evidence cannot replace the missing live-session
check. This happens before component or account-file publication and before any
audio activation, so no rollback/reload marker is needed. The same rule applies
to machine migration and account finish.

The advisory installation probe uses the account-local
`LoopZIdentityPreferencesCopiedV1` marker or a target-label session job pointing
to the preferred target Engine to recognize a finished account while WP8 retains
legacy preferences. A legacy-label job still reports account finish pending even
when defaults have been copied. Root receipt validation remains helper-owned.

An explicit `loginChoice` on an account-finish retry updates the durable account
request before work continues, including after file commit, and is echoed in the
result and account receipt. Actual Login Item registration remains editor-owned.

Recorded low 3: waiving either kind currently removes the whole graph's
`runtime.restored` expectation, because that aggregate does not identify which
source or output prevented restoration. Document, started-state, hardware-intent
and each non-waived kind's consent/capture checks remain enforced. This can
permit an unrelated un-restored source or output when one kind was waived;
restrict the relaxation to the waived kind's sources/outputs when the Engine
provides sufficient per-source restoration evidence. This remains a gate-on
acceptance limitation, not proof that every graph path was restored.

Recorded low 5: root account journal, finalization and receipt filenames use the
home folder's basename. Two accounts whose home paths have the same basename
therefore collide; stored uid and exact-home validation rejects the second
account rather than modifying the first account's data. This is a denial of
account finish, not cross-account data access. A future format should key these
paths by a stable uid plus home identity and explicitly migrate old metadata.

## WP5 review limits before gate enablement

The production defaults remain unchanged by this review follow-up, and the
migration gate stays off. The explicit application-capture probe still opens
the system's default output device in its source process; that device may be a
LoopZ virtual device feeding a routed mix. If `CATapMuted` fails to suppress a
denied stream or an interval before its reader starts, the -80 dBFS test tone
can enter the routed mix for up to approximately two seconds. Muted-tap startup
ordering and a low amplitude are not proof of silence. Decision section 7.6's
fallback remains a destination demonstrably reaching no hardware. The current
seam does not supply such a destination: an existing virtual device can itself
be monitored to hardware, and choosing it by transport type does not prove
isolation. No unqualified destination substitution is introduced here.

The probe reports `denied` only for `kAudioDevicePermissionsError`. A denied tap
that returns silence, a generic error or no known signal reports `unverified`;
that state must never be displayed or handled as a definitive denial. The source
waits up to five seconds for its start handshake, so a blocking first consent
prompt lasting longer than five seconds can make the first **Ask now** return
`unverified`, even when the user eventually grants consent. WP6 must offer
**Retry** after `unverified` and keep it distinct from `denied`. Retry after a
grant can then verify the known signal. Neither state may bypass the helper's
non-waived live-session consent check.

T3/T4 must record actual prompt attribution, responsible PID, executable hash
and macOS version; ordinary microphone setup also launches disclaimed outside
the migration gate and needs the same acceptance. T4 must measure absence of the
tone at both hardware output and the LoopZ virtual device for granted, denied,
first-prompt-pending and Engine-SIGKILL cases. Record the denied result together
with its raw tap error code, process-object visibility before playback, first
click behavior while a prompt is pending, and whether
`applicationCaptureRestored` detects a revoked grant. JSON status or connected
sources alone cannot supply this hardware evidence. The detailed unperformed
procedure is kept in the WP5 artifacts, not presented as release qualification.

## P7: legacy BTM retirement after a successful identity migration

The 2026-11-24 MacBook diagnostic report (macOS 27.2.1,
`diagnose-20261124T060622.357470Z`) reports a successful ten-second machine
transaction, preserved defaults/graph, verified target identity and target jobs
running. Account retirement then failed with Operation not permitted, including
when driven inside the desktop session. The precise SMAppService statuses and
NSError domain/code were not captured by that build. The later user observation
found no old publisher items in Login Items & Extensions and no prompts or
notifications during the run. These are recorded hardware observations; the
retirement fix was confirmed on the same MacBook afterwards (see Hardware
acceptance at the end of this record).

The editor must not infer an active leftover from that error description. BTM
registration is associated with the registering app identity; the new app's
notFound view need not be a removable old registration. The installed SDK says
unregister returns kSMErrorJobNotFound for an already unregistered service, but
current reports also identify SMAppServiceErrorDomain codes 1 and 113. P7 records
fresh numeric before/after statuses, attempted/skipped disposition, and bounded
error domain/code/description separately for both old items. The next diagnostic
hardware run must establish the actual values rather than assuming error 1.

The policy is status-first: 0/3 skips unregister and completes silently; fresh
0/3 after an attempt likewise completes silently. Only an old item still observed
as 1/2 after an accepted unregister or a recognized legacy refusal produces
`legacy-items-remain`, a non-blocking completed result with one optional Login
Items note. Both items are diagnosed even when one fails. Unknown errors with an
active item remain retriable failures. Target registration failures and helper
failures retain the account pending record and never use the legacy-only result.

Machine proof and final account commit remain prerequisites. A user-owned,
versioned completion receipt binds the retirement id, observations and one-time
note before the pending record is cleared. Matching receipts settle a crash in
the final deletion window. Later launches only observe, once per item and
silently; they neither retry unregister forever nor re-ask the user. The editor
contract documents the fields and bounds. The receipt is not a root authorization
or evidence that an old launchd job can never be eligible again after reboot.

This editor change does not alter launchd overrides, register an old identity,
reset BTM, or remove another app identity's data. The reported enabled legacy
Setup override needs a separate P5-C helper decision: disable only the known old
job after verified commit, record prior override intent for recovery, and verify
its unloaded/disabled disposition. Reboot/login behavior, exact old/new BTM
ownership and the note's hardware applicability remain acceptance work.

## P8: incomplete audio restart and bounded legacy removal

The account/UI review found that an old failed-attempt marker could hide a new
audio-not-ready result or verified machine generation. Audio failure now has its
own persisted stop; restoration debt is separate from a successful rollback.
Both helper shapes are handled: restartRequired demands a Mac restart with no
further reload action, while a no-reload readiness failure permits an explicit,
counted retry. Defaults uncertainty is stated and never converted into success.
A native boot-session identity gates rearming after a restart; this account-owned
metadata does not replace the helper's root-owned failure marker. New machine
proof supersedes old-generation failed-attempt UI, without inventing account
completion. The editor contract defines the exact fields and requests.

Unknown legacy unregister failures were previously unbounded. Their first actual
failure remains visible/retriable; the second active failure settles as the same
optional legacy-items-remain note. Per-item counters and refusal observations
are durable even on a machine-only launch without an account pending record.
Only old items use this policy. Target component or helper failures still block
completion. The note no longer claims that an old entry does nothing or proves
anything about reboot; it only identifies the optional settings action.

The Login Items opener again uses SMAppService's dedicated API first, with the
previous URL retained only for an observable API exception. The API returns no
success value, so no asynchronous failure is guessed. Russian labels use the
system setting's name. The misleading Send details action was removed; the
existing localized Show logs control performs that action directly.

Display watchdogs keep the real request owned after their cap. Tests cover the
170-second Continue/Recover and 70-second Ask transitions with fake time, without
sleeping or resending a native mutation. Completion receipt validation covers
unsafe modes, uid metadata, symlinks, hardlinks and oversized files. These are
hermetic convergence checks, not installed audio or reboot acceptance.


## P5-E: admission, boot identity and diagnostic account progress

The slow-client review requires an initialization estimate that grows with the
checker’s observed startup cost. Child initialization is `max(60s, 1.5*ready +
10s)`, with its useful window and 10 seconds overhead, capped by remaining request
time and 660 seconds. A Core Audio signal needs at least the bounded post-signal
reserve defined in `audioMinimumAfterSignal`; a slow pre-reload wait therefore
returns retryable audio-not-ready before any signal rather than forcing a Mac
restart. P5-F supersedes the old cost-scaled admission with fixed floors and a bounded cure-on-refusal policy described below.
The full arithmetic, command headroom and unbounded OS-call caveat are in
[validation](../validation.md#p5-e-timing-and-restart-failure-review).

Failed-restart markers belong to the helper-observed boot UUID. Only a boot
change retires a failure; a same-boot process replacement does not rearm it.
A signal-less intent may retry once after a verified live/non-zombie identity
settles; a second interrupted intent returns restartRequired and actual saved
legacy/graph state. A possibly signalled inherited intent is never removed just
because its retry’s final process recheck failed. Rollback tracks verified job
bootstrap separately from later catalog/default observations, so reaching the
work ceiling does not erase true legacy-services-restored evidence.

The diagnostic driver distinguishes helper transmission (`helperInvoked`) from
fresh account progress (`accountStateAdvanced`). It compares the meaningful
pre-perform semantic state/pending/retirement snapshot and canonical pending/receipt
content hashes, excluding volatile times, after resume has loaded persisted account state. Changed account
completion can succeed with helperInvoked false. Identical stale results and
gate refusals still fail identity-helper-not-invoked. The collector continues a
verified machine’s pending account retirement once, without activation or
recovery, and records the retirement classification, per-item object and receipt
metadata only. This follows the 2026-11-24 MacBook observation recorded in the P7
section.

The UI contract remains audio-not-ready with separate restartRequired,
legacyServicesRestored, savedGraphPreserved and audioDefaultsPreserved booleans.
Exhausted same-boot reloads demand restart; a first pre-signal budget refusal is
retryable and a second consecutive refusal guides a restart without a reload-failure marker. Existing audio-restarting phase and
elapsed/deadline fields are unchanged. No account or UI source changes are
required by this helper revision; the diagnostic envelope adds
`accountStateAdvanced: boolean` without redefining helperInvoked.


## P5-F: old HAL cost cannot veto its cure

Signal admission reserves 380s of fixed post-signal floors inside the 840s work
ceiling; it never scales from old Core Audio readiness. With other work o, a
pre-reload wait r is admitted if r+o<=460s. Old readiness may measure accumulated
AirPlay registrations, so even a time refusal attempts the existing verified
best-effort AirPlay reset exactly once. A boot-keyed root counter makes the
second consecutive deferral give explicit Mac-restart guidance. No Core Audio
failure marker is created for a signal that never happened; success or a new
boot clears the counter. The child-cost estimate still scales from post-signal
readiness, and floors apply otherwise. The detailed arithmetic and hardware
limits are in the validation inventory.

Known time refusals restore any prior durable signal intent, including its
attempt count and date. Generic uncertain failures continue retaining conservative
intent. Core Audio identity is rechecked before the first gate and again when
classifying a time deferral; a promoted driver followed by an independently
replaced Core process must keep legacy reload debt. Defaults flags describe
actual restoration, separately from no-reload restart advice.

Legacy markers whose mtime appears current or future are upgraded once to the
helper's current boot UUID. Thereafter wall-clock skew cannot keep them alive
across boots. Diagnostic account progress uses stable content, so atomic saves
and timestamp-only changes cannot turn a repeated retirement refusal into fresh
progress. Concurrent helper children use close-on-exec-by-default spawn
attributes with explicit standard descriptor actions; the parent liveness pipe
cannot leak via the raw pipe-to-fcntl window into another helper child.
## P9: restoration must converge independently of migration admission

Review of the P8 policy exposed a permanent dead end after rollback followed by
a no-reload readiness failure during repair: both migration slots were consumed,
while restoration debt prevented Start over. Restoration now has its own durable
diagnostic counter and is exempt from the migration cap. Form B always retains
one explicit repair action; form A keeps the restart instruction and trusts the
helper's root marker to prevent another reload. A new boot re-arms both forms.
When boot identity cannot be read, one explicit no-reload check per launch gives
an escape without silently granting activation. Machine proof and successful
recovery clear the debt at their respective boundaries; phase changes do not.
Cancel also refuses prepared records with debt, so a phase checkpoint cannot
discard an owed restoration.

The page describes restored files/services as the previous version being put
back, without claiming the loaded audio component is legacy. Copy naming an
action is tested against the actual controls across locales, debt and cap states.
A lost bridge response can release the client gate only after ten continuous
seconds of positively idle native status after the display cap. Busy or missing
status never unlocks it, and an old promise cannot unlock a newer request.

Old-item removal now journals its bounded intent before calling SMAppService;
a crash inside that call cannot cause an endless launch retry. Clean fresh
accounts do not need a shared-setup receipt or a support directory merely to
observe an absent item. Required receipt directory creation uses private mode
and no-follow validation. These changes affect account-owned bookkeeping only;
no root helper, audio reload, launchd override or installed hardware was changed
or exercised here. The P7 hardware observations remain the motivation, not
acceptance evidence for these P9 paths.


## P5-G: do not count the cure's settling as another failure

Keep the P5-F fixed 380s floor, but give a verified best-effort AirPlay reset
five minutes to settle. Store reset/refusal times on the boot-relative monotonic
clock. Early retries return a bounded wait estimate before catalog startup,
without another reset or count increment. Expire unfinished counts after one
hour; a count 2 restart verdict remains terminal until boot changes. Repeated
Repair clicks after that verdict do no reset/probe work. Only audio-wait-dominant
budget refusals advance the bound; causes distinguish that wait from other
maintenance work. This is a local extension of the existing guidance record,
with no new phase or recovery state machine.

Invalid guidance fails conservatively as typed current-boot restart advice,
is safely normalized when possible, and cannot turn post-signal cleanup into a
failed audio transaction. Legacy rollback rechecks its recorded expected Core
identity after restoring files before deciding that no reload debt is needed.

Diagnostic account comparison excludes lastResult cause/detail churn, retains
its structured outcome and boolean flags, validates JSON, retries EINTR, and
distinguishes unreadable from absent files. No account/UI source or transport
field change is needed. See the validation inventory for exact windows, tests
and the unverified assumption that post-reset clients fit the 60–95s floors.
## P10: an offered action must agree with native admission

Question: how do interrupted retries converge without inviting a new activation
or putting an already committed machine back into an old-generation UI?

The reviews repeatedly found pages inferred from stale helper results while
native admission used the pending phase. Admitting Continue in every phase would
blur recovery and activation ownership; hiding rejected buttons alone could
leave no forward path. Instead, normalize interrupted no-reload readiness/check
records to prepared, preserve charged failure counts, and distinguish unknown
mutation outcomes from confirmed rollback. Unknown outcomes resume recovery;
consent answers stay on their sheet and continue the operation they interrupted.

Native publishes actionPolicy as advice while independently revalidating each
request. The page selects the matching request and refuses to enable it against
a supplied false/absent capability. A generated native-plus-JSX invariant drives
the real callbacks through LZBridge, rather than duplicating the page's request
mapping. It also requires a forward action or explicit wait/restart instruction.
The helper's root admission still owns every actual audio reload.

An intent-only first slot is not a failed activation. The user journal marks
dispatch on adapter entry and treats old records without that field conservatively.
Legacy unregister persistence commits its candidate count only after the save;
a failed save cannot consume an API attempt. Shared Setup refusals receive the
same one-time informational note as account retirement, without inventing account
commit or debt. If a second account still needs admission, the note stays inside
that account’s Finish updating sheet. Its shared refusal and delivered bit carry
into the fresh account journal; neither unregister nor the note repeats at
account completion. Directory-security negative controls exercise both real unsafe
directories and injected ownership metadata without privileged file operations.

Preservation uncertainty is displayed by one rule on every result-bearing screen
and banner, including cancelled restoration and committed outcomes. Durable
result evidence survives later retirement errors. Neutral restoration copy is
translated and makes no claim about which audio component is loaded. Form A's
copy covers both a failed reload and boot-keyed no-signal deferral. After a new
boot, Finish restoring first requests a repair with no activation permission;
the integrated helper can consume already satisfied reload debt without another
sound pause, or explicitly ask for activation if it is still needed.

This changes the account/UI contract and its hermetic verification. It does not
alter the root helper, restart audio, register jobs, or establish hardware
acceptance. A signed run on hardware must still confirm the failure reply shapes
(restart-required, too-slow deferral), reboot debt consumption, defaults and
audible behavior; the success path is recorded under Hardware acceptance.


## P5-H: every repeated time refusal must converge

Keep the distinction between audio wait and other work for diagnosis, but cap
total refusals independently at three and reserve at most two AirPlay resets
before successful signal/new boot clears the record. The third refusal gives
honest time-limit/restart guidance and performs no reset. Save each reset's
reservation and monotonic timestamp before its external side effect. Existing
audio-dominant count 2 and settling behavior remain unchanged.

An unsafe entry for this guidance file is removed by name under the protected
parent, using no-follow metadata and unlinkat. It is treated as absent rather
than permanently requiring a reboot that cannot repair its link count/mode.
Other hard-link data and symlink targets are preserved. Removal failures keep
typed guidance but retain previous-boot retirement before validation. This is
specific to advisory reset guidance; signed payload, consent, rollback and
consumed-reload proof remain independent. The existing install lock serializes
its read-modify-write. See validation for clock-step and hardware evidence limits.
### P11: wait and check before recovering an unknown outcome

Review found that a timeout may leave the helper running. A busy or other
non-final reply cannot prove restoration, even when an older attempt rolled
back. Keep the request journal in requesting and display an unknown outcome.
The first action is a read-only identity-status check, with an explicit wait
instruction. Only a successful check admits the separate Restore and reload
choice; a new dispatch or launch requires another observation. Helper-unavailable
has Login Items & Extensions guidance and a read-only Try again. Neither polling
nor that check registers components or repairs audio. Restore wording allows for
several minutes and makes file-restoration claims only from positive evidence.

A crash-normalised readiness retry carries interrupted:true until a fresh reply.
An earlier successful preservation flag is not fresh evidence that nothing changed.
Publication is a pure projection: file writes stay in load/action/reply handling;
status refresh failures are logged. Explicitly never-dispatched intents cannot
be charged by a later rollback reply.

The action invariant now covers every structural key under all three boot kinds,
including accountFinish in every phase, real consent, missing boot IDs, false or
absent dispatch flags and non-final replies. It asserts exact bridge/helper
permissions, treats busy as deferred, and follows the next screen without reseeding.
The coverage table itself is asserted. Matrix failures exposed stale consent
controls after Start over and historical account counts blocking account finish;
the UI and native admission now agree on both. This retains the existing migration
and helper admission rules; it adds no automatic recovery or reload path.

## Hardware acceptance observed (2026-11-24)

Signed developer-diagnostic builds (Developer ID, not notarized) of this change set
were exercised on two Apple-silicon Macs running macOS 27.x. These are observations
of what ran, not a release qualification.

- **Legacy retirement, MacBook.** On a Mac whose machine migration had already
  committed, the new app found the old Login Item `notFound(3)` and skipped it,
  found the old Setup item `enabled(1)`, unregistered it successfully (now
  `notRegistered(0)`), cleared the pending record and wrote the retirement receipt.
  No prompt appeared and Core Audio did not restart. The earlier `Operation not
  permitted` came from unregistering an item the new identity could not see.
- **Full upgrade from the published 0.2.3, Mac mini.** Starting from a 0.2.3 driver,
  broker, app and Engine, the update needed one user action (approving the setup
  helper in Login Items & Extensions) and then completed in 13.7 s: the helper
  restarted `AirPlayXPCHelper` (2.4 s), restarted Core Audio, saw the catalog ready
  2.8 s later after one transient retry, validated, verified consent, retired the
  old items and committed. Defaults and the saved graph were preserved (the routing
  document was re-serialised with identical content; this run was driven through the
  diagnostic driver, with no visual check of the window), the 0.2.3 Engine and launch
  daemon were removed, and a fresh checker snapshot took 0.3 s with a single AirPlay
  registration since the new Core Audio started.
- **Real update window, Mac mini.** After re-seeding the published 0.2.3 over the
  migrated state, the update was driven through the real window by accessibility
  automation (no commands to the helper). Observed: the "Finish updating LoopZ" sheet
  with its six steps; "Blocked" until the setup helper was allowed in Login Items; a
  helper that could not start after the app bundle had been replaced (launchd
  `last exit code = 78`), shown first as the Login Items instruction and then as the
  "still working, wait" screen; a refusal by the helper because the re-seeded old
  broker job was registered through ServiceManagement ("A foreign job occupies a
  LoopZ identity"); and, once the stale jobs were unloaded, Restore and reload
  completing the update in 14.5 s (AirPlay helper restarted, Core Audio reloaded,
  catalog ready 2.7 s later, committed, old setup item retired) with the normal
  workspace, the saved device restored and the "LoopZ is up to date" card. The routing
  document's SHA-256 (prefix `0a884e7a`) was unchanged before and after, and the default
  output was unchanged. The re-seeded
  state was not a realistic 0.2.3 machine (the 0.2.3 Repair ran over new components),
  which is why the first attempts failed; it is evidence of the failure screens, not
  of a normal update.
- **Not yet observed on hardware:** rollback and restart-required/too-slow failure
  paths (the interruption screens above were reached through a helper that never
  started, not through a failed reload), the too-slow admission refusal, behaviour
  across a reboot, a first install on a clean Mac, accounts other than the one that
  updated, microphone consent, a live audio graph across the update, and Intel Macs.

## Known limits of this change set

- **Ordinary repair does not read back its signal record.** The ordinary maintenance
  path stores `audioServiceSignalled` in `maintenance-session.plist` immediately after
  it signals Core Audio, but only the identity paths read their own copy. If the helper
  crashes after the signal and before `audio-restart-failed.plist` is written, a later,
  explicitly authorised activation in the same boot could signal Core Audio again. The
  same window existed before this change and needs a user-initiated activation to hit.
- **Two opt-in mutation audits are not re-validated.**
  `tests/identity_cleanup_mutation_tests.py` still aborts at its 28th mutation, whose
  anchor the helper rework rewrote, and is marked stale.
  `tests/identity_migration_mutation_tests.py` now generates every mutation after one
  anchor was re-pointed, but nobody has re-run it to confirm each mutant is still
  detected. Neither is part of CTest or CI.
- **A definite helper refusal is shown as an unknown outcome.** When the helper
  replies with a failure code that is not one of the named restart/deferral codes
  (for example `audio-maintenance-failed: A foreign job occupies a LoopZ identity`),
  the window keeps the "still working or could not confirm, wait a few minutes" screen
  and only the logs carry the reason. The reply proves the helper ran and refused, so
  the screen should say the update could not continue and give the reason category.
- **A helper job bound to a replaced app bundle fails to start.** After
  `/Applications/LoopZ.app` is replaced by a different bundle, launchd can refuse to
  spawn `io.s-dev.loopz.setup` (`last exit code = 78: EX_CONFIG`) until the user turns
  LoopZ off and on in Login Items & Extensions. The read-only status check now reports
  `helper-unavailable` when no helper ever answers, so the window shows the Login Items
  guidance instead of "wait". A helper that answers the start probe and then stalls or
  dies is reported as `maintenance-timeout` or `maintenance-interrupted` and still gets the
  "wait" screen, as intended; only the stall case has a test.
