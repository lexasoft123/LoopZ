#include "../include/loopz/macos/identity_recognition.hpp"
#include "desktop.hpp"
#include "release_updates.hpp"
#include "audio_maintenance_service.hpp"
#include "app_log_bridge.hpp"
#include <loopz/macos/device_inventory.hpp>
#include "session.hpp"
#include "login.hpp"
#include "identity_migration.hpp"
#include <loopz/macos/capture.hpp>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <ServiceManagement/ServiceManagement.h>

#include <atomic>
#include <chrono>
#include <algorithm>
#include <set>
#include <utility>
#include <cmath>

namespace loopz::macos {
NSDictionary* validateIdentityMigrationBridgeRequest(NSDictionary* body) {
    if (![body isKindOfClass:NSDictionary.class] || body.count != 3 ||
        ![body[@"operation"] isEqual:@"identity-migration"] ||
        ![body[@"version"] isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)body[@"version"]) == CFBooleanGetTypeID() ||
        [body[@"version"] doubleValue] != 1 || ![body[@"request"] isKindOfClass:NSDictionary.class])
        return @{
            @"ok" : @NO,
            @"code" : @"invalid-identity-request",
            @"field" : @"request",
            @"detail" : @"An identity update requires a valid version-1 request."
        };
    return validateIdentityEditorRequest(body[@"request"]);
}
std::string identityLogField(id value) {
    if (![value isKindOfClass:NSString.class])
        return "-";
    NSString* safe =
        [[value componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]
            componentsJoinedByString:@" "];
    if (safe.length > 160)
        safe = [safe substringToIndex:160];
    return safe.UTF8String ?: "-";
}
void logIdentityReply(NSDictionary* request, NSDictionary* result,
                      std::chrono::steady_clock::time_point started) {
    NSDictionary* detail =
        [result[@"result"] isKindOfClass:NSDictionary.class] ? result[@"result"] : result;
    bool failed = [result[@"ok"] isEqual:@NO] || [detail[@"ok"] isEqual:@NO] ||
                  [result[@"state"] isEqual:@"failed"];
    NSDictionary* consent = [result[@"lastConsentResult"] isKindOfClass:NSDictionary.class]
                                ? result[@"lastConsentResult"]
                                : @{};
    if ([request[@"action"] isEqual:@"ask"] && [consent isKindOfClass:NSDictionary.class] &&
        [@[ @"unverified", @"timeout", @"engine-unavailable" ]
            containsObject:consent[@"status"] ?: @""]) {
        detail = @{
            @"code" : consent[@"status"],
            @"detail" : consent[@"detail"] ?: @"Consent could not be verified."
        };
        failed = true;
    }
    auto line = std::string("identity reply: action=") + identityLogField(request[@"action"]) +
                " kind=" + identityLogField(request[@"kind"]) +
                " ok=" + (failed ? "false" : "true") + " durationMs=" +
                std::to_string(std::chrono::duration_cast<std::chrono::milliseconds>(
                                   std::chrono::steady_clock::now() - started)
                                   .count()) +
                " state=" + identityLogField(result[@"state"]) +
                " consentStatus=" + identityLogField(consent[@"status"]) +
                " mechanism=" + identityLogField(consent[@"launchMechanism"]) +
                " consentDetail=" + identityLogField(consent[@"detail"]) +
                " code=" + identityLogField(detail[@"code"]) +
                " field=" + identityLogField(detail[@"field"]) +
                " reason=" + identityLogField(detail[@"detail"]);
    if ([result[@"legacyRetirement"] isKindOfClass:NSDictionary.class]) {
        NSData* bytes = [NSJSONSerialization dataWithJSONObject:result[@"legacyRetirement"]
                                                        options:0
                                                          error:nil];
        if (bytes && bytes.length <= 8192) {
            NSString* diagnostic = [[NSString alloc] initWithData:bytes
                                                         encoding:NSUTF8StringEncoding];
            line += " legacyRetirement=" + std::string(diagnostic.UTF8String ?: "unavailable");
        }
    }
    loopz::AppLog::shared().log(failed ? loopz::LogLevel::Warn : loopz::LogLevel::Info, "identity",
                                line);
}
NSDictionary* identityMigrationResponse(NSDictionary* value) {
    if (![value isKindOfClass:NSDictionary.class])
        value = @{
            @"ok" : @NO,
            @"code" : @"identity-bridge-failed",
            @"detail" : @"The identity update returned no response."
        };
    NSMutableDictionary* result = [value mutableCopy];
    result[@"deviceUidGeneration"] = @LOOPZ_ID_TARGET_UID_GENERATION;
    return result;
}
NSDictionary* appendIdentityMigrationState(NSDictionary* base, IdentityEditorMigration& migration,
                                           bool enabled) {
    if (!enabled)
        return base;
    NSMutableDictionary* result = [base mutableCopy];
    result[@"identityMigration"] =
        identityMigrationResponse(migration.perform(@{@"action" : @"status"}));
    return result;
}
} // namespace loopz::macos
namespace {
using namespace loopz::macos;
NSString* text(const std::string& value) {
    return [[NSString alloc] initWithBytes:value.data()
                                    length:value.size()
                                  encoding:NSUTF8StringEncoding]
               ?: @"Unavailable";
}
bool ownApp(NSString* identifier) {
    return loopz_identity::isLoopZBundleId(identifier);
}
id parsed(const std::string& json) {
    id value = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json.data()
                                                                      length:json.size()]
                                               options:0
                                                 error:nil];
    if (!value)
        throw std::runtime_error("The engine response could not be read");
    return value;
}
NSString* failureCode(EditorFailure code) {
    switch (code) {
    case EditorFailure::Busy:
        return @"busy";
    case EditorFailure::Expired:
        return @"expired";
    case EditorFailure::Conflict:
        return @"conflict";
    case EditorFailure::Invalid:
        return @"invalid";
    case EditorFailure::Unavailable:
        return @"unavailable";
    case EditorFailure::Failed:
        return @"failed";
    }
    return @"failed";
}
std::string describeMaintenance(NSDictionary* result) {
    return describeMaintenanceResult(result);
}
double elapsedMs(CFAbsoluteTime start) {
    return (CFAbsoluteTimeGetCurrent() - start) * 1000.0;
}
NSDictionary* failure(NSString* code, NSString* detail) {
    return @{@"ok" : @NO, @"code" : code, @"detail" : detail};
}
NSArray* applications() {
    auto* result = [NSMutableDictionary dictionary];
    NSArray* chosen =
        [NSUserDefaults.standardUserDefaults arrayForKey:@LOOPZ_ID_DEFAULTS_CHOSEN_APPLICATIONS];
    for (id app in chosen) {
        if (![app isKindOfClass:NSDictionary.class] ||
            ![app[@"bundle"] isKindOfClass:NSString.class] ||
            ![app[@"name"] isKindOfClass:NSString.class] || ownApp(app[@"bundle"]))
            continue;
        result[app[@"bundle"]] = app;
    }
    for (NSRunningApplication* app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (!app.bundleIdentifier || ownApp(app.bundleIdentifier) ||
            app.activationPolicy != NSApplicationActivationPolicyRegular)
            continue;
        result[app.bundleIdentifier] = @{
            @"bundle" : app.bundleIdentifier,
            @"name" : app.localizedName ?: app.bundleIdentifier,
            @"pid" : @(app.processIdentifier)
        };
    }
    return [result.allValues sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
}
struct Worker {
    const dispatch_queue_t queue{
        dispatch_queue_create(LOOPZ_ID_DESKTOP_TRANSPORT, DISPATCH_QUEUE_SERIAL)};
    const dispatch_queue_t permissionQueue{
        dispatch_queue_create(LOOPZ_ID_DESKTOP_PERMISSION, DISPATCH_QUEUE_SERIAL)};
    const dispatch_queue_t setupQueue{
        dispatch_queue_create(LOOPZ_ID_DESKTOP_SETUP, DISPATCH_QUEUE_SERIAL)};
    std::atomic<bool> running{true};
    std::atomic<unsigned> pending{0};
    std::atomic<bool> requestingMicrophone{false};
    std::atomic<bool> installingAudio{false};
    const std::string serviceName;
    std::unique_ptr<EditorConnection> connection;
    DeviceInventory inventory;
    SessionSupervisor session;
    MicrophoneSetup microphoneSetup;
    InstallationProbe installationProbe;
    std::shared_ptr<const InstallationSnapshot> installation; // Transport queue only.
    std::shared_ptr<IdentityEditorMigration> identityMigration{productionIdentityEditorMigration()};
    bool identityMigrationFixture{false};
    bool checkingInstallation{false};
    uint64_t nextInstallationCheck{0}; // Transport queue only.
    // An empty provider and writer select native Core Audio discovery and
    // buffer writes: the production behavior. Isolated fixtures may inject both.
    Worker(EditorServiceEndpoint endpoint, std::unique_ptr<SessionHost> host, MicrophoneSetup setup,
           InstallationProbe probe, DeviceInventory::Provider inventoryProvider = {},
           DeviceInventory::BufferWriter bufferWriter = {})
        : serviceName(endpoint.serviceName),
          connection(std::make_unique<EditorConnection>(std::move(endpoint))),
          inventory(std::move(inventoryProvider), std::move(bufferWriter),
                    DeviceInventory::DiscoveryMode::Automatic,
                    DeviceInventory::SafetyRefresh::DesktopIdle),
          session(std::move(host)), microphoneSetup(std::move(setup)),
          installationProbe(std::move(probe)) {
        if (!microphoneSetup || !installationProbe)
            throw std::invalid_argument("Desktop setup operations are required.");
    }
};
// Pass the owner by value: an escaping Objective-C block captures a C++
// reference as a reference, rather than retaining the referenced shared_ptr.
void refreshInstallation(std::shared_ptr<Worker> state, uint64_t now) {
    if (now < state->nextInstallationCheck || state->checkingInstallation)
        return;
    state->checkingInstallation = true;
    state->nextInstallationCheck = now + 30000;
    // Signature and filesystem inspection must never block live meter polls.
    dispatch_async(state->setupQueue, ^{
        @autoreleasepool {
            auto snapshot = std::make_shared<InstallationSnapshot>();
            try {
                if (state->running.load())
                    *snapshot = state->installationProbe();
            } catch (const std::exception& error) {
                loopz::AppLog::shared().error(
                    "installation", std::string("installation probe threw: ") + error.what());
                for (auto& component : snapshot->components)
                    component = {
                        InstallationState::Unknown,
                        "LoopZ could not check its audio components. Retry the setup check."};
            } catch (...) {
                loopz::AppLog::shared().error("installation", "installation probe threw an "
                                                              "unknown exception");
                for (auto& component : snapshot->components)
                    component = {
                        InstallationState::Unknown,
                        "LoopZ could not check its audio components. Retry the setup check."};
            }
            dispatch_async(state->queue, ^{
                if (state->running.load())
                    state->installation = snapshot;
                state->checkingInstallation = false;
            });
        }
    });
}
} // namespace

