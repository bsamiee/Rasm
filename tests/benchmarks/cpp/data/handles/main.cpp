#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include "bench/runner.hpp"
#include "handles.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    const auto counted = [](benchmark::Benchmark& family, int smallest = 1U << 6U, int largest = 1U << 21U) static {
        family.ArgName("count")->RangeMultiplier(8)->Range(smallest, largest)->Complexity(benchmark::oN);
    };
    std::ranges::for_each(
        std::array{
            std::pair{"handles/find/sequential", handles::Order::sequential}, std::pair{"handles/find/shuffled", handles::Order::shuffled}, std::pair{"handles/find/zipf", handles::Order::zipf}},
        [&](const auto& row) { counted(*benchmark::RegisterBenchmark(row.first, handles::find, row.second)); });
    std::ranges::for_each(std::array{std::pair{"handles/add_remove/sequential", handles::Order::sequential}, std::pair{"handles/add_remove/shuffled", handles::Order::shuffled}},
        [&](const auto& row) { counted(*benchmark::RegisterBenchmark(row.first, handles::add_remove, row.second)); });
    std::ranges::for_each(std::array{std::pair{"handles/register/growth", false}, std::pair{"handles/register/rollback", true}},
        [&](const auto& row) { counted(*benchmark::RegisterBenchmark(row.first, handles::register_batch, row.second)); });
    counted(*benchmark::RegisterBenchmark("handles/find/foreign", handles::foreign));
    counted(*benchmark::RegisterBenchmark("handles/find/cold", handles::find_cold), 1U << 12U, 1U << 18U);
    benchmark::RegisterBenchmark("handles/find/stale", handles::find_stale)->ArgName("percent")->Arg(0)->Arg(10)->Arg(50);
    benchmark::RegisterBenchmark("handles/entries", handles::entries)->ArgName("occupancy")->Arg(10)->Arg(50)->Arg(90);
}
