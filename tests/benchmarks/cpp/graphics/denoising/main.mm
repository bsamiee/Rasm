#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <functional>
#include <optional>
#include <span>
#include <string>
#include <vector>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::array<std::int64_t, 2>, 3> resolutions{{{512, 512}, {1920, 1080}, {3840, 2160}}};
constexpr std::int64_t pipelined_frames = 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sized(benchmark::Benchmark& registered, std::span<const std::array<std::int64_t, 2>> sizes = resolutions, std::optional<std::int64_t> frames = std::nullopt) -> void {
    registered.ArgNames(frames ? std::vector<std::string>{"width", "height", "frames"} : std::vector<std::string>{"width", "height"})->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN);
    std::ranges::for_each(sizes, [&registered, frames](const auto& size) {
        const auto [width, height] = size;
        registered.Args(frames ? std::vector{width, height, *frames} : std::vector{width, height});
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    if (const auto device = test::metal::select_device(); device) {
        record_gpu_context(*device);
    }
    const auto clock = std::ref(std::chrono::steady_clock::now);
    sized(*benchmark::RegisterBenchmark("denoising/execute/fast", denoising::execute, rasm_metal_denoise_quality_fast)->UseManualTime());
    sized(*benchmark::RegisterBenchmark("denoising/execute/balanced", denoising::execute, rasm_metal_denoise_quality_balanced)->UseManualTime());
    sized(*benchmark::RegisterBenchmark("denoising/commit/fast", denoising::commit, rasm_metal_denoise_quality_fast, clock)->UseRealTime());
    sized(*benchmark::RegisterBenchmark("denoising/commit/balanced", denoising::commit, rasm_metal_denoise_quality_balanced, clock)->UseRealTime());
    sized(*benchmark::RegisterBenchmark("denoising/pipelined", denoising::pipelined)->UseRealTime(), std::span{resolutions}.subspan<1U>(), pipelined_frames);
}
