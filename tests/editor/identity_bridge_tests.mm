#include "../../native/platform/macos/desktop/desktop.hpp"
#include "../../native/platform/macos/desktop/app_log.hpp"
#include <loopz/macos/identities.hpp>
#include <cassert>
#include <cstdio>
#include <iostream>
#include <filesystem>
#include <chrono>
#include <thread>
#include <unistd.h>
using namespace loopz::macos;
@interface IdentityFrameFixture : NSObject
@property BOOL isMainFrame;
@property NSURLRequest* request;
@end
@implementation IdentityFrameFixture
@end
@interface IdentityThrowingWebView : NSObject
@end
@implementation IdentityThrowingWebView
- (void)callAsyncJavaScript:(NSString*)script
                  arguments:(NSDictionary*)arguments
                    inFrame:(WKFrameInfo*)frame
             inContentWorld:(WKContentWorld*)world
          completionHandler:(void (^)(id, NSError*))completion {
    (void)script;
    (void)arguments;
    (void)frame;
    (void)world;
    (void)completion;
    @throw [NSException exceptionWithName:@"fixture" reason:@"event failure" userInfo:nil];
}
@end
@interface IdentityMessageFixture : NSObject
@property IdentityFrameFixture* frameInfo;
@property NSDictionary* body;
@property WKWebView* webView;
@end
@implementation IdentityMessageFixture
@end
class UnusedSessionHost final : public SessionHost {
  public:
    SessionJob inspect() override {
        assert(false);
        return SessionJob::Missing;
    }
    void validateEngine() override {
        assert(false);
    }
    void launch() override {
        assert(false);
    }
};
void actualBridgeBoundary() {
    EditorServiceEndpoint endpoint;
    endpoint.serviceName = "loopz.identity-bridge-fixture.unused";
    endpoint.serverRequirement = "anchor apple";
    endpoint.serverUID = static_cast<uint32_t>(getuid());
    auto* bridge = [[LZBridge alloc] initWithEndpoint:endpoint
        sessionHost:std::make_unique<UnusedSessionHost>()
        microphoneSetup:[](const std::atomic<bool>&) {
            return PermissionRequest{};
        }
        installationProbe:[] {
            return InstallationSnapshot{};
        }];
    IdentityEditorOperations ops;
    ops.installed = [] {
        return false;
    };
    auto migration = std::make_shared<IdentityEditorMigration>(ops);
    [bridge setIdentityMigration:migration];
    auto* frame = [IdentityFrameFixture new];
    frame.isMainFrame = YES;
    frame.request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"loopz://app/index.html"]];
    auto* message = [IdentityMessageFixture new];
    message.frameInfo = frame;
    message.body = @{
        @"version" : @1,
        @"operation" : @"identity-migration",
        @"request" : @{@"action" : @"status"},
        @"extra" : @YES
    };
    __block id result = nil;
    __block NSString* error = nil;
    [bridge userContentController:(WKUserContentController*)(id)[NSObject new]
          didReceiveScriptMessage:(WKScriptMessage*)(id)message
                     replyHandler:^(id value, NSString* failure) {
                         result = value;
                         error = failure;
                     }];
    assert([result[@"code"] isEqual:@"invalid-identity-request"] && !error);
    message.body = @{
        @"version" : @1,
        @"operation" : @"identity-migration",
        @"request" : @{@"action" : @"status"}
    };
    [bridge userContentController:(WKUserContentController*)(id)[NSObject new]
          didReceiveScriptMessage:(WKScriptMessage*)(id)message
                     replyHandler:^(id value, NSString* failure) {
                         result = value;
                         error = failure;
                     }];
    assert([result[@"state"] isEqual:@"idle"] && !error);
    assert([result[@"deviceUidGeneration"] isEqual:@LOOPZ_ID_TARGET_UID_GENERATION]);
    result = nil;
    message.webView = (WKWebView*)(id)[IdentityThrowingWebView new];
    message.body = @{
        @"version" : @1,
        @"operation" : @"identity-migration",
        @"request" : @{@"action" : @"prepare", @"loginChoice" : @"on"}
    };
    [bridge userContentController:(WKUserContentController*)(id)[NSObject new]
          didReceiveScriptMessage:(WKScriptMessage*)(id)message
                     replyHandler:^(id value, NSString* failure) {
                         result = value;
                         error = failure;
                     }];
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!result && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert([result[@"code"] isEqual:@"wrong-location"] && !error);
    assert([result[@"deviceUidGeneration"] isEqual:@LOOPZ_ID_TARGET_UID_GENERATION]);
    bool loggedFailure = false, loggedEvent = false;
    for (const auto& entry : loopz::AppLog::shared().entries()) {
        if (entry.source == "identity" && entry.level == loopz::LogLevel::Warn &&
            entry.message.find("action=prepare") != std::string::npos &&
            entry.message.find("code=wrong-location") != std::string::npos &&
            entry.message.find("reason=") != std::string::npos)
            loggedFailure = true;
        if (entry.message.find("code=identity-event-failed reason=event failure") !=
            std::string::npos)
            loggedEvent = true;
    }
    assert(loggedFailure && loggedEvent);
    frame.isMainFrame = NO;
    [bridge userContentController:(WKUserContentController*)(id)[NSObject new]
          didReceiveScriptMessage:(WKScriptMessage*)(id)message
                     replyHandler:^(id value, NSString* failure) {
                         result = value;
                         error = failure;
                     }];
    assert(!result && error);
}
int uiDispatchFixture() {
    namespace fs = std::filesystem;
    fs::path root = fs::temp_directory_path() /
                    ("loopz-bridge-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
    fs::create_directory(root);
    IdentityEditorOperations ops;
    ops.pending = root / "pending.plist";
    ops.installed = [] {
        return true;
    };
    ops.registerHelper = [] {
        std::this_thread::sleep_for(std::chrono::seconds(2));
        return @{@"ok" : @YES};
    };
    ops.loginStatus = [](bool) {
        return 1;
    };
    ops.loginChange = [](bool, bool) {};
    ops.registerApp = [] {
        return true;
    };
    ops.retireHelper = [] {};
    auto helperMode = std::make_shared<std::atomic<int>>(0);
    ops.helper = [helperMode](NSDictionary* request) -> NSDictionary* {
        if ([request[@"action"] isEqual:@"identity-status"]) {
            if (helperMode->load() == 4)
                std::this_thread::sleep_for(std::chrono::seconds(2));
            return @{@"ok" : @NO, @"code" : @"fixture-legacy"};
        }
        if (helperMode->load() == 1)
            return @{
                @"ok" : @NO,
                @"code" : @"consent-reprompt-expected",
                @"preMigrationConsentRequired" : @YES,
                @"requiredConsent" : @[ @"microphone" ]
            };
        if (helperMode->load() == 2)
            return @{
                @"ok" : @NO,
                @"code" : @"activation-required",
                @"activationRequired" : @YES,
                @"rollbackCompleted" : @YES
            };
        if (helperMode->load() == 3)
            return @{
                @"ok" : @YES,
                @"code" : @"identity-recovered",
                @"rollbackCompleted" : @YES,
                // Echoed so tests can see which transaction the editor resumed.
                @"fixtureAction" : request[@"action"] ?: @"",
                @"fixtureConsent" : request[@"consent"] ?: @{},
                @"fixtureWaived" : request[@"consentWaived"] ?: @{}
            };
        return @{@"ok" : @NO, @"code" : @"fixture-helper"};
    };
    // 0: the saved mix needs the microphone; 1: it needs no consent (yet).
    auto requiredMode = std::make_shared<std::atomic<int>>(0);
    ops.requiredConsent = [requiredMode] {
        return identityEditorRequiredConsent(
            requiredMode->load()
                ? @{@"document" : @{@"devices" : @[]}}
                : @{
                      @"document" :
                          @{@"devices" : @[
                              @{@"bindings" : @[ @{@"kind" : @"input-device"} ]}
                          ]}
                  });
    };
    ops.askConsent = [](NSString* kind, const std::atomic<bool>&) {
        return @{@"kind" : kind, @"status" : @"authorized", @"detail" : @"fixture"};
    };
    auto migration = std::make_shared<IdentityEditorMigration>(ops);
    EditorServiceEndpoint endpoint;
    endpoint.serviceName = "loopz.identity-bridge-fixture.unused";
    endpoint.serverRequirement = "anchor apple";
    endpoint.serverUID = static_cast<uint32_t>(getuid());
    auto* bridge = [[LZBridge alloc] initWithEndpoint:endpoint
        sessionHost:std::make_unique<UnusedSessionHost>()
        microphoneSetup:[](const std::atomic<bool>&) {
            return PermissionRequest{};
        }
        installationProbe:[] {
            return InstallationSnapshot{};
        }];
    [bridge setIdentityMigration:migration];
    auto* frame = [IdentityFrameFixture new];
    frame.isMainFrame = YES;
    frame.request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"loopz://app/index.html"]];
    auto* message = [IdentityMessageFixture new];
    message.frameInfo = frame;
    std::thread launchRetry;
    std::string line;
    while (std::getline(std::cin, line)) {
        NSData* data = [NSData dataWithBytes:line.data() length:line.size()];
        message.body = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([message.body[@"fixture"] isEqual:@"relaunch"]) {
            migration = std::make_shared<IdentityEditorMigration>(ops);
            NSDictionary* state = migration->launchRetry();
            [bridge setIdentityMigration:migration];
            NSData* bytes = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
            std::fwrite(bytes.bytes, 1, bytes.length, stdout);
            std::putchar('\n');
            std::fflush(stdout);
            continue;
        }
        if ([message.body[@"fixture"] isEqual:@"launch-retry"]) {
            launchRetry = std::thread([migration] {
                @autoreleasepool {
                    migration->launchRetry();
                }
            });
            NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:2];
            while (![migration->snapshot()[@"launchRetrying"] isEqual:@YES] &&
                   deadline.timeIntervalSinceNow > 0)
                [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            assert([migration->snapshot()[@"launchRetrying"] isEqual:@YES]);
            std::puts("{}");
            std::fflush(stdout);
            continue;
        }
        if ([message.body[@"fixture"] isEqual:@"join-retry"]) {
            if (launchRetry.joinable())
                launchRetry.join();
            std::puts("{}");
            std::fflush(stdout);
            continue;
        }
        if ([message.body[@"fixture"] isEqual:@"required"]) {
            requiredMode->store([message.body[@"value"] intValue]);
            std::puts("{}");
            std::fflush(stdout);
            continue;
        }
        if ([message.body[@"fixture"] isEqual:@"mode"]) {
            helperMode->store([message.body[@"value"] intValue]);
            std::puts("{}");
            std::fflush(stdout);
            continue;
        }
        const bool hadPending = fs::exists(root / "pending.plist");
        __block id result = nil;
        __block NSString* error = nil;
        [bridge userContentController:(WKUserContentController*)(id)[NSObject new]
              didReceiveScriptMessage:(WKScriptMessage*)(id)message
                         replyHandler:^(id value, NSString* failure) {
                             result = value;
                             error = failure;
                         }];
        NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:10];
        bool sawPreparing = false;
        while (!result && !error && deadline.timeIntervalSinceNow > 0) {
            if (!sawPreparing && [message.body[@"request"][@"action"] isEqual:@"prepare"] &&
                [migration->snapshot()[@"state"] isEqual:@"preparing"]) {
                auto* status = [IdentityMessageFixture new];
                status.frameInfo = frame;
                status.body = @{
                    @"version" : @1,
                    @"operation" : @"identity-migration",
                    @"request" : @{@"action" : @"status"}
                };
                __block NSDictionary* statusReply = nil;
                [bridge userContentController:(WKUserContentController*)(id)[NSObject new]
                      didReceiveScriptMessage:(WKScriptMessage*)(id)status
                                 replyHandler:^(id value, NSString* failure) {
                                     assert(!failure);
                                     statusReply = value;
                                 }];
                assert([statusReply[@"state"] isEqual:@"preparing"]);
                sawPreparing = true;
            }
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert(result && !error);
        if ([message.body[@"request"][@"action"] isEqual:@"prepare"] && !hadPending &&
            ![result[@"code"] isEqual:@"busy"])
            assert(sawPreparing);
        if ([result[@"code"] isEqual:@"invalid-identity-transition"]) {
            bool logged = false;
            for (const auto& entry : loopz::AppLog::shared().entries())
                if (entry.level == loopz::LogLevel::Warn &&
                    entry.message.find("code=invalid-identity-transition") != std::string::npos &&
                    entry.message.find("kind=application-capture") != std::string::npos &&
                    entry.message.find("reason=") != std::string::npos)
                    logged = true;
            assert(logged);
        }
        NSData* bytes = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        std::fwrite(bytes.bytes, 1, bytes.length, stdout);
        std::putchar('\n');
        std::fflush(stdout);
    }
    if (launchRetry.joinable())
        launchRetry.join();
    fs::remove_all(root);
    return 0;
}
int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc == 2 && std::string_view(argv[1]) == "--ui-dispatch-fixture")
            return uiDispatchFixture();
        NSDictionary* good = @{
            @"version" : @1,
            @"operation" : @"identity-migration",
            @"request" : @{@"action" : @"prepare", @"loginChoice" : @"on"}
        };
        assert(!validateIdentityMigrationBridgeRequest(good));
        for (NSDictionary* bad in @[
                 @{},
                 @{
                     @"version" : @YES,
                     @"operation" : @"identity-migration",
                     @"request" : @{@"action" : @"status"}
                 },
                 @{
                     @"version" : @2,
                     @"operation" : @"identity-migration",
                     @"request" : @{@"action" : @"status"}
                 },
                 @{@"version" : @1,
                   @"operation" : @"other",
                   @"request" : @{@"action" : @"status"}},
                 @{@"version" : @1,
                   @"operation" : @"identity-migration",
                   @"request" : @[]},
                 @{
                     @"version" : @1,
                     @"operation" : @"identity-migration",
                     @"request" : @{@"action" : @"status"},
                     @"path" : @"/tmp"
                 },
                 @{
                     @"version" : @1,
                     @"operation" : @"identity-migration",
                     @"request" : @{@"action" : @"continue", @"allowActivation" : @1}
                 },
                 @{
                     @"version" : @1,
                     @"operation" : @"identity-migration",
                     @"request" : @{@"action" : @"waive", @"kind" : @"camera"}
                 },
                 @{
                     @"version" : @1,
                     @"operation" : @"identity-migration",
                     @"request" :
                         @{@"action" : @"ask", @"kind" : @"microphone", @"consent" : @"authorized"}
                 }
             ])
            assert([validateIdentityMigrationBridgeRequest(bad)[@"code"]
                isEqual:@"invalid-identity-request"]);
        IdentityEditorOperations ops;
        ops.installed = [] {
            return false;
        };
        IdentityEditorMigration migration(std::move(ops));
        NSDictionary* base = @{@"version" : @1, @"background" : @{@"managed" : @YES}};
        assert(appendIdentityMigrationState(base, migration, false) == base);
        assert(!appendIdentityMigrationState(base, migration, false)[@"identityMigration"]);
        assert([appendIdentityMigrationState(base, migration, true)[@"identityMigration"][@"state"]
            isEqual:@"idle"]);
        assert([appendIdentityMigrationState(base, migration,
                                             true)[@"identityMigration"][@"deviceUidGeneration"]
            isEqual:@LOOPZ_ID_TARGET_UID_GENERATION]);
        actualBridgeBoundary();
        std::puts("PASS: actual bridge validation and gate-OFF state compatibility");
    }
}
