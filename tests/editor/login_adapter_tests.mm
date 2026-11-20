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
        if (error)
            *error = [NSError errorWithDomain:@"fixture" code:45 userInfo:nil];
        return NO;
    }
    _fixtureStatus = SMAppServiceStatusNotRegistered;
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
        std::filesystem::remove_all(directory);
        std::puts("PASS: production login adapters, admission, cached verifier, gate OFF, errors "
                  "and WP5 kind mapping");
    }
}
