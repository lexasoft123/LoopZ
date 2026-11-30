#include "../../native/platform/macos/desktop/audio_maintenance_client_testing.hpp"
#include <cassert>
#include "../../native/platform/macos/desktop/audio_maintenance.hpp"
#include "../../native/platform/macos/desktop/audio_maintenance_service.hpp"
#include <chrono>
#include <vector>
#include <cmath>
using namespace loopz::macos;

namespace loopz::macos {
// The standalone transport fixture does not include the login migration observer.
void observeIdentityMaintenanceResult(NSDictionary*) {}
} // namespace loopz::macos

@interface FixtureRegistration : NSObject
@property SMAppServiceStatus status;
@property SMAppServiceStatus afterRegistration;
@property int registrations;
@property int unregistrations;
@property int failures;
@property BOOL retainRegistration;
@property BOOL unregisterError;
@property BOOL launchDenied;
@end
@implementation FixtureRegistration
- (BOOL)registerAndReturnError:(NSError**)error {
    self.registrations += 1;
    if (self.launchDenied) {
        *error = [NSError errorWithDomain:@"SMAppServiceErrorDomain"
                                     code:kSMErrorLaunchDeniedByUser
                                 userInfo:nil];
        return NO;
    }
    if (self.failures > 0) {
        self.failures -= 1;
        *error = [NSError errorWithDomain:@"SMAppServiceErrorDomain" code:1 userInfo:nil];
        return NO;
    }
    self.status = self.afterRegistration;
    return YES;
}
- (void)unregisterWithCompletionHandler:(void (^)(NSError*))completion {
    self.unregistrations += 1;
    if (!self.retainRegistration)
        self.status = SMAppServiceStatusNotRegistered;
    completion(self.unregisterError ? [NSError errorWithDomain:@"fixture" code:42 userInfo:nil]
                                    : nil);
}
@end

