#pragma once

#include "session_host.hpp"
#include <loopz/macos/permissions.hpp>
#include <functional>
#ifdef __OBJC__
@class NSDictionary, NSString;
#endif

namespace loopz::macos {
// A blocking, bounded control operation. The desktop schedules it separately
// from normal editor traffic and invokes it only for an explicit user request.
using MicrophoneSetup = std::function<PermissionRequest(const std::atomic<bool>& running)>;
PermissionRequest decodeMicrophoneSetup(const SessionCommandResult& response);
MicrophoneSetup productionMicrophoneSetup();
#ifdef __OBJC__
// Explicit editor request only; exact target sealed payload. Result contains
// kind/status/detail/launchMechanism. Never selects the installed legacy Engine.
using MigrationConsentRequest =
    std::function<NSDictionary*(NSString* kind, const std::atomic<bool>& running)>;
NSDictionary* decodeMigrationConsent(NSString* kind, const SessionCommandResult& response);
using MigrationConsentValidate =
    std::function<void(const std::filesystem::path&, const std::string&)>;
using MigrationConsentCommand =
    std::function<SessionCommandResult(const std::vector<std::string>&, std::chrono::milliseconds,
                                       const std::atomic<bool>&, SessionCommandResponsibility)>;
// Native-only fixture seams. Paths, requirements, mode and responsibility are
// fixed by the implementation; neither the page nor environment can set them.
MigrationConsentRequest makeMigrationConsentRequest(MigrationConsentValidate validate,
                                                    MigrationConsentCommand command);
std::unique_ptr<SessionHost> makeMigrationConsentHost(const std::filesystem::path& path,
                                                      const std::string& requirement);
MigrationConsentRequest productionMigrationConsentRequest();
#endif
} // namespace loopz::macos
