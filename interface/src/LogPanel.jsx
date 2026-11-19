import React, {
    memo,
    useCallback,
    useEffect,
    useReducer,
    useRef,
    useState,
} from "react";
import { Button } from "@singz/ui";
import { getLocale, t } from "./i18n.js";
import {
    MAX_ROWS,
    formatLogEntries,
    rowPrefix,
    initialLogState,
    logReducer,
    visibleRows,
} from "./log-model.js";

function clock(time) {
    if (!Number.isFinite(time)) return "";
    const d = new Date(time);
    const two = (value) => String(value).padStart(2, "0");
    return `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
}

function sessionLabel(session) {
    const when = new Date(session.startedAt).toLocaleString(
        getLocale() === "zh-CN" ? "zh-CN" : getLocale(),
        { dateStyle: "medium", timeStyle: "short" },
    );
    const kb = Math.max(1, Math.round(session.bytes / 1024));
    return `${when} · ${kb >= 1024 ? `${(kb / 1024).toFixed(1)} MB` : `${kb} KB`}`;
}

// Memoized: appended lines add one row each instead of re-rendering thousands.
const LogRow = memo(function LogRow({ entry }) {
    return (
        <div
            className={`lz-log-line ${entry.level}`}
            data-level={entry.level}
            title={rowPrefix(entry)}
        >
            <span className="lz-log-time">{clock(entry.t)}</span>
            <span className="lz-log-src">{entry.source}</span>
            <span className="lz-log-msg">{entry.line}</span>
        </div>
    );
});

// Presentational part: everything shown is derived from `rows` and the labels
// below, so what the Copy button copies is exactly what is on screen.
export function LogView({
    rows,
    sessions,
    shown,
    loading,
    pastError,
    pastTotal,
    copied,
    savedTo,
    saveError,
    onSelect,
    onCopy,
    onSave,
    onClose,
    bodyRef,
    onScroll,
}) {
    return (
        <div className="lz-log-panel">
            <div className="lz-log-head">
                {sessions.length > 0 && (
                    <select
                        className="lz-log-session"
                        aria-label={t("Which launch")}
                        value={shown}
                        onChange={(event) => onSelect(event.target.value)}
                    >
                        <option value="">{t("This launch (live)")}</option>
                        {sessions.map((session) => (
                            <option key={session.name} value={session.name}>
                                {sessionLabel(session)}
                            </option>
                        ))}
                    </select>
                )}
                <span className="lz-log-count" role="status">
                    {shown && pastTotal > rows.length
                        ? t("Showing the last {shown} of {total} lines", {
                              shown: rows.length,
                              total: pastTotal,
                          })
                        : t("{n} lines", { n: rows.length })}
                </span>
                <div className="lz-log-actions">
                    <Button
                        size="sm"
                        onClick={onCopy}
                        title={t(
                            "Copies every row shown, each with its full UTC time and level as saved in the log file. Hover a row to see them.",
                        )}
                    >
                        {t(copied ? "Copied" : "Copy all")}
                    </Button>
                    <Button size="sm" onClick={onSave}>
                        {t("Save to file…")}
                    </Button>
                    <Button size="sm" onClick={onClose}>
                        {t("Close")}
                    </Button>
                </div>
            </div>
            <div
                className="lz-log-body"
                ref={bodyRef}
                onScroll={onScroll}
                role="log"
                aria-label={t("App logs")}
                tabIndex={0}
            >
                {rows.length === 0 && (
                    <div className="lz-log-empty">
                        {pastError
                            ? t(pastError)
                            : shown || loading
                              ? t("Loading…")
                              : t("Nothing has been logged yet.")}
                    </div>
                )}
                {rows.map((entry, index) => (
                    <LogRow
                        key={`${shown}:${entry.n || index}`}
                        entry={entry}
                    />
                ))}
            </div>
            {savedTo && (
                <p className="lz-log-saved" role="status">
                    {t("Saved to {path}", { path: savedTo })}
                </p>
            )}
            {saveError && (
                <p className="lz-log-saved lz-log-error" role="alert">
                    {t(saveError)}
                </p>
            )}
        </div>
    );
}

// Copy through the async clipboard when WebKit allows it; the custom-scheme
// page may not be a secure context, so fall back to a selected textarea.
export async function copyText(value) {
    try {
        if (navigator.clipboard?.writeText) {
            await navigator.clipboard.writeText(value);
            return true;
        }
    } catch {
        /* fall through */
    }
    const area = document.createElement("textarea");
    area.value = value;
    area.setAttribute("readonly", "");
    area.style.cssText = "position:fixed;opacity:0;pointer-events:none";
    document.body.appendChild(area);
    area.select();
    let ok = false;
    try {
        ok = document.execCommand("copy");
    } catch {
        ok = false;
    }
    area.remove();
    return ok;
}

export function LogPanel({ transport, onClose }) {
    const [state, dispatch] = useReducer(logReducer, initialLogState);
    const [copied, setCopied] = useState(false);
    const [savedTo, setSavedTo] = useState("");
    const [saveError, setSaveError] = useState("");
    const bodyRef = useRef(null);
    const stick = useRef(true);
    const alive = useRef(true);
    const shownRef = useRef("");
    const rows = visibleRows(state);
    shownRef.current = state.shown;

    const fetchLive = useCallback(async () => {
        try {
            const reply = await transport({
                version: 1,
                operation: "logs.get",
            });
            if (alive.current && reply?.ok)
                dispatch({
                    type: "snapshot",
                    entries: reply.entries || [],
                    last: reply.last,
                });
        } catch {
            /* the panel simply stays empty */
        }
    }, [transport]);

    useEffect(() => {
        alive.current = true;
        // Subscribe before reading so no line falls between the read and the
        // first push; entries are de-duplicated by their sequence number.
        const onLines = (event) => {
            if (window.__loopzNativeVisible === false) return;
            dispatch({ type: "push", entries: event.detail || [] });
        };
        window.addEventListener("loopz-log", onLines);
        void fetchLive();
        void transport({ version: 1, operation: "logs.sessions" })
            .then((reply) => {
                if (alive.current && reply?.ok)
                    dispatch({ type: "sessions", sessions: reply.sessions });
            })
            .catch(() => {});
        return () => {
            alive.current = false;
            window.removeEventListener("loopz-log", onLines);
            void transport({ version: 1, operation: "logs.unwatch" }).catch(
                () => {},
            );
        };
    }, [transport, fetchLive]);

    useEffect(() => {
        if (state.needsRefetch) void fetchLive();
    }, [state.needsRefetch, fetchLive]);

    const select = useCallback(
        (name) => {
            stick.current = true;
            dispatch({ type: "select", name });
            setSavedTo("");
            setSaveError("");
            if (!name) return;
            void transport({ version: 1, operation: "logs.read", name })
                .then((reply) => {
                    if (!alive.current) return;
                    dispatch({
                        type: "loaded",
                        name,
                        ...(reply?.ok
                            ? { text: reply.text }
                            : {
                                  error: "That launch's log is no longer kept.",
                              }),
                    });
                })
                .catch(() =>
                    dispatch({
                        type: "loaded",
                        name,
                        error: "That launch's log is no longer kept.",
                    }),
                );
        },
        [transport],
    );

    // Follow new lines unless the reader scrolled up.
    useEffect(() => {
        const body = bodyRef.current;
        if (body && stick.current) body.scrollTop = body.scrollHeight;
    }, [rows]);
    const onScroll = useCallback(() => {
        const body = bodyRef.current;
        if (body)
            stick.current =
                body.scrollHeight - body.scrollTop - body.clientHeight < 40;
    }, []);

    const copy = useCallback(async () => {
        const ok = await copyText(formatLogEntries(rows));
        if (ok && alive.current) {
            setCopied(true);
            setTimeout(() => alive.current && setCopied(false), 2000);
        }
    }, [rows]);

    const save = useCallback(async () => {
        setSavedTo("");
        setSaveError("");
        try {
            const reply = await transport({
                version: 1,
                operation: "logs.save",
                ...(shownRef.current ? { session: shownRef.current } : {}),
            });
            if (!alive.current) return;
            if (reply?.ok) setSavedTo(reply.path || "");
            else if (reply?.code !== "cancelled")
                setSaveError("The log could not be saved.");
        } catch {
            if (alive.current) setSaveError("The log could not be saved.");
        }
    }, [transport]);

    return (
        <LogView
            rows={rows}
            sessions={state.sessions}
            shown={state.shown}
            loading={state.loading}
            pastError={state.pastError}
            pastTotal={state.pastTotal}
            copied={copied}
            savedTo={savedTo}
            saveError={saveError}
            onSelect={select}
            onCopy={copy}
            onSave={save}
            onClose={onClose}
            bodyRef={bodyRef}
            onScroll={onScroll}
        />
    );
}

export { MAX_ROWS };
