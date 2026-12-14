#pragma once

#include <benchmark/state.h>
#include <benchmark/utils.h>

#include <chrono>
#include <concepts>
#include <functional>
#include <span>
#include <string_view>

#include "bench/host.hpp"
#include "bench/reading.hpp"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

// JSON fields the decoder reads for a counter: `unit`, `budget`, `polarity`, and `sampling`
struct Metric {
    std::string_view name;
    std::string_view classification;
};

// Entry point's choices for the whole process
struct Process {
    bool counting;
    std::chrono::steady_clock::time_point (*now)() noexcept;
};

// --- [SERVICES] ------------------------------------------------------------------------

// Timing processes read the thread's counters, and counting processes the allocations and events of the whole process
class Measurement final {
public:
    explicit Measurement(benchmark::State& state [[clang::lifetimebound]]);

    Measurement(Measurement&&) = delete;
    auto operator=(Measurement&&) -> Measurement& = delete;
    ~Measurement() = default;

    template <std::invocable Work>
    auto outside(Work& work) -> void {
        const benchmark::ScopedPauseTiming timing{state_};
        pause();
        std::invoke(work);
        resume();
    }

    auto finish() -> void;

    static inline Process process{};

private:
    auto sample() noexcept -> Reading;
    auto pause() noexcept -> void;
    auto resume() noexcept -> void;

    benchmark::State& state_;
    Thread_meter meter_{};
    bool counting_;
    std::string_view thermal_;
    Reading overhead_;
    Reading began_;
    Reading total_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe(std::string_view owner, std::span<const Metric> metrics) -> void;

auto describe_measurement() -> void;

}
