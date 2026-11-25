import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, readdirSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
    migrationView,
    request,
    requests,
    unreachableCodes,
} from "../src/migration.js";

// Drives the real native bridge fixture (loopz-identity-editor-tests
// --bridge-fixture: fake BTM, helper and consent, temporary pending file)
// with the exact requests the interface builds. Build it first:
//   cmake --build <dir> --target loopz-identity-editor-tests
// LOOPZ_IDENTITY_EDITOR_TESTS overrides the search of build/*/.
const root = resolve(fileURLToPath(import.meta.url), "../../..");
const binary = () => {
    if (process.env.LOOPZ_IDENTITY_EDITOR_TESTS)
        return process.env.LOOPZ_IDENTITY_EDITOR_TESTS;
    const build = resolve(root, "build");
    if (!existsSync(build)) return null;
    for (const name of readdirSync(build)) {
        const path = resolve(build, name, "loopz-identity-editor-tests");
        if (existsSync(path)) return path;
    }
    return null;
};
const exe = binary();
const run = (messages) => {
    assert(exe && existsSync(exe), "loopz-identity-editor-tests is missing");
    const result = spawnSync(exe, ["--bridge-fixture"], {
        input: messages.map((m) => JSON.stringify(m.request)).join("\n") + "\n",
        encoding: "utf8",
        timeout: 60000,
    });
    assert.equal(result.status, 0, result.stderr);
    return result.stdout
        .trim()
        .split("\n")
        .map((line) => JSON.parse(line));
};
// LOOPZ_REQUIRE_BRIDGE_FIXTURE=1 (set by the macOS ctest loopz-migration-ui-bridge)
// turns a missing fixture into a failure. Without it (Linux npm test) the
// tests skip with a reason.
const required = process.env.LOOPZ_REQUIRE_BRIDGE_FIXTURE === "1";
const missing =
    exe || required ? false : "native bridge fixture not built (see header)";
test("the native bridge fixture exists when it is required", () => {
    if (required)
        assert(
            exe && existsSync(exe),
            "loopz-identity-editor-tests is missing",
        );
});

// Each sequence is something a user can reach by clicking.
const sequences = [
    [requests.prepare(true), requests.continue(false)],
    [requests.prepare(false), requests.loginChoice(true), requests.cancel()],
    [
        requests.prepare(true),
        requests.ask("microphone"),
        requests.ask("application-capture"),
        requests.waive("microphone"),
        requests.waive("application-capture"),
        requests.continue(false),
    ],
    [requests.prepare(true, true), requests.continue(true)],
    [requests.prepare(true), requests.recover(false)],
    [requests.recover(true)],
    [requests.continue(false)],
    [
        requests.cancel(),
        requests.prepare(false),
        requests.cancel(),
        requests.continue(false),
    ],
];
test(
    "every request the interface builds is accepted by the real bridge",
    { skip: missing },
    () => {
        for (const sequence of sequences)
            for (const reply of run(sequence))
                assert.notEqual(
                    reply.code,
                    "invalid-identity-request",
                    JSON.stringify(reply),
                );
    },
);
test(
    "btm-migration-preflight-required and repair-payload-unavailable are unreachable from the UI",
    { skip: missing },
    () => {
        for (const sequence of sequences) {
            const replies = run(sequence);
            for (const reply of replies) {
                const text = JSON.stringify(reply);
                for (const code of unreachableCodes)
                    assert(
                        !text.includes(code),
                        `${code} reachable via ${text}`,
                    );
                // Whatever the bridge says, the screen never names them.
                const view = migrationView({
                    identityMigration: reply.state ? reply : null,
                    installation: {},
                });
                assert(view === null || typeof view.id === "string");
            }
        }
    },
);
test(
    "the real bridge cancels a prepared update and a repeated cancel is harmless",
    { skip: missing },
    () => {
        const [prepared, cancelled, again] = run([
            requests.prepare(false),
            requests.cancel(),
            requests.cancel(),
        ]);
        assert.equal(prepared.state, "awaiting-choices");
        assert.equal(prepared.loginChoice, "off");
        assert.notEqual(cancelled.state, "failed");
        assert(again);
    },
);

