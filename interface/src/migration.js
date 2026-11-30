import { t } from "./i18n.js";

// Interface model for the identity migration the installed editor orchestrates
// (docs/editor-control.md, "Identity migration editor contract"). Everything
// here is pure: state in, screen description out. Components only render it.
//
// Three inputs stay separate and are never merged by code alone:
//   - installation.identityMigrationState: the probe's advisory screen state;
//   - identityMigration.state: the editor's progress state;
//   - identityMigration.result / notice: structured helper fields.
// "consent-reprompt-expected" is overloaded across them, so it is always
// discriminated on ok and the accompanying flags, never on the code alone.
//
// Technical details (codes, paths) never reach the screen. They are written to
// the Logs panel by logLine() and every screen offers "Show logs".

export const consentKinds = ["microphone", "application-capture"];
export const stepIds = [
    "setup-helper",
    "pending-account",
    "target-login",
    "consent",
    "helper-migration",
    "retire-legacy",
    "rollback",
];
const busyStates = new Set([
    "preparing",
    "asking-consent",
    "migrating",
    "retiring",
    "rolling-back",
]);
// The probe says a legacy install is present and the new app cannot edit it.
// WP4b still emits consent-reprompt-expected for this; the decision record
// names it identity-migration-required. Both mean "migration required".
const probeRequired = new Set([
    "identity-migration-required",
    "consent-reprompt-expected",
]);
// These two codes must never be reachable in a gate-on build and get no copy.
export const unreachableCodes = [
    "btm-migration-preflight-required",
    "repair-payload-unavailable",
];

const kindText = {
    microphone: {
        name: "Microphone",
        allow: "Allow LoopZ Engine to use the microphone to continue.",
        skip: "If you skip, microphone sources stay silent until you allow LoopZ Engine in Privacy settings.",
        rolledBack:
            "LoopZ Engine was not allowed to use the microphone, so LoopZ restored the previous version.",
        allowLabel: "Allow microphone",
        retryLabel: "Try microphone again",
        skipLabel: "Skip microphone for now",
        privacyLabel: "Open microphone privacy settings",
        recheckLabel: "Check microphone again",
        blocked:
            "macOS has this blocked for LoopZ Engine. Allow it in System Settings → Privacy & Security → Microphone, or skip for now.",
        pane: "microphone",
        skipped:
            "Skipped. Microphone sources stay silent until you allow LoopZ Engine in System Settings → Privacy & Security → Microphone.",
    },
    "application-capture": {
        name: "App audio",
        allow: "Allow LoopZ Engine to use app audio to continue.",
        skip: "If you skip, app audio sources stay silent until you allow LoopZ Engine in Privacy settings.",
        rolledBack:
            "LoopZ Engine was not allowed to use app audio, so LoopZ restored the previous version.",
        allowLabel: "Allow app audio",
        retryLabel: "Try app audio again",
        skipLabel: "Skip app audio for now",
        privacyLabel: "Open app audio privacy settings",
        recheckLabel: "Check app audio again",
        blocked:
            "macOS has this blocked for LoopZ Engine. Allow it in System Settings → Privacy & Security → System Audio Recording, or skip for now.",
        pane: "audio",
        skipped:
            "Skipped. App audio sources stay silent until you allow LoopZ Engine in System Settings → Privacy & Security → System Audio Recording.",
    },
};
export const kindCopy = (kind) => kindText[kind] || null;

// Helper exception text remains in logs. Summarize known causes in user language
// rather than rendering paths, protocol names or an unbounded native message.
export function rollbackReason(cause) {
    const text = String(cause || "").toLowerCase();
    if (text.includes("consent") || text.includes("permission"))
        return "LoopZ could not confirm access to your audio sources.";
    if (text.includes("graph") || text.includes("reconnect"))
        return "Your saved audio connections did not reconnect in time.";
    if (
        text.includes("catalog") ||
        text.includes("validation") ||
        text.includes("driver")
    )
        return "macOS did not make the updated audio components ready in time.";
    return "LoopZ could not confirm that the updated audio components were ready. Show logs for the cause.";
}
export function progressText(snapshot) {
    if (snapshot?.progress?.phase === "checking-update")
        return "Checking the update.";
    const phase = snapshot?.maintenancePhase || snapshot?.progress?.phase;
    if (phase === "audio-restarting")
        return "Reloading audio. Sound from all apps pauses for a moment, and it can take a few minutes on some Macs.";
    if (phase === "restoring" || snapshot?.state === "rolling-back")
        return "Restoring the previous version.";
    if (snapshot?.state === "retiring") return "Removing old background items.";
    return "Updating audio components. This can take up to a minute.";
}

