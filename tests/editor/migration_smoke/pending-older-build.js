// An earlier build left an update record behind. Whatever state it is in, the user
// can always move forward and the migration completes.
//=== phase 1: the first screen after launch
const variant = (await S.native("facts")).variant;
if (variant === "invalid") {
    await S.expectScreen("sheet");
    S.expectNotice(
        "An unreadable update record was set aside. You can start the update again.",
    );
    await S.shot("01-quarantined");
    await S.click(S.T("Continue"));
    await S.expectScreen("sheet-prepared");
} else if (variant === "prepared") {
    await S.expectScreen("sheet-prepared");
    await S.shot("01-resumed");
} else {
    await S.expectScreen("recovery");
    S.expectNotice(
        "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.",
    );
    await S.shot("01-recovery");
    await S.click(S.T("Check again"));
    await S.click(S.T("Restore and reload"));
    await S.expectScreen("sheet-prepared");
}
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (facts.pendingExists)
    throw new Error("the older record outlived the migration");
if (variant === "requesting" && !facts.helperCalls.includes("repair"))
    throw new Error(
        "an interrupted update is resumed with repair: " + facts.helperCalls,
    );
if (variant !== "requesting" && !facts.helperCalls.includes("migrate"))
    throw new Error("a fresh update migrates: " + facts.helperCalls);

//=== phase 2: the record's path is for the logs only
const variant = (await S.native("facts")).variant;
if (variant === "invalid") {
    await S.openLogs();
    await S.expectLogs([
        "identity-account-pending-quarantined",
        "identity-account-pending.plist.invalid-",
    ]);
    await S.closeLogs();
}
