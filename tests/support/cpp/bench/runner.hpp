#pragma once

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <span>
#include <string>
#include <type_traits>
#include <utility>

#include "bench/allocation_tracker.hpp"
#include "bench/host.hpp"
#include "bench/pmu_counters.hpp"

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto command_args(char** const argv, std::size_t count) noexcept -> std::span<char*> {
#pragma clang unsafe_buffer_usage begin
    return std::span<char*>{argv, count};
#pragma clang unsafe_buffer_usage end
}

template <std::invocable Run>
auto measure(benchmark::State& state, Run run) -> std::invoke_result_t<Run&> {
    const Pmu_scope pmu{state};
    std::invoke_result_t<Run&> last{};
    for (auto _ : state) {
        last = std::invoke(run);
        benchmark::DoNotOptimize(last);
    }
    return last;
}

template <std::invocable Run, std::invocable Refill>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, Run run, Refill refill) -> std::invoke_result_t<Run&> {
    Pmu_scope pmu{state};
    std::invoke_result_t<Run&> last{};
    while (state.KeepRunningBatch(batch)) {
        last = std::invoke(run);
        benchmark::DoNotOptimize(last);
        const Scoped_measurement_pause pause{state, pmu};
        std::invoke(refill);
    }
    return last;
}

template <Gpu_submission Submit>
auto measure_gpu(benchmark::State& state, Submit submit) -> void {
    const Pmu_scope pmu{state};
    for (auto _ : state) {
        const auto seconds = std::invoke(submit);
        if (!seconds) {
            state.SkipWithError(seconds.error());
            break;
        }
        state.SetIterationTime(*seconds);
    }
}

template <std::invocable Register>
auto run_main(std::span<char*> args, Register register_benchmarks) -> int {
    benchmark::MaybeReenterWithoutASLR(static_cast<int>(args.size()), args.data());
    record_host_context();
    const Allocation_scope allocation_scope{};
    static_cast<void>(std::invoke(std::move(register_benchmarks)));
    auto count = static_cast<int>(args.size());
    benchmark::Initialize(&count, args.data());
    return benchmark::ReportUnrecognizedArguments(count, args.data()) ? 1 : [] {
        static_cast<void>(benchmark::RunSpecifiedBenchmarks());
        benchmark::Shutdown();
        return 0;
    }();
}

}
