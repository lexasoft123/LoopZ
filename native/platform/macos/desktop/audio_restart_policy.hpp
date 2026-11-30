#pragma once
#include <string>
#include <cstdint>
#include <sys/types.h>
#include <chrono>
#include <string_view>
#include <set>
#include <optional>
#include <algorithm>
#include <mach/mach_time.h>

namespace loopz::macos {
inline uint64_t audioMachMilliseconds(uint64_t ticks, uint32_t numer, uint32_t denom) {
    return static_cast<uint64_t>(static_cast<long double>(ticks) * numer / denom / 1000000);
}
inline uint64_t audioProductionDeferralNow() {
    mach_timebase_info_data_t scale{};
    mach_timebase_info(&scale);
    return audioMachMilliseconds(mach_continuous_time(), scale.numer, scale.denom);
}
inline constexpr std::string_view airPlaySigningRequirement =
    "identifier \"com.apple.AirPlayXPCHelper\" and anchor apple";
inline bool airPlayLaunchdMatches(std::string_view output, pid_t pid) {
    std::set<std::string> fields;
    int depth = 0;
    while (!output.empty()) {
        const auto end = output.find('\n');
        auto line = output.substr(0, end);
        const auto first = line.find_first_not_of(" \t\r");
        line = first == line.npos ? std::string_view{} : line.substr(first);
        const auto last = line.find_last_not_of(" \t\r");
        if (last != line.npos)
            line = line.substr(0, last + 1);
        if (!depth && line != "system/com.apple.AirPlayXPCHelper = {")
            return false;
        if (depth == 1 && line.find(" = ") != line.npos && !line.ends_with('{'))
            if (!fields.insert(std::string(line)).second)
                return false;
        for (char c : line)
            depth += (c == '{') - (c == '}');
        if (end == output.npos)
            break;
        output.remove_prefix(end + 1);
        if (!depth)
            break;
    }
    return fields.contains("state = running") &&
           fields.contains(
               "path = /System/Library/LaunchDaemons/com.apple.AirPlayXPCHelper.plist") &&
           fields.contains("program = /usr/libexec/AirPlayXPCHelper") &&
           fields.contains("pid = " + std::to_string(pid));
}
inline std::chrono::milliseconds audioClientInitialization(std::chrono::milliseconds readyElapsed) {
    using namespace std::chrono_literals;
    return std::max(60000ms, std::clamp(readyElapsed, 0ms, 600000ms) * 3 / 2 + 10s);
}
// Each new HAL client pays its own initialization cost; remaining time is a cap,
// never an inverse estimate of that cost. The child orphan limit is 660 seconds.
inline std::chrono::milliseconds audioChildBudget(std::chrono::milliseconds readyElapsed,
                                                  std::chrono::milliseconds remainingRequest,
                                                  std::chrono::milliseconds useful) {
    using namespace std::chrono_literals;
    return std::max(0ms, std::min({audioClientInitialization(readyElapsed) + useful + 10s,
                                   remainingRequest, 660000ms}));
}
inline std::chrono::milliseconds audioMinimumAfterSignal(std::chrono::milliseconds readyElapsed) {
    using namespace std::chrono_literals;
    // The old, possibly polluted HAL is not a post-AirPlay-reset predictor.
    (void)readyElapsed;
    return 20s + 60s + 3 * audioChildBudget(0ms, 840s, 25s) + 15s;
}
struct AirPlayRestartProcess {
    pid_t pid{};
    uid_t uid{};
    uint64_t seconds{}, microseconds{};
    std::string path;
    bool applePlatform{false}, launchdOwned{false};
    bool operator==(const AirPlayRestartProcess&) const = default;
};
inline bool airPlayRestartAllowed(const AirPlayRestartProcess& process) {
    return process.pid > 1 && process.uid == 0 && process.seconds > 0 &&
           process.microseconds < 1000000 && process.path == "/usr/libexec/AirPlayXPCHelper" &&
           process.applePlatform && process.launchdOwned;
}
struct AirPlayObservation {
    AirPlayRestartProcess process, rechecked;
    bool signatureValid{false};
    unsigned dynamicFlags{0};
    std::string launchd;
};
inline std::optional<AirPlayRestartProcess> checkedAirPlayObservation(const AirPlayObservation& o,
                                                                      unsigned platformMask) {
    if (o.process != o.rechecked)
        return {};
    auto process = o.process;
    process.applePlatform = o.signatureValid && (o.dynamicFlags & platformMask);
    process.launchdOwned = airPlayLaunchdMatches(o.launchd, process.pid);
    return airPlayRestartAllowed(process) ? std::optional(process) : std::nullopt;
}
} // namespace loopz::macos
