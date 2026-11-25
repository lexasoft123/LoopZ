//=== phase 1: read-only admission separates waiting from another reload
await S.toPrepared();
await S.native("helper", {
    action: "migrate",
    mode: "timeout",
    timeoutCompletes: false,
});
await S.click(S.T("Update LoopZ"));
await S.expectScreen("recovery");
S.expectNotice(
    "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.",
);
if (S.has(S.T("Restore and reload")))
    throw new Error("restore offered before checking");
await S.shot("01-unknown-wait");
await S.native("helper", { action: "identity-status", mode: "busy" });
await S.click(S.T("Check again"));
await S.expectScreen("recovery");
if ((await S.native("facts")).lastHelperRequest.action !== "identity-status")
    throw new Error("check mutated audio");
await S.native("helper", { action: "identity-status", mode: "unavailable" });
await S.click(S.T("Check again"));
S.expectNotice(
    "Allow LoopZ in System Settings > General > Login Items & Extensions, then try again.",
);
await S.shot("02-helper-needs-approval");
await S.click(S.T("Open Login Items & Extensions"));
await S.native("helper", { action: "identity-status", mode: "ok" });
await S.click(S.T("Try again"));
S.expectNotice(
    "The check finished. You can choose Restore and reload. Sound from all apps pauses, and this can take several minutes.",
);
await S.shot("03-checked-idle");
await S.native("helper", { action: "repair", mode: "busy" });
await S.click(S.T("Restore and reload"));
S.expectNotice(
    "LoopZ is still working or could not confirm how the update ended. Wait a few minutes, then check again.",
);
if ((await S.native("facts")).pendingPhase !== "requesting")
    throw new Error("busy cleared unknown outcome");
await S.shot("04-repair-busy-still-unknown");
await S.click(S.T("Check again"));
await S.native("helper", {
    action: "repair",
    mode: "timeout",
    timeoutCompletes: false,
});
await S.click(S.T("Restore and reload"));
await S.shot("05-second-timeout");
await S.click(S.T("Check again"));
await S.native("helper", { action: "repair", mode: "restore-ok" });
await S.click(S.T("Restore and reload"));
await S.expectScreen("restored");
await S.click(S.T("Try again"));
await S.native("helper", { action: "migrate", mode: "ok" });
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
