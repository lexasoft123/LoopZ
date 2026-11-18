#include "session.hpp"
#include "identity_migration.hpp"
#include <cstdio>

int main(int argc, char**) {
    if (argc != 1)
        return 2;
    @autoreleasepool {
        try {
            if (loopz::macos::kMigrateIdentity && loopz::macos::targetIdentityBuild &&
                loopz::macos::identityLoginSuppressed(
                    std::filesystem::exists(
                        "/Library/Application Support/LoopZ/identity-migration/context.plist"),
                    std::filesystem::exists(
                        std::filesystem::path(NSHomeDirectory().UTF8String) /
                        "Library/Application Support/LoopZ/identity-defaults-rollback.plist")))
                return 0; // Approval may keep both BTM items registered; don't start a second Engine.
            loopz::macos::SessionSupervisor supervisor(loopz::macos::productionSessionHost());
            supervisor.poll(0);
            if (supervisor.status().managed)
                return 0;
            std::fprintf(stderr, "LoopZ login: %s\n", supervisor.status().detail.c_str());
        } catch (const std::exception& error) {
            std::fprintf(stderr, "LoopZ login: %s\n", error.what());
        }
        return 1;
    }
}
