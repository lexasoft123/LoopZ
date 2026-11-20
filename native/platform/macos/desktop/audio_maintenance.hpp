#pragma once
#import <Foundation/Foundation.h>
#include <filesystem>
#include <string>
#include <stdexcept>
#include <string_view>
#include <algorithm>
#include <cstring>
#include <sys/types.h>

namespace loopz::macos {
// Diagnostics cross a 64 KiB JSON reply boundary. Never let arbitrary process
// bytes create nil dictionary values, leak local paths, or expand without bound.
inline NSString* audioMaintenanceBoundedString(NSString* value, NSUInteger limit) {
    if (!limit)
        return @"";
    if (value.length <= limit)
        return value;
    const auto range = [value rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, limit)];
    const auto end = NSMaxRange(range) <= limit
                         ? NSMaxRange(range)
                         : [value rangeOfComposedCharacterSequenceAtIndex:limit - 1].location;
    return [value substringToIndex:end];
}
inline NSString* audioMaintenanceDiagnosticText(std::string_view bytes) {
    auto length = std::min<size_t>(bytes.size(), 24576);
    if (length < bytes.size())
        while (length && (static_cast<unsigned char>(bytes[length]) & 0xc0) == 0x80)
            --length;
    NSString* value =
        [[NSString alloc] initWithBytes:bytes.data() length:length encoding:NSUTF8StringEncoding];
    if (!value)
        return @"Diagnostic unavailable: invalid UTF-8.";
    NSMutableCharacterSet* controls = [NSCharacterSet.controlCharacterSet mutableCopy];
    [controls removeCharactersInString:@"\n\t"];
    value = [[value componentsSeparatedByCharactersInSet:controls] componentsJoinedByString:@"?"];
    NSRegularExpression* paths =
        [NSRegularExpression regularExpressionWithPattern:@"/[^\\s\"<>\\\\]+" options:0 error:nil];
    value = [paths stringByReplacingMatchesInString:value
                                            options:0
                                              range:NSMakeRange(0, value.length)
                                       withTemplate:@"[path]"];
    if (bytes.size() > length)
        value = [value stringByAppendingString:@"\n[diagnostic truncated]"];
    return value;
}
struct AudioMaintenanceRolledBack : std::runtime_error {
    std::string diagnostic;
    bool permissionChanged;
    explicit AudioMaintenanceRolledBack(const char* cause, bool permission = false)
        : AudioMaintenanceRolledBack(std::string_view(cause, ::strnlen(cause, 24577)), permission) {
    }
    explicit AudioMaintenanceRolledBack(std::string_view cause, bool permission = false)
        : std::runtime_error(
              "The audio update could not finish and was undone. Your previous audio "
              "components are still installed. "
              "Choose Repair audio to try again."),
          diagnostic([audioMaintenanceDiagnosticText(cause) UTF8String]),
          permissionChanged(permission) {}
    NSDictionary* result() const {
        return @{
            @"ok" : @NO,
            @"code" : @"audio-update-rolled-back",
            @"componentsReplaced" : @NO,
            @"recoveryAction" : @"repair-audio",
            @"detail" : permissionChanged
                ? @"The audio update was undone because an audio permission changed. Open System "
                  @"Settings > Privacy & Security, check LoopZ permissions, then choose Repair "
                  @"audio."
                : @(what()),
            @"diagnostic" : audioMaintenanceDiagnosticText(diagnostic)
        };
    }
};
std::string audioValidationDocument(bool publish);
void verifyAudioPayload(const std::filesystem::path& app);
NSDictionary* maintainAudioComponents(const std::filesystem::path& app,
                                      bool allowAudioActivation = false, uid_t expectedUser = 0,
                                      NSDictionary* request = nil);
} // namespace loopz::macos
