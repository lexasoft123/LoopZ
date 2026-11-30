import React, { useEffect, useRef, useState } from "react";
import { Banner, Button, LinkButton } from "@singz/ui";
import { LoopZMark } from "./components/LoopZMark.jsx";
import { Switch } from "./components/Switch.jsx";
import { t } from "./i18n.js";
import { reportPageError } from "./page-errors.js";
import {
    withWatchdog,
    identityRequestGate,
    startIdentityStatusProbes,
} from "./migration-request.js";
import {
    cancelAvailable,
    consentLine,
    consentReason,
    consentRows,
    resumesRecovery,
    consentContinuation,
    bannerScreens,
    consentSatisfied,
    copyFor,
    deniedLine,
    deviceWarning,
    failedText,
    kindCopy,
    labelText,
    logLine,
    loginUnknown,
    requests,
    migrationView,
    isBlocked,
    offersAllow,
    recordMissingCode,
    rollbackReason,
    progressText,
    allowsRequest,
    defaultsUncertain,
} from "./migration.js";

export const migrationPanelView = (state) => {
    const view = migrationView(state);
    return view && !bannerScreens.has(view.id) ? view : null;
};
export const migrationBannerView = (state) => {
    const view = migrationView(state);
    return view && bannerScreens.has(view.id) ? view : null;
};

function note(transport, message) {
    try {
        Promise.resolve(
            transport?.({
                version: 1,
                operation: "logs.note",
                level: "info",
                message,
            }),
        ).catch(() => {});
    } catch {
        /* logging never affects the screen */
    }
}

const busySnapshot = (snapshot) =>
    snapshot?.busy === true ||
    [
        "preparing",
        "asking-consent",
        "migrating",
        "retiring",
        "rolling-back",
    ].includes(snapshot?.state);

const settledReply = (reply) =>
    (!!reply?.state && !busySnapshot(reply)) ||
    [
        "activation-required",
        "identity-recovered",
        "identity-restored",
        "legacy-reload-required",
        "audio-update-rolled-back",
        "audio-not-ready",
    ].includes(reply?.code) ||
    reply?.rollbackCompleted === true;

// Mutations require a click. Status-only probes can settle lost-response
// ownership; they never resend the mutation. Consent also permits one re-check
// on returning from System Settings, armed by the Open settings click.
function useMigrationActions(snapshot, transport, refresh, active) {
    const [pending, setPending] = useState(false);
    const [failed, setFailed] = useState(false);
    const [stillWorking, setStillWorking] = useState(false);
    const snapshotRef = useRef(snapshot);
    snapshotRef.current = snapshot;
    const [errorCode, setErrorCode] = useState(null);
    const mounted = useRef(true);
    useEffect(
        () => () => {
            mounted.current = false;
        },
        [],
    );
    const logged = useRef("");
    // Technical detail goes to the Logs panel only, once per distinct state.
    useEffect(() => {
        if (!snapshot || !active) return;
        const line = logLine(snapshot);
        if (line === logged.current) return;
        logged.current = line;
        note(transport, line);
    }, [snapshot, transport, active]);
    // Why a denied row offers no Allow, once per time a kind becomes denied.
    const deniedLogged = useRef(new Set());
    useEffect(() => {
        if (!snapshot || !active) return;
        const denied = new Set(
            consentRows(snapshot, snapshot.result)
                .filter(isBlocked)
                .map((row) => row.kind),
        );
        for (const kind of denied)
            if (!deniedLogged.current.has(kind))
                note(transport, deniedLine(kind));
        deniedLogged.current = denied;
    }, [snapshot, transport, active]);
    // A ref, not state: two clicks in one tick must still send one request.
    const inFlight = useRef(false);
    const [, setRequestVersion] = useState(0);
    const transportRef = useRef(transport);
    transportRef.current = transport;
    const requestGate = useRef(null);
    if (!requestGate.current)
        requestGate.current = identityRequestGate(
            (message) => transportRef.current(message),
            () => {
                if (mounted.current) setRequestVersion((value) => value + 1);
            },
        );
    useEffect(
        () =>
            startIdentityStatusProbes(requestGate.current, (message) =>
                transportRef.current(message),
            ),
        [],
    );
    const cancelling = useRef(false);
    const lastMessages = useRef([]);
    const send = async (...messages) => {
        if (
            inFlight.current ||
            requestGate.current.busy ||
            busySnapshot(snapshotRef.current)
        )
            return;
        inFlight.current = true;
        lastMessages.current = messages;
        setPending(true);
        setFailed(false);
        setStillWorking(false);
        setErrorCode(null);
        let currentMessage;
        try {
            for (const message of messages) {
                currentMessage = message;
                lastMessages.current = [message];
                note(
                    transport,
                    `identity action sent: action=${message.request?.action || "-"} kind=${message.request?.kind || "-"}`,
                );
                const reply = await withWatchdog(
                    requestGate.current.send,
                    message,
                    () => busySnapshot(snapshotRef.current),
                );
                if (reply?.stillWorking) {
                    requestGate.current.markDisplayCap();
                    setStillWorking(true);
                    break;
                }
                const failure =
                    reply?.ok === false && !settledReply(reply) ? reply : null;
                if (failure) {
                    setFailed(true);
                    setErrorCode(
                        failure.code === recordMissingCode
                            ? failure.code
                            : null,
                    );
                    note(
                        transport,
                        `identity migration request refused: code=${failure.code}`,
                    );
                    break;
                }
            }
        } catch (error) {
            requestGate.current.markDisplayCap();
            const request = currentMessage?.request;
            reportPageError(
                `identity action failed: action=${request?.action || "-"} kind=${request?.kind || "-"} reason=${error}`,
            );
            setFailed(true);
        } finally {
            inFlight.current = false;
            if (mounted.current) setPending(false);
            await refresh?.();
        }
    };
    // Cancel must work while an Ask now request is still outstanding, so it
    // bypasses the in-flight guard. The bridge cancel takes no kind: it signals
    // the one running Ask. One cancel per click; repeated clicks are ignored.
    const cancel = async () => {
        if (cancelling.current) return;
        cancelling.current = true;
        lastMessages.current = [requests.cancel()];
        note(transport, "identity action sent: action=cancel kind=-");
        try {
            const reply = await withWatchdog(
                transport,
                lastMessages.current[0],
                () => busySnapshot(snapshotRef.current),
            );
            if (reply?.stillWorking) setStillWorking(true);
            if (reply?.ok === false) setFailed(true);
        } catch (error) {
            reportPageError(`identity cancel failed: ${error}`);
            setFailed(true);
        } finally {
            cancelling.current = false;
            await refresh?.();
        }
    };
    // A structured error changes no state, so it must not outlive the screen.
    const stateKey = snapshot?.state;
    useEffect(() => {
        setErrorCode(null);
        setFailed(false);
        setStillWorking(false);
    }, [stateKey]);
    return {
        send,
        cancel,
        pending: pending || requestGate.current.busy,
        failed,
        stillWorking,
        errorCode,
        retry: () => send(...lastMessages.current),
    };
}

