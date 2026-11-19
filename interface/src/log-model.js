// State model for the App logs panel. Pure functions so the rules that matter
// (tail cap, no rows under another launch's name, gap detection) are testable
// without a DOM. Entries mirror the native log lines: `ISO [level] source: msg`.

export const MAX_ROWS = 4000;

export function normalizeEntry(raw) {
    const t = Number(raw?.t);
    return {
        n: Number.isFinite(Number(raw?.n)) ? Number(raw.n) : 0,
        t: Number.isFinite(t) ? t : NaN,
        level: ["info", "warn", "error"].includes(raw?.level)
            ? raw.level
            : "info",
        source: String(raw?.source ?? ""),
        line: String(raw?.line ?? ""),
    };
}

// "ISO-UTC [level]": shown in full as each row's tooltip and the start of every
// copied line, so what is copied can always be read off the screen.
export function rowPrefix(entry) {
    const when = Number.isFinite(entry.t)
        ? new Date(entry.t).toISOString()
        : "";
    return `${when} [${entry.level}]`;
}

// Copy contract: exactly the text the native launch file holds for these rows,
// `ISO-UTC [level] source: message`, one line per row shown.
export function formatLogEntries(entries) {
    return entries
        .map((entry) => `${rowPrefix(entry)} ${entry.source}: ${entry.line}`)
        .join("\n");
}

// A kept launch file back into rows; lines that do not parse stay visible.
export function parseSession(text) {
    const rows = [];
    for (const raw of String(text ?? "").split("\n")) {
        const match = /^(\S+) \[(info|warn|error)\] ([^:]+): (.*)$/.exec(raw);
        if (match)
            rows.push({
                n: 0,
                t: Date.parse(match[1]),
                level: match[2],
                source: match[3],
                line: match[4],
            });
        else if (raw.trim())
            rows.push({ n: 0, t: NaN, level: "info", source: "", line: raw });
    }
    return rows;
}

const tail = (rows) =>
    rows.length > MAX_ROWS ? rows.slice(rows.length - MAX_ROWS) : rows;

export const initialLogState = {
    live: [],
    last: 0,
    loaded: false,
    needsRefetch: false,
    sessions: [],
    shown: "",
    past: null,
    pastTotal: 0,
    loading: false,
    pastError: "",
};

export function logReducer(state, action) {
    switch (action.type) {
        case "snapshot": {
            const live = tail(action.entries.map(normalizeEntry));
            return {
                ...state,
                live,
                last: Number(action.last) || (live.at(-1)?.n ?? 0),
                loaded: true,
                needsRefetch: false,
            };
        }
        case "push": {
            const fresh = action.entries
                .map(normalizeEntry)
                .filter((entry) => entry.n > state.last);
            if (!fresh.length) return state;
            return {
                ...state,
                live: tail([...state.live, ...fresh]),
                last: fresh.at(-1).n,
                // A hole means native dropped lines under load: re-read.
                needsRefetch: state.needsRefetch || fresh[0].n > state.last + 1,
            };
        }
        case "sessions":
            return {
                ...state,
                sessions: action.sessions.filter((item) => !item.current),
            };
        case "select":
            // Never the rows of one launch under another's name: clear first.
            return {
                ...state,
                shown: action.name,
                past: action.name ? [] : null,
                pastTotal: 0,
                loading: Boolean(action.name),
                pastError: "",
            };
        case "loaded": {
            if (action.name !== state.shown) return state; // stale reply
            if (action.error)
                return {
                    ...state,
                    past: [],
                    pastTotal: 0,
                    loading: false,
                    pastError: action.error,
                };
            const all = parseSession(action.text);
            return {
                ...state,
                past: tail(all),
                pastTotal: all.length,
                loading: false,
                pastError: "",
            };
        }
        default:
            return state;
    }
}

export function visibleRows(state) {
    return state.shown ? (state.past ?? []) : state.live;
}
