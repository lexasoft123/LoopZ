//=== phase 1: interrupted no-reload retry -> unknown reply -> repair -> commit
await S.expectScreen("audio-not-ready");
if (!S.has(S.T("Try again")))
    throw new Error("interrupted retry has no forward action");
await S.shot("01-interrupted-retry");
await S.native("defaults-warning", { value: true });
await S.native("helper", {
    action: "migrate",
    mode: "timeout",
    timeoutCompletes: false,
});
await S.click(S.T("Try again"));
await S.expectScreen("recovery");
S.expectNotice(
    "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.",
);
S.expectNotice(
    "Your Mac's default sound devices may have changed; check Sound settings.",
);
if (S.has(S.T("Retry and reload")))
    throw new Error("unknown outcome offers migration retry");
await S.shot("02-unknown-outcome");
await S.native("helper", { action: "repair", mode: "restore-ok" });
await S.click(S.T("Check again"));
await S.click(S.T("Restore and reload"));
await S.expectScreen("rolled-back");
S.expectNotice(
    "Your Mac's default sound devices may have changed; check Sound settings.",
);
await S.shot("03-restored-with-warning");
await S.native("helper", { action: "migrate", mode: "ok" });
await S.click(S.T("Start over"));
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
S.expectNotice(
    "Your Mac's default sound devices may have changed; check Sound settings.",
);
await S.shot("04-complete-with-warning");