// The one place a path appears outside the Logs panel: exactly the section 11
// sentence for a preserved mix copy. Nothing else on screen names a path.
const Preserved = ({ paths }) =>
    paths.map((path) => (
        <p key={path}>
            {t(
                "LoopZ kept a copy of a mix you changed during the update: {path}.",
                { path },
            )}
        </p>
    ));

const Steps = ({ steps }) =>
    steps.length ? (
        <ol className="lz-mig-steps" aria-label={t("Update steps")}>
            {steps.map((step) => (
                <li key={step.id} data-status={step.status}>
                    <span>{t(step.name)}</span>
                    <span className="lz-mig-step-state">{t(step.label)}</span>
                </li>
            ))}
        </ol>
    ) : null;

function Consent({ view, send, pending, openPrivacy, onShowLogs }) {
    // Keyboard focus is placed once, when the request SETTLES (reply, unchanged
    // reply, failure), and only if focus is still on the originating control or
    // has fallen to <body>/a removed element. If the user moved focus elsewhere
    // (Cancel, Logs, a dialog) nothing is moved, and no intent outlives the
    // request, so a later poll can never take focus.
    const root = useRef(null);
    const latest = useRef(view);
    latest.current = view;
    const alive = useRef(true);
    useEffect(() => {
        alive.current = true;
        return () => {
            alive.current = false;
        };
    }, []);
    const place = (kind, action, origin) => {
        const active = document.activeElement;
        const stillOurs =
            !active ||
            active === document.body ||
            !active.isConnected ||
            active === origin;
        if (!stillOurs || !root.current) return;
        const group = root.current.querySelector(`[data-kind="${kind}"]`);
        const done = consentSatisfied(latest.current.consent);
        const target = done
            ? document.querySelector("[data-mig-update]:not(:disabled)")
            : group?.querySelector(`[data-act="${action}"]:not(:disabled)`) ||
              group?.querySelector("button:not(:disabled)") ||
              group?.querySelector("[data-mig-heading]");
        if (target && target !== active) target.focus({ preventScroll: false });
    };
    const act = async (kind, action, message, origin) => {
        await send(message);
        // Let the refreshed rows render, then place focus exactly once.
        await new Promise((resolve) => setTimeout(resolve, 50));
        if (alive.current) place(kind, action, origin);
    };
    // After "Open settings", coming back to LoopZ checks that kind once. Armed
    // only by that click, it needs the window to have really lost focus first and
    // disarms itself on use, so it can never loop: a still-denied answer waits
    // for the next click.
    const returning = useRef(null);
    const sendRef = useRef(null);
    sendRef.current = (kind) =>
        act(kind, "recheck", requests.ask(kind), document.activeElement);
    useEffect(() => {
        const leave = () => {
            if (returning.current) returning.current.left = true;
        };
        const back = () => {
            const armed = returning.current;
            if (!armed?.left) return;
            returning.current = null;
            const row = latest.current.consent.find(
                (item) => item.kind === armed.kind,
            );
            if (row && isBlocked(row)) sendRef.current(armed.kind);
        };
        window.addEventListener("blur", leave);
        window.addEventListener("focus", back);
        return () => {
            window.removeEventListener("blur", leave);
            window.removeEventListener("focus", back);
        };
    }, []);
    if (!view.consent.length) return null;
    return (
        <ul className="lz-mig-consent" ref={root}>
            {view.consent.map((row) => {
                const copy = kindCopy(row.kind);
                const done = row.group === "allowed";
                const headingId = `lz-mig-kind-${row.kind}`;
                const chip = labelText(t(consentLine(row)));
                const reason = consentReason(
                    row,
                    view.snapshot.lastConsentResult,
                );
                return (
                    <li key={row.kind} data-group={row.group}>
                        <div
                            role="group"
                            aria-labelledby={headingId}
                            data-kind={row.kind}
                        >
                            <div className="lz-mig-consent-head">
                                <strong
                                    id={headingId}
                                    tabIndex={-1}
                                    data-mig-heading=""
                                >
                                    {t(copy.name)}
                                </strong>
                                {/* The visible chip is decorative; the polite
                                    live region below announces each change
                                    with its kind, in every language. */}
                                <span
                                    className="lz-mig-chip"
                                    data-group={row.group}
                                    aria-hidden="true"
                                >
                                    {chip}
                                </span>
                                <span
                                    className="sr-only"
                                    role="status"
                                    aria-live="polite"
                                    aria-atomic="true"
                                >
                                    {t(copy.name)}: {chip}
                                </span>
                            </div>
                            {!row.waived && row.group !== "allowed" && (
                                <p>{t(copy.allow)}</p>
                            )}
                            {reason && (
                                <>
                                    <p className="lz-mig-reason">{reason}</p>
                                    <LinkButton onClick={onShowLogs}>
                                        {t("Show logs")}
                                    </LinkButton>
                                </>
                            )}
                            {row.waived ? (
                                <p className="lz-mig-hint">{t(copy.skipped)}</p>
                            ) : isBlocked(row) ? (
                                // One stable line: the same element is there while
                                // macOS is asked again, so the row never changes height.
                                <p className="lz-mig-hint" data-mig-blocked="">
                                    {t(copy.blocked)}
                                </p>
                            ) : (
                                !done && (
                                    <p className="lz-mig-hint">
                                        {t(copy.skip)}
                                    </p>
                                )
                            )}
                            <div className="lz-mig-actions">
                                {offersAllow(row) && (
                                    <Button
                                        size="sm"
                                        variant="primary"
                                        disabled={
                                            pending ||
                                            !allowsRequest(
                                                view.snapshot,
                                                requests.ask(row.kind),
                                            )
                                        }
                                        data-act="allow"
                                        aria-label={t(
                                            row.group === "unverified"
                                                ? copy.retryLabel
                                                : copy.allowLabel,
                                        )}
                                        onClick={(event) =>
                                            act(
                                                row.kind,
                                                "allow",
                                                requests.ask(row.kind),
                                                event.currentTarget,
                                            )
                                        }
                                    >
                                        {row.group === "unverified"
                                            ? t("Try again")
                                            : t("Allow")}
                                    </Button>
                                )}
                                {isBlocked(row) && (
                                    <>
                                        <Button
                                            size="sm"
                                            variant={
                                                row.waived
                                                    ? undefined
                                                    : "primary"
                                            }
                                            disabled={pending}
                                            aria-label={t(copy.privacyLabel)}
                                            onClick={() => {
                                                returning.current = {
                                                    kind: row.kind,
                                                    left: false,
                                                };
                                                openPrivacy(copy.pane);
                                            }}
                                        >
                                            {t("Open settings")}
                                        </Button>
                                        <Button
                                            size="sm"
                                            disabled={
                                                pending ||
                                                !allowsRequest(
                                                    view.snapshot,
                                                    requests.ask(row.kind),
                                                )
                                            }
                                            data-act="recheck"
                                            aria-label={t(copy.recheckLabel)}
                                            onClick={(event) =>
                                                act(
                                                    row.kind,
                                                    "recheck",
                                                    requests.ask(row.kind),
                                                    event.currentTarget,
                                                )
                                            }
                                        >
                                            {t("Check again")}
                                        </Button>
                                    </>
                                )}
                                {!done && !row.waived && (
                                    <LinkButton
                                        disabled={
                                            pending ||
                                            !allowsRequest(
                                                view.snapshot,
                                                requests.waive(row.kind),
                                            )
                                        }
                                        data-act="skip"
                                        aria-label={t(copy.skipLabel)}
                                        onClick={(event) =>
                                            act(
                                                row.kind,
                                                "skip",
                                                requests.waive(row.kind),
                                                event.currentTarget,
                                            )
                                        }
                                    >
                                        {t("Skip for now")}
                                    </LinkButton>
                                )}
                            </div>
                        </div>
                    </li>
                );
            })}
        </ul>
    );
}

