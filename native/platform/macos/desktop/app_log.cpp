#include "app_log.hpp"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <map>
#include <mutex>
#include <regex>
#include <system_error>
#include <thread>
#include <utility>
#include <cerrno>

#include <dirent.h>
#include <fcntl.h>
#include <pwd.h>
#include <sys/stat.h>
#include <unistd.h>

namespace loopz {
namespace {
namespace fs = std::filesystem;

constexpr size_t kMaximumMessage = 4096;
constexpr size_t kMaximumQueuedLines = 20000;
constexpr size_t kTailChunk = 256 * 1024;

int64_t systemNowMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
}

std::string isoTime(int64_t ms) {
    const std::time_t seconds = static_cast<std::time_t>(ms / 1000);
    std::tm parts{};
    gmtime_r(&seconds, &parts);
    char text[40];
    std::snprintf(text, sizeof(text), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", parts.tm_year + 1900,
                  parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec,
                  static_cast<int>(((ms % 1000) + 1000) % 1000));
    return text;
}

std::string fileStamp(int64_t ms) {
    const std::time_t seconds = static_cast<std::time_t>(ms / 1000);
    std::tm parts{};
    gmtime_r(&seconds, &parts);
    char text[40];
    std::snprintf(text, sizeof(text), "%04d-%02d-%02dT%02d-%02d-%02dZ", parts.tm_year + 1900,
                  parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec);
    return text;
}

bool parseIso(std::string_view text, int64_t& ms) {
    int y, mo, d, h, mi, s, milli = 0;
    const std::string copy(text);
    if (std::sscanf(copy.c_str(), "%4d-%2d-%2dT%2d:%2d:%2d.%3dZ", &y, &mo, &d, &h, &mi, &s,
                    &milli) != 7)
        return false;
    std::tm parts{};
    parts.tm_year = y - 1900;
    parts.tm_mon = mo - 1;
    parts.tm_mday = d;
    parts.tm_hour = h;
    parts.tm_min = mi;
    parts.tm_sec = s;
    ms = static_cast<int64_t>(timegm(&parts)) * 1000 + milli;
    return true;
}

bool parseFileStamp(std::string_view name, int64_t& ms) {
    int y, mo, d, h, mi, s;
    const std::string copy(name);
    if (std::sscanf(copy.c_str(), "app-%4d-%2d-%2dT%2d-%2d-%2dZ", &y, &mo, &d, &h, &mi, &s) != 6)
        return false;
    std::tm parts{};
    parts.tm_year = y - 1900;
    parts.tm_mon = mo - 1;
    parts.tm_mday = d;
    parts.tm_hour = h;
    parts.tm_min = mi;
    parts.tm_sec = s;
    ms = static_cast<int64_t>(timegm(&parts)) * 1000;
    return true;
}

std::string cleanSource(std::string_view source) {
    std::string out;
    for (const char c : source.substr(0, 40))
        out.push_back((std::isalnum(static_cast<unsigned char>(c)) || c == '.' || c == '_' ||
                       c == '-' || c == '/')
                          ? c
                          : '-');
    return out.empty() ? "app" : out;
}

std::string cleanLine(std::string_view line) {
    std::string out;
    out.reserve(std::min(line.size(), kMaximumMessage));
    for (const char c : line) {
        if (out.size() >= kMaximumMessage) {
            out += " …[truncated]";
            break;
        }
        const auto byte = static_cast<unsigned char>(c);
        out.push_back((byte < 0x20 && c != '\t') || byte == 0x7f ? ' ' : c);
    }
    return out;
}

LogLevel classify(std::string_view line) {
    std::string lower(line);
    std::transform(lower.begin(), lower.end(), lower.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    for (const char* word : {"error", "fatal", "abort", "crash", "assert"})
        if (lower.find(word) != std::string::npos)
            return LogLevel::Error;
    for (const char* word : {"warn", "fail", "could not", "cannot", "unable", "denied"})
        if (lower.find(word) != std::string::npos)
            return LogLevel::Warn;
    return LogLevel::Info;
}

} // namespace

struct AppLog::Impl {
    AppLogOptions options;

    mutable std::mutex mutex; // ring, sequence, listeners, current file name
    std::deque<LogEntry> ring;
    uint64_t sequence{0};
    size_t nextListener{1};
    std::map<size_t, std::function<void()>> listeners;
    fs::path currentPath;
    std::string currentName;
    bool started{false};
    bool capturing{false};
    size_t captureLimit{0};
    std::vector<LogEntry> captured;

