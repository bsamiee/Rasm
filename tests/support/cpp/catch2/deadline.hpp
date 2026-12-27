#pragma once

#include <sys/signal.h>
#include <sys/time.h>

#include <chrono>
#include <csignal>

namespace test {

// --- [TYPES] ---------------------------------------------------------------------------

class Deadline {
public:
    explicit Deadline(const std::chrono::seconds processor_time = std::chrono::seconds{2}) {
        static_cast<void>(std::signal(SIGVTALRM, [](int) { static_cast<void>(std::raise(SIGABRT)); }));
        arm(processor_time);
    }

    ~Deadline() { arm({}); }

    Deadline(const Deadline&) = delete;
    Deadline(Deadline&&) = delete;
    auto operator=(const Deadline&) -> Deadline& = delete;
    auto operator=(Deadline&&) -> Deadline& = delete;

private:
    static auto arm(const std::chrono::seconds processor_time) -> void {
        const itimerval once{.it_interval = {}, .it_value = {.tv_sec = processor_time.count(), .tv_usec = 0}};
        static_cast<void>(::setitimer(ITIMER_VIRTUAL, &once, nullptr));
    }
};

}
