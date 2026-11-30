//=== phase 1: shared cleanup must not hide another account's admission
await S.expectScreen("sheet");
S.expectNotice(
    "An old LoopZ item may still be listed in System Settings > General > Login Items & Extensions. You can turn it off.",
);
await S.shot("01-shared-note-and-account-sheet");
await S.click(S.T("Done"));
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
if ((await S.native("facts")).legacySetup.removals !== 1)
    throw new Error("account admission repeated the shared refusal");
await S.shot("02-account-complete-without-duplicate-note");
return "relaunch";
//=== phase 2: completed account only observes the shared item
await S.waitFor(
    () => !document.querySelector('[data-screen="legacy-items-remain"]'),
    "shared note stays consumed",
);
if ((await S.native("facts")).legacySetup.removals !== 1)
    throw new Error("completed account retried shared cleanup");
await S.shot("03-account-note-stays-consumed");
