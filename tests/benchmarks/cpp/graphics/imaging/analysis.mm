#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/analysis/statistics.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Fill;
using test::metal::Step;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t histogram_bins = 256U;
constexpr std::int32_t bins_per_stop = 32;
constexpr std::size_t histogram_planes = 4U;
constexpr Extent tile_grid{.width = 16U, .height = 16U};
constexpr std::array<std::int64_t, 2> cluster_counts{8, 32};
constexpr std::array<std::int64_t, 2> minimum_sides{4, 8};

// --- [MODELS] --------------------------------------------------------------------------

struct Histogram_row {
    std::string_view name;
    Content content;
};

struct Tile_tones_row {
    std::string_view name;
    float low;
    float high;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto histogram_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Content content) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> settings, id<MTLBuffer> origin, id<MTLBuffer> bins, id<MTLTexture> counts, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        Fill{.buffer = bins},
                        Dispatch{
                            .entry = "histogram_accumulate",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                            .textures = {{.index = 0, .texture = source}}
                        },
                        Dispatch{
                            .entry = "histogram_counts",
                            .grid = MTLSizeMake(histogram_bins, 1U, 1U),
                            .buffers = {{.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                            .textures = {{.index = 0, .texture = counts}}
                        }
                    };
                };
                return Gpu_workload{.frames = {frame(first), frame(second)}, .output = counts, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes, .complexity = extent.pixels()};
            },
            harness.upload(std::views::single(
                Histogram_accumulate{.luminance = rec709_luminance, .bins_per_stop = bins_per_stop, .bins = histogram_bins, .floor = 1.0F, .reference = 1.0F, .origin = 0.0F, .linear_span = 1.0F})),
            harness.upload(std::views::single(metal_grid_origin{})),
            harness.buffer(NSUInteger{histogram_planes * histogram_bins * sizeof(std::uint32_t)}),
            plane_of(harness, {.width = histogram_bins, .height = 1U}, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, content),
            image_of(harness, extent, 1U, content));
    });
}

[[gnu::aligned(128)]] auto row_sort_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent padded{.width = std::bit_ceil(extent.width), .height = extent.height};
    const auto network = sort_network_of(extent.width);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Spans_parameters parameters{
            .axis = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .style = default_style(), .luminance = rec709_luminance, .low = 0.2F, .high = 0.8F, .descending = 0U, .jitter = 0.0F, .seed = {}
        };
        return lift(
            [&](id<MTLBuffer> settings, id<MTLBuffer> stages, id<MTLTexture> keys, id<MTLTexture> even, id<MTLTexture> odd, id<MTLTexture> first, id<MTLTexture> second) {
                const std::array pair{even, odd};
                const auto frame = [&](id<MTLTexture> source) {
                    const Dispatch spans{
                        .entry = "spans", .grid = extent.size(), .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 0, .texture = keys}, {.index = 1, .texture = source}}
                    };
                    return std::views::concat(std::views::single(spans), row_sort_passes(padded, stages, network.size(), keys, pair)) | std::ranges::to<std::vector<Step>>();
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = network.empty() ? keys : pair[(network.size() - 1U) % 2U],
                    .pixels = extent.pixels(),
                    .bytes = ((extent.pixels() * 2U) + (padded.pixels() * 3U * network.size())) * texel_bytes,
                    .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(parameters)),
            harness.upload(network),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, padded, MTLPixelFormatRGBA32Float),
            plane_of(harness, padded, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto texture_digest_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> sums, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {Fill{.buffer = sums}, Dispatch{.entry = "texture_digest", .grid = extent.size(), .buffers = {{.index = 0, .buffer = sums}}, .textures = {{.index = 0, .texture = source}}}};
                };
                return Gpu_workload{.frames = {frame(first), frame(second)}, .output = sums, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes, .complexity = extent.pixels()};
            },
            harness.buffer(NSUInteger{4U * sizeof(std::uint32_t)}),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto palette_labels_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto clusters = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> origin, id<MTLTexture> means) {
                return filter_of(harness, extent, {.entry = "palette_labels", .buffers = {{.index = 1, .buffer = origin}}, .textures = {{.index = 2, .texture = means}}});
            },
            harness.upload(std::views::single(metal_grid_origin{})),
            ramp_of(harness, clusters, 0U));
    });
}

