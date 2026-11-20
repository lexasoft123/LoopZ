import React, { useEffect, useRef, useState } from "react";
import { Button, LinkButton } from "@singz/ui";
import { installationComponents } from "./installation.js";
import { blocksMaintenance } from "./migration.js";
import { t } from "./i18n.js";

// Records what the UI did with a click, including no-ops that never reach the
// native side, so a silent button can be diagnosed from App logs.
function note(transport, level, message) {
    try {
        Promise.resolve(
            transport?.({
                version: 1,
                operation: "logs.note",
                level,
                message: message.slice(0, 900),
            }),
        ).catch(() => {});
    } catch {
        /* logging never affects the action */
    }
}
const brief = (result) =>
    [
        "ok",
        "code",
        "detail",
        "stage",
        "componentsReplaced",
        "activationRequired",
    ]
        .filter((key) => result?.[key] !== undefined)
        .map((key) => `${key}=${result[key]}`)
        .join(" ") || "no reply";

export function AudioSetup({ state, transport, refresh, onShowLogs }) {
    const [phase, setPhase] = useState("checking");
    const [helperUnavailable, setHelperUnavailable] = useState(false);
    const [busy, setBusy] = useState(false);
    const [detail, setDetail] = useState("");
    const [diagnostic, setDiagnostic] = useState("");
    const [approvalRequired, setApprovalRequired] = useState(false);
    const [pendingActivation, setPendingActivation] = useState(false);
    const [retainedForActivation, setRetainedForActivation] = useState(false);
    const waiter = useRef(0);
    const mounted = useRef(true);
    const unavailableReason =
        state.installation?.maintenanceAvailable === false
            ? state.installation?.maintenanceUnavailableReason || "unknown"
            : "";
    const reportedReason = useRef("");
    useEffect(() => {
        if (unavailableReason === reportedReason.current) return;
        reportedReason.current = unavailableReason;
        if (unavailableReason)
            note(
                transport,
                "warn",
                `Audio maintenance buttons are disabled: ${unavailableReason}`,
            );
    }, [unavailableReason, transport]);
    useEffect(() => {
        mounted.current = true;
        return () => {
            mounted.current = false;
            waiter.current += 1;
        };
    }, []);
    useEffect(() => {
        if (!busy) return;
        let active = true;
        let timer;
        const poll = async () => {
            try {
                const status = await transport({
                    version: 1,
                    operation: "audio-setup",
                    action: "status",
                });
                if (active)
                    setPhase(
                        status?.maintenancePhase === "maintaining"
                            ? "maintaining"
                            : "checking",
                    );
            } catch {
                /* The operation reply supplies the final error. */
            }
            if (active) timer = setTimeout(poll, 300);
        };
        timer = setTimeout(poll, 300);
        return () => {
            active = false;
            clearTimeout(timer);
        };
    }, [busy, transport]);
    const components = installationComponents(state);
    // With identity migration on, Repair and Update on a legacy install are the
    // migration itself and must go through its screen, never this path.
    if (blocksMaintenance(state))
        return (
            <div className="lz-setting-row lz-setting-row-stacked">
                <div>
                    <strong>{t("Audio components")}</strong>
                    <p>
                        {t(
                            "Finish updating LoopZ. Your audio keeps playing with the previous version until you do.",
                        )}
                    </p>
                </div>
            </div>
        );
    if (!components.length || state.installation?.checked !== true) return null;
    const fresh = components.every(
        (component) => component.status === "missing",
    );
    const update = state.installation?.updateAvailable === true;
    const needsActivation =
        (pendingActivation ||
            state.installation?.activationRequired === true) &&
        components.every((component) => component.status === "installed");
    const action = needsActivation
        ? "activate"
        : fresh
          ? "install"
          : update
            ? "update"
            : "repair";
    const retainedActivation =
        retainedForActivation ||
        (needsActivation && state.installation?.updateAvailable === true);
    const available = state.installation?.maintenanceAvailable !== false;
    const labels = {
        install: "Install audio components",
        update: "Update audio components",
        repair: "Repair audio",
        activate: "Finish audio setup",
    };
    // After macOS asks for Login Items approval, watch the helper registration
    // and continue the same action once it is enabled (SMAppService status 1).
    const continueAfterApproval = async (choice) => {
        const ticket = ++waiter.current;
        for (let i = 0; i < 150; i++) {
            await new Promise((resolve) => setTimeout(resolve, 2000));
            if (!mounted.current || waiter.current !== ticket) return;
            let status;
            try {
                status = await transport({
                    version: 1,
                    operation: "audio-setup",
                    action: "status",
                });
            } catch {
                continue;
            }
            if (status?.registrationStatus === 1) {
                setApprovalRequired(false);
                await maintain(choice);
                return;
            }
        }
    };
    const maintain = async (choice) => {
        if (busy) {
            note(
                transport,
                "warn",
                `${choice} clicked, skipped because audio maintenance is already running in this window`,
            );
            return;
        }
        note(transport, "info", `${choice} clicked; sending the request`);
        waiter.current += 1;
        setPhase("checking");
        setHelperUnavailable(false);
        setApprovalRequired(false);
        setBusy(true);
        setDetail("");
        setDiagnostic("");
        try {
            const result = await transport({
                version: 1,
                operation: "audio-setup",
                action: choice,
            });
            setDiagnostic(result?.diagnostic || "");
            note(
                transport,
                result?.ok ? "info" : "warn",
                `${choice} reply received by the UI: ${brief(result)}`,
            );
            const approval = result?.code === "approval-required";
            setHelperUnavailable(result?.code === "helper-unavailable");
            setApprovalRequired(approval);
            if (approval && mounted.current) void continueAfterApproval(choice);
            if (!result?.ok)
                throw Error(
                    result?.code === "helper-unavailable"
                        ? t(
                              "The audio setup helper could not start. Open Login Items & Extensions, turn LoopZ off and on, then retry.",
                          )
                        : result?.detail ||
                              t("Audio maintenance could not finish."),
                );
            if (
                result.componentsReplaced === false &&
                !result.activationRequired
            )
                throw Error(
                    "The audio components were not replaced. Choose Repair audio to try again.",
                );
            setPendingActivation(result.activationRequired === true);
            setRetainedForActivation(
                result.activationRequired === true &&
                    result.componentsReplaced === false,
            );
            setDetail(
                result.activationRequired
                    ? ""
                    : t(
                          result.migrationPending
                              ? "LoopZ keeps using the current audio engine for this setup. You do not need to do anything."
                              : "Audio components verified. Reconnecting your saved mixes…",
                      ),
            );
            if (result.componentsReplaced !== false)
                await transport({ version: 1, operation: "retry-session" });
            await refresh();
        } catch (error) {
            note(
                transport,
                "error",
                `${choice} ended with an error shown in Settings: ${error.message}`,
            );
            setDetail(t(error.message));
        } finally {
            setBusy(false);
        }
    };
    // Keep reason codes/messages in sync with installation_setup.mm.
    const unavailableMessages = {
        "wrong-location":
            "Move LoopZ to Applications to maintain audio components.",
        "missing-helper":
            "This copy of LoopZ is missing its setup helper. Download the full LoopZ release and replace this copy.",
        "missing-payload":
            "This copy of LoopZ is incomplete. Download the full LoopZ release and replace this copy.",
        "separate-driver":
            "This separate routing driver layout cannot be maintained in-app. Contact support before changing audio components.",
    };
    const waiting = state.snapshot?.restoration?.phase === "waiting-for-driver";
    return (
        <div className="lz-setting-row lz-setting-row-stacked">
            <div>
                <strong>
                    {t(fresh ? "Set up audio" : "Audio components")}
                </strong>
                <p>
                    {t(
                        needsActivation
                            ? retainedActivation
                                ? "The audio update still needs activation. Choose Finish audio setup to complete it. Sound in other apps pauses briefly, then your saved mixes and audio selections are restored."
                                : "Audio components are installed. Choose Finish audio setup to activate the driver. Sound in other apps pauses briefly, then your saved mixes and audio selections are restored."
                            : fresh
                              ? "Install the driver and background service once. Allow LoopZ in System Settings → General → Login Items & Extensions if asked. macOS may request a password."
                              : "Maintenance briefly stops LoopZ routing, then restores your saved mixes. Close apps using LoopZ audio before continuing. Allow LoopZ in System Settings → General → Login Items & Extensions if asked. macOS may request a password.",
                    )}
                </p>
                {!available && (
                    <p>
                        {t(
                            unavailableMessages[
                                state.installation?.maintenanceUnavailableReason
                            ] ||
                                "This copy of LoopZ is incomplete. Download the full LoopZ release and replace this copy.",
                        )}
                    </p>
                )}
                {state.installation?.migrationPending &&
                    !detail &&
                    !needsActivation && (
                        <p role="status">
                            {t(
                                "LoopZ keeps using the current audio engine for this setup. You do not need to do anything.",
                            )}
                        </p>
                    )}
                {detail && <p role="status">{detail}</p>}
                {onShowLogs &&
                    (busy ||
                        detail ||
                        diagnostic ||
                        approvalRequired ||
                        helperUnavailable ||
                        needsActivation ||
                        update ||
                        fresh) && (
                        <p>
                            <LinkButton onClick={onShowLogs}>
                                {t("Show logs")}
                            </LinkButton>
                        </p>
                    )}
                {(diagnostic || state.installation?.migrationPending) && (
                    <details>
                        <summary>{t("Audio setup details")}</summary>
                        {state.installation?.migrationPending && (
                            <p>
                                {t(
                                    "Application capture keeps the current Engine location until migration can preserve its macOS permissions.",
                                )}
                            </p>
                        )}
                        {diagnostic && (
                            <pre
                                style={{
                                    whiteSpace: "pre-wrap",
                                    overflowWrap: "anywhere",
                                }}
                            >
                                {diagnostic}
                            </pre>
                        )}
                    </details>
                )}
            </div>
            <div className="lz-setting-actions">
                {waiting && !needsActivation && (
                    <Button
                        disabled={busy}
                        onClick={async () => {
                            await transport({
                                version: 1,
                                operation: "retry-session",
                            });
                            await refresh();
                        }}
                    >
                        {t("Retry audio connection")}
                    </Button>
                )}
                {(approvalRequired || helperUnavailable) && (
                    <Button
                        onClick={() =>
                            transport({
                                version: 1,
                                operation: "audio-maintenance-settings",
                            })
                        }
                    >
                        {t("Open audio approval settings")}
                    </Button>
                )}
                <Button
                    disabled={busy || !available}
                    onClick={() => maintain(action)}
                >
                    {t(
                        busy
                            ? phase === "maintaining"
                                ? "Maintaining audio components…"
                                : "Checking audio setup helper…"
                            : labels[action],
                    )}
                </Button>
                {update && (
                    <Button
                        disabled={busy || !available}
                        onClick={() => maintain("repair")}
                    >
                        {t("Repair audio")}
                    </Button>
                )}
            </div>
        </div>
    );
}
