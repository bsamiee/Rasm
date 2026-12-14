#pragma once

#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <chrono>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <type_traits>
#include <utility>

#include "bench/measurement.hpp"

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Run>
concept Workload = std::invocable<Run&> && std::default_initializable<std::invoke_result_t<Run&>>;

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// Returns the last result, or the one a skipped case stopped at
template <Workload Run, std::invocable... Refill>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    Measurement measurement{state};
    auto last = std::ranges::fold_left(
        std::views::iota(0ULL) | std::views::take_while([&](auto) { return state.KeepRunningBatch(batch); }), std::invoke_result_t<Run&>{}, [&](auto, auto) -> std::invoke_result_t<Run&> {
            auto result = std::invoke(run);
            benchmark::DoNotOptimize(result);
            (measurement.outside(refill), ...);
            return result;
        });
    measurement.finish();
    return last;
}

template <Workload Run>
auto measure(benchmark::State& state, Run run) -> std::invoke_result_t<Run&> {
    Measurement measurement{state};
    auto last = std::accumulate(state.begin(), state.end(), std::invoke_result_t<Run&>{}, [&](auto held, auto) -> std::invoke_result_t<Run&> {
        auto result = state.skipped() ? std::move(held) : std::invoke(run);
        benchmark::DoNotOptimize(result);
        return result;
    });
    measurement.finish();
    return last;
}

template <Gpu_submission Submit>
auto measure_gpu(benchmark::State& state, Submit submit) -> void {
    std::chrono::duration<double, std::nano> elapsed{};
    measure(state, [&] {
        const auto start = Measurement::process.now();
        const auto seconds = std::invoke(submit);
        elapsed += Measurement::process.now() - start;
        seconds ? state.SetIterationTime(*seconds) : state.SkipWithError(seconds.error());
        return seconds.has_value();
    });
    state.counters["wall_ns"] = benchmark::Counter{elapsed.count(), benchmark::Counter::kAvgIterations};
}

inline auto processed(benchmark::State& state, std::int64_t items, std::int64_t bytes) -> void {
    state.SetItemsProcessed(state.iterations() * items);
    state.SetBytesProcessed(state.iterations() * bytes);
    state.SetComplexityN(items);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

auto run(std::span<char*> arguments) noexcept -> int;

}
