//=== phase 1: no reload, one explicit delayed retry, then the cap
await S.native("helper", { action: "migrate", mode: "audio-slow" });
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("audio-not-ready");
S.expectNotice(
    "Audio was too slow to start. Nothing was changed. Try again in a few minutes.",
);

await S.shot("01-audio-slow");
await S.click(S.T("Try again"));
await S.expectScreen("audio-not-ready");
if (S.has(S.T("Try again")) || S.has(S.T("Retry and reload")))
    throw new Error("slow audio bypasses cap");
if (
    (await S.native("facts")).helperCalls.filter((x) => x === "migrate")
        .length !== 2
)
    throw new Error("one click duplicated migration");
await S.shot("02-audio-slow-cap");
