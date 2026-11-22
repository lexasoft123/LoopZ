#include "../../native/platform/macos/include/loopz/macos/identities.hpp"
#include <loopz/macos/audio_host_identity.hpp>
#include "../../native/platform/macos/desktop/maintenance_files.hpp"
#include "../../native/platform/macos/desktop/audio_maintenance.hpp"
#include "../../native/platform/macos/desktop/audio_maintenance_service.hpp"
#include "../../native/platform/macos/desktop/audio_maintenance_testing.hpp"
#include "../../native/platform/macos/desktop/engine_migration.hpp"
#include "../../native/platform/macos/desktop/identity_migration.hpp"
#include "../../native/platform/macos/desktop/identity_account.hpp"
#include <loopz/macos/route_store.hpp>
#include "../../native/platform/macos/desktop/maintenance_host_policy.hpp"
#import <Foundation/Foundation.h>
#include <cassert>
#include <cstdio>
#include <deque>
#include <fstream>
#include <map>
#include <functional>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>

// An in-memory defaults adapter: fixtures never read or write this user's
// actual legacy/target preference domains or ServiceManagement registrations.
@interface IdentityFixtureDefaults : NSUserDefaults
@property(strong) NSMutableDictionary* domains;
@end
@implementation IdentityFixtureDefaults
- (instancetype)init {
    self = [super init];
    if (self)
        self.domains = [NSMutableDictionary dictionary];
    return self;
}
- (NSDictionary*)persistentDomainForName:(NSString*)name {
    return self.domains[name];
}
- (void)setPersistentDomain:(NSDictionary*)domain forName:(NSString*)name {
    self.domains[name] = [domain copy];
}
- (void)removePersistentDomainForName:(NSString*)name {
    [self.domains removeObjectForKey:name];
}
- (BOOL)synchronize {
    return YES;
}
@end

namespace {
namespace fs = std::filesystem;
using namespace loopz::macos;
void put(const fs::path& path, const std::string& data) {
    std::ofstream file(path);
    file << data;
    file.close();
    assert(file.good());
}
std::string get(const fs::path& path) {
    std::ifstream file(path);
    return {std::istreambuf_iterator<char>(file), {}};
}
void rejects(const std::function<void()>& operation) {
    bool rejected = false;
    try {
        operation();
    } catch (const std::exception&) {
        rejected = true;
    }
    assert(rejected);
}
struct Fixture {
    fs::path root;
    std::vector<AudioInstallEntry> entries;
    Fixture() {
        auto pattern = (fs::temp_directory_path() / "loopz-native-maintenance-XXXXXX").string();
        assert(mkdtemp(pattern.data()));
        root = fs::canonical(pattern);
        fs::create_directory(root / "recovery");
        fs::create_directory(root / "source");
        fs::create_directory(root / "installed");
        for (int i = 0; i < 2; ++i) {
            const auto name = std::to_string(i);
            entries.push_back({root / "source" / name, root / "installed" / name});
            put(entries.back().source, "new-" + name);
            put(entries.back().target, "old-" + name);
        }
    }
    ~Fixture() {
        std::error_code e;
        fs::remove_all(root, e);
    }
    AudioInstallTransaction transaction() {
        return {root / "recovery", entries};
    }
};
void normalCommitAndIdempotency() {
    Fixture f;
    auto first = f.transaction();
    first.prepare();
    first.promote();
    first.commit();
    assert(get(f.entries[0].target) == "new-0");
    struct stat before{}, after{};
    assert(!stat(f.entries[0].target.c_str(), &before));
    auto repeated = f.transaction();
    repeated.prepare();
    repeated.promote();
    repeated.commit();
    assert(!stat(f.entries[0].target.c_str(), &after) && before.st_ino == after.st_ino);
    assert(!fs::exists(f.root / "recovery/maintenance.plist"));
}
void interruptionRestoresOriginalAndMissingComponents() {
    Fixture f;
    fs::remove(f.entries[1].target);
    {
        auto interrupted = f.transaction();
        interrupted.prepare();
        interrupted.promote();
    }
    assert(get(f.entries[0].target) == "new-0" && fs::exists(f.entries[1].target));
    auto recovery = f.transaction();
    assert(recovery.recover());
    assert(get(f.entries[0].target) == "old-0" && !fs::exists(f.entries[1].target));
    assert(!recovery.recover());
    recovery.prepare();
    recovery.promote();
    recovery.commit();
    assert(get(f.entries[1].target) == "new-1");
}
void failedPromotionRestoresOnlyItsOwnChanges() {
    Fixture f;
    auto transaction = f.transaction();
    transaction.prepare();
    put(f.entries[1].target, "external-change");
    rejects([&] {
        transaction.promote();
    });
    transaction.rollback();
    assert(get(f.entries[0].target) == "old-0");
    assert(get(f.entries[1].target) == "external-change");
}
void unknownReplacementPreservesRecovery() {
    Fixture f;
    {
        auto transaction = f.transaction();
        transaction.prepare();
        transaction.promote();
    }
    put(f.entries[0].target, "external-change");
    auto recovery = f.transaction();
    rejects([&] {
        recovery.recover();
    });
    assert(get(f.entries[0].target) == "external-change");
    assert(fs::exists(f.root / "recovery/maintenance.plist"));
}
void missingPromotedFileCanRecover() {
    Fixture f;
    {
        auto transaction = f.transaction();
        transaction.prepare();
        transaction.promote();
    }
    fs::remove(f.entries[0].target);
    auto recovery = f.transaction();
    assert(recovery.recover());
    assert(get(f.entries[0].target) == "old-0");
}
void linksAndEscapingJournalAreRejected() {
    Fixture f;
    fs::remove(f.entries[0].source);
    fs::create_symlink(f.entries[1].source, f.entries[0].source);
    auto transaction = f.transaction();
    rejects([&] {
        transaction.prepare();
    });
    assert(get(f.entries[0].target) == "old-0");
    fs::remove(f.entries[0].source);
    put(f.entries[0].source, "new-0");
    auto valid = f.transaction();
    valid.prepare();
    const auto path = f.root / "recovery/maintenance.plist";
    NSData* data = [NSData dataWithContentsOfFile:@(path.c_str())];
    NSMutableDictionary* journal =
        [[NSPropertyListSerialization propertyListWithData:data
                                                   options:NSPropertyListMutableContainers
                                                    format:nil
                                                     error:nil] mutableCopy];
    journal[@"workspace"] = @"../outside";
    NSData* altered =
        [NSPropertyListSerialization dataWithPropertyList:journal
                                                   format:NSPropertyListBinaryFormat_v1_0
                                                  options:0
                                                    error:nil];
    assert([altered writeToFile:@(path.c_str()) atomically:YES]);
    auto recovery = f.transaction();
    rejects([&] {
        recovery.recover();
    });
    assert(get(f.entries[0].target) == "old-0");
}
void unsafeRecoveryPermissionsAreRejected() {
    Fixture f;
    auto transaction = f.transaction();
    transaction.prepare();
    transaction.promote();
    const auto journal = f.root / "recovery/maintenance.plist";
    assert(!chmod(journal.c_str(), 0666));
    auto recovery = f.transaction();
    rejects([&] {
        recovery.recover();
    });
    assert(get(f.entries[0].target) == "new-0");
    assert(!chmod(journal.c_str(), 0600));
    assert(!chmod(transaction.workspace().c_str(), 0755));
    rejects([&] {
        recovery.recover();
    });
    assert(!chmod(transaction.workspace().c_str(), 0700));
    auto trusted = f.transaction();
    assert(trusted.recover());
    assert(get(f.entries[0].target) == "old-0");
}
// Real transaction/journal and policy, with all destinations and consent metadata
// isolated. These fixtures never launch installed services or request OS consent.
struct MigrationFixture : Fixture {
    fs::path legacy = root / "installed/legacy.app";
    fs::path engine = root / "installed/new.app";
    fs::path job = root / "installed/engine.plist";
    MigrationFixture(bool fresh = false) {
        fs::create_directory(root / "source/engine.app");
        put(root / "source/engine.app/executable", "signed-engine-fixture");
        put(root / "source/engine.plist", engine.string());
        entries = {{root / "source/engine.app", engine},
                   {root / "source/engine.plist", job},
                   {{}, legacy}};
        if (!fresh) {
            fs::create_directory(legacy);
            put(legacy / "executable", "legacy-engine");
            put(job, legacy.string());
        }
    }
};
void jobPublicationPinsTheUserDirectory() {
    MigrationFixture f;
    const auto directory = f.root / "Session", moved = f.root / "moved",
               outside = f.root / "outside";
    fs::create_directory(directory);
    fs::create_directory(outside);
    f.job = directory / "engine.plist";
    put(f.job, "old-job");
    put(outside / "engine.plist", "old-job");
    const int fd = open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    assert(fd >= 0);
    f.entries[1] = {f.root / "source/engine.plist", f.job, fd};
    auto transaction = f.transaction();
    transaction.prepare();
    fs::rename(directory, moved);
    fs::create_directory_symlink(outside, directory);
    rejects([&] {
        transaction.promote();
    }); // Public-path sync detects the substituted parent.
    assert(get(outside / "engine.plist") == "old-job");
    assert(get(moved / "engine.plist") != "old-job");
    fs::remove(directory);
    fs::rename(moved, directory);
    transaction.rollback();
    assert(get(f.job) == "old-job");
    assert(!close(fd));
}

NSDictionary* readPlist(const fs::path& path) {
    return [NSPropertyListSerialization
        propertyListWithData:[NSData dataWithContentsOfFile:@(path.c_str())]
                     options:0
                      format:nil
                       error:nil];
}
void writePlist(const fs::path& path, NSDictionary* value) {
    NSData* bytes =
        [NSPropertyListSerialization dataWithPropertyList:value
                                                   format:NSPropertyListBinaryFormat_v1_0
                                                  options:0
                                                    error:nil];
    assert(bytes && [bytes writeToFile:@(path.c_str()) atomically:YES]);
    chmod(path.c_str(), 0600);
}
std::string json(NSDictionary* value) {
    NSData* bytes = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    assert(bytes);
    return {static_cast<const char*>(bytes.bytes), bytes.length};
}
size_t maintenanceInvocations = 0;
struct MaintenanceFixture : Fixture {
    fs::path app = root / "Applications/LoopZ.app";
    fs::path payload = app / "Contents/Resources/AudioComponents";
    fs::path support = root / "Library/Application Support/LoopZ";
    fs::path legacy = root / "Applications/LoopZ Engine.app";
    fs::path preferred = support / "LoopZ Engine.app";
    fs::path job = root / "home/Library/Application Support/LoopZ/Session/engine.plist";
    fs::path routes = job.parent_path().parent_path() / "routes.json";
    fs::path installedDriver = root / "HAL/LoopZAudio.driver";
    AudioMaintenanceFixture adapters;
    bool loaded{true}, stopFails{false}, stopErrorsAfterRemoval{false}, broker{true};
    bool baselineFails{false}, signatureFails{false}, capabilityFails{false}, consentLost{false},
        captureFails{false}, registered{false};
    NSString* baseline{@"not-determined"};
    NSString* currentDefault{@"physical-out"};
    bool statusFailsAfterBootstrap{false}, bootstrapFails{false};
    NSDictionary* statusAfterBootstrap{nil};
    int defaultsRestored{}, statusQueries{};
    int stops{}, bootstraps{}, activations{}, permissionQueries{}, capabilityQueries{};
    bool applications;
    MaintenanceFixture(bool appCapture = false, bool fresh = false) : applications(appCapture) {
        fs::create_directories(payload);
        fs::create_directories(support);
        fs::create_directories(installedDriver);
        fs::create_directories(root / "LaunchDaemons");
        fs::create_directories(job.parent_path());
        fs::create_directories(root / "Users");
        for (const auto* name :
             {"loopz-routing-broker", "loopz-config", "loopz-routing-install-check",
              "routing-service.json", LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON}) {
            put(payload / name, "new-component");
            put(name == std::string(LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON)
                    ? root / "LaunchDaemons" / name
                    : support / name,
                "old-component");
        }
        fs::create_directories(payload / "LoopZAudio.driver");
        put(payload / "LoopZAudio.driver/binary", "new-driver");
        put(installedDriver / "binary", "old-driver");
        fs::create_directories(payload / "LoopZ Engine.app/Contents/MacOS");
        put(payload / "LoopZ Engine.app/Contents/MacOS/LoopZ Engine", "new-engine");
        chmod((payload / "LoopZ Engine.app/Contents/MacOS/LoopZ Engine").c_str(), 0755);
        if (!fresh) {
            fs::create_directories(legacy / "Contents/MacOS");
            put(legacy / "Contents/MacOS/LoopZ Engine", "old-engine");
            chmod((legacy / "Contents/MacOS/LoopZ Engine").c_str(), 0755);
        } else
            loaded = false;
        loopz::RouteDocument document;
        loopz::VirtualDeviceDefinition device;
        device.id = "fixture";
        device.name = "Fixture";
        if (applications) {
            loopz::SourceRouting source;
            source.id = "app";
            device.routing.sources.push_back(source);
            device.bindings.push_back({"app", loopz::SourceKind::Application, "fixture.app"});
        }
        document.devices.push_back(device);
        put(routes, encodeRouteDocumentJSON(document));
        if (!fresh)
            writePlist(job, definition(legacy));
        adapters.root = root;
        adapters.identitySources.accounts = [&] {
            std::vector<IdentityMaintenanceAccount> users;
            if (fs::is_directory(root / "Users"))
                for (const auto& entry : fs::directory_iterator(root / "Users"))
                    if (fs::symlink_status(entry.path()).type() == fs::file_type::directory)
                        users.push_back({adapters.accountName == entry.path().filename().string()
                                             ? getuid()
                                             : getuid() + 1,
                                         entry.path().filename().string(), entry.path()});
            return users;
        };
        adapters.identitySources.processes = [] {
            return std::vector<pid_t>{};
        };
        adapters.identitySources.processOwner = [](pid_t) -> std::optional<uid_t> {
            return std::nullopt;
        };
        adapters.identitySources.account =
            [&](uid_t uid) -> std::optional<IdentityMaintenanceAccount> {
            for (const auto& user : adapters.identitySources.accounts())
                if (user.uid == uid)
                    return user;
            return std::nullopt;
        };
        adapters.identitySources.processCandidate = [](pid_t) {
            return true;
        };
        adapters.identitySources.legacyProcess = [](pid_t) {
            return false;
        };
        adapters.verify = [&](const fs::path& path, NSString* identifier) {
            if ([identifier isEqual:@(engineBundleIdentifier)] &&
                ((baselineFails && path == legacy) || (signatureFails && path != legacy)))
                throw std::runtime_error("fixture signature/requirement failure");
        };
        adapters.command = [&](const auto& args, bool) {
            return execute(args);
        };
        adapters.catalog = [&] {
            return @{
                @"routingBlockingRoutes" : @[],
                @"loopzBlockingRoutes" : @[],
                @"routingDevices" : @[],
                @"defaultInput" : @"physical-in",
                @"defaultOutput" : currentDefault,
                @"defaultSystemOutput" : currentDefault,
                @"routingPlugIn" : @{@"registered" : @(registered)}
            };
        };
        adapters.restoreDefaults = [&](NSDictionary* before) {
            ++defaultsRestored;
            currentDefault = before[@"defaultOutput"];
        };
        adapters.validateGraph = [] {};
        adapters.activate = [&] {
            ++activations;
        };
    }
    NSDictionary* definition(const fs::path& bundle) const {
        return @{
            @"Label" : @(engineJobLabel),
            @"ProgramArguments" : @[
                @((bundle / "Contents/MacOS/LoopZ Engine").c_str()), @"--routing-document",
                @(routes.c_str()), @"--editor-service", @"true", @"--block-frames", @"64"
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
    }
    bool newJob() const {
        return [readPlist(job)[@"ProgramArguments"][0]
            isEqual:@((preferred / "Contents/MacOS/LoopZ Engine").c_str())];
    }
    SessionCommandResult execute(const std::vector<std::string>& args) {
        assert(!args.empty());
        if (args.back() == "--runtime-capabilities") {
            ++capabilityQueries;
            return {0, capabilityFails ? "{}" : "{\"backgroundSession\":1}"};
        }
        if (args.back() == "--permission-status") {
            ++permissionQueries;
            if (baselineFails && fs::path(args[0]).string().find(legacy.string()) == 0)
                throw std::runtime_error("fixture crashing baseline query");
            return {
                0, json(@{
                    @"microphone" : consentLost &&
                            fs::path(args[0]).string().find(preferred.string()) == 0
                        ? @"not-determined"
                        : baseline
                })
            };
        }
        if (args.back() == "--routing-status") {
            ++statusQueries;
            if (statusFailsAfterBootstrap && bootstraps)
                return {1, "routing status unavailable"};
            if (statusAfterBootstrap && bootstraps)
                return {0, json(statusAfterBootstrap)};
            NSData* bytes = [NSData dataWithContentsOfFile:@(routes.c_str())];
            NSDictionary* document = [NSJSONSerialization JSONObjectWithData:bytes
                                                                     options:0
                                                                       error:nil];
            return {
                0, json(@{
                    @"document" : document,
                    @"runtime" : @{
                        @"started" : @YES,
                        @"restored" : @(!(captureFails && newJob()) && !(consentLost && newJob())),
                        @"optionalTiming" : NSNull.null,
                        @"hardware" : @{
                            @"routingBufferFrames" : @128,
                            @"bufferPreferences" : @[
                                @{@"uid" : @"physical-in",
                                  @"frames" : @512}
                            ]
                        },
                        @"permissions" : @{
                            @"microphone" : consentLost && newJob() ? @"not-determined" : baseline,
                            @"applicationCapture" : captureFails && newJob() ? @"unverified"
                                                                             : @"authorized"
                        },
                        @"sources" : applications ? @[ @{
                            @"kind" : @"application",
                            @"demanded" : @YES,
                            @"connected" : @(!(captureFails && newJob())),
                            @"complete" : @(!(captureFails && newJob())),
                            @"error" : captureFails && newJob()
                                ? @"capture permission not-determined"
                                : @""
                        } ]
                                                  : @[]
                    }
                })
            };
        }
        assert(args[0] == "/bin/launchctl");
        const bool session = args.size() > 2 && args[2].find("gui/") == 0;
        if (args[1] == "print") {
            if (!(session ? loaded : broker))
                return {113, "Could not find service"};
            if (!session) // launchd prints the plist path a daemon was loaded from.
                return {
                    0,
                    "path = " +
                        (root / "LaunchDaemons" / LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON).string() +
                        "\nbroker\n"};
            NSDictionary* stored = readPlist(job);
            NSArray* arguments = stored[@"ProgramArguments"];
            std::string output = "path = " + job.string() +
                                 "\nprogram = " + [arguments[0] UTF8String] + "\narguments = {\n";
            for (NSString* argument in arguments)
                output += std::string(argument.UTF8String) + "\n";
            return {0, output + "}\n"};
        }
        if (args[1] == "bootout") {
            if (session) {
                ++stops;
                if (!stopFails)
                    loaded = false;
                if (stopErrorsAfterRemoval)
                    return {1, "bootout failed after removal"};
            } else
                broker = false;
            return {0, ""};
        }
        assert(args[1] == "bootstrap");
        if (session) {
            if (bootstrapFails)
                return {1, "bootstrap unavailable"};
            loaded = true;
            ++bootstraps;
        } else
            broker = true;
        return {0, ""};
    }
    NSDictionary* run(bool activate = false) {
        ++maintenanceInvocations;
        return maintainAudioComponents(app, activate, getuid(), adapters);
    }
};

struct IdentityMaintenanceFixture : MaintenanceFixture {
    NSMutableDictionary* jobs = [NSMutableDictionary dictionary];
    IdentityFixtureDefaults* defaults = [IdentityFixtureDefaults new];
    int legacyLogin{1}, targetLogin{0}, registrationResult{1};
    bool foreignArguments{false};
    bool applicationConsent{true}, microphoneConsent{true}, failLegacyBootstrap{false};
    bool emulateVirtualReload{false};
    // False when the Core Audio UID generation switch keeps the legacy UIDs: the new driver then
    // publishes the very UIDs the legacy driver did, so no default is lost across a reload.
    static constexpr bool deviceUidsDiffer =
        std::string_view(LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX) !=
        std::string_view(LOOPZ_ID_LEGACY_DEVICE_PREFIX);
    std::string activeDriver{"old-driver"};
    int registrations{0};
    IdentityAccountOperations account;
    fs::path oldDaemon = root / "LaunchDaemons/" LOOPZ_ID_LEGACY_ROUTING_PLIST;
    std::vector<std::string> phases;
    IdentityMaintenanceFixture(bool capture = false)
        : MaintenanceFixture(capture),
          account{defaults, job.parent_path().parent_path() / "identity-defaults-rollback.plist",
                  [&](bool old) {
                      return old ? legacyLogin : targetLogin;
                  },
                  [&](bool old, bool enable) {
                      if (!old && enable)
                          ++registrations;
                      (old ? legacyLogin : targetLogin) = enable ? registrationResult : 0;
                  }} {
        adapters.migrateIdentity = true;
        adapters.identityConsent = [&] {
            return @{
                @"microphone" : microphoneConsent ? @"authorized" : @"denied",
                @"applicationCapture" : applicationConsent ? @"authorized" : @"not-determined"
            };
        };
        baseline = @"authorized";
        fs::remove(root / "LaunchDaemons/" LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON);
        NSMutableDictionary* old = [definition(legacy) mutableCopy];
        old[@"Label"] = @LOOPZ_ID_LEGACY_SESSION_JOB_LABEL;
        old[@"MachServices"] = @{@LOOPZ_ID_LEGACY_EDITOR_CONTROL : @YES};
        writePlist(job, old);
        if (!capture) {
            auto document = decodeRouteDocumentJSON(get(routes));
            loopz::SourceRouting source;
            source.id = "input";
            document.devices[0].routing.sources.push_back(source);
            document.devices[0].bindings.push_back(
                {"input", loopz::SourceKind::InputDevice, "com.lexasoft.loopz.device.old"});
            put(routes, encodeRouteDocumentJSON(document));
            fs::copy_file(routes, routes.string() + ".backup");
            chmod(routes.c_str(), 0600);
            chmod((routes.string() + ".backup").c_str(), 0600);
        }
        addJob(std::string("gui/") + std::to_string(getuid()) +
                   "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL,
               job, old);
        writePlist(oldDaemon, daemonDefinition(true));
        addJob("system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL, oldDaemon, daemonDefinition(true));
        writePlist(payload / LOOPZ_ID_LAUNCHD_PLISTS_ROUTING_DAEMON, daemonDefinition(false));
        [defaults setPersistentDomain:@{
            @"savedMix" : @{@"defaultOutput" : @"com.lexasoft.loopz.device.fixture"},
            @"AutomaticReleaseChecks" : @NO,
            @"loginChoice" : @YES
        }
                              forName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE];
        adapters.identityAccount = [&](NSString* action) {
            auto operations = account;
            operations.preferencesOnly = [action hasSuffix:@"-defaults"];
            return identityAccountAction(action, operations);
        };
        adapters.command = [&](const auto& args, bool) {
            return executeIdentity(args);
        };
        adapters.activate = [&] {
            assert(jobs[@"system/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON] ||
                   fs::exists(support / "identity-rollback-reload.plist"));
            ++activations;
            activeDriver = get(installedDriver / "binary");
            if (emulateVirtualReload)
                currentDefault = activeDriver == "new-driver"
                                     ? @LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX "fixture"
                                     : @"com.lexasoft.loopz.device.fixture";
        };
        adapters.restoreDefaults = [&](NSDictionary* before) {
            if (emulateVirtualReload && activeDriver == "new-driver" && deviceUidsDiffer &&
                [before[@"defaultOutput"] hasPrefix:@"com.lexasoft.loopz.device."])
                throw std::runtime_error("legacy UID unavailable until explicit reload");
            ++defaultsRestored;
            currentDefault = before[@"defaultOutput"];
        };
        adapters.checkpoint = [&](const char* phase) {
            phases.emplace_back(phase);
        };
    }
    NSDictionary* daemonDefinition(bool old) {
        return @{
            @"AssociatedBundleIdentifiers" :
                @[ old ? @LOOPZ_ID_LEGACY_EDITOR : @LOOPZ_ID_TARGET_BUNDLES_EDITOR ],
            @"Label" : old ? @LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL
                           : @LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON,
            @"ProgramArguments" : @[
                @((support / "loopz-routing-broker").c_str()), @"--engine-requirement",
                old ? @LOOPZ_ID_P1_ENGINE_REQUIREMENT
                    : @"anchor apple generic and " LOOPZ_ID_PIN_BUNDLES_ENGINE
                       " and certificate leaf[subject.OU] = \"" LOOPZ_ID_TEAM_ID
                       "\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            ],
            @"MachServices" : @{
                (old ? @LOOPZ_ID_LEGACY_ROUTING_BRIDGE
                     : @LOOPZ_ID_TARGET_MACH_SERVICES_ROUTING_AUDIO_SERVER_PLUGIN) : @YES
            },
            @"KeepAlive" : @YES,
            @"RunAtLoad" : @YES,
            @"ProcessType" : @"Background",
            @"ThrottleInterval" : @3
        };
    }
    void addJob(const std::string& label, const fs::path& path, NSDictionary* definition) {
        jobs[@(label.c_str())] = @{@"path" : @(path.c_str()), @"definition" : definition};
    }
    void addLegacyBridge() {
        const auto path = root / "LaunchDaemons/" LOOPZ_ID_LEGACY_BRIDGE_PLIST;
        NSDictionary* definition = @{
            @"Label" : @LOOPZ_ID_LEGACY_BRIDGE,
            @"ProgramArguments" : @[
                @((support / "loopz-broker").c_str()), @"--engine-requirement",
                @"identifier \"" LOOPZ_ID_LEGACY_ENGINE
                 "\" and cdhash H\"0000000000000000000000000000000000000000\"",
                @"--control-requirement",
                @"identifier \"" LOOPZ_ID_LEGACY_INSTALL_CHECK
                 "\" and cdhash H\"0000000000000000000000000000000000000000\""
            ],
            @"MachServices" : @{@LOOPZ_ID_LEGACY_BRIDGE : @YES},
            @"KeepAlive" : @YES,
            @"RunAtLoad" : @YES,
            @"ProcessType" : @"Background",
            @"ThrottleInterval" : @3
        };
        writePlist(path, definition);
        put(support / "loopz-broker", "signed-legacy-bridge");
        addJob("system/" LOOPZ_ID_LEGACY_BRIDGE, path, definition);
    }
    SessionCommandResult executeIdentity(const std::vector<std::string>& args) {
        if (args[0] != "/bin/launchctl")
            return MaintenanceFixture::execute(args);
        const bool userJob = args[2].find("gui/") == 0;
        NSString* label = @(args[2].c_str());
        if (args[1] == "print") {
            NSDictionary* item = jobs[label];
            if (!item)
                return {113, "Could not find service"};
            NSArray* arguments = item[@"definition"][@"ProgramArguments"];
            std::string out = "path = " + std::string([item[@"path"] UTF8String]) +
                              "\nprogram = " + [arguments[0] UTF8String] + "\narguments = {\n";
            for (NSString* arg in arguments)
                out += std::string(arg.UTF8String) + "\n";
            return {0, out + (foreignArguments ? "--foreign\n" : "") + "}\n"};
        }
        if (args[1] == "bootout") {
            [jobs removeObjectForKey:label];
            if (userJob) {
                loaded = false;
                ++stops;
            }
            return {0, ""};
        }
        assert(args[1] == "bootstrap");
        if (failLegacyBootstrap && args[3] == oldDaemon.string())
            return {1, "fixture legacy bootstrap failure"};
        NSDictionary* definition = readPlist(args[3]);
        assert(definition);
        addJob(args[2] + "/" + [definition[@"Label"] UTF8String], args[3], definition);
        if (userJob) {
            loaded = true;
            ++bootstraps;
        }
        return {0, ""};
    }
    fs::path addOtherAccount(const std::string& name = "other", bool live = true) {
        const auto path =
            root / "Users" / name / "Library/Application Support/LoopZ/Session/engine.plist";
        fs::create_directories(path.parent_path());
        NSMutableDictionary* definition = [readPlist(job) mutableCopy];
        definition[@"Label"] = @LOOPZ_ID_LEGACY_SESSION_JOB_LABEL;
        definition[@"MachServices"] = @{@LOOPZ_ID_LEGACY_EDITOR_CONTROL : @YES};
        NSMutableArray* arguments = [definition[@"ProgramArguments"] mutableCopy];
        arguments[0] = @((legacy / "Contents/MacOS/LoopZ Engine").c_str());
        arguments[2] = @((path.parent_path().parent_path() / "routes.json").c_str());
        definition[@"ProgramArguments"] = arguments;
        writePlist(path, definition);
        if (live)
            addJob("gui/" + std::to_string(getuid() + 1) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL,
                   path, readPlist(path));
        return path;
    }
    void assertLegacy() {
        assert([readPlist(job)[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL]);
        assert(jobs[@("system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL)]);
        assert(jobs[@(
            (std::string("gui/") + std::to_string(getuid()) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                .c_str())]);
        assert(fs::exists(legacy) && get(installedDriver / "binary") == "old-driver");
        assert([defaults
            persistentDomainForName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE][@"loginChoice"]);
        assert(legacyLogin == 1);
    }
};

NSDictionary* migrationRequest(NSString* action = @"migrate", NSDictionary* waived = @{}) {
    return @{
        @"version" : @1,
        @"action" : action,
        @"loginChoice" : @"off",
        @"loginObserved" : @"requires-approval",
        @"consent" : @{@"microphone" : @"authorized", @"application-capture" : @"authorized"},
        @"consentWaived" : waived
    };
}
void identityRequestRegressions() {
    // Exercise the actual transport decoder, not just Foundation fixtures.
    for (int invalid = 0; invalid <= 6; ++invalid) {
        auto message = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_uint64(message, "version", 1);
        xpc_dictionary_set_string(message, "action", "migrate");
        xpc_dictionary_set_string(message, "loginChoice", "on");
        auto consent = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_string(consent, "microphone", "authorized");
        xpc_dictionary_set_value(message, "consent", consent);
        if (invalid == 1)
            xpc_dictionary_set_bool(message, "version", true);
        if (invalid == 2)
            xpc_dictionary_set_int64(consent, "microphone", 1);
        if (invalid == 3)
            xpc_dictionary_set_string(consent, "camera", "authorized");
        if (invalid == 4)
            xpc_dictionary_set_bool(message, "extra", true);
        if (invalid == 5)
            xpc_dictionary_set_bool(message, "\xff", true);
        if (invalid == 6)
            xpc_dictionary_set_bool(consent, "\xff", true);
        assert((validateAudioMaintenanceRequest(audioMaintenanceRequestFromXPC(message)) != nil) ==
               (invalid != 0));
    }
    assert(!validateAudioMaintenanceRequest(migrationRequest()));
    for (NSString* action in
         @[ @"repair", @"install", @"update", @"activate", @"status", @"identity-status" ])
        assert(!validateAudioMaintenanceRequest(@{@"version" : @1, @"action" : action}));
    for (NSDictionary* invalid in @[
             @{@"extra" : @YES},
             @{@"version" : @YES},
             @{@"version" : @2}, @{@"action" : @"finish"},
             @{@"loginChoice" : @YES}, @{@"loginChoice" : @"auto"}, @{@"loginChoice" : NSNull.null},
             @{@"loginObserved" : @"unknown"},
             @{@"allowActivation" : @1},
             @{@"consent" : @[]},
             @{@"consent" : @{@"camera" : @"authorized"}},
             @{@"consent" : @{@"microphone" : @YES}},
             @{@"consent" : @{@"microphone" : @"granted"}},
             @{@"consentWaived" : @YES},
             @{@"consentWaived" : @{@"microphone" : @1}},
             @{@"consentWaived" : @{@"camera" : @YES}}
         ]) {
        NSMutableDictionary* request = [migrationRequest() mutableCopy];
        [request addEntriesFromDictionary:invalid];
        NSDictionary* result = validateAudioMaintenanceRequest(request);
        assert([result[@"code"] isEqual:@"invalid-maintenance-request"] &&
               [result[@"detail"] length]);
    }
    for (NSString* value in @[
             @"authorized", @"denied", @"not-determined", @"restricted", @"unverified", @"timed-out"
         ]) {
        NSMutableDictionary* request = [migrationRequest() mutableCopy];
        request[@"consent"] = @{@"microphone" : value};
        assert(!validateAudioMaintenanceRequest(request));
    }
    assert(validateAudioMaintenanceRequest(
        @{@"version" : @1,
          @"action" : @"identity-account-finish"}));
    assert(validateAudioMaintenanceRequest(
        @{@"version" : @1,
          @"action" : @"status",
          @"consent" : @{}}));
    if (!targetIdentityBuild)
        return;
    // W10: simply asking for activation cannot poison the marker consumed by 0.2.3.
    {
        IdentityMaintenanceFixture f;
        f.adapters.request = migrationRequest();
        auto result = f.run();
        assert([result[@"code"] isEqual:@"activation-required"]);
        assert(!fs::exists(f.support / "activation-required.plist"));
        assert(f.stops == 0 && f.activations == 0 && f.permissionQueries == 0);
    }
    // Missing evidence, denial, timeout and a waiver for the wrong kind fail before mutation.
    for (NSString* kind in @[ @"microphone", @"application-capture" ])
        for (NSString* evidence in @[
                 @"denied", @"unverified", @"timed-out", @"not-determined", @"restricted",
                 @"missing"
             ])
            for (bool waiver : {false, true}) {
                const bool application = [kind isEqual:@"application-capture"];
                IdentityMaintenanceFixture f(application);
                NSMutableDictionary* request = [migrationRequest() mutableCopy];
                NSMutableDictionary* evidenceByKind =
                    [@{@"microphone" : @"authorized", @"application-capture" : @"authorized"}
                        mutableCopy];
                if ([evidence isEqual:@"missing"])
                    [evidenceByKind removeObjectForKey:kind];
                else
                    evidenceByKind[kind] = evidence;
                request[@"consent"] = evidenceByKind;
                request[@"consentWaived"] =
                    waiver
                        ? @{kind : @YES}
                        : @{application ? @"microphone" : @"application-capture" : @YES};
                f.adapters.request = request;
                f.consentLost = !application;
                f.captureFails = application;
                auto result = f.run(true);
                if (waiver) {
                    if (![result[@"identityMigrated"] isEqual:@YES])
                        std::fprintf(stderr, "waiver fixture kind=%s evidence=%s result=%s\n",
                                     kind.UTF8String, evidence.UTF8String, json(result).c_str());
                    assert([result[@"identityMigrated"] isEqual:@YES]);
                    assert([result[@"consentWaived"][kind] isEqual:@YES]);
                    assert([result[@"consentWaived"] count] == 1);
                } else {
                    assert([result[@"code"] isEqual:@"consent-reprompt-expected"]);
                    assert(f.stops == 0 && f.activations == 0);
                }
                assert(f.permissionQueries ==
                       0); // W3: never query helper-attributed microphone state.
            }
    // The editor request cannot substitute for evidence from the running target.
    for (bool application : {false, true}) {
        IdentityMaintenanceFixture f(application);
        f.adapters.request = migrationRequest();
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started") {
                f.consentLost = !application;
                f.captureFails = application;
            }
        };
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"consent-reprompt-expected"]);
        assert([result[@"rollbackCompleted"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
        assert(f.permissionQueries == 0);
    }
    // A grant lost after restore still cannot pass the final pre-retirement check.
    {
        IdentityMaintenanceFixture f;
        f.adapters.request = migrationRequest();
        bool targetStarted = false;
        int queries = 0;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started")
                targetStarted = true;
        };
        f.adapters.command = [&](const auto& args, bool) {
            auto result = f.executeIdentity(args);
            if (targetStarted && args.back() == "--routing-status" && ++queries == 2) {
                NSMutableDictionary* state = [NSJSONSerialization
                    JSONObjectWithData:[@(result.output.c_str())
                                           dataUsingEncoding:NSUTF8StringEncoding]
                               options:NSJSONReadingMutableContainers
                                 error:nil];
                state[@"runtime"][@"permissions"][@"microphone"] = @"denied";
                result.output = json(state);
            }
            return result;
        };
        assert([f.run(true)[@"code"] isEqual:@"consent-reprompt-expected"]);
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
    }
    // A restored graph is not an application-capture permission receipt. WP5
    // must provide the explicit runtime field; omission fails closed.
    {
        IdentityMaintenanceFixture f(true);
        f.adapters.request = migrationRequest();
        bool targetStarted = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started")
                targetStarted = true;
        };
        f.adapters.command = [&](const auto& args, bool) {
            auto result = f.executeIdentity(args);
            if (targetStarted && args.back() == "--routing-status") {
                NSMutableDictionary* state = [[NSJSONSerialization
                    JSONObjectWithData:[@(result.output.c_str())
                                           dataUsingEncoding:NSUTF8StringEncoding]
                               options:NSJSONReadingMutableContainers
                                 error:nil] mutableCopy];
                [state[@"runtime"][@"permissions"] removeObjectForKey:@"applicationCapture"];
                result.output = json(state);
            }
            return result;
        };
        assert([f.run(true)[@"code"] isEqual:@"consent-reprompt-expected"]);
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
    }
    for (NSString* choice in @[ @"on", @"off" ]) {
        IdentityMaintenanceFixture f;
        NSMutableDictionary* request = [migrationRequest() mutableCopy];
        request[@"loginChoice"] = choice;
        request[@"allowActivation"] = @YES;
        f.adapters.request = request;
        auto result = f.run();
        assert([result[@"identityMigrated"] isEqual:@YES] &&
               [result[@"loginChoice"] isEqual:choice]);
        assert(f.activations == 1);
    }
    // Approval belongs to the editor's Login Item; helper defaults-only work proceeds.
    {
        IdentityMaintenanceFixture f;
        f.registrationResult = 2;
        f.adapters.request = migrationRequest();
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.registrations == 0 && f.legacyLogin == 1 && f.targetLogin == 0);
        assert([readPlist(f.support / "identity-account-receipts/home.plist")[@"loginChoice"]
            isEqual:@"off"]);
    }
    std::puts("identity request and target-session consent regressions passed");
}
// Move the private fixture's console account to a dormant home. No real account,
// launchd service, preferences or privacy database is involved.
void selectDormantAccount(IdentityMaintenanceFixture& f, bool job = true) {
    const auto dormantJob = f.addOtherAccount("dormant", false);
    const auto dormantRoutes = dormantJob.parent_path().parent_path() / "routes.json";
    put(dormantRoutes, get(f.routes));
    fs::copy_file(dormantRoutes, dormantRoutes.string() + ".backup");
    assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
    [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                  "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION)
                                     .c_str())];
    f.loaded = false;
    f.adapters.accountName = "dormant";
    f.job = dormantJob;
    f.routes = dormantRoutes;
    f.account.snapshot =
        dormantJob.parent_path().parent_path() / "identity-defaults-rollback.plist";
    if (!job)
        fs::remove_all(dormantJob.parent_path());
    f.adapters.request = migrationRequest(
        @"identity-account-finish", job ? @{}
                                        : @{@"microphone" : @YES});
    [f.defaults
        removePersistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
    [f.defaults setPersistentDomain:@{@"dormantOnly" : @"kept"}
                            forName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE];
    f.phases.clear();
}
void identityNoSessionConsentPreflightRegressions() {
    if (!targetIdentityBuild)
        return;
    for (bool application : {false, true})
        for (bool accountFinish : {false, true}) {
            IdentityMaintenanceFixture f(application);
            if (accountFinish)
                selectDormantAccount(f, false);
            else {
                [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                              "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                                                 .c_str())];
                f.loaded = false;
                fs::remove_all(f.job.parent_path());
            }
            f.adapters.request =
                migrationRequest(accountFinish ? @"identity-account-finish" : @"migrate");
            const auto driver = get(f.installedDriver / "binary");
            const auto broker = get(f.support / "loopz-routing-broker");
            const auto routes = get(f.routes), backup = get(f.routes.string() + ".backup");
            const int activations = f.activations, stops = f.stops, bootstraps = f.bootstraps;
            auto result = f.run(true);
            assert([result[@"code"] isEqual:@"consent-reprompt-expected"]);
            assert([result[@"preMigrationConsentRequired"] isEqual:@YES]);
            assert([result[@"consentWaiverRequired"] isEqual:@YES]);
            assert([result[@"requiredConsentWaivers"]
                isEqual:@[ application ? @"application-capture" : @"microphone" ]]);
            assert(f.activations == activations && f.stops == stops && f.bootstraps == bootstraps);
            assert(f.phases.empty());
            assert(get(f.installedDriver / "binary") == driver &&
                   get(f.support / "loopz-routing-broker") == broker);
            assert(get(f.routes) == routes && get(f.routes.string() + ".backup") == backup);
            assert(!fs::exists(f.support / "activation-required.plist"));
            assert(!fs::exists(f.support / "identity-rollback-reload.plist"));
            assert(!fs::exists(f.support / "identity-migration/context.plist"));
            assert(!fs::exists(f.support / "identity-account-data/dormant/maintenance.plist"));
            if (!accountFinish)
                assert(!fs::exists(f.support / "identity-machine-receipt.plist") &&
                       fs::exists(f.legacy));
            else
                assert(!fs::exists(f.support / "identity-account-receipts/dormant.plist"));
            // A waiver for the other kind cannot bypass this preflight.
            f.adapters.request = migrationRequest(
                accountFinish ? @"identity-account-finish" : @"migrate",
                @{application ? @"microphone" : @"application-capture" : @YES});
            assert(
                [f.run(true)[@"requiredConsentWaivers"] isEqual:result[@"requiredConsentWaivers"]]);
            f.adapters.request = migrationRequest(
                accountFinish ? @"identity-account-finish" : @"migrate",
                @{application ? @"application-capture" : @"microphone" : @YES});
            auto waived = f.run(true);
            assert([waived[accountFinish ? @"accountDataMigrated" : @"identityMigrated"]
                isEqual:@YES]);
        }
    std::puts("no-session consent preflight regressions passed");
}
void identityAccountFinishRegressions() {
    if (!targetIdentityBuild)
        return;
    std::vector<std::string> phases;
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        const auto shared = get(f.support / "identity-machine-receipt.plist");
        const int activations = f.activations;
        auto result = f.run();
        assert([result[@"accountDataMigrated"] isEqual:@YES]);
        assert([readPlist(f.job)[@"Label"] isEqual:@LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION]);
        assert(f.activations == activations &&
               get(f.support / "identity-machine-receipt.plist") == shared);
        assert([readPlist(f.support / "identity-account-receipts/dormant.plist")[@"uid"]
            isEqual:@(getuid())]);
        phases = f.phases;
        assert([f.run()[@"accountDataMigrated"] isEqual:@YES]);
    }
    for (const auto& interrupted : phases) {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        const auto otherHome = f.root / "home/Library/Application Support/LoopZ/routes.json";
        const auto untouched = get(otherHome),
                   shared = get(f.support / "identity-machine-receipt.plist");
        bool hit = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (interrupted == phase) {
                hit = true;
                throw AudioMaintenanceInterruption();
            }
        };
        try {
            f.run();
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(hit);
        f.adapters.checkpoint = {};
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION)
                                         .c_str())];
        f.loaded = false; // Session gone across helper interruption/reboot.
        assert([f.run()[@"accountDataMigrated"] isEqual:@YES]);
        if (interrupted != "identity-data-finished")
            assert(f.loaded);
        assert(get(otherHome) == untouched &&
               get(f.support / "identity-machine-receipt.plist") == shared);
        assert(!fs::exists(f.support / "identity-account-data/dormant/context.plist"));
    }
    // Data-only and defaults-only accounts finish without a shared transaction or audio reload.
    for (bool graph : {false, true}) {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f, false);
        if (!graph) {
            fs::remove(f.routes);
            fs::remove(f.routes.string() + ".backup");
        }
        const int activations = f.activations;
        assert([f.run()[@"accountDataMigrated"] isEqual:@YES]);
        assert(f.activations == activations);
    }
    for (const auto* type : {"hard-link", "symlink", "fifo", "directory"}) {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        const auto victim = f.root / "victim";
        put(victim, get(f.routes));
        bool hit = false, ownershipAttempted = false;
        f.adapters.identityOwnershipChange = [&] {
            ownershipAttempted = true;
        };
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) != "identity-data-before-ownership")
                return;
            hit = true;
            fs::remove(f.routes);
            if (std::string_view(type) == "hard-link")
                fs::create_hard_link(victim, f.routes);
            else if (std::string_view(type) == "symlink")
                fs::create_symlink(victim, f.routes);
            else if (std::string_view(type) == "directory")
                fs::create_directory(f.routes);
            else
                assert(!mkfifo(f.routes.c_str(), 0600));
        };
        bool refused = false;
        try {
            f.run();
        } catch (const std::exception& e) {
            refused =
                std::string(e.what()).find("ownership could not be preserved") != std::string::npos;
        }
        assert(hit && refused);
        assert(!ownershipAttempted);
        assert(!fs::exists(f.support / "identity-account-receipts/dormant.plist"));
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-data-user-started")
                f.foreignArguments = true;
        };
        rejects([&] {
            f.run();
        });
        assert(!fs::exists(f.support / "identity-account-receipts/dormant.plist"));
    }
    for (bool waiver : {false, true}) {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        f.adapters.request =
            migrationRequest(@"identity-account-finish", waiver
                                                             ? @{@"microphone" : @YES}
                                                             : @{});
        f.consentLost = true;
        auto result = f.run();
        if (waiver)
            assert([result[@"accountDataMigrated"] isEqual:@YES]);
        else {
            assert([result[@"code"] isEqual:@"consent-reprompt-expected"]);
            assert([readPlist(f.job)[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL]);
            assert(!fs::exists(f.support / "identity-account-receipts/dormant.plist"));
        }
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-data-committed-before-observed")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run();
        } catch (const AudioMaintenanceInterruption&) {
        }
        bool observed = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-data-commit-observed") {
                observed = true;
                assert([readPlist(f.support /
                                  "identity-account-data/dormant/context.plist")[@"committed"]
                    isEqual:@YES]);
                throw AudioMaintenanceInterruption();
            }
        };
        try {
            f.run();
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(observed);
        f.adapters.checkpoint = {};
        assert([f.run()[@"accountDataMigrated"] isEqual:@YES]);
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-data-snapshot")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run();
        } catch (const AudioMaintenanceInterruption&) {
        }
        f.adapters.checkpoint = {};
        fs::remove_all(f.job.parent_path());
        bool refusedMissingDirectory = false;
        try {
            f.run();
        } catch (const std::exception& e) {
            refusedMissingDirectory =
                std::string(e.what()).find("account session directory is unavailable") !=
                std::string::npos;
        }
        assert(refusedMissingDirectory);
        assert(!fs::exists(f.support / "identity-account-receipts/dormant.plist"));
    }
    // P3 journals lack request/state/job fields. Reconstruct required consent
    // after file recovery; an old committed flag never substitutes for a grant.
    for (bool committed : {false, true})
        for (NSString* interrupted :
             @[ @"none", @"identity-data-request-upgraded", @"identity-data-state-upgraded" ]) {
            IdentityMaintenanceFixture f;
            selectDormantAccount(f, false);
            const auto directory = f.support / "identity-account-data/dormant";
            fs::create_directories(directory);
            chmod(directory.parent_path().c_str(), 0700);
            chmod(directory.c_str(), 0700);
            writePlist(
                directory / "context.plist", @{
                    @"uid" : @(getuid()),
                    @"home" : @((f.root / "Users/dormant").c_str()),
                    @"routes" : @YES,
                    @"backup" : @YES,
                    @"committed" : @(committed)
                });
            const bool interrupt = ![interrupted isEqual:@"none"];
            f.adapters.request =
                migrationRequest(@"identity-account-finish", interrupt
                                                                 ? @{@"microphone" : @YES}
                                                                 : @{});
            bool hit = false;
            f.adapters.checkpoint = [&](const char* phase) {
                if (interrupted.UTF8String == std::string_view(phase)) {
                    hit = true;
                    throw AudioMaintenanceInterruption();
                }
            };
            if (interrupt) {
                try {
                    f.run();
                } catch (const AudioMaintenanceInterruption&) {
                }
                assert(hit);
            } else {
                assert([f.run()[@"code"] isEqual:@"consent-reprompt-expected"]);
                assert(!fs::exists(f.support / "identity-account-receipts/dormant.plist"));
            }
            f.adapters.checkpoint = {};
            f.adapters.request = migrationRequest(
                @"identity-account-finish",
                @{@"microphone" : @YES});
            assert([f.run()[@"accountDataMigrated"] isEqual:@YES]);
            assert(!fs::exists(directory / "context.plist"));
        }
    for (const auto* interrupted :
         {"identity-data-committed-before-observed", "identity-data-committed-session-started",
          "identity-data-defaults-committed"}) {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == interrupted)
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run();
        } catch (const AudioMaintenanceInterruption&) {
        }
        f.adapters.checkpoint = {};
        NSMutableDictionary* request = [migrationRequest(@"identity-account-finish") mutableCopy];
        request[@"loginChoice"] = @"on";
        f.adapters.request = request;
        auto result = f.run();
        assert([result[@"accountDataMigrated"] isEqual:@YES] &&
               [result[@"loginChoice"] isEqual:@"on"]);
        assert([readPlist(f.support / "identity-account-receipts/dormant.plist")[@"loginChoice"]
            isEqual:@"on"]);
    }
    std::printf(
        "identity account finish: %zu interruption checkpoints and hostile publications passed\n",
        phases.size());
}

