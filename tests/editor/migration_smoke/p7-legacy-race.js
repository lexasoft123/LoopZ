//=== phase 1: both unregisters fail, but fresh 0/3 observations prove retirement
await S.toPrepared();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (
    facts.pendingExists ||
    facts.legacyLogin.removals !== 1 ||
    facts.legacySetup.removals !== 1
)
    throw new Error(
        "both legacy results did not converge: " + JSON.stringify(facts),
    );
if (S.has(S.T("Open Login Items & Extensions")))
    throw new Error("a removed legacy item was announced");
await S.shot("01-fresh-absent-completion");
await S.click(S.T("Done"));
