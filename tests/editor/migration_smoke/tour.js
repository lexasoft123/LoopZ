// One pass over the blocking screens in a given language: consent reasons, the
// privacy pane, a blocked account, the login-approval banner and the logs.
// Every string is looked up from the interface copy table, so en, ru and zh run
// the same script.
//=== phase 1: consent reasons
await S.native("consent", {
    kind: "microphone",
    outcomes: ["engine-unavailable", "authorized"],
});
await S.native("consent", {
    kind: "application-capture",
    outcomes: ["denied", "timeout"],
});
await S.native("helper", {
    action: "migrate",
    mode: "other-active",
    otherActive: ["sam"],
    otherDormant: ["ana"],
});
await S.expectScreen("sheet");
if (S.locale !== "en" && S.regionText().includes("Finish updating LoopZ"))
    throw new Error("the sheet is still English: " + S.regionText());
await S.shot("01-sheet");
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
await S.click(S.T("Allow microphone"));
await S.expectRow("microphone", "Couldn't verify");
S.reason("microphone", "LoopZ could not reach LoopZ Engine.");
await S.shot("02-reason");
await S.click(S.T("Try microphone again"));
await S.expectRow("microphone", "Allowed");
await S.click(S.T("Allow app audio"));
await S.expectRow("application-capture", "Not allowed");
await S.click(S.T("Open app audio privacy settings"));
await S.waitFor(
    async () => (await S.native("facts")).privacyOpened.length === 1,
    "the Privacy settings to open",
);
await S.click(S.T("Check app audio again"));
await S.expectRow("application-capture", "Couldn't verify");
S.reason("application-capture", "The request timed out before macOS answered.");
await S.click(S.T("Skip app audio for now"));
await S.expectRow("application-capture", "Skipped");
await S.shot("03-mixed");

//=== phase 2: a blocked account, then the login-approval banner
await S.click(S.T("Update LoopZ"));
await S.expectScreen("other-account-active");
await S.shot("04-other-account");
await S.native("helper", { action: "migrate", mode: "ok", otherActive: [] });
await S.click(S.T("Try again"));
await S.expectScreen("login-approval");
await S.shot("05-login-approval");
await S.click(S.T("Open Login Items & Extensions"));
await S.waitFor(
    async () => (await S.native("facts")).loginSettingsOpened === 1,
    "System Settings to open",
);
await S.click(S.T("Continue"));
await S.expectScreen("success");
S.expectNotice(
    "Other accounts on this Mac need to open LoopZ once to finish the update. LoopZ will not start at login for them until then.",
);
await S.shot("06-success");

//=== phase 3: the logs
await S.openLogs();
await S.expectLogs([
    "SMOKE-RAW-engine-launch",
    "SMOKE-RAW-timeout",
    "SMOKE-RAW-helper",
]);
await S.shot("07-logs");
await S.closeLogs();
