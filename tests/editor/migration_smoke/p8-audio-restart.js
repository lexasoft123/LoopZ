//=== phase 1: an actual activation cannot restart audio; keep the durable stop
await S.native("helper", { action: "migrate", mode: "activation-two-step" });
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("activation-required");
await S.native("helper", { action: "migrate", mode: "audio-restart-failed" });
await S.click(S.T("Reload audio"));
await S.expectScreen("audio-not-ready");
S.expectNotice(
    "Audio is still too slow to start. The previous version of LoopZ was put back and your mixes are safe. Restart your Mac, then open LoopZ to finish updating.",
);
S.expectNotice(
    "Your Mac's default sound devices may have changed; check Sound settings.",
);
if (S.has(S.T("Try again")) || S.has(S.T("Reload audio")))
    throw new Error("restart failure offers another reload");
if (!(await S.native("facts")).pendingExists)
    throw new Error("restart stop lost E2");
await S.shot("01-restart-required");
return "relaunch";
//=== phase 2: relaunch before a Mac restart keeps the instruction
await S.expectScreen("audio-not-ready");
S.expectNotice(
    "Audio is still too slow to start. The previous version of LoopZ was put back and your mixes are safe. Restart your Mac, then open LoopZ to finish updating.",
);
if (S.has(S.T("Try again"))) throw new Error("relaunch bypasses restart stop");
await S.shot("02-restart-still-required");
