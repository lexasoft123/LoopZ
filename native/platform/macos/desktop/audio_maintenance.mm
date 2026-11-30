#include "../include/loopz/macos/identity_recognition.hpp"
#include "engine_location.hpp"
#include "engine_migration.hpp"
#include "identity_migration.hpp"
#include <sys/xattr.h>
#include <loopz/macos/audio_host_identity.hpp>
#include "audio_maintenance.hpp"
#include "audio_maintenance_service.hpp"
#include "app_log.hpp"
#include "audio_maintenance_testing.hpp"
#include "maintenance_files.hpp"
#include "maintenance_host_policy.hpp"
#include "session_host.hpp"
#include "catalog_channel.hpp"
#include <loopz/macos/route_store.hpp>
#import <Security/Security.h>
#include <CoreAudio/CoreAudio.h>
#include <libproc.h>
#include <sys/proc_info.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/file.h>
#include <dirent.h>
#include <sys/stat.h>
#include <pwd.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <algorithm>
#include <array>
#include <future>
#include <chrono>
#include <cerrno>
#include <optional>
#include <set>
#include <thread>
#include <tuple>
#include <mach/mach_time.h>

namespace loopz::macos {
namespace {
namespace fs = std::filesystem;
using namespace std::chrono_literals;
thread_local fs::path support = "/Library/Application Support/LoopZ";
thread_local fs::path driver = "/Library/Audio/Plug-Ins/HAL/LoopZAudio.driver";
thread_local fs::path preferred = installedEngineTarget;
thread_local fs::path engine = installedEngineTarget;
thread_local fs::path daemon = "/Library/LaunchDaemons/" LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON "";
thread_local fs::path legacy = legacyEnginePath;
thread_local fs::path accounts = "/Users";
thread_local AudioMaintenanceFixture* fixture = nullptr;
thread_local bool identityProofRenewalFailed = false;
thread_local bool identitySetupRetirementPending = false;
thread_local bool identityMachineCleanupPending = false;
thread_local bool identityDefaultsQuarantined = false;
thread_local bool identityDefaultsAttempted = false;
thread_local bool identityDefaultsCancelled = false;
thread_local std::optional<std::chrono::steady_clock::time_point> audioClientStarted;
thread_local int64_t audioClientWallStart = 0;
thread_local std::chrono::milliseconds audioClientBudget{600000};
thread_local std::chrono::steady_clock::time_point audioRequestStarted;
thread_local bool audioReloadSignalled = false, audioRecoveryObservation = false;
thread_local unsigned audioReloadGeneration = 0;
thread_local std::chrono::milliseconds audioObservedReady{0};
thread_local std::chrono::milliseconds audioPreReloadWait{0};
thread_local bool audioMeasuringWait = false;
thread_local std::string audioBootSessionId;
thread_local bool audioRequestActive = false;
void saveIdentityMarker(const fs::path&, NSDictionary*);
void removeIdentityMarker(const fs::path&);
std::string readAudioBootSession() {
    if (fixture)
        return fixture->bootSession ? fixture->bootSession() : "fixture-boot-A";
    char value[64]{};
    size_t length = sizeof(value);
    if (sysctlbyname("kern.bootsessionuuid", value, &length, nullptr, 0) || !length ||
        length > sizeof(value))
        throw AudioNotReady("The current Mac startup could not be verified. Try again later.");
    NSString* normalized = [[NSUUID alloc] initWithUUIDString:@(value)].UUIDString;
    if (!normalized)
        throw AudioNotReady("The current Mac startup identity is invalid.");
    return normalized.UTF8String;
}
bool audioMarkerFromEarlierBoot(const fs::path& path, NSDictionary* marker) {
    if ([marker[@"bootSession"] isKindOfClass:NSString.class])
        return ![marker[@"bootSession"] isEqual:@(audioBootSessionId.c_str())];
    timeval boot{};
    size_t size = sizeof(boot);
    struct stat info{};
    const bool known = fixture ? (fixture->bootTime && (boot.tv_sec = fixture->bootTime()) > 0)
                               : !sysctlbyname("kern.boottime", &boot, &size, nullptr, 0);
    if (known && boot.tv_sec > 0 && !lstat(path.c_str(), &info) &&
        info.st_mtimespec.tv_sec < boot.tv_sec)
        return true;
    // Upgrade a legacy/future-dated marker once; wall-clock skew must not keep
    // it bound to every future boot. Subsequent checks use the boot UUID.
    NSMutableDictionary* upgraded = [marker mutableCopy];
    upgraded[@"bootSession"] = @(audioBootSessionId.c_str());
    saveIdentityMarker(path, upgraded);
    return false;
}
using AudioProgressStage =
    std::tuple<std::chrono::steady_clock::time_point, int64_t, std::chrono::milliseconds>;
thread_local std::optional<AudioProgressStage> audioProgressStage;
auto audioNow() {
    return fixture && fixture->audioNow ? fixture->audioNow() : std::chrono::steady_clock::now();
}
struct PreReloadAudioWait {
    bool owner{!audioMeasuringWait};
    std::chrono::steady_clock::time_point start{audioNow()};
    PreReloadAudioWait() {
        audioMeasuringWait = true;
    }
    ~PreReloadAudioWait() {
        if (owner) {
            if (!audioReloadSignalled)
                audioPreReloadWait += std::max(
                    0ms, std::chrono::duration_cast<std::chrono::milliseconds>(audioNow() - start));
            audioMeasuringWait = false;
        }
    }
};
auto audioRequestRemaining() {
    return std::max(0ms, std::chrono::duration_cast<std::chrono::milliseconds>(audioRequestStarted +
                                                                               840s - audioNow()));
}
std::chrono::milliseconds audioClientRemainingBudget() {
    if (!audioClientStarted) {
        audioClientStarted = audioNow();
        audioClientBudget = std::min(600000ms, audioRequestRemaining());
        audioClientWallStart = static_cast<int64_t>(NSDate.date.timeIntervalSince1970 * 1000);
    }
    return std::max(0ms, std::chrono::duration_cast<std::chrono::milliseconds>(
                             *audioClientStarted + audioClientBudget - audioNow()));
}
int64_t publishAudioClientProgress(bool waiting = false) {
    audioClientRemainingBudget();
    const auto start = audioProgressStage ? std::get<0>(*audioProgressStage) : *audioClientStarted;
    const auto wall = audioProgressStage ? std::get<1>(*audioProgressStage) : audioClientWallStart;
    const auto budget =
        audioProgressStage ? std::get<2>(*audioProgressStage).count() : audioClientBudget.count();
    const auto elapsed =
        std::chrono::duration_cast<std::chrono::milliseconds>(audioNow() - start).count();
    if (!audioReloadSignalled && (!waiting || elapsed < 3000))
        return elapsed;
    publishAudioRestartProgress(@{
        @"maintenancePhase" : @"audio-restarting",
        @"audioRestartElapsedMs" : @(elapsed),
        @"audioRestartStartedMs" : @(wall),
        @"audioRestartDeadlineMs" : @(wall + budget),
        @"audioRestartBudgetMs" : @(budget)
    });
    return elapsed;
}
struct AudioClientProgressWindow {
    std::optional<AudioProgressStage> previous{audioProgressStage};
    explicit AudioClientProgressWindow(std::chrono::milliseconds budget) {
        audioProgressStage = AudioProgressStage{
            audioNow(), static_cast<int64_t>(NSDate.date.timeIntervalSince1970 * 1000), budget};
    }
    ~AudioClientProgressWindow() {
        audioProgressStage = previous;
    }
};
uid_t installOwner() {
    return fixture ? geteuid() : 0;
}
gid_t installGroup() {
    return fixture ? getegid() : 0;
}
void checkpoint(const char* phase) {
    if (fixture && fixture->checkpoint)
        fixture->checkpoint(phase);
}
constexpr auto brokerLabel = "system/" LOOPZ_ID_LAUNCHD_LABELS_ROUTING_DAEMON "";
constexpr auto sessionName = engineJobLabel;
void require(bool value, const char* message) {
    if (!value)
        throw std::runtime_error(message);
}
NSString* text(const fs::path& path) {
    return @(path.c_str());
}
NSString* pin(NSString* identifier) {
    return
        [NSString stringWithFormat:@"anchor apple generic and %@ and "
                                   @"certificate leaf[subject.OU] = \"" LOOPZ_ID_TEAM_ID "\" and "
                                   @"certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
                                   @(loopz_identity::pinClause(identifier.UTF8String).c_str())];
}
void verify(const fs::path& path, NSString* identifier, bool apple = false, bool exact = false) {
    if (fixture) {
        fixture->verify(path, identifier);
        return;
    }
    SecStaticCodeRef code = nullptr;
    SecRequirementRef requirement = nullptr;
    NSString* expected =
        apple   ? [@"anchor apple and identifier \"" stringByAppendingFormat:@"%@\"", identifier]
        : exact ? [NSString stringWithFormat:
                                @"anchor apple generic and identifier \"%@\" and certificate "
                                @"leaf[subject.OU] = \"" LOOPZ_ID_TEAM_ID
                                 "\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
                                identifier]
                : pin(identifier);
    auto status = SecRequirementCreateWithString((__bridge CFStringRef)expected, kSecCSDefaultFlags,
                                                 &requirement);
    if (!status)
        status = SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:text(path)],
                                             kSecCSDefaultFlags, &code);
    if (!status)
        status = SecStaticCodeCheckValidity(
            code, kSecCSStrictValidate | kSecCSCheckAllArchitectures, requirement);
    if (code)
        CFRelease(code);
    if (requirement)
        CFRelease(requirement);
    require(status == errSecSuccess, "An audio component could not be verified.");
}
void verifyEngineStage(const fs::path& bundle) {
    verify(bundle, @(engineBundleIdentifier));
    std::vector<fs::path> paths{bundle};
    for (const auto& item : fs::recursive_directory_iterator(bundle))
        paths.push_back(item.path());
    for (const auto& path : paths) {
        errno = 0;
        const auto size =
            getxattr(path.c_str(), "com.apple.quarantine", nullptr, 0, 0, XATTR_NOFOLLOW);
        require(size < 0 && errno == ENOATTR,
                "The staged Engine has quarantine metadata or could not be inspected.");
    }
}
void protectedDirectory(const fs::path& path) {
    if (fixture)
        return;
    if (path == "/")
        return;
    protectedDirectory(path.parent_path());
    struct stat info{};
    require(!lstat(path.c_str(), &info) && S_ISDIR(info.st_mode) && info.st_uid == 0 &&
                !(info.st_mode & 0002) &&
                (!(info.st_mode & 0020) || (path == "/Applications" && info.st_gid == 80)),
            "Audio maintenance requires protected system directories.");
}