    // Writer: one thread owns the descriptor, so callers never wait on the disk.
    std::mutex writerMutex;
    std::condition_variable writerWake;
    std::condition_variable writerIdle;
    std::deque<std::string> queue;
    uint64_t droppedLines{0};
    bool writerActive{false};
    bool writerStop{false};
    bool writing{false};
    int fd{-1};
    uint64_t fileBytes{0};
    bool fileCapped{false};
    bool fileFailed{false};
    std::thread writer;

    // Tailers
    std::mutex tailMutex;
    std::condition_variable tailWake;
    bool tailStop{false};
    std::vector<std::thread> tailers;

    std::mutex changeMutex;
    std::map<std::string, std::string> lastByKey;

    int64_t now() const {
        return options.clock ? options.clock() : systemNowMs();
    }

    void notifyListeners() {
        std::vector<std::function<void()>> calls;
        {
            std::lock_guard lock(mutex);
            for (auto& entry : listeners)
                calls.push_back(entry.second);
        }
        for (auto& call : calls)
            call();
    }

    void append(LogLevel level, std::string_view source, std::string_view text, int64_t timeMs) {
        // One entry per physical line keeps rows, files and copy output aligned.
        size_t start = 0;
        bool any = false;
        while (start <= text.size()) {
            const auto end = text.find('\n', start);
            const auto piece =
                text.substr(start, end == std::string_view::npos ? end : end - start);
            if (!piece.empty() || (!any && end == std::string_view::npos)) {
                LogEntry entry;
                entry.timeMs = timeMs;
                entry.level = level;
                entry.source = cleanSource(source);
                entry.message = AppLog::redact(cleanLine(piece));
                {
                    std::lock_guard lock(mutex);
                    entry.seq = ++sequence;
                    ring.push_back(entry);
                    while (ring.size() > std::max<size_t>(options.ringCapacity, 1))
                        ring.pop_front();
                    if (capturing && captured.size() < captureLimit)
                        captured.push_back(entry);
                }
                enqueue(AppLog::formatLine(entry));
                any = true;
            }
            if (end == std::string_view::npos)
                break;
            start = end + 1;
        }
        if (any)
            notifyListeners();
    }

    void enqueue(std::string line) {
        {
            std::lock_guard lock(writerMutex);
            if (!writerActive)
                return;
            if (queue.size() >= kMaximumQueuedLines) {
                ++droppedLines;
                return;
            }
            queue.push_back(std::move(line));
        }
        writerWake.notify_one();
    }

    bool writeAll(const std::string& data) {
        size_t done = 0;
        while (done < data.size()) {
            const auto count = ::write(fd, data.data() + done, data.size() - done);
            if (count < 0 && errno == EINTR)
                continue;
            if (count <= 0)
                return false;
            done += static_cast<size_t>(count);
        }
        return true;
    }

    void writerLoop() {
        std::unique_lock lock(writerMutex);
        for (;;) {
            writerWake.wait(lock, [&] {
                return writerStop || !queue.empty() || droppedLines;
            });
            if (queue.empty() && !droppedLines && writerStop)
                break;
            std::deque<std::string> batch;
            batch.swap(queue);
            const auto dropped = std::exchange(droppedLines, 0);
            writing = true;
            lock.unlock();
            if (dropped) {
                LogEntry note;
                note.timeMs = now();
                note.level = LogLevel::Warn;
                note.source = "applog";
                note.message = "dropped " + std::to_string(dropped) +
                               " lines because the disk writer fell behind";
                batch.push_back(AppLog::formatLine(note));
            }
            bool failedNow = false, cappedNow = false;
            for (const auto& line : batch) {
                if (fd < 0 || fileFailed || fileCapped)
                    break;
                if (fileBytes + line.size() + 1 > options.maxFileBytes) {
                    LogEntry note;
                    note.timeMs = now();
                    note.level = LogLevel::Warn;
                    note.source = "applog";
                    note.message = "this launch's log file reached its size limit; later lines "
                                   "stay in memory only";
                    const auto text = AppLog::formatLine(note) + "\n";
                    writeAll(text);
                    fileCapped = cappedNow = true;
                    break;
                }
                if (!writeAll(line + "\n")) {
                    fileFailed = failedNow = true;
                    break;
                }
                fileBytes += line.size() + 1;
            }
            if (failedNow || cappedNow) {
                if (failedNow && fd >= 0) {
                    ::close(fd);
                    fd = -1;
                }
                // Reported from the ring only: this thread must not re-enter the writer.
                std::lock_guard ringLock(mutex);
                LogEntry entry;
                entry.seq = ++sequence;
                entry.timeMs = now();
                entry.level = LogLevel::Warn;
                entry.source = "applog";
                entry.message = failedNow ? "the log file could not be written; keeping this "
                                            "launch in memory only"
                                          : "this launch's log file reached its size limit";
                ring.push_back(entry);
                while (ring.size() > std::max<size_t>(options.ringCapacity, 1))
                    ring.pop_front();
            }
            lock.lock();
            writing = false;
            if (queue.empty())
                writerIdle.notify_all();
        }
        if (fd >= 0) {
            ::close(fd);
            fd = -1;
        }
        writing = false;
        writerIdle.notify_all();
    }

