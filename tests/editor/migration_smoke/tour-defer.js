// The first-run welcome card ("New to LoopZ?") must never sit on the update
// screens, at the 1080x650 minimum window or narrower. It is deferred, not
// dropped: it shows once the update screen is gone, unless the tour was seen.
// Variants: fresh (empty WebKit store), pending (a store with other keys and the
// tour still pending) and seen (the tour already finished).
//=== phase 1: the update screens, walked with the tour pending
const facts0 = await S.native("facts");
const variant = facts0.variant;
const key = "loopz-tour-v1";
const stored = localStorage.getItem(key);
const expected = { fresh: null, pending: "pending", seen: "seen" }[variant];
if (stored !== expected)
    throw new Error(
        `the ${variant} store should hold ${expected} but holds ${stored}`,
    );
if (innerWidth !== facts0.size[0])
    throw new Error(`the window is ${innerWidth} wide, not ${facts0.size[0]}`);
const noCard = (where) => {
    if (S.tourCardVisible())
        throw new Error(
            `the welcome card shows over ${where}: ${S.regionText()}`,
        );
};
await S.expectScreen("sheet");
noCard("the update sheet");
await S.shot("01-sheet");
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
noCard("the prepared sheet");
// Show logs and Start over are the controls the card used to cover.
await S.openLogs();
await S.closeLogs();
await S.click(S.T("Start over"));
await S.expectScreen("sheet");
noCard("the sheet after Start over");
await S.click(S.T("Continue"));
await S.expectScreen("sheet-prepared");
await S.allow("microphone");
await S.allow("application-capture");
await S.shot("02-prepared");
await S.click(S.T("Update LoopZ"));
await S.waitFor(
    () => ["busy", "success"].includes(S.screen()),
    "the update to start",
);
// Only while the busy screen owns the workspace: the success banner may share it.
if (S.screen() === "busy") noCard("the busy screen");

//=== phase 2: after the update the card comes back, unless the tour was seen
const variant = (await S.native("facts")).variant;
await S.expectScreen("success");
if (variant === "seen") {
    await S.sleep(600);
    if (S.tourCardVisible()) throw new Error("a seen tour must not come back");
    if (localStorage.getItem("loopz-tour-v1") !== "seen")
        throw new Error("seen was lost");
} else {
    await S.waitFor(() => S.tourCardVisible(), "the deferred welcome card");
    await S.shot("03-deferred-card");
    if (!S.isEnabled(S.T("Take a tour")))
        throw new Error("Take a tour is not usable");
    await S.click(S.T("Not now"));
    await S.waitFor(() => !S.tourCardVisible(), "the welcome card to close");
    if (localStorage.getItem("loopz-tour-v1") !== "seen")
        throw new Error("Not now must remember the tour");
}
S.invariants("success");
