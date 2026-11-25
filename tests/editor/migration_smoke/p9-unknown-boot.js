//=== phase 1: unavailable boot identity permits one confirmed no-reload check
await S.native("helper", { action: "migrate", mode: "activation-two-step" });
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("activation-required");
await S.native("helper", { action: "migrate", mode: "audio-restart-failed" });
await S.click(S.T("Reload audio"));
await S.expectScreen("audio-not-ready");
if (!S.has(S.T("Check after restart")))
    throw new Error("unknown boot has no escape");
await S.shot("01-confirmed-check-available");
await S.click(S.T("Check after restart"));
await S.expectScreen("audio-not-ready");
if (S.has(S.T("Check after restart")))
    throw new Error("second check offered in same launch");
await S.shot("02-check-used");
return "relaunch";
//=== phase 2: another editor launch re-arms the one explicit check
await S.expectScreen("audio-not-ready");
if (!S.has(S.T("Check after restart")))
    throw new Error("new launch did not re-arm check");
await S.shot("03-relaunched-check");