// Final-state copy for helper codes that need only a sentence.
const codeCopy = {
    "login-item-unavailable":
        "macOS could not add LoopZ to Login Items. You can turn it on later in Settings.",
    "account-finish-required": "Finish the update for this account.",
    "identity-recovery-required":
        "An update was interrupted. Recover to continue.",
    "identity-recovery-unreadable":
        "LoopZ could not read what it saved for this update. Start over to try again.",
    "recovery-required": "An update was interrupted. Recover to continue.",
    "identity-recovered":
        "LoopZ cleaned up an earlier update that did not finish. Nothing was lost. Continue to update LoopZ.",
    "identity-restored":
        "The previous version of LoopZ was put back. You can try the update again.",
    "legacy-reload-state-changed":
        "The previous audio components changed. Reinstall LoopZ before finishing setup.",
    "engine-location-recovery-required":
        "An earlier update is unfinished and could not be recovered here.",
    "legacy-component-untrusted":
        "LoopZ could not verify the installed audio components. Remove them and install again.",
    "legacy-helper-retirement-pending":
        "An old LoopZ background item is still registered. LoopZ will retry.",
    "legacy-login-retirement-pending":
        "An old LoopZ background item is still registered. LoopZ will retry.",
    "account-settings-conflict":
        "Some settings could not be restored. Open LoopZ again to retry.",
    "account-rollback-pending":
        "Some settings could not be restored. Open LoopZ again to retry.",
    "identity-account-pending-quarantined":
        "An unreadable update record was set aside. You can start the update again.",
    "committed-pending-proof":
        "The update was applied, but LoopZ has not confirmed it yet. Wait a few minutes, then choose Continue to check again.",
    "target-login-unavailable":
        "LoopZ is updated, but start at login is not ready. Try again or keep it off.",
};
const failedCopy = "LoopZ could not finish the update. Show logs for details.";
// Non-blocking notices that sit beside any other screen.
const noticeCodes = new Set([
    "login-item-unavailable",
    "legacy-helper-retirement-pending",
    "legacy-login-retirement-pending",
    "account-settings-conflict",
    "account-rollback-pending",
    "identity-account-pending-quarantined",
]);

const asArray = (value) => (Array.isArray(value) ? value : []);
const strings = (value) =>
    asArray(value).filter((item) => typeof item === "string" && item);

export function consentRows(snapshot, result) {
    const required = strings(snapshot?.requiredConsent).filter((kind) =>
        consentKinds.includes(kind),
    );
    const extra = strings(result?.requiredConsentWaivers).filter(
        (kind) => consentKinds.includes(kind) && !required.includes(kind),
    );
    return [...required, ...extra].map((kind) => {
        const status = snapshot?.consent?.[kind];
        const waived = snapshot?.consentWaived?.[kind] === true;
        // "unverified" is a failure to learn the answer. It is never denied.
        const group =
            status === "authorized"
                ? "allowed"
                : waived
                  ? "waived"
                  : status === "denied" || status === "restricted"
                    ? "denied"
                    : status === "unverified" || status === "timed-out"
                      ? "unverified"
                      : "pending";
        return { kind, status, group, waived };
    });
}
// Decided on the macOS answer, not the group: a kind the user skipped is still
// blocked, and asking again would only return the stored denial (and drop the skip).
export const isBlocked = (row) =>
    row.status === "denied" || row.status === "restricted";
export const consentSatisfied = (rows) =>
    rows.every((row) => row.group === "allowed" || row.group === "waived");
// A denied (or restricted) row never offers Allow: macOS keeps a stored denial and does not
// prompt again, so a new ask would only return the same answer. Only a row that
// was never asked, could not be verified or was skipped offers Allow / Try again.
export const offersAllow = (row) => row.group !== "allowed" && !isBlocked(row);
// The Logs-panel line that explains why a denied row offers no Allow.
export const deniedLine = (kind) =>
    `identity consent: kind=${kind} is denied by macOS, which keeps the stored answer and shows no prompt again; the update screen offers Open settings, Check again and Skip for now instead of Allow`;
// The native adapter may spell a kind its own way ("applicationCapture"); the
// page matches on the canonical kebab kind and tolerates both.
export const canonicalKind = (kind) =>
    kind === "applicationCapture" ? "application-capture" : kind;
