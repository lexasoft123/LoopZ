// A prepared update exists, then launch cannot read the saved mix (routes.json). Native
// refuses Recover for a prepared record and accepts cancel, so the screen must offer a
// WORKING exit: Start over (and not an enabled Recover that always fails).
//=== phase 1: a prepared update, then the saved mix becomes unreadable before the relaunch
await S.toPrepared();
await S.native("routes", { corrupt: true });
return "relaunch";

//=== phase 2: the launch retry cannot read it: Start over is the way out
await S.expectScreen("recovery");
S.expectNotice(
    "LoopZ could not read what it saved for this update. Start over to try again.",
);
if (S.has(S.T("Recover")))
    throw new Error(
        "Recover is refused natively for a prepared record and must not be offered",
    );
if (!S.isEnabled(S.T("Start over")))
    throw new Error(
        "Start over works natively for a prepared record and must be enabled",
    );
await S.shot("01-unreadable-mix");
let facts = await S.native("facts");
if (!facts.pendingExists)
    throw new Error("the prepared record should still be on disk");
// Driven through the real bridge: native must ACCEPT it (S.click asserts that).
await S.click(S.T("Start over"));
await S.expectScreen("sheet");
facts = await S.native("facts");
if (facts.pendingExists)
    throw new Error("Start over must remove the prepared record");
if (facts.legacyLogin.removals !== 0)
    throw new Error("Start over must not touch the old login item");
if (facts.current.status === 1 || facts.current.status === 2)
    throw new Error(
        "Start over must restore the new login item: " +
            JSON.stringify(facts.current),
    );

//=== phase 3: with the saved mix readable again, the update goes through
await S.native("routes", { kinds: ["microphone", "application-capture"] });
await S.toPrepared();
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts3 = await S.native("facts");
if (facts3.pendingExists)
    throw new Error("the pending record outlived the migration");
