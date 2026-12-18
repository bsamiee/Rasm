#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <format>

#include "bench/runner.hpp"
#include "deformation.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("modeling/morph_apply/lattice", modeling::morph_apply)->ArgName("points")->RangeMultiplier(8)->Range(512, 262'144)->Complexity(benchmark::oAuto);
    std::ranges::for_each(magic_enum::enum_values<modeling::Cage_axis>(), [](modeling::Cage_axis axis) {
        benchmark::RegisterBenchmark(std::format("modeling/cage_refine/{}", magic_enum::enum_name(axis)), modeling::cage_refine, axis)
            ->ArgName("side")
            ->RangeMultiplier(2)
            ->Range(4, 16)
            ->Complexity(benchmark::oAuto);
    });
    std::ranges::for_each(magic_enum::enum_values<modeling::Proximity_mode>(), [](modeling::Proximity_mode mode) {
        benchmark::RegisterBenchmark(std::format("modeling/closest_points/{}", magic_enum::enum_name(mode)), modeling::closest_points, mode)
            ->ArgName("cells")
            ->Args({16})
            ->Args({48})
            ->Args({96})
            ->Complexity(benchmark::oAuto);
    });
}
