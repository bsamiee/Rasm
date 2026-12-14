#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <ranges>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/analysis/statistics.h"
#include "graphics/imaging/analysis/studio_lighting.h"
#include "graphics/imaging/analysis/world_position.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Fill;
using test::metal::Stitched_graph;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Scope_kind : std::uint8_t {
    waveform,
    vectorscope,
    chromaticity,
};

enum class Texture_op_kind : std::uint8_t {
    row_prefix,
    seed_distance,
    sum_columns,
    minimum,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Scope_row {
    std::string_view name;
    Scope_kind kind;
};

struct Texture_op_row {
    std::string_view name;
    Texture_op_kind kind;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t histogram_bins = 256U;
constexpr std::int32_t bins_per_stop = 32;
constexpr std::size_t histogram_planes = 4U;

constexpr std::array<Scope_row, 3> scope_rows{
    Scope_row{.name = "imaging/analysis/scopes/waveform", .kind = Scope_kind::waveform},
    Scope_row{.name = "imaging/analysis/scopes/vectorscope", .kind = Scope_kind::vectorscope},
    Scope_row{.name = "imaging/analysis/scopes/chromaticity", .kind = Scope_kind::chromaticity},
};

constexpr std::array<Texture_op_row, 4> texture_op_rows{
    Texture_op_row{.name = "imaging/analysis/texture_ops/row_prefix", .kind = Texture_op_kind::row_prefix},
    Texture_op_row{.name = "imaging/analysis/texture_ops/seed_distance", .kind = Texture_op_kind::seed_distance},
    Texture_op_row{.name = "imaging/analysis/texture_ops/sum_columns", .kind = Texture_op_kind::sum_columns},
    Texture_op_row{.name = "imaging/analysis/texture_ops/minimum", .kind = Texture_op_kind::minimum},
};

constexpr std::array<std::int64_t, 2> cluster_counts{8, 32};
constexpr std::array<std::int64_t, 2> patch_counts{24, 140};

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto histogram_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Content content, bool with_counts) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Histogram_parameters{.luminance = rec709_luminance, .bins_per_stop = bins_per_stop, .bins = histogram_bins}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            harness.buffer(NSUInteger{histogram_planes * histogram_bins * sizeof(std::uint32_t)}),
            plane_of(harness, {.width = histogram_bins, .height = 1U}, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, content),
            image_of(harness, extent, 1U, content))
            .transform([&](const auto& held) {
                const auto& [parameters, origin, bins, counts_tex, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) -> std::vector<std::variant<Dispatch, Fill, test::metal::Copy, test::metal::Render_pass>> {
                    const Dispatch accumulate{
                        .entry = "histogram_accumulate",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = parameters}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                        .textures = {{.index = 0, .texture = input}},
                    };
                    const Dispatch counts{
                        .entry = "histogram_counts",
                        .grid = MTLSizeMake(histogram_bins, 1U, 1U),
                        .buffers = {{.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                        .textures = {{.index = 0, .texture = counts_tex}},
                    };
                    return with_counts ? std::vector<std::variant<Dispatch, Fill, test::metal::Copy, test::metal::Render_pass>>{Fill{.buffer = bins}, accumulate, counts}
                                       : std::vector<std::variant<Dispatch, Fill, test::metal::Copy, test::metal::Render_pass>>{Fill{.buffer = bins}, accumulate};
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = with_counts ? std::variant<id<MTLBuffer>, id<MTLTexture>>{counts_tex} : std::variant<id<MTLBuffer>, id<MTLTexture>>{bins},
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto luminance_samples_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Luminance_samples parameters{
            .weights = rec709_luminance,
            .region = {.left = 0, .top = 0, .right = static_cast<std::int32_t>(extent.width), .bottom = static_cast<std::int32_t>(extent.height)},
            .floor = 1.0e-4F,
            .uncovered = 0.0F,
            .greatest = 0U,
            .logarithmic = 1U,
            .stored = 0U,
        };
        return joined(uploaded_value(harness, parameters), plane_of(harness, extent, MTLPixelFormatR32Float), image_of(harness, extent, 0U), image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return Dispatch{
                        .entry = "luminance_samples",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * (texel_bytes + sizeof(float)),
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
                const auto frame = [&](id<MTLTexture> input) {
                    return std::views::indices(network.size() + 1U) | std::views::transform([&](std::size_t pass) -> std::variant<Dispatch, Fill, test::metal::Copy, test::metal::Render_pass> {
                        return pass == 0U ? Dispatch{.entry = "spans",
                                                         .grid = extent.size(),
                                                         .buffers = {{.index = 0, .buffer = settings}},
                                                         .textures = {{.index = 0, .texture = keys}, {.index = 1, .texture = input}},
                                                     }
                                                   : Dispatch{.entry = "image_row_sort",
                                                         .grid = padded.size(),
                                                         .buffers = {{.index = 0, .buffer = stages, .offset = (pass - 1U) * sizeof(network[0])}},
                                                         .textures = {{.index = 0, .texture = pair[(pass - 1U) % 2U]}, {.index = 1, .texture = pass == 1U ? keys : pair[pass % 2U]}},
                                                         .threadgroup = sort_group_of(extent.width),
                                                     };
                    }) | std::ranges::to<std::vector>();
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = network.empty() ? keys : pair[(network.size() - 1U) % 2U],
                    .pixels = extent.pixels(),
                    .bytes = ((extent.pixels() * 2U) + (padded.pixels() * 3U * network.size())) * texel_bytes,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto normal_scores_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U, Content::luma_ramp), image_of(harness, extent, 1U, Content::luma_ramp))
            .transform([&](const auto& held) {
                const auto& [output, first, second] = held;
                const auto frame = [&](id<MTLTexture> ranks) {
                    return Dispatch{.entry = "normal_scores", .grid = extent.size(), .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = ranks}}};
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto color_and_metering_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Sample_region full_region{.left = 0, .top = 0, .right = static_cast<std::int32_t>(extent.width), .bottom = static_cast<std::int32_t>(extent.height)};
        const Sample_region center_region{
            .left = static_cast<std::int32_t>(extent.width / 4U),
            .top = static_cast<std::int32_t>(extent.height / 4U),
            .right = static_cast<std::int32_t>((3U * extent.width) / 4U),
            .bottom = static_cast<std::int32_t>((3U * extent.height) / 4U),
        };
        return joined(uploaded_value(harness, Color_samples{.region = full_region, .stored = 0U}),
            uploaded_value(harness, Statistic_texel{.reduced = reduction_mean}),
            uploaded_value(harness, Metering_samples{.center = center_region, .border = 0.25F, .floor = 1.0e-4F}),
            uploaded_value(harness, Clipping_samples{.level = 0.95F, .above = 1U}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, {.width = 1U, .height = 1U}, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            ramp_of(harness, 2U, 0U),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [color_p, stat_p, meter_p, clip_p, col_out, stat_out, meter_out, clip_out, bounds, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "color_samples",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = color_p}},
                            .textures = {{.index = 0, .texture = col_out}, {.index = 1, .texture = source}},
                        },
                        Dispatch{
                            .entry = "statistic_texel",
                            .grid = MTLSizeMake(1, 1, 1),
                            .buffers = {{.index = 0, .buffer = stat_p}},
                            .textures = {{.index = 0, .texture = stat_out}, {.index = 1, .texture = bounds}},
                        },
                        Dispatch{
                            .entry = "metering_samples",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = meter_p}},
                            .textures = {{.index = 0, .texture = meter_out}, {.index = 1, .texture = col_out}, {.index = 2, .texture = bounds}},
                        },
                        Dispatch{
                            .entry = "clipping_samples",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = clip_p}},
                            .textures = {{.index = 0, .texture = clip_out}, {.index = 1, .texture = meter_out}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = clip_out,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 6U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto texture_digest_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(harness.buffer(NSUInteger{4U * sizeof(std::uint32_t)}), image_of(harness, extent, 0U), image_of(harness, extent, 1U)).transform([&](const auto& held) {
            const auto& [digest_buf, first, second] = held;
            const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, Fill, test::metal::Copy, test::metal::Render_pass>> {
                return {
                    Fill{.buffer = digest_buf},
                    Dispatch{.entry = "texture_digest", .grid = extent.size(), .buffers = {{.index = 0, .buffer = digest_buf}}, .textures = {{.index = 0, .texture = source}}},
                };
            };
            return Workload{
                .frames = {frame(first), frame(second)},
                .output = digest_buf,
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
        return joined(uploaded_value(harness, rasm_metal_grid_origin{}),
            ramp_of(harness, clusters, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [origin, means, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> colors) {
                    return Dispatch{
                        .entry = "palette_labels",
                        .grid = extent.size(),
                        .buffers = {{.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = colors}, {.index = 2, .texture = means}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto lighting_analysis_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Lighting_levels{.weights = rec709_luminance, .floor = 1.0e-4F}),
            uploaded_value(harness, Lighting_gradients{.steepest = 1U}),
            uploaded_value(harness, Lighting_band{.floor = 1.0e-4F, .low = 2, .high = 12, .placed = 0U, .lifted = 1U}),
            ramp_of(harness, 16U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 2U),
            image_of(harness, extent, 3U),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [lvl_p, grad_p, band_p, ranks, levels, grads, bands, across, down, first, second] = held;
                const auto frame = [&](id<MTLTexture> sample) -> std::vector<std::variant<Dispatch, Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "lighting_levels",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = lvl_p}},
                            .textures = {{.index = 0, .texture = levels}, {.index = 1, .texture = sample}},
                        },
                        Dispatch{
                            .entry = "lighting_gradients",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = grad_p}},
                            .textures = {{.index = 0, .texture = grads}, {.index = 1, .texture = levels}, {.index = 2, .texture = across}, {.index = 3, .texture = down}},
                        },
                        Dispatch{
                            .entry = "lighting_band",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = band_p}},
                            .textures = {{.index = 0, .texture = bands}, {.index = 1, .texture = sample}, {.index = 2, .texture = levels}, {.index = 3, .texture = ranks}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = bands,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 7U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto scope_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Scope_kind kind) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto scope = [&](std::string_view entry, const auto& parameters) {
            return joined(uploaded_value(harness, parameters), plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U), image_of(harness, extent, 1U))
                .transform([&](const auto& held) {
                    const auto& [settings, output, first, second] = held;
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = std::string{entry},
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = settings}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                        };
                    };
                    return Workload{
                        .frames = {{frame(first)}, {frame(second)}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * 2U,
                        .complexity = extent.pixels(),
                    };
                });
        };
        switch (kind) {
        case Scope_kind::waveform:
            return scope("waveform", Waveform_parameters{.width = 256, .height = 256, .luminance = rec709_luminance});
        case Scope_kind::vectorscope:
            return scope("vectorscope", Vectorscope_parameters{.width = 256, .height = 256, .to_ypbpr = identity_mat4(), .reach = 0.5F});
        case Scope_kind::chromaticity:
            return scope("chromaticity", Chromaticity_parameters{.width = 256, .height = 256, .to_xyz = identity_mat4()});
        }
    });
}

