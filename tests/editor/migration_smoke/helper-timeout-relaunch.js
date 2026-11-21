// The helper times out, the user quits, and the helper finishes in the background.
// On the next launch the app must not dead-end, even though the saved graph now
// needs a kind that was never asked.
//=== phase 1: the helper times out
await S.native("helper", {
    action: "migrate",
    mode: "timeout",
    timeoutCompletes: true,
});
await S.toPrepared();
await S.allow("microphone");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("failed");
// Drive the failed screen's forward control (native must accept it), then quit.
await S.click(S.T("Try again"));
await S.expectScreen("recovery");
await S.native("routes", { kinds: ["microphone", "application-capture"] });
await S.native("helper", { action: "migrate", mode: "ok" });
return "relaunch";

//=== phase 2: after relaunch the user lands on Recover, not on a generic failure
await S.expectScreen("recovery");
S.expectNotice("An update was interrupted. Recover to continue.");
if (
    S.regionText().includes(
        S.T("LoopZ could not finish the update. Show logs for details."),
    )
)
    throw new Error(
        "relaunch must not show the generic failure: " + S.regionText(),
    );
// An account-pending update cannot be cancelled natively: Start over stays disabled, with its reason.
S.expectNotice("Start over is unavailable while the update is interrupted.");
if (S.isEnabled(S.T("Start over")) || !S.has(S.T("Start over")))
    throw new Error(
        "Start over must be present but disabled for an account-pending update",
    );
await S.shot("01-after-relaunch");
await S.click(S.T("Recover"));
await S.expectScreen("sheet-prepared");
await S.waitFor(
    () => S.row("application-capture"),
    "the newly required app audio row",
);
await S.expectRow("microphone", "Allowed");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (!facts.helperCalls.includes("identity-account-finish"))
    throw new Error("the account should finish: " + facts.helperCalls);
if (facts.pendingExists)
    throw new Error("the pending record outlived recovery");
if (facts.legacySetup.removals < 1)
    throw new Error("the old setup helper should be retired");
