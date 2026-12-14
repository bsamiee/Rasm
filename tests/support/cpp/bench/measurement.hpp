#pragma once

#include <benchmark/state.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <vector>

#include "bench/host.hpp"
#include "bench/reading.hpp"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Count {
    std::string name;
    std::function<std::uint64_t()> read;
};

struct Meter {
    std::function<Reading()> start;
    std::function<Reading()> stop;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Measurement final {
public:
    explicit Measurement(benchmark::State& state [[clang::lifetimebound]], std::vector<Count> counts = {});

    Measurement(Measurement&&) = delete;
    auto operator=(Measurement&&) -> Measurement& = delete;
    ~Measurement() = default;

    template <std::invocable Work>
    auto outside(Work& work) -> void {
        const auto refill = state_.skipped() ? std::nullopt : std::optional{std::ref(work)};
        std::ranges::for_each(refill, [this](auto perform) {
            const benchmark::ScopedPauseTiming timing{state_};
            pause();
            std::invoke(perform);
            resume();
        });
    }

    template <typename Result>
    auto finish(Result result) -> Result {
        publish();
        return result;
    }

private:
    auto publish() -> void;
    auto pause() -> void;
    auto resume() -> void;

    benchmark::State& state_;
    bool counting_;
    std::optional<Thermal> thermal_;
    std::vector<Count> counts_;
    Meter meter_;
    Reading overhead_;
    Reading began_;
    Reading total_;
    std::vector<std::uint64_t> counts_began_;
    std::vector<std::uint64_t> counts_total_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto describe_measurement() -> void;

}
