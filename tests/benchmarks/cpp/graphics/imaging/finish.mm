#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/finish/jpeg.h"
#include "graphics/imaging/media/film_damage.h"
#include "graphics/imaging/media/grain.h"
#include "graphics/imaging/media/sensors.h"
#include "graphics/imaging/media/video_signals.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Texture_binding;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> palette_sizes{16, 64};
constexpr std::array<std::int64_t, 2> jpeg_generations{1, 4};

// --- [FIXTURES] ------------------------------------------------------------------------

auto threshold_tile_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t side = 8U;
    constexpr auto area = side * side;
    constexpr auto entries = [] static {
        std::array<std::array<float, 4>, area> samples{};
        std::ranges::transform(std::views::indices(area), samples.begin(), [](std::uint32_t index) static {
            const float value = (static_cast<float>((index * 37U + 13U) % area) + 0.5F) / static_cast<float>(area);
            return std::array{value, value, value, 1.0F};
        });
        return samples;
    }();
    return texels_of(harness, MTLSizeMake(side, side, 1U), entries);
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto wavefront_of(const Compute_harness& harness, Extent extent, id<MTLTexture> _Nonnull weights, id<MTLTexture> _Nullable palette) -> std::expected<Gpu_workload, Compute_error> {
    const Dither_parameters dither{.thresholds = {}, .weights = table_handle(weights), .offset = static_cast<std::int32_t>(weights.width / 2U), .period = 0U, .frames = 1U, .reserved = 0U};
    const std::size_t tiles_x = (extent.width + dither_tile_width - 1U) / dither_tile_width;
    const std::size_t tiles_y = (extent.height + dither_tile_height - 1U) / dither_tile_height;
    const auto diffuse = [&](std::string entry, const auto& settings, std::vector<Texture_binding> textures, std::size_t comparisons) {
        return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) {
            return filter_of(harness,
                extent,
                {.entry = std::move(entry),
                    .buffers = {{.index = 0, .buffer = record}},
                    .textures = std::move(textures),
                    .threadgroup_memory = {{.index = 0, .length = std::min<NSUInteger>(dither_tile_rows, weights.height) * dither_tile_span * sizeof(packed_float3)}},
                    .threadgroup = MTLSizeMake(32U, 1U, 1U),
                    .indirect_resources = {weights},
                    .threadgroups = MTLSizeMake(tiles_x, tiles_y, 1U)},
                {.iterations = comparisons, .alpha = metal_pixel_alpha_premultiplied});
        });
    };
    return palette != nil ? diffuse("palette_diffusion_kernel", Palette_parameters{.strength = 1.0F, .dither = dither}, {{.index = 2, .texture = palette}}, palette.width * palette.height)
                          : diffuse("uniform_diffusion_kernel", Uniform_parameters{.max_code = 15.0F, .amount = 1.0F, .evenness = 0.0F, .curve = {.kind = code_curve_code_power, .exponent = 2.4F, .offset = 0.055F}, .dither = dither}, {}, 1U);
}

auto diffusion(const Compute_harness& harness, const benchmark::State& state, bool palette) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    constexpr auto weights = std::to_array<std::array<float, 4>>({{}, {}, {7.0F / 16.0F}, {3.0F / 16.0F}, {5.0F / 16.0F}, {1.0F / 16.0F}});
    return texels_of(harness, MTLSizeMake(3U, weights.size() / 3U, 1U), weights).and_then([&](id<MTLTexture> stencil) {
        return palette ? ramp_of(harness, static_cast<std::uint32_t>(state.range(2)), 0U).and_then([&](id<MTLTexture> entries) { return wavefront_of(harness, extent, stencil, entries); })
                       : wavefront_of(harness, extent, stencil, nil);
    });
}

auto palette_blue_noise(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto colors = static_cast<std::uint32_t>(state.range(2));
    return lift(
        [&](id<MTLTexture> thresholds, id<MTLTexture> entries) {
            const Palette_parameters settings{.strength = 0.85F, .dither = {.thresholds = table_handle(thresholds), .weights = {}, .offset = 0, .period = 0U, .frames = 1U, .reserved = 0U}};
            return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) {
                return filter_of(harness,
                    extent,
                    {.entry = "palette_blue_noise", .buffers = {{.index = 0, .buffer = record}}, .textures = {{.index = 2, .texture = entries}}, .indirect_resources = {thresholds}},
                    {.iterations = entries.width * entries.height, .alpha = metal_pixel_alpha_premultiplied});
            });
        },
        threshold_tile_of(harness),
        ramp_of(harness, colors, 0U));
}

