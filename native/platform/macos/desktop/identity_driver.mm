#include "desktop.hpp"
#include "identity_migration.hpp"
#include "login.hpp"
#include "audio_maintenance.hpp"

#include <cstdio>
#include <unistd.h>

namespace {
void printJSON(NSDictionary* value, FILE* stream) {
    NSData* bytes = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    if (bytes) {
        std::fwrite(bytes.bytes, 1, bytes.length, stream);
        std::fputc('\n', stream);
        std::fflush(stream);
    }
}
NSDictionary* failure(NSString* code) {
    return @{@"ok" : @NO, @"code" : code};
}
bool accepted(NSDictionary* response) {
    if ([@[ @"update-rolled-back", @"recovery-required" ] containsObject:response[@"state"]])
        return false;
    if (response[@"ok"])
        return [response[@"ok"] isEqual:@YES];
    if (response[@"result"][@"ok"])
        return [response[@"result"][@"ok"] isEqual:@YES];
    return [@[ @"idle", @"awaiting-choices", @"cancelled", @"complete", @"retirement-pending" ]
        containsObject:response[@"state"] ?: NSNull.null];
}
NSData* accountEvidence(NSDictionary* snapshot) {
    NSMutableDictionary* state = [NSMutableDictionary dictionary];
    NSString* base =
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/LoopZ"];
    for (NSString* file in
         @[ @"identity-account-pending.plist", @"identity-account-retirement.plist" ]) {
        state[file] = loopz::macos::audioMaintenanceAccountFileEvidence(
                          [[base stringByAppendingPathComponent:file] fileSystemRepresentation])
                          ?: (id)NSNull.null;
    }
    return loopz::macos::audioMaintenanceDiagnosticEvidence(snapshot, state);
}
} // namespace

int loopzIdentityDiagnosticDriver(int argc, char** argv) {
    NSMutableDictionary* request = [NSMutableDictionary dictionary];
    NSDictionary* error = nil;
    if (argc < 3)
        error = failure(@"invalid-identity-request");
    else {
        request[@"action"] = @(argv[2]);
        for (int i = 3; i < argc && !error; ++i) {
            NSString* flag = @(argv[i]);
            NSString* field = [flag isEqual:@"--allow-activation"]       ? @"allowActivation"
                              : [flag isEqual:@"--retry-failed-attempt"] ? @"retryFailedAttempt"
                              : [flag isEqual:@"--login"]                ? @"loginChoice"
                              : [flag isEqual:@"--kind"]                 ? @"kind"
                                                                         : nil;
            if (!field || request[field]) {
                error = failure(@"invalid-identity-request");
                break;
            }
            if ([field isEqual:@"allowActivation"] || [field isEqual:@"retryFailedAttempt"])
                request[field] = @YES;
            else if (++i < argc)
                request[field] = @(argv[i]);
            else
                error = failure(@"invalid-identity-request");
        }
        if ([request[@"action"] isEqual:@"ask"])
            error = failure(@"diagnostic-consent-prompt-refused");
        if (request[@"retryFailedAttempt"] && ![request[@"allowActivation"] isEqual:@YES])
            error = failure(@"invalid-identity-request");
        if (!error)
            error = loopz::macos::validateIdentityEditorRequest(request);
    }
    if (!error && (getuid() == 0 || geteuid() == 0))
        error = failure(@"diagnostic-root-refused");
    if (!error && (![NSBundle.mainBundle.bundlePath isEqual:@"/Applications/LoopZ.app"] ||
                   !loopzValidateDesktopBundle()))
        error = failure(@"wrong-location");
    if (!error && !(loopz::macos::kMigrateIdentity && loopz::macos::targetIdentityBuild))
        error = failure(@"identity-migration-disabled");
    if (error) {
        printJSON(@{@"ok" : @NO, @"snapshot" : @{}, @"result" : error}, stdout);
        return 1;
    }
    // Match the maintenance CLI's main-thread event loop. BTM registration may
    // synchronously dispatch to main; no WebKit, window or launch retry runs.
    NSApplication* application = NSApplication.sharedApplication;
    [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [application finishLaunching];
    auto migration = loopz::macos::productionIdentityEditorMigration();
    __block bool finished = false;
    __block int code = 1;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSDictionary* response = nil;
            uint64_t callSequence = loopz::macos::audioMaintenanceMutationSequence();
            NSData* beforeAccount = nil;
            @try {
                try {
                    response = migration->diagnosticResume();
                    if (!response[@"ok"] || [response[@"ok"] isEqual:@YES]) {
                        callSequence = loopz::macos::audioMaintenanceMutationSequence();
                        beforeAccount = accountEvidence(migration->snapshot());
                        response = migration->perform(request);
                    }
                } catch (const std::exception& error) {
                    response = @{
                        @"ok" : @NO,
                        @"code" : @"identity-driver-failed",
                        @"detail" : @(error.what())
                    };
                } catch (...) {
                    response = failure(@"identity-driver-failed");
                }
            } @catch (NSException* error) {
                response = @{
                    @"ok" : @NO,
                    @"code" : @"identity-driver-failed",
                    @"detail" : error.reason ?: @"Native exception."
                };
            }
            if (!response)
                response = failure(@"identity-driver-failed");
            const bool helperInvoked =
                loopz::macos::audioMaintenanceMutationSequence() != callSequence;
            const bool accountStateAdvanced = loopz::macos::audioMaintenanceAccountAdvanced(
                beforeAccount, accountEvidence(migration->snapshot()));
            response = loopz::macos::audioMaintenanceFreshDiagnosticResult(
                request[@"action"], response, callSequence,
                loopz::macos::audioMaintenanceMutationSequence(), accountStateAdvanced);
            const bool ok = [request[@"action"] isEqual:@"status"] ? ![response[@"ok"] isEqual:@NO]
                                                                   : accepted(response);
            // The ring includes the original helper timestamps even when the
            // windowed editor is closed. CLI modes never evict app launch logs.
            NSMutableArray* log = [NSMutableArray array];
            const auto last = loopz::AppLog::shared().lastSeq();
            for (const auto& entry :
                 loopz::AppLog::shared().entriesAfter(last > 100 ? last - 100 : 0, 100))
                [log addObject:@{
                    @"timeMs" : @(entry.timeMs),
                    @"source" : @(entry.source.c_str()),
                    @"message" : loopz::macos::audioMaintenanceBoundedString(
                        loopz::macos::audioMaintenanceDiagnosticText(
                            loopz::AppLog::redact(entry.message)),
                        1000)
                }];
            printJSON(
                @{
                    @"ok" : @(ok),
                    @"helperInvoked" : @(helperInvoked),
                    @"accountStateAdvanced" : @(accountStateAdvanced),
                    @"snapshot" : migration->snapshot(),
                    @"result" : response,
                    @"log" : log
                },
                stdout);
            dispatch_async(dispatch_get_main_queue(), ^{
                code = ok ? 0 : 1;
                finished = true;
            });
        }
    });
    while (!finished) {
        NSDictionary* snapshot = migration->snapshot();
        printJSON(
            @{
                @"state" : snapshot[@"state"] ?: @"idle",
                @"steps" : snapshot[@"steps"] ?: @[],
                @"busy" : snapshot[@"busy"] ?: @NO
            },
            stderr);
        const auto deadline = CFAbsoluteTimeGetCurrent() + 1.0;
        while (!finished && CFAbsoluteTimeGetCurrent() < deadline)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }
    return code;
}
