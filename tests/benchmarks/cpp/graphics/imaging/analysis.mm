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
#include <ranges>
#include <string>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/analysis/statistics.h"
#include "graphics/shading/primitives.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Fill;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t histogram_bins = 256U;
constexpr std::int32_t bins_per_stop = 32;
constexpr std::size_t histogram_planes = 4U;
constexpr std::uint32_t minimum_side = 8U;
constexpr std::array<std::int64_t, 2> cluster_counts{8, 32};

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto histogram_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Content content) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Histogram_parameters{.luminance = rec709_luminance, .bins_per_stop = bins_per_stop, .bins = histogram_bins}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            harness.buffer(NSUInteger{histogram_planes * histogram_bins * sizeof(std::uint32_t)}),
            plane_of(harness, {.width = histogram_bins, .height = 1U}, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, content),
            image_of(harness, extent, 1U, content))
            .transform([&](const auto& held) {
                const auto& [settings, origin, bins, counts, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::ranges::range_value_t<decltype(Gpu_workload::frames)> {
                    return {
                        Fill{.buffer = bins},
                        Dispatch{
                            .entry = "histogram_accumulate",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                            .textures = {{.index = 0, .texture = source}},
                        },
                        Dispatch{
                            .entry = "histogram_counts",
                            .grid = MTLSizeMake(histogram_bins, 1U, 1U),
                            .buffers = {{.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                            .textures = {{.index = 0, .texture = counts}},
                        },
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = counts,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto row_sort_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent padded{.width = std::bit_ceil(extent.width), .height = extent.height};
    const auto network = sort_network_of(extent.width);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Spans_parameters parameters{
            .axis = {.x = 0.0F, .y = 0.0F, .z = 1.0F},
            .style = default_style(),
            .luminance = rec709_luminance,
            .low = 0.2F,
            .high = 0.8F,
            .descending = 0U,
        };
        return joined(uploaded_value(harness, parameters),
            uploaded(harness, network),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, padded, MTLPixelFormatRGBA32Float),
            plane_of(harness, padded, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, stages, keys, even, odd, first, second] = held;
                const std::array pair{even, odd};
                const auto frame = [&](id<MTLTexture> source) {
                    return std::views::indices(network.size() + 1U)
                           | std::views::transform([&](std::size_t pass) -> std::ranges::range_value_t<std::ranges::range_value_t<decltype(Gpu_workload::frames)>> {
                                 return pass == 0U ? Dispatch{
                                                .entry = "spans",
                                                .grid = extent.size(),
                                                .buffers = {{.index = 0, .buffer = settings}},
                                                .textures = {{.index = 0, .texture = keys}, {.index = 1, .texture = source}},
                                            }
                                          : Dispatch{
                                                .entry = "image_row_sort",
                                                .grid = padded.size(),
                                                .buffers = {{.index = 0, .buffer = stages, .offset = (pass - 1U) * sizeof(Row_sort_stage)}},
                                                .textures = {{.index = 0, .texture = pair[(pass - 1U) % 2U]}, {.index = 1, .texture = pass == 1U ? keys : pair[pass % 2U]}},
                                                .threadgroup = sort_group_of(extent.width),
                                            };
                             })
                           | std::ranges::to<std::vector>();
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = network.empty() ? keys : pair[(network.size() - 1U) % 2U],
                    .pixels = extent.pixels(),
                    .bytes = ((extent.pixels() * 2U) + (padded.pixels() * 3U * network.size())) * texel_bytes,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto texture_digest_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(harness.buffer(NSUInteger{4U * sizeof(std::uint32_t)}), image_of(harness, extent, 0U), image_of(harness, extent, 1U)).transform([&](const auto& held) {
            const auto& [sums, first, second] = held;
            const auto frame = [&](id<MTLTexture> source) -> std::ranges::range_value_t<decltype(Gpu_workload::frames)> {
                return {
                    Fill{.buffer = sums},
                    Dispatch{.entry = "texture_digest", .grid = extent.size(), .buffers = {{.index = 0, .buffer = sums}}, .textures = {{.index = 0, .texture = source}}},
                };
            };
            return Gpu_workload{
                .frames = {frame(first), frame(second)},
                .output = sums,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
        });
    });
}

[[gnu::aligned(128)]] auto palette_labels_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto clusters = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, rasm_metal_grid_origin{}), ramp_of(harness, clusters, 0U)).and_then([&](const auto& held) {
            const auto& [origin, means] = held;
            return filter_of(harness, extent, {.entry = "palette_labels", .buffers = {{.index = 1, .buffer = origin}}, .textures = {{.index = 2, .texture = means}}});
        });
    });
}

[[gnu::aligned(128)]] auto minimum_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto per_level = static_cast<std::uint32_t>(std::countr_zero(minimum_side));
    const auto depth = (static_cast<std::uint32_t>(std::bit_width(std::max(extent.width, extent.height) - 1U)) + per_level - 1U) / per_level;
    const auto levels = std::views::iota(1U, depth + 1U) | std::views::transform([&](std::uint32_t level) { return extent.reduced(std::size_t{per_level} * level); }) | std::ranges::to<std::vector>();
    const std::size_t reduced_pixels = std::ranges::fold_left(levels | std::views::transform(&Extent::pixels), extent.pixels(), std::plus{});
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, minimum_side / 2U),
            r32_plane_of(harness, extent, 0U),
            r32_plane_of(harness, extent, 1U),
            test::metal::collected(levels | std::views::transform([&](Extent level) { return plane_of(harness, level, MTLPixelFormatR32Float); })))
            .transform([&](const auto& held) {
                const auto& [quads, first, second, reduced] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return std::views::indices(levels.size()) | std::views::transform([&](std::size_t at) -> std::ranges::range_value_t<std::ranges::range_value_t<decltype(Gpu_workload::frames)>> {
                        return Dispatch{
                            .entry = "image_minimum",
                            .grid = levels[at].size(),
                            .buffers = {{.index = 0, .buffer = quads}},
                            .textures = {{.index = 0, .texture = reduced[at]}, {.index = 1, .texture = at == 0U ? source : reduced[at - 1U]}},
                        };
                    }) | std::ranges::to<std::vector>();
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = reduced.back(),
                    .pixels = extent.pixels(),
                    .bytes = ((2U * reduced_pixels) - extent.pixels() - levels.back().pixels()) * sizeof(float),
                    .complexity = extent.pixels(),
                };
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/analysis/histogram/natural", histogram_case, context, Content::natural));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/histogram/flat", histogram_case, context, Content::flat));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/row_sort", row_sort_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/normal_scores", filter_case, context, "normal_scores", Content::luma_ramp));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/texture_digest", texture_digest_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/analysis/palette_labels", palette_labels_case, context), "clusters", cluster_counts);
    sized(*benchmark::RegisterBenchmark("imaging/analysis/minimum", minimum_case, context));
}

}
