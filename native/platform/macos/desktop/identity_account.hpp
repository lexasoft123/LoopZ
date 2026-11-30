#pragma once

#import <Foundation/Foundation.h>
#include <filesystem>
#include <functional>
#include <mutex>
#include <atomic>
#include <sys/stat.h>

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
    std::function<NSDictionary*(NSDictionary*, const std::function<void()>&)> dispatchHelper;
    std::function<NSArray*()> requiredConsent;
    std::function<NSDictionary*(NSString*, const std::atomic<bool>&)> askConsent;
    std::function<void(NSString*)> checkpoint = [](NSString*) {};
    // Structured legacy-only BTM observation/removal. Never registers an item.
    // observeOnly is used for the one silent check of a completed receipt.
    std::function<NSDictionary*(bool setup, bool observeOnly)> retireLegacy;
    std::function<NSDictionary*(bool setup, bool observeOnly,
                                const std::function<void(int)>& beforeUnregister)>
        retireLegacyWithIntent;
    std::function<NSString*()> bootSession;
    std::function<int(char*, size_t*)> bootSessionRead;
    std::function<int(int, struct stat*)> directoryStat;
    std::function<void(const std::string&)> log;
};
// Shared by the native bridge and fixture runner. A non-nil result is a
// structured validation error. No UI-supplied consent evidence is accepted.
NSDictionary* validateIdentityEditorRequest(NSDictionary* request);
NSArray* identityEditorRequiredConsent(NSDictionary* snapshot);
bool identityEditorMachineVerified(NSDictionary* result);
bool identityEditorAccountCommitted(NSDictionary* result, bool accountFinish);
class IdentityEditorMigration {
    friend struct IdentityEditorTestAccess;

  public:
    explicit IdentityEditorMigration(IdentityEditorOperations operations);
    NSDictionary* perform(NSDictionary* request);
    NSDictionary* snapshot();
    NSDictionary* launchRetry();
    void observeResult(NSDictionary* proof);
    void cancelConsent();
#if defined(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
    // Restore the existing account record for a short-lived diagnostic process.
    // Unlike launchRetry(), this never calls the helper or retires registrations.
    NSDictionary* diagnosticResume();
#endif

  private:
    IdentityEditorOperations op_;
    std::atomic<bool> consentRunning_{true};
    std::atomic<bool> launchRetrying_{false};
    std::mutex operationMutex_, snapshotMutex_;
    NSDictionary* published_;
    NSMutableDictionary* model_;
    NSMutableDictionary* pending_;
    NSString* progressPhase_{nil};
    NSDictionary* retirementReceipt_{nil};
    bool retirementReceiptChecked_{false};
    bool legacyChecked_[2]{false, false};
    bool restartCheckUsed_{false};
    bool normalizeInterruptedRequest();
    NSDictionary* checkOutcome();
    NSDictionary* actionPolicy(NSString* state);
    bool announceSharedRetirement(NSDictionary* proof);
    void publish(NSString* state, NSDictionary* result = nil);
    void step(NSUInteger index, NSString* status);
    void save();
    void targetLogin(bool preserveChoice = false);
    void rollback();
    bool loadPending(bool quarantine = true);
    NSArray* requiredConsent();
    bool consentSatisfied();
    void preparedSteps();
    void recordFailedAttempt(NSDictionary* result, bool recovery);
    void acceptMachineProof(NSDictionary* proof);
    void audioNotReady(NSDictionary* result, bool recovery);
    NSString* bootSession();
    void refreshRestartStop();
    bool restartCheckAvailable();
    void saveLegacyDiagnostic(NSString* key, NSDictionary* result);
    void retireHelper(NSDictionary* proof);
    NSDictionary* legacyOutcome(bool setup, bool observeOnly = false);
    void loadRetirementReceipt();
    void observeCompletedRetirement();
    std::filesystem::path retirementPath() const;
    void retire(NSDictionary* proof, bool readOnlyResume = false);
    bool finalAccountResult(NSDictionary* result);
    NSDictionary* run(NSDictionary* request);
};
} // namespace loopz::macos