void identityLocationRollbackRegressions() {
    if (!targetIdentityBuild)
        return;
    const auto exercise = [](const std::string& interruption, const std::string& recoveryCrash,
                             int failure = 0) {
        IdentityMaintenanceFixture f;
        const uid_t systemOwner = getuid() + 10000;
        f.adapters.installedRootOwner = systemOwner;
        f.adapters.installedEntryOwner = [&, systemOwner](const auto& path, uid_t) -> uid_t {
            return path == f.job ? getuid() : systemOwner;
        };
        const auto originalJobBytes = get(f.job);
        const auto source = f.root / "legacy-payload";
        fs::create_directory(source);
        std::vector<AudioInstallEntry> plan;
        for (const auto* name : {"loopz-routing-broker", "loopz-config",
                                 "loopz-routing-install-check", "routing-service.json"}) {
            put(source / name, std::string("location-update-") + name);
            plan.push_back({source / name, f.support / name});
        }
        NSMutableDictionary* locationDaemon = [f.daemonDefinition(true) mutableCopy];
        [locationDaemon removeObjectForKey:@"AssociatedBundleIdentifiers"];
        writePlist(source / "daemon", locationDaemon);
        plan.push_back({source / "daemon", f.oldDaemon});
        fs::create_directory(source / "driver");
        put(source / "driver/binary", "location-updated-driver");
        plan.push_back({source / "driver", f.installedDriver});
        fs::copy(f.legacy, source / "engine", fs::copy_options::recursive);
        put(source / "engine/Contents/MacOS/LoopZ Engine", "location-updated-engine");
        plan.push_back({source / "engine", f.preferred});
        NSDictionary* oldJob = readPlist(f.job);
        NSMutableDictionary* moved = [oldJob mutableCopy];
        NSMutableArray* arguments = [moved[@"ProgramArguments"] mutableCopy];
        arguments[0] = @((f.preferred / "Contents/MacOS/LoopZ Engine").c_str());
        moved[@"ProgramArguments"] = arguments;
        writePlist(source / "job", moved);
        const int fd = open(f.job.parent_path().c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        assert(fd >= 0);
        plan.push_back({source / "job", f.job, fd});
        plan.push_back({{}, f.legacy});
        writePlist(
            f.support / "maintenance-session.plist", @{
                @"version" : @2,
                @"transactionKind" : @"engine-location",
                @"uid" : @(getuid()),
                @"loaded" : @YES,
                @"job" : oldJob,
                @"catalog" : f.adapters.catalog(),
                @"consent" :
                    [NSJSONSerialization dataWithJSONObject:@{@"microphone" : @"authorized"}
                                                    options:0
                                                      error:nil],
                @"routes" : @(audioTreeDigest(f.routes).c_str()),
                @"legacyTarget" : @NO,
                @"rewriteJob" : @YES,
                @"retireLegacy" : @YES
            });
        if (interruption == "published-7") {
            // Early v2 writers had job/target metadata but no transactionKind.
            const auto path = f.support / "maintenance-session.plist";
            NSMutableDictionary* historical = [readPlist(path) mutableCopy];
            [historical removeObjectForKey:@"transactionKind"];
            writePlist(path, historical);
        }
        bool hit = false;
        AudioInstallTransaction transaction(f.support, plan, [&](const char* phase, size_t index) {
            if (interruption == std::string(phase) + "-" + std::to_string(index)) {
                hit = true;
                throw AudioMaintenanceInterruption();
            }
        });
        try {
            transaction.prepare();
            transaction.promote();
            transaction.retire();
            transaction.commit();
        } catch (const AudioMaintenanceInterruption&) {
        }
        close(fd);
        if (!hit)
            std::fprintf(stderr, "missing location checkpoint %s\n", interruption.c_str());
        assert(hit);
        fs::remove_all(source); // The installed target app carries no legacy recovery payload.
        if (failure == 4) {
            const auto path = f.support / "maintenance.plist";
            NSMutableDictionary* invalid = [readPlist(path) mutableCopy];
            invalid[@"phase"] = @"interrupted-invalid-phase";
            writePlist(path, invalid);
        }
        if (failure == 5)
            [f.jobs removeObjectForKey:@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL];
        const auto command = f.adapters.command;
        int brokerStops = 0, brokerStarts = 0;
        f.adapters.command = [&, command](const auto& args, bool checked) {
            if (args.size() == 3 && args[1] == "bootout" &&
                args[2] == "system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL)
                ++brokerStops;
            if (args.size() == 4 && args[1] == "bootstrap" && args[3] == f.oldDaemon.string())
                ++brokerStarts;
            return command(args, checked);
        };
        const auto initialVerify = f.adapters.verify;
        f.adapters.verify = [&, initialVerify](const auto& path, NSString* identifier) {
            if ([identifier isEqual:@LOOPZ_ID_LEGACY_ROUTING_BROKER] && !fs::exists(path))
                throw std::runtime_error("missing broker executable");
            initialVerify(path, identifier);
        };
        const auto originalVerify = f.adapters.verify;
        if (failure == 1 || failure == 3) {
            NSDictionary* journal = readPlist(f.support / "maintenance.plist");
            put(f.support / [journal[@"workspace"] UTF8String] / "old/7", "corrupt job backup");
        }
        if (failure == 2 || failure == 3) {
            f.adapters.verify = [&, originalVerify](const auto& path, NSString* identifier) {
                if (path == f.support / "loopz-routing-broker" && get(path) == "old-component")
                    throw std::runtime_error("restored old broker signature rejected");
                originalVerify(path, identifier);
            };
        }
        if (failure > 0 && failure < 5) {
            auto deferred = f.run();
            assert([deferred[@"code"] isEqual:@"engine-location-recovery-required"]);
            assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL]);
            if (failure == 2)
                assert(f.jobs[@((std::string("gui/") + std::to_string(getuid()) +
                                 "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                                    .c_str())]);
            assert(fs::exists(f.support / "engine-location-broker-recovery/manifest.plist"));
            if (failure == 1 || failure == 3) {
                const int stops = brokerStops, starts = brokerStarts;
                for (int retry = 0; retry < 2; ++retry) {
                    assert([f.run()[@"code"] isEqual:@"engine-location-recovery-required"]);
                    assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL]);
                    assert(brokerStops == stops && brokerStarts == starts);
                }
            }
            if (failure == 1 || failure == 3) {
                NSDictionary* journal = readPlist(f.support / "maintenance.plist");
                put(f.support / [journal[@"workspace"] UTF8String] / "old/7", originalJobBytes);
            }
            if (failure == 4) {
                assert(get(f.support / "loopz-routing-broker") == "old-component");
                const auto path = f.support / "maintenance.plist";
                NSMutableDictionary* repaired = [readPlist(path) mutableCopy];
                repaired[@"phase"] = @"changing";
                writePlist(path, repaired);
            }
            f.adapters.verify = originalVerify;
            // Retry must also restart the owed broker when no job is currently loaded.
            [f.jobs removeObjectForKey:@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL];
        }
        bool recoveryHit = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (recoveryCrash == phase) {
                recoveryHit = true;
                throw AudioMaintenanceInterruption();
            }
        };
        if (!recoveryCrash.empty()) {
            try {
                f.run();
            } catch (const AudioMaintenanceInterruption&) {
            }
            assert(recoveryHit);
            f.adapters.checkpoint = {};
        }
        auto recovered = f.run();
        assert([recovered[@"activationRequired"] isEqual:@YES]);
        assert(!fs::exists(f.support / "maintenance.plist") &&
               !fs::exists(f.support / "maintenance-session.plist"));
        assert(!fs::exists(f.support / "engine-location-broker-recovery"));
        if (failure == 5) {
            assert(!f.jobs[@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL]);
            assert(brokerStops == 0 && brokerStarts == 0);
        }
        assert(f.jobs[@(
            (std::string("gui/") + std::to_string(getuid()) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                .c_str())]);
        if (interruption != "committed-9") {
            assert(get(f.installedDriver / "binary") == "old-driver");
            if (failure != 2)
                assert(get(f.support / "loopz-routing-broker") == "old-component");
            assert(fs::exists(f.legacy) && !fs::exists(f.preferred));
        }
        auto migrated = f.run(true);
        if ([migrated[@"legacyReloadCompleted"] isEqual:@YES])
            migrated = f.run(true);
        assert([migrated[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-rollback-reload.plist"));
        assert(!fs::exists(f.support / "maintenance-session.plist"));
    };
    for (const auto* phase :
         {"prepared-9", "changing-0", "backed-up-0", "published-0", "backed-up-4", "published-4",
          "backed-up-5", "published-5", "backed-up-6", "published-6", "backed-up-7", "published-7",
          "retiring-8", "retired-8", "committed-9"})
        exercise(phase, "");
    for (const auto* phase : {"identity-location-user-stopped", "identity-location-files-recovered",
                              "identity-location-restored"}) {
        exercise("published-7", phase);
        exercise("committed-9", phase);
    }
    exercise("published-7", "", 1);
    exercise("published-7", "", 2);
    exercise("published-7", "", 3);
    exercise("backed-up-0", "", 4); // Rescue came from old/0 while its backup still exists.
    exercise("published-7", "", 5); // A deliberately stopped broker must stay stopped.
    // v0.2.3's v1 context recorded only uid/loaded and used the legacy Engine slot.
    {
        IdentityMaintenanceFixture f;
        const auto source = f.root / "v1-legacy-payload";
        fs::copy(f.payload, source, fs::copy_options::recursive);
        writePlist(source / "legacy-daemon", f.daemonDefinition(true));
        std::vector<AudioInstallEntry> plan;
        for (const auto* name : {"loopz-routing-broker", "loopz-config",
                                 "loopz-routing-install-check", "routing-service.json"})
            plan.push_back({source / name, f.support / name});
        plan.push_back({source / "legacy-daemon", f.oldDaemon});
        plan.push_back({source / "LoopZAudio.driver", f.installedDriver});
        plan.push_back({source / "LoopZ Engine.app", f.legacy});
        writePlist(
            f.support / "maintenance-session.plist",
            @{@"version" : @1,
              @"uid" : @(getuid()),
              @"loaded" : @YES});
        AudioInstallTransaction transaction(f.support, plan);
        transaction.prepare();
        transaction.promote();
        fs::remove_all(source);
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
        assert(!fs::exists(f.support / "maintenance-session.plist"));
        auto migrated = f.run(true);
        if ([migrated[@"legacyReloadCompleted"] isEqual:@YES])
            migrated = f.run(true);
        assert([migrated[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-rollback-reload.plist"));
    }
    // Direct transaction proof also covers absent sources for newly introduced files.
    {
        Fixture f;
        fs::remove(f.entries[1].target);
        auto transaction = f.transaction();
        transaction.prepare();
        transaction.promote();
        fs::remove_all(f.root / "source");
        auto recovery = f.transaction();
        assert(recovery.recover());
        assert(get(f.entries[0].target) == "old-0" && !fs::exists(f.entries[1].target));
    }
    std::puts("WP4c Engine-location rollback without payload passed");
}

void identitySecondReviewRecoveryRegressions() {
    if (!targetIdentityBuild)
        return;
    for (int interruption = 0; interruption < 3; ++interruption) {
        IdentityMaintenanceFixture f;
        NSString* original = @LOOPZ_ID_LEGACY_DEVICE_PREFIX "fixture";
        f.currentDefault = original;
        const auto activate = f.adapters.activate;
        f.adapters.activate = [&, activate] {
            activate();
            if (f.activations > 1)
                f.currentDefault = @"physical-fallback-after-reload";
        };
        f.adapters.validateGraph = [] {
            throw std::runtime_error("force identity rollback");
        };
        std::chrono::milliseconds budget{};
        int longAttempts = 0;
        f.adapters.defaultsBudget = [&](auto value) {
            budget = value;
            if (value == std::chrono::seconds(15))
                ++longAttempts;
        };
        f.adapters.restoreDefaults = [&](NSDictionary* selected) {
            if (f.activations > 1 && [selected[@"defaultOutput"] isEqual:original] &&
                budget < std::chrono::seconds(15))
                throw std::runtime_error("LoopZ device has not returned yet");
            f.currentDefault = selected[@"defaultOutput"];
        };
        assert([f.run(true)[@"activationRequired"] isEqual:@YES]);
        assert([readPlist(f.support /
                          "identity-default-restoration.plist")[@"fallback"][@"defaultOutput"]
            isEqual:original]);
        if (interruption) {
            f.adapters.checkpoint = [](const char* phase) {
                if (std::string_view(phase) == "identity-legacy-reloaded")
                    throw AudioMaintenanceInterruption();
            };
            try {
                f.run(true);
            } catch (const AudioMaintenanceInterruption&) {
            }
            f.adapters.checkpoint = {};
            assert([f.currentDefault isEqual:@"physical-fallback-after-reload"]);
            if (interruption == 2)
                f.currentDefault = @"user-choice-after-interruption";
        }
        auto finished = f.run(true);
        assert([finished[@"legacyReloadCompleted"] isEqual:@YES]);
        assert(f.activations == 2);
        assert([f.currentDefault
            isEqual:interruption == 2 ? @"user-choice-after-interruption" : original]);
        assert(longAttempts == (interruption == 2 ? 0 : 1));
        assert(!fs::exists(f.support / "identity-default-restoration.plist"));
    }
    // A rollback with no later machine commit still has a seven-day deadline.
    {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [] {
            throw std::runtime_error("rollback remains legacy");
        };
        NSDate* start = NSDate.date;
        f.adapters.identityNow = [=] {
            return start;
        };
        f.adapters.restoreDefaults = [](NSDictionary*) {
            throw std::runtime_error("device unplugged");
        };
        assert([f.run(true)[@"rollbackCompleted"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
        f.adapters.identityNow = [=] {
            return [start dateByAddingTimeInterval:8 * 24 * 60 * 60];
        };
        int attempts = 0;
        f.adapters.defaultsBudget = [&](auto) {
            ++attempts;
        };
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        assert(attempts == 0 && !fs::exists(f.support / "identity-default-restoration.plist"));
        assert([readPlist(f.support / "identity-rollback-reload.plist")[@"defaultsCancelled"]
            isEqual:@YES]);
        f.currentDefault = @"kept-fallback";
        assert([f.run(true)[@"legacyReloadCompleted"] isEqual:@YES]);
        assert(attempts == 0 && [f.currentDefault isEqual:@"kept-fallback"]);
    }
    // Quarantine optional stale data, then restore this rollback's trusted defaults.
    {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [&] {
            f.currentDefault = @"temporary-fallback";
            put(f.support / "identity-default-restoration.plist", "corrupt old marker");
            throw std::runtime_error("force rollback with corrupt debt");
        };
        assert([f.run(true)[@"rollbackCompleted"] isEqual:@YES]);
        assert([f.currentDefault isEqual:@"physical-out"]);
        assert(fs::exists(f.support / "identity-default-restoration.plist"));
        assert(
            [readPlist(f.support / "identity-default-restoration.plist")[@"version"] isEqual:@2]);
    }
    // Diagnostic retention never touches similarly named mix/user-edit files.
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        NSDate* commit = readPlist(f.support / "identity-machine-receipt.plist")[@"time"];
        const auto epoch = static_cast<long long>(commit.timeIntervalSince1970);
        for (const auto* prefix :
             {".preserved-legacy-", "identity-default-restoration.quarantined-"})
            for (int i = 0; i < 8; ++i)
                put(f.support / (std::string(prefix) + std::to_string(epoch - 100 + i) +
                                 "-fixture-" + std::to_string(i)),
                    "diagnostic");
        const auto edit = f.support / "routes.json.identity-edit-keep";
        put(edit, "user mix edit");
        assert([f.run()[@"ok"] isEqual:@YES]);
        const auto count = [&](const std::string& prefix) {
            size_t n = 0;
            for (const auto& item : fs::directory_iterator(f.support))
                if (item.path().filename().string().find(prefix) == 0)
                    ++n;
            return n;
        };
        assert(count(".preserved-legacy-") == 5 &&
               count("identity-default-restoration.quarantined-") == 5);
        for (const auto* prefix :
             {".preserved-legacy-", "identity-default-restoration.quarantined-"})
            for (int i = 0; i < 8; ++i)
                assert(
                    fs::exists(f.support / (std::string(prefix) + std::to_string(epoch - 100 + i) +
                                            "-fixture-" + std::to_string(i))) == (i >= 3));
        f.adapters.identityNow = [=] {
            return [commit dateByAddingTimeInterval:8 * 24 * 60 * 60];
        };
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(count(".preserved-legacy-") == 0 &&
               count("identity-default-restoration.quarantined-") == 0);
        assert(get(edit) == "user mix edit");
    }
    std::puts("WP4c second Opus re-review regressions passed");
}

void identityRecoveryReviewRegressions() {
    if (!targetIdentityBuild)
        return;
    const auto targetSignatures = [](IdentityMaintenanceFixture& f) {
        const auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.installedDriver && [identifier isEqual:@LOOPZ_ID_LEGACY_DRIVER])
                throw std::runtime_error("target driver is not legacy-signed");
            verify(path, identifier);
        };
    };
    // Untrusted legacy debris is preserved, reported, and cannot block ordinary Repair.
    for (int invalid = 0; invalid < 4; ++invalid) {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        targetSignatures(f);
        const auto broker = f.support / "loopz-broker";
        fs::path retained;
        if (invalid == 0) {
            put(broker, "unsigned/truncated broker");
            retained = broker;
            const auto verify = f.adapters.verify;
            f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
                if (path == broker)
                    throw std::runtime_error("unsigned legacy debris");
                verify(path, identifier);
            };
        } else if (invalid == 1) {
            writePlist(
                f.oldDaemon, @{
                    @"Label" : @LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL,
                    @"ProgramArguments" : @[ @"/unknown/program" ]
                });
            retained = f.oldDaemon;
        } else if (invalid == 2) {
            f.addJob("system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL, f.oldDaemon,
                     f.daemonDefinition(true));
        } else {
            put(broker, "user-owned legacy component");
            retained = broker;
            const uid_t systemOwner = getuid() + 10000;
            f.adapters.installedRootOwner = systemOwner;
            f.adapters.installedEntryOwner = [&, systemOwner](const auto& path, uid_t) -> uid_t {
                return path == broker ? getuid() : systemOwner;
            };
        }
        const auto before = retained.empty() ? std::string{} : get(retained);
        for (int retry = 0; retry < 2; ++retry) {
            auto result = f.run();
            assert([result[@"ok"] isEqual:@YES]);
            assert([result[@"legacyComponentCleanupPending"] isEqual:@YES]);
            assert([result[@"notices"] containsObject:@"legacy-component-cleanup-pending"]);
            if (!retained.empty())
                assert(get(retained) == before);
            if (invalid == 2)
                assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL]);
        }
        f.adapters.request = migrationRequest(@"identity-account-finish");
        auto finish = f.run();
        assert([finish[@"ok"] isEqual:@YES] && [finish[@"accountDataMigrated"] isEqual:@YES]);
        assert([finish[@"legacyComponentCleanupPending"] isEqual:@YES]);
    }
    // Cleanup must reject a receipt corrupted after initial admission too.
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        f.addLegacyBridge();
        [f.jobs removeObjectForKey:@"system/" LOOPZ_ID_LEGACY_BRIDGE];
        const auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.installedDriver && [identifier isEqual:@LOOPZ_ID_LEGACY_DRIVER]) {
                const auto receipt = f.support / "identity-machine-receipt.plist";
                NSMutableDictionary* invalid = [readPlist(receipt) mutableCopy];
                invalid[@"version"] = @999;
                writePlist(receipt, invalid);
                throw std::runtime_error("target driver");
            }
            verify(path, identifier);
        };
        rejects([&] {
            f.run();
        });
        assert(fs::exists(f.support / "loopz-broker"));
        assert(fs::exists(f.root / "LaunchDaemons/" LOOPZ_ID_LEGACY_BRIDGE_PLIST));
    }
    const auto writeDebt = [](IdentityMaintenanceFixture& f, NSDate* committedAt) {
        NSDictionary* before = f.adapters.catalog();
        NSData* bytes = [NSJSONSerialization dataWithJSONObject:before options:0 error:nil];
        f.currentDefault = @"fallback-device";
        NSMutableDictionary* record = [@{
            @"version" : @2,
            @"catalog" : bytes,
            @"fallback" : @{
                @"defaultInput" : @"physical-in",
                @"defaultOutput" : @"fallback-device",
                @"defaultSystemOutput" : @"fallback-device"
            },
            @"created" : NSDate.date,
            @"attempts" : @0
        } mutableCopy];
        if (committedAt)
            record[@"committedAt"] = committedAt;
        writePlist(f.support / "identity-default-restoration.plist", record);
    };
    // No input device is represented as an empty UID by the native catalog.
    {
        IdentityMaintenanceFixture f;
        const auto catalog = f.adapters.catalog;
        f.adapters.catalog = [catalog] {
            NSMutableDictionary* current = [catalog() mutableCopy];
            current[@"defaultInput"] = @"";
            return current;
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        writeDebt(f, NSDate.date);
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES]);
        assert(![result[@"notices"] containsObject:@"audio-defaults-marker-quarantined"]);
        assert([f.currentDefault isEqual:@"physical-out"]);
        assert(!fs::exists(f.support / "identity-default-restoration.plist"));
    }
    // Each maintenance request gets one immediate retry, even across commit cleanup.
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        writeDebt(f, NSDate.date);
        int attempts = 0, immediateBudgets = 0;
        f.adapters.defaultsBudget = [&](auto budget) {
            if (budget == std::chrono::milliseconds::zero())
                ++immediateBudgets;
        };
        f.adapters.restoreDefaults = [&](NSDictionary* before) {
            if ([before[@"defaultOutput"] isEqual:@"physical-out"]) {
                ++attempts;
                throw std::runtime_error("original default remains unplugged");
            }
            f.currentDefault = before[@"defaultOutput"];
        };
        for (int request = 1; request <= 2; ++request) {
            assert([f.run()[@"ok"] isEqual:@YES]);
            assert(attempts == request && immediateBudgets == request);
            assert([readPlist(f.support / "identity-default-restoration.plist")[@"attempts"]
                       intValue] == request);
        }
    }
    // The owner policy: retain fallback only, cancel on any later user choice.
    for (bool inputChange : {false, true}) {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        writeDebt(f, NSDate.date);
        if (inputChange) {
            const auto catalog = f.adapters.catalog;
            f.adapters.catalog = [catalog] {
                NSMutableDictionary* current = [catalog() mutableCopy];
                current[@"defaultInput"] = @"user-selected-input";
                return current;
            };
        } else
            f.currentDefault = @"user-selected-output";
        int attempts = 0;
        f.adapters.defaultsBudget = [&](auto budget) {
            if (budget == std::chrono::milliseconds::zero())
                ++attempts;
        };
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(attempts == 0);
        assert(!fs::exists(f.support / "identity-default-restoration.plist"));
        assert(
            [f.currentDefault isEqual:inputChange ? @"fallback-device" : @"user-selected-output"]);
    }
    for (int days : {6, 8, 9}) {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        NSDate* commit = [readPlist(f.support / "identity-machine-receipt.plist")[@"time"] copy];
        // Case 9 models an old debt after a later ordinary receipt renewal.
        writeDebt(f, days == 9 ? [commit dateByAddingTimeInterval:-8 * 24 * 60 * 60] : nil);
        f.adapters.identityNow = [=] {
            return [commit dateByAddingTimeInterval:(days == 9 ? 0 : days) * 24 * 60 * 60];
        };
        int attempts = 0;
        f.adapters.defaultsBudget = [&](auto budget) {
            if (budget == std::chrono::milliseconds::zero())
                ++attempts;
        };
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(attempts == (days == 6 ? 1 : 0));
        assert([f.currentDefault isEqual:days == 6 ? @"physical-out" : @"fallback-device"]);
        assert(!fs::exists(f.support / "identity-default-restoration.plist"));
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(attempts == (days == 6 ? 1 : 0));
    }
    for (int corrupt = 0; corrupt < 2; ++corrupt) {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        const auto marker = f.support / "identity-default-restoration.plist";
        if (corrupt == 0)
            put(marker, "corrupt marker");
        else
            writePlist(marker, @{@"version" : @1, @"catalog" : @"not a snapshot"});
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES]);
        assert([result[@"notices"] containsObject:@"audio-defaults-marker-quarantined"]);
        assert(!fs::exists(marker));
        int quarantined = 0;
        for (const auto& item : fs::directory_iterator(f.support))
            if (item.path().filename().string().find("identity-default-restoration.quarantined-") ==
                0)
                ++quarantined;
        assert(quarantined == 1);
    }
    // Ordinary target publication may commit while activation is declined.
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        f.registered = true;
        put(f.payload / "LoopZAudio.driver/binary", "updated-target-driver");
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        const auto marker = f.support / "activation-required.plist";
        assert(fs::exists(marker));
        const int activated = f.activations;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "prepared")
                assert(fs::exists(marker)); // Before ordinary Repair could recreate lost debt.
        };
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        assert(fs::exists(marker) && f.activations == activated);
        f.adapters.checkpoint = {};
        assert([f.run(true)[@"ok"] isEqual:@YES]);
        assert(f.activations == activated + 1 && !fs::exists(marker));
    }
    identitySecondReviewRecoveryRegressions();
    std::puts("WP4c Opus review regressions passed");
}