[[gnu::aligned(128)]] auto chart_patches_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto patches = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Chart_patches params{
            .homography = identity_mat4(),
            .columns = patches > 24U ? 14 : 6,
            .taps_across = 4,
            .taps_down = 4,
            .sides = {1.0F / static_cast<float>(patches > 24U ? 14 : 6), 1.0F / static_cast<float>(patches > 24U ? 10 : 4)},
        };
        return joined(uploaded_value(harness, params),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, {.width = patches, .height = 1U}, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Dispatch{
                        .entry = "chart_patches",
                        .grid = MTLSizeMake(patches, 1U, 1U),
                        .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = patches,
                };
            });
    });
}

[[gnu::aligned(128)]] auto reference_scene_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Reference_scene params{.tint = {.x = 1.0F, .y = 0.96F, .z = 0.92F}, .level = 0.45F, .gradient = {0.2F, 0.35F}, .rim = 0.5F, .vignette = 0.3F, .blinds = 0.25F};
        return joined(uploaded_value(harness, params),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            ramp_of(harness, 9U, 0U),
            ramp_of(harness, 9U, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> highlights) {
                    return Dispatch{
                        .entry = "reference_scene",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = highlights}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto texture_op_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Texture_op_kind kind) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto prepare = [&](std::string_view entry, Extent in_ext, Extent out_ext, MTLPixelFormat out_fmt) {
            const std::uint32_t param_val = kind == Texture_op_kind::minimum ? 4U : 1U;
            return joined(uploaded_value(harness, param_val), plane_of(harness, out_ext, out_fmt), image_of(harness, in_ext, 0U), image_of(harness, in_ext, 1U)).transform([&](const auto& held) {
                const auto& [param_buf, output, first, second] = held;

                const auto frame = [&](id<MTLTexture> input) {
                    return Dispatch{
                        .entry = std::string{entry},
                        .grid = out_ext.size(),
                        .buffers = kind == Texture_op_kind::row_prefix || kind == Texture_op_kind::minimum ? std::vector<test::metal::Buffer_binding>{{.index = 0, .buffer = param_buf}}
                                                                                                           : std::vector<test::metal::Buffer_binding>{},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                        .threadgroup = kind == Texture_op_kind::row_prefix ? std::optional{MTLSizeMake(64U, 1U, 1U)} : std::nullopt,
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = in_ext.pixels(),
                    .bytes = (in_ext.pixels() * texel_bytes) + (out_ext.pixels() * (out_fmt == MTLPixelFormatR32Float ? sizeof(float) : texel_bytes)),
                    .complexity = in_ext.pixels(),
                };
            });
        };
        const Extent prefix{.width = 64U, .height = extent.height};
        switch (kind) {
        case Texture_op_kind::row_prefix:
            return prepare("image_row_prefix", prefix, prefix, MTLPixelFormatRGBA32Float);
        case Texture_op_kind::seed_distance:
            return prepare("image_seed_distance", extent, extent, MTLPixelFormatR32Float);
        case Texture_op_kind::sum_columns:
            return prepare("image_sum_columns", extent, Extent{.width = extent.width, .height = 1U}, MTLPixelFormatRGBA32Float);
        case Texture_op_kind::minimum:
            return prepare("image_minimum", extent, Extent{.width = (extent.width + 7U) / 8U, .height = (extent.height + 7U) / 8U}, MTLPixelFormatR32Float);
        }
    });
}

