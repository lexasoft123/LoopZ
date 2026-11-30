#include <loopz/macos/permissions.hpp>
#include <loopz/macos/application_capture_signal.hpp>
#import <Foundation/Foundation.h>
#import <CoreAudio/CATapDescription.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/AudioHardwareTapping.h>
#include <AudioUnit/AudioUnit.h>
#include <mach-o/dyld.h>
#include <atomic>
#include <array>
#include <cmath>
#include <filesystem>
#include <poll.h>
#include <spawn.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>
#include <fcntl.h>
#include <thread>
#include <vector>

extern char** environ;
namespace loopz::macos {
namespace {
using Clock = std::chrono::steady_clock;
std::atomic<int64_t> proofTime{0};
std::atomic<ApplicationCapturePermission> proof{ApplicationCapturePermission::Unverified};
int64_t now() noexcept {
    return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch())
        .count();
}
AudioObjectPropertyAddress property(AudioObjectPropertySelector selector) {
    return {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
}
template <class T> bool get(AudioObjectID object, AudioObjectPropertySelector selector, T& value) {
    auto address = property(selector);
    UInt32 bytes = sizeof(value);
    return !AudioObjectGetPropertyData(object, &address, 0, nullptr, &bytes, &value) &&
           bytes == sizeof(value);
}
bool byte(int fd, char expected, int milliseconds) {
    pollfd descriptor{fd, POLLIN, 0};
    char value = 0;
    return poll(&descriptor, 1, milliseconds) > 0 && read(fd, &value, 1) == 1 && value == expected;
}
// No shell, PID lookup, installed test app, signal to another audio client or
// device-default mutation. The source is another mode of this exact executable.
struct Source {
    pid_t pid{};
    int input{-1}, output{-1};
    ~Source() {
        stop();
    }
    void stop() noexcept {
        if (input >= 0) {
            close(input);
            input = -1;
        }
        if (output >= 0) {
            close(output);
            output = -1;
        }
        if (!pid)
            return;
        int status = 0;
        const auto deadline = Clock::now() + std::chrono::milliseconds(250);
        while (Clock::now() < deadline) {
            const auto waited = waitpid(pid, &status, WNOHANG);
            if (waited == pid || (waited < 0 && errno == ECHILD)) {
                pid = 0;
                return;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(2));
        }
        kill(pid, SIGKILL);
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
        }
        pid = 0;
    }
    bool prepare() {
        std::array<char, 4096> path{};
        uint32_t size = path.size();
        if (_NSGetExecutablePath(path.data(), &size))
            return false;
        const auto executable = std::filesystem::canonical(path.data()).string();
        int toChild[2]{-1, -1}, fromChild[2]{-1, -1};
        if (pipe(toChild))
            return false;
        if (pipe(fromChild)) {
            close(toChild[0]);
            close(toChild[1]);
            return false;
        }
        // Engine consent launches preserve 0..2. Refuse an unusual descriptor
        // layout rather than close a child's newly duplicated standard stream.
        if (toChild[0] < 3 || fromChild[0] < 3) {
            for (int fd : {toChild[0], toChild[1], fromChild[0], fromChild[1]})
                close(fd);
            return false;
        }
        for (int fd : {toChild[0], toChild[1], fromChild[0], fromChild[1]})
            fcntl(fd, F_SETFD, FD_CLOEXEC);
        posix_spawn_file_actions_t actions;
        int status = posix_spawn_file_actions_init(&actions);
        const bool initialized = !status;
        if (!status)
            status = posix_spawn_file_actions_adddup2(&actions, toChild[0], 0);
        if (!status)
            status = posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1);
        if (!status)
            status = posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);
        for (int fd : {toChild[0], toChild[1], fromChild[0], fromChild[1]})
            if (!status)
                status = posix_spawn_file_actions_addclose(&actions, fd);
        char mode[] = "--application-capture-test-source";
        char* argv[]{const_cast<char*>(executable.c_str()), mode, nullptr};
        if (!status)
            status = posix_spawn(&pid, executable.c_str(), &actions, nullptr, argv, environ);
        if (initialized)
            posix_spawn_file_actions_destroy(&actions);
        close(toChild[0]);
        close(fromChild[1]);
        input = toChild[1];
        output = fromChild[0];
        if (status)
            return false;
        fcntl(input, F_SETNOSIGPIPE, 1);
        return write(input, "P", 1) == 1 && byte(output, 'R', 3000);
    }
    bool start() {
        // Avoid SIGPIPE when a child exits between preparation and this write.
        fcntl(input, F_SETNOSIGPIPE, 1);
        return write(input, "G", 1) == 1 && byte(output, 'S', 3000);
    }
};
struct Tap {
    AudioObjectID tap{}, aggregate{};
    AudioDeviceIOProcID io{};
    bool started{};
    AudioStreamBasicDescription format{};
    std::vector<float> samples = std::vector<float>(192000 * 2);
    size_t frames{}; // IO writer only; read after stop/join.
    OSStatus error{};
    ~Tap() {
        stop();
        if (io)
            AudioDeviceDestroyIOProcID(aggregate, io);
        if (aggregate)
            AudioHardwareDestroyAggregateDevice(aggregate);
        if (tap)
            AudioHardwareDestroyProcessTap(tap);
    }
    void stop() noexcept {
        if (started)
            AudioDeviceStop(aggregate, io);
        started = false;
    }
    static OSStatus receive(AudioObjectID, const AudioTimeStamp*, const AudioBufferList* input,
                            const AudioTimeStamp*, AudioBufferList*, const AudioTimeStamp*,
                            void* context) {
        auto& self = *static_cast<Tap*>(context);
        if (!input || input->mNumberBuffers != 1 || input->mBuffers[0].mNumberChannels != 2 ||
            !input->mBuffers[0].mData || input->mBuffers[0].mDataByteSize % (2 * sizeof(float)))
            return noErr;
        const auto count = std::min<size_t>(input->mBuffers[0].mDataByteSize / (2 * sizeof(float)),
                                            self.samples.size() / 2 - self.frames);
        std::copy_n(static_cast<const float*>(input->mBuffers[0].mData), count * 2,
                    self.samples.data() + self.frames * 2);
        self.frames += count;
        return noErr;
    }
    bool start(pid_t pid) {
        AudioObjectID process{};
        auto address = property(kAudioHardwarePropertyTranslatePIDToProcessObject);
        UInt32 bytes = sizeof(process);
        error = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(pid), &pid,
                                           &bytes, &process);
        if (error || !process)
            return false;
        auto* description = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[ @(process) ]];
        description.name = @"LoopZ consent verification";
        description.privateTap = YES;
        // Always-muted, including before the aggregate reader starts. Do not
        // use MutedWhenTapped, which explicitly permits output before a reader.
        description.muteBehavior = CATapMuted;
        error = AudioHardwareCreateProcessTap(description, &tap);
        if (error)
            return false;
        if (!get(tap, kAudioTapPropertyFormat, format) ||
            format.mFormatID != kAudioFormatLinearPCM ||
            !(format.mFormatFlags & kAudioFormatFlagIsFloat) ||
            (format.mFormatFlags &
             (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian)) ||
            format.mBitsPerChannel != 32 || format.mBytesPerFrame != 2 * sizeof(float) ||
            format.mChannelsPerFrame != 2 || !std::isfinite(format.mSampleRate) ||
            format.mSampleRate < 8000 || format.mSampleRate > 192000)
            return false;
        auto* definition = @{
            @kAudioAggregateDeviceNameKey : @"LoopZ consent capture",
            @kAudioAggregateDeviceUIDKey : NSUUID.UUID.UUIDString,
            @kAudioAggregateDeviceIsPrivateKey : @YES,
            @kAudioAggregateDeviceTapAutoStartKey : @NO,
            @kAudioAggregateDeviceTapListKey : @[ @{
                @kAudioSubTapUIDKey : description.UUID.UUIDString,
                @kAudioSubTapDriftCompensationKey : @NO
            } ]
        };
        error =
            AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)definition, &aggregate);
        if (!error)
            error = AudioDeviceCreateIOProcID(aggregate, receive, this, &io);
        if (!error)
            error = AudioDeviceStart(aggregate, io);
        started = !error;
        return started;
    }
};
struct Tone {
    double rate{48000};
    uint64_t frame{};
    static OSStatus render(void* context, AudioUnitRenderActionFlags*, const AudioTimeStamp*,
                           UInt32, UInt32 frames, AudioBufferList* output) {
        auto& self = *static_cast<Tone*>(context);
        if (!output || output->mNumberBuffers != 2)
            return kAudio_ParamError;
        for (unsigned channel = 0; channel < 2; ++channel) {
            auto& buffer = output->mBuffers[channel];
            if (!buffer.mData || buffer.mNumberChannels != 1 ||
                buffer.mDataByteSize < frames * sizeof(float))
                return kAudio_ParamError;
            auto* samples = static_cast<float*>(buffer.mData);
            for (UInt32 frame = 0; frame < frames; ++frame)
                samples[frame] =
                    applicationCaptureTestSample(self.frame + frame, self.rate, channel);
        }
        self.frame += frames;
        return noErr;
    }
};
} // namespace

