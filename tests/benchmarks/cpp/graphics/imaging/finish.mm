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
#include "graphics/imaging/film/grain.h"
#include "graphics/imaging/film/presets.h"
#include "graphics/imaging/video/presets.h"
#include "graphics/imaging/video/signals.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> palette_sizes{16, 64};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto rounding(Dither_parameters dither) -> Quantized {
    auto curve = shading_transfer{};
    curve.law = shading_transfer_law_power;
    curve.exponent = {.x = 2.4F, .y = 2.4F, .z = 2.4F};
    curve.offset = {.x = 0.055F, .y = 0.055F, .z = 0.055F};
    return {.max_code = 15.0F, .amount = 1.0F, .evenness = 0.0F, .kept_hue = 0.0F, .curve = curve, .mixture = 0U, .dither = dither};
}

auto quantizing(const Compute_harness& harness, Extent extent, test::metal::Dispatch shape, id<MTLTexture> _Nullable palette, const auto& settings) -> std::expected<Gpu_workload, Compute_error> {
    return harness.upload(std::views::single(settings)).and_then([&](id<MTLBuffer> record) {
        shape.buffers = {{.index = 0, .buffer = record}};
        shape.textures = {{.index = 2, .texture = palette}};
        return filter_of(harness, extent, std::move(shape), {.alpha = metal_pixel_alpha_premultiplied});
    });
}

auto diffusion(const Compute_harness& harness, const benchmark::State& state, bool named) -> std::expected<Gpu_workload, Compute_error> {
    const imaging_diffusion settings{
        .rounding = rounding({.offset = 1, .source = threshold_code_white, .cell = 1.0F}), .columns = 3U, .rows = 2U, .weights = {0.0F, 0.0F, 7.0F / 16.0F, 3.0F / 16.0F, 5.0F / 16.0F, 1.0F / 16.0F}
    };
    const Extent extent = extent_of(state);
    const auto tiles = [](std::uint32_t length, std::uint32_t side) static { return (length + side - 1U) / side; };
    const auto palette = named ? ramp_of(harness, static_cast<std::uint32_t>(state.range(2)), 0U) : std::expected<id<MTLTexture>, Compute_error>{nil};
    return palette.and_then([&](id<MTLTexture> colors) {
        return quantizing(harness,
            extent,
            {.entry = "imaging_diffused",
                .threadgroup_memory = {{.index = 0, .length = settings.rows * dither_tile_span * sizeof(packed_float3)}},
                .threadgroups = MTLSizeMake(tiles(extent.width, dither_tile_width), tiles(extent.height, dither_tile_height), 1U)},
            colors,
            settings);
    });
}

auto palette_dithered(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    return ramp_of(harness, static_cast<std::uint32_t>(state.range(2)), 0U).and_then([&](id<MTLTexture> palette) {
        return quantizing(harness, extent_of(state), {.entry = "imaging_dithered"}, palette, rounding({.doublings = 3U, .source = threshold_code_dispersed, .cell = 1.0F}));
    });
}

auto film_grain(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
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
                std::array{step("imaging_picture_grain",
                    Picture_grain{
                        .scan = table_handle(draws),
                        .grain =
                            {.frame = {.gauge = film_gauge_super35, .stage = film_stage_code_camera, .index = 0, .reel = 0U, .pixel = 6.5F, .origin = {}},
                                .amount = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                                .crystals = film_crystals(film_process_daylight.camera)},
                        .chroma = 1.0F
                    },
                    {draws})},
                {.alpha = metal_pixel_alpha_premultiplied});
        },
        std::move(grain_draws));
}

auto signal(std::string name, const auto& stage) {
    return [entry = std::move(name), stage](const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
        const Extent extent = extent_of(state);
        const Video_signal sent{.standard = video_standard_ntsc, .wiring = video_wiring_composite, .frame = 0U, .place = 1U, .seed = 1U};
        return lift(
            [&](id<MTLBuffer> signal_record, id<MTLBuffer> stage_record) {
                return filter_of(harness,
                    extent,
                    {.entry = entry,
                        .buffers = {{.index = 0, .buffer = signal_record}, {.index = 1, .buffer = stage_record}},
                        .threadgroup = MTLSizeMake(video_lanes, 1U, 1U),
                        .threadgroups = MTLSizeMake((extent.width + video_lanes - 1U) / video_lanes, extent.height, 1U)},
                    {.alpha = metal_pixel_alpha_opaque});
            },
            harness.upload(std::views::single(sent)),
            harness.upload(std::views::single(stage)));
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_finish(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Parameter colors{.name = "colors", .values = palette_sizes};
    register_workload(context, "imaging/finish/uniform_diffusion", std::bind_back(diffusion, false));
    register_workload(context, "imaging/finish/palette/diffusion", std::bind_back(diffusion, true), colors);
    register_workload(context, "imaging/finish/palette/dispersed", palette_dithered, colors);
    register_workload(context, "imaging/film/grain", film_grain);
    register_workload(context, "imaging/video/tape_play", signal("imaging_tape_play", video_tape_vhs));
    register_workload(context, "imaging/video/demodulate", signal("imaging_video_demodulate", video_decoder_trap));
    register_workload(context, "imaging/video/decode", signal("imaging_video_decode", video_decoder_comb_filter));
}

}
