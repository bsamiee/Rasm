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
#include <optional>
#include <ranges>
#include <string>
#include <type_traits>

#include "bench/pmu_counters.hpp"

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Run, std::invocable... Refill>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    Pmu_scope pmu{state};
    const auto iterations = std::views::iota(0ULL) | std::views::take_while([&](auto) { return state.KeepRunningBatch(batch); });
    const auto results = iterations | std::views::transform([&](auto) { return std::invoke(run); });
    auto last = std::ranges::fold_left(results, std::invoke_result_t<Run&>{}, [&](auto&&, auto result) {
        benchmark::DoNotOptimize(result);
        (std::ranges::for_each(state.skipped() ? std::nullopt : std::optional{std::ref(refill)},
             [&](auto work) {
                 const Scoped_measurement_pause pause{state, pmu};
                 work();
             }),
            ...);
        return result;
    });
    pmu.finish();
    return last;
}

template <std::invocable Run>
auto measure(benchmark::State& state, Run run) -> std::invoke_result_t<Run&> {
    return measure_batch(state, 1, std::ref(run));
}

template <Gpu_submission Submit>
auto measure_gpu(benchmark::State& state, Submit submit) -> void {
    auto& wall = state.counters.try_emplace("wall_ns", 0.0, benchmark::Counter::kAvgIterations).first->second;
    measure(state, [&] {
        const auto start = std::chrono::steady_clock::now();
        const auto seconds = std::invoke(submit);
        const std::chrono::duration<double, std::nano> elapsed = std::chrono::steady_clock::now() - start;
        wall.value += elapsed.count();
        std::ranges::for_each(seconds ? std::optional{*seconds} : std::nullopt, [&](double gpu) { state.SetIterationTime(gpu); });
        std::ranges::for_each(seconds ? std::nullopt : std::optional{std::cref(seconds.error())}, [&](auto error) { state.SkipWithError(error.get()); });
        return seconds.has_value();
    });
}

inline auto processed(benchmark::State& state, std::int64_t items, std::int64_t bytes) -> void {
    state.SetItemsProcessed(state.iterations() * items);
    state.SetBytesProcessed(state.iterations() * bytes);
    state.SetComplexityN(items);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

}
