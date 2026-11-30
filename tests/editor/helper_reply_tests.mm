// Helper reply encoding: the whole serialized reply stays under the editor's
// 64 KiB limit (JSON escaping included), the real result is never dropped, and a
// rejected caller never receives the helper's log lines.
#include "../../native/platform/macos/desktop/audio_maintenance_service.hpp"
#include <cassert>
#include <string>

using namespace loopz;
using namespace loopz::macos;

namespace {
NSDictionary* parse(NSData* data) {
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}
std::vector<LogEntry> entries(size_t count, const std::string& message) {
    std::vector<LogEntry> out;
    for (size_t i = 0; i < count; ++i) {
        LogEntry entry;
        entry.seq = i + 1;
        entry.timeMs = 1763548953000;
        entry.source = "helper";
        entry.message = message;
        out.push_back(entry);
    }
    return out;
}
NSString* filler(NSUInteger bytes) {
    return [@"" stringByPaddingToLength:bytes withString:@"x" startingAtIndex:0];
}
} // namespace

int main() {
    @autoreleasepool {
        constexpr size_t kEditorLimit = 65536;
        // Normal case: logs ride along.
        NSDictionary* small = @{@"ok" : @NO, @"code" : @"audio-maintenance-failed"};
        auto data = serializeReply(small, entries(5, "line"));
        assert(parse(data)[@"helperLog"] != nil && [parse(data)[@"code"] isEqual:small[@"code"]]);

        // Heavily escaped lines (every character becomes \" or \\uXXXX): the old
        // raw-length budget would overflow here; the whole reply must still fit.
        std::string escaped(400, '"');
        data = serializeReply(
            @{@"ok" : @NO,
              @"diagnostic" : filler(24 * 1024)},
            entries(200, escaped));
        assert(data.length <= kEditorLimit);
        assert([parse(data)[@"diagnostic"] length] == 24 * 1024);

        // A result near the limit: logs are dropped entirely, the result is intact.
        NSDictionary* big =
            @{@"ok" : @NO,
              @"code" : @"x",
              @"detail" : filler(kReplyLimitBytes - 10)};
        data = serializeReply(big, entries(50, "line"));
        assert(data.length <= kEditorLimit);
        assert([parse(data)[@"detail"] length] == kReplyLimitBytes - 10);
        assert(parse(data)[@"helperLog"] == nil);

        // A result already over the limit is still sent whole (never trimmed or lost).
        NSDictionary* huge = @{@"ok" : @NO, @"detail" : filler(kReplyLimitBytes + 4000)};
        data = serializeReply(huge, entries(10, "line"));
        assert([parse(data)[@"detail"] length] == kReplyLimitBytes + 4000);
        assert(parse(data)[@"helperLog"] == nil);

        // Trimming keeps the newest lines.
        auto many = entries(200, std::string(380, 'a'));
        many.back().message = "NEWEST";
        data = serializeReply(@{@"ok" : @YES, @"detail" : filler(30 * 1024)}, many);
        assert(data.length <= kEditorLimit);
        NSArray* rows = parse(data)[@"helperLog"];
        assert(rows.count > 0 && [rows.lastObject[@"line"] isEqual:@"NEWEST"]);

        // Authorization: a rejected caller gets no helper lines, even while an
        // accepted request's capture is collecting them.
        AppLog log;
        log.beginCapture(400);
        log.info("helper", "console user's private line");
        data = encodeReply(log, @{@"ok" : @NO, @"detail" : @"rejected"}, false);
        assert(parse(data)[@"helperLog"] == nil);
        assert(![[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
            containsString:@"private line"]);
        data = encodeReply(log, @{@"ok" : @YES}, true);
        assert([parse(data)[@"helperLog"][0][@"line"] isEqual:@"console user's private line"]);
        assert(log.endCapture().empty()); // consumed by the accepted reply

        // Editor side strips the transport key and records the lines as `helper`.
        ingestHelperLog(parse(serializeReply(@{@"ok" : @YES}, entries(2, "hello"))));
        NSDictionary* cleaned = ingestHelperLog(parse(serializeReply(
            @{@"ok" : @YES}, entries(1, "x"))));
        assert(cleaned[@"helperLog"] == nil);
    }
    return 0;
}