    void prune() {
        std::error_code error;
        std::vector<std::string> names;
        for (const auto& item : fs::directory_iterator(options.directory, error)) {
            const auto name = item.path().filename().string();
            if (AppLog::validSessionName(name) && item.is_regular_file(error) &&
                !item.is_symlink(error))
                names.push_back(name);
        }
        std::sort(names.begin(), names.end(), std::greater<>());
        const size_t keep = std::max<size_t>(options.keepLaunches, 1);
        for (size_t index = keep; index < names.size(); ++index)
            if (names[index] != currentName)
                fs::remove(options.directory / names[index], error);
    }
};

AppLog::AppLog() : impl_(std::make_unique<Impl>()) {}
AppLog::AppLog(AppLogOptions options) : impl_(std::make_unique<Impl>()) {
    impl_->options = std::move(options);
}
AppLog::~AppLog() {
    stop();
}

AppLog& AppLog::shared() {
    static AppLog* instance = new AppLog(); // intentionally never destroyed
    return *instance;
}

fs::path AppLog::defaultDirectory() {
    const char* home = std::getenv("HOME");
    std::string base = home && *home ? home : "";
    if (base.empty())
        if (const auto* account = getpwuid(getuid()))
            base = account->pw_dir;
    return fs::path(base) / "Library/Logs/LoopZ";
}

bool AppLog::start() {
    AppLogOptions options = impl_->options;
    if (options.directory.empty())
        options.directory = defaultDirectory();
    return start(std::move(options));
}

bool AppLog::start(AppLogOptions options) {
    stop();
    if (options.directory.empty())
        options.directory = defaultDirectory();
    std::vector<LogEntry> backlog;
    {
        std::lock_guard lock(impl_->mutex);
        impl_->options = std::move(options);
        backlog.assign(impl_->ring.begin(), impl_->ring.end());
    }
    auto& self = *impl_;
    std::error_code error;
    fs::create_directories(self.options.directory, error);
    if (error || !fs::is_directory(self.options.directory, error)) {
        warn("applog", "log directory unavailable: " + self.options.directory.string() + ": " +
                           error.message());
        return false;
    }
    ::chmod(self.options.directory.c_str(), 0700);
    const auto stamp = fileStamp(self.now());
    int fd = -1;
    std::string name;
    for (int attempt = 0; attempt < 100 && fd < 0; ++attempt) {
        name = "app-" + stamp + (attempt ? "-" + std::to_string(attempt) : "") + ".log";
        fd = ::open((self.options.directory / name).c_str(),
                    O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd < 0 && errno != EEXIST)
            break;
    }
    if (fd < 0) {
        warn("applog",
             "could not create this launch's log file: " + std::string(std::strerror(errno)));
        return false;
    }
    {
        std::lock_guard lock(self.mutex);
        self.currentName = name;
        self.currentPath = self.options.directory / name;
        self.started = true;
    }
    self.prune();
    {
        std::lock_guard lock(self.writerMutex);
        self.fd = fd;
        self.fileBytes = 0;
        self.fileCapped = self.fileFailed = false;
        self.writerStop = false;
        self.writerActive = true;
        for (const auto& entry : backlog)
            self.queue.push_back(formatLine(entry));
    }
    self.writer = std::thread([&self] {
        self.writerLoop();
    });
    return true;
}

void AppLog::stop() {
    auto& self = *impl_;
    {
        std::lock_guard lock(self.tailMutex);
        self.tailStop = true;
    }
    self.tailWake.notify_all();
    for (auto& thread : self.tailers)
        if (thread.joinable())
            thread.join();
    self.tailers.clear();
    {
        std::lock_guard lock(self.tailMutex);
        self.tailStop = false;
    }
    {
        std::lock_guard lock(self.writerMutex);
        self.writerStop = true;
    }
    self.writerWake.notify_all();
    if (self.writer.joinable())
        self.writer.join();
    std::lock_guard lock(self.writerMutex);
    self.writerActive = false;
    self.writerStop = false;
}

void AppLog::log(LogLevel level, std::string_view source, std::string_view message) {
    impl_->append(level, source, message, impl_->now());
}

void AppLog::logChanged(LogLevel level, std::string_view source, std::string_view key,
                        std::string_view message) {
    {
        std::lock_guard lock(impl_->changeMutex);
        auto& map = impl_->lastByKey;
        if (message.empty()) {
            map.erase(std::string(key));
            return;
        }
        auto found = map.find(std::string(key));
        if (found != map.end() && found->second == message)
            return;
        if (found == map.end() && map.size() >= 256)
            map.erase(map.begin());
        map[std::string(key)] = std::string(message);
    }
    log(level, source, message);
}

void AppLog::ingest(LogLevel level, std::string_view source, std::string_view message,
                    int64_t timeMs) {
    impl_->append(level, source, message, timeMs);
}

std::vector<LogEntry> AppLog::entries() const {
    std::lock_guard lock(impl_->mutex);
    return {impl_->ring.begin(), impl_->ring.end()};
}

std::vector<LogEntry> AppLog::entriesSnapshot(uint64_t& last) const {
    std::lock_guard lock(impl_->mutex);
    last = impl_->sequence;
    return {impl_->ring.begin(), impl_->ring.end()};
}

void AppLog::beginCapture(size_t maxEntries) {
    std::lock_guard lock(impl_->mutex);
    impl_->capturing = true;
    impl_->captureLimit = maxEntries;
    impl_->captured.clear();
}

std::vector<LogEntry> AppLog::endCapture() {
    std::lock_guard lock(impl_->mutex);
    impl_->capturing = false;
    return std::exchange(impl_->captured, {});
}

std::vector<LogEntry> AppLog::entriesAfter(uint64_t after, size_t limit) const {
    std::lock_guard lock(impl_->mutex);
    std::vector<LogEntry> out;
    for (const auto& entry : impl_->ring) {
        if (entry.seq <= after)
            continue;
        if (out.size() >= limit)
            break;
        out.push_back(entry);
    }
    return out;
}

uint64_t AppLog::lastSeq() const {
    std::lock_guard lock(impl_->mutex);
    return impl_->sequence;
}

void AppLog::flush() {
    std::unique_lock lock(impl_->writerMutex);
    if (!impl_->writerActive)
        return;
    impl_->writerIdle.wait_for(lock, std::chrono::seconds(5), [&] {
        return impl_->queue.empty() && !impl_->writing && !impl_->droppedLines;
    });
}

fs::path AppLog::currentFile() const {
    std::lock_guard lock(impl_->mutex);
    return impl_->currentPath;
}

bool AppLog::validSessionName(std::string_view name) {
    if (name.size() < 9 || name.size() > 96 || name.substr(0, 4) != "app-" ||
        name.substr(name.size() - 4) != ".log" || name.find("..") != std::string_view::npos)
        return false;
    for (const char c : name)
        if (!(std::isalnum(static_cast<unsigned char>(c)) || c == '-' || c == '.' || c == '_'))
            return false;
    return true;
}

std::vector<LogSession> AppLog::sessions() const {
    std::string current;
    {
        std::lock_guard lock(impl_->mutex);
        current = impl_->currentName;
    }
    std::vector<LogSession> out;
    const auto& directory = impl_->options.directory;
    if (directory.empty())
        return out;
    std::error_code error;
    for (const auto& item : fs::directory_iterator(directory, error)) {
        const auto name = item.path().filename().string();
        if (!validSessionName(name) || item.is_symlink(error) || !item.is_regular_file(error))
            continue;
        LogSession session;
        session.name = name;
        session.bytes = item.file_size(error);
        session.current = name == current;
        if (!parseFileStamp(name, session.startedAtMs)) {
            const auto written = item.last_write_time(error);
            session.startedAtMs =
                std::chrono::duration_cast<std::chrono::milliseconds>(
                    std::chrono::system_clock::time_point(
                        std::chrono::duration_cast<std::chrono::system_clock::duration>(
                            written.time_since_epoch()))
                        .time_since_epoch())
                    .count();
        }
        out.push_back(std::move(session));
    }
    std::sort(out.begin(), out.end(), [](const LogSession& a, const LogSession& b) {
        return a.name > b.name;
    });
    return out;
}

std::optional<std::string> AppLog::readSession(std::string_view name, size_t maxBytes,
                                               bool& truncated, std::string& error) const {
    truncated = false;
    if (!validSessionName(name)) {
        error = "That log name is not valid.";
        return std::nullopt;
    }
    const auto& directory = impl_->options.directory;
    if (directory.empty()) {
        error = "Log files are not available.";
        return std::nullopt;
    }
    std::string current;
    {
        std::lock_guard lock(impl_->mutex);
        current = impl_->currentName;
    }
    if (name == current)
        const_cast<AppLog*>(this)->flush();
    const auto path = (directory / std::string(name)).string();
    // O_NONBLOCK: a FIFO swapped in for a launch file must not hang the caller
    // in open(); the fstat below then rejects anything that is not a regular file.
    const int fd = ::open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        error = "That log is no longer kept.";
        return std::nullopt;
    }
    struct stat info{};
    if (fstat(fd, &info) || !S_ISREG(info.st_mode)) {
        ::close(fd);
        error = "That log is not a regular file.";
        return std::nullopt;
    }
    off_t offset = 0;
    size_t length = static_cast<size_t>(info.st_size);
    if (length > maxBytes) {
        offset = static_cast<off_t>(length - maxBytes);
        length = maxBytes;
        truncated = true;
    }
    std::string text(length, '\0');
    size_t done = 0;
    while (done < length) {
        const auto count = ::pread(fd, text.data() + done, length - done, offset + done);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0)
            break;
        done += static_cast<size_t>(count);
    }
    ::close(fd);
    text.resize(done);
    if (truncated) {
        const auto newline = text.find('\n');
        text.erase(0, newline == std::string::npos ? text.size() : newline + 1);
    }
    return text;
}

