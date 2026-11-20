#include "../include/loopz/macos/identities.hpp"
#include "login.hpp"
#include "login_testing.hpp"
#include "identity_migration.hpp"
#include "app_log.hpp"
#include "audio_maintenance_service.hpp"
#include "engine_migration.hpp"
#include "microphone_setup.hpp"
#import <CoreServices/CoreServices.h>
#include <atomic>
#import <ServiceManagement/ServiceManagement.h>
#include <mutex>
#include <stdexcept>

// Linked by the app and WebKit fixtures; absent from standalone BTM fixtures.
bool loopzValidateDesktopBundle() __attribute__((weak_import));
namespace loopz::macos {
// WP5 owns this API. An isolated WP6 checkout fails closed until it is linked.
using MigrationConsentRequest = std::function<NSDictionary*(NSString*, const std::atomic<bool>&)>;
__attribute__((weak)) MigrationConsentRequest productionMigrationConsentRequest() {
    return [](NSString* kind, const std::atomic<bool>&) -> NSDictionary* {
        return @{
            @"kind" : kind,
            @"status" : @"engine-unavailable",
            @"detail" : @"The verified Engine consent API is unavailable."
        };
    };
}
namespace {
SMAppService* service() {
    return [SMAppService agentServiceWithPlistName:@LOOPZ_ID_LAUNCHD_PLISTS_LOGIN];
}
bool installed() {
    return [NSBundle.mainBundle.bundlePath isEqual:@"/Applications/LoopZ.app"] &&
           [NSFileManager.defaultManager
               fileExistsAtPath:[NSBundle.mainBundle.bundlePath
                                    stringByAppendingPathComponent:@"Contents/Library/LaunchAgents/"
                                    @LOOPZ_ID_LAUNCHD_PLISTS_LOGIN]];
}
// The editor state is polled every ~100 ms. Each SMAppService.status read makes
// macOS look the background item up, so reuse a recent answer.
std::mutex statusLock;
SMAppServiceStatus cachedStatus = SMAppServiceStatusNotFound;
CFAbsoluteTime cachedAt = 0;
SMAppServiceStatus cachedLegacyStatus = SMAppServiceStatusNotFound;
CFAbsoluteTime cachedLegacyAt = 0;
void invalidateStatus() {
    std::lock_guard guard(statusLock);
    cachedAt = 0;
    cachedLegacyAt = 0;
}
SMAppServiceStatus currentStatus() {
    std::lock_guard guard(statusLock);
    const auto now = CFAbsoluteTimeGetCurrent();
    if (cachedAt == 0 || now - cachedAt > 2.0 || now < cachedAt) {
        cachedStatus = service().status;
        cachedAt = now;
        AppLog::shared().logChanged(
            cachedStatus == SMAppServiceStatusEnabled ? LogLevel::Info : LogLevel::Warn, "login",
            "login-item",
            std::string("editor login item (" LOOPZ_ID_LAUNCHD_PLISTS_LOGIN ") SMAppService "
                        "status: ") +
                serviceStatusName(cachedStatus));
    }
    return cachedStatus;
}
SMAppServiceStatus legacyStatus() {
    std::lock_guard guard(statusLock);
    const auto now = CFAbsoluteTimeGetCurrent();
    if (cachedLegacyAt == 0 || now - cachedLegacyAt > 2.0 || now < cachedLegacyAt) {
        cachedLegacyStatus =
            [SMAppService agentServiceWithPlistName:@LOOPZ_ID_LEGACY_LOGIN_PLIST].status;
        cachedLegacyAt = now;
    }
    return cachedLegacyStatus;
}
} // namespace
NSDictionary* loginStartupStatus() {
    const bool available = installed();
    const auto status = available ? currentStatus() : SMAppServiceStatusNotFound;
    return @{
        @"available" : @(available),
        @"enabled" : @(status == SMAppServiceStatusEnabled),
        @"requiresApproval" : @(status == SMAppServiceStatusRequiresApproval),
        @"registered" :
            @(status == SMAppServiceStatusEnabled || status == SMAppServiceStatusRequiresApproval),
        @"detail" : available
            ? @"Login startup is managed by macOS. Turning it off leaves current routing running."
            : @"Install LoopZ in Applications to choose start at login."
    };
}
namespace {
bool adapterAvailable(LoginAdapterOperations& ops, bool migrationEnabled) {
    if (!ops.installed())
        return false;
    if (!migrationEnabled)
        return true;
    std::lock_guard lock(ops.state->mutex);
    if (!ops.state->checked) {
        ops.state->verified = ops.verify();
        ops.state->checked = true;
    }
    return ops.state->verified;
}
} // namespace
void setLoginStartup(bool enabled, LoginAdapterOperations& ops, bool migrationEnabled) {
    if (!ops.installed())
        throw std::runtime_error("Install LoopZ in Applications to change login startup.");
    if (migrationEnabled && !adapterAvailable(ops, true))
        throw std::runtime_error("The installed LoopZ app could not be verified.");
    auto* item = ops.login(false);
    if ((enabled && item.status == SMAppServiceStatusEnabled) ||
        (!enabled && item.status == SMAppServiceStatusNotRegistered) ||
        (enabled && item.status == SMAppServiceStatusRequiresApproval))
        return;
    NSError* error = nil;
    const bool changed =
        enabled ? [item registerAndReturnError:&error] : [item unregisterAndReturnError:&error];
    ops.invalidate();
    AppLog::shared().log(
        changed ? LogLevel::Info : LogLevel::Error, "login",
        std::string(enabled ? "register" : "unregister") + " editor login item: " +
            (changed ? "ok" : "failed") + " status=" + serviceStatusName(item.status) +
            (changed ? ""
                     : " error=" + std::string(error.domain.UTF8String ?: "") + "/" +
                           std::to_string(error.code) + " " +
                           std::string(error.localizedDescription.UTF8String ?: "")));
    if (!changed)
        throw std::runtime_error(error.localizedDescription.UTF8String
                                     ?: "macOS could not update login startup.");
}
void setLoginStartup(bool enabled) {
    LoginAdapterOperations ops;
    static const auto verification = std::make_shared<LoginAdapterState>();
    ops.state = verification;
    ops.installed = installed;
    ops.verify = [] {
        return loopzValidateDesktopBundle && loopzValidateDesktopBundle();
    };
    ops.login = [](bool) {
        return service();
    };
    ops.invalidate = invalidateStatus;
    // Gate OFF uses exactly the previous installed-path/status policy and
    // never evaluates the optional strict verifier.
    setLoginStartup(enabled, ops, kMigrateIdentity && targetIdentityBuild);
}
void openLoginStartupSettings() {
    [SMAppService openSystemSettingsLoginItems];
}
} // namespace loopz::macos

