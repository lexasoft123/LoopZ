// macOS wants the user to approve the new login item: Open Login Items, then retry.
//=== phase 1: preparing shows the login step as needing approval, not as a failure
await S.toPrepared();
const login = [...document.querySelectorAll(".lz-mig-steps li")].find((li) =>
    li.textContent.includes(S.T("Set up start at login")),
);
if (login?.dataset.status !== "needs-approval")
    throw new Error("login step should need approval: " + login?.outerHTML);
await S.allow("microphone");
await S.allow("application-capture");
await S.click(S.T("Update LoopZ"));

//=== phase 2: the banner offers Open Login Items, and Continue does not skip approval
await S.expectScreen("login-approval");
for (const name of ["Open Login Items & Extensions", "Continue", "Keep it off"])
    if (!S.isEnabled(S.T(name)))
        throw new Error(`${name} is not usable on the approval banner`);
await S.shot("01-approval");
let facts = await S.native("facts");
if (facts.legacySetup.removals !== 1)
    throw new Error("the old setup helper should already be retired");
if (facts.legacyLogin.removals !== 0)
    throw new Error(
        "the old login item must stay until the new one is enabled",
    );
await S.click(S.T("Continue"));
await S.sleep(600);
await S.expectScreen("login-approval");
facts = await S.native("facts");
if (facts.legacyLogin.removals !== 0)
    throw new Error("Continue without approval removed the old login item");
await S.click(S.T("Open Login Items & Extensions"));
await S.waitFor(
    async () => (await S.native("facts")).loginSettingsOpened === 1,
    "System Settings to open",
);
await S.click(S.T("Continue"));
await S.expectScreen("success");
await S.shot("02-success");
facts = await S.native("facts");
if (facts.current.status !== 1)
    throw new Error(
        "the new login item should be enabled: " +
            JSON.stringify(facts.current),
    );
if (facts.legacyLogin.removals !== 1)
    throw new Error("the old login item should be gone now");
if (facts.pendingExists)
    throw new Error("the pending record outlived the migration");
