import test from "node:test";
import assert from "node:assert/strict";
import { build } from "esbuild";
import { readFileSync } from "node:fs";
import { mkdtemp } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import {
    MAX_ROWS,
    formatLogEntries,
    initialLogState,
    logReducer,
    parseSession,
    rowPrefix,
    visibleRows,
} from "../src/log-model.js";

const row = (n, extra = {}) => ({
    n,
    t: 1763548953123 + n,
    level: "info",
    source: "app",
    line: `line ${n}`,
    ...extra,
});
const reduce = (...actions) => actions.reduce(logReducer, initialLogState);

test("the live view keeps only the last 4000 rows (snapshot and push)", () => {
    assert.equal(MAX_ROWS, 4000);
    const entries = Array.from({ length: 4005 }, (_, i) => row(i + 1));
    let state = reduce({ type: "snapshot", entries, last: 4005 });
    assert.equal(state.live.length, 4000);
    assert.equal(state.live[0].n, 6);
    state = logReducer(state, { type: "push", entries: [row(4006)] });
    assert.equal(state.live.length, 4000);
    assert.equal(state.live[0].n, 7);
    assert.equal(state.live.at(-1).n, 4006);
});

test("pushes are de-duplicated and a gap asks for a re-read", () => {
    let state = reduce({
        type: "snapshot",
        entries: [row(1), row(2)],
        last: 2,
    });
    state = logReducer(state, { type: "push", entries: [row(2), row(3)] });
    assert.deepEqual(
        state.live.map((r) => r.n),
        [1, 2, 3],
    );
    assert.equal(state.needsRefetch, false);
    state = logReducer(state, { type: "push", entries: [row(9)] });
    assert.equal(state.needsRefetch, true);
    state = logReducer(state, {
        type: "snapshot",
        entries: [row(1), row(9)],
        last: 9,
    });
    assert.equal(state.needsRefetch, false);
});

test("a launch switch never shows rows under another launch's name", () => {
    let state = reduce({ type: "snapshot", entries: [row(1)], last: 1 });
    state = logReducer(state, { type: "select", name: "app-A.log" });
    assert.deepEqual(visibleRows(state), []); // cleared before A loads
    state = logReducer(state, {
        type: "loaded",
        name: "app-A.log",
        text: "2025-11-19T10:42:33.123Z [warn] helper: from A",
    });
    assert.equal(visibleRows(state)[0].line, "from A");
    state = logReducer(state, { type: "select", name: "app-B.log" });
    assert.deepEqual(visibleRows(state), []); // A's rows gone at once
    // A late reply for A must not appear while B is selected.
    state = logReducer(state, {
        type: "loaded",
        name: "app-A.log",
        text: "2025-11-19T10:42:33.123Z [info] app: late A",
    });
    assert.deepEqual(visibleRows(state), []);
    state = logReducer(state, {
        type: "loaded",
        name: "app-B.log",
        text: "x raw",
    });
    assert.equal(visibleRows(state)[0].line, "x raw");
    state = logReducer(state, { type: "select", name: "" });
    assert.equal(visibleRows(state)[0].line, "line 1"); // live rows return
});

test("a past launch shows its tail; failures leave an explanation, not rows", () => {
    const text = Array.from(
        { length: 4100 },
        (_, i) => `2025-11-19T10:42:33.123Z [info] app: l${i}`,
    ).join("\n");
    let state = reduce(
        { type: "select", name: "app-A.log" },
        { type: "loaded", name: "app-A.log", text },
    );
    assert.equal(state.past.length, 4000);
    assert.equal(state.pastTotal, 4100);
    assert.equal(state.past[0].line, "l100");
    state = reduce(
        { type: "select", name: "app-A.log" },
        { type: "loaded", name: "app-A.log", error: "gone" },
    );
    assert.equal(state.pastError, "gone");
    assert.deepEqual(visibleRows(state), []);
});

test("copy text equals the native file format and round-trips", () => {
    const rows = [row(1), row(2, { level: "error", source: "helper" })];
    const text = formatLogEntries(rows);
    assert.equal(
        text.split("\n")[1],
        "2025-11-19T10:42:33.125Z [error] helper: line 2",
    );
    const parsed = parseSession(text);
    assert.deepEqual(
        parsed.map(({ level, source, line }) => [level, source, line]),
        [
            ["info", "app", "line 1"],
            ["error", "helper", "line 2"],
        ],
    );
    assert.equal(formatLogEntries(parsed), text);
    assert.equal(parseSession("plain line")[0].line, "plain line");
});

const temporary = await mkdtemp(join(tmpdir(), "loopz-log-panel-"));
const output = join(temporary, "render.mjs");
await build({
    stdin: {
        contents: `import React from 'react'; import {renderToStaticMarkup} from 'react-dom/server'; import {LogView} from './src/LogPanel.jsx'; import {setLanguage} from './src/i18n.js'; export function render(props, language = 'en') { setLanguage(language); return renderToStaticMarkup(React.createElement(LogView, {sessions: [], shown: '', loading: false, pastError: '', pastTotal: 0, copied: false, savedTo: '', saveError: '', ...props})); }`,
        resolveDir: new URL("..", import.meta.url).pathname,
        loader: "jsx",
    },
    bundle: true,
    platform: "node",
    format: "esm",
    outfile: output,
    banner: {
        js: "import {createRequire} from 'node:module'; const require = createRequire(import.meta.url);",
    },
});
const { render } = await import(pathToFileURL(output));

