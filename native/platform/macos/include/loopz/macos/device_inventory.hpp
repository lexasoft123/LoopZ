#pragma once

#import <Foundation/Foundation.h>
#include <zcore/device/audio_host.h>
#include <functional>
#include <memory>
#include <string_view>
#include <stdexcept>
#include <vector>
#include <utility>

namespace loopz::macos {
// Writers must distinguish a preflight failure from an attempted write whose
// effects need re-reading. Ordinary exceptions mean no write was attempted.
struct DeviceBufferValueChanged : std::runtime_error {
    using std::runtime_error::runtime_error;
};
struct DeviceBufferWriteFailure : std::runtime_error {
    bool mayHaveChanged;
    DeviceBufferWriteFailure(const char* message, bool changed)
        : std::runtime_error(message), mayHaveChanged(changed) {}
};
struct DeviceBufferRequest {
    std::string uid;
    uint32_t expectedFrames, frames;
};
DeviceBufferRequest decodeDeviceBufferRequest(std::string_view request);
// A serial background owner. Native discovery is notification-driven and caches
// each device until its metadata changes; snapshots never poll Core Audio.
// Discovery failure must not invalidate the engine
// connection or erase the last known endpoint names.
class DeviceInventory {
  public:
    enum class DiscoveryMode { Automatic, Synchronous, Background };
    enum class SafetyRefresh { Disabled, DesktopIdle };
    using Provider = std::function<singz::AudioHostInventory()>;
    using BufferWriter = std::function<void(const std::string&, uint32_t, uint32_t)>;
    // Automatic uses background discovery for native metadata and synchronous
    // discovery for injected providers. A background provider must own its
    // captures and support a simultaneous explicit buffer-validation read.
    explicit DeviceInventory(Provider provider = {}, BufferWriter bufferWriter = {},
                             DiscoveryMode mode = DiscoveryMode::Automatic,
                             SafetyRefresh safety = SafetyRefresh::Disabled);
    NSDictionary* snapshot(uint64_t nowMilliseconds);
    void invalidate() noexcept;
    // Explicit user action only. Fresh metadata and expectedFrames prevent a
    // stale settings view from overwriting a newer shared-device selection.
    std::string applyBufferRequest(std::string_view request);
    void validateBufferFrames(const std::string& uid, uint32_t expectedFrames, uint32_t frames);
    void setBufferFrames(const std::string& uid, uint32_t expectedFrames, uint32_t frames);

  private:
    struct AsyncDiscovery;
    std::shared_ptr<AsyncDiscovery> async_;
    struct Discovery {
        singz::AudioHostInventory inventory;
        bool retryNeeded{false};
        std::vector<std::pair<std::string, std::string>> pending;
    };
    std::function<Discovery()> provider_;
    std::function<void()> nativeInvalidate_;
    std::function<uint64_t()> restartGeneration_;
    std::function<bool()> safetyMismatch_;
    std::function<void(const std::string&, uint32_t, uint32_t)> nativeBufferValidator_;
    uint64_t observedRestart_{0}, safetyAt_{0};
    bool safetyEnabled_{false};
    std::function<void(const std::string&)> nativeInvalidateTarget_;
    void bufferChanged(const std::string& uid);
    void scheduleRefresh(bool discardInFlight = false) noexcept;
    uint64_t refreshRevision_{0};
    void recordDiscovery(uint64_t now, bool failed) noexcept;
    uint64_t retryAt_{0}, retryDelay_{2000};
    BufferWriter bufferWriter_;
    NSDictionary* cached_{nil};
    bool dirty_{true}, cacheUsableDuringRefresh_{true};
    std::function<uint64_t()> changeGeneration_;
    uint64_t observedChanges_{0};
};
} // namespace loopz::macos
