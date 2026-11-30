#include "../../native/platform/macos/desktop/login_launch_testing.hpp"
#include "../../native/platform/macos/desktop/identity_migration.hpp"
#include <filesystem>
#include <fstream>
#include <unistd.h>
#include "../../native/platform/macos/include/loopz/macos/identities.hpp"
#import <Foundation/Foundation.h>
#include <cassert>
#include <cstdio>
using namespace loopz::macos;
int main() {
    @autoreleasepool {
        for (bool gate : {false, true})
            for (bool target : {false, true})
                for (bool root : {false, true})
                    for (bool receipt : {false, true})
                        for (bool label : {false, true})
                            for (bool job : {false, true}) {
                                int starts = 0, rootReads = 0, receiptReads = 0, jobReads = 0;
                                LoginLaunchOperations op{[&] {
                                                             ++rootReads;
                                                             return root;
                                                         },
                                                         [&] {
                                                             ++receiptReads;
                                                             return receipt;
                                                         },
                                                         [&] {
                                                             return label;
                                                         },
                                                         [&] {
                                                             ++jobReads;
                                                             return job;
                                                         },
                                                         [&] {
                                                             ++starts;
                                                             return 1;
                                                         }};
                                const bool suppress =
                                    gate && target && (root || (receipt && (label || job)));
                                assert(runLoginStartup(1, gate, target, op) == (suppress ? 0 : 1));
                                assert(starts == (suppress ? 0 : 1));
                                if (!gate || !target)
                                    assert(rootReads == 0 && receiptReads == 0 && jobReads == 0);
                                if (root && gate && target)
                                    assert(receiptReads == 0);
                                if (label && receipt && gate && target)
                                    assert(jobReads == 0);
                                assert(runLoginStartup(2, gate, target, op) == 2);
                            }
        assert(legacyIdentityLoginLabel(LOOPZ_ID_LEGACY_LOGIN_JOB_LABEL));
        assert(!legacyIdentityLoginLabel(nullptr));
        assert(!legacyIdentityLoginLabel(LOOPZ_ID_TARGET_LAUNCHD_LABELS_LOGIN));
        assert(!legacyIdentityLoginLabel("another.service"));
        struct stat receipt{};
        receipt.st_mode = S_IFREG | 0600;
        receipt.st_uid = 0;
        assert(validIdentityLoginReceipt(receipt));
        receipt.st_uid = 501;
        assert(!validIdentityLoginReceipt(receipt));
        receipt.st_uid = 0;
        receipt.st_mode = S_IFLNK | 0600;
        assert(!validIdentityLoginReceipt(receipt));
        receipt.st_mode = S_IFREG | 0620;
        assert(!validIdentityLoginReceipt(receipt));
        // The root-only identity journal: an unprivileged login item cannot
        // tell an empty directory from a pending context (EACCES either way).
        {
            namespace fs = std::filesystem;
            auto pattern = (fs::temp_directory_path() / "loopz-login-root-XXXXXX").string();
            assert(mkdtemp(pattern.data()));
            const fs::path directory = fs::path(pattern) / "identity-migration";
            const auto context = directory / "context.plist";
            assert(identityRootContext(context.c_str()) == IdentityRootContext::Absent);
            fs::create_directory(directory);
            assert(identityRootContext(context.c_str()) == IdentityRootContext::Absent);
            std::ofstream(context) << "pending";
            assert(identityRootContext(context.c_str()) == IdentityRootContext::Present);
            if (geteuid() != 0) {
                fs::permissions(directory, fs::perms::none);
                assert(identityRootContext(context.c_str()) == IdentityRootContext::Unreadable);
                fs::permissions(directory, fs::perms::owner_all);
            }
            fs::remove_all(pattern);
            for (bool receipt : {false, true}) {
                assert(identityLoginRootPending(IdentityRootContext::Present, receipt));
                assert(!identityLoginRootPending(IdentityRootContext::Absent, receipt));
                // After a verified machine commit the empty journal directory
                // remains; the login item must still start the Engine.
                assert(identityLoginRootPending(IdentityRootContext::Unreadable, receipt) ==
                       !receipt);
            }
        }
        std::puts(
            "PASS: actual login entry policy, labels, receipt validation and gate-OFF behavior");
    }
}
