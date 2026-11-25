// The privileged helper stops answering mid-update. The user recovers in the same
// session; recovery needs a kind that the saved graph newly requires.
//=== phase 1: the helper times out
await S.native("helper", {
    action: "migrate",
    mode: "timeout",
    timeoutCompletes: false,
});
await S.toPrepared();
await S.allow("microphone");
if (S.row("application-capture"))
    throw new Error("this graph needs no app audio yet");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("recovery");
S.expectNotice(
    "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.",
);
await S.shot("01-unknown-outcome");

//=== phase 2: interrupted update: Recover
await S.expectScreen("recovery");
S.expectNotice(
    "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.",
);
await S.shot("02-recovery");
// While the update was stuck the saved graph gained an app binding.
await S.native("routes", { kinds: ["microphone", "application-capture"] });
await S.native("helper", { action: "migrate", mode: "ok" });
await S.click(S.T("Check again"));
await S.click(S.T("Restore and reload"));

//=== phase 3: the new kind must be answered before recovery continues
await S.expectScreen("sheet-prepared");
await S.waitFor(
    () => S.row("application-capture"),
    "the newly required app audio row",
);
if (S.chip("microphone") !== S.L("Allowed"))
    throw new Error("the earlier microphone answer was lost");
await S.expectUpdate(false);
await S.shot("03-new-kind");
await S.allow("application-capture");
await S.expectUpdate(true);
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (!facts.helperCalls.includes("repair"))
    throw new Error(
        "recovery should ask the helper to repair: " + facts.helperCalls,
    );
if (facts.pendingExists)
    throw new Error("the pending record outlived recovery");
