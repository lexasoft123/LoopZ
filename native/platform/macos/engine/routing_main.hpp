#pragma once
namespace loopz::macos {
int routingMain(int argc, char** argv);
// When the Engine writes to a log file, report status on change or every 60 s
// instead of every second.
void setStatusLogThrottle(bool enabled);
} // namespace loopz::macos
