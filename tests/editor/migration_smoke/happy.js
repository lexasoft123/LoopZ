// M-A: migrate a legacy install, the way a user does it.
// Update -> consent rows (Allow each kind) -> login item -> helper -> done.
//=== phase 1: the legacy install asks the user to finish updating
S.step("launch: the editor shows the update sheet");
await S.expectScreen("sheet");
if (!S.regionText().includes(S.T("Finish updating LoopZ")))
    throw new Error("the sheet has no heading: " + S.regionText());
const login = S.find(S.L("Start LoopZ at login."));
if (login.element.getAttribute("aria-checked") !== "true")
    throw new Error("start at login should default to on");
if (!S.isEnabled(S.T("Continue"))) throw new Error("Continue is disabled");
await S.shot("01-sheet");
await S.click(S.T("Continue"));

//=== phase 2: prepared, nothing answered yet
await S.expectScreen("sheet-prepared");
const facts0 = await S.native("facts");
if (!facts0.helperCalls.includes("register"))
    throw new Error(
        "the setup helper was never registered: " + facts0.helperCalls,
    );
for (const kind of ["microphone", "application-capture"]) {
    if (S.chip(kind) !== S.L("Not asked yet"))
        throw new Error(
            `${kind} should be not asked yet, reads "${S.chip(kind)}"`,
        );
}
if (S.isEnabled(S.T("Update LoopZ")))
    throw new Error("Update LoopZ must wait for both answers");
const steps = [...document.querySelectorAll(".lz-mig-steps li")].map(
    (li) => `${li.querySelector("span").textContent}:${li.dataset.status}`,
);
const done = steps.filter((step) => step.endsWith(":done")).length;
if (done < 2)
    throw new Error("setup helper and account steps should be done: " + steps);
await S.shot("02-prepared");
await S.click(S.T("Allow microphone"));
await S.expectRow("microphone", "Allowed");
await S.click(S.T("Allow app audio"));
await S.expectRow("application-capture", "Allowed");
if (!S.isEnabled(S.T("Update LoopZ")))
    throw new Error("Update LoopZ stayed disabled");
S.invariants("sheet-prepared");
await S.shot("03-all-allowed");
await S.click(S.T("Update LoopZ"));

//=== phase 3: migrating, then done
await S.waitFor(
    () => ["busy", "success"].includes(S.screen()),
    "the update to start",
);
if (S.screen() === "busy") {
    S.invariants("busy");
    await S.shot("04-migrating");
}
await S.expectScreen("success");
if (!S.regionText().includes(S.T("LoopZ is up to date.")))
    throw new Error("success banner is missing: " + S.regionText());
await S.shot("05-success");
const facts = await S.native("facts");
const wanted = ["register", "migrate"];
for (const action of wanted)
    if (!facts.helperCalls.includes(action))
        throw new Error(`helper never saw ${action}: ${facts.helperCalls}`);
if (
    facts.helperCalls.indexOf("register") > facts.helperCalls.indexOf("migrate")
)
    throw new Error("helper registered after migrating: " + facts.helperCalls);
const request = facts.lastMigrateRequest;
if (
    request.consent.microphone !== "authorized" ||
    request.consent["application-capture"] !== "authorized"
)
    throw new Error(
        "migrate did not carry both answers: " + JSON.stringify(request),
    );
if (request.loginChoice !== "on" || request.loginObserved !== "enabled")
    throw new Error(
        "migrate carried the wrong login state: " + JSON.stringify(request),
    );
// Each kind was asked of the Engine exactly once, through the real decoder.
if (
    JSON.stringify(facts.consentCalls) !==
    JSON.stringify(["microphone:authorized", "application-capture:authorized"])
)
    throw new Error("unexpected Engine consent calls: " + facts.consentCalls);
if (facts.current.registrations !== 1 || facts.current.status !== 1)
    throw new Error(
        "the new login item was not registered and enabled: " +
            JSON.stringify(facts.current),
    );
if (facts.legacyLogin.removals !== 1)
    throw new Error("the old login item was not removed");
if (facts.legacySetup.removals !== 1)
    throw new Error("the old setup helper was not retired");
if (facts.pendingExists)
    throw new Error("the pending record outlived the migration");
if (facts.privacyOpened.length || facts.loginSettingsOpened)
    throw new Error("nothing should have opened System Settings");

//=== phase 4: Show logs lists what each step wrote
await S.openLogs();
await S.expectLogs([
    "identity request: action=prepare",
    "identity request: action=ask kind=microphone",
    "identity request: action=ask kind=application-capture",
    "identity request: action=continue",
    "identity reply: action=continue",
    "identity migration: state=complete",
]);
await S.shot("06-logs");
await S.closeLogs();
await S.click(S.T("Done"));
await S.waitFor(() => S.screen() === null, "the banner to close");

//=== phase 5: the placeholder behind the update is translated
await S.expectText("Your audio workspace");
await S.expectText("The background engine is still starting.");
await S.shot("07-placeholder");
