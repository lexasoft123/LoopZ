#include "../include/loopz/macos/identities.hpp"
#include "login.hpp"
#include "app_log.hpp"
#import <ServiceManagement/ServiceManagement.h>
#include <mutex>
#include <stdexcept>

namespace loopz::macos {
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
void invalidateStatus() {
    std::lock_guard guard(statusLock);
    cachedAt = 0;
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
void setLoginStartup(bool enabled) {
    if (!installed())
        throw std::runtime_error("Install LoopZ in Applications to change login startup.");
    auto* item = service();
    if ((enabled && item.status == SMAppServiceStatusEnabled) ||
        (!enabled && item.status == SMAppServiceStatusNotRegistered))
        return;
    if (enabled && item.status == SMAppServiceStatusRequiresApproval)
        return;
    NSError* error = nil;
    const bool changed =
        enabled ? [item registerAndReturnError:&error] : [item unregisterAndReturnError:&error];
    invalidateStatus();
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
void openLoginStartupSettings() {
    [SMAppService openSystemSettingsLoginItems];
}
} // namespace loopz::macos