ConsentCommand consentCommand(int argc, const char* const* argv) noexcept {
    ConsentCommand result = ConsentCommand::None;
    for (int index = 1; index < argc; ++index) {
        const std::string_view flag(argv[index]);
        const auto selected =
            flag == "--permission-status"                 ? ConsentCommand::Status
            : flag == "--request-microphone"              ? ConsentCommand::Microphone
            : flag == "--verify-application-capture"      ? ConsentCommand::ApplicationCapture
            : flag == "--application-capture-test-source" ? ConsentCommand::TestSource
                                                          : ConsentCommand::None;
        if (selected != ConsentCommand::None) {
            if (argc != 2)
                return ConsentCommand::Invalid;
            result = selected;
        }
    }
    return result;
}
const char* permissionName(ApplicationCapturePermission value) noexcept {
    switch (value) {
    case ApplicationCapturePermission::Authorized:
        return "authorized";
    case ApplicationCapturePermission::Denied:
        return "denied";
    case ApplicationCapturePermission::Unverified:
        return "unverified";
    }
    return "unverified";
}
ApplicationCapturePermission applicationCapturePermission(ApplicationCaptureEvidence e) noexcept {
    if (e.denied)
        return ApplicationCapturePermission::Denied;
    return e.tapStarted && e.sourceStarted && e.knownSignal
               ? ApplicationCapturePermission::Authorized
               : ApplicationCapturePermission::Unverified;
}
ApplicationCaptureEvidence verifyApplicationCapture(const ApplicationCaptureProbe& probe) {
    ApplicationCaptureEvidence evidence;
    evidence.tapStarted = probe.startMutedTap();
    if (evidence.tapStarted)
        evidence.sourceStarted = probe.startSource();
    if (evidence.sourceStarted)
        evidence.knownSignal = probe.receiveKnownSignal();
    evidence.denied = probe.denied();
    return evidence;
}
void recordApplicationCaptureProof(ApplicationCaptureEvidence evidence) noexcept {
    proof.store(applicationCapturePermission(evidence), std::memory_order_relaxed);
    proofTime.store(now(), std::memory_order_release);
}
ApplicationCapturePermission liveApplicationCapturePermission() noexcept {
    const auto time = proofTime.load(std::memory_order_acquire);
    if (!time || now() - time > 5000)
        return ApplicationCapturePermission::Unverified;
    return proof.load(std::memory_order_relaxed);
}
ApplicationCaptureRequest verifyApplicationCapture() {
    // Construction order is deliberate: the source is reaped before the muted
    // tap is destroyed, including on all early returns and exceptions.
    recordApplicationCaptureProof({});
    Tap tap;
    Source source;
    ApplicationCaptureRequest result{{}, "source-unavailable"};
    if (!source.prepare())
        return result;
    result.evidence = verifyApplicationCapture(
        {[&] {
             return tap.start(source.pid);
         },
         [&] {
             return source.start();
         },
         [&] {
             std::this_thread::sleep_for(std::chrono::seconds(1));
             source.stop();
             tap.stop();
             return applicationCaptureKnownSignal(std::span(tap.samples.data(), tap.frames * 2),
                                                  tap.format.mSampleRate);
         },
         [&] {
             return tap.error == kAudioDevicePermissionsError;
         }});
    const auto status = applicationCapturePermission(result.evidence);
    result.detail = status == ApplicationCapturePermission::Authorized ? "known-signal-received"
                    : status == ApplicationCapturePermission::Denied   ? "permission-denied"
                    : !result.evidence.tapStarted                      ? "tap-unavailable"
                    : !result.evidence.sourceStarted ? "source-unavailable"
                                                     : "known-signal-not-received";
    recordApplicationCaptureProof(result.evidence);
    return result;
}
int applicationCaptureTestSource() {
    // A private pipe handshake is required before even preparing IO. Invoking
    // this internal mode from a terminal cannot start a test tone.
    if (isatty(0) || isatty(1) || !byte(0, 'P', 1000))
        return 2;
    Tone tone;
    AudioComponentDescription description{kAudioUnitType_Output, kAudioUnitSubType_HALOutput,
                                          kAudioUnitManufacturer_Apple, 0, 0};
    AudioUnit unit = nullptr;
    auto component = AudioComponentFindNext(nullptr, &description);
    if (!component || AudioComponentInstanceNew(component, &unit))
        return 1;
    struct Cleanup {
        AudioUnit unit;
        ~Cleanup() {
            AudioOutputUnitStop(unit);
            AudioUnitUninitialize(unit);
            AudioComponentInstanceDispose(unit);
        }
    } cleanup{unit};
    AudioDeviceID device{};
    if (!get(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, device) ||
        !device)
        return 1;
    if (AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                             0, &device, sizeof(device)))
        return 1;
    if (!get(device, kAudioDevicePropertyNominalSampleRate, tone.rate) ||
        !std::isfinite(tone.rate) || tone.rate < 8000 || tone.rate > 192000)
        return 1;
    AudioStreamBasicDescription format{tone.rate,
                                       kAudioFormatLinearPCM,
                                       static_cast<UInt32>(kAudioFormatFlagsNativeFloatPacked) |
                                           kAudioFormatFlagIsNonInterleaved,
                                       sizeof(float),
                                       1,
                                       sizeof(float),
                                       2,
                                       32,
                                       0};
    AURenderCallbackStruct callback{Tone::render, &tone};
    if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                             &format, sizeof(format)) ||
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                             &callback, sizeof(callback)) ||
        AudioUnitInitialize(unit))
        return 1;
    fcntl(1, F_SETNOSIGPIPE, 1);
    if (write(1, "R", 1) != 1 || !byte(0, 'G', 5000))
        return 1;
    if (AudioOutputUnitStart(unit) || write(1, "S", 1) != 1)
        return 1;
    // EOF from the parent stops only this source. A hard upper bound also
    // prevents a stalled observer from leaving a test source running.
    pollfd control{0, POLLIN, 0};
    poll(&control, 1, 2000);
    return 0;
}
} // namespace loopz::macos
