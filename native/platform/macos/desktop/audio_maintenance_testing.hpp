#pragma once

#include "audio_maintenance.hpp"
#include "session_host.hpp"
#include "audio_restart_policy.hpp"
#include <functional>
#include <chrono>
#include <optional>

namespace loopz::macos {
// Native-only adapter injection. No bridge/XPC request can supply these hooks.
// Tests call the production transaction with real private filesystem state;
// only OS processes, signing and hardware discovery are replaced.
struct AudioMaintenanceInterruption : std::exception {};
struct IdentityMaintenanceAccount {
    uid_t uid;
    std::string name;
    std::filesystem::path home;
};
// OS reads only. Production and fixtures run the same admission algorithm.
struct IdentityMaintenanceSources {
    std::function<std::vector<IdentityMaintenanceAccount>()> accounts;
    std::function<std::vector<pid_t>()> processes;
    std::function<std::optional<uid_t>(pid_t)> processOwner;
    std::function<std::optional<IdentityMaintenanceAccount>(uid_t)> account;
    std::function<bool(pid_t)> processCandidate;
    std::function<bool(pid_t)> legacyProcess;
};
struct AudioMaintenanceFixture {
    std::filesystem::path root;
    std::string accountName; // Optional private Users/<name> console account.
    bool migrateApplicationCapture{false};
    bool migrateIdentity{false};
    NSDictionary* request{nil}; // Validated request fixture, never transport-selected hooks.
    IdentityMaintenanceSources identitySources;
    std::function<NSDictionary*(NSString*)> identityAccount;
    std::function<NSDictionary*()> identityConsent;
    std::function<SessionCommandResult(const std::vector<std::string>&, bool)> command;
    std::function<void(const std::filesystem::path&, NSString*)> verify;
    std::function<NSDictionary*()> catalog;
    std::function<void(std::chrono::milliseconds)> catalogAwaitReady;
    std::function<void()> validateGraph;
    std::function<void()> rollbackObservation;
    std::function<std::chrono::steady_clock::time_point()> audioNow;
    std::function<std::string()> bootSession;
    std::function<int64_t()> bootTime;
    std::function<std::optional<AirPlayRestartProcess>(pid_t)> processIdentity;
    std::function<bool()> coreAudioAlive;
    std::function<void()> restoreBootstrapped;
    std::function<void()> deferralClear;
    std::function<void()> deferralUnlink;
    std::vector<std::string> catalogArguments;
    std::function<std::chrono::milliseconds(std::chrono::milliseconds)> catalogExchangeTimeout;
    std::chrono::milliseconds catalogProgressInterval{15000};
    std::function<void(const char*)> activationOperation;
    std::function<std::optional<AirPlayObservation>()> airPlayObservation;
    std::function<void()> airPlayBeforeSignal;
    std::function<SessionCommandResult(const std::vector<std::string>&, std::chrono::milliseconds)>
        validationCommand;
    std::function<bool()> driverDiscovered;
    std::function<void()> loadDriver;
    std::function<std::chrono::milliseconds(std::chrono::milliseconds)> discoveryBudget;
    std::function<std::chrono::milliseconds()> catalogActivationBudget;
    std::function<std::chrono::steady_clock::time_point()> catalogNow;
    std::function<void(std::chrono::milliseconds)> catalogSleep;
    std::function<void(std::chrono::milliseconds, bool)> catalogReadTimeout;
    std::function<void()> activate;
    std::function<std::optional<AirPlayRestartProcess>()> airPlayProcess;
    std::function<bool(const AirPlayRestartProcess&, int)> airPlaySignal;
    std::function<uint64_t()> coreAudioGeneration;
    uint64_t coreAudioReloads{0};
    std::function<void(NSDictionary*)> restoreDefaults;
    std::function<void(std::chrono::milliseconds)> defaultsBudget;
    std::function<NSDate*()> identityNow;
    // Model distinct system/account ownership without privileged chown in fixtures.
    std::optional<uid_t> installedRootOwner;
    std::function<uid_t(const std::filesystem::path&, uid_t)> installedEntryOwner;
    std::function<void(const char*)> checkpoint;
#if defined(LOOPZ_IDENTITY_FAULT_INJECTION)
    std::vector<std::chrono::milliseconds> catalogReviewOperations;
    bool catalogReviewReload{false};
    // Fault injection inside the identity context writer: stage is
    // "temporary-write" or "rename"; phase is the record being published.
    // Only the test build of the maintenance library defines this member.
    std::function<void(const char* stage, const std::string& phase)> identityContextWrite;
#endif
    std::function<void()>
        identityOwnershipChange; // Observe only, after stat guards, before fchown.
};
NSDictionary* maintainAudioComponents(const std::filesystem::path& app, bool allowAudioActivation,
                                      uid_t expectedUser, AudioMaintenanceFixture& fixture);
} // namespace loopz::macos
