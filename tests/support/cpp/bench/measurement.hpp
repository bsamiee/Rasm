#pragma once

#include <benchmark/state.h>
#include <benchmark/utils.h>

#include <chrono>
#include <concepts>
#include <functional>
#include <span>
#include <string_view>

#include "bench/reading.hpp"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Metric {
    std::string_view name;
    std::string_view classification;
};

struct Process {
    bool counting;
    std::chrono::steady_clock::time_point (*now)() noexcept;
};

struct Meter {
    std::function<Reading()> start;
    std::function<Reading()> stop;
};

// --- [SERVICES] ------------------------------------------------------------------------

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

    template <typename Result>
    auto finish(Result result) -> Result {
        publish();
        return result;
    }

    static Process process;

private:
    auto publish() -> void;
    auto pause() -> void;
    auto resume() -> void;

    benchmark::State& state_;
    bool counting_;
    Meter meter_;
    std::string_view thermal_;
    Reading overhead_;
    Reading began_;
    Reading total_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe(std::string_view owner, std::span<const Metric> metrics) -> void;

auto describe_measurement() -> void;

}
