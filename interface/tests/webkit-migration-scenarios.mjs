// WebKit scenarios for the identity migration screens (WP7). The fixture bridge
// records every request and answers identity-migration with the envelope's
// current snapshot; no helper, Login Item or consent operation runs.
const stepsOf = (statuses) =>
    [
        "setup-helper",
        "pending-account",
        "target-login",
        "consent",
        "helper-migration",
        "retire-legacy",
        "rollback",
    ].map((id, index) => ({ id, status: statuses[index] || "pending" }));
const base = (state, extra = {}, result) => ({
    version: 1,
    state,
    busy: false,
    loginChoice: "on",
    legacyLoginKnown: false,
    requiredConsent: [],
    consent: {},
    consentWaived: {},
    steps: stepsOf([]),
    ...(result ? { result } : {}),
    ...extra,
});
const prepared = {
    legacyLoginKnown: false,
    legacyLoginObserved: "not-registered",
    requiredConsent: ["microphone", "application-capture"],
    steps: stepsOf(["done", "done", "done", "waiting"]),
};
// [name, snapshot, probe state, editor connected to a live Engine]
export const screens = [
    [
        "check-progress",
        base("migrating", {
            busy: true,
            progress: { phase: "checking-update", elapsed: 12 },
        }),
        "",
        true,
    ],
    [
        "unknown-checked-idle",
        base(
            "outcome-unknown",
            {
                pendingPhase: "requesting",
                outcomeUnknown: true,
                recoveryCheckedIdle: true,
            },
            { ok: false, code: "maintenance-timeout" },
        ),
        "",
        true,
    ],
    [
        "helper-unavailable",
        base(
            "outcome-unknown",
            { pendingPhase: "requesting", outcomeUnknown: true },
            { ok: false, code: "helper-unavailable" },
        ),
        "",
        true,
    ],
    [
        "interrupted",
        base(
            "audio-not-ready",
            { pendingPhase: "prepared", interrupted: true },
            {
                ok: false,
                code: "audio-not-ready",
                audioDefaultsPreserved: true,
            },
        ),
        "",
        true,
    ],

    [
        "unknown-outcome",
        base(
            "recovery-required",
            {
                pendingPhase: "requesting",
                outcomeUnknown: true,
                failedAttempt: { attemptCount: 1 },
                steps: stepsOf([
                    "done",
                    "done",
                    "done",
                    "done",
                    "waiting",
                    "pending",
                    "waiting",
                ]),
            },
            {
                ok: false,
                code: "maintenance-timeout",
                audioDefaultsPreserved: false,
            },
        ),
        "",
        true,
    ],
    [
        "finish-restoring",
        base("restore-check-required", {
            pendingPhase: "prepared",
            audioRestoreRequired: true,
            restoreCheckRequired: true,
            steps: stepsOf([
                "done",
                "done",
                "done",
                "done",
                "pending",
                "pending",
                "waiting",
            ]),
        }),
        "",
        true,
    ],
    [
        "activation-defaults-warning",
        base(
            "activation-required",
            {
                pendingPhase: "prepared",
                steps: stepsOf(["done", "done", "done", "done", "waiting"]),
            },
            {
                ok: false,
                activationRequired: true,
                audioDefaultsPreserved: false,
            },
        ),
        "",
        true,
    ],
    [
        "complete-defaults-warning",
        base("complete", {}, { ok: true, audioDefaultsPreserved: false }),
        "",
        true,
    ],
    [
        "shared-account-needs-finish",
        base(
            "legacy-items-remain",
            {},
            { ok: true, sharedSetup: true, legacyItemsRemain: true },
        ),
        "account-finish-required",
        true,
    ],
    [
        "shared-defaults-warning",
        base(
            "legacy-items-remain",
            {},
            {
                ok: true,
                sharedSetup: true,
                legacyItemsRemain: true,
                audioDefaultsRestorationCancelled: true,
            },
        ),
        "",
        true,
    ],
    [
        "audio-restart-required",
        base(
            "audio-not-ready",
            {
                pendingPhase: "prepared",
                failedAttempt: { attemptCount: 1 },
                steps: stepsOf(["done", "done", "done", "done", "waiting"]),
            },
            {
                ok: false,
                code: "audio-not-ready",
                restartRequired: true,
                legacyServicesRestored: true,
                savedGraphPreserved: true,
                audioDefaultsPreserved: false,
            },
        ),
        "",
        true,
    ],
    [
        "audio-unknown-boot",
        base(
            "audio-not-ready",
            {
                pendingPhase: "requesting",
                audioRestoreRequired: true,
                restartCheckAvailable: true,
                failedAttempt: { attemptCount: 2 },
            },
            {
                ok: false,
                code: "audio-not-ready",
                restartRequired: true,
                legacyServicesRestored: true,
                savedGraphPreserved: true,
                audioDefaultsPreserved: false,
            },
        ),
        "",
        true,
    ],
    [
        "audio-slow-capped",
        base(
            "audio-not-ready",
            {
                pendingPhase: "requesting",
                audioRestoreRequired: true,
                failedAttempt: { attemptCount: 2 },
                steps: stepsOf(["done", "done", "done", "done", "waiting"]),
            },
            {
                ok: false,
                code: "audio-not-ready",
                audioDefaultsPreserved: false,
            },
        ),
        "",
        true,
    ],
    [
        "legacy-items-remain",
        base(
            "legacy-items-remain",
            {},
            { ok: true, accountCommitted: true, legacyItemsRemain: true },
        ),
        "",
        true,
    ],
    ["restored", base("identity-restored", {}, { ok: true }), "", false],
    [
        "rolled-back",
        base("update-rolled-back", {
            pendingPhase: "prepared",
            failedAttempt: {
                version: 1,
                cause: "validation device was not visible",
                attemptCount: 1,
            },
        }),
        "",
        false,
    ],
    [
        "rollback-debt",
        base(
            "legacy-reload-required",
            {
                pendingPhase: "requesting",
                failedAttempt: {
                    version: 1,
                    cause: "saved graph reconnecting",
                    attemptCount: 1,
                },
            },
            { activationRequired: true, rollbackCompleted: true },
        ),
        "",
        false,
    ],
    [
        "retry-cap",
        base("update-rolled-back", {
            pendingPhase: "prepared",
            failedAttempt: {
                version: 1,
                cause: "validation device was not visible",
                attemptCount: 2,
            },
        }),
        "",
        false,
    ],
    [
        "audio-not-ready",
        base("audio-not-ready", { pendingPhase: "prepared" }),
        "",
        false,
    ],
    [
        "reload-progress",
        base("migrating", {
            busy: true,
            progress: { phase: "audio-restarting", elapsed: 35 },
            steps: stepsOf(["done", "done", "done", "done", "running"]),
        }),
        "",
        false,
    ],
    ["required", base("idle"), "identity-migration-required", false],
    [
        "required-device-warning",
        base("idle", { deviceUidGeneration: "target" }),
        "consent-reprompt-expected",
        false,
    ],
    [
        "sheet-prepared",
        base(
            "awaiting-choices",
            {
                ...prepared,
                consent: { microphone: "unverified" },
                consentWaived: { "application-capture": true },
            },
            { otherAccountsLegacyDormant: ["ben"] },
        ),
        "consent-reprompt-expected",
        false,
    ],
    [
        "consent-pending",
        base("awaiting-choices", { ...prepared, legacyLoginKnown: true }),
        "consent-reprompt-expected",
        false,
    ],
    [
        "consent-allowed",
        base("awaiting-choices", {
            ...prepared,
            legacyLoginKnown: true,
            consent: {
                microphone: "authorized",
                "application-capture": "authorized",
            },
        }),
        "consent-reprompt-expected",
        false,
    ],
    [
        "sheet-denied",
        base("awaiting-choices", {
            ...prepared,
            consent: {
                microphone: "denied",
                "application-capture": "authorized",
            },
        }),
        "consent-reprompt-expected",
        false,
    ],
    [
        "busy",
        base("migrating", {
            busy: true,
            steps: stepsOf(["done", "done", "done", "done", "running"]),
        }),
        "consent-reprompt-expected",
        false,
    ],
    [
        "other-account-active",
        base(
            "other-account-active",
            {},
            {
                ok: false,
                code: "other-account-active",
                otherAccountsLegacyActive: ["ana", "ben"],
            },
        ),
        "consent-reprompt-expected",
        false,
    ],
    [
        "waiver-required",
        base(
            "consent-reprompt-expected",
            {
                ...prepared,
                requiredConsent: ["microphone"],
            },
            {
                ok: false,
                consentWaiverRequired: true,
                requiredConsentWaivers: ["microphone"],
            },
        ),
        "consent-reprompt-expected",
        false,
    ],
    [
        "consent-rolled-back",
        base(
            "consent-reprompt-expected",
            { requiredConsent: ["microphone"] },
            { ok: false, rollbackCompleted: true },
        ),
        "consent-reprompt-expected",
        false,
    ],
    [
        "account-finish",
        base(
            "account-finish-required",
            {},
            { ok: false, code: "account-finish-required" },
        ),
        "account-finish-required",
        false,
    ],
    [
        "recovery",
        base("recovery-required", {}, { ok: false }),
        "identity-recovery-required",
        false,
    ],
    ["recovered", base("identity-recovered", {}, { ok: false }), "", false],
    [
        "activation-required",
        base("identity-recovered", {}, { ok: false, activationRequired: true }),
        "",
        false,
    ],
    ["committed-pending-proof", base("committed-pending-proof"), "", false],
    [
        "final-notice",
        base("legacy-component-untrusted", {}, { ok: false }),
        "",
        false,
    ],
    [
        "failed",
        base(
            "repair-payload-unavailable",
            {},
            { ok: false, code: "repair-payload-unavailable" },
        ),
        "",
        false,
    ],
    [
        "login-approval",
        base(
            "login-item-approval-required",
            { loginObserved: "needs-approval" },
            {
                ok: false,
                accountCommitted: true,
                code: "login-item-approval-required",
            },
        ),
        "",
        true,
    ],
    [
        "login-unavailable",
        base(
            "login-item-unavailable",
            {},
            { ok: true, code: "login-item-unavailable" },
        ),
        "",
        true,
    ],
    [
        "success",
        base(
            "complete",
            {},
            {
                ok: true,
                identityMigrated: true,
                consentRepromptExpected: true,
                forwardOnly: true,
                preservedUserEdits: [
                    "/Users/ana/Library/Application Support/LoopZ/routes.json.identity-edit-1A2B",
                ],
                otherAccountsLegacyDormant: ["ben"],
            },
        ),
        "",
        true,
    ],
    [
        "retirement-pending",
        base(
            "retirement-pending",
            {},
            { ok: true, code: "legacy-helper-retirement-pending" },
        ),
        "",
        true,
    ],
];

