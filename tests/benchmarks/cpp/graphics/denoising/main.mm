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
#include <string_view>
#include <vector>

#include "bench/metric.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/gpu_case.hpp"

namespace {

using bench::denoising::Fixture_spec;

// --- [MODELS] --------------------------------------------------------------------------

struct Size {
    std::int64_t width;
    std::int64_t height;
};

struct Execute_row {
    std::string_view name;
    Fixture_spec spec;
};

struct Commit_row {
    std::string_view name;
    Fixture_spec spec;
    std::span<const Size> sizes;
    std::int64_t frames;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto beauty(metal_denoise_quality quality, metal_pixel_format format, metal_denoise_flags flags) -> Fixture_spec {
    return {.format = format, .kind = metal_denoise_kind_beauty, .quality = quality, .flags = static_cast<metal_denoise_flags>(metal_denoise_flags_clean_aux | flags)};
}

constexpr auto unguided(metal_denoise_kind kind, metal_denoise_flags flags) -> Fixture_spec {
    return {.format = metal_pixel_format_float4, .kind = kind, .quality = metal_denoise_quality_fast, .flags = flags};
}

auto sized(benchmark::Benchmark& registered, std::span<const Size> sizes, std::optional<std::int64_t> frames) -> void {
    registered.ArgNames(frames ? std::vector<std::string>{"width", "height", "frames"} : std::vector<std::string>{"width", "height"})->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN);
    std::ranges::for_each(sizes, [&registered, frames](Size size) { registered.Args(frames ? std::vector{size.width, size.height, *frames} : std::vector{size.width, size.height}); });
}

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array resolutions{Size{.width = 512, .height = 512}, Size{.width = 1920, .height = 1080}, Size{.width = 3840, .height = 2160}};

constexpr std::array execute_rows{
    Execute_row{.name = "denoising/execute/fast", .spec = beauty(metal_denoise_quality_fast, metal_pixel_format_float4, metal_denoise_flags_none)},
    Execute_row{.name = "denoising/execute/balanced", .spec = beauty(metal_denoise_quality_balanced, metal_pixel_format_float4, metal_denoise_flags_none)},
    Execute_row{.name = "denoising/execute/high", .spec = beauty(metal_denoise_quality_high, metal_pixel_format_float4, metal_denoise_flags_none)},
    Execute_row{.name = "denoising/execute/half4", .spec = beauty(metal_denoise_quality_fast, metal_pixel_format_half4, metal_denoise_flags_none)},
    Execute_row{.name = "denoising/execute/ldr_srgb", .spec = beauty(metal_denoise_quality_fast, metal_pixel_format_float4, metal_denoise_flags_ldr_srgb)},
    Execute_row{.name = "denoising/execute/lightmap", .spec = unguided(metal_denoise_kind_lightmap, metal_denoise_flags_none)},
    Execute_row{.name = "denoising/execute/lightmap_directional", .spec = unguided(metal_denoise_kind_lightmap, metal_denoise_flags_directional)},
    Execute_row{.name = "denoising/execute/albedo", .spec = unguided(metal_denoise_kind_albedo, metal_denoise_flags_none)},
    Execute_row{.name = "denoising/execute/normal", .spec = unguided(metal_denoise_kind_normal, metal_denoise_flags_none)}
};

constexpr std::array commit_rows{
    Commit_row{.name = "denoising/commit/fast", .spec = execute_rows[0].spec, .sizes = resolutions, .frames = 1},
    Commit_row{.name = "denoising/commit/balanced", .spec = execute_rows[1].spec, .sizes = resolutions, .frames = 1},
    Commit_row{.name = "denoising/commit/fast/overlapped", .spec = execute_rows[0].spec, .sizes = std::span{resolutions}.subspan(1U), .frames = 2}
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    record_gpu_context();
    describe("denoising", std::array{Metric{.name = "denoised_mse", .sampling = Sampling::context}});
    const std::function<std::chrono::steady_clock::time_point()> clock = std::ref(std::chrono::steady_clock::now);
    std::ranges::for_each(execute_rows,
        [&clock](const Execute_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, denoising::execute, row.spec, clock)->UseManualTime(), resolutions, std::nullopt); });
    std::ranges::for_each(
        commit_rows, [&clock](const Commit_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, denoising::commit, row.spec, clock)->UseRealTime(), row.sizes, row.frames); });
}