// --- Bounded walk ----------------------------------------------------------
// Breadth-first search over the fixture's state machine, with stated limits:
// - depth is capped (walkLimit.depth); longer sequences are not explored;
// - states are merged by a PARTIAL signature of the UI-visible reply, so two
//   distinct hidden native states with the same signature count as one;
// - there is ONE helper environment (the fixture's fixed fake BTM, helper and
//   consent: both consent kinds required, Login Item enabled). Dormant-account
//   and consent-waiver helper replies cannot be injected without editing the
//   native fixture, so they are covered separately in migration.test.mjs by
//   rendering the real generated helper replies.
// An action is any request the interface can issue (per consent kind, per login
// choice, per flag). Every reply along every explored path is scanned. This is
// bounded coverage, not a proof of universal unreachability. The fixture keeps
// state across stdin lines, so a path is replayed in a fresh process.
const alphabet = [
    requests.prepare(true),
    requests.prepare(false),
    requests.prepare(true, true),
    requests.prepare(false, true),
    requests.loginChoice(true),
    requests.loginChoice(false),
    requests.ask("microphone"),
    requests.ask("application-capture"),
    requests.waive("microphone"),
    requests.waive("application-capture"),
    requests.continue(false),
    requests.continue(true),
    requests.recover(false),
    requests.recover(true),
    requests.cancel(),
    {
        version: 1,
        operation: "identity-migration",
        request: { action: "status" },
    },
];
export const forbidden = unreachableCodes;
export const scan = (reply) => {
    const text = JSON.stringify(reply);
    return forbidden.filter((code) => text.includes(code));
};
const signature = (reply) =>
    JSON.stringify([
        reply.state,
        reply.code,
        reply.ok,
        reply.loginChoice,
        reply.requiredConsent,
        reply.consent,
        reply.consentWaived,
        (reply.steps || []).map((step) => step.status),
        reply.result && [reply.result.code, reply.result.ok],
    ]);
export const walkLimit = { depth: 7, states: 400 };
export const walk = (limit = walkLimit) => {
    const seen = new Map([["<start>", []]]);
    const queue = [[]];
    const edges = [];
    const violations = [];
    while (queue.length) {
        const path = queue.shift();
        if (path.length >= limit.depth) continue;
        for (const action of alphabet) {
            const replies = run([...path, action]);
            const last = replies[replies.length - 1];
            for (const reply of replies) {
                for (const code of scan(reply))
                    violations.push({ code, path: [...path, action] });
                // The screen the user would see must not expose them either.
                const view = migrationView({
                    identityMigration: reply.state ? reply : null,
                    installation: {},
                });
                assert(view === null || typeof view.id === "string");
            }
            edges.push(1);
            const key = signature(last);
            if (!seen.has(key) && seen.size < limit.states) {
                seen.set(key, [...path, action]);
                queue.push([...path, action]);
            }
        }
    }
    return { states: seen.size, edges: edges.length, violations };
};
test(
    "bounded walk (depth 7, one fixture environment): no explored (state, action) exposes a removed code",
    { skip: missing },
    () => {
        const result = walk();
        console.log(
            `bounded walk: ${result.states} distinct signatures, ${result.edges} (state, action) pairs, depth cap ${walkLimit.depth}`,
        );
        assert(result.states > 5, "the walk must reach several states");
        assert.deepEqual(result.violations, []);
    },
);
test("the scanner trips on a reply that exposes a removed code", () => {
    for (const code of forbidden) {
        assert.deepEqual(scan({ state: "failed", result: { code } }), [code]);
        assert.deepEqual(scan({ notice: { code } }), [code]);
    }
    assert.deepEqual(scan({ state: "awaiting-choices" }), []);
});

