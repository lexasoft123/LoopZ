#pragma once
#include "identity_account.hpp"
#import <ServiceManagement/ServiceManagement.h>
#include <memory>

namespace loopz::macos {
// Native-only production adapter seam. It is not selectable from IPC, the page,
// process environment or the installed editor's command line.
struct LoginAdapterState {
    std::mutex mutex;
    bool checked{false}, verified{false};
};
struct LoginAdapterOperations {
    std::shared_ptr<LoginAdapterState> state{std::make_shared<LoginAdapterState>()};
    std::function<bool()> installed, verify, registerApp;
    std::function<SMAppService*(bool legacy)> login;
    std::function<int(bool legacy)> status;
    std::function<SMAppService*()> legacySetup;
    std::function<void()> invalidate;
    std::function<NSDictionary*(NSDictionary*)> maintenance;
    std::function<NSDictionary*(NSString*, const std::atomic<bool>&)> consent;
};
void setLoginStartup(bool enabled, LoginAdapterOperations& ops, bool migrationEnabled);
IdentityEditorOperations makeIdentityEditorOperations(const std::filesystem::path& directory,
                                                      LoginAdapterOperations operations,
                                                      bool migrationEnabled);
} // namespace loopz::macos