std::string AppLog::currentText() const {
    std::string out;
    for (const auto& entry : entries()) {
        out += formatLine(entry);
        out += '\n';
    }
    return out;
}

size_t AppLog::addListener(std::function<void()> changed) {
    std::lock_guard lock(impl_->mutex);
    const auto id = impl_->nextListener++;
    impl_->listeners[id] = std::move(changed);
    return id;
}

void AppLog::removeListener(size_t id) {
    std::lock_guard lock(impl_->mutex);
    impl_->listeners.erase(id);
}

void AppLog::tailFile(const fs::path& path, std::string source, unsigned pollMilliseconds) {
    auto* self = impl_.get();
    std::lock_guard lock(self->tailMutex);
    self->tailers.emplace_back([this, self, path, source = std::move(source), pollMilliseconds] {
        struct Position {
            bool attached{false};
            dev_t device{0};
            ino_t inode{0};
            off_t offset{0};
            std::string partial;
            std::string prefix; // first bytes: an in-place rewrite keeps inode and may keep size
        } position;
        bool everAttached = false; // a file that reappears after a rotation is read from its start
        const auto head = [&](off_t size) {
            std::string bytes(static_cast<size_t>(std::min<off_t>(size, 32)), '\0');
            const int fd = ::open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
            if (fd < 0)
                return std::string();
            const auto count = ::pread(fd, bytes.data(), bytes.size(), 0);
            ::close(fd);
            bytes.resize(count > 0 ? static_cast<size_t>(count) : 0);
            return bytes;
        };
        const auto emit = [&](std::string line) {
            if (!line.empty() && line.back() == '\r')
                line.pop_back();
            if (line.empty())
                return;
            log(classify(line), source, line);
        };
        for (;;) {
            {
                std::unique_lock wait(self->tailMutex);
                if (self->tailStop)
                    return;
            }
            struct stat info{};
            if (::stat(path.c_str(), &info) == 0 && S_ISREG(info.st_mode)) {
                if (!position.attached) {
                    position = {true,        info.st_dev,
                                info.st_ino, everAttached ? 0 : info.st_size,
                                {},          head(info.st_size)};
                    log(LogLevel::Info, source,
                        path.filename().string() +
                            (everAttached
                                 ? ": reappeared after rotation; reading from the start"
                                 : ": following new lines (" + std::to_string(info.st_size) +
                                       " bytes already present)"));
                    everAttached = true;
                } else {
                    const auto first = head(info.st_size);
                    const bool rewritten =
                        first.size() < position.prefix.size() ||
                        first.compare(0, position.prefix.size(), position.prefix) != 0;
                    if (info.st_ino != position.inode || info.st_dev != position.device ||
                        info.st_size < position.offset || rewritten) {
                        log(LogLevel::Info, source,
                            path.filename().string() + ": rotated or truncated; reading from the "
                                                       "start");
                        position = {true, info.st_dev, info.st_ino, 0, {}, first};
                    } else if (position.prefix.size() < 32) {
                        position.prefix = first;
                    }
                }
                if (info.st_size > position.offset) {
                    const int fd = ::open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
                    if (fd >= 0) {
                        std::string chunk(
                            std::min<size_t>(kTailChunk,
                                             static_cast<size_t>(info.st_size - position.offset)),
                            '\0');
                        const auto count = ::pread(fd, chunk.data(), chunk.size(), position.offset);
                        ::close(fd);
                        if (count > 0) {
                            chunk.resize(static_cast<size_t>(count));
                            position.offset += count;
                            position.partial += chunk;
                            size_t start = 0, end;
                            while ((end = position.partial.find('\n', start)) !=
                                   std::string::npos) {
                                emit(position.partial.substr(start, end - start));
                                start = end + 1;
                            }
                            position.partial.erase(0, start);
                            if (position.partial.size() > kMaximumMessage) {
                                emit(position.partial);
                                position.partial.clear();
                            }
                        }
                    }
                }
            } else if (position.attached) {
                position = {};
            }
            std::unique_lock wait(self->tailMutex);
            if (self->tailWake.wait_for(wait, std::chrono::milliseconds(pollMilliseconds), [&] {
                    return self->tailStop;
                }))
                return;
        }
    });
}

