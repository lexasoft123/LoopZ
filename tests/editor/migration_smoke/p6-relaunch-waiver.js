// T4: real persisted prepared record, a denial, a skip and process relaunch.
//=== phase 1
await S.native("consent", { kind: "microphone", outcomes: ["denied"] });
await S.toPrepared();
await S.click(S.T("Allow microphone"));
await S.expectRow("microphone", "Not allowed");
await S.click(S.T("Skip microphone for now"));
await S.expectRow("microphone", "Skipped");
return "relaunch";
//=== phase 2
await S.expectScreen("sheet-prepared");
await S.expectRow("microphone", "Skipped");
if (S.regionText().includes(S.T("We could not read your previous setting.")))
    throw new Error("known login lost on relaunch");
await S.native("consent", { kind: "microphone", outcomes: ["denied"] });
await S.click(S.T("Check microphone again"));
await S.expectRow("microphone", "Skipped");
if (!S.isEnabled(S.T("Update LoopZ")))
    throw new Error("Check again lost the waiver");
await S.shot("01-relaunched-skipped");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
await S.click(S.T("Done"));
