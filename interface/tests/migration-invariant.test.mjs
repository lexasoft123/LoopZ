import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { resolve } from "node:path";
import { migrationView } from "../src/migration.js";
import { migrationRenderer } from "./migration-render-fixture.mjs";

const root = new URL("../../", import.meta.url).pathname;
const binary =
    process.env.LOOPZ_IDENTITY_BRIDGE_TESTS ||
    resolve(
        process.env.LOOPZ_IDENTITY_EDITOR_TESTS ||
            resolve(root, "build/release-target/loopz-identity-editor-tests"),
        "../loopz-identity-bridge-tests",
    );
const fixtures = JSON.parse(
    readFileSync(
        new URL(
            "../../tests/editor/fixtures/identity-editor-helper-replies.json",
            import.meta.url,
        ),
    ),
);
const phases = ["prepared", "requesting", "account-pending", "committed"];
const boots = ["same", "new", "unknown"];
const nonfinal = [
    "maintenance-timeout",
    "maintenance-interrupted",
    "helper-unavailable",
    "audio-maintenance-busy",
    "busy",
    "incomplete-app",
    "app-registration-failed",
    "audio-maintenance-failed",
];
const names = [
    "none",
    "A",
    "B",
    "rollback",
    "activation-required",
    "legacy-reload-required",
    "verified",
    ...nonfinal,
];
const nexts = ["ok", "A", "B", ...nonfinal, "rollback", "activation-required"];
const audio = (restart) => ({
    ok: false,
    code: "audio-not-ready",
    restartRequired: restart,
    legacyServicesRestored: true,
    savedGraphPreserved: true,
    audioDefaultsPreserved: true,
});
const outcome = (name) =>
    name === "none"
        ? null
        : name === "ok" || name === "verified"
          ? fixtures["migrate-success"]
          : name === "A" || name === "B"
            ? audio(name === "A")
            : name === "rollback"
              ? {
                    ok: false,
                    code: "audio-update-rolled-back",
                    rollbackCompleted: true,
                    legacyServicesRestored: true,
                }
              : name.includes("activation-required") ||
                  name === "legacy-reload-required"
                ? {
                      ok: false,
                      code: name,
                      activationRequired: true,
                      ...(name === "legacy-reload-required"
                          ? { rollbackCompleted: true }
                          : {}),
                  }
                : { ok: false, code: name };

// Explicit structural x boot coverage, not a greedy pairwise proxy. Commit proof
// excludes uncommitted outcomes; stale debt/count fields are still seeded so the
// real loader/proof path must normalise them. Orthogonal details rotate by row.
export function invariantCells() {
    const cells = [];
    for (const phase of phases)
        for (const last of names) {
            if (phase === "committed" && last !== "verified") continue;
            for (const debt of [false, true])
                for (const failed of [0, 1, 2])
                    for (const accountFinish of [false, true])
                        for (const boot of boots) {
                            const i = cells.length;
                            cells.push({
                                phase,
                                last,
                                debt,
                                failed,
                                accountFinish,
                                boot,
                                relaunched: i % 2 === 0,
                                next: nexts[Math.floor(i / 3) % nexts.length],
                                omittedBoot: Math.floor(i / 9) % 2 === 0,
                                dispatched: [true, false, undefined][
                                    Math.floor(i / 3) % 3
                                ],
                                consent:
                                    Math.floor(i / 6) % 5
                                        ? "authorized"
                                        : "not-determined",
                                probe: [
                                    "identity-migration-required",
                                    "identity-recovery-required",
                                    "account-finish-required",
                                ][Math.floor(i / 3) % 3],
                            });
                        }
        }
    // A short phase (committed) has fewer structural rows than reply kinds.
    // Fill those gaps explicitly instead of silently losing a reply axis.
    for (const phase of phases)
        for (const next of nexts)
            if (
                !cells.some((row) => row.phase === phase && row.next === next)
            ) {
                const template = cells.find((row) => row.phase === phase);
                for (const boot of boots)
                    cells.push({ ...template, boot, next });
            }
    assert(cells.length < 2000);
    return cells;
}
const envelope = (snapshot, probe = "identity-migration-required") => ({
    identityMigration: snapshot,
    installation: { identityMigrationState: probe },
});
const buttons = (rendered) =>
    rendered.buttons.filter((b) => b["data-act"] && !b.disabled);
const waitKey =
    "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.";
