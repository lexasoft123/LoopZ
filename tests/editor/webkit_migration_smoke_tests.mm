// Production-wired end-to-end smoke test of the identity migration.
//
// It walks the migration the way a user does, through the REAL stack: the built
// interface bundle in a real WKWebView, the real LZBridge (bridge.mm), the real
// IdentityEditorMigration (identity_account.mm), the real login.mm adapter
// (makeIdentityEditorOperations) and the real consent decoder
// (makeMigrationConsentRequest / decodeMigrationConsent).
//
// Only SYSTEM edges are replaced, by fakes that answer from a scripted World:
//   SMAppService                  SmokeLoginItem
//   privileged setup helper       fakeHelper (real request validator, helper-shaped replies)
//   Engine signature check/launch fakeEngineValidate / fakeEngineCommand
//   TCC answers                   the JSON the Engine would print, per outcome
//   launchctl / Engine session    SmokeSession (records, never launches)
//   Core Audio device inventory   injected provider (production edit: bridge.mm)
//   System Settings / URL opens   swizzled and checked against an exact allow-list
//   filesystem                    a private root under the temp directory
//   release-check network         tripwire on -[LZReleaseUpdates check]
//
// ENFORCED (exit 70 before the real action, for code linked into this binary): the
// SMAppService factories, URL and Settings opens, the release check, the AVCaptureDevice
// TCC calls, requestAudioMaintenance, the production consent / microphone / install-probe /
// session factories and sessionCommand (denied_production.mm), posix_spawn and the hardware
// Core Audio entry points (denied_system_edges.cpp). NOT enforced: calls made by system
// frameworks inside the process, file system access (RealHomeGuard only detects a change
// to LoopZ-owned app data after the run), the TCC database and launchd. docs/validation.md
// has the full statement.
//
// Usage: <interface-dir> <scenario[:variant]> <language: en|ru|zh> [WxH]
// Environment: LOOPZ_SMOKE_ARTIFACTS=<dir> writes screenshots (opt-in).
#include "../../native/platform/macos/desktop/desktop.hpp"
#include "../../native/platform/macos/desktop/app_log.hpp"
#include "../../native/platform/macos/desktop/audio_maintenance_service.hpp"
#include "../../native/platform/macos/desktop/identity_account.hpp"
#include "../../native/platform/macos/desktop/identity_migration.hpp"
#include "../../native/platform/macos/desktop/login_testing.hpp"
#include "../../native/platform/macos/desktop/microphone_setup.hpp"
#include "../../native/platform/macos/desktop/session_host.hpp"
#include "webkit_page_visibility.hpp"
#include <loopz/macos/identities.hpp>
#import <objc/runtime.h>
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <deque>
#include <filesystem>
#include <fstream>
#include <map>
#include <set>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <thread>
#include <sys/stat.h>
#include <pwd.h>
#include <unistd.h>

using namespace loopz::macos;
namespace fs = std::filesystem;

