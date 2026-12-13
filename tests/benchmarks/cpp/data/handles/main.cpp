#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include "bench/runner.hpp"
#include "handles.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    using handles::Order;
    const auto counted = [](benchmark::Benchmark& family, int smallest = 1U << 6U, int largest = 1U << 21U) static {
        family.ArgName("count")->RangeMultiplier(8)->Range(smallest, largest)->Complexity(benchmark::oN);
    };
    counted(*benchmark::RegisterBenchmark("handles/find/sequential", handles::find, Order::sequential));
    counted(*benchmark::RegisterBenchmark("handles/find/shuffled", handles::find, Order::shuffled));
    counted(*benchmark::RegisterBenchmark("handles/find/zipf", handles::find, Order::zipf));
    counted(*benchmark::RegisterBenchmark("handles/find/cold", handles::find_cold), 1U << 12U, 1U << 18U);
    benchmark::RegisterBenchmark("handles/find/stale", handles::find_stale)->ArgName("percent")->Arg(0)->Arg(10)->Arg(50);
    counted(*benchmark::RegisterBenchmark("handles/add_remove/sequential", handles::add_remove, Order::sequential));
    counted(*benchmark::RegisterBenchmark("handles/add_remove/shuffled", handles::add_remove, Order::shuffled));
    benchmark::RegisterBenchmark("handles/entries", handles::entries)->ArgName("occupancy")->Arg(10)->Arg(50)->Arg(90);
}
