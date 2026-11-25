// Regression tests for the migration smoke driver's own helpers
// (tests/editor/migration_smoke/driver.js), run in a Node VM with a stub page.
// S.waitFor once judged an async predicate's Promise (always truthy) instead of its
// value, so every async check passed immediately without polling or timing out.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const copy = JSON.parse(
    readFileSync(new URL("../src/locales/copy.json", import.meta.url), "utf8"),
);
const source = readFileSync(
    new URL("../../tests/editor/migration_smoke/driver.js", import.meta.url),
    "utf8",
);
const driver = () => {
    const window = {};
    const document = {
        body: { innerText: "" },
        querySelector: () => null,
        querySelectorAll: () => [],
    };
    const context = vm.createContext({
        window,
        document,
        setTimeout,
        clearTimeout,
        setInterval,
        clearInterval,
        Date,
        getComputedStyle: () => ({ visibility: "visible", display: "block" }),
    });
    vm.runInContext(source, context);
    const S = window.__smoke;
    S.__window = window;
    S.__document = document;
    return S;
};

test("waitFor awaits an async predicate until it becomes true", async () => {
    const S = driver();
    let calls = 0;
    const result = await S.waitFor(
        async () => ++calls >= 3,
        "a delayed answer",
        2000,
    );
    assert.equal(result, true);
    assert(calls >= 3, `the predicate was polled ${calls} times`);
});

test("waitFor times out when an async predicate stays false", async () => {
    const S = driver();
    let calls = 0;
    await assert.rejects(
        S.waitFor(
            async () => {
                ++calls;
                return false;
            },
            "an answer that never comes",
            150,
        ),
        /timed out waiting for an answer that never comes/,
    );
    assert(
        calls > 1,
        `the predicate was polled ${calls} times before timing out`,
    );
});

test("waitFor tolerates a rejected predicate and reports the last error on timeout", async () => {
    const S = driver();
    let calls = 0;
    // Rejects twice, then succeeds: a transient failure does not end the wait.
    assert.equal(
        await S.waitFor(
            async () => {
                if (++calls <= 2) throw new Error("native not ready");
                return "ready";
            },
            "a flaky answer",
            2000,
        ),
        "ready",
    );
    // Rejects forever: times out and says why.
    await assert.rejects(
        S.waitFor(
            async () => {
                throw new Error("native is gone");
            },
            "a dead answer",
            150,
        ),
        /timed out waiting for a dead answer[\s\S]*\(last error: native is gone\)/,
    );
});

test("waitFor still returns a synchronous truthy value at once", async () => {
    const S = driver();
    let calls = 0;
    const element = { id: "row" };
    assert.equal(
        await S.waitFor(() => (++calls, element), "a row", 2000),
        element,
    );
    assert.equal(calls, 1);
});

// ---- S.click: what counts as proof that an update screen is not a dead end ----------
// A stub page with just enough DOM, a scripted native tap and a scripted saved-record phase.
// Clicking a control runs its handler, which appends what the real bridge would have
// recorded (SmokeTap). Controls are named in the page's language from the real copy table
// but identified by data-act, as in the real markup.
const clickPage = ({
    screen = "recovery",
    locale = "en",
    phase = "",
    debt = false,
    prior = [],
} = {}) => {
    const S = driver();
    S.init(copy, locale, []);
    S.settings = Object.assign(S.settings ?? {}, { requestWait: 120 });
    const taps = prior.map((entry) => ({
        kind: "",
        code: "",
        state: "",
        done: true,
        refused: false,
        ...entry,
    }));
    const proofs = [];
    const state = { top: null };
    const controls = [];
    const members = [];
    const region = {
        dataset: { screen },
        contains: (element) => members.includes(element),
        querySelectorAll: () => members,
    };
    S.__document.querySelector = (selector) =>
        selector === "[data-screen]" ? region : null;
    S.__document.querySelectorAll = () => controls;
    S.__document.elementFromPoint = () => state.top;
    S.__window.webkit = {
        messageHandlers: {
            smoke: {
                postMessage: async (message) => {
                    if (message.cmd === "tap")
                        return {
                            count: taps.length,
                            inflight: 0,
                            entries: taps.slice(
                                Math.min(message.since, taps.length),
                            ),
                        };
                    if (message.cmd === "facts")
                        return {
                            pendingPhase: phase,
                            audioRestoreRequired: debt,
                        };
                    if (message.cmd === "proof") proofs.push(message.screen);
                    return { ok: true };
                },
            },
        },
    };
    // A control labelled `label` (an English copy key, shown translated) with identity `act`.
    const control = (
        label,
        {
            act,
            inRegion = true,
            role = null,
            kind = null,
            onClick = () => {},
            reuse = null,
        } = {},
    ) => {
        const attrs = act ? { "data-act": act } : {};
        const element = {
            nodeType: 1,
            tagName: "BUTTON",
            className: "",
            disabled: false,
            dataset: {},
            childNodes: [{ nodeType: 3, textContent: S.T(label) }],
            getAttribute: (key) =>
                key in attrs ? attrs[key] : key === "role" ? role : null,
            hasAttribute: (key) => key in attrs,
            closest: (selector) =>
                selector === "[data-kind]" && kind
                    ? { dataset: { kind } }
                    : null,
            contains: (other) => other === element,
            scrollIntoView: () => {
                state.top = element;
            },
            getBoundingClientRect: () => ({
                left: 0,
                top: 0,
                width: 80,
                height: 30,
            }),
            click: () => {
                onClick();
                if (reuse) {
                    // the screen changed: the node leaves the region and is reused by
                    // another control that carries its own data-act
                    members.splice(members.indexOf(element), 1);
                    attrs["data-act"] = reuse;
                }
            },
        };
        controls.push(element);
        if (inRegion) members.push(element);
        return S.T(label);
    };
    const sends =
        (...steps) =>
        () => {
            for (const step of steps) {
                const [action, kind = "", ...rest] = step.split(":");
                const refused = rest.includes("refused");
                taps.push({
                    action,
                    kind,
                    code: refused ? "invalid-identity-transition" : "",
                    state: "",
                    done: !rest.includes("incomplete"),
                    refused,
                });
            }
        };
    return { S, control, sends, proofs, taps };
};
const LOCALES = ["en", "ru", "zh"];

