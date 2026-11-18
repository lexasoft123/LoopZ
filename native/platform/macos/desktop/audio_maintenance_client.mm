#include "../include/loopz/macos/identities.hpp"
#include "audio_maintenance_service.hpp"
#include "identity_migration.hpp"
#include "audio_maintenance_client_testing.hpp"
#include <atomic>
#include <mutex>
#import <ServiceManagement/ServiceManagement.h>
#import <CoreServices/CoreServices.h>
#include <xpc/xpc.h>
#include <memory>
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

namespace loopz::macos {
namespace {
std::atomic<bool> maintaining{false};
NSDictionary* helperUnavailable() {
    return @{
        @"ok" : @NO,
        @"code" : @"helper-unavailable",
        @"detail" : @"The audio setup helper could not start. Open Login Items & Extensions, turn "
                    @"LoopZ off and on, then retry."
    };
}
NSDictionary* uncertainMaintenance(bool timeout = false) {
    return @{
        @"ok" : @NO,
        @"code" : timeout ? @"maintenance-timeout" : @"maintenance-interrupted",
        @"detail" : @"Audio maintenance did not finish responding. It may still be running. Wait, "
                    @"then check audio setup before retrying."
    };
}
void observeApproval(AudioMaintenanceClientState& state, SMAppServiceStatus status) {
    std::lock_guard guard(state.mutex);
    if (status == SMAppServiceStatusRequiresApproval)
        state.awaitingApproval = true;
    else if (status == SMAppServiceStatusEnabled && state.awaitingApproval) {
        state.awaitingApproval = false;
        state.approvalObserved = true;
    }
}
NSData* registrationFingerprint() {
    NSMutableData* registrationBytes = [NSMutableData data];
    for (NSString* relative in @[
             @"Contents/Library/Helpers/LoopZSetup",
             @"Contents/Library/LaunchDaemons/" LOOPZ_ID_LAUNCHD_PLISTS_SETUP ""
         ]) {
        NSData* data = [NSData dataWithContentsOfFile:[NSBundle.mainBundle.bundlePath
                                                          stringByAppendingPathComponent:relative]];
        if (!data || !data.length || data.length > 4 * 1024 * 1024)
            return nil;
        const uint64_t size = data.length;
        [registrationBytes appendBytes:&size length:sizeof(size)];
        [registrationBytes appendData:data];
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(registrationBytes.bytes, static_cast<CC_LONG>(registrationBytes.length), digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}
NSDictionary* ensureRegistration(AudioMaintenanceClientOperations& ops, NSData* fingerprint,
                                 bool force, bool& registeredThisCall) {
    if (!ops.registerApp())
        return @{
            @"ok" : @NO,
            @"code" : @"app-registration-failed",
            @"detail" : @"LoopZ could not register its app identity. Reopen the app and try again."
        };
    auto* service = ops.service();
    if ((service.status == SMAppServiceStatusEnabled ||
         service.status == SMAppServiceStatusRequiresApproval) &&
        (force || ![ops.savedFingerprint() isEqual:fingerprint])) {
        if (ops.busy())
            return @{
                @"ok" : @NO,
                @"code" : @"busy",
                @"detail" :
                    @"Audio maintenance is already running. Wait before updating the helper."
            };
        auto done = dispatch_semaphore_create(0);
        struct Unregistration {
            std::mutex mutex;
            NSError* error{nil};
        };
        const auto result = std::make_shared<Unregistration>();
        [service unregisterWithCompletionHandler:^(NSError* error) {
            std::lock_guard guard(result->mutex);
            result->error = error;
            dispatch_semaphore_signal(done);
        }];
        if (!ops.waitForUnregister(done, 15.0))
            return @{
                @"ok" : @NO,
                @"code" : @"helper-stopping",
                @"detail" : @"The audio helper is still stopping. Retry shortly."
            };
        std::lock_guard guard(result->mutex);
        // macOS can report the completion before its registration status
        // catches up. Wait for the observed removal, rather than treating a
        // transient unregister error as a permanent installation failure.
        for (int attempt = 0;
             attempt < 30 && (service.status == SMAppServiceStatusEnabled ||
                              service.status == SMAppServiceStatusRequiresApproval);
             ++attempt)
            ops.sleep(0.1);
        if (result->error && result->error.code != kSMErrorJobNotFound &&
            service.status != SMAppServiceStatusNotRegistered &&
            service.status != SMAppServiceStatusNotFound)
            return @{
                @"ok" : @NO,
                @"detail" : result->error.localizedDescription,
                @"code" : @"helper-unregister-failed",
                @"stage" : @"unregister",
                @"registrationStatus" : @(service.status),
                @"errorDomain" : result->error.domain,
                @"errorCode" : @(result->error.code)
            };
        if (service.status == SMAppServiceStatusEnabled ||
            service.status == SMAppServiceStatusRequiresApproval)
            return @{
                @"ok" : @NO,
                @"code" : @"helper-stopping",
                @"detail" : @"The audio helper is still stopping. Retry shortly."
            };
        // Completion and status can precede macOS's permission-cache cleanup.
        // Delay before the first register attempt: an immediate attempt can
        // cache EPERM for the rest of this process (Apple forum 783539).
        ops.sleep(2.0);
    }
    // Resolve the service again after removal; retain no stale registration
    // object across a helper executable change.
    service = ops.service();
    NSError* registrationError = nil;
    if (service.status != SMAppServiceStatusEnabled &&
        service.status != SMAppServiceStatusRequiresApproval) {
        // Some macOS versions briefly retain the old registration after the
        // documented completion callback. Retry only this bounded transition.
        registeredThisCall = true;
        for (int attempt = 0; attempt < 13; ++attempt) {
            // Re-enter the main run loop after asynchronous unregistration.
            // Apple documents a macOS race when registering directly from its
            // completion queue (Developer Forums thread 783539).
            __block NSError* attemptError = nil;
            __block BOOL registered = NO;
            const auto registerService = ^{
                registered = [service registerAndReturnError:&attemptError];
            };
            if ([NSThread isMainThread])
                registerService();
            else
                dispatch_sync(dispatch_get_main_queue(), registerService);
            registrationError = attemptError;
            if (registered || service.status == SMAppServiceStatusRequiresApproval ||
                service.status == SMAppServiceStatusEnabled)
                break;
            if (attempt != 12)
                ops.sleep(0.25);
        }
    }
    if (service.status == SMAppServiceStatusEnabled ||
        service.status == SMAppServiceStatusRequiresApproval)
        ops.saveFingerprint(fingerprint);
    observeApproval(*ops.state, service.status);
    if (service.status == SMAppServiceStatusRequiresApproval ||
        (registrationError.code == kSMErrorLaunchDeniedByUser &&
         [registrationError.domain isEqual:@"SMAppServiceErrorDomain"])) {
        // Some releases report launch-denied before status becomes requiresApproval.
        // Retain the attempted fingerprint and approval transition for continuation.
        ops.saveFingerprint(fingerprint);
        observeApproval(*ops.state, SMAppServiceStatusRequiresApproval);
        return @{
            @"ok" : @NO,
            @"code" : @"approval-required",
            @"detail" : @"Allow LoopZ in System Settings → General → Login Items & Extensions. "
                        @"Setup continues automatically once you do."
        };
    }
    if (service.status != SMAppServiceStatusEnabled)
        return @{
            @"ok" : @NO,
            @"code" : @"helper-registration-failed",
            @"stage" : @"register",
            @"registrationStatus" : @(service.status),
            @"errorDomain" : registrationError.domain ?: @"",
            @"errorCode" : @(registrationError.code),
            @"detail" : registrationError.localizedDescription
                ?: @"Audio maintenance could not be registered. Retry the setup check."
        };
    return @{@"ok" : @YES};
}

NSDictionary* exchange(NSString* action, double startTimeout, double operationTimeout,
                       const std::function<void()>& started) {
    auto queue = dispatch_queue_create(LOOPZ_ID_SETUP_REQUESTS, DISPATCH_QUEUE_SERIAL);
    auto connection = xpc_connection_create_mach_service(LOOPZ_ID_MACH_SERVICES_SETUP, queue,
                                                         XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (!connection)
        return helperUnavailable();
    const char* requirement = "anchor apple generic and " LOOPZ_ID_PIN_BUNDLES_SETUP_HELPER " and "
                              "certificate leaf[subject.OU] = \"" LOOPZ_ID_TEAM_ID "\" and "
                              "certificate leaf[field.1.2.840.113635.100.6.1.13] exists";
    if (xpc_connection_set_peer_code_signing_requirement(connection, requirement)) {
        xpc_connection_cancel(connection);
        return helperUnavailable();
    }
    AudioMaintenanceTransport transport;
    transport.activate = [connection](const std::function<void()>& failed) {
        const auto callback = failed;
        xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_ERROR)
                callback();
        });
        xpc_connection_activate(connection);
    };
    transport.send = [connection, queue](NSString* requestAction,
                                         const std::function<void(NSDictionary*)>& receive) {
        const auto callback = receive;
        xpc_connection_send_message_with_reply(
            connection, audioMaintenanceMessage(requestAction), queue, ^(xpc_object_t reply) {
                callback(audioMaintenanceReply(reply, xpc_connection_get_euid(connection)));
            });
    };
    transport.cancel = [connection] {
        xpc_connection_cancel(connection);
    };
    return exchangeAudioMaintenance(action, startTimeout, operationTimeout, started, transport);
}

} // namespace

// A rejected v1 action is a safe liveness probe even for the original helper:
// it replies before taking the transaction lock or running any privileged work.
// Keep exactly the original two request fields and version 1.
xpc_object_t audioMaintenanceMessage(NSString* action) {
    auto value = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_uint64(value, "version", 1);
    xpc_dictionary_set_string(value, "action", action.UTF8String);
    return value;
}

NSDictionary* audioMaintenanceReply(xpc_object_t reply, uid_t peerUID) {
    if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY || peerUID != 0)
        return nil;
    size_t length = 0;
    const void* bytes = xpc_dictionary_get_data(reply, "result", &length);
    if (!bytes || !length || length > 65536)
        return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:length]
                                                options:0
                                                  error:nil];
    return [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
}

