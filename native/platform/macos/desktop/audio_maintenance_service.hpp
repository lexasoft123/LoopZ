#pragma once
#import <Foundation/Foundation.h>
#include <exception>
namespace loopz::macos {
NSDictionary* requestAudioMaintenance(NSString* action);
void serveAudioMaintenance();
// Shared by the XPC responder and private fixture tests; does not perform IPC.
NSDictionary* audioMaintenanceFailureResult(const std::exception& error);
} // namespace loopz::macos
