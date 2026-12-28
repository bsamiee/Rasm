#import <Metal/Metal.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "graphics/imaging/video/codecs.h"
#include "graphics/imaging/video/glitch.h"
#include "graphics/imaging/video/presets.h"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> codec_forms{0, 1};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto tiles_of(Extent extent) -> MTLSize { return MTLSizeMake((extent.width - 1U) / jpeg_limit_tile_width + 1U, (extent.height - 1U) / jpeg_limit_tile_height + 1U, 1U); }

auto jpeg(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const imaging_jpeg_save save{.coding = {.quality = 25, .color = jpeg_color_code_ratio420, .steps = {}}, .left = 0U, .top = 0U};
    return harness.upload(std::views::single(save)).and_then([&](id<MTLBuffer> record) {
        return filter_of(harness,
            extent,
            {.entry = "imaging_jpeg_generation",
                .buffers = {{.index = 0U, .buffer = record}},
                .threadgroup = MTLSizeMake(jpeg_limit_tile_width, jpeg_limit_tile_height, 1U),
                .threadgroups = tiles_of(extent)},
            {.alpha = metal_pixel_alpha_premultiplied});
    });
}

auto codec(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Extent cells{.width = imaging_codec_cells(extent.width), .height = imaging_codec_cells(extent.height)};
    const auto length = NSUInteger{cells.width} * cells.height * sizeof(imaging_codec_block);
    auto stream = imaging_codec_stream_datamosh;
    stream.interval = 1.0F / 60.0F;
    stream.frame = 1U;
    stream.partition = imaging_codec_partition_quadtree;
    stream.partition.form = static_cast<float>(state.range(2));
    stream.drag.pace = 1.0F;
    stream.drag.field = {.across = {4.0F, 0.0F}, .down = {0.0F, 4.0F}, .span = -stream.interval, .moment = 0.0F, .confident = 0U, .fit = picture_fit_covering};
    return lift(
        [&](id<MTLBuffer> record, id<MTLBuffer> before, id<MTLBuffer> blocks, id<MTLTexture> dance, id<MTLTexture> held, id<MTLTexture> clean, id<MTLTexture> shown) {
            const auto frame = [&](id<MTLTexture> picture) -> std::vector<Step> {
                return {
                    test::metal::Dispatch{
                        .entry = "imaging_codec_blocks",
                        .grid = MTLSizeMake(cells.width, cells.height, 1U),
                        .buffers = {{.index = 0U, .buffer = blocks}, {.index = 1U, .buffer = before}, {.index = 2U, .buffer = record}},
                        .textures = {{.index = 0U, .texture = picture}, {.index = 2U, .texture = dance}, {.index = 3U, .texture = held}, {.index = 4U, .texture = held}}
                    },
                    test::metal::Dispatch{
                        .entry = "imaging_codec_prediction",
                        .buffers = {{.index = 0U, .buffer = blocks}, {.index = 1U, .buffer = record}},
                        .textures =
                            {{.index = 0U, .texture = shown}, {.index = 1U, .texture = clean}, {.index = 2U, .texture = picture}, {.index = 3U, .texture = held}, {.index = 4U, .texture = held}},
                        .threadgroup = MTLSizeMake(jpeg_limit_tile_width, jpeg_limit_tile_height, 1U),
                        .threadgroups = tiles_of(extent)
                    }
                };
            };
            return sampled_workload(harness, extent, shown, {.alpha = metal_pixel_alpha_opaque}, frame);
        },
        harness.upload(std::views::single(stream)),
        harness.upload(std::vector<std::byte>(length)),
        harness.buffer(length),
        image_of(harness, reduced(extent, 2U), 2U, Content::normals),
        image_of(harness, extent, 3U),
        plane_of(harness, extent, MTLPixelFormatRGBA16Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto glitch(const benchmark::State&) -> Work {
    return {
        .planner = reinterpret_cast<scheduling_planner>(imaging_glitch_plan),
        .record = std::make_shared<const imaging_glitch>(imaging_glitch{
            .glitch =
                {.blocks = {.density = 0.4F, .gain = 1.0F, .spacing = 0.02F, .levels = 4U, .layers = 1U},
                    .layout = imaging_glitch_layout_nested,
                    .divided = 0.6F,
                    .shift = {0.1F, 0.02F},
                    .heading = {1.0F, 0.0F},
                    .split = {0.01F, 0.0F},
                    .lean = {.x = 1.0F, .y = 0.0F, .z = -1.0F},
                    .follow = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                    .light = {.rgb = {.x = 0.299F, .y = 0.587F, .z = 0.114F}},
                    .aspect = 2.0F,
                    .band = 0.1F,
                    .torn = 0.4F,
                    .ragged = 0.05F,
                    .strip = 0.01F,
                    .smear = 0.5F,
                    .chroma = 1.0F,
                    .stops = 3.0F,
                    .wrap = metal_wrap_mode_code_periodic},
            .fields = nullptr
        }),
        .picture = imaging_glitch_role_torn,
        .given =
            {{.role = imaging_glitch_role_picture,
                .texel = [](std::uint32_t x, std::uint32_t y) static { return texel_of(static_cast<float>(x % 256U) / 255.0F, static_cast<float>(y % 256U) / 255.0F, 0.5F); }}},
        .holds = [](std::span<const Texel> texels) static { return std::ranges::all_of(texels, [](const Texel& texel) static { return std::isfinite(float{texel.lanes[0]}); }); }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_video(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    register_workload(context, "imaging/video/codec", codec, Parameter{.name = "form", .values = codec_forms});
    register_workload(context, "imaging/video/jpeg", jpeg);
    sized(register_plan("imaging/video/glitch", glitch), resolutions);
}

}
