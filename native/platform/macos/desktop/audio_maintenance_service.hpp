#pragma once
#import <Foundation/Foundation.h>
#include <xpc/xpc.h>
#include <algorithm>
#include <atomic>
#include <string_view>
#include <exception>
#include <string>
#include <vector>
#include <mutex>
#include <chrono>
#include "app_log.hpp"
namespace loopz::macos {
// Ephemeral observation only, never a transaction/recovery phase. Status is
// served on the request queue while the worker is blocked in a bounded probe.
inline std::mutex audioRestartProgressMutex;
inline NSDictionary* audioRestartProgressRecord = nil;
inline std::chrono::steady_clock::time_point audioRestartProgressPublished;
inline void publishAudioRestartProgress(NSDictionary* progress) {
    std::lock_guard lock(audioRestartProgressMutex);
    audioRestartProgressRecord = [progress copy];
    audioRestartProgressPublished = std::chrono::steady_clock::now();
}
inline NSDictionary* audioRestartProgress() {
    std::lock_guard lock(audioRestartProgressMutex);
    if (!audioRestartProgressRecord)
        return @{};
    NSMutableDictionary* progress = [audioRestartProgressRecord mutableCopy];
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                             std::chrono::steady_clock::now() - audioRestartProgressPublished)
                             .count();
    progress[@"audioRestartElapsedMs"] =
        @(std::clamp<int64_t>(elapsed + [progress[@"audioRestartElapsedMs"] longLongValue], 0,
                              [progress[@"audioRestartBudgetMs"] longLongValue]));
    return progress;
}
// One line of key=value facts from a maintenance reply: the exact code and
// details an engineer needs, never the raw reply (its diagnostic can be long).
inline std::string describeMaintenanceResult(NSDictionary* result) {
    if (![result isKindOfClass:NSDictionary.class])
        return "no reply";
    std::string out;
    for (NSString* key in @[
             @"ok", @"code", @"lastStep", @"cause", @"detail", @"stage", @"registrationStatus",
             @"errorDomain", @"errorCode", @"componentsReplaced", @"activationRequired",
             @"migrationPending", @"identityMigrationPending", @"maintenancePhase"
         ]) {
        id value = result[key];
        if (!value)
            continue;
        out += (out.empty() ? "" : " ") + std::string(key.UTF8String) + "=" +
               std::string([[NSString stringWithFormat:@"%@", value] UTF8String]);
    }
    NSString* diagnostic = result[@"diagnostic"];
    if ([diagnostic isKindOfClass:NSString.class] && diagnostic.length)
        out += " diagnostic=" +
               std::string([diagnostic.length > 1500 ? [diagnostic substringToIndex:1500]
                                                     : diagnostic UTF8String]);
    return out;
}
// Helper log lines travel in the reply's optional `helperLog` array. The editor
// drops any reply over 64 KiB, so the limit is enforced on the whole serialized
// reply, JSON escaping included: the real result is always sent, and log lines
// are trimmed (newest kept) or omitted until it fits. An old editor or helper
// that lacks the key is unaffected.
inline constexpr size_t kReplyLimitBytes = 60 * 1024;
inline NSData* serializeReply(NSDictionary* result, const std::vector<LogEntry>& entries) {
    NSData* base = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    if (!base || entries.empty() || base.length >= kReplyLimitBytes)
        return base;
    size_t count = std::min<size_t>(entries.size(), 200);
    while (count) {
        NSMutableArray* rows = [NSMutableArray array];
        for (size_t index = entries.size() - count; index < entries.size(); ++index) {
            const auto& entry = entries[index];
            const std::string message = entry.message.substr(0, 400);
            NSString* line = [[NSString alloc] initWithBytes:message.data()
                                                      length:message.size()
                                                    encoding:NSUTF8StringEncoding];
            [rows addObject:@{
                @"t" : @(static_cast<double>(entry.timeMs)),
                @"level" : @(AppLog::levelName(entry.level)),
                @"line" : line ?: @""
            }];
        }
        NSMutableDictionary* merged = [result mutableCopy];
        merged[@"helperLog"] = rows;
        NSData* data = [NSJSONSerialization dataWithJSONObject:merged options:0 error:nil];
        if (data && data.length <= kReplyLimitBytes)
            return data;
        count /= 2;
    }
    return base;
}
// The bytes for one reply. A rejected caller (wrong user, bad request, busy)
// passes withLog=false and receives the bare result: the helper's lines belong to
// the console user's accepted request and are never attached for anyone else.
inline NSData* encodeReply(AppLog& log, NSDictionary* result, bool withLog) {
    return serializeReply(result, withLog ? log.endCapture() : std::vector<LogEntry>{});
}
// Editor side: records the helper's lines under source `helper`, then removes
// the transport-only key so replies keep their documented shape.
inline NSDictionary* ingestHelperLog(NSDictionary* result) {
    id rows = [result isKindOfClass:NSDictionary.class] ? result[@"helperLog"] : nil;
    if (![rows isKindOfClass:NSArray.class])
        return result;
    size_t count = 0;
    for (id row in rows) {
        if (++count > 400 || ![row isKindOfClass:NSDictionary.class] ||
            ![row[@"line"] isKindOfClass:NSString.class] ||
            ![row[@"t"] isKindOfClass:NSNumber.class])
            continue;
        NSString* level = row[@"level"];
        AppLog::shared().ingest([level isEqual:@"error"]  ? LogLevel::Error
                                : [level isEqual:@"warn"] ? LogLevel::Warn
                                                          : LogLevel::Info,
                                "helper", [row[@"line"] UTF8String], [row[@"t"] longLongValue]);
    }
    NSMutableDictionary* stripped = [result mutableCopy];
    [stripped removeObjectForKey:@"helperLog"];
    return stripped;
}
// Called on the serial request queue before scheduling work. A probe never
// acquires busy, waits behind work, or hashes installed components.
inline NSDictionary* audioMaintenanceRequestAdmission(std::string_view action,
                                                      std::atomic<bool>& busy) {
    if (action == "status") {
        NSMutableDictionary* status = [@{@"ok" : @YES, @"protocolVersion" : @1} mutableCopy];
        [status addEntriesFromDictionary:audioRestartProgress()];
        return status;
    }
    if (busy.exchange(true))
        return @{
            @"ok" : @NO,
            @"code" : @"audio-maintenance-busy",
            @"detail" : @"Audio maintenance is already running."
        };
    return nil;
}
// Pure boundary validation, shared with fixtures. Nil means valid.
NSDictionary* validateAudioMaintenanceRequest(NSDictionary* request);
NSDictionary* audioMaintenanceRequestFromXPC(xpc_object_t message);
NSDictionary* requestAudioMaintenance(NSString* action);
NSDictionary* requestAudioMaintenance(NSDictionary* request);
void serveAudioMaintenance();
NSDictionary* audioMaintenanceIdentityStatus();
// Shared by the XPC responder and private fixture tests; does not perform IPC.
NSDictionary* audioMaintenanceFailureResult(const std::exception& error);
} // namespace loopz::macos
