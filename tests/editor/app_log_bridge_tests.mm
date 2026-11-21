// Bridge log operations: structured errors for bad input, session-name
// validation at the native boundary, Save through an injected chooser, and the
// coalesced push batch size. Headless: no WebKit, no real Save panel.
#include "../../native/platform/macos/desktop/app_log_bridge.hpp"
#include <atomic>
#include <cassert>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <unistd.h>
#include <utility>

namespace fs = std::filesystem;
using namespace loopz;
using namespace loopz::macos;

namespace {
fs::path temporaryDirectory() {
    std::string pattern = (fs::temp_directory_path() / "loopz-log-bridge-XXXXXX").string();
    assert(mkdtemp(pattern.data()));
    return pattern;
}
NSDictionary* call(AppLog& log, NSString* operation, NSDictionary* extra,
                   const LogSaveChooser& chooser = {}, LogPusher* pusher = nullptr) {
    NSMutableDictionary* body = [@{@"version" : @1, @"operation" : operation} mutableCopy];
    [body addEntriesFromDictionary:extra];
    __block NSDictionary* result = nil;
    const auto replies = std::make_shared<std::atomic<int>>(0);
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    handleLogsOperation(log, operation, body, chooser, pusher, ^(NSDictionary* value) {
        result = value;
        ++*replies;
        dispatch_semaphore_signal(answered);
    });
    // A save replies from a worker queue after the file is written.
    assert(!dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    usleep(20000);         // a second reply, if any, would land here
    assert(*replies == 1); // exactly one reply, even on failure
    return result;
}
void invalid(NSDictionary* result, NSString* code = @"invalid") {
    assert([result[@"ok"] isEqual:@NO]);
    assert([result[@"code"] isEqual:code]);
    assert([result[@"detail"] length] > 0);
}
std::string slurp(const fs::path& path) {
    std::ifstream stream(path, std::ios::binary);
    std::stringstream out;
    out << stream.rdbuf();
    return out.str();
}
} // namespace

int main() {
    @autoreleasepool {
        const auto directory = temporaryDirectory();
        AppLogOptions options;
        options.directory = directory;
        AppLog log(options);
        assert(log.start());
        log.info("bridge", "first");
        log.warn("maintenance", "update requested, skipped because busy");

        // get: subscribes and returns the rows with their cursor and cap.
        std::vector<std::vector<LogEntry>> pushed;
        std::vector<std::pair<double, std::function<void()>>> scheduled;
        LogPusher pusher(
            log,
            [&](const std::vector<LogEntry>& batch) {
                pushed.push_back(batch);
            },
            [&](double seconds, std::function<void()> work) {
                scheduled.emplace_back(seconds, std::move(work));
            },
            [] {
                return true;
            });
        auto got = call(log, @"logs.get", @{}, {}, &pusher);
        assert([got[@"ok"] isEqual:@YES] && pusher.watching());
        assert([got[@"cap"] isEqual:@4000]);
        NSArray* rows = got[@"entries"];
        assert(rows.count == 2 && [rows[1][@"level"] isEqual:@"warn"] &&
               [rows[1][@"source"] isEqual:@"maintenance"]);
        assert([got[@"last"] isEqual:rows[1][@"n"]]);
        call(log, @"logs.unwatch", @{}, {}, &pusher);
        assert(!pusher.watching());
        invalid(call(log, @"logs.get", @{@"extra" : @1}));

        // sessions lists this launch.
        log.flush();
        auto sessions = call(log, @"logs.sessions", @{});
        assert([sessions[@"sessions"] count] == 1 &&
               [sessions[@"sessions"][0][@"current"] isEqual:@YES]);
        NSString* name = sessions[@"sessions"][0][@"name"];

        // read: valid name works; path syntax and wrong types are rejected.
        auto read = call(log, @"logs.read", @{@"name" : name});
        assert([read[@"ok"] isEqual:@YES] && [read[@"text"] containsString:@"update requested"]);
        for (NSString* bad in @[
                 @"../x.log", @"app-1/../../etc.log", @"/etc/passwd", @"app-%2e%2e.log",
                 @"engine.log", @"", @"app-x\\y.log"
             ])
            invalid(call(log, @"logs.read", @{@"name" : bad}));
        invalid(call(log, @"logs.read", @{@"name" : @7}));
        invalid(call(log, @"logs.read", @{}));
        invalid(call(log, @"logs.read", @{@"name" : name, @"extra" : @1}));
        invalid(call(log, @"logs.read", @{@"name" : @"app-1999-01-01T00-00-00Z.log"}),
                @"not-found");

        // save: chooser sees a name; content equals the file; cancel and
        // invalid sessions never write.
        const auto target = directory / "saved.txt";
        int choices = 0;
        LogSaveChooser accept = [&](NSString* suggested, void (^done)(NSURL*)) {
            ++choices;
            assert([suggested isEqual:name]);
            done([NSURL fileURLWithPath:@(target.c_str())]);
        };
        auto saved = call(log, @"logs.save", @{}, accept);
        assert([saved[@"ok"] isEqual:@YES] && choices == 1);
        assert(slurp(target) == slurp(log.currentFile()));
        fs::remove(target);
        auto cancelled = call(log, @"logs.save", @{}, [](NSString*, void (^done)(NSURL*)) {
            done(nil);
        });
        assert([cancelled[@"ok"] isEqual:@NO] && [cancelled[@"code"] isEqual:@"cancelled"]);
        assert(!fs::exists(target));
        invalid(call(log, @"logs.save", @{@"session" : @"../../x.log"}, accept));
        assert(choices == 1);
        invalid(call(log, @"logs.save", @{@"session" : @3}, accept));
        invalid(call(log, @"logs.save", @{}, {}), @"unavailable");
        auto savedSession = call(log, @"logs.save", @{@"session" : name}, accept);
        assert([savedSession[@"ok"] isEqual:@YES] && choices == 2);
        auto unwritable = call(log, @"logs.save", @{}, [&](NSString*, void (^done)(NSURL*)) {
            done([NSURL fileURLWithPath:@"/nonexistent-dir-loopz/x.log"]);
        });
        assert([unwritable[@"ok"] isEqual:@NO] && [unwritable[@"code"] isEqual:@"write-failed"]);

        // note: the page may record actions, always under source "ui".
        auto note = call(log, @"logs.note", @{@"level" : @"warn", @"message" : @"update clicked"});
        assert([note[@"ok"] isEqual:@YES]);
        assert(log.entries().back().source == "ui" && log.entries().back().level == LogLevel::Warn);
        invalid(call(log, @"logs.note", @{@"level" : @"fatal", @"message" : @"x"}));
        invalid(call(log, @"logs.note", @{@"level" : @"info", @"message" : @""}));
        invalid(call(log, @"logs.note", @{
            @"level" : @"info",
            @"message" : [@"" stringByPaddingToLength:1001 withString:@"a" startingAtIndex:0]
        }));
        invalid(call(log, @"logs.note",
                     @{@"level" : @"info", @"message" : @"x", @"source" : @"engine"}));

        assert([call(log, @"logs.page", @{@"message" : @"page exception"})[@"ok"] isEqual:@YES]);
        assert(log.entries().back().source == "ui" && log.entries().back().level == LogLevel::Warn);
        invalid(call(log, @"logs.page", @{@"message" : @""}));
        invalid(call(log, @"logs.page", @{@"message" : @"x", @"source" : @"engine"}));
        for (int i = 0; i < 19; ++i)
            assert([call(log, @"logs.page", @{@"message" : @"error"})[@"ok"] isEqual:@YES]);
        invalid(call(log, @"logs.page", @{@"message" : @"error"}), @"rate-limited");

        invalid(call(log, @"logs.bogus", @{}), @"unknown");
        assert(isLogsOperation(@"logs.get") && !isLogsOperation(@"state") && !isLogsOperation(nil));

        // Push script: one event carrying at most kLogPushBatch rows.
        for (int i = 0; i < 30; ++i)
            log.info("t", "row " + std::to_string(i));
        const auto batch = log.entriesAfter(log.lastSeq() - 25, kLogPushBatch);
        assert(kLogPushBatch == 10 && batch.size() == 10);
        NSString* script = logPushScript(batch);
        assert([script hasPrefix:@"window.dispatchEvent(new CustomEvent('loopz-log'"]);
        assert([script containsString:@"\"line\":\"row 5\""]);
        assert(kLogRowCap == 4000);
        // Production-shaped save: handler on a background queue, chooser completes on
        // the MAIN queue (NSSavePanel). The write must not run on the main thread, the
        // reply must come exactly once, and error/cancel paths reply once too.
        {
            auto runSave = [&](NSDictionary* extra, NSURL* destination, int doneCalls,
                               bool* replyOnMain) {
                __block NSDictionary* result = nil;
                const auto replies = std::make_shared<std::atomic<int>>(0);
                const auto onMain = std::make_shared<std::atomic<bool>>(false);
                LogSaveChooser chooser = [=](NSString*, void (^done)(NSURL*)) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        for (int i = 0; i < doneCalls; ++i)
                            done(destination);
                    });
                };
                NSMutableDictionary* body =
                    [@{@"version" : @1,
                       @"operation" : @"logs.save"} mutableCopy];
                [body addEntriesFromDictionary:extra];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    handleLogsOperation(log, @"logs.save", body, chooser, nullptr,
                                        ^(NSDictionary* value) {
                                            *onMain = [NSThread isMainThread];
                                            result = value;
                                            ++*replies;
                                        });
                });
                const auto deadline = [NSDate dateWithTimeIntervalSinceNow:10];
                while (*replies == 0 && deadline.timeIntervalSinceNow > 0)
                    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
                [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
                assert(*replies == 1);
                *replyOnMain = *onMain;
                return result;
            };
            bool onMain = true;
            const auto asyncTarget = directory / "async-saved.txt";
            auto ok = runSave(@{}, [NSURL fileURLWithPath:@(asyncTarget.c_str())], 1, &onMain);
            assert([ok[@"ok"] isEqual:@YES] && !onMain); // written and answered off main
            assert(slurp(asyncTarget) == slurp(log.currentFile()));
            onMain = true;
            auto bad =
                runSave(@{}, [NSURL fileURLWithPath:@"/nonexistent-dir-loopz/x.log"], 1, &onMain);
            assert([bad[@"code"] isEqual:@"write-failed"] && !onMain);
            auto twice = runSave(@{}, [NSURL fileURLWithPath:@(asyncTarget.c_str())], 2, &onMain);
            assert([twice[@"ok"] isEqual:@YES]); // a chooser that completes twice replies once
            auto cancelled = runSave(@{}, nil, 1, &onMain);
            assert([cancelled[@"code"] isEqual:@"cancelled"]);
        }

        // Subscribe first: a line logged right after the snapshot, before watch()
        // returns, must reach the page (the listener must already be installed).
        {
            std::vector<std::vector<LogEntry>> got;
            std::vector<std::function<void()>> pumps;
            LogPusher racing(
                log,
                [&](const std::vector<LogEntry>& batch) {
                    got.push_back(batch);
                },
                [&](double, std::function<void()> work) {
                    pumps.push_back(std::move(work));
                },
                [] {
                    return true;
                });
            racing.setAfterSnapshotHookForTesting([&] {
                log.info("race", "injected during watch");
            });
            uint64_t snapshotLast = 0;
            const auto snap = racing.watch(snapshotLast);
            bool inSnapshot = false;
            for (const auto& e : snap)
                inSnapshot = inSnapshot || e.message == "injected during watch";
            assert(!inSnapshot);       // it arrived after the snapshot...
            assert(pumps.size() == 1); // ...and a push is already scheduled for it
            pumps[0]();
            assert(got.size() == 1 && got[0].size() == 1 &&
                   got[0][0].message == "injected during watch");
            assert(got[0][0].seq == snapshotLast + 1);
            racing.unwatch();
        }

        // LogPusher: subscribe first, then snapshot. A line logged after the
        // snapshot with nothing following it is still delivered by the catch-up.
        pushed.clear();
        scheduled.clear();
        uint64_t last = 0;
        const auto snapshot = pusher.watch(last);
        assert(snapshot.back().seq == last && last == log.lastSeq());
        assert(pushed.empty());
        log.info("t", "late line");
        assert(scheduled.size() == 1 && scheduled[0].first == kLogPushIntervalSeconds);
        log.info("t", "second late line"); // coalesced: still one scheduled pump
        assert(scheduled.size() == 1);
        scheduled[0].second();
        assert(pushed.size() == 1 && pushed[0].size() == 2 && pushed[0][0].seq == last + 1);
        assert(pushed[0][0].message == "late line");
        // A burst is delivered in batches of at most 10, one per scheduled pump.
        for (int i = 0; i < 25; ++i)
            log.info("t", "burst " + std::to_string(i));
        while (scheduled.size() > 1) {
            auto work = std::move(scheduled.back().second);
            scheduled.pop_back();
            work();
        }
        size_t delivered = 0;
        for (size_t i = 1; i < pushed.size(); ++i) {
            assert(pushed[i].size() <= kLogPushBatch);
            delivered += pushed[i].size();
        }
        assert(delivered == 25);
        // Hidden window: nothing is sent and the cursor is kept.
        bool visible = false;
        pusher.unwatch();
        pushed.clear();
        scheduled.clear();
        LogPusher hidden(
            log,
            [&](const std::vector<LogEntry>& batch) {
                pushed.push_back(batch);
            },
            [&](double seconds, std::function<void()> work) {
                scheduled.emplace_back(seconds, std::move(work));
            },
            [&] {
                return visible;
            });
        hidden.watch(last);
        log.info("t", "while hidden");
        scheduled.back().second();
        assert(pushed.empty() && scheduled.size() == 2 && scheduled.back().first == 1.0);
        visible = true;
        scheduled.back().second();
        assert(pushed.size() == 1 && pushed[0][0].message == "while hidden");
        hidden.unwatch();
        pusher.unwatch();
        log.info("t", "after unwatch");
        assert(scheduled.size() == 2); // nothing new armed
        log.stop();
        fs::remove_all(directory);
    }
    return 0;
}