@implementation LZBridge {
    std::shared_ptr<Worker> _worker;
    NSArray* _applications;
    CFAbsoluteTime _nextApplications;
    bool _choosing;
    NSDictionary* _editingContext;
    loopz::macos::LogSaveChooser _logSaveChooser;
    bool _savingLog;
    std::unique_ptr<loopz::macos::LogPusher> _logPusher;
}
- (void)setLogSaveChooser:(loopz::macos::LogSaveChooser)chooser {
    _logSaveChooser = std::move(chooser);
}
- (loopz::macos::LogPusher*)logPusherFor:(WKWebView*)webView {
    if (!_logPusher) {
        __weak WKWebView* weakView = webView;
        _logPusher = std::make_unique<loopz::macos::LogPusher>(
            loopz::AppLog::shared(),
            [weakView](const std::vector<loopz::LogEntry>& batch) {
                // Always on the main queue: that is where the scheduler runs pumps.
                [weakView evaluateJavaScript:loopz::macos::logPushScript(batch)
                           completionHandler:nil];
            },
            [](double seconds, std::function<void()> work) {
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(seconds * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        work();
                    });
            },
            [weakView] {
                NSWindow* window = weakView.window;
                return weakView &&
                       (!window || (window.visible && !window.miniaturized &&
                                    (window.occlusionState & NSWindowOcclusionStateVisible)));
            });
    }
    return _logPusher.get();
}
- (void)handleLogs:(NSString*)operation
              body:(NSDictionary*)body
           webView:(WKWebView*)webView
             reply:(void (^)(id, NSString*))reply {
    loopz::macos::LogPusher* pusher = [self logPusherFor:webView];
    loopz::macos::LogSaveChooser chooser = _logSaveChooser;
    if (!chooser && [operation isEqual:@"logs.save"]) {
        __weak NSWindow* window = webView.window;
        // The Save panel is AppKit UI: hop to the main queue from the worker.
        chooser = [window](NSString* name, void (^done)(NSURL*)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSSavePanel* panel = NSSavePanel.savePanel;
                panel.nameFieldStringValue = name;
                panel.allowedContentTypes = @[ UTTypePlainText ];
                panel.canCreateDirectories = YES;
                const auto finish = ^(NSModalResponse result) {
                    done(result == NSModalResponseOK ? panel.URL : nil);
                };
                if (window)
                    [panel beginSheetModalForWindow:window completionHandler:finish];
                else
                    [panel beginWithCompletionHandler:finish];
            });
        };
    }
    if ([operation isEqual:@"logs.save"]) {
        if (_savingLog) {
            reply(failure(@"busy", @"A log save is already open."), nil);
            return;
        }
        _savingLog = true;
    }
    const auto answer = ^(NSDictionary* result) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([operation isEqual:@"logs.save"])
                self->_savingLog = false;
            reply(result, nil);
        });
    };
    const bool memoryOnly =
        [@[ @"logs.get", @"logs.unwatch", @"logs.note" ] containsObject:operation];
    if (memoryOnly) {
        loopz::macos::handleLogsOperation(loopz::AppLog::shared(), operation, body, chooser, pusher,
                                          answer);
        return;
    }
    // Listing, reading and saving touch the disk (flush can wait, a replaced
    // file can be slow): never on the WebKit main-thread handler.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        loopz::macos::handleLogsOperation(loopz::AppLog::shared(), operation, body, chooser,
                                          nullptr, answer);
    });
}
- (void)setIdentityMigration:(std::shared_ptr<IdentityEditorMigration>)migration {
    _worker->identityMigration = std::move(migration);
    _worker->identityMigrationFixture = true;
}
- (NSDictionary*)editingContext {
    return _editingContext ?: @{};
}
- (instancetype)initWithEndpoint:(EditorServiceEndpoint)endpoint {
    return [self initWithEndpoint:std::move(endpoint) sessionHost:productionSessionHost()];
}
- (instancetype)initWithEndpoint:(EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<SessionHost>)sessionHost {
    return [self initWithEndpoint:std::move(endpoint)
                      sessionHost:std::move(sessionHost)
                  microphoneSetup:productionMicrophoneSetup()];
}
- (instancetype)initWithEndpoint:(EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<SessionHost>)sessionHost
                 microphoneSetup:(MicrophoneSetup)microphoneSetup {
    return [self initWithEndpoint:std::move(endpoint)
                      sessionHost:std::move(sessionHost)
                  microphoneSetup:std::move(microphoneSetup)
                installationProbe:productionInstallationProbe()];
}
- (instancetype)initWithEndpoint:(EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<SessionHost>)sessionHost
                 microphoneSetup:(MicrophoneSetup)microphoneSetup
               installationProbe:(InstallationProbe)installationProbe {
    return [self initWithEndpoint:std::move(endpoint)
                      sessionHost:std::move(sessionHost)
                  microphoneSetup:std::move(microphoneSetup)
                installationProbe:std::move(installationProbe)
                  deviceInventory:{}
                     bufferWriter:{}];
}
- (instancetype)initWithEndpoint:(EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<SessionHost>)sessionHost
                 microphoneSetup:(MicrophoneSetup)microphoneSetup
               installationProbe:(InstallationProbe)installationProbe
                 deviceInventory:(DeviceInventory::Provider)inventoryProvider
                    bufferWriter:(DeviceInventory::BufferWriter)bufferWriter {
    if ((self = [super init]))
        _worker = std::make_shared<Worker>(std::move(endpoint), std::move(sessionHost),
                                           std::move(microphoneSetup), std::move(installationProbe),
                                           std::move(inventoryProvider), std::move(bufferWriter));
    return self;
}
- (void)shutdown:(dispatch_block_t)completion {
    _logPusher.reset();
    const auto state = _worker;
    state->running.store(false);
    state->identityMigration->cancelConsent();
    dispatch_async(state->queue, ^{
        state->connection.reset();
        dispatch_async(state->permissionQueue, ^{
            dispatch_async(state->setupQueue, ^{
                dispatch_async(dispatch_get_main_queue(), completion);
            });
        });
    });
}
- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message
                 replyHandler:(void (^)(id, NSString*))reply {
    (void)controller;
    @try {
        if (!message.frameInfo.isMainFrame || !loopzLocalUIURL(message.frameInfo.request.URL) ||
            ![message.frameInfo.request.URL.path isEqual:@"/index.html"] ||
            ![message.body isKindOfClass:NSDictionary.class]) {
            reply(nil, @"This page cannot access LoopZ controls");
            return;
        }
        NSDictionary* body = message.body;
        id version = body[@"version"];
        NSString* operation = body[@"operation"];
        if (![version isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)version) == CFBooleanGetTypeID() ||
            [version doubleValue] != 1 || ![operation isKindOfClass:NSString.class]) {
            if ([operation isEqual:@"identity-migration"]) {
                NSDictionary* request =
                    [body[@"request"] isKindOfClass:NSDictionary.class] ? body[@"request"] : @{};
                loopz::AppLog::shared().warn(
                    "identity",
                    std::string("identity request rejected: action=") +
                        identityLogField(request[@"action"]) +
                        " kind=" + identityLogField(request[@"kind"]) +
                        " code=invalid-identity-request reason=Unsupported desktop message");
            }
            reply(nil, @"Unsupported desktop message");
            return;
        }
        if (loopz::macos::isLogsOperation(operation)) {
            // Handled before the generic field/busy gates: logs must stay readable
            // while audio maintenance is stuck or the editor is busy.
            [self handleLogs:operation body:body webView:message.webView reply:reply];
            return;
        }
        if ([operation isEqual:@"identity-migration"]) {
            NSDictionary* request =
                [body[@"request"] isKindOfClass:NSDictionary.class] ? body[@"request"] : @{};
            loopz::AppLog::shared().info("identity",
                                         std::string("identity request: action=") +
                                             identityLogField(request[@"action"]) +
                                             " kind=" + identityLogField(request[@"kind"]));
            const auto started = std::chrono::steady_clock::now();
            void (^identityReply)(NSDictionary*) = ^(NSDictionary* result) {
                logIdentityReply(request, result, started);
                reply(result, nil);
            };
            if (!(kMigrateIdentity && targetIdentityBuild) && !_worker->identityMigrationFixture) {
                identityReply(failure(@"identity-migration-disabled",
                                      @"Identity migration is disabled in this build."));
                return;
            }
            if (NSDictionary* invalid = validateIdentityMigrationBridgeRequest(body)) {
                identityReply(invalid);
                return;
            }
            const auto state = _worker;
            auto performIdentity = [state](NSDictionary* value) -> NSDictionary* {
                @try {
                    try {
                        return identityMigrationResponse(state->identityMigration->perform(value));
                    } catch (const std::exception& error) {
                        return failure(@"identity-bridge-failed", @(error.what()));
                    } catch (...) {
                        return failure(@"identity-bridge-failed", @"Unknown native exception.");
                    }
                } @catch (NSException* error) {
                    return failure(@"identity-bridge-failed", error.reason ?: @"Native exception.");
                }
            };
            if ([request[@"action"] isEqual:@"status"] && ![request[@"checkHelper"] isEqual:@YES]) {
                identityReply(performIdentity(@{@"action" : @"status"}));
                return;
            }
            if ([request[@"action"] isEqual:@"cancel"] && state->installingAudio.load()) {
                NSDictionary* snapshot = state->identityMigration->snapshot();
                if ([snapshot[@"state"] isEqual:@"asking-consent"]) {
                    state->identityMigration->cancelConsent();
                    identityReply(identityMigrationResponse(snapshot));
                } else {
                    identityReply(identityMigrationResponse(
                        failure(@"busy", @"Audio setup is already running.")));
                }
                return;
            }
            if (state->installingAudio.exchange(true)) {
                identityReply(identityMigrationResponse(
                    failure(@"busy", @"Audio setup is already running.")));
                return;
            }
            dispatch_async(state->setupQueue, ^{
                @autoreleasepool {
                    NSDictionary* result = nil;
                    @try {
                        try {
                            result = identityMigrationResponse(
                                state->running.load()
                                    ? state->identityMigration->perform(request)
                                    : failure(@"unavailable", @"The editor is closing."));
                        } catch (const std::exception& error) {
                            result = failure(@"identity-bridge-failed", @(error.what()));
                        } catch (...) {
                            result =
                                failure(@"identity-bridge-failed", @"Unknown native exception.");
                        }
                    } @catch (NSException* error) {
                        result = failure(@"identity-bridge-failed",
                                         error.reason ?: @"Native exception.");
                    }
                    dispatch_async(state->queue, ^{
                        state->nextInstallationCheck = 0;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            state->installingAudio.store(false);
                            @try {
                                if (state->running.load()) {
                                    [message.webView
                                        callAsyncJavaScript:
                                            @"window.dispatchEvent(new "
                                            @"CustomEvent('loopz-identity-migration', "
                                            @"{detail: state}));"
                                                  arguments:@{@"state" : result}
                                                    inFrame:nil
                                             inContentWorld:WKContentWorld.pageWorld
                                          completionHandler:^(id value, NSError* error) {
                                              (void)value;
                                              if (error)
                                                  loopz::AppLog::shared().warn(
                                                      "identity",
                                                      std::string(
                                                          "identity event failed: action=") +
                                                          identityLogField(request[@"action"]) +
                                                          " kind=" +
                                                          identityLogField(request[@"kind"]) +
                                                          " code=identity-event-failed reason=" +
                                                          identityLogField(
                                                              error.localizedDescription));
                                          }];
                                }
                            } @catch (NSException* error) {
                                loopz::AppLog::shared().warn(
                                    "identity", std::string("identity event failed: action=") +
                                                    identityLogField(request[@"action"]) +
                                                    " kind=" + identityLogField(request[@"kind"]) +
                                                    " code=identity-event-failed reason=" +
                                                    identityLogField(error.reason));
                            }
                            identityReply(result);
                        });
                    });
                }
            });
            return;
        }
        if ([operation isEqual:@"audio-setup"]) {
            const auto state = _worker;
            NSString* action = body[@"action"] ?: @"install";
            if ((body.count != 2 && body.count != 3) || (body.count == 3 && !body[@"action"]) ||
                ![@[ @"install", @"update", @"repair", @"activate", @"status" ]
                    containsObject:action]) {
                loopz::AppLog::shared().warn(
                    "maintenance", "audio-setup request rejected: invalid fields or action");
                reply(nil, @"Invalid audio maintenance request");
                return;
            }
            if ([action isEqual:@"status"]) {
                // Read-only helper-registration check: never take the install
                // lock, and never force an installation re-probe.
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    @autoreleasepool {
                        NSDictionary* result = requestAudioMaintenance(action);
                        dispatch_async(dispatch_get_main_queue(), ^{
                            reply(result, nil);
                        });
                    }
                });
                return;
            }
            auto& applog = loopz::AppLog::shared();
            const std::string actionName(action.UTF8String);
            if (state->installingAudio.exchange(true)) {
                applog.warn("maintenance", actionName + " requested, skipped because audio setup "
                                                        "is already running (code=busy)");
                reply(failure(@"busy", @"Audio setup is already running."), nil);
                return;
            }
            NSString* helper = @"/Applications/LoopZ.app/Contents/Library/Helpers/LoopZSetup";
            if (![NSFileManager.defaultManager isExecutableFileAtPath:helper]) {
                applog.warn("maintenance",
                            actionName +
                                " requested, skipped because the setup helper is not "
                                "executable at " +
                                std::string(helper.UTF8String) + " (code=unavailable)");
                state->installingAudio.store(false);
                reply(failure(@"unavailable", @"Install the complete LoopZ download in "
                                              @"Applications before setting up audio."),
                      nil);
                return;
            }
            applog.info("maintenance", actionName + " requested from the UI; starting");
            const auto started = CFAbsoluteTimeGetCurrent();
            dispatch_async(state->setupQueue, ^{
                @autoreleasepool {
                    NSDictionary* result = requestAudioMaintenance(action);
                    {
                        const bool ok = [result isKindOfClass:NSDictionary.class] &&
                                        [result[@"ok"] isEqual:@YES];
                        char timing[48];
                        std::snprintf(timing, sizeof(timing), " (%.0f ms)", elapsedMs(started));
                        applog.log(
                            ok ? loopz::LogLevel::Info : loopz::LogLevel::Error, "maintenance",
                            actionName + " finished" + timing + ": " + describeMaintenance(result));
                    }
                    dispatch_async(state->queue, ^{
                        state->nextInstallationCheck = 0;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            state->installingAudio.store(false);
                            reply(result, nil);
                        });
                    });
                }
            });
            return;
        }
        if ([operation isEqual:@"audio-maintenance-settings"]) {
            if (body.count != 2) {
                reply(nil, @"Invalid audio settings request");
                return;
            }
            [SMAppService openSystemSettingsLoginItems];
            reply(@{@"ok" : @YES}, nil);
            return;
        }
        if ([@[ @"updates", @"check-updates", @"open-update", @"automatic-updates" ]
                containsObject:operation]) {
            const bool setting = [operation isEqual:@"automatic-updates"];
            if (body.count != (setting ? 3 : 2) ||
                (setting &&
                 (![body[@"enabled"] isKindOfClass:NSNumber.class] ||
                  CFGetTypeID((__bridge CFTypeRef)body[@"enabled"]) != CFBooleanGetTypeID()))) {
                reply(nil, @"Invalid update request");
                return;
            }
            LZReleaseUpdates* updates = LZReleaseUpdates.shared;
            if (setting)
                [updates setAutomatic:[body[@"enabled"] boolValue]];
            if ([operation isEqual:@"check-updates"])
                [updates check];
            if ([operation isEqual:@"open-update"] && ![updates openRelease]) {
                reply(failure(@"unavailable", @"The release page could not be opened."), nil);
                return;
            }
            reply([updates snapshot], nil);
            return;
        }
        const bool editing = [operation isEqual:@"edit"] || [operation isEqual:@"initialize"];
        if ([operation isEqual:@"menu-context"]) {
            if (body.count != 5) {
                reply(nil, @"Invalid editing context");
                return;
            }
            for (NSString* key in @[ @"textEditing", @"canUndo", @"canRedo" ])
                if (![body[key] isKindOfClass:NSNumber.class] ||
                    CFGetTypeID((__bridge CFTypeRef)body[key]) != CFBooleanGetTypeID()) {
                    reply(nil, @"Invalid editing context flag");
                    return;
                }
            _editingContext = @{
                @"textEditing" : body[@"textEditing"],
                @"canUndo" : body[@"canUndo"],
                @"canRedo" : body[@"canRedo"]
            };
            reply(@{@"ok" : @YES}, nil);
            return;
        }
        const bool privacy = [operation isEqual:@"privacy"];
        const bool login = [operation isEqual:@"login"];
        const bool hardwareBuffer = [operation isEqual:@"device-buffer"];
        if (body.count != (editing || privacy || login || hardwareBuffer ? 3 : 2)) {
            reply(nil, @"Unexpected desktop message fields");
            return;
        }
        if ([operation isEqual:@"request-microphone"]) {
            const auto state = _worker;
            if (!state->running.load() || state->requestingMicrophone.exchange(true)) {
                reply(failure(@"busy",
                              @"A microphone request is already pending or the editor is closing."),
                      nil);
                return;
            }
            dispatch_async(state->permissionQueue, ^{
                @autoreleasepool {
                    id value;
                    try {
                        const auto result = state->microphoneSetup(state->running);
                        value = @{
                            @"ok" : @YES,
                            @"microphone" : @(permissionName(result.status)),
                            @"requested" : @(result.requested),
                            @"completed" : @(result.completed)
                        };
                    } catch (const std::exception& error) {
                        value = failure(@"failed", text(error.what()));
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        state->requestingMicrophone.store(false);
                        reply(value, nil);
                    });
                }
            });
            return;
        }
        if ([operation isEqual:@"login-settings"]) {
            openLoginStartupSettings();
            reply(@{@"ok" : @YES}, nil);
            return;
        }
        if (privacy) {
            NSString* pane = body[@"pane"];
            if (![pane isEqual:@"microphone"] && ![pane isEqual:@"audio"]) {
                reply(nil, @"Unknown privacy setting");
                return;
            }
            NSURL* url = [NSURL URLWithString:[pane isEqual:@"microphone"]
                                                  ? @"x-apple.systempreferences:com.apple."
                                                    @"preference.security?Privacy_Microphone"
                                                  : @"x-apple.systempreferences:com.apple."
                                                    @"preference.security?Privacy_AudioCapture"];
            const bool opened = [NSWorkspace.sharedWorkspace openURL:url];
            reply(@{@"ok" : @(opened)},
                  opened ? nil : @"Open Privacy & Security in System Settings");
            return;
        }
        if ([operation isEqual:@"choose-application"]) {
            if (_choosing) {
                reply(nil, @"An application chooser is already open");
                return;
            }
            _choosing = true;
            NSOpenPanel* panel = NSOpenPanel.openPanel;
            panel.allowedContentTypes = @[ UTTypeApplicationBundle ];
            panel.allowsMultipleSelection = NO;
            panel.canChooseDirectories = NO;
            panel.canChooseFiles = YES;
            panel.prompt = @"Add application";
            [panel
                beginSheetModalForWindow:message.webView.window
                       completionHandler:^(NSModalResponse result) {
                           self->_choosing = false;
                           if (result != NSModalResponseOK) {
                               reply(nil, nil);
                               return;
                           }
                           NSBundle* bundle = [NSBundle bundleWithURL:panel.URL];
                           NSString* identifier = bundle.bundleIdentifier;
                           NSString* name = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: [bundle objectForInfoDictionaryKey:@"CFBundleName"] ?: panel.URL.lastPathComponent;
                           if (!identifier.length || identifier.length > 4096 ||
                               ![name isKindOfClass:NSString.class] || name.length > 4096 ||
                               ownApp(identifier)) {
                               reply(nil, @"Choose another application");
                               return;
                           }
                           NSDictionary* app =
                               @{@"bundle" : identifier,
                                 @"name" : name,
                                 @"pid" : @0};
                           NSMutableArray* chosen =
                               [[NSUserDefaults.standardUserDefaults
                                   arrayForKey:@LOOPZ_ID_DEFAULTS_CHOSEN_APPLICATIONS] mutableCopy]
                                   ?: [NSMutableArray array];
                           NSIndexSet* same = [chosen indexesOfObjectsPassingTest:^BOOL(
                                                          id item, NSUInteger index, BOOL* stop) {
                               (void)index;
                               (void)stop;
                               return ![item isKindOfClass:NSDictionary.class] ||
                                      ![item[@"bundle"] isKindOfClass:NSString.class] ||
                                      ![item[@"name"] isKindOfClass:NSString.class] ||
                                      [item[@"bundle"] isEqual:identifier];
                           }];
                           [chosen removeObjectsAtIndexes:same];
                           [chosen addObject:app];
                           if (chosen.count > 256)
                               [chosen removeObjectAtIndex:0];
                           [NSUserDefaults.standardUserDefaults
                               setObject:chosen
                                  forKey:@LOOPZ_ID_DEFAULTS_CHOSEN_APPLICATIONS];
                           self->_nextApplications = 0;
                           reply(app, nil);
                       }];
            return;
        }
        if (login && (![body[@"enabled"] isKindOfClass:NSNumber.class] ||
                      CFGetTypeID((__bridge CFTypeRef)body[@"enabled"]) != CFBooleanGetTypeID())) {
            reply(nil, @"Login startup requires an explicit choice");
            return;
        }
        NSDictionary* buffer = hardwareBuffer ? body[@"buffer"] : nil;
        if (hardwareBuffer) {
            if (![buffer isKindOfClass:NSDictionary.class] ||
                (buffer.count != 1 && buffer.count != 3) ||
                (buffer.count == 3 && ![buffer[@"uid"] isKindOfClass:NSString.class]) ||
                (buffer.count == 1 && !buffer[@"frames"])) {
                reply(nil, @"Invalid hardware buffer request");
                return;
            }
            for (NSString* key in (buffer.count == 1 ? @[ @"frames" ]
                                                     : @[ @"frames", @"expectedFrames" ])) {
                id value = buffer[key];
                if (![value isKindOfClass:NSNumber.class] ||
                    CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() ||
                    !std::isfinite([value doubleValue]) || [value doubleValue] < 1 ||
                    [value doubleValue] > ([key isEqual:@"frames"] ? 4096 : UINT32_MAX) ||
                    std::floor([value doubleValue]) != [value doubleValue]) {
                    reply(nil, @"Invalid hardware buffer size");
                    return;
                }
            }
        }
        if (![operation isEqual:@"state"] && !editing && !login && !hardwareBuffer &&
            ![operation isEqual:@"retry"] && ![operation isEqual:@"retry-session"]) {
            reply(nil, @"Unknown desktop operation");
            return;
        }
        NSData* request = nil;
        if (editing) {
            if (![body[@"request"] isKindOfClass:NSDictionary.class]) {
                reply(nil, @"Invalid routing request");
                return;
            }
            request = [NSJSONSerialization dataWithJSONObject:body[@"request"] options:0 error:nil];
            if (!request || request.length > kMaximumEditorRequestBytes) {
                reply(nil, @"Routing request exceeds its limit");
                return;
            }
        }
        if (CFAbsoluteTimeGetCurrent() >= _nextApplications) {
            _applications = applications();
            _nextApplications = CFAbsoluteTimeGetCurrent() + 2;
        }
        const auto state = _worker;
        if (!state->running.load()) {
            reply(nil, @"The editor is closing");
            return;
        }
        if (state->installingAudio.load() && ![operation isEqual:@"state"]) {
            reply(
                failure(@"busy", @"Wait for audio maintenance to finish before changing routing."),
                nil);
            return;
        }
        if (state->pending.fetch_add(1) >= 8) {
            state->pending.fetch_sub(1);
            reply(nil, @"LoopZ is busy; wait for the current operation");
            return;
        }
        NSArray* apps = _applications;
        const bool loginEnabled = [body[@"enabled"] boolValue];
        dispatch_async(state->queue, ^{
            @autoreleasepool {
                id value = nil;
                try {
                    if (!state->running.load() || !state->connection)
                        throw std::runtime_error("The editor is closing");
                    if ([operation isEqual:@"state"]) {
                        state->connection->poll();
                        {
                            auto& applog = loopz::AppLog::shared();
                            const bool up = state->connection->connected();
                            const bool ready = state->connection->ready();
                            applog.logChanged(
                                up && ready ? loopz::LogLevel::Info : loopz::LogLevel::Warn,
                                "engine-control", "connection",
                                std::string("Engine control service (") + state->serviceName +
                                    "): connected=" + (up ? "yes" : "no") +
                                    " ready=" + (ready ? "yes" : "no") +
                                    (state->connection->lastError().empty()
                                         ? ""
                                         : " lastError=\"" + state->connection->lastError() +
                                               "\""));
                        }
                        const auto now = loopz::hostNowNs() / 1000000;
                        refreshInstallation(state, now);
                        if (!state->installingAudio.load())
                            state->session.poll(now, !state->connection->connected());
                        id snapshot = state->connection->snapshot().empty()
                                          ? nil
                                          : parsed(state->connection->snapshot());
                        id hardware = [snapshot isKindOfClass:NSDictionary.class]
                                          ? snapshot[@"hardware"]
                                          : nil;
                        const bool engineBuffers = [hardware isKindOfClass:NSDictionary.class];
                        NSMutableDictionary* inventory =
                            engineBuffers ? [hardware mutableCopy]
                                          : [state->inventory.snapshot(now) mutableCopy];
                        inventory[@"bufferSettingsAvailable"] =
                            @(engineBuffers && state->connection->ready());
                        inventory[@"applications"] = apps ?: @[];
                        {
                            NSString* devicesError = inventory[@"devicesError"];
                            const bool failing =
                                [devicesError isKindOfClass:NSString.class] && devicesError.length;
                            loopz::AppLog::shared().logChanged(
                                failing ? loopz::LogLevel::Warn : loopz::LogLevel::Info, "devices",
                                "inventory",
                                failing
                                    ? std::string("device inventory: ") + devicesError.UTF8String +
                                          " (retries back off automatically)"
                                    : "device inventory: ok");
                        }
                        const auto installation = state->installation;
                        const bool migrationEnabled = (kMigrateIdentity && targetIdentityBuild) ||
                                                      state->identityMigrationFixture;
                        if (migrationEnabled && [snapshot isKindOfClass:NSDictionary.class])
                            recordIdentityMigrationSnapshot(snapshot);
                        value = @{
                            @"version" : @1,
                            @"connection" : @{
                                @"connected" : @(state->connection->connected()),
                                @"ready" : @(state->connection->ready())
                            },
                            @"snapshot" : snapshot ?: [NSNull null],
                            @"inventory" : inventory,
                            @"permissionSetup" :
                                @{@"microphonePending" : @(state->requestingMicrophone.load())},
                            @"installation" : installationJSON(
                                installation ? *installation : InstallationSnapshot{}),
                            @"background" : @{
                                @"managed" : @(state->session.status().managed),
                                @"detail" : text(state->session.status().detail),
                                @"login" : loginStartupStatus()
                            }
                        };
                        value = appendIdentityMigrationState(value, *state->identityMigration,
                                                             migrationEnabled);
                    } else if (hardwareBuffer) {
                        NSMutableDictionary* forwarded = [buffer mutableCopy];
                        forwarded[@"version"] = buffer.count == 1 ? @2 : @1;
                        auto* data = [NSJSONSerialization dataWithJSONObject:forwarded
                                                                     options:0
                                                                       error:nil];
                        if (!data || data.length > 8192)
                            throw std::invalid_argument("Invalid hardware buffer request");
                        const std::string json(static_cast<const char*>(data.bytes), data.length);
                        value = parsed(state->connection->hardwareBuffer(json));
                    } else if (login) {
                        setLoginStartup(loginEnabled);
                        value = @{@"ok" : @YES, @"login" : loginStartupStatus()};
                    } else if ([operation isEqual:@"retry-session"]) {
                        state->inventory.invalidate();
                        state->nextInstallationCheck = 0;
                        refreshInstallation(state, loopz::hostNowNs() / 1000000);
                        state->session.retry();
                        state->session.poll(loopz::hostNowNs() / 1000000,
                                            !state->connection->connected());
                        if (state->connection->ready())
                            state->connection->retry();
                        value = @{@"ok" : @YES};
                    } else if ([operation isEqual:@"retry"]) {
                        state->connection->retry();
                        value = @{@"ok" : @YES};
                    } else {
                        const std::string json(static_cast<const char*>(request.bytes),
                                               request.length);
                        const auto response = [operation isEqual:@"initialize"]
                                                  ? state->connection->initialize(json)
                                                  : state->connection->edit(json);
                        value = @{@"ok" : @YES, @"commit" : parsed(response)};
                    }
                } catch (const UncertainEditorOutcome& error) {
                    value = failure(@"uncertain", text(error.what()));
                } catch (const EditorServiceError& error) {
                    value = failure(failureCode(error.code), text(error.what()));
                } catch (const std::exception& error) {
                    value = failure(@"failed", text(error.what()));
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    state->pending.fetch_sub(1);
                    reply(value, nil);
                });
            }
        });
    } @catch (NSException*) {
        reply(nil, @"The desktop request could not be handled");
    }
}
@end
