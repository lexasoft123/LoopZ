#include "../../native/platform/macos/desktop/desktop.hpp"
#include <loopz/macos/identities.hpp>
#include <cassert>
#include <cstdio>
#include <unistd.h>
using namespace loopz::macos;
@interface IdentityFrameFixture : NSObject
@property BOOL isMainFrame;
@property NSURLRequest* request;
@end
@implementation IdentityFrameFixture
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
    auto migration = std::make_shared<IdentityEditorMigration>(std::move(ops));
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
    frame.isMainFrame = NO;
    [bridge userContentController:(WKUserContentController*)(id)[NSObject new]
          didReceiveScriptMessage:(WKScriptMessage*)(id)message
                     replyHandler:^(id value, NSString* failure) {
                         result = value;
                         error = failure;
                     }];
    assert(!result && error);
}
int main() {
    @autoreleasepool {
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
