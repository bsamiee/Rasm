#import <Metal/Metal.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <string>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/analysis/measurement.h"
#include "graphics/imaging/analysis/scopes.h"
#include "graphics/imaging/analysis/statistics.h"
}

namespace bench::imaging {

// --- [BENCHMARKS] ----------------------------------------------------------------------

namespace {

auto histogram(const test::metal::Compute_harness& harness, const benchmark::State& state, Content content) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    constexpr Histogram_accumulate parameters{
        .luminance = rec709_luminance, .bins_per_stop = 32, .bins = 256, .floor = 1.0F, .reference = 1.0F, .origin = 0.0F, .linear_span = 1.0F, .alpha = metal_pixel_alpha_straight
    };
    constexpr Extent counts_extent{.width = parameters.bins, .height = 1U};
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> bins, id<MTLTexture> counts) {
            return sampled_workload(harness, extent, counts, {.alpha = parameters.alpha, .content = content}, [&](id<MTLTexture> source) {
                return std::vector<test::metal::Step>{
                    test::metal::Fill{.buffer = bins},
                    test::metal::Dispatch{.entry = "histogram_accumulate", .grid = extent.size(), .buffers = {{.buffer = settings}, {.index = 2, .buffer = bins}}, .textures = {{.texture = source}}},
                    kernel({.entry = "histogram_counts", .buffers = {{.index = 2, .buffer = bins}}}, counts_extent, counts)
                };
            });
        },
        harness.upload(std::views::single(parameters)),
        harness.buffer(counts_extent.pixels() * sizeof(std::array<std::uint32_t, 4>)),
        plane_of(harness, counts_extent, MTLPixelFormatRGBA32Float));
}

auto measured(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    constexpr Extent table{.width = measured_columns, .height = 1U};
    const auto extent = extent_of(state);
    const Imaging_measured parameters{
        .quantity = measured_quantity_color,
        .alpha = metal_pixel_alpha_premultiplied,
        .light = {.rgb = rec709_luminance},
        .region = {.left = 0, .top = 0, .right = static_cast<std::int32_t>(extent.width), .bottom = static_cast<std::int32_t>(extent.height)},
        .center = {},
        .coverage = 1U
    };
    const auto groups = MTLSizeMake(measured_tiles(extent.width), measured_tiles(extent.height), 1U);
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> scratch, id<MTLTexture> output) {
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, [&](id<MTLTexture> source) {
                return std::vector<test::metal::Step>{
                    test::metal::Fill{.buffer = scratch},
                    kernel({.entry = "imaging_measured",
                               .buffers = {{.buffer = settings}, {.index = 2, .buffer = scratch}},
                               .threadgroup = MTLSizeMake(measured_group_side, measured_group_side, 1U),
                               .threadgroups = groups},
                        table,
                        output,
                        {source})
                };
            });
        },
        harness.upload(std::views::single(parameters)),
        harness.buffer(measured_scratch_bytes(extent.width, extent.height)),
        plane_of(harness, table, MTLPixelFormatRGBA32Float));
}

auto texture_digest(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    return harness.buffer(sizeof(std::array<std::uint32_t, 4>)).and_then([&](id<MTLBuffer> sums) {
        return sampled_workload(harness, extent, sums, {}, [&](id<MTLTexture> source) {
            return std::vector<test::metal::Step>{
                test::metal::Fill{.buffer = sums}, test::metal::Dispatch{.entry = "texture_digest", .grid = extent.size(), .buffers = {{.buffer = sums}}, .textures = {{.texture = source}}}
            };
        });
    });
}

auto palette_labels(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto clusters = static_cast<std::uint32_t>(state.range(2));
    return ramp_of(harness, clusters, 0U).and_then([&](id<MTLTexture> means) {
        return filter_of(harness, extent_of(state), {.entry = "palette_labels", .textures = {{.index = 2, .texture = means}}});
    });
}

auto tile_tones(const test::metal::Compute_harness& harness, const benchmark::State& state, float low, float high) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    constexpr Extent tiles{.width = 16U, .height = 16U};
    const auto extent = extent_of(state);
    const auto pixels = (1U + ((extent.width - 1U) / tiles.width)) * (1U + ((extent.height - 1U) / tiles.height));
    const auto threads = MTLSizeMake(std::min<std::uint32_t>(pixels, tile_tone_threads), 1U, 1U);
    const Tile_tones_parameters parameters{.luminance = rec709_luminance, .columns = tiles.width, .rows = tiles.height, .low = low, .high = high};
    return lift(
        [&](id<MTLBuffer> settings, id<MTLTexture> output) {
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, [&](id<MTLTexture> source) {
                return kernel({.entry = "tile_tones", .buffers = {{.buffer = settings}}, .threadgroup = threads, .threadgroups = tiles.size()}, tiles, output, {source});
            });
        },
        harness.upload(std::views::single(parameters)),
        plane_of(harness, tiles, MTLPixelFormatRGBA32Float));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    static constexpr std::array<std::int64_t, 2> cluster_counts{8, 32};
    register_workload(context, "imaging/analysis/histogram/natural", std::bind_back(histogram, Content::natural));
    register_workload(context, "imaging/analysis/histogram/flat", std::bind_back(histogram, Content::flat));
    register_workload(context, "imaging/analysis/measured", measured);
    register_workload(context, "imaging/analysis/texture_digest", texture_digest);
    register_workload(context, "imaging/analysis/palette_labels", palette_labels, Parameter{.name = "clusters", .values = cluster_counts});
    register_workload(context, "imaging/analysis/tile_tones/exact", std::bind_back(tile_tones, 0.0F, 1.0F));
    register_workload(context, "imaging/analysis/tile_tones/quantile", std::bind_back(tile_tones, 0.05F, 0.95F));
}

}
