// T1: an old pre-activation context is cleaned up, then the user continues.
//=== phase 1
await S.native("helper", { action: "migrate", mode: "recovered-once" });
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("recovered");
S.expectNotice(
    "LoopZ cleaned up an earlier update that did not finish. Nothing was lost. Continue to update LoopZ.",
);
await S.shot("01-leftover-cleaned");
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
S.expectNotice("Your choices are kept. Select Update LoopZ to try again.");
await S.shot("02-choices-kept");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
await S.click(S.T("Done"));
