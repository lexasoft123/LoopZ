#include "../../native/platform/macos/desktop/catalog_channel.hpp"
#include "../../native/platform/macos/engine/audio_client_timing.hpp"
#include <cassert>
#include <chrono>
#include <csignal>
#include <functional>
#include <iostream>
#include <string>
#include <thread>
#include <unistd.h>
#include <fstream>
#include <fcntl.h>

using namespace std::chrono_literals;
using loopz::macos::CatalogChannel;
void rejects(const std::function<void()>& operation) {
    bool rejected = false;
    try {
        operation();
    } catch (const std::exception&) {
        rejected = true;
    }
    assert(rejected);
}
int fixture(std::string mode, const char* spawnLog = nullptr) {
    if (mode.starts_with("warm-")) {
        if (spawnLog) {
            std::ofstream log(spawnLog, std::ios::app);
            log << getpid() << '\n';
        }
        if (mode == "warm-never") {
            std::this_thread::sleep_for(60s);
            return 0;
        }
        if (mode == "warm-slow")
            std::this_thread::sleep_for(200ms);
        std::cout << "ready 200\n" << std::flush;
    }
    if (mode == "exit")
        return 0;
    std::string request;
    size_t count = 0;
    while (std::getline(std::cin, request)) {
        if (mode == "hang") {
            std::this_thread::sleep_for(60s);
            return 0;
        }
        if (mode == "partial") {
            std::cout << "incomplete" << std::flush;
            return 0;
        }
        if (mode == "extra") {
            assert(write(STDOUT_FILENO, "one\ntwo\n", 8) == 8);
            return 0;
        }
        if (mode == "large") {
            const std::string block(4096, 'x');
            for (size_t i = 0; i < 8193; ++i)
                if (write(STDOUT_FILENO, block.data(), block.size()) <= 0)
                    return 0;
            continue;
        }
        if (mode == "slow")
            std::this_thread::sleep_for(100ms);
        if (mode == "warm-snapshot")
            std::this_thread::sleep_for(150ms);
        std::cerr << "fixture stderr is separate\n";
        std::cout << getpid() << ':' << ++count << ':' << request << '\n' << std::flush;
    }
    return 0;
}
void readinessRegressions(const char* executable) {
    char path[] = "/tmp/loopz-catalog-init-XXXXXX";
    const auto fd = mkstemp(path);
    assert(fd >= 0);
    close(fd);
    const auto spawns = [&] {
        std::ifstream stream(path);
        size_t count = 0;
        std::string line;
        while (std::getline(stream, line))
            ++count;
        return count;
    };
    {
        CatalogChannel slow({executable, "--fixture", "warm-slow", path}, 20ms);
        int ticks = 0;
        try {
            slow.awaitReady(
                1s,
                [&](auto) {
                    ++ticks;
                },
                20ms);
        } catch (...) {
            assert(spawns() == 1);
            throw;
        }
        assert(ticks >= 2 && spawns() == 1);
        const auto first = slow.exchange("snapshot\n");
        assert(first.ends_with(":1:snapshot"));
        assert(slow.exchange("again\n").ends_with(":2:again"));
    }
    {
        CatalogChannel pending({executable, "--fixture", "warm-snapshot", path}, 20ms);
        pending.awaitReady(1s);
        rejects([&] {
            pending.exchange("snapshot\n");
        });
        assert(pending.exchange("snapshot\n", 1s).ends_with(":1:snapshot"));
        assert(spawns() == 2); // The timed-out snapshot retained its initializing client.
    }
    {
        CatalogChannel never({executable, "--fixture", "warm-never", path}, 20ms);
        const auto start = std::chrono::steady_clock::now();
        rejects([&] {
            never.awaitReady(100ms, {}, 20ms);
        });
        assert(std::chrono::steady_clock::now() - start >= 100ms);
        assert(std::chrono::steady_clock::now() - start < 1s);
        never.cancel();
        assert(spawns() == 3);
    }
    unlink(path);
    loopz::macos::AudioClientValidationWindow window(0, 25, 600);
    assert(!window.initialized() && !window.expired(100));
    window.coreAudioReady(100); // HAL init took four validation windows.
    assert(window.initialized() && !window.expired(124));
    assert(window.expired(125));
    loopz::macos::AudioClientValidationWindow ceiling(0, 25, 600);
    assert(ceiling.expired(625));
    std::puts("One initializing child, pending snapshot reuse, readiness deadline and post-ready "
              "validation clock passed");
}
int main(int argc, char** argv) {
    if (argc == 3 && std::string(argv[1]) == "--descriptor-closed") {
        std::cout << "ready 0\n" << std::flush;
        std::string request;
        std::getline(std::cin, request);
        std::cout << (fcntl(std::stoi(argv[2]), F_GETFD) == -1 && errno == EBADF ? "closed\n"
                                                                                 : "leaked\n")
                  << std::flush;
        return 0;
    }
    if (argc >= 3 && std::string(argv[1]) == "--fixture")
        return fixture(argv[2], argc == 4 ? argv[3] : nullptr);
    if (argc == 2 && std::string(argv[1]) == "--readiness-only") {
        readinessRegressions(argv[0]);
        return 0;
    }
    assert(argc == 1);
    int descriptors[2];
    assert(!pipe(descriptors));
    {
        CatalogChannel noInheritance(
            {argv[0], "--descriptor-closed", std::to_string(descriptors[1])});
        noInheritance.awaitReady(1s);
        assert(noInheritance.exchange("check\n") == "closed");
    }
    close(descriptors[0]);
    close(descriptors[1]);
    readinessRegressions(argv[0]);
    const auto launch = [&](const std::string& mode) {
        return std::vector<std::string>{argv[0], "--fixture", mode};
    };
    CatalogChannel healthy(launch("echo"), 2s);
    const auto first = healthy.exchange("first\n");
    const auto pid = first.substr(0, first.find(':'));
    assert(first == pid + ":1:first");
    assert(healthy.exchange("second\n") == pid + ":2:second");
    assert(healthy.exchange("readiness\n", 30s) == pid + ":3:readiness");
    assert(healthy.exchange("normal\n", 20s) == pid + ":4:normal");
    for (const auto timeout : {0ms, -1ms, 30001ms})
        rejects([&] {
            healthy.exchange("invalid timeout\n", timeout);
        });
    assert(healthy.exchange("after rejection\n") == pid + ":5:after rejection");
    {
        CatalogChannel slow(launch("slow"), 20ms);
        assert(slow.exchange("longer deadline\n", 1s).ends_with(":1:longer deadline"));
        const auto begun = std::chrono::steady_clock::now();
        rejects([&] {
            slow.exchange("shorter deadline\n", 20ms);
        });
        assert(std::chrono::steady_clock::now() - begun < 1s);
    }
    rejects([&] {
        healthy.exchange("missing newline");
    });
    rejects([&] {
        healthy.exchange("two\nrequests\n");
    });
    rejects([&] {
        healthy.exchange(std::string(65536, 'x') + "\n");
    });
    for (const auto* mode : {"exit", "partial", "extra", "hang", "large"}) {
        const auto begun = std::chrono::steady_clock::now();
        {
            CatalogChannel broken(launch(mode), mode == std::string("large") ? 5s : 250ms);
            rejects([&] {
                broken.exchange("request\n");
            });
            rejects([&] {
                broken.exchange("another\n");
            });
        }
        assert(std::chrono::steady_clock::now() - begun < 7s);
        // A failed channel must never terminate another child owned by its caller.
        assert(healthy.exchange("still alive\n").starts_with(pid + ":"));
    }
    std::puts("Persistent catalog framing, reuse, EOF, failure bounds and child isolation passed");
}