NSDictionary* exchangeAudioMaintenance(NSString* action, double startTimeout,
                                       double operationTimeout,
                                       const std::function<void()>& started,
                                       AudioMaintenanceTransport& transport) {
    struct Reply {
        std::mutex mutex;
        NSDictionary* value{nil};
        bool received{false}, progressed{false}, failed{false};
    };
    const auto result = std::make_shared<Reply>();
    auto done = dispatch_semaphore_create(0);
    transport.activate([result, done] {
        std::lock_guard lock(result->mutex);
        result->failed = true;
        dispatch_semaphore_signal(done);
    });
    const bool mutating = ![action isEqual:@"status"];
    transport.send(action, [result, done](NSDictionary* reply) {
        std::lock_guard lock(result->mutex);
        result->received = true;
        result->value = reply;
        dispatch_semaphore_signal(done);
    });
    if (![action isEqual:@"status"]) {
        // The serial v1 request queue dispatches work before answering this
        // harmless rejection. An old helper needs no new protocol fields.
        transport.send(@"status", [result, done](NSDictionary* reply) {
            std::lock_guard lock(result->mutex);
            result->progressed = reply != nil;
            dispatch_semaphore_signal(done);
        });
    }
    auto deadline =
        dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(startTimeout * NSEC_PER_SEC));
    bool inFlight = false;
    NSDictionary* value = nil;
    for (;;) {
        const bool timeout = dispatch_semaphore_wait(done, deadline) != 0;
        std::lock_guard lock(result->mutex);
        if (result->received) {
            value = result->value ?: (mutating ? uncertainMaintenance() : helperUnavailable());
            break;
        }
        if (result->failed || timeout) {
            // Sending a mutation already makes its outcome uncertain. A lost
            // start acknowledgement does not prove that privileged work stopped.
            value = mutating ? uncertainMaintenance(timeout && inFlight) : helperUnavailable();
            break;
        }
        if (result->progressed && !inFlight) {
            inFlight = true;
            started();
            deadline = dispatch_time(DISPATCH_TIME_NOW,
                                     static_cast<int64_t>(operationTimeout * NSEC_PER_SEC));
        }
    }
    transport.cancel();
    return value;
}

