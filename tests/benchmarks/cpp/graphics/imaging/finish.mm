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
#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/media/film_damage.h"
#include "graphics/imaging/media/grain.h"
#include "graphics/imaging/media/jpeg.h"
#include "graphics/imaging/media/sensors.h"
#include "graphics/imaging/media/video_signals.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> palette_sizes{16, 64};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto quantizing(const Compute_harness& harness, Extent extent, test::metal::Dispatch shape, id<MTLTexture> _Nullable palette, Dither_parameters dither) -> std::expected<Gpu_workload, Compute_error> {
    const Quantized settings{
        .max_code = 15.0F, .amount = 1.0F, .evenness = 0.0F, .kept_hue = 0.0F, .curve = {.kind = code_curve_code_power, .exponent = 2.4F, .offset = 0.055F}, .mixture = 0U, .dither = dither
    };
    return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) {
        shape.buffers = {{.index = 0, .buffer = record}};
        shape.textures = {{.index = 2, .texture = palette}};
        return filter_of(harness, extent, std::move(shape), {.alpha = metal_pixel_alpha_premultiplied});
    });
}

auto diffusion(const Compute_harness& harness, const benchmark::State& state, bool named) -> std::expected<Gpu_workload, Compute_error> {
    constexpr auto shares = std::to_array<std::array<float, 4>>({{}, {}, {7.0F / 16.0F}, {3.0F / 16.0F}, {5.0F / 16.0F}, {1.0F / 16.0F}});
    constexpr NSUInteger reach = 3U;
    constexpr NSUInteger rows = shares.size() / reach;
    const Extent extent = extent_of(state);
    const auto tiles = [](std::uint32_t length, std::uint32_t side) static { return (length + side - 1U) / side; };
    return lift(
        [&](id<MTLTexture> weights, id<MTLTexture> palette) {
            return quantizing(harness,
                extent,
                {.entry = "diffused",
                    .threadgroup_memory = {{.index = 0, .length = rows * dither_tile_span * sizeof(packed_float3)}},
                    .indirect_resources = {weights},
                    .threadgroups = MTLSizeMake(tiles(extent.width, dither_tile_width), tiles(extent.height, dither_tile_height), 1U)},
                palette,
                {.weights = table_handle(weights), .offset = reach / 2U});
        },
        texels_of(harness, MTLSizeMake(reach, rows, 1U), shares),
        named ? ramp_of(harness, static_cast<std::uint32_t>(state.range(2)), 0U) : std::expected<id<MTLTexture>, Compute_error>{nil});
}

auto palette_mapped(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    return ramp_of(harness, static_cast<std::uint32_t>(state.range(2)), 0U).and_then([&](id<MTLTexture> palette) {
        return quantizing(harness, extent_of(state), {.entry = "palette_mapped"}, palette, {.doublings = 3U, .source = threshold_code_dispersed, .cell = 1.0F});
    });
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
        .picture =
            {.damage =
                    {.format = {.pixel = pixel, .stage = film_stage_code_print},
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
    return harness.upload(std::views::single(Jpeg_parameters{.quality = 25, .color = jpeg_color_code_ratio420})).and_then([&](id<MTLBuffer> record) {
        return filter_of(harness, extent_of(state), {.entry = "jpeg_generation", .buffers = {{.index = 0, .buffer = record}}}, {.alpha = metal_pixel_alpha_premultiplied});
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
                {.alpha = metal_pixel_alpha_premultiplied});
        },
        std::move(grain_draws));
}

auto signal(std::string name) {
    return [entry = std::move(name)](const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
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
    register_workload(context, "imaging/finish/palette/dispersed", palette_mapped, colors);
    register_workload(context, "imaging/media/picture_damage", picture_damage);
    register_workload(context, "imaging/media/jpeg", jpeg);
    register_workload(context, "imaging/finish/camera_noise", camera_noise);
    register_workload(context, "imaging/media/tape_play", signal("tape_play"));
    register_workload(context, "imaging/media/video_demodulate", signal("video_demodulate"));
}

}