const strip = (html) =>
    html
        .replace(/&#x27;/g, "'")
        .replace(/&amp;/g, "&")
        .replace(/&gt;/g, ">");
const hasInstruction = (snapshot, rendered) =>
    snapshot.busy ||
    snapshot.lastResult?.restartRequired ||
    snapshot.result?.restartRequired ||
    strip(rendered.html).includes(waitKey) ||
    strip(rendered.html).includes("Wait a few minutes") ||
    strip(rendered.html).includes(
        "Allow LoopZ in System Settings > General > Login Items & Extensions, then try again.",
    ) ||
    strip(rendered.html).includes("Try again in a few minutes.");

// Independent bridge-action policy table. Expected fields are written here,
// never obtained by calling production requests/consentContinuation.
function expected(id, snapshot, view) {
    const continueWith = (allow = false, retry = false) => ({
        action: "continue",
        allowActivation: allow,
        ...(retry ? { retryFailedAttempt: true } : {}),
    });
    const recoverWith = (allow = false, retry = false) => ({
        action: "recover",
        allowActivation: allow,
        ...(retry ? { retryFailedAttempt: true } : {}),
    });
    const prepare = () => ({
        action: "prepare",
        loginChoice: snapshot.loginChoice || "on",
        accountFinish: view.accountFinish === true,
    });
    const table = {
        prepare: prepare,
        cancel: () => ({ action: "cancel" }),
        "check-unknown": () => ({ action: "status", checkHelper: true }),
        "restore-unknown": () => recoverWith(true),
        "restore-audio": () => recoverWith(true),
        "finish-restoring": () => recoverWith(false),
        "retry-update": () => continueWith(true, true),
        recover: () => recoverWith(false),
        reload: () =>
            snapshot.pendingPhase === "prepared"
                ? continueWith(true)
                : recoverWith(true),
        recheck: () => ({ action: "ask", kind: "microphone" }),
        continue: () => continueWith(false),
        "try-audio-again": () =>
            snapshot.audioRestoreRequired
                ? recoverWith(false)
                : continueWith(false, true),
        "check-restart": () =>
            snapshot.audioRestoreRequired
                ? recoverWith(false, true)
                : continueWith(false, true),
        update: () =>
            snapshot.audioRestoreRequired ||
            (snapshot.pendingPhase &&
                !["prepared", "account-pending"].includes(
                    snapshot.pendingPhase,
                ))
                ? recoverWith(false)
                : continueWith(false, !!snapshot.failedAttempt),
        "try-again": () =>
            ["restored", "recovered", "consent-rolled-back", "failed"].includes(
                view.id,
            )
                ? prepare()
                : continueWith(false),
        allow: () => ({ action: "ask", kind: "microphone" }),
        skip: () => ({ action: "waive", kind: "microphone" }),
    };
    assert(table[id], `no independent action shape for ${id}/${view.id}`);
    return table[id]();
}
function journalKey(facts) {
    const r = facts.record;
    return JSON.stringify([
        facts.pending,
        r.phase,
        r.audioRestoreRequired,
        r.failedAttempt?.attemptCount,
        r.restorationAttempts,
        r.interrupted,
        r.consent,
        r.consentWaived,
        r.postSteps,
        r.activationIntent,
    ]);
}

test(
    "structural x boot action matrix validates exact dispatch and two-step progress",
    {
        skip:
            !existsSync(binary) &&
            process.env.LOOPZ_REQUIRE_BRIDGE_FIXTURE !== "1",
        timeout: 120000,
    },
    async (t) => {
        assert(existsSync(binary));
        const renderer = await migrationRenderer();
        const child = spawn(binary, ["--ui-dispatch-fixture"], {
            stdio: ["pipe", "pipe", "pipe"],
        });
        const waiting = [];
        let stderr = "";
        child.stderr.on("data", (v) => (stderr += v));
        createInterface({ input: child.stdout }).on("line", (line) =>
            waiting.shift()?.resolve(JSON.parse(line)),
        );
        child.on("exit", (code) => {
            for (const waiter of waiting.splice(0))
                waiter.reject(new Error(`bridge ${code}: ${stderr}`));
        });
        const send = (body) =>
            new Promise((resolve, reject) => {
                waiting.push({ resolve, reject });
                child.stdin.write(JSON.stringify(body) + "\n");
            });
        let clicks = 0,
            deferred = 0,
            finalOutcomes = 0,
            twoSteps = 0;
        const cells = invariantCells();
        const coverage = {};
        for (const row of cells) {
            const key = [
                row.phase,
                row.last,
                +row.debt,
                row.failed,
                +row.accountFinish,
            ].join("/");
            coverage[key] ??= { same: 0, new: 0, unknown: 0 };
            coverage[key][row.boot]++;
        }
        let expectedKeys = 0;
        for (const phase of phases)
            for (const last of names) {
                if (phase === "committed" && last !== "verified") continue;
                for (const debt of [false, true])
                    for (const failed of [0, 1, 2])
                        for (const account of [false, true]) {
                            const key = [
                                phase,
                                last,
                                +debt,
                                failed,
                                +account,
                            ].join("/");
                            expectedKeys++;
                            assert(
                                coverage[key],
                                `missing structural key ${key}`,
                            );
                            for (const boot of boots)
                                assert(
                                    coverage[key][boot] >= 1,
                                    `${key} missing ${boot}`,
                                );
                        }
            }
        assert.equal(Object.keys(coverage).length, expectedKeys);
        assert(cells.length >= expectedKeys * 3 && cells.length < 2000);
        for (const dispatched of [false, undefined, true])
            assert(cells.some((r) => r.dispatched === dispatched));
        for (const omitted of [false, true])
            assert(cells.some((r) => r.omittedBoot === omitted));
        for (const next of nexts)
            assert(
                cells.some((r) => r.next === next),
                `missing next ${next}`,
            );
        for (const phase of phases)
            for (const next of nexts)
                assert(
                    cells.some(
                        (row) => row.phase === phase && row.next === next,
                    ),
                    `${phase} missing reply ${next}`,
                );
        for (const phase of phases)
            for (const account of [false, true])
                assert(
                    cells.some(
                        (r) => r.phase === phase && r.accountFinish === account,
                    ),
                );
        t.diagnostic(`coverage structural x boot: ${JSON.stringify(coverage)}`);
        const usable = (snapshot, rendered, context, advanced = false) => {
            const view = migrationView(envelope(snapshot));
            const forward = buttons(rendered).filter(
                (b) =>
                    !["done", "login-settings"].includes(b["data-act"]) &&
                    (view?.id !== "failed" || advanced),
            );
            assert(
                forward.length ||
                    hasInstruction(snapshot, rendered) ||
                    ["success", "legacy-items-remain"].includes(view?.id),
                `no forward action/instruction ${context} ${JSON.stringify(snapshot)}`,
            );
            assert(
                view?.id !== "failed",
                `failed screen is not forward progress ${context}`,
            );
        };
        try {
            for (const row of cells) {
                const record = {
                    version: 1,
                    targetBefore: 1,
                    registeredTarget: false,
                    loginChoice: "on",
                    accountFinish: row.accountFinish,
                    phase: row.phase,
                    audioRestoreRequired: row.debt,
                    requiredConsent: ["microphone"],
                    consent: { microphone: row.consent },
                    consentWaived: {},
                };
                if (!row.omittedBoot) record.restartBootSession = "matrix-boot";
                if (outcome(row.last)) record.lastResult = outcome(row.last);
                if (["A", "B"].includes(row.last))
                    record.activationIntent = {
                        attemptCount: Math.min(2, row.failed + 1),
                        ...(row.dispatched === undefined
                            ? {}
                            : { dispatched: row.dispatched }),
                    };
                if (row.failed)
                    record.failedAttempt = {
                        version: 1,
                        cause: "validation timeout",
                        lastStep: "identity-user-started",
                        attemptCount: row.failed,
                        failedAt: 1,
                    };
                if (row.phase === "committed")
                    record.committedResult = fixtures["migrate-success"];
                const seed = {
                    fixture: "matrix-seed",
                    record,
                    boot:
                        row.boot === "unknown"
                            ? ""
                            : row.boot === "same"
                              ? "matrix-boot"
                              : "matrix-new-boot",
                    relaunched: row.relaunched,
                    needsConsent: true,
                    verified: row.phase === "committed",
                    reply: outcome(row.next),
                    ...(nonfinal.includes(row.next)
                        ? { statusReply: outcome(row.next) }
                        : {}),
                };
                let snapshot = await send(seed);
                if (
                    snapshot.pendingPhase &&
                    snapshot.pendingPhase !== "committed"
                )
                    assert(
                        snapshot.requiredConsent?.length > 0,
                        `empty live consent domain ${JSON.stringify(row)}`,
                    );
                if (row.phase === "requesting" && row.last === "B" && !row.debt)
                    assert.equal(
                        snapshot.interrupted,
                        true,
                        `interrupted record was trusted ${JSON.stringify(row)}`,
                    );
                let rendered = renderer.render(
                    envelope(snapshot, row.probe),
                    () => Promise.resolve({ ok: true }),
                );
                usable(snapshot, rendered, JSON.stringify(row));
                const ids = [
                    ...new Set(buttons(rendered).map((b) => b["data-act"])),
                ].filter((id) => !["done", "login-settings"].includes(id));
                for (const id of ids) {
                    snapshot = await send(seed);
                    for (let step = 0; step < 2; step++) {
                        const before = await send({ fixture: "matrix-facts" });
                        const previous = snapshot;
                        const replies = [],
                            jobs = [],
                            trail = [];
                        const transport = async (message) => {
                            trail.push(message);
                            if (message.operation !== "identity-migration")
                                return { ok: true };
                            const job = send(message).then(
                                (reply) => {
                                    replies.push({ message, reply });
                                    snapshot = reply;
                                    return reply;
                                },
                                (error) => {
                                    trail.push({
                                        transportError: String(error),
                                        stack: error.stack,
                                    });
                                    throw error;
                                },
                            );
                            jobs.push(job);
                            return job;
                        };
                        rendered = renderer.render(
                            envelope(snapshot, row.probe),
                            transport,
                        );
                        const available = buttons(rendered).filter(
                            (b) =>
                                !["done", "login-settings"].includes(
                                    b["data-act"],
                                ),
                        );
                        const button =
                            step === 0
                                ? available.find((b) => b["data-act"] === id)
                                : available.find(
                                      (b) =>
                                          b["data-act"] === "restore-unknown",
                                  ) ||
                                  available.find(
                                      (b) => b["data-act"] === "update",
                                  ) ||
                                  available[0];
                        if (!button) break;
                        const view = migrationView(
                            envelope(snapshot, row.probe),
                        );
                        const shape = expected(
                            button["data-act"],
                            snapshot,
                            view,
                        );
                        const oldDocument = globalThis.document;
                        globalThis.document = {
                            activeElement: null,
                            body: {},
                            documentElement: {},
                        };
                        try {
                            await button.onClick({
                                currentTarget: { isConnected: false },
                            });
                        } finally {
                            if (oldDocument === undefined)
                                delete globalThis.document;
                            else globalThis.document = oldDocument;
                        }
                        // DOM callbacks need not return their asynchronous work.
                        await Promise.resolve();
                        await Promise.all(jobs);
                        assert(
                            replies.length,
                            `no bridge send ${JSON.stringify(row)}/${id} step=${step} button=${button["data-act"]} shape=${JSON.stringify(shape)} trail=${JSON.stringify(trail)}`,
                        );
                        assert.deepEqual(
                            replies[0].message.request,
                            shape,
                            `bridge request shape ${JSON.stringify(row)}/${id}`,
                        );
                        assert(
                            snapshot.state &&
                                !["failed", "recovery-required"].includes(
                                    snapshot.state,
                                ),
                            `published refusal ${JSON.stringify(row)}/${id} step=${step} action=${button["data-act"]} shape=${JSON.stringify(shape)} previous=${JSON.stringify(previous)} replies=${JSON.stringify(replies)} => ${JSON.stringify(snapshot)}`,
                        );
                        assert(
                            !snapshot.code ||
                                ![
                                    "ask-refused",
                                    "cancel-refused",
                                    "invalid-identity-transition",
                                    "invalid-identity-request",
                                    "identity-not-prepared",
                                    "busy",
                                ].includes(snapshot.code),
                            `bare refusal ${JSON.stringify(snapshot)}`,
                        );
                        const after = await send({ fixture: "matrix-facts" });
                        const messages = after.messages.slice(
                            before.messages.length,
                        );
                        if (shape.action === "status") {
                            assert.deepEqual(
                                messages,
                                [{ version: 1, action: "identity-status" }],
                                "Check again must be read-only",
                            );
                        } else if (
                            ["continue", "recover"].includes(shape.action)
                        ) {
                            const expectedAction = [
                                "committed",
                                "committed-pending-proof",
                            ].includes(before.record.phase)
                                ? "identity-status"
                                : before.record.audioRestoreRequired ||
                                    (shape.action === "recover" &&
                                        !before.record.accountFinish)
                                  ? "repair"
                                  : before.record.accountFinish
                                    ? "identity-account-finish"
                                    : "migrate";
                            if (messages.length) {
                                assert.equal(
                                    messages[0].action,
                                    expectedAction,
                                    `helper action ${JSON.stringify(row)}/${id}`,
                                );
                                assert.equal(
                                    messages[0].allowActivation,
                                    expectedAction === "identity-status"
                                        ? undefined
                                        : shape.allowActivation,
                                    `helper activation permission ${JSON.stringify(row)}/${id}`,
                                );
                                assert.equal(
                                    messages[0].retryFailedAttempt,
                                    undefined,
                                    "editor retry admission is not a helper request field",
                                );
                            } else
                                assert(
                                    snapshot.state === "consent-required",
                                    `no helper or accepted consent deferral ${JSON.stringify(row)}/${id} ${JSON.stringify(snapshot)}`,
                                );
                        } else
                            assert(
                                messages.every(
                                    (m) => m.action === "identity-status",
                                ),
                                "choice action must not dispatch maintenance",
                            );
                        if (shape.action === "cancel")
                            assert(
                                !after.pending &&
                                    snapshot.state === "cancelled",
                                "Cancel must consume the prepared record",
                            );
                        if (shape.action === "prepare")
                            assert(
                                after.pending &&
                                    after.record.phase === "prepared" &&
                                    [
                                        "awaiting-choices",
                                        "update-rolled-back",
                                    ].includes(snapshot.state),
                                "Prepare must admit a prepared account",
                            );
                        if (shape.action === "ask")
                            assert.equal(
                                after.record.consent?.[shape.kind],
                                "authorized",
                                "Ask must record the fixture's actual answer",
                            );
                        if (shape.action === "waive")
                            assert.equal(
                                after.record.consentWaived?.[shape.kind],
                                true,
                                "Skip must record a waiver",
                            );
                        const html = renderer.render(
                            envelope(snapshot, row.probe),
                            () => Promise.resolve({ ok: true }),
                        );
                        assert(
                            !html.html.includes('role="alert"'),
                            `error banner after enabled action ${JSON.stringify(row)}/${id}`,
                        );
                        const advanced =
                            journalKey(before) !== journalKey(after);
                        const repeat =
                            available
                                .map((b) => b["data-act"])
                                .sort()
                                .join() ===
                            buttons(html)
                                .map((b) => b["data-act"])
                                .sort()
                                .join();
                        assert(
                            !repeat ||
                                advanced ||
                                hasInstruction(snapshot, html),
                            `two-step no-progress loop ${JSON.stringify(row)}/${id}: ${JSON.stringify(previous)} -> ${JSON.stringify(snapshot)}`,
                        );
                        usable(
                            snapshot,
                            html,
                            `${JSON.stringify(row)}/${id}`,
                            advanced,
                        );
                        const isDeferred =
                            snapshot.outcomeUnknown === true ||
                            (nonfinal.includes(snapshot.result?.code) &&
                                messages.every(
                                    (m) => m.action === "identity-status",
                                )) ||
                            snapshot.state === "consent-required";
                        if (isDeferred) {
                            deferred++;
                            assert(
                                hasInstruction(snapshot, html) ||
                                    snapshot.recoveryCheckedIdle === true ||
                                    snapshot.state === "consent-required",
                                JSON.stringify(row) + JSON.stringify(snapshot),
                            );
                        } else if (
                            messages.some((m) => m.action !== "identity-status")
                        )
                            finalOutcomes++;
                        if (
                            messages.length &&
                            ["audio-maintenance-busy", "busy"].includes(
                                row.next,
                            )
                        )
                            assert(
                                isDeferred,
                                "the injected busy reply cannot become successful work",
                            );
                        if (
                            ["audio-maintenance-busy", "busy"].includes(
                                snapshot.result?.code,
                            )
                        )
                            assert(
                                isDeferred,
                                "busy is never accepted maintenance work",
                            );
                        clicks++;
                        if (step) twoSteps++;
                        if (
                            ["success", "legacy-items-remain"].includes(
                                migrationView(envelope(snapshot, row.probe))
                                    ?.id,
                            ) ||
                            snapshot.lastResult?.restartRequired
                        )
                            break;
                    }
                }
            }
            assert(deferred > 0 && finalOutcomes > 0 && twoSteps > 0);
            t.diagnostic(
                `${cells.length} cells / ${Object.keys(coverage).length} structural keys; ${clicks} exact bridge/helper dispatches; ${twoSteps} second steps; ${deferred} deferred, ${finalOutcomes} final maintenance outcomes`,
            );
        } finally {
            child.stdin.end();
            await renderer.close();
        }
    },
);