const char* AppLog::levelName(LogLevel level) {
    switch (level) {
    case LogLevel::Warn:
        return "warn";
    case LogLevel::Error:
        return "error";
    case LogLevel::Info:
        break;
    }
    return "info";
}

std::string AppLog::formatLine(const LogEntry& entry) {
    return isoTime(entry.timeMs) + " [" + levelName(entry.level) + "] " + entry.source + ": " +
           entry.message;
}

std::optional<LogEntry> AppLog::parseLine(std::string_view line) {
    // ISO [level] source: message
    const auto space = line.find(' ');
    if (space == std::string_view::npos)
        return std::nullopt;
    LogEntry entry;
    if (!parseIso(line.substr(0, space), entry.timeMs))
        return std::nullopt;
    auto rest = line.substr(space + 1);
    if (rest.substr(0, 1) != "[")
        return std::nullopt;
    const auto close = rest.find("] ");
    if (close == std::string_view::npos)
        return std::nullopt;
    const auto level = rest.substr(1, close - 1);
    if (level == "info")
        entry.level = LogLevel::Info;
    else if (level == "warn")
        entry.level = LogLevel::Warn;
    else if (level == "error")
        entry.level = LogLevel::Error;
    else
        return std::nullopt;
    rest = rest.substr(close + 2);
    const auto colon = rest.find(": ");
    if (colon == std::string_view::npos)
        return std::nullopt;
    entry.source = std::string(rest.substr(0, colon));
    entry.message = std::string(rest.substr(colon + 2));
    return entry;
}

