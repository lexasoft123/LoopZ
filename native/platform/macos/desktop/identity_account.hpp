#pragma once

#import <Foundation/Foundation.h>
#include <filesystem>
#include <functional>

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
} // namespace loopz::macos
