// Controls the other scenarios do not click: the login switch (before and after
// preparing), Open microphone privacy settings, Start over on the prepared sheet,
// the disabled Start over on the recovery screen, and the failure alert's Retry.
//=== phase 1: login switch, microphone privacy settings, Start over on the sheet
await S.native("consent", {
    kind: "microphone",
    outcomes: ["denied", "authorized"],
});
await S.expectScreen("sheet");
const label = S.L("Start LoopZ at login.");
const checked = () => S.find(label).element.getAttribute("aria-checked");
if (checked() !== "true")
    throw new Error("start at login should default to on");
await S.click(label);
if (checked() !== "false") throw new Error("the switch did not turn off");
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
if (checked() !== "false")
    throw new Error("the off choice must carry into the prepared sheet");
await S.click(label);
await S.waitFor(() => checked() === "true", "the switch to turn on again");
await S.click(S.T("Allow microphone"));
await S.expectRow("microphone", "Not allowed");
await S.click(S.T("Open microphone privacy settings"));
await S.waitFor(
    async () => (await S.native("facts")).privacyOpened.length === 1,
    "the Privacy settings to open",
);
const opened = (await S.native("facts")).privacyOpened;
if (!opened[0].endsWith("Privacy_Microphone"))
    throw new Error("wrong Privacy pane: " + opened);
S.invariants("sheet-prepared");
// A refused Ask (the app is reported as not installed) is retried with the failure alert's
// Retry, which must repeat that very Ask. In zh, Retry and Try again read alike.
await S.native("installed", { value: false });
await S.click(S.T("Check microphone again"), document, { refuses: true });
await S.waitFor(() => S.has(S.T("Retry")), "the failure alert with Retry");
await S.native("installed", { value: true });
await S.click(S.T("Retry"));
await S.expectRow("microphone", "Allowed");
await S.click(S.T("Start over"));
await S.expectScreen("sheet");
let facts = await S.native("facts");
if (facts.pendingExists)
    throw new Error("Start over must remove the pending record");
if (facts.legacyLogin.removals !== 0)
    throw new Error("Start over must not touch the old login item");
if (facts.current.status === 1 || facts.current.status === 2)
    throw new Error(
        "Start over must restore the new login item: " +
            JSON.stringify(facts.current),
    );
await S.shot("01-started-over");

//=== phase 2: Start over on the recovery screen is disabled with its reason; Retry resends a refused request
await S.native("helper", {
    action: "migrate",
    mode: "timeout",
    timeoutCompletes: false,
});
await S.toPrepared();
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("failed");
await S.click(S.T("Try again"));
await S.expectScreen("recovery");
const reason = S.T(
    "Start over is unavailable while the update is interrupted.",
);
S.expectNotice("Start over is unavailable while the update is interrupted.");
const startOver = S.find(S.T("Start over"));
if (startOver.enabled)
    throw new Error("Start over can never succeed here: it must be disabled");
const described = document.getElementById(
    startOver.element.getAttribute("aria-describedby"),
);
if (S.name(described) !== reason)
    throw new Error(
        "Start over must point at its reason: " + described?.outerHTML,
    );
await S.shot("02-start-over-disabled");
// A refused request keeps the screen and offers Retry: here the app was moved.
await S.native("installed", { value: false });
await S.click(S.T("Recover"), document, { refuses: true });
await S.waitFor(() => S.has(S.T("Retry")), "the failure alert with Retry");
await S.shot("03-refused-request");
S.invariants("recovery");
await S.native("helper", { action: "migrate", mode: "ok" });
await S.native("installed", { value: true });
await S.click(S.T("Retry"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (!facts.helperCalls.includes("repair"))
    throw new Error("recovery should repair: " + facts.helperCalls);
if (facts.pendingExists)
    throw new Error("the pending record outlived recovery");
