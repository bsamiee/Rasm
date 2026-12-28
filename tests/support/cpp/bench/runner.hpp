#pragma once

#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ratio>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Run>
concept Workload = std::invocable<Run&> && std::default_initializable<std::invoke_result_t<Run&>> && std::movable<std::invoke_result_t<Run&>>;

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

class Cache_eviction {
public:
    Cache_eviction();
    explicit Cache_eviction(std::size_t bytes);

    auto operator()() noexcept -> void;

private:
    std::vector<std::byte> bytes_;
};

class Measurement {
public:
    explicit Measurement(benchmark::State& state [[clang::lifetimebound]]);

    Measurement(Measurement&&) = delete;
    auto operator=(Measurement&&) -> Measurement& = delete;
    ~Measurement();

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

template <Gpu_submission Submit, typename Clock = decltype(&std::chrono::steady_clock::now)>
auto measure_gpu(benchmark::State& state, benchmark::IterationCount batch, Submit submit, Clock now = std::chrono::steady_clock::now) -> std::expected<void, std::string> {
    std::chrono::duration<double, std::nano> wall{};
    const auto timed = [](double seconds) static {
        return std::isfinite(seconds) && seconds > 0.0 ? std::expected<double, std::string>{seconds} : std::unexpected{std::string{"GPU submission returned an invalid duration"}};
    };
    return measure_batch(state, batch, [&] {
        const auto started = std::invoke(now);
        const auto submitted = std::invoke(submit).and_then(timed);
        wall += std::invoke(now) - started;
        return submitted.transform([&](double seconds) { state.SetIterationTime(seconds); }).transform_error([&](const std::string& failure) {
            state.SkipWithError(failure);
            return failure;
        });
    }).transform([&] { state.counters["wall_ns"] = benchmark::Counter{wall.count(), benchmark::Counter::kAvgIterations}; });
}

inline auto processed(benchmark::State& state, std::int64_t items, std::integral auto bytes) -> void {
    state.SetItemsProcessed(state.iterations() * items);
    state.SetBytesProcessed(state.iterations() * static_cast<std::int64_t>(bytes));
    state.SetComplexityN(items);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

}