const helpers = `
const checks = [];
const check = (condition, description) => { if (!condition) throw new Error(description + " :: " + document.body.innerText.slice(0, 1200)); checks.push(description); };
const until = async predicate => {
    const end = performance.now() + 10000;
    while (!await predicate()) {
        if (performance.now() > end) throw new Error(JSON.stringify({checks, body: document.body.innerText.slice(0, 1800)}));
        await new Promise(resolve => setTimeout(resolve, 20));
    }
};
const canonical = value => Array.isArray(value) ? value.map(canonical) : value && typeof value === "object" ? Object.fromEntries(Object.keys(value).sort().map(key => [key, canonical(value[key])])) : value;
const same = (a, b) => JSON.stringify(canonical(a)) === JSON.stringify(canonical(b));
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const state = () => window.webkit.messageHandlers.loopz.postMessage({version: 1, operation: "state"});
const fixture = envelope => window.webkit.messageHandlers.fixture.postMessage({operation: "replace-envelope", envelope});
const commands = () => window.webkit.messageHandlers.fixture.postMessage({operation: "commands"});
const migrationCommands = async () => (await commands()).filter(command => command.operation === "identity-migration" && command.request?.action !== "status").map(command => command.request);
const button = name => [...document.querySelectorAll("button")].find(item => item.textContent.trim() === name);
const text = () => document.body.innerText;
// Click a button only once it is rendered and enabled (optionally inside a named screen):
// the page applies a replaced envelope on its next poll, so a fixed sleep is a race under load.
const press = async (name, where) => {
    await until(() => (!where || screen(where)) && button(name) && !button(name).disabled);
    button(name).click();
};
const installedParts = () => ({checked: true, maintenanceAvailable: true, components: Object.fromEntries(["engine", "driver", "service"].map(id => [id, {state: "installed", detail: ""}]))});
const screen = name => document.querySelector('[data-screen="' + name + '"]');
`;

