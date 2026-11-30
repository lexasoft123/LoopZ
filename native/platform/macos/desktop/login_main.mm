#include "session.hpp"
#include "identity_migration.hpp"
#include "login.hpp"
#include "login_launch_testing.hpp"
#include "engine_migration.hpp"
#include <cstdlib>
#include <cstdio>

namespace loopz::macos {
bool validIdentityLoginReceipt(const struct stat& info) {
    return S_ISREG(info.st_mode) && info.st_uid == 0 && !(info.st_mode & 0022);
}
bool legacyIdentityLoginLabel(const char* label) {
    return label && std::string_view(label) == LOOPZ_ID_LEGACY_LOGIN_JOB_LABEL;
}
int runLoginStartup(int argc, bool migrationEnabled, bool targetBuild, LoginLaunchOperations& ops) {
    if (argc != 1)
        return 2;
    try {
        if (migrationEnabled && targetBuild) {
            if (ops.rootPending())
                return 0;
            if (ops.machineReceipt() && (ops.legacyLabel() || ops.legacyAccountJob()))
                return 0;
        }
        return ops.start();
    } catch (const std::exception& error) {
        std::fprintf(stderr, "LoopZ login: %s\n", error.what());
        return 1;
    }
}
} // namespace loopz::macos
#ifndef LOOPZ_LOGIN_NO_MAIN
int main(int argc, char**) {
    @autoreleasepool {
        using namespace loopz::macos;
        LoginLaunchOperations ops;
        ops.machineReceipt = [] {
            struct stat info{};
            return !lstat("/Library/Application Support/LoopZ/identity-machine-receipt.plist",
                          &info) &&
                   validIdentityLoginReceipt(info);
        };
        // The journal directory is root-only: fs::exists would throw EACCES and
        // stop every login start once a migration has created that directory.
        ops.rootPending = [receipt = ops.machineReceipt] {
            return identityLoginRootPending(
                identityRootContext(
                    "/Library/Application Support/LoopZ/identity-migration/context.plist"),
                receipt());
        };
        ops.legacyLabel = [] {
            return legacyIdentityLoginLabel(std::getenv("XPC_SERVICE_NAME"));
        };
        ops.legacyAccountJob = [] {
            const auto support = std::filesystem::path(NSHomeDirectory().UTF8String) /
                                 "Library/Application Support/LoopZ";
            NSDictionary* job = checkedAccountEngineJob(support / "Session/engine.plist");
            return [job[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL];
        };
        ops.start = [] {
            SessionSupervisor supervisor(productionSessionHost());
            supervisor.poll(0);
            if (supervisor.status().managed)
                return 0;
            std::fprintf(stderr, "LoopZ login: %s\n", supervisor.status().detail.c_str());
            return 1;
        };
        return runLoginStartup(argc, kMigrateIdentity, targetIdentityBuild, ops);
    }
}
#endif
