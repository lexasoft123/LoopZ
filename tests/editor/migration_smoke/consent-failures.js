// Allow returns something other than "yes": the row says why, Try again works,
// Skip for now works, and Cancel works while macOS is still asking.
//=== phase 1: Cancel while the Engine is still waiting for the user
await S.native("consent", {
    kind: "application-capture",
    outcomes: ["pending", "denied", "timeout", "unverified"],
});
await S.native("consent", {
    kind: "microphone",
    outcomes: ["unverified", "timeout", "engine-unavailable", "authorized"],
});
await S.toPrepared();
// The Ask stays outstanding on purpose (macOS has not answered): do not wait for native.
await S.click(S.T("Allow app audio"), document, { wait: false });
await S.expectScreen("busy");
if (!S.isEnabled(S.T("Cancel")))
    throw new Error("Cancel must stay enabled while macOS is asking");
await S.shot("01-asking");
await S.click(S.T("Cancel"));
await S.expectScreen("sheet-prepared");
await S.expectRow("application-capture", "Couldn't verify");
S.reason("application-capture", "LoopZ could not confirm the answer.");
await S.shot("02-cancelled");

//=== phase 2: microphone: unverified, timeout, Engine unavailable, then yes
await S.click(S.T("Allow microphone"));
await S.expectRow("microphone", "Couldn't verify");
S.reason("microphone", "LoopZ could not confirm the answer.");
if (!S.has(S.T("Show logs"), S.row("microphone")))
    throw new Error("the row has no Show logs");
if (!S.has(S.T("Try microphone again")))
    throw new Error("no Try again after a failed answer");
await S.click(S.T("Try microphone again"));
await S.waitFor(
    () =>
        S.rowText("microphone").includes(
            S.T("The request timed out before macOS answered."),
        ),
    "the timeout reason",
);
await S.expectRow("microphone", "Couldn't verify");
await S.shot("03-timeout");
await S.click(S.T("Try microphone again"));
await S.waitFor(
    () =>
        S.rowText("microphone").includes(
            S.T("LoopZ could not reach LoopZ Engine."),
        ),
    "the Engine reason",
);
S.invariants("sheet-prepared");
await S.shot("04-engine-unavailable");
await S.click(S.T("Try microphone again"));
await S.expectRow("microphone", "Allowed");
S.noReason("microphone");

//=== phase 3: app audio: denied, then timeout, then unverified, then skip
// The cancelled row offers "Try again"; for app audio the Engine signature check
// fails before anything is launched (the not-launched branch).
await S.native("engine", { validateFails: true });
await S.click(S.T("Try app audio again"));
await S.waitFor(
    () =>
        S.rowText("application-capture").includes(
            S.T("LoopZ could not reach LoopZ Engine."),
        ),
    "the app audio Engine reason",
);
await S.expectRow("application-capture", "Couldn't verify");
// Then the answer is "denied".
await S.click(S.T("Try app audio again"));
await S.expectRow("application-capture", "Not allowed");
await S.click(S.T("Open app audio privacy settings"));
await S.waitFor(
    async () => (await S.native("facts")).privacyOpened.length === 1,
    "the Privacy settings to open",
);
const privacy = (await S.native("facts")).privacyOpened;
if (!privacy[0].endsWith("Privacy_AudioCapture"))
    throw new Error("wrong Privacy pane: " + privacy);
await S.shot("05-denied");
if (S.has(S.T("Allow app audio")))
    throw new Error("a denied row must not offer a no-op Allow");
await S.click(S.T("Check app audio again"));
await S.expectRow("application-capture", "Couldn't verify");
S.reason("application-capture", "The request timed out before macOS answered.");
await S.click(S.T("Try app audio again"));
await S.waitFor(
    () =>
        S.rowText("application-capture").includes(
            S.T("LoopZ could not confirm the answer."),
        ),
    "the generic reason",
);
await S.expectUpdate(false);
await S.click(S.T("Skip app audio for now"));
await S.expectRow("application-capture", "Skipped");
S.noReason("application-capture");
await S.expectUpdate(true);
await S.shot("06-skipped");

//=== phase 4: the logs hold what the screen must not show
await S.openLogs();
await S.expectLogs([
    "identity request: action=ask kind=application-capture",
    "identity request: action=waive kind=application-capture",
    "consentStatus=engine-unavailable",
    "consentStatus=timeout",
    "SMOKE-RAW-validate",
    "mechanism=not-launched",
    "SMOKE-RAW-engine-launch",
    "SMOKE-RAW-timeout",
    "SMOKE-RAW-detail",
]);
await S.shot("07-logs");
await S.closeLogs();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
const request = facts.lastMigrateRequest;
if (request.consent.microphone !== "authorized")
    throw new Error("microphone answer lost: " + JSON.stringify(request));
if (request.consentWaived["application-capture"] !== true)
    throw new Error("the skip was not sent: " + JSON.stringify(request));
if (request.consent["application-capture"] === "authorized")
    throw new Error("a skipped kind must not be reported as allowed");
S.expectCalls(facts, [
    "application-capture:pending",
    "microphone:unverified",
    "microphone:timeout",
    "microphone:engine-unavailable",
    "microphone:authorized",
    "-:validate-failed",
    "application-capture:denied",
    "application-capture:timeout",
    "application-capture:unverified",
]);
