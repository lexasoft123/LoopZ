// macOS drops the new login item while the helper is migrating and refuses to add
// it again: a genuine retirement-pending banner with Retry/Keep it off. The
// committed account record remains, and the workspace stays usable.
//=== phase 1: the banner
await S.native("login", { dropDuringMigrate: true });
await S.toPrepared();
await S.allow("microphone");
await S.allow("application-capture");
let facts = await S.native("facts");
if (facts.current.status !== 1)
    throw new Error("the new login item should start enabled");
await S.click(S.T("Update LoopZ"));
await S.expectScreen("retirement-pending");
S.expectNotice(
    "LoopZ is updated, but start at login is not ready. Try again or keep it off.",
);
if (!S.isEnabled(S.T("Retry")) || !S.isEnabled(S.T("Keep it off")))
    throw new Error(
        "a target registration failure must offer a real way forward",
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
await S.expectLogs([
    "state=retirement-pending",
    "code=target-login-unavailable",
]);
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
