#include "../../native/platform/macos/desktop/desktop.hpp"
#include "../../native/platform/macos/desktop/app_log.hpp"
#include "../../native/platform/macos/desktop/identity_account.hpp"
#include "../../native/platform/macos/desktop/login_testing.hpp"
#include "../../native/platform/macos/desktop/microphone_setup.hpp"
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
    // Routes Ask through the production login.mm adapter and consent decoder.
    std::atomic<bool> production{false};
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
    else if ([message.body isEqual:@"production"])
        _state->production.store(true);
    else if ([message.body isEqual:@"fixture"])
        _state->production.store(false);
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
                @"document" : @{
                    @"devices" : @[ @{
                        @"bindings" : @[ @{@"kind" : @"input-device"}, @{@"kind" : @"application"} ]
                    } ]
                }
            });
        };
        // The REAL production adapter: login.mm's kind translation and the real
        // consent decoder, with only validation/launch replaced. Validation fails
        // with a diagnostic that contains a path, as a real failure can.
        LoginAdapterOperations login;
        login.consent = makeMigrationConsentRequest(
            [](const auto&, const auto&) {
                throw std::runtime_error(
                    "Engine validation failed at /Users/ana/private/LoopZ Engine.app");
            },
            [](const auto&, auto, const auto&, auto) -> SessionCommandResult {
                assert(false && "no Engine may be launched by this test");
                return {};
            });
        auto production = makeIdentityEditorOperations(root / "adapter", login, true);
        ops.askConsent = [&asked, controls, production](
                             NSString* kind, const std::atomic<bool>& running) -> NSDictionary* {
            if (controls->production.load())
                return production.askConsent(kind, running);
            for (int i = 0; i < 100 && running.load(); ++i)
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            if (!running.load())
                return
                    @{@"kind" : kind, @"status" : @"cancelled", @"detail" : @"fixture cancelled"};
            if ([kind isEqual:@"microphone"])
                asked.store(true);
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
            @"const row=k=>document.querySelector('[data-kind=\"'+k+'\"]');"
            @"const "
            @"rowButton=(k,t)=>row(k)&&[...row(k).querySelectorAll('button')].find(b=>b."
            @"textContent.trim()===t);"
            @"const post=m=>window.webkit.messageHandlers.identityFixture.postMessage(m);"
            @"const clean=()=>{const t=document.body.innerText; "
            @"if(/\\/Users|Engine\\.app|private\\//.test(t)) throw Error('raw detail on screen: "
            @"'+t);};"
            @"await until(()=>document.querySelector('[data-screen=sheet]') && button('Continue'));"
            @"button('Continue').click();"
            @"await until(()=>document.querySelector('[data-screen=busy]'));"
            @"await until(()=>document.querySelector('[data-screen=sheet-prepared]') && "
            @"rowButton('microphone','Allow'));"
            @"await until(()=>!rowButton('microphone','Allow').disabled); "
            @"rowButton('microphone','Allow').click();"
            @"await until(()=>document.querySelector('[data-screen=busy]') && button('Cancel'));"
            @"button('Cancel').click();"
            @"await until(()=>document.querySelector('[data-screen=sheet-prepared]') && "
            @"rowButton('microphone','Try again') && !rowButton('microphone','Try "
            @"again').disabled);"
            @"await post('production');"
            @"rowButton('microphone','Try again').click();"
            @"await until(()=>row('microphone').innerText.includes('LoopZ could not reach LoopZ "
            @"Engine.') && "
            @"rowButton('microphone','Show logs'));"
            @"clean();"
            @"await until(()=>rowButton('application-capture','Allow') && "
            @"!rowButton('application-capture','Allow').disabled);"
            @"rowButton('application-capture','Allow').click();"
            @"await until(()=>row('application-capture').innerText.includes('LoopZ could not reach "
            @"LoopZ Engine.') && "
            @"rowButton('application-capture','Show logs'));"
            @"clean();"
            @"const status=await window.webkit.messageHandlers.loopz.postMessage({version:1,"
            @"operation:'state'});"
            @"const last=(status.identityMigration||{}).lastConsentResult; "
            @"if(!last||last.kind!=='application-capture') "
            @"throw Error('native kind not canonical: '+JSON.stringify(status).slice(0,400));"
            @"await post('fixture');"
            @"await until(()=>rowButton('microphone','Try again') && !rowButton('microphone','Try "
            @"again').disabled);"
            @"rowButton('microphone','Try again').click();"
            @"await until(()=>row('microphone').innerText.includes('Allowed'));"
            @"await until(()=>rowButton('application-capture','Try again') && "
            @"!rowButton('application-capture','Try again').disabled);"
            @"rowButton('application-capture','Try again').click();"
            @"await until(()=>row('application-capture').innerText.includes('Allowed'));"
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
        // The raw adapter detail (with its path) stays in AppLog for Show logs.
        bool loggedRawDetail = false;
        for (const auto& entry : loopz::AppLog::shared().entries())
            if (entry.message.find("kind=application-capture") != std::string::npos &&
                entry.message.find("consentDetail=Engine validation failed at /Users/ana") !=
                    std::string::npos)
                loggedRawDetail = true;
        if (!completed || error || ![result isEqual:@"ok"] || !asked.load() || !loggedRefusal ||
            !loggedRawDetail)
            std::fprintf(stderr,
                         "Identity WebKit test failed: %s (completed=%d asked=%d refusal=%d "
                         "rawDetailLogged=%d)\n",
                         error.description.UTF8String ?: "timeout or no consent request", completed,
                         asked.load(), loggedRefusal, loggedRawDetail);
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
        return completed && !error && [result isEqual:@"ok"] && asked.load() && loggedRefusal &&
                       loggedRawDetail
                   ? 0
                   : 1;
    }
}
