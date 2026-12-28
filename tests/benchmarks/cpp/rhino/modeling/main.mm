#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <format>

#include "bench/runner.hpp"
#include "deformation.hpp"
#include "pieces.hpp"
#include "rhino_host/runtime.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    constexpr auto run = [](benchmark::State& state, auto operation, auto... arguments) static {
        @autoreleasepool {
            with_geometry_kernel(state, [&] { operation(state, arguments...); });
        }
    };
    benchmark::RegisterBenchmark("modeling/morph_apply/lattice", run, modeling::morph_apply)->ArgName("points")->RangeMultiplier(8)->Range(512, 262'144)->Arg(4'103)->Complexity(benchmark::oAuto);
    std::ranges::for_each(magic_enum::enum_values<modeling::Cage_axis>(), [&](modeling::Cage_axis axis) {
        benchmark::RegisterBenchmark(std::format("modeling/cage_refine/{}", magic_enum::enum_name(axis)), run, modeling::cage_refine, axis)
            ->ArgName("side")
            ->RangeMultiplier(2)
            ->Range(4, 16)
            ->Complexity(benchmark::oAuto);
    });
    benchmark::RegisterBenchmark("modeling/mesh_difference", run, modeling::mesh_difference)->ArgName("workers")->Arg(1)->Arg(4)->UseRealTime();
    benchmark::RegisterBenchmark("modeling/subd_copies", run, modeling::subd_copies)->ArgName("workers")->Arg(1)->Arg(4)->UseRealTime();
}
