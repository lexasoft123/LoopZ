#include "../include/loopz/macos/identities.hpp"
#include "audio_maintenance_service.hpp"
#include "audio_maintenance.hpp"
#include "engine_migration.hpp"
#include <xpc/xpc.h>
#include <sys/stat.h>
#include <unistd.h>
#include <atomic>
#include <memory>
#include <string_view>
#include <stdexcept>

namespace loopz::macos {
NSDictionary* audioMaintenanceFailureResult(const std::exception& error) {
    if (const auto* rolledBack = dynamic_cast<const AudioMaintenanceRolledBack*>(&error))
        return rolledBack->result();
    if (const auto* consent = dynamic_cast<const EngineConsentLost*>(&error);
        consent && consent->rollbackCompleted) {
        const std::string_view diagnostic =
            consent->diagnostic.empty()
                ? std::string_view(consent->what(), ::strnlen(consent->what(), 24577))
                : std::string_view(consent->diagnostic);
        return AudioMaintenanceRolledBack(diagnostic, true).result();
    }
    const std::string_view cause(error.what(), ::strnlen(error.what(), 24577));
    NSString* safe = audioMaintenanceDiagnosticText(cause);
    const bool restoration = cause.find("Restore diagnostic:") != std::string::npos;
    NSString* detail =
        restoration ? @"Audio maintenance could not finish. Choose Repair audio to try again."
                    : audioMaintenanceBoundedString(safe, 2048);
    return @{
        @"ok" : @NO,
        @"code" : @"audio-maintenance-failed",
        @"detail" : detail.length
            ? detail
            : @"Audio maintenance could not finish. Choose Repair audio to try again.",
        @"diagnostic" : safe
    };
}
void serveAudioMaintenance() {
    if (geteuid() != 0)
        throw std::runtime_error("Audio maintenance needs administrator authorization.");
    auto queue = dispatch_queue_create(LOOPZ_ID_SETUP_REQUESTS, DISPATCH_QUEUE_SERIAL);
    auto work = dispatch_queue_create(LOOPZ_ID_SETUP_WORK, DISPATCH_QUEUE_SERIAL);
    auto listener = xpc_connection_create_mach_service(LOOPZ_ID_MACH_SERVICES_SETUP, queue,
                                                       XPC_CONNECTION_MACH_SERVICE_LISTENER);
    const char* requirement = "anchor apple generic and " LOOPZ_ID_PIN_BUNDLES_EDITOR " and "
                              "certificate leaf[subject.OU] = \"" LOOPZ_ID_TEAM_ID "\" and "
                              "certificate leaf[field.1.2.840.113635.100.6.1.13] exists";
    if (!listener)
        throw std::runtime_error("Audio maintenance could not verify its app identity.");
    const auto busy = std::make_shared<std::atomic<bool>>(false);
    const auto generation = std::make_shared<std::atomic<uint64_t>>(0);
    xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
        if (xpc_get_type(event) != XPC_TYPE_CONNECTION)
            return;
        auto peer = static_cast<xpc_connection_t>(event);
        if (xpc_connection_set_peer_code_signing_requirement(peer, requirement)) {
            xpc_connection_cancel(peer);
            return;
        }
        xpc_connection_set_target_queue(peer, queue);
        xpc_connection_set_event_handler(peer, ^(xpc_object_t message) {
            if (xpc_get_type(message) != XPC_TYPE_DICTIONARY)
                return;
            auto reply = xpc_dictionary_create_reply(message);
            if (!reply)
                return;
            // Log lines are attached only for an authorized, accepted request;
            // rejected callers get the bare result.
            const auto respond = ^(NSDictionary* result, bool withLog) {
                NSData* data = encodeReply(AppLog::shared(), result, withLog);
                xpc_dictionary_set_data(reply, "result", data.bytes, data.length);
                xpc_connection_send_message(peer, reply);
            };
            struct stat console{};
            const char* action = xpc_dictionary_get_string(message, "action");
            auto version = xpc_dictionary_get_value(message, "version");
            const bool valid =
                !stat("/dev/console", &console) && console.st_uid >= 501 &&
                xpc_connection_get_euid(peer) == console.st_uid &&
                xpc_dictionary_get_count(message) == 2 && version &&
                xpc_get_type(version) == XPC_TYPE_UINT64 &&
                xpc_dictionary_get_uint64(message, "version") == 1 && action &&
                (std::string_view(action) == "install" || std::string_view(action) == "update" ||
                 std::string_view(action) == "repair" || std::string_view(action) == "activate" ||
                 std::string_view(action) == "status" ||
                 std::string_view(action) == "identity-status");
            if (!valid) {
                respond(
                    @{@"ok" : @NO,
                      @"detail" : @"Audio maintenance request was rejected."},
                    false);
                return;
            }
            if (NSDictionary* immediate = audioMaintenanceRequestAdmission(action, *busy)) {
                respond(immediate, false);
                return;
            }
            generation->fetch_add(1);
            // Authorized and accepted: only now start collecting this request's lines.
            AppLog::shared().beginCapture(400);
            const bool activate = std::string_view(action) == "activate";
            const bool status = std::string_view(action) == "identity-status";
            AppLog::shared().info("helper", std::string("request accepted: action=") + action +
                                                " editorUid=" + std::to_string(console.st_uid) +
                                                " pid=" + std::to_string(getpid()));
            dispatch_async(work, ^{
                @autoreleasepool {
                    try {
                        struct stat activeConsole{};
                        if (stat("/dev/console", &activeConsole) ||
                            activeConsole.st_uid != console.st_uid)
                            throw std::runtime_error(
                                "The active user changed. Retry audio maintenance.");
                        if (status) {
                            respond(audioMaintenanceIdentityStatus(), true);
                        } else {
                            verifyAudioPayload("/Applications/LoopZ.app");
                            AppLog::shared().info("helper", "app payload verified; starting file "
                                                            "transaction");
                            const auto result = maintainAudioComponents("/Applications/LoopZ.app",
                                                                        activate, console.st_uid);
                            AppLog::shared().log(
                                [result[@"ok"] isEqual:@YES] ? LogLevel::Info : LogLevel::Error,
                                "helper",
                                "maintenance finished: " + describeMaintenanceResult(result));
                            respond(result, true);
                        }
                    } catch (const std::exception& error) {
                        AppLog::shared().error("helper",
                                               std::string("maintenance failed: ") + error.what());
                        respond(audioMaintenanceFailureResult(error), true);
                    }
                    // Exit only after the reply is sent. The next request loads the
                    // helper from the current signed app, including after updates.
                    const auto idleGeneration = generation->fetch_add(1) + 1;
                    busy->store(false);
                    xpc_connection_send_barrier(peer, ^{
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), queue, ^{
                            if (!busy->load() && generation->load() == idleGeneration)
                                exit(0);
                        });
                    });
                }
            });
        });
        xpc_connection_activate(peer);
    });
    xpc_connection_activate(listener);
    dispatch_main();
}
} // namespace loopz::macos