namespace {
NSDictionary* unavailable() {
    return @{@"ok" : @NO, @"code" : @"helper-unavailable"};
}
struct Fixture {
    FixtureRegistration* service = [FixtureRegistration new];
    AudioMaintenanceClientState state;
    AudioMaintenanceClientOperations ops;
    NSData* fingerprint = [@"same" dataUsingEncoding:NSUTF8StringEncoding];
    NSData* saved = [@"same" dataUsingEncoding:NSUTF8StringEncoding];
    int probes = 0, actions = 0, brokenProbes = 0;
    bool locked = false;
    std::vector<double> delays;
    Fixture() {
        service.status = SMAppServiceStatusEnabled;
        service.afterRegistration = SMAppServiceStatusEnabled;
        ops.state = &state;
        ops.waitForUnregister = [](dispatch_semaphore_t done, double seconds) {
            assert(seconds == 15.0);
            return dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) == 0;
        };
        ops.service = [this] {
            return (SMAppService*)service;
        };
        ops.registerApp = [] {
            return true;
        };
        ops.fingerprint = [this] {
            return fingerprint;
        };
        ops.savedFingerprint = [this] {
            return saved;
        };
        ops.saveFingerprint = [this](NSData* value) {
            saved = value;
        };
        ops.busy = [this] {
            return locked;
        };
        ops.sleep = [this](double delay) {
            delays.push_back(delay);
        };
        ops.exchange = [this](NSString* action, double start, double operation,
                              const std::function<void()>& started) -> NSDictionary* {
            if (start == 1.0)
                return @{@"ok" : @YES}; // Concurrent progress poll.
            assert(start >= 12.0 && start <= 15.0);
            if ([action isEqual:@"status"]) {
                assert(operation == 0);
                ++probes;
                return probes <= brokenProbes
                           ? unavailable()
                           : @{@"ok" : @NO,
                               @"detail" : @"Audio maintenance request was rejected."};
            }
            ++actions;
            assert(operation == audioMaintenanceOperationTimeout);
            assert(
                [requestAudioMaintenance(@"status", ops)[@"maintenancePhase"] isEqual:@"checking"]);
            started();
            assert([requestAudioMaintenance(@"status", ops)[@"maintenancePhase"]
                isEqual:@"maintaining"]);
            return @{@"ok" : @YES};
        };
    }
};
void registrationRecovery() {
    {
        Fixture f;
        assert([requestAudioMaintenance(@"repair", f.ops)[@"ok"] isEqual:@YES]);
        assert(f.probes == 1 && f.actions == 1 && !f.service.unregistrations &&
               !f.service.registrations);
        assert(
            [requestAudioMaintenance(@"status", f.ops)[@"maintenancePhase"] isEqual:@"checking"]);
    }
    {
        Fixture f;
        f.brokenProbes = 1;     // Enabled BTM entry, but launchd cannot launch it.
        f.service.failures = 2; // Preserve the bounded post-unregister retry.
        assert([requestAudioMaintenance(@"install", f.ops)[@"ok"] isEqual:@YES]);
        assert(f.probes == 2 && f.actions == 1);
        assert(f.service.unregistrations == 1 && f.service.registrations == 3);
        assert(f.delays == std::vector<double>({2.0, 0.25, 0.25}));
    }
    {
        Fixture f;
        f.brokenProbes = 20; // Never loop beyond one unregister/re-register.
        auto value = requestAudioMaintenance(@"repair", f.ops);
        assert([value[@"code"] isEqual:@"helper-unavailable"]);
        assert(f.probes == 2 && f.actions == 0);
        assert(f.service.unregistrations == 1 && f.service.registrations == 1);
    }
    {
        Fixture f;
        f.brokenProbes = 1;
        f.service.afterRegistration = SMAppServiceStatusRequiresApproval;
        assert([requestAudioMaintenance(@"install", f.ops)[@"code"] isEqual:@"approval-required"]);
        assert(f.probes == 1 && f.actions == 0 && f.service.unregistrations == 1);
        assert([requestAudioMaintenance(@"status", f.ops)[@"registrationStatus"] integerValue] ==
               SMAppServiceStatusRequiresApproval);
        f.service.status = SMAppServiceStatusEnabled;
        assert([requestAudioMaintenance(@"install", f.ops)[@"ok"] isEqual:@YES]);
        assert(f.probes == 2 && f.actions == 1 && f.service.unregistrations == 1);
    }
    {
        Fixture f;
        f.service.status = SMAppServiceStatusRequiresApproval;
        assert([requestAudioMaintenance(@"repair", f.ops)[@"code"] isEqual:@"approval-required"]);
        assert(!f.probes && !f.actions && !f.service.unregistrations);
    }
    {
        Fixture f;
        f.brokenProbes = 1;
        f.locked = true;
        assert([requestAudioMaintenance(@"repair", f.ops)[@"code"] isEqual:@"busy"]);
        assert(!f.actions && !f.service.unregistrations);
    }
    for (bool error : {false, true}) {
        Fixture f;
        f.brokenProbes = 1;
        f.service.retainRegistration = YES;
        f.service.unregisterError = error;
        auto result = requestAudioMaintenance(@"repair", f.ops);
        assert([result[@"code"] isEqual:error ? @"helper-unregister-failed" : @"helper-stopping"]);
        assert(f.service.unregistrations == 1 && !f.service.registrations && !f.actions);
    }

    {
        Fixture f;
        f.saved = nil; // App upgrade continues to refresh the registration.
        assert([requestAudioMaintenance(@"update", f.ops)[@"ok"] isEqual:@YES]);
        assert(f.service.unregistrations == 1 && f.service.registrations == 1);
    }
    {
        Fixture f;
        // Repeated quick operations model the normal two-second helper exit;
        // every launch probe must allow the ten-second respawn throttle.
        for (int call = 0; call < 4; ++call)
            assert([requestAudioMaintenance(@"repair", f.ops)[@"ok"] isEqual:@YES]);
        assert(!f.service.unregistrations && !f.service.registrations);
    }
    {
        Fixture f;
        f.saved = nil;
        f.service.retainRegistration = YES;
        int settles = 0;
        f.ops.sleep = [&](double seconds) {
            if (seconds == 0.1 && ++settles == 2)
                f.service.status = SMAppServiceStatusNotRegistered;
        };
        assert([requestAudioMaintenance(@"update", f.ops)[@"ok"] isEqual:@YES]);
        assert(settles == 2 && f.service.registrations == 1);
    }
    {
        Fixture f;
        f.brokenProbes = 100;
        for (int call = 0; call < 5; ++call)
            assert(
                [requestAudioMaintenance(@"repair", f.ops)[@"code"] isEqual:@"helper-unavailable"]);
        assert(f.service.unregistrations == 1 && f.service.registrations == 1);
        assert(f.probes == 6 && !f.actions);
    }
    {
        Fixture f;
        f.brokenProbes = 100;
        f.service.afterRegistration = SMAppServiceStatusRequiresApproval;
        assert([requestAudioMaintenance(@"repair", f.ops)[@"code"] isEqual:@"approval-required"]);
        f.service.status = SMAppServiceStatusEnabled;
        assert([requestAudioMaintenance(@"status", f.ops)[@"registrationStatus"] isEqual:@1]);
        for (int call = 0; call < 4; ++call)
            assert(
                [requestAudioMaintenance(@"repair", f.ops)[@"code"] isEqual:@"helper-unavailable"]);
        assert(f.service.unregistrations == 1 && f.service.registrations == 1);
    }
    {
        Fixture f;
        f.saved = nil;
        f.brokenProbes = 100;
        assert([requestAudioMaintenance(@"update", f.ops)[@"code"] isEqual:@"helper-unavailable"]);
        assert(f.service.unregistrations == 1 && f.service.registrations == 1 && f.probes == 1);
        assert(f.state.recoveredFingerprints.empty()); // No forced recovery after fresh register.
    }
    {
        Fixture f;
        f.service.status = SMAppServiceStatusRequiresApproval;
        assert([requestAudioMaintenance(@"install", f.ops)[@"code"] isEqual:@"approval-required"]);
        f.service.status = SMAppServiceStatusEnabled;
        requestAudioMaintenance(@"status", f.ops); // Approval observed by UI poll.
        f.brokenProbes = 100;
        assert([requestAudioMaintenance(@"install", f.ops)[@"code"] isEqual:@"helper-unavailable"]);
        assert(!f.service.unregistrations && !f.service.registrations);
    }
    {
        Fixture f;
        f.brokenProbes = 100;
        requestAudioMaintenance(@"repair", f.ops);
        f.fingerprint = f.saved = [@"other" dataUsingEncoding:NSUTF8StringEncoding];
        requestAudioMaintenance(@"repair", f.ops);
        assert(f.state.recoveredFingerprints.size() == 2);
        assert(f.service.unregistrations == 2); // Once for each fingerprint, not a global ban.
    }
    {
        Fixture f;
        f.saved = nil;
        f.ops.waitForUnregister = [](dispatch_semaphore_t, double seconds) {
            assert(seconds == 15.0); // Ordinary updates retain the original allowance.
            return false;
        };
        assert([requestAudioMaintenance(@"update", f.ops)[@"code"] isEqual:@"helper-stopping"]);
    }
    {
        Fixture f;
        f.brokenProbes = 1;
        int appCalls = 0;
        f.ops.registerApp = [&] {
            return ++appCalls == 1;
        };
        auto failure = requestAudioMaintenance(@"repair", f.ops);
        assert([failure[@"code"] isEqual:@"app-registration-failed"]);
        assert([failure[@"detail"] containsString:@"app identity"]);
    }
    {
        Fixture f;
        f.saved = nil;
        f.service.status = SMAppServiceStatusNotRegistered;
        f.service.launchDenied = YES;
        assert([requestAudioMaintenance(@"install", f.ops)[@"code"] isEqual:@"approval-required"]);
        f.service.launchDenied = NO;
        f.service.status = SMAppServiceStatusEnabled;
        requestAudioMaintenance(@"status", f.ops);
        f.brokenProbes = 100;
        assert([requestAudioMaintenance(@"install", f.ops)[@"code"] isEqual:@"helper-unavailable"]);
        assert(!f.service.unregistrations);
        assert(f.state.recoveredFingerprints.empty());
    }
    {
        Fixture f;
        f.fingerprint = nil;
        assert([requestAudioMaintenance(@"repair", f.ops)[@"code"] isEqual:@"incomplete-app"]);
        assert(!f.probes && !f.service.unregistrations);
    }
    {
        Fixture f;
        f.brokenProbes = 1;
        f.service.failures = 100;
        auto failure = requestAudioMaintenance(@"repair", f.ops);
        assert([failure[@"code"] isEqual:@"helper-registration-failed"]);
        assert([failure[@"errorDomain"] isEqual:@"SMAppServiceErrorDomain"]);
    }
}
void longRestartTransport() {
    Fixture f;
    int waits = 0, started = 0;
    double fakeSeconds = 0;
    std::function<void(NSDictionary*)> completion;
    AudioMaintenanceTransport transport;
    transport.activate = [](const auto&) {};
    transport.cancel = [] {};
    transport.send = [&](NSString* action, const std::function<void(NSDictionary*)>& reply) {
        if ([action isEqual:@"status"])
            reply(@{@"ok" : @YES});
        else
            completion = reply;
    };
    transport.wait = [&](dispatch_semaphore_t done, double allowance) {
        if (++waits == 1)
            return dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0;
        fakeSeconds += 720; // Ten-minute readiness plus rollback, without wall-clock waiting.
        if (fakeSeconds > allowance)
            return true;
        completion(@{@"ok" : @NO, @"code" : @"audio-not-ready"});
        return dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0;
    };
    f.ops.exchange = [&](NSString* action, double start, double operation,
                         const auto& accepted) -> NSDictionary* {
        if ([action isEqual:@"status"] && start == 1.0)
            return @{
                @"ok" : @YES,
                @"maintenancePhase" : @"audio-restarting",
                @"audioRestartElapsedMs" : @300000,
                @"audioRestartDeadlineMs" : @600000,
                @"audioRestartBudgetMs" : @600000
            };
        if ([action isEqual:@"status"])
            return @{@"ok" : @YES};
        return exchangeAudioMaintenance(
            action, start, operation,
            [&] {
                accepted();
                ++started;
                auto status = requestAudioMaintenance(@"status", f.ops);
                assert([status[@"maintenancePhase"] isEqual:@"audio-restarting"]);
                assert([status[@"audioRestartElapsedMs"] isEqual:@300000]);
                assert([status[@"audioRestartDeadlineMs"] isEqual:@600000]);
            },
            transport);
    };
    const auto result = requestAudioMaintenance(@"migrate", f.ops);
    assert([result[@"code"] isEqual:@"audio-not-ready"]);
    assert(started == 1 && waits == 2 && fakeSeconds == 720);
    // The diagnostic CLI can own the request in another app process. The
    // editor still discovers helper progress through the shared install lock.
    f.locked = true;
    assert([requestAudioMaintenance(@"status", f.ops)[@"maintenancePhase"]
        isEqual:@"audio-restarting"]);
}
void transportDeadlines() {
    // Exercise the production semaphore/deadline logic with fake XPC delivery.
    // No real Mach service, launchd job, SMAppService or audio is touched.
    for (int scenario = 0; scenario < 7; ++scenario) {
        AudioMaintenanceTransport transport;
        int sent = 0, started = 0, cancelled = 0;
        std::function<void()> invalidated;
        transport.activate = [&](const auto& callback) {
            invalidated = callback;
        };
        transport.cancel = [&] {
            ++cancelled;
        };
        transport.send = [&](NSString* action, const std::function<void(NSDictionary*)>& reply) {
            ++sent;
            if (scenario == 0)
                return; // Registered, never replies.
            if (scenario == 1) {
                invalidated();
                return;
            } // Unlaunchable.
            if ([action isEqual:@"status"]) {
                reply(@{@"ok" : @NO, @"detail" : @"Audio maintenance request was rejected."});
                return;
            }
            if (scenario == 2) {
                reply(@{@"ok" : @YES});
                return;
            }
            if (scenario == 3)
                return; // Responding helper, operation stalls.
            if (scenario == 4) {
                reply(nil);
                return;
            } // Malformed/untrusted reply.
            const auto completion = reply;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                               completion(scenario == 6 ? nil : @{@"ok" : @YES});
                           });
        };
        auto begin = std::chrono::steady_clock::now();
        NSDictionary* result = exchangeAudioMaintenance(
            @"repair", 0.02, scenario >= 5 ? 1.0 : 0.04,
            [&] {
                ++started;
            },
            transport);
        assert(std::chrono::steady_clock::now() - begin < std::chrono::seconds(2));
        assert(sent == 2 && cancelled == 1);
        if (scenario < 2 || scenario == 4) {
            assert([result[@"code"] isEqual:@"maintenance-interrupted"]);
            assert(started == 0);
        } else if (scenario == 3) {
            assert([result[@"code"] isEqual:@"maintenance-timeout"]);
            assert(started == 1);
        } else if (scenario == 6) {
            assert([result[@"code"] isEqual:@"maintenance-interrupted"]);
            assert(started == 1); // Progress followed by a lost/untrusted result.
        } else {
            assert([result[@"ok"] isEqual:@YES]);
            assert(started == (scenario == 5 ? 1 : 0));
        }
    }
    {
        AudioMaintenanceTransport transport;
        transport.activate = [](const auto&) {};
        transport.send = [](NSString*, const auto&) {};
        transport.cancel = [] {};
        auto result = exchangeAudioMaintenance(@"status", 0.01, 0, [] {}, transport);
        assert([result[@"code"] isEqual:@"helper-unavailable"]);
    }
    // A read-only identity-status check is not an uncertain mutation: when no helper ever
    // answers (never replies, or cannot launch) the user must be told the helper cannot
    // start, not to wait; a helper that answered the start probe but then stalls is slow.
    for (int scenario = 0; scenario < 4; ++scenario) {
        AudioMaintenanceTransport transport;
        int started = 0;
        std::function<void()> invalidated;
        transport.activate = [&](const auto& callback) {
            invalidated = callback;
        };
        transport.cancel = [] {};
        transport.send = [&](NSString* action, const std::function<void(NSDictionary*)>& reply) {
            if (scenario == 0)
                return; // Registered, never replies.
            if (scenario == 1) {
                invalidated();
                return;
            } // Unlaunchable.
            if ([action isEqual:@"status"]) {
                reply(@{@"ok" : @NO, @"detail" : @"Audio maintenance request was rejected."});
                return;
            }
            if (scenario == 2)
                return; // Responding helper, read-only check stalls.
            reply(@{@"ok" : @YES, @"identityMachineMigrated" : @YES});
        };
        NSDictionary* result = exchangeAudioMaintenance(
            @"identity-status", 0.02, 0.04,
            [&] {
                ++started;
            },
            transport);
        if (scenario < 2) {
            assert([result[@"code"] isEqual:@"helper-unavailable"]);
            assert(started == 0);
        } else if (scenario == 2) {
            assert([result[@"code"] isEqual:@"maintenance-timeout"]);
            assert(started == 1);
        } else {
            assert([result[@"ok"] isEqual:@YES]);
        }
    }

    Fixture f;
    f.ops.exchange = [](NSString* action, double, double, const auto&) -> NSDictionary* {
        return [action isEqual:@"status"]
                   ? @{@"ok" : @NO}
                   : @{@"ok" : @NO,
                       @"code" : @"maintenance-timeout"};
    };
    assert([requestAudioMaintenance(@"repair", f.ops)[@"code"] isEqual:@"maintenance-timeout"]);
    assert(!f.service.unregistrations); // Never replay an uncertain mutation.
}
} // namespace
int main(int argc, char** argv) {
    @autoreleasepool {
        const auto stale = @{@"state" : @"update-rolled-back", @"result" : @{@"ok" : @YES}};
        for (NSString* action in @[ @"continue", @"recover" ]) {
            assert([audioMaintenanceFreshDiagnosticResult(action, stale, 7, 7)[@"code"]
                isEqual:@"identity-helper-not-invoked"]);
            assert([audioMaintenanceFreshDiagnosticResult(action, stale, 7, 8) isEqual:stale]);
        }
        assert([audioMaintenanceFreshDiagnosticResult(@"prepare", stale, 7, 7) isEqual:stale]);
        const auto before = audioMaintenanceDiagnosticEvidence(
            @{@"state" : @"committed"},
            @{@"pending" : @YES});
        const auto after = audioMaintenanceDiagnosticEvidence(
            @{@"state" : @"complete",
              @"legacyRetirement" : @{@"helper" : @"retired"}},
            @{@"pending" : @NO});
        assert(audioMaintenanceAccountAdvanced(before, after));
        assert(!audioMaintenanceAccountAdvanced(before, before));
        const auto plistBytes = [](NSDictionary* content) {
            return [NSPropertyListSerialization dataWithPropertyList:content
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
        };
        const auto saved = audioMaintenanceAccountContentHash(plistBytes(@{
            @"phase" : @"committed",
            @"created" : @1,
            @"lastAttempt" : @2,
            @"legacyRetirement" : @{@"setup" : @{@"status" : @"pending", @"durationMs" : @10}}
        }));
        const auto resaved = audioMaintenanceAccountContentHash(plistBytes(@{
            @"phase" : @"committed",
            @"created" : @50,
            @"lastAttempt" : @60,
            @"legacyRetirement" : @{@"setup" : @{@"status" : @"pending", @"durationMs" : @999}}
        }));
        assert([saved isEqual:resaved]);
        const auto refusalA = audioMaintenanceAccountContentHash(plistBytes(@{
            @"lastResult" : @{
                @"code" : @"audio-not-ready",
                @"ok" : @NO,
                @"restartRequired" : @NO,
                @"cause" : @"OS error A",
                @"detail" : @"old"
            }
        }));
        const auto refusalB = audioMaintenanceAccountContentHash(plistBytes(@{
            @"lastResult" : @{
                @"code" : @"audio-not-ready",
                @"ok" : @NO,
                @"restartRequired" : @NO,
                @"cause" : @"OS error B",
                @"detail" : @"new"
            }
        }));
        assert([refusalA isEqual:refusalB]);
        assert(![refusalA
            isEqual:audioMaintenanceAccountContentHash(plistBytes(@{
                @"lastResult" :
                    @{@"code" : @"audio-not-ready", @"ok" : @NO, @"restartRequired" : @YES}
            }))]);
        assert(!audioMaintenanceAccountContentHash(plistBytes((id) @"top-level scalar")));
        assert(!audioMaintenanceAccountContentHash(plistBytes(@{@"invalid" : @(NAN)})));
        char filename[] = "/tmp/loopz-account-content-XXXXXX";
        int file = mkstemp(filename);
        assert(file >= 0);
        close(file);
        NSData* originalBytes = plistBytes(@{@"phase" : @"committed", @"created" : @1});
        assert([originalBytes writeToFile:@(filename) atomically:YES]);
        NSString* firstSave = audioMaintenanceAccountFileEvidence(filename);
        struct stat firstInfo{};
        assert(!stat(filename, &firstInfo));
        NSData* secondBytes = plistBytes(@{@"phase" : @"committed", @"created" : @999999});
        assert([secondBytes writeToFile:@(filename) atomically:YES]);
        struct stat secondInfo{};
        assert(!stat(filename, &secondInfo) && firstInfo.st_ino != secondInfo.st_ino);
        assert([firstSave isEqual:audioMaintenanceAccountFileEvidence(filename)]);
        NSData* pendingA = plistBytes(@{
            @"phase" : @"committed",
            @"lastResult" : @{@"code" : @"refused", @"ok" : @NO, @"cause" : @"first error"}
        });
        assert([pendingA writeToFile:@(filename) atomically:YES]);
        NSString* refusalFile = audioMaintenanceAccountFileEvidence(filename);
        NSData* pendingB = plistBytes(@{
            @"phase" : @"committed",
            @"lastResult" : @{@"code" : @"refused", @"ok" : @NO, @"cause" : @"second error"}
        });
        assert([pendingB writeToFile:@(filename) atomically:YES]);
        assert([refusalFile isEqual:audioMaintenanceAccountFileEvidence(filename)]);
        int interruptedReads = 0;
        assert([refusalFile isEqual:audioMaintenanceAccountFileEvidence(
                                        filename,
                                        [&](int fd, void* buffer, size_t size) -> ssize_t {
                                            if (!interruptedReads++) {
                                                errno = EINTR;
                                                return -1;
                                            }
                                            return read(fd, buffer, size);
                                        })] &&
               interruptedReads >= 2);
        unlink(filename);
        assert([audioMaintenanceAccountFileEvidence(filename) isEqual:@"missing"]);
        assert([audioMaintenanceAccountFileEvidence("/dev/null") isEqual:@"unreadable"]);

        const auto unchanged = audioMaintenanceDiagnosticEvidence(
            @{@"state" : @"retirement-pending",
              @"result" : @{@"detail" : @"rewritten"}},
            @{@"pending" : resaved});
        const auto original = audioMaintenanceDiagnosticEvidence(
            @{@"state" : @"retirement-pending",
              @"result" : @{@"detail" : @"old"}},
            @{@"pending" : saved});
        assert(!audioMaintenanceAccountAdvanced(original, unchanged));
        assert([audioMaintenanceFreshDiagnosticResult(
            @"continue", @{@"state" : @"retirement-pending"}, 7, 7,
            audioMaintenanceAccountAdvanced(original, unchanged))[@"code"]
            isEqual:@"identity-helper-not-invoked"]);
        assert(![saved
            isEqual:audioMaintenanceAccountContentHash(plistBytes(@{@"phase" : @"complete"}))]);
        const auto complete = @{@"state" : @"complete", @"result" : @{@"ok" : @YES}};
        assert([audioMaintenanceFreshDiagnosticResult(
            @"continue", complete, 7, 7, audioMaintenanceAccountAdvanced(before, after))
            isEqual:complete]);
        assert([audioMaintenanceFreshDiagnosticResult(
            @"continue", complete, 7, 7, audioMaintenanceAccountAdvanced(before, before))[@"code"]
            isEqual:@"identity-helper-not-invoked"]);
        if (argc == 2 && std::string_view(argv[1]) == "--long-restart-fixture") {
            longRestartTransport();
            return 0;
        }
        for (NSString* action in @[ @"status", @"install", @"update", @"repair", @"activate" ]) {
            auto message = audioMaintenanceMessage(action);
            assert(xpc_dictionary_get_count(message) == 2);
            assert(xpc_get_type(xpc_dictionary_get_value(message, "version")) == XPC_TYPE_UINT64);
            assert(xpc_dictionary_get_uint64(message, "version") == 1);
            assert([@(xpc_dictionary_get_string(message, "action")) isEqual:action]);
        }
        {
            auto message = audioMaintenanceMessage(@{
                @"version" : @1,
                @"action" : @"migrate",
                @"loginChoice" : @"on",
                @"loginObserved" : @"requires-approval",
                @"consent" : @{@"microphone" : @"authorized"},
                @"consentWaived" : @{@"application-capture" : @YES},
                @"allowActivation" : @NO
            });
            assert(xpc_dictionary_get_count(message) == 7);
            assert([@(xpc_dictionary_get_string(message, "loginChoice")) isEqual:@"on"]);
            assert([@(xpc_dictionary_get_string(xpc_dictionary_get_value(message, "consent"),
                                                "microphone")) isEqual:@"authorized"]);
            assert(xpc_get_type(
                       xpc_dictionary_get_value(xpc_dictionary_get_value(message, "consentWaived"),
                                                "application-capture")) == XPC_TYPE_BOOL);
            assert(xpc_dictionary_get_bool(xpc_dictionary_get_value(message, "consentWaived"),
                                           "application-capture"));
            assert(!xpc_dictionary_get_bool(message, "allowActivation"));
            Fixture f;
            assert([requestAudioMaintenance(@"register", f.ops)[@"ok"] isEqual:@YES]);
            assert(!f.actions && !f.probes);
            f.ops.exchange = [](NSString* action, double, double, const auto&) -> NSDictionary* {
                assert([action isEqual:@"identity-status"]);
                return @{
                    @"ok" : @YES,
                    @"identityMachineMigrated" : @YES,
                    @"targetIdentityVerified" : @YES
                };
            };
            assert([requestAudioMaintenance(@"identity-status", f.ops)[@"identityMachineMigrated"]
                isEqual:@YES]);
            assert(!f.service.registrations && !f.service.unregistrations);
        }
        auto reply = xpc_dictionary_create(nullptr, nullptr, 0);
        NSData* bytes = [NSJSONSerialization dataWithJSONObject:@{
            @"ok" : @YES
        }
                                                        options:0
                                                          error:nil];
        xpc_dictionary_set_data(reply, "result", bytes.bytes, bytes.length);
        assert([audioMaintenanceReply(reply, 0)[@"ok"] isEqual:@YES]);
        assert(audioMaintenanceReply(reply, 501) == nil);
        registrationRecovery();
        transportDeadlines();
        longRestartTransport();
        std::puts("PASS: v1 helper liveness, bounded recovery, approval, progress and deadlines");
    }
}