[[gnu::aligned(128)]] auto world_position_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const World_position_parameters wp{.camera = default_camera(extent), .axes = identity_mat4()};
        const std::array parts{record_bytes(wp), empty_record_bytes()};
        return joined(uploaded(harness, concat_records(parts)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [steps, origin, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> depth) {
                    return Dispatch{
                        .entry = "color_program",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = steps}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = depth}},
                        .stitched = Stitched_graph{.function_name = "color_run", .steps = {"world_position", "reciprocal"}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/histogram/natural", histogram_case, context, Content::natural, false));
    sized(*benchmark::RegisterBenchmark("imaging/histogram/flat", histogram_case, context, Content::flat, false));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/histogram_full", histogram_case, context, Content::natural, true));
    sized(*benchmark::RegisterBenchmark("imaging/luminance_samples", luminance_samples_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/row_sort", row_sort_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/normal_scores", normal_scores_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/color_metering", color_and_metering_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/analysis/texture_digest", texture_digest_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/analysis/palette_labels", palette_labels_case, context), "clusters", cluster_counts);
    sized(*benchmark::RegisterBenchmark("imaging/analysis/lighting", lighting_analysis_case, context));
    std::ranges::for_each(scope_rows, [&](const Scope_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, scope_case, context, row.kind)); });
    sized_with_param(*benchmark::RegisterBenchmark("imaging/analysis/chart_patches", chart_patches_case, context), "patches", patch_counts);
    sized(*benchmark::RegisterBenchmark("imaging/analysis/reference_scene", reference_scene_case, context));
    std::ranges::for_each(texture_op_rows, [&](const Texture_op_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, texture_op_case, context, row.kind)); });
    sized(*benchmark::RegisterBenchmark("imaging/analysis/world_position", world_position_case, context));
}

}
