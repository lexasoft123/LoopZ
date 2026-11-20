#pragma once

#include "../include/loopz/macos/identity_recognition.hpp"
#import <Foundation/Foundation.h>
#include <stdexcept>

namespace loopz::macos {
// No request, environment variable or persisted preference may enable production migration.
inline constexpr bool kMigrateIdentity = LOOPZ_MIGRATE_IDENTITY;
inline constexpr bool targetIdentityBuild =
    std::string_view(LOOPZ_ID_BUNDLES_EDITOR) == LOOPZ_ID_TARGET_BUNDLES_EDITOR;
static_assert(!kMigrateIdentity || targetIdentityBuild);
inline constexpr bool legacyRepairPayloadCompatible(std::string_view engine,
                                                    std::string_view broker,
                                                    std::string_view driver) {
    return engine == LOOPZ_ID_LEGACY_ENGINE && broker == LOOPZ_ID_LEGACY_ROUTING_BROKER &&
           driver == LOOPZ_ID_LEGACY_DRIVER;
}

// Helper retirement requires a completed target transaction, including recovery.
// An ordinary repair or a successful legacy reload is not migration proof.
inline bool identityHelperRetirementAllowed(NSDictionary* result) {
    return [result[@"ok"] isEqual:@YES] && [result[@"identityMigrated"] isEqual:@YES] &&
           [result[@"targetIdentityVerified"] isEqual:@YES] &&
           ![result[@"activationRequired"] isEqual:@YES] &&
           ![result[@"identityMigrationPending"] isEqual:@YES];
}

// A preferences snapshot may outlive a failed attempt; it is not proof that
// shared audio publication is in progress and must not suppress login forever.
inline bool identityLoginSuppressed(bool rootTransactionPending, bool accountSnapshotPending) {
    (void)accountSnapshotPending;
    return rootTransactionPending;
}

// Only app-owned device-selection fields are rewritten. Application selectors,
// names, arbitrary preference strings and physical-device UIDs are preserved.
inline id identityMappedSettings(id value, NSString* key = nil, size_t depth = 0) {
    if (depth > 128)
        throw std::runtime_error("Saved identity settings are too deeply nested.");
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary* result = [NSMutableDictionary dictionary];
        for (NSString* field in value) {
            NSString* mappedKey = field;
            if ([field isEqual:@"selector"] && [value[@"kind"] isEqual:@"input-device"])
                mappedKey = @"uid";
            result[field] = identityMappedSettings(value[field], mappedKey, depth + 1);
        }
        return result;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray* result = [NSMutableArray array];
        for (id item in value)
            [result addObject:identityMappedSettings(item, key, depth + 1)];
        return result;
    }
    if ([value isKindOfClass:NSString.class] && [@[
            @"uid", @"deviceUid", @"deviceUID", @"deviceSelector", @"outputUid", @"inputUid",
            @"defaultInput", @"defaultOutput", @"defaultSystemOutput"
        ] containsObject:key ?: @""]) {
        NSString* prefix = @LOOPZ_ID_LEGACY_DEVICE_PREFIX;
        if ([value hasPrefix:prefix])
            return [@LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX
                stringByAppendingString:[value substringFromIndex:prefix.length]];
        if ([value isEqual:@LOOPZ_ID_LEGACY_AUDIO_FEASIBILITY_V1])
            return @LOOPZ_ID_TARGET_CORE_AUDIO_LEGACY_DEVICE_UID;
    }
    return value;
}
inline NSDictionary* identityPending(NSString* code, bool legacyRetained = true) {
    return @{
        @"ok" : @NO,
        @"identityMigrationPending" : @YES,
        @"identityMigrationState" : code,
        @"code" : code,
        @"detail" : [code isEqual:@"account-finish-required"]
            ? @"Finish the update for this account."
        : [code isEqual:@"other-account-active"]
            ? @"Sign out of the listed accounts or quit LoopZ there, then try again."
        : [code isEqual:@"login-item-approval-required"]
            ? @"Allow LoopZ in Login Items to start it at login."
            : @"Finish updating LoopZ to continue.",
        @"consentRepromptExpected" : @YES,
        @"savedGraphPreserved" : @YES,
        @"audioDefaultsPreserved" : @YES,
        @"legacyRetained" : @(legacyRetained)
    };
}
} // namespace loopz::macos