// A bounded, localized reason for a failed consent check, chosen ONLY from the
// structured status. The native detail is English and may contain paths, so it
// never reaches the screen; it stays in the Logs panel ("Show logs").
const consentReasons = {
    "engine-unavailable": "LoopZ could not reach LoopZ Engine.",
    timeout: "The request timed out before macOS answered.",
};
export const consentReason = (row, last) =>
    row.group === "unverified" && canonicalKind(last?.kind) === row.kind
        ? t(
              consentReasons[last?.status] ||
                  "LoopZ could not confirm the answer.",
          )
        : null;

// An interrupted update (any recorded phase other than the two "choose" phases)
// that needs a consent answer is resumed with "recover": an ordinary "continue"
// would start a new transaction over the interrupted one.
// Native cancel ("Start over") is accepted only while the saved record is still
// "prepared" with no restoration debt; an interrupted or committed update rejects it
// with recovery-required (docs/editor-control.md). The same fact decides what
// the recovery screen offers: a prepared record has nothing to recover (native
// recover is refused for it) and can only be started over.
export const cancelAvailable = (snapshot) =>
    snapshot?.pendingPhase === "prepared" &&
    snapshot.audioRestoreRequired !== true;
export const resumesRecovery = (snapshot) =>
    snapshot?.audioRestoreRequired === true ||
    (!!snapshot?.pendingPhase &&
        snapshot.pendingPhase !== "prepared" &&
        snapshot.pendingPhase !== "account-pending");
export const consentContinuation = (snapshot) =>
    resumesRecovery(snapshot)
        ? requests.recover(false)
        : requests.continue(false, !!snapshot?.failedAttempt);
export const allowsRequest = (snapshot, message) => {
    const action = message?.request?.action;
    return (
        !snapshot?.actionPolicy ||
        action === "status" ||
        snapshot.actionPolicy[action] === true
    );
};
export const defaultsUncertain = (snapshot) => {
    const relevant = [
        snapshot?.result,
        snapshot?.lastResult,
        snapshot?.committedResult,
        snapshot?.result?.migrationResult,
    ];
    return relevant.some(
        (result) =>
            result?.audioDefaultsPreserved === false ||
            result?.audioDefaultsRestorationCancelled === true ||
            result?.notices?.includes("audio-default-restoration-cancelled"),
    );
};
export const consentLine = (row) =>
    ({
        allowed: "Allowed",
        waived: "Skipped",
        denied: "Not allowed",
        unverified: "Couldn't verify",
        pending: "Not asked yet",
    })[row.group];

const stepNames = {
    "setup-helper": "Allow the setup helper",
    "pending-account": "Prepare this account",
    "target-login": "Set up start at login",
    consent: "Check access",
    "helper-migration": "Replace audio components",
    "retire-legacy": "Remove old items",
    rollback: "Restore previous version",
};
const stepStatuses = {
    pending: "Not started",
    running: "In progress",
    done: "Done",
    waiting: "Waiting for you",
    blocked: "Blocked",
    "needs-approval": "Needs approval",
    skipped: "Skipped",
    warning: "Needs attention",
};
export function stepRows(snapshot) {
    return (
        asArray(snapshot?.steps)
            .filter((step) => stepNames[step?.id])
            .map((step) => ({
                id: step.id,
                name: stepNames[step.id],
                status: stepStatuses[step.status] ? step.status : "pending",
                label: stepStatuses[step.status] || stepStatuses.pending,
            }))
            // The rollback row only matters when a rollback actually started.
            .filter(
                (step) => step.id !== "rollback" || step.status !== "pending",
            )
    );
}

// Unknown unless the contract says the previous setting was read: a missing
// field is unknown too. Callers only ask once the sheet has been prepared.
export const loginUnknown = (snapshot) =>
    snapshot?.legacyLoginKnown !== true &&
    snapshot?.loginObserved !== "enabled";

// The Settings "Start at login" row: on, needs approval or off.
export function loginRowState(login) {
    if (login?.requiresApproval) return "needs-approval";
    return login?.registered ? "on" : "off";
}

// Names are supplied by the helper as structured fields, never parsed from text.
// Account names are short login names. Anything path-like (or otherwise not a
// plausible short name) is dropped, so a native string can never smuggle a
// filesystem path onto the screen through the account list.
const shortName = (value) =>
    typeof value === "string" &&
    /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(value);
