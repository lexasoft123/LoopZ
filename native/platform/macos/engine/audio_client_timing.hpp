#pragma once
#include <cstdint>
#include <atomic>
#include <thread>
#include <poll.h>
#include <sys/stat.h>
#include <unistd.h>

namespace loopz::macos {
// Validation's stdin is an inherited liveness pipe. It survives exec/asuser/
// sudo's closing of nonstandard descriptors; ordinary CLI stdin is unchanged.
class AudioClientParentWatch {
  public:
    explicit AudioClientParentWatch(bool enabled) {
        struct stat info{};
        enabled_ = enabled && !fstat(STDIN_FILENO, &info) && S_ISFIFO(info.st_mode);
        if (enabled_)
            thread_ = std::thread([this] {
                while (running_.load()) {
                    check();
                    usleep(100000);
                }
            });
    }
    void check() const {
        if (!enabled_)
            return;
        pollfd p{STDIN_FILENO, POLLIN | POLLHUP, 0};
        if (poll(&p, 1, 0) > 0 && (p.revents & (POLLHUP | POLLERR | POLLNVAL)))
            _exit(125);
    }
    ~AudioClientParentWatch() {
        running_.store(false);
        if (thread_.joinable())
            thread_.join();
    }

  private:
    bool enabled_{false};
    std::atomic<bool> running_{true};
    std::thread thread_;
};
// Useful validation starts after HAL initialization. The parent separately
// reaps a client that never finishes initialization within the outer ceiling.
class AudioClientValidationWindow {
  public:
    AudioClientValidationWindow(uint64_t spawned, uint64_t duration, uint64_t initBudget)
        : spawned_(spawned), duration_(duration), outer_(initBudget + duration) {}
    void coreAudioReady(uint64_t now) {
        ready_ = now;
        initialized_ = true;
    }
    bool expired(uint64_t now) const {
        return now - spawned_ >= outer_ || (initialized_ && now - ready_ >= duration_);
    }
    bool initialized() const {
        return initialized_;
    }

  private:
    uint64_t spawned_, duration_, outer_, ready_{0};
    bool initialized_{false};
};
} // namespace loopz::macos
