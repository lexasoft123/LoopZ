#pragma once
#include <functional>
#include <sys/stat.h>

namespace loopz::macos {
// Fixed production adapters are created in main. Native fixtures may exercise
// the same launch decision without reading root state or starting a session.
struct LoginLaunchOperations {
    std::function<bool()> rootPending, machineReceipt, legacyLabel, legacyAccountJob;
    std::function<int()> start;
};
bool validIdentityLoginReceipt(const struct stat& info);
bool legacyIdentityLoginLabel(const char* label);
int runLoginStartup(int argc, bool migrationEnabled, bool targetBuild, LoginLaunchOperations& ops);
} // namespace loopz::macos
