import React, { useEffect, useRef, useState } from "react";
import { Banner, Button, LinkButton } from "@singz/ui";
import { LoopZMark } from "./components/LoopZMark.jsx";
import { Switch } from "./components/Switch.jsx";
import { t } from "./i18n.js";
import {
    consentLine,
    bannerScreens,
    consentSatisfied,
    copyFor,
    deviceWarning,
    failedText,
    kindCopy,
    labelText,
    logLine,
    loginUnknown,
    requests,
    migrationView,
    recordMissingCode,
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

// Sends exactly one bridge request per click. Nothing here reacts to a state
// change by sending another request: every state needs a new user choice.
function useMigrationActions(snapshot, transport, refresh, active) {
    const [pending, setPending] = useState(false);
    const [failed, setFailed] = useState(false);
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
    // A ref, not state: two clicks in one tick must still send one request.
    const inFlight = useRef(false);
    const cancelling = useRef(false);
    const send = async (...messages) => {
        if (inFlight.current) return;
        inFlight.current = true;
        setPending(true);
        setFailed(false);
        setErrorCode(null);
        try {
            for (const message of messages) {
                const reply = await transport(message);
                if (reply?.ok === false) {
                    setFailed(true);
                    setErrorCode(
                        reply.code === recordMissingCode ? reply.code : null,
                    );
                    note(
                        transport,
                        `identity migration request refused: code=${reply.code}`,
                    );
                    break;
                }
            }
        } catch {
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
        try {
            const reply = await transport(requests.cancel());
            if (reply?.ok === false) setFailed(true);
        } catch {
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
    }, [stateKey]);
    return { send, cancel, pending, failed, errorCode };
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

function Consent({ view, send, pending, openPrivacy }) {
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
    if (!view.consent.length) return null;
    return (
        <ul className="lz-mig-consent" ref={root}>
            {view.consent.map((row) => {
                const copy = kindCopy(row.kind);
                const done = row.group === "allowed";
                const headingId = `lz-mig-kind-${row.kind}`;
                const chip = labelText(t(consentLine(row)));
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
                            <p>{t(copy.allow)}</p>
                            {!done && (
                                <p className="lz-mig-hint">{t(copy.skip)}</p>
                            )}
                            <div className="lz-mig-actions">
                                {!done && (
                                    <Button
                                        size="sm"
                                        variant="primary"
                                        disabled={pending}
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
                                {row.group === "denied" && (
                                    <Button
                                        size="sm"
                                        aria-label={t(copy.privacyLabel)}
                                        onClick={() => openPrivacy(copy.pane)}
                                    >
                                        {t("Open Privacy settings")}
                                    </Button>
                                )}
                                {!done && !row.waived && (
                                    <LinkButton
                                        disabled={pending}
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
            {view.accountFinish && (
                <p>{t("Finish the update for this account.")}</p>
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
            <Consent
                view={view}
                send={send}
                pending={pending || view.busy}
                openPrivacy={openPrivacy}
            />
            <Steps steps={view.steps} />
            <div className="lz-mig-actions lz-mig-footer">
                {prepared ? (
                    <>
                        <Button
                            variant="primary"
                            data-mig-update=""
                            disabled={pending || view.busy || !ready}
                            onClick={() => send(requests.continue(false))}
                        >
                            {t("Update LoopZ")}
                        </Button>
                        <Button
                            data-mig-cancel=""
                            disabled={
                                view.busy && snapshot.state !== "asking-consent"
                            }
                            onClick={cancel}
                        >
                            {t("Cancel")}
                        </Button>
                    </>
                ) : (
                    <Button
                        variant="primary"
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

function Final({ view, send, pending }) {
    const { id } = view;
    // The user's recorded choice, never a default: an explicit off stays off.
    const chosen = view.snapshot.loginChoice !== "off";
    const act = (label, message, primary = false) => (
        <Button
            variant={primary ? "primary" : undefined}
            disabled={pending}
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
                    "Reload audio to finish. Sound from all apps pauses briefly.",
                )}
            </p>
        ),
        failed: () => <p>{failedText()}</p>,
    };
    const code =
        id === "final-notice"
            ? view.code
            : id === "recovery"
              ? "identity-recovery-required"
              : id === "recovered"
                ? "identity-recovered"
                : id === "account-finish"
                  ? "account-finish-required"
                  : id;
    const actions = {
        "other-account-active": () =>
            act("Try again", [requests.continue()], true),
        "consent-rolled-back": () =>
            act("Try again", [requests.prepare(chosen)], true),
        "account-finish": () =>
            view.idle
                ? act("Continue", [requests.prepare(chosen, true)], true)
                : act("Continue", [requests.continue()], true),
        recovery: () => act("Recover", [requests.recover()], true),
        recovered: () => act("Try again", [requests.prepare(chosen)]),
        "activation-required": () =>
            act(
                "Reload audio",
                [
                    view.recovery
                        ? requests.recover(true)
                        : requests.continue(true),
                ],
                true,
            ),
        "committed-pending-proof": () =>
            act("Continue", [requests.continue()], true),
        cancelled: () => act("Try again", [requests.prepare(chosen)], true),
        failed: () => act("Try again", [requests.prepare(chosen)]),
    };
    return (
        <>
            {(copy[id]?.() ?? <p>{copyFor(code)}</p>) || null}
            {view.forwardOnly && (
                <p>
                    {t(
                        "The previous LoopZ Engine is missing, so there is no earlier version to return to. Your mixes are kept.",
                    )}
                </p>
            )}
            <Preserved paths={view.preserved} />
            <Steps steps={view.steps} />
            <div className="lz-mig-actions lz-mig-footer">
                {actions[id]?.()}
            </div>
        </>
    );
}

export function MigrationPanel({ state, transport, refresh, onShowLogs }) {
    const view = migrationPanelView(state);
    const { send, cancel, pending, failed, errorCode } = useMigrationActions(
        state.identityMigration,
        transport,
        refresh,
        !!view,
    );
    const heading = useRef(null);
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
    const sheet = ["sheet", "sheet-prepared", "busy"].includes(view.id);
    return (
        <section
            className="lz-migration"
            aria-labelledby="lz-mig-title"
            data-screen={view.id}
        >
            <LoopZMark size={48} />
            <h2 id="lz-mig-title" ref={heading} tabIndex={-1}>
                {t("Finish updating LoopZ")}
            </h2>
            {view.id === "sheet" || view.id === "busy" ? (
                <p>
                    {t(
                        "Finish updating LoopZ. Your audio keeps playing with the previous version until you do.",
                    )}
                </p>
            ) : null}
            {view.notices.map((code) => (
                <p key={code} role="status">
                    {copyFor(code)}
                </p>
            ))}
            {failed && errorCode !== recordMissingCode && (
                <p role="alert">{failedText()}</p>
            )}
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
                    <Final view={view} send={send} pending={pending} />
                    <LinkButton onClick={onShowLogs}>
                        {t("Show logs")}
                    </LinkButton>
                </>
            )}
        </section>
    );
}

// Non-blocking screens: success, Login Items approval and retirement notices.
export function MigrationBanners({ state, transport, refresh, onShowLogs }) {
    const view = migrationBannerView(state);
    const { send, pending } = useMigrationActions(
        state.identityMigration,
        transport,
        refresh,
        !!view,
    );
    const [dismissed, setDismissed] = useState(false);
    useEffect(() => {
        if (view?.id !== "success") setDismissed(false);
    }, [view?.id]);
    if (!view) return null;
    const logs = <LinkButton onClick={onShowLogs}>{t("Show logs")}</LinkButton>;
    const common = { "data-screen": view.id };
    if (view.id === "success") {
        if (dismissed) return null;
        return (
            <Banner
                {...common}
                heading={t("LoopZ is up to date.")}
                footer={
                    <div className="lz-mig-actions">
                        <Button size="sm" onClick={() => setDismissed(true)}>
                            {t("Done")}
                        </Button>
                        {logs}
                    </div>
                }
            >
                <MigrationNotes view={view} />
            </Banner>
        );
    }
    if (view.id === "login-approval")
        return (
            <Banner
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
                            {t("Open Login Items")}
                        </Button>
                        <Button
                            size="sm"
                            variant="primary"
                            disabled={pending}
                            onClick={() => send(requests.continue())}
                        >
                            {t("Continue")}
                        </Button>
                        <Button
                            size="sm"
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
                <MigrationNotes view={view} />
            </Banner>
        );
    const code =
        view.id === "login-unavailable"
            ? "login-item-unavailable"
            : (view.notices[0] ?? "legacy-helper-retirement-pending");
    return (
        <Banner {...common} heading={copyFor(code)} footer={logs}>
            <MigrationNotes view={view} />
        </Banner>
    );
}

function MigrationNotes({ view }) {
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
                .filter((code) => code !== "login-item-unavailable")
                .map((code) => (
                    <p key={code}>{copyFor(code)}</p>
                ))}
        </>
    );
}
