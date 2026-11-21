// The production factories that would LAUNCH the installed Engine, run a command, or probe
// the real installation, defined here to hard-exit 70 in the migration smoke binary.
//
// The real session_host.mm and session_process.cpp (launchctl, posix_spawn, signature
// checks) are not linked at all: every symbol they define is defined below, so the linker
// never pulls them. microphone_setup.mm and installation_setup.mm ARE linked (their decoder
// and probe logic is under test) through real_*.mm, with only their launching factories
// renamed so these definitions are the only way to reach the original names.
#include "../../../native/platform/macos/desktop/installation_setup.hpp"
#include "../../../native/platform/macos/desktop/microphone_setup.hpp"
#include "../../../native/platform/macos/desktop/session_host.hpp"

[[noreturn]] void smokeEdgeDenied(const char* what);

namespace loopz::macos {
SessionCommandResult sessionCommand(const std::vector<std::string>&, std::chrono::milliseconds,
                                    const std::atomic<bool>*, SessionCommandOutput, size_t,
                                    SessionCommandResponsibility) {
    smokeEdgeDenied("sessionCommand (launches a process)");
}
std::unique_ptr<SessionHost> makeSessionHost(SessionPaths, const std::string&,
                                             SessionInspectCommand) {
    smokeEdgeDenied("makeSessionHost (the real session host)");
}
std::unique_ptr<SessionHost> makeAccountSessionHost(SessionPaths, const std::string&,
                                                    SessionInspectCommand) {
    smokeEdgeDenied("makeAccountSessionHost (the real session host)");
}
std::unique_ptr<SessionHost> productionSessionHost() {
    smokeEdgeDenied("productionSessionHost()");
}
std::unique_ptr<SessionHost> productionSessionHost(const std::filesystem::path&) {
    smokeEdgeDenied("productionSessionHost(engine)");
}
std::unique_ptr<SessionHost> productionSessionHost(const std::filesystem::path&,
                                                   const std::string&) {
    smokeEdgeDenied("productionSessionHost(engine, requirement)");
}
MigrationConsentRequest productionMigrationConsentRequest() {
    smokeEdgeDenied("productionMigrationConsentRequest (validates and launches the installed "
                    "Engine; the injected ops.consent must be used)");
}
MicrophoneSetup productionMicrophoneSetup() {
    smokeEdgeDenied("productionMicrophoneSetup (launches the installed Engine)");
}
InstallationProbe productionInstallationProbe() {
    smokeEdgeDenied("productionInstallationProbe (probes the real installation; the injected "
                    "probe must be used)");
}
} // namespace loopz::macos
