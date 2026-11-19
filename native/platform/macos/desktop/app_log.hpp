#pragma once

// Application log for the desktop editor process.
//
// Portable C++: a bounded in-memory ring, a per-launch file under a log
// directory, retention of the last launches, and tailing of files written by
// other LoopZ processes (the Engine). The shared instance is inert (ring only)
// until start() is called by the windowed editor, so command-line modes and the
// root setup helper never create launch files or evict real launches.
//
// Callers never block on the disk: lines are queued to one writer thread, which
// flushes each line. A disk failure drops file output and is noted once in the
// ring; it never throws or stalls the caller.

#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace loopz {

enum class LogLevel { Info, Warn, Error };

struct LogEntry {
    uint64_t seq{0};
    int64_t timeMs{0}; // Unix epoch milliseconds
    LogLevel level{LogLevel::Info};
    std::string source;
    std::string message;
};

struct LogSession {
    std::string name; // app-<ISO>.log
    int64_t startedAtMs{0};
    uint64_t bytes{0};
    bool current{false};
};

struct AppLogOptions {
    std::filesystem::path directory;
    size_t ringCapacity{4000};
    size_t keepLaunches{10}; // including the current launch
    uint64_t maxFileBytes{8u * 1024u * 1024u};
    std::function<int64_t()> clock; // epoch ms; default system clock
};

class AppLog {
  public:
    AppLog();
    explicit AppLog(AppLogOptions options); // ring only; call start() for a file
    ~AppLog();
    AppLog(const AppLog&) = delete;
    AppLog& operator=(const AppLog&) = delete;

    static AppLog& shared();
    static std::filesystem::path defaultDirectory(); // ~/Library/Logs/LoopZ

    // Opens this launch's file and prunes older launches. Returns false (and
    // keeps logging to memory) if the directory or file cannot be used.
    bool start();
    bool start(AppLogOptions options);
    // Stops tailers and the writer after draining queued lines.
    void stop();

    void log(LogLevel level, std::string_view source, std::string_view message);
    void info(std::string_view source, std::string_view message) {
        log(LogLevel::Info, source, message);
    }
    void warn(std::string_view source, std::string_view message) {
        log(LogLevel::Warn, source, message);
    }
    void error(std::string_view source, std::string_view message) {
        log(LogLevel::Error, source, message);
    }
    // For polled conditions: logs only when `message` differs from the last
    // message recorded under `key`, so a repeating failure is one line, not
    // one per poll. An empty message forgets the key (a later failure logs again).
    void logChanged(LogLevel level, std::string_view source, std::string_view key,
                    std::string_view message);
    // Same as log() with the original time of a line written elsewhere.
    void ingest(LogLevel level, std::string_view source, std::string_view message, int64_t timeMs);

    std::vector<LogEntry> entries() const;
    // Entries with seq > after, at most `limit` of them (oldest first).
    std::vector<LogEntry> entriesAfter(uint64_t after, size_t limit) const;
    uint64_t lastSeq() const;
    // The ring and its last sequence number, read atomically together.
    std::vector<LogEntry> entriesSnapshot(uint64_t& last) const;
    // Collects a copy of every entry logged until endCapture(), at most
    // maxEntries. The root helper brackets one authorized request with these so
    // its reply carries that request's lines only, never a shared sequence window.
    void beginCapture(size_t maxEntries);
    std::vector<LogEntry> endCapture();
    // Blocks until every queued line is on disk (tests and Save).
    void flush();

    std::filesystem::path currentFile() const;
    std::vector<LogSession> sessions() const; // newest first; includes current
    // Reads a kept launch by name. Names with path syntax are rejected. At most
    // maxBytes of the end of the file are returned (cut at a line boundary);
    // `truncated` reports a cut. Returns nullopt and sets `error` on failure.
    std::optional<std::string> readSession(std::string_view name, size_t maxBytes, bool& truncated,
                                           std::string& error) const;
    static bool validSessionName(std::string_view name);
    // Full text of what the current launch has logged, as the file lines.
    std::string currentText() const;

    // Calls `changed` (on any thread, never holding the log's locks) after new
    // entries arrive. Returns an id for removeListener.
    size_t addListener(std::function<void()> changed);
    void removeListener(size_t id);

    // Follows a file another process appends to (new lines only) and logs each
    // line under `source`. The file may be absent, rotated or truncated.
    void tailFile(const std::filesystem::path& path, std::string source,
                  unsigned pollMilliseconds = 1000);

    static std::string formatLine(const LogEntry& entry);
    static std::optional<LogEntry> parseLine(std::string_view line);
    static std::string redact(std::string_view text);
    static const char* levelName(LogLevel level);

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

// SMAppServiceStatus values (ServiceManagement) spelled for logs.
inline const char* serviceStatusName(long status) {
    switch (status) {
    case 0:
        return "notRegistered(0)";
    case 1:
        return "enabled(1)";
    case 2:
        return "requiresApproval(2)";
    case 3:
        return "notFound(3)";
    }
    return "unknown";
}

} // namespace loopz