void identityCleanupRecoveryRegressions() {
    if (!targetIdentityBuild)
        return;
    const auto legacySession =
        std::string("gui/") + std::to_string(getuid()) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL;
    // W5: process death inside bootout, before its caller can record completion.
    {
        IdentityMaintenanceFixture f;
        const auto execute = f.adapters.command;
        bool crashed = false;
        f.adapters.command = [&](const auto& args, bool checked) {
            auto result = execute(args, checked);
            if (!crashed && args.size() == 3 && args[1] == "bootout" && args[2] == legacySession) {
                crashed = true;
                throw AudioMaintenanceInterruption();
            }
            return result;
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(crashed && !f.jobs[@(legacySession.c_str())]);
        f.adapters.command = execute;
        auto result = f.run();
        assert([result[@"code"] isEqual:@"identity-recovered"]);
        f.assertLegacy();
    }
    // W7: a bad backup for one job cannot strand independent healthy services.
    for (int broken = 0; broken < 3; ++broken) {
        IdentityMaintenanceFixture f;
        f.addLegacyBridge();
        const auto bridge = f.root / "LaunchDaemons/" LOOPZ_ID_LEGACY_BRIDGE_PLIST;
        const auto bad = broken == 0 ? f.job : broken == 1 ? f.oldDaemon : bridge;
        const auto original = get(bad);
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) != "identity-retired")
                return;
            NSDictionary* journal = readPlist(f.support / "identity-migration/maintenance.plist");
            const auto backups =
                f.support / "identity-migration" / [journal[@"workspace"] UTF8String] / "old";
            bool corrupted = false;
            for (const auto& item : fs::directory_iterator(backups))
                if (fs::is_regular_file(item.path()) && get(item.path()) == original) {
                    put(item.path(), "bad backup");
                    corrupted = true;
                }
            assert(corrupted);
            throw std::runtime_error("force rollback with one damaged backup");
        };
        rejects([&] {
            f.run(true);
        });
        if (broken != 1)
            assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL]);
        if (broken != 2)
            assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_BRIDGE]);
        if (broken != 0)
            assert(f.jobs[@(legacySession.c_str())]);
    }
    // W8/L2: unplugged defaults become a separate debt, never another rollback/reload.
    for (bool crashAfterReload : {false, true}) {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [] {
            throw std::runtime_error("force rollback");
        };
        f.adapters.restoreDefaults = [](NSDictionary*) {
            throw std::runtime_error("original physical device unplugged");
        };
        auto rolledBack = f.run(true);
        assert([rolledBack[@"rollbackCompleted"] isEqual:@YES]);
        assert([rolledBack[@"audioDefaultsRestorationPending"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-migration/context.plist"));
        f.assertLegacy();
        const auto reload = f.support / "identity-rollback-reload.plist";
        NSMutableDictionary* pending = [readPlist(reload) mutableCopy];
        pending[@"uid"] = @(getuid() + 1); // Another console account may finish machine recovery.
        writePlist(reload, pending);
        const int activations = f.activations;
        if (crashAfterReload) {
            f.adapters.checkpoint = [](const char* phase) {
                if (std::string_view(phase) == "identity-legacy-reloaded")
                    throw AudioMaintenanceInterruption();
            };
            try {
                f.run(true);
            } catch (const AudioMaintenanceInterruption&) {
            }
            assert([readPlist(reload)[@"audioReloaded"] isEqual:@YES]);
            f.adapters.checkpoint = {};
        }
        auto finished = f.run(true);
        assert([finished[@"legacyReloadCompleted"] isEqual:@YES]);
        assert([finished[@"audioDefaultsRestorationPending"] isEqual:@YES]);
        assert(f.activations == activations + 1);
        assert(!fs::exists(reload) && !fs::exists(f.support / "activation-required.plist"));
        f.adapters.validateGraph = [] {};
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        assert(f.activations == activations + 1);
        f.adapters.restoreDefaults = [&](NSDictionary* before) {
            f.currentDefault = before[@"defaultOutput"];
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-default-restoration.plist"));
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [] {
            throw std::runtime_error("force rollback");
        };
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-defaults-pending")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(fs::exists(f.support / "identity-default-restoration.plist"));
        f.adapters.checkpoint = {};
        f.adapters.restoreDefaults = [](NSDictionary*) {
            throw std::runtime_error("device unplugged");
        };
        auto recovered = f.run();
        assert([recovered[@"activationRequired"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-migration/context.plist"));
        f.assertLegacy();
    }
    // Root helper retirement follows verified machine proof and is idempotent.
    for (const bool interruptRetirement : {false, true}) {
        IdentityMaintenanceFixture f;
        const auto setupPath =
            f.app / "Contents/Library/LaunchDaemons/" LOOPZ_ID_LEGACY_SETUP_PLIST;
        const auto executable = f.app / "Contents/Library/Helpers/LoopZSetup";
        f.addJob(
            "system/" LOOPZ_ID_LEGACY_SETUP, setupPath,
            @{@"ProgramArguments" : @[ @(executable.c_str()), @"--service" ]});
        const auto execute = f.adapters.command;
        int retired = 0;
        f.adapters.command = [&](const auto& args, bool checked) {
            if (args.size() == 3 && args[1] == "print" &&
                args[2] == "system/" LOOPZ_ID_LEGACY_SETUP &&
                f.jobs[@"system/" LOOPZ_ID_LEGACY_SETUP]) {
                return SessionCommandResult{0, "path = " + setupPath.string() +
                                                   "\nprogram = " + executable.string() +
                                                   "\narguments = {\nLoopZSetup\n--service\n}\n"};
            }
            if (args.size() == 3 && args[1] == "bootout" &&
                args[2] == "system/" LOOPZ_ID_LEGACY_SETUP) {
                assert(fs::exists(f.support / "identity-machine-receipt.plist"));
                ++retired;
            }
            return execute(args, checked);
        };
        if (interruptRetirement) {
            f.adapters.checkpoint = [](const char* phase) {
                if (std::string_view(phase) == "identity-legacy-setup-stopped")
                    throw AudioMaintenanceInterruption();
            };
            try {
                f.run(true);
            } catch (const AudioMaintenanceInterruption&) {
            }
            f.adapters.checkpoint = {};
        }
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(!f.jobs[@"system/" LOOPZ_ID_LEGACY_SETUP] && retired == 1);
        assert([f.run()[@"ok"] isEqual:@YES] && retired == 1);
    }
    {
        IdentityMaintenanceFixture f;
        const auto path = f.app / "Contents/Library/LaunchDaemons/" LOOPZ_ID_LEGACY_SETUP_PLIST;
        f.addJob(
            "system/" LOOPZ_ID_LEGACY_SETUP, path,
            @{@"ProgramArguments" : @[ @"/foreign/setup", @"--service" ]});
        auto result = f.run(true);
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert([result[@"legacyHelperRetirementPending"] isEqual:@YES]);
        assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_SETUP]);
    }
    // Stale files cannot make a historical receipt permanently unclaimable.
    std::vector<std::string> cleanupPhases;
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        // A newer signed target version plus legacy debris must also converge;
        // cleanup cannot require the predecessor's digests forever.
        put(f.payload / "loopz-config", "updated-target-config");
        put(f.support / "loopz-config", "updated-target-config");
        const auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.installedDriver && [identifier isEqual:@LOOPZ_ID_LEGACY_DRIVER])
                throw std::runtime_error("target driver is not legacy-signed");
            verify(path, identifier);
        };
        f.addLegacyBridge();
        [f.jobs removeObjectForKey:@"system/" LOOPZ_ID_LEGACY_BRIDGE];
        writePlist(f.oldDaemon, f.daemonDefinition(true));
        auto result = f.run();
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.oldDaemon) && !fs::exists(f.support / "loopz-broker"));
        for (const auto& phase : f.phases)
            if (phase.find("identity-cleanup-") == 0)
                cleanupPhases.push_back(phase);
        assert([f.run()[@"identityMachineMigrated"] isEqual:@YES]);
    }
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        f.addLegacyBridge();
        [f.jobs removeObjectForKey:@"system/" LOOPZ_ID_LEGACY_BRIDGE];
        put(f.installedDriver / "binary", "damaged-target-driver");
        const auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.installedDriver && ([identifier isEqual:@LOOPZ_ID_LEGACY_DRIVER] ||
                                              get(path / "binary") == "damaged-target-driver"))
                throw std::runtime_error("damaged target driver");
            verify(path, identifier);
        };
        auto repaired = f.run(true);
        assert([repaired[@"ok"] isEqual:@YES]);
        assert([repaired[@"identityMachineMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "loopz-broker"));
    }
    for (const auto& interrupted : cleanupPhases) {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        const auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.installedDriver && [identifier isEqual:@LOOPZ_ID_LEGACY_DRIVER])
                throw std::runtime_error("target driver is not legacy-signed");
            verify(path, identifier);
        };
        f.addLegacyBridge();
        [f.jobs removeObjectForKey:@"system/" LOOPZ_ID_LEGACY_BRIDGE];
        writePlist(f.oldDaemon, f.daemonDefinition(true));
        f.adapters.checkpoint = [&](const char* phase) {
            if (interrupted == phase)
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run();
        } catch (const AudioMaintenanceInterruption&) {
        }
        f.adapters.checkpoint = {};
        assert([f.run()[@"identityMachineMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-machine-cleanup"));
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-machine-receipt") {
                f.addJob("system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL, f.oldDaemon,
                         f.daemonDefinition(true));
                assert(!fs::exists(f.oldDaemon));
                assert(
                    ![audioMaintenanceIdentityStatus()[@"identityMachineMigrated"] isEqual:@YES]);
                throw AudioMaintenanceInterruption();
            }
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
    }
    std::printf("WP4c cleanup/recovery regressions passed\n");
}

