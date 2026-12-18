#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/finish/film.h"
#include "graphics/imaging/finish/grain.h"
#include "graphics/imaging/finish/jpeg.h"
#include "graphics/imaging/finish/television.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Texture_binding;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> palette_sizes{16, 64};
constexpr std::array<std::int64_t, 2> jpeg_generations{1, 4};
constexpr std::int32_t video_lines = 480;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto floyd_steinberg_weights(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::array<std::array<float, 4>, 6> weights{
        std::array{0.0F, 0.0F, 0.0F, 0.0F},
        std::array{0.0F, 0.0F, 0.0F, 0.0F},
        std::array{7.0F / 16.0F, 0.0F, 0.0F, 0.0F},
        std::array{3.0F / 16.0F, 0.0F, 0.0F, 0.0F},
        std::array{5.0F / 16.0F, 0.0F, 0.0F, 0.0F},
        std::array{1.0F / 16.0F, 0.0F, 0.0F, 0.0F}
    };
    return texels_of(harness, MTLSizeMake(3U, 2U, 1U), weights);
}

auto threshold_tile_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t side = 8U;
    const auto entries = std::views::indices(side * side) | std::views::transform([](std::uint32_t idx) {
        const float value = (static_cast<float>((idx * 37U + 13U) % 64U) + 0.5F) / 64.0F;
        return std::array{value, value, value, 1.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(side, side, 1U), entries);
}

auto wavefront_of(const Compute_harness& harness, Extent extent, std::string entry, id<MTLBuffer> _Nonnull settings, id<MTLTexture> _Nonnull weights, std::vector<Texture_binding> reads)
    -> std::expected<Gpu_workload, Compute_error> {
    const std::size_t tiles_x = (extent.width + dither_tile_width - 1U) / dither_tile_width;
    const std::size_t tiles_y = (extent.height + dither_tile_height - 1U) / dither_tile_height;
    return filter_of(harness,
        extent,
        {.entry = std::move(entry),
            .buffers = {{.index = 0, .buffer = settings}},
            .textures = std::move(reads),
            .threadgroup_memory = {{.index = 0, .length = std::min<NSUInteger>(dither_tile_rows, weights.height) * dither_tile_span * sizeof(std::array<float, 3>)}},
            .threadgroup = MTLSizeMake(32U, 1U, 1U),
            .indirect_resources = {weights},
            .threadgroups = MTLSizeMake(tiles_x, tiles_y, 1U)});
}

auto scaled(std::size_t factor) {
    return [factor](Gpu_workload workload) {
        workload.complexity *= factor;
        return workload;
    };
}

[[gnu::aligned(128)]] auto uniform_diffusion_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return floyd_steinberg_weights(harness).and_then([&](id<MTLTexture> weights) {
            const Uniform_parameters settings{.max_code = 15.0F, .amount = 1.0F, .dither = {.thresholds = {}, .weights = table_handle(weights), .offset = 1, .period = 0U}};
            return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) { return wavefront_of(harness, extent, "uniform_diffusion_kernel", record, weights, {}); });
        });
    });
}

[[gnu::aligned(128)]] auto palette_diffusion_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto colors = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLTexture> weights, id<MTLTexture> entries) {
                const Palette_parameters settings{.strength = 1.0F, .dither = {.thresholds = {}, .weights = table_handle(weights), .offset = 1, .period = 0U}};
                return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) {
                    return wavefront_of(harness, extent, "palette_diffusion_kernel", record, weights, {{.index = 2, .texture = entries}}).transform(scaled(colors));
                });
            },
            floyd_steinberg_weights(harness),
            ramp_of(harness, colors, 0U));
    });
}

[[gnu::aligned(128)]] auto palette_blue_noise_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto colors = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLTexture> thresholds, id<MTLTexture> entries, id<MTLBuffer> origin) {
                const Palette_parameters settings{.strength = 0.85F, .dither = {.thresholds = table_handle(thresholds), .weights = {}, .offset = 0, .period = 0U}};
                return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) {
                    return filter_of(harness,
                        extent,
                        {.entry = "palette_blue_noise",
                            .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 2, .texture = entries}},
                            .indirect_resources = {thresholds}})
                        .transform(scaled(colors));
                });
            },
            threshold_tile_of(harness),
            ramp_of(harness, colors, 0U),
            harness.upload(std::views::single(metal_grid_origin{})));
    });
}

