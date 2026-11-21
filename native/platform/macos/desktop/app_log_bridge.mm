#include "app_log_bridge.hpp"
#include <atomic>
#include <mutex>
#include <chrono>

namespace loopz::macos {
struct LogPusher::State {
    AppLog& log;
    Send send;
    Schedule schedule;
    Visible visible;
    std::mutex mutex;
    bool watching{false};
    uint64_t cursor{0};
    size_t listener{0};
    std::atomic<bool> pending{false};
    std::function<void()> afterSnapshot;
    State(AppLog& l, Send s, Schedule c, Visible v)
        : log(l), send(std::move(s)), schedule(std::move(c)), visible(std::move(v)) {}
    static void arm(const std::shared_ptr<State>& state, double seconds) {
        if (!state->pending.exchange(true))
            state->schedule(seconds, [state] {
                pump(state);
            });
    }
    static void pump(const std::shared_ptr<State>& state) {
        state->pending.store(false);
        std::vector<LogEntry> batch;
        {
            std::lock_guard lock(state->mutex);
            if (!state->watching)
                return;
            if (!state->visible()) {
                arm(state, 1.0); // keep the cursor; nothing is rendered unseen
                return;
            }
            batch = state->log.entriesAfter(state->cursor, kLogPushBatch);
            if (batch.empty())
                return;
            state->cursor = batch.back().seq;
        }
        state->send(batch);
        if (state->log.lastSeq() > batch.back().seq)
            arm(state, kLogPushIntervalSeconds);
    }
};
LogPusher::LogPusher(AppLog& log, Send send, Schedule schedule, Visible visible)
    : state_(
          std::make_shared<State>(log, std::move(send), std::move(schedule), std::move(visible))) {}
LogPusher::~LogPusher() {
    unwatch();
}
std::vector<LogEntry> LogPusher::watch(uint64_t& last) {
    std::lock_guard lock(state_->mutex);
    if (!state_->watching) {
        const std::weak_ptr<State> weak = state_;
        state_->listener = state_->log.addListener([weak] {
            if (const auto state = weak.lock())
                State::arm(state, kLogPushIntervalSeconds);
        });
        state_->watching = true;
    }
    auto entries = state_->log.entriesSnapshot(last);
    state_->cursor = last;
    if (state_->afterSnapshot)
        state_->afterSnapshot(); // test seam: a line logged right after the snapshot
    return entries;
}
void LogPusher::unwatch() {
    std::lock_guard lock(state_->mutex);
    if (!state_->watching)
        return;
    state_->watching = false;
    state_->log.removeListener(state_->listener);
}
void LogPusher::setAfterSnapshotHookForTesting(std::function<void()> hook) {
    std::lock_guard lock(state_->mutex);
    state_->afterSnapshot = std::move(hook);
}
bool LogPusher::watching() const {
    std::lock_guard lock(state_->mutex);
    return state_->watching;
}

namespace {
NSDictionary* failed(NSString* code, NSString* detail) {
    return @{@"ok" : @NO, @"code" : code, @"detail" : detail};
}
NSString* text(const std::string& value) {
    return [[NSString alloc] initWithBytes:value.data()
                                    length:value.size()
                                  encoding:NSUTF8StringEncoding]
               ?: [[NSString alloc] initWithData:[NSData dataWithBytes:value.data()
                                                                length:value.size()]
                                        encoding:NSISOLatin1StringEncoding]
               ?: @"";
}
bool onlyKeys(NSDictionary* body, NSArray<NSString*>* allowed) {
    for (NSString* key in body)
        if (![allowed containsObject:key])
            return false;
    return true;
}
NSString* sessionName(NSDictionary* body, NSString* key, NSString** error) {
    id value = body[key];
    if (![value isKindOfClass:NSString.class] || !AppLog::validSessionName([value UTF8String])) {
        *error = @"The log name is not valid.";
        return nil;
    }
    return value;
}
} // namespace

bool isLogsOperation(NSString* operation) {
    return [operation isKindOfClass:NSString.class] && [operation hasPrefix:@"logs."];
}

NSDictionary* logEntryJSON(const LogEntry& entry) {
    return @{
        @"n" : @(entry.seq),
        @"t" : @(static_cast<double>(entry.timeMs)),
        @"level" : @(AppLog::levelName(entry.level)),
        @"source" : text(entry.source),
        @"line" : text(entry.message)
    };
}

NSString* logPushScript(const std::vector<LogEntry>& entries) {
    NSMutableArray* rows = [NSMutableArray array];
    for (const auto& entry : entries)
        [rows addObject:logEntryJSON(entry)];
    NSData* data = [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
    NSString* json =
        data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
    return [NSString stringWithFormat:@"window.dispatchEvent(new CustomEvent('loopz-log',"
                                       "{detail:%@}));",
                                      json];
}

void handleLogsOperation(AppLog& log, NSString* operation, NSDictionary* body,
                         const LogSaveChooser& chooser, LogPusher* pusher,
                         void (^reply)(NSDictionary* result)) {
    @autoreleasepool {
        if (![body isKindOfClass:NSDictionary.class]) {
            reply(failed(@"invalid", @"The log request is not valid."));
            return;
        }
        NSArray* common = @[ @"version", @"operation" ];
        NSString* error = nil;
        if ([operation isEqual:@"logs.get"] || [operation isEqual:@"logs.sessions"] ||
            [operation isEqual:@"logs.unwatch"]) {
            if (!onlyKeys(body, common)) {
                reply(failed(@"invalid", @"This log request takes no extra fields."));
                return;
            }
            if ([operation isEqual:@"logs.unwatch"]) {
                if (pusher)
                    pusher->unwatch();
                reply(@{@"ok" : @YES});
                return;
            }
            if ([operation isEqual:@"logs.get"]) {
                uint64_t last = 0;
                const auto entries = pusher ? pusher->watch(last) : log.entriesSnapshot(last);
                NSMutableArray* rows = [NSMutableArray arrayWithCapacity:entries.size()];
                for (const auto& entry : entries)
                    [rows addObject:logEntryJSON(entry)];
                reply(@{
                    @"ok" : @YES,
                    @"entries" : rows,
                    @"last" : @(last),
                    @"cap" : @(kLogRowCap),
                    @"file" : text(log.currentFile().filename().string())
                });
                return;
            }
            NSMutableArray* rows = [NSMutableArray array];
            for (const auto& session : log.sessions())
                [rows addObject:@{
                    @"name" : text(session.name),
                    @"startedAt" : @(static_cast<double>(session.startedAtMs)),
                    @"bytes" : @(static_cast<double>(session.bytes)),
                    @"current" : @(session.current)
                }];
            reply(@{@"ok" : @YES, @"sessions" : rows});
            return;
        }
        if ([operation isEqual:@"logs.page"]) {
            if (!onlyKeys(body, @[ @"version", @"operation", @"message" ]) ||
                ![body[@"message"] isKindOfClass:NSString.class] ||
                [body[@"message"] length] == 0 || [body[@"message"] length] > 1000) {
                reply(failed(@"invalid", @"The page error is not valid."));
                return;
            }
            static std::mutex pageLock;
            static auto start = std::chrono::steady_clock::now();
            static unsigned count = 0;
            {
                std::lock_guard guard(pageLock);
                auto now = std::chrono::steady_clock::now();
                if (now - start >= std::chrono::minutes(1)) {
                    start = now;
                    count = 0;
                }
                if (count++ >= 20) {
                    reply(failed(@"rate-limited", @"Too many page errors."));
                    return;
                }
            }
            log.warn("ui", [body[@"message"] UTF8String]);
            reply(@{@"ok" : @YES});
            return;
        }
        if ([operation isEqual:@"logs.note"]) {
            // The page records what a click did, including no-ops that never
            // reach the native side. Source is fixed so a page cannot impersonate
            // the Engine or helper.
            if (!onlyKeys(body, @[ @"version", @"operation", @"level", @"message" ])) {
                reply(failed(@"invalid", @"The log note has unexpected fields."));
                return;
            }
            NSString* level = body[@"level"];
            NSString* message = body[@"message"];
            if (![message isKindOfClass:NSString.class] || message.length == 0 ||
                message.length > 1000 ||
                ![@[ @"info", @"warn", @"error" ] containsObject:level ?: @""]) {
                reply(failed(@"invalid", @"The log note is not valid."));
                return;
            }
            log.log([level isEqual:@"error"]  ? LogLevel::Error
                    : [level isEqual:@"warn"] ? LogLevel::Warn
                                              : LogLevel::Info,
                    "ui", message.UTF8String);
            reply(@{@"ok" : @YES});
            return;
        }
        if ([operation isEqual:@"logs.read"]) {
            if (!onlyKeys(body, @[ @"version", @"operation", @"name" ])) {
                reply(failed(@"invalid", @"The log request has unexpected fields."));
                return;
            }
            NSString* name = sessionName(body, @"name", &error);
            if (!name) {
                reply(failed(@"invalid", error));
                return;
            }
            bool truncated = false;
            std::string failure;
            const auto content =
                log.readSession(name.UTF8String, kLogReadBytes, truncated, failure);
            if (!content) {
                reply(failed(@"not-found", text(failure)));
                return;
            }
            reply(@{
                @"ok" : @YES,
                @"name" : name,
                @"text" : text(*content),
                @"truncated" : @(truncated)
            });
            return;
        }
        if ([operation isEqual:@"logs.save"]) {
            if (!onlyKeys(body, @[ @"version", @"operation", @"session" ])) {
                reply(failed(@"invalid", @"The log request has unexpected fields."));
                return;
            }
            NSString* session = nil;
            if (body[@"session"]) {
                session = sessionName(body, @"session", &error);
                if (!session) {
                    reply(failed(@"invalid", error));
                    return;
                }
            }
            // Save the complete launch file (up to its 8 MB cap), not just the rows shown.
            std::string content;
            NSString* suggested;
            if (session) {
                bool truncated = false;
                std::string failure;
                const auto read =
                    log.readSession(session.UTF8String, 16u * 1024 * 1024, truncated, failure);
                if (!read) {
                    reply(failed(@"not-found", text(failure)));
                    return;
                }
                content = *read;
                suggested = session;
            } else {
                const auto current = log.currentFile().filename().string();
                bool truncated = false;
                std::string failure;
                std::optional<std::string> read;
                if (!current.empty())
                    read = log.readSession(current, 16u * 1024 * 1024, truncated, failure);
                content = read ? *read : log.currentText();
                suggested = current.empty() ? @"loopz-app-log.log" : text(current);
            }
            if (!chooser) {
                reply(failed(@"unavailable", @"Saving is not available here."));
                return;
            }
            NSData* data = [NSData dataWithBytes:content.data() length:content.size()];
            // The chooser completes on the main queue (NSSavePanel). The destination may
            // be slow or on a network volume, so the write happens on a worker queue,
            // and exactly one reply follows whatever happens (cancel, error, success).
            const auto answered = std::make_shared<std::atomic<bool>>(false);
            chooser(suggested, ^(NSURL* destination) {
                if (answered->exchange(true))
                    return;
                if (!destination) {
                    reply(@{@"ok" : @NO, @"code" : @"cancelled"});
                    return;
                }
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    @autoreleasepool {
                        NSError* writeError = nil;
                        if (![data writeToURL:destination
                                      options:NSDataWritingAtomic
                                        error:&writeError]) {
                            reply(failed(@"write-failed", writeError.localizedDescription
                                                              ?: @"The log could not be saved."));
                            return;
                        }
                        reply(@{@"ok" : @YES, @"path" : destination.path ?: @""});
                    }
                });
            });
            return;
        }
        reply(failed(@"unknown", @"This log operation is not supported."));
    }
}
} // namespace loopz::macos
