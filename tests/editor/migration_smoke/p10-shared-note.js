//=== phase 1: a shared Setup refusal is a one-time, non-blocking note
await S.expectScreen("legacy-items-remain");
if ((await S.native("facts")).pendingExists)
    throw new Error("shared cleanup created account debt");
await S.shot("01-shared-setup-note");
await S.click(S.T("Done"));
return "relaunch";
//=== phase 2: relaunch only observes the old item, without announcing it again
await S.waitFor(
    () => !document.querySelector('[data-screen="legacy-items-remain"]'),
    "one-time note to stay dismissed",
);
const facts = await S.native("facts");
if (facts.legacySetup.removals !== 1)
    throw new Error("shared item was unregistered twice");
await S.shot("02-shared-note-not-repeated");