void validateInstalledEntry(const fs::path& root, bool userOwned, uid_t uid) {
    if (!fs::exists(fs::symlink_status(root)))
        return;
    std::vector<fs::path> paths{root};
    if (fs::is_directory(fs::symlink_status(root)))
        for (const auto& item : fs::recursive_directory_iterator(root)) {
            require(paths.size() < 4096, "Installed audio component has too many files.");
            paths.push_back(item.path());
        }
    for (const auto& path : paths) {
        struct stat info{};
        require(!lstat(path.c_str(), &info),
                "An installed audio component could not be inspected.");
        const auto owner = fixture && fixture->installedEntryOwner
                               ? fixture->installedEntryOwner(path, info.st_uid)
                               : info.st_uid;
        const auto rootOwner =
            fixture && fixture->installedRootOwner ? *fixture->installedRootOwner : installOwner();
        require((S_ISREG(info.st_mode) || S_ISDIR(info.st_mode)) &&
                    (owner == rootOwner || (userOwned && owner == uid)) && !(info.st_mode & 0022) &&
                    (S_ISDIR(info.st_mode) || info.st_nlink == 1),
                "An installed audio component is not safely owned. No files were replaced.");
    }
}
NSDictionary* dictionary(const std::string& bytes) {
    NSData* data = [NSData dataWithBytes:bytes.data() length:bytes.size()];
    id result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    require([result isKindOfClass:NSDictionary.class],
            "The audio verification response is invalid.");
    return result;
}
NSData* boundedData(const fs::path& path, size_t maximum) {
    const int fd = open(path.c_str(), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    require(fd >= 0, "The saved mix could not be opened safely.");
    struct Descriptor {
        int value;
        ~Descriptor() {
            close(value);
        }
    } descriptor{fd};
    struct stat info{};
    require(!fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_nlink == 1 && info.st_size > 0 &&
                static_cast<uint64_t>(info.st_size) <= maximum,
            "The saved mix is invalid or too large.");
    NSMutableData* data = [NSMutableData dataWithLength:static_cast<NSUInteger>(info.st_size)];
    size_t done = 0;
    while (done < data.length) {
        const auto count =
            read(fd, static_cast<char*>(data.mutableBytes) + done, data.length - done);
        if (count < 0 && errno == EINTR)
            continue;
        require(count > 0, "The saved mix changed while being read.");
        done += static_cast<size_t>(count);
    }
    return data;
}
NSDictionary* plist(const fs::path& path, off_t maximumBytes = 65536) {
    const int fd = open(path.c_str(), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    require(fd >= 0, "The saved audio session could not be opened.");
    struct stat info{};
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_nlink != 1 || info.st_size < 1 ||
        info.st_size > maximumBytes) {
        close(fd);
        throw std::runtime_error("Invalid saved audio session file.");
    }
    NSMutableData* data = [NSMutableData dataWithLength:static_cast<NSUInteger>(info.st_size)];
    size_t done = 0;
    while (done < data.length) {
        const auto count =
            read(fd, static_cast<char*>(data.mutableBytes) + done, data.length - done);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0) {
            close(fd);
            throw std::runtime_error("The saved audio session changed.");
        }
        done += static_cast<size_t>(count);
    }
    close(fd);
    id result = [NSPropertyListSerialization propertyListWithData:data
                                                          options:NSPropertyListImmutable
                                                           format:nil
                                                            error:nil];
    require([result isKindOfClass:NSDictionary.class], "Invalid saved audio session.");
    return result;
}
void saveSessionContext(NSDictionary* record) {
    // Runtime/catalog JSON includes optional NSNull values, which a property
    // list cannot represent. Preserve those snapshots as checked JSON blobs.
    NSMutableDictionary* stored = [record mutableCopy];
    for (NSString* key in @[ @"state", @"catalog", @"consent" ]) {
        if (!record[key])
            continue;
        NSData* bytes = [NSJSONSerialization dataWithJSONObject:record[key] options:0 error:nil];
        require(bytes && bytes.length, "Audio recovery snapshot could not be serialized.");
        stored[key] = bytes;
    }
    NSData* data = [NSPropertyListSerialization dataWithPropertyList:stored
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    require(data && data.length && data.length <= 32 * 1024 * 1024,
            "Audio recovery context could not be serialized.");
    const auto temporary = support / (".session-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
    const int fd =
        open(temporary.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    require(fd >= 0, "Audio recovery context could not be created.");
    const auto count = write(fd, data.bytes, data.length);
    const bool saved = count == static_cast<ssize_t>(data.length) && !fsync(fd);
    close(fd);
    require(saved, "Audio recovery context could not be saved.");
    fs::rename(temporary, support / "maintenance-session.plist");
    syncAudioTree(support / "maintenance-session.plist");
}
SessionCommandResult command(std::vector<std::string> args, bool checked = true,
                             std::chrono::milliseconds timeout = 10s,
                             SessionCommandBudget budget = SessionCommandBudget::Ordinary) {
    if (audioRequestActive) {
        const auto headroom = std::chrono::duration_cast<std::chrono::milliseconds>(
                                  audioRequestStarted + 880s - audioNow()) -
                              3s;
        if (headroom <= 0ms)
            throw AudioNotReady(
                "Audio recovery reached its reply deadline; recovery files were retained.");
        timeout = std::min(timeout, headroom);
    }
    if (fixture) {
        auto result = fixture->command(args, false);
        if (checked && result.exitCode)
            throw std::runtime_error("Fixture command failed: " + args.front());
        return result;
    }
    SessionCommandResult result;
    try {
        result = sessionCommand(args, timeout, nullptr, SessionCommandOutput::Combined,
                                32 * 1024 * 1024, SessionCommandResponsibility::Inherit, budget);
    } catch (const SessionCommandError& error) {
        const auto message = "Audio maintenance: " + fs::path(args.front()).filename().string() +
                             ": " + error.what();
        throw SessionCommandError(error.failure, message.c_str(), error.launched);
    } catch (const std::runtime_error& error) {
        throw std::runtime_error("Audio maintenance: " +
                                 fs::path(args.front()).filename().string() + ": " + error.what());
    }
    if (checked && result.exitCode != 0)
        throw std::runtime_error(
            "Audio maintenance: " + fs::path(args.front()).filename().string() + " failed (" +
            std::to_string(result.exitCode) + "): " + result.output.substr(0, 512));
    return result;
}
// launchd reports a service that is not in its domain as ESRCH. `print` exits
// 113 (3 on older releases) with "Could not find service"; `bootout` exits 3
// with "Boot-out failed: 3: No such process". Any other result is not proof of
// absence and stays a failure.
bool launchdServiceListed(const SessionCommandResult& status, const char* uninspectable) {
    if (!status.exitCode)
        return true;
    require((status.exitCode == 3 || status.exitCode == 113) &&
                status.output.find("Could not find service") != std::string::npos,
            uninspectable);
    return false;
}
bool launchdBootoutFoundNoService(const SessionCommandResult& result) {
    return (result.exitCode == 3 && result.output.find("No such process") != std::string::npos) ||
           ((result.exitCode == 3 || result.exitCode == 113) &&
            result.output.find("Could not find service") != std::string::npos);
}
// Stop one launchd service and return only after launchd no longer lists it.
// bootout can return while a KeepAlive job is still being torn down (its
// ExitTimeOut is 5 s), and a bootout issued during that teardown, or for a job
// that has already gone, reports ESRCH. Both mean the service is stopping or
// stopped, so this is idempotent. Any other bootout error, or a service still
// listed after the teardown deadline, is a real failure for the caller to roll back.
void bootoutService(const std::string& target,
                    const char* uninspectable = "A LoopZ background job could not be inspected.") {
    const auto listed = [&] {
        return launchdServiceListed(command({"/bin/launchctl", "print", target}, false),
                                    uninspectable);
    };
    const auto result = command({"/bin/launchctl", "bootout", target}, false);
    const bool notFound = launchdBootoutFoundNoService(result);
    if (result.exitCode && !notFound)
        throw std::runtime_error("Audio maintenance: launchctl bootout " + target + " failed (" +
                                 std::to_string(result.exitCode) +
                                 "): " + result.output.substr(0, 512));
    const auto deadline = std::chrono::steady_clock::now() + (fixture ? 250ms : 12s);
    while (listed()) {
        if (std::chrono::steady_clock::now() >= deadline)
            throw std::runtime_error("Audio maintenance: " + target +
                                     " is still loaded after launchctl bootout (" +
                                     std::to_string(result.exitCode) + ").");
        std::this_thread::sleep_for(fixture ? 1ms : 50ms);
    }
    if (notFound)
        AppLog::shared().info("helper", "launchctl bootout " + target +
                                            ": the service was already stopped (" +
                                            std::to_string(result.exitCode) + ")");
}
// True when launchd's print of a loaded job shows exactly this plist path and
// argv (and program, when given). launchctl has no structured format, so whole
// trimmed lines are compared and anything unexpected fails closed.
bool loadedDefinitionMatches(const SessionCommandResult& status, const fs::path& path,
                             NSDictionary* definition, NSString* program = nil) {
    if (!definition || status.exitCode)
        return false;
    NSString* output = [[NSString alloc] initWithBytes:status.output.data()
                                                length:status.output.size()
                                              encoding:NSUTF8StringEncoding];
    NSMutableArray* lines = [NSMutableArray array];
    for (NSString* line in [output componentsSeparatedByString:@"\n"])
        [lines
            addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
    NSArray* args = definition[@"ProgramArguments"];
    if (![args isKindOfClass:NSArray.class] || !args.count ||
        ![lines containsObject:[@"path = " stringByAppendingString:text(path)]] ||
        ![lines containsObject:[@"program = " stringByAppendingString:program ?: args[0]]])
        return false;
    const auto first = [lines indexOfObject:@"arguments = {"];
    if (first == NSNotFound || first + args.count + 1 >= lines.count)
        return false;
    for (NSUInteger i = 0; i < args.count; ++i)
        if (![lines[first + i + 1] isEqual:args[i]])
            return false;
    return [lines[first + args.count + 1] isEqual:@"}"];
}
// Bootstrap one launchd service and return only once launchd lists the
// expected job. A bootstrap that races a teardown can fail transiently (EIO or
// EALREADY); retry a bounded number of times. A listed job counts as loaded
// only when `expected` authenticates its definition: a different job that
// occupies the label is a failure, never a restoration.
void bootstrapService(
    const std::string& target, const std::function<SessionCommandResult()>& bootstrap,
    const std::function<bool(const SessionCommandResult&)>& expected,
    const char* uninspectable = "A LoopZ background job could not be inspected.") {
    SessionCommandResult last;
    for (int attempt = 0; attempt < 3; ++attempt) {
        if (attempt)
            std::this_thread::sleep_for(fixture ? 0ms : 500ms);
        last = bootstrap();
        const auto deadline =
            std::chrono::steady_clock::now() + (fixture ? 5ms : (last.exitCode ? 1s : 5s));
        while (true) {
            const auto status = command({"/bin/launchctl", "print", target}, false);
            if (launchdServiceListed(status, uninspectable)) {
                if (expected(status))
                    return;
                throw std::runtime_error("Audio maintenance: " + target +
                                         " is occupied by a different job after launchctl "
                                         "bootstrap (" +
                                         std::to_string(last.exitCode) + ").");
            }
            if (std::chrono::steady_clock::now() >= deadline)
                break;
            std::this_thread::sleep_for(fixture ? 1ms : 50ms);
        }
    }
    throw std::runtime_error("Audio maintenance: launchctl bootstrap " + target + " failed (" +
                             std::to_string(last.exitCode) + "): " + last.output.substr(0, 512));
}
void bootstrapSystemService(const std::string& target, const fs::path& plist,
                            NSDictionary* definition) {
    bootstrapService(
        target,
        [&] {
            return command({"/bin/launchctl", "bootstrap", "system", plist.string()}, false);
        },
        [&](const SessionCommandResult& status) {
            return loadedDefinitionMatches(status, plist, definition);
        });
}
struct Process {
    pid_t pid{};
    uid_t uid{};
    uint64_t seconds{}, microseconds{};
    std::string path;
    bool operator==(const Process&) const = default;
};
Process identity(pid_t pid) {
    proc_bsdinfo info{};
    char path[PROC_PIDPATHINFO_MAXSIZE]{};
    require(pid > 1 &&
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) &&
                info.pbi_pid == static_cast<uint32_t>(pid) && info.pbi_start_tvsec &&
                proc_pidpath(pid, path, sizeof(path)) > 0,
            "An audio process identity could not be verified.");
    return {pid, info.pbi_uid, info.pbi_start_tvsec, info.pbi_start_tvusec, path};
}
Process coreAudio();
std::optional<AirPlayRestartProcess> airPlayProcess();
bool processIdentityMatches(const Process& expected) {
    if (fixture) {
        const auto observed = fixture->processIdentity ? fixture->processIdentity(expected.pid)
                              : expected.path == "/usr/libexec/AirPlayXPCHelper"
                                  ? airPlayProcess()
                                  : std::optional(AirPlayRestartProcess{
                                        expected.pid, expected.uid, coreAudio().seconds,
                                        expected.microseconds, expected.path});
        return observed && Process{observed->pid, observed->uid, observed->seconds,
                                   observed->microseconds, observed->path} == expected;
    }
    return identity(expected.pid) == expected;
}
bool coreAudioProcessIsAlive(const Process& expected) {
    if (!processIdentityMatches(expected))
        return false;
    if (fixture)
        return fixture->coreAudioAlive ? fixture->coreAudioAlive() : true;
    proc_bsdinfo info{};
    return proc_pidinfo(expected.pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) &&
           info.pbi_status != SZOMB && processIdentityMatches(expected);
}
std::vector<pid_t> pids() {
    const int bytes = proc_listallpids(nullptr, 0);
    require(bytes > 0 && bytes <= 1000000, "Audio process enumeration failed.");
    std::vector<pid_t> result(static_cast<size_t>(bytes) + 128);
    const int count =
        proc_listallpids(result.data(), static_cast<int>(result.size() * sizeof(pid_t)));
    require(count > 0 && static_cast<size_t>(count) < result.size(),
            "Audio process enumeration changed.");
    result.resize(static_cast<size_t>(count));
    return result;
}
Process coreAudio() {
    if (fixture)
        return {1, geteuid(),
                fixture->coreAudioGeneration ? fixture->coreAudioGeneration()
                                             : 1 + fixture->coreAudioReloads,
                0, "fixture-core-audio"};
    std::optional<Process> found;
    for (const auto pid : pids()) {
        char path[PROC_PIDPATHINFO_MAXSIZE]{};
        if (proc_pidpath(pid, path, sizeof(path)) <= 0 ||
            std::string_view(path) != "/usr/sbin/coreaudiod")
            continue;
        const auto candidate = identity(pid);
        const auto* user = getpwnam("_coreaudiod");
        if (!user || candidate.uid != user->pw_uid)
            continue;
        require(!found, "Core Audio identity is ambiguous.");
        found = candidate;
    }
    if (!found)
        throw AudioNotReady(
            "Core Audio is not available yet. Its pending restart will not be repeated.");
    return *found;
}
std::optional<AirPlayRestartProcess> airPlayProcess() {
    if (fixture && fixture->airPlayObservation) {
        const auto observation = fixture->airPlayObservation();
        return observation ? checkedAirPlayObservation(*observation, kSecCodeStatusPlatform)
                           : std::nullopt;
    }
    if (fixture)
        return fixture->airPlayProcess ? fixture->airPlayProcess() : std::nullopt;
    std::optional<AirPlayRestartProcess> found;
    for (const auto pid : pids()) {
        char path[PROC_PIDPATHINFO_MAXSIZE]{};
        if (proc_pidpath(pid, path, sizeof(path)) <= 0 ||
            std::string_view(path) != "/usr/libexec/AirPlayXPCHelper")
            continue;
        const auto process = identity(pid);
        if (process.uid != 0)
            continue;
        require(!found, "AirPlay helper identity is ambiguous.");
        SecCodeRef code = nullptr;
        SecRequirementRef requirement = nullptr;
        CFDictionaryRef information = nullptr;
        auto status = SecRequirementCreateWithString((__bridge CFStringRef)
                                                         @(airPlaySigningRequirement.data()),
                                                     kSecCSDefaultFlags, &requirement);
        NSDictionary* attributes = @{(__bridge NSString*)kSecGuestAttributePid : @(pid)};
        if (!status)
            status = SecCodeCopyGuestWithAttributes(nullptr, (__bridge CFDictionaryRef)attributes,
                                                    kSecCSDefaultFlags, &code);
        if (!status)
            status = SecCodeCheckValidity(code, kSecCSStrictValidate, requirement);
        if (!status)
            status = SecCodeCopySigningInformation(code, kSecCSDynamicInformation, &information);
        NSDictionary* signing = information ? (__bridge NSDictionary*)information : nil;
        NSNumber* flags = signing[(__bridge NSString*)kSecCodeInfoStatus];
        const bool signatureValid = !status && [flags isKindOfClass:NSNumber.class];
        const unsigned dynamicFlags =
            [flags isKindOfClass:NSNumber.class] ? flags.unsignedIntValue : 0;
        if (information)
            CFRelease(information);
        if (code)
            CFRelease(code);
        if (requirement)
            CFRelease(requirement);
        const auto job =
            command({"/bin/launchctl", "print", "system/com.apple.AirPlayXPCHelper"}, false, 2s);
        const auto after = identity(pid);
        const auto observed = checkedAirPlayObservation(
            {{pid, process.uid, process.seconds, process.microseconds, process.path},
             {after.pid, after.uid, after.seconds, after.microseconds, after.path},
             signatureValid,
             dynamicFlags,
             job.exitCode ? "" : job.output},
            kSecCodeStatusPlatform);
        require(observed.has_value(),
                "The AirPlay helper failed its signing, launchd or process identity checks.");
        found = observed;
    }
    return found;
}
struct AirPlayRestartTrace {
    std::optional<AirPlayRestartProcess> previous;
    std::chrono::steady_clock::time_point begun{std::chrono::steady_clock::now()};
};
AirPlayRestartTrace restartAirPlayBeforeCoreAudio() {
    AirPlayRestartTrace trace;
    // A surviving AirPlay helper can multiply registrations across coreaudiod
    // replacements: https://github.com/openai/codex/issues/58484 . Reset it
    // before Core Audio so its cleanup burst is not left in the new daemon.
    // Any active AirPlay stream is interrupted by this explicitly chosen reload.
    try {
        trace.previous = airPlayProcess();
        if (!trace.previous)
            return trace;
        const auto signal = [&](int value) {
            const auto current = airPlayProcess();
            require(
                current && *current == *trace.previous && airPlayRestartAllowed(*current),
                "The AirPlay helper did not pass its Apple platform and launchd identity checks.");
            if (fixture && fixture->airPlayBeforeSignal)
                fixture->airPlayBeforeSignal();
            require(processIdentityMatches({current->pid, current->uid, current->seconds,
                                            current->microseconds, current->path}),
                    "AirPlay helper changed immediately before signaling.");
            return fixture ? fixture->airPlaySignal && fixture->airPlaySignal(*current, value)
                           : kill(current->pid, value) == 0;
        };
        require(signal(SIGTERM), "The AirPlay helper could not be asked to stop.");
        const auto same = [&] {
            if (fixture) {
                const auto current = airPlayProcess();
                return current && *current == *trace.previous;
            }
            try {
                return identity(trace.previous->pid) ==
                       Process{trace.previous->pid, trace.previous->uid, trace.previous->seconds,
                               trace.previous->microseconds, trace.previous->path};
            } catch (...) {
                return false;
            }
        };
        const auto deadline = std::chrono::steady_clock::now() + (fixture ? 2ms : 2s);
        while (same() && std::chrono::steady_clock::now() < deadline)
            std::this_thread::sleep_for(fixture ? 1ms : 100ms);
        if (same())
            require(signal(SIGKILL), "The AirPlay helper did not stop within its restart bound.");
        const auto killed = std::chrono::steady_clock::now() + (fixture ? 2ms : 1s);
        while (same() && std::chrono::steady_clock::now() < killed)
            std::this_thread::sleep_for(fixture ? 1ms : 50ms);
        if (same())
            throw std::runtime_error(
                "The AirPlay helper is still stopping; continuing Core Audio recovery.");
    } catch (const std::exception& error) {
        AppLog::shared().warn("helper",
                              "AirPlayXPCHelper restart warning: " + AppLog::redact(error.what()));
    }
    return trace;
}
void logAirPlayRestart(const AirPlayRestartTrace& trace) {
    std::string current = "not running";
    try {
        const auto process = airPlayProcess();
        if (process && airPlayRestartAllowed(*process))
            current = std::to_string(process->pid);
    } catch (const std::exception& error) {
        AppLog::shared().warn("helper", "AirPlayXPCHelper observation warning: " +
                                            AppLog::redact(error.what()));
    }
    AppLog::shared().info(
        "helper", "AirPlayXPCHelper restart " +
                      (trace.previous ? std::to_string(trace.previous->pid) : "not running") +
                      " -> " + current + ", elapsed " +
                      std::to_string(std::chrono::duration_cast<std::chrono::milliseconds>(
                                         std::chrono::steady_clock::now() - trace.begun)
                                         .count()) +
                      " ms");
}
uint64_t audioDeferralNow() {
    if (fixture)
        return std::max<int64_t>(
            0, std::chrono::duration_cast<std::chrono::milliseconds>(audioNow().time_since_epoch())
                   .count());
    return audioProductionDeferralNow();
}
struct AudioDeferrals {
    NSInteger count{0};
    uint64_t resetAt{0}, deferredAt{0};
    bool present{false}, invalid{false};
    NSInteger refusals{0}, resets{0};
};
void unlinkAudioDeferral(const struct stat& info) {
    if (fixture && fixture->deferralUnlink)
        fixture->deferralUnlink();
    const int parent = open(support.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    struct stat directory{};
    const bool safe = parent >= 0 && !fstat(parent, &directory) && S_ISDIR(directory.st_mode) &&
                      directory.st_uid == installOwner() && !(directory.st_mode & 0022);
    const bool removed = safe && !unlinkat(parent, "audio-restart-deferrals.plist",
                                           S_ISDIR(info.st_mode) ? AT_REMOVEDIR : 0);
    if (parent >= 0)
        close(parent);
    require(removed, "The unsafe audio reset guidance could not be removed.");
}
bool clearAudioDeferrals(bool success = false) noexcept {
    try {
        const auto path = support / "audio-restart-deferrals.plist";
        struct stat info{};
        if (lstat(path.c_str(), &info)) {
            require(errno == ENOENT, "Audio reset guidance could not be inspected.");
            return true;
        }
        const auto owner = fixture && fixture->installedEntryOwner
                               ? fixture->installedEntryOwner(path, info.st_uid)
                               : info.st_uid;
        const auto rootOwner =
            fixture && fixture->installedRootOwner ? *fixture->installedRootOwner : installOwner();
        const bool unsafe = !S_ISREG(info.st_mode) || info.st_nlink != 1 || owner != rootOwner ||
                            (info.st_mode & 0022);
        if (unsafe) {
            try {
                unlinkAudioDeferral(info); // Remove this name only; never follow/change the inode.
                AppLog::shared().warn("helper", "Removed unsafe audio reset guidance.");
                return true;
            } catch (const std::exception& e) {
                AppLog::shared().warn("helper", e.what());
            }
        }
        if (success) {
            if (fixture && fixture->deferralClear)
                fixture->deferralClear();
            unlinkAudioDeferral(info);
            return true;
        }
        timeval boot{};
        size_t size = sizeof(boot);
        const bool known = fixture ? (fixture->bootTime && (boot.tv_sec = fixture->bootTime()) > 0)
                                   : !sysctlbyname("kern.boottime", &boot, &size, nullptr, 0);
        if (known && boot.tv_sec > 0 && info.st_mtimespec.tv_sec < boot.tv_sec) {
            try {
                unlinkAudioDeferral(info);
            } catch (const std::exception& e) {
                AppLog::shared().warn("helper", e.what());
            }
            return true; // Old-boot guidance is retired even when unlink fails.
        }
        NSData* bytes = nil;
        const int input =
            S_ISREG(info.st_mode) ? open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC) : -1;
        if (input >= 0) {
            if (info.st_size >= 0 && info.st_size <= 65536) {
                NSMutableData* buffer = [NSMutableData dataWithLength:info.st_size];
                const auto count = pread(input, buffer.mutableBytes, buffer.length, 0);
                if (count >= 0) {
                    buffer.length = count;
                    bytes = buffer;
                }
            }
            close(input);
        }
        id record = bytes
                        ? [NSPropertyListSerialization propertyListWithData:bytes
                                                                    options:NSPropertyListImmutable
                                                                     format:nil
                                                                      error:nil]
                        : nil;
        if ([record isKindOfClass:NSDictionary.class] &&
            [record[@"bootSession"] isKindOfClass:NSString.class] &&
            ![record[@"bootSession"] isEqual:@(audioBootSessionId.c_str())]) {
            try {
                unlinkAudioDeferral(info);
            } catch (const std::exception& e) {
                AppLog::shared().warn("helper", e.what());
            }
            return true;
        }
        validateInstalledEntry(path, false, 0);
        return false;
    } catch (const std::exception& error) {
        AppLog::shared().warn("helper",
                              "Audio deferral cleanup warning: " + AppLog::redact(error.what()));
        return false;
    }
}
AudioDeferrals readAudioDeferrals() noexcept {
    bool trusted = false;
    try {
        if (clearAudioDeferrals())
            return {};
        const auto path = support / "audio-restart-deferrals.plist";
        if (!fs::exists(path))
            return {};
        validateInstalledEntry(path, false, 0);
        trusted = true;
        NSDictionary* record = plist(path);
        const auto now = audioDeferralNow();
        for (NSString* key in @[ @"count", @"airPlayResetAt", @"deferredAt" ])
            require([record[key] isKindOfClass:NSNumber.class], "Invalid audio deferral guidance.");
        require([record[@"bootSession"] isEqual:@(audioBootSessionId.c_str())] &&
                    [record[@"count"] integerValue] >= 0 && [record[@"count"] integerValue] <= 2 &&
                    [record[@"airPlayResetAt"] doubleValue] >= 0 &&
                    [record[@"deferredAt"] doubleValue] >= 0 &&
                    [record[@"airPlayResetAt"] doubleValue] <= now &&
                    [record[@"deferredAt"] doubleValue] <= now,
                "Invalid audio deferral guidance.");
        AudioDeferrals value {
            [record[@"count"] integerValue], [record[@"airPlayResetAt"] unsignedLongLongValue],
                [record[@"deferredAt"] unsignedLongLongValue], true,
                static_cast<bool>([record[@"invalid"] isEqual:@YES])
        };
        require(!record[@"refusals"] || [record[@"refusals"] isKindOfClass:NSNumber.class],
                "Invalid audio refusal budget.");
        require(!record[@"resets"] || [record[@"resets"] isKindOfClass:NSNumber.class],
                "Invalid audio reset budget.");
        value.refusals = record[@"refusals"] ? [record[@"refusals"] integerValue]
                                             : std::max<NSInteger>(1, value.count);
        value.resets = record[@"resets"] ? [record[@"resets"] integerValue]
                                         : std::max<NSInteger>(1, value.count);
        require(value.refusals >= 0 && value.refusals <= 3 && value.resets >= 0 &&
                    value.resets <= 2,
                "Invalid audio reset budget.");
        // A restart verdict is terminal for this boot; only unfinished count1 expires.
        if (value.count < 2 && now - value.deferredAt >= 3600000)
            value.count = 0;
        return value;
    } catch (const std::exception& error) {
        AppLog::shared().warn("helper",
                              "Invalid audio deferral guidance: " + AppLog::redact(error.what()));
        if (trusted) {
            try {
                const auto now = audioDeferralNow();
                saveIdentityMarker(
                    support / "audio-restart-deferrals.plist", @{
                        @"bootSession" : @(audioBootSessionId.c_str()),
                        @"count" : @2,
                        @"airPlayResetAt" : @(now),
                        @"deferredAt" : @(now),
                        @"invalid" : @YES
                    });
            } catch (...) {
            } // Guidance stays typed if its repair cannot be saved.
        }
        return {2, 0, 0, true, true};
    }
}
std::optional<AudioActivationDeferred> audioDeferralAdmission() {
    const auto value = readAudioDeferrals();
    if (value.refusals >= 3)
        return AudioActivationDeferred("LoopZ could not finish within the time limit three times; "
                                       "restart your Mac and open LoopZ again.",
                                       true);
    if (value.count >= 2)
        return AudioActivationDeferred(
            value.invalid
                ? "Saved audio reset guidance is invalid; restart your Mac before trying again."
                : "Core Audio stays too slow to restart; restart your Mac. No further automatic "
                  "reset was performed.",
            true);
    if (value.present && audioDeferralNow() - value.resetAt < 300000) {
        const auto minutes = (300000 - (audioDeferralNow() - value.resetAt) + 59999) / 60000;
        return AudioActivationDeferred(
            "Audio is still settling after an automatic reset; try again in about " +
                std::to_string(minutes) +
                (minutes == 1 ? " minute. Core Audio was not restarted."
                              : " minutes. Core Audio was not restarted."),
            false);
    }
    return {};
}
bool prepareAudioReset() {
    const auto value = readAudioDeferrals();
    if (value.resets >= 2)
        return false;
    try {
        saveIdentityMarker(
            support / "audio-restart-deferrals.plist", @{
                @"bootSession" : @(audioBootSessionId.c_str()),
                @"count" : @(value.count),
                @"refusals" : @(value.refusals),
                @"resets" : @(value.resets + 1),
                @"airPlayResetAt" : @(audioDeferralNow()),
                @"deferredAt" : @(value.deferredAt)
            });
        return true;
    } catch (const std::exception& error) {
        AppLog::shared().warn("helper",
                              "Audio reset reservation failed: " + AppLog::redact(error.what()));
        throw AudioActivationDeferred(
            "Audio reset guidance could not be saved; restart your Mac before trying again.", true);
    }
}
AudioActivationDeferred recordAudioDeferral(bool dominant, std::chrono::milliseconds wait,
                                            std::chrono::milliseconds other, bool resetAttempted) {
    auto value = readAudioDeferrals();
    const auto now = audioDeferralNow();
    const auto refusals = std::min<NSInteger>(3, value.refusals + 1);
    const auto count = dominant ? std::min<NSInteger>(2, value.count + 1) : value.count;
    try {
        saveIdentityMarker(
            support / "audio-restart-deferrals.plist", @{
                @"bootSession" : @(audioBootSessionId.c_str()),
                @"count" : @(count),
                @"refusals" : @(refusals),
                @"resets" : @(value.resets),
                @"airPlayResetAt" : @(value.resetAt),
                @"deferredAt" : @(dominant || value.count == 0 ? now : value.deferredAt)
            });
    } catch (const std::exception& error) {
        AppLog::shared().warn("helper",
                              "Audio deferral save warning: " + AppLog::redact(error.what()));
        return AudioActivationDeferred(
            "Audio reset guidance could not be saved; restart your Mac before trying again.", true);
    }
    const auto cause =
        std::string(refusals >= 3 ? "LoopZ could not finish within the time limit three times; "
                                    "restart your Mac and open LoopZ again. "
                    : count >= 2  ? "Core Audio stays too slow to restart; restart your Mac. "
                    : dominant    ? "The pre-reload Core Audio wait exhausted the restart budget. "
                                  : "Other maintenance work exhausted the restart budget. ") +
        "Pre-reload audio wait " + std::to_string(wait.count()) + " ms; other work " +
        std::to_string(other.count()) + " ms. " +
        (resetAttempted ? "The verified best-effort AirPlay reset was attempted; "
                        : "No additional AirPlay reset was performed; ") +
        (count >= 2 || refusals >= 3
             ? "Core Audio was not restarted."
             : "try again in about 5 minutes. Core Audio was not restarted.");
    return AudioActivationDeferred(cause, count >= 2 || refusals >= 3);
}
struct DriverHost {
    Process process;
    AudioMappedImage image;
    bool operator==(const DriverHost&) const = default;
};
std::optional<DriverHost> isolatedHost() {
    if (fixture)
        return {};
    std::optional<DriverHost> found;
    for (const auto pid : pids()) {
        char path[PROC_PIDPATHINFO_MAXSIZE]{};
        if (proc_pidpath(pid, path, sizeof(path)) <= 0 || !isolatedAudioHostPath(path))
            continue;
        const auto before = identity(pid);
        const auto* user = getpwnam("_coreaudiod");
        if (!user || before.uid != user->pw_uid)
            continue;
        const auto listing =
            command({"/usr/sbin/lsof", "-nP", "-a", "-p", std::to_string(pid), "-F0pfDin"}, false);
        if (listing.exitCode)
            continue;
        const auto image = loopZMappedImage(listing.output, pid);
        if (!image)
            continue;
        require(!found, "More than one isolated LoopZ audio host is present.");
        verify(before.path, text(fs::path(before.path).filename()), true);
        require(identity(pid) == before, "The isolated audio driver changed during inspection.");
        found = DriverHost{before, *image};
    }
    return found;
}
void reload(const std::optional<DriverHost>& host) {
    if (!host)
        return;
    const auto verified = isolatedHost();
    require(verified && *verified == *host && identity(host->process.pid) == host->process,
            "The LoopZ driver process changed; audio update was stopped safely.");
    require(kill(host->process.pid, SIGKILL) == 0, "The LoopZ driver could not be reloaded.");
}
NSDictionary* normalizedIntent(NSDictionary* document) {
    NSMutableDictionary* result = [document mutableCopy];
    NSMutableArray* devices = [NSMutableArray array];
    for (NSDictionary* device in document[@"devices"]) {
        NSMutableDictionary* copy = [device mutableCopy];
        [copy removeObjectForKey:@"formatRequestReceipt"];
        [devices addObject:copy];
    }
    result[@"devices"] = devices;
    return result;
}
bool hardwareIntentRestored(NSDictionary* current, NSDictionary* previous) {
    NSDictionary* before = previous[@"runtime"][@"hardware"];
    NSDictionary* after = current[@"runtime"][@"hardware"];
    if (![before isKindOfClass:NSDictionary.class])
        return true;
    if (![after isKindOfClass:NSDictionary.class])
        return false;
    if (before[@"routingBufferFrames"] &&
        ![after[@"routingBufferFrames"] isEqual:before[@"routingBufferFrames"]])
        return false;
    const auto preferences = [](NSDictionary* hardware) {
        NSMutableDictionary* result = [NSMutableDictionary dictionary];
        for (NSDictionary* entry in hardware[@"bufferPreferences"])
            if ([entry[@"uid"] isKindOfClass:NSString.class] &&
                [entry[@"frames"] isKindOfClass:NSNumber.class])
                result[entry[@"uid"]] = entry[@"frames"];
        return result;
    };
    return [preferences(after) isEqual:preferences(before)];
}
NSString* diagnosticText(id value, NSUInteger bound = 2048) {
    if (![value isKindOfClass:NSString.class])
        return @"";
    return audioMaintenanceBoundedString(
        audioMaintenanceDiagnosticText(AppLog::redact([value UTF8String])), bound);
}
std::string maintenanceLogText(std::string_view value) {
    NSString* safe = audioMaintenanceDiagnosticText(AppLog::redact(value));
    NSRegularExpression* identifiers = [NSRegularExpression
        regularExpressionWithPattern:
            @"(\"(?:device|source|selector)\"\\s*:\\s*)\"(?:[^\"\\\\]|\\\\.)*\""
                             options:0
                               error:nil];
    safe = [identifiers stringByReplacingMatchesInString:safe
                                                 options:0
                                                   range:NSMakeRange(0, safe.length)
                                            withTemplate:@"$1\"[redacted]\""];
    return safe.UTF8String;
}
std::string diagnosticJSON(NSDictionary* value) {
    NSMutableDictionary* bounded = [value mutableCopy];
    NSMutableArray* sources = [value[@"sources"] mutableCopy];
    NSData* data = nil;
    do {
        if (sources)
            bounded[@"sources"] = sources;
        data = [NSJSONSerialization dataWithJSONObject:bounded
                                               options:NSJSONWritingSortedKeys
                                                 error:nil];
        if (data.length <= 24576 || !sources.count)
            break;
        [sources removeLastObject];
        bounded[@"sourcesTruncated"] = @YES;
    } while (true);
    // Leave room for JSON string escaping and result fields in the 64 KiB XPC reply.
    return data ? std::string(static_cast<const char*>(data.bytes), data.length)
                : "diagnostic-encoding-failed";
}
bool validRestoreStatus(NSDictionary* state, bool requireSources = true) {
    if (![state isKindOfClass:NSDictionary.class])
        return false;
    id runtime = state[@"runtime"], document = state[@"document"];
    if (![runtime isKindOfClass:NSDictionary.class] ||
        ![document isKindOfClass:NSDictionary.class] ||
        ![document[@"devices"] isKindOfClass:NSArray.class] ||
        (requireSources && ![runtime[@"sources"] isKindOfClass:NSArray.class]) ||
        (runtime[@"sources"] && ![runtime[@"sources"] isKindOfClass:NSArray.class]))
        return false;
    for (id device in document[@"devices"])
        if (![device isKindOfClass:NSDictionary.class])
            return false;
    for (id source in runtime[@"sources"])
        if (![source isKindOfClass:NSDictionary.class])
            return false;
    if (runtime[@"permissions"] && ![runtime[@"permissions"] isKindOfClass:NSDictionary.class])
        return false;
    if (runtime[@"hardware"]) {
        id hardware = runtime[@"hardware"];
        if (![hardware isKindOfClass:NSDictionary.class] ||
            (hardware[@"bufferPreferences"] &&
             ![hardware[@"bufferPreferences"] isKindOfClass:NSArray.class]))
            return false;
        for (id preference in hardware[@"bufferPreferences"])
            if (![preference isKindOfClass:NSDictionary.class])
                return false;
    }
    return true;
}
NSDictionary* restorationDiagnostic(NSDictionary* state, NSDictionary* expected,
                                    bool applicationCapture) {
    if (!validRestoreStatus(state) || !validRestoreStatus(expected, false))
        throw std::runtime_error("Malformed routing-status response: invalid restoration fields.");
    NSDictionary* checks = @{
        @"document" : @(
            [normalizedIntent(state[@"document"]) isEqual:normalizedIntent(expected[@"document"])]),
        @"started" : @([state[@"runtime"][@"started"] isEqual:@YES]),
        @"hardwareIntentRestored" : @(hardwareIntentRestored(state, expected)),
        @"applicationCaptureRestored" : @(!applicationCapture || applicationCaptureRestored(state)),
        @"runtime.restored" : @(![expected[@"runtime"][@"restored"] isEqual:@YES] ||
                                [state[@"runtime"][@"restored"] isEqual:@YES])
    };
    NSMutableArray* failed = [NSMutableArray array];
    for (NSString* key in checks)
        if (![checks[key] boolValue])
            [failed addObject:key];
    NSMutableArray* sources = [NSMutableArray array];
    for (NSDictionary* source in state[@"runtime"][@"sources"]) {
        if (sources.count >= 128)
            break;
        if (![@[ @"application", @"input-device" ] containsObject:source[@"kind"]])
            continue;
        NSMutableDictionary* item = [NSMutableDictionary dictionary];
        for (NSString* key in @[ @"kind", @"device", @"source", @"selector", @"error" ])
            item[key] = diagnosticText(source[key]);
        for (NSString* key in @[ @"demanded", @"connected", @"complete" ])
            item[key] = @([source[key] isEqual:@YES]);
        [sources addObject:item];
    }
    return @{
        @"failedChecks" : failed,
        @"checks" : checks,
        @"sources" : sources,
        @"applicationCaptureVerificationRequired" : @(applicationCapture),
        @"documentError" : diagnosticText(state[@"runtime"][@"documentError"]),
        @"controlError" : diagnosticText(state[@"runtime"][@"controlError"])
    };
}
bool otherAccountUsesLegacy(const fs::path& currentHome) {
    try {
        if (!fs::exists(accounts))
            return true;
        for (const auto& account : fs::directory_iterator(accounts)) {
            if (account.path() == currentHome)
                continue;
            const auto job =
                account.path() /
                "Library/Application Support/LoopZ/Session/" LOOPZ_ID_LAUNCHD_PLISTS_USER_SESSION;
            try {
                if (!fs::exists(fs::symlink_status(job)))
                    continue;
                NSDictionary* stored = plist(job);
                NSArray* args = stored[@"ProgramArguments"];
                if (![args isKindOfClass:NSArray.class] || !args.count ||
                    [args[0] isEqual:text(legacy / "Contents/MacOS/LoopZ Engine")])
                    return true;
            } catch (...) {
                return true;
            } // Unknown account state retains rollback compatibility.
        }
        return false;
    } catch (...) {
        return true;
    }
}
struct Session {
    uid_t uid;
    fs::path home, job;
    std::string domain, label;
    NSDictionary* expected{nil};
    NSDictionary* expectedJob{nil};
    bool loaded{false}, paused{false};
    bool restoreServicesVerified{false};
    NSDictionary* consent{nil};
    NSDictionary* identityRequest{nil};
    NSArray* identityConsentRequired{nil};
    bool applicationCapture{false};
    std::string savedRoutes;
    Session(uid_t user, fs::path folder)
        : uid(user), home(std::move(folder)),
          job(home /
              "Library/Application Support/LoopZ/Session/" LOOPZ_ID_LAUNCHD_PLISTS_USER_SESSION),
          domain("gui/" + std::to_string(uid)), label(domain + "/" + sessionName) {}
    SessionCommandResult userCommand(std::vector<std::string> args, bool checked = true,
                                     std::chrono::milliseconds timeout = 10s,
                                     SessionCommandBudget budget = SessionCommandBudget::Ordinary) {
        if (fixture)
            return command(std::move(args), checked, timeout, budget);
        std::vector<std::string> prefix{"/bin/launchctl",
                                        "asuser",
                                        std::to_string(uid),
                                        "/usr/bin/sudo",
                                        "-n",
                                        "-H",
                                        "-u",
                                        "#" + std::to_string(uid)};
        prefix.insert(prefix.end(), args.begin(), args.end());
        try {
            return command(std::move(prefix), checked, timeout, budget);
        } catch (const SessionCommandError& error) {
            const auto message = fs::path(args.front()).filename().string() + ": " + error.what();
            throw SessionCommandError(error.failure, message.c_str(), error.launched);
        } catch (const std::runtime_error& error) {
            throw std::runtime_error(fs::path(args.front()).filename().string() + ": " +
                                     error.what());
        }
    }
    bool isLoaded() {
        return launchdServiceListed(command({"/bin/launchctl", "print", label}, false),
                                    "LoopZ's background session could not be inspected.");
    }
    void inspect() {
        savedRoutes = audioTreeDigest(home / "Library/Application Support/LoopZ/routes.json");
        if (fs::exists(job)) {
            NSDictionary* stored = plist(job);
            NSString* name = stored[@"Label"];
            const auto names = loopz_identity::launchdLabels("user_session");
            require([name isKindOfClass:NSString.class] &&
                        std::find(names.begin(), names.end(), name.UTF8String) != names.end(),
                    "A different background session uses LoopZ's name.");
            label = domain + "/" + name.UTF8String;
        }
        loaded = isLoaded();
        if (!loaded && !fs::exists(job))
            return;
        struct stat jobInfo{};
        require(!lstat(job.c_str(), &jobInfo) && jobInfo.st_uid == uid && !(jobInfo.st_mode & 0077),
                "The saved background session has unsafe permissions.");
        expectedJob = plist(job);
        const auto routes = home / "Library/Application Support/LoopZ/routes.json";
        NSDictionary* canonical = @{
            @"Label" : @(sessionName),
            @"ProgramArguments" : @[
                text(preferred / "Contents/MacOS/LoopZ Engine"), @"--routing-document",
                text(routes), @"--editor-service", @"true", @"--block-frames", @"64"
            ],
            @"RunAtLoad" : @YES,
            @"KeepAlive" : @YES,
            @"MachServices" : @{@(engineControlService) : @YES},
            @"ProcessType" : @"Interactive",
            @"ThrottleInterval" : @10,
            @"ExitTimeOut" : @5,
            @"StandardOutPath" : @"/dev/null",
            @"StandardErrorPath" : @"/dev/null"
        };
        // Read either known path, but never rewrite/migrate it implicitly.
        NSArray* storedArguments = expectedJob[@"ProgramArguments"];
        fs::path jobEngine = preferred;
        if ([storedArguments isKindOfClass:NSArray.class] && storedArguments.count &&
            [storedArguments[0] isEqual:text(legacy / "Contents/MacOS/LoopZ Engine")]) {
            jobEngine = legacy;
            NSMutableDictionary* alternate = [canonical mutableCopy];
            NSMutableArray* arguments = [canonical[@"ProgramArguments"] mutableCopy];
            arguments[0] = text(jobEngine / "Contents/MacOS/LoopZ Engine");
            alternate[@"ProgramArguments"] = arguments;
            canonical = alternate;
        }
        bool known = [expectedJob isEqual:canonical];
        for (const bool old : {true, false}) {
            NSMutableDictionary* alternate = [canonical mutableCopy];
            alternate[@"Label"] = old ? @LOOPZ_ID_LEGACY_SESSION_JOB_LABEL
                                      : @LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION;
            alternate[@"MachServices"] = @{
                (old ? @LOOPZ_ID_LEGACY_EDITOR_CONTROL
                     : @LOOPZ_ID_TARGET_MACH_SERVICES_EDITOR_CONTROL) : @YES
            };
            known = known || [expectedJob isEqual:alternate];
        }
        require(known, "A different background session uses LoopZ's name.");
        if (!loaded)
            return;
        const auto result = command({"/bin/launchctl", "print", label});
        NSString* output = [[NSString alloc] initWithBytes:result.output.data()
                                                    length:result.output.size()
                                                  encoding:NSUTF8StringEncoding];
        NSMutableArray* lines = [NSMutableArray array];
        for (NSString* line in [output componentsSeparatedByString:@"\n"])
            [lines addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet
                                                                       .whitespaceCharacterSet]];
        require(
            [lines containsObject:[@"path = " stringByAppendingString:text(job)]] &&
                [lines
                    containsObject:[@"program = "
                                       stringByAppendingString:text(
                                                                   jobEngine /
                                                                   "Contents/MacOS/LoopZ Engine")]],
            "A different background session uses LoopZ's name.");
        const auto first = [lines indexOfObject:@"arguments = {"];
        NSArray* arguments = canonical[@"ProgramArguments"];
        require(first != NSNotFound && first + arguments.count + 1 < lines.count,
                "The loaded background session has invalid arguments.");
        for (NSUInteger i = 0; i < arguments.count; ++i)
            require([lines[first + i + 1] isEqual:arguments[i]],
                    "A different background session uses LoopZ's name.");
        require([lines[first + arguments.count + 1] isEqual:@"}"],
                "The loaded background session has unexpected arguments.");
        const auto status = userCommand(
            {"/Applications/LoopZ.app/Contents/MacOS/LoopZ", "--routing-status"}, false);
        if (!status.exitCode)
            expected = dictionary(status.output);
    }
    NSDictionary* migratedJob() const {
        if (!expectedJob)
            return nil;
        NSMutableDictionary* result = [expectedJob mutableCopy];
        NSMutableArray* arguments = [expectedJob[@"ProgramArguments"] mutableCopy];
        arguments[0] = text(engine / "Contents/MacOS/LoopZ Engine");
        result[@"ProgramArguments"] = arguments;
        return result;
    }
    void selectJob(NSDictionary* definition) {
        expectedJob = definition;
        label = domain + "/" + [definition[@"Label"] UTF8String];
    }
    NSDictionary* permissionStatus(const fs::path& bundle) {
        verify(bundle, @(engineBundleIdentifier));
        return dictionary(
            userCommand({(bundle / "Contents/MacOS/LoopZ Engine").string(), "--permission-status"})
                .output);
    }
    void pause() {
        if (!loaded && !expectedJob)
            return;
        if (!isLoaded()) {
            paused = true;
            return;
        }
        loaded = true;
        paused = true; // Once bootout is issued, restoration is required even on timeout/error.
        bootoutService(label, "LoopZ's background session could not be inspected.");
    }
    void restore(bool verifyState = true) {
        restoreServicesVerified = false;
        require(audioTreeDigest(home / "Library/Application Support/LoopZ/routes.json") ==
                    savedRoutes,
                "The saved mix changed during audio maintenance. Retry Repair audio.");
        if (!loaded && !paused && !expectedJob) {
            return;
        }
        require([plist(job) isEqual:expectedJob],
                "The saved background session changed during audio maintenance.");
        if (!isLoaded())
            bootstrapService(
                label,
                [&] {
                    return userCommand({"/bin/launchctl", "bootstrap", domain, job.string()},
                                       false);
                },
                [&](const SessionCommandResult& status) {
                    return loadedDefinitionMatches(status, job, expectedJob);
                },
                "LoopZ's background session could not be inspected.");
        loaded = true;
        paused = false;
        restoreServicesVerified = true;
        if (fixture && fixture->restoreBootstrapped)
            fixture->restoreBootstrapped();
        if (!verifyState || !expected) {
            paused = false;
            return;
        }
        const auto restoreBudget = audioChildBudget(audioReloadSignalled ? audioObservedReady : 0ms,
                                                    audioRequestRemaining(), 25s);
        if (restoreBudget <= 0ms)
            throw AudioNotReady(
                "Core Audio graph restoration reached the bounded request deadline.");
        AudioClientProgressWindow progressWindow(restoreBudget);
        const auto end = std::chrono::steady_clock::now() + (fixture ? 20ms : restoreBudget);
        std::string lastDiagnostic = "routing-status-not-observed";
        while (std::chrono::steady_clock::now() < end) {
            if (!fixture)
                publishAudioClientProgress();
            try {
                const auto result = userCommand(
                    {"/Applications/LoopZ.app/Contents/MacOS/LoopZ", "--routing-status"}, false,
                    3s);
                if (!result.exitCode) {
                    NSDictionary* state = dictionary(result.output);
                    NSDictionary* diagnostic =
                        restorationDiagnostic(state, expected, applicationCapture);
                    lastDiagnostic = diagnosticJSON(diagnostic);
                    if (consent)
                        requireMigrationConsent(consent, state[@"runtime"][@"permissions"]);
                    if (applicationCapture)
                        requireApplicationCaptureConsent(state);
                    if ([diagnostic[@"failedChecks"] count] == 0) {
                        paused = false;
                        return;
                    }
                } else {
                    lastDiagnostic = diagnosticJSON(@{
                        @"failedChecks" : @[ @"routing-status" ],
                        @"statusExitCode" : @(result.exitCode),
                        @"statusOutput" :
                            diagnosticText(audioMaintenanceDiagnosticText(result.output))
                    });
                }
            } catch (EngineConsentLost& consentError) {
                consentError.diagnostic =
                    std::string(consentError.what()) + "\nRestore diagnostic: " + lastDiagnostic;
                AppLog::shared().error("helper",
                                       "Restore diagnostic: " + maintenanceLogText(lastDiagnostic));
                throw;
            } catch (const std::exception& error) {
                lastDiagnostic = diagnosticJSON(@{
                    @"failedChecks" : @[ @"routing-status-query" ],
                    @"error" : diagnosticText(audioMaintenanceDiagnosticText(error.what()))
                });
            }
            std::this_thread::sleep_for(fixture ? 1ms : 2000ms);
        }
        AppLog::shared().error("helper",
                               "Restore diagnostic: " + maintenanceLogText(lastDiagnostic));
        throw std::runtime_error("The saved audio graph is still reconnecting. Use Repair audio to "
                                 "retry.\nRestore diagnostic: " +
                                 lastDiagnostic);
    }
};
void requireIdle(NSDictionary* catalog, NSSet* savedDevices = nil) {
    for (NSString* key in @[ @"routingBlockingRoutes", @"loopzBlockingRoutes" ])
        require([catalog[key] isKindOfClass:NSArray.class] && [catalog[key] count] == 0,
                "Quit apps using LoopZ as an audio device, then try again. Your saved mix is "
                "preserved.");
    for (NSString* key in @[ @"defaultInput", @"defaultOutput", @"defaultSystemOutput" ])
        require(
            [catalog[key] isKindOfClass:NSString.class] &&
                (!loopz_identity::isLoopZBundleId(catalog[key]) ||
                 [savedDevices containsObject:loopz_identity::canonicalDeviceUid(catalog[key])]),
            "Choose a physical system audio device before updating LoopZ audio.");
    require([catalog[@"routingDevices"] isKindOfClass:NSArray.class],
            "The audio device catalog could not be checked.");
    for (NSDictionary* device in catalog[@"routingDevices"])
        require([device[@"running"] isEqual:@NO],
                "Quit apps currently using LoopZ, then try again.");
}
void brokerStop() {
    // Only launchd's "Could not find service" means absent; an inspection
    // failure (EIO, missing domain) is never mistaken for a stopped broker.
    if (launchdServiceListed(command({"/bin/launchctl", "print", brokerLabel}, false),
                             "The LoopZ audio service could not be checked."))
        bootoutService(brokerLabel, "The LoopZ audio service could not be checked.");
}
void brokerStart() {
    if (!launchdServiceListed(command({"/bin/launchctl", "print", brokerLabel}, false),
                              "The LoopZ audio service could not be checked."))
        bootstrapService(
            brokerLabel,
            [&] {
                return command({"/bin/launchctl", "bootstrap", "system", daemon.string()}, false);
            },
            [&](const SessionCommandResult& status) {
                // The fixed root-owned plist must be the one launchd loaded.
                NSString* output = [[NSString alloc] initWithBytes:status.output.data()
                                                            length:status.output.size()
                                                          encoding:NSUTF8StringEncoding];
                for (NSString* line in [output componentsSeparatedByString:@"\n"])
                    if ([[line
                            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
                            isEqual:[@"path = " stringByAppendingString:text(daemon)]])
                        return true;
                return false;
            },
            "The LoopZ audio service could not be checked.");
}
struct AudioCatalogConnection {
    fs::path checker;
    std::unique_ptr<CatalogChannel> worker;
    uint64_t sequence{0};
    bool fixtureReady{false};
    unsigned generation{0}, replacementGeneration{0};
    std::optional<unsigned> responsiveGeneration;
    ~AudioCatalogConnection() {
        if (worker)
            worker->cancel();
    }
};
thread_local std::shared_ptr<AudioCatalogConnection> requestCatalog;
class AudioCatalog {
  public:
    explicit AudioCatalog(fs::path payload) {
        if (!requestCatalog)
            requestCatalog = std::make_shared<AudioCatalogConnection>();
        connection_ = requestCatalog;
        const auto checker = payload / "loopz-routing-install-check";
        require(connection_->checker.empty() || connection_->checker == checker,
                "The audio checker changed during maintenance.");
        connection_->checker = checker;
    }
    NSDictionary* perform(const std::string& action, std::chrono::milliseconds timeout,
                          NSDictionary* defaults = nil, bool physicalOnly = false,
                          std::chrono::milliseconds operationBudget = 10min) {
        PreReloadAudioWait waitMeasurement;
        const bool responsive = connection_->responsiveGeneration == audioReloadGeneration;
        std::optional<AudioClientProgressWindow> progressWindow;
        if (!audioProgressStage && (responsive || audioRecoveryObservation))
            progressWindow.emplace(
                std::min(operationBudget, audioRecoveryObservation ? 30000ms : 60000ms));
        const auto operationDeadline = std::chrono::steady_clock::now() +
                                       std::min(operationBudget, audioRecoveryObservation ? 30000ms
                                                                 : responsive ? 60000ms
                                                                              : operationBudget);
        const auto fail = [&](const std::exception& error) {
            connection_->worker.reset(); // Retire pending framing on terminal failure.
            return AudioNotReady(
                std::string(operationBudget < 10min || responsive || audioRecoveryObservation ||
                                    audioClientBudget < 600000ms
                                ? "Core Audio did not become responsive within this bounded "
                                  "observation window. "
                                : "Core Audio did not finish restarting within 10 minutes. ") +
                std::string([audioMaintenanceBoundedString(
                    audioMaintenanceDiagnosticText(error.what()), 2048) UTF8String]));
        };
        const auto remainingBudget = [&] {
            return std::min(std::min(audioRecoveryObservation ? 30000ms
                                     : responsive ? 60000ms
                                                  : audioClientRemainingBudget() - 2000ms,
                                     audioRequestRemaining()),
                            std::chrono::duration_cast<std::chrono::milliseconds>(
                                operationDeadline - std::chrono::steady_clock::now()));
        };
        try {
            if (!connection_->worker) {
                connection_->generation = audioReloadGeneration;
                connection_->worker = std::make_unique<CatalogChannel>(
                    fixture && !fixture->catalogArguments.empty()
                        ? fixture->catalogArguments
                        : std::vector<std::string>{connection_->checker.string(),
                                                   "--snapshot-server"});
            }
            const auto remaining = remainingBudget();
            if (remaining <= 0ms)
                throw CatalogChannelTimeout();
            const auto readyElapsed = connection_->worker->awaitReady(
                remaining,
                [](auto) {
                    AppLog::shared().info(
                        "helper", "waiting for Core Audio client init, elapsed " +
                                      std::to_string(publishAudioClientProgress(true)) + " ms");
                },
                fixture ? fixture->catalogProgressInterval : 15000ms);
            if (!audioReloadSignalled || connection_->generation == audioReloadGeneration)
                audioObservedReady = std::max(audioObservedReady, readyElapsed);
        } catch (const CatalogChannelTimeout& error) {
            throw fail(error);
        } catch (const std::exception& error) {
            if (connection_->generation < audioReloadGeneration &&
                connection_->replacementGeneration != audioReloadGeneration) {
                connection_->replacementGeneration = audioReloadGeneration;
                connection_->worker.reset();
                return perform(action, timeout, defaults, physicalOnly, operationBudget);
            }
            throw fail(error);
        }
        const auto sequence = ++connection_->sequence;
        std::string request;
        if (defaults) {
            NSData* bytes = [NSJSONSerialization dataWithJSONObject:@{
                @"action" : @"restore-defaults",
                @"request" : @(sequence),
                @"defaults" : defaults,
                @"physicalOnly" : @(physicalOnly)
            }
                                                            options:0
                                                              error:nil];
            require(bytes && bytes.length < 65536, "Invalid audio defaults request.");
            request.assign(static_cast<const char*>(bytes.bytes), bytes.length);
            request += "\n";
        } else
            request = action + " " + std::to_string(sequence) + "\n";
        NSDictionary* reply = nil;
        while (true) {
            const auto remaining = remainingBudget();
            if (remaining <= 0ms)
                throw fail(CatalogChannelTimeout());
            publishAudioClientProgress();
            try {
                reply = dictionary(connection_->worker->exchange(
                    request, fixture && fixture->catalogExchangeTimeout
                                 ? fixture->catalogExchangeTimeout(
                                       std::clamp(std::min(timeout, remaining), 1ms, 30000ms))
                                 : std::clamp(std::min(timeout, remaining), 1ms,
                                              std::chrono::milliseconds(30s))));
                break;
            } catch (const CatalogChannelTimeout& error) {
                AppLog::shared().info("helper",
                                      "waiting for Core Audio catalog response, elapsed " +
                                          std::to_string(publishAudioClientProgress(true)) +
                                          " ms: " + error.what());
                // No new request or child: exchange resumes the pending frame.
                timeout = 15s;
            } catch (const std::exception& error) {
                if (connection_->generation < audioReloadGeneration &&
                    connection_->replacementGeneration != audioReloadGeneration) {
                    connection_->replacementGeneration = audioReloadGeneration;
                    connection_->worker.reset();
                    return perform(action, timeout, defaults, physicalOnly, operationBudget);
                }
                connection_->worker.reset();
                throw AudioNotReady("The Core Audio checker failed: " +
                                    AppLog::redact(error.what()));
            }
        }
        if (![reply[@"request"] isKindOfClass:NSNumber.class] ||
            [reply[@"request"] unsignedLongLongValue] != sequence || reply.count != 2) {
            connection_->worker.reset();
            throw AudioNotReady("The audio catalog checker returned an invalid acknowledgement.");
        }
        if ([reply[@"error"] isKindOfClass:NSString.class])
            throw std::runtime_error("The audio catalog did not settle: " +
                                     std::string([reply[@"error"] UTF8String]));
        return reply;
    }
    NSDictionary* read(std::chrono::milliseconds timeout = 20s, bool settle = true,
                       std::chrono::milliseconds operationBudget = 10min) {
        if (fixture && fixture->catalogArguments.empty()) {
            PreReloadAudioWait waitMeasurement;
            if (!connection_->fixtureReady && fixture->catalogAwaitReady) {
                const auto began = audioNow();
                try {
                    fixture->catalogAwaitReady(audioClientRemainingBudget());
                    audioObservedReady = std::max(
                        audioObservedReady,
                        std::chrono::duration_cast<std::chrono::milliseconds>(audioNow() - began));
                } catch (const std::exception& error) {
                    throw AudioNotReady("Core Audio did not finish restarting within 10 minutes. " +
                                        std::string(error.what()));
                }
                connection_->fixtureReady = true;
            }
            if (fixture->catalogReadTimeout)
                fixture->catalogReadTimeout(timeout, settle);
            return fixture->catalog();
        }
        NSDictionary* reply =
            perform(settle ? "snapshot" : "snapshot-once", timeout, nil, false, operationBudget);
        require([reply[@"catalog"] isKindOfClass:NSDictionary.class],
                "The audio catalog checker returned an invalid snapshot.");
        connection_->responsiveGeneration = audioReloadGeneration;
        return reply[@"catalog"];
    }
    void restoreDefaults(NSDictionary* defaults, bool physicalOnly) {
        require(
            [perform("restore-defaults", 15s, defaults, physicalOnly)[@"restored"] isEqual:@YES],
            "The audio defaults checker returned an invalid acknowledgement.");
    }
    void loadDriver() {
        perform("load-driver", 20s);
    }
    NSDictionary* waitAfterActivation() {
        const auto now = [] {
            return fixture && fixture->catalogNow ? fixture->catalogNow()
                                                  : std::chrono::steady_clock::now();
        };
        const auto start = now();
        const auto budget =
            fixture ? (fixture->catalogActivationBudget ? fixture->catalogActivationBudget()
                                                        : std::chrono::milliseconds(10min))
                    : audioClientRemainingBudget();
        const auto deadline = start + budget;
        const auto wallStart = static_cast<int64_t>(NSDate.date.timeIntervalSince1970 * 1000);
        const auto progress = [&] {
            if (!fixture)
                return publishAudioClientProgress();
            const auto elapsed =
                std::chrono::duration_cast<std::chrono::milliseconds>(now() - start).count();
            publishAudioRestartProgress(@{
                @"maintenancePhase" : @"audio-restarting",
                @"audioRestartElapsedMs" : @(elapsed),
                @"audioRestartStartedMs" : @(wallStart),
                @"audioRestartDeadlineMs" : @(wallStart + budget.count()),
                @"audioRestartBudgetMs" : @(budget.count())
            });
            return elapsed;
        };
        const auto notReady = [&](const std::exception& error) {
            if (!fixture && audioClientBudget < 600000ms)
                return AudioNotReady("Core Audio did not become responsive before the maintenance "
                                     "request deadline. " +
                                     std::string(error.what()));
            const auto minutes =
                fixture ? std::max<int64_t>(1, (budget.count() + 59999) / 60000) : 10;
            return AudioNotReady(
                "Core Audio did not finish restarting within " + std::to_string(minutes) +
                (minutes == 1 ? " minute. " : " minutes. ") +
                [audioMaintenanceBoundedString(audioMaintenanceDiagnosticText(error.what()), 2048)
                    UTF8String]);
        };
        // A checker created before the reload can retain the old HAL connection.
        // Preserve the initialized checker across a Core Audio replacement.
        // CatalogChannel may spend up to two seconds reaping a timed-out child.
        // Reserve that cleanup inside the overall restart deadline.
        const auto cleanupReserve = fixture ? 0ms : 2000ms;
        const auto sleepFor = [](std::chrono::milliseconds duration) {
            if (fixture && fixture->catalogSleep)
                fixture->catalogSleep(duration);
            else
                std::this_thread::sleep_for(fixture ? std::min(duration, 1ms) : duration);
        };
        auto delay = 2s;
        while (true) {
            const auto remaining =
                std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now());
            progress();
            if (!fixture && remaining <= cleanupReserve)
                throw notReady(std::runtime_error(
                    "The catalog did not become responsive before the request deadline."));
            try {
                NSDictionary* result = read(
                    std::clamp(remaining - cleanupReserve, 1ms, std::chrono::milliseconds(30s)),
                    false);
                AppLog::shared().info("helper", "catalog after reload ready +" +
                                                    std::to_string(progress()) + " ms");
                if (audioReloadSignalled)
                    audioObservedReady = std::max(
                        audioObservedReady,
                        std::chrono::duration_cast<std::chrono::milliseconds>(now() - start));
                return result;
            } catch (const AudioMaintenanceInterruption&) {
                throw;
            } catch (const AudioNotReady&) {
                throw;
            } catch (const std::exception& error) {
                AppLog::shared().warn(
                    "helper", "catalog after reload retry +" + std::to_string(progress()) +
                                  " ms: " +
                                  std::string([[audioMaintenanceBoundedString(
                                      audioMaintenanceDiagnosticText(error.what()), 2048)
                                      stringByReplacingOccurrencesOfString:@"\n"
                                                                withString:@" "] UTF8String]));
                if (now() >= deadline)
                    throw notReady(error);
                const auto sleep = std::min(
                    std::chrono::duration_cast<std::chrono::milliseconds>(delay),
                    std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now()));
                sleepFor(sleep);
                delay = std::min(delay * 2, 10s);
                if (now() >= deadline - cleanupReserve) {
                    const auto tail =
                        std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now());
                    if (tail > 0ms)
                        sleepFor(tail);
                    throw notReady(error);
                }
            }
        }
    }

  private:
    std::shared_ptr<AudioCatalogConnection> connection_;
};