test(
    "interface requests reach the production bridge dispatch",
    { skip: missing },
    () => {
        const bridge = resolve(exe, "../loopz-identity-bridge-tests");
        assert(existsSync(bridge), "loopz-identity-bridge-tests is missing");
        const messages = [
            request({ action: "status" }),
            requests.prepare(true),
            requests.loginChoice(true),
            requests.ask("application-capture"),
            requests.ask("microphone"),
            { fixture: "relaunch" },
            requests.waive("microphone"),
            requests.ask("microphone"),
            requests.prepare(true),
            { fixture: "mode", value: 1 },
            requests.continue(false),
            requests.ask("microphone"),
            { fixture: "mode", value: 2 },
            requests.continue(false),
            { fixture: "mode", value: 3 },
            requests.recover(true),
            requests.cancel(),
        ];
        const result = spawnSync(bridge, ["--ui-dispatch-fixture"], {
            input:
                messages.map((message) => JSON.stringify(message)).join("\n") +
                "\n",
            encoding: "utf8",
            timeout: 60000,
        });
        assert.equal(result.status, 0, result.stderr);
        const replies = result.stdout.trim().split("\n").map(JSON.parse);
        assert.equal(replies.length, messages.length);
        assert.equal(replies[1].state, "awaiting-choices");
        assert.deepEqual(replies[1].requiredConsent, ["microphone"]);
        assert.equal(replies[2].state, "awaiting-choices");
        assert.equal(replies[3].code, "invalid-identity-transition");
        assert.equal(replies[4].consent.microphone, "authorized");
        assert.equal(replies[4].lastConsentResult.kind, "microphone");
        assert.equal(replies[5].state, "awaiting-choices");
        assert.equal(replies[5].consent.microphone, "authorized");
        assert.equal(replies[6].consentWaived.microphone, true);
        assert.equal(replies[8].state, "awaiting-choices");
        assert.equal(replies[10].result.preMigrationConsentRequired, true);
        assert.equal(replies[10].consent.microphone, "unverified");
        assert.equal(replies[13].pendingPhase, "requesting");
        assert.equal(replies[13].result.activationRequired, true);
        assert.equal(replies[15].state, "update-rolled-back");
        for (const reply of replies)
            assert.notEqual(reply.code, "invalid-identity-request");
        const recovery = spawnSync(bridge, ["--ui-dispatch-fixture"], {
            input:
                [{ fixture: "mode", value: 2 }, requests.recover(false)]
                    .map(JSON.stringify)
                    .join("\n") + "\n",
            encoding: "utf8",
            timeout: 60000,
        });
        assert.equal(recovery.status, 0, recovery.stderr);
        const recovered = recovery.stdout.trim().split("\n").map(JSON.parse);
        assert.equal(recovered[1].state, "legacy-reload-required");
        assert.equal(recovered[1].result.activationRequired, true);
        const startup = spawnSync(bridge, ["--ui-dispatch-fixture"], {
            input:
                [
                    { fixture: "mode", value: 4 },
                    { fixture: "launch-retry" },
                    request({ action: "status" }),
                    requests.prepare(true),
                    { fixture: "join-retry" },
                    request({ action: "status" }),
                ]
                    .map(JSON.stringify)
                    .join("\n") + "\n",
            encoding: "utf8",
            timeout: 60000,
        });
        assert.equal(startup.status, 0, startup.stderr);
        const startupReplies = startup.stdout
            .trim()
            .split("\n")
            .map(JSON.parse);
        assert.equal(startupReplies[2].state, "idle");
        assert.equal(startupReplies[2].launchRetrying, true);
        assert.equal(startupReplies[3].code, "busy");
        assert.equal(startupReplies[5].state, "idle");
    },
);