function Sheet({
    view,
    send,
    cancel,
    pending,
    openPrivacy,
    onShowLogs,
    transport,
}) {
    const snapshot = view.snapshot;
    const prepared = view.id === "sheet-prepared" || view.busy;
    const [draftLogin, setDraftLogin] = useState(
        snapshot.loginChoice !== "off",
    );
    const loginOn = prepared ? snapshot.loginChoice !== "off" : draftLogin;
    const ready =
        view.id === "sheet-prepared" && consentSatisfied(view.consent);
    return (
        <>
            {snapshot.choicesKept && (
                <p role="status">
                    {t(
                        "Your choices are kept. Select Update LoopZ to try again.",
                    )}
                </p>
            )}
            {view.sharedLegacyNotice && (
                <SharedLegacyNotice view={view} transport={transport} nested />
            )}
            <p>
                {t(
                    "LoopZ has a new app identity. Updating replaces its background audio components.",
                )}
            </p>
            <p>
                {t(
                    "macOS will ask again for microphone and app audio access. Your earlier choices cannot be carried over.",
                )}
            </p>
            <p>{t("macOS may ask you to allow LoopZ in Login Items.")}</p>
            {deviceWarning(snapshot) && (
                <p>
                    {t(
                        "Select your LoopZ devices again in apps such as Zoom or OBS after the update.",
                    )}
                </p>
            )}
            {view.dormantAny && (
                <p role="note">
                    {t(
                        "Other accounts on this Mac need to open LoopZ once to finish the update. LoopZ will not start at login for them until then.",
                    )}
                </p>
            )}
            <div className="lz-setting-row">
                <div>
                    <strong>{labelText(t("Start LoopZ at login."))}</strong>
                    {prepared && loginUnknown(snapshot) && (
                        <p>{t("We could not read your previous setting.")}</p>
                    )}
                </div>
                <Switch
                    checked={loginOn}
                    label={labelText(t("Start LoopZ at login."))}
                    disabled={pending || view.busy}
                    onChange={(next) =>
                        prepared
                            ? send(requests.loginChoice(next))
                            : setDraftLogin(next)
                    }
                />
            </div>
            {view.id === "sheet" && view.approvalRequired && (
                <>
                    <p role="status">
                        {t(
                            "Allow the LoopZ setup helper in System Settings, then continue.",
                        )}
                    </p>
                    <Button
                        size="sm"
                        onClick={() =>
                            transport({
                                version: 1,
                                operation: "audio-maintenance-settings",
                            }).catch(() => {})
                        }
                    >
                        {t("Open settings")}
                    </Button>
                </>
            )}
            {prepared && (
                <Consent
                    view={view}
                    send={send}
                    pending={pending || view.busy}
                    openPrivacy={openPrivacy}
                    onShowLogs={onShowLogs}
                />
            )}
            <Steps steps={view.steps} />
            <div className="lz-mig-actions lz-mig-footer">
                {prepared ? (
                    <>
                        <Button
                            variant="primary"
                            data-act="update"
                            data-mig-update=""
                            disabled={
                                pending ||
                                view.busy ||
                                !ready ||
                                !allowsRequest(
                                    snapshot,
                                    consentContinuation(snapshot),
                                )
                            }
                            onClick={() => send(consentContinuation(snapshot))}
                        >
                            {t("Update LoopZ")}
                        </Button>
                        <Button
                            data-act="cancel"
                            data-mig-cancel=""
                            disabled={
                                (view.busy &&
                                    snapshot.state !== "asking-consent") ||
                                (snapshot.state !== "asking-consent" &&
                                    !cancelAvailable(snapshot))
                            }
                            onClick={cancel}
                        >
                            {t(
                                snapshot.state === "asking-consent"
                                    ? "Cancel"
                                    : "Start over",
                            )}
                        </Button>
                    </>
                ) : (
                    <Button
                        variant="primary"
                        data-act="prepare"
                        disabled={pending}
                        onClick={() =>
                            send(requests.prepare(loginOn, view.accountFinish))
                        }
                    >
                        {t("Continue")}
                    </Button>
                )}
                <LinkButton onClick={onShowLogs}>{t("Show logs")}</LinkButton>
            </div>
        </>
    );
}

