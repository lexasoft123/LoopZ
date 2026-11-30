#include "engine_location.hpp"
#include "microphone_setup.hpp"
#import <Foundation/Foundation.h>
#include <stdexcept>

namespace loopz::macos {
PermissionRequest decodeMicrophoneSetup(const SessionCommandResult& response) {
    auto* data = [NSData dataWithBytes:response.output.data() length:response.output.size()];
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    const auto invalid = [] {
        throw std::runtime_error("The microphone request returned an invalid response.");
    };
    if (![value isKindOfClass:NSDictionary.class] || [value count] != 3)
        invalid();
    for (NSString* name in @[ @"requested", @"requestCompleted" ])
        if (![value[name] isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)value[name]) != CFBooleanGetTypeID())
            invalid();
    NSString* name = value[@"microphone"];
    if (![name isKindOfClass:NSString.class])
        invalid();
    MicrophonePermission permission;
    if ([name isEqual:@"authorized"])
        permission = MicrophonePermission::Authorized;
    else if ([name isEqual:@"denied"])
        permission = MicrophonePermission::Denied;
    else if ([name isEqual:@"restricted"])
        permission = MicrophonePermission::Restricted;
    else if ([name isEqual:@"not-determined"])
        permission = MicrophonePermission::NotDetermined;
    else if ([name isEqual:@"unknown"])
        permission = MicrophonePermission::Unknown;
    else {
        invalid();
        return {};
    }
    const bool requested = [value[@"requested"] boolValue];
    const bool completed = [value[@"requestCompleted"] boolValue];
    if ((completed && !requested) ||
        response.exitCode != (permission == MicrophonePermission::Authorized ? 0 : 1))
        invalid();
    return {permission, requested, !requested || completed};
}

MicrophoneSetup productionMicrophoneSetup() {
    return [](const std::atomic<bool>& running) {
        // Reuse the fixed Developer ID identity/capability validation. Neither
        // the page nor the environment chooses a bundle, executable or argument.
        const auto path = readEnginePath();
        auto host = productionSessionHost(path);
        host->validateEngine();
        return decodeMicrophoneSetup(sessionCommand(
            {(path / "Contents/MacOS/LoopZ Engine").string(), "--request-microphone"},
            // Foreground Cocoa diagnostics must not contaminate stdout's JSON.
            std::chrono::seconds(65), &running, SessionCommandOutput::StandardOutput, 65536,
            SessionCommandResponsibility::Disclaim));
    };
}

NSDictionary* decodeMigrationConsent(NSString* kind, const SessionCommandResult& response) {
    if (response.launchMechanism != "posix-spawn-disclaimed")
        throw std::runtime_error("The consent launch did not disclaim responsibility.");
    NSString* status = @"unverified";
    NSString* detail = @"Engine consent verification completed.";
    if ([kind isEqual:@"microphone"]) {
        const auto result = decodeMicrophoneSetup(response);
        status = result.requested && !result.completed               ? @"timeout"
                 : result.status == MicrophonePermission::Authorized ? @"authorized"
                 : result.status == MicrophonePermission::Denied ||
                         result.status == MicrophonePermission::Restricted
                     ? @"denied"
                     : @"unverified";
    } else if ([kind isEqual:@"applicationCapture"]) {
        auto* data = [NSData dataWithBytes:response.output.data() length:response.output.size()];
        id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        const auto invalid = [] {
            throw std::runtime_error("Invalid application capture consent response.");
        };
        if (![value isKindOfClass:NSDictionary.class] || [value count] != 7 ||
            ![value[@"version"] isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)value[@"version"]) == CFBooleanGetTypeID() ||
            ![value[@"version"] isEqual:@1] ||
            ![value[@"applicationCapture"] isKindOfClass:NSString.class] ||
            ![value[@"detail"] isKindOfClass:NSString.class])
            invalid();
        for (NSString* name in @[ @"tapStarted", @"sourceStarted", @"knownSignal", @"denied" ])
            if (![value[name] isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)value[name]) != CFBooleanGetTypeID())
                invalid();
        // BOOL is `signed char` on x86_64 and `bool` on arm64: convert explicitly.
        const ApplicationCaptureEvidence evidence{
            static_cast<bool>([value[@"tapStarted"] boolValue]),
            static_cast<bool>([value[@"sourceStarted"] boolValue]),
            static_cast<bool>([value[@"knownSignal"] boolValue]),
            static_cast<bool>([value[@"denied"] boolValue])};
        status = @(permissionName(applicationCapturePermission(evidence)));
        detail = value[@"detail"];
        if (![value[@"applicationCapture"] isEqual:status] ||
            response.exitCode != ([status isEqual:@"authorized"] ? 0 : 1) ||
            (evidence.sourceStarted && !evidence.tapStarted) ||
            (evidence.knownSignal && !evidence.sourceStarted))
            invalid();
    } else {
        throw std::invalid_argument("Unknown migration consent kind.");
    }
    return @{
        @"kind" : kind,
        @"status" : status,
        @"detail" : detail,
        @"launchMechanism" : @(response.launchMechanism.c_str())
    };
}

