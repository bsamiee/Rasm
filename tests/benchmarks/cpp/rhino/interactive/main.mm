#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <format>

#include "bench/runner.hpp"
#include "scene.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("interactive/display_list_define", interactive::display_list_define)->ArgName("parts")->RangeMultiplier(8)->Range(16, 1'024)->Complexity(benchmark::oAuto);
    std::ranges::for_each(magic_enum::enum_values<interactive::Program_kind>(), [](interactive::Program_kind kind) {
        benchmark::RegisterBenchmark(std::format("interactive/display_list_values_set/{}", magic_enum::enum_name(kind)), interactive::display_list_values_set, kind)
            ->ArgName("parts")
            ->RangeMultiplier(8)
            ->Range(16, 1'024)
            ->Complexity(benchmark::oAuto);
    });
    benchmark::RegisterBenchmark("interactive/resolve_candidates", interactive::resolve_candidates)->ArgName("candidates")->RangeMultiplier(4)->Range(16, 1'024)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/pick", interactive::pick)->ArgName("parts")->RangeMultiplier(8)->Range(16, 1'024)->Complexity(benchmark::oAuto);
    std::ranges::for_each(magic_enum::enum_values<interactive::Drag_coupling>(), [](interactive::Drag_coupling coupling) {
        benchmark::RegisterBenchmark(std::format("interactive/attract/{}", magic_enum::enum_name(coupling)), interactive::attract, coupling)
            ->ArgName("landmarks")
            ->RangeMultiplier(8)
            ->Range(8, 512)
            ->Complexity(benchmark::oAuto);
    });
}
