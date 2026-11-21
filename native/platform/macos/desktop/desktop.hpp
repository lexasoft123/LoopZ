#pragma once

#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <loopz/macos/editor_service.hpp>
#include "session.hpp"
#include "microphone_setup.hpp"
#include "installation_setup.hpp"
#include "app_log_bridge.hpp"
#include "identity_account.hpp"
#include <loopz/macos/device_inventory.hpp>

@interface LZResources : NSObject <WKURLSchemeHandler>
- (instancetype)initWithRoot:(NSURL*)root;
@end

@interface LZBridge : NSObject <WKScriptMessageHandlerWithReply>
- (instancetype)initWithEndpoint:(loopz::macos::EditorServiceEndpoint)endpoint;
// Internal dependency injection for isolated integration fixtures. Production
// entry points retain the fixed endpoint and production session host.
- (instancetype)initWithEndpoint:(loopz::macos::EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<loopz::macos::SessionHost>)sessionHost;
- (instancetype)initWithEndpoint:(loopz::macos::EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<loopz::macos::SessionHost>)sessionHost
                 microphoneSetup:(loopz::macos::MicrophoneSetup)microphoneSetup;
- (instancetype)initWithEndpoint:(loopz::macos::EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<loopz::macos::SessionHost>)sessionHost
                 microphoneSetup:(loopz::macos::MicrophoneSetup)microphoneSetup
               installationProbe:(loopz::macos::InstallationProbe)installationProbe;
// Isolated fixtures only: replaces native Core Audio discovery and hardware
// buffer writes. Production passes neither (see the shorter initializers).
- (instancetype)initWithEndpoint:(loopz::macos::EditorServiceEndpoint)endpoint
                     sessionHost:(std::unique_ptr<loopz::macos::SessionHost>)sessionHost
                 microphoneSetup:(loopz::macos::MicrophoneSetup)microphoneSetup
               installationProbe:(loopz::macos::InstallationProbe)installationProbe
                 deviceInventory:(loopz::macos::DeviceInventory::Provider)inventoryProvider
                    bufferWriter:(loopz::macos::DeviceInventory::BufferWriter)bufferWriter;
- (void)shutdown:(dispatch_block_t)completion;
- (NSDictionary*)editingContext;
// Native-only fixture injection; set before driving the bridge.
- (void)setIdentityMigration:(std::shared_ptr<loopz::macos::IdentityEditorMigration>)migration;
// Replaces the Save panel (isolated fixtures and tests only).
- (void)setLogSaveChooser:(loopz::macos::LogSaveChooser)chooser;
@end

bool loopzLocalUIURL(NSURL* url);
// Share production preferences with isolated WebKit integration fixtures.
void loopzConfigureWebView(WKWebViewConfiguration* configuration);
bool loopzValidateDesktopBundle();
// The verifier runs off-main; completion returns to the UI thread.
void loopzValidateDesktopBundleAsync(std::function<bool()> verify, void (^completion)(bool));
int loopzPrintRoutingStatus();

namespace loopz::macos {
NSDictionary* validateIdentityMigrationBridgeRequest(NSDictionary* body);
NSDictionary* appendIdentityMigrationState(NSDictionary* base, IdentityEditorMigration& migration,
                                           bool enabled);
} // namespace loopz::macos