test("closing the Logs panel, Show logs and a draft switch are not forward and record no proof", async () => {
    const { S, control, proofs, taps } = clickPage();
    const close = control("Close", { inRegion: false }); // the Logs panel is outside the screen
    const logs = control("Show logs"); // in the region, but no data-act
    const login = control("Start LoopZ at login.", { role: "switch" });
    for (const name of [close, logs, login]) await S.click(name);
    assert.deepEqual(proofs, []);
    assert.equal(taps.length, 0);
});

test("a forward control inside the screen needs a request, but one outside it proves nothing", async () => {
    const { S, control, proofs } = clickPage();
    const recover = control("Recover", { act: "recover" }); // a no-op Recover
    await assert.rejects(
        S.click(recover),
        /forward control on recovery but sent no identity request/,
    );
    const elsewhere = clickPage();
    const outside = elsewhere.control("Recover", {
        act: "recover",
        inRegion: false,
    });
    await elsewhere.S.click(outside);
    assert.deepEqual([...proofs, ...elsewhere.proofs], []);
});

test("a refused action fails the click; a declared refusal is allowed; neither proves anything", async () => {
    const { S, control, sends, proofs } = clickPage();
    const recover = control("Recover", {
        act: "recover",
        onClick: sends("recover::refused"),
    });
    await assert.rejects(
        S.click(recover),
        /native refused "Recover" on recovery: recover -> invalid-identity-transition/,
    );
    await S.click(recover, undefined, { refuses: true });
    assert.deepEqual(proofs, []);
});

test("an accepted, completed, matching action proves the screen exactly once", async () => {
    const { S, control, sends, proofs } = clickPage();
    await S.click(
        control("Recover", { act: "recover", onClick: sends("recover") }),
    );
    assert.deepEqual(proofs, ["recovery"]);
});

test("another action, an incomplete request, or an unlisted control proves nothing", async () => {
    const wrong = clickPage();
    await assert.rejects(
        wrong.S.click(
            wrong.control("Recover", {
                act: "recover",
                onClick: wrong.sends("cancel"),
            }),
        ),
        /expected exactly \[recover\]/,
    );
    const incomplete = clickPage();
    await assert.rejects(
        incomplete.S.click(
            incomplete.control("Recover", {
                act: "recover",
                onClick: incomplete.sends("recover::incomplete"),
            }),
        ),
        /expected exactly \[recover\]/,
    );
    const unknown = clickPage();
    await assert.rejects(
        unknown.S.click(
            unknown.control("Recover", {
                act: "frobnicate",
                onClick: () => {},
            }),
        ),
        /forward control "frobnicate" on recovery has no expectation/,
    );
    const misplaced = clickPage(); // a known identity on a screen that does not offer it
    await assert.rejects(
        misplaced.S.click(
            misplaced.control("Reload audio", {
                act: "reload",
                onClick: () => {},
            }),
        ),
        /forward control "reload" on recovery has no expectation/,
    );
    for (const page of [wrong, incomplete, unknown, misplaced])
        assert.deepEqual(page.proofs, []);
});

