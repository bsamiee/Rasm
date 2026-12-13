#include <benchmark/benchmark_api.h>

#include <array>
#include <cstddef>

#include "bench/runner.hpp"
#include "cases.hpp"

namespace viewport = rasm::bench::viewport;

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    ON::Begin();
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array{
            benchmark::RegisterBenchmark("viewport/depth_image_render", viewport::depth_image_render)
                ->ArgNames({"width", "height"})
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->Complexity(benchmark::oN),
        };
    });
}