void identityMigrationRegressions() {
#if LOOPZ_MIGRATE_IDENTITY
    assert(kMigrateIdentity && targetIdentityBuild);
#else
    assert(!kMigrateIdentity);
#endif
    NSDictionary* mapped = identityMappedSettings(@{
        @"defaultOutput" : @"com.lexasoft.loopz.device.fixture",
        @"physical" : @{@"uid" : @"USB:original"},
        @"name" : @"com.lexasoft.loopz.device.fixture",
        @"bindings" : @[
            @{@"kind" : @"input-device", @"selector" : @"com.lexasoft.loopz.device.old"},
            @{@"kind" : @"application", @"selector" : @"com.lexasoft.loopz.device.app"}
        ]
    });
    assert(
        [mapped[@"defaultOutput"] isEqual:@LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX "fixture"]);
    assert([mapped[@"physical"][@"uid"] isEqual:@"USB:original"]);
    assert([mapped[@"name"] isEqual:@"com.lexasoft.loopz.device.fixture"]);
    assert([mapped[@"bindings"][0][@"selector"]
        isEqual:@LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX "old"]);
    assert([mapped[@"bindings"][1][@"selector"] isEqual:@"com.lexasoft.loopz.device.app"]);
    if (!targetIdentityBuild)
        return;
    std::vector<std::string> phases;
    {
        IdentityMaintenanceFixture f;
        put(f.root / "Users/.localized", "");
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert([result[@"consentRepromptExpected"] isEqual:@YES]);
        assert(f.activations == 1 && f.legacyLogin == 0 && f.targetLogin == 1);
        assert(!fs::exists(f.oldDaemon) && !fs::exists(f.legacy));
        assert([f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                   [@"savedMix"][@"defaultOutput"]);
        assert(!fs::exists(f.account.snapshot));
        const auto graph = decodeRouteDocumentJSON(get(f.routes));
        const auto backup = decodeRouteDocumentJSON(get(f.routes.string() + ".backup"));
        assert(graph.devices[0].bindings[0].selector == LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX
               "old");
        assert(backup.devices[0].bindings[0].selector ==
               LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX "old");
        phases = f.phases;
        auto again = f.run();
        assert([again[@"ok"] isEqual:@YES]);
        assert(f.activations == 1);
    }
    // Every durable orchestration step and every individual file's before-
    // backup, between-renames, after-publish and retirement windows is replayed.
    for (const auto& interrupted : phases) {
        IdentityMaintenanceFixture f;
        f.addLegacyBridge();
        bool hit = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (interrupted == phase) {
                hit = true;
                throw AudioMaintenanceInterruption();
            }
        };
        bool stopped = false;
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
            stopped = true;
        }
        assert(hit && stopped);
        f.adapters.checkpoint = {};
        NSDictionary* result = f.run(true);
        const bool committed = interrupted.find("identity-file-committed-") == 0 ||
                               interrupted == "identity-file-commit-observed" ||
                               interrupted == "identity-machine-receipt" ||
                               interrupted == "identity-machine-receipt-writing" ||
                               interrupted == "identity-machine-committed";
        const bool resumed =
            interrupted == "identity-snapshot" || interrupted == "identity-account-preparing" ||
            interrupted == "identity-account-prepared" || interrupted == "identity-prepared" ||
            interrupted.find("identity-file-prepared-") == 0;
        if (committed || resumed) {
            assert([result[@"identityMigrated"] isEqual:@YES] && f.targetLogin == 1 &&
                   f.legacyLogin == 0);
            assert(f.registrations == 1);
            assert(!fs::exists(f.support / "loopz-broker"));
        } else {
            assert([result[@"code"] isEqual:@"identity-recovered"] ||
                   [result[@"activationRequired"] isEqual:@YES]);
            f.assertLegacy();
            assert(get(f.support / "loopz-broker") == "signed-legacy-bridge");
            assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_BRIDGE]);
            assert(
                [[f.defaults
                    persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                    count] == 0);
            if ([result[@"activationRequired"] isEqual:@YES])
                assert([f.run(true)[@"legacyReloadCompleted"] isEqual:@YES]);
            assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        }
    }
    {
        IdentityMaintenanceFixture f;
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
        assert(f.activations == 0);
    }
    {
        IdentityMaintenanceFixture f;
        [f.defaults setPersistentDomain:@{
            @"AutomaticReleaseChecks" : @YES
        }
                                forName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
        NSDictionary* originalLegacy =
            [f.defaults persistentDomainForName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE];
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        NSDictionary* copied = [f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
        assert([copied[@"AutomaticReleaseChecks"] isEqual:@YES]);
        assert([copied[@"savedMix"][@"defaultOutput"]
            isEqual:@LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX "fixture"]);
        assert([[f.defaults persistentDomainForName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE]
            isEqual:originalLegacy]);
        [f.defaults setPersistentDomain:@{
            @"newLegacyValue" : @YES
        }
                                forName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE];
        assert([identityAccountAction(@"prepare", f.account)[@"ok"] isEqual:@YES]);
        assert([identityAccountAction(@"commit", f.account)[@"ok"] isEqual:@YES]);
        assert([[f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
            isEqual:copied]);
    }
    {
        IdentityMaintenanceFixture f;
        const auto uidLabel =
            std::string("gui/") + std::to_string(getuid()) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL;
        [f.jobs removeObjectForKey:@(uidLabel.c_str())];
        f.loaded = false;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.bootstraps == 1 && f.loaded);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [] {
            throw std::runtime_error("fixture target validation failure");
        };
        const auto original = get(f.routes);
        assert([f.run(true)[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
        assert(get(f.routes) == original && get(f.routes.string() + ".backup") == original);
    }
    {
        IdentityMaintenanceFixture f;
        f.registrationResult = 2;
        auto result = f.run(true);
        assert([result[@"ok"] isEqual:@NO] &&
               [result[@"code"] isEqual:@"login-item-approval-required"]);
        f.assertLegacy();
        assert(f.stops == 0 && f.activations == 0 && f.targetLogin == 2);
        f.targetLogin = 1;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.registrations == 1);
    }
    for (NSString* permission in @[ @"not-determined", @"denied" ]) {
        IdentityMaintenanceFixture f;
        f.consentLost = true;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-promoted")
                f.baseline = permission;
        };
        auto pending = f.run(true);
        assert([pending[@"code"] isEqual:@"consent-reprompt-expected"]);
        assert([pending[@"consentRepromptExpected"] isEqual:@YES]);
        f.assertLegacy();
    }
    for (bool rollback : {false, true}) {
        IdentityMaintenanceFixture f;
        f.addLegacyBridge();
        if (rollback)
            f.adapters.validateGraph = [] {
                throw std::runtime_error("fixture bridge rollback");
            };
        if (rollback) {
            assert([f.run(true)[@"activationRequired"] isEqual:@YES]);
            f.assertLegacy();
            assert(get(f.support / "loopz-broker") == "signed-legacy-bridge");
            assert(f.jobs[@"system/" LOOPZ_ID_LEGACY_BRIDGE]);
        } else {
            assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
            assert(!fs::exists(f.support / "loopz-broker"));
            assert(!fs::exists(f.root / "LaunchDaemons/" LOOPZ_ID_LEGACY_BRIDGE_PLIST));
        }
    }
    {
        IdentityMaintenanceFixture f;
        f.legacyLogin = 3;
        assert([f.run(true)[@"code"] isEqual:@"legacy-login-status-unavailable"]);
        assert(fs::exists(f.account.snapshot) && f.stops == 0 && f.activations == 0);
    }
    {
        IdentityMaintenanceFixture f;
        f.addLegacyBridge();
        const auto path = f.root / "LaunchDaemons/" LOOPZ_ID_LEGACY_BRIDGE_PLIST;
        NSMutableDictionary* altered = [readPlist(path) mutableCopy];
        NSMutableArray* arguments = [altered[@"ProgramArguments"] mutableCopy];
        arguments[2] = @"identifier \"comXlexasoftXloopzXengine\" and cdhash "
                       @"H\"0000000000000000000000000000000000000000\"";
        altered[@"ProgramArguments"] = arguments;
        writePlist(path, altered);
        rejects([&] {
            f.run(true);
        });
        assert(f.stops == 0 && f.activations == 0);
    }
    {
        IdentityMaintenanceFixture f(true);
        f.captureFails = true;
        assert([f.run(true)[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
    }
    {
        IdentityMaintenanceFixture f;
        f.addOtherAccount();
        assert([f.run(true)[@"code"] isEqual:@"other-account-active"]);
        f.assertLegacy();
        assert(f.stops == 0 && f.activations == 0 && !fs::exists(f.account.snapshot));
    }
    {
        IdentityMaintenanceFixture f;
        f.foreignArguments = true;
        rejects([&] {
            f.run(true);
        });
        assert(f.stops == 0 && get(f.installedDriver / "binary") == "old-driver");
    }
    {
        IdentityMaintenanceFixture f;
        NSMutableDictionary* foreign = [readPlist(f.oldDaemon) mutableCopy];
        foreign[@"EnvironmentVariables"] = @{@"DYLD_INSERT_LIBRARIES" : @"bad"};
        writePlist(f.oldDaemon, foreign);
        rejects([&] {
            f.run(true);
        });
        assert(f.stops == 0);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.migrateIdentity = false;
        // Gate-off target payload must refuse legacy repair before mutation.
        int calls = 0;
        f.adapters.identityAccount = [&](NSString*) {
            ++calls;
            return @{@"ok" : @YES};
        };
        assert([f.run()[@"code"] isEqual:@"repair-payload-unavailable"]);
        assert(calls == 0 && f.activations == 0 && !fs::exists(f.support / "identity-migration"));
        assert([readPlist(f.job)[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL]);
    }
    std::printf("identity migration: %zu interruption checkpoints passed\n", phases.size());
}

void identityReviewRegressions() {
    assert(legacyRepairPayloadCompatible(LOOPZ_ID_LEGACY_ENGINE, LOOPZ_ID_LEGACY_ROUTING_BROKER,
                                         LOOPZ_ID_LEGACY_DRIVER));
    assert(!legacyRepairPayloadCompatible(LOOPZ_ID_TARGET_BUNDLES_ENGINE,
                                          LOOPZ_ID_TARGET_BUNDLES_ROUTING_BROKER,
                                          LOOPZ_ID_TARGET_BUNDLES_DRIVER_COMBINED));
    {
        IdentityMaintenanceFixture f;
        assert([identityAccountAction(@"prepare", f.account)[@"ok"] isEqual:@YES]);
        NSMutableDictionary* live = [[f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
            mutableCopy];
        live[@"NSWindow Frame LoopZ"] = @"later editor state";
        [f.defaults setPersistentDomain:live
                                forName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
        assert([identityAccountAction(@"prepare", f.account)[@"ok"] isEqual:@YES]);
        assert([identityAccountAction(@"rollback", f.account)[@"ok"] isEqual:@YES]);
        NSDictionary* after = [f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
        assert(after.count == 1 && [after[@"NSWindow Frame LoopZ"] isEqual:@"later editor state"]);
    }
    {
        IdentityMaintenanceFixture f;
        f.legacyLogin = 0;
        f.account.legacyLoginKnown = [] {
            return false;
        };
        assert([identityAccountAction(@"prepare", f.account)[@"code"]
            isEqual:@"legacy-login-choice-required"]);
        assert(f.targetLogin == 0 && f.registrations == 0);
    }
    if (!targetIdentityBuild) {
        MaintenanceFixture f;
        assert([f.run()[@"ok"] isEqual:@YES]); // Matching legacy payload remains repairable.
        return;
    }
    {
        IdentityMaintenanceFixture f;
        f.registrationResult = 2;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-account-pending")
                throw AudioMaintenanceInterruption();
        };
        bool interrupted = false;
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
            interrupted = true;
        }
        assert(interrupted && f.targetLogin == 2 && f.stops == 0);
        f.targetLogin = 1; // Re-registering would STILL return 2: approval must survive.
        f.adapters.checkpoint = {};
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.registrations == 1 && f.targetLogin == 1);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started") {
                NSMutableDictionary* live = [[f.defaults
                    persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                    mutableCopy];
                live[@"NSWindow Frame LoopZ"] = @"concurrent editor write";
                [f.defaults
                    setPersistentDomain:live
                                forName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
            }
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert([[f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                [@"NSWindow Frame LoopZ"] isEqual:@"concurrent editor write"]);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [] {
            throw std::runtime_error("post-activation validation failed");
        };
        f.adapters.identityAccount = [&](NSString* action) -> NSDictionary* {
            if ([action isEqual:@"rollback"]) {
                f.assertLegacy(); // Mutation: rollback account before services must fail here.
                throw std::runtime_error("account rollback unavailable");
            }
            return identityAccountAction(action, f.account);
        };
        auto result = f.run(true);
        f.assertLegacy();
        assert([result[@"code"] isEqual:@"account-rollback-pending"]);
        assert([result[@"legacyServicesRestored"] isEqual:@YES]);
        assert(fs::exists(f.account.snapshot) &&
               !fs::exists(f.support / "identity-migration/context.plist"));
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started") {
                NSMutableDictionary* live = [[f.defaults
                    persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                    mutableCopy];
                live[@"savedMix"] = @{@"userChanged" : @YES};
                [f.defaults
                    setPersistentDomain:live
                                forName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
            }
        };
        f.adapters.validateGraph = [] {
            throw std::runtime_error("rollback after target preference edit");
        };
        assert([f.run(true)[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
        assert([f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                   [@"savedMix"][@"userChanged"]);
        assert(!fs::exists(f.account.snapshot) &&
               !fs::exists(f.support / "identity-migration/context.plist"));
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-committing") {
                fs::create_directory(
                    f.legacy); // A retirement digest fails; rollback can preserve this conflict.
                put(f.legacy / "external", "preserve me");
                f.failLegacyBootstrap = true;
            }
        };
        rejects([&] {
            f.run(true);
        });
        const auto context = f.support / "identity-migration/context.plist";
        assert([readPlist(context)[@"phase"] isEqual:@"identity-rolling-back"]);
        assert(![readPlist(context)[@"commitObserved"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-migration/maintenance.plist"));
        f.failLegacyBootstrap = false;
        f.adapters.checkpoint = {};
        assert([f.run(true)[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [] {
            throw std::runtime_error("post-activation failure");
        };
        f.emulateVirtualReload = true;
        f.currentDefault = @"com.lexasoft.loopz.device.fixture";
        auto result = f.run(true);
        assert([result[@"activationRequired"] isEqual:@YES] &&
               [result[@"audioReloadRequired"] isEqual:@YES]);
        assert(fs::exists(f.support / "activation-required.plist") &&
               fs::exists(f.support / "identity-rollback-reload.plist"));
        f.assertLegacy();
        const int activated = f.activations;
        assert([f.run()[@"activationRequired"] isEqual:@YES] && f.activations == activated);
        assert([f.run(true)[@"legacyReloadCompleted"] isEqual:@YES]);
        assert(f.activations == activated + 1 &&
               !fs::exists(f.support / "identity-rollback-reload.plist"));
        assert([f.currentDefault isEqual:@"com.lexasoft.loopz.device.fixture"]);
    }
    for (bool application : {false, true}) {
        IdentityMaintenanceFixture f(application);
        f.microphoneConsent = application;
        f.applicationConsent = !application;
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"consent-reprompt-expected"]);
        assert([result[@"preMigrationConsentRequired"] isEqual:@YES]);
        assert(f.stops == 0 && f.activations == 0 && f.registrations == 0);
        f.assertLegacy();
    }
    {
        IdentityMaintenanceFixture f;
        f.run();
        assert(f.stops == 0 && f.bootstraps == 0 && f.activations == 0 && f.registrations == 0);
    }
    {
        IdentityMaintenanceFixture f;
        writePlist(f.support / "maintenance-session.plist", @{@"stale" : @YES});
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "maintenance-session.plist"));
    }
    for (bool defaultsOnly : {false, true}) {
        IdentityMaintenanceFixture f;
        const auto other = f.root / "Users/other";
        const auto path =
            defaultsOnly
                ? other / "Library/Preferences/" LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE ".plist"
                : other / "Library/Application Support/LoopZ/routes.json";
        fs::create_directories(path.parent_path());
        const auto original = get(f.routes);
        put(path, defaultsOnly ? "legacy account state" : original);
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert(!result[@"deferredReason"]);
        assert(defaultsOnly ? get(path) == "legacy account state" : get(path) == original);
    }
    if (!IdentityMaintenanceFixture::deviceUidsDiffer) {
        // KEEP: the same routes-only dormant account with a failing post-activation validation.
        // The machine rolls back to the legacy install and the account's routes stay untouched.
        IdentityMaintenanceFixture f;
        const auto path = f.root / "Users/other/Library/Application Support/LoopZ/routes.json";
        fs::create_directories(path.parent_path());
        const auto original = get(f.routes);
        put(path, original);
        f.adapters.validateGraph = [] {
            throw std::runtime_error("post-activation failure");
        };
        assert([f.run(true)[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
        assert(get(path) == original);
    }
    for (bool routesOnly : {false, true}) {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) != "identity-user-started")
                return;
            if (!routesOnly) {
                const auto suite =
                    f.root / "Users/late/Library/Preferences/" LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE
                             ".plist";
                fs::create_directories(suite.parent_path());
                put(suite, "legacy account state");
                return;
            }
            const auto path = f.root / "Users/late/Library/Application Support/LoopZ/routes.json";
            fs::create_directories(path.parent_path());
            auto legacyGraph = decodeRouteDocumentJSON(get(f.routes));
            legacyGraph.devices[0].bindings[0].selector = "com.lexasoft.loopz.device.late";
            put(path, encodeRouteDocumentJSON(legacyGraph));
        };
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-file-commit-observed")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        [f.jobs removeAllObjects]; // A reboot: support/Session is not auto-loaded.
        f.loaded = false;
        f.adapters.checkpoint = {};
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.jobs[@"system/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON]);
        assert(f.jobs[@((std::string("gui/") + std::to_string(getuid()) +
                         "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION)
                            .c_str())]);
    }
    {
        IdentityMaintenanceFixture f;
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                                         .c_str())];
        f.loaded = false;
        fs::remove_all(f.job.parent_path());
        f.adapters.request = @{
            @"version" : @1,
            @"action" : @"migrate",
            @"loginChoice" : @"off",
            @"consentWaived" : @{@"microphone" : @YES}
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.bootstraps == 0);
        assert([f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                   [@"savedMix"]);
    }
    std::puts("identity review regressions passed");
}

void identityRereviewRegressions() {
    assert(!identityHelperRetirementAllowed(
        @{@"ok" : @YES,
          @"legacyReloadCompleted" : @YES,
          @"identityMigrated" : @NO}));
    assert(!identityHelperRetirementAllowed(
        @{@"ok" : @YES,
          @"identityMigrated" : @NO,
          @"targetIdentityVerified" : @YES}));
    assert(!identityHelperRetirementAllowed(@{@"ok" : @YES}));
    assert(!identityHelperRetirementAllowed(@{@"ok" : @YES, @"identityMigrated" : @YES}));
    assert(identityHelperRetirementAllowed(
        @{@"ok" : @YES,
          @"identityMigrated" : @YES,
          @"targetIdentityVerified" : @YES}));
    assert(!identityHelperRetirementAllowed(@{
        @"ok" : @YES,
        @"identityMigrated" : @YES,
        @"targetIdentityVerified" : @YES,
        @"identityMigrationPending" : @YES
    }));
    if (!targetIdentityBuild)
        return;
    {
        IdentityMaintenanceFixture f;
        f.adapters.migrateIdentity = false;
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"repair-payload-unavailable"]);
        assert(f.stops == 0 && f.activations == 0 && f.registrations == 0);
        assert(get(f.installedDriver / "binary") == "old-driver");
        f.assertLegacy();
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.validateGraph = [] {
            throw std::runtime_error("rollback for stale reload fixture");
        };
        assert([f.run(true)[@"audioReloadRequired"] isEqual:@YES]);
        f.adapters.migrateIdentity = false;
        auto off = f.run();
        assert([off[@"code"] isEqual:@"legacy-reload-recovery-required"]);
        const int activations = f.activations;
        put(f.installedDriver / "binary", "updated legacy driver");
        f.adapters.migrateIdentity = true;
        auto changed = f.run();
        assert([changed[@"code"] isEqual:@"legacy-reload-state-changed"]);
        assert(f.activations == activations &&
               fs::exists(f.support / "identity-rollback-reload.plist"));
        const auto snapshot = readPlist(f.support / "identity-rollback-reload.plist");
        auto verify = f.adapters.verify;
        f.adapters.verify = [&](const fs::path& path, NSString* identifier) {
            if (path == f.installedDriver)
                throw std::runtime_error("untrusted changed legacy driver");
            verify(path, identifier);
        };
        assert([f.run(true)[@"code"] isEqual:@"legacy-reload-state-changed"]);
        assert([readPlist(f.support / "identity-rollback-reload.plist") isEqual:snapshot]);
        assert(f.activations == activations);
        f.adapters.verify = verify;
        assert([f.run(true)[@"legacyReloadCompleted"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-rollback-reload.plist"));
    }
    for (bool journalPresent : {false, true}) {
        IdentityMaintenanceFixture f;
        if (journalPresent) {
            f.adapters.checkpoint = [](const char* phase) {
                if (std::string_view(phase) == "identity-file-commit-observed")
                    throw AudioMaintenanceInterruption();
            };
            try {
                f.run(true);
            } catch (const AudioMaintenanceInterruption&) {
            }
            f.adapters.checkpoint = {};
        } else {
            f.adapters.identityAccount = [&](NSString* action) -> NSDictionary* {
                if ([action isEqual:@"commit"])
                    return identityPending(@"legacy-login-retirement-pending", false);
                return identityAccountAction(action, f.account);
            };
            assert([f.run(true)[@"code"] isEqual:@"legacy-login-retirement-pending"]);
            f.adapters.identityAccount = [&](NSString* action) {
                return identityAccountAction(action, f.account);
            };
        }
        auto graph = decodeRouteDocumentJSON(get(f.routes));
        graph.devices[0].name = "User edited mix after commit";
        put(f.routes, encodeRouteDocumentJSON(graph));
        fs::copy_file(f.routes, f.routes.string() + ".backup",
                      fs::copy_options::overwrite_existing);
        NSDictionary* job = readPlist(f.job);
        NSData* xml = [NSPropertyListSerialization dataWithPropertyList:job
                                                                 format:NSPropertyListXMLFormat_v1_0
                                                                options:0
                                                                  error:nil];
        assert([xml writeToFile:@(f.job.c_str()) atomically:YES]);
        chmod(f.job.c_str(), 0600); // Same validated job, different mutable serialization.
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert([result[@"targetIdentityVerified"] isEqual:@YES]);
        assert(decodeRouteDocumentJSON(get(f.routes)).devices[0].name ==
               "User edited mix after commit");
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-file-commit-observed")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        f.adapters.checkpoint = {};
        [f.jobs removeAllObjects];
        f.loaded = false;
        // A successful bootstrap command is insufficient: launchd may not retain the job.
        f.adapters.command = [&](const auto& args, bool) {
            if (args[0] == "/bin/launchctl" && args[1] == "bootstrap")
                return SessionCommandResult{0, "fixture job vanished immediately"};
            return f.executeIdentity(args);
        };
        rejects([&] {
            f.run(true);
        });
        assert(fs::exists(f.support / "identity-migration/context.plist"));
        // A job that launchd lists after bootstrap is still checked against the
        // committed definition: a foreign program at the target label is rejected.
        f.adapters.command = [&](const auto& args, bool) {
            auto result = f.executeIdentity(args);
            if (args[0] == "/bin/launchctl" && args[1] == "bootstrap")
                for (NSString* label in f.jobs.allKeys)
                    if ([f.jobs[label][@"path"] isEqual:@(args[3].c_str())]) {
                        NSMutableDictionary* definition =
                            [f.jobs[label][@"definition"] mutableCopy];
                        NSMutableArray* arguments = [definition[@"ProgramArguments"] mutableCopy];
                        arguments[0] = @"/tmp/foreign-program";
                        definition[@"ProgramArguments"] = arguments;
                        f.jobs[label] =
                            @{@"path" : f.jobs[label][@"path"], @"definition" : definition};
                    }
            return result;
        };
        rejects([&] {
            f.run(true);
        });
        assert(fs::exists(f.support / "identity-migration/context.plist"));
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase).find("identity-file-prepared-") == 0)
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(f.stops == 0 && f.targetLogin == 1 && f.registrations == 1);
        f.adapters.checkpoint = {};
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.registrations == 1);
    }
    {
        IdentityMaintenanceFixture f;
        const auto orphan =
            f.support / "identity-migration/.maintenance-00000000-0000-0000-0000-000000000001";
        fs::create_directories(orphan);
        chmod(orphan.parent_path().c_str(), 0700);
        chmod(orphan.c_str(), 0700);
        put(orphan / "staged", "orphan");
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(orphan));
    }
    {
        IdentityMaintenanceFixture f;
        writePlist(f.support / "maintenance.plist", @{@"phase" : @"prepared"});
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"engine-location-recovery-required"]);
        assert([result[@"recoveryAction"] isEqual:@"run-compatible-legacy-repair"]);
        assert(f.stops == 0 && f.activations == 0);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-file-commit-observed")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        f.adapters.checkpoint = {};
        put(f.installedDriver / "binary", "changed root component");
        rejects([&] {
            f.run(true);
        });
        assert(fs::exists(f.support / "identity-migration/context.plist"));
    }
    for (bool noSession : {false, true}) {
        IdentityMaintenanceFixture f;
        if (noSession) {
            [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                          "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                                             .c_str())];
            f.loaded = false;
            fs::remove_all(f.job.parent_path());
            f.adapters.request = @{
                @"version" : @1,
                @"action" : @"migrate",
                @"loginChoice" : @"off",
                @"consentWaived" : @{@"microphone" : @YES}
            };
        }
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(fs::exists(f.support / "identity-account-receipts/home.plist"));
        assert([f.run()[@"ok"] isEqual:@YES]); // Single account converges.
    }
    {
        IdentityMaintenanceFixture f;
        f.addOtherAccount("A");
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                                         .c_str())];
        f.loaded = false;
        fs::remove_all(f.job.parent_path());
        const auto before = get(f.routes);
        auto pending = f.run(true);
        assert([pending[@"code"] isEqual:@"other-account-active"]);
        assert(get(f.routes) == before && !fs::exists(f.account.snapshot));
        assert(!fs::exists(f.support / "identity-account-data"));
        assert(!fs::exists(f.support / "identity-account-receipts/home.plist"));
        assert(f.registrations == 0 && f.activations == 0);
    }
    std::puts("identity re-review regressions passed");
}

void identityThirdReviewRegressions() {
    assert(!identityLoginSuppressed(false, true));
    assert(!identityLoginSuppressed(false, false));
    assert(identityLoginSuppressed(true, true));
    {
        IdentityMaintenanceFixture f;
        assert([identityAccountAction(@"prepare", f.account)[@"ok"] isEqual:@YES]);
        NSMutableDictionary* live = [[f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
            mutableCopy];
        live[@"savedMix"] = @{@"newerTargetChoice" : @YES};
        [f.defaults setPersistentDomain:live
                                forName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN];
        assert([identityAccountAction(@"prepare", f.account)[@"ok"] isEqual:@YES]);
        assert([identityAccountAction(@"rollback", f.account)[@"ok"] isEqual:@YES]);
        assert(!fs::exists(f.account.snapshot));
        assert([f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
                   [@"savedMix"][@"newerTargetChoice"]);
        assert([identityAccountAction(@"prepare", f.account)[@"ok"] isEqual:@YES]);
        assert([identityAccountAction(@"commit", f.account)[@"ok"] isEqual:@YES]);
        assert(!fs::exists(f.account.snapshot));
    }
    if (!targetIdentityBuild)
        return;
    for (bool fresh : {false, true}) {
        MaintenanceFixture f(false, fresh);
        f.adapters.migrateIdentity = true;
        if (!fresh) {
            fs::rename(f.legacy, f.preferred);
            writePlist(f.job, f.definition(f.preferred));
        }
        bool interrupted = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "prepared") {
                interrupted = true;
                throw AudioMaintenanceInterruption();
            }
        };
        try {
            f.run();
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(interrupted && fs::exists(f.support / "maintenance.plist"));
        assert([readPlist(f.support / "maintenance-session.plist")[@"transactionKind"]
            isEqual:@"audio-repair"]);
        f.adapters.checkpoint = {};
        assert([f.run()[@"ok"] isEqual:@YES]);
    }
    for (int anomaly : {0, 1, 2, 3}) {
        IdentityMaintenanceFixture f;
        if (anomaly == 0)
            fs::create_symlink(f.root / "missing", f.root / "Users/odd");
        if (anomaly == 1) {
            fs::remove_all(f.root / "Users");
            put(f.root / "Users", "unreadable account inventory");
        }
        if (anomaly == 2 || anomaly == 3) {
            const auto path =
                f.root / "Users/bad/Library/Application Support/LoopZ/Session/engine.plist";
            fs::create_directories(path.parent_path());
            if (anomaly == 2)
                put(path, "malformed job");
            else
                writePlist(path, f.definition(f.legacy)); // target label, non-preferred Engine
        }
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert([result[@"identityAccountScanWarnings"] count] > 0);
    }
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        const auto restored =
            f.root / "Users/restored/Library/Preferences/" LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE
                     ".plist";
        fs::create_directories(restored.parent_path());
        put(restored, "legacy restored account");
        assert([f.run()[@"ok"] isEqual:@YES]); // target Repair ignores unrelated legacy data
    }
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        // C is this console account, with no job and restored legacy data on a target machine.
        [f.jobs removeAllObjects];
        f.loaded = false;
        fs::remove_all(f.job.parent_path());
        fs::remove(f.support / "identity-account-receipts/home.plist");
        const auto defaults =
            f.root / "home/Library/Preferences/" LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE ".plist";
        fs::create_directories(defaults.parent_path());
        put(defaults, "restored legacy defaults");
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"account-finish-required"]);
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-account-receipts/home.plist"));
    }
    for (bool crash : {false, true}) {
        IdentityMaintenanceFixture f;
        const auto original = get(f.routes);
        std::string edited;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started") {
                auto graph = decodeRouteDocumentJSON(get(f.routes));
                graph.devices[0].name = "Newer user edit";
                edited = encodeRouteDocumentJSON(graph);
                put(f.routes, edited);
                put(f.routes.string() + ".backup", edited);
                NSDictionary* job = readPlist(f.job);
                NSData* xml =
                    [NSPropertyListSerialization dataWithPropertyList:job
                                                               format:NSPropertyListXMLFormat_v1_0
                                                              options:0
                                                                error:nil];
                assert([xml writeToFile:@(f.job.c_str()) atomically:YES]);
                chmod(f.job.c_str(), 0600);
                if (crash)
                    throw AudioMaintenanceInterruption();
                throw std::runtime_error("force rollback after user saved");
            }
        };
        NSDictionary* result = nil;
        if (crash) {
            try {
                f.run(true);
            } catch (const AudioMaintenanceInterruption&) {
            }
            f.adapters.checkpoint = {};
            result = f.run(true);
        } else
            result = f.run(true);
        f.assertLegacy();
        assert([result[@"audioReloadRequired"] isEqual:@YES]);
        assert(get(f.routes) == original);
        size_t preserved = 0;
        for (const auto& dir : {f.routes.parent_path(), f.job.parent_path()})
            for (const auto& file : fs::directory_iterator(dir))
                if (file.path().filename().string().find(".identity-edit-") != std::string::npos) {
                    ++preserved;
                    if (file.path().filename().string().find("routes.json") == 0)
                        assert(get(file.path()) == edited);
                }
        assert(preserved == 3);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-promoted") {
                put(f.support / "loopz-config", "immutable conflict");
                throw std::runtime_error("force rollback with root conflict");
            }
        };
        rejects([&] {
            f.run(true);
        });
        f.assertLegacy(); // service restoration is attempted despite the file rollback error
    }
    {
        IdentityMaintenanceFixture f;
        f.registrationResult = 2;
        assert([f.run(true)[@"code"] isEqual:@"login-item-approval-required"]);
        f.targetLogin = 1;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-prepared")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(f.stops == 0 && f.registrations == 1);
        f.adapters.checkpoint = {};
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(f.registrations == 1);
    }
    for (bool journalPresent : {false, true}) {
        IdentityMaintenanceFixture f;
        if (journalPresent) {
            f.adapters.checkpoint = [](const char* phase) {
                if (std::string_view(phase) == "identity-file-commit-observed")
                    throw AudioMaintenanceInterruption();
            };
            try {
                f.run(true);
            } catch (const AudioMaintenanceInterruption&) {
            }
            f.adapters.checkpoint = {};
        } else {
            f.adapters.identityAccount = [&](NSString* action) -> NSDictionary* {
                if ([action isEqual:@"commit"])
                    return identityPending(@"login-item-approval-required", false);
                return identityAccountAction(action, f.account);
            };
            assert([f.run(true)[@"code"] isEqual:@"login-item-approval-required"]);
        }
        fs::create_directories(f.legacy);
        put(f.legacy / "recreated", "new user bundle");
        fs::remove(f.job);
        f.adapters.identityAccount = [&](NSString* action) {
            return identityAccountAction(action, f.account);
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(get(f.legacy / "recreated") == "new user bundle" && fs::exists(f.job));
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-promoted")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(f.activations == 0);
        [f.jobs removeAllObjects];
        f.loaded = false;
        f.adapters.checkpoint = {};
        auto result = f.run(true);
        assert([result[@"audioReloadRequired"] isEqual:@YES]);
        assert(fs::exists(f.support / "identity-rollback-reload.plist"));
    }
    {
        IdentityMaintenanceFixture f;
        f.addLegacyBridge();
        fs::remove(f.oldDaemon);
        fs::remove(f.support / "loopz-broker");
        [f.jobs removeObjectForKey:@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL];
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                                         .c_str())];
        f.loaded = false;
        fs::remove_all(f.job.parent_path());
        f.adapters.request = @{
            @"version" : @1,
            @"action" : @"migrate",
            @"loginChoice" : @"off",
            @"consentWaived" : @{@"microphone" : @YES}
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
    }
    std::puts("identity third-review regressions passed");
}

