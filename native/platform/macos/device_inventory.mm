#include "include/loopz/macos/identity_recognition.hpp"
#include <loopz/macos/device_inventory.hpp>
#include <loopz/macos/driver_protocol.hpp>
#include <CoreAudio/CoreAudio.h>
#include <algorithm>
#include <stdexcept>
#include <cmath>
#include <limits>
#include <mutex>
#include <optional>
#include <atomic>
#include <map>
#include <set>
#include <thread>

namespace loopz::macos {
namespace {
template <class T>
bool read(AudioObjectID object, AudioObjectPropertySelector selector, T& value,
          AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    const AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
    UInt32 bytes = sizeof(value);
    return !AudioObjectGetPropertyData(object, &address, 0, nullptr, &bytes, &value) &&
           bytes == sizeof(value);
}
std::string stringProperty(AudioObjectID object, AudioObjectPropertySelector selector) {
    CFStringRef value = nullptr;
    if (!read(object, selector, value) || !value)
        throw std::runtime_error("Audio device metadata is unavailable");
    NSString* owned = CFBridgingRelease(value);
    if (![owned isKindOfClass:NSString.class] || !owned.UTF8String)
        throw std::runtime_error("Audio device metadata is invalid");
    return owned.UTF8String;
}
uint32_t channelCount(AudioObjectID object, AudioObjectPropertyScope scope) {
    const AudioObjectPropertyAddress address{kAudioDevicePropertyStreamConfiguration, scope,
                                             kAudioObjectPropertyElementMain};
    UInt32 bytes = 0;
    if (!AudioObjectHasProperty(object, &address))
        return 0;
    if (AudioObjectGetPropertyDataSize(object, &address, 0, nullptr, &bytes))
        throw std::runtime_error("Audio device channel metadata is unavailable");
    if (bytes < offsetof(AudioBufferList, mBuffers) || bytes > 1024 * 1024)
        throw std::runtime_error("Audio device channel metadata exceeds its bound");
    std::vector<uint64_t> storage((bytes + sizeof(uint64_t) - 1) / sizeof(uint64_t));
    const auto capacity = bytes;
    if (AudioObjectGetPropertyData(object, &address, 0, nullptr, &bytes, storage.data()) ||
        bytes > capacity || bytes < offsetof(AudioBufferList, mBuffers))
        throw std::runtime_error("Audio device channel metadata changed");
    const auto* list = reinterpret_cast<const AudioBufferList*>(storage.data());
    if (list->mNumberBuffers > (bytes - offsetof(AudioBufferList, mBuffers)) / sizeof(AudioBuffer))
        throw std::runtime_error("Audio device channel metadata is invalid");
    uint64_t count = 0;
    for (UInt32 index = 0; index < list->mNumberBuffers; ++index)
        count += list->mBuffers[index].mNumberChannels;
    if (count > std::numeric_limits<uint32_t>::max())
        throw std::runtime_error("Audio device channel count exceeds its bound");
    return static_cast<uint32_t>(count);
}
// Listener blocks own only counters, never an inventory or Engine pointer. A late
// notification after removal cannot access a destroyed owner or query hardware.
struct MetadataChanges {
    std::atomic<uint64_t> generation{1}, restarted{0};
};
struct PropertyWatch {
    AudioObjectID object;
    AudioObjectPropertyAddress address;
    AudioObjectPropertyListenerBlock block;
};
class NativeMetadata {
    std::mutex mutex_;
    std::shared_ptr<MetadataChanges> changes_ = std::make_shared<MetadataChanges>();
    std::shared_ptr<std::atomic<uint64_t>> listChanges_ =
        std::make_shared<std::atomic<uint64_t>>(1);
    uint64_t observedList_{0};
    std::atomic<uint64_t> forced_{0};
    uint64_t observedForce_{0}, observedRestart_{0};
    std::atomic<uint64_t> resetListeners_{0};
    std::mutex invalidationMutex_;
    std::set<std::string> invalidatedUids_;
    struct Device {
        std::shared_ptr<std::atomic<uint64_t>> changed = std::make_shared<std::atomic<uint64_t>>(1);
        uint64_t observed{0};
        singz::AudioHostDeviceInfo info;
        bool excluded{false}, watching{false};
        std::vector<PropertyWatch> watches;
    };
    std::map<AudioDeviceID, Device> devices_;
    std::vector<PropertyWatch> systemWatches_;
    AudioDeviceID observedDefaultInput_{0}, observedDefaultOutput_{0};
    void watch(std::vector<PropertyWatch>& watches, AudioObjectID object,
               AudioObjectPropertySelector selector, AudioObjectPropertyScope scope,
               std::shared_ptr<std::atomic<uint64_t>> device = {}) {
        auto changes = changes_;
        const bool restart = object == kAudioObjectSystemObject &&
                             selector == kAudioHardwarePropertyServiceRestarted;
        AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
        AudioObjectPropertyListenerBlock block = ^(UInt32, const AudioObjectPropertyAddress*) {
            if (device)
                device->fetch_add(1);
            if (restart)
                changes->restarted.fetch_add(1);
            changes->generation.fetch_add(1);
        };
        if (!AudioObjectHasProperty(object, &address))
            return;
        if (AudioObjectAddPropertyListenerBlock(
                object, &address, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), block))
            throw std::runtime_error("Audio device change notifications are unavailable");
        watches.push_back({object, address, block});
    }
    static bool privateAggregate(AudioObjectID object) {
        AudioClassID type = 0;
        if (!read(object, kAudioObjectPropertyClass, type))
            throw std::runtime_error("Audio device class is unavailable");
        if (type != kAudioAggregateDeviceClassID)
            return false;
        CFDictionaryRef value = nullptr;
        if (!read(object, kAudioAggregateDevicePropertyComposition, value) || !value)
            throw std::runtime_error("Aggregate device privacy metadata is unavailable");
        NSDictionary* composition = CFBridgingRelease(value);
        if (![composition isKindOfClass:NSDictionary.class] ||
            ![composition[@kAudioAggregateDeviceIsPrivateKey] isKindOfClass:NSNumber.class])
            throw std::runtime_error("Aggregate device privacy metadata is invalid");
        return [composition[@kAudioAggregateDeviceIsPrivateKey] boolValue];
    }
    static void remove(std::vector<PropertyWatch>& watches) {
        for (const auto& item : watches)
            (void)AudioObjectRemovePropertyListenerBlock(
                item.object, &item.address, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                item.block);
        watches.clear();
    }

