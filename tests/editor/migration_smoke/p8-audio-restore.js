//=== phase 1: failed restoration must never look like a successful rollback
await S.native("helper", { action: "migrate", mode: "activation-rollback" });
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("activation-required");
await S.click(S.T("Reload audio"));
await S.expectScreen("rolled-back");
await S.native("helper", { action: "repair", mode: "audio-slow-cancelled" });
await S.click(S.T("Restore and reload"));
await S.expectScreen("audio-not-ready");
if (
    document.querySelector(".lz-mig-steps li:last-child")?.dataset.status !==
    "waiting"
)
    throw new Error("failed restoration retained a stale Done row");
S.expectNotice("Audio was too slow to start. Try again in a few minutes.");
S.expectNotice(
    "Your Mac's default sound devices may have changed; check Sound settings.",
);
if (S.has(S.T("Retry and reload")))
    throw new Error("failed restore was shown as rolled back");
const forward = S.forwardControls(S.controls(S.region()));
if (forward.length !== 1 || forward[0].name !== S.T("Try again"))
    throw new Error("restoration debt has no single forward action");
for (let attempt = 0; attempt < 3; attempt++) {
    await S.click(S.T("Try again"));
    await S.expectScreen("audio-not-ready");
    if (!S.has(S.T("Try again"))) throw new Error("repair hit migration cap");
}
const repairs = (await S.native("facts")).helperCalls.filter(
    (x) => x === "repair",
).length;
if (repairs !== 4)
    throw new Error(`expected 4 explicit repairs, got ${repairs}`);
await S.shot("01-restoration-not-finished");
return "relaunch";
//=== phase 2: restoration debt survives a new editor process
await S.expectScreen("audio-not-ready");
if (
    document.querySelector(".lz-mig-steps li:last-child")?.dataset.status !==
    "waiting"
)
    throw new Error("relaunch lost restoration step status");
if (S.has(S.T("Retry and reload")))
    throw new Error("relaunch lost restoration debt");
if (!S.has(S.T("Try again")))
    throw new Error("relaunch has no restoration action");
await S.shot("02-restoration-still-not-finished");
await S.native("helper", { action: "repair", mode: "restore-ok" });
await S.click(S.T("Try again"));
await S.expectScreen("rolled-back");
if (
    document.querySelector(".lz-mig-steps li:last-child")?.dataset.status !==
    "done"
)
    throw new Error("successful restoration kept a stale Waiting row");
if (S.has(S.T("Restore and reload")) || !S.has(S.T("Retry and reload")))
    throw new Error("successful recovery did not clear restoration debt");
await S.shot("03-restoration-finished");
