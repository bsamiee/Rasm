#include <benchmark/benchmark_api.h>

#include <array>
#include <cstddef>

#include "bench/runner.hpp"
#include "cases.hpp"

namespace events = rasm::bench::events;

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    ON::Begin();
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array{
            benchmark::RegisterBenchmark("events/deliver_to", events::deliver_to)->ArgName("subscribers")->RangeMultiplier(4)->Range(1, 64)->Complexity(benchmark::oN),
        };
    });
}
