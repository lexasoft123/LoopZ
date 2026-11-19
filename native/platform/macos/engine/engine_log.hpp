#pragma once

// Engine log file helpers (no Foundation, no audio): bounded rotation of the
// launchd-redirected engine.log, and the status-line throttle. Both run on
// control/background threads only; nothing here is called from a realtime path.

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <thread>
#include <string>

#include <sys/stat.h>
#include <unistd.h>
#include <cstdio>
#include <fcntl.h>

namespace loopz::macos {

// Rotates `path` when it is larger than `capBytes`, keeping `generations` files
// in total (the live file plus path.1 ... path.<generations-1>). Returns true if
// it rotated; the caller must then reopen `path`.
inline bool rotateEngineLog(const std::string& path, off_t capBytes, int generations) {
    struct stat info{};
    if (lstat(path.c_str(), &info) || info.st_size <= capBytes || generations < 2)
        return false;
    unlink((path + "." + std::to_string(generations - 1)).c_str());
    for (int index = generations - 1; index >= 2; --index)
        rename((path + "." + std::to_string(index - 1)).c_str(),
               (path + "." + std::to_string(index)).c_str());
    return rename(path.c_str(), (path + ".1").c_str()) == 0;
}

// Owns the engine.log path and the rotate/reopen state. It is heap-allocated and
// shared with the rotation thread, so nothing refers to a dead stack frame.
// `open` returns a descriptor for the live path (or -1); `install` points the
// process's stdout/stderr at it. Both are injectable so failures are testable.
class EngineLogFile {
  public:
    using Open = std::function<int(const std::string& path)>;
    using Install = std::function<void(int fd)>;
    EngineLogFile(std::string path, off_t capBytes, int generations, Open open, Install install)
        : path_(std::move(path)), cap_(capBytes), generations_(generations), open_(std::move(open)),
          install_(std::move(install)) {}

    // Startup: rotate an oversized file, then open and install. False if no
    // descriptor could be installed (stdout/stderr are then left alone).
    bool start() {
        std::lock_guard lock(mutex_);
        rotateEngineLog(path_, cap_, generations_);
        return reopenLocked();
    }
    // One rotation tick (rotation thread). A pending reopen is retried first, so
    // a failed open never leaves output going to a renamed file for good.
    void tick() {
        std::lock_guard lock(mutex_);
        if (pending_) {
            if (reopenLocked())
                pending_ = false;
            return;
        }
        if (!rotateEngineLog(path_, cap_, generations_))
            return;
        if (reopenLocked())
            return;
        // Could not open a new live file: put the old one back under the live
        // name so the path never goes missing. If even that fails, retry the
        // reopen on every tick until it works.
        if (rename((path_ + ".1").c_str(), path_.c_str()) != 0)
            pending_ = true;
    }
    bool pendingReopen() const {
        std::lock_guard lock(mutex_);
        return pending_;
    }
    const std::string& path() const {
        return path_;
    }

  private:
    bool reopenLocked() {
        const int fd = open_(path_);
        if (fd < 0)
            return false;
        install_(fd);
        return true;
    }
    const std::string path_;
    const off_t cap_;
    const int generations_;
    const Open open_;
    const Install install_;
    mutable std::mutex mutex_;
    bool pending_{false};
};

// A joinable ticker for the rotation thread (the Engine never stops it; tests do).
class EngineLogRotation {
  public:
    EngineLogRotation(std::shared_ptr<EngineLogFile> file, std::chrono::milliseconds interval)
        : file_(std::move(file)), thread_([this, interval] {
              std::unique_lock lock(mutex_);
              while (!wake_.wait_for(lock, interval, [this] {
                  return stop_;
              })) {
                  lock.unlock();
                  file_->tick();
                  lock.lock();
              }
          }) {}
    ~EngineLogRotation() {
        {
            std::lock_guard lock(mutex_);
            stop_ = true;
        }
        wake_.notify_all();
        thread_.join();
    }

  private:
    std::shared_ptr<EngineLogFile> file_;
    std::mutex mutex_;
    std::condition_variable wake_;
    bool stop_{false};
    std::thread thread_;
};

// The Engine reports its full status once a second. In the log file only a change
// of state, or a heartbeat every `heartbeatMs`, is worth a line.
class StatusLogThrottle {
  public:
    explicit StatusLogThrottle(uint64_t heartbeatMs = 60000) : heartbeatMs_(heartbeatMs) {}
    bool due(const std::string& stateKey, uint64_t nowMs) {
        if (started_ && stateKey == key_ && nowMs - last_ < heartbeatMs_)
            return false;
        started_ = true;
        key_ = stateKey;
        last_ = nowMs;
        return true;
    }

  private:
    uint64_t heartbeatMs_;
    uint64_t last_{0};
    bool started_{false};
    std::string key_;
};

} // namespace loopz::macos