namespace {
// ---- loud failure ---------------------------------------------------------
// Production swallows exceptions from adapters (identity_account.cpp turns them
// into a "failed" screen, the bridge into identity-bridge-failed, the consent
// request into engine-unavailable), so a throwing fake would look like a normal
// failure scenario. A tripwire therefore ends the whole process at once with a
// non-zero status (_exit, not abort: a crash would make macOS write a crash
// report into ~/Library for what is a deliberate, reported failure).
[[noreturn]] void tripwire(const std::string& what) {
    std::fprintf(stderr, "SMOKE TRIPWIRE: a real system edge was reached: %s\n", what.c_str());
    std::fflush(stderr);
    _exit(70);
}
void expect(bool condition, const std::string& what) {
    if (!condition) {
        std::fprintf(stderr, "SMOKE ASSERTION FAILED: %s\n", what.c_str());
        std::fflush(stderr);
        _exit(71);
    }
}
NSString* ns(const std::string& value) {
    return [NSString stringWithUTF8String:value.c_str()];
}
std::string str(NSString* value) {
    return value ? std::string(value.UTF8String) : std::string();
}
NSData* json(id value) {
    return [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
}
std::string jsonString(id value) {
    NSData* data = json(value);
    return std::string(static_cast<const char*>(data.bytes), data.length);
}
} // namespace

// ---- fake SMAppService --------------------------------------------------------
@interface SmokeLoginItem : SMAppService
@property(copy) NSString* label;
@property SMAppServiceStatus fakeStatus;
// 0: registering enables it, 1: registering needs user approval, 2: registering fails.
@property int registerMode;
@property int registrations;
@property int removals;
// Unregistering fails and leaves the item registered (a stuck legacy item).
@property bool failRemove;
@property NSInteger removeFailureCode;
@property bool changeAfterFailure;
@property int failedStatus;
@end
@implementation SmokeLoginItem
- (SMAppServiceStatus)status {
    return self.fakeStatus;
}
- (BOOL)registerAndReturnError:(NSError**)error {
    ++_registrations;
    if (_registerMode == 2) {
        if (error)
            *error = [NSError errorWithDomain:@"SMAppServiceErrorDomain"
                                         code:kSMErrorInternalFailure
                                     userInfo:@{
                                         NSLocalizedDescriptionKey :
                                             @"Operation not permitted (SMOKE-RAW-login-failure)"
                                     }];
        return NO;
    }
    _fakeStatus =
        _registerMode == 1 ? SMAppServiceStatusRequiresApproval : SMAppServiceStatusEnabled;
    return YES;
}
- (BOOL)unregisterAndReturnError:(NSError**)error {
    ++_removals;
    if (_failRemove) {
        if (_changeAfterFailure)
            _fakeStatus = static_cast<SMAppServiceStatus>(_failedStatus);
        if (error)
            *error = [NSError
                errorWithDomain:@"SMAppServiceErrorDomain"
                           code:_removeFailureCode ?: kSMErrorInternalFailure
                       userInfo:@{
                           NSLocalizedDescriptionKey : @"Operation not permitted (SMOKE-RAW-retire)"
                       }];
        return NO;
    }
    _fakeStatus = SMAppServiceStatusNotRegistered;
    return YES;
}
- (void)unregisterWithCompletionHandler:(void (^)(NSError*))handler {
    (void)handler;
    tripwire("-[SMAppService unregisterWithCompletionHandler:] (only the helper client uses it)");
}
@end

// Called by denied_production.mm and denied_system_edges.cpp: a production launch or Core
// Audio entry point was reached from code linked into this binary.
[[noreturn]] void smokeEdgeDenied(const char* what) {
    tripwire(what);
}

namespace {
struct World {
    std::mutex mutex;
    fs::path root, home, support, artifacts, sealedEngine;
    std::string scenario, language, variant;
    bool defaultsWarning{false};
    std::string bootSession{"fixture-boot"};
    std::vector<std::string> sentinels;
    SmokeLoginItem *current{nil}, *legacyLogin{nil}, *legacySetup{nil};
    // Modelled machine state behind the faked probe and helper.
    bool machineMigrated{false}, accountLegacy{true}, legacyDaemon{true};
    bool timeoutCompletesInBackground{true};
    // macOS drops the new login item while the helper is migrating (an async BTM loss).
    bool dropLoginDuringMigrate{false};
    // The installed app is reachable (false = "wrong-location" for every action).
    std::atomic<bool> installed{true};
    // Window size and localStorage keys a previous run of the app would have left.
    int width{1080}, height{860};
    std::map<std::string, std::string> storage;
    // Every identity action the page sent through the real bridge and how native answered
    // (SmokeTap). A refusal is a top-level ok:false reply.
    struct TapEntry {
        std::string action, kind, code, state;
        bool done{false}, refused{false};
    };
    std::vector<TapEntry> tap;
    int tapInflight{0};
    // Settled blocking screens the driver asserted, and those on which a forward control
    // was DRIVEN and natively accepted. Visited but never proven fails the run.
    std::set<std::string> visits, proofs;
    bool approveLoginOnOpen{true};
    NSArray* otherActive {
        @[]
    };
    NSArray* otherDormant {
        @[]
    };
    std::map<std::string, std::string> helperMode; // action -> mode
    // What the fakes saw.
    std::vector<std::string> helperCalls, consentCalls, privacyOpened;
    NSDictionary* lastHelperRequest{nil};
    std::map<std::string, NSDictionary*> helperRequests; // by action
    int loginSettingsOpened{0}, sessionLaunches{0}, inventoryReads{0};
    std::map<std::string, std::deque<std::string>> consentScript;
    std::string stashedOutcome;
    bool validateFails{false}; // The next Engine signature check fails (consumed once).
    std::atomic<bool> retryDone{false};
};
World* gWorld = nullptr;

// ---- routes.json: the saved graph that decides the required consent --------------
void writeRoutes(World& w, const std::vector<std::string>& kinds) {
    NSMutableArray* bindings = [NSMutableArray array];
    for (const auto& kind : kinds)
        [bindings addObject:@{@"kind" : kind == "microphone" ? @"input-device" : @"application"}];
    NSDictionary* document = @{@"devices" : @[ @{@"id" : @"mix", @"bindings" : bindings} ]};
    const auto path = w.support / "routes.json";
    NSData* data = json(document);
    [data writeToFile:ns(path.string()) atomically:YES];
    chmod(path.c_str(), 0600);
}

NSString* pendingPhase(World& w) {
    NSData* data =
        [NSData dataWithContentsOfFile:ns((w.support / "identity-account-pending.plist").string())];
    id record = data ? [NSPropertyListSerialization propertyListWithData:data
                                                                 options:0
                                                                  format:nil
                                                                   error:nil]
                     : nil;
    return
        [record isKindOfClass:NSDictionary.class] && [record[@"phase"] isKindOfClass:NSString.class]
            ? record[@"phase"]
            : @"";
}

// ---- the faked privileged helper ------------------------------------------------------
NSDictionary* helperFixture(NSString* name) {
    static NSDictionary* replies = [] {
        NSData* bytes = [NSData dataWithContentsOfFile:@LOOPZ_IDENTITY_EDITOR_REPLIES];
        expect(bytes != nil, "helper reply fixture is unreadable");
        NSDictionary* result = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
        expect([result isKindOfClass:NSDictionary.class], "helper reply fixture is not JSON");
        return result;
    }();
    expect([replies[name] isKindOfClass:NSDictionary.class], "missing helper fixture " + str(name));
    return replies[name];
}
std::string mode(World& w, const std::string& action) {
    const auto found = w.helperMode.find(action);
    return found == w.helperMode.end() ? "ok" : found->second;
}
NSDictionary* fakeHelperResult(NSDictionary* request) {
    World& w = *gWorld;
    NSString* action = request[@"action"];
    // The mutating actions take long enough for the page to observe a busy screen.
    const bool mutating =
        [@[ @"migrate", @"repair", @"identity-account-finish" ] containsObject:action ?: @""];
    std::this_thread::sleep_for(
        std::chrono::milliseconds(mutating ? (w.scenario.starts_with("p6-") ? 1500 : 500) : 60));
    std::lock_guard lock(w.mutex);
    w.helperCalls.push_back(str(action));
    w.lastHelperRequest = request;
    w.helperRequests[str(action)] = request;
    if ([action isEqual:@"register"]) {
        // The client-side registration: its only valid request is exactly this.
        expect(request.count == 2 && [request[@"version"] isEqual:@1], "bad register request");
        if (mode(w, "register") == "approval-required")
            return @{
                @"ok" : @NO,
                @"code" : @"approval-required",
                @"detail" : @"Allow LoopZ in System Settings → General → Login Items & "
                            @"Extensions. Setup continues automatically once you do."
            };
        return @{@"ok" : @YES};
    }
    // Everything else crosses the real helper request boundary.
    if (NSDictionary* invalid = validateAudioMaintenanceRequest(request))
        tripwire("the real helper boundary rejected a request: " + jsonString(invalid));
    if ([action isEqual:@"identity-status"]) {
        const std::string choice = mode(w, "identity-status");
        if (choice == "busy")
            return @{@"ok" : @NO, @"code" : @"audio-maintenance-busy"};
        if (choice == "unavailable")
            return @{@"ok" : @NO, @"code" : @"helper-unavailable"};
        return helperFixture(w.machineMigrated ? @"identity-status" : @"identity-status-legacy");
    }
    NSString* login = request[@"loginChoice"];
    NSDictionary* consent = request[@"consent"] ?: @{};
    NSDictionary* waived = request[@"consentWaived"] ?: @{};
    // The helper recomputes the required kinds from the saved graph itself.
    NSMutableArray* missing = [NSMutableArray array];
    NSData* routes = [NSData dataWithContentsOfFile:ns((w.support / "routes.json").string())];
    NSDictionary* graph =
        routes ? [NSJSONSerialization JSONObjectWithData:routes options:0 error:nil] : nil;
    for (NSString* kind in identityEditorRequiredConsent(@{@"document" : graph ?: @{}}))
        if (![consent[kind] isEqual:@"authorized"] && ![waived[kind] isEqual:@YES])
            [missing addObject:kind];
    const std::string m = mode(w, str(action));
    if (m == "audio-slow" || m == "audio-slow-cancelled" || m == "audio-restart-failed")
        return @{
            @"ok" : @NO,
            @"code" : @"audio-not-ready",
            @"restartRequired" : @(m == "audio-restart-failed"),
            @"legacyServicesRestored" : @YES,
            @"savedGraphPreserved" : @YES,
            @"audioDefaultsPreserved" : @(m == "audio-slow"),
            @"audioDefaultsRestorationCancelled" : @(m != "audio-slow"),
            @"notices" : m == "audio-slow" ? @[] : @[ @"audio-default-restoration-cancelled" ]
        };
    if (m == "recovered-once") {
        w.helperMode[str(action)] = "ok";
        return @{
            @"ok" : @NO,
            @"code" : @"identity-recovered",
            @"rollbackCompleted" : @YES,
            @"lastStep" : @"identity-prepared"
        };
    }
    if ((m == "activation-two-step" || m == "activation-rollback") &&
        ![request[@"allowActivation"] isEqual:@YES])
        return @{@"ok" : @NO, @"code" : @"activation-required", @"activationRequired" : @YES};
    if (m == "activation-rollback")
        return @{
            @"ok" : @NO,
            @"code" : @"activation-required",
            @"activationRequired" : @YES,
            @"rollbackCompleted" : @YES,
            @"legacyServicesRestored" : @YES,
            @"audioReloadRequired" : @YES,
            @"cause" : @"The validation device was not visible in the public audio catalog.",
            @"lastStep" : @"identity-user-started"
        };
    if (m == "busy")
        return @{@"ok" : @NO, @"code" : @"audio-maintenance-busy"};
    if (m == "unavailable")
        return @{@"ok" : @NO, @"code" : @"helper-unavailable"};
    if (m == "restore-ok")
        return @{@"ok" : @YES, @"legacyReloadCompleted" : @YES};
    if (m == "timeout") {
        if (w.timeoutCompletesInBackground) {
            w.machineMigrated = true;
            w.accountLegacy = false;
        }
        return @{
            @"ok" : @NO,
            @"code" : @"maintenance-timeout",
            @"detail" : @"Audio maintenance did not finish responding. It may still be running. "
                        @"Wait, then check audio setup before retrying."
        };
    }
    if (m == "other-active") {
        NSMutableDictionary* reply = [identityPending(@"other-account-active") mutableCopy];
        reply[@"otherAccountsLegacyActive"] = w.otherActive;
        if (w.otherDormant.count)
            reply[@"otherAccountsLegacyDormant"] = w.otherDormant;
        reply[@"detail"] =
            @"Sign out of sam or quit LoopZ there, then try again. (SMOKE-RAW-helper)";
        return reply;
    }
    if (missing.count) {
        NSMutableDictionary* reply = [helperFixture(@"account-waiver-required") mutableCopy];
        reply[@"requiredConsent"] = missing;
        reply[@"requiredConsentWaivers"] = missing;
        return reply;
    }
    NSMutableDictionary* reply;
    if ([action isEqual:@"identity-account-finish"])
        reply = [helperFixture(@"account-finish-success") mutableCopy];
    else if ([action isEqual:@"repair"])
        reply = [helperFixture(@"account-finish-recovered-machine-commit") mutableCopy];
    else
        reply = [helperFixture(@"migrate-success") mutableCopy];
    reply[@"consentWaived"] = waived;
    reply[@"loginChoice"] = login;
    if (w.otherDormant.count)
        reply[@"otherAccountsLegacyDormant"] = w.otherDormant;
    if (w.dropLoginDuringMigrate && [action isEqual:@"migrate"]) {
        w.current.fakeStatus = SMAppServiceStatusNotRegistered;
        w.current.registerMode = 2;
    }
    w.machineMigrated = true;
    w.accountLegacy = false;
    w.legacyDaemon = false;
    return reply;
}
NSDictionary* fakeHelper(NSDictionary* request) {
    NSDictionary* result = fakeHelperResult(request);
    if (gWorld->defaultsWarning && [@[ @"migrate", @"repair", @"identity-account-finish" ]
                                       containsObject:request[@"action"]]) {
        NSMutableDictionary* warning = [result mutableCopy];
        warning[@"audioDefaultsPreserved"] = @NO;
        warning[@"audioDefaultsRestorationCancelled"] = @YES;
        warning[@"notices"] = @[ @"audio-default-restoration-cancelled" ];
        return warning;
    }
    return result;
}

// ---- the faked Engine consent edge (signature check + launch + TCC) ---------------------
void fakeEngineValidate(const fs::path& path, const std::string& requirement) {
    World& w = *gWorld;
    std::lock_guard lock(w.mutex);
    expect(path == w.sealedEngine, "consent validated an unexpected Engine path " + path.string());
    expect(requirement.find(LOOPZ_ID_TARGET_BUNDLES_ENGINE) != std::string::npos &&
               requirement.find(LOOPZ_ID_TARGET_TEAM_ID) != std::string::npos &&
               requirement.find("anchor apple generic") != std::string::npos,
           "consent did not pin the target Developer ID Engine: " + requirement);
    expect(w.stashedOutcome.empty(), "an Engine validation was started before the last answered");
    if (w.validateFails) {
        // The real signature check fails before anything is launched: the request
        // reports engine-unavailable with launchMechanism not-launched.
        w.validateFails = false;
        w.consentCalls.push_back("-:validate-failed");
        throw std::runtime_error("Engine signature check failed for " + path.string() +
                                 " (SMOKE-RAW-validate)");
    }
    // The kind is not known yet; the command pops the per-kind script and may
    // still fail to launch (engine-unavailable after a passed signature check).
    w.stashedOutcome = "validated";
}
SessionCommandResult fakeEngineCommand(const std::vector<std::string>& arguments,
                                       std::chrono::milliseconds timeout,
                                       const std::atomic<bool>& running,
                                       SessionCommandResponsibility responsibility) {
    World& w = *gWorld;
    std::string kind, outcome;
    {
        std::lock_guard lock(w.mutex);
        expect(w.stashedOutcome == "validated", "an Engine was launched without validation");
        w.stashedOutcome.clear();
        expect(arguments.size() == 2 &&
                   arguments[0] == (w.sealedEngine / "Contents/MacOS/LoopZ Engine").string(),
               "the Engine launch used an unexpected executable");
        expect(responsibility == SessionCommandResponsibility::Disclaim,
               "the consent launch did not disclaim responsibility");
        expect(timeout > std::chrono::milliseconds::zero() && timeout <= std::chrono::seconds(65),
               "the consent launch had no bounded timeout");
        // Accepted modes come from engine/main.mm consentCommand(), not the decoder.
        if (arguments[1] == "--request-microphone")
            kind = "microphone";
        else if (arguments[1] == "--verify-application-capture")
            kind = "application-capture";
        else
            tripwire("the Engine would reject this consent mode: " + arguments[1]);
        auto& script = w.consentScript[kind];
        outcome = script.empty() ? "authorized" : script.front();
        if (!script.empty())
            script.pop_front();
        w.consentCalls.push_back(kind + ":" + outcome);
    }
    // "denied-slow" is a denial that macOS takes a while to report (long enough for the
    // page to show its asking state); the wire outcome is plain "denied". A stored
    // denial and a fresh prompt are told apart only by the script, as in production.
    if (outcome == "denied-slow") {
        outcome = "denied";
        for (int waited = 0; waited < 80 && running.load(); ++waited)
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    if (outcome == "engine-unavailable")
        throw SessionCommandError(SessionCommandFailure::LaunchFailed,
                                  ("The Engine could not be started at " +
                                   gWorld->sealedEngine.string() + " (SMOKE-RAW-engine-launch)")
                                      .c_str(),
                                  false);
    if (outcome == "pending") {
        // The user has not answered the macOS prompt: block until Cancel.
        while (running.load())
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        throw SessionCommandError(SessionCommandFailure::Cancelled,
                                  "The consent request was cancelled (SMOKE-RAW-cancel)", true);
    }
    SessionCommandResult result{0, "", "posix-spawn-disclaimed"};
    if (kind == "microphone") {
        const char* status = outcome == "authorized" ? "authorized"
                             : outcome == "denied"   ? "denied"
                             : outcome == "timeout" || outcome == "not-determined"
                                 ? "not-determined"
                                 : "unknown";
        const bool requested = outcome != "unverified";
        const bool completed = outcome != "timeout" && requested;
        char line[160];
        std::snprintf(line, sizeof(line),
                      "{\"microphone\":\"%s\",\"requested\":%s,\"requestCompleted\":%s}\n", status,
                      requested ? "true" : "false", completed ? "true" : "false");
        result.output = line;
        result.exitCode = outcome == "authorized" ? 0 : 1;
        return result;
    }
    if (outcome == "timeout")
        throw SessionCommandError(SessionCommandFailure::TimedOut,
                                  "The consent request timed out (SMOKE-RAW-timeout)", true);
    const bool ok = outcome == "authorized";
    NSDictionary* object = @{
        @"version" : @1,
        @"applicationCapture" : ok
            ? @"authorized"
            : (outcome == "denied"
                   ? @"denied"
                   : (outcome == "not-determined" ? @"not-determined" : @"unverified")),
        @"tapStarted" : @(ok),
        @"sourceStarted" : @(ok),
        @"knownSignal" : @(ok),
        @"denied" : @(outcome == "denied"),
        @"detail" : ok ? @"known signal received"
                       : @"probe-failed (SMOKE-RAW-detail /private/var/smoke.plist)"
    };
    result.output = jsonString(object) + "\n";
    result.exitCode = ok ? 0 : 1;
    return result;
}

// ---- the faked session, probe and Core Audio --------------------------------------------
class SmokeSession final : public SessionHost {
  public:
    SessionJob inspect() override {
        return SessionJob::Missing;
    }
    void validateEngine() override {}
    void launch() override {
        std::lock_guard lock(gWorld->mutex);
        ++gWorld->sessionLaunches; // Recorded; no launchctl is ever run.
    }
};
// Mirrors the advisory rules of makeProductionInstallationProbe (installation_setup.mm),
// which only reports identity states in a target-identity build.
InstallationSnapshot fakeProbe() {
    World& w = *gWorld;
    std::lock_guard lock(w.mutex);
    InstallationSnapshot snapshot;
    for (auto& component : snapshot.components)
        component.state = InstallationState::Installed;
    if (fs::exists(w.support / "identity-migration/context.plist"))
        snapshot.identityMigrationState = "identity-recovery-required";
    else if (w.accountLegacy && w.machineMigrated)
        snapshot.identityMigrationState = "account-finish-required";
    else if (w.accountLegacy || w.legacyDaemon)
        snapshot.identityMigrationState = "identity-migration-required";
    return snapshot;
}

// ---- system edges that bridge.mm calls directly ----------------------------------------------
void swizzleClass(Class cls, SEL selector, id block) {
    Method method = class_getClassMethod(cls, selector);
    expect(method != nullptr, "swizzle target is missing");
    method_setImplementation(method, imp_implementationWithBlock(block));
}
void swizzleInstance(Class cls, SEL selector, id block) {
    Method method = class_getInstanceMethod(cls, selector);
    expect(method != nullptr, "swizzle target is missing");
    method_setImplementation(method, imp_implementationWithBlock(block));
}
void installEdgeTripwires() {
    // Every real way to reach a login item ends the process (exit 70); only the fakes are in play.
    for (NSString* name in @[
             @"agentServiceWithPlistName:", @"daemonServiceWithPlistName:",
             @"loginItemServiceWithIdentifier:", @"statusForLegacyURL:"
         ])
        if (class_getClassMethod(SMAppService.class, NSSelectorFromString(name)))
            swizzleClass(SMAppService.class, NSSelectorFromString(name), ^(id) {
                tripwire("real SMAppService factory");
                return (id)nil;
            });
    swizzleClass(SMAppService.class, @selector(mainAppService), ^(id) {
        tripwire("+[SMAppService mainAppService]");
        return (id)nil;
    });
    swizzleClass(SMAppService.class, @selector(openSystemSettingsLoginItems), ^(id) {
        // The user opening System Settings and allowing the item.
        std::lock_guard lock(gWorld->mutex);
        ++gWorld->loginSettingsOpened;
        if (gWorld->approveLoginOnOpen &&
            gWorld->current.fakeStatus == SMAppServiceStatusRequiresApproval)
            gWorld->current.fakeStatus = SMAppServiceStatusEnabled;
    });
    swizzleInstance(NSWorkspace.class, @selector(openURL:), ^BOOL(id, NSURL* url) {
        const std::string value = str(url.absoluteString);
        if (value == "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            std::lock_guard lock(gWorld->mutex);
            ++gWorld->loginSettingsOpened;
            if (gWorld->approveLoginOnOpen &&
                gWorld->current.fakeStatus == SMAppServiceStatusRequiresApproval)
                gWorld->current.fakeStatus = SMAppServiceStatusEnabled;
            return YES;
        }
        const bool allowed =
            value == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone" ||
            value == "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture";
        if (!allowed)
            tripwire("-[NSWorkspace openURL:] " + value);
        std::lock_guard lock(gWorld->mutex);
        gWorld->privacyOpened.push_back(value);
        return YES;
    });
    // The macOS microphone prompt and status read (TCC) belong to the Engine, never to this
    // process.
    if (Class capture = NSClassFromString(@"AVCaptureDevice")) {
        swizzleClass(capture, NSSelectorFromString(@"requestAccessForMediaType:completionHandler:"),
                     ^(id, id, id) {
                         tripwire("AVCaptureDevice requestAccess (a TCC prompt)");
                     });
        swizzleClass(capture, NSSelectorFromString(@"authorizationStatusForMediaType:"),
                     ^NSInteger(id, id) {
                         tripwire("AVCaptureDevice authorizationStatus (a TCC read)");
                     });
    }
    // A background release check would be a real network request.
    Class updates = NSClassFromString(@"LZReleaseUpdates");
    expect(updates != nil, "LZReleaseUpdates is not linked");
    swizzleInstance(updates, NSSelectorFromString(@"check"), ^(id) {
        tripwire("release update check (network)");
    });
    swizzleInstance(updates, NSSelectorFromString(@"openRelease"), ^BOOL(id) {
        tripwire("opening the release page");
        return NO;
    });
}
} // namespace

// The audio-maintenance client is not linked: a real call would be XPC to an
// installed privileged helper. The identity adapter reaches the fake above.
namespace loopz::macos {
NSDictionary* requestAudioMaintenance(NSDictionary*) {
    tripwire("requestAudioMaintenance(request): XPC to the real helper");
}
NSDictionary* requestAudioMaintenance(NSString*) {
    tripwire("requestAudioMaintenance(action): XPC to the real helper");
}
} // namespace loopz::macos

// ---- the page ------------------------------------------------------------------------------------
@interface SmokeNavigation : NSObject <WKNavigationDelegate>
@property BOOL done;
@property NSError* error;
@end
@implementation SmokeNavigation
- (void)webView:(WKWebView*)view didFinishNavigation:(WKNavigation*)navigation {
    (void)view;
    (void)navigation;
    self.done = YES;
}
- (void)webView:(WKWebView*)view
    didFailProvisionalNavigation:(WKNavigation*)navigation
                       withError:(NSError*)error {
    (void)view;
    (void)navigation;
    self.error = error;
    self.done = YES;
}
@end

// Sits between the page and the real LZBridge under the name the page posts to. It forwards
// every message unchanged and records identity actions with native's reply, so the driver
// can assert that a control's action was ACCEPTED, not just that the control was enabled.
@interface SmokeTap : NSObject <WKScriptMessageHandlerWithReply>
@property(strong) LZBridge* bridge;
@end
@implementation SmokeTap
- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message
                 replyHandler:(void (^)(id, NSString*))reply {
    World& w = *gWorld;
    NSDictionary* body = [message.body isKindOfClass:NSDictionary.class] ? message.body : nil;
    NSDictionary* request = [body[@"operation"] isEqual:@"identity-migration"] &&
                                    [body[@"request"] isKindOfClass:NSDictionary.class]
                                ? body[@"request"]
                                : nil;
    // Status polls are not user actions.
    const bool action = request && (![request[@"action"] isEqual:@"status"] ||
                                    [request[@"checkHelper"] isEqual:@YES]);
    size_t index = 0;
    if (action) {
        std::lock_guard lock(w.mutex);
        index = w.tap.size();
        World::TapEntry entry;
        entry.action = str(request[@"action"]);
        entry.kind = str(request[@"kind"]);
        w.tap.push_back(entry);
        ++w.tapInflight;
    }
    [self.bridge userContentController:controller
               didReceiveScriptMessage:message
                          replyHandler:^(id value, NSString* error) {
                              if (action) {
                                  std::lock_guard lock(w.mutex);
                                  auto& entry = w.tap[index];
                                  NSDictionary* dictionary =
                                      [value isKindOfClass:NSDictionary.class] ? value : nil;
                                  entry.done = true;
                                  entry.refused = error != nil || [dictionary[@"ok"] isEqual:@NO];
                                  entry.code = str(dictionary[@"code"] ?: error);
                                  entry.state = str(dictionary[@"state"]);
                                  --w.tapInflight;
                              }
                              reply(value, error);
                          }];
}
@end

@interface SmokeControl : NSObject <WKScriptMessageHandlerWithReply>
@property(weak) WKWebView* view;
@end
@implementation SmokeControl
- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message
                 replyHandler:(void (^)(id, NSString*))reply {
    (void)controller;
    World& w = *gWorld;
    NSDictionary* body = message.body;
    NSString* cmd = body[@"cmd"];
    if ([cmd isEqual:@"step"]) {
        std::fprintf(stderr, "[smoke] %s\n", str(body[@"name"]).c_str());
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"consent"]) {
        std::lock_guard lock(w.mutex);
        auto& script = w.consentScript[str(body[@"kind"])];
        script.clear();
        for (NSString* outcome in body[@"outcomes"])
            script.push_back(str(outcome));
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"defaults-warning"]) {
        w.defaultsWarning = [body[@"value"] boolValue];
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"helper"]) {
        std::lock_guard lock(w.mutex);
        w.helperMode[str(body[@"action"])] = str(body[@"mode"]);
        if (body[@"timeoutCompletes"])
            w.timeoutCompletesInBackground = [body[@"timeoutCompletes"] boolValue];
        if (body[@"otherActive"])
            w.otherActive = body[@"otherActive"];
        if (body[@"otherDormant"])
            w.otherDormant = body[@"otherDormant"];
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"tap"]) {
        std::lock_guard lock(w.mutex);
        NSMutableArray* entries = [NSMutableArray array];
        for (size_t i = static_cast<size_t>([body[@"since"] unsignedIntegerValue]);
             i < w.tap.size(); ++i) {
            const auto& entry = w.tap[i];
            [entries addObject:@{
                @"action" : ns(entry.action),
                @"kind" : ns(entry.kind),
                @"code" : ns(entry.code),
                @"state" : ns(entry.state),
                @"done" : @(entry.done),
                @"refused" : @(entry.refused)
            }];
        }
        reply(@{@"count" : @(w.tap.size()), @"inflight" : @(w.tapInflight), @"entries" : entries},
              nil);
    } else if ([cmd isEqual:@"visit"] || [cmd isEqual:@"proof"]) {
        std::lock_guard lock(w.mutex);
        ([cmd isEqual:@"visit"] ? w.visits : w.proofs).insert(str(body[@"screen"]));
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"routes"]) {
        if ([body[@"corrupt"] boolValue]) {
            // The saved mix can no longer be read (login.mm migrationSavedSnapshot throws).
            const auto path = w.support / "routes.json";
            [@"not json" writeToFile:ns(path.string())
                          atomically:YES
                            encoding:NSUTF8StringEncoding
                               error:nil];
            chmod(path.c_str(), 0600);
            reply(@{@"ok" : @YES}, nil);
            return;
        }
        std::vector<std::string> kinds;
        for (NSString* kind in body[@"kinds"])
            kinds.push_back(str(kind));
        writeRoutes(w, kinds);
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"engine"]) {
        std::lock_guard lock(w.mutex);
        w.validateFails = [body[@"validateFails"] boolValue];
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"login"]) {
        std::lock_guard lock(w.mutex);
        if (body[@"registerMode"])
            w.current.registerMode = [body[@"registerMode"] intValue];
        if (body[@"status"])
            w.current.fakeStatus = static_cast<SMAppServiceStatus>([body[@"status"] intValue]);
        if (body[@"setupFailsRemove"])
            w.legacySetup.failRemove = [body[@"setupFailsRemove"] boolValue];
        if (body[@"dropDuringMigrate"])
            w.dropLoginDuringMigrate = [body[@"dropDuringMigrate"] boolValue];
        if (body[@"approveOnOpen"])
            w.approveLoginOnOpen = [body[@"approveOnOpen"] boolValue];
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"installed"]) {
        w.installed.store([body[@"value"] boolValue]);
        reply(@{@"ok" : @YES}, nil);
    } else if ([cmd isEqual:@"facts"]) {
        std::lock_guard lock(w.mutex);
        NSDictionary* pendingRecord = [NSDictionary
            dictionaryWithContentsOfFile:ns((w.support / "identity-account-pending.plist")
                                                .string())];
        NSMutableArray* helper = [NSMutableArray array];
        for (const auto& call : w.helperCalls)
            [helper addObject:ns(call)];
        NSMutableArray* consent = [NSMutableArray array];
        for (const auto& call : w.consentCalls)
            [consent addObject:ns(call)];
        NSMutableArray* privacy = [NSMutableArray array];
        for (const auto& url : w.privacyOpened)
            [privacy addObject:ns(url)];
        reply(@{
            @"helperCalls" : helper,
            @"lastHelperRequest" : w.lastHelperRequest ?: @{},
            @"consentCalls" : consent,
            @"privacyOpened" : privacy,
            @"lastMigrateRequest" : (id)(w.helperRequests["migrate"] ?: w.helperRequests["identity-account-finish"] ?: w.helperRequests["repair"] ?: (id)NSNull.null),
            @"loginSettingsOpened" : @(w.loginSettingsOpened),
            @"current" : @{
                @"status" : @(w.current.fakeStatus),
                @"registrations" : @(w.current.registrations),
                @"removals" : @(w.current.removals)
            },
            @"legacyLogin" : @{@"status" : @(w.legacyLogin.fakeStatus), @"removals" : @(w.legacyLogin.removals)},
            @"legacySetup" : @{@"status" : @(w.legacySetup.fakeStatus), @"removals" : @(w.legacySetup.removals)},
            @"pendingExists" : @(fs::exists(w.support / "identity-account-pending.plist")),
            // The saved record's phase, read from the real pending file (an oracle that
            // does not go through the page): the driver derives what Update must send.
            @"pendingPhase" : pendingPhase(w),
            @"audioRestoreRequired": pendingRecord[@"audioRestoreRequired"] ?: @NO,
            @"machineMigrated" : @(w.machineMigrated),
            @"variant" : ns(w.variant),
            @"size" : @[ @(w.width), @(w.height) ],
            @"home" : ns(w.home.string())
        },
              nil);
    } else if ([cmd isEqual:@"snapshot"]) {
        if (w.artifacts.empty()) {
            reply(@{@"ok" : @YES, @"saved" : @NO}, nil);
            return;
        }
        NSString* name = body[@"name"];
        // <scenario>[-<variant>]-<language>[-<WxH>]-<name>.png: runs never overwrite each other.
        const std::string size =
            w.width == 1080 && w.height == 860
                ? ""
                : "-" + std::to_string(w.width) + "x" + std::to_string(w.height);
        const auto file = w.artifacts / (w.scenario + (w.variant.empty() ? "" : "-" + w.variant) +
                                         "-" + w.language + size + "-" + str(name) + ".png");
        [self.view
            takeSnapshotWithConfiguration:nil
                        completionHandler:^(NSImage* image, NSError* failure) {
                            BOOL saved = NO;
                            if (!failure && image) {
                                auto* bitmap =
                                    [NSBitmapImageRep imageRepWithData:image.TIFFRepresentation];
                                auto* png = [bitmap representationUsingType:NSBitmapImageFileTypePNG
                                                                 properties:@{}];
                                saved = [png writeToFile:ns(file.string()) atomically:YES];
                            }
                            reply(@{@"ok" : @(saved), @"saved" : @(saved)}, nil);
                        }];
    } else {
        reply(nil, @"unknown smoke command");
    }
}
@end

