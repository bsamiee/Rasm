#include <benchmark/benchmark_api.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <format>
#include <span>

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
constexpr std::array sides{3U, 5U, 9U};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        static_cast<void>(rasm::test::metal::select_device().transform(rasm::bench::record_gpu_context));
        std::ranges::for_each(std::array{false, true}, [](bool tiled) {
            std::ranges::for_each(sides, [tiled](std::uint32_t side) {
                static_cast<void>(sized(benchmark::RegisterBenchmark(std::format("imaging/convolution{}/{}x{}", tiled ? "_tiled" : "", side, side), convolution, side, tiled)));
            });
        });
        return std::array{
            sized(benchmark::RegisterBenchmark("imaging/histogram/natural", histogram, Content::natural)),
            sized(benchmark::RegisterBenchmark("imaging/histogram/flat", histogram, Content::flat)),
            sized(benchmark::RegisterBenchmark("imaging/luminance_samples", luminance_samples)),
            sized(benchmark::RegisterBenchmark("imaging/row_sort", row_sort)),
            swept(benchmark::RegisterBenchmark("imaging/bokeh_gather", bokeh_gather), "radius", std::span{resolutions}.subspan(1U, 1U), bokeh_radii),
            sized(benchmark::RegisterBenchmark("imaging/kuwahara/quadrants", kuwahara_quadrants)),
            sized(benchmark::RegisterBenchmark("imaging/kuwahara/sectors", kuwahara_sectors)),
            swept(benchmark::RegisterBenchmark("imaging/bloom", bloom), "levels", resolutions, bloom_levels)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("imaging/copy", copy)
                ->ArgName("mebibytes")
                ->Arg(copy_mebibytes[0])
                ->Arg(copy_mebibytes[1])
                ->UseManualTime()
                ->Unit(benchmark::kMicrosecond)
                ->Complexity(benchmark::oN),
        };
    });
}
