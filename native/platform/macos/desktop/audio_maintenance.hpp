#pragma once
#import <Foundation/Foundation.h>
#include <filesystem>
#include <string>
#include <stdexcept>
#include <string_view>
#include <algorithm>
#include <cstring>
#include <sys/types.h>
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>
#include <functional>

namespace loopz::macos {
inline constexpr double audioMaintenanceOperationTimeout = 900.0;
uint64_t audioMaintenanceMutationSequence();
inline id audioMaintenanceStableContent(id value) {
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary* stable = [NSMutableDictionary dictionary];
        for (NSString* key in value) {
            if ([@[
                    @"created", @"createdAt", @"updatedAt", @"startedAt", @"failedAt",
                    @"lastAttempt", @"time", @"timestamp", @"elapsedMs", @"durationMs"
                ] containsObject:key])
                continue;
            if ([key isEqual:@"lastResult"] && [value[key] isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary* result = [NSMutableDictionary dictionary];
                for (NSString* field in value[key]) {
                    id item = value[key][field];
                    if ([field isEqual:@"code"] || [field isEqual:@"ok"] ||
                        CFGetTypeID((__bridge CFTypeRef)item) == CFBooleanGetTypeID())
                        result[field] = item;
                }
                stable[key] = result;
                continue;
            }
            stable[key] = audioMaintenanceStableContent(value[key]);
        }
        return stable;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray* stable = [NSMutableArray array];
        for (id item in value)
            [stable addObject:audioMaintenanceStableContent(item)];
        return stable;
    }
    if ([value isKindOfClass:NSDate.class])
        return NSNull.null;
    if ([value isKindOfClass:NSData.class])
        return [value base64EncodedStringWithOptions:0];
    return value ?: NSNull.null;
}
inline NSString* audioMaintenanceAccountContentHash(NSData* bytes) {
    if (!bytes)
        return nil;
    id content = [NSPropertyListSerialization propertyListWithData:bytes
                                                           options:NSPropertyListImmutable
                                                            format:nil
                                                             error:nil];
    if (!content)
        return nil;
    id canonical = audioMaintenanceStableContent(content);
    if (![NSJSONSerialization isValidJSONObject:canonical])
        return nil;
    NSData* stable = [NSJSONSerialization dataWithJSONObject:canonical
                                                     options:NSJSONWritingSortedKeys
                                                       error:nil];
    if (!stable)
        return nil;
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(stable.bytes, static_cast<CC_LONG>(stable.length), hash);
    NSMutableString* result = [NSMutableString string];
    for (auto byte : hash)
        [result appendFormat:@"%02x", byte];
    return result;
}
inline NSString* audioMaintenanceAccountFileEvidence(
    const std::filesystem::path& path,
    const std::function<ssize_t(int, void*, size_t)>& readBytes = {}) {
    const int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0)
        return errno == ENOENT ? @"missing" : @"unreadable";
    struct stat info{};
    NSMutableData* bytes = nil;
    if (fd >= 0 && !fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_size >= 0 &&
        info.st_size <= 32 * 1024 * 1024) {
        bytes = [NSMutableData dataWithLength:info.st_size];
        size_t offset = 0;
        while (offset < bytes.length) {
            auto* destination = static_cast<char*>(bytes.mutableBytes) + offset;
            const auto count = readBytes ? readBytes(fd, destination, bytes.length - offset)
                                         : read(fd, destination, bytes.length - offset);
            if (count < 0 && errno == EINTR)
                continue;
            if (count <= 0) {
                bytes = nil;
                break;
            }
            offset += count;
        }
    }
    if (fd >= 0)
        close(fd);
    return audioMaintenanceAccountContentHash(bytes) ?: @"unreadable";
}
inline NSData* audioMaintenanceDiagnosticEvidence(NSDictionary* snapshot, NSDictionary* files) {
    NSMutableDictionary* value = [NSMutableDictionary dictionary];
    for (NSString* key in @[ @"state", @"pendingPhase", @"legacyRetirement" ])
        value[key] = audioMaintenanceStableContent(snapshot[key]);
    value[@"files"] = files ?: @{};
    return [NSJSONSerialization isValidJSONObject:value]
               ? [NSJSONSerialization dataWithJSONObject:value
                                                 options:NSJSONWritingSortedKeys
                                                   error:nil]
               : nil;
}
inline bool audioMaintenanceAccountAdvanced(NSData* before, NSData* after) {
    return before && after && ![before isEqual:after];
}
inline NSDictionary* audioMaintenanceFreshDiagnosticResult(NSString* action, NSDictionary* response,
                                                           uint64_t before, uint64_t after,
                                                           bool accountStateAdvanced = false) {
    if ([@[ @"continue", @"recover" ] containsObject:action] && before == after &&
        !accountStateAdvanced)
        return @{@"ok" : @NO, @"code" : @"identity-helper-not-invoked"};
    return response;
}
struct AudioNotReady : std::runtime_error {
    bool legacyRestored, restartRequired, defaultsRestored, noReload;
    explicit AudioNotReady(std::string cause, bool restored = false, bool restart = false,
                           bool defaults = false, bool withoutReload = false)
        : std::runtime_error(std::move(cause)), legacyRestored(restored), restartRequired(restart),
          defaultsRestored(defaults), noReload(withoutReload) {}
    NSDictionary* result() const {
        NSMutableDictionary* result = [@{
            @"ok" : @NO,
            @"code" : @"audio-not-ready",
            @"cause" : @(what()),
            @"detail" : @(what())
        } mutableCopy];
        if (legacyRestored) {
            result[@"legacyServicesRestored"] = @YES;
            result[@"savedGraphPreserved"] = @YES;
            result[@"audioDefaultsPreserved"] =
                @(defaultsRestored && (!restartRequired || noReload));
        }
        if (restartRequired)
            result[@"restartRequired"] = @YES;
        return result;
    }
};
struct AudioActivationDeferred : AudioNotReady {
    AudioActivationDeferred(std::string cause, bool restart)
        : AudioNotReady(std::move(cause), false, restart, false, true) {}
    explicit AudioActivationDeferred(bool restart = false)
        : AudioNotReady(restart
                            ? "Core Audio stays too slow to restart; restart your Mac. "
                              "The verified best-effort AirPlay reset was attempted again; "
                              "Core Audio was not restarted."
                            : "Not enough time remains to restart and verify audio. "
                              "The verified best-effort AirPlay reset was attempted; try again. "
                              "Core Audio was not restarted.",
                        false, restart, false, true) {}
};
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
