#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include "bench/runner.hpp"
#include "cases.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("events/deliver_to", events::deliver_to)->ArgName("subscribers")->RangeMultiplier(4)->Range(1, 64)->Complexity(benchmark::oN);
}
