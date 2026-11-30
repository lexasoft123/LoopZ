#include "../../native/platform/macos/desktop/session.hpp"
#include "../../native/platform/macos/desktop/session_host.hpp"
#include "../../native/platform/macos/engine/audio_client_timing.hpp"
#include <cassert>
#include <cstdio>
#include <stdexcept>
#include <sys/wait.h>
#include <unistd.h>
#include <fstream>
#include <filesystem>
#include <csignal>
#include <libproc.h>
#include <sys/proc_info.h>
#include <sys/proc.h>
#include <thread>
#include <fcntl.h>

using namespace loopz::macos;
void parentDeath(const char* executable) {
    char path[] = "/tmp/loopz-parent-death-XXXXXX";
    const auto fd = mkstemp(path);
    assert(fd >= 0);
    close(fd);
    const auto launcher = fork();
    assert(launcher >= 0);
    if (!launcher) {
        sessionCommand({std::filesystem::absolute(executable).string(), "--watched-child", path},
                       std::chrono::seconds(10), nullptr, SessionCommandOutput::Combined, 65536,
                       SessionCommandResponsibility::Inherit,
                       SessionCommandBudget::AudioInitialization);
        _exit(0);
    }
    pid_t watched = 0;
    for (int i = 0; i < 500 && watched <= 1; ++i) {
        std::ifstream(path) >> watched;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    kill(launcher, SIGKILL);
    int status = 0;
    assert(waitpid(launcher, &status, 0) == launcher);
    unlink(path);
    assert(watched > 1);
    bool exited = false;
    for (int i = 0; i < 200; ++i) {
        proc_bsdinfo info{};
        if (proc_pidinfo(watched, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
            info.pbi_status == SZOMB) {
            exited = true;
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    if (!exited)
        kill(watched, SIGKILL);
    assert(exited);
}
class Host final : public SessionHost {
  public:
    SessionJob job{SessionJob::Missing};
    unsigned validations{0}, launches{0};
    bool rejected{false}, accepted{true};
    SessionJob inspect() override {
        return job;
    }
    void validateEngine() override {
        ++validations;
        if (rejected)
            throw std::runtime_error("Update required");
    }
    void launch() override {
        ++launches;
        if (accepted)
            job = SessionJob::Managed;
    }
};
void grandchildTimeout(const char* executable) {
    char path[] = "/tmp/loopz-grandchild-XXXXXX";
    const auto fd = mkstemp(path);
    assert(fd >= 0);
    close(fd);
    try {
        sessionCommand({std::filesystem::absolute(executable).string(), "--grandchild", path},
                       std::chrono::milliseconds(100), nullptr, SessionCommandOutput::Combined,
                       65536, SessionCommandResponsibility::Inherit, SessionCommandBudget::Ordinary,
                       [&] {
                           pid_t parent = 0, child = 0;
                           std::ifstream(path) >> parent >> child;
                           return parent > 1 && child > 1;
                       });
        assert(false);
    } catch (const SessionCommandError& error) {
        assert(error.failure == SessionCommandFailure::TimedOut);
    }
    pid_t parent = 0, child = 0;
    std::ifstream(path) >> parent >> child;
    unlink(path);
    assert(parent > 1 && child > 1);
    bool dead = false;
    for (int attempt = 0; attempt < 100; ++attempt) {
        proc_bsdinfo info{};
        if (proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
            info.pbi_status == SZOMB) {
            dead = true;
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    // Clean up a private mutant's survivor before failing the assertion.
    if (!dead)
        kill(child, SIGKILL);
    assert(dead);
    int status;
    assert(waitpid(parent, &status, WNOHANG) == -1 && errno == ECHILD);
}
int main(int argc, char** argv) {
    if (argc == 3 && std::string_view(argv[1]) == "--descriptor-closed")
        return fcntl(std::stoi(argv[2]), F_GETFD) == -1 && errno == EBADF ? 0 : 1;
    if (argc == 3 && std::string_view(argv[1]) == "--watched-child") {
        AudioClientParentWatch watch(true);
        std::ofstream(argv[2]) << getpid() << std::endl;
        while (true)
            pause();
    }
    if (argc == 3 && std::string_view(argv[1]) == "--grandchild") {
        const auto child = fork();
        assert(child >= 0);
        if (!child) {
            while (true)
                pause();
        }
        std::ofstream(argv[2]) << getpid() << ' ' << child << std::endl;
        while (true)
            pause();
    }
    parentDeath(argv[0]);
    if (argc == 2 && std::string_view(argv[1]) == "--parent-watch-only")
        return 0;
    grandchildTimeout(argv[0]);
    if (argc == 2 && std::string_view(argv[1]) == "--grandchild-only")
        return 0;
    auto host = std::make_unique<Host>();
    // Even a raw non-CLOEXEC descriptor from another thread's pipe window
    // must not survive either helper spawn family.
    int leaked[2];
    assert(!pipe(leaked));
    const auto inherited = sessionCommand({std::filesystem::absolute(argv[0]).string(),
                                           "--descriptor-closed", std::to_string(leaked[1])});
    assert(inherited.exitCode == 0);
    close(leaked[0]);
    close(leaked[1]);
    auto* raw = host.get();
    SessionSupervisor supervisor(std::move(host));
    supervisor.poll(0, false);
    assert(!supervisor.status().managed && !raw->launches);
    supervisor.retry();
    raw->rejected = true;
    supervisor.poll(1);
    assert(!supervisor.status().managed && !raw->launches && raw->validations == 1);
    raw->rejected = false;
    supervisor.poll(100);
    assert(!raw->launches);
    supervisor.poll(5001);
    assert(supervisor.status().managed && raw->launches == 1);
    supervisor.poll(10001);
    assert(raw->launches == 1);
    raw->job = SessionJob::Foreign;
    supervisor.poll(15001);
    assert(!supervisor.status().managed && raw->launches == 1);
    raw->job = SessionJob::KnownOld;
    supervisor.poll(20001);
    assert(!supervisor.status().managed && raw->launches == 1);
    assert(supervisor.status().detail.find("Repair audio") != std::string::npos);
    raw->job = SessionJob::Missing;
    raw->accepted = false;
    supervisor.retry();
    supervisor.poll(15002);
    assert(!supervisor.status().managed && raw->launches == 2);
    raw->accepted = true;
    supervisor.poll(20002);
    assert(supervisor.status().managed && raw->launches == 3);
    const auto output = sessionCommand({"/usr/bin/printf", "session-command"});
    assert(output.exitCode == 0 && output.output == "session-command");
    assert(sessionCommand({"/usr/bin/false"}).exitCode == 1);
    bool invalidBudget = false;
    try {
        sessionCommand({"/usr/bin/printf", "not launched"}, std::chrono::seconds(71));
    } catch (const std::invalid_argument&) {
        invalidBudget = true;
    }
    assert(invalidBudget);
    assert(sessionCommand({"/usr/bin/printf", "initialization-budget"}, std::chrono::seconds(71),
                          nullptr, SessionCommandOutput::Combined, 65536,
                          SessionCommandResponsibility::Inherit,
                          SessionCommandBudget::AudioInitialization)
               .output == "initialization-budget");
    invalidBudget = false;
    try {
        sessionCommand({"/usr/bin/printf", "not launched"}, std::chrono::seconds(661), nullptr,
                       SessionCommandOutput::Combined, 65536, SessionCommandResponsibility::Inherit,
                       SessionCommandBudget::AudioInitialization);
    } catch (const std::invalid_argument&) {
        invalidBudget = true;
    }
    assert(invalidBudget);
    const auto child = fork();
    assert(child >= 0);
    if (!child) {
        close(0);
        close(1);
        close(2);
        const auto quiet = sessionCommand({"/usr/bin/printf", "closed-stdio"});
        _exit(quiet.exitCode == 0 && quiet.output == "closed-stdio" ? 0 : 1);
    }
    int childStatus = 0;
    assert(waitpid(child, &childStatus, 0) == child && WIFEXITED(childStatus) &&
           WEXITSTATUS(childStatus) == 0);
    bool bounded = false;
    try {
        sessionCommand({"/usr/bin/yes"});
    } catch (const std::runtime_error&) {
        bounded = true;
    }
    assert(bounded);
    bounded = false;
    try {
        sessionCommand({"/bin/sleep", "6"});
    } catch (const std::runtime_error&) {
        bounded = true;
    }
    assert(bounded);
    std::puts("Session policy preserves foreign jobs, validates before launch, retries failures "
              "and bounds child processes");
}