  public:
    ~NativeMetadata() {
        remove(systemWatches_);
        for (auto& [object, device] : devices_)
            remove(device.watches);
    }
    uint64_t generation() const {
        return changes_->generation.load();
    }
    uint64_t restartGeneration() const noexcept {
        return changes_->restarted.load() + resetListeners_.load();
    }
    // Desktop-only safety check: no device metadata reads or listener churn.
    bool safetyMismatch() {
        std::lock_guard lock(mutex_);
        if (systemWatches_.empty() || restartGeneration() != observedRestart_)
            return true;
        const AudioObjectPropertyAddress address{kAudioHardwarePropertyDevices,
                                                 kAudioObjectPropertyScopeGlobal,
                                                 kAudioObjectPropertyElementMain};
        UInt32 bytes = 0;
        if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, nullptr,
                                           &bytes) ||
            bytes % sizeof(AudioDeviceID) || bytes > 4096 * sizeof(AudioDeviceID))
            return false; // Retry the cheap probe next interval if HAL is unavailable.
        std::vector<AudioDeviceID> objects(bytes / sizeof(AudioDeviceID));
        const auto capacity = bytes;
        if (bytes && (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr,
                                                 &bytes, objects.data()) ||
                      bytes > capacity || bytes % sizeof(AudioDeviceID)))
            return false;
        objects.resize(bytes / sizeof(AudioDeviceID));
        AudioDeviceID input = 0, output = 0;
        if (!read(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice, input) ||
            !read(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, output))
            return false;
        const std::set<AudioDeviceID> present(objects.begin(), objects.end());
        return input != observedDefaultInput_ || output != observedDefaultOutput_ ||
               present.size() != devices_.size() ||
               std::any_of(present.begin(), present.end(), [&](const auto object) {
                   return !devices_.contains(object);
               });
    }
    void invalidate() noexcept {
        forced_.fetch_add(1);
        resetListeners_.fetch_add(1);
    }
    void invalidate(const std::string& uid) {
        std::lock_guard lock(invalidationMutex_);
        invalidatedUids_.insert(uid);
    }
    singz::AudioHostInventory snapshot(bool& retryNeeded,
                                       std::vector<std::pair<std::string, std::string>>& pending) {
        std::lock_guard lock(mutex_);
        retryNeeded = false;
        const auto force = forced_.load();
        const auto restart = restartGeneration();
        if (restart != observedRestart_) {
            remove(systemWatches_);
            for (auto& [object, device] : devices_)
                remove(device.watches);
            devices_.clear();
            observedRestart_ = restart;
        }
        if (systemWatches_.empty()) {
            try {
                for (const auto selector :
                     {kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
                      kAudioHardwarePropertyDefaultOutputDevice,
                      kAudioHardwarePropertyServiceRestarted})
                    watch(systemWatches_, kAudioObjectSystemObject, selector,
                          kAudioObjectPropertyScopeGlobal,
                          selector == kAudioHardwarePropertyDevices ? listChanges_ : nullptr);
            } catch (...) {
                remove(systemWatches_);
                throw;
            }
        }
        // The picker uses counts and buffer facts, not every channel's label.
        // Exclude our virtual devices before inspecting any expensive metadata.
        const AudioObjectPropertyAddress address{kAudioHardwarePropertyDevices,
                                                 kAudioObjectPropertyScopeGlobal,
                                                 kAudioObjectPropertyElementMain};
        const auto listRevision = listChanges_->load();
        UInt32 bytes = 0;
        if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, nullptr,
                                           &bytes) ||
            bytes % sizeof(AudioDeviceID) || bytes > 4096 * sizeof(AudioDeviceID))
            throw std::runtime_error("Audio device catalog is unavailable");
        std::vector<AudioDeviceID> objects(bytes / sizeof(AudioDeviceID));
        const auto capacity = bytes;
        if (bytes && (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr,
                                                 &bytes, objects.data()) ||
                      bytes > capacity || bytes % sizeof(AudioDeviceID)))
            throw std::runtime_error("Audio device catalog changed");
        objects.resize(bytes / sizeof(AudioDeviceID));
        AudioDeviceID defaultInput = 0, defaultOutput = 0;
        (void)read(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice,
                   defaultInput);
        (void)read(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice,
                   defaultOutput);
        observedDefaultInput_ = defaultInput;
        observedDefaultOutput_ = defaultOutput;
        singz::AudioHostInventory result;
        result.devices.reserve(objects.size());
        const std::set<AudioDeviceID> present(objects.begin(), objects.end());
        for (auto it = devices_.begin(); it != devices_.end();) {
            if (!present.contains(it->first)) {
                remove(it->second.watches);
                it = devices_.erase(it);
            } else
                ++it;
        }
        std::set<std::string> invalidated;
        {
            std::lock_guard lock(invalidationMutex_);
            invalidated.swap(invalidatedUids_);
        }
        const bool listChanged = observedList_ != listRevision;
        const bool forced = force != observedForce_;
        // Once the catalog was read, each device owns its pending read state.
        // A bad endpoint must not replay global epochs for healthy endpoints.
        observedList_ = listRevision;
        observedForce_ = force;
        for (const auto object : objects) {
            auto& cached = devices_[object];
            if (forced || invalidated.contains(cached.info.uid))
                cached.changed->fetch_add(1);
            std::string pendingUid = cached.info.uid;
            try {
                std::string admittedUid = cached.info.uid;
                if (!cached.observed || listChanged || cached.observed != cached.changed->load()) {
                    admittedUid = stringProperty(object, kAudioDevicePropertyDeviceUID);
                    if (!cached.info.uid.empty() && admittedUid != cached.info.uid) {
                        remove(cached.watches);
                        cached.watching = false;
                        cached.observed = 0;
                    }
                }
                pendingUid = admittedUid;
                const bool changed = !cached.observed || cached.observed != cached.changed->load();
                if (changed) {
                    const bool excluded =
                        loopz_identity::isLoopZDeviceUid(admittedUid) || privateAggregate(object);
                    if (cached.watching && excluded != cached.excluded) {
                        remove(cached.watches);
                        cached.watching = false;
                        cached.observed = 0;
                    }
                    cached.excluded = excluded;
                }
                if (!cached.watching) {
                    watch(cached.watches, object, kAudioDevicePropertyDeviceUID,
                          kAudioObjectPropertyScopeGlobal, cached.changed);
                    if (!loopz_identity::isLoopZDeviceUid(admittedUid)) {
                        watch(cached.watches, object, kAudioObjectPropertyClass,
                              kAudioObjectPropertyScopeGlobal, cached.changed);
                        watch(cached.watches, object, kAudioAggregateDevicePropertyComposition,
                              kAudioObjectPropertyScopeGlobal, cached.changed);
                    }
                    // Our virtual endpoints and private capture aggregates never
                    // need channel/rate/buffer listeners or input property reads.
                    if (!cached.excluded) {
                        for (const auto selector :
                             std::initializer_list<AudioObjectPropertySelector>{
                                 kAudioObjectPropertyName, kAudioDevicePropertyDeviceIsAlive,
                                 kAudioDevicePropertyNominalSampleRate,
                                 kAudioDevicePropertyBufferFrameSize,
                                 kAudioDevicePropertyBufferFrameSizeRange})
                            watch(cached.watches, object, selector, kAudioObjectPropertyScopeGlobal,
                                  cached.changed);
                        for (const auto scope :
                             {kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput})
                            watch(cached.watches, object, kAudioDevicePropertyStreamConfiguration,
                                  scope, cached.changed);
                    }
                }
                cached.watching = true;
                const auto revision = cached.changed->load();
                if (cached.observed != revision) {
                    singz::AudioHostDeviceInfo device;
                    device.uid = cached.excluded
                                     ? admittedUid
                                     : stringProperty(object, kAudioDevicePropertyDeviceUID);
                    if (!cached.excluded) {
                        UInt32 alive = 1;
                        if (read(object, kAudioDevicePropertyDeviceIsAlive, alive) && !alive) {
                            remove(cached.watches);
                            cached.watching = false;
                            throw std::runtime_error("Audio device is not alive");
                        }
                        device.inputChannels = channelCount(object, kAudioObjectPropertyScopeInput);
                        device.outputChannels =
                            channelCount(object, kAudioObjectPropertyScopeOutput);
                        device.label = stringProperty(object, kAudioObjectPropertyName);
                        (void)read(object, kAudioDevicePropertyNominalSampleRate,
                                   device.nominalSampleRate);
                        (void)read(object, kAudioDevicePropertyBufferFrameSize,
                                   device.bufferFrames.preferredFrames);
                        AudioValueRange range{};
                        if (read(object, kAudioDevicePropertyBufferFrameSizeRange, range) &&
                            std::isfinite(range.mMinimum) && std::isfinite(range.mMaximum) &&
                            range.mMinimum >= 1 && range.mMaximum >= range.mMinimum &&
                            range.mMaximum <= std::numeric_limits<uint32_t>::max()) {
                            device.bufferFrames.minimumFrames =
                                static_cast<uint32_t>(std::ceil(range.mMinimum));
                            device.bufferFrames.maximumFrames =
                                static_cast<uint32_t>(std::floor(range.mMaximum));
                        }
                        if (stringProperty(object, kAudioDevicePropertyDeviceUID) != device.uid)
                            throw std::runtime_error("Audio device identity changed");
                    }
                    cached.info = std::move(device);
                    cached.observed = revision;
                }
                auto device = cached.info;
                if (cached.excluded || (!device.inputChannels && !device.outputChannels))
                    continue;
                device.defaultInput = object == defaultInput;
                device.defaultOutput = object == defaultOutput;
                device.direction = device.inputChannels && device.outputChannels
                                       ? singz::AudioHostEndpointDirection::Duplex
                                   : device.inputChannels
                                       ? singz::AudioHostEndpointDirection::Input
                                       : singz::AudioHostEndpointDirection::Output;
                if (device.defaultInput)
                    result.defaultInputUid = device.uid;
                if (device.defaultOutput)
                    result.defaultOutputUid = device.uid;
                result.devices.push_back(std::move(device));
            } catch (const std::exception& error) {
                pending.emplace_back(pendingUid.empty() ? "object-" + std::to_string(object)
                                                        : pendingUid,
                                     error.what());
                // A malformed/initialising endpoint is unavailable, while all
                // healthy endpoints remain current and usable. Retry only it.
                if (!cached.watching)
                    remove(cached.watches);
                cached.observed = 0;
                retryNeeded = true;
            }
        }
        return result;
    }
};
NSString* text(const std::string& value) {
    return [[NSString alloc] initWithBytes:value.data()
                                    length:value.size()
                                  encoding:NSUTF8StringEncoding]
               ?: @"Unavailable";
}
NSArray* project(const singz::AudioHostInventory& inventory) {
    auto* result = [NSMutableArray array];
    for (const auto& device : inventory.devices) {
        if (loopz_identity::isLoopZDeviceUid(device.uid))
            continue;
        [result addObject:@{
            @"uid" : text(device.uid),
            @"name" : text(device.label),
            @"inputChannels" : @(device.inputChannels),
            @"outputChannels" : @(device.outputChannels),
            @"rate" : @(device.nominalSampleRate),
            @"defaultInput" : @(device.defaultInput),
            @"defaultOutput" : @(device.defaultOutput),
            @"bufferFrames" : @(device.bufferFrames.preferredFrames),
            @"minimumBufferFrames" : @(device.bufferFrames.minimumFrames),
            @"maximumBufferFrames" : @(device.bufferFrames.maximumFrames)
        }];
    }
    return [result sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
}
AudioDeviceID resolveDevice(const std::string& uid) {
    auto* value = CFStringCreateWithCString(nullptr, uid.c_str(), kCFStringEncodingUTF8);
    if (!value)
        throw std::invalid_argument("The audio device identity is invalid");
    AudioDeviceID device = 0;
    UInt32 bytes = sizeof(device);
    const AudioObjectPropertyAddress address{kAudioHardwarePropertyTranslateUIDToDevice,
                                             kAudioObjectPropertyScopeGlobal,
                                             kAudioObjectPropertyElementMain};
    const auto status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address,
                                                   sizeof(value), &value, &bytes, &device);
    CFRelease(value);
    if (status || bytes != sizeof(device) || !device)
        throw std::runtime_error("The selected audio device is unavailable");
    return device;
}
void validateNativeBuffer(const std::string& uid, uint32_t expected, uint32_t frames) {
    const auto object = resolveDevice(uid);
    UInt32 current = 0;
    if (!read(object, kAudioDevicePropertyBufferFrameSize, current) || current != expected)
        throw DeviceBufferValueChanged(
            "The hardware buffer changed. Refresh Settings and try again");
    AudioValueRange range{};
    if (!read(object, kAudioDevicePropertyBufferFrameSizeRange, range) ||
        !std::isfinite(range.mMinimum) || !std::isfinite(range.mMaximum) ||
        frames < range.mMinimum || frames > range.mMaximum)
        throw std::invalid_argument("This hardware buffer size is outside the device's range");
}
NSArray* pendingDevices(const std::vector<std::pair<std::string, std::string>>& pending) {
    NSMutableArray* result = [NSMutableArray array];
    for (const auto& [uid, reason] : pending)
        [result addObject:@{@"uid" : text(uid), @"reason" : text(reason)}];
    return result;
}
void writeBuffer(const std::string& uid, uint32_t expected, uint32_t frames) {
    const auto device = resolveDevice(uid);
    const AudioObjectPropertyAddress address{kAudioDevicePropertyBufferFrameSize,
                                             kAudioObjectPropertyScopeGlobal,
                                             kAudioObjectPropertyElementMain};
    Boolean settable = false;
    UInt32 current = 0, bytes = sizeof(current);
    if (AudioObjectIsPropertySettable(device, &address, &settable) || !settable)
        throw std::runtime_error("This device does not allow changing its hardware buffer");
    if (AudioObjectGetPropertyData(device, &address, 0, nullptr, &bytes, &current) ||
        bytes != sizeof(current) || current != expected || resolveDevice(uid) != device)
        throw DeviceBufferValueChanged(
            "The hardware buffer changed. Refresh Settings and try again");
    if (AudioObjectSetPropertyData(device, &address, 0, nullptr, sizeof(frames), &frames))
        throw DeviceBufferWriteFailure("macOS did not accept this hardware buffer size", true);
    bytes = sizeof(current);
    if (resolveDevice(uid) != device ||
        AudioObjectGetPropertyData(device, &address, 0, nullptr, &bytes, &current) ||
        bytes != sizeof(current) || current != frames)
        throw DeviceBufferWriteFailure(
            "The device did not confirm that buffer size. Refresh Settings", true);
}
} // namespace

