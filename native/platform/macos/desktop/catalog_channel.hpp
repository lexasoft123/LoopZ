#pragma once
#include <chrono>
#include <string>
#include <string_view>
#include <vector>
#include <functional>
#include <stdexcept>
#include <sys/types.h>

namespace loopz::macos {
struct CatalogChannelTimeout : std::runtime_error {
    CatalogChannelTimeout() : std::runtime_error("The catalog checker response timed out.") {}
};
// One private, framed child channel. Only the maintenance adapter selects the
// executable; no application request can supply a command or descriptor.
class CatalogChannel {
  public:
    explicit CatalogChannel(const std::vector<std::string>& arguments,
                            std::chrono::milliseconds timeout = std::chrono::seconds(20));
    ~CatalogChannel();
    CatalogChannel(const CatalogChannel&) = delete;
    CatalogChannel& operator=(const CatalogChannel&) = delete;
    std::string exchange(std::string_view request);
    std::string exchange(std::string_view request, std::chrono::milliseconds timeout);
    std::chrono::milliseconds
    awaitReady(std::chrono::milliseconds budget,
               const std::function<void(std::chrono::milliseconds)>& progress = {},
               std::chrono::milliseconds interval = std::chrono::seconds(15));
    void cancel() noexcept {
        failed_ = true;
        stop();
    }

  private:
    void stop() noexcept;
    pid_t child_{-1};
    int input_{-1}, output_{-1};
    std::chrono::milliseconds timeout_;
    std::vector<std::string> arguments_;
    std::string pending_, response_, readiness_;
    size_t sent_{0};
    bool ready_{false};
    bool failed_{false};
    std::chrono::milliseconds readyElapsed_{0};
};
} // namespace loopz::macos
