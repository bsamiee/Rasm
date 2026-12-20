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
#include "graphics/imaging/analysis/statistics.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto histogram(const test::metal::Compute_harness& harness, const benchmark::State& state, Content content) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    constexpr Histogram_accumulate parameters{
        .luminance = rec709_luminance, .bins_per_stop = 32, .bins = 256, .floor = 1.0F, .reference = 1.0F, .origin = 0.0F, .linear_span = 1.0F, .alpha = metal_pixel_alpha_straight
    };
    constexpr Extent counts_extent{.width = parameters.bins, .height = 1U};
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> origin, id<MTLBuffer> bins, id<MTLTexture> counts) {
            return sampled_workload(harness, extent, counts, 0U, {.alpha = parameters.alpha, .content = content}, [&](id<MTLTexture> source) {
                return std::vector<test::metal::Step>{
                    test::metal::Fill{.buffer = bins},
                    test::metal::Dispatch{
                        .entry = "histogram_accumulate",
                        .grid = extent.size(),
                        .buffers = {{.buffer = settings}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                        .textures = {{.texture = source}}
                    },
                    kernel({.entry = "histogram_counts", .buffers = {{.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}}}, counts_extent, counts)
                };
            });
        },
        harness.upload(std::views::single(parameters)),
        harness.upload(std::views::single(metal_grid_origin{})),
        harness.buffer(counts_extent.pixels() * sizeof(std::array<std::uint32_t, 4>)),
        plane_of(harness, counts_extent, MTLPixelFormatRGBA32Float));
}

auto texture_digest(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    return harness.buffer(sizeof(std::array<std::uint32_t, 4>)).and_then([&](id<MTLBuffer> sums) {
        return sampled_workload(harness, extent, sums, 0U, {}, [&](id<MTLTexture> source) {
            return std::vector<test::metal::Step>{
                test::metal::Fill{.buffer = sums}, test::metal::Dispatch{.entry = "texture_digest", .grid = extent.size(), .buffers = {{.buffer = sums}}, .textures = {{.texture = source}}}
            };
        });
    });
}

auto palette_labels(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto clusters = static_cast<std::uint32_t>(state.range(2));
    return lift(
        [&](id<MTLBuffer> origin, id<MTLTexture> means) {
            return filter_of(harness, extent_of(state), {.entry = "palette_labels", .buffers = {{.index = 1, .buffer = origin}}, .textures = {{.index = 2, .texture = means}}});
        },
        harness.upload(std::views::single(metal_grid_origin{})),
        ramp_of(harness, clusters, 0U));
}

auto minimum(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    constexpr std::uint32_t quads = 4U;
    constexpr auto shift = static_cast<std::size_t>(std::countr_zero(2U * quads));
    const auto bits = static_cast<std::size_t>(std::bit_width(std::max({extent.width, extent.height, 1U}) - 1U));
    const auto depth = std::max(1UZ, (bits + shift - 1U) / shift);
    const auto levels = std::views::iota(1UZ, depth + 1U) | std::views::transform([extent](std::size_t level) { return reduced(extent, level * shift); }) | std::ranges::to<std::vector>();
    const auto intermediates = std::ranges::fold_left(levels | std::views::transform(&Extent::pixels), 0UZ, std::plus{});
    return lift(
        [&](id<MTLBuffer> settings, id<MTLTexture> first, id<MTLTexture> second, const std::vector<id<MTLTexture>>& pyramid) {
            const auto frame = [&](id<MTLTexture> source) {
                return std::views::zip_transform(
                           [&](Extent level, id<MTLTexture> input, id<MTLTexture> output) -> test::metal::Step {
                               return kernel({.entry = "image_minimum", .buffers = {{.buffer = settings}}}, level, output, {input});
                           },
                           levels,
                           std::views::concat(std::views::single(source), pyramid),
                           pyramid)
                       | std::ranges::to<std::vector>();
            };
            const auto bytes = (extent.pixels() + intermediates * 2U - levels.back().pixels()) * sizeof(float);
            return workload_of(extent, pyramid.back(), bytes, 1U, std::array{first, second}, frame);
        },
        harness.upload(std::views::single(quads)),
        r32_plane_of(harness, extent, 0U, 1.0F),
        r32_plane_of(harness, extent, 1U, 1.25F),
        test::metal::collected(levels | std::views::transform([&](Extent level) { return plane_of(harness, level, MTLPixelFormatR32Float); })));
}

auto tile_tones(const test::metal::Compute_harness& harness, const benchmark::State& state, float low, float high) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    constexpr Extent tiles{.width = 16U, .height = 16U};
    const Tile_tones_parameters parameters{.luminance = rec709_luminance, .columns = tiles.width, .rows = tiles.height, .low = low, .high = high};
    return lift(
        [&](id<MTLBuffer> settings, id<MTLTexture> output) {
            return sampled_workload(harness, extent_of(state), output, tiles.pixels() * texel_bytes, {.alpha = metal_pixel_alpha_premultiplied}, [&](id<MTLTexture> source) {
                return kernel({.entry = "tile_tones", .buffers = {{.buffer = settings}}, .threadgroup = MTLSizeMake(16U, 16U, 1U), .threadgroups = tiles.size()}, tiles, output, {source});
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
    register_workload(context, "imaging/analysis/texture_digest", texture_digest);
    register_workload(context, "imaging/analysis/palette_labels", palette_labels, Parameter{.name = "clusters", .values = cluster_counts});
    register_workload(context, "imaging/analysis/minimum", minimum);
    register_workload(context, "imaging/analysis/tile_tones/exact", std::bind_back(tile_tones, 0.0F, 1.0F));
    register_workload(context, "imaging/analysis/tile_tones/quantile", std::bind_back(tile_tones, 0.05F, 0.95F));
}

}
