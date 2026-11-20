#include "identity_account.hpp"
#include "identity_migration.hpp"
#include "engine_migration.hpp"
#import <ServiceManagement/ServiceManagement.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdexcept>
#include <cerrno>

namespace loopz::macos {
namespace {
void check(bool value) {
    if (!value)
        throw std::runtime_error("Account identity migration could not be saved safely.");
}
void saveAccount(const std::filesystem::path& path, NSDictionary* value) {
    NSData* data = [NSPropertyListSerialization dataWithPropertyList:value
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    check(data && data.length <= 32 * 1024 * 1024);
    const auto temporary = path.parent_path() /
                           (".identity-defaults-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
    const int file =
        open(temporary.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    check(file >= 0);
    bool durable = true;
    size_t written = 0;
    while (written < data.length) {
        const auto count =
            write(file, static_cast<const char*>(data.bytes) + written, data.length - written);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0) {
            durable = false;
            break;
        }
        written += static_cast<size_t>(count);
    }
    durable = durable && !fsync(file);
    close(file);
    if (!durable)
        std::filesystem::remove(temporary);
    check(durable);
    std::filesystem::rename(temporary, path);
    const int directory =
        open(path.parent_path().c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    const bool directoryDurable = directory >= 0 && !fsync(directory);
    if (directory >= 0)
        close(directory);
    check(directoryDurable);
}
NSDictionary* accountSnapshot(const std::filesystem::path& path) {
    struct stat info{};
    check(!lstat(path.c_str(), &info) && S_ISREG(info.st_mode) && info.st_uid == getuid() &&
          info.st_nlink == 1 && !(info.st_mode & 0077));
    NSDictionary* value = checkedAccountEngineJob(path, 32 * 1024 * 1024);
    check(([value[@"version"] isEqual:@1] || [value[@"version"] isEqual:@2]) &&
          [value[@"before"] isKindOfClass:NSDictionary.class] &&
          [value[@"after"] isKindOfClass:NSDictionary.class] &&
          [value[@"targetLogin"] isKindOfClass:NSNumber.class]);
    return value;
}
NSArray* ownedPreferenceKeys(NSDictionary* record) {
    if ([record[@"owned"] isKindOfClass:NSArray.class])
        return record[@"owned"];
    NSMutableArray* keys = [NSMutableArray array];
    for (NSString* key in record[@"after"])
        if (![record[@"after"][key] isEqual:record[@"before"][key]])
            [keys addObject:key];
    return keys;
}
// Merge only the keys introduced by migration. Window state and other writes
// from the live editor are independent; even conflicts on owned keys never
// justify overwriting a user's later choice.
bool mergeAccountPreferences(IdentityAccountOperations& op, NSDictionary* record, bool rollback) {
    NSString* domain = @LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN;
    NSMutableDictionary* current = [[op.defaults persistentDomainForName:domain] mutableCopy]
                                       ?: [NSMutableDictionary dictionary];
    for (NSString* key in ownedPreferenceKeys(record)) {
        id before = record[@"before"][key], after = record[@"after"][key], value = current[key];
        const bool original = value == before || [value isEqual:before];
        const bool copied = value == after || [value isEqual:after];
        if (!original && !copied) {
            continue; // A later target edit wins during prepare and rollback.
        }
        id desired = rollback ? before : after;
        if (desired)
            current[key] = desired;
        else
            [current removeObjectForKey:key];
    }
    if (rollback && ![record[@"targetPresent"] isEqual:@YES] && !current.count)
        [op.defaults removePersistentDomainForName:domain];
    else
        [op.defaults setPersistentDomain:current forName:domain];
    check([op.defaults synchronize]);
    return true;
}
} // namespace

NSDictionary* identityAccountAction(NSString* action, IdentityAccountOperations& op) {
    if ([action hasSuffix:@"-defaults"]) {
        check(op.preferencesOnly);
        action = [action substringToIndex:action.length - 9];
    }
    check([@[ @"prepare", @"rollback", @"commit" ] containsObject:action]);
    NSString* domain = @LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN;
    NSString* marker = @"LoopZIdentityPreferencesCopiedV1";
    if ([action isEqual:@"prepare"]) {
        if (!std::filesystem::exists(std::filesystem::symlink_status(op.snapshot))) {
            const int legacyStatus = op.loginStatus(true);
            check(legacyStatus >= 0 && legacyStatus <= 3);
            NSDictionary* existing = [op.defaults persistentDomainForName:domain];
            NSDictionary* before = existing ?: @{};
            NSMutableDictionary* after = [before mutableCopy];
            NSMutableArray* owned = [NSMutableArray array];
            if (![before[marker] isEqual:@YES]) {
                NSDictionary* legacy =
                    [op.defaults persistentDomainForName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE]
                        ?: @{};
                NSDictionary* mapped = identityMappedSettings(legacy);
                for (NSString* key in mapped)
                    if (!after[key]) {
                        after[key] = mapped[key];
                        [owned addObject:key];
                    }
                after[marker] = @YES;
                [owned addObject:marker];
            }
            saveAccount(
                op.snapshot, @{
                    @"version" : @2,
                    @"owned" : owned,
                    @"before" : before,
                    @"after" : after,
                    @"targetPresent" : @(existing != nil),
                    @"targetLogin" : @(op.loginStatus(false)),
                    @"legacyLogin" : @(legacyStatus)
                });
        }
        NSDictionary* record = accountSnapshot(op.snapshot);
        if ([record[@"legacyLogin"] intValue] == 2 && op.loginStatus(true) != 2) {
            const int observed = op.loginStatus(true);
            check(observed == 0 || observed == 1);
            NSMutableDictionary* approved = [record mutableCopy];
            approved[@"legacyLogin"] = @(observed);
            saveAccount(op.snapshot, approved);
            record = approved;
        }
        if (!mergeAccountPreferences(op, record, false))
            return identityPending(@"account-settings-conflict");
        if (op.preferencesOnly)
            return @{@"ok" : @YES};
        if (!op.legacyLoginKnown())
            return identityPending(@"legacy-login-choice-required");
        if ([record[@"legacyLogin"] intValue] == 3)
            return identityPending(@"legacy-login-status-unavailable");
        if ([record[@"legacyLogin"] intValue] == 2)
            return identityPending(@"login-item-approval-required");
        if ([record[@"legacyLogin"] intValue] == 1 && op.loginStatus(false) != 1)
            op.loginChange(false, true);
        const int status = op.loginStatus(false);
        if (status == 2)
            return identityPending(@"login-item-approval-required");
        check([record[@"legacyLogin"] intValue] != 1 || status == 1);
        return @{@"ok" : @YES};
    }
    if (!std::filesystem::exists(std::filesystem::symlink_status(op.snapshot)))
        return @{@"ok" : @YES};
    NSDictionary* record = accountSnapshot(op.snapshot);
    if ([action isEqual:@"rollback"]) {
        const bool merged = mergeAccountPreferences(op, record, true);
        if (!op.preferencesOnly && [record[@"targetLogin"] intValue] != 1 &&
            [record[@"targetLogin"] intValue] != 2 &&
            (op.loginStatus(false) == 1 || op.loginStatus(false) == 2))
            op.loginChange(false, false);
        check(op.preferencesOnly || [record[@"targetLogin"] intValue] == 1 ||
              [record[@"targetLogin"] intValue] == 2 ||
              (op.loginStatus(false) != 1 && op.loginStatus(false) != 2));
        if (!merged)
            return identityPending(@"account-settings-conflict");
    } else if ([action isEqual:@"commit"]) {
        // Never remove the old item until its replacement is observed enabled.
        if (!op.preferencesOnly && [record[@"legacyLogin"] intValue] == 1) {
            if (op.loginStatus(false) != 1)
                return identityPending(@"login-item-approval-required", false);
            op.loginChange(true, false);
            if (op.loginStatus(true) == 1 || op.loginStatus(true) == 2)
                return identityPending(@"legacy-login-retirement-pending", false);
        }
    } else
        throw std::runtime_error("Invalid account identity migration action.");
    std::filesystem::remove(op.snapshot);
    return @{@"ok" : @YES};
}

NSDictionary* productionIdentityAccountAction(NSString* action) {
    check(kMigrateIdentity && targetIdentityBuild && getuid() != 0);
    if (![action hasSuffix:@"-defaults"])
        return identityPending(@"btm-migration-preflight-required");
    const auto directory =
        std::filesystem::path(NSHomeDirectory().UTF8String) / "Library/Application Support/LoopZ";
    // Preferences exist independently of a Session job. This unprivileged
    // process creates only its own support directory when none existed.
    std::filesystem::create_directories(directory);
    struct stat info{};
    check(!lstat(directory.c_str(), &info) && S_ISDIR(info.st_mode) && info.st_uid == getuid() &&
          !(info.st_mode & 0022));
    IdentityAccountOperations operations{NSUserDefaults.standardUserDefaults,
                                         directory / "identity-defaults-rollback.plist",
                                         [](bool) {
                                             return 3;
                                         },
                                         [](bool, bool) {
                                             throw std::runtime_error(
                                                 "BTM requires the stable installed-app contract.");
                                         },
                                         [] {
                                             return false;
                                         },
                                         true};
    return identityAccountAction(action, operations);
}
} // namespace loopz::macos
