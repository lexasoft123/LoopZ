// macOS needs the user to allow the setup helper before the update can start.
//=== phase 1: the sheet says so, offers Open settings, and Continue works after approval
await S.native("helper", { action: "register", mode: "approval-required" });
await S.expectScreen("sheet");
await S.click(S.T("Continue"));
await S.waitFor(
    () =>
        S.regionText().includes(
            S.T(
                "Allow the LoopZ setup helper in System Settings, then continue.",
            ),
        ),
    "the setup helper approval notice",
);
await S.expectScreen("sheet");
if (!S.isEnabled(S.T("Open settings")))
    throw new Error("Open settings is not usable");
if (!S.isEnabled(S.T("Continue"))) throw new Error("Continue must stay usable");
await S.shot("01-helper-approval");
await S.click(S.T("Open settings"));
await S.waitFor(
    async () => (await S.native("facts")).loginSettingsOpened === 1,
    "System Settings to open",
);
let facts = await S.native("facts");
if (facts.helperCalls.includes("migrate"))
    throw new Error("nothing may migrate before approval");

//=== phase 2: approved: the update goes on
await S.native("helper", { action: "register", mode: "ok" });
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
