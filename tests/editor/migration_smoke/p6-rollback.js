// T3 + C5: restore has its own wording; retry is explicit and capped at two.
//=== phase 1
await S.native("helper", { action: "migrate", mode: "activation-rollback" });
await S.native("helper", { action: "repair", mode: "restore-ok" });
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("activation-required");
await S.click(S.T("Reload audio"));
await S.expectScreen("rolled-back");
S.expectNotice(
    "macOS did not make the updated audio components ready in time.",
);
if (S.has(S.T("Reload audio"))) throw new Error("plain reload loop returned");
if (!document.querySelector('.lz-mig-steps li:last-child[data-status="done"]'))
    throw new Error("rollback row missing");
await S.shot("01-restore-choice");
await S.click(S.T("Restore and reload"));
await S.expectScreen("rolled-back");
S.expectNotice(
    "The previous version of LoopZ was put back. Your mixes were kept. You can try the update again.",
);
if (document.querySelector('[role="alert"]'))
    throw new Error("successful restore shown as request failure");
await S.shot("02-explicit-retry");
await S.click(S.T("Retry and reload"));
await S.expectScreen("rolled-back");
await S.click(S.T("Restore and reload"));
await S.expectScreen("rolled-back");
if (S.has(S.T("Retry and reload")) || S.has(S.T("Reload audio")))
    throw new Error("retry cap missing");
await S.shot("03-retry-cap");
const facts = await S.native("facts");
if (facts.helperCalls.filter((x) => x === "migrate").length !== 3)
    throw new Error("unexpected activation count");
await S.click(S.T("Start over"));
await S.expectScreen("sheet");
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
await S.click(S.T("Start over"));
