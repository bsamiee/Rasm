#include <benchmark/benchmark_api.h>
#include <benchmark/types.h>

#include <array>
#include <cstddef>

#include "bench/runner.hpp"
#include "handles.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto counted = [](benchmark::Benchmark* const family, int smallest = 1 << 6, int largest = 1 << 21) static {
    return family->ArgName("count")->RangeMultiplier(8)->Range(smallest, largest)->Complexity(benchmark::oN);
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    namespace handles = rasm::bench::handles;
    using handles::Order;
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array{
            counted(benchmark::RegisterBenchmark("handles/find/sequential", handles::find<Order::sequential>)),
            counted(benchmark::RegisterBenchmark("handles/find/shuffled", handles::find<Order::shuffled>)),
            counted(benchmark::RegisterBenchmark("handles/find/zipf", handles::find<Order::zipf>)),
            counted(benchmark::RegisterBenchmark("handles/find/cold", handles::find_cold), 1 << 12, 1 << 18),
            benchmark::RegisterBenchmark("handles/find/stale", handles::find_stale)->ArgName("percent")->Arg(0)->Arg(10)->Arg(50),
            counted(benchmark::RegisterBenchmark("handles/add_remove/sequential", handles::add_remove<Order::sequential>)),
            counted(benchmark::RegisterBenchmark("handles/add_remove/shuffled", handles::add_remove<Order::shuffled>)),
            benchmark::RegisterBenchmark("handles/entries", handles::entries)->ArgName("occupancy")->Arg(10)->Arg(50)->Arg(90),
        };
    });
}
