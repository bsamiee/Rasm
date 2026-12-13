#include <benchmark/benchmark_api.h>

#include <array>
#include <cstddef>

#include "bench/runner.hpp"
#include "cases.hpp"

namespace modeling = rasm::bench::modeling;

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    ON::Begin();
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array{
            benchmark::RegisterBenchmark("modeling/points_morph/bend", modeling::points_morph<modeling::Morph::bend>)->ArgName("points")->RangeMultiplier(10)->Range(1000, 1'000'000)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("modeling/points_morph/flow", modeling::points_morph<modeling::Morph::flow>)->ArgName("points")->RangeMultiplier(10)->Range(1000, 1'000'000)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("modeling/points_morph/lattice", modeling::points_morph<modeling::Morph::lattice>)->ArgName("points")->RangeMultiplier(10)->Range(1000, 1'000'000)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("modeling/cage_refine", modeling::cage_refine)->ArgName("side")->RangeMultiplier(2)->Range(4, 32)->Complexity(benchmark::oN),
        };
    });
}