namespace loopz::macos {
namespace {
std::mutex migrationSnapshotMutex;
NSDictionary* migrationSnapshot;
NSDictionary* migrationSavedSnapshot(const std::filesystem::path& directory) {
    const auto path = directory / "routes.json";
    const int fd = open(path.c_str(), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (errno == ENOENT) {
            std::lock_guard lock(migrationSnapshotMutex);
            return @{@"runtime" : migrationSnapshot[@"runtime"] ?: @{}};
        }
        throw std::runtime_error("The saved mix could not be read.");
    }
    struct stat info{};
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_nlink != 1 ||
        info.st_uid != getuid() || info.st_size < 1 || info.st_size > 32 * 1024 * 1024) {
        close(fd);
        throw std::runtime_error("The saved mix is not a safe regular file.");
    }
    NSMutableData* data = [NSMutableData dataWithLength:static_cast<NSUInteger>(info.st_size)];
    size_t done = 0;
    while (done < data.length) {
        const auto count =
            read(fd, static_cast<char*>(data.mutableBytes) + done, data.length - done);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0) {
            close(fd);
            throw std::runtime_error("The saved mix changed while reading.");
        }
        done += count;
    }
    close(fd);
    id document = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![document isKindOfClass:NSDictionary.class] ||
        ![document[@"devices"] isKindOfClass:NSArray.class])
        throw std::runtime_error("The saved mix is invalid.");
    std::lock_guard lock(migrationSnapshotMutex);
    return @{@"document" : document, @"runtime" : migrationSnapshot[@"runtime"] ?: @{}};
}
} // namespace
void recordIdentityMigrationSnapshot(NSDictionary* snapshot) {
    std::lock_guard lock(migrationSnapshotMutex);
    migrationSnapshot = snapshot;
}
IdentityEditorOperations makeIdentityEditorOperations(const std::filesystem::path& directory,
                                                      LoginAdapterOperations ops,
                                                      bool migrationEnabled) {
    IdentityEditorOperations op;
    op.pending = directory / "identity-account-pending.plist";
    op.installed = [ops, migrationEnabled]() mutable {
        return migrationEnabled && adapterAvailable(ops, true);
    };
    op.registerHelper = [ops, directory, migrationEnabled]() mutable -> NSDictionary* {
        if (!migrationEnabled || !adapterAvailable(ops, true))
            return @{@"ok" : @NO, @"code" : @"wrong-location"};
        std::filesystem::create_directories(directory);
        struct stat info{};
        if (lstat(directory.c_str(), &info) || !S_ISDIR(info.st_mode) || info.st_uid != getuid() ||
            (info.st_mode & 0022))
            throw std::runtime_error("The account support directory is unsafe.");
        return ops.maintenance(@{@"version" : @1, @"action" : @"register"});
    };
    op.loginStatus = ops.status;
    op.loginChange = [ops, migrationEnabled](bool legacy, bool enabled) mutable {
        if (!migrationEnabled || !adapterAvailable(ops, true) || (legacy && enabled))
            throw std::runtime_error(
                "Identity registration requires the verified installed editor.");
        NSError* error = nil;
        auto* item = ops.login(legacy);
        const bool ok =
            enabled ? [item registerAndReturnError:&error] : [item unregisterAndReturnError:&error];
        ops.invalidate();
        if (!ok && !(error.code == kSMErrorJobNotFound && !enabled))
            throw std::runtime_error(error.localizedDescription.UTF8String
                                         ?: "The Login Item could not be changed.");
    };
    op.registerApp = [ops, migrationEnabled]() mutable {
        return migrationEnabled && adapterAvailable(ops, true) && ops.registerApp();
    };
    op.retireHelper = [ops, migrationEnabled]() mutable {
        if (!migrationEnabled || !adapterAvailable(ops, true))
            throw std::runtime_error("The installed editor is required.");
        auto* legacy = ops.legacySetup();
        if (legacy.status == SMAppServiceStatusNotRegistered)
            return;
        NSError* error = nil;
        const bool ok = [legacy unregisterAndReturnError:&error];
        if ((!ok && error.code != kSMErrorJobNotFound) ||
            legacy.status == SMAppServiceStatusEnabled ||
            legacy.status == SMAppServiceStatusRequiresApproval)
            throw std::runtime_error(error.localizedDescription.UTF8String
                                         ?: "Legacy Setup helper retirement needs a retry.");
    };
    op.helper = ops.maintenance;
    op.requiredConsent = [directory] {
        return identityEditorRequiredConsent(migrationSavedSnapshot(directory));
    };
    op.askConsent = [ops](NSString* kind, const std::atomic<bool>& running) {
        return ops.consent([kind isEqual:@"application-capture"] ? @"applicationCapture" : kind,
                           running);
    };
    return op;
}
std::shared_ptr<IdentityEditorMigration> productionIdentityEditorMigration() {
    static const auto value = [] {
        const auto directory = std::filesystem::path(NSHomeDirectory().UTF8String) /
                               "Library/Application Support/LoopZ";
        LoginAdapterOperations ops;
        ops.installed = [] {
            return installed() && getuid() != 0;
        };
        ops.verify = [] {
            return loopzValidateDesktopBundle && loopzValidateDesktopBundle();
        };
        ops.login = [](bool legacy) {
            return legacy ? [SMAppService agentServiceWithPlistName:@LOOPZ_ID_LEGACY_LOGIN_PLIST]
                          : service();
        };
        ops.status = [](bool legacy) {
            return static_cast<int>(legacy ? legacyStatus() : currentStatus());
        };
        ops.legacySetup = [] {
            return [SMAppService daemonServiceWithPlistName:@LOOPZ_ID_LEGACY_SETUP_PLIST];
        };
        ops.invalidate = invalidateStatus;
        ops.registerApp = [] {
            return LSRegisterURL((__bridge CFURLRef)NSBundle.mainBundle.bundleURL, true) == noErr;
        };
        ops.maintenance = [](NSDictionary* request) {
            return requestAudioMaintenance(request);
        };
        ops.consent = [](NSString* kind, const std::atomic<bool>& running) {
            return productionMigrationConsentRequest()(kind, running);
        };
        return std::make_shared<IdentityEditorMigration>(makeIdentityEditorOperations(
            directory, std::move(ops), kMigrateIdentity && targetIdentityBuild));
    }();
    return value;
}
void retryIdentityMigrationOnLaunch() {
    if (kMigrateIdentity && targetIdentityBuild)
        productionIdentityEditorMigration()->launchRetry();
}
void observeIdentityMaintenanceResult(NSDictionary* result) {
    if (kMigrateIdentity && targetIdentityBuild)
        productionIdentityEditorMigration()->observeResult(result);
}
} // namespace loopz::macos
