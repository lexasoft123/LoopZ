#pragma once
#import <Foundation/Foundation.h>

namespace loopz::macos {
NSDictionary* loginStartupStatus();
void setLoginStartup(bool enabled);
void openLoginStartupSettings();
} // namespace loopz::macos

#include "identity_account.hpp"
#include <memory>
namespace loopz::macos {
std::shared_ptr<IdentityEditorMigration> productionIdentityEditorMigration();
void retryIdentityMigrationOnLaunch();
void observeIdentityMaintenanceResult(NSDictionary* result);
void recordIdentityMigrationSnapshot(NSDictionary* snapshot);
// Presence of the root receipt suppresses legacy-labelled startup only. It is
// never used as commit proof to authorize removal or a target session start.
inline bool identityLegacyLoginExit(bool rootPending, bool machineReceipt, bool legacyLabel) {
    return rootPending || (machineReceipt && legacyLabel);
}
} // namespace loopz::macos