test("a consent button must ask for exactly its own kind", async () => {
    for (const kind of [null, "", "application-capture"]) {
        const page = clickPage({ screen: "sheet-prepared" });
        const allow = page.control("Allow microphone", {
            act: "allow",
            kind: "microphone",
            onClick: page.sends(`ask:${kind ?? ""}`),
        });
        await assert.rejects(
            page.S.click(allow),
            /expected exactly \[ask:microphone\]/,
            String(kind),
        );
        assert.deepEqual(page.proofs, []);
    }
    const page = clickPage({ screen: "sheet-prepared" });
    await page.S.click(
        page.control("Allow microphone", {
            act: "allow",
            kind: "microphone",
            onClick: page.sends("ask:microphone"),
        }),
    );
    assert.deepEqual(page.proofs, ["sheet-prepared"]);
});

const failedAsk = {
    action: "ask",
    kind: "microphone",
    refused: true,
    code: "wrong-location",
};
for (const locale of LOCALES) {
    test(`Retry cannot be satisfied by another action (${locale})`, async () => {
        // An unrelated accepted action (a login choice) must not prove the retry.
        const page = clickPage({
            screen: "sheet-prepared",
            locale,
            prior: [failedAsk],
        });
        await assert.rejects(
            page.S.click(
                page.control("Retry", {
                    act: "retry",
                    onClick: page.sends("login-choice"),
                }),
            ),
            /expected exactly \[ask:microphone\]/,
        );
        assert.deepEqual(page.proofs, []);
    });
    test(`a valid Retry of a failed Ask is accepted (${locale})`, async () => {
        // In zh, Retry and Try again read alike: only the control's identity tells them apart.
        const page = clickPage({
            screen: "sheet-prepared",
            locale,
            prior: [failedAsk],
        });
        await page.S.click(
            page.control("Retry", {
                act: "retry",
                onClick: page.sends("ask:microphone"),
            }),
        );
        assert.deepEqual(page.proofs, ["sheet-prepared"]);
    });
}

test("Retry repeats only the single request that failed, including the second step of Keep it off", async () => {
    // The login choice was accepted and the continuation failed: Retry repeats the continuation.
    const prior = [
        { action: "login-choice", kind: "" },
        { action: "continue", kind: "", refused: true, code: "failed" },
    ];
    const page = clickPage({ screen: "login-approval", prior });
    await page.S.click(
        page.control("Retry", {
            act: "retry",
            onClick: page.sends("continue"),
        }),
    );
    assert.deepEqual(page.proofs, ["login-approval"]);
    const wrong = clickPage({ screen: "login-approval", prior });
    await assert.rejects(
        wrong.S.click(
            wrong.control("Retry", {
                act: "retry",
                onClick: wrong.sends("login-choice", "continue"),
            }),
        ),
        /expected exactly \[continue\]/,
    );
});

test("Retry fails loudly with no request, or when the last request did not fail", async () => {
    const none = clickPage();
    await assert.rejects(
        none.S.click(
            none.control("Retry", {
                act: "retry",
                onClick: none.sends("recover"),
            }),
        ),
        /has no failed request to repeat \(last: none\)/,
    );
    const accepted = clickPage({
        prior: [{ action: "recover", kind: "" }], // accepted: nothing to retry
    });
    await assert.rejects(
        accepted.S.click(
            accepted.control("Retry", {
                act: "retry",
                onClick: accepted.sends("recover"),
            }),
        ),
        /has no failed request to repeat \(last: recover\)/,
    );
    assert.deepEqual([...none.proofs, ...accepted.proofs], []);
});

test("in zh a page with both Retry and Try again is ambiguous by label and fails loudly", async () => {
    const page = clickPage({
        screen: "failed",
        locale: "zh",
        prior: [failedAsk],
    });
    const retry = page.control("Retry", {
        act: "retry",
        onClick: page.sends("ask:microphone"),
    });
    page.control("Try again", {
        act: "try-again",
        onClick: page.sends("prepare"),
    });
    assert.equal(retry, page.S.T("Try again")); // the same zh text
    await assert.rejects(
        page.S.click(retry),
        /expected exactly one control named "[^"]+" but found 2/,
    );
    assert.deepEqual(page.proofs, []);
});

test("the login switch may send exactly one login choice, and records no proof", async () => {
    const page = clickPage({ screen: "sheet-prepared" });
    await page.S.click(
        page.control("Start LoopZ at login.", {
            role: "switch",
            onClick: page.sends("login-choice"),
        }),
    );
    assert.deepEqual(page.proofs, []);
    for (const steps of [["cancel"], ["login-choice", "continue"]]) {
        const other = clickPage({ screen: "sheet-prepared" });
        await assert.rejects(
            other.S.click(
                other.control("Start LoopZ at login.", {
                    role: "switch",
                    onClick: other.sends(...steps),
                }),
            ),
            /but declares no data-act/,
            steps.join(),
        );
    }
});