NSDictionary* requestAudioMaintenance(NSString* action, AudioMaintenanceClientOperations& ops) {
    if (![@[ @"install", @"update", @"repair", @"activate", @"status" ] containsObject:action])
        return @{@"ok" : @NO, @"detail" : @"Invalid audio maintenance action."};
    if ([action isEqual:@"status"]) {
        const auto status = ops.service().status;
        observeApproval(*ops.state, status);
        return @{
            @"ok" : @YES,
            @"registrationStatus" : @(status),
            @"maintenancePhase" : maintaining.load() ? @"maintaining" : @"checking"
        };
    }
    struct PhaseReset {
        PhaseReset() {
            maintaining.store(false);
        }
        ~PhaseReset() {
            maintaining.store(false);
        }
    } reset;
    NSData* fingerprint = ops.fingerprint();
    if (!fingerprint)
        return @{
            @"ok" : @NO,
            @"code" : @"incomplete-app",
            @"detail" : @"Reinstall the complete LoopZ app before repairing audio."
        };
    const std::string key(static_cast<const char*>(fingerprint.bytes), fingerprint.length);
    {
        std::lock_guard guard(ops.state->mutex);
        if (ops.state->fingerprint != key) {
            ops.state->fingerprint = key;
            ops.state->awaitingApproval = ops.state->approvalObserved = false;
        }
    }
    observeApproval(*ops.state, ops.service().status);
    bool registeredThisCall = false;
    NSDictionary* registration = ensureRegistration(ops, fingerprint, false, registeredThisCall);
    if (![registration[@"ok"] isEqual:@YES])
        return registration;
    bool justApproved;
    {
        std::lock_guard guard(ops.state->mutex);
        justApproved = ops.state->approvalObserved;
        ops.state->approvalObserved = false;
    }
    // Background jobs can spend ten seconds in launchd's default respawn
    // throttle after the helper's normal exit. Keep responsive replies fast,
    // but do not diagnose a healthy throttled helper as a stale registration.
    constexpr double launchDeadline = 15.0;
    for (int attempt = 0; attempt < 2; ++attempt) {
        NSDictionary* health = ops.exchange(@"status", launchDeadline, 0, [] {});
        if (health && !health[@"code"])
            return ops.exchange(action, launchDeadline, 150.0, [] {
                maintaining.store(true);
            });
        if (health && ![health[@"code"] isEqual:@"helper-unavailable"])
            return health;
        if (attempt == 1 || registeredThisCall || justApproved)
            break;
        {
            std::lock_guard guard(ops.state->mutex);
            // Persist across bridge auto-continuation and manual retries. Even
            // approval followed by another failed probe cannot form a loop.
            if (!ops.state->recoveredFingerprints.insert(key).second)
                break;
        }
        registration = ensureRegistration(ops, fingerprint, true, registeredThisCall);
        if (![registration[@"ok"] isEqual:@YES])
            return registration;
    }
    return helperUnavailable();
}