namespace {
bool waitFor(BOOL (^done)(), double seconds) {
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!done() && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    return done();
}
std::string readFile(const fs::path& path) {
    std::ifstream in(path, std::ios::binary);
    expect(in.good(), "cannot read " + path.string());
    std::ostringstream out;
    out << in.rdbuf();
    return out.str();
}

// Fingerprints every LoopZ-related path in the REAL home directory and fails the
// run if any of it changes: the app code under test must only ever see the temp root.
struct RealHomeGuard {
    std::string home;
    std::map<std::string, std::string> before;
    RealHomeGuard() {
        const auto* account = getpwuid(getuid());
        expect(account && account->pw_dir, "no home directory for this user");
        home = account->pw_dir;
        before = fingerprint();
    }
    std::map<std::string, std::string> fingerprint() const {
        std::map<std::string, std::string> result;
        const fs::path library = fs::path(home) / "Library";
        // LoopZ-owned app data only: the support and log directories, the installed
        // editor's cache, and per-bundle-identity entries (preferences, caches, saved
        // state, login agents) named for either LoopZ identity, plus anything named
        // for THIS test binary. OS-managed crash-report locations are deliberately not
        // watched: unrelated processes (other LoopZ tests, the installed app) write
        // there at any time and must not fail a correct run. The before/after listing
        // of ~/Library in the report covers them.
        std::vector<fs::path> roots = {library / "Application Support/LoopZ",
                                       library / "Logs/LoopZ",
                                       library / "Caches/com.lexasoft.loopz.editor"};
        std::error_code ignored;
        for (const char* folder : {"Preferences", "Caches", "Saved Application State",
                                   "HTTPStorages", "WebKit", "LaunchAgents"})
            for (const auto& entry : fs::directory_iterator(library / folder, ignored)) {
                std::string lower = entry.path().filename().string();
                std::transform(lower.begin(), lower.end(), lower.begin(), ::tolower);
                if (lower.rfind("com.lexasoft.loopz", 0) == 0 ||
                    lower.rfind("io.s-dev.loopz", 0) == 0 ||
                    lower.find("migration-smoke") != std::string::npos)
                    roots.push_back(entry.path());
            }
        for (const auto& root : roots) {
            if (!fs::exists(root, ignored))
                continue;
            auto note = [&](const fs::path& path) {
                std::error_code error;
                const auto size = fs::is_regular_file(path, error) ? fs::file_size(path, error) : 0;
                const auto time = fs::last_write_time(path, error).time_since_epoch().count();
                result[path.string()] = std::to_string(static_cast<unsigned long long>(size)) +
                                        "@" + std::to_string(static_cast<long long>(time));
            };
            note(root);
            if (fs::is_directory(root, ignored))
                for (const auto& entry : fs::recursive_directory_iterator(root, ignored))
                    note(entry.path());
        }
        return result;
    }
    void verify() const {
        const auto after = fingerprint();
        for (const auto& [path, stamp] : after) {
            const auto found = before.find(path);
            expect(found != before.end(), "the run created " + path + " in the real home");
            expect(found->second == stamp, "the run changed " + path + " in the real home");
        }
        for (const auto& [path, stamp] : before)
            expect(after.count(path) == 1, "the run removed " + path + " from the real home");
    }
};

struct App {
    LZBridge* bridge{nil};
    NSWindow* window{nil};
    WKWebView* view{nil};
    WKWebViewConfiguration* configuration{nil};
    SmokeNavigation* navigation{nil};
    SmokeControl* control{nil};
    std::shared_ptr<IdentityEditorMigration> migration;
    xpc_connection_t listener{nullptr};
};

// The real production adapter chain, with only the system edges faked.
IdentityEditorOperations productionOperations(World& w) {
    LoginAdapterOperations login;
    login.installed = [&w] {
        return w.installed.load();
    };
    login.verify = [] {
        return true;
    };
    login.registerApp = [] {
        return true;
    };
    login.login = [&w](bool legacy) -> SMAppService* {
        return legacy ? w.legacyLogin : w.current;
    };
    login.status = [&w](bool legacy) {
        return static_cast<int>((legacy ? w.legacyLogin : w.current).fakeStatus);
    };
    login.legacySetup = [&w]() -> SMAppService* {
        return w.legacySetup;
    };
    login.invalidate = [] {};
    login.maintenance = fakeHelper;
    login.consent = makeMigrationConsentRequest(fakeEngineValidate, fakeEngineCommand);
    auto editor = makeIdentityEditorOperations(w.support, std::move(login), true);
    editor.bootSession = [&w]() -> NSString* {
        return w.scenario == "p9-unknown-boot" ? @"" : ns(w.bootSession);
    };
    return editor;
}

App launch(World& w, const fs::path& interfaceDirectory, const std::string& driver) {
    App app;
    w.retryDone.store(false);
    app.migration = std::make_shared<IdentityEditorMigration>(productionOperations(w));
    // Production order (main.mm): retry retirement off the main thread while the
    // bridge and page start; it never resends a migration or starts a prompt.
    const auto migration = app.migration;
    World* world = &w;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            migration->launchRetry();
            world->retryDone.store(true);
        }
    });
    // An anonymous endpoint whose listener drops every peer: the editor service
    // is unreachable without any launchd/mach-name lookup.
    app.listener = xpc_connection_create(nullptr, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    xpc_connection_set_event_handler(app.listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) == XPC_TYPE_CONNECTION)
            xpc_connection_cancel(static_cast<xpc_connection_t>(peer));
    });
    xpc_connection_activate(app.listener);
    EditorServiceEndpoint endpoint;
    endpoint.serviceName = "loopz.migration-smoke.unreachable";
    endpoint.serverRequirement = "anchor apple";
    endpoint.serverUID = static_cast<uint32_t>(getuid());
    endpoint.endpoint = xpc_endpoint_create(app.listener);
    app.bridge = [[LZBridge alloc] initWithEndpoint:endpoint
        sessionHost:std::make_unique<SmokeSession>()
        microphoneSetup:[](const std::atomic<bool>&) -> PermissionRequest {
            tripwire("the Engine microphone request path (not part of the migration)");
        }
        installationProbe:fakeProbe
        deviceInventory:[world] {
            std::lock_guard lock(world->mutex);
            ++world->inventoryReads;
            return singz::AudioHostInventory{};
        }
        bufferWriter:[](const std::string&, uint32_t, uint32_t) {
            tripwire("a hardware buffer write");
        }];
    [app.bridge setIdentityMigration:app.migration];
    app.configuration = [WKWebViewConfiguration new];
    loopzConfigureOffscreenFixtureVisibility(app.configuration);
    loopzConfigureWebView(app.configuration);
    app.configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    const std::string storedLanguage = w.language == "zh" ? "zh-CN" : w.language;
    // Keys a previous run left in the store (only where the app has not set them).
    std::string storageScript;
    for (const auto& [key, value] : w.storage)
        storageScript += "try{if(localStorage.getItem('" + key +
                         "')===null)localStorage.setItem('" + key + "','" + value + "')}catch(e){}";
    if (!storageScript.empty())
        [app.configuration.userContentController
            addUserScript:[[WKUserScript alloc]
                                initWithSource:ns(storageScript)
                                 injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                              forMainFrameOnly:YES]];
    [app.configuration.userContentController
        addUserScript:[[WKUserScript alloc]
                            initWithSource:ns("try{localStorage.setItem('loopz-language','" +
                                              storedLanguage + "')}catch(e){}")
                             injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                          forMainFrameOnly:YES]];
    [app.configuration.userContentController
        addUserScript:[[WKUserScript alloc] initWithSource:ns(driver)
                                             injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                          forMainFrameOnly:YES]];
    [app.configuration
        setURLSchemeHandler:[[LZResources alloc]
                                initWithRoot:[NSURL fileURLWithPath:ns(interfaceDirectory.string())
                                                        isDirectory:YES]]
               forURLScheme:@"loopz"];
    auto* tap = [SmokeTap new];
    tap.bridge = app.bridge;
    [app.configuration.userContentController
        addScriptMessageHandlerWithReply:tap
                            contentWorld:WKContentWorld.pageWorld
                                    name:@"loopz"];
    app.control = [SmokeControl new];
    [app.configuration.userContentController
        addScriptMessageHandlerWithReply:app.control
                            contentWorld:WKContentWorld.pageWorld
                                    name:@"smoke"];
    app.view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, w.width, w.height)
                                  configuration:app.configuration];
    app.control.view = app.view;
    app.window = [[NSWindow alloc] initWithContentRect:app.view.frame
                                             styleMask:NSWindowStyleMaskBorderless
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
    app.window.releasedWhenClosed = NO;
    app.window.contentView = app.view;
    app.navigation = [SmokeNavigation new];
    app.view.navigationDelegate = app.navigation;
    [app.view
        loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"loopz://app/index.html"]]];
    expect(waitFor(
               ^BOOL {
                   return app.navigation.done;
               },
               30) &&
               !app.navigation.error,
           "the interface bundle did not load");
    expect(waitFor(
               ^BOOL {
                   return w.retryDone.load();
               },
               30),
           "the launch retry did not finish");
    return app;
}