struct DriverNotDiscovered : std::runtime_error {
    std::chrono::milliseconds initialization;
    explicit DriverNotDiscovered(std::chrono::milliseconds init = 0ms)
        : std::runtime_error("macOS has not discovered the new audio driver."),
          initialization(init) {}
};
void recordPendingActivation(uid_t uid) {
    const auto marker = support / "activation-required.plist";
    if (fs::exists(marker))
        validateInstalledEntry(marker, false, uid);
    NSData* bytes =
        [NSPropertyListSerialization dataWithPropertyList:@{
            @"version" : @1
        }
                                                   format:NSPropertyListBinaryFormat_v1_0
                                                  options:0
                                                    error:nil];
    require([bytes writeToFile:text(marker) atomically:YES],
            "The pending audio activation could not be saved.");
    require(!chmod(marker.c_str(), 0644), "The pending audio activation could not be protected.");
    syncAudioTree(marker);
}
Process activateAudioService(const Process& previous, const std::function<void()>& signalled = {},
                             const std::function<void()>& beforeSignal = {}) {
    const auto operation = [&](const char* step) {
        if (fixture && fixture->activationOperation)
            fixture->activationOperation(step);
    };
    operation("verify");
    verify(previous.path, @"com.apple.audio.coreaudiod", true);
    const auto recheck = [&] {
        require(coreAudio() == previous && processIdentityMatches(previous),
                "The audio service changed before activation. Try again.");
    };
    recheck();
    if (const auto admission = audioDeferralAdmission())
        throw *admission;
    std::optional<AirPlayRestartTrace> airPlay;
    bool resetReserved = false;
    const auto resetAirPlay = [&] {
        if (!airPlay && prepareAudioReset()) {
            resetReserved = true;
            airPlay = restartAirPlayBeforeCoreAudio();
            logAirPlayRestart(*airPlay);
        }
    };
    const auto budgetGate = [&] {
        if (audioRequestRemaining() < audioMinimumAfterSignal(audioObservedReady)) {
            if (!resetReserved) {
                if (const auto admission = audioDeferralAdmission())
                    throw *admission;
            }
            const auto elapsed =
                std::max(0ms, std::chrono::duration_cast<std::chrono::milliseconds>(
                                  audioNow() - audioRequestStarted));
            const auto wait = std::min(audioPreReloadWait, elapsed);
            const auto other = elapsed - wait;
            const auto previous = readAudioDeferrals();
            if (previous.refusals < 2)
                resetAirPlay(); // The third refusal never resets AirPlay.
            throw recordAudioDeferral(wait > other, wait, other, resetReserved);
        }
    };
    budgetGate();
    resetAirPlay();
    operation("recheck");
    recheck();
    if (beforeSignal)
        beforeSignal();
    recheck();
    budgetGate();
    operation("signal");
    if (fixture) {
        fixture->activate();
        ++fixture->coreAudioReloads;
    } else
        require(kill(previous.pid, SIGKILL) == 0, "macOS did not allow audio activation.");
    audioReloadSignalled = true;
    audioObservedReady = 0ms; // Pre-reset HAL cost cannot predict post-reset clients.
    ++audioReloadGeneration;
    audioClientStarted.reset();
    audioClientRemainingBudget();
    if (signalled)
        signalled(); // Durable consumption precedes process observation/signature work.
    clearAudioDeferrals(true);
    if (fixture) {
        return coreAudio();
    }
    const auto deadline = std::chrono::steady_clock::now() +
                          std::min(std::chrono::milliseconds(20s), audioClientRemainingBudget());
    while (std::chrono::steady_clock::now() < deadline) {
        try {
            const auto current = coreAudio();
            if (!(current == previous)) {
                return current;
            }
        } catch (...) {
        }
        std::this_thread::sleep_for(100ms);
    }
    throw AudioNotReady("The audio service is still restarting. Wait, then choose Repair audio.");
}
void restoreAudioDefaults(NSDictionary* before, AudioCatalog& catalog, bool physicalOnly = false,
                          std::chrono::milliseconds budget = 15s) {
    if (fixture) {
        if (fixture->defaultsBudget)
            fixture->defaultsBudget(budget);
        NSMutableDictionary* selected = [before mutableCopy];
        if (physicalOnly) {
            NSDictionary* current = catalog.read();
            for (NSString* key in @[ @"defaultInput", @"defaultOutput", @"defaultSystemOutput" ])
                if (loopz_identity::isLoopZDeviceUid(before[key]))
                    selected[key] = current[key];
        }
        if (fixture->restoreDefaults)
            fixture->restoreDefaults(selected);
        NSDictionary* after = catalog.read();
        for (NSString* key in @[ @"defaultInput", @"defaultOutput", @"defaultSystemOutput" ])
            require([selected[key] isEqual:after[key]], "Fixture audio defaults changed.");
        return; // A fixture can never reach the hardware setter, including on failure.
    }
    catalog.read(); // Pay any first client initialization before the defaults retry clock.
    const auto deadline = std::chrono::steady_clock::now() + budget;
    while (true) {
        try {
            NSDictionary* after = catalog.read();
            NSMutableDictionary* changes = [NSMutableDictionary dictionary];
            for (NSString* key in @[ @"defaultInput", @"defaultOutput", @"defaultSystemOutput" ]) {
                if (physicalOnly && loopz_identity::isLoopZDeviceUid(before[key]))
                    continue;
                if (![after[key] isEqual:before[key]])
                    changes[key] = before[key];
            }
            if (changes.count)
                catalog.restoreDefaults(changes, physicalOnly);
            after = catalog.read();
            for (NSString* key in @[ @"defaultInput", @"defaultOutput", @"defaultSystemOutput" ]) {
                if (physicalOnly && loopz_identity::isLoopZDeviceUid(before[key]))
                    continue;
                require([after[key] isEqual:before[key]],
                        "The original audio selection is still reconnecting.");
            }
            return;
        } catch (const AudioNotReady&) {
            throw;
        } catch (...) {
            if (std::chrono::steady_clock::now() >= deadline)
                throw;
            std::this_thread::sleep_for(2000ms);
        }
    }
}
NSDictionary* temporaryGraph(Session& session, const fs::path& payload, const fs::path& directory,
                             bool publish, AudioCatalog& catalog,
                             std::chrono::milliseconds window = 25s) {
    if (fixture && !fixture->validationCommand) {
        fixture->validateGraph();
        if (fixture->driverDiscovered && !fixture->driverDiscovered())
            throw DriverNotDiscovered();
        return @{};
    }
    const auto file = directory / "validation.json";
    const auto json = audioValidationDocument(publish);
    NSData* bytes = [NSData dataWithBytes:json.data() length:json.size()];
    require([bytes writeToFile:text(file) atomically:YES],
            "The temporary audio check could not be prepared.");
    require(!chmod(file.c_str(), 0644), "The temporary audio check could not be opened.");
    const auto stopFile = directory / "validation.stop";
    fs::remove(stopFile);
    const auto seconds = std::clamp<int64_t>((window.count() + 999) / 1000, 1, 25);
    const auto validationBudget =
        audioChildBudget(audioReloadSignalled ? audioObservedReady : 0ms, audioRequestRemaining(),
                         std::chrono::seconds(seconds));
    if (validationBudget <= 0ms)
        throw AudioNotReady("Core Audio validation reached the bounded request deadline.");
    AudioClientProgressWindow progressWindow(validationBudget);
    publishAudioClientProgress();
    const auto validation =
        fixture ? fixture->validationCommand : decltype(fixture->validationCommand){};
    const std::vector<std::string> validationArguments{
        (payload / "LoopZ Engine.app/Contents/MacOS/LoopZ Engine").string(),
        "--routing-document",
        file.string(),
        "--installation-validation",
        "true",
        "--seconds",
        std::to_string(seconds),
        "--validation-stop-file",
        stopFile.string(),
        "--validation-parent-watch",
        "true"};
    auto child = std::async(std::launch::async, [&] {
        try {
            return validation ? validation(validationArguments, validationBudget)
                              : session.userCommand(validationArguments, true, validationBudget,
                                                    SessionCommandBudget::AudioInitialization);
        } catch (const SessionCommandError& error) {
            if (error.failure == SessionCommandFailure::TimedOut)
                throw AudioNotReady("Core Audio validation did not finish initializing and "
                                    "verifying within the bounded request window.");
            throw;
        }
    });
    struct ValidationStop {
        fs::path path;
        bool request() const {
            const int fd =
                open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
            if (fd < 0)
                return errno == EEXIST;
            return close(fd) == 0;
        }
        ~ValidationStop() {
            request();
        }
    } stop{stopFile}; // Signal before the future waits, including on a failed catalog check.
    const auto model = decodeRouteDocumentJSON(json);
    const auto uid =
        publish ? LOOPZ_ID_CORE_AUDIO_DEVICE_UID_PREFIX + model.devices.front().id : std::string{};
    NSDictionary* visibleDevice = nil;
    bool catalogVerified = false;
    do {
        NSDictionary* state = catalog.read();
        publishAudioClientProgress();
        NSArray* devices = state[@"routingDevices"];
        if ([devices isKindOfClass:NSArray.class]) {
            if (!publish && devices.count == 0)
                catalogVerified = true;
            if (publish)
                for (NSDictionary* device in devices) {
                    if ([device[@"uid"] isEqual:@(uid.c_str())] &&
                        [device[@"alive"] isEqual:@YES] && [device[@"inputChannels"] isEqual:@2] &&
                        [device[@"outputChannels"] isEqual:@0] &&
                        [device[@"sampleRate"] isEqual:@48000]) {
                        visibleDevice = device;
                        catalogVerified = true;
                    }
                }
        }
        if (catalogVerified)
            break;
        if (child.wait_for(2s) == std::future_status::ready)
            break;
    } while (child.wait_for(0ms) != std::future_status::ready);
    require(stop.request(), "The temporary audio check could not be stopped.");
    while (child.wait_for(2s) != std::future_status::ready)
        publishAudioClientProgress(true);
    const auto result = child.get();
    bool configured = false;
    std::chrono::milliseconds initialization{0};
    NSDictionary* last = nil;
    NSString* output = [[NSString alloc] initWithBytes:result.output.data()
                                                length:result.output.size()
                                              encoding:NSUTF8StringEncoding];
    for (NSString* line in [output componentsSeparatedByString:@"\n"]) {
        if (!line.length)
            continue;
        NSData* data = [line dataUsingEncoding:NSUTF8StringEncoding];
        id state = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([state isKindOfClass:NSDictionary.class])
            last = state;
        if ([state isKindOfClass:NSDictionary.class] &&
            [state[@"phase"] isEqual:@"core-audio-ready"] &&
            [state[@"elapsedMs"] isKindOfClass:NSNumber.class] &&
            [state[@"elapsedMs"] doubleValue] >= 0 && [state[@"elapsedMs"] doubleValue] <= 600000)
            initialization = std::chrono::milliseconds([state[@"elapsedMs"] longLongValue]);
        if ([state isKindOfClass:NSDictionary.class] && [state[@"phase"] isEqual:@"configured"] &&
            [state[@"devices"] isKindOfClass:NSArray.class] &&
            [state[@"devices"] count] == (publish ? 1 : 0))
            configured = true;
    }
    if (!configured && [last[@"phase"] isEqual:@"waitingForDriver"])
        throw DriverNotDiscovered(initialization);
    if (!configured)
        throw std::runtime_error(
            "The audio driver did not acknowledge its validation graph: " +
            std::string(last ? [last description].UTF8String : "no verification response"));
    require(catalogVerified, "The validation device was not visible in the public audio catalog.");
    return visibleDevice;
}
void loadDriver(AudioCatalog& catalog) {
    if (fixture) {
        if (fixture->loadDriver)
            fixture->loadDriver();
        return;
    }
    catalog.loadDriver();
}
std::vector<AudioInstallEntry> entries(const fs::path& payload) {
    std::vector<AudioInstallEntry> result;
    for (const auto* name : {"loopz-routing-broker", "loopz-config", "loopz-routing-install-check",
                             "routing-service.json"})
        result.push_back({payload / name, support / name});
    result.push_back({payload / LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON, daemon});
    result.push_back({payload / "LoopZAudio.driver", driver});
    result.push_back({payload / "LoopZ Engine.app", engine});
    return result;
}
#include "identity_maintenance.hpp"
} // namespace

