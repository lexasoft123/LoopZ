#pragma once

#include <chrono>
#include <functional>
#include <string>

namespace loopz::macos {

enum class MicrophonePermission { NotDetermined, Authorized, Denied, Restricted, Unknown };
MicrophonePermission microphonePermission() noexcept;
const char* permissionName(MicrophonePermission permission) noexcept;

struct PermissionRequest {
    MicrophonePermission status;
    bool requested;
    bool completed;
};

// Main/control thread only. Does not open any audio device. First-time setup
// activates the helper and pumps its main loop while macOS owns the consent UI.
PermissionRequest requestMicrophonePermission(std::chrono::seconds timeout);

enum class ConsentCommand { None, Invalid, Status, Microphone, ApplicationCapture, TestSource };
// Recognized consent modes accept exactly one argument, before any routing IO.
ConsentCommand consentCommand(int argc, const char* const* argv) noexcept;
enum class ApplicationCapturePermission { Authorized, Denied, Unverified };
const char* permissionName(ApplicationCapturePermission permission) noexcept;
struct ApplicationCaptureEvidence {
    bool tapStarted{}, sourceStarted{}, knownSignal{}, denied{};
};
ApplicationCapturePermission
applicationCapturePermission(ApplicationCaptureEvidence evidence) noexcept;
struct ApplicationCaptureRequest {
    ApplicationCaptureEvidence evidence;
    std::string detail;
};
// Fixture seam: only a known signal after a started muted tap and source proves
// authorization. Successful tap creation or restored graphs do not.
struct ApplicationCaptureProbe {
    std::function<bool()> startMutedTap, startSource, receiveKnownSignal, denied;
};
ApplicationCaptureEvidence verifyApplicationCapture(const ApplicationCaptureProbe& probe);
ApplicationCaptureRequest verifyApplicationCapture();
int applicationCaptureTestSource();
// Short-lived proof belonging only to the process that performed verification.
ApplicationCapturePermission liveApplicationCapturePermission() noexcept;
void recordApplicationCaptureProof(ApplicationCaptureEvidence evidence) noexcept;
} // namespace loopz::macos
