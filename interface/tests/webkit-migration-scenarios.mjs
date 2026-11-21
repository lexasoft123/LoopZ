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
const migrationCommands = async () => (await commands()).filter(command => command.operation === "identity-migration").map(command => command.request);
const button = name => [...document.querySelectorAll("button")].find(item => item.textContent.trim() === name);
const text = () => document.body.innerText;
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
check(text().includes("LoopZ could not check this. Try again.") && !text().includes("Turned off in Privacy settings"), "Unverified is not presented as denied");
check(button("Retry") && !text().includes("Open Privacy settings"), "Unverified offers Retry and no denial path");
await sleep(500);
check((await migrationCommands()).length === 1, "A new state does not send another request by itself");
button("Retry").click();
await until(async () => (await migrationCommands()).length === 2);
sent = await migrationCommands();
check(same(sent[1], {action: "ask", kind: "microphone"}), "Retry asks only the microphone kind");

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
button("Reload audio to finish").click();
await until(async () => (await migrationCommands()).length === 6);
check(same((await migrationCommands())[5], {action: "recover", allowActivation: true}), "Reload audio sends the explicit activation");

// 5. Login Items approval after commit keeps the editor usable.
entry = find("login-approval");
await show(entry[1], entry[2], "login-approval", true);
check(text().includes("Allow LoopZ in Login Items to start it at login.") && button("Open Login Items settings") && button("Continue") && button("Continue without start at login"), "Login Items approval offers settings, Continue and continue without start at login");
check(!screen("sheet") && text().includes("Routing"), "Login Items approval does not block the routing editor");
button("Continue without start at login").click();
await until(async () => (await migrationCommands()).length === 8);
sent = await migrationCommands();
check(sent[6].action === "login-choice" && sent[6].loginChoice === "off" && sent[7].action === "continue", "Continue without start at login records off, then continues");
await fixture({...legacy(entry[1], entry[2], true), identityReply: {ok: false, code: "busy", detail: "fixture busy"}});
await sleep(300);
button("Continue").click();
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
    const label = name === "account-finish" ? "Continue" : "Try again";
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
await sleep(100);
button("Continue").click();
await until(async () => (await since(mark)).length === 1);
check(same((await since(mark))[0], {action: "prepare", loginChoice: "off", accountFinish: true}), "Account finish sends the switch the user chose");
mark += 1;
// A slow prepare can publish its prepared state before its reply arrives.
await fixture({...legacy(base_("idle"), "identity-migration-required"), identityReplyDelay: 2});
await sleep(400);
button("Continue").click();
await until(async () => (await since(mark)).length === 1);
await fixture({...legacy(find("sheet-prepared")[1], "consent-reprompt-expected"), identityReplyDelay: 0});
await sleep(400);
check(button("Retry").disabled, "Prepared state remains locked while prepare reply is pending");
await sleep(2100);
check(!button("Retry").disabled, "Prepare reply releases the lock after the state was published");
button("Retry").click();
await until(async () => (await since(mark)).length === 2);
check(same((await since(mark))[1], {action: "ask", kind: "microphone"}), "Ask reaches bridge after slow prepare");
mark += 2;
// A consent prompt can legitimately outlive ten seconds while native is busy.
const longAsk = structuredClone(find("sheet-prepared")[1]);
longAsk.consent = {};
longAsk.consentWaived = {};
await fixture({...legacy(longAsk, "identity-migration-required"), identityReplyDelay: 12});
await sleep(400);
button("Ask now").click();
await until(async () => (await since(mark)).length === 1);
const longAsking = {...longAsk, state: "asking-consent", busy: true};
await fixture({...legacy(longAsking, "identity-migration-required"), identityReplyDelay: 0});
await sleep(10500);
check(text().includes("LoopZ is still working. You can check the logs."), "Long Ask shows working progress");
check(!document.querySelector('[role="alert"]'), "Long Ask has no timeout error while native is busy");
const longAllowed = {...longAsk, consent: {microphone: "authorized"}};
await fixture({...legacy(longAllowed, "identity-migration-required"), identityReplyDelay: 0});
await sleep(2100);
check(!document.querySelector('[role="alert"]'), "Successful Ask clears any error");
mark += 1;
// A helper migration may also legitimately remain busy past ten seconds.
const readyLong = {...longAsk, requiredConsent: ["microphone"], consent: {microphone: "authorized"}};
await fixture({...legacy(readyLong, "identity-migration-required"), identityReplyDelay: 12});
await sleep(400);
button("Update LoopZ").click();
await until(async () => (await since(mark)).length === 1);
await fixture({...legacy({...readyLong, state: "migrating", busy: true}, "identity-migration-required"), identityReplyDelay: 0});
await sleep(10500);
check(text().includes("LoopZ is still working. You can check the logs."), "Long update shows working progress");
check(!document.querySelector('[role="alert"]'), "Long update has no timeout error while native is busy");
await fixture({...legacy(base_("complete"), "", true), identityReplyDelay: 0});
await sleep(2100);
check(!document.querySelector('[role="alert"]'), "Successful update clears any error");
mark += 1;
// Continue after commit can wait for the helper status before retiring.
for (const name of ["login-approval", "committed-pending-proof"]) {
    const pendingEntry = structuredClone(find(name));
    await fixture({...legacy(pendingEntry[1], pendingEntry[2], name === "login-approval"), identityReplyDelay: 12});
    await sleep(400);
    button("Continue").click();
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
// An unanswered request must not leave the sheet locked forever.
await fixture({...legacy(find("sheet-prepared")[1], "consent-reprompt-expected"), identityReplyDelay: 15});
await sleep(400);
button("Retry").click();
await until(async () => (await since(mark)).length === 1);
await sleep(10300);
await until(() => document.querySelector('[role="alert"]'));
check(document.querySelector('[role="alert"]'), "Timeout displays an inline error");
check(!document.querySelector('.lz-mig-consent button').disabled, "Timeout releases the pending lock");
check(document.querySelector('[role="alert"]').textContent.includes("Show logs"), "Timeout offers logs");
window.dispatchEvent(new ErrorEvent("error", {message: "fixture page error"}));
window.dispatchEvent(new PromiseRejectionEvent("unhandledrejection", {promise: Promise.resolve(), reason: "fixture rejection"}));
await sleep(300);
const pageLogs = (await window.webkit.messageHandlers.loopz.postMessage({version: 1, operation: "logs.get"})).entries;
check(pageLogs.some(entry => entry.line.includes("identity request timed out")), "Timeout is recorded in AppLog");
check(pageLogs.some(entry => entry.line.includes("fixture page error")), "Window error is recorded in AppLog");
check(pageLogs.some(entry => entry.line.includes("fixture rejection")), "Unhandled rejection is recorded in AppLog");
await fixture({...legacy(find("sheet-prepared")[1], "consent-reprompt-expected"), identityReplyDelay: 0});
document.querySelector('[role="alert"] button').click();
await until(async () => (await since(mark)).length === 2);
check((await since(mark))[1].action === "ask", "Retry explicitly sends the failed action again");
mark += 2;
await sleep(5000);
await fixture({...legacy(find("sheet-prepared")[1], "identity-migration-required"), identityReply: {ok: false, code: "busy", detail: "fixture refusal"}});
await sleep(300);
button("Retry").click();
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
await sleep(400);
button("Ask now").click();
await until(async () => (await since(mark)).length === 1);
await sleep(150);
check([...document.querySelectorAll("button")].filter(item => ["Ask now", "Retry"].includes(item.textContent.trim())).every(item => item.disabled), "Pending disables the Ask buttons");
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
await sleep(300);
button("Recover").click();
await until(() => text().includes("LoopZ could not find the record of the interrupted update. Quit LoopZ and open it again to continue."));
check(text().includes("An update was interrupted. Recover to continue."), "The missing-record state keeps the interrupted-update copy");
check(!button("Recover") && !button("Try again") && button("Show logs"), "No automatic retry: Recover is gone and Show logs is offered");
check(!text().includes("identity-recovery-record-missing") && !text().includes("/Users/ana"), "The code and detail stay out of the screen");
await sleep(500);
check((await since(mark)).length === 1 && (await since(mark))[0].action === "recover", "The missing record is not retried by itself");
await fixture(legacy(find("recovery")[1], find("recovery")[2]));
await show(find("required")[1], "identity-migration-required", "sheet");
check(!text().includes("could not find the record"), "A new state clears the missing-record message");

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
const englishTable = ["LoopZ has a new app identity", "Start LoopZ at login.", "Finish updating LoopZ", "Ask now", "Update LoopZ", "Open Login Items settings", "Reload audio to finish", "Sign out of", "up to date"];
for (const [name, migration, probe, connected] of screens) {
    const envelope = structuredClone(live);
    envelope.identityMigration = migration;
    envelope.installation = installedParts();
    if (probe) envelope.installation.identityMigrationState = probe;
    envelope.connection = {connected, ready: connected};
    if (!connected) envelope.snapshot = null;
    await fixture(envelope);
    const expected = {required: "sheet", "required-device-warning": "sheet", "sheet-denied": "sheet-prepared", "waiver-required": "sheet-prepared"}[name] || name;
    await until(() => document.querySelector('[data-screen="' + expected + '"]'));
    await sleep(400);
    ${language === "en" ? "" : `check(!englishTable.some(phrase => text().includes(phrase)), "${language} screen " + name + " has no untranslated table copy");`}
    const box = (document.querySelector('[data-screen="' + expected + '"]')).getBoundingClientRect();
    check(box.width > 0 && box.right <= window.innerWidth + 1, "${language} " + name + " fits the minimum window width");
    const reply = await window.webkit.messageHandlers.fixture.postMessage({operation: "screenshot", name: "wp7-${language}-" + name});
    check(reply.ok === true, "screenshot wp7-${language}-" + name);
}
return {checks, screens: screens.length};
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