export const beforeMigrationReload = `${helpers}
await until(() => button("Settings"));
localStorage.setItem("loopz-tour-v1", "seen");
const live = await state();
const saved = live.snapshot.document;
const legacy = (migration, probe, connected = false) => {
    const envelope = structuredClone(live);
    envelope.identityMigration = migration;
    envelope.installation = installedParts();
    if (probe) envelope.installation.identityMigrationState = probe;
    envelope.connection = {connected, ready: connected};
    if (!connected) envelope.snapshot = null;
    return envelope;
};
const show = async (migration, probe, name, connected = false) => {
    await fixture(legacy(migration, probe, connected));
    await sleep(400);
    await until(() => screen(name));
};
const screens = ${JSON.stringify(screens)};
const find = name => screens.find(entry => entry[0] === name);

// 1. Gate-ON legacy install: the finish screen replaces the empty device list.
await show(...[find("required")[1], find("required")[2], "sheet"]);
check(text().includes("Finish updating LoopZ. Your audio keeps playing with the previous version until you do."), "The finish screen states that audio keeps playing");
check(!text().includes("Your audio workspace") && !text().includes("Create your first device"), "The finish screen replaces the empty device list");
check(!text().includes("Finish LoopZ setup") && !text().includes("Connecting to LoopZ"), "Generic setup banners stay out of the way");
check(!text().includes("Select your LoopZ devices again"), "Default KEEP shows no device warning");
await sleep(500);
check((await migrationCommands()).length === 0, "Showing a state sends no request");

// 2. Continue prepares with the visible switch value, once.
button("Continue").click();
await until(async () => (await migrationCommands()).length === 1);
let sent = await migrationCommands();
check(same(sent[0], {action: "prepare", loginChoice: "on", accountFinish: false}), "Continue sends one prepare with the login choice");
await show(find("sheet-prepared")[1], "consent-reprompt-expected", "sheet-prepared");
check(text().includes("We could not read your previous setting."), "An unreadable previous login setting is explained after prepare");
check(text().includes("Other accounts on this Mac need to open LoopZ once"), "Dormant accounts are noted");
check(button("Update LoopZ").disabled, "Update is disabled while a required kind is neither allowed nor waived");
check(text().includes("Couldn't verify") && !text().includes("Not allowed"), "Unverified is not presented as denied");
check(button("Try again") && !text().includes("Open settings"), "Unverified offers Try again and no denial path");
await sleep(500);
check((await migrationCommands()).length === 1, "A new state does not send another request by itself");
button("Try again").click();
await until(async () => (await migrationCommands()).length === 2);
sent = await migrationCommands();
check(same(sent[1], {action: "ask", kind: "microphone"}), "Try again asks only the microphone kind");

// 3. A per-kind waiver, then update (no activation without its own click).
const ready = structuredClone(find("sheet-prepared")[1]);
ready.consent = {microphone: "unverified"};
ready.consentWaived = {microphone: true, "application-capture": true};
await show(ready, "consent-reprompt-expected", "sheet-prepared");
check(!button("Update LoopZ").disabled, "Update unlocks once every required kind is allowed or waived");
button("Update LoopZ").click();
await until(async () => (await migrationCommands()).length === 3);
sent = await migrationCommands();
check(same(sent[2], {action: "continue", allowActivation: false}), "Update continues without allowing activation");

// 4. Final states wait for a click. Nothing re-runs.
for (const name of ["other-account-active", "waiver-required", "account-finish", "recovery", "committed-pending-proof", "failed"]) {
    const entry = find(name);
    await show(entry[1], entry[2], name === "failed" ? "failed" : entry[0] === "waiver-required" ? "sheet-prepared" : name);
    await sleep(350);
    check((await migrationCommands()).length === 3, name + " does not rerun by itself");
}
check(!text().includes("repair-payload-unavailable") && !text().includes("Repair"), "An unreachable code never shows its name or a Repair action");
let entry = find("other-account-active");
await show(entry[1], entry[2], "other-account-active");
check(text().includes("Sign out of ana, ben or quit LoopZ there, then try again."), "Other active accounts are named from structured fields");
button("Try again").click();
await until(async () => (await migrationCommands()).length === 4);
check((await migrationCommands())[3].action === "continue", "Try again is an explicit continue");
entry = find("recovery");
await show(entry[1], entry[2], "recovery");
button("Recover").click();
await until(async () => (await migrationCommands()).length === 5);
check(same((await migrationCommands())[4], {action: "recover", allowActivation: false}), "Recover sends one recover");
entry = find("activation-required");
await show(entry[1], entry[2], "activation-required");
await sleep(350);
check((await migrationCommands()).length === 5, "Activation waits for its own click");
button("Reload audio").click();
await until(async () => (await migrationCommands()).length === 6);
check(same((await migrationCommands())[5], {action: "recover", allowActivation: true}), "Reload audio sends the explicit activation");

// 5. Login Items approval after commit keeps the editor usable.
entry = find("login-approval");
await show(entry[1], entry[2], "login-approval", true);
check(text().includes("Allow LoopZ in Login Items to start it at login.") && button("Open Login Items & Extensions") && button("Continue") && button("Keep it off"), "Login Items approval offers settings, Continue and continue without start at login");
check(!screen("sheet") && text().includes("Routing"), "Login Items approval does not block the routing editor");
button("Keep it off").click();
await until(async () => (await migrationCommands()).length === 8);
sent = await migrationCommands();
check(sent[6].action === "login-choice" && sent[6].loginChoice === "off" && sent[7].action === "continue", "Keep it off records off, then continues");
await fixture({...legacy(entry[1], entry[2], true), identityReply: {ok: false, code: "busy", detail: "fixture busy"}});
await press("Continue", "login-approval");
await until(() => document.querySelector('[data-screen="login-approval"] [role="alert"]'));
check(text().includes("LoopZ could not finish the update. Show logs for details."), "Banner refusal is visible");

// 5b. Review fixes: recorded login choice, Ask cancellation, one request per click.
const base_ = state => ({version: 1, state, busy: false, loginChoice: "on", legacyLoginKnown: false, requiredConsent: [], consent: {}, consentWaived: {}, steps: []});
const since = async start => (await migrationCommands()).slice(start);
let mark = (await migrationCommands()).length;
for (const name of ["recovered", "failed", "consent-rolled-back", "account-finish"]) {
    const entry = structuredClone(find(name));
    entry[1].loginChoice = "off";
    await show(entry[1], entry[2], name);
    const label = ["account-finish", "recovered"].includes(name) ? "Continue" : "Try again";
    button(label).click();
    await until(async () => (await since(mark)).length === 1);
    const request = (await since(mark))[0];
    check(request.action === (name === "account-finish" ? "continue" : "prepare") && (request.action === "continue" || request.loginChoice === "off"), name + " keeps the recorded login choice off");
    mark += 1;
}
// Account finish without a pending file goes through the sheet and its switch.
await show(base_("idle"), "account-finish-required", "sheet");
check(text().includes("Finish the update for this account."), "Account finish opens the sheet");
document.querySelector('[role="switch"]').click();
await press("Continue");
await until(async () => (await since(mark)).length === 1);
check(same((await since(mark))[0], {action: "prepare", loginChoice: "off", accountFinish: true}), "Account finish sends the switch the user chose");
mark += 1;
// A slow prepare can publish its prepared state before its reply arrives.
await fixture({...legacy(base_("idle"), "identity-migration-required"), identityReplyDelay: 2});
await press("Continue");
await until(async () => (await since(mark)).length === 1);
await fixture({...legacy(find("sheet-prepared")[1], "consent-reprompt-expected"), identityReplyDelay: 0});
await sleep(400);
check(button("Try again").disabled, "Prepared state remains locked while prepare reply is pending");
await sleep(2100);
check(!button("Try again").disabled, "Prepare reply releases the lock after the state was published");
button("Try again").click();
await until(async () => (await since(mark)).length === 2);
check(same((await since(mark))[1], {action: "ask", kind: "microphone"}), "Ask reaches bridge after slow prepare");
mark += 2;
// A consent prompt can legitimately outlive ten seconds while native is busy.
const longAsk = structuredClone(find("sheet-prepared")[1]);
longAsk.consent = {};
longAsk.consentWaived = {};
await fixture({...legacy(longAsk, "identity-migration-required"), identityReplyDelay: 12});
await press("Allow");
await until(async () => (await since(mark)).length === 1);
const longAsking = {...longAsk, state: "asking-consent", busy: true};
await fixture({...legacy(longAsking, "identity-migration-required"), identityReplyDelay: 0});
await sleep(10500);
check(document.querySelector("[data-screen=busy]"), "Long Ask stays busy without a premature warning");
check(!document.querySelector('[role="alert"]'), "Long Ask has no timeout error while native is busy");
const longAllowed = {...longAsk, consent: {microphone: "authorized"}};
await fixture({...legacy(longAllowed, "identity-migration-required"), identityReplyDelay: 0});
await sleep(2100);
check(!document.querySelector('[role="alert"]'), "Successful Ask clears any error");
mark += 1;
// A helper migration may also legitimately remain busy past ten seconds.
const readyLong = {...longAsk, requiredConsent: ["microphone"], consent: {microphone: "authorized"}};
await fixture({...legacy(readyLong, "identity-migration-required"), identityReplyDelay: 12});
await press("Update LoopZ");
await until(async () => (await since(mark)).length === 1);
await fixture({...legacy({...readyLong, state: "migrating", busy: true}, "identity-migration-required"), identityReplyDelay: 0});
await sleep(10500);
check(text().includes("Updating audio components. This can take up to a minute."), "Long update shows phase progress");
check(!document.querySelector('[role="alert"]'), "Long update has no timeout error while native is busy");
await fixture({...legacy(base_("complete"), "", true), identityReplyDelay: 0});
await sleep(2100);
check(!document.querySelector('[role="alert"]'), "Successful update clears any error");
mark += 1;
// Continue after commit can wait for the helper status before retiring.
for (const name of ["login-approval", "committed-pending-proof"]) {
    const pendingEntry = structuredClone(find(name));
    await fixture({...legacy(pendingEntry[1], pendingEntry[2], name === "login-approval"), identityReplyDelay: 12});
    await press("Continue");
    await until(async () => (await since(mark)).length === 1);
    await fixture({...legacy({...pendingEntry[1], state: "retiring", busy: true}, pendingEntry[2]), identityReplyDelay: 0});
    await sleep(10500);
    check(!document.querySelector('[role="alert"]'), name + " delayed status has no timeout error");
    check(text().includes("Show logs"), name + " delayed status offers logs");
    await fixture({...legacy(base_("complete"), "", true), identityReplyDelay: 0});
    await sleep(2100);
    check(!document.querySelector('[role="alert"]'), name + " status success has no error");
    mark += 1;
}
// Display timeout retains ownership until the actual delayed response settles.
await fixture({...legacy(find("sheet-prepared")[1], "consent-reprompt-expected"), identityReplyDelay: 15});
await press("Try again");
await until(async () => (await since(mark)).length === 1);
await sleep(10300);
await until(() => document.querySelector('[role="alert"]'));
check(document.querySelector('[role="alert"]'), "Timeout displays an inline error");
check(document.querySelector('.lz-mig-consent button').disabled, "Display timeout retains the actual pending request lock");
document.querySelector('[role="alert"] button').click();
check((await since(mark)).length === 1, "A click after display timeout cannot duplicate the pending request");
check(document.querySelector('[role="alert"]').textContent.includes("Show logs"), "Timeout offers logs");
window.dispatchEvent(new ErrorEvent("error", {message: "fixture page error"}));
window.dispatchEvent(new PromiseRejectionEvent("unhandledrejection", {promise: Promise.resolve(), reason: "fixture rejection"}));
await sleep(300);
const pageLogs = (await window.webkit.messageHandlers.loopz.postMessage({version: 1, operation: "logs.get"})).entries;
check(pageLogs.some(entry => entry.line.includes("identity request timed out")), "Timeout is recorded in AppLog");
check(pageLogs.some(entry => entry.line.includes("fixture page error")), "Window error is recorded in AppLog");
check(pageLogs.some(entry => entry.line.includes("fixture rejection")), "Unhandled rejection is recorded in AppLog");
await fixture({...legacy(find("sheet-prepared")[1], "consent-reprompt-expected"), identityReplyDelay: 0});
await until(() => !document.querySelector('.lz-mig-consent button').disabled);
check(!document.querySelector('.lz-mig-consent button').disabled, "Actual settlement releases the pending request lock");
document.querySelector('[role="alert"] button').click();
await until(async () => (await since(mark)).length === 2);
check((await since(mark))[1].action === "ask", "Retry explicitly sends the failed action again");
mark += 2;
await sleep(5000);
await fixture({...legacy(find("sheet-prepared")[1], "identity-migration-required"), identityReply: {ok: false, code: "busy", detail: "fixture refusal"}});
await press("Try again");
await until(() => document.querySelector('[role="alert"]'));
await fixture({...legacy({...find("sheet-prepared")[1], state: "asking-consent", busy: true}, "identity-migration-required")});
await until(() => !document.querySelector('[role="alert"]'));
checks.push("State change clears a previous error");
mark += 1;
// Double click is one request, and the pending state disables the actions.
await show(base_("idle"), "identity-migration-required", "sheet");
button("Continue").click();
button("Continue").click();
await sleep(300);
check((await since(mark)).length === 1, "A double click sends exactly one request");
mark += 1;
const asking = structuredClone(find("sheet-prepared")[1]);
asking.consent = {};
asking.consentWaived = {};
await fixture({...legacy(asking, "consent-reprompt-expected"), identityReplyDelay: 1.2});
await press("Allow");
await until(async () => (await since(mark)).length === 1);
await sleep(150);
check([...document.querySelectorAll("button")].filter(item => ["Allow", "Try again"].includes(item.textContent.trim())).every(item => item.disabled), "Pending disables the Ask buttons");
const asked = structuredClone(asking);
asked.state = "asking-consent";
asked.busy = true;
await fixture({...legacy(asked, "consent-reprompt-expected"), identityReplyDelay: 0});
await sleep(400);
check(!button("Cancel").disabled, "Cancel is enabled while an Ask is outstanding");
button("Cancel").click();
button("Cancel").click();
await sleep(400);
const log = await since(mark);
check(log.length === 2 && log[0].action === "ask" && log[1].action === "cancel", "Cancel sends exactly one cancel during an Ask");
mark += 2;
// Paths appear only inside the exact preserved-copy sentence.
const done = find("success");
await show(done[1], done[2], "success", true);
const sentence = "LoopZ kept a copy of a mix you changed during the update: " + done[1].result.preservedUserEdits[0] + ".";
check(text().includes(sentence), "The preserved copy sentence is shown exactly");
check(!text().replace(sentence, "").includes("/Users"), "No other text names a path");
// Focus: the sheet takes it, Show logs gets it back, and closing leaves none on the body.
await show(find("required")[1], "identity-migration-required", "sheet");
check(document.activeElement && document.activeElement !== document.body, "The sheet takes focus");
const logsLink = button("Show logs");
logsLink.focus();
logsLink.click();
await until(() => document.querySelector('[role="dialog"]'));
(button("Done") || button("Close")).click();
await until(() => !document.querySelector('[role="dialog"]'));
await until(() => document.activeElement?.textContent?.trim() === "Show logs");
checks.push("Closing Logs returns focus to Show logs");
await fixture(legacy(null, "", true));
await until(() => !document.querySelector("[data-screen]"));
await sleep(200);
check(document.activeElement && document.activeElement !== document.body, "Focus is not left on the body after the sheet closes");

// 5c. Recover without a pending file: structured error, no state change.
await show(find("recovery")[1], find("recovery")[2], "recovery");
mark = (await migrationCommands()).length;
await fixture({...legacy(find("recovery")[1], find("recovery")[2]), identityReply: {ok: false, code: "identity-recovery-record-missing", field: "request", detail: "/Users/ana/x"}});
await press("Recover");
await until(() => text().includes("LoopZ could not find the record of the interrupted update. Quit LoopZ and open it again to continue."));
check(text().includes("An update was interrupted. Recover to continue."), "The missing-record state keeps the interrupted-update copy");
check(!button("Recover") && !button("Try again") && button("Show logs"), "No automatic retry: Recover is gone and Show logs is offered");
check(!text().includes("identity-recovery-record-missing") && !text().includes("/Users/ana"), "The code and detail stay out of the screen");
await sleep(500);
check((await since(mark)).length === 1 && (await since(mark))[0].action === "recover", "The missing record is not retried by itself");
await fixture(legacy(find("recovery")[1], find("recovery")[2]));
await show(find("required")[1], "identity-migration-required", "sheet");
check(!text().includes("could not find the record"), "A new state clears the missing-record message");

// 5d. Per-kind accessibility and real Skip/Allow clicks.
const pendingState = find("consent-pending")[1];
const byLabel = label => document.querySelector('[aria-label="' + label + '"]');
const liveOf = kind => document.querySelector('[data-kind="' + kind + '"] [role="status"]');
const kinds = ["microphone", "application-capture"];
await show(pendingState, "consent-reprompt-expected", "sheet-prepared");
for (const kind of kinds) {
    const group = document.querySelector('[role="group"][data-kind="' + kind + '"]');
    check(group && document.getElementById(group.getAttribute("aria-labelledby"))?.textContent.trim() === (kind === "microphone" ? "Microphone" : "App audio"), kind + " row is a group named by its heading");
}
check(byLabel("Allow microphone") && byLabel("Allow app audio") && byLabel("Skip microphone for now") && byLabel("Skip app audio for now"), "Buttons carry kind-specific accessible names");
check(byLabel("Allow microphone").textContent.trim() === "Allow" && byLabel("Skip app audio for now").textContent.trim() === "Skip for now", "Visible captions stay short");
check(liveOf("microphone").getAttribute("aria-live") === "polite" && liveOf("microphone").textContent.trim() === "Microphone: Not asked yet", "Each row has a polite live region naming kind and state");
// Skip microphone: one waive, double-click safe, the other kind untouched.
mark = (await migrationCommands()).length;
byLabel("Skip microphone for now").click();
byLabel("Skip microphone for now")?.click();
await sleep(400);
let sentNow = await since(mark);
check(sentNow.length === 1 && same(sentNow[0], {action: "waive", kind: "microphone"}), "Skip microphone sends exactly one waive for microphone, even on a double click");
mark += 1;
const micSkipped = structuredClone(pendingState);
micSkipped.consentWaived = {microphone: true};
await show(micSkipped, "consent-reprompt-expected", "sheet-prepared");
check(liveOf("microphone").textContent.trim() === "Microphone: Skipped", "The live region announces Skipped for the microphone");
check(liveOf("application-capture").textContent.trim() === "App audio: Not asked yet" && byLabel("Skip app audio for now") && !byLabel("Skip microphone for now"), "App audio is unaffected by skipping the microphone");
// Skip app audio separately.
byLabel("Skip app audio for now").click();
byLabel("Skip app audio for now")?.click();
await sleep(400);
sentNow = await since(mark);
check(sentNow.length === 1 && same(sentNow[0], {action: "waive", kind: "application-capture"}), "Skip app audio sends exactly one waive for application-capture");
mark += 1;
const bothSkipped = structuredClone(micSkipped);
bothSkipped.consentWaived = {microphone: true, "application-capture": true};
await show(bothSkipped, "consent-reprompt-expected", "sheet-prepared");
check(liveOf("application-capture").textContent.trim() === "App audio: Skipped", "The live region announces Skipped for app audio");
// Allow: one ask per click, double-click safe, pending disables every row.
await fixture({...legacy(pendingState, "consent-reprompt-expected"), identityReplyDelay: 1.0});
await sleep(400);
mark = (await migrationCommands()).length;
byLabel("Allow app audio").click();
byLabel("Allow app audio").click();
await sleep(200);
check([byLabel("Allow microphone"), byLabel("Allow app audio"), byLabel("Skip microphone for now"), byLabel("Skip app audio for now")].every(button => button.disabled), "Pending disables Allow and Skip on every row");
await sleep(1200);
sentNow = await since(mark);
check(sentNow.length === 1 && same(sentNow[0], {action: "ask", kind: "application-capture"}), "Allow sends exactly one ask for its own kind, even on a double click");
check(![byLabel("Allow microphone"), byLabel("Skip microphone for now")].some(button => button.disabled), "The rows are usable again once the request settles");
// Live region follows a status change (unverified, then denied).
const states = [["unverified", "Microphone: Couldn't verify"], ["denied", "Microphone: Not allowed"], ["authorized", "Microphone: Allowed"]];
for (const [status, expected] of states) {
    const next = structuredClone(pendingState);
    next.consent = {microphone: status};
    await fixture({...legacy(next, "consent-reprompt-expected"), identityReplyDelay: 0});
    await until(() => liveOf("microphone")?.textContent.trim() === expected);
    checks.push("Live region announces " + expected);
}
await fixture({...legacy(pendingState, "consent-reprompt-expected"), identityReplyDelay: 0});
await sleep(300);

// 6. Settings row: on, needs approval, off.
const rows = [[{registered: true, available: true}, "On"], [{registered: false, requiresApproval: true, available: true}, "Needs approval"], [{registered: false, available: true}, "Off"]];
button("Settings").click();
await until(() => document.querySelector('[role="dialog"]'));
for (const [login, label] of rows) {
    const envelope = legacy(null, "", true);
    delete envelope.identityMigration;
    envelope.background = {...(envelope.background || {}), login};
    await fixture(envelope);
    await until(() => [...document.querySelectorAll(".lz-setting-row")].some(row => row.textContent.includes("Start routing at login") && row.textContent.includes(label)));
    checks.push("Settings start at login row shows " + label);
}
const activeSettings = legacy(base_("awaiting-choices"), "identity-migration-required", true);
activeSettings.identityMigration.pendingPhase = "prepared";
activeSettings.background = {...(activeSettings.background || {}), login: {registered: true, available: true}};
await fixture(activeSettings);
await until(() => [...document.querySelectorAll(".lz-setting-row")].some(row => row.textContent.includes("Start routing at login") && row.querySelector('[role="switch"]')?.disabled));
checks.push("Settings login switch is disabled during migration");
button("Done").click();
await until(() => !document.querySelector('[role="dialog"]'));
await fixture(legacy(null, "", true));
await until(() => !document.querySelector("[data-screen]"));
check(!document.querySelector("[data-screen]"), "Gate-off state shows no migration screen");
check(same((await state()).snapshot.document, saved), "The migration screens never touch saved routing");
return {checks};
`;

