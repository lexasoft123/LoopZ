#include "../../native/platform/macos/desktop/desktop.hpp"
#include "../../native/platform/macos/desktop/app_log.hpp"
#include "../../native/platform/macos/desktop/identity_account.hpp"
#include "webkit_page_visibility.hpp"
#include <cassert>
#include <chrono>
#include <filesystem>
#include <thread>
#include <unistd.h>
using namespace loopz::macos;

@interface LZIdentityNavigation : NSObject <WKNavigationDelegate>
@property BOOL done;
@property NSError* error;
@end
@implementation LZIdentityNavigation
- (void)webView:(WKWebView*)view didFinishNavigation:(WKNavigation*)navigation {
    (void)view;
    (void)navigation;
    self.done = YES;
}
- (void)webView:(WKWebView*)view
    didFailProvisionalNavigation:(WKNavigation*)navigation
                       withError:(NSError*)error {
    (void)view;
    (void)navigation;
    self.error = error;
    self.done = YES;
}
@end

struct IdentityControls {
    std::atomic<bool> available{true};
    std::atomic<int> targetStatus{1};
};
@interface LZIdentityControls : NSObject <WKScriptMessageHandlerWithReply>
- (instancetype)initWithState:(std::shared_ptr<IdentityControls>)state;
@end
@implementation LZIdentityControls {
    std::shared_ptr<IdentityControls> _state;
}
- (instancetype)initWithState:(std::shared_ptr<IdentityControls>)state {
    if ((self = [super init]))
        _state = std::move(state);
    return self;
}
- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message
                 replyHandler:(void (^)(id, NSString*))reply {
    (void)controller;
    if ([message.body isEqual:@"approval"])
        _state->targetStatus.store(2);
    else if ([message.body isEqual:@"unavailable"])
        _state->available.store(false);
    else {
        reply(nil, @"unknown fixture command");
        return;
    }
    reply(@{@"ok" : @YES}, nil);
}
@end

