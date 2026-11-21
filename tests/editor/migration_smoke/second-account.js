// Another account already migrated the machine. This account opens LoopZ later
// and only has to finish its own part.
//=== phase 1
await S.expectScreen("sheet");
S.expectNotice("Finish the update for this account.");
await S.shot("01-account-sheet");
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
await S.shot("02-success");
const facts = await S.native("facts");
if (!facts.helperCalls.includes("identity-account-finish"))
    throw new Error("should finish only this account: " + facts.helperCalls);
if (facts.helperCalls.includes("migrate"))
    throw new Error(
        "the machine must not be migrated twice: " + facts.helperCalls,
    );
if (facts.legacyLogin.removals !== 1)
    throw new Error("this account's old login item should be retired");
if (facts.pendingExists)
    throw new Error("the pending record outlived the migration");
