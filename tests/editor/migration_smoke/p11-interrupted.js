//=== phase 1: an interrupted retry is not fresh preservation proof
await S.expectScreen("audio-not-ready");
S.expectNotice("The last attempt did not finish. Try again in a few minutes.");
if (
    S.regionText().includes(
        S.T(
            "Audio was too slow to start. Nothing was changed. Try again in a few minutes.",
        ),
    )
)
    throw new Error("interrupted outcome claims no change");
await S.shot("01-interrupted-neutral");
await S.native("helper", { action: "migrate", mode: "audio-slow" });
await S.click(S.T("Try again"));
await S.expectScreen("audio-not-ready");
S.expectNotice(
    "Audio was too slow to start. Nothing was changed. Try again in a few minutes.",
);
await S.shot("02-fresh-readiness-reply");
await S.native("helper", { action: "migrate", mode: "ok" });
await S.click(S.T("Try again"));
await S.expectScreen("success");
