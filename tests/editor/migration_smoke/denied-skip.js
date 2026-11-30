// A denied row can be skipped for now. The skip reaches the helper, and nothing is
// invented for the skipped kind.
await S.native("consent", { kind: "microphone", outcomes: ["authorized"] });
await S.native("consent", {
    kind: "application-capture",
    outcomes: ["denied"],
});
await S.toPrepared();
await S.allow("microphone");
await S.click(S.T("Allow app audio"));
await S.expectRow("application-capture", "Not allowed");
if (S.has(S.T("Allow app audio")))
    throw new Error("a denied app audio row offers a no-op Allow");
await S.expectUpdate(false);
await S.click(S.T("Skip app audio for now"));
await S.expectRow("application-capture", "Skipped");
await S.expectUpdate(true);
// Skipped but still denied by macOS: Allow would only return the stored denial (and drop
// the skip), so the row keeps Open settings and Check again instead.
if (S.has(S.T("Allow app audio")))
    throw new Error("a skipped, still-denied row must not offer a no-op Allow");
for (const key of ["Open app audio privacy settings", "Check app audio again"])
    if (!S.has(S.T(key), S.row("application-capture")))
        throw new Error(`a skipped, denied row has no "${S.T(key)}"`);
S.invariants("sheet-prepared");
await S.shot("01-skipped");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
const request = facts.lastMigrateRequest;
if (request.consentWaived["application-capture"] !== true)
    throw new Error("the skip was not sent: " + JSON.stringify(request));
if (request.consent["application-capture"] === "authorized")
    throw new Error("a skipped kind must not be reported as allowed");
S.expectCalls(facts, ["microphone:authorized", "application-capture:denied"]);
