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

using rasm::bench::denoising::Fixture_spec;

// --- [MODELS] --------------------------------------------------------------------------

struct Execute_row {
    std::string_view name;
    Fixture_spec spec;
    bool all_sizes;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::array<std::int64_t, 2>, 3> resolutions{{{512, 512}, {1920, 1080}, {3840, 2160}}};
constexpr std::array<std::array<std::int64_t, 2>, 2> hd_and_4k{{{1920, 1080}, {3840, 2160}}};
constexpr std::int64_t pipelined_frames = 2;

constexpr Fixture_spec beauty_fast{
    .format = rasm_metal_pixel_format_float4,
    .kind = rasm_metal_denoise_kind_beauty,
    .quality = rasm_metal_denoise_quality_fast,
    .flags = rasm_metal_denoise_flags_clean_aux,
    .use_albedo = true,
    .use_normal = true,
};

constexpr Fixture_spec beauty_balanced{
    .format = rasm_metal_pixel_format_float4,
    .kind = rasm_metal_denoise_kind_beauty,
    .quality = rasm_metal_denoise_quality_balanced,
    .flags = rasm_metal_denoise_flags_clean_aux,
    .use_albedo = true,
    .use_normal = true,
};

constexpr std::array<Execute_row, 9> execute_rows{
    Execute_row{.name = "denoising/execute/fast", .spec = beauty_fast, .all_sizes = true},
    Execute_row{.name = "denoising/execute/balanced", .spec = beauty_balanced, .all_sizes = true},
    Execute_row{
        .name = "denoising/execute/high",
        .spec =
            {
                .format = rasm_metal_pixel_format_float4,
                .kind = rasm_metal_denoise_kind_beauty,
                .quality = rasm_metal_denoise_quality_high,
                .flags = rasm_metal_denoise_flags_clean_aux,
                .use_albedo = true,
                .use_normal = true,
            },
        .all_sizes = true,
    },
    Execute_row{
        .name = "denoising/execute/half4",
        .spec =
            {
                .format = rasm_metal_pixel_format_half4,
                .kind = rasm_metal_denoise_kind_beauty,
                .quality = rasm_metal_denoise_quality_fast,
                .flags = rasm_metal_denoise_flags_clean_aux,
                .use_albedo = true,
                .use_normal = true,
            },
        .all_sizes = true,
    },
    Execute_row{
        .name = "denoising/execute/ldr_srgb",
        .spec =
            {
                .format = rasm_metal_pixel_format_float4,
                .kind = rasm_metal_denoise_kind_beauty,
                .quality = rasm_metal_denoise_quality_fast,
                .flags = static_cast<rasm_metal_denoise_flags>(rasm_metal_denoise_flags_clean_aux | rasm_metal_denoise_flags_ldr_srgb),
                .use_albedo = true,
                .use_normal = true,
            },
        .all_sizes = true,
    },
    Execute_row{
        .name = "denoising/execute/lightmap",
        .spec =
            {
                .format = rasm_metal_pixel_format_float4,
                .kind = rasm_metal_denoise_kind_lightmap,
                .quality = rasm_metal_denoise_quality_fast,
                .flags = rasm_metal_denoise_flags_none,
                .use_albedo = false,
                .use_normal = false,
            },
        .all_sizes = true,
    },
    Execute_row{
        .name = "denoising/execute/lightmap_directional",
        .spec =
            {
                .format = rasm_metal_pixel_format_float4,
                .kind = rasm_metal_denoise_kind_lightmap,
                .quality = rasm_metal_denoise_quality_fast,
                .flags = rasm_metal_denoise_flags_directional,
                .use_albedo = false,
                .use_normal = false,
            },
        .all_sizes = true,
    },
    Execute_row{
        .name = "denoising/execute/albedo",
        .spec =
            {
                .format = rasm_metal_pixel_format_float4,
                .kind = rasm_metal_denoise_kind_albedo,
                .quality = rasm_metal_denoise_quality_fast,
                .flags = rasm_metal_denoise_flags_none,
                .use_albedo = false,
                .use_normal = false,
            },
        .all_sizes = true,
    },
    Execute_row{
        .name = "denoising/execute/normal",
        .spec =
            {
                .format = rasm_metal_pixel_format_float4,
                .kind = rasm_metal_denoise_kind_normal,
                .quality = rasm_metal_denoise_quality_fast,
                .flags = rasm_metal_denoise_flags_none,
                .use_albedo = false,
                .use_normal = false,
            },
        .all_sizes = true,
    },
};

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
    record_gpu_context();
    describe("denoising", std::array{Metric{.name = "denoised_mse", .sampling = Sampling::context}});
    const std::function<std::chrono::steady_clock::time_point()> clock = std::ref(std::chrono::steady_clock::now);
    std::ranges::for_each(execute_rows, [&](const Execute_row& row) {
        const std::span<const std::array<std::int64_t, 2>> sizes = row.all_sizes ? std::span<const std::array<std::int64_t, 2>>{resolutions} : std::span<const std::array<std::int64_t, 2>>{hd_and_4k};
        sized(*benchmark::RegisterBenchmark(std::string{row.name}, denoising::execute, row.spec, clock)->UseManualTime(), sizes);
    });
    sized(*benchmark::RegisterBenchmark("denoising/commit/fast", denoising::commit, beauty_fast, clock)->UseRealTime());
    sized(*benchmark::RegisterBenchmark("denoising/commit/balanced", denoising::commit, beauty_balanced, clock)->UseRealTime());
    sized(*benchmark::RegisterBenchmark("denoising/pipelined", denoising::pipelined, clock)->UseRealTime(), std::span{hd_and_4k}, pipelined_frames);
    sized(*benchmark::RegisterBenchmark("denoising/metalfx/spatial", denoising::metalfx_spatial, clock)->UseManualTime(), std::span{hd_and_4k});
    sized(*benchmark::RegisterBenchmark("denoising/metalfx/temporal", denoising::metalfx_temporal, clock)->UseManualTime(), std::span{hd_and_4k});
}
