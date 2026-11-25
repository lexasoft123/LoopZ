#include "../../native/platform/macos/desktop/login_testing.hpp"
#include "../../native/platform/macos/desktop/audio_maintenance_service.hpp"
#include <cassert>
#include <cstdio>
#include <unistd.h>
using namespace loopz::macos;
@interface AdapterService : SMAppService
@property SMAppServiceStatus fixtureStatus;
@property int registrations;
@property int removals;
@property bool failRegister;
@property bool failRemove;
@property NSInteger removeCode;
@property(strong) NSString* removeDomain;
@property int statusAfterRemove;
@property bool changeStatusOnFailure;
@end
@implementation AdapterService
- (SMAppServiceStatus)status {
    return self.fixtureStatus;
}
- (BOOL)registerAndReturnError:(NSError**)error {
    ++_registrations;
    if (_failRegister) {
        if (error)
            *error = [NSError errorWithDomain:@"fixture" code:44 userInfo:nil];
        return NO;
    }
    _fixtureStatus = SMAppServiceStatusEnabled;
    return YES;
}
- (BOOL)unregisterAndReturnError:(NSError**)error {
    ++_removals;
    if (_failRemove) {
        if (_changeStatusOnFailure)
            _fixtureStatus = static_cast<SMAppServiceStatus>(_statusAfterRemove);
        if (error)
            *error =
                [NSError errorWithDomain:_removeDomain ?: @"fixture"
                                    code:_removeCode ?: 45
                                userInfo:@{NSLocalizedDescriptionKey : @"Operation not permitted"}];
        return NO;
    }
    _fixtureStatus = static_cast<SMAppServiceStatus>(_statusAfterRemove);
    return YES;
}
@end
bool loopzValidateDesktopBundle() {
    assert(false && "Production verifier must not be used by an injected adapter");
    return false;
}
namespace loopz::macos {
NSDictionary* requestAudioMaintenance(NSDictionary*) {
    assert(false);
    return nil;
}
NSDictionary* requestAudioMaintenance(NSString*) {
    assert(false);
    return nil;
}
} // namespace loopz::macos
template <class F> void rejects(F f) {
    bool rejected = false;
    try {
        f();
    } catch (const std::exception&) {
        rejected = true;
    }
    assert(rejected);
}
int main() {
    @autoreleasepool {
        auto* current = [AdapterService new];
        auto* legacy = [AdapterService new];
        auto* helper = [AdapterService new];
        int verified = 0, invalidations = 0, appRegistrations = 0;
        bool installed = true, valid = false;
        NSString* requestedKind = nil;
        NSDictionary* maintenance = nil;
        LoginAdapterOperations ops;
        ops.installed = [&] {
            return installed;
        };
        ops.verify = [&] {
            ++verified;
            return valid;
        };
        ops.login = [&](bool old) -> SMAppService* {
            return old ? legacy : current;
        };
        ops.status = [&](bool old) {
            return static_cast<int>((old ? legacy : current).fixtureStatus);
        };
        ops.legacySetup = [&]() -> SMAppService* {
            return helper;
        };
        ops.invalidate = [&] {
            ++invalidations;
        };
        ops.registerApp = [&] {
            ++appRegistrations;
            return true;
        };
        ops.maintenance = [&](NSDictionary* request) {
            maintenance = request;
            return @{@"ok" : @YES};
        };
        ops.consent = [&](NSString* kind, const std::atomic<bool>&) {
            requestedKind = kind;
            return @{@"kind" : kind, @"status" : @"unverified"};
        };
        // Gate OFF preserves the old path/status behavior even when the strict
        // verifier is missing or rejects. It is never queried.
        setLoginStartup(true, ops, false);
        assert(current.registrations == 1 && verified == 0);
        setLoginStartup(false, ops, false);
        assert(current.removals == 1 && verified == 0);
        current.fixtureStatus = SMAppServiceStatusRequiresApproval;
        setLoginStartup(true, ops, false);
        assert(current.registrations == 1 && verified == 0);
        installed = false;
        rejects([&] {
            setLoginStartup(true, ops, false);
        });
        assert(verified == 0);
        installed = true;
        rejects([&] {
            setLoginStartup(true, ops, true);
        });
        assert(verified == 1);
        rejects([&] {
            setLoginStartup(true, ops, true);
        });
        assert(verified == 1);
        ops.state = std::make_shared<LoginAdapterState>();
        valid = true;
        const auto directory = std::filesystem::temp_directory_path() /
                               ("loopz-adapter-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
        auto adapter = makeIdentityEditorOperations(directory, ops, true);
        assert(adapter.installed());
        assert(adapter.installed());
        assert(verified == 2);
        adapter.registerHelper();
        assert([maintenance[@"action"] isEqual:@"register"]);
        adapter.loginChange(false, true);
        assert(current.registrations == 2);
        rejects([&] {
            adapter.loginChange(true, true);
        });
        assert(legacy.registrations == 0);
        legacy.fixtureStatus = SMAppServiceStatusRequiresApproval;
        adapter.loginChange(true, false);
        assert(legacy.removals == 1);
        helper.fixtureStatus = SMAppServiceStatusEnabled;
        helper.failRemove = true;
        rejects([&] {
            adapter.retireHelper();
        });
        helper.failRemove = false;
        adapter.retireHelper();
        assert(helper.removals == 2);
        adapter.retireHelper();
        assert(helper.removals == 2);
        current.failRegister = true;
        rejects([&] {
            adapter.loginChange(false, true);
        });
        assert(adapter.registerApp() && appRegistrations == 1);
        const std::atomic<bool> running{true};
        adapter.askConsent(@"application-capture", running);
        assert([requestedKind isEqual:@"applicationCapture"]);
        adapter.askConsent(@"microphone", running);
        assert([requestedKind isEqual:@"microphone"]);
        installed = false;
        rejects([&] {
            adapter.loginChange(false, true);
        });
        auto disabled = makeIdentityEditorOperations(directory, ops, false);
        assert(!disabled.installed() && !disabled.registerApp());
        assert([disabled.registerHelper()[@"code"] isEqual:@"wrong-location"]);
        rejects([&] {
            disabled.retireHelper();
        });
        // Both production legacy adapters: before 0/1/2/3 x ok, EPERM,
        // not-found 113/SDK code, other error and wrong-domain EPERM x after 0..3.
        installed = true;
        {
            auto boundary = ops;
            bool entered = false, called = false;
            boundary.maintenance = [&](NSDictionary* request) {
                assert(entered && [request[@"action"] isEqual:@"migrate"]);
                called = true;
                return @{@"ok" : @YES};
            };
            auto dispatch = makeIdentityEditorOperations(directory, boundary, true);
            assert([dispatch.dispatchHelper(
                @{@"version" : @1,
                  @"action" : @"migrate"},
                [&] {
                    entered = true;
                })[@"ok"] boolValue]);
            assert(entered && called);
        }
        for (bool setup : {false, true}) {
            auto* item = setup ? helper : legacy;
            item.fixtureStatus = SMAppServiceStatusEnabled;
            item.failRemove = false;
            const int before = item.removals;
            bool intent = false;
            auto result = adapter.retireLegacyWithIntent(setup, false, [&](int status) {
                assert(status == 1 && item.removals == before);
                intent = true;
            });
            assert(intent && item.removals == before + 1 && [result[@"ok"] boolValue]);
            item.fixtureStatus = SMAppServiceStatusEnabled;
            rejects([&] {
                adapter.retireLegacyWithIntent(setup, false, [&](int) {
                    throw std::runtime_error("intent could not be saved");
                });
            });
            assert(item.removals == before + 1);
        }
        int cases = 0;
        NSString* domain = @"SMAppServiceErrorDomain";
        if (@available(macOS 15.0, *))
            domain = SMAppServiceErrorDomain;
        // Independent policy examples: rows are success/1/113/6/other/wrong-domain;
        // columns are the four fresh statuses. R=retired, L=legacy-only, F=failure.
        // This literal table is the contract, not a copy of adapter conditionals.
        constexpr char policy[6][4] = {{'R', 'L', 'L', 'R'}, {'R', 'L', 'L', 'R'},
                                       {'R', 'L', 'L', 'R'}, {'R', 'L', 'L', 'R'},
                                       {'R', 'F', 'F', 'R'}, {'R', 'F', 'F', 'R'}};
        constexpr bool attemptsByStatus[4] = {false, true, true, false};
        for (bool setup : {false, true})
            for (int before : {0, 1, 2, 3})
                for (int mode : {0, 1, 2, 3, 4, 5})
                    for (int after : {0, 1, 2, 3}) {
                        auto* item = setup ? helper : legacy;
                        item.fixtureStatus = static_cast<SMAppServiceStatus>(before);
                        item.failRemove = mode != 0;
                        item.removeDomain = mode == 5 ? @"NSPOSIXErrorDomain" : domain;
                        item.removeCode = mode == 1 || mode == 5 ? 1
                                          : mode == 2            ? 113
                                          : mode == 3            ? kSMErrorJobNotFound
                                                                 : 45;
                        item.changeStatusOnFailure = true;
                        item.statusAfterRemove = after;
                        const int removals = item.removals;
                        NSDictionary* result = adapter.retireLegacy(setup, false);
                        const bool attempted = attemptsByStatus[before];
                        const char expected = attempted ? policy[mode][after] : 'R';
                        const bool remains = expected == 'L';
                        assert(item.removals == removals + (attempted ? 1 : 0));
                        assert([result[@"before"] intValue] == before);
                        assert([result[@"after"] intValue] == (attempted ? after : before));
                        assert([result[@"ok"] boolValue] == (expected != 'F'));
                        assert([result[@"legacyItemsRemain"] boolValue] == remains);
                        if (attempted && mode != 0) {
                            assert([result[@"error"][@"code"] integerValue] == item.removeCode);
                            assert([result[@"error"][@"domain"] isEqual:item.removeDomain]);
                            assert([result[@"error"][@"description"]
                                isEqual:@"Operation not permitted"]);
                        } else
                            assert(!result[@"error"]);
                        if (expected == 'R')
                            assert(![result[@"legacyItemsRemain"] boolValue]);
                        ++cases;
                    }
        // Observe-only must never unregister, regardless of configured failure.
        for (bool setup : {false, true})
            for (int status : {0, 1, 2, 3}) {
                auto* item = setup ? helper : legacy;
                item.fixtureStatus = static_cast<SMAppServiceStatus>(status);
                item.failRemove = true;
                item.removeCode = 45;
                const int before = item.removals;
                NSDictionary* observed = adapter.retireLegacy(setup, true);
                assert(item.removals == before && [observed[@"ok"] isEqual:@YES]);
                assert(![observed[@"attempted"] boolValue] && !observed[@"error"]);
                constexpr bool visible[4] = {false, true, true, false};
                assert([observed[@"legacyItemsRemain"] boolValue] == visible[status]);
                assert([observed[@"after"] intValue] == status);
            }
        assert(cases == 192);
        std::printf("PASS: %d legacy login/setup status/error combinations\n", cases);
        std::filesystem::remove_all(directory);
        std::puts("PASS: production login adapters, admission, cached verifier, gate OFF, errors "
                  "and WP5 kind mapping");
    }
}
