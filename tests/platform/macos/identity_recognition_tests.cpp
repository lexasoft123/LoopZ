#include "../../../native/platform/macos/include/loopz/macos/identity_recognition.hpp"

#include <algorithm>
#include <cassert>
#include <set>
#include <string>

using namespace loopz::macos;

namespace {
// Literals of both generations, independent of the selected set: every check below must pass in
// the current build AND in the target build.
const std::string oldRoot = "com.lexasoft.loopz";
const std::string newRoot = "io.s-dev.loopz";
const std::string activePrefix = LOOPZ_ID_CORE_AUDIO_DEVICE_UID_PREFIX;
#ifdef LOOPZ_IDENTITY_SET_TARGET
constexpr bool targetSet = true;
#else
constexpr bool targetSet = false;
#endif

void deviceUids() {
    for (const auto& root : {oldRoot, newRoot}) {
        assert(recognition::isLoopZDeviceUid(root + ".device.abc"));
        assert(recognition::hasLoopZDevicePrefix(root + ".device.abc"));
        assert(recognition::isLoopZDeviceUid(root + ".device.model.v2"));
        assert(recognition::isLoopZDeviceUid(root + ".audio.feasibility.v1"));
        assert(recognition::isSingleDeviceUid(root + ".audio.feasibility.v1"));
        assert(!recognition::hasLoopZDevicePrefix(root + ".audio.feasibility.v1"));
        // Either generation is written back as the active one.
        assert(recognition::canonicalDeviceUid(root + ".device.abc") == activePrefix + "abc");
        assert(recognition::sameDeviceUid(root + ".device.abc", activePrefix + "abc"));
        assert(recognition::canonicalLoopZUid(root + ".audio.feasibility.v1") ==
               LOOPZ_ID_CORE_AUDIO_LEGACY_DEVICE_UID);
    }
    assert(recognition::sameDeviceUid(oldRoot + ".device.abc", newRoot + ".device.abc"));
    assert(!recognition::sameDeviceUid(oldRoot + ".device.abc", newRoot + ".device.abd"));
    for (const char* other :
         {"", "BuiltInSpeakerDevice", "io.s-dev.loopzz.device.x", "com.lexasoft.loopzz.device.x"}) {
        assert(!recognition::isLoopZDeviceUid(other));
    }
    assert(recognition::canonicalDeviceUid("BuiltInSpeakerDevice") == "BuiltInSpeakerDevice");
    // The active prefix is the selected set's (UIDs follow the generation switch: with "legacy"
    // the target set keeps the legacy device prefix), and both spellings are accepted.
    const std::string targetPrefix = LOOPZ_ID_TARGET_CORE_AUDIO_DEVICE_UID_PREFIX;
    assert(targetPrefix ==
           (std::string_view(LOOPZ_ID_TARGET_UID_GENERATION) == "legacy" ? oldRoot : newRoot) +
               ".device.");
    assert(activePrefix == (targetSet ? targetPrefix : oldRoot + ".device."));
}

void modelUids() {
    assert(recognition::isLoopZModelUid(oldRoot + ".device.model.v2"));
    assert(recognition::isLoopZModelUid(newRoot + ".device.model.v2"));
    assert(!recognition::isLoopZModelUid(oldRoot + ".audio.model.v1"));
    assert(!recognition::isLoopZModelUid(newRoot + ".audio.model.v1"));
    assert(!recognition::isLoopZModelUid(""));
}

void bundleIds() {
    for (const auto& id : {oldRoot + ".editor", oldRoot + ".engine", newRoot, newRoot + ".engine",
                           newRoot + ".routing.broker"})
        assert(recognition::isLoopZBundleId(id));
    assert(recognition::isEngineBundleId(oldRoot + ".engine"));
    assert(recognition::isEngineBundleId(newRoot + ".engine"));
    assert(!recognition::isEngineBundleId(newRoot + ".editor"));
    for (const char* other :
         {"", "io.s-dev.loopzz", "com.lexasoft.loopzer", "com.apple.audio.coreaudiod"})
        assert(!recognition::isLoopZBundleId(other));
    assert(recognition::componentKind(oldRoot + ".engine") == std::string_view("engine"));
    assert(recognition::componentKind(newRoot + ".engine") == std::string_view("engine"));
    assert(recognition::componentKind(oldRoot + ".editor") == std::string_view("editor"));
    assert(recognition::componentKind(newRoot) == std::string_view("editor"));
    assert(!recognition::componentKind("com.apple.finder"));
}

void names() {
    const auto labels = recognition::launchdLabels("routing_daemon");
    assert(labels.front() == LOOPZ_ID_LAUNCHD_LABELS_ROUTING_DAEMON);
    assert(labels.size() == 2);
    assert(std::count(labels.begin(), labels.end(), oldRoot + ".routing") == 1);
    assert(std::count(labels.begin(), labels.end(), newRoot + ".routing") == 1);
    const auto plists = recognition::launchdPlistNames("legacy_bridge");
    assert(plists.size() == 2 &&
           std::count(plists.begin(), plists.end(), newRoot + ".bridge.plist") == 1);
    const auto mach = recognition::machServiceNames("editor_control");
    assert(mach.size() == 2 &&
           std::count(mach.begin(), mach.end(), oldRoot + ".editor.control") == 1);
    assert(recognition::machServiceNames("unknown").empty());
}

// Pins accept both generations in every build, and the runtime rule equals the generated clause.
void pins() {
    for (const auto& [id, other] : {std::pair{oldRoot + ".engine", newRoot + ".engine"},
                                    std::pair{newRoot, oldRoot + ".editor"}}) {
        for (const auto& clause : {recognition::pinClause(id), recognition::pinClause(other)}) {
            assert(clause.starts_with("(identifier "));
            assert(clause.find("identifier \"" + id + "\"") != std::string::npos);
            assert(clause.find("identifier \"" + other + "\"") != std::string::npos);
        }
    }
    assert(recognition::pinClause("private.fixture") == "identifier \"private.fixture\"");
    assert(recognition::pinClause(LOOPZ_ID_BUNDLES_EDITOR) == LOOPZ_ID_PIN_BUNDLES_EDITOR);
    assert(recognition::pinClause(LOOPZ_ID_BUNDLES_ENGINE) == LOOPZ_ID_PIN_BUNDLES_ENGINE);
    assert(recognition::pinClause(LOOPZ_ID_BUNDLES_ROUTING_BROKER) ==
           LOOPZ_ID_PIN_BUNDLES_ROUTING_BROKER);
    assert(recognition::pinClause(LOOPZ_ID_BUNDLES_SETUP_HELPER) ==
           LOOPZ_ID_PIN_BUNDLES_SETUP_HELPER);
    assert(recognition::pinClause(LOOPZ_ID_BUNDLES_DRIVER_ROUTING) ==
           LOOPZ_ID_PIN_BUNDLES_DRIVER_ROUTING);
    assert(recognition::pinClause(LOOPZ_ID_BUNDLES_DRIVER_COMBINED) ==
           LOOPZ_ID_PIN_BUNDLES_DRIVER_COMBINED);
    assert(recognition::pinClause(LOOPZ_ID_INSTALL_CHECK) == LOOPZ_ID_PIN_INSTALL_CHECK);
}
} // namespace

int main() {
    deviceUids();
    modelUids();
    bundleIds();
    names();
    pins();
    return 0;
}