export const activeNames = (result) => {
    const all = asArray(result?.otherAccountsLegacyActive);
    const safe = all.filter(shortName);
    if (!safe.length) return t("another account");
    const names = safe.join(", ");
    // An omitted (unsafe) name must never make the list look complete.
    return safe.length < all.length
        ? t("{names} and another account", { names })
        : names;
};
export const dormantAccounts = (result) =>
    asArray(result?.otherAccountsLegacyDormant).filter(shortName);
// The notice depends on the ORIGINAL inventory, not on the filtered names.
export const dormantAny = (result) =>
    asArray(result?.otherAccountsLegacyDormant).length > 0;
// Retained for older native builds; current recovery can ask the helper without a record.
export const recordMissingCode = "identity-recovery-record-missing";

// Device selections are kept (owner decision), so the warning needs an explicit
// bridge field that says the Core Audio UID generation is "target".
export const deviceWarning = (snapshot) =>
    snapshot?.deviceUidGeneration === "target" ||
    snapshot?.result?.deviceUidGeneration === "target";

function make(id, snapshot, extra = {}) {
    const result = snapshot.result || {};
    return {
        id,
        snapshot,
        result,
        busy: snapshot.busy === true || busyStates.has(snapshot.state),
        consent: consentRows(snapshot, result),
        steps: stepRows(snapshot),
        notices: noticeList(snapshot),
        // One entry per preserved file, so its sentence renders once.
        preserved: [...new Set(strings(result.preservedUserEdits))],
        dormant: dormantAccounts(result),
        dormantAny: dormantAny(result),
        forwardOnly: result.forwardOnly === true,
        ...extra,
    };
}
function noticeList(snapshot) {
    const found = [];
    for (const code of [snapshot.notice?.code, snapshot.result?.code])
        if (noticeCodes.has(code) && !found.includes(code)) found.push(code);
    const state = snapshot.state;
    // A state or result code that is only a notice never hides the app.
    if (noticeCodes.has(state) && !found.includes(state)) found.push(state);
    return found;
}

