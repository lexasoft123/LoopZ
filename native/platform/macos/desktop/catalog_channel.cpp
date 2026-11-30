#include "catalog_channel.hpp"
#include <array>
#include <algorithm>
#include <cstdint>
#include <cerrno>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdexcept>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <charconv>
#include <utility>

extern char** environ;
namespace loopz::macos {
namespace {
using Clock = std::chrono::steady_clock;
struct Pipe {
    std::array<int, 2> ends{-1, -1};
    Pipe() {
        int raw[2];
        if (pipe(raw))
            throw std::runtime_error("The catalog channel could not create its pipes.");
        for (size_t i = 0; i < ends.size(); ++i)
            ends[i] = fcntl(raw[i], F_DUPFD_CLOEXEC, 3);
        close(raw[0]);
        close(raw[1]);
        if (ends[0] < 0 || ends[1] < 0) {
            for (auto fd : ends)
                if (fd >= 0)
                    close(fd);
            throw std::runtime_error("The catalog channel could not protect its descriptors.");
        }
    }
    ~Pipe() {
        for (auto fd : ends)
            if (fd >= 0)
                close(fd);
    }
};
void ready(int fd, short events, Clock::time_point deadline) {
    while (Clock::now() < deadline) {
        pollfd item{fd, events, 0};
        const auto remaining =
            std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count();
        const auto result = poll(&item, 1, static_cast<int>(std::max<int64_t>(1, remaining)));
        if (result > 0 && (item.revents & (events | POLLHUP)))
            return;
        if (result < 0 && errno == EINTR)
            continue;
        if (result != 0)
            throw std::runtime_error("The catalog channel closed unexpectedly.");
    }
    throw CatalogChannelTimeout();
}
} // namespace
CatalogChannel::CatalogChannel(const std::vector<std::string>& arguments,
                               std::chrono::milliseconds timeout)
    : timeout_(timeout), arguments_(arguments) {
    if (arguments.empty() || arguments.front().empty() ||
        timeout <= std::chrono::milliseconds::zero() || timeout > std::chrono::seconds(30))
        throw std::invalid_argument("Invalid catalog channel launch.");
    Pipe request, response;
    if (fcntl(request.ends[1], F_SETFL, O_NONBLOCK) ||
        fcntl(response.ends[0], F_SETFL, O_NONBLOCK) || fcntl(request.ends[1], F_SETNOSIGPIPE, 1))
        throw std::runtime_error("The catalog channel could not configure its pipes.");
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions))
        throw std::runtime_error("The catalog checker could not prepare its launch.");
    struct Actions {
        posix_spawn_file_actions_t* value;
        ~Actions() {
            posix_spawn_file_actions_destroy(value);
        }
    } cleanup{&actions};
    bool invalid =
        posix_spawn_file_actions_adddup2(&actions, request.ends[0], STDIN_FILENO) ||
        posix_spawn_file_actions_adddup2(&actions, response.ends[1], STDOUT_FILENO) ||
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    for (auto fd : {request.ends[0], request.ends[1], response.ends[0], response.ends[1]})
        invalid = posix_spawn_file_actions_addclose(&actions, fd) || invalid;
    if (invalid)
        throw std::runtime_error("The catalog checker descriptors could not be prepared.");
    std::vector<char*> argv;
    for (const auto& value : arguments)
        argv.push_back(const_cast<char*>(value.c_str()));
    argv.push_back(nullptr);
    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes))
        throw std::runtime_error("The catalog checker launch attributes could not be created.");
    const auto flags = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    const auto launched = flags ? flags
                                : posix_spawn(&child_, arguments.front().c_str(), &actions,
                                              &attributes, argv.data(), environ);
    posix_spawnattr_destroy(&attributes);
    if (launched) {
        child_ = -1;
        throw std::runtime_error("The catalog checker could not be started.");
    }
    input_ = request.ends[1];
    request.ends[1] = -1;
    output_ = response.ends[0];
    response.ends[0] = -1;
}
CatalogChannel::~CatalogChannel() {
    stop();
}
void CatalogChannel::stop() noexcept {
    if (input_ >= 0)
        close(input_);
    if (output_ >= 0)
        close(output_);
    input_ = output_ = -1;
    if (child_ < 0)
        return;
    int status = 0;
    const auto deadline = Clock::now() + std::chrono::seconds(failed_ ? 0 : 2);
    do {
        const auto result = waitpid(child_, &status, WNOHANG);
        if (result == child_ || (result < 0 && errno == ECHILD)) {
            child_ = -1;
            return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    } while (Clock::now() < deadline);
    // This unreaped child is still owned by this channel, so its PID cannot
    // have been recycled. Never discover or signal another process by name.
    kill(child_, SIGKILL);
    const auto killedDeadline = Clock::now() + std::chrono::seconds(2);
    while (Clock::now() < killedDeadline) {
        const auto result = waitpid(child_, &status, WNOHANG);
        if (result == child_ || (result < 0 && errno == ECHILD)) {
            child_ = -1;
            return;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    // A kernel-blocked child must not stall transaction recovery. Its private
    // pipes are closed and SIGKILL is pending. Reap only this unreaped PID.
    const auto pending = child_;
    child_ = -1;
    try {
        std::thread([pending] {
            int result;
            while (waitpid(pending, &result, 0) < 0 && errno == EINTR) {
            }
        }).detach();
    } catch (...) {
        // The short-lived maintenance service will reparent it on exit.
    }
}
std::string CatalogChannel::exchange(std::string_view request) {
    return exchange(request, timeout_);
}
std::string CatalogChannel::exchange(std::string_view request, std::chrono::milliseconds timeout) {
    if (timeout <= std::chrono::milliseconds::zero() || timeout > std::chrono::seconds(30))
        throw std::invalid_argument("Invalid catalog timeout.");
    if (failed_ || input_ < 0 || request.empty() || request.size() > 65536 ||
        request.back() != '\n' || request.find('\n') != request.size() - 1)
        throw std::invalid_argument("Invalid catalog request.");
    if (!pending_.empty() && pending_ != request)
        throw std::invalid_argument("A catalog request is still in flight.");
    if (pending_.empty()) {
        pending_ = request;
        sent_ = 0;
        response_.clear();
    }
    const auto deadline = Clock::now() + timeout;
    try {
        while (sent_ < pending_.size()) {
            ready(input_, POLLOUT, deadline);
            const auto count = write(input_, pending_.data() + sent_, pending_.size() - sent_);
            if (count > 0)
                sent_ += static_cast<size_t>(count);
            else if (count < 0 && (errno == EAGAIN || errno == EINTR))
                continue;
            else
                throw std::runtime_error("The catalog checker stopped accepting requests.");
        }
        std::array<char, 4096> bytes{};
        while (true) {
            ready(output_, POLLIN, deadline);
            const auto count = read(output_, bytes.data(), bytes.size());
            if (count < 0 && (errno == EAGAIN || errno == EINTR))
                continue;
            if (count <= 0)
                throw std::runtime_error("The catalog checker closed without a response.");
            if (response_.size() + static_cast<size_t>(count) > 32 * 1024 * 1024)
                throw std::runtime_error("The catalog response exceeded its limit.");
            response_.append(bytes.data(), static_cast<size_t>(count));
            const auto end = response_.find('\n');
            if (end == std::string::npos)
                continue;
            if (end != response_.size() - 1)
                throw std::runtime_error("The catalog checker sent an unexpected extra response.");
            response_.pop_back();
            pending_.clear();
            return std::exchange(response_, {});
        }
    } catch (const CatalogChannelTimeout&) {
        // The request and partial reply still belong to this one child. Resume
        // the same exchange; never pay HAL initialization again on a timer tick.
        throw;
    } catch (...) {
        failed_ = true;
        stop();
        throw;
    }
}
std::chrono::milliseconds
CatalogChannel::awaitReady(std::chrono::milliseconds budget,
                           const std::function<void(std::chrono::milliseconds)>& progress,
                           std::chrono::milliseconds interval) {
    using namespace std::chrono_literals;
    if (budget <= 0ms || budget > 10min || interval <= 0ms || interval > 15s)
        throw std::invalid_argument("Invalid catalog readiness budget.");
    if (ready_)
        return readyElapsed_;
    if (failed_ || output_ < 0 || !pending_.empty())
        throw std::runtime_error("The catalog channel cannot await readiness.");
    const auto start = Clock::now();
    const auto deadline = start + budget;
    bool firstTick = true;
    while (Clock::now() < deadline) {
        if (progress)
            progress(std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - start));
        const auto tick =
            std::min(deadline,
                     Clock::now() + (firstTick ? std::min(interval, std::chrono::milliseconds(3000))
                                               : interval));
        firstTick = false;
        try {
            while (true) {
                ready(output_, POLLIN, tick);
                char byte;
                const auto count = read(output_, &byte, 1);
                if (count < 0 && (errno == EAGAIN || errno == EINTR))
                    continue;
                if (count != 1)
                    throw std::runtime_error("The catalog checker closed before readiness.");
                if (byte == '\n') {
                    constexpr std::string_view prefix = "ready ";
                    uint64_t elapsed = 0;
                    const auto parsed =
                        readiness_.starts_with(prefix)
                            ? std::from_chars(readiness_.data() + prefix.size(),
                                              readiness_.data() + readiness_.size(), elapsed)
                            : std::from_chars(readiness_.data(), readiness_.data(), elapsed);
                    if (!readiness_.starts_with(prefix) || parsed.ec != std::errc{} ||
                        parsed.ptr != readiness_.data() + readiness_.size())
                        throw std::runtime_error("The catalog readiness response is invalid.");
                    ready_ = true;
                    readyElapsed_ = std::chrono::milliseconds(std::min<uint64_t>(elapsed, 600000));
                    return readyElapsed_;
                }
                if (readiness_.size() >= 64)
                    throw std::runtime_error("The catalog readiness response is too large.");
                readiness_ += byte;
            }
        } catch (const CatalogChannelTimeout&) {
            // A progress tick does not cancel or replace the initializing child.
        } catch (...) {
            failed_ = true;
            stop();
            throw;
        }
    }
    throw CatalogChannelTimeout();
}
} // namespace loopz::macos
