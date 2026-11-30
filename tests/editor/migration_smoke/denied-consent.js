// macOS keeps a stored denial and never prompts again, so a denied row must not offer a
// no-op Allow. It explains the block, opens the right Privacy pane, re-checks only when
// the user asks (Check again) or returns from System Settings, and never loops.
await S.native("consent", {
    kind: "microphone",
    outcomes: [
        "not-determined",
        "denied",
        "denied",
        "denied-slow",
        "authorized",
    ],
});
await S.native("consent", {
    kind: "application-capture",
    outcomes: ["denied", "authorized"],
});
await S.toPrepared();
const blocked = {
    microphone:
        "macOS has this blocked for LoopZ Engine. Allow it in System Settings → Privacy & Security → Microphone, or skip for now.",
    "application-capture":
        "macOS has this blocked for LoopZ Engine. Allow it in System Settings → Privacy & Security → System Audio Recording, or skip for now.",
};
const names = {
    microphone: {
        allow: "Allow microphone",
        open: "Open microphone privacy settings",
        again: "Check microphone again",
        skip: "Skip microphone for now",
    },
    "application-capture": {
        allow: "Allow app audio",
        open: "Open app audio privacy settings",
        again: "Check app audio again",
        skip: "Skip app audio for now",
    },
};
const expectBlocked = (kind) => {
    const n = names[kind];
    if (S.has(S.T(n.allow)))
        throw new Error(`a denied ${kind} row offers a no-op Allow`);
    if (!S.rowText(kind).includes(S.T(blocked[kind])))
        throw new Error(
            `${kind} does not explain the block: ${S.rowText(kind)}`,
        );
    for (const key of [n.open, n.again, n.skip])
        if (!S.has(S.T(key), S.row(kind)))
            throw new Error(`a denied ${kind} row has no "${S.T(key)}"`);
    // The visible caption of the primary action is the existing "Open settings".
    const open = S.find(S.T(n.open)).element;
    if (
        S.name(open) !== S.T(n.open) ||
        !open.textContent.includes(S.L("Open settings"))
    )
        throw new Error(`Open settings is mislabelled: ${open.outerHTML}`);
};
const openSettings = async (kind, pane, count) => {
    await S.click(S.T(names[kind].open));
    await S.waitFor(
        async () => (await S.native("facts")).privacyOpened.length === count,
        "the Privacy settings to open",
    );
    const opened = (await S.native("facts")).privacyOpened;
    if (!opened[count - 1].endsWith(pane))
        throw new Error("wrong Privacy pane: " + opened);
};
const asks = async () => (await S.native("facts")).consentCalls.length;
const comeBack = () => {
    window.dispatchEvent(new Event("blur"));
    window.dispatchEvent(new Event("focus"));
};

S.D = { blocked, names, expectBlocked, openSettings, asks, comeBack };

//=== phase 1: microphone. A first ask that macOS leaves undetermined still offers a real ask
const { blocked, names, expectBlocked, openSettings, asks, comeBack } = S.D;
await S.click(S.T(names.microphone.allow));
// The production decoder reads an undetermined answer as "could not verify": the row
// keeps a real ask (Try again), never the denied controls.
await S.expectRow("microphone", "Couldn't verify");
if (S.has(S.T(names.microphone.again)) || S.has(S.T(names.microphone.open)))
    throw new Error("an undetermined row must not show the denied controls");
// Then macOS answers with the stored denial straight away.
await S.click(S.T("Try microphone again"));
await S.expectRow("microphone", "Not allowed");
expectBlocked("microphone");
await S.shot("01-denied");
S.invariants("sheet-prepared");
await openSettings("microphone", "Privacy_Microphone", 1);
// Returning from System Settings checks once. It is still denied, so it stops there.
if ((await asks()) !== 2) throw new Error("opening settings must not ask");
comeBack();
await S.waitFor(async () => (await asks()) === 3, "the check on return");
await S.sleep(400);
comeBack();
await S.sleep(400);
if ((await asks()) !== 3)
    throw new Error("a still-denied answer must not trigger another check");
await S.expectRow("microphone", "Not allowed");
expectBlocked("microphone");

//=== phase 2: Check again keeps the layout still while macOS is asked
const { blocked, names, expectBlocked, openSettings, asks, comeBack } = S.D;
const layout = S.watchLayout([
    () => S.row("microphone"),
    () => S.row("application-capture"),
    () => document.querySelector("[data-mig-update]"),
]);
await S.click(S.T(names.microphone.again));
await S.waitFor(async () => (await asks()) === 4, "Check again to ask");
await S.expectRow("microphone", "Not allowed");
await S.waitFor(
    () => S.isEnabled(S.T(names.microphone.again)),
    "Check again to settle",
);
await S.sleep(300);
const samples = layout.stop();
if (!samples.some((sample) => sample.screen === "busy"))
    throw new Error(
        "the asking state was never shown: the layout test saw nothing",
    );
const shapes = new Set(samples.map((sample) => sample.boxes.join("|")));
if (shapes.size !== 1)
    throw new Error(
        "the layout moved while asking: " + [...shapes].join("  vs  "),
    );
expectBlocked("microphone");
await S.shot("02-checked-again");
// The user allows it in System Settings and returns: Allowed without another click.
await openSettings("microphone", "Privacy_Microphone", 2);
comeBack();
await S.expectRow("microphone", "Allowed");
if (S.has(S.T(names.microphone.again)) || S.has(S.T(names.microphone.open)))
    throw new Error("an allowed row still offers the denial controls");

//=== phase 3: app audio: its own pane, Check again after the user enabled it
const { blocked, names, expectBlocked, openSettings, asks, comeBack } = S.D;
await S.click(S.T(names["application-capture"].allow));
await S.expectRow("application-capture", "Not allowed");
expectBlocked("application-capture");
await openSettings("application-capture", "Privacy_AudioCapture", 3);
await S.click(S.T(names["application-capture"].again));
await S.expectRow("application-capture", "Allowed");
S.invariants("sheet-prepared");
await S.expectUpdate(true);

//=== phase 4: the logs explain the denial and the update goes through
const { blocked, names, expectBlocked, openSettings, asks, comeBack } = S.D;
await S.openLogs();
await S.expectLogs([
    "identity consent: kind=microphone is denied by macOS",
    "identity consent: kind=application-capture is denied by macOS",
    "consentStatus=denied",
]);
await S.closeLogs();
await S.click(S.T("Update LoopZ"));
await S.expectScreen("success");
const facts = await S.native("facts");
S.expectCalls(facts, [
    "microphone:not-determined",
    "microphone:denied",
    "microphone:denied",
    "microphone:denied-slow",
    "microphone:authorized",
    "application-capture:denied",
    "application-capture:authorized",
]);
