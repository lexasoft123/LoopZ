// Compile the production adapter against a fake HAL. No test code can reach
// Core Audio, the installed driver, TCC, or shared hardware configuration.
#import <Foundation/Foundation.h>
#include <loopz/macos/device_settings.hpp>
#include <loopz/route_edits.hpp>
#include <CoreAudio/CoreAudio.h>
#include <cassert>
#include <cstring>
#include <map>
#include <vector>
#include <string>
#include <chrono>
#include <thread>
#include <atomic>
#include <semaphore>
#include <array>

namespace fake {
struct Device {
    std::string uid;
    UInt32 frames{128};
    bool privateAggregate{false}, aggregate{false}, alive{true}, inputProperty{true};
};
struct Watch {
    AudioObjectID object;
    AudioObjectPropertyAddress address;
    AudioObjectPropertyListenerBlock block;
    dispatch_queue_t queue;
};
std::map<AudioDeviceID, Device> devices;
std::vector<Watch> watches;
AudioDeviceID defaultInput{2}, defaultOutput{2};
struct Counter {
    std::atomic<unsigned> value{0};
    Counter() = default;
    Counter(const Counter& other) : value(other.value.load()) {}
    operator unsigned() const {
        return value.load();
    }
    Counter& operator++() {
        ++value;
        return *this;
    }
};
Counter reads, metadataReads, listenersRemoved, writes;
std::atomic<unsigned> activeWatches{0};
struct QueryGate {
    std::binary_semaphore entered{0}, release{0};
    std::atomic<bool> blockNext{true};
};
std::shared_ptr<QueryGate> queryGate;
bool bufferSettable{true}, rejectWrite{false}, catalogFails{false};
AudioDeviceID failingRead{}, failingListener{};
AudioObjectPropertySelector failedSelector{kAudioObjectPropertyName};
std::array<Counter, 4096> deviceReads, nameReads;
OSStatus get(AudioObjectID object, const AudioObjectPropertyAddress* address, UInt32,
             const void* qualifier, UInt32* bytes, void* output) {
    ++reads;
    const auto scalar = [&](const auto& value) {
        assert(*bytes >= sizeof(value));
        std::memcpy(output, &value, sizeof(value));
        *bytes = sizeof(value);
        return noErr;
    };
    if (object == kAudioObjectSystemObject) {
        switch (address->mSelector) {
        case kAudioHardwarePropertyDevices: {
            std::vector<AudioDeviceID> ids;
            for (const auto& [id, device] : devices)
                ids.push_back(id);
            assert(*bytes >= ids.size() * sizeof(AudioDeviceID));
            std::memcpy(output, ids.data(), ids.size() * sizeof(AudioDeviceID));
            *bytes = static_cast<UInt32>(ids.size() * sizeof(AudioDeviceID));
            return noErr;
        }
        case kAudioHardwarePropertyTranslateUIDToDevice: {
            const auto uid = *static_cast<const CFStringRef*>(qualifier);
            AudioDeviceID found = 0;
            for (const auto& [id, device] : devices)
                if ([(__bridge NSString*)uid isEqual:@(device.uid.c_str())])
                    found = id;
            return scalar(found);
        }
        case kAudioHardwarePropertyDefaultInputDevice:
            return scalar(defaultInput);
        case kAudioHardwarePropertyDefaultOutputDevice:
            return scalar(defaultOutput);
        default:
            assert(false);
        }
    }
    ++metadataReads;
    ++deviceReads[object];
    assert(devices.contains(object));
    const auto& device = devices.at(object);
    if (address->mSelector == kAudioObjectPropertyName)
        ++nameReads[object];
    if (object == 2 && address->mSelector == kAudioObjectPropertyName && queryGate &&
        queryGate->blockNext.exchange(false)) {
        queryGate->entered.release();
        queryGate->release.acquire();
    }
    if (object == failingRead && address->mSelector == failedSelector)
        return -1;
    switch (address->mSelector) {
    case kAudioObjectPropertyClass:
        return scalar(AudioClassID{(device.privateAggregate || device.aggregate)
                                       ? AudioClassID{kAudioAggregateDeviceClassID}
                                       : AudioClassID{kAudioDeviceClassID}});
    case kAudioAggregateDevicePropertyComposition: {
        const CFDictionaryRef value = (__bridge_retained CFDictionaryRef)
            @{@kAudioAggregateDeviceIsPrivateKey : @(device.privateAggregate)};
        return scalar(value);
    }
    case kAudioDevicePropertyDeviceUID:
    case kAudioObjectPropertyName: {
        const auto value =
            CFStringCreateWithCString(nullptr, device.uid.c_str(), kCFStringEncodingUTF8);
        return scalar(value); // Matches the caller-owned Core Audio string contract.
    }
    case kAudioDevicePropertyStreamConfiguration: {
        AudioBufferList value{};
        value.mNumberBuffers = 1;
        value.mBuffers[0].mNumberChannels = 2;
        return scalar(value);
    }
    case kAudioDevicePropertyDeviceIsAlive:
        return scalar(UInt32{device.alive ? 1U : 0U});
    case kAudioDevicePropertyNominalSampleRate:
        return scalar(Float64{48000});
    case kAudioDevicePropertyBufferFrameSize:
        return scalar(device.frames);
    case kAudioDevicePropertyBufferFrameSizeRange:
        return scalar(AudioValueRange{32, 1024});
    default:
        assert(false);
    }
    return -1;
}
OSStatus size(AudioObjectID object, const AudioObjectPropertyAddress* address, UInt32, const void*,
              UInt32* bytes) {
    ++reads;
    if (object == failingRead && address->mSelector == failedSelector)
        return -1;
    if (object == kAudioObjectSystemObject) {
        assert(address->mSelector == kAudioHardwarePropertyDevices);
        if (catalogFails)
            return -1;
        *bytes = static_cast<UInt32>(devices.size() * sizeof(AudioDeviceID));
    } else {
        assert(address->mSelector == kAudioDevicePropertyStreamConfiguration);
        ++metadataReads;
        ++deviceReads[object];
        *bytes = sizeof(AudioBufferList);
    }
    return noErr;
}
Boolean has(AudioObjectID object, const AudioObjectPropertyAddress* address) {
    if (object == kAudioObjectSystemObject)
        return true;
    if (address->mSelector == kAudioAggregateDevicePropertyComposition)
        return devices.at(object).aggregate || devices.at(object).privateAggregate;
    if (address->mSelector == kAudioDevicePropertyStreamConfiguration &&
        address->mScope == kAudioObjectPropertyScopeInput)
        return devices.at(object).inputProperty;
    return true;
}
OSStatus add(AudioObjectID object, const AudioObjectPropertyAddress* address,
             dispatch_queue_t queue, AudioObjectPropertyListenerBlock block) {
    if (object == failingListener && address->mSelector == kAudioObjectPropertyName)
        return -1;
    watches.push_back({object, *address, block, queue});
    ++activeWatches;
    return noErr;
}
OSStatus remove(AudioObjectID object, const AudioObjectPropertyAddress* address, dispatch_queue_t,
                AudioObjectPropertyListenerBlock block) {
    for (auto it = watches.begin(); it != watches.end(); ++it)
        if (it->object == object && it->address.mSelector == address->mSelector &&
            it->address.mScope == address->mScope && it->block == block) {
            watches.erase(it);
            --activeWatches;
            ++listenersRemoved;
            return noErr;
        }
    return kAudioHardwareBadObjectError; // HAL may already have dropped this registration.
}
OSStatus settable(AudioObjectID object, const AudioObjectPropertyAddress* address, Boolean* value) {
    assert(devices.contains(object) && address->mSelector == kAudioDevicePropertyBufferFrameSize);
    *value = bufferSettable;
    return noErr;
}
OSStatus set(AudioObjectID object, const AudioObjectPropertyAddress* address, UInt32, const void*,
             UInt32 bytes, const void* value) {
    assert(devices.contains(object) && address->mSelector == kAudioDevicePropertyBufferFrameSize &&
           bytes == sizeof(UInt32));
    if (rejectWrite)
        return -1;
    devices.at(object).frames = *static_cast<const UInt32*>(value);
    ++writes;
    return noErr; // The notification is deliberately delayed by the test.
}
void notify(AudioObjectID object, AudioObjectPropertySelector selector,
            AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    const auto before = reads;
    bool delivered = false;
    for (const auto& item : watches)
        if (item.object == object && item.address.mSelector == selector &&
            item.address.mScope == scope) {
            item.block(1, &item.address);
            delivered = true;
        }
    assert(delivered && reads == before); // Callbacks never query hardware.
}
void queuedNotification(AudioObjectID object, AudioObjectPropertySelector selector) {
    dispatch_group_t delivered = dispatch_group_create();
    bool found = false;
    for (const auto& item : watches)
        if (item.object == object && item.address.mSelector == selector) {
            found = true;
            const auto address = item.address;
            auto block = item.block;
            dispatch_group_async(delivered, item.queue, ^{
                block(1, &address);
            });
        }
    assert(found);
    assert(dispatch_group_wait(delivered, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
}
void dropListeners(bool deliverRestart) {
    AudioObjectPropertyListenerBlock restart = nil;
    AudioObjectPropertyAddress address{};
    for (const auto& watch : watches)
        if (watch.object == kAudioObjectSystemObject &&
            watch.address.mSelector == kAudioHardwarePropertyServiceRestarted) {
            restart = watch.block;
            address = watch.address;
        }
    assert(restart);
    watches.clear();
    activeWatches.store(0);
    if (deliverRestart)
        restart(1, &address);
}
} // namespace fake
#define AudioObjectGetPropertyData fake::get
#define AudioObjectGetPropertyDataSize fake::size
#define AudioObjectHasProperty fake::has
#define AudioObjectAddPropertyListenerBlock fake::add
#define AudioObjectRemovePropertyListenerBlock fake::remove
#define AudioObjectIsPropertySettable fake::settable
#define AudioObjectSetPropertyData fake::set
#include "../../native/platform/macos/device_inventory.mm"

namespace {
NSDictionary* waitSnapshot(loopz::macos::DeviceInventory& inventory, uint64_t now) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    do {
        auto* state = inventory.snapshot(now);
        if (![state[@"devicesRefreshing"] boolValue])
            return state;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    } while (std::chrono::steady_clock::now() < deadline);
    throw std::runtime_error("Fake discovery timed out");
}
void restartMismatchAndSafetyRecovery() {
    using namespace fake;
    using loopz::macos::DeviceInventory;
    devices = {{2, {"hardware-a", 512}}, {3, {"hardware-b", 512}}};
    {
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        (void)inventory.snapshot(0);
        const auto otherReads = deviceReads[3];
        devices[2].frames = 128; // Missed buffer notification.
        bool changed = false;
        try {
            inventory.setBufferFrames("hardware-a", 512, 64);
        } catch (const loopz::macos::DeviceBufferValueChanged&) {
            changed = true;
        }
        assert(changed && devices[2].frames == 128);
        assert([inventory.snapshot(1)[@"devices"][0][@"bufferFrames"] unsignedIntValue] == 128);
        assert(deviceReads[3] == otherReads);
        inventory.setBufferFrames("hardware-a", 128, 64);
        catalogFails = true; // Must not consume the queued target invalidation.
        assert(![inventory.snapshot(2)[@"devicesFresh"] boolValue]);
        catalogFails = false;
        assert([inventory.snapshot(2002)[@"devices"][0][@"bufferFrames"] unsignedIntValue] == 64);
        assert(deviceReads[3] == otherReads);
        dropListeners(true);
        assert([inventory.snapshot(2003)[@"devicesFresh"] boolValue] && activeWatches > 0);
        devices[6] = {"after-restart"};
        notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
        assert([inventory.snapshot(2004)[@"devices"] count] == 3);
        devices.erase(6);
        dropListeners(false); // Explicit Retry also repairs a completely missed reset.
        inventory.invalidate();
        assert([inventory.snapshot(2005)[@"devices"] count] == 2 && activeWatches > 0);
        devices[2].frames = 256;
        notify(2, kAudioDevicePropertyBufferFrameSize);
        assert([inventory.snapshot(2006)[@"devices"][0][@"bufferFrames"] unsignedIntValue] == 256);
    }
    {
        DeviceInventory desktop({}, {}, DeviceInventory::DiscoveryMode::Synchronous,
                                DeviceInventory::SafetyRefresh::DesktopIdle);
        auto* ready = desktop.snapshot(0);
        const auto before = reads, metadata = metadataReads, removed = listenersRemoved;
        const auto listeners = activeWatches.load();
        assert(desktop.snapshot(29999) == ready && reads == before);
        for (const uint64_t now : {30000, 60000, 90000}) {
            assert(desktop.snapshot(now) == ready && [ready[@"devicesFresh"] boolValue]);
            assert(metadataReads == metadata && listenersRemoved == removed &&
                   activeWatches == listeners); // Healthy probes never touch per-device properties.
        }
        assert(reads == before + 12); // Only device IDs/size and two system defaults per tick.
        dropListeners(false);
        devices[6] = {"desktop-after-dropped-reset"}; // Missed list change reveals listener loss.
        devices[2].frames = 512;
        auto* repaired = desktop.snapshot(120000);
        NSDictionary* updated = nil;
        for (NSDictionary* item in repaired[@"devices"])
            if ([item[@"uid"] isEqual:@"hardware-a"])
                updated = item;
        assert([repaired[@"devices"] count] == 3 &&
               [updated[@"bufferFrames"] unsignedIntValue] == 512);
        assert(activeWatches > 0);
        devices.erase(6);
        notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
        assert([desktop.snapshot(120001)[@"devices"] count] == 2);
        dropListeners(false);
        defaultOutput = 3; // A missed default change also triggers listener recovery.
        assert([desktop.snapshot(150001)[@"devices"][1][@"defaultOutput"] boolValue]);
        assert(activeWatches > 0);
        defaultOutput = 2;
    }
    {
        devices[2].inputProperty = false;
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        assert([inventory.snapshot(0)[@"devices"][0][@"inputChannels"] unsignedIntValue] == 0);
        devices[2].inputProperty = true;
    }
    {
        devices[2].aggregate = true;
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        assert([inventory.snapshot(0)[@"devices"] count] == 2);
        devices[2].privateAggregate = true;
        notify(2, kAudioAggregateDevicePropertyComposition);
        assert([inventory.snapshot(1)[@"devices"] count] == 1);
        devices[2].privateAggregate = false;
        notify(2, kAudioAggregateDevicePropertyComposition);
        assert([inventory.snapshot(2)[@"devices"] count] == 2);
        failingRead = 2;
        failedSelector = kAudioAggregateDevicePropertyComposition;
        notify(2, kAudioAggregateDevicePropertyComposition);
        auto* pending = inventory.snapshot(3);
        assert([pending[@"devices"] count] == 1 && [pending[@"devicesPending"] count] == 1);
        assert([pending[@"devicesPending"][0][@"reason"] containsString:@"privacy metadata"]);
        failingRead = 0;
        devices[2].aggregate = false;
    }
    {
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        (void)inventory.snapshot(0);
        devices[2].alive = false;
        notify(2, kAudioDevicePropertyDeviceIsAlive);
        assert([inventory.snapshot(1)[@"devices"] count] == 1);
        devices[2].alive = true;
        assert([inventory.snapshot(2001)[@"devices"] count] == 2);
    }
    {
        // A v2 explicit action remains valid while a cached inventory refresh
        // is in flight; validation reads only its target, never the blocked device.
        loopz::macos::DeviceSettings settings;
        settings.setRoutingDocument(loopz::edit::applyCommands(
            {}, std::array<loopz::edit::Command, 2>{
                    loopz::edit::CreateDevice{"mix", "Mix", 2, 48000, false},
                    loopz::edit::AddSource{"mix", "input", loopz::SourceKind::InputDevice,
                                           "hardware-b", 2}}));
        const auto ready = [&] {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            do {
                const auto encoded = settings.snapshot(0);
                NSData* data = [NSData dataWithBytes:encoded.data() length:encoded.size()];
                NSDictionary* state = [NSJSONSerialization JSONObjectWithData:data
                                                                      options:0
                                                                        error:nil];
                if ([state[@"devicesFresh"] boolValue])
                    return;
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            } while (std::chrono::steady_clock::now() < deadline);
            assert(false);
        };
        ready();
        queryGate = std::make_shared<QueryGate>();
        notify(2, kAudioObjectPropertyName);
        (void)settings.snapshot(1);
        assert(queryGate->entered.try_acquire_for(std::chrono::seconds(2)));
        for (unsigned i = 0; i < 8; ++i)
            queuedNotification(2, kAudioObjectPropertyName);
        const auto result = settings.apply(R"({"version":2,"frames":128})");
        assert(result.find("\"applied\":true") != std::string::npos);
        assert(devices[3].frames == 128);
        queryGate->release.release();
    }
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (activeWatches.load() && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    assert(!activeWatches && watches.empty());
    queryGate.reset();
}
void recoveryAndDelayedNotifications() {
    using namespace fake;
    using loopz::macos::DeviceInventory;
    devices = {{2, {"hardware-a", 512}}, {3, {"hardware-b", 512}}};
    for (const auto selector : std::initializer_list<AudioObjectPropertySelector>{
             kAudioDevicePropertyDeviceUID, kAudioObjectPropertyName,
             kAudioDevicePropertyStreamConfiguration}) {
        failedSelector = selector;
        failingRead = 2;
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        auto* failed = inventory.snapshot(0);
        assert([failed[@"devicesFresh"] boolValue] && [failed[@"devices"] count] == 1);
        assert([failed[@"devices"][0][@"uid"] isEqual:@"hardware-b"]);
        const auto healthyReads = deviceReads[3];
        const auto before = reads;
        failingRead = 0; // USB initialisation finishes without another notification.
        assert(inventory.snapshot(1999) == failed && reads == before);
        auto* recovered = inventory.snapshot(2000);
        assert([recovered[@"devicesFresh"] boolValue] && [recovered[@"devices"] count] == 2);
        assert(deviceReads[3] == healthyReads); // Bad metadata never replays healthy-device epochs.
        const auto stable = reads;
        assert(inventory.snapshot(1000000) == recovered && reads == stable);
        devices[2].frames = 256; // A driver missed its change notification.
        assert(inventory.snapshot(1000001) == recovered);
        inventory.invalidate();
        assert([inventory.snapshot(1000002)[@"devices"][0][@"bufferFrames"] unsignedIntValue] ==
               256);
    }
    {
        failingRead = 2;
        failedSelector = kAudioObjectPropertyName;
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        auto* partial = inventory.snapshot(0);
        assert([partial[@"devices"] count] == 1);
        inventory.invalidate(); // One explicit all-device invalidation is consumed once.
        partial = inventory.snapshot(1);
        const auto healthy = deviceReads[3];
        partial = inventory.snapshot(4001);
        assert([partial[@"devicesFresh"] boolValue] && deviceReads[3] == healthy);
        devices[6] = {"hotplug-healthy"};
        notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
        partial = inventory.snapshot(4002);
        assert([partial[@"devicesFresh"] boolValue] && [partial[@"devices"] count] == 2);
        inventory.setBufferFrames("hardware-b", devices[3].frames, 128);
        assert(devices[3].frames == 128); // Healthy endpoints remain usable despite the bad device.
        failingRead = 0;
        assert([inventory.snapshot(6002)[@"devices"] count] ==
               3); // Notification reset the failure delay to 2 s.
        devices.erase(6);
    }
    {
        failingListener = 3;
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        auto* partial = inventory.snapshot(0);
        assert([partial[@"devicesFresh"] boolValue] && [partial[@"devices"] count] == 1);
        assert([partial[@"devicesError"] length]);
        const auto healthyReads = deviceReads[2], before = reads;
        assert(inventory.snapshot(1999) == partial && reads == before);
        failingListener = 0;
        auto* recovered = inventory.snapshot(2000);
        assert([recovered[@"devices"] count] == 2 && ![recovered[@"devicesError"] length]);
        assert(deviceReads[2] ==
               healthyReads); // A bad listener never invalidates healthy metadata.
    }
    {
        // Failure backoff grows 2, 4, 8, 16, 30, 30 seconds, then stops entirely
        // once discovery succeeds. There is no healthy-cache polling.
        unsigned calls = 0;
        bool fail = true;
        DeviceInventory inventory([&] {
            ++calls;
            if (fail)
                throw std::runtime_error("initialising USB interface");
            return singz::AudioHostInventory{};
        });
        for (const uint64_t now : {0, 2000, 6000, 14000, 30000, 60000, 90000}) {
            auto* failed = inventory.snapshot(now);
            const auto before = calls;
            assert(![failed[@"devicesFresh"] boolValue]);
            assert(inventory.snapshot(now + (now < 30000 ? (2000ULL << (before - 1)) : 30000ULL) -
                                      1) == failed &&
                   calls == before);
        }
        assert(calls == 7);
        fail = false;
        auto* recovered = inventory.snapshot(120000);
        assert([recovered[@"devicesFresh"] boolValue] && calls == 8);
        assert(inventory.snapshot(10000000) == recovered && calls == 8);
    }
    {
        failingListener = 3;
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        for (const uint64_t now : {0, 2000, 6000, 14000, 30000})
            assert([inventory.snapshot(now)[@"devices"] count] == 1);
        notify(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
        assert([inventory.snapshot(43000)[@"devices"] count] == 1);
        failingListener = 0;
        assert([inventory.snapshot(45000)[@"devices"] count] == 2);
    }
    {
        unsigned calls = 0;
        bool fail = true;
        DeviceInventory inventory([&] {
            ++calls;
            if (fail)
                throw std::runtime_error("failure");
            return singz::AudioHostInventory{};
        });
        for (const uint64_t now : {0, 2000, 6000})
            (void)inventory.snapshot(now);
        inventory.invalidate();
        (void)inventory.snapshot(6001);
        assert(calls == 4);
        (void)inventory.snapshot(8001);
        assert(calls == 4); // Explicit invalidation did not reset the accumulated delay.
        fail = false;
        assert([inventory.snapshot(22001)[@"devicesFresh"] boolValue] && calls == 5);
    }
    {
        devices[2].frames = 512;
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Background);
        assert([waitSnapshot(inventory, 0)[@"devices"][0][@"bufferFrames"] unsignedIntValue] ==
               512);
        const auto before = writes;
        inventory.setBufferFrames("hardware-a", 512, 128);
        // Discovery runs before any buffer-size notification arrives.
        assert([waitSnapshot(inventory, 1)[@"devices"][0][@"bufferFrames"] unsignedIntValue] ==
               128);
        inventory.setBufferFrames("hardware-a", 128, 128); // Reconcile sees no stale 512 value.
        assert(writes == before + 1);
        notify(2, kAudioDevicePropertyBufferFrameSize); // Delayed notification remains harmless.
        assert([waitSnapshot(inventory, 2)[@"devices"][0][@"bufferFrames"] unsignedIntValue] ==
               128);
    }
    {
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        auto* ready = inventory.snapshot(0);
        const auto healthy = deviceReads[3];
        bufferSettable = false;
        for (uint64_t now = 2000; now <= 10000; now += 2000) {
            bool failed = false;
            try {
                inventory.setBufferFrames("hardware-a", devices[2].frames, 64);
            } catch (const std::exception&) {
                failed = true;
            }
            assert(failed && inventory.snapshot(now) == ready && deviceReads[3] == healthy);
        }
        bufferSettable = true;
        rejectWrite = true;
        try {
            inventory.setBufferFrames("hardware-a", devices[2].frames, 64);
        } catch (const loopz::macos::DeviceBufferWriteFailure& failure) {
            assert(failure.mayHaveChanged);
        }
        (void)inventory.snapshot(10001);
        assert(deviceReads[3] == healthy); // Even attempted writes invalidate only their target.
        rejectWrite = false;
    }
    {
        queryGate = std::make_shared<QueryGate>();
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Background);
        (void)inventory.snapshot(0);
        assert(queryGate->entered.try_acquire_for(std::chrono::seconds(2)));
        const auto firstNames = nameReads[2];
        for (unsigned event = 0; event < 32; ++event) {
            queuedNotification(2, kAudioDevicePropertyBufferFrameSize);
            assert([inventory.snapshot(event + 1)[@"devicesRefreshing"] boolValue]);
        }
        queryGate->release.release();
        auto* published = waitSnapshot(inventory, 40);
        assert([published[@"devicesFresh"] boolValue] && [published[@"devices"] count] == 2);
        assert(nameReads[2] == firstNames); // The first completed discovery was not discarded.
        // The observed notifications leave one follow-up pending, not 32 discarded results.
        auto* followed = waitSnapshot(inventory, 41);
        assert([followed[@"devicesFresh"] boolValue] && nameReads[2] == firstNames + 1);
        const auto before = reads;
        assert(inventory.snapshot(1000000) == followed && reads == before);
        queryGate.reset();
    }
    {
        queryGate = std::make_shared<QueryGate>();
        auto inventory = std::make_unique<DeviceInventory>(
            DeviceInventory::Provider{}, DeviceInventory::BufferWriter{},
            DeviceInventory::DiscoveryMode::Background);
        (void)inventory->snapshot(0);
        assert(queryGate->entered.try_acquire_for(std::chrono::seconds(2)));
        queuedNotification(2, kAudioDevicePropertyBufferFrameSize);
        const auto before = std::chrono::steady_clock::now();
        inventory.reset(); // NativeMetadata remains owned by the blocked provider.
        assert(std::chrono::steady_clock::now() - before < std::chrono::milliseconds(100));
        queryGate->release.release();
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (activeWatches.load() && std::chrono::steady_clock::now() < deadline)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        assert(!activeWatches && watches.empty());
        queryGate.reset();
    }
    {
        DeviceInventory inventory({}, {}, DeviceInventory::DiscoveryMode::Synchronous);
        (void)inventory.snapshot(0);
        const auto base = watches.size();
        for (unsigned round = 0; round < 32; ++round) {
            const AudioDeviceID own = 200 + round, aggregate = 300 + round;
            devices[own] = {round % 2 ? "io.s-dev.loopz.device.hotplug"
                                      : "com.lexasoft.loopz.device.hotplug"};
            devices[aggregate] = {"private-capture-" + std::to_string(round), 128, true};
            for (unsigned event = 0; event < 100; ++event)
                notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
            auto* state = inventory.snapshot(100 + round * 2);
            assert([state[@"devices"] count] == 2);
            assert(deviceReads[own] == 1 && deviceReads[aggregate] == 3);
            assert(watches.size() ==
                   base + 4); // UID for LoopZ; UID/class/composition for private aggregates.
            devices.erase(own);
            devices.erase(aggregate);
            notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
            (void)inventory.snapshot(101 + round * 2);
            assert(watches.size() == base); // Capture recovery churn never accumulates listeners.
        }
    }
    assert(watches.empty());
}
} // namespace

int main() {
    @autoreleasepool {
        using namespace fake;
        devices = {{2, {"hardware-a"}},
                   {3, {"hardware-b"}},
                   {4, {"com.lexasoft.loopz.device.mix"}},
                   {5, {"io.s-dev.loopz.device.mix"}}};
        {
            loopz::macos::DeviceInventory inventory(
                {}, {}, loopz::macos::DeviceInventory::DiscoveryMode::Synchronous);
            NSDictionary* initial = inventory.snapshot(1);
            assert([initial[@"devicesFresh"] boolValue] && [initial[@"devices"] count] == 2);
            const auto initialReads = reads;
            for (uint64_t now = 2; now < 1000000; now += 17)
                assert(inventory.snapshot(now) == initial && reads == initialReads);
            assert(deviceReads[4] == 1 && deviceReads[5] == 1); // UID only, no input queries.
            const auto aReads = deviceReads[2], bReads = deviceReads[3], metadata = metadataReads;
            defaultInput = 3;
            notify(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
            NSDictionary* changed = inventory.snapshot(1000001);
            assert(metadataReads == metadata);
            assert([changed[@"devices"][1][@"defaultInput"] boolValue]);
            devices[6] = {"hardware-c"};
            notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
            changed = inventory.snapshot(1000002);
            assert([changed[@"devices"] count] == 3 && deviceReads[6] > 1);
            assert(deviceReads[2] == aReads + 1 &&
                   deviceReads[3] == bReads + 1); // UID admission only.
            devices[2].frames = 256;
            notify(2, kAudioDevicePropertyBufferFrameSize);
            changed = inventory.snapshot(1000003);
            assert([changed[@"devices"][0][@"bufferFrames"] unsignedIntValue] == 256);
            assert(deviceReads[2] > aReads + 1 && deviceReads[3] == bReads + 1);
            devices.erase(3);
            notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
            assert([inventory.snapshot(1000004)[@"devices"] count] == 2);
            assert(listenersRemoved > 0);
            // Core Audio may recycle an object ID on hot-plug without issuing
            // a UID event. The list event must discard the stale UID metadata.
            devices[2].uid = "replacement-hardware";
            notify(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
            changed = inventory.snapshot(1000005);
            bool found = false;
            for (NSDictionary* device in changed[@"devices"])
                found = found || [device[@"uid"] isEqual:@"replacement-hardware"];
            assert(found);
        }
        // Production Automatic uses a background provider: snapshots on the
        // Engine control thread must not start another discovery after time passes.
        {
            auto calls = std::make_shared<std::atomic<unsigned>>(0);
            loopz::macos::DeviceInventory inventory(
                [calls] {
                    ++*calls;
                    return singz::AudioHostInventory{};
                },
                {}, loopz::macos::DeviceInventory::DiscoveryMode::Background);
            NSDictionary* ready = nil;
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            do {
                ready = inventory.snapshot(1);
                if (![ready[@"devicesRefreshing"] boolValue])
                    break;
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            } while (std::chrono::steady_clock::now() < deadline);
            assert([ready[@"devicesFresh"] boolValue] && *calls == 1);
            for (uint64_t now = 2; now < 1000000; now += 17)
                assert(inventory.snapshot(now) == ready && *calls == 1);
        }
        assert(watches.empty());
        recoveryAndDelayedNotifications();
        restartMismatchAndSafetyRecovery();
        std::puts("PASS: idle snapshots read no HAL properties; defaults, hot-plug, metadata and "
                  "recycled UIDs refresh only affected devices");
    }
}