struct DeviceInventory::AsyncDiscovery {
    struct Result {
        uint64_t generation;
        uint64_t revision;
        std::optional<Discovery> inventory;
    };
    std::mutex mutex;
    uint64_t generation{0};
    bool running{false};
    std::optional<Result> completed;
};

DeviceInventory::DeviceInventory(Provider provider, BufferWriter bufferWriter, DiscoveryMode mode,
                                 SafetyRefresh safety)
    : async_(mode == DiscoveryMode::Background || (mode == DiscoveryMode::Automatic && !provider)
                 ? std::make_shared<AsyncDiscovery>()
                 : nullptr),
      safetyEnabled_(safety == SafetyRefresh::DesktopIdle),
      bufferWriter_(bufferWriter ? std::move(bufferWriter) : writeBuffer) {
    if (!provider) {
        auto native = std::make_shared<NativeMetadata>();
        provider_ = [native] {
            Discovery result;
            result.inventory = native->snapshot(result.retryNeeded, result.pending);
            return result;
        };
        nativeBufferValidator_ = validateNativeBuffer;
        restartGeneration_ = [native] {
            return native->restartGeneration();
        };
        safetyMismatch_ = [native] {
            return native->safetyMismatch();
        };
        nativeInvalidateTarget_ = [native](const std::string& uid) {
            native->invalidate(uid);
        };
        nativeInvalidate_ = [native] {
            native->invalidate();
        };
        changeGeneration_ = [native] {
            return native->generation();
        };
    } else {
        provider_ = [provider = std::move(provider)] {
            return Discovery{provider(), false, {}};
        };
    }
}

