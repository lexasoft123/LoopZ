// The user would rather keep start at login off than approve it.
//=== phase 1
await S.toPrepared();
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("login-approval");
await S.click(S.T("Keep it off"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (facts.current.status === 1 || facts.current.status === 2)
    throw new Error(
        "the pending login item should be removed: " +
            JSON.stringify(facts.current),
    );
if (facts.legacyLogin.removals !== 1)
    throw new Error("the old login item should be retired");
if (facts.loginSettingsOpened)
    throw new Error("Keep it off must not open System Settings");
