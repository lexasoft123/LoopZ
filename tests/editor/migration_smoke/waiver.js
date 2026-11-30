// Skip all consents: the waiver path. Nothing is asked of the Engine.
//=== phase 1
await S.toPrepared();
for (const kind of ["microphone", "application-capture"])
    if (
        !S.rowText(kind).includes(
            S.T(
                kind === "microphone"
                    ? "If you skip, microphone sources stay silent until you allow LoopZ Engine in Privacy settings."
                    : "If you skip, app audio sources stay silent until you allow LoopZ Engine in Privacy settings.",
            ),
        )
    )
        throw new Error(
            `${kind} does not say what skipping costs: ${S.rowText(kind)}`,
        );
await S.expectUpdate(false);
await S.click(S.T("Skip microphone for now"));
await S.expectRow("microphone", "Skipped");
await S.expectUpdate(false);
await S.click(S.T("Skip app audio for now"));
await S.expectRow("application-capture", "Skipped");
await S.expectUpdate(true);
S.invariants("sheet-prepared");
await S.shot("01-skipped");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
await S.shot("02-success");
const facts = await S.native("facts");
const request = facts.lastMigrateRequest;
if (
    request.consentWaived.microphone !== true ||
    request.consentWaived["application-capture"] !== true
)
    throw new Error(
        "both skips must reach the helper: " + JSON.stringify(request),
    );
if (Object.keys(request.consent).length)
    throw new Error(
        "no answer may be invented: " + JSON.stringify(request.consent),
    );
S.expectCalls(facts, []);
