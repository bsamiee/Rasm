#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include "bench/runner.hpp"
#include "cases.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
            benchmark::RegisterBenchmark("viewport/depth_image_render", viewport::depth_image_render)
                ->ArgNames({"width", "height"})
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
        ->Complexity(benchmark::oN);
}