function Final({ view, send, pending, onShowLogs }) {
    const { id } = view;
    // The user's recorded choice, never a default: an explicit off stays off.
    const chosen = view.snapshot.loginChoice !== "off";
    // Recovery offers what native will accept: a prepared record (its saved data
    // could not be read at launch) can only be started over; an interrupted,
    // committed or account-pending update can only be recovered.
    const startOver = id === "recovery" && cancelAvailable(view.snapshot);
    // `id` is the control's stable identity (data-act): tests and tools resolve a control by
    // it, never by its translated label.
    const act = (id, label, message, primary = false) => (
        <Button
            variant={primary ? "primary" : undefined}
            data-act={id}
            disabled={
                pending ||
                message.some(
                    (request) => !allowsRequest(view.snapshot, request),
                )
            }
            onClick={() => send(...message)}
        >
            {labelText(t(label))}
        </Button>
    );
    const copy = {
        "other-account-active": () => (
            <p>
                {t("Sign out of {names} or quit LoopZ there, then try again.", {
                    names: view.names,
                })}
            </p>
        ),
        "consent-rolled-back": () =>
            view.rolledBack.map((kind) => (
                <p key={kind}>{t(kindCopy(kind).rolledBack)}</p>
            )),
        "activation-required": () => (
            <p>
                {t(
                    "Reload audio to finish. Sound from all apps pauses, and this can take several minutes.",
                )}
            </p>
        ),
        "audio-not-ready": () => (
            <>
                <p>
                    {t(
                        view.restartRequired
                            ? view.result.legacyServicesRestored === true &&
                              view.result.savedGraphPreserved === true
                                ? "Audio is still too slow to start. The previous version of LoopZ was put back and your mixes are safe. Restart your Mac, then open LoopZ to finish updating."
                                : "Audio is still too slow to start. Restart your Mac, then open LoopZ to finish updating."
                            : view.snapshot.interrupted
                              ? view.retryLimit
                                  ? "The last attempt did not finish."
                                  : "The last attempt did not finish. Try again in a few minutes."
                              : view.retryLimit
                                ? "Audio was too slow to start."
                                : view.result.code === "audio-not-ready" &&
                                    view.result.legacyServicesRestored ===
                                        true &&
                                    view.result.savedGraphPreserved === true &&
                                    view.result.audioDefaultsPreserved ===
                                        true &&
                                    !defaultsUncertain(view.snapshot)
                                  ? "Audio was too slow to start. Nothing was changed. Try again in a few minutes."
                                  : "Audio was too slow to start. Try again in a few minutes.",
                    )}
                </p>
                {view.restartRequired && view.restartCheckAvailable && (
                    <p>
                        {t(
                            "If you restarted your Mac, choose Check after restart.",
                        )}
                    </p>
                )}
                {view.retryLimit && !view.restartRequired && (
                    <p>
                        {t(
                            cancelAvailable(view.snapshot)
                                ? "The update stopped twice. Choose Start over or Show logs."
                                : "The update stopped twice. Show logs for help.",
                        )}
                    </p>
                )}
            </>
        ),
        "rolled-back": () => (
            <>
                <p>
                    {t(
                        view.snapshot.restoreCheckRequired
                            ? "Check the previous version to finish restoring it."
                            : view.restoreRequired
                              ? view.result.legacyServicesRestored === true
                                  ? "The previous version's files are back. Audio needs one more reload to finish restoring. Sound from all apps pauses, and this can take several minutes."
                                  : "Audio needs one more reload to finish restoring the previous version. Sound from all apps pauses, and this can take several minutes."
                              : view.retryLimit
                                ? "The previous version of LoopZ was put back. Your mixes were kept."
                                : "The previous version of LoopZ was put back. Your mixes were kept. You can try the update again.",
                    )}
                </p>
                <p role="status">
                    {t(rollbackReason(view.snapshot.failedAttempt?.cause))}
                </p>
                {view.retryLimit && !view.restoreRequired && (
                    <p>
                        {t(
                            cancelAvailable(view.snapshot)
                                ? "The update stopped twice. Choose Start over or Show logs."
                                : "The update stopped twice. Show logs for help.",
                        )}
                    </p>
                )}
            </>
        ),
        failed: () => <p>{failedText()}</p>,
    };
    const code =
        id === "final-notice"
            ? view.code
            : id === "recovery"
              ? startOver
                  ? "identity-recovery-unreadable"
                  : "identity-recovery-required"
              : id === "recovered"
                ? "identity-recovered"
                : id === "restored"
                  ? "identity-restored"
                  : id === "account-finish"
                    ? "account-finish-required"
                    : id;
    const actions = {
        "other-account-active": () =>
            act("try-again", "Try again", [requests.continue()], true),
        "consent-rolled-back": () =>
            act("try-again", "Try again", [requests.prepare(chosen)], true),
        "account-finish": () =>
            act("continue", "Continue", [requests.continue()], true),
        recovery: () =>
            view.uncertain ? (
                <>
                    {view.helperUnavailable ? (
                        <>
                            {act(
                                "check-unknown",
                                "Try again",
                                [requests.check()],
                                true,
                            )}
                            <Button
                                data-act="login-settings"
                                disabled={pending}
                                onClick={() =>
                                    transport({
                                        version: 1,
                                        operation: "login-settings",
                                    }).catch(() => {})
                                }
                            >
                                {t("Open Login Items & Extensions")}
                            </Button>
                        </>
                    ) : (
                        act(
                            "check-unknown",
                            "Check again",
                            [requests.check()],
                            true,
                        )
                    )}
                    {view.checkedIdle &&
                        act(
                            "restore-unknown",
                            "Restore and reload",
                            [requests.recover(true)],
                            false,
                        )}
                </>
            ) : startOver ? (
                act("cancel", "Start over", [requests.cancel()], true)
            ) : (
                <>
                    {act("recover", "Recover", [requests.recover()], true)}
                    {/* The editor contract refuses to cancel an interrupted update
                        (recovery-required), so Start over is offered disabled with
                        its reason instead of an enabled button that always fails. */}
                    <Button
                        data-act="cancel"
                        disabled
                        aria-describedby="lz-mig-start-over-reason"
                    >
                        {labelText(t("Start over"))}
                    </Button>
                </>
            ),
        recovered: () =>
            act("try-again", "Continue", [requests.prepare(chosen)], true),
        restored: () =>
            act("try-again", "Try again", [requests.prepare(chosen)], true),
        "audio-not-ready": () =>
            view.restartRequired
                ? view.restartCheckAvailable &&
                  act(
                      "check-restart",
                      "Check after restart",
                      [
                          view.restoreRequired
                              ? requests.recover(false, true)
                              : requests.continue(false, true),
                      ],
                      true,
                  )
                : !view.retryLimit
                  ? act(
                        "try-audio-again",
                        "Try again",
                        [
                            view.restoreRequired
                                ? requests.recover(false)
                                : requests.continue(false, true),
                        ],
                        true,
                    )
                  : cancelAvailable(view.snapshot) &&
                    act("cancel", "Start over", [requests.cancel()]),
        "rolled-back": () => (
            <>
                {view.snapshot.restoreCheckRequired
                    ? act(
                          "finish-restoring",
                          "Finish restoring",
                          [requests.recover(false)],
                          true,
                      )
                    : view.restoreRequired
                      ? act(
                            "restore-audio",
                            "Restore and reload",
                            [requests.recover(true)],
                            true,
                        )
                      : !view.retryLimit &&
                        act(
                            "retry-update",
                            "Retry and reload",
                            [requests.continue(true, true)],
                            true,
                        )}
                {cancelAvailable(view.snapshot) &&
                    act("cancel", "Start over", [requests.cancel()])}
            </>
        ),
        "activation-required": () =>
            act(
                "reload",
                "Reload audio",
                [
                    view.snapshot.pendingPhase === "prepared"
                        ? requests.continue(true)
                        : requests.recover(true),
                ],
                true,
            ),
        "committed-pending-proof": () =>
            act("continue", "Continue", [requests.continue()], true),
        failed: () => act("try-again", "Try again", [requests.prepare(chosen)]),
    };
    return (
        <>
            {(view.uncertain ? (
                <p>
                    {t(
                        view.helperUnavailable
                            ? "Allow LoopZ in System Settings > General > Login Items & Extensions, then try again."
                            : view.checkedIdle
                              ? "The check finished. You can choose Restore and reload. Sound from all apps pauses, and this can take several minutes."
                              : "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.",
                    )}
                </p>
            ) : (
                (copy[id]?.() ?? <p>{copyFor(code)}</p>)
            )) || null}
            {view.forwardOnly && (
                <p>
                    {t(
                        "The previous LoopZ Engine is missing, so there is no earlier version to return to. Your mixes are kept.",
                    )}
                </p>
            )}
            <Preserved paths={view.preserved} />
            <Steps steps={view.steps} />
            {id === "recovery" && !startOver && (
                <p className="lz-mig-hint" id="lz-mig-start-over-reason">
                    {t(
                        "Start over is unavailable while the update is interrupted.",
                    )}
                </p>
            )}
            <div className="lz-mig-actions lz-mig-footer">
                {actions[id]?.()}
            </div>
        </>
    );
}