[[gnu::aligned(128)]] auto minimum_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto side = static_cast<std::uint32_t>(state.range(2));
    const auto per_level = static_cast<std::uint32_t>(std::countr_zero(side));
    const auto depth = (static_cast<std::uint32_t>(std::bit_width(std::max(extent.width, extent.height) - 1U)) + per_level - 1U) / per_level;
    const auto levels = std::views::iota(1U, depth + 1U) | std::views::transform([&](std::uint32_t level) { return reduced(extent, std::size_t{per_level} * level); }) | std::ranges::to<std::vector>();
    const std::size_t reduced_pixels = std::ranges::fold_left(levels | std::views::transform(&Extent::pixels), extent.pixels(), std::plus{});
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> quads, id<MTLTexture> first, id<MTLTexture> second, const std::vector<id<MTLTexture>>& pyramid) {
                const auto frame = [&](id<MTLTexture> source) {
                    return std::views::indices(levels.size()) | std::views::transform([&](std::size_t at) -> Step {
                        return Dispatch{
                            .entry = "image_minimum",
                            .grid = levels[at].size(),
                            .buffers = {{.index = 0, .buffer = quads}},
                            .textures = {{.index = 0, .texture = pyramid[at]}, {.index = 1, .texture = at == 0U ? source : pyramid[at - 1U]}}
                        };
                    }) | std::ranges::to<std::vector>();
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = pyramid.back(),
                    .pixels = extent.pixels(),
                    .bytes = ((2U * reduced_pixels) - extent.pixels() - levels.back().pixels()) * sizeof(float),
                    .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(side / 2U)),
            r32_plane_of(harness, extent, 0U, 1.0F),
            r32_plane_of(harness, extent, 1U, 1.25F),
            test::metal::collected(levels | std::views::transform([&](Extent level) { return plane_of(harness, level, MTLPixelFormatR32Float); })));
    });
}

[[gnu::aligned(128)]] auto tile_tones_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Tile_tones_row row) -> void {
    const Extent extent = extent_of(state);
    const Tile_tones_parameters parameters{.luminance = rec709_luminance, .columns = tile_grid.width, .rows = tile_grid.height, .low = row.low, .high = row.high};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> settings, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {Dispatch{
                        .entry = "tile_tones",
                        .buffers = {{.index = 0, .buffer = settings}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                        .threadgroup = MTLSizeMake(16U, 16U, 1U),
                        .threadgroups = tile_grid.size()
                    }};
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)}, .output = output, .pixels = extent.pixels(), .bytes = (extent.pixels() + tile_grid.pixels()) * texel_bytes, .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(parameters)),
            plane_of(harness, tile_grid, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array histogram_rows{
        Histogram_row{.name = "imaging/analysis/histogram/natural", .content = Content::natural}, Histogram_row{.name = "imaging/analysis/histogram/flat", .content = Content::flat}
    };
    constexpr std::array tile_rows{
        Tile_tones_row{.name = "imaging/analysis/tile_tones/exact", .low = 0.0F, .high = 1.0F}, Tile_tones_row{.name = "imaging/analysis/tile_tones/quantile", .low = 0.05F, .high = 0.95F}
    };
    std::ranges::for_each(histogram_rows, [&](const Histogram_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, histogram_case, context, row.content), resolutions); });
    sized(*benchmark::RegisterBenchmark("imaging/analysis/row_sort", row_sort_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/analysis/texture_digest", texture_digest_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/analysis/palette_labels", palette_labels_case, context), resolutions, Parameter{.name = "clusters", .values = cluster_counts});
    sized(*benchmark::RegisterBenchmark("imaging/analysis/minimum", minimum_case, context), resolutions, Parameter{.name = "side", .values = minimum_sides});
    std::ranges::for_each(tile_rows, [&](const Tile_tones_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, tile_tones_case, context, row), resolutions); });
}

}
