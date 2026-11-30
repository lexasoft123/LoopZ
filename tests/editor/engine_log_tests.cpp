// Engine log rotation and the status throttle.
#include "../../native/platform/macos/engine/engine_log.hpp"

#include <atomic>
#include <cassert>
#include <chrono>
#include <thread>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <functional>
#include <memory>
#include <string>

namespace fs = std::filesystem;
using namespace loopz::macos;

namespace {
struct Rig {
    std::atomic<int> opens{0}, installs{0}, failOpens{0};
    std::atomic<int> lastFd{-1};
    std::function<void()> onOpen; // runs inside open (can sabotage the filesystem)
};
std::shared_ptr<EngineLogFile> makeFile(const std::string& directory, off_t cap, Rig& rig) {
    // The path lives only in this frame: the object must own its copy.
    const std::string local = directory + "/engine.log";
    return std::make_shared<EngineLogFile>(
        local, cap, 3,
        [&rig](const std::string& live) {
            ++rig.opens;
            if (rig.onOpen)
                rig.onOpen();
            if (rig.failOpens > 0) {
                --rig.failOpens;
                return -1;
            }
            return open(live.c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
        },
        [&rig](int fd) {
            ++rig.installs;
            rig.lastFd = fd;
            close(fd);
        });
}
template <class P> bool eventually(P predicate) {
    for (int i = 0; i < 500; ++i) {
        if (predicate())
            return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    return false;
}
void rotationThreadSurvivesItsCreator(const std::string& directory) {
    Rig rig;
    std::unique_ptr<EngineLogRotation> rotation;
    {
        auto file = makeFile(directory, 100, rig); // makeFile's frame is gone; so is `local`
        assert(file->start());
        rotation = std::make_unique<EngineLogRotation>(file, std::chrono::milliseconds(5));
    }
    const std::string path = directory + "/engine.log";
    std::ofstream(path, std::ios::app) << std::string(150, 'x');
    // The detached-style thread rotates using the object's own copy of the path.
    assert(eventually([&] {
        return std::filesystem::exists(path + ".1") && rig.installs >= 2;
    }));
    assert(std::filesystem::exists(path));
    rotation.reset();
}
void failedReopenNeverLeavesThePathMissing(const std::string& directory) {
    Rig rig;
    auto file = makeFile(directory, 100, rig);
    const std::string path = directory + "/engine.log";
    assert(file->start() && rig.installs == 1);
    std::ofstream(path, std::ios::trunc) << std::string(150, 'y');
    rig.failOpens = 2;
    file->tick(); // rotates, open fails: rolled back, path present, nothing installed
    assert(std::filesystem::exists(path) && rig.installs == 1 && !file->pendingReopen());
    assert(std::filesystem::file_size(path) == 150);
    file->tick(); // retried: rotates again, open fails again
    assert(std::filesystem::exists(path) && rig.installs == 1);
    file->tick(); // open works now
    assert(rig.installs == 2 && std::filesystem::exists(path + ".1"));
    assert(std::filesystem::exists(path));

    // If even the rollback cannot restore the path, a pending reopen is retried on
    // every tick until it succeeds, and it recreates the live file.
    std::ofstream(path, std::ios::trunc) << std::string(150, 'z');
    rig.failOpens = 1;
    rig.onOpen = [&] {
        std::filesystem::remove(path + ".1");
    }; // sabotage the rollback
    const int before = rig.installs;
    file->tick();
    assert(file->pendingReopen() && rig.installs == before);
    rig.onOpen = nullptr;
    file->tick();
    assert(!file->pendingReopen() && rig.installs == before + 1);
    assert(std::filesystem::exists(path));
    file->tick(); // quiet again: no rotation needed
    assert(rig.installs == before + 1);
}
} // namespace

int main() {
    std::string pattern = (fs::temp_directory_path() / "loopz-engine-log-XXXXXX").string();
    assert(mkdtemp(pattern.data()));
    const fs::path directory = pattern;
    fs::create_directories(directory / "second");
    const auto path = (directory / "engine.log").string();
    const auto fill = [&](const std::string& file, size_t bytes, char c) {
        std::ofstream(file, std::ios::trunc) << std::string(bytes, c);
    };
    const auto read = [](const std::string& file) {
        std::ifstream in(file);
        char c = 0;
        in.get(c);
        return c;
    };

    // At or below the cap nothing moves.
    fill(path, 100, 'a');
    assert(!rotateEngineLog(path, 100, 3) && fs::exists(path));
    // Above the cap: engine.log -> .1, new generation starts empty (caller reopens).
    fill(path, 101, 'a');
    assert(rotateEngineLog(path, 100, 3));
    assert(!fs::exists(path) && read(path + ".1") == 'a');
    // Next rotations shift generations; at most 3 files exist in total.
    fill(path, 101, 'b');
    assert(rotateEngineLog(path, 100, 3));
    assert(read(path + ".1") == 'b' && read(path + ".2") == 'a');
    fill(path, 101, 'c');
    assert(rotateEngineLog(path, 100, 3));
    assert(read(path + ".1") == 'c' && read(path + ".2") == 'b');
    assert(!fs::exists(path + ".3")); // the oldest generation was deleted
    // A log growing for "days" never exceeds cap x files.
    for (int i = 0; i < 50; ++i) {
        fill(path, 150, 'z');
        rotateEngineLog(path, 100, 3);
    }
    int files = 0;
    for (const auto& item : fs::directory_iterator(directory)) {
        (void)item;
        ++files;
    }
    assert(files <= 3);
    assert(!rotateEngineLog((directory / "missing.log").string(), 100, 3));

    // Status throttle: unchanged state is one line per heartbeat, a change logs at once.
    StatusLogThrottle throttle(60000);
    assert(throttle.due("configured", 0));
    int lines = 0;
    for (uint64_t second = 1; second <= 3600; ++second)
        lines += throttle.due("configured", second * 1000);
    assert(lines == 60); // one heartbeat per minute for an hour, not 3600 lines
    assert(throttle.due("waitingForDriver", 3601000));
    assert(!throttle.due("waitingForDriver", 3602000));
    assert(throttle.due("configured", 3603000));

    rotationThreadSurvivesItsCreator(directory.string());
    failedReopenNeverLeavesThePathMissing((directory / "second").string());
    fs::remove_all(directory);
    return 0;
}
