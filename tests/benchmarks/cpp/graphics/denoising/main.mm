#include <benchmark/benchmark_api.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"

namespace {

using rasm::bench::denoising::commit;
using rasm::bench::denoising::execute;
using rasm::bench::denoising::pipelined;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::array<std::int64_t, 2>, 3> resolutions{{{512, 512}, {1920, 1080}, {3840, 2160}}};
constexpr std::int64_t pipelined_frames = 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sized(benchmark::Benchmark* registered, std::span<const std::array<std::int64_t, 2>> sizes, std::span<const std::int64_t> tail = {}) -> benchmark::Benchmark* {
    std::ranges::for_each(sizes, [registered, tail](const auto& size) {
        auto arguments = std::vector<std::int64_t>{size[0], size[1]};
        arguments.append_range(tail);
        registered->Args(arguments);
    });
    return registered->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        static_cast<void>(rasm::test::metal::select_device().transform(rasm::bench::record_gpu_context));
        const std::array frames{pipelined_frames};
        return std::array{
            sized(benchmark::RegisterBenchmark("denoising/execute/fast", execute<rasm_metal_denoise_quality_fast>), resolutions)->ArgNames({"width", "height"})->UseManualTime(),
            sized(benchmark::RegisterBenchmark("denoising/execute/balanced", execute<rasm_metal_denoise_quality_balanced>), resolutions)->ArgNames({"width", "height"})->UseManualTime(),
            sized(benchmark::RegisterBenchmark("denoising/commit/fast", commit<rasm_metal_denoise_quality_fast>), resolutions)->ArgNames({"width", "height"})->UseRealTime(),
            sized(benchmark::RegisterBenchmark("denoising/commit/balanced", commit<rasm_metal_denoise_quality_balanced>), resolutions)->ArgNames({"width", "height"})->UseRealTime(),
            sized(benchmark::RegisterBenchmark("denoising/pipelined", pipelined), std::span{resolutions}.subspan(1U), frames)->ArgNames({"width", "height", "frames"})->UseRealTime(),
        };
    });
}