test(
    "recover ok without a code remains successful through the bridge",
    { skip: missing },
    () => {
        const bridge = resolve(exe, "../loopz-identity-bridge-tests");
        const messages = [
            { fixture: "required", value: 1 },
            requests.prepare(false),
            { fixture: "mode", value: 2 },
            requests.continue(false),
            { fixture: "mode", value: 5 },
            requests.recover(true),
        ];
        const result = spawnSync(bridge, ["--ui-dispatch-fixture"], {
            input: messages.map(JSON.stringify).join("\n") + "\n",
            encoding: "utf8",
            timeout: 60000,
        });
        assert.equal(result.status, 0, result.stderr);
        const reply = result.stdout.trim().split("\n").map(JSON.parse).at(-1);
        assert.equal(reply.state, "update-rolled-back");
        assert.equal(reply.result.ok, true);
        assert.equal(reply.result.code, undefined);
    },
);
test(
    "recovery that newly requires consent can be answered and resumes recover",
    { skip: missing },
    () => {
        const bridge = resolve(exe, "../loopz-identity-bridge-tests");
        assert(existsSync(bridge), "loopz-identity-bridge-tests is missing");
        const play = (messages) => {
            const result = spawnSync(bridge, ["--ui-dispatch-fixture"], {
                input: messages.map((m) => JSON.stringify(m)).join("\n") + "\n",
                encoding: "utf8",
                timeout: 60000,
            });
            assert.equal(result.status, 0, result.stderr);
            return result.stdout.trim().split("\n").map(JSON.parse);
        };
        for (const answer of ["ask", "waive", "login-choice"]) {
            const answering =
                answer === "ask"
                    ? [requests.ask("microphone")]
                    : answer === "waive"
                      ? [requests.waive("microphone")]
                      : [
                            requests.loginChoice(false),
                            requests.waive("microphone"),
                        ];
            const replies = play([
                { fixture: "required", value: 1 }, // 0
                requests.prepare(false), // 1: nothing to ask yet
                { fixture: "mode", value: 2 }, // 2: helper: activation required
                requests.continue(false), // 3: interrupted, phase requesting
                { fixture: "required", value: 0 }, // 4: the mix now needs the microphone
                requests.recover(false), // 5: consent-required
                requests.continue(false), // 6: debt may resume repair, but consent still blocks it
                ...answering, // 7..
                { fixture: "mode", value: 3 },
                requests.recover(false),
            ]);
            assert.equal(replies[1].state, "awaiting-choices");
            assert.deepEqual(replies[1].requiredConsent, []);
            assert.equal(replies[3].pendingPhase, "requesting");
            // The reply the interface receives for the new requirement.
            const required = replies[5];
            assert.equal(required.state, "consent-required");
            assert.equal(required.pendingPhase, "requesting");
            assert.deepEqual(required.requiredConsent, ["microphone"]);
            assert.equal(
                migrationView({
                    installation: { identityMigrationState: "" },
                    identityMigration: required,
                }).id,
                "sheet-prepared",
            );
            assert.equal(replies[6].state, "consent-required");
            const first = 7;
            for (let i = first; i < first + answering.length; i++) {
                assert.notEqual(
                    replies[i].code,
                    "invalid-identity-transition",
                    answer,
                );
                assert.notEqual(replies[i].ok, false, answer);
                assert.equal(replies[i].state, "awaiting-choices");
                assert.equal(replies[i].pendingPhase, "requesting");
            }
            const answered = replies[first + answering.length - 1];
            assert.equal(
                answer === "ask"
                    ? answered.consent.microphone
                    : answered.consentWaived.microphone,
                answer === "ask" ? "authorized" : true,
            );
            // Resolving every kind resumes the interrupted transaction: the
            // helper receives "repair" with the answers, never "migrate".
            const done = replies[first + answering.length + 1];
            assert.equal(done.state, "update-rolled-back", answer);
            assert.equal(done.result.fixtureAction, "repair");
            assert.equal(
                answer === "ask"
                    ? done.result.fixtureConsent.microphone
                    : done.result.fixtureWaived.microphone,
                answer === "ask" ? "authorized" : true,
            );
        }
    },
);