export function MigrationPanel({ state, transport, refresh, onShowLogs }) {
    const view = migrationPanelView(state);
    const { send, cancel, pending, failed, stillWorking, errorCode, retry } =
        useMigrationActions(
            state.identityMigration,
            transport,
            refresh,
            !!view,
        );
    const heading = useRef(null);
    const errorRef = useRef(null);
    useEffect(() => {
        if (failed) errorRef.current?.scrollIntoView({ block: "nearest" });
    }, [failed]);
    // A quick answer from macOS must not flash this notice above the rows and
    // push them down: it appears only when native stays busy for a while.
    const screenId = view?.id;
    // Keyboard focus follows the screen: a click that replaces the screen would
    // otherwise leave focus on a removed button. When the panel closes, focus
    // returns to the workspace (see App) instead of the document body.
    useEffect(() => {
        if (!screenId) return undefined;
        const active = document.activeElement;
        // Only when focus is nowhere (body) or its element was removed with the
        // old screen; never take it from a control the user is on.
        if (!active || active === document.body || !active.isConnected)
            heading.current?.focus({ preventScroll: true });
        return undefined;
    }, [screenId]);
    if (!view) return null;
    const openPrivacy = (pane) =>
        transport({ version: 1, operation: "privacy", pane }).catch(() => {});
    // This intro belongs to the unprepared sheet. While the prepared sheet asks
    // macOS or works, it stays out so the rows below do not jump down and back.
    const sheet =
        ["sheet", "sheet-prepared"].includes(view.id) ||
        (view.id === "busy" &&
            ["preparing", "asking-consent"].includes(view.snapshot.state));
    return (
        <section
            className="lz-migration"
            aria-labelledby="lz-mig-title"
            data-screen={view.id}
            data-wait-reason={
                view.id === "audio-not-ready"
                    ? view.restartRequired && !view.restartCheckAvailable
                        ? "mac-restart"
                        : view.retryLimit
                          ? "retry-limit"
                          : undefined
                    : undefined
            }
        >
            <LoopZMark size={48} />
            <h2 id="lz-mig-title" ref={heading} tabIndex={-1}>
                {t("Finish updating LoopZ")}
            </h2>
            {view.id === "sheet" ||
            (view.id === "busy" &&
                ![
                    "asking-consent",
                    "migrating",
                    "retiring",
                    "rolling-back",
                ].includes(view.snapshot.state)) ? (
                <p>
                    {t(
                        view.accountFinish
                            ? "Finish the update for this account."
                            : "Finish updating LoopZ. Your audio keeps playing with the previous version until you do.",
                    )}
                </p>
            ) : null}
            {view.notices.map((code) => (
                <p key={code} role="status">
                    {copyFor(code)}
                </p>
            ))}
            {stillWorking && (
                <div role="status">
                    <p>
                        {t("LoopZ is still working. You can check the logs.")}
                    </p>
                    <LinkButton onClick={onShowLogs}>
                        {t("Show logs")}
                    </LinkButton>
                </div>
            )}
            {failed && errorCode !== recordMissingCode && (
                <div role="alert" ref={errorRef}>
                    <p>{failedText()}</p>
                    <Button
                        size="sm"
                        data-act="retry"
                        disabled={pending || view.busy}
                        onClick={retry}
                    >
                        {t("Retry")}
                    </Button>
                    <LinkButton onClick={onShowLogs}>
                        {t("Show logs")}
                    </LinkButton>
                </div>
            )}
            <DefaultsWarning view={view} />
            {errorCode === recordMissingCode ? (
                // Recover found no update record and changed nothing. No retry
                // button: the way out is to open LoopZ again.
                <>
                    <p>
                        {t("An update was interrupted. Recover to continue.")}
                    </p>
                    <p role="alert">
                        {t(
                            "LoopZ could not find the record of the interrupted update. Quit LoopZ and open it again to continue.",
                        )}
                    </p>
                    <LinkButton onClick={onShowLogs}>
                        {t("Show logs")}
                    </LinkButton>
                </>
            ) : view.busy && !sheet ? (
                <div
                    className="lz-mig-progress"
                    role="status"
                    aria-live="polite"
                    data-phase={view.snapshot.progress?.phase}
                >
                    <p>{t(progressText(view.snapshot))}</p>
                    <Steps steps={view.steps} />
                    <LinkButton onClick={onShowLogs}>
                        {t("Show logs")}
                    </LinkButton>
                </div>
            ) : sheet ? (
                <Sheet
                    view={view}
                    send={send}
                    cancel={cancel}
                    pending={pending}
                    openPrivacy={openPrivacy}
                    onShowLogs={onShowLogs}
                    transport={transport}
                />
            ) : (
                <>
                    <Final
                        view={view}
                        send={send}
                        pending={pending}
                        onShowLogs={onShowLogs}
                    />
                    <LinkButton onClick={onShowLogs}>
                        {t("Show logs")}
                    </LinkButton>
                </>
            )}
        </section>
    );
}

