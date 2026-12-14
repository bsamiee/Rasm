#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <utility>

#include "bench/runner.hpp"
#include "handles.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    const auto counted = [](benchmark::Benchmark& family, int smallest = 1U << 6U, int largest = 1U << 21U) static {
        family.ArgName("count")->RangeMultiplier(8)->Range(smallest, largest)->Complexity(benchmark::oN);
    };
    const auto ordered = [](benchmark::State& state, auto measured, auto order) static { measured(state, order(static_cast<std::size_t>(state.range(0)))); };
    std::ranges::for_each(std::array{std::pair{"handles/find/sequential", handles::sequential}, std::pair{"handles/find/shuffled", handles::shuffled}, std::pair{"handles/find/zipf", handles::zipf}},
        [&](const auto& row) { counted(*benchmark::RegisterBenchmark(row.first, ordered, handles::find, row.second)); });
    std::ranges::for_each(std::array{std::pair{"handles/add_remove/sequential", handles::sequential}, std::pair{"handles/add_remove/shuffled", handles::shuffled}},
        [&](const auto& row) { counted(*benchmark::RegisterBenchmark(row.first, ordered, handles::add_remove, row.second)); });
    std::ranges::for_each(
        std::array{
            std::pair{"handles/register/growth", handles::register_growth},
            std::pair{"handles/register/rollback", handles::register_rollback},
            std::pair{"handles/find/foreign", handles::foreign},
        },
        [&](const auto& row) { counted(*benchmark::RegisterBenchmark(row.first, row.second)); });
    counted(*benchmark::RegisterBenchmark("handles/find/cold", handles::find_cold), 1U << 12U, 1U << 18U);
    benchmark::RegisterBenchmark("handles/find/stale", handles::find_stale)->ArgName("percent")->Arg(0)->Arg(10)->Arg(50);
    benchmark::RegisterBenchmark("handles/entries", handles::entries)->ArgName("occupancy")->Arg(10)->Arg(50)->Arg(90);
}
