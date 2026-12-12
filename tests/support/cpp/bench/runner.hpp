#pragma once

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <functional>
#include <span>
#include <string>
#include <type_traits>
#include <utility>

#include "bench/allocation_tracker.hpp"
#include "bench/barriers.hpp"
#include "bench/pmu_counters.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto command_args(char** const argv, std::size_t count) noexcept -> std::span<char*> {
#pragma clang unsafe_buffer_usage begin
    return std::span<char*>{argv, count};
#pragma clang unsafe_buffer_usage end
}

inline auto record_host_context() -> void {
    const bool pinned = pin_performance_core();
    const Cache_geometry geometry = detected_cache_geometry();
    benchmark::AddCustomContext("pcore_pinned", pinned ? "true" : "false");
    benchmark::AddCustomContext("cache_line_bytes", std::to_string(geometry.line_bytes));
    benchmark::AddCustomContext("llc_eviction_bytes", std::to_string(geometry.eviction_bytes));
}

template <std::invocable Run, typename... Reset>
    requires(std::invocable<Reset&, std::invoke_result_t<Run&>&> && ...)
auto measure(benchmark::State& state, Run run, Reset... reset) -> std::invoke_result_t<Run&> {
    std::invoke_result_t<Run&> last{};
    std::conditional_t<sizeof...(Reset) == 0U, const Pmu_scope, Pmu_scope> pmu{state};
    while (state.KeepRunning()) {
        if constexpr (sizeof...(Reset) != 0U) {
            const Scoped_measurement_pause pause{state, pmu};
            (std::invoke(reset, last), ...);
        }
        last = std::invoke(run);
        benchmark::DoNotOptimize(last);
        benchmark::ClobberMemory();
    }
    return last;
}

template <std::invocable Register>
auto run_main(std::span<char*> args, Register register_benchmarks) -> int {
    record_host_context();
    const Allocation_scope allocation_scope{};
    const auto registered = std::invoke(std::move(register_benchmarks));
    if (std::ranges::any_of(registered, [](const benchmark::Benchmark* entry) static noexcept { return entry == nullptr; })) {
        return 1;
    }
    auto count = static_cast<int>(args.size());
    benchmark::Initialize(&count, args.data());
    if (benchmark::ReportUnrecognizedArguments(count, args.data())) {
        return 1;
    }
    std::size_t ran = benchmark::RunSpecifiedBenchmarks();
    benchmark::DoNotOptimize(ran);
    benchmark::Shutdown();
    return 0;
}

}
