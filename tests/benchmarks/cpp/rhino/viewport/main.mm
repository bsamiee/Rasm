#include <benchmark/benchmark_api.h>

#include "bench/runner.hpp"
#include "cases.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("viewport/depth_scene_render", viewport::depth_scene_render)->ArgNames({"width", "height"})->Args({1920, 1080})->Args({3840, 2160});
}
