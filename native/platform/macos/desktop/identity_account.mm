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
            ? @[ @"action", @"allowActivation" ]
        : [action isEqual:@"ask"] || [action isEqual:@"waive"] ? @[ @"action", @"kind" ]
        : [action isEqual:@"login-choice"]                     ? @[ @"action", @"loginChoice" ]
                                                               : @[ @"action" ];
    for (id key in request)
        if (![allowed containsObject:key])
            return editorError(@"invalid-identity-request");
    if (([action isEqual:@"prepare"] || [action isEqual:@"login-choice"]) &&
        ![@[ @"on", @"off" ] containsObject:request[@"loginChoice"] ?: NSNull.null])
        return editorError(@"invalid-identity-request", @"loginChoice");
    if (([action isEqual:@"ask"] || [action isEqual:@"waive"]) && !editorKind(request[@"kind"]))
        return editorError(@"invalid-identity-request", @"kind");
    for (NSString* key in @[ @"accountFinish", @"allowActivation" ])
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
    return published_;
}
void IdentityEditorMigration::publish(NSString* state, NSDictionary* result) {
    model_[@"state"] = state;
    if (pending_)
        model_[@"pendingPhase"] = pending_[@"phase"];
    else
        [model_ removeObjectForKey:@"pendingPhase"];
    model_[@"busy"] =
        @([@[ @"preparing", @"asking-consent", @"migrating", @"retiring", @"rolling-back" ]
            containsObject:state]);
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
bool IdentityEditorMigration::loadPending() {
    try {
        pending_ = editorPending(op_.pending);
    } catch (const std::exception& error) {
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
    }
    return pending_ != nil;
}
bool IdentityEditorMigration::finalAccountResult(NSDictionary* result) {
    return pending_ &&
           identityEditorAccountCommitted(result, [pending_[@"accountFinish"] isEqual:@YES]);
}
void IdentityEditorMigration::retireHelper(NSDictionary* proof) {
    check(identityEditorMachineVerified(proof));
    // Shared retirement does not imply this account has finished and must
    // never consume E2 or unregister this account's legacy Login Item.
    op_.retireHelper();
}
void IdentityEditorMigration::retire(NSDictionary* proof, bool readOnlyResume) {
    check(identityEditorMachineVerified(proof) && finalAccountResult(pending_[@"committedResult"]));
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
                                   ? @"login-item-unavailable"
                                   : @"login-item-approval-required";
            waiting[@"blocking"] = @NO;
            waiting[@"accountCommitted"] = @YES;
            publish(waiting[@"code"], waiting);
            return;
        }
    } else {
        if (op_.loginStatus(false) != 0 && op_.loginStatus(false) != 3)
            op_.loginChange(false, false);
        check(op_.loginStatus(false) == 0 || op_.loginStatus(false) == 3);
        step(2, @"skipped");
    }
    if (op_.loginStatus(true) != 0)
        op_.loginChange(true, false);
    check(op_.loginStatus(true) == 0 || op_.loginStatus(true) == 3);
    pending_[@"postSteps"] = @[ @"retire-legacy-setup" ];
    save();
    retireHelper(proof);
    pending_[@"postSteps"] = @[];
    save();
    NSMutableDictionary* completed = [pending_[@"committedResult"] mutableCopy];
    completed[@"identityMachineMigrated"] = proof[@"identityMachineMigrated"];
    completed[@"targetIdentityVerified"] = proof[@"targetIdentityVerified"];
    completed[@"loginChoice"] = pending_[@"loginChoice"];
    std::filesystem::remove(op_.pending);
    pending_ = nil;
    step(5, @"done");
    publish(@"complete", completed);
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
            } else
                publish(model_[@"state"], model_[@"result"]);
        }
    } catch (const std::exception& error) {
        publish(
            @"retirement-pending", @{
                @"ok" : @YES,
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
                } else
                    publish(@"idle", proof);
            }
        } else if (pending_) {
            if ([pending_[@"phase"] isEqual:@"prepared"]) {
                model_[@"requiredConsent"] = requiredConsent();
                model_[@"loginObserved"] = observedLogin(op_.loginStatus(false));
                step(3, [model_[@"requiredConsent"] count] ? @"waiting" : @"done");
                publish(@"awaiting-choices");
            } else {
                publish([pending_[@"phase"] isEqual:@"committed-pending-proof"]
                            ? @"committed-pending-proof"
                            : @"recovery-required",
                        proof);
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
                @"ok" : @(machineVerified),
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
NSDictionary* IdentityEditorMigration::perform(NSDictionary* request) {
    if (NSDictionary* invalid = validateIdentityEditorRequest(request))
        return invalid;
    if (observingMigration == this)
        return [request[@"action"] isEqual:@"status"] ? snapshot() : editorError(@"busy");
    if (launchRetrying_.load() && ![request[@"action"] isEqual:@"status"])
        return editorError(@"busy");
    if ([request[@"action"] isEqual:@"status"]) {
        if (launchRetrying_.load())
            return snapshot();
        std::unique_lock refresh(operationMutex_, std::try_to_lock);
        if (refresh.owns_lock() && !launchRetrying_.load() && !pending_ &&
            [model_[@"state"] isEqual:@"idle"] && op_.installed()) {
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
        publish(
            @"failed",
            @{@"ok" : @NO,
              @"code" : @"identity-editor-failed",
              @"detail" : @(error.what())});
        return snapshot();
    }
}
NSDictionary* IdentityEditorMigration::run(NSDictionary* request) {
    NSString* action = request[@"action"];
    if ([action isEqual:@"prepare"]) {
        if (!pending_)
            loadPending();
        if (pending_) {
            if ([pending_[@"phase"] isEqual:@"prepared"]) {
                pending_[@"loginChoice"] = request[@"loginChoice"];
                model_[@"loginChoice"] = request[@"loginChoice"];
                save();
                model_[@"requiredConsent"] = requiredConsent();
                targetLogin();
                step(3, [model_[@"requiredConsent"] count] ? @"waiting" : @"done");
                publish(@"awaiting-choices");
            } else {
                publish(@"recovery-required", editorError(@"identity-account-pending"));
            }
            return snapshot();
        }
        NSMutableArray* freshSteps = [NSMutableArray array];
        for (NSDictionary* row in model_[@"steps"])
            [freshSteps addObject:@{@"id" : row[@"id"], @"status" : @"pending"}];
        model_[@"steps"] = freshSteps;
        if (!model_[@"pendingFileNotice"])
            [model_ removeObjectForKey:@"notice"];
        [model_ removeObjectForKey:@"lastConsentResult"];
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
        check(before >= 0 && before <= 3);
        pending_ = [@{
            @"version" : @1,
            @"uid" : @(getuid()),
            @"targetBefore" : @(before),
            @"registeredTarget" : @NO,
            @"loginChoice" : request[@"loginChoice"],
            @"phase" : @"prepared",
            @"accountFinish" : request[@"accountFinish"] ?: @NO,
            @"postSteps" : @[ @"retire-legacy-login", @"retire-legacy-setup" ]
        } mutableCopy];
        save();
        op_.checkpoint(@"E2");
        step(1, @"done");
        model_[@"loginChoice"] = pending_[@"loginChoice"];
        const int legacy = op_.loginStatus(true);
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
        if (!pending_) {
            if ([action isEqual:@"cancel"]) {
                publish(@"cancelled");
                return snapshot();
            }
            if ([action isEqual:@"recover"]) {
                publish(@"rolling-back");
                NSDictionary* result = op_.helper(@{
                    @"version" : @1,
                    @"action" : @"repair",
                    @"allowActivation" : request[@"allowActivation"] ?: @NO
                });
                if (!result)
                    result = editorError(@"helper-unavailable");
                publish(result[@"code"]
                            ?: ([result[@"ok"] isEqual:@YES] ? @"identity-recovered" : @"failed"),
                        result);
                return snapshot();
            }
            return editorError(@"identity-not-prepared");
        }
        model_[@"requiredConsent"] = requiredConsent();
        model_[@"loginChoice"] = pending_[@"loginChoice"];
    }
    if ([action isEqual:@"cancel"]) {
        if (![pending_[@"phase"] isEqual:@"prepared"])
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
            [waived removeObjectForKey:kind];
            model_[@"consentWaived"] = waived;
        }
        pending_[@"requiredConsent"] = model_[@"requiredConsent"];
        pending_[@"consent"] = model_[@"consent"];
        pending_[@"consentWaived"] = model_[@"consentWaived"];
        save();
        step(3, @"waiting");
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
    const bool recovery = [action isEqual:@"recover"];
    if (recovery && [pending_[@"phase"] isEqual:@"prepared"])
        return editorError(@"invalid-identity-transition", @"action");
    if (![pending_[@"phase"] isEqual:@"prepared"] &&
        ![pending_[@"phase"] isEqual:@"account-pending"] && !recovery)
        return editorError(@"recovery-required");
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
        step(3, @"blocked");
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
        @"action" : [pending_[@"accountFinish"] isEqual:@YES] ? @"identity-account-finish"
        : recovery                                            ? @"repair"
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
    pending_[@"phase"] = @"requesting";
    save();
    publish(@"migrating");
    step(4, @"running");
    NSDictionary* result = op_.helper(message);
    op_.checkpoint(@"E5-replied");
    const bool committed = finalAccountResult(result);
    const bool machineCommittedWithoutProof =
        !identityEditorMachineVerified(result) && [result[@"identityMigrated"] isEqual:@YES];
    if (committed || machineCommittedWithoutProof) {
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
                    @"ok" : @YES,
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
    step(4, @"blocked");
    if (identityEditorMachineVerified(result)) {
        pending_[@"accountFinish"] = @YES;
        pending_[@"phase"] = @"account-pending";
        save();
    } else if ([result[@"activationRequired"] isEqual:@YES] &&
               ([result[@"rollbackCompleted"] isEqual:@YES] ||
                [result[@"code"] isEqual:@"audio-update-rolled-back"])) {
        pending_[@"phase"] = @"requesting";
        save();
    } else if ([result[@"rollbackCompleted"] isEqual:@YES] ||
               [result[@"code"] isEqual:@"audio-update-rolled-back"]) {
        rollback();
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
    publish(result[@"code"] ?: @"failed", result ?: editorError(@"helper-unavailable"));
    return snapshot();
}
} // namespace loopz::macos