const shots = (language) => `${helpers}
await until(() => document.querySelector(".lz-window"));
const live = await state();
const screens = ${JSON.stringify(screens)};
const englishTable = ["Checking the update.","LoopZ is still working or could not confirm", "The check finished. You can choose", "Allow LoopZ in System Settings", "The last attempt did not finish", "Audio needs one more reload", "The previous version" + String.fromCharCode(39) + "s files are back","The previous version of LoopZ was put back","Audio is still too slow","Your Mac" + String.fromCharCode(39) + "s default sound devices","LoopZ could not confirm how the update ended","Finish restoring","LoopZ has a new app identity", "Start LoopZ at login.", "Finish updating LoopZ", "Skip for now", "Update LoopZ", "Open Login Items & Extensions", "Keep it off", "Sign out of", "up to date"];
for (const [name, migration, probe, connected] of screens) {
    const envelope = structuredClone(live);
    envelope.identityMigration = migration;
    envelope.installation = installedParts();
    if (probe) envelope.installation.identityMigrationState = probe;
    envelope.connection = {connected, ready: connected};
    if (!connected) envelope.snapshot = null;
    await fixture(envelope);
    const expected = {"check-progress":"busy","unknown-checked-idle":"recovery","helper-unavailable":"recovery","interrupted":"audio-not-ready","shared-account-needs-finish":"sheet","unknown-outcome":"recovery","finish-restoring":"rolled-back","activation-defaults-warning":"activation-required","complete-defaults-warning":"success","shared-defaults-warning":"legacy-items-remain","audio-unknown-boot":"audio-not-ready", "audio-restart-required":"audio-not-ready", "audio-slow-capped":"audio-not-ready", "rollback-debt": "rolled-back", "retry-cap": "rolled-back", "reload-progress": "busy", required: "sheet", "required-device-warning": "sheet", "sheet-denied": "sheet-prepared", "consent-pending": "sheet-prepared", "consent-allowed": "sheet-prepared", "waiver-required": "sheet-prepared"}[name] || name;
    await until(() => document.querySelector('[data-screen="' + expected + '"]'));
    await sleep(400);
    ${language === "en" ? "" : `check(!englishTable.some(phrase => text().includes(phrase)), "${language} screen " + name + " has no untranslated table copy");`}
    for (const control of document.querySelectorAll(".lz-migration button, .lz-mig-actions > *, [data-screen] .lz-mig-actions button")) {
        const rect = control.getBoundingClientRect();
        check(control.scrollWidth <= control.clientWidth + 1 && rect.height < 46, "${language} " + name + " button does not wrap or overflow: " + control.textContent.trim());
    }
    const box = (document.querySelector('[data-screen="' + expected + '"]')).getBoundingClientRect();
    check(box.width > 0 && box.right <= window.innerWidth + 1, "${language} " + name + " fits the minimum window width");
    const reply = await window.webkit.messageHandlers.fixture.postMessage({operation: "screenshot", name: "wp7-${language}-" + name});
    if (name === "sheet-prepared" || name === "consent-pending") {
        const sheet = document.querySelector('[data-screen="sheet-prepared"]');
        sheet.scrollTop = sheet.scrollHeight;
        await sleep(300);
        const steps = [...sheet.querySelectorAll(".lz-mig-steps li")];
        const footer = sheet.querySelector(".lz-mig-footer").getBoundingClientRect();
        const last = steps[steps.length - 1].getBoundingClientRect();
        check(last.bottom <= footer.top + 1, "${language} " + name + " last step row is fully above the footer at the end of the scroll");
        const bottom = await window.webkit.messageHandlers.fixture.postMessage({operation: "screenshot", name: "wp7-${language}-" + name + "-bottom"});
        check(bottom.ok === true, "bottom screenshot " + name);
        sheet.scrollTop = 0;
    }
    check(reply.ok === true, "screenshot wp7-${language}-" + name);
}
return {checks, screens: screens.length};
`;

