// The old setup helper cannot be removed: an informational banner says LoopZ will
// retry, and it does on the next launch, without asking the user anything.
//=== phase 1: the banner
await S.native("login", { setupFailsRemove: true });
await S.toPrepared();
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("retirement-pending");
S.expectNotice(
    "An old LoopZ background item is still registered. LoopZ will retry.",
);
// The banner says it once: its heading, not heading plus a repeated body.
const said =
    S.regionText().split(
        S.T(
            "An old LoopZ background item is still registered. LoopZ will retry.",
        ),
    ).length - 1;
if (said !== 1)
    throw new Error(
        `the notice should appear once, appears ${said} times: ${S.regionText()}`,
    );
await S.shot("01-retirement-pending");
let facts = await S.native("facts");
if (facts.legacySetup.status !== 1)
    throw new Error("the stuck helper should still be registered");
if (!facts.pendingExists)
    throw new Error("the update record is kept for the retry");
if (document.querySelector(".lz-migration"))
    throw new Error("an informational banner must not block the workspace");
if (!S.isEnabled(S.T("Settings")))
    throw new Error("the workspace must stay usable");
await S.openLogs();
await S.expectLogs([
    "state=retirement-pending",
    "code=legacy-helper-retirement-pending",
]);
await S.closeLogs();
await S.native("login", { setupFailsRemove: false });
return "relaunch";

//=== phase 2: LoopZ retries by itself
await S.expectScreen("success");
const facts = await S.native("facts");
if (facts.legacySetup.status !== 0)
    throw new Error("the old setup helper should be retired now");
if (facts.pendingExists)
    throw new Error("the pending record outlived the migration");