// WP4a regressions exercise the production helper with private filesystem and
// launchd/signature adapters. No installed services or audio devices are used.
void identityMachineFirstRegressions() {
    if (!targetIdentityBuild)
        return;
    // A subsequent target update renews machine proof, including a crash between
    // its committed journal and the renewed receipt. It must remain ordinary Repair.
    for (bool interrupt : {false, true}) {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMachineMigrated"] isEqual:@YES]);
        put(f.payload / "loopz-config", "next signed target config");
        bool hit = false;
        if (interrupt)
            f.adapters.checkpoint = [&](const char* phase) {
                if (std::string_view(phase) == "target-repair-committed-before-receipt") {
                    hit = true;
                    throw AudioMaintenanceInterruption();
                }
            };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(hit == interrupt);
        f.adapters.checkpoint = {};
        auto result = f.run(true);
        assert([result[@"ok"] isEqual:@YES]);
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert(get(f.support / "loopz-config") == "next signed target config");
        assert(!fs::exists(f.support / "maintenance.plist"));
    }
    // A damaged target file invalidates status proof without preventing Repair.
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMachineMigrated"] isEqual:@YES]);
        put(f.installedDriver / "binary", "damaged target driver");
        auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.installedDriver && get(path / "binary") == "damaged target driver")
                throw std::runtime_error("invalid installed target signature");
            verify(path, identifier);
        };
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "snapshot")
                assert([audioMaintenanceIdentityStatus()[@"identityMachineMigrated"] isEqual:@NO]);
        };
        auto result = f.run(true);
        assert([result[@"ok"] isEqual:@YES]);
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert(get(f.installedDriver / "binary") == "new-driver");
    }
    // W9: special files in every other-account input must never block open().
    for (const auto* leaf : {"Session/engine.plist", "routes.json", "routes.json.backup"}) {
        IdentityMaintenanceFixture f;
        const auto path = f.root / "Users/fifo/Library/Application Support/LoopZ" / leaf;
        fs::create_directories(path.parent_path());
        assert(!mkfifo(path.c_str(), 0600));
        const auto before = std::chrono::steady_clock::now();
        auto result = f.run(true);
        assert(std::chrono::steady_clock::now() - before < std::chrono::seconds(5));
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert([result[@"identityAccountScanWarnings"] count] > 0);
        assert(fs::is_fifo(fs::symlink_status(path)));
    }
    // Dormant jobs never block; neither the job nor the other account's graph changes.
    {
        IdentityMaintenanceFixture f;
        const auto job = f.addOtherAccount("dormant", false);
        const auto before = get(job);
        const auto graph = job.parent_path().parent_path() / "routes.json";
        put(graph, get(f.routes));
        const auto graphBefore = get(graph);
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert([result[@"otherAccountsLegacyDormant"] containsObject:@"dormant"]);
        assert(get(job) == before && get(graph) == graphBefore);
    }
    // A running process counts even without a loaded legacy job or a job file.
    {
        IdentityMaintenanceFixture f;
        fs::create_directories(f.root / "Users/process");
        f.adapters.identitySources.processes = [] {
            return std::vector<pid_t>{123};
        };
        f.adapters.identitySources.processOwner = [](pid_t) -> std::optional<uid_t> {
            return getuid() + 1;
        };
        f.adapters.identitySources.legacyProcess = [](pid_t) {
            return true;
        };
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"other-account-active"]);
        assert([result[@"otherAccountsLegacyActive"] containsObject:@"process"]);
        assert(f.activations == 0 && f.stops == 0);
    }
    // W4: a second account becoming live after promotion is caught before activation.
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-brokers-stopped")
                f.addOtherAccount("late");
        };
        auto result = f.run(true);
        assert(![result[@"identityMigrated"] isEqual:@YES]);
        assert(f.activations == 0);
        assert(!fs::exists(f.support / "identity-rollback-reload.plist"));
        assert(!fs::exists(f.support / "activation-required.plist"));
        assert(![result[@"activationRequired"] isEqual:@YES]);
        f.assertLegacy();
    }
    // The second check still catches a live account arriving after activation.
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started")
                f.addOtherAccount("late");
        };
        auto result = f.run(true);
        assert([result[@"activationRequired"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
        f.assertLegacy();
    }
    // W2: a committed journal without commitObserved must be verified against
    // its original new hashes, before either kind of receipt can be published.
    {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-file-committed-before-observed") {
                assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
                throw AudioMaintenanceInterruption();
            }
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
        assert(!fs::exists(f.support / "identity-account-receipts/home.plist"));
        put(f.installedDriver / "binary", "corrupted after commit");
        f.adapters.checkpoint = {};
        rejects([&] {
            f.run(true);
        });
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
        assert(!fs::exists(f.support / "identity-account-receipts/home.plist"));
    }
    // Receipt validation rejects missing proof, bad digests and bad signatures.
    for (int invalid : {0, 1, 2}) {
        IdentityMaintenanceFixture f;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-snapshot")
                assert([audioMaintenanceIdentityStatus()[@"identityMachineMigrated"] isEqual:@NO]);
            if (std::string_view(phase) != "identity-machine-receipt")
                return;
            assert([audioMaintenanceIdentityStatus()[@"identityMachineMigrated"] isEqual:@YES]);
            const auto receipt = f.support / "identity-machine-receipt.plist";
            if (invalid == 0)
                fs::remove(receipt);
            if (invalid == 1)
                put(f.installedDriver / "binary", "changed digest");
            if (invalid == 2) {
                auto verify = f.adapters.verify;
                f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
                    if (path == f.preferred)
                        throw std::runtime_error("invalid target signature");
                    verify(path, identifier);
                };
            }
            assert([audioMaintenanceIdentityStatus()[@"identityMachineMigrated"] isEqual:@NO]);
            throw AudioMaintenanceInterruption();
        };
        bool interrupted = false;
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
            interrupted = true;
        }
        assert(interrupted);
    }
    // Another account may finish the root boundary after either receipt checkpoint.
    for (const auto* interrupted : {"identity-machine-receipt", "identity-machine-committed"}) {
        IdentityMaintenanceFixture f;
        const auto other = f.addOtherAccount("B", false);
        const auto before = get(other);
        bool hit = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == interrupted) {
                hit = true;
                throw AudioMaintenanceInterruption();
            }
        };
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(hit);
        f.adapters.checkpoint = {};
        f.adapters.accountName = "B";
        auto result = f.run();
        assert([result[@"code"] isEqual:@"account-finish-required"]);
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-migration/context.plist"));
        assert(!fs::exists(f.support / "identity-migration/maintenance.plist"));
        assert(get(other) == before);
        f.adapters.accountName.clear();
        assert([f.run()[@"identityMigrated"] isEqual:@YES]);
    }
    // W1: post-commit account failures release the root context and preserve
    // durable account work, while proof remains available to every other account.
    for (bool receiptFailure : {false, true}) {
        IdentityMaintenanceFixture f;
        const auto otherJob = f.addOtherAccount("B", false);
        const auto otherBytes = get(otherJob);
        if (receiptFailure) {
            fs::create_directories(f.support / "identity-account-receipts/home.plist");
        } else {
            f.adapters.identityAccount = [&](NSString* action) -> NSDictionary* {
                if ([action isEqual:@"commit"])
                    return identityPending(@"legacy-login-retirement-pending", false);
                return identityAccountAction(action, f.account);
            };
        }
        auto result = f.run(true);
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-migration/context.plist"));
        assert(!identityLoginSuppressed(fs::exists(f.support / "identity-migration/context.plist"),
                                        true));
        assert(fs::exists(f.support / "identity-account-finalization/home.plist"));
        assert(!fs::is_regular_file(f.support / "identity-account-receipts/home.plist"));
        const auto activated = f.activations;
        f.adapters.accountName = "B";
        // W6: B's inert legacy job points to the retired Engine; repeated requests
        // must ask for account finish, never verify it as a legacy installation.
        for (int retry = 0; retry < 2; ++retry) {
            auto pending = f.run(true);
            assert([pending[@"code"] isEqual:@"account-finish-required"]);
            assert([pending[@"identityMachineMigrated"] isEqual:@YES]);
            assert(get(otherJob) == otherBytes && f.activations == activated);
        }
        f.adapters.accountName.clear();
        if (receiptFailure)
            fs::remove_all(f.support / "identity-account-receipts/home.plist");
        f.adapters.identityAccount = [&](NSString* action) {
            return identityAccountAction(action, f.account);
        };
        assert([f.run()[@"identityMigrated"] isEqual:@YES]);
        assert(fs::is_regular_file(f.support / "identity-account-receipts/home.plist"));
        assert(!fs::exists(f.support / "identity-account-finalization/home.plist"));
    }
    // Forward-only accepts absent or incomplete originals, keeps mixes, and
    // still rejects an Engine that is present but fails its exact signature.
    for (bool incomplete : {false, true}) {
        IdentityMaintenanceFixture f;
        const auto routes = get(f.routes);
        if (incomplete)
            fs::remove(f.legacy / "Contents/MacOS/LoopZ Engine");
        else
            fs::remove_all(f.legacy);
        auto pending = f.run();
        assert([pending[@"forwardOnly"] isEqual:@YES]);
        assert([pending[@"activationRequired"] isEqual:@YES]);
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert([result[@"forwardOnly"] isEqual:@YES]);
        assert(decodeRouteDocumentJSON(get(f.routes)).devices[0].id ==
               decodeRouteDocumentJSON(routes).devices[0].id);
        assert(decodeRouteDocumentJSON(get(f.routes)).devices[0].bindings[0].selector ==
               LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX "old");
    }
    {
        IdentityMaintenanceFixture f;
        const auto before = get(f.routes);
        fs::remove_all(f.legacy);
        f.adapters.validateGraph = [] {
            throw std::runtime_error("forward-only validation fault");
        };
        f.adapters.command = [&](const auto& args, bool) {
            if (args[0] == "/bin/launchctl" && args[1] == "bootstrap" &&
                args[2].find("gui/") == 0 &&
                [readPlist(args[3])[@"Label"] isEqual:@LOOPZ_ID_LEGACY_SESSION_JOB_LABEL])
                throw std::runtime_error("cannot bootstrap absent original Engine");
            return f.executeIdentity(args);
        };
        auto pending = f.run(true);
        assert([pending[@"activationRequired"] isEqual:@YES]);
        assert(!fs::exists(f.legacy) && get(f.routes) == before);
        assert(!fs::exists(f.support / "identity-migration/context.plist"));
        assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
    }
    {
        IdentityMaintenanceFixture f;
        auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.legacy)
                throw std::runtime_error("present untrusted legacy Engine");
            verify(path, identifier);
        };
        rejects([&] {
            f.run(true);
        });
        assert(f.activations == 0 && f.stops == 0);
    }
    std::puts("identity machine-first regressions passed");
}

void identityOpusReviewRegressions() {
    // R5: cheap probes neither own busy nor wait for an in-flight request.
    for (bool inFlight : {false, true}) {
        std::atomic<bool> busy{inFlight};
        auto probe = audioMaintenanceRequestAdmission("status", busy);
        assert([probe[@"ok"] isEqual:@YES] && [probe[@"protocolVersion"] isEqual:@1]);
        assert(!probe[@"identityMachineMigrated"] && busy.load() == inFlight);
        auto update = audioMaintenanceRequestAdmission("update", busy);
        if (!inFlight)
            assert(!update && busy.load());
        else
            assert([update[@"code"] isEqual:@"audio-maintenance-busy"]);
    }
    if (!targetIdentityBuild)
        return;
    // R1: a newly-created account is not a legacy account. KEEP makes an
    // otherwise legacy-looking routes-only account already compatible.
    for (int kind : {0, 1, 2, 3}) {
        IdentityMaintenanceFixture f;
        NSDictionary* oldJob = readPlist(f.job);
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        const auto home = f.root / "Users/new";
        const auto data = home / "Library/Application Support/LoopZ";
        fs::create_directories(data);
        if (kind == 1) {
            const auto prefs = home / "Library/Preferences";
            fs::create_directories(prefs);
            put(prefs / LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE ".plist", "legacy defaults");
        }
        if (kind == 2)
            put(data / "routes.json", get(f.routes));
        if (kind == 3) {
            fs::create_directories(data / "Session");
            writePlist(data / "Session/engine.plist", oldJob);
        }
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION)
                                         .c_str())];
        f.loaded = false;
        f.adapters.accountName = "new";
        for (int retry = 0; retry < 2; ++retry) {
            auto result = f.run(true);
            if (kind == 1 || kind == 3)
                assert([result[@"code"] isEqual:@"account-finish-required"]);
            else {
                assert([result[@"ok"] isEqual:@YES]);
                assert(![result[@"code"] isEqual:@"account-finish-required"]);
            }
        }
        assert(!fs::exists(f.support / "identity-account-receipts/new.plist"));
    }
    // R3: account names and home paths are directory-service data, not /Users
    // basename guesses. Loaded jobs block under either alternate layout.
    for (bool outside : {false, true}) {
        IdentityMaintenanceFixture f;
        const auto home = f.root / (outside ? "external/short" : "Users/different-folder");
        fs::create_directories(home / "Library/Application Support/LoopZ/Session");
        writePlist(home / "Library/Application Support/LoopZ/Session/engine.plist",
                   readPlist(f.job));
        f.adapters.identitySources.accounts = [=] {
            return std::vector<IdentityMaintenanceAccount>{{getuid() + 1, "short", home}};
        };
        f.addJob("gui/" + std::to_string(getuid() + 1) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL,
                 home / "Library/Application Support/LoopZ/Session/engine.plist", readPlist(f.job));
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"other-account-active"]);
        assert([result[@"otherAccountsLegacyActive"] containsObject:@"short"]);
        assert(f.stops == 0 && f.activations == 0);
    }
    // A UID discovered only in the global process list is looked up and has
    // its live code checked through the same pipeline production uses.
    for (int failure : {-1, 0, 1, 2, 3, 4, 5}) {
        IdentityMaintenanceFixture f;
        int signatures = 0, lookups = 0;
        f.adapters.identitySources.accounts = [=] {
            if (failure == 0)
                throw std::runtime_error("directory service unavailable");
            return std::vector<IdentityMaintenanceAccount>{};
        };
        f.adapters.identitySources.processes = [=] {
            if (failure == 1)
                throw std::runtime_error("proc_listpids unavailable");
            return std::vector<pid_t>{123};
        };
        f.adapters.identitySources.processOwner = [=](pid_t) -> std::optional<uid_t> {
            if (failure == 2)
                throw std::runtime_error("proc_pidinfo unavailable");
            return getuid() + 7;
        };
        f.adapters.identitySources.account =
            [&](uid_t uid) -> std::optional<IdentityMaintenanceAccount> {
            ++lookups;
            if (failure == 3)
                return std::nullopt;
            return IdentityMaintenanceAccount{uid, "remote", f.root / "outside/remote"};
        };
        f.adapters.identitySources.legacyProcess = [&](pid_t) {
            ++signatures;
            if (failure == 4)
                throw std::runtime_error("SecCode unavailable");
            return failure != 5;
        };
        auto result = f.run(true);
        if (failure == -1) {
            assert([result[@"code"] isEqual:@"other-account-active"]);
            assert([result[@"otherAccountsLegacyActive"] containsObject:@"remote"]);
            assert(signatures == 1 && lookups == 1);
        } else if (failure == 5) {
            assert([result[@"identityMigrated"] isEqual:@YES]);
            assert(signatures > 0 && lookups > 0);
        } else {
            assert([result[@"code"] isEqual:@"identity-account-scan-unavailable"]);
            assert(f.stops == 0 && f.activations == 0 && !fs::exists(f.account.snapshot));
        }
    }
    // R4: damaged target roots can be repaired without modifying or starting
    // the dormant account's legacy job/data; account finish remains WP4b.
    {
        IdentityMaintenanceFixture f;
        NSDictionary* oldJob = readPlist(f.job);
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION)
                                         .c_str())];
        f.loaded = false;
        writePlist(f.job, oldJob);
        const auto job = get(f.job), routes = get(f.routes);
        put(f.installedDriver / "binary", "damaged driver");
        auto result = f.run(true);
        assert([result[@"audioRepairCompleted"] isEqual:@YES]);
        assert([result[@"code"] isEqual:@"account-finish-required"]);
        assert([result[@"identityMachineMigrated"] isEqual:@YES]);
        assert(get(f.job) == job && get(f.routes) == routes);
        assert(get(f.installedDriver / "binary") == "new-driver");
    }
    // A manual exact-legacy reinstall supersedes stale historical proof.
    {
        IdentityMaintenanceFixture f;
        NSDictionary* oldJob = readPlist(f.job);
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        fs::remove_all(f.preferred);
        fs::create_directories(f.legacy / "Contents/MacOS");
        put(f.legacy / "Contents/MacOS/LoopZ Engine", "old-engine");
        chmod((f.legacy / "Contents/MacOS/LoopZ Engine").c_str(), 0755);
        put(f.installedDriver / "binary", "old-driver");
        fs::remove(f.root / "LaunchDaemons/" LOOPZ_ID_TARGET_LAUNCHD_PLISTS_ROUTING_DAEMON);
        writePlist(f.oldDaemon, f.daemonDefinition(true));
        writePlist(f.job, oldJob);
        [f.jobs removeAllObjects];
        f.addJob("system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL, f.oldDaemon,
                 f.daemonDefinition(true));
        f.addJob("gui/" + std::to_string(getuid()) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL, f.job,
                 oldJob);
        f.legacyLogin = 1;
        f.targetLogin = 0;
        f.loaded = true;
        auto result = f.run(true);
        assert([result[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.oldDaemon));
        assert(get(f.installedDriver / "binary") == "new-driver");
    }
    // R6: a missing job Engine does not exempt a different present original
    // from its exact legacy signature check.
    for (bool missing : {false, true}) {
        IdentityMaintenanceFixture f;
        NSMutableDictionary* job = [readPlist(f.job) mutableCopy];
        NSMutableArray* args = [job[@"ProgramArguments"] mutableCopy];
        args[0] = @((f.preferred / "Contents/MacOS/LoopZ Engine").c_str());
        job[@"ProgramArguments"] = args;
        writePlist(f.job, job);
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL)
                                         .c_str())];
        f.loaded = false;
        if (!missing)
            fs::copy(f.legacy, f.preferred, fs::copy_options::recursive);
        int checks = 0;
        auto verify = f.adapters.verify;
        f.adapters.verify = [&](const auto& path, NSString* identifier) {
            if (path == f.legacy && [identifier isEqual:@LOOPZ_ID_LEGACY_ENGINE]) {
                ++checks;
                throw std::runtime_error("untrusted retained original");
            }
            verify(path, identifier);
        };
        rejects([&] {
            f.run(true);
        });
        assert(checks == 1 && f.stops == 0 && f.activations == 0);
    }
    // R7: a transient failure after observing file commit retains proof and
    // converges on the initiating account's next recovery request.
    {
        IdentityMaintenanceFixture f;
        bool hit = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (!hit && std::string_view(phase) == "identity-machine-receipt-writing") {
                hit = true;
                assert([readPlist(f.support / "identity-migration/context.plist")[@"commitObserved"]
                    isEqual:@YES]);
                assert(!fs::exists(f.support / "identity-machine-receipt.plist"));
                throw std::runtime_error("transient receipt publication fault");
            }
        };
        rejects([&] {
            f.run(true);
        });
        assert(hit && fs::exists(f.support / "identity-migration/context.plist"));
        assert(get(f.installedDriver / "binary") == "new-driver");
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(!fs::exists(f.support / "identity-migration/context.plist"));
        assert(fs::exists(f.support / "identity-machine-receipt.plist"));
        assert(!fs::exists(f.support / "identity-rollback-reload.plist"));
    }
    std::puts("identity Opus review regressions passed");
}

