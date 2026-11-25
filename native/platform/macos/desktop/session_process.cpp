#include "session_host.hpp"

#include <array>
#include <chrono>
#include <cerrno>
#include <fcntl.h>
#include <dlfcn.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdexcept>
#include <sys/wait.h>
#include <unistd.h>
#include <thread>

extern char** environ;
namespace loopz::macos {
SessionCommandResult
sessionCommand(const std::vector<std::string>& arguments, std::chrono::milliseconds timeout,
               const std::atomic<bool>* running, SessionCommandOutput outputMode,
               size_t maximumOutputBytes, SessionCommandResponsibility responsibility,
               SessionCommandBudget budget, const std::function<bool()>& ready) {
    if (arguments.empty() || arguments[0].empty())
        throw std::invalid_argument("Missing session command");
    if (!maximumOutputBytes || maximumOutputBytes > 32 * 1024 * 1024)
        throw std::invalid_argument("Invalid session response limit.");
    const auto maximum = budget == SessionCommandBudget::AudioInitialization
                             ? std::chrono::seconds(660)
                             : std::chrono::seconds(70);
    if (timeout <= std::chrono::milliseconds::zero() || timeout > maximum)
        throw std::invalid_argument("The command timeout exceeds its native operation budget.");
    if (running && !running->load())
        throw SessionCommandError(SessionCommandFailure::Cancelled, "The request was canceled.");
    struct ParentPipe {
        int input{-1}, output{-1};
        ~ParentPipe() {
            if (input >= 0)
                close(input);
            if (output >= 0)
                close(output);
        }
    } parentPipe;
    if (budget == SessionCommandBudget::AudioInitialization) {
        int pair[2];
        if (pipe(pair))
            throw std::runtime_error("The validation parent pipe could not be created.");
        parentPipe.input = fcntl(pair[0], F_DUPFD_CLOEXEC, 3);
        parentPipe.output = fcntl(pair[1], F_DUPFD_CLOEXEC, 3);
        close(pair[0]);
        close(pair[1]);
        if (parentPipe.input < 0 || parentPipe.output < 0)
            throw std::runtime_error("The validation parent pipe could not be protected.");
    }
    int pipes[2];
    if (pipe(pipes))
        throw std::runtime_error("The engine launcher could not create a response pipe.");
    // A background process may have closed standard descriptors. Keep both
    // pipe ends above stderr before installing child dup/close actions.
    const int input = fcntl(pipes[0], F_DUPFD_CLOEXEC, 3);
    const int output = fcntl(pipes[1], F_DUPFD_CLOEXEC, 3);
    close(pipes[0]);
    close(pipes[1]);
    if (input < 0 || output < 0 || fcntl(input, F_SETFL, O_NONBLOCK)) {
        if (input >= 0)
            close(input);
        if (output >= 0)
            close(output);
        throw std::runtime_error("The engine launcher could not configure its response pipe.");
    }
    pipes[0] = input;
    pipes[1] = output;
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) {
        close(pipes[0]);
        close(pipes[1]);
        throw std::runtime_error("The engine launcher could not prepare its child process.");
    }
    if ((parentPipe.input >= 0
             ? posix_spawn_file_actions_adddup2(&actions, parentPipe.input, STDIN_FILENO)
             : posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY,
                                                0)) ||
        (parentPipe.input >= 0 &&
         (posix_spawn_file_actions_addclose(&actions, parentPipe.input) ||
          posix_spawn_file_actions_addclose(&actions, parentPipe.output))) ||
        posix_spawn_file_actions_adddup2(&actions, pipes[1], STDOUT_FILENO) ||
        (outputMode == SessionCommandOutput::Combined
             ? posix_spawn_file_actions_adddup2(&actions, pipes[1], STDERR_FILENO)
             : posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY,
                                                0)) ||
        posix_spawn_file_actions_addclose(&actions, pipes[0]) ||
        posix_spawn_file_actions_addclose(&actions, pipes[1])) {
        posix_spawn_file_actions_destroy(&actions);
        close(pipes[0]);
        close(pipes[1]);
        throw std::runtime_error("The engine launcher could not prepare its child descriptors.");
    }
    std::vector<char*> argv;
    for (const auto& item : arguments)
        argv.push_back(const_cast<char*>(item.c_str()));
    argv.push_back(nullptr);
    posix_spawnattr_t attributes;
    int prepared = posix_spawnattr_init(&attributes);
    const bool initialized = !prepared;
    if (!prepared)
        prepared = posix_spawnattr_setpgroup(&attributes, 0);
    if (!prepared)
        prepared = posix_spawnattr_setflags(&attributes,
                                            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
    if (!prepared && responsibility == SessionCommandResponsibility::Disclaim) {
        // Private Darwin SPI, resolved at runtime. Never silently fall back to
        // inherited editor/helper responsibility for an explicit consent request.
        using Disclaim = int (*)(posix_spawnattr_t*, bool);
        const auto disclaim = reinterpret_cast<Disclaim>(
            dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim"));
        prepared = disclaim ? disclaim(&attributes, true) : ENOTSUP;
    }
    pid_t child = 0;
    const auto launched = prepared ? prepared
                                   : posix_spawn(&child, arguments[0].c_str(), &actions,
                                                 &attributes, argv.data(), environ);
    if (initialized)
        posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    close(pipes[1]);
    if (parentPipe.input >= 0) {
        close(parentPipe.input);
        parentPipe.input = -1;
    }
    if (launched) {
        close(pipes[0]);
        throw SessionCommandError(
            SessionCommandFailure::LaunchFailed,
            "The engine launcher could not start its command with the requested responsibility.");
    }
    SessionCommandResult result{-1, {}};
    if (responsibility == SessionCommandResponsibility::Disclaim)
        result.launchMechanism = "posix-spawn-disclaimed";
    auto deadline = std::chrono::steady_clock::now() + (ready ? std::chrono::seconds(5) : timeout);
    bool awaitingReady = static_cast<bool>(ready);
    int status = 0;
    bool finished = false, invalid = false, lostChild = false;
    std::array<char, 4096> buffer{};
    while (!finished && !invalid && (!running || running->load()) &&
           std::chrono::steady_clock::now() < deadline) {
        if (awaitingReady && ready()) {
            awaitingReady = false;
            deadline = std::chrono::steady_clock::now() + timeout;
        }
        while (true) {
            const auto count = read(pipes[0], buffer.data(), buffer.size());
            if (count <= 0)
                break;
            if (result.output.size() + static_cast<size_t>(count) > maximumOutputBytes) {
                invalid = true;
                break;
            }
            result.output.append(buffer.data(), static_cast<size_t>(count));
        }
        const auto waited = waitpid(child, &status, WNOHANG);
        finished = waited == child;
        if (waited < 0 && errno != EINTR) {
            invalid = true;
            lostChild = true;
        }
        if (!finished && !invalid) {
            pollfd descriptor{pipes[0], POLLIN, 0};
            poll(&descriptor, 1, 10);
        }
    }
    if (!finished && !lostChild) {
        // This unreaped child belongs to this invocation; no PID lookup or
        // process-name signal is used. Keep the bound even for a hung tool.
        kill(-child, SIGKILL); // Own process group includes asuser/sudo grandchildren.
        const auto reapDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        bool reaped = false;
        while (std::chrono::steady_clock::now() < reapDeadline) {
            const auto waited = waitpid(child, &status, WNOHANG);
            if (waited == child || (waited < 0 && errno == ECHILD)) {
                reaped = true;
                break;
            }
            usleep(5000);
        }
        if (!reaped) {
            try {
                std::thread([child] {
                    int result;
                    while (waitpid(child, &result, 0) < 0 && errno == EINTR) {
                    }
                }).detach();
            } catch (...) {
                // Allocation/thread failure must retain the timeout mapping and
                // descriptor cleanup. Only this owned child gets a bounded fallback.
                const auto fallback =
                    std::chrono::steady_clock::now() + std::chrono::milliseconds(100);
                while (std::chrono::steady_clock::now() < fallback) {
                    const auto waited = waitpid(child, &status, WNOHANG);
                    if (waited == child || (waited < 0 && errno == ECHILD))
                        break;
                    usleep(5000);
                }
            }
        }
    } else {
        while (true) {
            const auto count = read(pipes[0], buffer.data(), buffer.size());
            if (count <= 0)
                break;
            if (result.output.size() + static_cast<size_t>(count) > maximumOutputBytes) {
                invalid = true;
                break;
            }
            result.output.append(buffer.data(), static_cast<size_t>(count));
        }
    }
    close(pipes[0]);
    if (running && !running->load())
        throw SessionCommandError(SessionCommandFailure::Cancelled, "The request was canceled.",
                                  true);
    if (!finished || invalid)
        throw SessionCommandError(
            invalid ? SessionCommandFailure::InvalidResponse : SessionCommandFailure::TimedOut,
            "The engine launcher response timed out or exceeded its limit.", true);
    if (WIFEXITED(status))
        result.exitCode = WEXITSTATUS(status);
    return result;
}
} // namespace loopz::macos
