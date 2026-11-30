// Another account on this Mac still runs the old LoopZ, then signs out. A third
// account is signed out (dormant) and must be told to open LoopZ once.
//=== phase 1: blocked until the other account signs out
await S.native("helper", {
    action: "migrate",
    mode: "other-active",
    otherActive: ["sam"],
    otherDormant: ["ana"],
});
await S.toPrepared();
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("other-account-active");
const sentence = S.T(
    "Sign out of {names} or quit LoopZ there, then try again.",
    { names: "sam" },
);
if (!S.regionText().includes(sentence))
    throw new Error(`should say "${sentence}": ${S.regionText()}`);
await S.shot("01-other-account-active");
let facts = await S.native("facts");
if (facts.legacyLogin.removals !== 0 || facts.legacySetup.removals !== 0)
    throw new Error(
        "nothing may be retired while another account still runs the old app",
    );

//=== phase 2: sam signs out; the migration finishes and names the dormant account's duty
await S.native("helper", { action: "migrate", mode: "ok", otherActive: [] });
await S.click(S.T("Try again"));
await S.expectScreen("success");
S.expectNotice(
    "Other accounts on this Mac need to open LoopZ once to finish the update. LoopZ will not start at login for them until then.",
);
await S.shot("02-success-dormant");
facts = await S.native("facts");
if (facts.legacySetup.removals !== 1 || facts.legacyLogin.removals !== 1)
    throw new Error("this account should now be retired");