void identitySecondReviewRegressions() {
    if (!targetIdentityBuild)
        return;
    // R1: diagnostic copied from this Mac's read-only launchctl probe, with
    // the UID substituted for the private fixture account.
    for (bool missingDomain : {true, false}) {
        IdentityMaintenanceFixture f;
        f.addOtherAccount("signed-out", false);
        const auto other =
            "gui/" + std::to_string(getuid() + 1) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL;
        f.adapters.command = [&](const auto& args, bool) {
            if (args[0] == "/bin/launchctl" && args[1] == "print" && args[2] == other)
                return SessionCommandResult{
                    112, missingDomain ? "Bad request.\nCould not find domain for user gui: " +
                                             std::to_string(getuid() + 1) + "\n"
                                       : "Bad request.\nUnrecognized bootstrap failure\n"};
            return f.executeIdentity(args);
        };
        auto result = f.run(true);
        if (missingDomain)
            assert([result[@"identityMigrated"] isEqual:@YES]);
        else {
            assert([result[@"code"] isEqual:@"identity-account-scan-unavailable"]);
            assert(f.stops == 0 && f.activations == 0);
        }
    }
    // Corrupt/special inventory is not proof of inactivity. Check its GUI job
    // before treating the account as dormant, even if no Engine PID was seen.
    {
        IdentityMaintenanceFixture f;
        const auto job = f.addOtherAccount("unreadable-active", true);
        put(job, "malformed legacy session definition");
        auto result = f.run(true);
        assert([result[@"code"] isEqual:@"other-account-active"]);
        assert(f.stops == 0 && f.activations == 0);
    }
    // R2: unrelated live processes never reach strict Security validation.
    for (const auto* diagnostic : {"errSecCSStaticCodeChanged", "invalid dynamic signature"}) {
        IdentityMaintenanceFixture f;
        f.adapters.identitySources.processes = [] {
            return std::vector<pid_t>{123};
        };
        f.adapters.identitySources.processOwner = [](pid_t) -> std::optional<uid_t> {
            return getuid() + 1;
        };
        f.adapters.identitySources.account =
            [&](uid_t uid) -> std::optional<IdentityMaintenanceAccount> {
            return IdentityMaintenanceAccount{uid, "unrelated", f.root / "Users/unrelated"};
        };
        int candidates = 0, signatures = 0;
        f.adapters.identitySources.processCandidate = [&](pid_t) {
            ++candidates;
            return false;
        };
        f.adapters.identitySources.legacyProcess = [&](pid_t) -> bool {
            ++signatures;
            throw std::runtime_error(diagnostic);
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(candidates > 0 && signatures == 0);
    }
    // R3: proof renewal failure after ordinary commit does not pin a completed
    // journal or claim verified migration. A later ordinary Repair remains usable.
    {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        bool failProof = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "target-repair-committed-before-receipt")
                failProof = true;
        };
        auto verify = f.adapters.verify;
        f.adapters.verify = [&](const auto& path, NSString* identifier) {
            if (failProof && path == f.preferred) {
                failProof = false;
                throw std::runtime_error("transient proof validation failure");
            }
            verify(path, identifier);
        };
        auto result = f.run(true);
        assert([result[@"ok"] isEqual:@YES]);
        assert([result[@"identityMachineMigrated"] isEqual:@NO]);
        assert(!fs::exists(f.support / "maintenance.plist") &&
               !fs::exists(f.support / "maintenance-session.plist"));
        f.adapters.checkpoint = {};
        assert([f.run(true)[@"identityMachineMigrated"] isEqual:@YES]);
    }
    // WP4c retires trusted legacy debris with its own recovery plan, then renews
    // ordinary target proof without leaving a journal.
    for (bool plistDebris : {false, true}) {
        IdentityMaintenanceFixture f;
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        if (plistDebris)
            writePlist(f.oldDaemon, f.daemonDefinition(true));
        else
            put(f.support / "loopz-broker", "retained legacy broker");
        auto verify = f.adapters.verify;
        f.adapters.verify = [&, verify](const auto& path, NSString* identifier) {
            if (path == f.installedDriver && [identifier isEqual:@LOOPZ_ID_LEGACY_DRIVER])
                throw std::runtime_error("installed driver is target, not legacy");
            verify(path, identifier);
        };
        for (int retry = 0; retry < 2; ++retry) {
            auto result = f.run(true);
            assert([result[@"ok"] isEqual:@YES]);
            assert([result[@"identityMachineMigrated"] isEqual:@YES]);
            assert(!fs::exists(f.oldDaemon) && !fs::exists(f.support / "loopz-broker"));
            assert(!fs::exists(f.support / "maintenance.plist") &&
                   !fs::exists(f.support / "maintenance-session.plist"));
        }
    }
    // Stale target definition and even a loaded known target job left by an
    // old application reinstall are handled inside the identity stop/rollback plan.
    for (bool rollback : {false, true}) {
        IdentityMaintenanceFixture f;
        NSDictionary* oldJob = readPlist(f.job);
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        fs::create_directories(f.legacy / "Contents/MacOS");
        put(f.legacy / "Contents/MacOS/LoopZ Engine", "old-engine");
        chmod((f.legacy / "Contents/MacOS/LoopZ Engine").c_str(), 0755);
        put(f.installedDriver / "binary", "old-driver");
        writePlist(f.oldDaemon, f.daemonDefinition(true));
        writePlist(f.job, oldJob);
        [f.jobs removeObjectForKey:@((std::string("gui/") + std::to_string(getuid()) +
                                      "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION)
                                         .c_str())];
        f.addJob("system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL, f.oldDaemon,
                 f.daemonDefinition(true));
        f.addJob("gui/" + std::to_string(getuid()) + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL, f.job,
                 oldJob);
        f.legacyLogin = 1;
        f.targetLogin = 0;
        f.loaded = true;
        if (rollback)
            f.adapters.validateGraph = [] {
                throw std::runtime_error("mixed-set validation fault");
            };
        auto result = f.run(true);
        if (!rollback) {
            assert([result[@"identityMigrated"] isEqual:@YES]);
            assert(!fs::exists(f.oldDaemon) &&
                   !f.jobs[@"system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL]);
            assert([f.run(true)[@"ok"] isEqual:@YES]);
        } else {
            assert([result[@"activationRequired"] isEqual:@YES]);
            assert(fs::exists(f.oldDaemon) &&
                   f.jobs[@"system/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON]);
        }
    }
    // R4: directory-bound inventories do not spawn a launchctl command for
    // every UID. Only an on-disk legacy session job needs a GUI lookup.
    for (bool homesExist : {false, true}) {
        IdentityMaintenanceFixture f;
        std::vector<IdentityMaintenanceAccount> users;
        for (int index = 0; index < 100; ++index) {
            const auto home = f.root / "directory-users" / std::to_string(index);
            if (homesExist)
                fs::create_directories(home);
            users.push_back(
                {getuid() + 1 + static_cast<uid_t>(index), "user" + std::to_string(index), home});
        }
        f.adapters.identitySources.accounts = [=] {
            return users;
        };
        int lookups = 0;
        f.adapters.command = [&](const auto& args, bool) {
            if (args[0] == "/bin/launchctl" && args[1] == "print" && args[2].find("gui/") == 0 &&
                args[2].find("gui/" + std::to_string(getuid()) + "/") != 0)
                ++lookups;
            return f.executeIdentity(args);
        };
        assert([f.run(true)[@"identityMigrated"] isEqual:@YES]);
        assert(lookups == 0);
    }
    std::puts("identity second-review regressions passed");
}

NSDictionary* identityPythonFixture(std::string_view scenario) {
    if (!targetIdentityBuild)
        return @{@"targetBuild" : @NO, @"productionGate" : @(kMigrateIdentity)};
    IdentityMaintenanceFixture f;
    const auto originalRoutes = get(f.routes);
    NSDictionary* result = nil;
    if (scenario == "approval")
        f.registrationResult = 2;
    if (scenario == "consent-denied" || scenario == "consent-not-determined") {
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-promoted")
                f.baseline = scenario == "consent-denied" ? @"denied" : @"not-determined";
        };
    }
    if (scenario == "other-account") {
        f.addOtherAccount();
    }
    if (scenario == "rollback")
        f.adapters.validateGraph = [] {
            throw std::runtime_error("fixture graph failure");
        };
    if (scenario == "gate-off")
        f.adapters.migrateIdentity = false;
    if (scenario == "tampered")
        f.foreignArguments = true;
    if (scenario == "interrupted") {
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-file-backed-up-5")
                throw AudioMaintenanceInterruption();
        };
        bool interrupted = false;
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
            interrupted = true;
        }
        assert(interrupted);
        f.adapters.checkpoint = {};
    }
    if (scenario != "happy" && scenario != "rerun" && scenario != "approval" &&
        scenario != "consent-denied" && scenario != "consent-not-determined" &&
        scenario != "other-account" && scenario != "rollback" && scenario != "gate-off" &&
        scenario != "tampered" && scenario != "interrupted")
        throw std::runtime_error("Unknown identity fixture scenario");
    bool refused = false;
    try {
        result = f.run(scenario != "gate-off");
        if (scenario == "rerun")
            result = f.run();
    } catch (const std::runtime_error&) {
        refused = true;
        result = @{@"ok" : @NO};
    }
    NSMutableArray* phases = [NSMutableArray array];
    for (const auto& phase : f.phases)
        [phases addObject:@(phase.c_str())];
    return @{
        @"targetBuild" : @YES,
        @"productionGate" : @(kMigrateIdentity),
        @"result" : result,
        @"refused" : @(refused),
        @"legacyBundle" : @(fs::exists(f.legacy)),
        @"legacyJob" : @(fs::exists(f.oldDaemon)),
        @"legacyLogin" : @(f.legacyLogin),
        @"targetLogin" : @(f.targetLogin),
        @"driver" : @(get(f.installedDriver / "binary").c_str()),
        @"routesPreserved" : @(get(f.routes) == originalRoutes),
        @"mappedSelector" :
            @(decodeRouteDocumentJSON(get(f.routes)).devices[0].bindings[0].selector.c_str()),
        @"legacyPreferences" :
                [f.defaults persistentDomainForName:@LOOPZ_ID_LEGACY_EDITOR_DEFAULTS_SUITE] ?: @{},
        @"targetPreferences" : [f.defaults
            persistentDomainForName:@LOOPZ_ID_TARGET_DEFAULTS_SUITES_EDITOR_STANDARD_DOMAIN]
            ?: @{},
        @"activationCalls" : @(f.activations),
        @"stopCalls" : @(f.stops),
        @"checkpoints" : phases,
        @"defaultOutput" : f.currentDefault
    };
}
// Raw wire dictionaries produced by the actual helper entry point. The editor
// fixture consumes these rather than inventing a successful account shape.
NSDictionary* identityEditorReplyFixtures() {
    assert(targetIdentityBuild);
    NSMutableDictionary* replies = [NSMutableDictionary dictionary];
    {
        IdentityMaintenanceFixture f;
        NSMutableDictionary* request = [migrationRequest() mutableCopy];
        request[@"loginChoice"] = @"on";
        f.adapters.request = request;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-prepared")
                replies[@"identity-status-legacy"] = audioMaintenanceIdentityStatus();
            if (std::string_view(phase) == "identity-machine-committed")
                replies[@"identity-status"] = audioMaintenanceIdentityStatus();
        };
        replies[@"migrate-success"] = f.run(true);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.request = migrationRequest();
        replies[@"migrate-success-off"] = f.run(true);
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        replies[@"account-finish-success-off"] = f.run();
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        NSMutableDictionary* request = [f.adapters.request mutableCopy];
        request[@"loginChoice"] = @"on";
        f.adapters.request = request;
        replies[@"account-finish-success"] = f.run();
        replies[@"account-finish-idempotent"] = f.run();
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f, false);
        f.adapters.request = migrationRequest(@"identity-account-finish");
        replies[@"account-waiver-required"] = f.run();
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        f.consentLost = true;
        replies[@"account-consent-reprompt"] = f.run();
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        f.adapters.request = migrationRequest(@"migrate");
        replies[@"account-finish-required"] = f.run();
    }
    {
        IdentityMaintenanceFixture f;
        selectDormantAccount(f);
        auto account = f.adapters.identityAccount;
        f.adapters.identityAccount = [account](NSString* action) {
            return [action isEqual:@"prepare-defaults"]
                       ? identityPending(@"login-item-approval-required", false)
                       : account(action);
        };
        replies[@"account-login-approval"] = f.run();
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.request = migrationRequest();
        auto account = f.adapters.identityAccount;
        f.adapters.identityAccount = [account](NSString* action) {
            return [action isEqual:@"commit-defaults"]
                       ? identityPending(@"account-finish-required", false)
                       : account(action);
        };
        replies[@"migrate-account-pending"] = f.run(true);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.request = migrationRequest();
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string_view(phase) == "identity-machine-receipt")
                throw AudioMaintenanceInterruption();
        };
        bool interrupted = false;
        try {
            f.run(true);
        } catch (const AudioMaintenanceInterruption&) {
            interrupted = true;
        }
        assert(interrupted && fs::exists(f.support / "identity-migration/context.plist") &&
               fs::exists(f.support / "identity-machine-receipt.plist"));
        f.adapters.checkpoint = {};
        f.adapters.request = migrationRequest(@"identity-account-finish");
        replies[@"account-finish-recovered-machine-commit"] = f.run();
        assert([replies[@"account-finish-recovered-machine-commit"][@"identityMigrated"]
                   isEqual:@YES] &&
               !replies[@"account-finish-recovered-machine-commit"][@"accountDataMigrated"]);
    }
    {
        IdentityMaintenanceFixture f;
        f.adapters.request = migrationRequest();
        bool proofLost = false;
        auto verify = f.adapters.verify;
        f.adapters.verify = [&](const fs::path& path, NSString* identifier) {
            if (proofLost)
                throw std::runtime_error("fixture proof renewal failure");
            verify(path, identifier);
        };
        auto account = f.adapters.identityAccount;
        f.adapters.identityAccount = [&](NSString* action) {
            if ([action isEqual:@"commit-defaults"]) {
                proofLost = true;
                return identityPending(@"account-finish-required", false);
            }
            return account(action);
        };
        replies[@"migrate-account-pending-without-proof"] = f.run(true);
        NSDictionary* result = replies[@"migrate-account-pending-without-proof"];
        assert([result[@"ok"] isEqual:@NO] && [result[@"identityMigrated"] isEqual:@YES] &&
               [result[@"identityMachineMigrated"] isEqual:@NO] &&
               [result[@"targetIdentityVerified"] isEqual:@NO]);
    }
    assert([replies[@"identity-status"][@"identityMachineMigrated"] isEqual:@YES]);
    assert([replies[@"account-finish-success"][@"accountDataMigrated"] isEqual:@YES]);
    assert(!replies[@"account-finish-success"][@"identityMigrated"]);
    return replies;
}
void maintenanceEntryPointRegressions() {
    {
        MaintenanceFixture f(false, true);
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(readableEngineBundle(f.preferred) && !fs::is_symlink(f.preferred));
    }
    {
        MaintenanceFixture f;
        fs::copy(f.payload / "LoopZ Engine.app", f.preferred, fs::copy_options::recursive);
        assert([f.run()[@"ok"] isEqual:@YES] && f.newJob() && f.loaded);
        assert(!fs::exists(f.legacy));
    }
    // Legacy application-capture + physical-input setup: verification timeout
    // rolls every component back and returns a distinct actionable wire result.
    // The following Repair must replace the payload while retaining the old path.
    {
        MaintenanceFixture f(true);
        NSData* bytes = [NSData dataWithContentsOfFile:@(f.routes.c_str())];
        auto document = decodeRouteDocumentJSON(
            std::string(static_cast<const char*>(bytes.bytes), bytes.length));
        loopz::SourceRouting input;
        input.id = "input";
        document.devices[0].routing.sources.push_back(input);
        document.devices[0].bindings.push_back(
            {"input", loopz::SourceKind::InputDevice, "physical-in"});
        put(f.routes, encodeRouteDocumentJSON(document));
        const auto routes = audioTreeDigest(f.routes), job = audioTreeDigest(f.job);
        const auto engine = audioTreeDigest(f.legacy), driver = audioTreeDigest(f.installedDriver);
        f.baseline = @"authorized"; // Preserve an existing microphone grant too.
        f.statusFailsAfterBootstrap = true;
        NSDictionary* result = nil;
        try {
            f.run();
        } catch (const AudioMaintenanceRolledBack& error) {
            result = error.result(); // Same serializer used by the privileged service.
        }
        assert([result[@"ok"] isEqual:@NO]);
        assert([result[@"code"] isEqual:@"audio-update-rolled-back"]);
        assert([result[@"componentsReplaced"] isEqual:@NO]);
        assert([result[@"recoveryAction"] isEqual:@"repair-audio"]);
        assert([result[@"detail"] containsString:@"previous audio components"]);
        assert([result[@"detail"] containsString:@"Repair audio"]);
        assert([result[@"diagnostic"] containsString:@"reconnecting"]);
        assert(audioTreeDigest(f.legacy) == engine && audioTreeDigest(f.installedDriver) == driver);
        for (const auto* name :
             {"loopz-routing-broker", "loopz-config", "loopz-routing-install-check"})
            assert(get(f.support / name) == "old-component");
        assert(audioTreeDigest(f.routes) == routes && audioTreeDigest(f.job) == job);
        assert(!fs::exists(f.support / "activation-required.plist"));
        f.statusFailsAfterBootstrap = false;
        result = f.run();
        assert([result[@"ok"] isEqual:@YES] && [result[@"componentsReplaced"] isEqual:@YES]);
        assert([result[@"code"] isEqual:@"audio-components-verified"]);
        assert(get(f.legacy / "Contents/MacOS/LoopZ Engine") == "new-engine");
        assert(get(f.installedDriver / "binary") == "new-driver");
        for (const auto* name :
             {"loopz-routing-broker", "loopz-config", "loopz-routing-install-check"})
            assert(get(f.support / name) == "new-component");
        assert(audioTreeDigest(f.routes) == routes && audioTreeDigest(f.job) == job && f.loaded);
    }
    // The exact XPC response mapper must never claim rollback for an exception
    // from an earlier identity/consent phase that did not complete file recovery.
    {
        EngineConsentLost consent("fixture consent preflight");
        auto* result = audioMaintenanceFailureResult(consent);
        assert([result[@"code"] isEqual:@"audio-maintenance-failed"] &&
               !result[@"componentsReplaced"]);
        consent.rollbackCompleted = true;
        result = audioMaintenanceFailureResult(consent);
        assert([result[@"code"] isEqual:@"audio-update-rolled-back"] &&
               [result[@"componentsReplaced"] isEqual:@NO]);
        assert([audioMaintenanceFailureResult(std::runtime_error("fixture failure"))[@"ok"]
            isEqual:@NO]);
    }
    for (NSString* failedCheck in @[
             @"document", @"started", @"hardwareIntentRestored", @"applicationCaptureRestored",
             @"runtime.restored"
         ]) {
        MaintenanceFixture f(true);
        f.adapters.migrateApplicationCapture = true;
        const auto initial = f.execute({"fixture", "--routing-status"});
        NSData* data = [NSData dataWithBytes:initial.output.data() length:initial.output.size()];
        NSMutableDictionary* after = [[NSJSONSerialization JSONObjectWithData:data
                                                                      options:0
                                                                        error:nil] mutableCopy];
        NSMutableDictionary* runtime = [after[@"runtime"] mutableCopy];
        after[@"runtime"] = runtime;
        runtime[@"sources"] = @[
            @{
                @"kind" : @"application",
                @"source" : @"app",
                @"selector" : @"Transcribe",
                @"demanded" : @YES,
                @"connected" : @(![failedCheck isEqual:@"applicationCaptureRestored"]),
                @"complete" : @(![failedCheck isEqual:@"applicationCaptureRestored"]),
                @"error" : @"application capture warming up"
            },
            @{
                @"kind" : @"input-device",
                @"source" : @"input",
                @"selector" : @"physical-in",
                @"demanded" : @YES,
                @"connected" : @NO,
                @"complete" : @NO,
                @"error" : @"USB interface initialising"
            }
        ];
        if ([failedCheck isEqual:@"document"])
            after[@"document"] = @{@"devices" : @[]};
        else if ([failedCheck isEqual:@"started"])
            runtime[@"started"] = @NO;
        else if ([failedCheck isEqual:@"runtime.restored"])
            runtime[@"restored"] = @NO;
        else if ([failedCheck isEqual:@"hardwareIntentRestored"])
            runtime[@"hardware"] = @{@"routingBufferFrames" : @256};
        f.statusAfterBootstrap = after;
        NSDictionary* result = nil;
        try {
            f.run();
        } catch (const std::exception& error) {
            result = audioMaintenanceFailureResult(error);
        }
        assert([result[@"code"] isEqual:@"audio-update-rolled-back"]);
        NSString* diagnostic = result[@"diagnostic"];
        const auto marker = [diagnostic rangeOfString:@"Restore diagnostic: "];
        assert(marker.location != NSNotFound);
        NSData* encoded = [[diagnostic substringFromIndex:marker.location + marker.length]
            dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary* observed = [NSJSONSerialization JSONObjectWithData:encoded
                                                                 options:0
                                                                   error:nil];
        assert([observed[@"failedChecks"] containsObject:failedCheck]);
        assert([observed[@"checks"][failedCheck] isEqual:@NO]);
        assert([observed[@"sources"] count] == 2);
        assert([observed[@"sources"][0][@"error"] isEqual:@"application capture warming up"]);
        assert([observed[@"sources"][1][@"selector"] isEqual:@"physical-in"]);
        assert([observed[@"sources"][1][@"connected"] isEqual:@NO]);
        assert([observed[@"sources"][1][@"error"] isEqual:@"USB interface initialising"]);
        assert(get(f.installedDriver / "binary") == "old-driver");
    }
    {
        MaintenanceFixture f(true);
        const auto initial = f.execute({"fixture", "--routing-status"});
        NSData* data = [NSData dataWithBytes:initial.output.data() length:initial.output.size()];
        NSMutableDictionary* after = [[NSJSONSerialization JSONObjectWithData:data
                                                                      options:0
                                                                        error:nil] mutableCopy];
        NSMutableDictionary* runtime = [after[@"runtime"] mutableCopy];
        after[@"runtime"] = runtime;
        runtime[@"restored"] = @NO;
        NSMutableArray* sources = [NSMutableArray array];
        NSString* large = [@"\"\n" stringByPaddingToLength:4096
                                                withString:@"\"\n"
                                           startingAtIndex:0];
        for (unsigned i = 0; i < 256; ++i)
            [sources addObject:@{@"kind" : @"input-device", @"error" : large, @"selector" : large}];
        runtime[@"sources"] = sources;
        f.statusAfterBootstrap = after;
        NSDictionary* result = nil;
        try {
            f.run();
        } catch (const std::exception& error) {
            result = audioMaintenanceFailureResult(error);
        }
        assert([result[@"code"] isEqual:@"audio-update-rolled-back"]);
        assert([result[@"diagnostic"] containsString:@"sourcesTruncated"]);
        NSData* encoded = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        assert(encoded.length < 65536); // The real XPC client rejects larger replies.
    }
    {
        const std::string emoji = "\xf0\x9f\x98\x80";
        auto* unicode = audioMaintenanceDiagnosticText(std::string(24575, 'a') + emoji + "tail");
        assert(![unicode containsString:@"invalid UTF-8"]);
        assert([NSJSONSerialization dataWithJSONObject:@{@"diagnostic" : unicode}
                                               options:0
                                                 error:nil]);
        auto* unicodeResult = audioMaintenanceFailureResult(
            std::runtime_error(std::string(2047, 'a') + emoji + "tail"));
        assert([NSJSONSerialization dataWithJSONObject:unicodeResult options:0 error:nil]);
        assert([unicodeResult[@"detail"] length] <= 2048);
        const std::string badBytes("bad\xff"
                                   "diagnostic",
                                   14);
        auto* result = audioMaintenanceFailureResult(AudioMaintenanceRolledBack(badBytes));
        assert([result[@"diagnostic"] containsString:@"invalid UTF-8"]);
        result = audioMaintenanceFailureResult(std::runtime_error(badBytes));
        assert([result[@"detail"] containsString:@"invalid UTF-8"]);
        const std::string longCause =
            std::string("Failed /Users/private/secret-file: ") + std::string(200000, '\x01');
        result = audioMaintenanceFailureResult(AudioMaintenanceRolledBack(longCause));
        assert(![result[@"diagnostic"] containsString:@"/Users/private"]);
        assert([result[@"diagnostic"] containsString:@"[path]"]);
        assert([NSJSONSerialization dataWithJSONObject:result options:0 error:nil].length < 65536);
        result = audioMaintenanceFailureResult(
            std::runtime_error("reconnecting\nRestore diagnostic: {\"error\":\"private detail\"}"));
        assert(![result[@"detail"] containsString:@"private detail"] &&
               [result[@"diagnostic"] containsString:@"private detail"]);
        EngineConsentLost lost("microphone permission lost");
        lost.rollbackCompleted = true;
        assert(
            [audioMaintenanceFailureResult(lost)[@"detail"] containsString:@"Privacy & Security"]);
    }
    for (id malformed : @[ NSNull.null, @"not an array", @[ NSNull.null, @"not a source" ] ]) {
        MaintenanceFixture f(true);
        const auto initial = f.execute({"fixture", "--routing-status"});
        NSData* data = [NSData dataWithBytes:initial.output.data() length:initial.output.size()];
        NSMutableDictionary* state = [[NSJSONSerialization JSONObjectWithData:data
                                                                      options:0
                                                                        error:nil] mutableCopy];
        NSMutableDictionary* runtime = [state[@"runtime"] mutableCopy];
        runtime[@"sources"] = malformed;
        state[@"runtime"] = runtime;
        f.statusAfterBootstrap = state;
        NSDictionary* result = nil;
        try {
            f.run();
        } catch (const std::exception& error) {
            result = audioMaintenanceFailureResult(error);
        }
        assert([result[@"code"] isEqual:@"audio-update-rolled-back"]);
        assert([result[@"diagnostic"] containsString:@"Malformed routing-status"]);
    }
    for (bool querySucceeded : {false, true}) {
        MaintenanceFixture f(true);
        f.adapters.command = [&](const auto& args, bool) {
            if (f.bootstraps && args.back() == "--routing-status")
                return SessionCommandResult{querySucceeded ? 0 : 1, std::string("invalid\xff", 8)};
            return f.execute(args);
        };
        NSDictionary* result = nil;
        try {
            f.run();
        } catch (const std::exception& error) {
            result = audioMaintenanceFailureResult(error);
        }
        assert([result[@"code"] isEqual:@"audio-update-rolled-back"]);
        assert([result[@"diagnostic"] containsString:querySucceeded
                                                         ? @"verification response is invalid"
                                                         : @"invalid UTF-8"]);
    }
    // A grant lost by both old and new identities must not trap rollback or the
    // next Repair. Defaults and stale-context cleanup still complete.
    {
        MaintenanceFixture f;
        f.baseline = @"authorized";
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string(phase) == "promoted") {
                f.baseline = @"denied";
                f.currentDefault = @"temporary-fallback";
            }
        };
        bool lost = false;
        try {
            f.run();
        } catch (const EngineConsentLost& consent) {
            assert(consent.rollbackCompleted);
            lost = true;
        }
        assert(lost && !f.newJob() && f.defaultsRestored > 0);
        assert([f.currentDefault isEqual:@"physical-out"]);
        assert(!fs::exists(f.support / "maintenance-session.plist"));
        f.adapters.checkpoint = {};
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(f.permissionQueries == 3); // old authorized, new denied, fresh denied baseline
    }
    {
        MaintenanceFixture f;
        f.baseline = @"authorized";
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string(phase) == "promoted") {
                f.baseline = @"denied";
                f.bootstrapFails = true;
                f.currentDefault = @"temporary-fallback";
            }
        };
        rejects([&] {
            f.run();
        });
        assert(f.defaultsRestored > 0 && [f.currentDefault isEqual:@"physical-out"]);
        assert(!fs::exists(f.support / "maintenance-session.plist") &&
               !fs::exists(f.support / "maintenance.plist"));
        f.bootstrapFails = false;
        f.adapters.checkpoint = {};
        assert([f.run()[@"ok"] isEqual:@YES] && f.loaded);
    }
    // Existing new-path jobs stay new for this account, even when another
    // account needs legacy or when legacy is recreated later.
    for (bool resumed : {false, true}) {
        MaintenanceFixture f(true);
        fs::copy(f.payload / "LoopZ Engine.app", f.preferred, fs::copy_options::recursive);
        writePlist(f.job, f.definition(f.preferred));
        f.captureFails = true; // Existing permission errors do not turn Repair into migration.
        const auto otherJob =
            f.root / "Users/other/Library/Application Support/LoopZ/Session/engine.plist";
        fs::create_directories(otherJob.parent_path());
        writePlist(otherJob, f.definition(f.legacy));
        if (resumed) {
            f.adapters.checkpoint = [](const char* phase) {
                if (std::string(phase) == "promoted")
                    throw AudioMaintenanceInterruption();
            };
            rejects([&] {
                f.run();
            });
            f.adapters.checkpoint = {};
        }
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES] && [result[@"migrationPending"] isEqual:@NO]);
        assert(f.newJob() && readableEngineBundle(f.preferred) && readableEngineBundle(f.legacy));
    }
    {
        MaintenanceFixture f(true);
        f.adapters.migrateApplicationCapture = true;
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(!fs::exists(f.legacy));
        fs::copy(f.payload / "LoopZ Engine.app", f.legacy, fs::copy_options::recursive);
        f.adapters.migrateApplicationCapture = false;
        f.captureFails = true;
        assert([f.run()[@"migrationPending"] isEqual:@NO] && f.newJob());
        assert(readableEngineBundle(f.legacy));
    }
    // Pending activation stops the replacement broker before reverse renames
    // and restarts the restored broker before returning.
    {
        MaintenanceFixture f;
        f.registered = true;
        bool observed = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string(phase) == "activation-rolled-back") {
                observed = true;
                assert(!f.broker && get(f.support / "loopz-routing-broker") == "old-component");
            }
        };
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        assert(observed && f.broker);
    }
    // Gate-off pending activation cannot commit unverified routing.
    {
        MaintenanceFixture f(true);
        f.registered = true;
        f.statusFailsAfterBootstrap = true;
        rejects([&] {
            f.run();
        });
        assert(f.statusQueries > 1 && get(f.installedDriver / "binary") == "old-driver");
        assert(!f.newJob() && !fs::exists(f.support / "maintenance-session.plist"));
    }
    // A context without a journal is stale. Re-snapshot defaults, state and
    // consent instead of restoring values saved before later user changes.
    {
        MaintenanceFixture f;
        f.baseline = @"authorized";
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string(phase) == "verified")
                throw std::runtime_error("verification interrupted");
            if (std::string(phase) == "rolled-back")
                throw AudioMaintenanceInterruption();
        };
        rejects([&] {
            f.run();
        });
        assert(fs::exists(f.support / "maintenance-session.plist") &&
               !fs::exists(f.support / "maintenance.plist"));
        f.currentDefault = @"later-user-choice";
        f.baseline = @"denied";
        f.adapters.checkpoint = {};
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert([f.currentDefault isEqual:@"later-user-choice"]);
        assert(!fs::exists(f.support / "maintenance-session.plist"));
    }
    {
        MaintenanceFixture f(true);
        fs::remove(f.job);
        f.loaded = false;
        f.adapters.migrateApplicationCapture = true;
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES] && readableEngineBundle(f.preferred));
        assert(!fs::exists(f.legacy) && !fs::exists(f.job));
    }
    {
        MaintenanceFixture f;
        f.loaded = false;
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES] && f.loaded && f.bootstraps > 0);
    }
    {
        MaintenanceFixture f;
        f.loaded = false;
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string(phase) == "verified") {
                assert(f.loaded);
                throw std::runtime_error("failure after starting an initially stopped job");
            }
        };
        rejects([&] {
            f.run();
        });
        assert(f.stops > 0 && f.loaded && !f.newJob());
        assert(readableEngineBundle(f.legacy));
    }
    // Gate-off still updates the Engine in place and repairs driver/broker;
    // the existing user job is byte-for-byte unchanged.
    for (bool incomplete : {false, true}) {
        MaintenanceFixture f(true);
        if (incomplete)
            fs::remove(f.legacy / "Contents/MacOS/LoopZ Engine");
        const auto job = audioTreeDigest(f.job);
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES] && [result[@"migrationPending"] isEqual:@YES]);
        assert(readableEngineBundle(f.legacy) && !fs::exists(f.preferred));
        assert(get(f.installedDriver / "binary") == "new-driver");
        assert(get(f.support / "loopz-routing-broker") == "new-component");
        assert(audioTreeDigest(f.job) == job && f.stops == 1 && f.capabilityQueries == 1);
    }
    // Both migration and ordinary new-path Repair accept no prior grant.
    for (bool initialNewPath : {false, true}) {
        MaintenanceFixture f;
        if (initialNewPath) {
            fs::rename(f.legacy, f.preferred);
            writePlist(f.job, f.definition(f.preferred));
        }
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES] && readableEngineBundle(f.preferred));
        assert(f.permissionQueries == 1 && f.newJob());
    }
    // Broken signature, missing executable and crashing permission queries
    // all leave the old Engine repairable, without claiming a baseline grant.
    for (int damage = 0; damage < 3; ++damage) {
        MaintenanceFixture f;
        if (damage == 0)
            f.baselineFails = true;
        if (damage == 1)
            fs::remove(f.legacy / "Contents/MacOS/LoopZ Engine");
        if (damage == 2) {
            f.adapters.verify = [](const auto&, NSString*) {};
            f.baselineFails = true;
        }
        assert([f.run()[@"ok"] isEqual:@YES] && readableEngineBundle(f.preferred));
    }
    {
        MaintenanceFixture f;
        fs::rename(f.legacy, f.preferred);
        writePlist(f.job, f.definition(f.preferred));
        f.adapters.verify = [&](const auto& path, NSString*) {
            if (path == f.preferred)
                throw std::runtime_error("damaged installed Engine");
        };
        assert([f.run()[@"ok"] isEqual:@YES]);
        assert(get(f.preferred / "Contents/MacOS/LoopZ Engine") == "new-engine");
    }
    for (bool commandError : {false, true}) {
        MaintenanceFixture f;
        f.stopFails = !commandError;
        f.stopErrorsAfterRemoval = commandError;
        const auto legacy = audioTreeDigest(f.legacy), driver = audioTreeDigest(f.installedDriver),
                   job = audioTreeDigest(f.job);
        rejects([&] {
            f.run();
        });
        assert(f.stops == 1 && f.loaded);
        assert(audioTreeDigest(f.legacy) == legacy &&
               audioTreeDigest(f.installedDriver) == driver && audioTreeDigest(f.job) == job);
        assert(!fs::exists(f.support / "maintenance.plist") &&
               !fs::exists(f.support / "maintenance-session.plist"));
        if (commandError)
            assert(f.bootstraps == 1);
    }
    {
        MaintenanceFixture f(true);
        f.adapters.migrateApplicationCapture = true;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string(phase) == "promoted")
                throw AudioMaintenanceInterruption();
        };
        rejects([&] {
            f.run();
        });
        f.adapters.migrateApplicationCapture = false;
        f.adapters.checkpoint = {};
        auto result = f.run();
        assert([result[@"ok"] isEqual:@YES] && [result[@"migrationPending"] isEqual:@YES]);
        assert(readableEngineBundle(f.legacy) && !fs::exists(f.preferred) && !f.newJob());
        assert(get(f.installedDriver / "binary") == "new-driver");
    }
    // A stop failure on resumption must retain another run's recovery context
    // and journal. The retry subsequently recovers and completes normally.
    {
        MaintenanceFixture f;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string(phase) == "prepared")
                throw AudioMaintenanceInterruption();
        };
        rejects([&] {
            f.run();
        });
        const auto context = audioTreeDigest(f.support / "maintenance-session.plist");
        const auto journal = audioTreeDigest(f.support / "maintenance.plist");
        f.adapters.checkpoint = {};
        f.stopFails = true;
        rejects([&] {
            f.run();
        });
        assert(audioTreeDigest(f.support / "maintenance-session.plist") == context);
        assert(audioTreeDigest(f.support / "maintenance.plist") == journal);
        f.stopFails = false;
        assert([f.run()[@"ok"] isEqual:@YES]);
    }
    {
        MaintenanceFixture f;
        f.adapters.checkpoint = [](const char* phase) {
            if (std::string(phase) == "verified")
                throw std::runtime_error("verification boundary failed");
            if (std::string(phase) == "rolled-back")
                throw AudioMaintenanceInterruption();
        };
        rejects([&] {
            f.run();
        });
        assert([readPlist(f.support / "maintenance-session.plist")[@"verified"] isEqual:@NO]);
        assert(!f.newJob() && readableEngineBundle(f.legacy));
        f.adapters.checkpoint = {};
        assert([f.run()[@"ok"] isEqual:@YES] && f.newJob() && f.loaded);
    }
    {
        MaintenanceFixture f;
        f.registered = true;
        auto pending = f.run();
        assert([pending[@"activationRequired"] isEqual:@YES]);
        assert(fs::exists(f.support / "activation-required.plist") &&
               readableEngineBundle(f.legacy));
        assert(!f.newJob() && !fs::exists(f.preferred));
        assert([f.run(true)[@"ok"] isEqual:@YES] && f.activations == 1);
        assert(!fs::exists(f.support / "activation-required.plist"));
    }
    {
        MaintenanceFixture f(true);
        f.registered = true;
        assert([f.run()[@"activationRequired"] isEqual:@YES]);
        assert(get(f.installedDriver / "binary") == "new-driver");
        assert(!f.newJob() && readableEngineBundle(f.legacy));
        // The driver bytes now match: the marker must still trigger explicit
        // activation rather than depending on changedDriver becoming true again.
        assert([f.run(true)[@"ok"] isEqual:@YES] && f.activations == 1);
        assert(!fs::exists(f.support / "activation-required.plist"));
    }
    for (bool lostGrant : {false, true}) {
        MaintenanceFixture f;
        f.baseline = @"authorized";
        f.consentLost = lostGrant;
        if (lostGrant) {
            bool consentError = false;
            try {
                f.run();
            } catch (const EngineConsentLost&) {
                consentError = true;
            }
            assert(consentError && !f.newJob() && readableEngineBundle(f.legacy));
        } else
            assert([f.run()[@"ok"] isEqual:@YES]);
    }
    for (bool running : {false, true}) {
        MaintenanceFixture f(true);
        f.adapters.migrateApplicationCapture = true;
        f.loaded = running;
        f.captureFails = true;
        rejects([&] {
            f.run();
        });
        assert(readableEngineBundle(f.legacy) && !fs::exists(f.preferred));
    }
    {
        MaintenanceFixture f(true);
        f.adapters.migrateApplicationCapture = true;
        assert([f.run()[@"ok"] isEqual:@YES] && !fs::exists(f.legacy));
    }
    // Retirement conflicts retain the recreated bytes but cannot block restoring
    // the original Engine, job and driver from the real helper catch path.
    {
        MaintenanceFixture f;
        const auto originalDriver = audioTreeDigest(f.installedDriver);
        f.adapters.checkpoint = [&](const char* phase) {
            if (std::string(phase) == "retired") {
                fs::create_directory_symlink(f.root / "source", f.legacy);
                throw std::runtime_error("retirement interrupted");
            }
        };
        rejects([&] {
            f.run();
        });
        assert(readableEngineBundle(f.legacy) && !f.newJob());
        assert(audioTreeDigest(f.installedDriver) == originalDriver);
    }
    {
        MaintenanceFixture f;
        const auto otherJob =
            f.root / "Users/other/Library/Application Support/LoopZ/Session/engine.plist";
        fs::create_directories(otherJob.parent_path());
        writePlist(otherJob, f.definition(f.legacy));
        assert([f.run()[@"ok"] isEqual:@YES] && f.newJob() && f.loaded);
        assert(readableEngineBundle(f.legacy));
    }
    for (bool capability : {false, true}) {
        MaintenanceFixture f;
        f.signatureFails = !capability;
        f.capabilityFails = capability;
        rejects([&] {
            f.run();
        });
        assert(f.stops == 0 && readableEngineBundle(f.legacy) && !fs::exists(f.preferred));
    }
    {
        MaintenanceFixture f;
        fs::rename(f.routes, f.root / "original.json");
        fs::create_symlink(f.root / "original.json", f.routes);
        rejects([&] {
            f.run();
        });
        assert(f.stops == 0);
    }
    std::printf("PASS: %zu calls through maintainAudioComponents with private filesystem state\n",
                maintenanceInvocations);
}
void mappedImageSafety() {
    const auto inventory = [](const std::vector<std::string>& fields) {
        std::string result;
        for (const auto& field : fields) {
            result += field;
            result += '\0';
        }
        return result;
    };
    const std::string image =
        "n/Library/Audio/Plug-Ins/HAL/LoopZAudio.driver/Contents/MacOS/LoopZAudio";
    auto fields = std::vector<std::string>{"p123", "ftxt", "D100000a", "i987", image};
    const auto mapped = loopZMappedImage(inventory(fields), 123);
    assert(mapped && mapped->device == 0x100000a && mapped->inode == 987);
    rejects([&] {
        (void)loopZMappedImage(inventory(fields), 124);
    });
    fields[1] = "f12";
    assert(!loopZMappedImage(inventory(fields), 123));
    fields[1] = "ftxt";
    fields.push_back("ftxt");
    fields.push_back("n/Library/Audio/Plug-Ins/HAL/Other.driver/Contents/MacOS/Other");
    rejects([&] {
        (void)loopZMappedImage(inventory(fields), 123);
    });
    fields.resize(5);
    fields.erase(fields.begin() + 2);
    rejects([&] {
        (void)loopZMappedImage(inventory(fields), 123);
    });
    fields = {"p123", "fmem", "D100000a", "i987",
              "n/Library/Application "
              "Support/LoopZ/.maintenance-123/old/5/Contents/MacOS/LoopZAudio (deleted)"};
    assert(loopZMappedImage(inventory(fields), 123) == mapped);
    fields[4] = "n/System/Volumes/Data/Library/Audio/Plug-Ins/HAL/LoopZAudio.driver/Contents/MacOS/"
                "LoopZAudio";
    assert(loopZMappedImage(inventory(fields), 123) == mapped);
    fields.push_back("ftxt");
    fields.push_back("D100000a");
    fields.push_back("i988");
    fields.push_back(image);
    rejects([&] {
        (void)loopZMappedImage(inventory(fields), 123);
    });
}