test("an untagged control is judged by what it was when clicked, even if the click replaces the node", async () => {
    const page = clickPage({ screen: "sheet" });
    await assert.rejects(
        page.S.click(
            page.control("Show logs", {
                onClick: page.sends("cancel"),
                reuse: "cancel", // afterwards the node is outside the region and reads data-act=cancel
            }),
        ),
        /sent \[cancel\] but declares no data-act/,
    );
    // And a tagged control that is replaced by the click is still held to its own expectation.
    const tagged = clickPage({ screen: "recovery" });
    await assert.rejects(
        tagged.S.click(
            tagged.control("Recover", {
                act: "recover",
                onClick: tagged.sends("cancel"),
                reuse: "cancel",
            }),
        ),
        /expected exactly \[recover\]/,
    );
    assert.deepEqual([...page.proofs, ...tagged.proofs], []);
});

test("a control without data-act inside the screen must not send an identity request", async () => {
    const page = clickPage({ screen: "sheet" });
    await assert.rejects(
        page.S.click(
            page.control("Show logs", { onClick: page.sends("cancel") }),
        ),
        /sent \[cancel\] but declares no data-act/,
    );
    assert.deepEqual(page.proofs, []);
});

for (const locale of LOCALES)
    test(`Keep it off must send the login choice and then continue (${locale})`, async () => {
        const run = async (steps) => {
            const page = clickPage({ screen: "login-approval", locale });
            const outcome = page.S.click(
                page.control("Keep it off", {
                    act: "keep-off",
                    onClick: page.sends(...steps),
                }),
            );
            return { page, outcome };
        };
        const { page, outcome } = await run(["login-choice", "continue"]);
        await outcome;
        assert.deepEqual(page.proofs, ["login-approval"]);
        // A missing continuation, a different order and an extra request all fail.
        for (const steps of [
            ["login-choice"],
            ["continue", "login-choice"],
            ["login-choice", "continue", "ask:microphone"],
        ]) {
            const attempt = await run(steps);
            await assert.rejects(
                attempt.outcome,
                /expected exactly \[login-choice, continue\]/,
                steps.join(),
            );
            assert.deepEqual(attempt.page.proofs, [], steps.join());
        }
    });

test("prepared restoration debt requires recover in the smoke action oracle", async () => {
    const page = clickPage({
        screen: "sheet-prepared",
        phase: "prepared",
        debt: true,
    });
    await page.S.click(
        page.control("Update LoopZ", {
            act: "update",
            onClick: page.sends("recover"),
        }),
    );
    const wrong = clickPage({
        screen: "sheet-prepared",
        phase: "prepared",
        debt: true,
    });
    await assert.rejects(
        wrong.S.click(
            wrong.control("Update LoopZ", {
                act: "update",
                onClick: wrong.sends("continue"),
            }),
        ),
        /expected exactly \[recover\]/,
    );
});
test("Update follows the saved record's phase: continue, or recover for an interrupted update", async () => {
    const send = {
        prepared: "continue",
        "account-pending": "continue",
        "": "continue",
        requesting: "recover",
        committed: "recover",
    };
    for (const [phase, expected] of Object.entries(send)) {
        const other = expected === "continue" ? "recover" : "continue";
        const right = clickPage({ screen: "sheet-prepared", phase });
        await right.S.click(
            right.control("Update LoopZ", {
                act: "update",
                onClick: right.sends(expected),
            }),
        );
        assert.deepEqual(right.proofs, ["sheet-prepared"], phase);
        const wrong = clickPage({ screen: "sheet-prepared", phase });
        await assert.rejects(
            wrong.S.click(
                wrong.control("Update LoopZ", {
                    act: "update",
                    onClick: wrong.sends(other),
                }),
            ),
            new RegExp(`expected exactly \\[${expected}\\]`),
            phase,
        );
        assert.deepEqual(wrong.proofs, [], phase);
    }
});

test("dismissing the success banner sends nothing, proves nothing, and may not send anything", async () => {
    const quiet = clickPage({ screen: "success" });
    await quiet.S.click(quiet.control("Done", { act: "done" }));
    assert.deepEqual(quiet.proofs, []);
    const noisy = clickPage({ screen: "success" });
    await assert.rejects(
        noisy.S.click(
            noisy.control("Done", {
                act: "done",
                onClick: noisy.sends("continue"),
            }),
        ),
        /expected exactly \[\]/,
    );
});