void DeviceInventory::validateBufferFrames(const std::string& uid, uint32_t expected,
                                           uint32_t frames) {
    if (uid.empty() || uid.size() > 4096 || uid.find('\0') != std::string::npos ||
        loopz_identity::isLoopZDeviceUid(uid) || !expected || !frames || frames > 4096 ||
        (frames & (frames - 1)))
        throw std::invalid_argument("Invalid audio device or hardware buffer size");
    if (nativeBufferValidator_) {
        try {
            nativeBufferValidator_(uid, expected, frames);
        } catch (const DeviceBufferValueChanged&) {
            bufferChanged(uid);
            throw;
        }
        return;
    }
    const auto inventory = provider_().inventory;
    const auto device =
        std::find_if(inventory.devices.begin(), inventory.devices.end(), [&](const auto& item) {
            return item.uid == uid;
        });
    if (device == inventory.devices.end() || (!device->inputChannels && !device->outputChannels))
        throw std::runtime_error("The selected audio device is unavailable");
    if (device->bufferFrames.preferredFrames != expected)
        throw DeviceBufferValueChanged(
            "The hardware buffer changed. Refresh Settings and try again");
    if (!device->bufferFrames.minimumFrames || !device->bufferFrames.maximumFrames ||
        frames < device->bufferFrames.minimumFrames ||
        frames > device->bufferFrames.maximumFrames ||
        (device->bufferFrames.fundamentalFrames && frames % device->bufferFrames.fundamentalFrames))
        throw std::invalid_argument("This hardware buffer size is outside the device's range");
}
void DeviceInventory::setBufferFrames(const std::string& uid, uint32_t expected, uint32_t frames) {
    validateBufferFrames(uid, expected, frames);
    if (frames == expected)
        return;
    try {
        bufferWriter_(uid, expected, frames);
    } catch (const DeviceBufferValueChanged&) {
        bufferChanged(uid);
        throw;
    } catch (const DeviceBufferWriteFailure& error) {
        if (error.mayHaveChanged)
            bufferChanged(uid);
        throw;
    }
    bufferChanged(uid);
}
void DeviceInventory::bufferChanged(const std::string& uid) {
    if (nativeInvalidateTarget_)
        nativeInvalidateTarget_(uid);
    scheduleRefresh(true); // Pre-write results must not overwrite the confirmed buffer.
}