// Chooses the one screen to show. Returns null when nothing needs attention
// (including every gate-off build, where no identityMigration key exists).
export function migrationView(state) {
    const snapshot = state?.identityMigration;
    if (!snapshot || typeof snapshot !== "object") return null;
    const probe = state.installation?.identityMigrationState;
    const result = snapshot.result || {};
    const code = snapshot.state;
    if (
        snapshot.launchRetrying === true &&
        (probeRequired.has(probe) ||
            probe === "identity-recovery-required" ||
            probe === "account-finish-required")
    )
        return make("busy", snapshot, { busy: true });
    if (busyStates.has(code)) return make("busy", snapshot);
    if (code === "committed-pending-proof")
        return result.code === "helper-unavailable"
            ? make("recovery", snapshot, {
                  uncertain: true,
                  blocking: true,
                  helperUnavailable: true,
                  checkedIdle: false,
              })
            : make("committed-pending-proof", snapshot, { blocking: true });
    if (
        snapshot.outcomeUnknown === true &&
        !["consent-required", "awaiting-choices"].includes(code)
    )
        return make("recovery", snapshot, {
            uncertain: true,
            blocking: true,
            checkedIdle: snapshot.recoveryCheckedIdle === true,
            helperUnavailable:
                result.code === "helper-unavailable" &&
                snapshot.recoveryCheckedIdle !== true,
        });
    const machineVerified =
        result.identityMachineMigrated === true &&
        result.targetIdentityVerified === true;
    const audioStop =
        snapshot.lastResult?.restartRequired === true
            ? snapshot.lastResult
            : result;
    if (
        code === "audio-not-ready" ||
        (audioStop.restartRequired === true && !machineVerified)
    )
        return make("audio-not-ready", snapshot, {
            result: audioStop,
            restartRequired: audioStop.restartRequired === true,
            restartCheckAvailable: snapshot.restartCheckAvailable === true,
            restoreRequired: snapshot.audioRestoreRequired === true,
            retryLimit:
                snapshot.accountFinish !== true &&
                snapshot.audioRestoreRequired !== true &&
                (snapshot.failedAttempt?.attemptCount || 0) >= 2,
        });
    if (
        ((snapshot.failedAttempt || snapshot.audioRestoreRequired === true) &&
            !(
                snapshot.pendingPhase === "account-pending" &&
                snapshot.accountFinish === true
            ) &&
            !machineVerified &&
            code !== "consent-required" &&
            code !== "awaiting-choices") ||
        [
            "update-rolled-back",
            "legacy-reload-required",
            "audio-update-rolled-back",
        ].includes(code)
    )
        return make("rolled-back", snapshot, {
            restoreRequired:
                snapshot.audioRestoreRequired === true ||
                (snapshot.pendingPhase === "requesting" &&
                    (result.activationRequired === true ||
                        result.audioReloadRequired === true ||
                        code === "legacy-reload-required")),
            retryLimit: (snapshot.failedAttempt?.attemptCount || 0) >= 2,
        });
    if (code === "awaiting-choices")
        return make("sheet-prepared", snapshot, {
            accountFinish:
                snapshot.accountFinish === true ||
                result.accountFinish === true,
            waiverRequired: result.consentWaiverRequired === true,
        });
    if (code === "complete") return make("success", snapshot);
    if (code === "legacy-items-remain")
        return result.ok === true &&
            (result.accountCommitted === true || result.sharedSetup === true) &&
            result.legacyItemsRemain === true &&
            !snapshot.pendingPhase
            ? result.sharedSetup === true && probe === "account-finish-required"
                ? make("sheet", snapshot, {
                      accountFinish: true,
                      blocking: true,
                      sharedLegacyNotice: true,
                  })
                : make("legacy-items-remain", snapshot, { blocking: false })
            : make("failed", snapshot, { blocking: true });
    if (code === "committed-pending-proof")
        return make("committed-pending-proof", snapshot, { blocking: true });
    if (code === "other-account-active")
        return make("other-account-active", snapshot, {
            names: activeNames(result),
            blocking: true,
        });
    if (
        (result.activationRequired === true &&
            result.activationAttempted === true &&
            result.rollbackCompleted !== true) ||
        code === "audio-not-ready"
    )
        return make("audio-not-ready", snapshot);
    if (result.activationRequired === true && result.ok !== true)
        return make("activation-required", snapshot, {
            blocking: true,
            recovery: result.recoveredInterruptedUpdate === true,
        });
    if (
        code === "consent-required" ||
        (code === "consent-reprompt-expected" &&
            (result.consentWaiverRequired === true ||
                result.preMigrationConsentRequired === true))
    )
        return make("sheet-prepared", snapshot, {
            waiverRequired: result.consentWaiverRequired === true,
            accountFinish:
                snapshot.accountFinish === true ||
                result.accountFinish === true,
        });
    if (
        code === "consent-reprompt-expected" &&
        result.ok !== true &&
        (result.rollbackCompleted === true ||
            result.legacyServicesRestored === true)
    )
        return make("consent-rolled-back", snapshot, {
            rolledBack: consentRows(snapshot, result).map((row) => row.kind),
            blocking: true,
        });
    // This code is a helper failure; there is no successful variant.
    if (code === "consent-reprompt-expected")
        return make("failed", snapshot, { blocking: true });
    if (code === "login-item-approval-required")
        return make("login-approval", snapshot, { blocking: true });
    if (code === "login-item-unavailable")
        return make("login-unavailable", snapshot, { blocking: true });
    if (code === "account-finish-required")
        return make("account-finish", snapshot, { blocking: true });
    if (code === "recovery-required" || code === "identity-recovery-required")
        return make("recovery", snapshot, { blocking: true });
    if (code === "identity-recovered")
        return make(
            result.activationRequired === true
                ? "activation-required"
                : "recovered",
            snapshot,
            { blocking: true, recovery: true },
        );
    if (code === "identity-restored") return make("restored", snapshot);
    if (code === "audio-not-ready") return make("audio-not-ready", snapshot);
    if (
        code === "activation-required" ||
        (result.activationRequired === true && result.ok !== true)
    )
        return make("activation-required", snapshot, {
            blocking: true,
            recovery: result.recoveredInterruptedUpdate === true,
        });
    if (code === "retirement-pending")
        // Non-blocking: the app stays usable with a notice.
        return make("retirement-pending", snapshot, { blocking: false });
    // legacy-component-untrusted is reserved for compatibility; no current native path emits it.
    if (
        code === "legacy-reload-state-changed" ||
        code === "engine-location-recovery-required" ||
        code === "legacy-component-untrusted" ||
        code === "account-settings-conflict" ||
        code === "account-rollback-pending"
    )
        return make("final-notice", snapshot, { blocking: true, code });
    // Setup-helper approval blocks E1 and keeps the sheet with its own notice.
    if (code === "approval-required")
        return make("sheet", snapshot, {
            approvalRequired: true,
            blocking: true,
        });
    // Anything unrecognised, including the two codes that must never be
    // reachable, is a generic failure with a logs link and no raw code.
    if (code && code !== "idle" && code !== "cancelled")
        return make("failed", snapshot, { blocking: true });
    // idle: only the probe can say that something is pending.
    if (probe === "identity-recovery-required")
        return make("recovery", snapshot, { blocking: true });
    // No pending file yet: the user picks the login switch in the sheet first.
    if (probe === "account-finish-required")
        return make("sheet", snapshot, {
            blocking: true,
            accountFinish: true,
        });
    if (probeRequired.has(probe))
        return make("sheet", snapshot, { blocking: true });
    // A stored non-blocking notice (for example Login Items unavailable).
    return noticeList(snapshot).length
        ? make("retirement-pending", snapshot, { blocking: false })
        : null;
}
// Screens that leave the editor usable (banners). Everything else takes over
// the workspace and also stops the old audio maintenance buttons.
export const bannerScreens = new Set([
    "legacy-items-remain",
    "success",
    "login-approval",
    "login-unavailable",
    "retirement-pending",
]);
export const blocksMaintenance = (state) => {
    const view = migrationView(state);
    return !!view && !bannerScreens.has(view.id);
};
export const copyFor = (key) =>
    codeCopy[key] ? t(codeCopy[key]) : t(failedCopy);
