#pragma once

#include "session.hpp"
#include <atomic>
#include <chrono>
#include <filesystem>
#include <functional>
#include <vector>
#include <stdexcept>

namespace loopz::macos {
struct SessionCommandResult {
    int exitCode;
    std::string output;
    std::string launchMechanism{"posix-spawn-inherited"};
};
enum class SessionCommandOutput { Combined, StandardOutput };
enum class SessionCommandResponsibility { Inherit, Disclaim };
enum class SessionCommandBudget { Ordinary, AudioInitialization };
enum class SessionCommandFailure { Cancelled, TimedOut, InvalidResponse, LaunchFailed };
class SessionCommandError : public std::runtime_error {
  public:
    SessionCommandFailure failure;
    bool launched;
    SessionCommandError(SessionCommandFailure value, const char* message, bool didLaunch = false)
        : std::runtime_error(message), failure(value), launched(didLaunch) {}
};
// Cancellation terminates only this invocation's unreaped child. Normal
// session commands retain their five-second limit; explicit consent may wait.
SessionCommandResult
sessionCommand(const std::vector<std::string>& arguments,
               std::chrono::milliseconds timeout = std::chrono::seconds(5),
               const std::atomic<bool>* running = nullptr,
               SessionCommandOutput output = SessionCommandOutput::Combined,
               size_t maximumOutputBytes = 65536,
               SessionCommandResponsibility responsibility = SessionCommandResponsibility::Inherit,
               SessionCommandBudget budget = SessionCommandBudget::Ordinary,
               // Native fixture seam: at most five seconds to become ready,
               // then apply timeout. Production callers leave this empty.
               const std::function<bool()>& ready = {});
struct SessionPaths {
    std::filesystem::path engine, document, directory;
    std::string label, service;
    std::filesystem::path legacyEngine{};    // Native fixtures may supply a private legacy path.
    std::filesystem::path preferredEngine{}; // The matching preferred path for inspect fixtures.
};
// Explicit paths are dependency injection for isolated fixtures. The desktop
// and login helper expose no endpoint, path or command overrides. The optional
// inspect command and legacy path are native-only seams for isolated inspect fixtures.
using SessionInspectCommand = std::function<SessionCommandResult(const std::vector<std::string>&)>;
std::unique_ptr<SessionHost> makeSessionHost(SessionPaths paths,
                                             const std::string& engineRequirement,
                                             SessionInspectCommand inspectCommand = {});
// Shared account launch factory, also used by private malformed-job fixtures.
std::unique_ptr<SessionHost> makeAccountSessionHost(SessionPaths paths,
                                                    const std::string& engineRequirement,
                                                    SessionInspectCommand inspectCommand = {});
} // namespace loopz::macos