auto picture_damage(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    struct Worn_print {
        Picture_damage picture;
        std::array<uint32_t, 3> padding;
        std::array<Film_marks, 4> marks;
    };
    static_assert(offsetof(Worn_print, marks) % sizeof(metal_step_header) == 0U);
    const Extent extent = extent_of(state);
    constexpr float pixel = 24'890.0F / 3840.0F;
    const Worn_print worn{
        .picture = {.damage = {.format = {.pixel = pixel, .stage = film_stage_code_print},
                        .origin = {},
                        .frame = {pixel * static_cast<float>(extent.width), pixel * static_cast<float>(extent.height)},
                        .pitch = 19'000.0F,
                        .index = 0U,
                        .defocus = 0.3F,
                        .lamp = {0.6F, 0.4F},
                        .fading = {},
                        .unevenness = 0.02F,
                        .unevenness_size = 9000.0F,
                        .seed = default_seed(0U),
                        .populations = 4U},
            .stock = film_stock_code_vision_2383},
        .padding = {},
        .marks = {film_marks_dust, film_marks_lint, film_marks_scratches, film_marks_abrasion}
    };
    return stitched_of(harness, extent, std::array{step("picture_damage", worn)}, {.alpha = metal_pixel_alpha_premultiplied});
}

auto jpeg(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Extent coded = reduced(extent, 1U);
    const Jpeg_parameters settings{
        .quality = 25, .color = jpeg_color_code_ratio420, .generations = static_cast<std::int32_t>(state.range(2)), .has_coded = 1U, .width = coded.width, .height = coded.height
    };
    return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) {
        return filter_of(harness,
            extent,
            {.entry = "jpeg", .buffers = {{.index = 0, .buffer = record}}},
            {.iterations = static_cast<std::size_t>(settings.generations), .alpha = metal_pixel_alpha_premultiplied});
    });
}

auto camera_noise(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    auto grain_draws = lift(
        [&](id<MTLTexture> draws, id<MTLBuffer> settings) {
            return harness.run(std::array<test::metal::Step, 1>{kernel({.entry = "normals"}, extent, draws, {}, {settings})}).transform([draws](const test::metal::Commit_timing&) { return draws; });
        },
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        harness.upload(std::views::single(metal_normals_parameters{.seed = default_seed(2U), .has_lines = 0U, .lines = 0})));
    return lift(
        [&](id<MTLTexture> draws) {
            return stitched_of(harness,
                extent,
                std::array{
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
                            .window = {}
                        }),
                    step("picture_grain",
                        Picture_grain{
                            .scan = table_handle(draws),
                            .grain = {.format = {.pixel = 6.5F, .stage = film_stage_code_camera}, .origin = {}, .seed = default_seed(0U), .amount = {.x = 1.0F, .y = 1.0F, .z = 1.0F}},
                            .stock = film_stock_code_vision3_250d,
                            .chroma = 1.0F
                        },
                        {draws})
                },
                {.reads = 2U, .alpha = metal_pixel_alpha_premultiplied});
        },
        std::move(grain_draws));
}

auto signal(std::string entry) {
    return [entry = std::move(entry)](const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
        const Extent extent = extent_of(state);
        return harness.upload(std::views::single(video_path_vhs)).and_then([&](id<MTLBuffer> record) {
            return filter_of(harness, extent, {.entry = entry, .buffers = {{.index = 0, .buffer = record}}}, {.alpha = metal_pixel_alpha_opaque});
        });
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_finish(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Parameter colors{.name = "colors", .values = palette_sizes};
    register_workload(context, "imaging/finish/uniform_diffusion", std::bind_back(diffusion, false));
    register_workload(context, "imaging/finish/palette/diffusion", std::bind_back(diffusion, true), colors);
    register_workload(context, "imaging/finish/palette/blue_noise", palette_blue_noise, colors);
    register_workload(context, "imaging/media/picture_damage", picture_damage);
    register_workload(context, "imaging/finish/jpeg", jpeg, Parameter{.name = "generations", .values = jpeg_generations});
    register_workload(context, "imaging/finish/camera_noise", camera_noise);
    register_workload(context, "imaging/media/tape_play", signal("tape_play"));
    register_workload(context, "imaging/media/video_demodulate", signal("video_demodulate"));
}

}