// ---------------------------------------------------------------------------
// Hermetic MacBook replay (2026-11-22 hardware failure).
//
// Drives the real helper transaction (maintainAudioComponents, the identity
// journal, the account defaults code and its rollback) through every migrate
// step against a private fake root laid out like the owner's MacBook:
//   - legacy com.lexasoft.loopz.* install, Engine already moved to
//     /Library/Application Support/LoopZ/LoopZ Engine.app, no Engine in
//     /Applications, legacy-labelled user session job loaded in gui/<uid>;
//   - legacy broker daemon com.lexasoft.loopz.routing loaded and running;
//   - legacy setup helper com.lexasoft.loopz.setup and the new
//     io.s-dev.loopz.setup both registered through SMAppService;
//   - optionally the leftover cdhash-pinned com.lexasoft.loopz.bridge daemon.
// Only OS edges are faked: launchctl (FakeLaunchd below, which prints the
// exact text and exit codes of macOS 27 launchctl, including the asynchronous
// teardown that made bootout report "Boot-out failed: 3: No such process"),
// code signing, Core Audio and the SMAppService login item statuses.
// ---------------------------------------------------------------------------
struct FakeLaunchd {
    enum class Bootout {
        Normal,      // exit 0; launchd keeps listing the job for `teardown` prints
        EsrchGone,   // exit 3 "No such process"; the job is already gone
        VanishFirst, // the job exits on its own between print and bootout (exit 3)
        HardFail,    // exit 5 "Input/output error"; the job stays loaded
        Ignored      // exit 0, but launchd keeps the job loaded
    };
    struct Service {
        std::string path;
        NSDictionary* definition;
        bool submitted{false};
        std::string parent;
        int pid{0};
        int teardown{-1}; // >= 0 while launchd is still removing the job
    };
    uid_t uid{getuid()};
    std::map<std::string, Service> services;
    std::map<std::string, std::deque<Bootout>> bootoutFaults;
    std::map<std::string, int> bootstrapFailures;
    std::map<std::string, int> foreignOnBootstrap; // label -> bootstrap exit (5 or 112)
    std::map<std::string, int> teardownPrints;     // per label; default below
    int defaultTeardown{3};
    int nextPid{54098};
    std::vector<std::string> log;
    std::string gui() const {
        return "gui/" + std::to_string(uid);
    }
    bool listed(const std::string& label) const {
        return services.count(label) != 0;
    }
    static std::string domainName(const std::string& target) {
        const auto slash = target.rfind('/');
        return target.substr(0, slash);
    }
    static std::string serviceName(const std::string& target) {
        return target.substr(target.rfind('/') + 1);
    }
    SessionCommandResult notFound(const std::string& target) const {
        const auto domain = domainName(target);
        return {
            113,
            "Bad request.\nCould not find service \"" + serviceName(target) + "\" in domain for " +
                (domain == "system" ? std::string("system") : "user gui: " + std::to_string(uid)) +
                "\n"};
    }
    std::string render(const std::string& target, const Service& service) const {
        NSArray* arguments = service.definition[@"ProgramArguments"];
        std::string out =
            target + " = {\n\tactive count = " + (service.teardown >= 0 ? "0" : "1") + "\n";
        if (service.submitted) {
            out += "\tpath = (submitted by smd.364)\n\ttype = Submitted\n"
                   "\tmanaged_by = com.apple.xpc.ServiceManagement\n\tstate = not running\n\n"
                   "\tprogram identifier = " +
                   std::string([service.definition[@"BundleProgram"] UTF8String]) +
                   " (mode: 2)\n\tparent bundle identifier = " + service.parent +
                   "\n\tparent bundle version = 8\n"
                   "\tBTM uuid = 01E26674-0AD5-42D3-9309-BFA4A7C1D1D8\n";
        } else {
            out += "\tpath = " + service.path + "\n\ttype = " +
                   (domainName(target) == "system" ? "LaunchDaemon" : "LaunchAgent") +
                   "\n\tstate = " + (service.teardown >= 0 ? "exiting" : "running") +
                   "\n\n\tprogram = " + [arguments[0] UTF8String] + "\n";
        }
        out += "\targuments = {\n";
        for (NSString* argument in arguments)
            out += "\t\t" + std::string(argument.UTF8String) + "\n";
        out += "\t}\n\n\tdefault environment = {\n\t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin\n"
               "\t}\n\n\tdomain = " +
               domainName(target) + "\n\tminimum runtime = 3\n\texit timeout = 5\n\truns = 1\n";
        if (!service.submitted)
            out += "\tpid = " + std::to_string(service.pid) +
                   "\n\timmediate reason = speculative\n\tlast exit code = (never exited)\n";
        out += "\tproperties = keepalive | runatload | inferred program\n}\n";
        return out;
    }
    SessionCommandResult print(const std::string& target) {
        auto found = services.find(target);
        if (found == services.end())
            return notFound(target);
        const auto output = render(target, found->second);
        if (found->second.teardown >= 0 && found->second.teardown-- == 0)
            services.erase(found);
        return {0, output};
    }
    SessionCommandResult bootout(const std::string& target) {
        log.push_back("bootout " + target);
        auto fault = Bootout::Normal;
        if (!bootoutFaults[target].empty()) {
            fault = bootoutFaults[target].front();
            if (bootoutFaults[target].size() > 1)
                bootoutFaults[target].pop_front();
        }
        auto found = services.find(target);
        if (fault == Bootout::VanishFirst && found != services.end()) {
            services.erase(found);
            found = services.end();
        }
        // A job that is absent, or that launchd is already tearing down,
        // answers ESRCH exactly as macOS 27 launchctl does.
        if (found == services.end() || found->second.teardown >= 0)
            return {3, "Boot-out failed: 3: No such process\n"};
        if (fault == Bootout::HardFail)
            return {5, "Boot-out failed: 5: Input/output error\n"};
        if (fault == Bootout::Ignored)
            return {0, ""};
        if (fault == Bootout::EsrchGone) {
            services.erase(found);
            return {3, "Boot-out failed: 3: No such process\n"};
        }
        const auto lag = teardownPrints.count(target) ? teardownPrints[target] : defaultTeardown;
        if (lag <= 0)
            services.erase(found);
        else
            found->second.teardown = lag - 1;
        return {0, ""};
    }
    SessionCommandResult bootstrap(const std::string& domain, const fs::path& path) {
        NSDictionary* definition = readPlist(path);
        if (![definition[@"Label"] isKindOfClass:NSString.class])
            return {5, "Bootstrap failed: 5: Input/output error\n"};
        const auto target = domain + "/" + [definition[@"Label"] UTF8String];
        log.push_back("bootstrap " + target);
        if (bootstrapFailures[target] > 0) {
            --bootstrapFailures[target];
            return {5, "Bootstrap failed: 5: Input/output error\n"};
        }
        if (foreignOnBootstrap.count(target)) {
            // Another registration takes the label first; our bootstrap fails.
            NSMutableDictionary* foreign = [definition mutableCopy];
            NSMutableArray* arguments = [foreign[@"ProgramArguments"] mutableCopy];
            arguments[0] = @"/tmp/foreign-program";
            foreign[@"ProgramArguments"] = arguments;
            services[target] = {path.string(), foreign, false, {}, ++nextPid};
            return {foreignOnBootstrap[target], foreignOnBootstrap[target] == 5
                                                    ? "Bootstrap failed: 5: Input/output error\n"
                                                    : "Bootstrap failed: 112: Could not find "
                                                      "specified domain\n"};
        }
        if (listed(target))
            return {5, "Bootstrap failed: 5: Input/output error\n"};
        services[target] = {path.string(), definition, false, {}, ++nextPid};
        return {0, ""};
    }
    void submit(const std::string& label, const std::string& parent) {
        services["system/" + label] = {
            {},
            @{
                @"Label" : @(label.c_str()),
                @"BundleProgram" : @"Contents/Library/Helpers/LoopZSetup",
                @"ProgramArguments" : @[ @"LoopZSetup", @"--service" ]
            },
            true,
            parent
        };
    }
};