std::string AppLog::redact(std::string_view text) {
    // Credential-bearing keys redact the WHOLE value: a header or `key=value`
    // (Authorization: Basic …, Cookie: a=1; b=2), a JSON string value that may hold
    // spaces and semicolons, or, unquoted, the rest of the line (a scheme such as
    // Bearer/Basic/Digest and cookie pairs are several words).
    static const std::regex headers(
        R"(\b((?:proxy-)?authorization|set-cookie|cookie)(["']?\s*[=:]\s*)("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|[^\r\n]*))",
        std::regex::icase | std::regex::optimize);
    // key=value, key: value, JSON "key":"value"; quoted values may hold spaces.
    static const std::regex pairs(
        R"(((?:token|secret|password|passwd|passphrase|credential|(?:api|access|private|secret|auth|encryption|signing)[_-]?key|\bkey)s?)(["']?\s*[=:]\s*)((?:bearer\s+|basic\s+)?(?:"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|[^\s",;&']+)))",
        std::regex::icase | std::regex::optimize);
    static const std::regex bearer(R"((bearer\s+)[A-Za-z0-9._~+/=-]+)",
                                   std::regex::icase | std::regex::optimize);
    std::string value(text);
    value = std::regex_replace(value, headers, "$1$2<redacted>");
    value = std::regex_replace(value, pairs, "$1$2<redacted>");
    return std::regex_replace(value, bearer, "$1<redacted>");
}

} // namespace loopz