NSDictionary* requestAudioMaintenance(NSString* action) {
    static AudioMaintenanceClientState state;
    AudioMaintenanceClientOperations ops;
    ops.state = &state;
    ops.waitForUnregister = [](dispatch_semaphore_t done, double seconds) {
        return dispatch_semaphore_wait(
                   done, dispatch_time(DISPATCH_TIME_NOW,
                                       static_cast<int64_t>(seconds * NSEC_PER_SEC))) == 0;
    };
    ops.service = [] {
        return [SMAppService daemonServiceWithPlistName:@LOOPZ_ID_LAUNCHD_PLISTS_SETUP];
    };
    ops.registerApp = [] {
        return LSRegisterURL((__bridge CFURLRef)NSBundle.mainBundle.bundleURL, true) == noErr;
    };
    ops.fingerprint = registrationFingerprint;
    ops.savedFingerprint = [] {
        return [NSUserDefaults.standardUserDefaults
            dataForKey:@LOOPZ_ID_DEFAULTS_AUDIO_MAINTENANCE_REGISTRATION];
    };
    ops.saveFingerprint = [](NSData* data) {
        [NSUserDefaults.standardUserDefaults
            setObject:data
               forKey:@LOOPZ_ID_DEFAULTS_AUDIO_MAINTENANCE_REGISTRATION];
    };
    ops.busy = [] {
        const int lock = open("/Library/Application Support/LoopZ/.install.lock",
                              O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (lock < 0)
            return false;
        const bool busy = flock(lock, LOCK_SH | LOCK_NB) != 0;
        close(lock);
        return busy;
    };
    ops.sleep = [](double seconds) {
        [NSThread sleepForTimeInterval:seconds];
    };
    ops.exchange = exchange;
    NSDictionary* value = requestAudioMaintenance(action, ops);
    if (kMigrateIdentity && targetIdentityBuild && identityHelperRetirementAllowed(value)) {
        // Updating/approving the active helper precedes every file transaction.
        // The legacy registration is retired only after verified target success.
        auto* legacy = [SMAppService daemonServiceWithPlistName:@LOOPZ_ID_LEGACY_SETUP_PLIST];
        if (legacy.status == SMAppServiceStatusEnabled ||
            legacy.status == SMAppServiceStatusRequiresApproval) {
            NSError* error = nil;
            if (![legacy unregisterAndReturnError:&error] ||
                legacy.status == SMAppServiceStatusEnabled ||
                legacy.status == SMAppServiceStatusRequiresApproval)
                return @{
                    @"ok" : @NO,
                    @"identityMigrationPending" : @YES,
                    @"code" : @"legacy-helper-retirement-pending",
                    @"detail" : error.localizedDescription
                        ?: @"Legacy helper retirement needs a retry."
                };
        }
    }
    return value;
}
} // namespace loopz::macos