std::string audioValidationDocument(bool publish) {
    RouteDocument document;
    if (publish) {
        VirtualDeviceDefinition device;
        device.id = NSUUID.UUID.UUIDString.lowercaseString.UTF8String;
        device.name = "LoopZ setup validation";
        document.devices.push_back(std::move(device));
    }
    return encodeRouteDocumentJSON(document);
}

void verifyAudioPayload(const fs::path& app) {
    if (fixture) {
        verify(app, @LOOPZ_ID_BUNDLES_EDITOR);
        return;
    }
    (void)audioTreeDigest(app); // Bounded, no links or special files.
    verify(app, @LOOPZ_ID_BUNDLES_EDITOR);
    const auto payload = app / "Contents/Resources/AudioComponents";
    verify(payload / "LoopZAudio.driver", @LOOPZ_ID_BUNDLES_DRIVER_COMBINED);
    verify(payload / "LoopZ Engine.app", @(engineBundleIdentifier));
    verify(payload / "loopz-routing-broker", @LOOPZ_ID_BUNDLES_ROUTING_BROKER);
    verify(payload / "loopz-config", @LOOPZ_ID_BUNDLES_CONFIG);
    verify(payload / "loopz-routing-install-check", @LOOPZ_ID_ROUTING_INSTALL_CHECK);
    verify(app / "Contents/Library/Helpers/LoopZSetup", @LOOPZ_ID_BUNDLES_SETUP_HELPER);
    NSDictionary* expectedDaemon = @{
        @"AssociatedBundleIdentifiers" : @[ @LOOPZ_ID_BUNDLES_EDITOR ],
        @"Label" : @LOOPZ_ID_LAUNCHD_LABELS_ROUTING_DAEMON,
        @"ProgramArguments" : @[
            text(support / "loopz-routing-broker"), @"--engine-requirement",
            pin(@(engineBundleIdentifier))
        ],
        @"MachServices" : @{@LOOPZ_ID_MACH_SERVICES_ROUTING_AUDIO_SERVER_PLUGIN : @YES},
        @"KeepAlive" : @YES,
        @"RunAtLoad" : @YES,
        @"ProcessType" : @"Background",
        @"ThrottleInterval" : @3
    };
    require([plist(payload / LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON) isEqual:expectedDaemon],
            "The bundled audio service configuration is invalid.");
    NSDictionary* expectedMaintenance = @{
        @"AssociatedBundleIdentifiers" : @[ @LOOPZ_ID_BUNDLES_EDITOR ],
        @"Label" : @LOOPZ_ID_LAUNCHD_LABELS_SETUP,
        @"BundleProgram" : @"Contents/Library/Helpers/LoopZSetup",
        @"ProgramArguments" : @[ @"LoopZSetup", @"--service" ],
        @"MachServices" : @{@LOOPZ_ID_MACH_SERVICES_SETUP : @YES},
        @"ProcessType" : @"Background"
    };
    require([plist(app / "Contents/Library/LaunchDaemons/" LOOPZ_ID_LAUNCHD_PLISTS_SETUP "")
                isEqual:expectedMaintenance],
            "The bundled maintenance service configuration is invalid.");
    NSDictionary* expectedPin =
        @{@"protocol" : @2,
          @"brokerRequirement" : pin(@LOOPZ_ID_BUNDLES_ROUTING_BROKER)};
    for (const auto& file :
         {payload / "routing-service.json",
          payload / "LoopZAudio.driver/Contents/Resources/routing-service.json"}) {
        NSData* data = [NSData dataWithContentsOfFile:text(file)];
        id value = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        require([value isEqual:expectedPin], "The bundled driver trust policy is invalid.");
    }
}