export const failedText = () => t(failedCopy);

// Requests sent over the identity-migration bridge operation. They are built by
// click handlers, and by the one-shot re-check after returning from Settings.
export const request = (message) => ({
    version: 1,
    operation: "identity-migration",
    request: message,
});
export const requests = {
    prepare: (loginOn, accountFinish = false) =>
        request({
            action: "prepare",
            loginChoice: loginOn ? "on" : "off",
            accountFinish,
        }),
    loginChoice: (loginOn) =>
        request({
            action: "login-choice",
            loginChoice: loginOn ? "on" : "off",
        }),
    ask: (kind) => request({ action: "ask", kind }),
    waive: (kind) => request({ action: "waive", kind }),
    continue: (allowActivation = false, retryFailedAttempt = false) =>
        request({
            action: "continue",
            allowActivation,
            ...(retryFailedAttempt ? { retryFailedAttempt: true } : {}),
        }),
    recover: (allowActivation = false, retryFailedAttempt = false) =>
        request({
            action: "recover",
            allowActivation,
            ...(retryFailedAttempt ? { retryFailedAttempt: true } : {}),
        }),
    cancel: () => request({ action: "cancel" }),
    check: () => request({ action: "status", checkHelper: true }),
};

// One line for the Logs panel. Codes and paths belong here, not on screen.
export function logLine(snapshot) {
    const result = snapshot?.result || {};
    const parts = [`state=${snapshot?.state}`];
    for (const key of [
        "code",
        "ok",
        "identityMigrated",
        "forwardOnly",
        "activationRequired",
        "consentWaiverRequired",
        "rollbackCompleted",
        "legacyReloadCompleted",
        "cause",
        "lastStep",
    ])
        if (result[key] !== undefined) parts.push(`${key}=${result[key]}`);
    for (const kind of consentKinds) {
        if (snapshot?.consent?.[kind])
            parts.push(`consent.${kind}=${snapshot.consent[kind]}`);
        if (snapshot?.consentWaived?.[kind] === true)
            parts.push(`waived=${kind}`);
    }
    if (snapshot?.notice?.code) parts.push(`notice=${snapshot.notice.code}`);
    if (snapshot?.failedAttempt)
        parts.push(
            `attemptCount=${snapshot.failedAttempt.attemptCount}`,
            `cause=${snapshot.failedAttempt.cause}`,
            `lastStep=${snapshot.failedAttempt.lastStep}`,
        );
    if (snapshot?.notice?.path) parts.push(`path=${snapshot.notice.path}`);
    for (const path of strings(result.preservedUserEdits))
        parts.push(`preserved=${path}`);
    return `identity migration: ${parts.join(" ")}`.slice(0, 900);
}

// Switch, chip and button labels never end with a full stop (ASCII, Chinese or
// fullwidth). The i18n key keeps the decision record's exact sentence; only the
// rendered label drops it. An ellipsis is left alone.
export const labelText = (value) =>
    typeof value === "string"
        ? value.replace(/(?<![.\u2026])[.\u3002\uFF0E]$/u, "")
        : value;