void quit(App& app) {
    __block BOOL closed = NO;
    [app.bridge shutdown:^{
        closed = YES;
    }];
    expect(waitFor(
               ^BOOL {
                   return closed;
               },
               30),
           "the bridge did not shut down");
    for (NSString* name in @[ @"loopz", @"smoke" ])
        [app.configuration.userContentController
            removeScriptMessageHandlerForName:name
                                 contentWorld:WKContentWorld.pageWorld];
    [app.view stopLoading];
    app.window.contentView = nil;
    [app.window close];
    xpc_connection_cancel(app.listener);
    app = App{};
}

std::vector<std::string> phasesOf(const std::string& script) {
    std::vector<std::string> phases;
    const auto hasCode = [](const std::string& chunk) {
        std::istringstream lines(chunk);
        for (std::string line; std::getline(lines, line);) {
            const auto first = line.find_first_not_of(" \t");
            if (first != std::string::npos && line.compare(first, 2, "//") != 0)
                return true;
        }
        return false;
    };
    std::string current;
    std::istringstream lines(script);
    for (std::string line; std::getline(lines, line);) {
        if (line.rfind("//=== ", 0) == 0) {
            if (hasCode(current))
                phases.push_back(current);
            current.clear();
        } else
            current += line + "\n";
    }
    if (hasCode(current))
        phases.push_back(current);
    return phases;
}