MigrationConsentRequest makeMigrationConsentRequest(MigrationConsentValidate validate,
                                                    MigrationConsentCommand command) {
    return [validate = std::move(validate), command = std::move(command)](
               NSString* kind, const std::atomic<bool>& running) -> NSDictionary* {
        const auto reply = [&](NSString* status, NSString* detail,
                               NSString* mechanism = @"not-launched") {
            return @{
                @"kind" : kind ?: @"",
                @"status" : status,
                @"detail" : detail,
                @"launchMechanism" : mechanism
            };
        };
        if (![kind isEqual:@"microphone"] && ![kind isEqual:@"applicationCapture"])
            return reply(@"unverified", @"Unknown migration consent kind.");
        if (!running.load())
            return reply(@"cancelled", @"The consent request was cancelled.");
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(65);
        bool issuingConsent = false;
        try {
            const std::filesystem::path path =
                "/Applications/LoopZ.app/Contents/Resources/AudioComponents/LoopZ Engine.app";
            // Elsewhere the recognition pin accepts both identities. Here ONLY
            // the target Developer ID Engine can obtain preflight consent.
            constexpr auto requirement =
                "identifier \"" LOOPZ_ID_TARGET_BUNDLES_ENGINE
                "\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] "
                "exists"
                " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
                " and certificate leaf[subject.OU] = \"" LOOPZ_ID_TARGET_TEAM_ID "\"";
            validate(path, requirement);
            if (!running.load())
                return reply(@"cancelled", @"The consent request was cancelled.");
            const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - std::chrono::steady_clock::now());
            if (remaining <= std::chrono::milliseconds::zero())
                return reply(@"timeout", @"The consent request timed out.");
            issuingConsent = true;
            const auto response =
                command({(path / "Contents/MacOS/LoopZ Engine").string(),
                         [kind isEqual:@"microphone"] ? "--request-microphone"
                                                      : "--verify-application-capture"},
                        remaining, running, SessionCommandResponsibility::Disclaim);
            try {
                return decodeMigrationConsent(kind, response);
            } catch (const std::exception& error) {
                return reply(@"unverified", @(error.what()), @(response.launchMechanism.c_str()));
            }
        } catch (const SessionCommandError& error) {
            if (!issuingConsent)
                return reply(@"engine-unavailable", @(error.what()));
            return reply(error.failure == SessionCommandFailure::Cancelled  ? @"cancelled"
                         : error.failure == SessionCommandFailure::TimedOut ? @"timeout"
                                                                            : @"engine-unavailable",
                         @(error.what()),
                         error.launched ? @"posix-spawn-disclaimed" : @"not-launched");
        } catch (const std::exception& error) {
            return reply(@"engine-unavailable", @(error.what()));
        }
    };
}
std::unique_ptr<SessionHost> makeMigrationConsentHost(const std::filesystem::path& path,
                                                      const std::string& requirement) {
    return productionSessionHost(path, requirement);
}
MigrationConsentRequest productionMigrationConsentRequest() {
    return makeMigrationConsentRequest(
        [](const auto& path, const auto& requirement) {
            auto host = makeMigrationConsentHost(path, requirement);
            host->validateEngine();
        },
        [](const auto& arguments, auto timeout, const auto& running, auto responsibility) {
            return sessionCommand(arguments, timeout, &running,
                                  SessionCommandOutput::StandardOutput, 65536, responsibility);
        });
}
} // namespace loopz::macos
