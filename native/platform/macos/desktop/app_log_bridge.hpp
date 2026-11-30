#pragma once

#import <Foundation/Foundation.h>
#include <functional>
#include <memory>
#include <vector>
#include "app_log.hpp"

// Editor bridge operations for the application log. See docs/editor-control.md.
//   logs.get       {version, operation}                 -> {ok, entries, last, cap, watching}
//   logs.sessions  {version, operation}                 -> {ok, sessions}
//   logs.read      {version, operation, name}           -> {ok, name, text, truncated}
//   logs.save      {version, operation[, session]}      -> {ok, path} | {ok:false, code}
//   logs.note      {version, operation, level, message} -> {ok} (page records a UI action)
//   logs.page      {version, operation, message}        -> {ok} (rate-limited page errors)
//   logs.unwatch   {version, operation}                 -> {ok}
// Every failure is {ok:false, code, detail}; none throws or rejects the reply.
namespace loopz::macos {
inline constexpr size_t kLogRowCap = 4000;
inline constexpr size_t kLogReadBytes = 1024 * 1024;
inline constexpr size_t kLogPushBatch = 10;
inline constexpr double kLogPushIntervalSeconds = 0.1;

// Asks the user where to save; calls `done` once with the chosen URL or nil.
using LogSaveChooser =
    std::function<void(NSString* suggestedName, void (^done)(NSURL* destination))>;

// Live delivery of new lines to the page. watch() subscribes to the log FIRST and
// then takes the snapshot, so a line appended in between is in the snapshot or
// pushed afterwards, never lost; the page de-duplicates by sequence number.
// Pushes are coalesced (at most kLogPushBatch entries per kLogPushIntervalSeconds)
// and deferred while the window is not visible. The scheduler is injected so the
// timing is testable; the bridge uses the main queue.
class LogPusher {
  public:
    using Send = std::function<void(const std::vector<LogEntry>&)>;
    using Schedule = std::function<void(double seconds, std::function<void()> work)>;
    using Visible = std::function<bool()>;
    LogPusher(AppLog& log, Send send, Schedule schedule, Visible visible);
    ~LogPusher();
    std::vector<LogEntry> watch(uint64_t& last);
    void unwatch();
    bool watching() const;
    // Runs right after watch() takes its snapshot (the listener is already installed).
    void setAfterSnapshotHookForTesting(std::function<void()> hook);

  private:
    struct State;
    std::shared_ptr<State> state_;
};

bool isLogsOperation(NSString* operation);
// logs.get subscribes through `pusher` (when given); logs.unwatch withdraws it.
// `reply` is called exactly once, on the calling thread unless the Save chooser
// answers later. Reading and saving touch the disk: call from a background queue.
void handleLogsOperation(AppLog& log, NSString* operation, NSDictionary* body,
                         const LogSaveChooser& chooser, LogPusher* pusher,
                         void (^reply)(NSDictionary* result));
NSDictionary* logEntryJSON(const LogEntry& entry);
// Pushed page event payload for entries (the page listens for "loopz-log").
NSString* logPushScript(const std::vector<LogEntry>& entries);
} // namespace loopz::macos
