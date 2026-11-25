// T2: the first reload is a checkpoint; busy is a dedicated progress view.
//=== phase 1
await S.native("helper", { action: "migrate", mode: "activation-two-step" });
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("activation-required");
if (!document.querySelector('.lz-mig-steps [data-status="waiting"]'))
    throw new Error("activation should wait for a choice");
await S.shot("01-reload-choice");
const reload = S.click(S.T("Reload audio"));
await S.expectScreen("busy");
S.expectNotice(
    "Reloading audio. Sound from all apps pauses for a moment, and it can take a few minutes on some Macs.",
);
if (S.region().querySelector('[role="switch"], [data-kind]'))
    throw new Error("busy choices remain");
await S.shot("02-reloading");
await reload;
await S.expectScreen("success");
const facts = await S.native("facts");
if (
    facts.helperCalls.filter((x) => x === "migrate").length !== 2 ||
    !facts.lastMigrateRequest.allowActivation
)
    throw new Error("one reload choice must send one activation");
await S.click(S.T("Done"));