// Per-scenario native setup. Page-side scripts adjust the rest through `smoke`.
void configure(World& w) {
    writeRoutes(w, {"microphone", "application-capture"});
    const auto& s = w.scenario;
    if (s.starts_with("p11-")) {
        writeRoutes(w, {});
        w.current.fakeStatus = SMAppServiceStatusEnabled;
        if (s == "p11-interrupted") {
            NSDictionary* record = @{
                @"version" : @1,
                @"uid" : @(getuid()),
                @"targetBefore" : @1,
                @"registeredTarget" : @NO,
                @"loginChoice" : @"on",
                @"accountFinish" : @NO,
                @"legacyLoginKnown" : @YES,
                @"phase" : @"requesting",
                @"lastResult" :
                    @{@"ok" : @NO, @"code" : @"audio-not-ready", @"audioDefaultsPreserved" : @YES},
                @"activationIntent" : @{@"attemptCount" : @1, @"dispatched" : @YES}
            };
            [record writeToFile:ns((w.support / "identity-account-pending.plist").string())
                     atomically:YES];
            chmod((w.support / "identity-account-pending.plist").c_str(), 0600);
        }
        return;
    }
    if (s.starts_with("p10-")) {
        writeRoutes(w, {});
        w.current.fakeStatus = SMAppServiceStatusEnabled;
        if (s == "p10-shared-note" || s == "p10-shared-account") {
            w.machineMigrated = true;
            w.accountLegacy = s == "p10-shared-account";
            w.legacyDaemon = false;
            w.legacySetup.failRemove = true;
            w.legacySetup.removeFailureCode = 1;
        } else {
            const bool debt = s == "p10-after-boot";
            NSDictionary* last = @{
                @"ok" : @NO,
                @"code" : @"audio-not-ready",
                @"restartRequired" : @(debt),
                @"audioDefaultsPreserved" : @NO,
                @"legacyServicesRestored" : @YES,
                @"savedGraphPreserved" : @YES
            };
            NSDictionary* record = @{
                @"version" : @1,
                @"uid" : @(getuid()),
                @"targetBefore" : @0,
                @"registeredTarget" : @YES,
                @"loginChoice" : @"on",
                @"accountFinish" : @NO,
                @"phase" : @"requesting",
                @"audioRestoreRequired" : @(debt),
                @"lastResult" : last,
                @"restartBootSession" : debt ? @"before-boot" : @"fixture-boot",
                @"activationIntent" : @{@"attemptCount" : @2, @"dispatched" : @YES},
                @"failedAttempt" : @{
                    @"version" : @1,
                    @"cause" : @"validation device not ready",
                    @"lastStep" : @"identity-user-started",
                    @"attemptCount" : @1,
                    @"failedAt" : @1
                }
            };
            const auto path = w.support / "identity-account-pending.plist";
            assert([record writeToFile:ns(path.string()) atomically:YES]);
            chmod(path.c_str(), 0600);
        }
    }
    if (s.starts_with("p7-")) {
        writeRoutes(w, {});
        w.legacyLogin.failRemove = true;
        w.legacyLogin.removeFailureCode = 1;
        w.legacySetup.failRemove = true;
        w.legacySetup.removeFailureCode = 113;
        w.legacySetup.fakeStatus = SMAppServiceStatusRequiresApproval;
        if (s == "p7-legacy-absent") {
            w.legacyLogin.fakeStatus = SMAppServiceStatusNotFound;
            w.legacySetup.fakeStatus = SMAppServiceStatusNotRegistered;
        }
        if (s == "p7-legacy-race") {
            w.legacyLogin.changeAfterFailure = true;
            w.legacyLogin.failedStatus = 0;
            w.legacySetup.changeAfterFailure = true;
            w.legacySetup.failedStatus = 3;
        }
    }
    if ((s.starts_with("p6-") && s != "p6-relaunch-waiver") || s.starts_with("p8-") ||
        s.starts_with("p9-"))
        writeRoutes(w, {});
    if (s == "p6-relaunch-waiver")
        writeRoutes(w, {"microphone"});
    if (s == "login-approval" || s == "login-keep-off" || s == "tour")
        w.current.registerMode = 1; // Registering needs the user's approval.
    if (s == "second-account") {
        w.machineMigrated = true; // Another account already migrated the machine.
        w.legacyDaemon = false;
    }
    if (s == "tour-defer") {
        // What an earlier run of the app left in localStorage: nothing (fresh store), a
        // store holding other keys with the tour still pending, or a finished tour.
        if (w.variant == "pending") {
            w.storage["loopz-tour-v1"] = "pending";
            w.storage["loopz-smoke-keep"] = "1";
        } else if (w.variant == "seen")
            w.storage["loopz-tour-v1"] = "seen";
    }
    if (s == "helper-timeout-recover" || s == "helper-timeout-relaunch")
        writeRoutes(w, {"microphone"}); // The graph later gains an app binding.
    if (s == "pending-older-build") {
        // Files an earlier build left behind. Shapes come from git history
        // (26eda72 pending_ at E2) and editorPending() in identity_account.mm.
        const auto path = w.support / "identity-account-pending.plist";
        NSMutableDictionary* old = [@{
            @"version" : @1,
            @"uid" : @(getuid()),
            @"targetBefore" : @0,
            @"registeredTarget" : @NO,
            @"loginChoice" : @"on",
            @"phase" : w.variant == "requesting" ? @"requesting" : @"prepared",
            @"accountFinish" : @NO,
            @"postSteps" : @[ @"retire-legacy-login", @"retire-legacy-setup" ]
        } mutableCopy];
        if (w.variant == "invalid")
            // Synthetic: an unreadable record (the field is required by editorPending();
            // git 26eda72 already wrote it, so this is NOT an older-build shape).
            [old removeObjectForKey:@"accountFinish"];
        NSData* data =
            [NSPropertyListSerialization dataWithPropertyList:old
                                                       format:NSPropertyListBinaryFormat_v1_0
                                                      options:0
                                                        error:nil];
        [data writeToFile:ns(path.string()) atomically:YES];
        chmod(path.c_str(), 0600);
    }
}
} // namespace