// Keyboard focus scenarios run as their own profile: a scenario has a 30 s cap.
const focusTests = (language) => `${helpers}
await until(() => document.querySelector(".lz-window"));
const live = await state();
const screens = ${JSON.stringify(screens)};
try {
// Keyboard focus after consent transitions: REAL Enter/Space/Tab key events.
// Focus is placed once, when the request settles, and only if it is still on
// the originating control or on <body>; it is never taken from another control.
const keyPress = async (key, shift = false) => {
    const reply = await window.webkit.messageHandlers.fixture.postMessage({operation: "native-key", key, shift, command: false});
    check(reply.ok === true, "${language} native " + key + " delivered");
};
const consentEnv = (consent, waived, extra = {}) => {
    const envelope = structuredClone(live);
    envelope.installation = installedParts();
    envelope.installation.identityMigrationState = "consent-reprompt-expected";
    envelope.identityMigration = {version: 1, state: "awaiting-choices", pendingPhase: "prepared", busy: false, loginChoice: "on", legacyLoginKnown: true, requiredConsent: ["microphone", "application-capture"], consent, consentWaived: waived, steps: [], result: {}};
    envelope.connection = {connected: false, ready: false};
    envelope.snapshot = null;
    return Object.assign(envelope, extra);
};
const legacyEnv = () => { const envelope = structuredClone(live); envelope.installation = installedParts(); return envelope; };
const control = (kind, act) => document.querySelector('[data-kind="' + kind + '"] [data-act="' + act + '"]');
const rowOf = element => element?.closest("[data-kind]")?.dataset.kind || null;
const cancelButton = () => [...document.querySelectorAll(".lz-mig-footer button")].find(item => item.hasAttribute("data-mig-cancel"));
const logsLink = () => [...document.querySelectorAll(".lz-mig-footer button")].at(-1);
const counted = async () => (await migrationCommands()).length;
const goToCancel = async () => {
    logsLink().focus();
    await keyPress("Tab", true);
    check(document.activeElement === cancelButton(), "${language} a real Shift+Tab reaches Cancel");
};
// One keyboard-driven transition. The reply is delayed so that the refreshed
// state (after) is already rendered when the request settles, as in the app.
const transition = async (before, after, kind, act, key, expectedAction) => {
    await fixture(consentEnv(...before, {identityReplyDelay: 0.8}));
    await until(() => control(kind, act));
    await sleep(300);
    const start = await counted();
    control(kind, act).focus();
    await keyPress(key);
    await until(async () => (await counted()) === start + 1);
    const request = (await migrationCommands())[start];
    check(request.action === expectedAction && request.kind === kind, "${language} " + key + " on " + act + " (" + kind + ") sent one " + expectedAction);
    await fixture(consentEnv(...after, {identityReplyDelay: 0}));
    await sleep(1200);
    return start + 1;
};
await fixture(consentEnv({}, {}));
await until(() => control("microphone", "skip"));
await sleep(400);
// a) Skip (microphone): the Skip control disappears; focus stays in the row.
await transition([{}, {}], [{}, {microphone: true}], "microphone", "skip", "Enter", "waive");
check(document.activeElement !== document.body && rowOf(document.activeElement) === "microphone", "${language} focus stays in the microphone row after Skip");
// b) Space on Allow (microphone) then authorized: no controls left, so the heading.
await transition([{}, {microphone: true}], [{microphone: "authorized"}, {}], "microphone", "allow", "Space", "ask");
check(document.activeElement?.hasAttribute("data-mig-heading") && rowOf(document.activeElement) === "microphone", "${language} focus moves to the microphone heading when its controls are gone");
// c) Allow (app audio) becomes Try again: the same control keeps focus.
await transition([{microphone: "authorized"}, {}], [{microphone: "authorized", "application-capture": "unverified"}, {}], "application-capture", "allow", "Enter", "ask");
check(document.activeElement === control("application-capture", "allow"), "${language} the surviving Try again control keeps focus");
// d) Skip (app audio) resolves every row: Update takes focus.
await transition([{microphone: "authorized", "application-capture": "unverified"}, {}], [{microphone: "authorized", "application-capture": "unverified"}, {"application-capture": true}], "application-capture", "skip", "Space", "waive");
check(document.activeElement?.hasAttribute("data-mig-update") && !document.activeElement.disabled, "${language} focus lands on Update when every row is resolved");
// e) No theft: while the request is pending the user Shift+Tabs to Cancel.
await fixture(consentEnv({}, {}, {identityReplyDelay: 0.8}));
await until(() => control("microphone", "skip"));
await sleep(400);
let start = await counted();
control("microphone", "skip").focus();
await keyPress("Enter");
await until(async () => (await counted()) === start + 1);
await goToCancel();
await fixture(consentEnv({}, {microphone: true}, {identityReplyDelay: 0}));
await sleep(1200);
check(document.activeElement === cancelButton(), "${language} a settled reply does not pull focus back from Cancel");
// f) Unchanged reply: focus returns to the originating control, once.
await fixture(consentEnv({}, {}, {identityReplyDelay: 0}));
await until(() => control("microphone", "allow"));
await sleep(400);
start = await counted();
control("microphone", "allow").focus();
await keyPress("Enter");
await until(async () => (await counted()) === start + 1);
await sleep(600);
check(document.activeElement === control("microphone", "allow"), "${language} an unchanged reply leaves focus on the originating control");
await goToCancel();
await sleep(1500);
check(document.activeElement === cancelButton(), "${language} no intent outlives the request: a later poll never takes focus");
// g) Failed reply: no focus loss, no later theft.
await fixture(consentEnv({}, {}, {identityReply: {ok: false, code: "busy"}}));
await sleep(400);
start = await counted();
control("application-capture", "skip").focus();
await keyPress("Space");
await until(async () => (await counted()) === start + 1);
await sleep(600);
check(document.activeElement && document.activeElement !== document.body, "${language} a failed reply does not drop focus to the body");
await goToCancel();
await sleep(1500);
check(document.activeElement === cancelButton(), "${language} a failed request does not take focus later");
// h) Cancel with the keyboard: one cancel request, focus not on the body.
start = await counted();
await keyPress("Enter");
await until(async () => (await counted()) === start + 1);
check((await migrationCommands())[start].action === "cancel", "${language} Enter on Cancel sent one cancel");
await fixture(legacyEnv());
await until(() => !document.querySelector("[data-screen]"));
await sleep(400);
check(document.activeElement && document.activeElement !== document.body, "${language} focus is not on the body after Cancel closes the sheet");
// i) Screen change: removed focus goes to the heading; another focused control is left alone.
const recovered = structuredClone(screens.find(entry => entry[0] === "recovered"));
await fixture(Object.assign(consentEnv({}, {}), {identityMigration: recovered[1]}));
await until(() => document.querySelector('[data-screen="recovered"]'));
await sleep(400);
const tryAgain = [...document.querySelectorAll(".lz-mig-footer button")].find(item => item.textContent.trim() !== "");
tryAgain.focus();
start = await counted();
await keyPress("Enter");
await until(async () => (await counted()) === start + 1);
await fixture(consentEnv({}, {}, {identityReplyDelay: 0}));
await until(() => document.querySelector('[data-screen="sheet-prepared"]'));
await sleep(500);
check(document.activeElement === document.getElementById("lz-mig-title"), "${language} when its control is removed by a screen change, focus goes to the heading");
await fixture(Object.assign(consentEnv({}, {}), {identityMigration: recovered[1]}));
await until(() => document.querySelector('[data-screen="recovered"]'));
await sleep(400);
const outside = [...document.querySelectorAll(".lz-titlebar button")].find(item => item.textContent.trim() !== "" && !item.disabled);
outside.focus();
await fixture(consentEnv({}, {}));
await until(() => document.querySelector('[data-screen="sheet-prepared"]'));
await sleep(500);
check(document.activeElement === outside, "${language} a screen change does not take focus from a control outside the panel");
} catch (error) {
    throw new Error("focus scenario: " + (error && error.message ? error.message : String(error)) + " | last checks: " + JSON.stringify(checks.slice(-3)));
}
return {checks};
`;
export const beforeMigrationEn = beforeMigrationReload;
export const afterMigrationEn = shots("en");
const setLanguage = (language) => `${helpers}
await until(() => button("Settings"));
localStorage.setItem("loopz-tour-v1", "seen");
localStorage.setItem("loopz-language", "${language}");
return {checks: ["language set to ${language}"]};
`;
export const beforeMigrationRu = setLanguage("ru");
export const afterMigrationRu = shots("ru");
export const beforeMigrationZh = setLanguage("zh-CN");
export const afterMigrationZh = shots("zh");
export const beforeMigrationFocus = setLanguage("en");
export const afterMigrationFocus = focusTests("en");
export const beforeMigrationFocusRu = setLanguage("ru");
export const afterMigrationFocusRu = focusTests("ru");
