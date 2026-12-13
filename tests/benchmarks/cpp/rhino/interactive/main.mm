#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include <array>
#include <cstddef>

#include "bench/runner.hpp"
#include "cases.hpp"

namespace interactive = rasm::bench::interactive;

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    ON::Begin();
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array{
            benchmark::RegisterBenchmark("interactive/evaluate/arithmetic", interactive::evaluate, interactive::Program::arithmetic)->ArgName("parts")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("interactive/evaluate/trig_placed", interactive::evaluate, interactive::Program::trig_placed)->ArgName("parts")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("interactive/prepare/settled", interactive::prepare, interactive::Motion::settled)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("interactive/prepare/animating", interactive::prepare, interactive::Motion::animating)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("interactive/validate_list_rows", interactive::validate_list_rows)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("interactive/set_list_values", interactive::set_list_values)->ArgName("components")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("interactive/pick/perspective", interactive::pick, interactive::Projection::perspective)->ArgName("parts")->RangeMultiplier(10)->Range(200, 20000)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("interactive/pick/parallel", interactive::pick, interactive::Projection::parallel)->ArgName("parts")->RangeMultiplier(10)->Range(200, 20000)->Complexity(benchmark::oN),
        };
    });
}