int main(int argc, char** argv) {
    @autoreleasepool {
        expect(argc == 4 || argc == 5, "usage: <interface-dir> <scenario> <language> [WxH]");
        const fs::path interfaceDirectory = argv[1];
        std::string scenarioArgument = argv[2];
        World world;
        gWorld = &world;
        // "name:variant" selects a variant of one scenario script.
        const auto colon = scenarioArgument.find(':');
        world.scenario = scenarioArgument.substr(0, colon);
        world.variant = colon == std::string::npos ? "" : scenarioArgument.substr(colon + 1);
        world.language = argv[3];
        if (argc == 5) {
            int width = 0, height = 0;
            expect(std::sscanf(argv[4], "%dx%d", &width, &height) == 2 && width >= 400 &&
                       height >= 400,
                   "size must be WxH, at least 400x400");
            world.width = width;
            world.height = height;
        }
        expect(world.language == "en" || world.language == "ru" || world.language == "zh",
               "language must be en, ru or zh");
        // Everything the app derives from the home directory lives under the temp root.
        world.root = fs::weakly_canonical(fs::temp_directory_path()) /
                     ("loopz-migration-smoke-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
        world.home = world.root / "home";
        world.support = world.home / "Library/Application Support/LoopZ";
        fs::create_directories(world.support);
        chmod(world.support.c_str(), 0700);
        // NSHomeDirectory() reads the passwd entry, not $HOME, so the test never relies on
        // it: every path the app code under test uses is handed in from this temp root
        // (the support directory, the log directory). HOME is still set for getenv users.
        // The guard proves the real home was not touched.
        setenv("HOME", world.home.c_str(), 1);
        RealHomeGuard realHome;
        if (const char* artifacts = std::getenv("LOOPZ_SMOKE_ARTIFACTS")) {
            world.artifacts = artifacts;
            fs::create_directories(world.artifacts);
        }
        world.sealedEngine =
            "/Applications/LoopZ.app/Contents/Resources/AudioComponents/LoopZ Engine.app";
        // Raw native strings every fake puts in its detail. None may reach the
        // screen; all of them must reach the logs panel.
        world.sentinels = {"SMOKE-RAW-retire",
                           "SMOKE-RAW-validate",
                           "SMOKE-RAW-engine-launch",
                           "SMOKE-RAW-cancel",
                           "SMOKE-RAW-timeout",
                           "SMOKE-RAW-detail",
                           "SMOKE-RAW-login-failure",
                           "SMOKE-RAW-helper",
                           world.root.filename().string(),
                           "smoke.plist"};
        // A volatile argument-domain default: not written to any preferences file.
        [NSUserDefaults.standardUserDefaults setVolatileDomain:@{
            @LOOPZ_ID_DEFAULTS_AUTOMATIC_RELEASE_CHECKS : @NO
        }
                                                       forName:NSArgumentDomain];
        [NSApplication.sharedApplication
            setActivationPolicy:NSApplicationActivationPolicyProhibited];
        [NSApp finishLaunching];
        for (NSString* name in @[ @"current", @"legacy-login", @"legacy-setup" ]) {
            auto* item = [SmokeLoginItem new];
            item.label = name;
            item.fakeStatus = SMAppServiceStatusNotRegistered;
            if ([name isEqual:@"current"])
                world.current = item;
            else if ([name isEqual:@"legacy-login"]) {
                item.fakeStatus = SMAppServiceStatusEnabled; // The legacy install starts at login.
                world.legacyLogin = item;
            } else {
                item.fakeStatus = SMAppServiceStatusEnabled; // The legacy Setup helper.
                world.legacySetup = item;
            }
        }
        installEdgeTripwires();
        loopz::AppLogOptions logOptions;
        logOptions.directory = world.home / "Library/Logs/LoopZ";
        loopz::AppLog::shared().start(logOptions);
        configure(world);

        const fs::path scripts = LOOPZ_SMOKE_DIRECTORY;
        const std::string driver = readFile(scripts / "driver.js");
        const std::string scenarioFile = world.scenario + ".js";
        const auto phases = phasesOf(readFile(scripts / scenarioFile));
        expect(!phases.empty(), "scenario " + world.scenario + " has no phases");
        NSData* copyData = [NSData dataWithContentsOfFile:@LOOPZ_SMOKE_COPY];
        expect(copyData != nil, "interface copy table is missing");
        NSDictionary* copy = [NSJSONSerialization JSONObjectWithData:copyData options:0 error:nil];

        NSMutableArray* sentinels = [NSMutableArray array];
        for (const auto& sentinel : world.sentinels)
            [sentinels addObject:ns(sentinel)];
        App app = launch(world, interfaceDirectory, driver);
        int exitCode = 0;
        for (size_t index = 0; index < phases.size() && exitCode == 0; ++index) {
            const std::string body =
                "const S = window.__smoke; S.init(copy, locale, sentinels); S.startMonitor();\n"
                "try { const result = await (async () => {\n" +
                phases[index] +
                "\n})(); S.assertClean(); return result ?? 'ok'; } finally { S.stopMonitor(); }";
            __block BOOL finished = NO;
            __block id result = nil;
            __block NSError* error = nil;
            std::fprintf(stderr, "[smoke] === phase %zu of %zu (%s/%s)\n", index + 1, phases.size(),
                         world.scenario.c_str(), world.language.c_str());
            [app.view callAsyncJavaScript:ns(body)
                                arguments:@{
                                    @"copy" : copy,
                                    @"locale" : ns(world.language),
                                    @"sentinels" : sentinels
                                }
                                  inFrame:nil
                           inContentWorld:WKContentWorld.pageWorld
                        completionHandler:^(id value, NSError* failure) {
                            result = value;
                            error = failure;
                            finished = YES;
                        }];
            const bool completed = waitFor(
                ^BOOL {
                    return finished;
                },
                90);
            if (!completed || error) {
                std::fprintf(stderr, "SMOKE FAILED in phase %zu: %s\n", index + 1,
                             error ? str(error.userInfo[@"WKJavaScriptExceptionMessage"]
                                             ?: error.localizedDescription)
                                         .c_str()
                                   : "timed out");
                exitCode = 1;
                if (!world.artifacts.empty()) {
                    // The screen at the moment of failure, when screenshots are enabled.
                    const auto file =
                        world.artifacts /
                        (world.scenario + "-" + world.language +
                         (world.variant.empty() ? "" : "-" + world.variant) + "-FAILED.png");
                    __block BOOL taken = NO;
                    [app.view
                        takeSnapshotWithConfiguration:nil
                                    completionHandler:^(NSImage* image, NSError*) {
                                        if (image) {
                                            auto* bitmap = [NSBitmapImageRep
                                                imageRepWithData:image.TIFFRepresentation];
                                            [[bitmap
                                                representationUsingType:NSBitmapImageFileTypePNG
                                                             properties:@{}]
                                                writeToFile:ns(file.string())
                                                 atomically:YES];
                                        }
                                        taken = YES;
                                    }];
                    waitFor(
                        ^BOOL {
                            return taken;
                        },
                        10);
                }
                break;
            }
            if ([result isEqual:@"relaunch"]) {
                std::fprintf(stderr, "[smoke] relaunching the app on the same home\n");
                quit(app);
                app = launch(world, interfaceDirectory, driver);
            }
        }
        // Let late "visit"/"proof" messages arrive before judging.
        waitFor(
            ^BOOL {
                return NO;
            },
            0.4);
        if (exitCode == 0) {
            std::string unproven;
            for (const auto& screen : world.visits)
                if (!world.proofs.count(screen))
                    unproven += (unproven.empty() ? "" : ", ") + screen;
            if (!unproven.empty()) {
                std::fprintf(stderr,
                             "SMOKE FAILED: settled blocking screens were visited but no forward "
                             "control was ever driven and natively accepted on them: %s\n",
                             unproven.c_str());
                exitCode = 1;
            }
        }
        quit(app);
        fs::remove_all(world.root);
        realHome.verify();
        if (exitCode == 0)
            std::fprintf(stderr, "PASS migration smoke: %s/%s%s%s\n", world.scenario.c_str(),
                         world.language.c_str(), world.variant.empty() ? "" : ":",
                         world.variant.c_str());
        return exitCode;
    }
}