function SharedLegacyNotice({ view, transport, nested = false }) {
    const [dismissed, setDismissed] = useState(false);
    if (dismissed) return null;
    const Notice = nested ? Banner : MigrationBanner;
    return (
        <Notice
            {...(nested ? {} : { view })}
            data-screen={nested ? undefined : view.id}
            heading={t("LoopZ is updated.")}
            footer={
                <div className="lz-mig-actions">
                    <Button
                        size="sm"
                        onClick={() =>
                            transport({
                                version: 1,
                                operation: "login-settings",
                            }).catch(() => {})
                        }
                    >
                        {t("Open Login Items & Extensions")}
                    </Button>
                    <Button
                        size="sm"
                        variant="primary"
                        data-act={nested ? undefined : "done"}
                        onClick={() => setDismissed(true)}
                    >
                        {t("Done")}
                    </Button>
                </div>
            }
        >
            <p>
                {t(
                    "An old LoopZ item may still be listed in System Settings > General > Login Items & Extensions. You can turn it off.",
                )}
            </p>
        </Notice>
    );
}

// Non-blocking screens: success, Login Items approval and retirement notices.
export function MigrationBanners({ state, transport, refresh, onShowLogs }) {
    const view = migrationBannerView(state);
    const { send, pending, failed, stillWorking, retry } = useMigrationActions(
        state.identityMigration,
        transport,
        refresh,
        !!view,
    );
    const [dismissed, setDismissed] = useState(false);
    useEffect(() => {
        if (!["success", "legacy-items-remain"].includes(view?.id))
            setDismissed(false);
    }, [view?.id]);
    if (!view) return null;
    const logs = <LinkButton onClick={onShowLogs}>{t("Show logs")}</LinkButton>;
    const common = { "data-screen": view.id };
    if (view.id === "legacy-items-remain")
        return <SharedLegacyNotice view={view} transport={transport} />;
    if (view.id === "success") {
        if (dismissed) return null;
        return (
            <MigrationBanner
                view={view}
                {...common}
                heading={t("LoopZ is up to date.")}
                footer={
                    <div className="lz-mig-actions">
                        <Button
                            size="sm"
                            data-act="done"
                            onClick={() => setDismissed(true)}
                        >
                            {t("Done")}
                        </Button>
                        {logs}
                    </div>
                }
            >
                <MigrationNotes view={view} />
            </MigrationBanner>
        );
    }
    if (view.id === "login-approval")
        return (
            <MigrationBanner
                view={view}
                {...common}
                heading={t("Allow LoopZ in Login Items to start it at login.")}
                footer={
                    <div className="lz-mig-actions">
                        <Button
                            size="sm"
                            onClick={() =>
                                transport({
                                    version: 1,
                                    operation: "login-settings",
                                }).catch(() => {})
                            }
                        >
                            {t("Open Login Items & Extensions")}
                        </Button>
                        <Button
                            size="sm"
                            variant="primary"
                            data-act="continue"
                            disabled={pending}
                            onClick={() => send(requests.continue())}
                        >
                            {t("Continue")}
                        </Button>
                        <Button
                            size="sm"
                            data-act="keep-off"
                            disabled={pending}
                            onClick={() =>
                                send(
                                    requests.loginChoice(false),
                                    requests.continue(),
                                )
                            }
                        >
                            {t("Keep it off")}
                        </Button>
                        {logs}
                    </div>
                }
            >
                {stillWorking && (
                    <p role="status">
                        {t("LoopZ is still working. You can check the logs.")}
                    </p>
                )}
                {failed && (
                    <div role="alert">
                        <p>{failedText()}</p>
                        <Button
                            size="sm"
                            data-act="retry"
                            disabled={pending || busySnapshot(view.snapshot)}
                            onClick={retry}
                        >
                            {t("Retry")}
                        </Button>
                        {logs}
                    </div>
                )}
                <MigrationNotes view={view} />
            </MigrationBanner>
        );
    const code =
        view.id === "login-unavailable"
            ? "login-item-unavailable"
            : (view.notices[0] ?? "legacy-helper-retirement-pending");
    return (
        <MigrationBanner
            view={view}
            {...common}
            heading={
                view.id === "retirement-pending" &&
                ["committed", "committed-pending-proof"].includes(
                    view.snapshot.pendingPhase,
                ) &&
                view.result.code !== "target-login-unavailable"
                    ? t(
                          "LoopZ could not finish setup. Try again or show the logs.",
                      )
                    : copyFor(
                          view.result.code === "target-login-unavailable"
                              ? view.result.code
                              : code,
                      )
            }
            footer={
                <div className="lz-mig-actions">
                    {view.id === "retirement-pending" &&
                        ["committed", "committed-pending-proof"].includes(
                            view.snapshot.pendingPhase,
                        ) && (
                            <>
                                <Button
                                    size="sm"
                                    data-act="continue"
                                    disabled={pending}
                                    onClick={() => send(requests.continue())}
                                >
                                    {t("Retry")}
                                </Button>
                                {view.result.code ===
                                    "target-login-unavailable" && (
                                    <Button
                                        size="sm"
                                        data-act="keep-off"
                                        disabled={pending}
                                        onClick={() =>
                                            send(
                                                requests.loginChoice(false),
                                                requests.continue(),
                                            )
                                        }
                                    >
                                        {t("Keep it off")}
                                    </Button>
                                )}
                            </>
                        )}
                    {logs}
                </div>
            }
        >
            <MigrationNotes view={view} skip={code} />
        </MigrationBanner>
    );
}

