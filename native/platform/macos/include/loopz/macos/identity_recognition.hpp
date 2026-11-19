#pragma once

// One place that decides whether an identifier belongs to LoopZ. ACCEPTED identities are always
// both generations - the frozen legacy com.lexasoft.loopz* record and the io.s-dev.loopz*
// target - in every build, whichever set LOOPZ_IDENTITY_SET selects. The selected (active)
// set only decides what is WRITTEN or signed: canonical* helpers map either generation to it.
#include "identities.hpp"

#include <algorithm>
#include <initializer_list>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#endif
#ifdef __OBJC__
#import <Foundation/Foundation.h>
#endif

namespace loopz::macos::recognition {
namespace detail {
inline bool startsWith(std::string_view text, std::string_view prefix) {
    return text.size() >= prefix.size() && text.substr(0, prefix.size()) == prefix;
}
inline std::string_view rootOf(std::string_view prefix) {
    // "<root>." -> "<root>" without introducing a second identity literal.
    return prefix.empty() ? prefix : prefix.substr(0, prefix.size() - 1);
}
} // namespace detail

inline constexpr std::string_view kActiveDevicePrefix = LOOPZ_ID_CORE_AUDIO_DEVICE_UID_PREFIX;
inline constexpr std::string_view kLegacyDevicePrefix = LOOPZ_ID_LEGACY_DEVICE_PREFIX;
// The io.s-dev.loopz spelling is always recognized, even while the Core Audio UID generation
// switch keeps the legacy UIDs (then the target set's UID values equal the legacy ones).
inline constexpr std::string_view kTargetDevicePrefix =
    LOOPZ_ID_MECHANICAL_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX;
inline constexpr std::string_view kActiveIdPrefix = LOOPZ_ID_PREFIX_PREFIX;
inline constexpr std::string_view kLegacyIdPrefix = LOOPZ_ID_LEGACY_PREFIX_PREFIX;
inline constexpr std::string_view kTargetIdPrefix = LOOPZ_ID_TARGET_PREFIX_PREFIX;

// Either generation's per-device prefix only (no single-device UID).
inline bool hasLoopZDevicePrefix(std::string_view uid) {
    return detail::startsWith(uid, kLegacyDevicePrefix) ||
           detail::startsWith(uid, kTargetDevicePrefix);
}
// The original single-device UID of either generation.
inline bool isSingleDeviceUid(std::string_view uid) {
    return uid == LOOPZ_ID_LEGACY_AUDIO_FEASIBILITY_V1 ||
           uid == LOOPZ_ID_MECHANICAL_TARGET_CORE_AUDIO_LEGACY_DEVICE_UID;
}
// A LoopZ device UID: either generation's per-device prefix (this includes the model UID),
// or the original single-device UID.
inline bool isLoopZDeviceUid(std::string_view uid) {
    return isSingleDeviceUid(uid) || hasLoopZDevicePrefix(uid);
}
// Rewrites a LoopZ device UID of either generation to the active (written) generation; other
// text is returned unchanged. Saved settings are read through this and written with its result.
inline std::string canonicalDeviceUid(std::string_view uid) {
    for (auto prefix : {kLegacyDevicePrefix, kTargetDevicePrefix})
        if (detail::startsWith(uid, prefix))
            return std::string(kActiveDevicePrefix) + std::string(uid.substr(prefix.size()));
    return std::string(uid);
}
// As canonicalDeviceUid, and also maps the original single-device UID.
inline std::string canonicalLoopZUid(std::string_view uid) {
    if (isSingleDeviceUid(uid))
        return LOOPZ_ID_CORE_AUDIO_LEGACY_DEVICE_UID;
    return canonicalDeviceUid(uid);
}
inline bool sameDeviceUid(std::string_view a, std::string_view b) {
    return canonicalDeviceUid(a) == canonicalDeviceUid(b);
}
// The Engine's bundle identifier of either generation (selects "never capture the Engine").
inline bool isEngineBundleId(std::string_view identifier) {
    return identifier == LOOPZ_ID_LEGACY_ENGINE || identifier == LOOPZ_ID_TARGET_BUNDLES_ENGINE;
}
// The routing driver's Core Audio model UID, either generation (the original single-device
// driver's model UIDs are deliberately not included).
inline bool isLoopZModelUid(std::string_view uid) {
    return uid == LOOPZ_ID_LEGACY_DEVICE_MODEL_V2 ||
           uid == LOOPZ_ID_MECHANICAL_TARGET_CORE_AUDIO_MODEL_UID;
}
// "<root>" (the editor application itself) or "<root>.<anything>" for either generation's root.
inline bool isLoopZBundleId(std::string_view identifier) {
    for (auto prefix : {kLegacyIdPrefix, kTargetIdPrefix}) {
        if (detail::startsWith(identifier, prefix) || identifier == detail::rootOf(prefix))
            return true;
    }
    return false;
}

// The component a bundle identifier names (the JSON "bundles" key, e.g. "engine"), whichever
// generation signed it.
inline std::optional<std::string_view> componentKind(std::string_view identifier) {
#define LOOPZ_COMPONENT_KIND(key, active, legacy, target)                                          \
    if (identifier == active || identifier == legacy || identifier == target)                      \
        return std::string_view(#key);
    LOOPZ_ID_PAIRS_BUNDLES(LOOPZ_COMPONENT_KIND)
#undef LOOPZ_COMPONENT_KIND
    return std::nullopt;
}

namespace detail {
inline std::string identifierClause(const std::vector<std::string>& ids) {
    std::string text;
    for (const auto& id : ids)
        text += (text.empty() ? "identifier \"" : " or identifier \"") + id + "\"";
    return ids.size() > 1 ? "(" + text + ")" : text;
}
inline std::vector<std::string> unique(std::initializer_list<std::string_view> values) {
    std::vector<std::string> result;
    for (auto value : values)
        if (std::find(result.begin(), result.end(), value) == result.end())
            result.emplace_back(value);
    return result;
}
} // namespace detail
// The other generation's identifier for a LoopZ component identifier (empty if it is not one):
// legacy -> target and target -> legacy. Same rule as the generator: the target root is the
// legacy editor id; "<root>.x" maps to "<other root>.x".
inline std::string counterpart(std::string_view identifier, bool towardLegacy) {
    const auto from = towardLegacy ? kTargetIdPrefix : kLegacyIdPrefix;
    const auto to = towardLegacy ? kLegacyIdPrefix : kTargetIdPrefix;
    if (identifier == detail::rootOf(kTargetIdPrefix))
        return towardLegacy ? LOOPZ_ID_LEGACY_EDITOR : std::string{};
    if (identifier == LOOPZ_ID_LEGACY_EDITOR)
        return towardLegacy ? std::string{} : std::string(detail::rootOf(kTargetIdPrefix));
    if (detail::startsWith(identifier, from))
        return std::string(to) + std::string(identifier.substr(from.size()));
    return {};
}
// Code-signing identifier clause for a component's bundle identifier: the given (active)
// identity first, then its legacy and target forms - peers of either generation are accepted.
inline std::string pinClause(std::string_view identifier) {
    std::vector<std::string> ids{std::string(identifier)};
    for (bool towardLegacy : {true, false})
        if (auto other = counterpart(identifier, towardLegacy);
            !other.empty() && std::find(ids.begin(), ids.end(), other) == ids.end())
            ids.push_back(std::move(other));
    return detail::identifierClause(ids);
}
// Active-first names for the launchd label / plist / Mach service named `kind` (the JSON key,
// e.g. "routing_daemon"), then the other generations; empty if unknown.
inline std::vector<std::string> launchdLabels(std::string_view kind) {
#define LOOPZ_NAMES(key, active, legacy, target)                                                   \
    if (kind == #key)                                                                              \
        return detail::unique({active, legacy, target});
    LOOPZ_ID_PAIRS_LAUNCHD_LABELS(LOOPZ_NAMES)
    return {};
}
inline std::vector<std::string> launchdPlistNames(std::string_view kind) {
    LOOPZ_ID_PAIRS_LAUNCHD_PLISTS(LOOPZ_NAMES)
    return {};
}
inline std::vector<std::string> machServiceNames(std::string_view kind) {
    LOOPZ_ID_PAIRS_MACH_SERVICES(LOOPZ_NAMES)
#undef LOOPZ_NAMES
    return {};
}

#ifdef __APPLE__
// Core Audio hands model UIDs over as CFStringRef.
inline bool isLoopZModelUid(CFStringRef model) {
    char buffer[256];
    return model && CFGetTypeID(model) == CFStringGetTypeID() &&
           CFStringGetCString(model, buffer, sizeof(buffer), kCFStringEncodingUTF8) &&
           isLoopZModelUid(std::string_view(buffer));
}
#endif
#ifdef __OBJC__
inline bool isSingleDeviceUid(NSString* uid) {
    return uid && isSingleDeviceUid(std::string_view(uid.UTF8String ?: ""));
}
inline bool isLoopZDeviceUid(NSString* uid) {
    return uid && isLoopZDeviceUid(std::string_view(uid.UTF8String ?: ""));
}
inline bool hasLoopZDevicePrefix(NSString* uid) {
    return uid && hasLoopZDevicePrefix(std::string_view(uid.UTF8String ?: ""));
}
inline bool isLoopZBundleId(NSString* identifier) {
    return identifier && isLoopZBundleId(std::string_view(identifier.UTF8String ?: ""));
}
inline NSString* canonicalDeviceUid(NSString* uid) {
    return uid ? @(canonicalDeviceUid(std::string_view(uid.UTF8String ?: "")).c_str()) : nil;
}
#endif
} // namespace loopz::macos::recognition

// Short alias for use outside loopz::macos (where short names could clash with locals).
namespace loopz_identity = loopz::macos::recognition;
