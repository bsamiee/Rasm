#pragma once

#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <concepts>
#include <expected>
#include <functional>
#include <string>
#include <type_traits>

#include "bench/pmu_counters.hpp"

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Run>
auto measure(benchmark::State& state, Run run) -> std::invoke_result_t<Run&> {
    Pmu_scope pmu{state};
    std::invoke_result_t<Run&> last{};
    for (const auto _ : state) {
        last = std::invoke(run);
        benchmark::DoNotOptimize(last);
        if (state.skipped()) {
            break;
        }
    }
    pmu.finish();
    return last;
}

template <std::invocable Run, std::invocable Refill>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, Run run, Refill refill) -> std::invoke_result_t<Run&> {
    Pmu_scope pmu{state};
    std::invoke_result_t<Run&> last{};
    while (state.KeepRunningBatch(batch)) {
        last = std::invoke(run);
        benchmark::DoNotOptimize(last);
        if (state.skipped()) {
            break;
        }
        const Scoped_measurement_pause pause{state, pmu};
        std::invoke(refill);
    }
    pmu.finish();
    return last;
}

template <Gpu_submission Submit>
auto measure_gpu(benchmark::State& state, Submit submit) -> void {
    Pmu_scope pmu{state};
    for (const auto _ : state) {
        const auto seconds = std::invoke(submit);
        if (!seconds) {
            state.SkipWithError(seconds.error());
            break;
        }
        state.SetIterationTime(*seconds);
    }
    pmu.finish();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

}
