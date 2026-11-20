# Identity migration transaction (rename phase 3)

Status: revised fixture implementation awaiting re-review. `kMigrateIdentity` remains **false**.
P4 owns the identity flip and gate decision. The default build still writes P1
identities. [Identity recognition](identity-recognition.md) defines accepted
versus written identities and frozen installed policies.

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
choice returns `activation-required` and records the existing activation marker;
it does not stop/restart the working session or broker.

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

Per the coordinator's review decision, **shared migration is deferred while any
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

| Durable state or side effect | Recovery |
|---|---|
| Snapshot/account-preparing/account-prepared, no file journal | Re-snapshot live intent and continue with the existing approved account item; never unregister approval or stop jobs as a recovery action. |
| Account-prepared or identity-prepared plus prepared file journal, before bootout | Discard only unpublished staging through journal recovery, preserve the approved item, and continue without recovery bootouts. |
| Approval still pending | Keep the account snapshot/item; report pending/compatible-repair availability with legacy services untouched. |
| Prepared/user-stopped/brokers-stopped | Recover staged files and restore originally loaded legacy jobs. |
| Each changing/backup/publish window | Progress is durable before either rename. Root files remain hash checked; a newer user graph/job is moved beside its original as `<filename>.identity-edit-<UUID>` through a pinned directory before restoring the legacy snapshot. Results report `preservedUserEdits`. Remaining root restores are attempted even if one file fails, and legacy service restoration is attempted before returning that failure. |
| Activating/activated | Record possible activation before the OS call. Failure restores files/services and records an explicit legacy reload requirement. |
| User-started/verified/retired | Stop known target jobs, reverse files, then restore legacy services **before** account rollback, even if that rollback throws/conflicts. |
| Identity-committing, file commit digest fails | Save identity-rolling-back and clear commit evidence durably before reverse renames. Missing journal alone never proves commit. |
| File journal observed committed | Persist `commitObserved` and target digests before journal cleanup. Recovery may use this durable observation receipt, never journal absence. |
| Committed recovery after reboot | Verify root component digests; accept mutable graph/known job rewrites; validate persisted target definitions/argv, bootstrap missing broker/session jobs and recheck that they loaded before account retirement. |
| Account rollback unavailable | Legacy services are already restored; retain the user snapshot for genuine I/O/BTM failure and report account-rollback-pending. A newer preference value is preserved, not an endless conflict. |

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