struct MacBookReplay : IdentityMaintenanceFixture {
    FakeLaunchd launchd;
    std::string sessionLabel, targetSessionLabel;
    const std::string brokerLabel = "system/" LOOPZ_ID_LEGACY_ROUTING_DAEMON_LABEL;
    const std::string targetBrokerLabel = "system/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_ROUTING_DAEMON;
    const std::string bridgeLabel = "system/" LOOPZ_ID_LEGACY_BRIDGE;
    const std::string legacySetupLabel = "system/" LOOPZ_ID_LEGACY_SETUP;
    NSDictionary* legacyJob{nil};
    std::map<fs::path, std::string> baseline;
    std::function<void(const char*)> onCheckpoint;
    explicit MacBookReplay(bool bridge = false) {
        sessionLabel = launchd.gui() + "/" LOOPZ_ID_LEGACY_SESSION_JOB_LABEL;
        targetSessionLabel = launchd.gui() + "/" LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION;
        // The MacBook's Engine was already moved by the 0.2.4 location update.
        fs::remove_all(legacy);
        fs::create_directories(preferred / "Contents/MacOS");
        put(preferred / "Contents/MacOS/LoopZ Engine", "old-engine");
        chmod((preferred / "Contents/MacOS/LoopZ Engine").c_str(), 0755);
        NSMutableDictionary* job = [readPlist(this->job) mutableCopy];
        NSMutableArray* arguments = [job[@"ProgramArguments"] mutableCopy];
        arguments[0] = @((preferred / "Contents/MacOS/LoopZ Engine").c_str());
        job[@"ProgramArguments"] = arguments;
        writePlist(this->job, job);
        legacyJob = job;
        launchd.services[sessionLabel] = {this->job.string(), job, false, {}, 54137};
        launchd.services[brokerLabel] = {
            oldDaemon.string(), daemonDefinition(true), false, {}, 54098};
        launchd.submit(LOOPZ_ID_LEGACY_SETUP, LOOPZ_ID_LEGACY_EDITOR);
        launchd.submit(LOOPZ_ID_TARGET_LAUNCHD_LABELS_SETUP, LOOPZ_ID_TARGET_BUNDLES_EDITOR);
        if (bridge) {
            addLegacyBridge();
            launchd.services[bridgeLabel] = {
                (root / "LaunchDaemons/" LOOPZ_ID_LEGACY_BRIDGE_PLIST).string(),
                readPlist(root / "LaunchDaemons/" LOOPZ_ID_LEGACY_BRIDGE_PLIST),
                false,
                {},
                600};
        }
        jobs = [NSMutableDictionary dictionary]; // FakeLaunchd is the only launchd here.
        adapters.command = [this](const auto& args, bool) {
            return execute(args);
        };
        adapters.activate = [this] {
            assert(launchd.listed(targetBrokerLabel) ||
                   fs::exists(support / "identity-rollback-reload.plist"));
            ++activations;
            activeDriver = get(installedDriver / "binary");
            currentDefault = @"macos-fallback-output"; // Core Audio picks another device.
        };
        adapters.checkpoint = [this](const char* phase) {
            phases.emplace_back(phase);
            if (onCheckpoint)
                onCheckpoint(phase);
        };
        // The owner denied the microphone and continued without it (log lines 114-118).
        adapters.request = migrationRequest(@"migrate", @{@"microphone" : @YES});
        NSMutableDictionary* request = [adapters.request mutableCopy];
        request[@"consent"] = @{@"microphone" : @"denied"};
        adapters.request = request;
        for (const auto& path : installedPaths())
            baseline[path] = audioTreeDigest(path);
    }
    std::vector<fs::path> installedPaths() const {
        return {support / "loopz-routing-broker",
                support / "loopz-config",
                support / "loopz-routing-install-check",
                support / "routing-service.json",
                oldDaemon,
                preferred,
                installedDriver,
                job,
                routes,
                routes.string() + ".backup"};
    }
    SessionCommandResult execute(const std::vector<std::string>& args) {
        if (args[0] != "/bin/launchctl")
            return MaintenanceFixture::execute(args);
        if (args[1] == "print")
            return launchd.print(args[2]);
        if (args[1] == "bootout") {
            if (args[2].find("gui/") == 0)
                ++stops;
            return launchd.bootout(args[2]);
        }
        assert(args[1] == "bootstrap" && args.size() == 4);
        const auto result = launchd.bootstrap(args[2], args[3]);
        if (!result.exitCode && args[2].find("gui/") == 0)
            ++bootstraps;
        return result;
    }
    // Every legacy service that was running is running again, from unchanged
    // legacy files, with no target job left behind and the defaults restored.
    void assertLegacyRestored(bool bridge = false) const {
        for (const auto& [path, digest] : baseline)
            if (audioTreeDigest(path) != digest) {
                std::fprintf(stderr, "legacy file changed: %s\n", path.c_str());
                assert(false);
            }
        assert([readPlist(job) isEqual:legacyJob]);
        assert(launchd.listed(sessionLabel) && launchd.listed(brokerLabel));
        assert(launchd.services.at(sessionLabel).path == job.string());
        assert(!bridge || launchd.listed(bridgeLabel));
        assert(!launchd.listed(targetSessionLabel) && !launchd.listed(targetBrokerLabel));
        assert([currentDefault isEqual:@"physical-out"]);
        assert(!fs::exists(support / "identity-machine-receipt.plist"));
    }
    void assertMigrated() const {
        assert(launchd.listed(targetSessionLabel) && launchd.listed(targetBrokerLabel));
        assert(!launchd.listed(sessionLabel) && !launchd.listed(brokerLabel) &&
               !launchd.listed(bridgeLabel));
        assert(!launchd.listed(legacySetupLabel)); // Submitted helper retired by the helper.
        assert([readPlist(job)[@"Label"] isEqual:@LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION]);
        assert(!fs::exists(oldDaemon) && get(installedDriver / "binary") == "new-driver");
        assert(fs::exists(support / "identity-machine-receipt.plist"));
        assert(!fs::exists(support / "identity-migration/context.plist"));
        assert([currentDefault isEqual:@"physical-out"]);
    }
    bool contextRetained() const {
        return fs::exists(support / "identity-migration/context.plist");
    }
    // What the unprivileged login item concludes. The real journal folder is
    // root-only, so it is made unreadable here exactly as the login item sees it.
    bool loginDefers() const {
        const auto folder = support / "identity-migration";
        const bool present = fs::exists(folder);
        if (present && geteuid() != 0)
            fs::permissions(folder, fs::perms::none);
        const auto context = identityRootContext((folder / "context.plist").c_str());
        if (present && geteuid() != 0)
            fs::permissions(folder, fs::perms::owner_all);
        if (present && geteuid() != 0)
            assert(context == IdentityRootContext::Unreadable);
        return identityLoginRootPending(context,
                                        fs::exists(support / "identity-machine-receipt.plist"));
    }
    NSDictionary* attempt(bool activate) {
        try {
            return run(activate);
        } catch (const AudioMaintenanceInterruption&) {
            throw;
        } catch (const std::exception& error) {
            return @{@"ok" : @NO, @"thrown" : @(error.what())};
        }
    }
};
bool replayMigrated(NSDictionary* result) {
    return [result[@"ok"] isEqual:@YES] && [result[@"identityMigrated"] isEqual:@YES];
}
void identityMacBookReplayRegressions() {
    if (!targetIdentityBuild || !kMigrateIdentity) {
        std::puts("MacBook replay skipped: needs LOOPZ_IDENTITY_SET=target and migration on");
        return;
    }
    size_t runs = 0;
    // 1. The exact hardware sequence: Continue (activate=no), then Continue
    //    with activation. Every bootout is answered as macOS does, including
    //    the teardown in which a repeated bootout reports ESRCH.
    for (bool bridge : {false, true}) {
        MacBookReplay f(bridge);
        auto first = f.attempt(false);
        assert([first[@"code"] isEqual:@"activation-required"] && f.stops == 0);
        assert(f.launchd.log.empty() && !f.contextRetained());
        auto second = f.attempt(true);
        if (!replayMigrated(second))
            std::fprintf(stderr, "MacBook replay result: %s\n", json(second).c_str());
        assert(replayMigrated(second));
        assert(![second[@"notices"] containsObject:@"legacy-helper-retirement-pending"]);
        f.assertMigrated();
        runs += 2;
    }
    // 2. Each bootout site answering ESRCH: already gone, or vanished between
    //    print and bootout. The stop is idempotent and the migration completes.
    {
        MacBookReplay probe(true);
        const std::vector<std::string> sites{probe.sessionLabel, probe.brokerLabel,
                                             probe.bridgeLabel, probe.legacySetupLabel};
        for (const auto& site : sites)
            for (auto fault :
                 {FakeLaunchd::Bootout::EsrchGone, FakeLaunchd::Bootout::VanishFirst}) {
                MacBookReplay f(true);
                f.launchd.bootoutFaults[site] = {fault};
                auto result = f.attempt(true);
                if (!replayMigrated(result))
                    std::fprintf(stderr, "ESRCH at %s: %s\n", site.c_str(), json(result).c_str());
                assert(replayMigrated(result));
                f.assertMigrated();
                ++runs;
            }
    }
    // 3. A real bootout failure at each legacy site fails the update, restores
    //    everything that was running and keeps the journal; once launchd
    //    recovers, the next request (activate=no) finishes the rollback and a
    //    later Continue migrates.
    {
        MacBookReplay probe(true);
        for (const auto& site : {probe.sessionLabel, probe.brokerLabel, probe.bridgeLabel})
            for (auto fault : {FakeLaunchd::Bootout::HardFail, FakeLaunchd::Bootout::Ignored}) {
                MacBookReplay f(true);
                f.launchd.bootoutFaults[site] = {fault};
                f.launchd.bootstrapFailures[f.sessionLabel] = 1; // launchd races the restart.
                auto failed = f.attempt(true);
                assert(![failed[@"ok"] isEqual:@YES]);
                f.assertLegacyRestored(true);
                if (f.launchd.services.count(f.sessionLabel) && site != f.sessionLabel)
                    assert(f.launchd.services.at(f.sessionLabel).pid != 54137); // Restarted.
                f.launchd.bootoutFaults.clear();
                if (f.contextRetained()) {
                    auto recovered = f.attempt(false);
                    assert([recovered[@"code"] isEqual:@"identity-recovered"] ||
                           [recovered[@"code"] isEqual:@"activation-required"]);
                    assert(!f.contextRetained());
                    f.assertLegacyRestored(true);
                }
                assert(replayMigrated(f.attempt(true)));
                f.assertMigrated();
                runs += 3;
            }
    }
    // 4. A target job that refuses to stop during rollback. Its files are not
    //    rolled back under it and no legacy session starts beside it, on the
    //    failed request and on a recovery request while launchd still refuses.
    //    Once it stops, recovery restores the legacy installation.
    for (bool brokerStuck : {false, true}) {
        MacBookReplay f;
        const auto stuck = brokerStuck ? f.targetBrokerLabel : f.targetSessionLabel;
        f.onCheckpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-started") {
                f.launchd.bootoutFaults[stuck] = {FakeLaunchd::Bootout::HardFail};
                throw std::runtime_error("injected target verification failure");
            }
        };
        const auto coherent = [&] {
            assert(f.contextRetained());
            assert(f.launchd.listed(stuck));
            assert(!(f.launchd.listed(f.sessionLabel) && f.launchd.listed(f.targetSessionLabel)));
            assert(!f.launchd.listed(f.sessionLabel) && !f.launchd.listed(f.brokerLabel));
            // Every live job still runs exactly the definition published on disk.
            for (const auto& [label, service] : f.launchd.services)
                if (!service.submitted)
                    assert([readPlist(service.path) isEqual:service.definition]);
            assert(
                [readPlist(f.job)[@"Label"] isEqual:@LOOPZ_ID_TARGET_LAUNCHD_LABELS_USER_SESSION]);
            assert(get(f.preferred / "Contents/MacOS/LoopZ Engine") == "new-engine");
            assert(get(f.support / "loopz-routing-broker") == "new-component");
        };
        auto failed = f.attempt(true);
        assert(![failed[@"ok"] isEqual:@YES]);
        assert([failed[@"thrown"] rangeOfString:@"did not stop"].location != NSNotFound);
        coherent();
        if (!brokerStuck)
            assert(f.launchd.listed(f.targetBrokerLabel)); // The live Engine keeps its broker.
        f.onCheckpoint = {};
        auto stillStuck = f.attempt(false); // Relaunch while launchd still refuses.
        assert(![stillStuck[@"ok"] isEqual:@YES]);
        coherent();
        f.launchd.bootoutFaults.clear();
        auto recovered = f.attempt(false);
        assert(!f.contextRetained() && ![recovered[@"ok"] isEqual:@YES]);
        assert(!f.launchd.listed(f.targetSessionLabel) && !f.launchd.listed(f.targetBrokerLabel));
        f.assertLegacyRestored();
        // The target driver was activated before the failure: the legacy
        // driver reload needs the user's explicit activation before a retry.
        assert([recovered[@"audioReloadRequired"] isEqual:@YES]);
        assert([f.attempt(true)[@"legacyReloadCompleted"] isEqual:@YES]);
        f.assertLegacyRestored();
        assert(replayMigrated(f.attempt(true)));
        f.assertMigrated();
        runs += 5;
    }
    // 5. Injected failure, then crash, at every step of the hardware sequence.
    std::vector<std::string> steps;
    {
        MacBookReplay f(true);
        assert(replayMigrated(f.attempt(true)));
        steps = f.phases;
        ++runs;
    }
    assert(steps.size() > 40);
    size_t rolledBack = 0, completedForward = 0;
    for (size_t index = 0; index < steps.size(); ++index)
        for (bool crash : {false, true}) {
            MacBookReplay f(true);
            size_t calls = 0;
            f.onCheckpoint = [&](const char*) {
                if (calls++ == index) {
                    if (crash)
                        throw AudioMaintenanceInterruption();
                    throw std::runtime_error("injected step failure");
                }
            };
            NSDictionary* failed = nil;
            try {
                failed = f.attempt(true);
            } catch (const AudioMaintenanceInterruption&) {
                failed = @{@"ok" : @NO, @"crashed" : @YES};
            }
            ++runs;
            f.onCheckpoint = {};
            const bool committed = fs::exists(f.support / "identity-machine-receipt.plist");
            if (!committed && !f.contextRetained() && !replayMigrated(failed)) {
                // A completed rollback: everything that ran before runs again.
                f.assertLegacyRestored(true);
                ++rolledBack;
            }
            // Relaunch: the editor sends the same request without activation.
            NSDictionary* relaunched = f.attempt(false);
            ++runs;
            assert(!f.contextRetained());
            if (replayMigrated(failed) || replayMigrated(relaunched) ||
                fs::exists(f.support / "identity-machine-receipt.plist")) {
                if (!replayMigrated(relaunched) && !replayMigrated(failed)) {
                    relaunched = f.attempt(true);
                    ++runs;
                }
                f.assertMigrated();
                ++completedForward;
                continue;
            }
            assert([relaunched[@"code"] isEqual:@"identity-recovered"] ||
                   [relaunched[@"code"] isEqual:@"activation-required"]);
            assert([f.currentDefault isEqual:@"physical-out"]);
            if (fs::exists(f.support / "identity-rollback-reload.plist")) {
                // The driver was promoted before rollback: the legacy reload
                // needs the user's explicit activation, then migration retries.
                assert([relaunched[@"code"] isEqual:@"activation-required"] ||
                       [relaunched[@"activationRequired"] isEqual:@YES]);
                auto reloaded = f.attempt(true);
                ++runs;
                assert([reloaded[@"legacyReloadCompleted"] isEqual:@YES]);
            }
            for (const auto& [path, digest] : f.baseline)
                assert(audioTreeDigest(path) == digest);
            assert(f.launchd.listed(f.sessionLabel) && f.launchd.listed(f.brokerLabel) &&
                   f.launchd.listed(f.bridgeLabel));
            assert(!f.launchd.listed(f.targetSessionLabel) &&
                   !f.launchd.listed(f.targetBrokerLabel));
            auto retried = f.attempt(true);
            ++runs;
            if (!replayMigrated(retried))
                std::fprintf(stderr, "step %zu %s crash=%d failed=%s relaunched=%s retried=%s\n",
                             index, steps[index].c_str(), crash, json(failed).c_str(),
                             json(relaunched).c_str(), json(retried).c_str());
            assert(replayMigrated(retried));
            f.assertMigrated();
        }
    assert(rolledBack > 0 && completedForward > 0);
    // 6. States the failed 0.2.4 build could have left on the MacBook: legacy
    //    session booted out, legacy broker still running, prepared journal, and
    //    the context at identity-user-stopping (the session stop failed) or
    //    identity-user-stopped (a broker stop failed). The log does not say which
    //    stop failed, so both are replayed. Relaunch (activate=no) restores them.
    for (const auto& [crashAt, phase] : std::array<std::pair<const char*, const char*>, 2>{
             {{"identity-user-booted-out", "identity-user-stopping"},
              {"identity-user-stopped", "identity-user-stopped"}}}) {
        MacBookReplay f;
        f.onCheckpoint = [&](const char* step) {
            if (std::string_view(step) == crashAt)
                throw AudioMaintenanceInterruption();
        };
        rejects([&] {
            try {
                f.run(true);
            } catch (const AudioMaintenanceInterruption&) {
                throw std::runtime_error("stranded");
            }
        });
        f.onCheckpoint = {};
        assert(f.contextRetained() && !f.launchd.listed(f.sessionLabel) &&
               f.launchd.services.at(f.brokerLabel).pid == 54098);
        assert(
            [readPlist(f.support / "identity-migration/context.plist")[@"phase"] isEqual:@(phase)]);
        f.launchd.defaultTeardown = 5; // Every stop during recovery tears down slowly.
        auto recovered = f.attempt(false);
        assert([recovered[@"code"] isEqual:@"identity-recovered"]);
        assert(!f.contextRetained());
        f.assertLegacyRestored();
        assert(replayMigrated(f.attempt(true)));
        f.assertMigrated();
        runs += 3;
    }
    // 7. The same stranded state, but the legacy broker refuses to stop during
    //    recovery and the first session bootstrap races launchd: the session
    //    is still restored, the journal is kept, and a later relaunch finishes.
    {
        MacBookReplay f;
        f.onCheckpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-user-stopped")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
            assert(false);
        } catch (const AudioMaintenanceInterruption&) {
        }
        f.onCheckpoint = {};
        f.launchd.bootoutFaults[f.brokerLabel] = {FakeLaunchd::Bootout::HardFail};
        f.launchd.bootstrapFailures[f.sessionLabel] = 1;
        auto failed = f.attempt(false);
        assert(![failed[@"ok"] isEqual:@YES] && f.contextRetained());
        assert(f.launchd.listed(f.sessionLabel) && f.launchd.listed(f.brokerLabel));
        assert(f.launchd.services.at(f.brokerLabel).pid == 54098);
        assert([readPlist(f.job) isEqual:f.legacyJob]);
        f.launchd.bootoutFaults.clear();
        auto recovered = f.attempt(false);
        assert([recovered[@"code"] isEqual:@"identity-recovered"] && !f.contextRetained());
        f.assertLegacyRestored();
        assert(replayMigrated(f.attempt(true)));
        f.assertMigrated();
        runs += 4;
    }
    // 8. Login start-up after every no-work exit. The root-only journal folder
    //    must not outlive its transaction, or the login item, which cannot read
    //    it, would never start the Engine again before the machine commit.
    {
        MacBookReplay f;
        assert(!f.loginDefers());
        assert([f.attempt(false)[@"code"] isEqual:@"activation-required"]);
        assert(!f.loginDefers()); // First Continue, before the user allows activation.
        NSMutableDictionary* declined = [f.adapters.request mutableCopy];
        declined[@"consentWaived"] = @{};
        f.adapters.request = declined;
        assert([f.attempt(true)[@"code"] isEqual:@"consent-reprompt-expected"]);
        assert(!f.loginDefers()); // Declined consent.
        f.adapters.request = migrationRequest(@"migrate", @{@"microphone" : @YES});
        const auto account = f.adapters.identityAccount;
        f.adapters.identityAccount = [&](NSString* action) -> NSDictionary* {
            if ([action hasPrefix:@"prepare"])
                return identityPending(@"login-item-approval-required");
            return account(action);
        };
        assert(![f.attempt(true)[@"ok"] isEqual:@YES]);
        assert(!f.loginDefers() && f.launchd.listed(f.sessionLabel)); // Rejected preparation.
        f.adapters.identityAccount = account;
        f.launchd.bootoutFaults[f.brokerLabel] = {FakeLaunchd::Bootout::HardFail};
        assert(![f.attempt(true)[@"ok"] isEqual:@YES]);
        assert(f.contextRetained() && f.loginDefers()); // A real transaction is pending.
        f.launchd.bootoutFaults.clear();
        assert([f.attempt(false)[@"code"] isEqual:@"identity-recovered"]);
        f.assertLegacyRestored();
        assert(!f.loginDefers()); // Completed rollback.
        f.onCheckpoint = [&](const char* phase) {
            if (std::string_view(phase) == "identity-activated")
                throw AudioMaintenanceInterruption();
        };
        try {
            f.run(true);
            assert(false);
        } catch (const AudioMaintenanceInterruption&) {
        }
        assert(f.loginDefers()); // Crashed mid-transaction: still deferred.
        f.onCheckpoint = {};
        f.attempt(false);
        if (fs::exists(f.support / "identity-rollback-reload.plist"))
            assert([f.attempt(true)[@"legacyReloadCompleted"] isEqual:@YES]);
        assert(!f.loginDefers());
        assert(replayMigrated(f.attempt(true)));
        f.assertMigrated();
        assert(!f.loginDefers());
        runs += 9;
    }
    // 9. A restoring bootstrap that fails while another registration occupies
    //    the label (exit 5 or 112) is not a restoration: the request fails and
    //    keeps its journal, and recovery finishes once the label is free.
    for (int exitCode : {5, 112})
        for (bool brokerSite : {false, true}) {
            MacBookReplay f(true);
            // Stop the legacy session (or broker) and fail on the next stop.
            f.launchd.bootoutFaults[brokerSite ? f.bridgeLabel : f.brokerLabel] = {
                FakeLaunchd::Bootout::HardFail};
            const auto occupied = brokerSite ? f.brokerLabel : f.sessionLabel;
            f.launchd.foreignOnBootstrap[occupied] = exitCode;
            auto failed = f.attempt(true);
            assert(![failed[@"ok"] isEqual:@YES] && f.contextRetained());
            assert([failed[@"thrown"] rangeOfString:@"occupied by a different job"].location !=
                   NSNotFound);
            f.launchd.bootoutFaults.clear();
            f.launchd.foreignOnBootstrap.clear();
            f.launchd.services.erase(occupied); // The other registration goes away.
            auto recovered = f.attempt(false);
            assert([recovered[@"code"] isEqual:@"identity-recovered"] && !f.contextRetained());
            f.assertLegacyRestored(true);
            assert([readPlist(f.launchd.services.at(occupied).path)
                isEqual:f.launchd.services.at(occupied).definition]);
            runs += 2;
        }
    // 10. A failed journal write never leaves an unpublished context temporary
    //     that the login item, which cannot read the root-only folder, would
    //     take for a pending transaction. A published unfinished context stays.
    {
        const auto folder = [](MacBookReplay& f) {
            return f.support / "identity-migration";
        };
        const auto temporaries = [&](MacBookReplay& f) {
            size_t count = 0;
            if (fs::exists(folder(f)))
                for (const auto& entry : fs::directory_iterator(folder(f)))
                    count += entry.path().filename().string().rfind(".context-", 0) == 0;
            return count;
        };
        const auto leftover = [&](MacBookReplay& f, const std::string& leaf) {
            fs::create_directories(folder(f));
            fs::permissions(folder(f), fs::perms::owner_all);
            put(folder(f) / leaf, "unpublished");
            chmod((folder(f) / leaf).c_str(), 0600);
        };
        // The first publication (identity-snapshot) fails at the write and at the rename.
        for (const char* stage : {"temporary-write", "rename"}) {
            MacBookReplay f;
            bool failed = false;
            f.adapters.identityContextWrite = [&](const char* at, const std::string&) {
                if (!failed && std::string_view(at) == stage) {
                    failed = true;
                    throw std::runtime_error("injected journal write failure");
                }
            };
            assert(![f.attempt(true)[@"ok"] isEqual:@YES] && failed);
            assert(!f.contextRetained() && temporaries(f) == 0 && !fs::exists(folder(f)));
            assert(!f.loginDefers());
            f.assertLegacyRestored();
            f.adapters.identityContextWrite = {};
            assert(replayMigrated(f.attempt(true)));
            f.assertMigrated();
            runs += 2;
        }
        // A later update fails while its published context must be kept: the
        // failing write's temporary is still unlinked, the context stays pending.
        for (const char* stage : {"temporary-write", "rename"}) {
            MacBookReplay f;
            f.launchd.bootoutFaults[f.brokerLabel] = {FakeLaunchd::Bootout::HardFail};
            f.adapters.identityContextWrite = [&](const char* at, const std::string& phase) {
                if (phase == "identity-rolling-back" && std::string_view(at) == stage)
                    throw std::runtime_error("injected journal write failure");
            };
            assert(![f.attempt(true)[@"ok"] isEqual:@YES]);
            assert(f.contextRetained() && temporaries(f) == 0 && f.loginDefers());
            f.adapters.identityContextWrite = {};
            f.launchd.bootoutFaults.clear();
            assert([f.attempt(false)[@"code"] isEqual:@"identity-recovered"]);
            assert(!fs::exists(folder(f)) && !f.loginDefers());
            f.assertLegacyRestored();
            runs += 2;
        }
        // A writer died before publishing (no context): the next deferred
        // request removes its temporary and the empty folder. Unrecognised
        // entries are never deleted and keep login start-up conservative.
        {
            MacBookReplay f;
            leftover(f, ".context-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
            assert(f.loginDefers());
            assert([f.attempt(false)[@"code"] isEqual:@"activation-required"]);
            assert(temporaries(f) == 0 && !fs::exists(folder(f)) && !f.loginDefers());
            leftover(f, ".context-not-a-uuid");
            assert([f.attempt(false)[@"code"] isEqual:@"activation-required"]);
            assert(fs::exists(folder(f) / ".context-not-a-uuid") && f.loginDefers());
            fs::remove(folder(f) / ".context-not-a-uuid");
            runs += 2;
        }
        // A symlinked journal folder is refused and never traversed: validly
        // named install-owner temporaries in the directory it points to stay.
        {
            MacBookReplay f;
            const auto outside = f.root / "unrelated-root-owned-journal";
            fs::create_directory(outside);
            fs::permissions(outside, fs::perms::owner_all);
            const auto victim =
                outside / (".context-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
            put(victim, "unrelated context temporary");
            chmod(victim.c_str(), 0600);
            fs::create_directory_symlink(outside, folder(f));
            auto refused = f.attempt(false);
            assert(![refused[@"ok"] isEqual:@YES]);
            assert(fs::exists(victim) && get(victim) == "unrelated context temporary");
            assert(fs::is_symlink(fs::symlink_status(folder(f))));
            assert(f.launchd.listed(f.sessionLabel) && f.launchd.listed(f.brokerLabel));
            fs::remove(folder(f));
            runs += 1;
        }
        // A temporary-named link inside the real folder is neither followed
        // nor removed; the unrecognised entry keeps login start-up cautious.
        {
            MacBookReplay f;
            const auto target = f.root / "unrelated-context-file";
            put(target, "unrelated");
            fs::create_directories(folder(f));
            fs::permissions(folder(f), fs::perms::owner_all);
            const auto link =
                folder(f) / (".context-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
            fs::create_symlink(target, link);
            assert([f.attempt(false)[@"code"] isEqual:@"activation-required"]);
            assert(get(target) == "unrelated" && fs::is_symlink(fs::symlink_status(link)));
            assert(f.loginDefers());
            fs::remove(link);
            assert([f.attempt(false)[@"code"] isEqual:@"activation-required"]);
            assert(!fs::exists(folder(f)) && !f.loginDefers());
            runs += 2;
        }
        // A completed rollback with a temporary left by a dead writer.
        {
            MacBookReplay f;
            f.launchd.bootoutFaults[f.brokerLabel] = {FakeLaunchd::Bootout::HardFail};
            assert(![f.attempt(true)[@"ok"] isEqual:@YES] && f.contextRetained());
            leftover(f, ".context-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
            f.launchd.bootoutFaults.clear();
            assert([f.attempt(false)[@"code"] isEqual:@"identity-recovered"]);
            assert(!fs::exists(folder(f)) && !f.loginDefers());
            f.assertLegacyRestored();
            runs += 2;
        }
    }
    std::printf("MacBook replay: %zu helper runs over %zu steps (%zu rolled back, %zu completed "
                "forward) passed\n",
                runs, steps.size(), rolledBack, completedForward);
}
} // namespace
int main(int argc, const char* argv[]) {
    @autoreleasepool {
        if (argc == 2 && std::string_view(argv[1]) == "--identity-cleanup-fixtures") {
            identityLocationRollbackRegressions();
            identityCleanupRecoveryRegressions();
            identityRecoveryReviewRegressions();
            return 0;
        }
        if (argc == 2 && std::string_view(argv[1]) == "--identity-review-fixtures") {
            identityReviewRegressions();
            identityRereviewRegressions();
            identityThirdReviewRegressions();
            identityMachineFirstRegressions();
            identitySecondReviewRegressions();
            identityOpusReviewRegressions();
            identityRequestRegressions();
            identityAccountFinishRegressions();
            identityNoSessionConsentPreflightRegressions();
            identityLocationRollbackRegressions();
            identityCleanupRecoveryRegressions();
            identityRecoveryReviewRegressions();
            return 0;
        }
        if (argc == 2 && std::string_view(argv[1]) == "--macbook-replay") {
            identityMacBookReplayRegressions();
            return 0;
        }
        if (argc == 2 && std::string_view(argv[1]) == "--identity-editor-replies") {
            std::puts(json(identityEditorReplyFixtures()).c_str());
            return 0;
        }
        if (argc == 3 && std::string_view(argv[1]) == "--identity-fixture") {
            NSDictionary* result = identityPythonFixture(argv[2]);
            std::puts(json(result).c_str());
            return 0;
        }
        assert(argc == 1);
        const auto validation = decodeRouteDocumentJSON(audioValidationDocument(true));
        assert(validation.devices.size() == 1 && validation.devices[0].routing.outputChannels == 2);
        assert(validation.devices[0].bindings.empty() &&
               validation.devices[0].routing.sources.empty() &&
               validation.devices[0].monitors.empty());
        assert(decodeRouteDocumentJSON(audioValidationDocument(false)).devices.empty());
        const std::string audioBase =
            "/System/Library/Frameworks/CoreAudio.framework/Versions/A/XPCServices/";
        assert(isolatedAudioHostPath(audioBase +
                                     "com.apple.audio.Core-Audio-Driver-Service.xpc/Contents/MacOS/"
                                     "com.apple.audio.Core-Audio-Driver-Service"));
        assert(isolatedAudioHostPath(
            audioBase + "com.apple.audio.Core-Audio-Driver-Service.helper.xpc/Contents/MacOS/"
                        "com.apple.audio.Core-Audio-Driver-Service.helper"));
        assert(!isolatedAudioHostPath("/usr/sbin/coreaudiod"));
        assert(!isolatedAudioHostPath("/tmp/com.apple.audio.Core-Audio-Driver-Service"));
        {
            Fixture fixture;
            const auto directory = fixture.root / "ownership";
            fs::create_directories(directory / "nested");
            const auto file = directory / "nested/file";
            put(file, "owned payload");
            chmod(file.c_str(), 0600);
            protectAudioTree(directory, getuid(), getgid());
            struct stat info{};
            assert(!lstat(file.c_str(), &info) && (info.st_mode & 0777) == 0644);
            fs::create_symlink(fixture.root / "source/0", directory / "escape");
            rejects([&] {
                protectAudioTree(directory, getuid(), getgid());
            });
            assert(fs::is_symlink(directory / "escape"));
            rejects([&] {
                protectAudioTree(directory / "escape", getuid(), getgid());
            });
        }
        maintenanceEntryPointRegressions();
        identityMigrationRegressions();
        identityReviewRegressions();
        identityRereviewRegressions();
        identityThirdReviewRegressions();
        identityMachineFirstRegressions();
        identitySecondReviewRegressions();
        identityOpusReviewRegressions();
        identityRequestRegressions();
        identityAccountFinishRegressions();
        identityNoSessionConsentPreflightRegressions();
        identityLocationRollbackRegressions();
        identityCleanupRecoveryRegressions();
        identityRecoveryReviewRegressions();
        jobPublicationPinsTheUserDirectory();
        normalCommitAndIdempotency();
        interruptionRestoresOriginalAndMissingComponents();
        failedPromotionRestoresOnlyItsOwnChanges();
        unknownReplacementPreservesRecovery();
        missingPromotedFileCanRecover();
        linksAndEscapingJournalAreRejected();
        unsafeRecoveryPermissionsAreRejected();
        mappedImageSafety();
    }
}
