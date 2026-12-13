#include <benchmark/benchmark_api.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <span>
#include <string_view>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"

namespace {

using rasm::bench::imaging::bloom;
using rasm::bench::imaging::bokeh_gather;
using rasm::bench::imaging::Content;
using rasm::bench::imaging::convolution;
using rasm::bench::imaging::copy;
using rasm::bench::imaging::histogram;
using rasm::bench::imaging::kuwahara_quadrants;
using rasm::bench::imaging::kuwahara_sectors;
using rasm::bench::imaging::luminance_samples;
using rasm::bench::imaging::resolutions;
using rasm::bench::imaging::row_sort;
using rasm::bench::imaging::sized;
using rasm::bench::imaging::swept;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> bokeh_radii{4, 16, 48};
constexpr std::array<std::int64_t, 2> bloom_levels{4, 8};
constexpr std::array<std::int64_t, 2> copy_mebibytes{16, 256};
constexpr std::array<std::string_view, 12> entries{
    "convolution",
    "convolution_tiled",
    "convolution_tensor_tiled",
    "histogram_accumulate",
    "luminance_samples",
    "spans",
    "image_row_sort",
    "bokeh_gather",
    "kuwahara_quadrants",
    "kuwahara_sectors",
    "bloom_downsample",
    "bloom_merge",
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        static_cast<void>(rasm::test::metal::Compute_harness::open(RASM_IMAGING_METALLIB).transform([](const rasm::test::metal::Compute_harness& harness) {
            rasm::bench::record_gpu_context(harness.device());
            rasm::bench::record_pipeline_context(harness, entries);
        }));
        return std::array{
            sized(benchmark::RegisterBenchmark("imaging/convolution/3x3", convolution<3U, false>)),
            sized(benchmark::RegisterBenchmark("imaging/convolution/5x5", convolution<5U, false>)),
            sized(benchmark::RegisterBenchmark("imaging/convolution/9x9", convolution<9U, false>)),
            sized(benchmark::RegisterBenchmark("imaging/convolution_tiled/3x3", convolution<3U, true>)),
            sized(benchmark::RegisterBenchmark("imaging/convolution_tiled/5x5", convolution<5U, true>)),
            sized(benchmark::RegisterBenchmark("imaging/convolution_tiled/9x9", convolution<9U, true>)),
            sized(benchmark::RegisterBenchmark("imaging/histogram/natural", histogram<Content::natural>)),
            sized(benchmark::RegisterBenchmark("imaging/histogram/flat", histogram<Content::flat>)),
            sized(benchmark::RegisterBenchmark("imaging/luminance_samples", luminance_samples)),
            sized(benchmark::RegisterBenchmark("imaging/row_sort", row_sort)),
            swept(benchmark::RegisterBenchmark("imaging/bokeh_gather", bokeh_gather), "radius", std::span{resolutions}.subspan(1U, 1U), bokeh_radii),
            sized(benchmark::RegisterBenchmark("imaging/kuwahara/quadrants", kuwahara_quadrants)),
            sized(benchmark::RegisterBenchmark("imaging/kuwahara/sectors", kuwahara_sectors)),
            swept(benchmark::RegisterBenchmark("imaging/bloom", bloom), "levels", resolutions, bloom_levels)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("imaging/copy", copy)->ArgName("mebibytes")->Arg(copy_mebibytes[0])->Arg(copy_mebibytes[1])->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN),
        };
    });
}
