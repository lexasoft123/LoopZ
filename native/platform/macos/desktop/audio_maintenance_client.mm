#include "../include/loopz/macos/identities.hpp"
#include "audio_maintenance_service.hpp"
#include "audio_maintenance.hpp"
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
std::atomic<uint64_t> mutationSequence{0};
}
uint64_t audioMaintenanceMutationSequence() {
    return mutationSequence.load();
}
// Optional in isolated transport tests; the installed editor supplies this.
void observeIdentityMaintenanceResult(NSDictionary*) __attribute__((weak_import));
namespace {
std::atomic<bool> maintaining{false};
// The helper/registration trail: SMAppService status per service label, XPC
// connection events and every probe outcome, with timings. `status` polls from
// the UI are never logged (they repeat every 300 ms while busy).
void clientLog(LogLevel level, const std::string& message) {
    AppLog::shared().log(level, "maintenance", message);
}
std::string millis(CFAbsoluteTime start) {
    char text[32];
    std::snprintf(text, sizeof(text), "%.0f ms", (CFAbsoluteTimeGetCurrent() - start) * 1000.0);
    return text;
}
std::string describeError(NSError* error) {
    return error ? std::string(error.domain.UTF8String ?: "") + "/" + std::to_string(error.code) +
                       " " + std::string(error.localizedDescription.UTF8String ?: "")
                 : "none";
}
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
    auto* initial = ops.service();
    clientLog(LogLevel::Info, std::string("setup helper (" LOOPZ_ID_LAUNCHD_PLISTS_SETUP
                                          ") SMAppService status: ") +
                                  serviceStatusName(initial.status) +
                                  " force=" + (force ? "yes" : "no") + " registrationChanged=" +
                                  ([ops.savedFingerprint() isEqual:fingerprint] ? "no" : "yes"));
    if (!ops.registerApp()) {
        clientLog(LogLevel::Error, "LaunchServices could not register the app bundle "
                                   "(code=app-registration-failed)");
        return @{
            @"ok" : @NO,
            @"code" : @"app-registration-failed",
            @"detail" : @"LoopZ could not register its app identity. Reopen the app and try again."
        };
    }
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
        const auto unregisterStart = CFAbsoluteTimeGetCurrent();
        clientLog(LogLevel::Info, "unregistering the setup helper before re-registering it");
        if (!ops.waitForUnregister(done, 15.0)) {
            clientLog(LogLevel::Warn,
                      "unregister did not complete within 15 s (code=helper-stopping)");
            return @{
                @"ok" : @NO,
                @"code" : @"helper-stopping",
                @"detail" : @"The audio helper is still stopping. Retry shortly."
            };
        }
        std::lock_guard guard(result->mutex);
        clientLog(LogLevel::Info, "unregister completed in " + millis(unregisterStart) +
                                      ": error=" + describeError(result->error) +
                                      " status=" + serviceStatusName(service.status));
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
            clientLog(registered ? LogLevel::Info : LogLevel::Warn,
                      "register attempt " + std::to_string(attempt + 1) +
                          "/13: " + (registered ? "ok" : "failed") +
                          " status=" + serviceStatusName(service.status) +
                          " error=" + describeError(attemptError));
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
                       const std::function<void()>& started, NSDictionary* fields = nil) {
    auto queue = dispatch_queue_create(LOOPZ_ID_SETUP_REQUESTS, DISPATCH_QUEUE_SERIAL);
    auto connection = xpc_connection_create_mach_service(LOOPZ_ID_MACH_SERVICES_SETUP, queue,
                                                         XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (!connection) {
        clientLog(LogLevel::Error,
                  "could not create the XPC connection to " LOOPZ_ID_MACH_SERVICES_SETUP
                  " (code=helper-unavailable)");
        return helperUnavailable();
    }
    const char* requirement = "anchor apple generic and " LOOPZ_ID_PIN_BUNDLES_SETUP_HELPER " and "
                              "certificate leaf[subject.OU] = \"" LOOPZ_ID_TEAM_ID "\" and "
                              "certificate leaf[field.1.2.840.113635.100.6.1.13] exists";
    if (xpc_connection_set_peer_code_signing_requirement(connection, requirement)) {
        xpc_connection_cancel(connection);
        clientLog(LogLevel::Error, "could not pin the helper's code-signing requirement on the "
                                   "XPC connection (code=helper-unavailable)");
        return helperUnavailable();
    }
    AudioMaintenanceTransport transport;
    transport.activate = [connection](const std::function<void()>& failed) {
        const auto callback = failed;
        xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_ERROR) {
                const char* description =
                    xpc_dictionary_get_string(event, XPC_ERROR_KEY_DESCRIPTION);
                clientLog(
                    LogLevel::Warn,
                    std::string("XPC connection to " LOOPZ_ID_MACH_SERVICES_SETUP " reported: ") +
                        (description ?: "unknown XPC error"));
                callback();
            }
        });
        xpc_connection_activate(connection);
    };
    transport.send = [connection, queue, fields,
                      action](NSString* requestAction,
                              const std::function<void(NSDictionary*)>& receive) {
        const auto callback = receive;
        xpc_connection_send_message_with_reply(
            connection,
            fields && [requestAction isEqual:action] ? audioMaintenanceMessage(fields)
                                                     : audioMaintenanceMessage(requestAction),
            queue, ^(xpc_object_t reply) {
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

xpc_object_t audioMaintenanceMessage(NSDictionary* request) {
    auto value = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_uint64(value, "version", 1);
    for (NSString* key in request) {
        id item = request[key];
        if ([key isEqual:@"version"])
            continue;
        if ([item isKindOfClass:NSString.class])
            xpc_dictionary_set_string(value, key.UTF8String, [item UTF8String]);
        else if (CFGetTypeID((__bridge CFTypeRef)item) == CFBooleanGetTypeID())
            xpc_dictionary_set_bool(value, key.UTF8String, [item boolValue]);
        else if ([item isKindOfClass:NSDictionary.class]) {
            auto nested = xpc_dictionary_create(nullptr, nullptr, 0);
            for (NSString* kind in item) {
                id evidence = item[kind];
                if ([evidence isKindOfClass:NSString.class])
                    xpc_dictionary_set_string(nested, kind.UTF8String, [evidence UTF8String]);
                else
                    xpc_dictionary_set_bool(nested, kind.UTF8String, [evidence boolValue]);
            }
            xpc_dictionary_set_value(value, key.UTF8String, nested);
        }
    }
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
    // identity-status is a read-only proof request. Only a request that can change the
    // machine is an "uncertain mutation" when it gets no answer; a read-only check that
    // never reaches a helper means the helper could not start.
    const bool identityStatus = [action isEqual:@"identity-status"];
    const bool mutating = ![action isEqual:@"status"] && !identityStatus;
    const auto exchangeStart = CFAbsoluteTimeGetCurrent();
    if (![action isEqual:@"status"] && ![action isEqual:@"identity-status"])
        mutationSequence.fetch_add(1);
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
    auto waitSeconds = startTimeout;
    auto deadline =
        dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(startTimeout * NSEC_PER_SEC));
    bool inFlight = false;
    NSDictionary* value = nil;
    for (;;) {
        const bool timeout = transport.wait ? transport.wait(done, waitSeconds)
                                            : dispatch_semaphore_wait(done, deadline) != 0;
        std::lock_guard lock(result->mutex);
        if (result->received) {
            value = result->value ?: (mutating ? uncertainMaintenance() : helperUnavailable());
            break;
        }
        if (result->failed || timeout) {
            // Sending a mutation already makes its outcome uncertain. A lost
            // start acknowledgement does not prove that privileged work stopped.
            // A helper that answered the start probe is alive, only slow, so a read-only
            // check that then stalls is not "the helper could not start".
            value = mutating                       ? uncertainMaintenance(timeout && inFlight)
                    : (identityStatus && inFlight) ? uncertainMaintenance(timeout)
                                                   : helperUnavailable();
            break;
        }
        if (result->progressed && !inFlight) {
            inFlight = true;
            started();
            waitSeconds = operationTimeout;
            deadline = dispatch_time(DISPATCH_TIME_NOW,
                                     static_cast<int64_t>(operationTimeout * NSEC_PER_SEC));
        }
    }
    transport.cancel();
    if (mutating || identityStatus || [value[@"code"] length]) {
        // Status probes are logged here only when they fail; mutating requests and the
        // identity proof check always.
        const bool ok = [value[@"ok"] isEqual:@YES] || (!mutating && !value[@"code"]);
        clientLog(ok ? LogLevel::Info : LogLevel::Warn,
                  "XPC " + std::string(action.UTF8String) + " exchange finished in " +
                      millis(exchangeStart) +
                      " (startTimeout=" + std::to_string((int)startTimeout) + "s, inFlight=" +
                      (inFlight ? "yes" : "no") + "): " + describeMaintenanceResult(value));
    }
    return ingestHelperLog(value);
}

NSDictionary* requestAudioMaintenance(NSString* action, AudioMaintenanceClientOperations& ops) {
    if (![@[
            @"install", @"update", @"repair", @"activate", @"status", @"identity-status",
            @"register", @"migrate", @"identity-account-finish"
        ] containsObject:action])
        return @{@"ok" : @NO, @"detail" : @"Invalid audio maintenance action."};
    if ([action isEqual:@"status"]) {
        const auto status = ops.service().status;
        observeApproval(*ops.state, status);
        NSMutableDictionary* result = [@{
            @"ok" : @YES,
            @"registrationStatus" : @(status),
            @"maintenancePhase" : maintaining.load() ? @"maintaining" : @"checking"
        } mutableCopy];
        if (status == SMAppServiceStatusEnabled && (maintaining.load() || ops.busy())) {
            NSDictionary* helper = ops.exchange(@"status", 1.0, 0, [] {});
            if ([helper[@"maintenancePhase"] isEqual:@"audio-restarting"])
                for (NSString* key in @[
                         @"maintenancePhase", @"audioRestartElapsedMs", @"audioRestartStartedMs",
                         @"audioRestartDeadlineMs", @"audioRestartBudgetMs"
                     ])
                    if (helper[key])
                        result[key] = helper[key];
        }
        return result;
    }
    if ([action isEqual:@"identity-status"])
        return ops.service().status == SMAppServiceStatusEnabled
                   ? ops.exchange(action, 15.0, 150.0, [] {})
                   : helperUnavailable();
    const auto requestStart = CFAbsoluteTimeGetCurrent();
    clientLog(LogLevel::Info, "request " + std::string(action.UTF8String) + " begins; helper " +
                                  "SMAppService status=" + serviceStatusName(ops.service().status));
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
        clientLog(LogLevel::Error, "the bundled helper or its launchd plist cannot be read "
                                   "(code=incomplete-app)");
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
    if (![registration[@"ok"] isEqual:@YES]) {
        clientLog(LogLevel::Warn, "registration stopped the request after " + millis(requestStart) +
                                      ": " + describeMaintenanceResult(registration));
        return registration;
    }
    if ([action isEqual:@"register"])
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
        const auto probeStart = CFAbsoluteTimeGetCurrent();
        NSDictionary* health = ops.exchange(@"status", launchDeadline, 0, [] {});
        clientLog(health && !health[@"code"] ? LogLevel::Info : LogLevel::Warn,
                  "helper health probe " + std::to_string(attempt + 1) + "/2 (" +
                      millis(probeStart) + "): " +
                      (health && !health[@"code"] ? "helper replied"
                                                  : describeMaintenanceResult(health)));
        if (health && !health[@"code"]) {
            const auto reply =
                ops.exchange(action, launchDeadline, audioMaintenanceOperationTimeout, [] {
                    maintaining.store(true);
                });
            clientLog([reply[@"ok"] isEqual:@YES] ? LogLevel::Info : LogLevel::Error,
                      "request " + std::string(action.UTF8String) + " completed after " +
                          millis(requestStart) + ": " + describeMaintenanceResult(reply));
            return reply;
        }
        if (health && ![health[@"code"] isEqual:@"helper-unavailable"])
            return health;
        if (attempt == 1 || registeredThisCall || justApproved)
            break;
        {
            std::lock_guard guard(ops.state->mutex);
            // Persist across bridge auto-continuation and manual retries. Even
            // approval followed by another failed probe cannot form a loop.
            if (!ops.state->recoveredFingerprints.insert(key).second) {
                clientLog(LogLevel::Warn, "helper unresponsive; automatic unregister/register "
                                          "already attempted for this helper fingerprint in this "
                                          "run, not repeating");
                break;
            }
        }
        clientLog(LogLevel::Warn, "helper unresponsive; forcing one unregister/register recovery");
        registration = ensureRegistration(ops, fingerprint, true, registeredThisCall);
        if (![registration[@"ok"] isEqual:@YES])
            return registration;
    }
    clientLog(LogLevel::Error, "request " + std::string(action.UTF8String) + " failed after " +
                                   millis(requestStart) +
                                   ": helper never replied "
                                   "(code=helper-unavailable)");
    return helperUnavailable();
}

NSDictionary* requestAudioMaintenance(NSString* action) {
    return requestAudioMaintenance(@{@"version" : @1, @"action" : action});
}
NSDictionary* requestAudioMaintenance(NSDictionary* request) {
    NSString* action = request[@"action"];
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
    ops.exchange = [request, action](NSString* requestAction, double start, double operation,
                                     const std::function<void()>& started) {
        return exchange(requestAction, start, operation, started,
                        [requestAction isEqual:action] ? request : nil);
    };
    NSDictionary* value = requestAudioMaintenance(action, ops);
    if ([action isEqual:@"status"] == NO && !kMigrateIdentity)
        AppLog::shared().logChanged(LogLevel::Info, "identity", "identity-migration",
                                    "identity migration disabled (kMigrateIdentity=false): the "
                                    "legacy helper registration is left untouched");
    if (kMigrateIdentity && targetIdentityBuild && observeIdentityMaintenanceResult)
        observeIdentityMaintenanceResult(value);
    return value;
}
} // namespace loopz::macos
