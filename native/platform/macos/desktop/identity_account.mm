#include "identity_account.hpp"
#include "identity_migration.hpp"
#include "engine_migration.hpp"
#import <ServiceManagement/ServiceManagement.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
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

namespace loopz::macos {
namespace {
// XPC observation runs synchronously on the caller after exchange. Do not try
// locking a non-recursive mutex already owned by this thread.
thread_local const IdentityEditorMigration* observingMigration = nullptr;
struct MigrationObservationScope {
    const IdentityEditorMigration* previous;
    explicit MigrationObservationScope(const IdentityEditorMigration* current)
        : previous(observingMigration) {
        observingMigration = current;
    }
    ~MigrationObservationScope() {
        observingMigration = previous;
    }
};
NSDictionary* editorError(NSString* code, NSString* field = @"request") {
    return @{
        @"ok" : @NO,
        @"code" : code,
        @"field" : field,
        @"detail" : @"The identity update request could not be completed."
    };
}
bool editorBoolean(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}
NSDictionary* editorAudioResult(NSDictionary* value) {
    if (![value[@"restartRequired"] isEqual:@YES] || [value[@"code"] isEqual:@"audio-not-ready"])
        return value;
    NSMutableDictionary* normalized = [value mutableCopy];
    normalized[@"originalCode"] = value[@"code"] ?: @"";
    normalized[@"code"] = @"audio-not-ready";
    return normalized;
}
bool editorUncertainReply(NSDictionary* result) {
    if (!result || [result[@"ok"] isEqual:@YES] || [result[@"code"] isEqual:@"audio-not-ready"] ||
        [result[@"rollbackCompleted"] isEqual:@YES] ||
        [result[@"activationRequired"] isEqual:@YES] ||
        [result[@"audioReloadRequired"] isEqual:@YES])
        return false;
    return ![@[
        @"audio-update-rolled-back", @"legacy-reload-required", @"identity-recovered",
        @"other-account-active", @"consent-required", @"consent-reprompt-expected",
        @"account-finish-required", @"login-item-approval-required",
        @"engine-location-recovery-required", @"legacy-component-untrusted",
        @"legacy-reload-state-changed", @"engine-unavailable"
    ] containsObject:result[@"code"] ?: @""];
}
void checkLegacyRetirement(id value) {
    check([value isKindOfClass:NSDictionary.class] && [value count] <= 2);
    for (id key in value) {
        check([@[ @"login", @"setup" ] containsObject:key]);
        NSDictionary* item = value[key];
        check([item isKindOfClass:NSDictionary.class] && editorBoolean(item[@"ok"]) &&
              editorBoolean(item[@"attempted"]) && editorBoolean(item[@"legacyItemsRemain"]) &&
              [item[@"outcome"] isKindOfClass:NSString.class]);
        for (NSString* status in @[ @"before", @"after" ])
            check([item[status] isKindOfClass:NSNumber.class] && [item[status] intValue] >= -1 &&
                  [item[status] intValue] <= 3);
        if (item[@"attemptCount"])
            check([item[@"attemptCount"] isKindOfClass:NSNumber.class] &&
                  [item[@"attemptCount"] integerValue] >= 0 &&
                  [item[@"attemptCount"] integerValue] <= 2);
        if (item[@"unregisterPending"])
            check(editorBoolean(item[@"unregisterPending"]));
        if (item[@"error"]) {
            NSDictionary* error = item[@"error"];
            check([error isKindOfClass:NSDictionary.class] &&
                  [error[@"domain"] isKindOfClass:NSString.class] &&
                  [error[@"domain"] length] <= 128 &&
                  [error[@"code"] isKindOfClass:NSNumber.class] &&
                  [error[@"description"] isKindOfClass:NSString.class] &&
                  [error[@"description"] length] <= 1024);
        }
    }
    NSData* bytes = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    check(bytes && bytes.length <= 8192);
}
bool editorKind(id value) {
    return [@[ @"microphone", @"application-capture" ] containsObject:value ?: NSNull.null];
}
NSString* observedLogin(int status) {
    return status == 1   ? @"enabled"
           : status == 2 ? @"requires-approval"
           : status == 0 ? @"not-registered"
                         : @"unavailable";
}
NSMutableDictionary* editorPending(const std::filesystem::path& path) {
    NSDictionary* value = checkedAccountEngineJob(path, 32 * 1024 * 1024);
    if (!value)
        return nil;
    struct stat info{};
    check(!lstat(path.c_str(), &info) && info.st_uid == getuid() && !(info.st_mode & 0077));
    check([value[@"version"] isEqual:@1] && [value[@"uid"] isEqual:@(getuid())] &&
          [@[ @"on", @"off" ] containsObject:value[@"loginChoice"] ?: NSNull.null] &&
          [value[@"targetBefore"] isKindOfClass:NSNumber.class] &&
          CFGetTypeID((__bridge CFTypeRef)value[@"targetBefore"]) != CFBooleanGetTypeID() &&
          [value[@"targetBefore"] intValue] >= 0 && [value[@"targetBefore"] intValue] <= 3 &&
          editorBoolean(value[@"registeredTarget"]) && [@[
              @"prepared", @"account-pending", @"requesting", @"committed",
              @"committed-pending-proof", @"rollback"
          ] containsObject:value[@"phase"] ?: NSNull.null]);
    check(editorBoolean(value[@"accountFinish"]));
    if (value[@"requiredConsent"]) {
        check([value[@"requiredConsent"] isKindOfClass:NSArray.class]);
        for (id kind in value[@"requiredConsent"])
            check(editorKind(kind));
    }
    for (NSString* field in @[ @"consent", @"consentWaived" ]) {
        if (!value[field])
            continue;
        check([value[field] isKindOfClass:NSDictionary.class]);
        for (id kind in value[field]) {
            check(editorKind(kind));
            id item = value[field][kind];
            check([field isEqual:@"consentWaived"] ? editorBoolean(item) : [@[
                @"authorized", @"denied", @"not-determined", @"restricted", @"unverified",
                @"timed-out"
            ] containsObject:item]);
        }
    }
    if (value[@"legacyLoginKnown"])
        check(editorBoolean(value[@"legacyLoginKnown"]));
    if (value[@"interrupted"])
        check(editorBoolean(value[@"interrupted"]));
    if (value[@"audioRestoreRequired"])
        check(editorBoolean(value[@"audioRestoreRequired"]));
    if (value[@"restoreCheckRequired"])
        check(editorBoolean(value[@"restoreCheckRequired"]));
    if (value[@"restorationAttempts"])
        check([value[@"restorationAttempts"] isKindOfClass:NSNumber.class] &&
              [value[@"restorationAttempts"] integerValue] >= 0 &&
              [value[@"restorationAttempts"] integerValue] <= 1000000);
    if (value[@"restartBootSession"])
        check([value[@"restartBootSession"] isKindOfClass:NSString.class] &&
              [value[@"restartBootSession"] length] <= 128);
    if (value[@"legacyItemsRemain"])
        check(editorBoolean(value[@"legacyItemsRemain"]));
    if (value[@"legacyNoticeDelivered"])
        check(editorBoolean(value[@"legacyNoticeDelivered"]));
    if (value[@"retirementId"])
        check([value[@"retirementId"] isKindOfClass:NSString.class] &&
              [value[@"retirementId"] length] > 0 && [value[@"retirementId"] length] <= 128);
    if (value[@"legacyRetirement"]) {
        checkLegacyRetirement(value[@"legacyRetirement"]);
    }
    if (value[@"activationIntent"]) {
        NSDictionary* intent = value[@"activationIntent"];
        if (intent[@"dispatched"])
            check(editorBoolean(intent[@"dispatched"]));
        check([intent isKindOfClass:NSDictionary.class] &&
              [intent[@"attemptCount"] isKindOfClass:NSNumber.class] &&
              [intent[@"attemptCount"] integerValue] >= 1 &&
              [intent[@"attemptCount"] integerValue] <= 2);
    }
    if (value[@"failedAttempt"]) {
        NSDictionary* attempt = value[@"failedAttempt"];
        check([attempt isKindOfClass:NSDictionary.class] && [attempt[@"version"] isEqual:@1] &&
              [attempt[@"cause"] isKindOfClass:NSString.class] &&
              [attempt[@"cause"] length] <= 2048 &&
              [attempt[@"lastStep"] isKindOfClass:NSString.class] &&
              [attempt[@"lastStep"] length] <= 160 &&
              [attempt[@"attemptCount"] isKindOfClass:NSNumber.class] &&
              [attempt[@"attemptCount"] integerValue] >= 1 &&
              [attempt[@"attemptCount"] integerValue] <= 2 &&
              [attempt[@"failedAt"] isKindOfClass:NSNumber.class]);
    }
    NSMutableDictionary* decoded = [value mutableCopy];
    for (NSString* field in @[ @"committedResult", @"lastResult" ]) {
        id result = value[field];
        if (!result)
            continue;
        if ([result isKindOfClass:NSData.class]) {
            check([result length] <= 65536);
            result = [NSJSONSerialization JSONObjectWithData:result options:0 error:nil];
        }
        check([result isKindOfClass:NSDictionary.class] &&
              [NSJSONSerialization isValidJSONObject:result]);
        check(!result[@"code"] || [result[@"code"] isKindOfClass:NSString.class]);
        decoded[field] = result;
    }
    return decoded;
}
} // namespace
NSDictionary* validateIdentityEditorRequest(NSDictionary* request) {
    if (![request isKindOfClass:NSDictionary.class])
        return editorError(@"invalid-identity-request");
    NSString* action = request[@"action"];
    if (![@[
            @"prepare", @"continue", @"recover", @"ask", @"waive", @"cancel", @"status",
            @"login-choice"
        ] containsObject:action ?: NSNull.null])
        return editorError(@"invalid-identity-request", @"action");
    NSArray* allowed =
        [action isEqual:@"prepare"] ? @[ @"action", @"loginChoice", @"accountFinish" ]
        : ([action isEqual:@"continue"] || [action isEqual:@"recover"])
            ? @[ @"action", @"allowActivation", @"retryFailedAttempt" ]
        : [action isEqual:@"ask"] || [action isEqual:@"waive"] ? @[ @"action", @"kind" ]
        : [action isEqual:@"login-choice"]                     ? @[ @"action", @"loginChoice" ]
        : [action isEqual:@"status"]                           ? @[ @"action", @"checkHelper" ]
                                                               : @[ @"action" ];
    for (id key in request)
        if (![allowed containsObject:key])
            return editorError(@"invalid-identity-request");
    if (([action isEqual:@"prepare"] || [action isEqual:@"login-choice"]) &&
        ![@[ @"on", @"off" ] containsObject:request[@"loginChoice"] ?: NSNull.null])
        return editorError(@"invalid-identity-request", @"loginChoice");
    if (([action isEqual:@"ask"] || [action isEqual:@"waive"]) && !editorKind(request[@"kind"]))
        return editorError(@"invalid-identity-request", @"kind");
    for (NSString* key in
         @[ @"accountFinish", @"allowActivation", @"retryFailedAttempt", @"checkHelper" ])
        if (request[key] && !editorBoolean(request[key]))
            return editorError(@"invalid-identity-request", key);
    return nil;
}
NSArray* identityEditorRequiredConsent(NSDictionary* snapshot) {
    check([snapshot isKindOfClass:NSDictionary.class]);
    NSDictionary* runtime = snapshot[@"runtime"];
    check(!runtime || [runtime isKindOfClass:NSDictionary.class]);
    check(!runtime[@"permissions"] || [runtime[@"permissions"] isKindOfClass:NSDictionary.class]);
    bool microphone = [snapshot[@"runtime"][@"permissions"][@"microphone"] isEqual:@"authorized"];
    NSDictionary* document = snapshot[@"document"];
    check(!document || [document isKindOfClass:NSDictionary.class]);
    check(!document[@"devices"] || [document[@"devices"] isKindOfClass:NSArray.class]);
    for (id device in document[@"devices"]) {
        check([device isKindOfClass:NSDictionary.class] &&
              (!device[@"bindings"] || [device[@"bindings"] isKindOfClass:NSArray.class]));
        for (id binding in device[@"bindings"])
            check([binding isKindOfClass:NSDictionary.class]);
    }
    for (NSDictionary* device in document[@"devices"])
        for (NSDictionary* binding in device[@"bindings"])
            microphone = microphone || [binding[@"kind"] isEqual:@"input-device"];
    NSMutableArray* result = [NSMutableArray array];
    if (microphone)
        [result addObject:@"microphone"];
    if (applicationCaptureDocument(document))
        [result addObject:@"application-capture"];
    return result;
}
bool identityEditorMachineVerified(NSDictionary* result) {
    return [result[@"identityMachineMigrated"] isEqual:@YES] &&
           [result[@"targetIdentityVerified"] isEqual:@YES];
}
bool identityEditorAccountCommitted(NSDictionary* result, bool accountFinish) {
    return [result[@"ok"] isEqual:@YES] &&
           ([result[accountFinish ? @"accountDataMigrated" : @"identityMigrated"] isEqual:@YES] ||
            (accountFinish && [result[@"identityMigrated"] isEqual:@YES])) &&
           ![result[@"identityMigrationPending"] isEqual:@YES] &&
           ![result[@"activationRequired"] isEqual:@YES];
}
IdentityEditorMigration::IdentityEditorMigration(IdentityEditorOperations operations)
    : op_(std::move(operations)) {
    NSMutableArray* steps = [NSMutableArray array];
    for (NSString* identifier in @[
             @"setup-helper", @"pending-account", @"target-login", @"consent", @"helper-migration",
             @"retire-legacy", @"rollback"
         ])
        [steps addObject:@{@"id" : identifier, @"status" : @"pending"}];
    model_ = [@{
        @"version" : @1,
        @"steps" : steps,
        @"requiredConsent" : @[],
        @"consent" : @{},
        @"consentWaived" : @{},
        @"loginChoice" : @"on",
        @"legacyLoginKnown" : @NO
    } mutableCopy];
    publish(@"idle");
}
NSDictionary* IdentityEditorMigration::snapshot() {
    std::lock_guard lock(snapshotMutex_);
    if (published_[@"progress"]) {
        NSMutableDictionary* value = [published_ mutableCopy];
        NSMutableDictionary* progress = [value[@"progress"] mutableCopy];
        progress[@"elapsed"] =
            @(MAX(0, NSDate.date.timeIntervalSince1970 - [progress[@"startedAt"] doubleValue]));
        value[@"progress"] = progress;
        return value;
    }
    return published_;
}
void IdentityEditorMigration::publish(NSString* state, NSDictionary* result) {
    const bool working =
        [@[ @"preparing", @"asking-consent", @"migrating", @"retiring", @"rolling-back" ]
            containsObject:state];
    // Publication is an in-memory projection. Persistence belongs to admission,
    // reply handling and load, never to a status poll or a step repaint.
    // This is an editor completion outcome, never a helper error/checkpoint.
    if ([state isEqual:@"legacy-items-remain"] &&
        (pending_ || ![result[@"ok"] isEqual:@YES] ||
         (![result[@"accountCommitted"] isEqual:@YES] && ![result[@"sharedSetup"] isEqual:@YES]) ||
         ![result[@"legacyItemsRemain"] isEqual:@YES] || !identityEditorMachineVerified(result)))
        state = @"failed";
    NSString* previousState = model_[@"state"];
    model_[@"state"] = state;
    if (pending_)
        model_[@"pendingPhase"] = pending_[@"phase"];
    else
        [model_ removeObjectForKey:@"pendingPhase"];
    model_[@"busy"] =
        @([@[ @"preparing", @"asking-consent", @"migrating", @"retiring", @"rolling-back" ]
            containsObject:state]);
    if (pending_[@"failedAttempt"])
        model_[@"failedAttempt"] = pending_[@"failedAttempt"];
    else
        [model_ removeObjectForKey:@"failedAttempt"];
    model_[@"audioRestoreRequired"] = pending_[@"audioRestoreRequired"] ?: @NO;
    model_[@"restoreCheckRequired"] = pending_[@"restoreCheckRequired"] ?: @NO;
    model_[@"interrupted"] = pending_[@"interrupted"] ?: @NO;
    model_[@"accountFinish"] = pending_[@"accountFinish"] ?: @NO;
    for (NSString* key in @[ @"lastResult", @"committedResult" ]) {
        if (pending_[key])
            model_[key] = pending_[key];
        else
            [model_ removeObjectForKey:key];
    }
    model_[@"restorationAttempts"] = pending_[@"restorationAttempts"] ?: @0;
    model_[@"restartCheckAvailable"] =
        @([pending_[@"lastResult"][@"restartRequired"] isEqual:@YES] && restartCheckAvailable());
    model_[@"outcomeUnknown"] =
        @([pending_[@"phase"] isEqual:@"requesting"] && !working &&
          ![@[ @"consent-required", @"awaiting-choices" ] containsObject:state] &&
          (!pending_[@"lastResult"] || editorUncertainReply(pending_[@"lastResult"])));
    if ([model_[@"outcomeUnknown"] isEqual:@YES] &&
        ![@[ @"consent-required", @"awaiting-choices" ] containsObject:state]) {
        state = @"outcome-unknown";
        model_[@"state"] = state;
    }
    model_[@"actionPolicy"] = actionPolicy(state);
    if ([model_[@"busy"] isEqual:@YES]) {
        NSString* phase = [state isEqual:@"migrating"] ? (progressPhase_ ?: @"updating") : state;
        // Accept the helper's optional future marker; older helpers need no change.
        if ([result[@"maintenancePhase"] isEqual:@"audio-restarting"] ||
            [result[@"progress"] isEqual:@"audio-restarting"] ||
            ([result[@"progress"] isKindOfClass:NSDictionary.class] &&
             [result[@"progress"][@"phase"] isEqual:@"audio-restarting"]))
            phase = @"audio-restarting";
        model_[@"progress"] = @{
            @"state" : state,
            @"phase" : phase,
            @"elapsed" : @0,
            @"startedAt" : [previousState isEqual:state] && model_[@"progress"]
                ? model_[@"progress"][@"startedAt"]
                : @(NSDate.date.timeIntervalSince1970)
        };
    } else
        [model_ removeObjectForKey:@"progress"];
    if (result)
        model_[@"result"] = result;
    else
        [model_ removeObjectForKey:@"result"];
    // Deep copy: the polling thread never observes mutable arrays/dictionaries.
    NSData* bytes = [NSJSONSerialization dataWithJSONObject:model_ options:0 error:nil];
    std::lock_guard lock(snapshotMutex_);
    published_ = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
}
void IdentityEditorMigration::step(NSUInteger index, NSString* status) {
    NSMutableArray* steps = [model_[@"steps"] mutableCopy];
    steps[index] = @{@"id" : steps[index][@"id"], @"status" : status};
    model_[@"steps"] = steps;
    publish(model_[@"state"], model_[@"result"]);
}
void IdentityEditorMigration::save() {
    NSMutableDictionary* durable = [pending_ mutableCopy];
    // Helper replies are JSON and may contain null, which is not a plist type.
    for (NSString* field in @[ @"committedResult", @"lastResult" ]) {
        if (!pending_[field])
            continue;
        NSData* bytes = [NSJSONSerialization dataWithJSONObject:pending_[field]
                                                        options:0
                                                          error:nil];
        check(bytes && bytes.length <= 65536);
        durable[field] = bytes;
    }
    saveAccount(op_.pending, durable);
}
void IdentityEditorMigration::targetLogin(bool preserveChoice) {
    if ([pending_[@"loginChoice"] isEqual:@"off"]) {
        step(2, @"skipped");
        return;
    }
    int status = op_.loginStatus(false);
    if (status != 1 && status != 2) {
        // Save intent before register: a crash cannot lose ownership of E3.
        pending_[@"registeredTarget"] = @YES;
        save();
        try {
            op_.loginChange(false, true);
        } catch (const std::exception&) {
        }
        status = op_.loginStatus(false);
        if (status == 0) {
            op_.registerApp();
            try {
                op_.loginChange(false, true);
            } catch (const std::exception&) {
            }
            status = op_.loginStatus(false);
        }
    }
    model_[@"loginObserved"] = observedLogin(status);
    if (status == 1) {
        if ([@[ @"login-item-approval-required", @"login-item-unavailable" ]
                containsObject:model_[@"notice"][@"code"] ?: NSNull.null])
            [model_ removeObjectForKey:@"notice"];
        step(2, @"done");
        return;
    }
    if (status == 2) {
        step(2, @"needs-approval");
        model_[@"notice"] = @{@"code" : @"login-item-approval-required", @"blocking" : @NO};
        return; // Login approval never prevents E4 or E5.
    }
    if (!preserveChoice) {
        pending_[@"loginChoice"] = @"off";
        model_[@"loginChoice"] = @"off";
        save();
    }
    step(2, @"warning");
    model_[@"notice"] = @{@"code" : @"login-item-unavailable", @"blocking" : @NO};
}
void IdentityEditorMigration::rollback() {
    publish(@"rolling-back");
    step(6, @"running");
    pending_[@"phase"] = @"rollback";
    save();
    if ([pending_[@"registeredTarget"] isEqual:@YES] &&
        ([pending_[@"targetBefore"] intValue] == 0 || [pending_[@"targetBefore"] intValue] == 3)) {
        if (op_.loginStatus(false) != 0)
            op_.loginChange(false, false);
        check(op_.loginStatus(false) == 0 || op_.loginStatus(false) == 3);
    }
    std::filesystem::remove(op_.pending);
    pending_ = nil;
    step(6, @"done");
}
NSArray* IdentityEditorMigration::requiredConsent() {
    NSMutableArray* kinds = [op_.requiredConsent() mutableCopy];
    for (NSString* kind in pending_[@"requiredConsent"])
        if (![kinds containsObject:kind])
            [kinds addObject:kind];
    return kinds;
}
bool IdentityEditorMigration::consentSatisfied() {
    for (NSString* kind in model_[@"requiredConsent"])
        if (![model_[@"consent"][kind] isEqual:@"authorized"] &&
            ![model_[@"consentWaived"][kind] isEqual:@YES])
            return false;
    return true;
}
void IdentityEditorMigration::preparedSteps() {
    step(0, @"done");
    step(1, @"done");
    const int status = op_.loginStatus(false);
    model_[@"loginObserved"] = observedLogin(status);
    step(2, [pending_[@"loginChoice"] isEqual:@"off"] ? @"skipped"
            : status == 1                             ? @"done"
            : status == 2                             ? @"needs-approval"
                                                      : @"warning");
    step(3, consentSatisfied() ? @"done" : @"waiting");
    for (NSUInteger index = 4; index < 7; ++index)
        step(index, @"pending");
    if ([pending_[@"audioRestoreRequired"] isEqual:@YES])
        step(6, @"waiting");
    else if (pending_[@"failedAttempt"])
        step(6, @"done");
}
void IdentityEditorMigration::recordFailedAttempt(NSDictionary* result, bool recovery) {
    NSDictionary* previous = pending_[@"failedAttempt"];
    NSInteger count = [previous[@"attemptCount"] integerValue];
    if (pending_[@"activationIntent"])
        count = [pending_[@"activationIntent"][@"attemptCount"] integerValue];
    else if (!recovery || count == 0)
        count = MIN(2, count + 1);
    const bool sameAttempt =
        recovery && previous && count == [previous[@"attemptCount"] integerValue];
    NSString* cause = [result[@"cause"] isKindOfClass:NSString.class] ? result[@"cause"]
                      : sameAttempt                                   ? (previous[@"cause"] ?: @"")
                                                                      : @"";
    NSString* lastStep = [result[@"lastStep"] isKindOfClass:NSString.class] ? result[@"lastStep"]
                         : sameAttempt ? (previous[@"lastStep"] ?: @"")
                                       : @"";
    pending_[@"failedAttempt"] = @{
        @"version" : @1,
        @"cause" : [cause substringToIndex:MIN(cause.length, 2048)],
        @"lastStep" : [lastStep substringToIndex:MIN(lastStep.length, 160)],
        @"attemptCount" : @(count),
        @"failedAt" : sameAttempt ? previous[@"failedAt"] : @(NSDate.date.timeIntervalSince1970)
    };
    [pending_ removeObjectForKey:@"activationIntent"];
}
NSString* IdentityEditorMigration::bootSession() {
    if (op_.bootSession)
        return op_.bootSession();
    char value[128]{};
    size_t length = sizeof(value);
    const int result = op_.bootSessionRead
                           ? op_.bootSessionRead(value, &length)
                           : sysctlbyname("kern.bootsessionuuid", value, &length, nullptr, 0);
    return result == 0 ? @(value) : @"";
}
bool IdentityEditorMigration::normalizeInterruptedRequest() {
    NSDictionary* last = pending_[@"lastResult"];
    if ([pending_[@"phase"] isEqual:@"requesting"] && [last[@"rollbackCompleted"] isEqual:@YES] &&
        ![pending_[@"audioRestoreRequired"] isEqual:@YES] &&
        ![last[@"activationRequired"] isEqual:@YES] &&
        ![last[@"audioReloadRequired"] isEqual:@YES] &&
        ![last[@"code"] isEqual:@"legacy-reload-required"]) {
        pending_[@"phase"] = @"prepared";
        save();
    }
    if ([pending_[@"phase"] isEqual:@"account-pending"] &&
        ![pending_[@"accountFinish"] isEqual:@YES]) {
        pending_[@"accountFinish"] = @YES;
        save();
    }
    if (([pending_[@"phase"] isEqual:@"prepared"] ||
         [pending_[@"phase"] isEqual:@"account-pending"]) &&
        editorUncertainReply(pending_[@"lastResult"])) {
        pending_[@"phase"] = @"requesting";
        save();
        return true;
    }
    if (![pending_[@"phase"] isEqual:@"requesting"] ||
        [pending_[@"audioRestoreRequired"] isEqual:@YES] ||
        ![pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"])
        return false;
    pending_[@"phase"] = @"prepared";
    pending_[@"interrupted"] = @YES;
    [pending_ removeObjectForKey:@"activationIntent"];
    save(); // The old audio outcome already charged its slot; this no-reload retry did not.
    return true;
}
NSDictionary* IdentityEditorMigration::checkOutcome() {
    NSMutableDictionary* before = [model_ mutableCopy];
    NSMutableDictionary* recordBefore = [pending_ mutableCopy];
    try {
        // This is the only explicit unknown-outcome check. Automatic status polls
        // never contact the helper, register an item, repair, migrate or reload.
        model_[@"recoveryCheckedIdle"] = @NO;
        progressPhase_ = @"checking-update";
        publish(@"migrating"); // Own the potentially long read-only IPC until it settles.
        NSDictionary* proof = nil;
        try {
            proof = op_.helper(@{@"version" : @1, @"action" : @"identity-status"});
        } catch (const std::exception& error) {
            if (op_.log)
                op_.log(error.what());
            proof = editorError(@"helper-unavailable");
        }
        model_[@"recoveryCheckedIdle"] = @([proof[@"ok"] isEqual:@YES]);
        if ([proof[@"ok"] isEqual:@YES]) {
            acceptMachineProof(proof);
            if (pending_ && finalAccountResult(pending_[@"committedResult"])) {
                pending_[@"phase"] = @"committed";
                save();
                publish(@"committed-pending-proof", proof);
            } else if (pending_ && identityEditorMachineVerified(proof)) {
                pending_[@"accountFinish"] = @YES;
                pending_[@"phase"] = @"account-pending";
                save();
                publish(@"account-finish-required", proof);
            } else
                publish(pending_ ? @"outcome-unknown" : @"idle", proof);
        } else {
            if (pending_) {
                NSMutableDictionary* observed =
                    [proof mutableCopy] ?: [editorError(@"helper-unavailable") mutableCopy];
                if ([pending_[@"lastResult"][@"audioDefaultsPreserved"] isEqual:@NO] &&
                    !observed[@"audioDefaultsPreserved"])
                    observed[@"audioDefaultsPreserved"] = @NO;
                pending_[@"lastResult"] = observed;
                pending_[@"phase"] = @"requesting";
                save();
            }
            publish(@"outcome-unknown", proof ?: editorError(@"helper-unavailable"));
        }
        return snapshot();
    } catch (...) {
        // A read-only check must relinquish its busy projection even if saving
        // its observation fails. Keep the last published, durable view.
        model_ = before;
        pending_ = recordBefore;
        publish(before[@"state"], before[@"result"]);
        throw;
    }
}
NSDictionary* IdentityEditorMigration::actionPolicy(NSString* state) {
    const bool busy =
        [@[ @"preparing", @"asking-consent", @"migrating", @"retiring", @"rolling-back" ]
            containsObject:state];
    NSString* phase = pending_[@"phase"];
    const bool prepared = [phase isEqual:@"prepared"];
    const bool account = [phase isEqual:@"account-pending"];
    const bool committed =
        [phase isEqual:@"committed"] || [phase isEqual:@"committed-pending-proof"];
    const bool debt = [pending_[@"audioRestoreRequired"] isEqual:@YES];
    const bool restart = [pending_[@"lastResult"][@"restartRequired"] isEqual:@YES];
    const bool checkRestart = restart && restartCheckAvailable();
    const bool capped = [pending_[@"failedAttempt"][@"attemptCount"] integerValue] >= 2;
    const bool consent = prepared || account ||
                         ([phase isEqual:@"requesting"] &&
                          [@[ @"consent-required", @"awaiting-choices" ] containsObject:state]);
    return @{
        @"prepare" : @(!busy && !restart && (!pending_ || prepared)),
        @"continue" : @(!busy && (!restart || checkRestart) &&
                        (!pending_ || committed || account ||
                         ((prepared || debt) && (!capped || debt || checkRestart ||
                                                 [pending_[@"accountFinish"] isEqual:@YES])))),
        @"recover" : @(!busy && (!restart || checkRestart) && (!pending_ || !prepared || debt) &&
                       (![model_[@"outcomeUnknown"] isEqual:@YES] ||
                        [model_[@"recoveryCheckedIdle"] isEqual:@YES])),
        @"cancel" : @(!busy && !restart && prepared && !debt),
        @"ask" : @(!busy && !restart && consent),
        @"waive" : @(!busy && !restart && consent),
        @"login-choice" : @(!busy && !restart && (consent || committed))
    };
}
void IdentityEditorMigration::acceptMachineProof(NSDictionary* proof) {
    if (!pending_ || !identityEditorMachineVerified(proof))
        return;
    if (pending_[@"failedAttempt"] || [pending_[@"audioRestoreRequired"] isEqual:@YES] ||
        [pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"])
        [pending_ removeObjectForKey:@"lastResult"];
    for (NSString* key in @[
             @"failedAttempt", @"activationIntent", @"audioRestoreRequired", @"restartBootSession",
             @"restorationAttempts", @"restoreCheckRequired"
         ])
        [pending_ removeObjectForKey:key];
    save();
}
bool IdentityEditorMigration::restartCheckAvailable() {
    return !restartCheckUsed_ &&
           (![pending_[@"restartBootSession"] length] || !bootSession().length);
}
void IdentityEditorMigration::refreshRestartStop() {
    if (![pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"])
        return;
    NSString* previous = pending_[@"restartBootSession"];
    NSString* current = bootSession();
    if (!previous.length || !current.length || [previous isEqual:current])
        return;
    for (NSString* key in
         @[ @"failedAttempt", @"activationIntent", @"restartBootSession", @"lastResult" ])
        [pending_ removeObjectForKey:key];
    pending_[@"phase"] = @"prepared";
    if ([pending_[@"audioRestoreRequired"] isEqual:@YES])
        pending_[@"restoreCheckRequired"] = @YES;
    model_[@"result"] = @{};
    save(); // Restoration debt is retained until a successful helper response.
}
void IdentityEditorMigration::audioNotReady(NSDictionary* result, bool recovery) {
    // Restoration reasserts the previous version and has its own diagnostics.
    // Only migration attempts consume the migration retry budget.
    if (!recovery) {
        if (!pending_[@"activationIntent"])
            pending_[@"activationIntent"] = @{
                @"attemptCount" :
                    @(MIN(2, [pending_[@"failedAttempt"][@"attemptCount"] integerValue] + 1))
            };
        recordFailedAttempt(result, false);
    } else {
        [pending_ removeObjectForKey:@"activationIntent"];
    }
    pending_[@"audioRestoreRequired"] =
        @([pending_[@"audioRestoreRequired"] isEqual:@YES] || recovery);
    pending_[@"lastResult"] = result;
    pending_[@"phase"] =
        [pending_[@"audioRestoreRequired"] isEqual:@YES] ? @"requesting" : @"prepared";
    pending_[@"restartBootSession"] = bootSession();
    save();
    step(4, @"waiting");
    step(6, [pending_[@"audioRestoreRequired"] isEqual:@YES] ? @"waiting" : @"pending");
    publish(@"audio-not-ready", result);
}
bool IdentityEditorMigration::loadPending(bool quarantine) {
    try {
        pending_ = editorPending(op_.pending);
    } catch (const std::exception& error) {
        if (!quarantine)
            throw;
        // Rename the directory entry, never open/follow an invalid symlink,
        // FIFO or hard link. Preserve it for diagnosis; a new E2 can proceed.
        const auto aside = op_.pending.string() + ".invalid-" + NSUUID.UUID.UUIDString.UTF8String;
        std::filesystem::rename(op_.pending, aside);
        pending_ = nil;
        model_[@"notice"] = @{
            @"code" : @"identity-account-pending-quarantined",
            @"blocking" : @NO,
            @"path" : @(aside.c_str()),
            @"detail" : @(error.what())
        };
        model_[@"pendingFileNotice"] = model_[@"notice"];
    }
    if (pending_) {
        model_[@"loginChoice"] = pending_[@"loginChoice"];
        model_[@"consent"] = pending_[@"consent"] ?: @{};
        model_[@"consentWaived"] = pending_[@"consentWaived"] ?: @{};
        model_[@"legacyLoginKnown"] = pending_[@"legacyLoginKnown"] ?: @NO;
        model_[@"legacyLoginObserved"] = pending_[@"legacyLoginObserved"] ?: @"unavailable";
        if (pending_[@"legacyRetirement"])
            model_[@"legacyRetirement"] = pending_[@"legacyRetirement"];
        if (pending_[@"legacyItemsRemain"])
            model_[@"legacyItemsRemain"] = pending_[@"legacyItemsRemain"];
        normalizeInterruptedRequest();
    }
    return pending_ != nil;
}
bool IdentityEditorMigration::finalAccountResult(NSDictionary* result) {
    return pending_ &&
           identityEditorAccountCommitted(result, [pending_[@"accountFinish"] isEqual:@YES]);
}
std::filesystem::path IdentityEditorMigration::retirementPath() const {
    return op_.pending.parent_path() / "identity-account-retirement.plist";
}
void IdentityEditorMigration::loadRetirementReceipt() {
    if (retirementReceiptChecked_)
        return;
    retirementReceiptChecked_ = true;
    try {
        NSDictionary* value = checkedAccountEngineJob(retirementPath(), 65536);
        if (!value)
            return;
        struct stat info{};
        check(!lstat(retirementPath().c_str(), &info) && info.st_uid == getuid() &&
              !(info.st_mode & 0077));
        check([value[@"version"] isEqual:@1] && [value[@"uid"] isEqual:@(getuid())] &&
              ([value[@"accountCommitted"] isEqual:@YES] ||
               ([value[@"accountCommitted"] isEqual:@NO] &&
                [value[@"scope"] isEqual:@"shared-setup"])) &&
              [value[@"retirementId"] isKindOfClass:NSString.class] &&
              [value[@"retirementId"] length] > 0 && editorBoolean(value[@"noticeDelivered"]) &&
              [value[@"retirementId"] length] <= 128 &&
              editorBoolean(value[@"legacyItemsRemain"]) &&
              [value[@"legacyRetirement"] isKindOfClass:NSDictionary.class]);
        checkLegacyRetirement(value[@"legacyRetirement"]);
        retirementReceipt_ = value;
        if (!pending_) {
            model_[@"legacyRetirement"] = value[@"legacyRetirement"];
            model_[@"legacyItemsRemain"] = value[@"legacyItemsRemain"];
        }
    } catch (const std::exception& error) {
        // A diagnostic receipt never substitutes for authenticated machine proof.
        // An invalid receipt cannot authorize cleanup or block ordinary launch.
        model_[@"legacyRetirementReceiptError"] = @(error.what());
    }
}
NSDictionary* IdentityEditorMigration::legacyOutcome(bool setup, bool observeOnly) {
    NSString* key = setup ? @"setup" : @"login";
    if (legacyChecked_[setup ? 1 : 0] && model_[@"legacyRetirement"][key])
        return model_[@"legacyRetirement"][key];
    NSDictionary* previous =
        pending_[@"legacyRetirement"][key] ?: retirementReceipt_[@"legacyRetirement"][key];
    const bool refusedBefore = [previous[@"ok"] isEqual:@YES] &&
                               [previous[@"legacyItemsRemain"] isEqual:@YES] &&
                               [previous[@"outcome"] isEqual:@"legacy-items-remain"];
    const bool exhaustedIntent = [previous[@"unregisterPending"] isEqual:@YES] &&
                                 [previous[@"attemptCount"] integerValue] >= 2;
    // A known refusal is final for that item even if target approval or a real
    // failure on the other item still retains E2. Relaunch only rechecks status.
    observeOnly = observeOnly || refusedBefore || exhaustedIntent;
    NSDictionary* result = nil;
    int before = -1, after = -1;
    bool attempted = false;
    bool intentSaved = false;
    NSInteger reservedCount = [previous[@"attemptCount"] integerValue];
    try {
        if (op_.retireLegacyWithIntent) {
            result = op_.retireLegacyWithIntent(setup, observeOnly, [&](int status) {
                before = after = status;
                const NSInteger candidate = MIN(2, [previous[@"attemptCount"] integerValue] + 1);
                saveLegacyDiagnostic(
                    key, @{
                        @"before" : @(status),
                        @"after" : @(status),
                        @"attempted" : @YES,
                        @"ok" : @NO,
                        @"legacyItemsRemain" : @NO,
                        @"outcome" : @"unregister-pending",
                        @"attemptCount" : @(candidate),
                        @"unregisterPending" : @YES
                    });
                reservedCount = candidate;
                intentSaved = attempted = true;
                publish(model_[@"state"], model_[@"result"]);
                op_.checkpoint(setup ? @"legacy-setup-unregister-intent"
                                     : @"legacy-login-unregister-intent");
            });
        } else if (op_.retireLegacy)
            result = op_.retireLegacy(setup, observeOnly);
        else {
            // Compatibility for hermetic E1-E7 fixtures using the original seam.
            if (!setup)
                before = op_.loginStatus(true);
            attempted = !observeOnly && (setup || (before != 0 && before != 3));
            if (attempted) {
                if (setup)
                    op_.retireHelper();
                else
                    op_.loginChange(true, false);
            }
            if (!setup)
                after = op_.loginStatus(true);
            const bool ok = setup || after == 0 || after == 3 || observeOnly;
            result = @{
                @"before" : @(before),
                @"after" : @(after),
                @"attempted" : @(attempted),
                @"ok" : @(ok),
                @"legacyItemsRemain" : @NO,
                @"outcome" : observeOnly ? @"observed"
                : ok                     ? @"retired"
                                         : @"failed"
            };
        }
        check([result isKindOfClass:NSDictionary.class] && editorBoolean(result[@"ok"]) &&
              editorBoolean(result[@"legacyItemsRemain"]) &&
              [NSJSONSerialization isValidJSONObject:result]);
        NSData* bounded = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        check(bounded && bounded.length <= 4096);
        checkLegacyRetirement(@{key : result});
        NSMutableDictionary* counted = [result mutableCopy];
        const NSInteger count = intentSaved
                                    ? reservedCount
                                    : MIN(2, [previous[@"attemptCount"] integerValue] +
                                                 ([result[@"attempted"] isEqual:@YES] ? 1 : 0));
        counted[@"attemptCount"] = @(count);
        counted[@"unregisterPending"] = @NO;
        if (![result[@"ok"] isEqual:@YES] && count >= 2 &&
            ([result[@"after"] intValue] == 1 || [result[@"after"] intValue] == 2)) {
            // Only legacy removal is bounded. Target/helper failures never enter here.
            counted[@"ok"] = @YES;
            counted[@"legacyItemsRemain"] = @YES;
            counted[@"outcome"] = @"legacy-items-remain";
        }
        result = counted;
        if (exhaustedIntent && [result[@"legacyItemsRemain"] isEqual:@YES]) {
            counted[@"outcome"] = @"legacy-items-remain";
            result = counted;
        }
        if (refusedBefore && [result[@"ok"] isEqual:@YES]) {
            NSMutableDictionary* history = [previous mutableCopy];
            history[@"lastObservedStatus"] = result[@"after"];
            history[@"legacyItemsRemain"] = result[@"legacyItemsRemain"];
            history[@"outcome"] =
                [result[@"legacyItemsRemain"] isEqual:@YES] ? @"legacy-items-remain" : @"retired";
            result = history;
        }
    } catch (const std::exception& error) {
        NSString* detail = @(error.what());
        result = @{
            @"before" : @(before),
            @"after" : @(after),
            @"attempted" : @(attempted),
            @"ok" : @NO,
            @"legacyItemsRemain" : @NO,
            @"outcome" : @"failed",
            @"attemptCount" : @(reservedCount),
            @"unregisterPending" : @(intentSaved),
            @"error" : @{
                @"domain" : @"LoopZ",
                @"code" : @0,
                @"description" : [detail substringToIndex:MIN(detail.length, 1024)]
            }
        };
    }
    try {
        saveLegacyDiagnostic(key, result);
    } catch (const std::exception& error) {
        // Diagnostic persistence cannot create a retirement failure on an
        // already clean account. A pending transaction still needs durability.
        if (pending_)
            throw;
        model_[@"legacyRetirementReceiptError"] = @(error.what());
    }
    legacyChecked_[setup ? 1 : 0] = [result[@"ok"] isEqual:@YES];
    publish(model_[@"state"], model_[@"result"]);
    return result;
}
void IdentityEditorMigration::saveLegacyDiagnostic(NSString* key, NSDictionary* result) {
    NSMutableDictionary* diagnostic =
        [model_[@"legacyRetirement"] mutableCopy] ?: [NSMutableDictionary dictionary];
    diagnostic[key] = result;
    model_[@"legacyRetirement"] = diagnostic;
    model_[@"legacyItemsRemain"] = @([diagnostic[@"login"][@"legacyItemsRemain"] isEqual:@YES] ||
                                     [diagnostic[@"setup"][@"legacyItemsRemain"] isEqual:@YES]);
    if (pending_) {
        pending_[@"legacyRetirement"] = diagnostic;
        pending_[@"legacyItemsRemain"] = model_[@"legacyItemsRemain"];
        save();
    } else if ([key isEqual:@"setup"] && ![retirementReceipt_[@"accountCommitted"] isEqual:@YES] &&
               ([result[@"attempted"] isEqual:@YES] || ![result[@"ok"] isEqual:@YES] ||
                [result[@"legacyItemsRemain"] isEqual:@YES])) {
        // Machine-only launch cleanup must remember refusals too. This receipt
        // does not claim that this account has completed an account transaction.
        retirementReceipt_ = @{
            @"version" : @1,
            @"uid" : @(getuid()),
            @"scope" : @"shared-setup",
            @"accountCommitted" : @NO,
            @"retirementId" : retirementReceipt_[@"retirementId"] ?: NSUUID.UUID.UUIDString,
            @"noticeDelivered" : retirementReceipt_[@"noticeDelivered"] ?: @NO,
            @"legacyItemsRemain" : model_[@"legacyItemsRemain"],
            @"legacyRetirement" : diagnostic
        };
        const auto directory = op_.pending.parent_path();
        check(mkdir(directory.c_str(), 0700) == 0 || errno == EEXIST);
        const int fd = open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        struct stat info{};
        const bool safe =
            fd >= 0 && !(op_.directoryStat ? op_.directoryStat(fd, &info) : fstat(fd, &info)) &&
            S_ISDIR(info.st_mode) && info.st_uid == getuid() && !(info.st_mode & 0022);
        if (fd >= 0)
            close(fd);
        check(safe);
        saveAccount(retirementPath(), retirementReceipt_);
    }
}
void IdentityEditorMigration::observeCompletedRetirement() {
    // Receipt completion is final. A launch observes each item at most once;
    // it never retries an unregister or re-announces the already delivered note.
    NSMutableDictionary* diagnostic = [retirementReceipt_[@"legacyRetirement"] mutableCopy];
    for (bool setup : {false, true}) {
        NSString* key = setup ? @"setup" : @"login";
        NSDictionary* current = legacyOutcome(setup, true);
        NSMutableDictionary* item =
            [diagnostic[key] mutableCopy] ?: [NSMutableDictionary dictionary];
        item[@"lastObservedStatus"] = current[@"lastObservedStatus"] ?: current[@"after"] ?: @-1;
        diagnostic[key] = item;
    }
    model_[@"legacyRetirement"] = diagnostic;
    NSMutableDictionary* receipt = [retirementReceipt_ mutableCopy];
    receipt[@"legacyRetirement"] = diagnostic;
    receipt[@"legacyItemsRemain"] = model_[@"legacyItemsRemain"];
    try {
        saveAccount(retirementPath(), receipt);
    } catch (const std::exception& error) {
        model_[@"legacyRetirementReceiptError"] = @(error.what());
    }
    retirementReceipt_ = receipt;
}
void IdentityEditorMigration::retireHelper(NSDictionary* proof) {
    check(identityEditorMachineVerified(proof));
    // Shared retirement does not imply this account has finished and must
    // never consume E2 or unregister this account's legacy Login Item.
    NSDictionary* result =
        legacyOutcome(true, [retirementReceipt_[@"accountCommitted"] isEqual:@YES] && !pending_);
    if (![result[@"ok"] isEqual:@YES])
        throw std::runtime_error("Legacy Setup item retirement could not be confirmed; see "
                                 "legacyRetirement diagnostics.");
}
bool IdentityEditorMigration::announceSharedRetirement(NSDictionary* proof) {
    if (pending_ || ![retirementReceipt_[@"scope"] isEqual:@"shared-setup"] ||
        ![retirementReceipt_[@"legacyItemsRemain"] isEqual:@YES] ||
        [retirementReceipt_[@"noticeDelivered"] isEqual:@YES])
        return false;
    NSMutableDictionary* delivered = [retirementReceipt_ mutableCopy];
    delivered[@"noticeDelivered"] = @YES;
    try {
        saveAccount(retirementPath(), delivered);
    } catch (const std::exception& error) {
        model_[@"legacyRetirementReceiptError"] = @(error.what());
        return false;
    }
    retirementReceipt_ = delivered;
    NSMutableDictionary* result = [proof mutableCopy];
    result[@"ok"] = @YES;
    result[@"sharedSetup"] = @YES;
    result[@"legacyItemsRemain"] = @YES;
    publish(@"legacy-items-remain", result);
    return true;
}
void IdentityEditorMigration::retire(NSDictionary* proof, bool readOnlyResume) {
    check([proof[@"ok"] isEqual:@YES] && identityEditorMachineVerified(proof) &&
          finalAccountResult(pending_[@"committedResult"]));
    if (!pending_[@"retirementId"]) {
        pending_[@"retirementId"] = NSUUID.UUID.UUIDString;
        save();
    }
    publish(@"retiring", proof);
    step(5, @"running");
    if ([pending_[@"loginChoice"] isEqual:@"on"]) {
        // E2->E3 crashes and asynchronous BTM loss must not strand login.
        // Approval is non-blocking for E5, but account retirement waits for a
        // replacement that is actually enabled, or an explicit off choice.
        if (readOnlyResume) {
            const int status = op_.loginStatus(false);
            model_[@"loginObserved"] = observedLogin(status);
            if (status != 1) {
                step(2, @"needs-approval");
                model_[@"notice"] = @{@"code" : @"login-item-approval-required", @"blocking" : @NO};
            }
        } else {
            targetLogin(true);
        }
        if (![pending_[@"loginChoice"] isEqual:@"on"] || op_.loginStatus(false) != 1) {
            // Shared Setup retirement never waits for Login Item approval.
            retireHelper(proof);
            pending_[@"postSteps"] = @[ @"retire-legacy-login" ];
            save();
            NSMutableDictionary* waiting = [pending_[@"committedResult"] mutableCopy];
            waiting[@"code"] = [model_[@"notice"][@"code"] isEqual:@"login-item-unavailable"]
                                   ? @"target-login-unavailable"
                                   : @"login-item-approval-required";
            waiting[@"ok"] = @NO;
            waiting[@"blocking"] = @NO;
            waiting[@"accountCommitted"] = @YES;
            publish([waiting[@"code"] isEqual:@"target-login-unavailable"] ? @"retirement-pending"
                                                                           : waiting[@"code"],
                    waiting);
            return;
        }
    } else {
        if (op_.loginStatus(false) != 0 && op_.loginStatus(false) != 3)
            op_.loginChange(false, false);
        check(op_.loginStatus(false) == 0 || op_.loginStatus(false) == 3);
        step(2, @"skipped");
    }
    // Diagnose both independently. A refused old Login Item must not hide the
    // Setup item's status/error from the same hardware run (or vice versa).
    loadRetirementReceipt();
    const bool alreadyCompleted =
        [retirementReceipt_[@"retirementId"] isEqual:pending_[@"retirementId"]];
    if (alreadyCompleted)
        observeCompletedRetirement();
    NSDictionary* login = legacyOutcome(false, alreadyCompleted);
    pending_[@"postSteps"] = @[ @"retire-legacy-setup" ];
    save();
    NSDictionary* setup = legacyOutcome(true, alreadyCompleted);
    if (![login[@"ok"] isEqual:@YES] || ![setup[@"ok"] isEqual:@YES])
        throw std::runtime_error(
            "Legacy item retirement could not be confirmed; see legacyRetirement diagnostics.");
    pending_[@"postSteps"] = @[];
    save();
    NSMutableDictionary* completed = [pending_[@"committedResult"] mutableCopy];
    completed[@"identityMachineMigrated"] = proof[@"identityMachineMigrated"];
    completed[@"targetIdentityVerified"] = proof[@"targetIdentityVerified"];
    completed[@"loginChoice"] = pending_[@"loginChoice"];
    const bool remains = [model_[@"legacyItemsRemain"] isEqual:@YES];
    const bool noticeDelivered = [pending_[@"legacyNoticeDelivered"] isEqual:@YES];
    completed[@"legacyItemsRemain"] = @(remains);
    completed[@"legacyRetirement"] = model_[@"legacyRetirement"] ?: @{};
    completed[@"accountCommitted"] = @YES;
    completed[@"ok"] = @YES;
    completed[@"blocking"] = @NO;
    if (remains && !alreadyCompleted && !noticeDelivered)
        completed[@"code"] = @"legacy-items-remain";
    retirementReceipt_ = @{
        @"version" : @1,
        @"uid" : @(getuid()),
        @"accountCommitted" : @YES,
        @"retirementId" : pending_[@"retirementId"],
        @"legacyItemsRemain" : @(remains),
        @"legacyRetirement" : completed[@"legacyRetirement"],
        @"noticeDelivered" : @(remains || alreadyCompleted || noticeDelivered)
    };
    // Save completion before consuming E2. Both healthy completion and the
    // legacy-only note clear the account record; genuine failures never do.
    saveAccount(retirementPath(), retirementReceipt_);
    op_.checkpoint(@"E6-retirement-recorded");
    std::filesystem::remove(op_.pending);
    pending_ = nil;
    step(5, @"done");
    publish(remains && !alreadyCompleted && !noticeDelivered ? @"legacy-items-remain" : @"complete",
            completed);
}
void IdentityEditorMigration::observeResult(NSDictionary* proof) {
    if (observingMigration == this || launchRetrying_.load() ||
        !identityEditorMachineVerified(proof))
        return;
    std::unique_lock lock(operationMutex_, std::try_to_lock);
    if (!lock.owns_lock() || launchRetrying_.load() || !op_.installed())
        return;
    MigrationObservationScope observation(this);
    try {
        loadPending();
        if (!pending_)
            loadRetirementReceipt();
        acceptMachineProof(proof);
        if (pending_ && finalAccountResult(pending_[@"committedResult"])) {
            pending_[@"phase"] = @"committed";
            save();
            retire(proof, true);
        } else {
            retireHelper(proof);
            if (pending_) {
                pending_[@"accountFinish"] = @YES;
                pending_[@"phase"] = @"account-pending";
                save();
                model_[@"requiredConsent"] = requiredConsent();
                publish(@"account-finish-required", proof);
            } else if (!announceSharedRetirement(proof))
                publish(model_[@"state"], model_[@"result"]);
        }
    } catch (const std::exception& error) {
        publish(
            @"retirement-pending", @{
                @"ok" : @NO,
                @"code" : @"legacy-helper-retirement-pending",
                @"detail" : @(error.what()),
                @"blocking" : @NO
            });
    }
}
NSDictionary* IdentityEditorMigration::launchRetry() {
    if (observingMigration == this)
        return editorError(@"busy");
    std::unique_lock lock(operationMutex_, std::try_to_lock);
    if (!lock.owns_lock())
        return editorError(@"busy");
    if (!op_.installed())
        return editorError(@"wrong-location");
    if (launchRetrying_.exchange(true))
        return editorError(@"busy");
    struct RetryGuard {
        std::atomic<bool>& active;
        ~RetryGuard() {
            active.store(false);
        }
    } retryGuard{launchRetrying_};
    MigrationObservationScope observation(this);
    bool machineVerified = false;
    try {
        loadPending();
        if (!pending_)
            loadRetirementReceipt();
        if (pending_ &&
            [@[ @"prepared", @"requesting", @"account-pending" ] containsObject:pending_[@"phase"]])
            model_[@"requiredConsent"] = requiredConsent();
        if (pending_)
            publish(@"preparing");
        else {
            model_[@"launchRetrying"] = @YES;
            publish(@"idle");
        }
        if (pending_ && [pending_[@"phase"] isEqual:@"rollback"]) {
            rollback();
            publish(@"cancelled");
            return snapshot();
        }
        NSDictionary* proof = nil;
        lock.unlock();
        try {
            proof = op_.helper(@{@"version" : @1, @"action" : @"identity-status"});
        } catch (...) {
            lock.lock();
            throw;
        }
        lock.lock();
        [model_ removeObjectForKey:@"launchRetrying"];
        machineVerified = identityEditorMachineVerified(proof);
        if (machineVerified) {
            acceptMachineProof(proof);
            if (pending_ && finalAccountResult(pending_[@"committedResult"])) {
                pending_[@"phase"] = @"committed";
                save();
                retire(proof, true);
            } else {
                if (!pending_ && [retirementReceipt_[@"accountCommitted"] isEqual:@YES])
                    observeCompletedRetirement();
                else
                    retireHelper(proof);
                if (pending_) {
                    pending_[@"accountFinish"] = @YES;
                    pending_[@"phase"] = @"account-pending";
                    save();
                    model_[@"requiredConsent"] = requiredConsent();
                    NSDictionary* finalState = pending_[@"lastResult"] ?: proof;
                    NSString* code = finalState[@"code"];
                    // The helper went quiet before the quit and finished the machine
                    // meanwhile. That is an interrupted update: the user lands on
                    // Recover, never on a generic failure.
                    const bool uncertain = [@[
                        @"maintenance-timeout", @"maintenance-interrupted", @"helper-unavailable"
                    ] containsObject:code ?: NSNull.null];
                    publish(uncertain ? @"recovery-required" : (code ?: @"account-finish-required"),
                            finalState);
                } else if (!announceSharedRetirement(proof))
                    publish(@"idle", proof);
            }
        } else if (pending_) {
            if ([pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"]) {
                refreshRestartStop();
                if ([pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"]) {
                    model_[@"requiredConsent"] = requiredConsent();
                    preparedSteps();
                    step(4, @"waiting");
                    step(6, [pending_[@"audioRestoreRequired"] isEqual:@YES] ? @"waiting"
                                                                             : @"pending");
                    publish(@"audio-not-ready", pending_[@"lastResult"]);
                    return snapshot();
                }
            }
            if ([pending_[@"phase"] isEqual:@"prepared"]) {
                model_[@"requiredConsent"] = requiredConsent();
                model_[@"loginObserved"] = observedLogin(op_.loginStatus(false));
                preparedSteps();
                publish([pending_[@"restoreCheckRequired"] isEqual:@YES] ? @"restore-check-required"
                        : pending_[@"failedAttempt"]                     ? @"update-rolled-back"
                                                                         : @"awaiting-choices",
                        pending_[@"lastResult"]);
            } else {
                const bool committedProof = [@[ @"committed", @"committed-pending-proof" ]
                    containsObject:pending_[@"phase"]];
                publish(committedProof ? @"committed-pending-proof"
                        : [pending_[@"phase"] isEqual:@"account-pending"]
                            ? @"account-finish-required"
                        : pending_[@"failedAttempt"] ? @"legacy-reload-required"
                        : [pending_[@"phase"] isEqual:@"committed-pending-proof"]
                            ? @"committed-pending-proof"
                            : @"recovery-required",
                        committedProof               ? proof
                        : pending_[@"failedAttempt"] ? pending_[@"lastResult"]
                                                     : proof);
            }
        } else
            publish(@"idle", proof);
    } catch (const std::exception& error) {
        [model_ removeObjectForKey:@"launchRetrying"];
        if (!pending_ && !machineVerified) {
            publish(@"idle");
            return snapshot();
        }
        publish(
            machineVerified ? @"retirement-pending" : @"recovery-required", @{
                @"ok" : @NO,
                @"code" : machineVerified ? @"legacy-helper-retirement-pending"
                                          : @"identity-account-pending-invalid",
                @"detail" : @(error.what()),
                @"blocking" : @(!machineVerified)
            });
    }
    return snapshot();
}
void IdentityEditorMigration::cancelConsent() {
    consentRunning_.store(false);
}
#if defined(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
NSDictionary* IdentityEditorMigration::diagnosticResume() {
    std::lock_guard lock(operationMutex_);
    if (!op_.installed())
        return editorError(@"wrong-location");
    try {
        if (loadPending(false)) {
            model_[@"requiredConsent"] = requiredConsent();
            model_[@"loginObserved"] = observedLogin(op_.loginStatus(false));
            const bool choosing = [pending_[@"phase"] isEqual:@"prepared"] ||
                                  [pending_[@"phase"] isEqual:@"account-pending"];
            publish(choosing ? @"awaiting-choices" : @"recovery-required", pending_[@"lastResult"]);
        }
        return snapshot();
    } catch (const std::exception& error) {
        return @{@"ok" : @NO, @"code" : @"identity-editor-failed", @"detail" : @(error.what())};
    }
}
#endif
NSDictionary* IdentityEditorMigration::perform(NSDictionary* request) {
    if (NSDictionary* invalid = validateIdentityEditorRequest(request))
        return invalid;
    if (observingMigration == this)
        return [request[@"action"] isEqual:@"status"] ? snapshot() : editorError(@"busy");
    if (launchRetrying_.load() && ![request[@"action"] isEqual:@"status"])
        return editorError(@"busy");
    if ([request[@"action"] isEqual:@"status"]) {
        try {
            if (launchRetrying_.load())
                return snapshot();
            std::unique_lock refresh(operationMutex_, std::try_to_lock);
            if ([request[@"checkHelper"] isEqual:@YES] && refresh.owns_lock())
                return checkOutcome();
            if (refresh.owns_lock() && !launchRetrying_.load() && !pending_ &&
                !retirementReceiptChecked_ && op_.installed()) {
                // Diagnostic status also exposes the last durable retirement without
                // invoking launch retry, a helper, an unregister or a receipt write.
                loadRetirementReceipt();
                publish(model_[@"state"], model_[@"result"]);
            }
            if (refresh.owns_lock() && !launchRetrying_.load() && !pending_ &&
                !retirementReceipt_ && [model_[@"state"] isEqual:@"idle"] && op_.installed()) {
                const int legacy = op_.loginStatus(true);
                NSString* observed = observedLogin(legacy);
                NSNumber* known = @(legacy == 1 || legacy == 2);
                if (![model_[@"legacyLoginObserved"] isEqual:observed] ||
                    ![model_[@"legacyLoginKnown"] isEqual:known]) {
                    model_[@"legacyLoginObserved"] = observed;
                    model_[@"legacyLoginKnown"] = known;
                    publish(model_[@"state"], model_[@"result"]);
                }
            }
            if (refresh.owns_lock() && !launchRetrying_.load() && pending_ &&
                [pending_[@"loginChoice"] isEqual:@"on"] && op_.installed()) {
                const int status = op_.loginStatus(false);
                NSString* observed = observedLogin(status);
                if (![model_[@"loginObserved"] isEqual:observed]) {
                    model_[@"loginObserved"] = observed;
                    if (status == 1) {
                        if ([model_[@"notice"][@"code"] isEqual:@"login-item-approval-required"])
                            [model_ removeObjectForKey:@"notice"];
                        step(2, @"done");
                    }
                    publish(model_[@"state"], model_[@"result"]);
                }
            }
            return snapshot();
        } catch (const std::exception& error) {
            if (op_.log)
                op_.log(std::string("Identity status could not refresh: ") + error.what());
            return snapshot();
        }
    }
    std::unique_lock lock(operationMutex_, std::try_to_lock);
    if (!lock.owns_lock()) {
        if ([request[@"action"] isEqual:@"cancel"] &&
            [snapshot()[@"state"] isEqual:@"asking-consent"]) {
            cancelConsent();
            return snapshot();
        }
        return editorError(@"busy");
    }
    if (launchRetrying_.load())
        return editorError(@"busy");
    if (!op_.installed())
        return editorError(@"wrong-location");
    MigrationObservationScope observation(this);
    try {
        return run(request);
    } catch (const std::exception& error) {
        try {
            normalizeInterruptedRequest();
        } catch (const std::exception& saved) {
            if (op_.log)
                op_.log(saved.what());
        }
        const bool committed = pending_ && finalAccountResult(pending_[@"committedResult"]);
        publish(
            committed                                 ? @"retirement-pending"
            : [pending_[@"interrupted"] isEqual:@YES] ? @"audio-not-ready"
                                                      : @"failed",
            @{@"ok" : @NO,
              @"code" : @"identity-editor-failed",
              @"detail" : @(error.what())});
        return snapshot();
    }
}
NSDictionary* IdentityEditorMigration::run(NSDictionary* request) {
    NSString* action = request[@"action"];
    normalizeInterruptedRequest();
    refreshRestartStop();
    if ([action isEqual:@"prepare"]) {
        if (!pending_)
            loadPending();
        refreshRestartStop();
        if (pending_) {
            if ([pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"]) {
                publish(@"audio-not-ready", pending_[@"lastResult"]);
                return snapshot();
            }
            if ([pending_[@"phase"] isEqual:@"prepared"]) {
                pending_[@"loginChoice"] = request[@"loginChoice"];
                model_[@"loginChoice"] = request[@"loginChoice"];
                save();
                model_[@"requiredConsent"] = requiredConsent();
                targetLogin();
                preparedSteps();
                model_[@"choicesKept"] = @YES;
                publish(pending_[@"failedAttempt"] ? @"update-rolled-back" : @"awaiting-choices");
            } else {
                publish(@"recovery-required", editorError(@"identity-account-pending"));
            }
            return snapshot();
        }
        NSMutableArray* freshSteps = [NSMutableArray array];
        loadRetirementReceipt();
        NSDictionary* sharedReceipt =
            [retirementReceipt_[@"scope"] isEqual:@"shared-setup"] ? retirementReceipt_ : nil;
        legacyChecked_[0] = legacyChecked_[1] = false;
        retirementReceipt_ = nil;
        retirementReceiptChecked_ = false;
        [model_ removeObjectForKey:@"legacyRetirement"];
        [model_ removeObjectForKey:@"legacyItemsRemain"];
        for (NSDictionary* row in model_[@"steps"])
            [freshSteps addObject:@{@"id" : row[@"id"], @"status" : @"pending"}];
        model_[@"steps"] = freshSteps;
        if (!model_[@"pendingFileNotice"])
            [model_ removeObjectForKey:@"notice"];
        [model_ removeObjectForKey:@"lastConsentResult"];
        [model_ removeObjectForKey:@"choicesKept"];
        model_[@"loginChoice"] = request[@"loginChoice"];
        publish(@"preparing");
        step(0, @"running");
        NSDictionary* registration = op_.registerHelper();
        if (![registration[@"ok"] isEqual:@YES]) {
            step(0, @"blocked");
            publish(registration[@"code"] ?: @"failed", registration);
            return snapshot();
        }
        step(0, @"done");
        step(1, @"running");
        const int before = op_.loginStatus(false);
        const int legacy = op_.loginStatus(true);
        check(before >= 0 && before <= 3);
        pending_ = [@{
            @"version" : @1,
            @"uid" : @(getuid()),
            @"targetBefore" : @(before),
            @"registeredTarget" : @NO,
            @"loginChoice" : request[@"loginChoice"],
            @"phase" : @"prepared",
            @"accountFinish" : request[@"accountFinish"] ?: @NO,
            @"legacyLoginKnown" : @(legacy == 1 || legacy == 2),
            @"legacyLoginObserved" : observedLogin(legacy),
            @"postSteps" : @[ @"retire-legacy-login", @"retire-legacy-setup" ]
        } mutableCopy];
        // Shared cleanup may precede this account's first admission. Carry its
        // refusal history without treating it as account-commit authority.
        if (sharedReceipt) {
            pending_[@"legacyRetirement"] = sharedReceipt[@"legacyRetirement"];
            pending_[@"legacyItemsRemain"] = sharedReceipt[@"legacyItemsRemain"];
            pending_[@"legacyNoticeDelivered"] = sharedReceipt[@"noticeDelivered"];
            model_[@"legacyRetirement"] = sharedReceipt[@"legacyRetirement"];
            model_[@"legacyItemsRemain"] = sharedReceipt[@"legacyItemsRemain"];
        }
        save();
        op_.checkpoint(@"E2");
        step(1, @"done");
        model_[@"loginChoice"] = pending_[@"loginChoice"];
        model_[@"legacyLoginObserved"] = observedLogin(legacy);
        // T2 has not established that notRegistered is an authoritative old choice.
        model_[@"legacyLoginKnown"] = @(legacy == 1 || legacy == 2);
        model_[@"requiredConsent"] = requiredConsent();
        model_[@"consent"] = @{};
        model_[@"consentWaived"] = @{};
        targetLogin();
        op_.checkpoint(@"E3");
        step(3, [model_[@"requiredConsent"] count] ? @"waiting" : @"done");
        publish(@"awaiting-choices");
        return snapshot();
    }
    if (!pending_) {
        loadPending();
        refreshRestartStop();
        if (!pending_) {
            if ([action isEqual:@"cancel"]) {
                publish(@"cancelled");
                return snapshot();
            }
            if ([action isEqual:@"recover"]) {
                publish(@"rolling-back");
                NSDictionary* result = editorAudioResult(op_.helper(@{
                    @"version" : @1,
                    @"action" : @"repair",
                    @"allowActivation" : request[@"allowActivation"] ?: @NO
                }));
                if (!result)
                    result = editorError(@"helper-unavailable");
                if ([result[@"code"] isEqual:@"audio-not-ready"] && ![result[@"ok"] isEqual:@YES]) {
                    pending_ = [@{
                        @"version" : @1,
                        @"uid" : @(getuid()),
                        @"targetBefore" : @(op_.loginStatus(false)),
                        @"registeredTarget" : @NO,
                        @"loginChoice" : model_[@"loginChoice"],
                        @"phase" : @"requesting",
                        @"accountFinish" : @NO,
                        @"legacyLoginKnown" :
                            @(op_.loginStatus(true) == 1 || op_.loginStatus(true) == 2)
                    } mutableCopy];
                    audioNotReady(result, true);
                    return snapshot();
                }
                if ([result[@"rollbackCompleted"] isEqual:@YES] && ![result[@"ok"] isEqual:@YES] &&
                    ([result[@"activationRequired"] isEqual:@YES] ||
                     [result[@"audioReloadRequired"] isEqual:@YES] ||
                     [result[@"activationOccurred"] isEqual:@YES] ||
                     [result[@"driverPromoted"] isEqual:@YES] ||
                     [result[@"code"] isEqual:@"audio-update-rolled-back"] ||
                     ([request[@"allowActivation"] isEqual:@YES] &&
                      ![result[@"code"] isEqual:@"identity-recovered"]))) {
                    // Root recovery can discover an activated attempt even when this
                    // account has no E2 file. Keep its stop/cause in our owned record.
                    const int before = op_.loginStatus(false);
                    const int legacy = op_.loginStatus(true);
                    const bool reload = [result[@"activationRequired"] isEqual:@YES] ||
                                        [result[@"audioReloadRequired"] isEqual:@YES];
                    pending_ = [@{
                        @"version" : @1,
                        @"uid" : @(getuid()),
                        @"targetBefore" : @(before),
                        @"registeredTarget" : @NO,
                        @"loginChoice" : model_[@"loginChoice"],
                        @"phase" : reload ? @"requesting" : @"prepared",
                        @"audioRestoreRequired" : @(reload),
                        @"accountFinish" : @NO,
                        @"legacyLoginKnown" : @(legacy == 1 || legacy == 2),
                        @"legacyLoginObserved" : observedLogin(legacy),
                        @"lastResult" : result
                    } mutableCopy];
                    recordFailedAttempt(result, true);
                    save();
                    step(6, @"done");
                    publish(reload ? @"legacy-reload-required" : @"update-rolled-back", result);
                    return snapshot();
                }
                if (editorUncertainReply(result)) {
                    pending_ = [@{
                        @"version" : @1,
                        @"uid" : @(getuid()),
                        @"targetBefore" : @(op_.loginStatus(false)),
                        @"registeredTarget" : @NO,
                        @"loginChoice" : model_[@"loginChoice"],
                        @"accountFinish" : @NO,
                        @"legacyLoginKnown" : @NO,
                        @"phase" : @"requesting",
                        @"audioRestoreRequired" : @YES,
                        @"lastResult" : result
                    } mutableCopy];
                    save();
                    publish(@"outcome-unknown", result);
                    return snapshot();
                }
                publish([result[@"ok"] isEqual:@YES] ? @"identity-restored"
                                                     : (result[@"code"] ?: @"failed"),
                        result);
                return snapshot();
            }
            return editorError(@"identity-not-prepared");
        }
        model_[@"requiredConsent"] = requiredConsent();
        model_[@"loginChoice"] = pending_[@"loginChoice"];
    }
    const bool restartStop = [pending_[@"lastResult"][@"restartRequired"] isEqual:@YES];
    const bool confirmedRestartCheck =
        restartStop && restartCheckAvailable() &&
        ([action isEqual:@"recover"] || [action isEqual:@"continue"]) &&
        [request[@"retryFailedAttempt"] isEqual:@YES] &&
        ![request[@"allowActivation"] isEqual:@YES];
    if (restartStop && !confirmedRestartCheck) {
        publish(@"audio-not-ready", pending_[@"lastResult"]);
        return snapshot();
    }
    if ([action isEqual:@"cancel"]) {
        if (![pending_[@"phase"] isEqual:@"prepared"] ||
            [pending_[@"audioRestoreRequired"] isEqual:@YES])
            return editorError(@"recovery-required");
        rollback();
        publish(@"cancelled");
        return snapshot();
    }
    // Recovery of an interrupted update (phase "requesting") can newly require a
    // consent kind. Its consent screen is published as "consent-required"; the user
    // must be able to answer it. Answers are saved in the pending record and the
    // next action is "recover", which preserves the interrupted transaction (the
    // phase is never changed to "prepared" here).
    const bool recoveryConsent = [pending_[@"phase"] isEqual:@"requesting"] &&
                                 ([model_[@"state"] isEqual:@"consent-required"] ||
                                  [model_[@"state"] isEqual:@"awaiting-choices"]);
    if ([action isEqual:@"login-choice"]) {
        if (![pending_[@"phase"] isEqual:@"prepared"] && !recoveryConsent &&
            ![pending_[@"phase"] isEqual:@"account-pending"] &&
            ![pending_[@"phase"] isEqual:@"committed"] &&
            ![pending_[@"phase"] isEqual:@"committed-pending-proof"])
            return editorError(@"recovery-required");
        pending_[@"loginChoice"] = request[@"loginChoice"];
        save();
        model_[@"loginChoice"] = request[@"loginChoice"];
        const bool choosing = [pending_[@"phase"] isEqual:@"prepared"] ||
                              [pending_[@"phase"] isEqual:@"account-pending"] || recoveryConsent;
        if (choosing)
            targetLogin();
        publish(choosing ? @"awaiting-choices" : @"retirement-pending");
        return snapshot();
    }
    if ([action isEqual:@"ask"] || [action isEqual:@"waive"]) {
        NSString* kind = request[@"kind"];
        if ((![pending_[@"phase"] isEqual:@"prepared"] &&
             ![pending_[@"phase"] isEqual:@"account-pending"] && !recoveryConsent) ||
            ![model_[@"requiredConsent"] containsObject:kind])
            return editorError(@"invalid-identity-transition", @"kind");
        if ([action isEqual:@"waive"]) {
            NSMutableDictionary* waived = [model_[@"consentWaived"] mutableCopy];
            waived[kind] = @YES;
            model_[@"consentWaived"] = waived;
        } else {
            consentRunning_.store(true);
            publish(@"asking-consent");
            step(3, @"running");
            NSDictionary* answer = op_.askConsent(kind, consentRunning_);
            if (!consentRunning_.load())
                answer = @{
                    @"kind" : kind,
                    @"status" : @"cancelled",
                    @"detail" : @"The consent request was cancelled."
                };
            NSString* status = answer[@"status"];
            if (![@[
                    @"authorized", @"denied", @"not-determined", @"restricted", @"unverified",
                    @"timeout", @"cancelled", @"engine-unavailable"
                ] containsObject:status ?: NSNull.null])
                status = @"unverified";
            NSMutableDictionary* consent = [model_[@"consent"] mutableCopy];
            consent[kind] = [status isEqual:@"timeout"] ? @"timed-out"
                            : [@[ @"cancelled", @"engine-unavailable" ] containsObject:status]
                                ? @"unverified"
                                : status;
            model_[@"consent"] = consent;
            // The adapter may name the kind in its own spelling (application capture
            // is "applicationCapture" there); the editor contract is the canonical kind.
            NSMutableDictionary* published =
                [answer mutableCopy] ?: [NSMutableDictionary dictionary];
            published[@"kind"] = kind;
            model_[@"lastConsentResult"] = published;
            NSMutableDictionary* waived = [model_[@"consentWaived"] mutableCopy];
            if ([status isEqual:@"authorized"])
                [waived removeObjectForKey:kind];
            model_[@"consentWaived"] = waived;
        }
        pending_[@"requiredConsent"] = model_[@"requiredConsent"];
        pending_[@"consent"] = model_[@"consent"];
        pending_[@"consentWaived"] = model_[@"consentWaived"];
        save();
        step(3, consentSatisfied() ? @"done" : @"waiting");
        publish(@"awaiting-choices");
        return snapshot();
    }
    check([action isEqual:@"continue"] || [action isEqual:@"recover"]);
    if ([pending_[@"phase"] isEqual:@"committed"] ||
        [pending_[@"phase"] isEqual:@"committed-pending-proof"]) {
        publish(@"retiring");
        NSDictionary* proof = op_.helper(@{@"version" : @1, @"action" : @"identity-status"});
        if (!identityEditorMachineVerified(proof)) {
            publish(@"committed-pending-proof", proof);
            return snapshot();
        }
        acceptMachineProof(proof);
        if (!finalAccountResult(pending_[@"committedResult"])) {
            // A historical machine commit is not account-completion proof.
            pending_[@"accountFinish"] = @YES;
            pending_[@"phase"] = @"account-pending";
            NSMutableDictionary* unfinished = [pending_[@"committedResult"] mutableCopy];
            unfinished[@"identityMachineMigrated"] = proof[@"identityMachineMigrated"];
            unfinished[@"targetIdentityVerified"] = proof[@"targetIdentityVerified"];
            unfinished[@"ok"] = @NO;
            unfinished[@"code"] = @"account-finish-required";
            pending_[@"lastResult"] = unfinished;
            save();
            model_[@"requiredConsent"] = requiredConsent();
            try {
                retireHelper(proof);
            } catch (const std::exception&) {
                model_[@"notice"] =
                    @{@"code" : @"legacy-helper-retirement-pending",
                      @"blocking" : @NO};
            }
            publish(@"account-finish-required", unfinished);
            return snapshot();
        }
        pending_[@"phase"] = @"committed";
        save();
        retire(proof);
        return snapshot();
    }
    const bool recovery =
        [action isEqual:@"recover"] || [pending_[@"audioRestoreRequired"] isEqual:@YES];
    const bool restoration = [pending_[@"audioRestoreRequired"] isEqual:@YES] ||
                             (recovery && ![pending_[@"accountFinish"] isEqual:@YES]);

    // A rollback is a durable, user-owned stop. Neither prepare, polling nor an
    // ordinary Continue can authorize another activation. Recovery of reload debt
    // is separate from migration and never consumes its retry slots. The helper's
    // root-owned restart marker decides whether another actual reload is allowed.
    NSDictionary* failedAttempt = pending_[@"failedAttempt"];
    if (recovery && [pending_[@"phase"] isEqual:@"prepared"] &&
        ![pending_[@"audioRestoreRequired"] isEqual:@YES])
        return editorError(@"invalid-identity-transition", @"action");
    if (![pending_[@"phase"] isEqual:@"prepared"] &&
        ![pending_[@"phase"] isEqual:@"account-pending"] && !recovery)
        return editorError(@"recovery-required");
    if (failedAttempt && !recovery && ![pending_[@"accountFinish"] isEqual:@YES] &&
        !confirmedRestartCheck &&
        ([failedAttempt[@"attemptCount"] integerValue] >= 2 ||
         ![request[@"retryFailedAttempt"] isEqual:@YES])) {
        publish([pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"]
                    ? @"audio-not-ready"
                    : @"update-rolled-back",
                pending_[@"lastResult"]);
        return snapshot();
    }
    // A recover after E5 must still satisfy all currently required kinds.
    // Saved evidence/waivers may be reused only for kinds recomputed natively.
    if (recovery) {
        model_[@"requiredConsent"] = requiredConsent();
        model_[@"consent"] = pending_[@"consent"] ?: @{};
        model_[@"consentWaived"] = pending_[@"consentWaived"] ?: @{};
    }
    targetLogin(); // Resume E3 after an E2 crash before any E4/E5 work.
    NSMutableArray* missing = [NSMutableArray array];
    for (NSString* kind in model_[@"requiredConsent"])
        if (![model_[@"consent"][kind] isEqual:@"authorized"] &&
            ![model_[@"consentWaived"][kind] isEqual:@YES])
            [missing addObject:kind];
    if (missing.count) {
        step(3, @"waiting");
        step(4, @"pending"); // Recovery is waiting for new access, not the old timeout.
        publish(
            @"consent-required",
            @{@"ok" : @NO,
              @"code" : @"consent-required",
              @"requiredConsent" : missing});
        return snapshot();
    }
    step(3, @"done");
    NSMutableDictionary* message = [@{
        @"version" : @1,
        @"action" : restoration                     ? @"repair"
        : [pending_[@"accountFinish"] isEqual:@YES] ? @"identity-account-finish"
                                                    : @"migrate",
        @"loginChoice" : pending_[@"loginChoice"],
        @"loginObserved" : observedLogin(op_.loginStatus(false)),
        @"consent" : model_[@"consent"],
        @"consentWaived" : model_[@"consentWaived"],
        @"allowActivation" : request[@"allowActivation"] ?: @NO
    } mutableCopy];
    pending_[@"requiredConsent"] = model_[@"requiredConsent"];
    pending_[@"consent"] = model_[@"consent"];
    pending_[@"consentWaived"] = model_[@"consentWaived"];
    const bool recordingActivation =
        !recovery && ![pending_[@"accountFinish"] isEqual:@YES] &&
        ([request[@"allowActivation"] isEqual:@YES] ||
         [pending_[@"lastResult"][@"code"] isEqual:@"audio-not-ready"]);
    if (recordingActivation)
        pending_[@"activationIntent"] = @{
            @"attemptCount" :
                @(MIN(2, [pending_[@"failedAttempt"][@"attemptCount"] integerValue] + 1)),
            @"dispatched" : @NO
        };
    if (restoration) {
        pending_[@"audioRestoreRequired"] = @YES;
        pending_[@"restorationAttempts"] =
            @(MIN(1000000, [pending_[@"restorationAttempts"] integerValue] + 1));
    }
    if (confirmedRestartCheck)
        restartCheckUsed_ = true;
    pending_[@"phase"] = @"requesting";
    model_[@"recoveryCheckedIdle"] = @NO;
    save();
    op_.checkpoint(@"E5-intent");
    progressPhase_ = [request[@"allowActivation"] isEqual:@YES] ? @"audio-restarting"
                     : restoration                              ? @"restoring"
                                                                : @"updating";
    publish(@"migrating");
    step(4, @"running");
    auto entered = [&] {
        if (recordingActivation && pending_[@"activationIntent"]) {
            NSMutableDictionary* intent = [pending_[@"activationIntent"] mutableCopy];
            intent[@"dispatched"] = @YES;
            pending_[@"activationIntent"] = intent;
            save();
        }
    };
    NSDictionary* raw = nil;
    if (op_.dispatchHelper)
        raw = op_.dispatchHelper(message, entered);
    else {
        entered(); // Original injected adapters have a synchronous call boundary.
        raw = op_.helper(message);
    }
    NSDictionary* result = editorAudioResult(raw) ?: editorError(@"helper-unavailable");
    if ([pending_[@"lastResult"][@"audioDefaultsPreserved"] isEqual:@NO] &&
        !result[@"audioDefaultsPreserved"]) {
        NSMutableDictionary* uncertain = [result mutableCopy];
        uncertain[@"audioDefaultsPreserved"] = @NO;
        result = uncertain;
    }
    if (confirmedRestartCheck && ![result[@"restartRequired"] isEqual:@YES]) {
        // The helper independently admitted this no-reload check. A later reload
        // still requires its own explicit activation choice and root admission.
        for (NSString* key in @[ @"failedAttempt", @"activationIntent", @"restartBootSession" ])
            [pending_ removeObjectForKey:key];
    }
    if ([request[@"allowActivation"] isEqual:@YES] && ![result[@"ok"] isEqual:@YES] &&
        [result[@"activationRequired"] isEqual:@YES] &&
        ![result[@"rollbackCompleted"] isEqual:@YES]) {
        NSMutableDictionary* attempted =
            [result mutableCopy] ?: [editorError(@"helper-unavailable") mutableCopy];
        attempted[@"activationAttempted"] = @YES;
        // A checkpoint still asking for permission after this request already
        // granted it does not confirm an activation or rollback. Check first.
        attempted[@"originalCode"] = result[@"code"] ?: @"activation-required";
        attempted[@"code"] = @"maintenance-interrupted";
        [attempted removeObjectForKey:@"activationRequired"];
        [attempted removeObjectForKey:@"audioReloadRequired"];
        result = attempted;
    }
    op_.checkpoint(@"E5-replied");
    [pending_ removeObjectForKey:@"interrupted"];
    if ([result[@"code"] isEqual:@"audio-not-ready"] && ![result[@"ok"] isEqual:@YES]) {
        audioNotReady(result, restoration);
        return snapshot();
    }
    acceptMachineProof(result);
    const bool committed = finalAccountResult(result);
    const bool machineCommittedWithoutProof =
        !identityEditorMachineVerified(result) && [result[@"identityMigrated"] isEqual:@YES];
    if (committed || machineCommittedWithoutProof) {
        [pending_ removeObjectForKey:@"failedAttempt"];
        [pending_ removeObjectForKey:@"activationIntent"];
        pending_[@"committedResult"] = result;
        if (!committed)
            pending_[@"lastResult"] = result;
        pending_[@"phase"] =
            identityEditorMachineVerified(result) ? @"committed" : @"committed-pending-proof";
        save();
        step(4, @"done");
        op_.checkpoint(@"E5");
        if (!identityEditorMachineVerified(result)) {
            publish(@"committed-pending-proof", result);
            return snapshot();
        }
        try {
            retire(result);
        } catch (const std::exception& error) {
            publish(
                @"retirement-pending", @{
                    @"ok" : @NO,
                    @"code" : @"legacy-helper-retirement-pending",
                    @"detail" : @(error.what()),
                    @"blocking" : @NO,
                    @"migrationResult" : result
                });
        }
        return snapshot();
    }
    // No failure code is ever an instruction to resend a mutation. The UI gets
    // the exact helper fields (including waiver/account lists) as a final result.
    const bool rolledBack = [result[@"rollbackCompleted"] isEqual:@YES] ||
                            [result[@"code"] isEqual:@"audio-update-rolled-back"] ||
                            [result[@"code"] isEqual:@"legacy-reload-required"];
    const bool reloadRequired = [result[@"activationRequired"] isEqual:@YES] ||
                                [result[@"audioReloadRequired"] isEqual:@YES];
    if (reloadRequired)
        [pending_ removeObjectForKey:@"restoreCheckRequired"];
    if (reloadRequired && (recovery || rolledBack))
        pending_[@"audioRestoreRequired"] = @YES;
    const bool ok = [result[@"ok"] isEqual:@YES];
    const bool recovered = [result[@"code"] isEqual:@"identity-recovered"] || ok;
    if (recovery && recovered)
        [pending_ removeObjectForKey:@"audioRestoreRequired"];
    if (recovery && recovered)
        [pending_ removeObjectForKey:@"restoreCheckRequired"];
    // Cleanup of a pre-activation leftover can also report rollbackCompleted.
    // It is not evidence that this user attempted an activation and must not
    // consume a retry. Only a real/possible activated attempt owns that stop.
    const bool activatedRollback =
        rolledBack && ![pending_[@"activationIntent"][@"dispatched"] isEqual:@NO] &&
        (reloadRequired || [result[@"activationOccurred"] isEqual:@YES] ||
         [result[@"driverPromoted"] isEqual:@YES] ||
         [result[@"code"] isEqual:@"audio-update-rolled-back"] ||
         [result[@"code"] isEqual:@"legacy-reload-required"] ||
         (pending_[@"activationIntent"] && ![result[@"code"] isEqual:@"identity-recovered"]));
    if (activatedRollback || (recovery && ok && pending_[@"activationIntent"] &&
                              ![pending_[@"activationIntent"][@"dispatched"] isEqual:@NO])) {
        // A repeated repair reports the same failed attempt, not a new one.
        recordFailedAttempt(result, recovery);
    }
    if (rolledBack || (recovery && recovered))
        step(6, @"done");
    if (recovered && !activatedRollback)
        [pending_ removeObjectForKey:@"activationIntent"];
    const bool unknownReply = editorUncertainReply(result);
    if (!recovery && !rolledBack && !unknownReply)
        [pending_ removeObjectForKey:@"activationIntent"];
    step(4, unknownReply              ? @"waiting"
            : rolledBack || recovered ? @"pending"
            : reloadRequired          ? @"waiting"
                                      : @"blocked");
    if (unknownReply)
        step(6, @"waiting");
    if (unknownReply) {
        pending_[@"phase"] = @"requesting";
        save();
    } else if (identityEditorMachineVerified(result)) {
        pending_[@"accountFinish"] = @YES;
        pending_[@"phase"] = @"account-pending";
        save();
    } else if (reloadRequired && rolledBack) {
        pending_[@"phase"] = @"requesting";
        save();
    } else if (rolledBack) {
        pending_[@"phase"] = @"prepared";
        save();
    } else if (![result[@"code"] isEqual:@"maintenance-timeout"] &&
               ![result[@"code"] isEqual:@"maintenance-interrupted"] &&
               ![result[@"code"] isEqual:@"helper-unavailable"]) {
        pending_[@"phase"] = @"prepared";
        save();
    }
    for (NSString* field in @[ @"requiredConsent", @"requiredConsentWaivers" ]) {
        if ([result[field] isKindOfClass:NSArray.class]) {
            NSMutableArray* required = [model_[@"requiredConsent"] mutableCopy];
            for (id kind in result[field])
                if (editorKind(kind) && ![required containsObject:kind])
                    [required addObject:kind];
            model_[@"requiredConsent"] = required;
            if ([field isEqual:@"requiredConsent"] &&
                [result[@"preMigrationConsentRequired"] isEqual:@YES]) {
                NSMutableDictionary* consent = [model_[@"consent"] mutableCopy];
                for (id kind in result[field])
                    if (editorKind(kind))
                        consent[kind] = @"unverified";
                model_[@"consent"] = consent;
            }
        }
    }
    step(3, consentSatisfied() ? @"done" : @"waiting");
    if (pending_) {
        pending_[@"requiredConsent"] = model_[@"requiredConsent"];
        pending_[@"consent"] = model_[@"consent"];
        pending_[@"consentWaived"] = model_[@"consentWaived"];
        pending_[@"lastResult"] = result ?: editorError(@"helper-unavailable");
        save();
    }
    // Machine proof on a deferral authorizes shared helper retirement only.
    // Keep the account pending record, original E3 ownership and legacy login.
    if (identityEditorMachineVerified(result)) {
        try {
            retireHelper(result);
        } catch (const std::exception&) {
            model_[@"notice"] = @{@"code" : @"legacy-helper-retirement-pending", @"blocking" : @NO};
        }
    }
    // Successful repair replies intentionally have no code or commit marker.
    // Map success before the generic failure fallback (including misleading codes).
    NSString* state = ok ? @"identity-restored" : result[@"code"] ?: @"failed";
    if (reloadRequired && [result[@"activationAttempted"] isEqual:@YES] && !rolledBack)
        state = @"audio-not-ready";
    if (unknownReply) {
        state = @"outcome-unknown";
    } else if (pending_[@"failedAttempt"] && (rolledBack || recovered || reloadRequired))
        state = reloadRequired ? @"legacy-reload-required" : @"update-rolled-back";
    publish(state, result ?: editorError(@"helper-unavailable"));
    return snapshot();
}
} // namespace loopz::macos