class PrivateIdentitySession final : public SessionHost {
  public:
    SessionJob inspect() override {
        return SessionJob::Missing;
    }
    void validateEngine() override {}
    void launch() override {}
};
static bool waitFor(BOOL (^done)(), double seconds) {
    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!done() && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    return done();
}
int main(int argc, char** argv) {
    @autoreleasepool {
        assert(argc == 2);
        namespace fs = std::filesystem;
        fs::path root = fs::temp_directory_path() /
                        ("loopz-webkit-identity-" + std::string(NSUUID.UUID.UUIDString.UTF8String));
        fs::create_directory(root);
        [NSApplication.sharedApplication
            setActivationPolicy:NSApplicationActivationPolicyProhibited];
        [NSApp finishLaunching];
        std::atomic<bool> asked{false};
        auto controls = std::make_shared<IdentityControls>();
        IdentityEditorOperations ops;
        ops.pending = root / "pending.plist";
        ops.installed = [controls] {
            return controls->available.load();
        };
        ops.registerHelper = [] {
            std::this_thread::sleep_for(std::chrono::seconds(2));
            return @{@"ok" : @YES};
        };
        ops.loginStatus = [controls](bool legacy) {
            return legacy ? 1 : controls->targetStatus.load();
        };
        ops.loginChange = [](bool, bool) {};
        ops.registerApp = [] {
            return true;
        };
        ops.retireHelper = [] {};
        ops.helper = [](NSDictionary*) {
            return @{
                @"ok" : @YES,
                @"identityMachineMigrated" : @YES,
                @"identityMigrated" : @YES,
                @"targetIdentityVerified" : @YES
            };
        };
        ops.requiredConsent = [] {
            return identityEditorRequiredConsent(@{
                @"document" :
                    @{@"devices" : @[
                        @{@"bindings" : @[ @{@"kind" : @"input-device"} ]}
                    ]}
            });
        };
        ops.askConsent = [&asked](NSString* kind, const std::atomic<bool>& running) {
            for (int i = 0; i < 100 && running.load(); ++i)
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            if (!running.load())
                return
                    @{@"kind" : kind, @"status" : @"cancelled", @"detail" : @"fixture cancelled"};
            asked.store([kind isEqual:@"microphone"]);
            return @{@"kind" : kind, @"status" : @"authorized", @"detail" : @"fixture"};
        };
        auto migration = std::make_shared<IdentityEditorMigration>(std::move(ops));
        EditorServiceEndpoint endpoint;
        endpoint.serviceName = "loopz.identity-webkit-fixture.unused";
        endpoint.serverRequirement = "anchor apple";
        endpoint.serverUID = static_cast<uint32_t>(getuid());
        auto* bridge = [[LZBridge alloc] initWithEndpoint:endpoint
            sessionHost:std::make_unique<PrivateIdentitySession>()
            microphoneSetup:[](const std::atomic<bool>&) {
                return PermissionRequest{};
            }
            installationProbe:[] {
                InstallationSnapshot snapshot;
                snapshot.identityMigrationState = "identity-migration-required";
                for (auto& component : snapshot.components)
                    component.state = InstallationState::Installed;
                return snapshot;
            }];
        [bridge setIdentityMigration:migration];
        auto* configuration = [WKWebViewConfiguration new];
        loopzConfigureOffscreenFixtureVisibility(configuration);
        loopzConfigureWebView(configuration);
        configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
        [configuration
            setURLSchemeHandler:[[LZResources alloc] initWithRoot:[NSURL fileURLWithPath:@(argv[1])
                                                                             isDirectory:YES]]
                   forURLScheme:@"loopz"];
        [configuration.userContentController
            addScriptMessageHandlerWithReply:bridge
                                contentWorld:WKContentWorld.pageWorld
                                        name:@"loopz"];
        auto* fixtureControls = [[LZIdentityControls alloc] initWithState:controls];
        [configuration.userContentController
            addScriptMessageHandlerWithReply:fixtureControls
                                contentWorld:WKContentWorld.pageWorld
                                        name:@"identityFixture"];
        auto* view = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 1080, 860)
                                        configuration:configuration];
        auto* window = [[NSWindow alloc] initWithContentRect:view.frame
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
        window.releasedWhenClosed = NO;
        window.contentView = view;
        auto* navigation = [LZIdentityNavigation new];
        view.navigationDelegate = navigation;
        [view loadRequest:[NSURLRequest
                              requestWithURL:[NSURL URLWithString:@"loopz://app/index.html"]]];
        assert(waitFor(
                   ^BOOL {
                       return navigation.done;
                   },
                   20) &&
               !navigation.error);
        NSString* script =
            @"const until=async p=>{const end=Date.now()+15000; while(!p()){if(Date.now()>end) "
            @"throw Error('timed out: '+document.body.innerText); await new "
            @"Promise(r=>setTimeout(r,30));}};"
            @"const "
            @"button=t=>[...document.querySelectorAll('button')].find(b=>b.textContent.trim()===t);"
            @"await until(()=>document.querySelector('[data-screen=sheet]') && button('Continue'));"
            @"button('Continue').click();"
            @"await until(()=>document.querySelector('[data-screen=busy]'));"
            @"await until(()=>document.querySelector('[data-screen=sheet-prepared]') && "
            @"button('Ask now'));"
            @"await until(()=>!button('Ask now').disabled); button('Ask now').click();"
            @"await until(()=>document.querySelector('[data-screen=busy]') && button('Cancel'));"
            @"button('Cancel').click();"
            @"await until(()=>document.querySelector('[data-screen=sheet-prepared]') && "
            @"button('Retry') && !button('Retry').disabled);"
            @"button('Retry').click();"
            @"await until(()=>document.body.innerText.includes('Allowed'));"
            @"await window.webkit.messageHandlers.identityFixture.postMessage('approval');"
            @"await until(()=>button('Update LoopZ') && !button('Update LoopZ').disabled);"
            @"button('Update LoopZ').click();"
            @"await until(()=>document.querySelector('[data-screen=login-approval]'));"
            @"await window.webkit.messageHandlers.identityFixture.postMessage('unavailable');"
            @"button('Continue').click();"
            @"await until(()=>document.querySelector('[data-screen=login-approval] "
            @"[role=alert]')); return 'ok';";
        __block BOOL finished = NO;
        __block id result = nil;
        __block NSError* error = nil;
        [view callAsyncJavaScript:script
            arguments:@{}
            inFrame:nil
            inContentWorld:WKContentWorld.pageWorld
            completionHandler:^(id value, NSError* failure) {
                result = value;
                error = failure;
                finished = YES;
            }];
        bool completed = waitFor(
            ^BOOL {
                return finished;
            },
            25);
        bool loggedRefusal = false;
        for (const auto& entry : loopz::AppLog::shared().entries())
            if (entry.level == loopz::LogLevel::Warn &&
                entry.message.find("action=continue") != std::string::npos &&
                entry.message.find("code=wrong-location") != std::string::npos)
                loggedRefusal = true;
        if (!completed || error || ![result isEqual:@"ok"] || !asked.load() || !loggedRefusal)
            std::fprintf(stderr, "Identity WebKit test failed: %s\n",
                         error.description.UTF8String ?: "timeout or no consent request");
        [configuration.userContentController
            removeScriptMessageHandlerForName:@"loopz"
                                 contentWorld:WKContentWorld.pageWorld];
        [configuration.userContentController
            removeScriptMessageHandlerForName:@"identityFixture"
                                 contentWorld:WKContentWorld.pageWorld];
        [view stopLoading];
        window.contentView = nil;
        [window close];
        fs::remove_all(root);
        return completed && !error && [result isEqual:@"ok"] && asked.load() && loggedRefusal ? 0
                                                                                              : 1;
    }
}