test("rows render with level classes, source and message", () => {
    const html = render({
        rows: [
            row(1),
            row(2, {
                level: "warn",
                source: "maintenance",
                line: "skipped <b>",
            }),
            row(3, { level: "error", line: "code=helper-unavailable" }),
        ],
    });
    assert.equal((html.match(/lz-log-line/g) || []).length, 3);
    assert.match(html, /lz-log-line warn/);
    assert.match(html, /lz-log-line error/);
    assert.match(html, /skipped &lt;b&gt;/); // escaped, never markup
    assert.match(html, /3 lines/);
    assert.match(render({ rows: [] }), /Nothing has been logged yet\./);
});

test("copy equals the serialization of exactly the rows rendered, tooltips carry time and level", () => {
    const rows = [
        row(1, { source: "maintenance", line: "update requested" }),
        row(2, {
            level: "error",
            source: "helper",
            line: "code=helper-unavailable",
        }),
        row(3, { level: "warn", source: "engine", line: 'a: b [c] "q"' }),
    ];
    const html = render({ rows });
    const rendered = [
        ...html.matchAll(
            /<div class="lz-log-line (?:info|warn|error)" data-level="[a-z]+" title="([^"]+)">.*?<span class="lz-log-src">([^<]*)<\/span><span class="lz-log-msg">([^<]*)<\/span>/g,
        ),
    ].map(([, title, source, message]) => {
        const text = (value) =>
            value.replace(/&quot;/g, '"').replace(/&amp;/g, "&");
        return `${text(title)} ${text(source)}: ${text(message)}`;
    });
    assert.equal(rendered.length, rows.length);
    assert.equal(rendered.join("\n"), formatLogEntries(rows)); // copy == screen + tooltips
    assert.match(rendered[1], /^2025-11-19T10:42:33\.125Z \[error\] helper: /);
    assert.equal(rowPrefix(rows[0]), "2025-11-19T10:42:33.124Z [info]");
    assert.match(html, /title="Copies every row shown/);
    assert.match(render({ rows }, "ru"), /title="Копирует все показанные/);
});

test("the picker and tail note name the launch being shown", () => {
    const html = render({
        rows: [row(1)],
        shown: "app-A.log",
        pastTotal: 9000,
        sessions: [
            { name: "app-A.log", startedAt: 1763548953000, bytes: 4096 },
        ],
    });
    assert.match(html, /Showing the last 1 of 9000 lines/);
    assert.match(html, /<option value="app-A\.log" selected/);
    assert.match(render({ rows: [row(1)] }, "ru"), /Копировать всё/);
    assert.match(render({ rows: [row(1)] }, "zh-CN"), /全部复制/);
});

test("every string the panel uses is translated, and none is orphaned", () => {
    const copy = JSON.parse(
        readFileSync(new URL("../src/locales/copy.json", import.meta.url)),
    );
    const sources = [
        "LogPanel.jsx",
        "AudioSetup.jsx",
        "Dialogs.jsx",
        "App.jsx",
    ].map((f) => readFileSync(new URL(`../src/${f}`, import.meta.url), "utf8"));
    const keys = [
        "Logs",
        "Logs: what LoopZ, its audio engine and setup helper did",
        "App logs",
        "Open app logs",
        "Show logs",
        "Which launch",
        "This launch (live)",
        "{n} lines",
        "Showing the last {shown} of {total} lines",
        "Copy all",
        "Copied",
        "Save to file…",
        "Close",
        "Loading…",
        "Nothing has been logged yet.",
        "Saved to {path}",
        "The log could not be saved.",
        "That launch's log is no longer kept.",
        "Copies every row shown, each with its full UTC time and level as saved in the log file. Hover a row to see them.",
        "What LoopZ, its audio engine and setup helper did, in order. Open this to find out why something did not work.",
    ];
    for (const key of keys) {
        assert(copy[key], `missing translation: ${key}`);
        assert(
            sources.some((source) => source.includes(key.replace(/\\/g, ""))),
            `orphan key: ${key}`,
        );
    }
});

test("the titlebar Logs button is unconditional, next to Language, and opens the panel", () => {
    const app = readFileSync(
        new URL("../src/App.jsx", import.meta.url),
        "utf8",
    );
    const actions = app.indexOf('className="lz-title-actions"');
    const language = app.indexOf("<Language compact />", actions);
    const logs = app.indexOf('className="lz-logs-trigger"', actions);
    const update = app.indexOf('t("Download update")', actions);
    assert(
        actions > 0 && language > actions && logs > language && logs < update,
    );
    // No `cond && (` or ternary between Language and the button: it renders in
    // every window state (no devices, engine unreachable, setup views).
    assert(!/&&\s*\(|\?\s*\(/.test(app.slice(language, logs)));
    const block = app.slice(logs, app.indexOf("</Button>", logs));
    assert.match(block, /aria-label=\{t\("Open app logs"\)\}/);
    assert.match(block, /title=\{t\(/);
    assert.match(block, /open\(\{ kind: "logs" \}, event\.currentTarget\)/);
    // The Settings entry and the Show logs link remain.
    assert.match(
        readFileSync(new URL("../src/Dialogs.jsx", import.meta.url), "utf8"),
        /setModal\(\{ kind: "logs" \}\)/,
    );
    assert.match(
        readFileSync(new URL("../src/AudioSetup.jsx", import.meta.url), "utf8"),
        /Show logs/,
    );
});
