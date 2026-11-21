#pragma once

#import <Foundation/Foundation.h>
#include <filesystem>
#include <functional>
#include <mutex>
#include <atomic>

namespace loopz::macos {
// Runs only in the account owning these defaults/BTM registrations, never as
// root. Native fixture injection cannot be selected through IPC or CLI flags.
struct IdentityAccountOperations {
    NSUserDefaults* defaults;
    std::filesystem::path snapshot;
    std::function<int(bool legacy)> loginStatus;
    std::function<void(bool legacy, bool enable)> loginChange;
    std::function<bool()> legacyLoginKnown = [] {
        return true;
    };
    bool preferencesOnly{false};
};
NSDictionary* identityAccountAction(NSString* action, IdentityAccountOperations& operations);
NSDictionary* productionIdentityAccountAction(NSString* action);

// All effects are injected here. Only the installed editor supplies production
// BTM/XPC/consent adapters; web content cannot choose an adapter or a path.
struct IdentityEditorOperations {
    std::filesystem::path pending;
    std::function<bool()> installed;
    std::function<NSDictionary*()> registerHelper;
    std::function<int(bool legacy)> loginStatus;
    std::function<void(bool legacy, bool enabled)> loginChange;
    std::function<bool()> registerApp;
    std::function<void()> retireHelper;
    std::function<NSDictionary*(NSDictionary*)> helper;
    std::function<NSArray*()> requiredConsent;
    std::function<NSDictionary*(NSString*, const std::atomic<bool>&)> askConsent;
    std::function<void(NSString*)> checkpoint = [](NSString*) {};
};
// Shared by the native bridge and fixture runner. A non-nil result is a
// structured validation error. No UI-supplied consent evidence is accepted.
NSDictionary* validateIdentityEditorRequest(NSDictionary* request);
NSArray* identityEditorRequiredConsent(NSDictionary* snapshot);
bool identityEditorMachineVerified(NSDictionary* result);
bool identityEditorAccountCommitted(NSDictionary* result, bool accountFinish);
class IdentityEditorMigration {
  public:
    explicit IdentityEditorMigration(IdentityEditorOperations operations);
    NSDictionary* perform(NSDictionary* request);
    NSDictionary* snapshot();
    NSDictionary* launchRetry();
    void observeResult(NSDictionary* proof);
    void cancelConsent();

  private:
    IdentityEditorOperations op_;
    std::atomic<bool> consentRunning_{true};
    std::atomic<bool> launchRetrying_{false};
    std::mutex operationMutex_, snapshotMutex_;
    NSDictionary* published_;
    NSMutableDictionary* model_;
    NSMutableDictionary* pending_;
    void publish(NSString* state, NSDictionary* result = nil);
    void step(NSUInteger index, NSString* status);
    void save();
    void targetLogin(bool preserveChoice = false);
    void rollback();
    bool loadPending();
    NSArray* requiredConsent();
    void retireHelper(NSDictionary* proof);
    void retire(NSDictionary* proof, bool readOnlyResume = false);
    bool finalAccountResult(NSDictionary* result);
    NSDictionary* run(NSDictionary* request);
};
} // namespace loopz::macos
