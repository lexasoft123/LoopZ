// macOS drops the new login item while the helper is migrating and refuses to add
// it again: an informational banner, no blocked workspace, and a way forward later.
//=== phase 1: the banner
await S.native("login", { dropDuringMigrate: true });
await S.toPrepared();
await S.allow("microphone");
await S.allow("application-capture");
let facts = await S.native("facts");
if (facts.current.status !== 1)
    throw new Error("the new login item should start enabled");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("login-unavailable");
S.expectNotice(
    "macOS could not add LoopZ to Login Items. You can turn it on later in Settings.",
);
await S.shot("01-login-unavailable");
facts = await S.native("facts");
if (facts.legacyLogin.removals !== 0)
    throw new Error("the old login item must stay until the new one works");
if (!facts.pendingExists)
    throw new Error("the update record is kept for the retry");
if (document.querySelector(".lz-migration"))
    throw new Error("an informational banner must not block the workspace");
if (!S.isEnabled(S.T("Settings")))
    throw new Error("the workspace must stay usable");
await S.openLogs();
await S.expectLogs(["state=login-item-unavailable"]);
await S.closeLogs();
await S.native("login", { registerMode: 0 });
return "relaunch";

//=== phase 2: after a relaunch macOS can add it: approve, then done
await S.expectScreen("login-approval");
await S.click(S.T("Continue"));
await S.expectScreen("success");
const facts = await S.native("facts");
if (facts.current.status !== 1)
    throw new Error("the login item should be enabled now");
if (facts.legacyLogin.removals !== 1)
    throw new Error("the old login item should be retired now");
if (facts.pendingExists)
    throw new Error("the pending record outlived the migration");
