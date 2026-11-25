//=== phase 1: 0/3 skip unregister even when the injected call would return EPERM/113
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (
    facts.pendingExists ||
    facts.legacyLogin.removals ||
    facts.legacySetup.removals
)
    throw new Error(
        "absent legacy items were unregistered: " + JSON.stringify(facts),
    );
if (S.has(S.T("Open Login Items & Extensions")))
    throw new Error("absent legacy item announced to the user");
await S.shot("01-silent-completion");
await S.click(S.T("Done"));