[[gnu::aligned(128)]] auto damage_marks_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr float hairs = 3.0F;
    constexpr float hair_length = 48.0F;
    const Spot_parameters spot{
        .elements =
            {.density = uniform_varying(0.25F),
                .size = uniform_varying(0.002F),
                .gain = uniform_varying(1.0F),
                .seed = default_seed(0U),
                .spacing = 0.08F,
                .evenness = 0.0F,
                .growth = 1.0F,
                .rise = 0.0F,
                .lifetime = 0.0F,
                .onset = 0.5F,
                .time = 0.0F,
                .zoom = 0.0F,
                .parallax = 0.0F,
                .fade = 0.0F,
                .levels = 1U,
                .flying = 0U,
                .travel = {}},
        .mark = {.likelihood = 1.0F, .white = 0.35F, .seed = default_seed(0U)},
        .softness = 0.2F
    };
    const Damage_marks marks{
        .specks = spot,
        .dirt = spot,
        .blotches = spot,
        .scratches = {.likelihood = 1.0F, .white = 0.4F, .seed = default_seed(1U)},
        .scratch_count = 6.0F,
        .scratch_width = 1.5F,
        .scratch_drift = 0.2F,
        .hairs = {.likelihood = 1.0F, .white = 0.2F, .seed = default_seed(2U)},
        .hair_count = hairs,
        .hair_width = 1.2F,
        .hair_length = hair_length,
        .hair_curl = 0.35F,
        .hair_drift = 0.1F,
        .strand_octaves = {.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F},
        .wander = 0.002F * static_cast<float>(std::min(extent.width, extent.height)),
        .scratch_run = 0.5F,
        .opacity = 0.22F,
        .gate = 0.0F,
        .window = {}
    };
    run_workload(state, context, [&](const Compute_harness& harness) { return stitched_of(harness, extent, std::array{step("damage_marks", marks)}); });
}

[[gnu::aligned(128)]] auto jpeg_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent coded = reduced(extent, 1U);
    const Jpeg_parameters settings{
        .quality = 25, .color = jpeg_color_code_ratio420, .generations = static_cast<std::int32_t>(state.range(2)), .has_coded = 1U, .width = coded.width, .height = coded.height
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> record, id<MTLBuffer> origin) {
                return filter_of(harness, extent, {.entry = "jpeg", .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = origin}}})
                    .transform(scaled(static_cast<std::size_t>(settings.generations)));
            },
            harness.upload(std::views::single(settings)),
            harness.upload(std::views::single(metal_grid_origin{})));
    });
}

[[gnu::aligned(128)]] auto video_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLTexture> draws, id<MTLTexture> lowpass) {
                return stitched_of(harness,
                    extent,
                    std::array{
                        step("unpremultiply"),
                        step("photon_noise",
                            Photon_noise_parameters{
                                .hot = {},
                                .size = 0.001F,
                                .row = 0.001F,
                                .shot = 0.015F,
                                .read = 0.002F,
                                .mix = {0.5F, 0.5F, 0.5F, 0.5F},
                                .luminance = rec709_luminance,
                                .seed = default_seed(0U),
                                .defect_weights = {},
                                .defect_crosstalk = 0.0F,
                                .defect_softness = 0.0F,
                                .window = {},
                            }),
                        step("grain",
                            Grain_parameters{
                                .draws = table_handle(draws),
                                .mix = {0.06F, 0.06F, 0.06F, 0.08F},
                                .luminance = rec709_luminance,
                                .shadows = 0.6F,
                                .midtones = 1.0F,
                                .highlights = 0.4F,
                                .slopes = {2.5F, 2.5F},
                                .onset = 0.5F,
                                .sizes = {.x = 0.0007F, .y = 0.0008F, .z = 0.001F},
                                .seed = default_seed(0U),
                                .window = {},
                            },
                            {draws}),
                        step("raster",
                            Raster_parameters{
                                .lines = video_lines,
                                .interlaced = 1U,
                                .count = 1,
                                .beam = {1.0F, 0.7F},
                                .mask = {.gap = 0.15F, .period = {3.0F, 3.0F}},
                                .pitch = 3.0F,
                                .strength = 0.55F,
                                .depth = 0.45F,
                                .misalignment = {},
                                .fade = 0.0F,
                                .sweep = 0.0F
                            }),
                        step("snow",
                            Snow_parameters{
                                .density = uniform_varying(0.08F),
                                .lines = video_lines,
                                .length = 12.0F,
                                .amount = 0.25F,
                                .hum = 0.05F,
                                .hum_phase = 0.2F,
                                .luma = rec709_luminance,
                                .seed = default_seed(1U),
                                .start = 1.0F
                            }),
                        step("cross_color",
                            Cross_color_parameters{
                                .lowpass = table_handle(lowpass), .subcarrier = 227.5F, .phase = 0.0F, .advance = 0.5F, .lines = video_lines, .alternates = 1U, .odd = 0U, .amount = 0.35F
                            },
                            {lowpass}),
                        step("premultiply")
                    });
            },
            image_of(harness, extent, 2U),
            image_of(harness, extent, 3U));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_finish(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/finish/uniform_diffusion", uniform_diffusion_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/finish/palette/diffusion", palette_diffusion_case, context), resolutions, Parameter{.name = "colors", .values = palette_sizes});
    sized(*benchmark::RegisterBenchmark("imaging/finish/palette/blue_noise", palette_blue_noise_case, context), resolutions, Parameter{.name = "colors", .values = palette_sizes});
    sized(*benchmark::RegisterBenchmark("imaging/finish/damage_marks", damage_marks_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/finish/jpeg", jpeg_case, context), resolutions, Parameter{.name = "generations", .values = jpeg_generations});
    sized(*benchmark::RegisterBenchmark("imaging/finish/video", video_case, context), resolutions);
}

}
