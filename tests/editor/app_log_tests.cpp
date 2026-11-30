// AppLog: ring cap, per-launch file, retention, session-name validation,
// redaction, tailing and writer failure behaviour. Uses only temporary
// directories; nothing here touches ~/Library/Logs.
#include "../../native/platform/macos/desktop/app_log.hpp"

#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <thread>

#include <sys/stat.h>
#include <unistd.h>
#include <csignal>

namespace fs = std::filesystem;
using namespace loopz;

namespace {
fs::path temporaryDirectory() {
    std::string pattern = (fs::temp_directory_path() / "loopz-app-log-XXXXXX").string();
    assert(mkdtemp(pattern.data()));
    return pattern;
}
std::string slurp(const fs::path& path) {
    std::ifstream stream(path, std::ios::binary);
    std::stringstream out;
    out << stream.rdbuf();
    return out.str();
}
template <class Predicate> bool eventually(Predicate predicate) {
    for (int i = 0; i < 400; ++i) {
        if (predicate())
            return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    return false;
}
AppLogOptions options(const fs::path& directory, int64_t* clock = nullptr) {
    AppLogOptions value;
    value.directory = directory;
    if (clock)
        value.clock = [clock] {
            return *clock;
        };
    return value;
}

void ringIsBoundedAndOrdered() {
    AppLog log; // default capacity is the contract: 4000 rows
    for (int i = 0; i < 4005; ++i)
        log.info("t", "line " + std::to_string(i));
    const auto entries = log.entries();
    assert(entries.size() == 4000);
    assert(entries.front().message == "line 5");
    assert(entries.back().message == "line 4004");
    assert(entries.back().seq == 4005 && log.lastSeq() == 4005);
    const auto after = log.entriesAfter(4003, 10);
    assert(after.size() == 2 && after[0].seq == 4004);
    assert(log.entriesAfter(0, 3).size() == 3);
}

void linesAreSplitCleanedAndRedacted() {
    AppLog log;
    log.warn("engine", "first\nsecond\n\nthird");
    log.info("a b:c", "x\x01y");
    log.info("t", "request token=abc123 password: \"hunter2\" Authorization: Bearer abc.def");
    log.info("t", "installed hash=0123456789abcdef0123456789abcdef");
    const auto entries = log.entries();
    assert(entries.size() == 6);
    assert(entries[0].message == "first" && entries[2].message == "third");
    assert(entries[3].source == "a-b-c" && entries[3].message == "x y");
    const auto secret = entries[4].message;
    assert(secret.find("abc123") == std::string::npos);
    assert(secret.find("hunter2") == std::string::npos);
    assert(secret.find("abc.def") == std::string::npos);
    assert(secret.find("<redacted>") != std::string::npos);
    assert(entries[5].message.find("0123456789abcdef") != std::string::npos);
    std::string huge(10000, 'x');
    log.info("t", huge);
    assert(log.entries().back().message.size() < 4200);
}

void redactionCoversHeadersQuotesAndJson() {
    const auto red = [](const char* text) {
        return AppLog::redact(text);
    };
    const auto hidden = [&](const char* text, const char* secret) {
        const auto out = red(text);
        assert(out.find(secret) == std::string::npos);
        assert(out.find("<redacted>") != std::string::npos);
    };
    hidden("Authorization: Bearer abc.def.ghi", "abc.def");
    hidden("authorization: Basic dXNlcjpwYXNz", "dXNlcjpwYXNz");
    hidden("Proxy-Authorization: Basic Zm9vOmJhcg==", "Zm9vOmJhcg");
    hidden("Cookie: session=abc; refresh=def", "abc");
    hidden("Cookie: session=abc; refresh=def", "def"); // the second pair too
    hidden("Set-Cookie: sid=xyz123; Path=/; HttpOnly", "xyz123");
    hidden("token=abc123", "abc123");
    hidden("secret: s3cr3t", "s3cr3t");
    hidden("password=hunter2", "hunter2");
    hidden("api_key=AKIA123", "AKIA123");
    hidden("access-key: k-9", "k-9");
    hidden("key=plainkeyvalue", "plainkeyvalue");
    hidden("{\"authorization\":\"Basic dXNlcjpwYXNz\"}", "dXNlcjpwYXNz");
    hidden("{\"cookie\":\"session=abc; refresh=def\",\"x\":1}", "refresh=def");
    hidden("{\"cookie\":\"session=abc; refresh=def\",\"x\":1}", "session=abc");
    hidden("{\"Set-Cookie\": \"sid=q1; Path=/\"}", "q1");
    hidden("authorization=Basic dXNlcjpwYXNz", "dXNlcjpwYXNz");
    hidden("authorization=Bearer tok.en.value", "tok.en.value");
    hidden("Authorization: Digest username=\"bob\", realm=\"r\", response=\"abcdef\"", "abcdef");
    hidden("cookie=a=1; b=2", "b=2");
    hidden("proxy-authorization: Negotiate YIIB", "YIIB");
    assert(red("{\"cookie\":\"session=abc; refresh=def\",\"x\":1}").find("\"x\":1") !=
           std::string::npos);
    hidden("password='hello world'", "hello world");
    hidden("password=\"two words\"", "two words");
    hidden("passphrase: 'a b c'", "a b c");
    hidden("{\"password\":\"p w d\",\"user\":\"bob\"}", "p w d");
    hidden("{\"token\": \"t0k\"}", "t0k");
    hidden("request token=abc and then more", "abc");
    // Ordinary diagnostics survive.
    assert(red("installed hash=0123456789abcdef state=installed") ==
           "installed hash=0123456789abcdef state=installed");
    assert(red("code=helper-unavailable detail=The audio setup helper could not start.") ==
           "code=helper-unavailable detail=The audio setup helper could not start.");
    assert(red("Cookie: a=1; b=2").find("b=2") == std::string::npos);
}

void captureIsPerRequest() {
    AppLog log;
    log.info("helper", "before the request");
    log.beginCapture(3);
    log.info("helper", "one");
    log.warn("helper", "two");
    log.info("helper", "three");
    log.info("helper", "four over the limit");
    const auto lines = log.endCapture();
    assert(lines.size() == 3 && lines[0].message == "one" && lines[2].message == "three");
    log.info("helper", "after the request");
    assert(log.endCapture().empty());  // nothing is collected outside a request
    assert(log.entries().size() == 6); // the ring still has everything
}

void readSessionNeverBlocksOnAFifo() {
    const auto directory = temporaryDirectory();
    AppLog log(options(directory));
    assert(log.start());
    const auto fifo = directory / "app-2001-01-01T00-00-00Z.log";
    assert(!mkfifo(fifo.c_str(), 0600));
    alarm(10); // a regression hangs in open(); the alarm turns that into a failure
    bool truncated = false;
    std::string error;
    const auto result = log.readSession(fifo.filename().string(), 1024, truncated, error);
    alarm(0);
    assert(!result && !error.empty());
    for (const auto& session : log.sessions())
        assert(session.name != fifo.filename().string());
    log.stop();
    fs::remove_all(directory);
}

void formatRoundTrips() {
    LogEntry entry;
    entry.timeMs = 1763548953123;
    entry.level = LogLevel::Error;
    entry.source = "helper";
    entry.message = "a: b [c]";
    const auto line = AppLog::formatLine(entry);
    assert(line == "2025-11-19T10:42:33.123Z [error] helper: a: b [c]");
    const auto parsed = AppLog::parseLine(line);
    assert(parsed && parsed->timeMs == entry.timeMs && parsed->level == LogLevel::Error &&
           parsed->source == "helper" && parsed->message == "a: b [c]");
    assert(!AppLog::parseLine("garbage"));
    assert(!AppLog::parseLine("2025-11-19T10:42:33.123Z [bogus] a: b"));
}

void sessionNamesRejectPathSyntax() {
    assert(AppLog::validSessionName("app-2026-11-19T10-22-33Z.log"));
    assert(AppLog::validSessionName("app-2026-11-19T10-22-33Z-1.log"));
    for (const char* bad :
         {"", "app-.log", "../app-2026.log", "app-../x.log", "app-2026/11.log", "/etc/passwd",
          "app-2026\\x.log", "app-2026-11-19.log.bak", "engine.log", "app-a..b.log",
          "app-%2e%2e.log", "app-x\n.log", "app-\xc3\xa9.log", ".app-1.log"})
        assert(!AppLog::validSessionName(bad));
    assert(!AppLog::validSessionName(std::string("app-") + std::string(200, 'a') + ".log"));
    const auto directory = temporaryDirectory();
    AppLog log(options(directory));
    assert(log.start());
    bool truncated = false;
    std::string error;
    assert(!log.readSession("../../etc/passwd", 1024, truncated, error));
    assert(!error.empty());
    // A symlink with a valid name must not be followed out of the directory.
    std::ofstream(directory / "secret.txt") << "private";
    fs::create_symlink(directory / "secret.txt", directory / "app-2000-01-01T00-00-00Z.log");
    assert(!log.readSession("app-2000-01-01T00-00-00Z.log", 1024, truncated, error));
    for (const auto& session : log.sessions())
        assert(session.name != "app-2000-01-01T00-00-00Z.log");
    log.stop();
    fs::remove_all(directory);
}

void launchFileFormatAndSessions() {
    const auto directory = temporaryDirectory();
    int64_t clock = 1763548953123;
    AppLog log(options(directory, &clock));
    log.info("early", "before start"); // ring lines predate the file
    assert(log.start());
    clock += 5;
    log.warn("bridge", "update requested");
    log.flush();
    const auto path = log.currentFile();
    assert(path.filename().string() == "app-2025-11-19T10-42-33Z.log");
    struct stat info{};
    assert(!stat(path.c_str(), &info) && (info.st_mode & 0777) == 0600);
    assert(!stat(directory.c_str(), &info) && (info.st_mode & 0777) == 0700);
    const auto text = slurp(path);
    assert(text.find("[info] early: before start\n") != std::string::npos);
    assert(text.find("2025-11-19T10:42:33.128Z [warn] bridge: update requested\n") !=
           std::string::npos);
    const auto sessions = log.sessions();
    assert(sessions.size() == 1 && sessions[0].current && sessions[0].bytes == text.size());
    assert(sessions[0].startedAtMs == 1763548953000);
    bool truncated = false;
    std::string error;
    const auto read = log.readSession(sessions[0].name, 1 << 20, truncated, error);
    assert(read && *read == text && !truncated);
    log.stop();
    fs::remove_all(directory);
}

void retentionKeepsTheLastTenLaunches() {
    const auto directory = temporaryDirectory();
    for (int day = 1; day <= 14; ++day) {
        char name[64];
        std::snprintf(name, sizeof(name), "app-2026-01-%02dT00-00-00Z.log", day);
        std::ofstream(directory / name) << "old\n";
    }
    std::ofstream(directory / "engine.log") << "not a launch\n";
    std::ofstream(directory / "notes.txt") << "keep\n";
    int64_t clock = 1767225600000; // 2026-01-01 is older than the fixtures: use a later day
    clock = 1769904000000;         // 2026-02-01
    AppLog log(options(directory, &clock));
    assert(log.start());
    log.stop();
    int launches = 0;
    for (const auto& item : fs::directory_iterator(directory))
        if (AppLog::validSessionName(item.path().filename().string()))
            ++launches;
    assert(launches == 10);
    assert(fs::exists(directory / "app-2026-02-01T00-00-00Z.log"));
    assert(fs::exists(directory / "app-2026-01-14T00-00-00Z.log"));
    assert(fs::exists(directory / "app-2026-01-06T00-00-00Z.log"));
    assert(!fs::exists(directory / "app-2026-01-05T00-00-00Z.log"));
    assert(fs::exists(directory / "engine.log") && fs::exists(directory / "notes.txt"));
    fs::remove_all(directory);
}

void fileIsCappedPerLaunch() {
    const auto directory = temporaryDirectory();
    auto value = options(directory);
    value.maxFileBytes = 2000;
    AppLog log(value);
    assert(log.start());
    for (int i = 0; i < 100; ++i)
        log.info("t", std::string(50, 'a') + std::to_string(i));
    log.flush();
    assert(fs::file_size(log.currentFile()) <= 2400);
    const auto text = slurp(log.currentFile());
    assert(text.find("reached its size limit") != std::string::npos);
    assert(log.entries().size() >= 100); // memory keeps everything
    log.stop();
    fs::remove_all(directory);
}

void unwritableDirectoryNeverBlocksOrThrows() {
    const auto directory = temporaryDirectory();
    fs::create_directories(directory / "locked");
    ::chmod((directory / "locked").c_str(), 0500);
    AppLog log(options(directory / "locked" / "inner"));
    const auto begin = std::chrono::steady_clock::now();
    const bool started = log.start();
    for (int i = 0; i < 1000; ++i)
        log.info("t", "still logging");
    assert(std::chrono::steady_clock::now() - begin < std::chrono::seconds(2));
    if (geteuid() != 0)
        assert(!started);
    assert(log.entries().size() >= 1000);
    ::chmod((directory / "locked").c_str(), 0700);
    log.stop();
    fs::remove_all(directory);
}

void concurrentWritersKeepEveryLine() {
    const auto directory = temporaryDirectory();
    AppLog log(options(directory));
    assert(log.start());
    std::vector<std::thread> threads;
    for (int t = 0; t < 4; ++t)
        threads.emplace_back([&log, t] {
            for (int i = 0; i < 500; ++i)
                log.info("t" + std::to_string(t), "n " + std::to_string(i));
        });
    for (auto& thread : threads)
        thread.join();
    log.flush();
    std::ifstream stream(log.currentFile());
    std::string line;
    int count = 0;
    while (std::getline(stream, line))
        count += AppLog::parseLine(line).has_value();
    assert(count == 2000);
    log.stop();
    fs::remove_all(directory);
}

void listenersAreNotifiedOutsideLocks() {
    AppLog log;
    std::atomic<int> calls{0};
    const auto id = log.addListener([&] {
        ++calls;
        (void)log.lastSeq(); // re-entering must not deadlock
    });
    log.info("t", "one");
    assert(calls == 1);
    log.removeListener(id);
    log.info("t", "two");
    assert(calls == 1);
}

void tailFollowsRotationAndTruncation() {
    const auto directory = temporaryDirectory();
    const auto engine = directory / "engine.log";
    std::ofstream(engine) << "old line before attach\n";
    AppLog log;
    log.tailFile(engine, "engine", 10);
    assert(eventually([&] {
        return !log.entries().empty();
    }));
    assert(log.entries()[0].source == "engine");
    assert(log.entries()[0].message.find("following new lines") != std::string::npos);
    {
        std::ofstream out(engine, std::ios::app);
        out << "routing started\npartial";
        out.flush();
    }
    assert(eventually([&] {
        for (const auto& e : log.entries())
            if (e.message == "routing started")
                return true;
        return false;
    }));
    for (const auto& e : log.entries())
        assert(e.message != "old line before attach" && e.message != "partial");
    {
        std::ofstream out(engine, std::ios::app);
        out << " line done\nError: device lost\n";
    }
    assert(eventually([&] {
        for (const auto& e : log.entries())
            if (e.message == "Error: device lost" && e.level == LogLevel::Error)
                return true;
        return false;
    }));
    bool joined = false;
    for (const auto& e : log.entries())
        joined = joined || e.message == "partial line done";
    assert(joined);
    // Rotation: a new file replaces the old one.
    fs::rename(engine, directory / "engine.log.1");
    std::ofstream(engine) << "after rotation\n";
    assert(eventually([&] {
        for (const auto& e : log.entries())
            if (e.message == "after rotation")
                return true;
        return false;
    }));
    // Truncation in place.
    std::ofstream(engine, std::ios::trunc) << "after the truncation happened\n";
    assert(eventually([&] {
        for (const auto& e : log.entries())
            if (e.message == "after the truncation happened")
                return true;
        return false;
    }));
    log.stop();
    fs::remove_all(directory);
}
} // namespace

int main() {
    ringIsBoundedAndOrdered();
    linesAreSplitCleanedAndRedacted();
    redactionCoversHeadersQuotesAndJson();
    captureIsPerRequest();
    readSessionNeverBlocksOnAFifo();
    formatRoundTrips();
    sessionNamesRejectPathSyntax();
    launchFileFormatAndSessions();
    retentionKeepsTheLastTenLaunches();
    fileIsCappedPerLaunch();
    unwritableDirectoryNeverBlocksOrThrows();
    concurrentWritersKeepEveryLine();
    listenersAreNotifiedOutsideLocks();
    tailFollowsRotationAndTruncation();
    std::puts("app log tests passed");
}
