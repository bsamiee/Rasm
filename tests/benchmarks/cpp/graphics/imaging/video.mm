#import <Metal/Metal.h>
#include <benchmark/state.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <string>
#include <vector>

#include "graphics/imaging/video/codecs.h"
#include "graphics/imaging/video/codecs.hpp"
#include "graphics/imaging/video/jpeg.h"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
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
    const Extent cells{.width = graphics::imaging::codec_cells(extent.width), .height = graphics::imaging::codec_cells(extent.height)};
    const auto length = NSUInteger{cells.width} * cells.height * sizeof(graphics::imaging::Codec_block);
    auto stream = imaging_codec_stream_datamosh;
    stream.interval = 1.0F / 60.0F;
    stream.frame = 1U;
    stream.partition = imaging_codec_partition_quadtree;
    stream.partition.form = static_cast<float>(state.range(2));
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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_video(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    register_workload(context, "imaging/video/codec", codec, Parameter{.name = "form", .values = codec_forms});
    register_workload(context, "imaging/video/jpeg", jpeg);
}

}
