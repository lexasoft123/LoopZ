//=== phase 1: a boot re-arm checks debt without authorizing another audio reload
await S.expectScreen("rolled-back");
if (!S.has(S.T("Finish restoring")) || S.has(S.T("Restore and reload")))
    throw new Error("new boot promises another reload before checking");
await S.shot("01-finish-restoring-after-boot");
await S.native("helper", { action: "repair", mode: "restore-ok" });
await S.click(S.T("Finish restoring"));
await S.expectScreen("restored");
if ((await S.native("facts")).lastMigrateRequest.allowActivation)
    throw new Error("boot re-arm authorized a reload before checking");
S.expectNotice(
    "The previous version of LoopZ was put back. You can try the update again.",
);
await S.shot("02-neutral-restored");
await S.click(S.T("Try again"));
await S.expectScreen("sheet-prepared");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
