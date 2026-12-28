#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include "bench/runner.hpp"
#include "morphs.hpp"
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
    benchmark::RegisterBenchmark("modeling/morph_points", run, modeling::morph_points)->ArgName("points")->RangeMultiplier(8)->Range(512, 262'144)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("modeling/morph_mesh", run, modeling::morph_mesh)->ArgName("side")->RangeMultiplier(4)->Range(16, 256)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("modeling/mesh_difference", run, modeling::mesh_difference)->ArgName("workers")->Arg(1)->Arg(4)->UseRealTime();
    benchmark::RegisterBenchmark("modeling/subd_copies", run, modeling::subd_copies)->ArgName("workers")->Arg(1)->Arg(4)->UseRealTime();
}
