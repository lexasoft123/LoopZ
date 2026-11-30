#pragma once
#import <ServiceManagement/ServiceManagement.h>
#include <functional>
#include <mutex>
#include <set>
#include <string>
#include <xpc/xpc.h>

namespace loopz::macos {
// Native-only fixture adapters; never accepted from the bridge or XPC.
struct AudioMaintenanceClientState {
    std::mutex mutex;
    std::set<std::string> recoveredFingerprints;
    std::string fingerprint;
    bool awaitingApproval{false}, approvalObserved{false};
};
struct AudioMaintenanceClientOperations {
    AudioMaintenanceClientState* state;
    std::function<bool(dispatch_semaphore_t, double)> waitForUnregister;
    std::function<SMAppService*()> service;
    std::function<bool()> registerApp;
    std::function<NSData*()> fingerprint, savedFingerprint;
    std::function<void(NSData*)> saveFingerprint;
    std::function<bool()> busy;
    std::function<void(double)> sleep;
    std::function<NSDictionary*(NSString*, double, double, const std::function<void()>&)> exchange;
};
xpc_object_t audioMaintenanceMessage(NSString* action);
xpc_object_t audioMaintenanceMessage(NSDictionary* request);
NSDictionary* audioMaintenanceReply(xpc_object_t reply, uid_t peerUID);
struct AudioMaintenanceTransport {
    std::function<void(const std::function<void()>&)> activate;
    std::function<void(NSString*, const std::function<void(NSDictionary*)>&)> send;
    std::function<void()> cancel;
    // Optional private fake-clock seam; production uses dispatch deadlines.
    std::function<bool(dispatch_semaphore_t, double)> wait;
};
NSDictionary* exchangeAudioMaintenance(NSString* action, double startTimeout,
                                       double operationTimeout,
                                       const std::function<void()>& started,
                                       AudioMaintenanceTransport& transport);
NSDictionary* requestAudioMaintenance(NSString* action, AudioMaintenanceClientOperations& ops);
} // namespace loopz::macos