static NSDictionary* maintainAudioComponentsImpl(const fs::path& app, bool allowAudioActivation,
                                                 uid_t expectedUser, NSDictionary* request) {
    identityProofRenewalFailed = false;
    identitySetupRetirementPending = false;
    identityMachineCleanupPending = false;
    identityDefaultsQuarantined = false;
    identityDefaultsAttempted = false;
    identityDefaultsCancelled = false;
    if ([@[ @"identity-account-finish", @"migrate" ] containsObject:request[@"action"] ?: @""] &&
        !(targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)))
        return identityPending(@"identity-migration-disabled");
    engine = preferred;
    require(fixture || (geteuid() == 0 && app == "/Applications/LoopZ.app"),
            "Audio maintenance needs administrator authorization.");
    for (const auto& path : {driver.parent_path(), daemon.parent_path(), support.parent_path()})
        protectedDirectory(path);
    require(fixture || !fs::exists("/Library/Audio/Plug-Ins/HAL/LoopZRoutingAudio.driver"),
            "This separate routing driver layout cannot be maintained in-app. Contact support "
            "before changing audio components.");
    if (!fs::exists(support)) {
        require(fs::create_directory(support), "The audio service directory could not be created.");
        chmod(support.c_str(), 0755);
    }
    protectedDirectory(support);
    const int lock =
        open((support / ".install.lock").c_str(), O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0644);
    struct stat lockInfo{};
    require(lock >= 0 && !fstat(lock, &lockInfo) && S_ISREG(lockInfo.st_mode) &&
                lockInfo.st_uid == installOwner() && lockInfo.st_nlink == 1 &&
                !(lockInfo.st_mode & 0022),
            "Audio maintenance lock is not trusted.");
    if (flock(lock, LOCK_EX | LOCK_NB)) {
        close(lock);
        throw std::runtime_error("Another LoopZ update is running. Try again shortly.");
    }
    struct Lock {
        int fd;
        ~Lock() {
            close(fd);
        }
    } lease{lock};
    require(
        !fs::exists(support / "identity-migration/context.plist") ||
            (targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)),
        "Recover the interrupted identity update with its target build before repairing audio.");
    struct stat console{};
    if (fixture)
        console.st_uid = getuid();
    require(fixture || (!stat("/dev/console", &console) && console.st_uid >= 501),
            "Sign in to your Mac before repairing audio.");
    require(!expectedUser || console.st_uid == expectedUser,
            "The active user changed. Retry audio maintenance.");
    const auto restartFailure = support / "audio-restart-failed.plist";
    clearAudioDeferrals();
    if (!fs::exists(support / "maintenance.plist") &&
        !fs::exists(support / "maintenance-session.plist") &&
        !fs::exists(support / "identity-migration/context.plist")) {
        if (auto admission = audioDeferralAdmission()) {
            admission->legacyRestored = true;
            return admission
                ->result(); // No client startup or reset during settling/terminal guidance.
        }
    }
    if (fs::exists(restartFailure)) {
        validateInstalledEntry(restartFailure, false, console.st_uid);
        if (audioMarkerFromEarlierBoot(restartFailure, plist(restartFailure))) {
            AppLog::shared().info("helper",
                                  "Retired the audio restart marker after a Mac startup change.");
            removeIdentityMarker(restartFailure);
        }
    }
    if (fs::exists(restartFailure) && !fs::exists(support / "maintenance.plist") &&
        !fs::exists(support / "maintenance-session.plist") &&
        !fs::exists(support / "identity-migration/context.plist")) {
        validateInstalledEntry(restartFailure, false, console.st_uid);
        NSDictionary* failed = plist(restartFailure);
        NSString* cause = failed[@"cause"];
        require([cause isKindOfClass:NSString.class] && cause.length && cause.length <= 4096,
                "Invalid saved audio restart failure.");
        Process current;
        try {
            current = coreAudio();
        } catch (const AudioNotReady&) {
            return AudioNotReady(cause.UTF8String, true, true).result();
        }
        require([failed[@"pid"] isKindOfClass:NSNumber.class] &&
                    [failed[@"seconds"] isKindOfClass:NSNumber.class] &&
                    [failed[@"microseconds"] isKindOfClass:NSNumber.class],
                "Invalid saved audio restart process.");
        if ([failed[@"processUnavailable"] isEqual:@YES]) {
            verify(current.path, @"com.apple.audio.coreaudiod", true);
            NSMutableDictionary* observed = [failed mutableCopy];
            observed[@"pid"] = @(current.pid);
            observed[@"seconds"] = @(current.seconds);
            observed[@"microseconds"] = @(current.microseconds);
            observed[@"bootSession"] = @(audioBootSessionId.c_str());
            [observed removeObjectForKey:@"processUnavailable"];
            saveIdentityMarker(restartFailure, observed);
            failed = observed;
        }
        if ([failed[@"pid"] isEqual:@(current.pid)] &&
            [failed[@"seconds"] isEqual:@(current.seconds)] &&
            [failed[@"microseconds"] isEqual:@(current.microseconds)]) {
            return AudioNotReady(cause.UTF8String, true, true).result();
        }
        verify(current.path, @"com.apple.audio.coreaudiod", true);
        require(coreAudio() == current, "Core Audio changed while observing recovery.");
        // A process replacement within this boot does not refund a failed reload.
        return AudioNotReady(cause.UTF8String, true, true).result();
    }
    const auto requireSameUser = [&] {
        if (fixture)
            return;
        struct stat active{};
        require(!stat("/dev/console", &active) && active.st_uid == console.st_uid,
                "The active user changed. Retry audio maintenance.");
    };
    const auto* user = getpwuid(console.st_uid);
    require(user && user->pw_dir, "The signed-in account could not be found.");
    const auto consoleGroup = user->pw_gid;
    require(!fixture || fixture->accountName.empty() ||
                (fixture->accountName != "." && fixture->accountName != ".." &&
                 fixture->accountName.find('/') == std::string::npos),
            "Invalid fixture account name.");
    Session session(console.st_uid, fixture ? (fixture->accountName.empty()
                                                   ? fixture->root / "home"
                                                   : fixture->root / "Users" / fixture->accountName)
                                            : fs::path(user->pw_dir));
    session.identityRequest = request;
    struct JobDirectory {
        int fd{-1};
        ~JobDirectory() {
            if (fd >= 0)
                close(fd);
        }
    } jobDirectory;
    if (fs::exists(fs::symlink_status(session.job.parent_path()))) {
        jobDirectory.fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        require(jobDirectory.fd >= 0, "The saved background session directory is unsafe.");
        for (const auto& part : session.job.parent_path().relative_path()) {
            const int next = openat(jobDirectory.fd, part.c_str(),
                                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            struct stat info{};
            const bool safe = next >= 0 && !fstat(next, &info) && S_ISDIR(info.st_mode) &&
                              (info.st_uid == 0 || info.st_uid == console.st_uid) &&
                              (!(info.st_mode & 0022) || (fixture && (info.st_mode & S_ISVTX)));
            if (!safe) {
                if (next >= 0)
                    close(next);
                throw std::runtime_error("The saved background session directory is unsafe.");
            }
            close(jobDirectory.fd);
            jobDirectory.fd = next;
        }
    }
    Process originalCore;
    try {
        originalCore = coreAudio();
    } catch (const AudioNotReady&) {
        const auto pendingReload = support / "identity-rollback-reload.plist";
        if (targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity) &&
            fs::exists(pendingReload)) {
            validateInstalledEntry(pendingReload, false, console.st_uid);
            NSDictionary* pending = plist(pendingReload, 32 * 1024 * 1024);
            if ([pending[@"audioRestartFailed"] isEqual:@YES] &&
                [pending[@"uid"] isEqual:@(console.st_uid)])
                return identityAudioNotReady(pending);
        }
        throw;
    }
    auto expectedCore = originalCore;
    bool audioServiceActivated = false;
    bool audioRestartNotReady = false;
    const auto snapshot = support / (".payload-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
    require(fs::create_directory(snapshot), "The audio maintenance payload could not be prepared.");
    chmod(snapshot.c_str(), 0700);
    struct Snapshot {
        fs::path path;
        ~Snapshot() {
            std::error_code e;
            fs::remove_all(path, e);
        }
    } snapshotLease{snapshot};
    fs::copy(app, snapshot / "LoopZ.app",
             fs::copy_options::recursive | fs::copy_options::copy_symlinks);
    protectAudioTree(snapshot / "LoopZ.app", installOwner(), installGroup());
    verifyAudioPayload(snapshot / "LoopZ.app");
    AppLog::shared().info("helper",
                          "payload snapshot verified; maintenance lock held; editor uid=" +
                              std::to_string(console.st_uid) +
                              " activate=" + (allowAudioActivation ? "yes" : "no"));
    AppLog::shared().info(
        "helper",
        (targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity))
            ? "identity migration enabled for this build"
            : std::string("identity migration disabled (kMigrateIdentity=false or non-target "
                          "build): repair keeps the existing identities"));
    const auto payload = snapshot / "LoopZ.app/Contents/Resources/AudioComponents";
    chmod(snapshot.c_str(), 0711); // Signed, root-owned binaries may run as the console account.
    const auto staleLocationContext = support / "maintenance-session.plist";
    if (fs::exists(staleLocationContext) && !fs::exists(support / "maintenance.plist") &&
        !fs::exists(restartFailure) &&
        !(targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity) &&
          identityLocationContext(plist(staleLocationContext)))) {
        validateInstalledEntry(staleLocationContext, false, console.st_uid);
        fs::remove(staleLocationContext);
    }
    NSDictionary* identityDeferral = nil;
    const auto withIdentityDeferral = [&](NSDictionary* result) -> NSDictionary* {
        const bool defaultsPending = fs::exists(support / "identity-default-restoration.plist");
        if (!identityDeferral && !defaultsPending)
            return result;
        NSMutableDictionary* merged = [result mutableCopy];
        if (identityDeferral) {
            merged[@"audioRepairCompleted"] = result[@"ok"] ?: @NO;
            [merged addEntriesFromDictionary:identityDeferral];
        }
        if (defaultsPending) {
            merged[@"audioDefaultsPreserved"] = @NO;
            merged[@"audioDefaultsRestorationPending"] = @YES;
        }
        return merged;
    };
    if (!(targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)) &&
        fs::exists(support / "identity-rollback-reload.plist")) {
        validateInstalledEntry(support / "identity-rollback-reload.plist", false, console.st_uid);
        NSMutableDictionary* pending =
            [identityPending(@"legacy-reload-recovery-required") mutableCopy];
        pending[@"audioReloadRequired"] = @YES;
        pending[@"audioDefaultsPreserved"] = @NO;
        pending[@"recoveryAction"] = @"run-identity-recovery-build";
        pending[@"detail"] = @"Finish the pending legacy audio reload with the compatible "
                             @"identity-recovery build before repairing audio.";
        return pending;
    }
    // The identity journal folder is root-only, so an unprivileged login item
    // cannot tell an empty folder from a pending context. Never leave it
    // behind empty: it exists only while a transaction may be in progress.
    // rmdir removes nothing but an empty folder, under the maintenance lock.
    struct IdentityFolder {
        ~IdentityFolder() {
            cleanIdentityJournalFolder();
        }
    } identityFolder;
    if (targetIdentityBuild && (fixture ? fixture->migrateIdentity : kMigrateIdentity)) {
        NSDictionary* result = maintainIdentityComponents(
            session, jobDirectory.fd, payload, snapshot, allowAudioActivation, consoleGroup,
            requireSameUser, identityDeferral, request);
        if (result)
            return withIdentityDeferral(result);
        if ([identityDeferral[@"identityMigrationPending"] isEqual:@YES] &&
            ![identityDeferral[@"identityTargetRepairOnly"] isEqual:@YES])
            return identityDeferral;
    }
    // This admission rule is independent of migration enablement: a target
    // payload cannot repair jobs that still publish legacy Mach services.
    if (targetIdentityBuild && !(fixture ? fixture->migrateIdentity : kMigrateIdentity) &&
        (fs::exists(daemon.parent_path() / LOOPZ_ID_LEGACY_ROUTING_PLIST) ||
         fs::exists(daemon.parent_path() / LOOPZ_ID_LEGACY_BRIDGE_PLIST) ||
         (fs::exists(session.job) &&
          [plist(session.job)[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL])) &&
        !legacyRepairPayloadCompatible(LOOPZ_ID_BUNDLES_ENGINE, LOOPZ_ID_BUNDLES_ROUTING_BROKER,
                                       LOOPZ_ID_BUNDLES_DRIVER_COMBINED)) {
        NSMutableDictionary* pending = [identityPending(@"repair-payload-unavailable") mutableCopy];
        pending[@"deferredReason"] = fs::exists(support / "maintenance.plist")
                                         ? @"engine-location-recovery-required"
                                         : @"identity-migration-disabled";
        if (fs::exists(support / "maintenance.plist"))
            pending[@"recoveryAction"] = @"run-compatible-legacy-repair";
        pending[@"detail"] = @"Repair this legacy installation with a LoopZ build containing "
                             @"matching legacy audio components. Identity migration is disabled.";
        return pending;
    }
    auto plan = entries(payload);
    bool prepared = false, filesPromoted = false, recovered = false, rollbackCompleted = false;
    AudioCatalog catalog(payload);
    NSDictionary* originalCatalog = catalog.read();
    const auto context = support / "maintenance-session.plist";
    if (fs::exists(context) && !fs::exists(support / "maintenance.plist")) {
        validateInstalledEntry(context, false, console.st_uid);
        fs::remove(
            context); // No transaction remains: snapshot this account's current state afresh.
    }
    if (!fs::exists(context))
        session.inspect();
    auto host = isolatedHost();
    const bool inheritedContext = fs::exists(context);
    bool createdContext = false;
    bool legacyRecovery = false;
    bool pendingMigration = false, rewriteJob = true, retireLegacy = true;
    if (fs::exists(context)) {
        validateInstalledEntry(context, false, console.st_uid);
        NSMutableDictionary* pending = [plist(context, 32 * 1024 * 1024) mutableCopy];
        for (NSString* key in @[ @"state", @"catalog", @"consent" ]) {
            if (![pending[key] isKindOfClass:NSData.class])
                continue;
            id value = [NSJSONSerialization JSONObjectWithData:pending[key] options:0 error:nil];
            require([value isKindOfClass:NSDictionary.class], "Invalid audio recovery snapshot.");
            pending[key] = value;
        }
        require(([pending[@"version"] isEqual:@1] || [pending[@"version"] isEqual:@2]) &&
                    [pending[@"uid"] isEqual:@(console.st_uid)] &&
                    [pending[@"loaded"] isKindOfClass:NSNumber.class],
                "Sign in to the account that started audio maintenance before repairing it.");
        if ([pending[@"legacyTarget"] isEqual:@YES])
            engine = legacy;
        if (pending[@"rewriteJob"])
            rewriteJob = [pending[@"rewriteJob"] boolValue];
        if (pending[@"retireLegacy"])
            retireLegacy = [pending[@"retireLegacy"] boolValue];
        legacyRecovery = [pending[@"version"] isEqual:@1];
        if (legacyRecovery) {
            // Slice 1 journals used the legacy Engine target and did not replace
            // user jobs. Recover that fixed plan before starting the new plan.
            session.inspect();
            session.loaded = session.loaded || [pending[@"loaded"] boolValue];
        } else {
            if ([pending[@"catalog"] isKindOfClass:NSDictionary.class])
                originalCatalog = pending[@"catalog"];
            session.loaded = [pending[@"loaded"] boolValue];
            session.expectedJob = pending[@"job"];
            session.expected = pending[@"state"];
            session.consent = pending[@"consent"];
            if ([pending[@"verified"] isEqual:@YES] && !fs::exists(support / "maintenance.plist") &&
                session.expectedJob) {
                session.expectedJob = session.migratedJob();
            }
            require([pending[@"routes"] isKindOfClass:NSString.class],
                    "Invalid audio recovery context.");
            session.savedRoutes = [pending[@"routes"] UTF8String];
        }
        // A loaded replacement must still be our exact known job before bootout.
        if (session.isLoaded()) {
            Session observed(console.st_uid, session.home);
            observed.inspect();
        }
    }
    NSMutableSet* savedDevices = [NSMutableSet set];
    if (session.loaded && session.expected)
        for (NSDictionary* device in session.expected[@"document"][@"devices"])
            if ([device[@"id"] isKindOfClass:NSString.class])
                [savedDevices addObject:[@LOOPZ_ID_CORE_AUDIO_DEVICE_UID_PREFIX
                                            stringByAppendingString:device[@"id"]]];
    requireIdle(originalCatalog, savedDevices);
    const auto routesPath = session.home / "Library/Application Support/LoopZ/routes.json";
    NSDictionary* document = nil;
    if (fs::exists(routesPath)) {
        NSData* data = boundedData(routesPath, 8 * 1024 * 1024);
        document = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        require([document isKindOfClass:NSDictionary.class],
                "The saved mix needs attention before audio maintenance.");
        // Validate the complete format before applying migration policy.
        decodeRouteDocumentJSON(std::string(static_cast<const char*>(data.bytes), data.length));
    }
    session.applicationCapture = applicationCaptureDocument(document);
    pendingMigration = accountMigrationPending(document, session.expectedJob, legacy,
                                               fixture ? fixture->migrateApplicationCapture
                                                       : kMigrateApplicationCaptureGraphs);
    bool captureMigration = session.applicationCapture && session.expectedJob &&
                            accountUsesLegacy(session.expectedJob, legacy) && !pendingMigration;
    if (!inheritedContext) {
        if (pendingMigration) {
            engine = legacy;
            rewriteJob = false;
            retireLegacy = false;
        } else
            retireLegacy = accountUsesLegacy(session.expectedJob, legacy) &&
                           !otherAccountUsesLegacy(session.home);
    }
    // Gate-off maintenance still replaces a damaged legacy Engine and repairs
    // the driver/broker, without rewriting the user job or retiring its path.
    auto engineEntry = std::find_if(plan.begin(), plan.end(), [&](const auto& entry) {
        return entry.source.filename() == "LoopZ Engine.app";
    });
    require(engineEntry != plan.end(), "The Engine maintenance entry is missing.");
    engineEntry->target = engine;
    const size_t engineIndex = static_cast<size_t>(std::distance(plan.begin(), engineEntry));
    for (const auto& entry : plan)
        validateInstalledEntry(entry.target, entry.target == legacy, console.st_uid);
    if (session.expectedJob && !session.expected && document)
        session.expected = @{@"document" : document, @"runtime" : @{}};
    const auto baselineEngine =
        session.expectedJob ? fs::path([session.expectedJob[@"ProgramArguments"][0] UTF8String])
                                  .parent_path()
                                  .parent_path()
                                  .parent_path()
                            : readEnginePath(engine, legacy);
    if (!session.consent && readableEngineBundle(baselineEngine)) {
        try {
            session.consent = session.permissionStatus(baselineEngine);
        } catch (...) {
            session.consent = nil;
        } // Damaged Engines must remain repairable.
    }
    // asuser from a daemon may not establish the same TCC attribution. Only a
    // positively authorized baseline can establish a grant that must survive.
    if (![session.consent[@"microphone"] isEqual:@"authorized"])
        session.consent = nil;
    if (session.expectedJob && rewriteJob) {
        const auto source = snapshot / "engine.plist";
        NSData* data =
            [NSPropertyListSerialization dataWithPropertyList:session.migratedJob()
                                                       format:NSPropertyListBinaryFormat_v1_0
                                                      options:0
                                                        error:nil];
        require([data writeToFile:text(source) atomically:YES] && !chmod(source.c_str(), 0600),
                "The background job could not be staged.");
        require(jobDirectory.fd >= 0, "The saved background session directory is unavailable.");
        plan.push_back({source, session.job, jobDirectory.fd});
    }
    // Retirement is last and occurs only after routing and consent verification.
    validateInstalledEntry(legacy, true, console.st_uid);
    if (retireLegacy)
        plan.push_back({{}, legacy});
    AppLog::shared().info("helper", "transaction plan: entries=" + std::to_string(plan.size()) +
                                        " engineTarget=" + engine.string() +
                                        " rewriteJob=" + (rewriteJob ? "yes" : "no") +
                                        " retireLegacy=" + (retireLegacy ? "yes" : "no") +
                                        " sessionLoaded=" + (session.loaded ? "yes" : "no") +
                                        " pendingMigration=" + (pendingMigration ? "yes" : "no"));
    bool targetRepairCommitted = false;
    const auto renewMachineProof = [&] {
        if (targetIdentityBuild && fs::exists(support / "identity-machine-receipt.plist")) {
            targetRepairCommitted = true;
            checkpoint("target-repair-committed-before-receipt");
            identityProofRenewalFailed = !refreshIdentityMachineReceipt(plan);
        }
    };
    AudioInstallTransaction transaction(support, plan, [&](const char* phase, size_t) {
        if (std::string_view(phase) == "committed")
            renewMachineProof();
    });
    NSMutableDictionary* record = [@{
        @"version" : @2,
        @"uid" : @(console.st_uid),
        @"loaded" : @(session.loaded),
        @"routes" : @(session.savedRoutes.c_str())
    } mutableCopy];
    record[@"transactionKind"] =
        accountUsesLegacy(session.expectedJob, legacy) ? @"engine-location" : @"audio-repair";
    record[@"identityTargetRepairOnly"] = identityDeferral[@"identityTargetRepairOnly"] ?: @NO;
    record[@"legacyTarget"] = @(engine == legacy);
    record[@"rewriteJob"] = @(rewriteJob);
    record[@"retireLegacy"] = @(retireLegacy);
    record[@"catalog"] = originalCatalog;
    if (session.expectedJob)
        record[@"job"] = session.expectedJob;
    if (session.expected)
        record[@"state"] = session.expected;
    if (session.consent)
        record[@"consent"] = session.consent;
    if (!fs::exists(context) || (legacyRecovery && !fs::exists(support / "maintenance.plist"))) {
        saveSessionContext(record);
        createdContext = !inheritedContext;
    }
    try {
        requireSameUser();
        const auto prepare = [&] {
            transaction.prepare([&](const fs::path& staging) {
                const auto staged = staging / std::to_string(engineIndex);
                verifyEngineStage(staged);
                const auto executableCopy = snapshot / "capability-Engine.app";
                if (fs::exists(executableCopy))
                    fs::remove_all(executableCopy);
                fs::copy(staged, executableCopy, fs::copy_options::recursive);
                verifyEngineStage(executableCopy);
                require(audioTreeDigest(executableCopy) == audioTreeDigest(staged),
                        "The staged capability copy changed.");
                const auto capabilities = dictionary(
                    session
                        .userCommand({(executableCopy / "Contents/MacOS/LoopZ Engine").string(),
                                      "--runtime-capabilities"})
                        .output);
                require([capabilities[@"backgroundSession"] isEqual:@1],
                        "The staged Engine cannot run background routing.");
            });
            prepared = true;
            checkpoint("prepared");
        };
        if (!fs::exists(support / "maintenance.plist"))
            prepare();
        session.pause();
        const bool completed =
            !prepared && [plist(support / "maintenance.plist")[@"phase"] isEqual:@"committed"];
        if (!prepared) {
            if (legacyRecovery) {
                auto oldPlan = entries(payload);
                oldPlan.back().target = legacy;
                AudioInstallTransaction oldTransaction(support, oldPlan);
                recovered = oldTransaction.recover();
                saveSessionContext(record);
            } else
                recovered = transaction.recover({}, renewMachineProof);
        }
        if (completed && !legacyRecovery && session.expectedJob) {
            session.expectedJob = session.migratedJob();
            record[@"job"] = session.expectedJob;
            pendingMigration = accountMigrationPending(document, session.expectedJob, legacy,
                                                       fixture ? fixture->migrateApplicationCapture
                                                               : kMigrateApplicationCaptureGraphs);
            captureMigration = applicationCaptureDocument(document) && session.expectedJob &&
                               accountUsesLegacy(session.expectedJob, legacy) && !pendingMigration;
            saveSessionContext(record);
        }
        if (session.expectedJob)
            require([plist(session.job) isEqual:session.expectedJob],
                    "The background job did not recover its original definition.");
        if (recovered && pendingMigration && engine != legacy &&
            (!session.expectedJob || [session.expectedJob[@"ProgramArguments"][0]
                                         isEqual:text(legacy / "Contents/MacOS/LoopZ Engine")])) {
            // Finish recovery using its recorded plan, then apply today's gate
            // to a fresh in-place repair plan. A gate flip never resumes a move.
            engine = legacy;
            rewriteJob = false;
            retireLegacy = false;
            plan = entries(payload);
            transaction = AudioInstallTransaction(support, plan);
            record[@"legacyTarget"] = @YES;
            record[@"rewriteJob"] = @NO;
            record[@"retireLegacy"] = @NO;
            record[@"verified"] = @NO;
            saveSessionContext(record);
        }
        if (recovered) {
            brokerStop();
            brokerStart();
            reload(isolatedHost());
        }
        // Idle public endpoints can remain published while their service is
        // repaired; the validation graph replaces them after service recovery.
        // Never depend on the broken service to withdraw its own devices.
        requireIdle(catalog.read(), savedDevices);
        const bool hadDriver = fs::exists(driver);
        const bool changedDriver =
            audioTreeDigest(driver) != audioTreeDigest(payload / "LoopZAudio.driver");
        if (!prepared)
            prepare();
        brokerStop();
        requireSameUser();
        filesPromoted = true; // Promotion can fail after replacing only part of the plan.
        transaction.promote();
        for (const auto& entry : plan)
            if (!entry.source.empty() && entry.target != session.job)
                protectAudioTree(entry.target, installOwner(), installGroup());
        if (session.expectedJob && rewriteJob) {
            const int fd = openat(jobDirectory.fd, LOOPZ_ID_LAUNCHD_PLISTS_USER_SESSION,
                                  O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
            struct stat info{};
            const bool owned = fd >= 0 && !fstat(fd, &info) && S_ISREG(info.st_mode) &&
                               info.st_nlink == 1 && !fchown(fd, console.st_uid, consoleGroup) &&
                               !fchmod(fd, 0600) && !fsync(fd);
            if (fd >= 0)
                close(fd);
            require(owned, "The background job could not be published.");
            session.expectedJob = session.migratedJob();
        }
        checkpoint("promoted");
        // Query from the new identity before bootstrapping any capture graph.
        if (session.consent)
            requireMigrationConsent(session.consent, session.permissionStatus(engine));
        brokerStart();
        if (changedDriver && host)
            reload(host);
        require(coreAudio() == originalCore, "Core Audio changed during audio maintenance.");
        const auto pendingActivation = [&]() -> NSDictionary* {
            recordPendingActivation(console.st_uid);
            const auto after = catalog.read();
            for (NSString* key in @[ @"defaultInput", @"defaultOutput", @"defaultSystemOutput" ])
                require([after[key] isEqual:originalCatalog[key]],
                        "System audio selections changed during maintenance.");
            require(coreAudio() == originalCore, "Core Audio changed during audio maintenance.");
            if (retireLegacy && legacyEnginePresent(legacy)) {
                record[@"verified"] = @NO;
                saveSessionContext(record);
                brokerStop();
                session.pause();
                transaction.rollback();
                checkpoint("activation-rolled-back");
                prepared = false;
                session.expectedJob = record[@"job"];
                session.consent = nil;
                session.applicationCapture = false;
                if (fs::exists(daemon))
                    brokerStart();
            } else {
                session.applicationCapture = captureMigration && engine != legacy;
                require(!session.applicationCapture || session.loaded,
                        "Application capture was not running; the legacy Engine was retained.");
                session.restore();
                restoreAudioDefaults(originalCatalog, catalog);
                record[@"verified"] = @YES;
                saveSessionContext(record);
                transaction.retire();
                transaction.commit();
                prepared = false;
            }
            session.restore(false);
            if (!fs::exists(support / "maintenance.plist"))
                fs::remove(context);
            return withIdentityDeferral(@{
                @"ok" : @YES,
                @"activationRequired" : @YES,
                @"code" : @"audio-activation-required",
                @"componentsReplaced" : @(!retireLegacy || !legacyEnginePresent(legacy)),
                @"validationPending" : @YES,
                @"savedGraphPreserved" : @YES,
                @"coreAudioPreserved" : @YES,
                @"audioDefaultsPreserved" : @YES
            });
        };
        const auto activate = [&] {
            require(allowAudioActivation && !audioServiceActivated,
                    "Audio activation needs your explicit choice in Settings.");
            requireSameUser();
            const auto failedRestart = support / "audio-restart-failed.plist";
            if (fs::exists(failedRestart)) {
                validateInstalledEntry(failedRestart, false, session.uid);
                NSDictionary* failed = plist(failedRestart);
                require([failed[@"pid"] isKindOfClass:NSNumber.class] &&
                            [failed[@"seconds"] isKindOfClass:NSNumber.class] &&
                            [failed[@"microseconds"] isKindOfClass:NSNumber.class] &&
                            [failed[@"pid"] longLongValue] > 0 &&
                            [failed[@"seconds"] unsignedLongLongValue] > 0 &&
                            [failed[@"microseconds"] unsignedLongLongValue] < 1000000,
                        "Invalid saved audio restart process.");
                if (!audioMarkerFromEarlierBoot(failedRestart, failed)) {
                    audioRestartNotReady = true;
                    NSString* cause = failed[@"cause"];
                    require([cause isKindOfClass:NSString.class] && cause.length &&
                                cause.length <= 4096,
                            "Invalid saved audio restart failure.");
                    throw AudioNotReady(cause.UTF8String);
                }
            }
            expectedCore = activateAudioService(expectedCore, [&] {
                audioServiceActivated = true;
                record[@"audioServiceSignalled"] = @YES;
                saveSessionContext(record);
            });
            try {
                catalog.waitAfterActivation();
            } catch (const AudioNotReady& error) {
                audioRestartNotReady = true;
                saveIdentityMarker(
                    failedRestart, @{
                        @"pid" : @(expectedCore.pid),
                        @"seconds" : @(expectedCore.seconds),
                        @"microseconds" : @(expectedCore.microseconds),
                        @"bootSession" : @(audioBootSessionId.c_str()),
                        @"cause" : @(error.what())
                    });
                throw;
            }
            if (fs::exists(failedRestart))
                removeIdentityMarker(failedRestart);
            restoreAudioDefaults(originalCatalog, catalog, true);
        };
        const bool activationPending = fs::exists(support / "activation-required.plist");
        if (((changedDriver && hadDriver) || activationPending) && !host &&
            [originalCatalog[@"routingPlugIn"][@"registered"] isEqual:@YES]) {
            if (!allowAudioActivation)
                return pendingActivation();
            activate();
        }
        NSDictionary* validatedDevice = nil;
        auto discoveryDeadline = std::chrono::steady_clock::now() + 30s;
        while (true) {
            loadDriver(catalog);
            try {
                validatedDevice =
                    temporaryGraph(session, payload, snapshot, true, catalog,
                                   std::chrono::duration_cast<std::chrono::milliseconds>(
                                       discoveryDeadline - std::chrono::steady_clock::now()));
                break;
            } catch (const DriverNotDiscovered& failure) {
                discoveryDeadline += failure.initialization;
                const auto discoveryFailure = std::current_exception();
                NSDictionary* state = nil;
                try {
                    state = catalog.read();
                } catch (const AudioNotReady&) {
                    throw;
                } catch (const std::exception& error) {
                    AppLog::shared().warn("helper",
                                          "Driver discovery catalog observation failed: " +
                                              maintenanceLogText(error.what()));
                    std::rethrow_exception(discoveryFailure);
                }
                const bool missing = !host && [state[@"routingPlugIn"][@"registered"] isEqual:@NO];
                if (missing && allowAudioActivation && !audioServiceActivated) {
                    activate();
                    discoveryDeadline = std::chrono::steady_clock::now() + 20s;
                    continue;
                }
                if (std::chrono::steady_clock::now() >= discoveryDeadline) {
                    if (missing && !allowAudioActivation)
                        return pendingActivation();
                    throw;
                }
                std::this_thread::sleep_for(250ms);
            }
        }
        temporaryGraph(session, payload, snapshot, false, catalog);
        requireSameUser();
        session.applicationCapture = captureMigration && engine != legacy;
        require(!session.applicationCapture || session.loaded,
                "Application capture was not running; the legacy Engine was retained.");
        if (pendingMigration)
            session.applicationCapture = false;
        session.restore();
        // Restore saved virtual defaults only after their original graph is back.
        // macOS may temporarily choose another input while validation runs.
        restoreAudioDefaults(originalCatalog, catalog);
        require(coreAudio() == expectedCore, "The audio service changed during audio validation.");
        require(!retireLegacy || !otherAccountUsesLegacy(session.home),
                "Another account still uses the legacy Engine; the previous installation was "
                "restored.");
        record[@"verified"] = @YES;
        saveSessionContext(record);
        checkpoint("verified");
        require(!retireLegacy || !otherAccountUsesLegacy(session.home),
                "Another account still uses the legacy Engine; the previous installation was "
                "restored.");
        transaction.retire();
        checkpoint("retired");
        transaction.commit();
        prepared = false;
        fs::remove(support / "restart-required");
        fs::remove(support / "activation-required.plist");
        fs::remove(context);
        return withIdentityDeferral(@{
            @"ok" : @YES,
            @"code" : @"audio-components-verified",
            @"componentsReplaced" : @YES,
            @"migrationPending" : @(pendingMigration),
            @"mode" : @"native-audio-maintenance",
            @"recoveredInterruptedUpdate" : @(recovered),
            @"driverUpdated" : @(changedDriver),
            @"savedGraphPreserved" : @YES,
            @"coreAudioPreserved" : @(!audioServiceActivated),
            @"audioServiceActivated" : @(audioServiceActivated),
            @"publicDeviceVerified" : @YES,
            @"publicDevice" : validatedDevice ?: @{},
            @"captureOpened" : @NO,
            @"physicalMonitorsOpened" : @NO,
            @"audioDefaultsPreserved" : @YES
        });
    } catch (const AudioMaintenanceInterruption&) {
        throw;
    } catch (...) {
        auto error = std::current_exception();
        NSString* restartCause = nil;
        bool rollbackDefaultsRestored = false;
        bool legacyServicesRestored = false;
        bool rollbackObservationNotReady = false;
        try {
            std::rethrow_exception(error);
        } catch (const AudioNotReady& failure) {
            audioRestartNotReady = true;
            restartCause = audioMaintenanceBoundedString(
                audioMaintenanceDiagnosticText(AppLog::redact(failure.what())), 4096);
        } catch (...) {
        }
        if (targetRepairCommitted)
            std::rethrow_exception(error); // Retain committed journal proof for the next request.
        try {
            if (prepared) {
                // Clear completion durably before any reverse rename. A crash
                // after rollback must never interpret the old job as committed.
                record[@"verified"] = @NO;
                [record removeObjectForKey:@"consent"];
                session.consent = nil;
                session.applicationCapture = false;
                saveSessionContext(record);
                if (filesPromoted) {
                    brokerStop();
                    session.pause();
                }
                transaction.rollback();
                rollbackCompleted = true;
                checkpoint("rolled-back");
                session.expectedJob = record[@"job"];
                prepared = false;
                if (filesPromoted && fs::exists(daemon))
                    brokerStart();
                if (filesPromoted)
                    reload(isolatedHost());
            }
            // Even a failed bootout may have removed the job; always restore
            // after it was issued, including before any files were promoted.
            std::exception_ptr restoreError;
            if (session.paused || filesPromoted) {
                session.consent = nil;
                session.applicationCapture = false;
                try {
                    session.restore(false);
                    legacyServicesRestored = true;
                    if (fixture && fixture->rollbackObservation)
                        fixture->rollbackObservation();
                } catch (...) {
                    legacyServicesRestored = session.restoreServicesVerified;
                    restoreError = std::current_exception();
                }
                try {
                    if (!audioRestartNotReady || !audioServiceActivated) {
                        audioRecoveryObservation = true;
                        restoreAudioDefaults(originalCatalog, catalog);
                        audioRecoveryObservation = false;
                        rollbackDefaultsRestored = true;
                    }
                } catch (...) {
                    audioRecoveryObservation = false;
                    if (!restoreError)
                        restoreError = std::current_exception();
                }
            }
            if (restoreError) {
                try {
                    std::rethrow_exception(restoreError);
                } catch (const AudioNotReady& failure) {
                    rollbackObservationNotReady = true;
                    audioRestartNotReady = true;
                    restartCause = diagnosticText(@(failure.what()));
                    error = restoreError;
                } catch (...) {
                }
            }
            if (audioRestartNotReady && audioServiceActivated) {
                auto current = expectedCore;
                bool unavailable = false;
                try {
                    current = coreAudio();
                } catch (const AudioNotReady&) {
                    unavailable = true;
                }
                saveIdentityMarker(
                    support / "audio-restart-failed.plist", @{
                        @"pid" : @(current.pid),
                        @"seconds" : @(current.seconds),
                        @"microseconds" : @(current.microseconds),
                        @"processUnavailable" : @(unavailable),
                        @"bootSession" : @(audioBootSessionId.c_str()),
                        @"cause" : restartCause
                            ?: @"Core Audio did not finish initializing within the request "
                               @"deadline."
                    });
            }
            if ((!restoreError || rollbackDefaultsRestored ||
                 (audioServiceActivated && rollbackObservationNotReady &&
                  legacyServicesRestored)) &&
                !fs::exists(support / "maintenance.plist") &&
                (createdContext || rollbackCompleted || recovered))
                fs::remove(context);
            if (restoreError && !rollbackObservationNotReady)
                std::rethrow_exception(restoreError);
        } catch (const EngineConsentLost&) {
            throw;
        } catch (const AudioNotReady&) {
            throw;
        } catch (...) {
            if (!fs::exists(support / "maintenance.plist") && !fs::exists(context))
                throw std::runtime_error("Audio maintenance could not finish.");
            throw std::runtime_error("Audio repair could not finish. Recovery files were retained; "
                                     "choose Repair audio again.");
        }
        if (rollbackCompleted) {
            try {
                std::rethrow_exception(error);
            } catch (EngineConsentLost& consent) {
                consent.rollbackCompleted = true;
                throw; // Preserve the specific permission-loss diagnosis.
            } catch (const AudioNotReady& failure) {
                throw AudioNotReady(failure.what(), legacyServicesRestored,
                                    failure.restartRequired ||
                                        fs::exists(support / "audio-restart-failed.plist"),
                                    rollbackDefaultsRestored, failure.noReload);
            } catch (const std::exception& cause) {
                throw AudioMaintenanceRolledBack(cause.what());
            }
        }
        std::rethrow_exception(error);
    }
}
NSDictionary* audioMaintenanceIdentityStatus() {
    const bool migrated = !identityProofRenewalFailed && identityMachineMigrated();
    return @{
        @"ok" : @YES,
        @"identityMachineMigrated" : @(migrated),
        @"targetIdentityVerified" : @(migrated)
    };
}
NSDictionary* maintainAudioComponents(const fs::path& app, bool activate, uid_t user,
                                      NSDictionary* request) {
    if (request)
        if (NSDictionary* invalid = validateAudioMaintenanceRequest(request))
            return invalid;
    auto bootSession = readAudioBootSession();
    require(!requestCatalog, "An audio maintenance request is already active.");
    requestCatalog = std::make_shared<AudioCatalogConnection>();
    audioClientStarted.reset();
    audioRequestStarted = audioNow();
    audioRequestActive = true;
    audioBootSessionId = std::move(bootSession);
    audioObservedReady = 0ms;
    audioPreReloadWait = 0ms;
    audioMeasuringWait = false;
    audioReloadSignalled = audioRecoveryObservation = false;
    audioReloadGeneration = 0;
    audioProgressStage.reset();
    struct CatalogRequest {
        ~CatalogRequest() {
            audioRequestActive = false;
            requestCatalog.reset();
            audioClientStarted.reset();
            publishAudioRestartProgress(nil);
        }
    } catalogRequest;
#if defined(LOOPZ_IDENTITY_FAULT_INJECTION)
    if (fixture && !fixture->catalogReviewOperations.empty()) {
        require(fixture->catalogReviewOperations.size() <= 4, "Invalid catalog review sequence.");
        AudioCatalog catalog(app / "Contents/Resources/AudioComponents");
        NSMutableArray* results = [NSMutableArray array];
        for (const auto budget : fixture->catalogReviewOperations) {
            try {
                [results addObject:catalog.read(20s, false, budget)];
            } catch (const std::exception& error) {
                [results addObject:@{@"error" : @(error.what())}];
                audioRecoveryObservation = true;
            }
            if (results.count == 1 && fixture->catalogReviewReload)
                activateAudioService(coreAudio());
        }
        return @{@"ok" : @YES, @"results" : results};
    }
#endif
    activate = activate || [request[@"allowActivation"] isEqual:@YES] ||
               [request[@"action"] isEqual:@"activate"];
    NSMutableDictionary* result =
        [maintainAudioComponentsImpl(app, activate, user, request) mutableCopy];
    NSDictionary* status = audioMaintenanceIdentityStatus();
    result[@"identityMachineMigrated"] = status[@"identityMachineMigrated"];
    result[@"targetIdentityVerified"] = status[@"targetIdentityVerified"];
    NSMutableArray* notices = [NSMutableArray array];
    if (identitySetupRetirementPending) {
        result[@"legacyHelperRetirementPending"] = @YES;
        [notices addObject:@"legacy-helper-retirement-pending"];
    }
    if (identityMachineCleanupPending) {
        result[@"legacyComponentCleanupPending"] = @YES;
        [notices addObject:@"legacy-component-cleanup-pending"];
    }
    if (identityDefaultsQuarantined)
        [notices addObject:@"audio-defaults-marker-quarantined"];
    if (identityDefaultsCancelled) {
        result[@"audioDefaultsRestorationCancelled"] = @YES;
        result[@"audioDefaultsPreserved"] = @NO;
        [notices addObject:@"audio-default-restoration-cancelled"];
    }
    if (notices.count)
        result[@"notices"] = notices;
    return result;
}
NSDictionary* maintainAudioComponents(const fs::path& app, bool activate, uid_t user,
                                      AudioMaintenanceFixture& injected) {
    require(!fixture && injected.root.is_absolute() &&
                fs::symlink_status(injected.root).type() == fs::file_type::directory,
            "Invalid maintenance fixture.");
    const auto temporaryRoot = fs::canonical(fs::temp_directory_path());
    const auto fixtureRoot = fs::canonical(injected.root);
    const auto relative = fixtureRoot.lexically_relative(temporaryRoot);
    require(fixtureRoot != temporaryRoot && !relative.empty() && *relative.begin() != "..",
            "Maintenance fixtures require a private temporary directory.");
    const bool savedProofRenewalFailed = identityProofRenewalFailed;
    const auto savedSupport = support, savedDriver = driver, savedEngine = engine,
               savedPreferred = preferred, savedDaemon = daemon, savedLegacy = legacy,
               savedAccounts = accounts;
    struct Reset {
        std::function<void()> reset;
        ~Reset() {
            reset();
        }
    } reset{[&] {
        support = savedSupport;
        driver = savedDriver;
        engine = savedEngine;
        preferred = savedPreferred;
        daemon = savedDaemon;
        legacy = savedLegacy;
        accounts = savedAccounts;
        identityProofRenewalFailed = savedProofRenewalFailed;
        fixture = nullptr;
    }};
    fixture = &injected;
    support = injected.root / "Library/Application Support/LoopZ";
    preferred = support / "LoopZ Engine.app";
    engine = preferred;
    driver = injected.root / "HAL/LoopZAudio.driver";
    daemon = injected.root / "LaunchDaemons/" LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON "";
    legacy = injected.root / "Applications/LoopZ Engine.app";
    accounts = injected.root / "Users";
    return maintainAudioComponents(app, activate, user, injected.request);
}
} // namespace loopz::macos
