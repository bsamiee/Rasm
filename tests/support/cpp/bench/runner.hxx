#pragma once

#include <concepts>
#include <cstddef>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>
#include <vector>

#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Run>
concept Workload = std::invocable<Run&> && std::default_initializable<std::invoke_result_t<Run&>> && std::movable<std::invoke_result_t<Run&>>;

class Cache_eviction {
public:
    explicit Cache_eviction(std::optional<std::size_t> bytes = {});

    auto operator()() noexcept -> void;

private:
    std::vector<std::byte> bytes_;
};

struct Pipeline_settings {
    std::optional<std::filesystem::path> capture_directory{};
    bool validation{};
};

class Measurement {
public:
    explicit Measurement(benchmark::State& state [[clang::lifetimebound]]);

    Measurement(Measurement&&) = delete;
    auto operator=(Measurement&&) -> Measurement& = delete;
    ~Measurement();

    static auto pipelines() noexcept -> const Pipeline_settings&;

    auto resume() -> void;
    auto pause() -> void;
    auto publish() -> void;

private:
    struct Meter;

    benchmark::State& state_;
    std::unique_ptr<Meter> meter_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Workload Run, std::invocable... Prepare>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, Run run, Prepare... prepare) -> std::invoke_result_t<Run&> {
    std::invoke_result_t<Run&> result{};
    Measurement measurement{state};
    const auto pause_for = [&](auto& step) {
        measurement.pause();
        {
            const benchmark::ScopedPauseTiming untimed{state};
            std::invoke_r<void>(step);
        }
        measurement.resume();
    };
    measurement.resume();
    while (state.KeepRunningBatch(batch)) {
        (pause_for(prepare), ...);
        result = std::invoke(run);
        benchmark::DoNotOptimize(result);
    }
    measurement.publish();
    return result;
}

template <typename Run, typename... Prepare>
auto measure(benchmark::State& state, Run&& run, Prepare&&... prepare) {
    return measure_batch(state, 1, std::forward<Run>(run), std::forward<Prepare>(prepare)...);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

}
