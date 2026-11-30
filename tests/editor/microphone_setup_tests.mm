#include "../../native/platform/macos/desktop/microphone_setup.hpp"
#import <Foundation/Foundation.h>
#include <loopz/macos/application_capture_signal.hpp>
#include <vector>
#include <dlfcn.h>
#include <unistd.h>
#include <cassert>
#include <cerrno>
#include <filesystem>
#include <functional>
#include <sys/wait.h>
#include <thread>

using namespace loopz::macos;
using namespace std::chrono_literals;

static void refuses(const std::function<void()>& operation) {
    bool refused = false;
    try {
        operation();
    } catch (const std::exception&) {
        refused = true;
    }
    assert(refused);
}

static void refusesConsent(const char* reason, const std::function<void()>& operation,
                           const char* message = "Invalid application capture consent response.") {
    bool refused = false;
    try {
        operation();
    } catch (const std::exception& error) {
        refused = std::string_view(error.what()) == message;
    }
    if (!refused)
        std::fprintf(stderr, "Consent fixture failed: %s\n", reason);
    assert(refused);
}

static void applicationConsent() {
    using Permission = ApplicationCapturePermission;
    assert(liveApplicationCapturePermission() == Permission::Unverified);
    assert(applicationCapturePermission({true, true, true, true}) == Permission::Denied);
    for (unsigned bits = 0; bits < 8; ++bits) {
        ApplicationCaptureEvidence evidence{bool(bits & 1), bool(bits & 2), bool(bits & 4), false};
        assert(applicationCapturePermission(evidence) ==
               (bits == 7 ? Permission::Authorized : Permission::Unverified));
    }
    for (int failure = 0; failure < 4; ++failure) {
        std::vector<int> order;
        const auto evidence = verifyApplicationCapture({[&] {
                                                            order.push_back(1);
                                                            return failure != 1;
                                                        },
                                                        [&] {
                                                            order.push_back(2);
                                                            return failure != 2;
                                                        },
                                                        [&] {
                                                            order.push_back(3);
                                                            return failure != 3;
                                                        },
                                                        [&] {
                                                            return failure == 1;
                                                        }});
        assert(order == (failure == 1   ? std::vector<int>{1}
                         : failure == 2 ? std::vector<int>{1, 2}
                                        : std::vector<int>{1, 2, 3}));
        assert(applicationCapturePermission(evidence) == (failure == 0   ? Permission::Authorized
                                                          : failure == 1 ? Permission::Denied
                                                                         : Permission::Unverified));
    }
    recordApplicationCaptureProof({true, true, false, false});
    assert(liveApplicationCapturePermission() == Permission::Unverified);
    recordApplicationCaptureProof({true, true, true, false});
    assert(liveApplicationCapturePermission() == Permission::Authorized);
    recordApplicationCaptureProof({true, true, true, true});
    assert(liveApplicationCapturePermission() == Permission::Denied);
    recordApplicationCaptureProof({});
    std::vector<float> samples(48000 * 2);
    for (size_t frame = 0; frame < samples.size() / 2; ++frame)
        for (unsigned channel = 0; channel < 2; ++channel)
            samples[frame * 2 + channel] =
                applicationCaptureTestSample(frame + 173, 48000, channel);
    assert(applicationCaptureKnownSignal(samples, 48000));
    for (size_t frame = 0; frame < samples.size() / 2; ++frame)
        samples[frame * 2 + 1] = samples[frame * 2];
    assert(!applicationCaptureKnownSignal(samples, 48000));
    std::fill(samples.begin(), samples.end(), 0.0f);
    assert(!applicationCaptureKnownSignal(samples, 48000));
    std::fill(samples.begin(), samples.end(), 0.0001f);
    assert(!applicationCaptureKnownSignal(samples, 48000));
    assert(!applicationCaptureKnownSignal(samples, 0));
    assert(!applicationCaptureKnownSignal(std::span(samples.data(), 12), 48000));
    const char* modes[]{"--permission-status", "--request-microphone",
                        "--verify-application-capture", "--application-capture-test-source"};
    for (int mode = 0; mode < 4; ++mode) {
        const char* argv[]{"Engine", modes[mode], "--tone"};
        assert(consentCommand(2, argv) != ConsentCommand::None);
        assert(consentCommand(3, argv) == ConsentCommand::Invalid);
        const char* duplicate[]{"Engine", modes[mode], modes[mode]};
        assert(consentCommand(3, duplicate) == ConsentCommand::Invalid);
    }
    const char* normal[]{"Engine", "--tone"};
    assert(consentCommand(2, normal) == ConsentCommand::None);
    for (NSString* status in @[ @"denied", @"unverified", @"authorized" ]) {
        const bool authorized = [status isEqual:@"authorized"];
        NSDictionary* object = @{
            @"version" : @1,
            @"applicationCapture" : status,
            @"tapStarted" : @(authorized),
            @"sourceStarted" : @(authorized),
            @"knownSignal" : @(authorized),
            @"denied" : @([status isEqual:@"denied"]),
            @"detail" : @"fixture"
        };
        auto encode = [](NSDictionary* value) {
            NSData* bytes = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
            return std::string(static_cast<const char*>(bytes.bytes), bytes.length);
        };
        SessionCommandResult response{authorized ? 0 : 1, encode(object), "posix-spawn-disclaimed"};
        NSDictionary* decoded = decodeMigrationConsent(@"applicationCapture", response);
        assert([decoded[@"status"] isEqual:status]);
        assert([decoded[@"launchMechanism"] isEqual:@"posix-spawn-disclaimed"]);
        NSMutableDictionary* bad = [object mutableCopy];
        bad[@"applicationCapture"] = authorized ? @"denied" : @"authorized";
        refusesConsent("status-evidence disagreement", [&] {
            decodeMigrationConsent(@"applicationCapture",
                                   {response.exitCode, encode(bad), "posix-spawn-disclaimed"});
        });
        bad = [object mutableCopy];
        // Preserve the semantic value so the Boolean type guard is the only
        // failing condition, even when the source never started.
        bad[@"knownSignal"] = [object[@"knownSignal"] boolValue] ? @1 : @0;
        refusesConsent("numeric boolean", [&] {
            decodeMigrationConsent(@"applicationCapture",
                                   {response.exitCode, encode(bad), "posix-spawn-disclaimed"});
        });
        bad = [object mutableCopy];
        bad[@"extra"] = @YES;
        refusesConsent("extra field", [&] {
            decodeMigrationConsent(@"applicationCapture",
                                   {response.exitCode, encode(bad), "posix-spawn-disclaimed"});
        });
        bad = [object mutableCopy];
        bad[@"version"] = @YES;
        refusesConsent("boolean version", [&] {
            decodeMigrationConsent(@"applicationCapture",
                                   {response.exitCode, encode(bad), "posix-spawn-disclaimed"});
        });
        refusesConsent("exit-code disagreement", [&] {
            decodeMigrationConsent(@"applicationCapture",
                                   {authorized ? 1 : 0, response.output, "posix-spawn-disclaimed"});
        });
    }
    refusesConsent(
        "unknown kind",
        [] {
            decodeMigrationConsent(@"wrong", {0, "{}", "posix-spawn-disclaimed"});
        },
        "Unknown migration consent kind.");
    refusesConsent("empty response", [] {
        decodeMigrationConsent(@"applicationCapture", {0, "{}", "posix-spawn-disclaimed"});
    });
    // Responsibility rejection is tested independently of the field guards.
    refusesConsent(
        "inherited launch",
        [] {
            decodeMigrationConsent(@"applicationCapture", {0, "{}", "posix-spawn-inherited"});
        },
        "The consent launch did not disclaim responsibility.");
    // Production validation must construct a host without inspecting or launching
    // the actual installed Engine; the former empty SessionPaths always threw.
    auto host = makeMigrationConsentHost("/private/tmp/loopz-test-engine.app", "anchor apple");
    assert(host);
    bool reachedValidation = false;
    try {
        host->validateEngine();
    } catch (const std::exception& error) {
        reachedValidation =
            std::string(error.what()).find("Background routing requires") == std::string::npos;
    }
    assert(
        reachedValidation); // A missing fixture bundle fails signature validation, not construction.
    std::atomic<bool> cancelled{false};
    auto request = productionMigrationConsentRequest();
    assert([request(@"microphone", cancelled)[@"status"] isEqual:@"cancelled"]);
    assert([request(@"applicationCapture", cancelled)[@"status"] isEqual:@"cancelled"]);

    assert([request(@"wrong", cancelled)[@"status"] isEqual:@"unverified"]);
    assert([request(@"microphone", cancelled)[@"launchMechanism"] isEqual:@"not-launched"]);
    std::atomic<bool> running{true};
    int validations = 0, commands = 0;
    auto validation = [&](const std::filesystem::path& path, const std::string& requirement) {
        ++validations;
        assert(path ==
               "/Applications/LoopZ.app/Contents/Resources/AudioComponents/LoopZ Engine.app");
        assert(requirement.starts_with(
            "identifier \"io.s-dev.loopz.engine\" and anchor apple generic"));
        assert(requirement.find(" or ") == std::string::npos);
        assert(requirement.find("certificate 1[field.1.2.840.113635.100.6.2.6] exists") !=
               std::string::npos);
        assert(requirement.find("certificate leaf[field.1.2.840.113635.100.6.1.13] exists") !=
               std::string::npos);
        assert(requirement.find("certificate leaf[subject.OU] = \"") != std::string::npos);
    };
    auto command = [&](const std::vector<std::string>& arguments, auto timeout, const auto& active,
                       auto responsibility) {
        assert(validations > commands);
        ++commands;
        assert(arguments.size() == 2 &&
               arguments[0] == "/Applications/LoopZ.app/Contents/Resources/AudioComponents/LoopZ "
                               "Engine.app/Contents/MacOS/LoopZ Engine");
        assert(active.load() && timeout > 0ms && timeout <= 65s);
        assert(responsibility == SessionCommandResponsibility::Disclaim);
        if (arguments[1] == "--request-microphone")
            return SessionCommandResult{
                1, R"({"microphone":"denied","requested":true,"requestCompleted":true})",
                "posix-spawn-disclaimed"};
        assert(arguments[1] == "--verify-application-capture");
        return SessionCommandResult{
            1,
            R"({"version":1,"applicationCapture":"unverified","tapStarted":true,"sourceStarted":true,"knownSignal":false,"denied":false,"detail":"known-signal-not-received"})",
            "posix-spawn-disclaimed"};
    };
    request = makeMigrationConsentRequest(validation, command);
    assert([request(@"microphone", running)[@"status"] isEqual:@"denied"]);
    assert([request(@"applicationCapture", running)[@"status"] isEqual:@"unverified"]);
    assert(validations == 2 && commands == 2);
    for (const auto failure : {SessionCommandFailure::Cancelled, SessionCommandFailure::TimedOut,
                               SessionCommandFailure::LaunchFailed}) {
        auto failing = makeMigrationConsentRequest(
            validation, [&](const auto&, auto, const auto&, auto) -> SessionCommandResult {
                throw SessionCommandError(failure, "fixture",
                                          failure != SessionCommandFailure::LaunchFailed);
            });
        NSString* expected = failure == SessionCommandFailure::Cancelled  ? @"cancelled"
                             : failure == SessionCommandFailure::TimedOut ? @"timeout"
                                                                          : @"engine-unavailable";
        assert([failing(@"microphone", running)[@"status"] isEqual:expected]);
        assert([failing(@"microphone", running)[@"launchMechanism"]
            isEqual:failure == SessionCommandFailure::LaunchFailed ? @"not-launched"
                                                                   : @"posix-spawn-disclaimed"]);
    }
    auto invalid =
        makeMigrationConsentRequest(validation, [](const auto&, auto, const auto&, auto) {
            return SessionCommandResult{0, "{}", "posix-spawn-disclaimed"};
        });
    assert([invalid(@"applicationCapture", running)[@"status"] isEqual:@"unverified"]);
    auto unavailable = makeMigrationConsentRequest(
        [](const auto&, const auto&) {
            throw std::runtime_error("fixture-invalid-signature");
        },
        command);
    assert([unavailable(@"microphone", running)[@"status"] isEqual:@"engine-unavailable"]);
    assert(commands == 2);
}
int main(int argc, char* argv[]) {
    if (argc == 2 && std::string_view(argv[1]) == "--live-proof") {
        std::puts(permissionName(liveApplicationCapturePermission()));
        return 0;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--responsibility") {
        using Responsible = pid_t (*)(pid_t);
        auto responsible = reinterpret_cast<Responsible>(
            dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"));
        std::printf("%d %d\n", getpid(), responsible ? responsible(getpid()) : -1);
        return 0;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--sleep") {
        std::this_thread::sleep_for(10s);
        return 0;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--flood") {
        for (int i = 0; i < 100000; ++i)
            std::puts("bounded-child-output");
        return 0;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--denied") {
        std::fputs("Simulated foreground launch diagnostic\n", stderr);
        std::puts("{\"microphone\":\"denied\",\"requested\":true,\"requestCompleted\":true}");
        return 1;
    }
    @autoreleasepool {
        applicationConsent();
        auto allowed = decodeMicrophoneSetup(
            {0, R"({"microphone":"authorized","requested":true,"requestCompleted":true})"});
        assert(allowed.status == MicrophonePermission::Authorized && allowed.requested &&
               allowed.completed);
        auto existing = decodeMicrophoneSetup(
            {0, R"({"microphone":"authorized","requested":false,"requestCompleted":false})"});
        assert(existing.status == MicrophonePermission::Authorized && !existing.requested &&
               existing.completed);
        auto pending = decodeMicrophoneSetup(
            {1, R"({"microphone":"not-determined","requested":true,"requestCompleted":false})"});
        assert(pending.status == MicrophonePermission::NotDetermined && pending.requested &&
               !pending.completed);
        for (const auto* name : {"denied", "restricted", "unknown"}) {
            const auto result = decodeMicrophoneSetup(
                {1, std::string("{\"microphone\":\"") + name +
                        "\",\"requested\":false,\"requestCompleted\":false}"});
            assert(!result.requested && result.completed);
        }
        for (const auto* malformed :
             {"null", "[]", "{}",
              R"({"microphone":"authorized","requested":1,"requestCompleted":true})",
              R"({"microphone":"authorized","requested":false,"requestCompleted":true})",
              R"({"microphone":"invented","requested":true,"requestCompleted":true})",
              R"({"microphone":"authorized","requested":true,"requestCompleted":true,"extra":1})"})
            refuses([&] {
                (void)decodeMicrophoneSetup({0, malformed});
            });
        refuses([] {
            (void)decodeMicrophoneSetup(
                {1, R"({"microphone":"authorized","requested":true,"requestCompleted":true})"});
        });
        refuses([] {
            (void)decodeMicrophoneSetup(
                {0, R"({"microphone":"denied","requested":true,"requestCompleted":true})"});
        });

        const auto executable = std::filesystem::absolute(argv[0]).string();
        const auto denied = decodeMicrophoneSetup(sessionCommand(
            {executable, "--denied"}, 5s, nullptr, SessionCommandOutput::StandardOutput));
        assert(denied.status == MicrophonePermission::Denied && denied.requested &&
               denied.completed);
        assert(sessionCommand({executable, "--denied"}).output.find("Simulated foreground") !=
               std::string::npos);
        // Disclaimed binaries on /Volumes may need a separate volume privacy
        // grant before dyld can open them. Keep this capture-free fixture in a
        // private local temporary directory; never grant/reset volume consent.
        char location[] = "/private/tmp/loopz-consent-XXXXXX";
        assert(mkdtemp(location));
        const auto privateExecutable = (std::filesystem::path(location) / "fixture").string();
        std::filesystem::copy_file(executable, privateExecutable);
        const auto owned = sessionCommand({privateExecutable, "--denied"}, 5s, nullptr,
                                          SessionCommandOutput::StandardOutput, 65536,
                                          SessionCommandResponsibility::Disclaim);
        assert(owned.launchMechanism == "posix-spawn-disclaimed");
        const auto attribution = sessionCommand({privateExecutable, "--responsibility"}, 5s,
                                                nullptr, SessionCommandOutput::StandardOutput,
                                                65536, SessionCommandResponsibility::Disclaim);
        int childPid = 0, responsiblePid = 0;
        assert(std::sscanf(attribution.output.c_str(), "%d %d", &childPid, &responsiblePid) == 2);
        assert(childPid > 0 && childPid == responsiblePid);
        recordApplicationCaptureProof({true, true, true, false});
        assert(sessionCommand({privateExecutable, "--live-proof"}).output == "unverified\n");
        assert(liveApplicationCapturePermission() == ApplicationCapturePermission::Authorized);
        recordApplicationCaptureProof({});
        std::filesystem::remove_all(location);

        assert(sessionCommand({executable, "--denied"}).launchMechanism == "posix-spawn-inherited");
        refuses([&] {
            (void)sessionCommand({executable, "--sleep"}, 0ms);
        });
        refuses([&] {
            (void)sessionCommand({executable, "--sleep"}, 71s);
        });
        auto started = std::chrono::steady_clock::now();
        refuses([&] {
            (void)sessionCommand({executable, "--sleep"}, 30ms);
        });
        assert(std::chrono::steady_clock::now() - started < 2s);
        std::atomic<bool> running{true};
        std::jthread cancel([&] {
            std::this_thread::sleep_for(30ms);
            running.store(false);
        });
        started = std::chrono::steady_clock::now();
        refuses([&] {
            (void)sessionCommand({executable, "--sleep"}, 5s, &running);
        });
        assert(std::chrono::steady_clock::now() - started < 2s);
        refuses([&] {
            (void)sessionCommand({executable, "--denied"}, 5s, &running);
        });
        refuses([&] {
            (void)sessionCommand({executable, "--flood"});
        });
        int status = 0;
        assert(waitpid(-1, &status, WNOHANG) == -1 && errno == ECHILD);
    }
}
