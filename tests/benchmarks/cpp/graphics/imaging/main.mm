#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <format>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> full_hd{1920, 1080};
constexpr std::array resolutions{std::array<std::int64_t, 2>{512, 512}, full_hd, std::array<std::int64_t, 2>{3840, 2160}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sized(benchmark::Benchmark& registered) -> void {
    std::ranges::for_each(resolutions, [&registered](const auto& size) {
        const auto& [width, height] = size;
        registered.ArgPair(width, height);
    });
    registered.ArgNames({"width", "height"})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    if (const auto device = test::metal::select_device(); device) {
        record_gpu_context(*device);
    }
    std::ranges::for_each(std::array{false, true}, [](bool tiled) {
        std::ranges::for_each(std::array{3U, 5U, 9U}, [tiled](std::uint32_t side) {
            sized(*benchmark::RegisterBenchmark(std::format("imaging/convolution{}/{}x{}", tiled ? "_tiled" : "", side, side), imaging::convolution, side, tiled));
        });
    });
    sized(*benchmark::RegisterBenchmark("imaging/histogram/natural", imaging::histogram, imaging::Content::natural));
    sized(*benchmark::RegisterBenchmark("imaging/histogram/flat", imaging::histogram, imaging::Content::flat));
    sized(*benchmark::RegisterBenchmark("imaging/luminance_samples", imaging::luminance_samples));
    sized(*benchmark::RegisterBenchmark("imaging/row_sort", imaging::row_sort));
    benchmark::RegisterBenchmark("imaging/bokeh_gather", imaging::bokeh_gather)
        ->ArgsProduct({{full_hd[0]}, {full_hd[1]}, {4, 16, 48}})
        ->ArgNames({"width", "height", "radius"})
        ->UseManualTime()
        ->Unit(benchmark::kMicrosecond);
    sized(*benchmark::RegisterBenchmark("imaging/kuwahara/quadrants", imaging::kuwahara_quadrants));
    sized(*benchmark::RegisterBenchmark("imaging/kuwahara/sectors", imaging::kuwahara_sectors));
    auto& bloom = *benchmark::RegisterBenchmark("imaging/bloom", imaging::bloom);
    std::ranges::for_each(resolutions, [&bloom](const auto& size) {
        const auto& [width, height] = size;
        bloom.ArgsProduct({{width}, {height}, {4, 8}});
    });
    bloom.ArgNames({"width", "height", "levels"})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
    benchmark::RegisterBenchmark("imaging/copy", imaging::copy)
        ->ArgName("mebibytes")
        ->Arg(16)
        ->Arg(256)
        ->UseManualTime()
        ->Unit(benchmark::kMicrosecond)
        ->Complexity(benchmark::oN);
}