// `skip` is the notice already used as the banner heading: say it once.
function DefaultsWarning({ view }) {
    return defaultsUncertain(view.snapshot) ? (
        <p role="note" data-defaults-warning="">
            {t(
                "Your Mac's default sound devices may have changed; check Sound settings.",
            )}
        </p>
    ) : null;
}
function MigrationBanner({ view, children, ...props }) {
    return (
        <Banner {...props}>
            {children}
            <DefaultsWarning view={view} />
        </Banner>
    );
}
function MigrationNotes({ view, skip }) {
    return (
        <>
            {view.id === "success" &&
                view.result.consentRepromptExpected === true && (
                    <p>
                        {t(
                            "macOS will ask again for microphone and app audio access. Your earlier choices cannot be carried over.",
                        )}
                    </p>
                )}
            {view.forwardOnly && (
                <p>
                    {t(
                        "The previous LoopZ Engine is missing, so there is no earlier version to return to. Your mixes are kept.",
                    )}
                </p>
            )}
            <Preserved paths={view.preserved} />
            {view.dormantAny && (
                <p>
                    {t(
                        "Other accounts on this Mac need to open LoopZ once to finish the update. LoopZ will not start at login for them until then.",
                    )}
                </p>
            )}
            {view.notices
                .filter(
                    (code) =>
                        code !== "login-item-unavailable" && code !== skip,
                )
                .map((code) => (
                    <p key={code}>{copyFor(code)}</p>
                ))}
        </>
    );
}