NSDictionary* DeviceInventory::snapshot(uint64_t now) {
    if (safetyEnabled_ && !safetyAt_)
        safetyAt_ = now + 30000;
    if (safetyEnabled_ && cached_ && now >= safetyAt_) {
        bool running = false;
        if (async_) {
            std::lock_guard lock(async_->mutex);
            running = async_->running;
        }
        if (!running) {
            safetyAt_ = now + 30000;
            if (safetyMismatch_ && safetyMismatch_())
                invalidate();
        }
    }
    if (restartGeneration_) {
        const auto restarted = restartGeneration_();
        if (restarted != observedRestart_) {
            observedRestart_ = restarted;
            scheduleRefresh(true);
        }
    }
    if (retryAt_ && now >= retryAt_) {
        retryAt_ = 0;
        scheduleRefresh();
    }
    if (changeGeneration_) {
        const auto generation = changeGeneration_();
        if (generation != observedChanges_) {
            observedChanges_ = generation;
            retryDelay_ = 2000; // A real change starts a fresh failure-recovery budget.
            retryAt_ = 0;
            scheduleRefresh();
        }
    }
    if (async_) {
        std::optional<AsyncDiscovery::Result> completed;
        uint64_t generation = 0, revision = 0;
        bool start = false, running;
        {
            std::lock_guard lock(async_->mutex);
            if (async_->completed) {
                if (async_->completed->generation == async_->generation)
                    completed = std::move(async_->completed);
                async_->completed.reset();
            }
            if (!completed && (!cached_ || dirty_) && !async_->running) {
                generation = async_->generation;
                revision = refreshRevision_;
                async_->running = start = true;
            }
            running = async_->running;
        }
        if (completed) {
            dirty_ = completed->revision != refreshRevision_;
            cacheUsableDuringRefresh_ = completed->inventory.has_value();
            recordDiscovery(now, !completed->inventory || completed->inventory->retryNeeded);
            if (completed->inventory)
                cached_ = @{
                    @"devices" : project(completed->inventory->inventory),
                    @"devicesPending" : pendingDevices(completed->inventory->pending),
                    @"devicesFresh" : @YES,
                    @"devicesRefreshing" : @NO,
                    @"devicesError" : completed->inventory->retryNeeded
                        ? @"Some audio devices could not be refreshed. Retrying automatically."
                        : @""
                };
            else
                cached_ = @{
                    @"devices" : cached_[@"devices"] ?: @[],
                    @"devicesFresh" : @NO,
                    @"devicesRefreshing" : @NO,
                    @"devicesError" : @"Input and output devices could not be refreshed. Reconnect "
                                      @"the device or retry audio connection."
                };
        }
        if (start) {
            try {
                // Only the provider copy and shared result state cross threads.
                // An in-flight native metadata call can outlive this inventory;
                // teardown never joins a potentially blocked Core Audio query.
                std::thread([state = async_, provider = provider_, generation, revision] {
                    @autoreleasepool {
                        AsyncDiscovery::Result result{generation, revision, std::nullopt};
                        try {
                            result.inventory = provider();
                        } catch (...) {
                        }
                        std::lock_guard lock(state->mutex);
                        state->completed = std::move(result);
                        state->running = false;
                    }
                }).detach();
            } catch (...) {
                std::lock_guard lock(async_->mutex);
                async_->running = false;
                async_->completed = AsyncDiscovery::Result{generation, revision, std::nullopt};
            }
        }
        if (running)
            return @{
                @"devices" : cached_[@"devices"] ?: @[],
                @"devicesFresh" :
                    @(cacheUsableDuringRefresh_ && [cached_[@"devicesFresh"] isEqual:@YES]),
                @"devicesRefreshing" : @YES,
                @"devicesError" : @""
            };
        return cached_;
    }
    if (cached_ && !dirty_)
        return cached_;
    dirty_ = false;
    try {
        const auto discovered = provider_();
        cacheUsableDuringRefresh_ = true;
        recordDiscovery(now, discovered.retryNeeded);
        cached_ = @{
            @"devices" : project(discovered.inventory),
            @"devicesPending" : pendingDevices(discovered.pending),
            @"devicesFresh" : @YES,
            @"devicesError" : discovered.retryNeeded
                ? @"Some audio devices could not be refreshed. Retrying automatically."
                : @""
        };
    } catch (const std::exception&) {
        cacheUsableDuringRefresh_ = false;
        recordDiscovery(now, true);
        cached_ = @{
            @"devices" : cached_[@"devices"] ?: @[],
            @"devicesFresh" : @NO,
            @"devicesError" : @"Input and output devices could not be refreshed. Reconnect the "
                              @"device or retry audio connection."
        };
    }
    return cached_;
}
void DeviceInventory::recordDiscovery(uint64_t now, bool failed) noexcept {
    if (safetyEnabled_)
        safetyAt_ = now + 30000;
    if (failed) {
        retryAt_ = now + retryDelay_;
        retryDelay_ = std::min<uint64_t>(retryDelay_ * 2, 30000);
    } else {
        retryAt_ = 0;
        retryDelay_ = 2000;
    }
}
void DeviceInventory::invalidate() noexcept {
    if (nativeInvalidate_)
        nativeInvalidate_();
    if (restartGeneration_)
        observedRestart_ = restartGeneration_();
    retryAt_ = 0;
    scheduleRefresh(true);
}
void DeviceInventory::scheduleRefresh(bool discardInFlight) noexcept {
    dirty_ = true;
    ++refreshRevision_;
    if (discardInFlight)
        cacheUsableDuringRefresh_ = false;
    if (async_ && discardInFlight) {
        std::lock_guard lock(async_->mutex);
        ++async_->generation;
        async_->completed.reset();
    }
}
DeviceBufferRequest decodeDeviceBufferRequest(std::string_view request) {
    if (request.empty() || request.size() > 8192)
        throw std::invalid_argument("Invalid buffer request size");
    auto* data = [NSData dataWithBytes:request.data() length:request.size()];
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![value isKindOfClass:NSDictionary.class] || [value count] != 4 ||
        ![value[@"uid"] isKindOfClass:NSString.class])
        throw std::invalid_argument("Invalid buffer request");
    for (NSString* key in value)
        if (![@[ @"version", @"uid", @"expectedFrames", @"frames" ] containsObject:key])
            throw std::invalid_argument("Unknown buffer request field");
    const auto integer = [&](NSString* key) -> uint32_t {
        id number = value[key];
        if (![number isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID())
            throw std::invalid_argument("A buffer request requires integer values");
        const auto numeric = [number doubleValue];
        if (!std::isfinite(numeric) || numeric < 1 || numeric > 4096 ||
            std::floor(numeric) != numeric)
            throw std::invalid_argument("A buffer request value is outside its bounds");
        return static_cast<uint32_t>(numeric);
    };
    if (integer(@"version") != 1)
        throw std::invalid_argument("Unsupported buffer request version");
    NSString* uid = value[@"uid"];
    const auto bytes = [uid lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    const auto* utf8 = uid.UTF8String;
    if (!utf8 || !bytes || bytes > 4096)
        throw std::invalid_argument("Invalid audio device identity");
    const auto frames = integer(@"frames");
    return {std::string(utf8, bytes), integer(@"expectedFrames"), frames};
}
std::string DeviceInventory::applyBufferRequest(std::string_view request) {
    const auto value = decodeDeviceBufferRequest(request);
    setBufferFrames(value.uid, value.expectedFrames, value.frames);
    return "{\"version\":1,\"ok\":true,\"bufferFrames\":" + std::to_string(value.frames) + "}";
}
} // namespace loopz::macos
