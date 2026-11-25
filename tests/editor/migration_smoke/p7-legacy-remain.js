//=== phase 1: committed migration, both old items remain active after known refusals
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("legacy-items-remain");
S.expectNotice("LoopZ is updated.");
S.expectNotice(
    "An old LoopZ item may still be listed in System Settings > General > Login Items & Extensions. You can turn it off.",
);
if (document.querySelector(".lz-migration") || S.has(S.T("Retry")))
    throw new Error("legacy-only completion blocks or retries");
const facts = await S.native("facts");
if (
    facts.pendingExists ||
    facts.legacyLogin.removals !== 1 ||
    facts.legacySetup.removals !== 1
)
    throw new Error(
        "both legacy outcomes must settle E2 in one run: " +
            JSON.stringify(facts),
    );
await S.shot("01-legacy-items-remain");
await S.click(S.T("Open app logs"));
await S.waitFor(
    () => document.querySelector(".lz-log-panel .lz-log-line"),
    "log lines",
);
await S.expectLogs([
    "legacy retirement: item=login",
    "legacy retirement: item=setup",
    "statusBefore=enabled(1)",
    "statusBefore=requiresApproval(2)",
    '"code":1',
    '"code":113',
    "legacyRetirement=",
]);
await S.closeLogs();
await S.click(S.T("Open Login Items & Extensions"));
if ((await S.native("facts")).loginSettingsOpened !== 1)
    throw new Error("Login Items URL was not opened");
await S.click(S.T("Done"));
await S.waitFor(() => !S.screen(), "Done dismisses the nonblocking note");
return "relaunch";
//=== phase 2: completion receipt permits one silent observation, no repeat unregister/note
await S.waitFor(() => !S.screen(), "silent completed launch");
await S.sleep(800);
const resumed = await S.native("facts");
if (
    resumed.pendingExists ||
    resumed.legacyLogin.removals !== 1 ||
    resumed.legacySetup.removals !== 1
)
    throw new Error(
        "completed launch retried retirement: " + JSON.stringify(resumed),
    );
if (S.screen()) throw new Error("completed launch re-announced a legacy item");
