#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <initializer_list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include <magic_enum/magic_enum.hpp>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/optics/bloom.h"
#include "graphics/imaging/optics/bokeh.h"
#include "graphics/imaging/optics/bokeh_depth.h"
#include "graphics/imaging/optics/convolution.h"
#include "graphics/imaging/optics/diffraction.h"
#include "graphics/imaging/optics/edges.h"
#include "graphics/imaging/optics/flares.h"
#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/imaging/optics/maps.h"
#include "graphics/imaging/optics/moments.h"
#include "graphics/imaging/optics/outlines.h"
#include "graphics/imaging/optics/sharpen.h"
#include "graphics/imaging/optics/tone.h"
#include "graphics/imaging/optics/vignette.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Buffer_binding;
using test::metal::Commit_mode;
using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Stitched_graph;
using test::metal::Texture_binding;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Mark : std::uint8_t {
    identity,
    crease,
    silhouette,
};

enum class Warp_kind : std::uint8_t {
    planar,
    displacement_twirl,
    displacement_turbulence,
    reprojection_polar,
    shaken,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Flood {
    std::vector<Step> passes;
    id<MTLTexture> labels;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t convolution_tile_capacity = 16384U / texel_bytes;
constexpr std::uint32_t minimum_side = 8U;
constexpr float sector_uniformity = 2.0F;
constexpr std::int32_t tone_slices = 16;
constexpr std::size_t tone_cell_level = 4U;

constexpr std::array<std::uint32_t, 4> convolution_sides{3U, 5U, 9U, 17U};
constexpr std::array<std::int64_t, 2> edge_filter_counts{2, 4};
constexpr std::array<std::int64_t, 2> bloom_levels{4, 8};
constexpr std::array<std::int64_t, 2> ghost_copy_counts{2, 4};
constexpr std::array<std::int64_t, 3> bokeh_caps{4, 16, 48};
constexpr std::array<std::int64_t, 2> diffraction_band_counts{4, 12};
constexpr std::array<std::int64_t, 2> flare_ghost_counts{4, 12};
constexpr std::array<std::int64_t, 2> quadrant_radii{4, 16};
constexpr std::array<std::int64_t, 3> sector_radii{4, 8, 12};
constexpr std::array<std::int64_t, 2> warp_sample_counts{1, 4};
constexpr std::array<std::array<std::int64_t, 2>, 1> full_hd_only{full_hd};

constexpr std::array silhouette_marks{Mark::silhouette};
constexpr std::array identity_crease_marks{Mark::identity, Mark::crease};
constexpr std::array<std::span<const Mark>, 2> stroke_rows{silhouette_marks, identity_crease_marks};

constexpr rasm_metal_iris_parameters default_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.5F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};

constexpr std::array<float, 18> scharr_gradients{
    3.0F / 32.0F,
    0.0F,
    -3.0F / 32.0F,
    10.0F / 32.0F,
    0.0F,
    -10.0F / 32.0F,
    3.0F / 32.0F,
    0.0F,
    -3.0F / 32.0F,
    3.0F / 32.0F,
    10.0F / 32.0F,
    3.0F / 32.0F,
    0.0F,
    0.0F,
    0.0F,
    -3.0F / 32.0F,
    -10.0F / 32.0F,
    -3.0F / 32.0F,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto fits_tile(Convolution window) noexcept -> bool {
    return (tile_group.width + window.width - 1U) * (tile_group.height + window.height - 1U) <= convolution_tile_capacity;
}

auto convolution_entry(Convolution window) -> std::string { return fits_tile(window) ? "convolution_tiled" : "convolution"; }

auto gaussian_of(std::uint32_t reach, float sigma) -> std::vector<float> {
    const auto weights = std::views::iota(-static_cast<std::int32_t>(reach), static_cast<std::int32_t>(reach) + 1)
                         | std::views::transform([sigma](std::int32_t tap) { return std::exp(-0.5F * std::pow(static_cast<float>(tap) / sigma, 2.0F)); })
                         | std::ranges::to<std::vector>();
    const float total = std::ranges::fold_left(weights, 0.0F, std::plus{});
    return weights | std::views::transform([total](float weight) { return weight / total; }) | std::ranges::to<std::vector>();
}

auto kernel(const Dispatch& shape, Extent grid, id<MTLTexture> into, std::initializer_list<id<MTLTexture>> reading = {}, std::initializer_list<id<MTLBuffer>> buffers = {}) -> Dispatch {
    return Dispatch{
        .entry = shape.entry,
        .grid = grid.size(),
        .buffers = std::views::indices(buffers.size()) | std::views::transform([&buffers](std::size_t at) { return Buffer_binding{.index = at, .buffer = buffers.begin()[at]}; })
                   | std::ranges::to<std::vector>(),
        .textures = std::views::indices(reading.size() + 1U)
                    | std::views::transform([&](std::size_t at) { return Texture_binding{.index = at, .texture = at == 0U ? into : reading.begin()[at - 1U]}; })
                    | std::ranges::to<std::vector>(),
        .threadgroup = shape.threadgroup,
        .indirect_resources = shape.indirect_resources,
        .stitched = shape.stitched,
        .pass_label = shape.pass_label,
    };
}

auto swept(std::string entry, Convolution window, std::array<id<MTLBuffer>, 3> buffers, Extent extent, id<MTLTexture> into, id<MTLTexture> source) -> Dispatch {
    return kernel({.entry = std::move(entry), .threadgroup = fits_tile(window) ? std::optional{tile_group} : std::nullopt}, extent, into, {source}, {buffers[0], buffers[1], buffers[2]});
}

auto chained(std::initializer_list<std::vector<Step>> parts) -> std::vector<Step> { return parts | std::views::join | std::ranges::to<std::vector>(); }

auto flood_steps(Extent extent) -> std::vector<Jump_flood> {
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(extent.width, extent.height) - 1U));
    return std::views::indices(levels + 1U)
           | std::views::transform([levels](std::uint32_t at) { return Jump_flood{.step = at < levels ? std::int32_t{1} << (levels - 1U - at) : 1}; })
           | std::ranges::to<std::vector>();
}

auto flood_buffers_of(const Compute_harness& harness, Extent extent) -> std::expected<std::vector<id<MTLBuffer>>, Compute_error> {
    return test::metal::collected(flood_steps(extent) | std::views::transform([&harness](Jump_flood step) { return uploaded_value(harness, step); }));
}

auto flooded(std::span<const id<MTLBuffer>> steps, std::array<id<MTLTexture>, 2> labels, Extent extent) -> Flood {
    return Flood{
        .passes = std::views::indices(steps.size())
                  | std::views::transform([&](std::size_t at) -> Step { return kernel({.entry = "jump_flood"}, extent, labels[(at + 1U) % 2U], {labels[at % 2U]}, {steps[at]}); })
                  | std::ranges::to<std::vector>(),
        .labels = labels[steps.size() % 2U],
    };
}

auto matching_table_of(const Compute_harness& harness, std::uint32_t bands) -> std::expected<id<MTLTexture>, Compute_error> {
    const auto entries = std::views::indices(bands) | std::views::transform([bands](std::uint32_t at) {
        const float fraction = static_cast<float>(at) / static_cast<float>(bands - 1U);
        return std::array{0.8F - (0.5F * fraction), 0.5F + (0.4F * std::sin(fraction * std::numbers::pi_v<float>)), 0.2F + (0.7F * fraction), 0.75F + (0.5F * fraction)};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(bands, 1U, 1U), entries);
}

auto anchor_of(Extent extent, float target_x) noexcept -> Anchor_parameters {
    return Anchor_parameters{
        .camera = default_camera(extent),
        .target = {target_x, 0.4F, -5.0F, 1.0F},
        .position = {static_cast<float>(extent.width) * 0.45F, static_cast<float>(extent.height) * 0.42F},
        .projected = 1U,
    };
}

auto flare_layer_of(Anchor_parameters anchor, float gain, std::int32_t ghosts) noexcept -> Flare_layer {
    return Flare_layer{
        .anchor = anchor,
        .streaks = default_noise(),
        .iris = default_iris,
        .field = default_seed(0U),
        .draws = default_seed(1U),
        .frame = identity_frame(),
        .spectra =
            {
                .hotspot = {.first = 0U, .count = 8U, .offset = 0.0F},
                .starburst = {.first = 8U, .count = 8U, .offset = 0.0F},
                .bar = {.first = 16U, .count = 8U, .offset = 0.0F},
                .ring = {.first = 24U, .count = 8U, .offset = 0.0F},
                .ghosts = {.first = 32U, .count = 16U, .offset = 0.0F},
            },
        .hotspot_gain = gain,
        .hotspot_size = 0.14F,
        .hotspot_band = 0.04F,
        .starburst_gain = 0.8F,
        .starburst_length = 0.35F,
        .starburst_density = 6.0F,
        .starburst_sharpness = 2.0F,
        .shimmer = 0.2F,
        .bar_gain = 0.5F,
        .bar_length = 0.6F,
        .bar_thickness = 0.02F,
        .bar_turn = {1.0F, 0.0F},
        .ring_gain = 0.4F,
        .ring_radius = 0.32F,
        .ring_width = 0.05F,
        .ring_band = 0.03F,
        .ring_magnification = 1.0F,
        .ghost_gain = 0.6F,
        .ghost_size = 0.09F,
        .ghost_first = -0.8F,
        .ghost_last = 1.4F,
        .ghost_variation = 0.3F,
        .ghost_softness = 0.25F,
        .ghost_count = ghosts,
        .fringe = 0.08F,
    };
}

auto map_of(Coordinate_map_code kind) noexcept -> Map_parameters {
    return Map_parameters{.kind = kind, .sampling = rasm_metal_sampling_code_linear, .across = rasm_metal_wrap_mode_code_clamp, .down = rasm_metal_wrap_mode_code_clamp, .reach = 3};
}

auto warp_maps_of(Warp_kind kind, Extent extent, float phase, id<MTLTexture> _Nonnull window) -> std::vector<std::byte> {
    switch (kind) {
    case Warp_kind::planar:
        return record_bytes(Planar_map_parameters{
            .map = map_of(coordinate_map_code_planar),
            .homography = {.rows = {{0.98F, 0.02F, 0.0F, 4.0F * phase}, {-0.02F, 0.98F, 0.0F, 3.0F * phase}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}},
        });
    case Warp_kind::displacement_twirl:
        return record_bytes(Displacement_map_parameters{.map = map_of(coordinate_map_code_displacement), .center = {0.5F, 0.5F}, .field = displacement_code_twirl},
            record_bytes(Twirl_parameters{.angle = 0.75F * phase, .radius = 0.45F, .falloff = 1.5F, .arms = 3, .arm_offset = 0.1F}));
    case Warp_kind::displacement_turbulence:
        return record_bytes(Displacement_map_parameters{.map = map_of(coordinate_map_code_displacement), .center = {0.5F, 0.5F}, .field = displacement_code_turbulence},
            record_bytes(Turbulence_parameters{.source = default_noise(), .amount = {0.05F * phase, 0.05F * phase}, .seed = default_seed(0U)}));
    case Warp_kind::reprojection_polar:
        return concat_records(std::array{
            record_bytes(Reprojection_map_parameters{
                .map = map_of(coordinate_map_code_reprojection),
                .output = default_projection(extent, rasm_metal_projection_code_stereographic),
                .input = default_projection(extent, rasm_metal_projection_code_rectilinear),
                .turn = {0.0F, 0.0F, 0.0F, 1.0F},
                .output_window = table_handle(window),
                .input_window = table_handle(window),
            }),
            record_bytes(Polar_map_parameters{.map = map_of(coordinate_map_code_polar), .inverse = 1U, .center = {0.5F, 0.5F}}),
        });
    case Warp_kind::shaken:
        return record_bytes(Shaken_map_parameters{
            .map = map_of(coordinate_map_code_shaken),
            .shake = {.rate = 1.5F, .amplitude = {0.015F, 0.01F}, .rotation = 0.03F, .zoom = 1.02F, .octaves = {.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F}, .seed = default_seed(0U)},
            .time = 1.25F * phase,
            .motion = identity_frame(),
            .placed = identity_frame(),
        });
    }
    std::unreachable();
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto convolution_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::uint32_t side) -> void {
    const Extent extent = extent_of(state);
    const Convolution window = centered(side, side);
    const auto row = gaussian_of(side / 2U, static_cast<float>(side / 2U) / 3.0F);
    const auto weights = std::views::indices(row.size() * row.size()) | std::views::transform([&row](std::size_t at) { return row[at / row.size()] * row[at % row.size()]; })
                         | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, window),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, weights),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, taps, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> { return {swept(convolution_entry(window), window, {settings, origin, taps}, extent, output, source)}; };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto convolution_edges_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto filters = static_cast<std::uint32_t>(state.range(2));
    const Convolution_edges record{.window = centered(3U, 3U), .response = {.strongest = 0U, .gain = 1.0F}, .count = filters};
    const auto weights = std::views::indices(filters * 9U) | std::views::transform([](std::size_t at) { return scharr_gradients[at % scharr_gradients.size()]; }) | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, record),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, weights),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, taps, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> { return {swept("convolution_edges_tiled", record.window, {settings, origin, taps}, extent, output, source)}; };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels() * filters,
                };
            });
    });
}

[[gnu::aligned(128)]] auto bloom_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Commit_mode mode) -> void {
    const Extent extent = extent_of(state);
    const auto levels = static_cast<std::size_t>(state.range(2));
    const auto extents = std::views::indices(levels) | std::views::transform([extent](std::size_t level) { return extent.reduced(level + 1U); }) | std::ranges::to<std::vector>();
    const auto size = [&](std::size_t at) { return at == 0U ? extent : extents[at - 1U]; };
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto planes = [&](std::span<const Extent> sizes) {
            return test::metal::collected(sizes | std::views::transform([&harness](Extent level) { return plane_of(harness, level, MTLPixelFormatRGBA16Float); }));
        };
        const auto merges = test::metal::collected(std::views::indices(levels) | std::views::transform([&](std::size_t at) {
            const auto scale = static_cast<float>(levels + 1U - at);
            return uploaded_value(harness, Bloom_merge{.fine = 1.0F / scale, .coarse = (scale - 1.0F) / scale});
        }));
        return joined(uploaded_value(harness, Bloom_downsample{.weighted = 1U}),
            uploaded_value(harness, Bloom_downsample{.weighted = 0U}),
            merges,
            planes(extents),
            planes(std::span{extents}.first(levels - 1U)),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [weighted, plain, merged, pyramid, blends, target, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    const auto finer = [&](std::size_t at) { return at == 0U ? source : pyramid[at - 1U]; };
                    const auto blended = [&](std::size_t at) { return at == 0U ? target : at == levels ? pyramid[levels - 1U] : blends[at - 1U]; };
                    return std::views::indices(2U * levels) | std::views::transform([&](std::size_t pass) -> Step {
                        const std::size_t at = pass < levels ? pass : (2U * levels) - 1U - pass;
                        return pass < levels ? kernel({.entry = "bloom_downsample", .pass_label = "bloom_downsample"}, extents[at], pyramid[at], {finer(at)}, {at == 0U ? weighted : plain})
                                             : kernel({.entry = "bloom_merge", .pass_label = "bloom_merge"}, size(at), blended(at), {finer(at), blended(at + 1U)}, {merged[at]});
                    }) | std::ranges::to<std::vector>();
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = target,
                    .pixels = extent.pixels(),
                    .bytes = std::ranges::fold_left(std::views::indices(levels) | std::views::transform([&](std::size_t at) {
                        return (size(at).pixels() * (at == 0U ? texel_bytes : half_texel_bytes) * 3U) + (extents[at].pixels() * half_texel_bytes * 2U);
                    }),
                        0UZ,
                        std::plus{}),
                    .complexity = extent.pixels(),
                    .mode = mode,
                };
            });
    });
}

[[gnu::aligned(128)]] auto ghosts_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto copies = static_cast<std::int32_t>(state.range(2));
    const auto last = static_cast<std::size_t>(copies) - 1U;
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(test::metal::collected(std::views::iota(1, copies)
                                             | std::views::transform([&](std::int32_t pass) { return uploaded_value(harness, Ghost_copies{.pass = pass, .iterations = copies, .modulation = 0.35F}); })),
            plane_of(harness, extent, MTLPixelFormatRGBA16Float),
            plane_of(harness, extent, MTLPixelFormatRGBA16Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 2U))
            .transform([&](const auto& held) {
                const auto& [settings, even, odd, target, first, second, wide] = held;
                const std::array pair{even, odd};
                const auto frame = [&](id<MTLTexture> narrow) {
                    return chained({
                        {kernel({.entry = "ghost_sources"}, extent, pair[0], {narrow, wide})},
                        std::views::iota(1UZ, last + 1U) | std::views::transform([&](std::size_t index) -> Step {
                            return kernel({.entry = "ghost_copies"}, extent, index == last ? target : pair[index % 2U], {pair[(index - 1U) % 2U]}, {settings[index - 1U]});
                        }) | std::ranges::to<std::vector>(),
                    });
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = target,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * ((texel_bytes * 3U) + (half_texel_bytes * 2U * last)),
                    .complexity = extent.pixels() * static_cast<std::size_t>(copies),
                };
            });
    });
}

[[gnu::aligned(128)]] auto spread_veiling_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Spread_block block{.width = static_cast<std::int32_t>(extent.width), .height = static_cast<std::int32_t>(extent.height), .left = 0, .top = 0};
        return generator_of(harness,
            extent,
            {.entry = "spread_veiling"},
            uploaded_value(harness, Spread_veiling_parameters{.degrees_per_pixel = 0.04F, .block = block}),
            uploaded_value(harness, Spread_veiling_parameters{.degrees_per_pixel = 0.06F, .block = block}));
    });
}

[[gnu::aligned(128)]] auto spread_bokeh_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return generator_of(harness,
            extent,
            {.entry = "spread_bokeh"},
            uploaded_value(harness, rasm_metal_spread_bokeh_parameters{.iris = default_iris, .fringe = 0.08F, .radii = {18.0F, 16.0F, 14.0F, 16.0F}}),
            uploaded_value(harness, rasm_metal_spread_bokeh_parameters{.iris = default_iris, .fringe = 0.12F, .radii = {24.0F, 22.0F, 20.0F, 22.0F}}));
    });
}

[[gnu::aligned(128)]] auto spectral_gain_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto width = static_cast<std::int32_t>(extent.width);
        return generator_of(harness,
            extent,
            {.entry = "spectral_gain"},
            uploaded_value(harness, Spectral_gain{.width = width, .exponent = 1.6F, .knee = 0.05F, .coverage = 1.0F}),
            uploaded_value(harness, Spectral_gain{.width = width, .exponent = 2.0F, .knee = 0.08F, .coverage = 1.0F}));
    });
}

[[gnu::aligned(128)]] auto bokeh_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto cap = static_cast<float>(state.range(2));
    const auto shift = static_cast<std::size_t>(std::countr_zero(minimum_side));
    const auto levels = (static_cast<std::size_t>(std::bit_width(std::max(extent.width, extent.height) - 1U)) + shift - 1U) / shift;
    const auto minima = std::views::indices(levels) | std::views::transform([&](std::size_t at) { return extent.reduced(shift * (at + 1U)); }) | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, record_bytes(Bokeh_depth_parameters{.focus_distance = 3.0F, .focus_distance_residual = 0.0F, .radius_scale = cap, .cap = cap})),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded_value(harness, minimum_side / 2U),
            uploaded_value(harness, rasm_metal_bokeh_gather_parameters{.iris = default_iris, .fringe = 0.0F, .cap = cap}),
            plane_of(harness, extent, MTLPixelFormatR32Float),
            test::metal::collected(minima | std::views::transform([&harness](Extent level) { return plane_of(harness, level, MTLPixelFormatR32Float); })),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [program, origin, quads, gather, radii, nearest, output, first, second, first_depth, second_depth] = held;
                const auto frame = [&](id<MTLTexture> source, id<MTLTexture> depth) {
                    return chained({
                        {kernel({.entry = "color_program", .stitched = Stitched_graph{.function_name = "color_run", .steps = {"bokeh_depth"}}}, extent, radii, {depth}, {program, origin})},
                        std::views::indices(levels) | std::views::transform([&](std::size_t at) -> Step {
                            return kernel({.entry = "image_minimum"}, minima[at], nearest[at], {at == 0U ? radii : nearest[at - 1U]}, {quads});
                        }) | std::ranges::to<std::vector>(),
                        {kernel({.entry = "bokeh_gather"}, extent, output, {source, radii, nearest.back()}, {gather, origin})},
                    });
                };
                return Workload{
                    .frames = {frame(first, first_depth), frame(second, second_depth)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * ((texel_bytes * 3U) + (sizeof(float) * 2U)),
                    .complexity = extent.pixels() * static_cast<std::size_t>(std::pow((2.0F * cap) + 1.0F, 2.0F)),
                };
            });
    });
}

[[gnu::aligned(128)]] auto diffraction_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto bands = static_cast<std::uint32_t>(state.range(2));
    const Extent spectrum{.width = 33U, .height = 64U};
    const Extent sections{.width = bands, .height = std::min(extent.height, 64U)};
    const Extent normalization{.width = bands, .height = 1U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(matching_table_of(harness, bands),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, sections, MTLPixelFormatR32Float),
            plane_of(harness, normalization, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            r32_plane_of(harness, spectrum, 0U, 2.0F),
            r32_plane_of(harness, spectrum, 1U, 2.0F))
            .and_then([&](const auto& held) {
                const auto& [matching, origin, lines, totals, output, first, second] = held;
                const Diffraction_lines record{
                    .block = {.width = static_cast<std::int32_t>(extent.width), .height = static_cast<std::int32_t>(extent.height), .left = 0, .top = 0},
                    .matching = table_handle(matching),
                };
                return uploaded_value(harness, record).transform([&](id<MTLBuffer> settings) {
                    const auto frame = [&](id<MTLTexture> power) -> std::vector<Step> {
                        return {
                            kernel({.entry = "diffraction_lines", .indirect_resources = {matching}}, sections, lines, {power}, {settings, origin}),
                            kernel({.entry = "image_sum_columns"}, normalization, totals, {lines}),
                            kernel({.entry = "diffraction", .indirect_resources = {matching}}, extent, output, {power, totals}, {settings, origin}),
                        };
                    };
                    return Workload{
                        .frames = {frame(first), frame(second)},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes,
                        .complexity = extent.pixels() * bands,
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto flare_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto ghosts = static_cast<std::int32_t>(state.range(2));
    const Extent occlusion{.width = 25U, .height = 25U};
    const std::array anchors{anchor_of(extent, 1.2F), anchor_of(extent, -1.1F)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Flare_occlusion{.anchor = anchors[0], .radius = 12.0F}),
            uploaded_value(harness, Flare_occlusion{.anchor = anchors[1], .radius = 12.0F}),
            uploaded_value(harness, flare_layer_of(anchors[0], 1.2F, ghosts)),
            uploaded_value(harness, flare_layer_of(anchors[1], 1.5F, ghosts)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            ramp_of(harness, 48U, 0U),
            plane_of(harness, occlusion, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [first_occlusion, second_occlusion, first_layer, second_layer, origin, table, visibility, output, first_depth, second_depth] = held;
                const auto frame = [&](id<MTLBuffer> occluded, id<MTLBuffer> layer, id<MTLTexture> depth) -> std::vector<Step> {
                    return {
                        kernel({.entry = "flare_occlusion"}, occlusion, visibility, {depth}, {occluded}),
                        kernel({.entry = "flare_layer"}, extent, output, {table, visibility}, {layer, origin}),
                    };
                };
                return Workload{
                    .frames = {frame(first_occlusion, first_layer, first_depth), frame(second_occlusion, second_layer, second_depth)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels() * static_cast<std::size_t>(ghosts),
                };
            });
    });
}

[[gnu::aligned(128)]] auto rays_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Anchor_parameters anchor = anchor_of(extent, 1.2F);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Ray_occlusion{.anchor = anchor}),
            uploaded_value(harness, Ray_march{.anchor = anchor, .seed = default_seed(0U), .reach = 0.65F, .jitter = 0.5F, .gain = 1.1F}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            texel_of(harness, {1.0F, 0.92F, 0.78F, 1.0F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 0U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [occlusion, march, origin, tint, occluded, output, first, second, depth] = held;
                const auto frame = [&](id<MTLTexture> light) -> std::vector<Step> {
                    return {
                        kernel({.entry = "ray_occlusion"}, extent, occluded, {light, depth}, {occlusion}),
                        kernel({.entry = "ray_march"}, extent, output, {occluded, tint}, {march, origin}),
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 5U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto kuwahara_quadrants_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto radius = static_cast<std::uint32_t>(state.range(2));
    const auto reach = static_cast<std::int32_t>(radius);
    const Extent wide{.width = extent.width + radius, .height = extent.height};
    const Extent grown{.width = extent.width + radius, .height = extent.height + radius};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Box_moments_parameters{.reach = reach, .across = 1, .down = 0, .square_values = 1U}),
            uploaded_value(harness, Box_moments_parameters{.reach = reach, .across = 0, .down = 1, .square_values = 0U}),
            uploaded_value(harness, Kuwahara_quadrants_parameters{.reach = reach}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, wide, MTLPixelFormatRGBA32Float),
            plane_of(harness, wide, MTLPixelFormatRGBA32Float),
            plane_of(harness, grown, MTLPixelFormatRGBA32Float),
            plane_of(harness, grown, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [rows, columns, choice, origin, row_means, row_squares, means, squares, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        kernel({.entry = "box_moments"}, wide, row_means, {row_squares, source, source}, {rows, origin}),
                        kernel({.entry = "box_moments"}, grown, means, {squares, row_means, row_squares}, {columns, origin}),
                        kernel({.entry = "kuwahara_quadrants"}, extent, output, {means, squares}, {choice}),
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = (extent.pixels() * texel_bytes * 2U) + (wide.pixels() * texel_bytes * 4U) + (grown.pixels() * texel_bytes * 4U),
                    .complexity = extent.pixels() * radius,
                };
            });
    });
}

[[gnu::aligned(128)]] auto kuwahara_sectors_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto radius = static_cast<float>(state.range(2));
    const auto reach = static_cast<std::uint32_t>(std::ceil(3.0F * sector_uniformity));
    const Convolution scharr = centered(3U, 3U);
    const Convolution across = centered((2U * reach) + 1U, 1U);
    const Convolution down = centered(1U, (2U * reach) + 1U);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, scharr),
            uploaded_value(harness, across),
            uploaded_value(harness, down),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, scharr_gradients),
            uploaded(harness, gaussian_of(reach, sector_uniformity)),
            uploaded_value(harness, Kuwahara_sectors_parameters{.radius = radius, .sharpness = 8.0F, .eccentricity = 1.0F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [gradient_window, across_window, down_window, origin, gradients, blur, settings, tensor, row, smooth, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        swept("convolution_tensor_tiled", scharr, {gradient_window, origin, gradients}, extent, tensor, source),
                        swept(convolution_entry(across), across, {across_window, origin, blur}, extent, row, tensor),
                        swept(convolution_entry(down), down, {down_window, origin, blur}, extent, smooth, row),
                        kernel({.entry = "kuwahara_sectors"}, extent, output, {source, smooth}, {settings, origin}),
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 9U,
                    .complexity = extent.pixels() * static_cast<std::size_t>(std::pow((2.0F * radius) + 1.0F, 2.0F)),
                };
            });
    });
}

[[gnu::aligned(128)]] auto outlines_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::span<const Mark> marks) -> void {
    const Extent extent = extent_of(state);
    const auto flood_count = flood_steps(extent).size();
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto mark_settings = [&](std::size_t at) -> std::expected<id<MTLBuffer>, Compute_error> {
            const std::uint32_t first = at == 0U ? 1U : 0U;
            switch (marks[at]) {
            case Mark::identity:
                return uploaded_value(harness, Outlines_identity_parameters{.first = first});
            case Mark::crease:
                return uploaded_value(harness, Outlines_crease_parameters{.first = first, .cosine = 0.85F});
            case Mark::silhouette:
                return uploaded_value(harness, Outlines_silhouette_parameters{.first = first, .step_squared = 0.02F, .orthographic = 0U});
            }
            std::unreachable();
        };
        return joined(test::metal::collected(std::views::indices(marks.size()) | std::views::transform(mark_settings)),
            flood_buffers_of(harness, extent),
            uploaded_value(harness, Outline_claim{.first = 1U}),
            uploaded_value(harness,
                Outlines_parameters{
                    .alignment = 0.0F,
                    .first = 1U,
                    .pixels = 2.0F,
                    .has_taper = 0U,
                    .near = 1.0F,
                    .has_world = 0U,
                    .meters = 0.05F,
                    .camera = default_camera(extent),
                }),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            texel_of(harness, {0.1F, 0.1F, 0.12F, 1.0F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth),
            image_of(harness, extent, 0U, Content::normals),
            image_of(harness, extent, 1U, Content::normals),
            image_of(harness, extent, 0U, Content::identities),
            image_of(harness, extent, 1U, Content::identities))
            .transform([&](const auto& held) {
                const auto& [settings, steps, claimed, paint, origin, light, even_marks, odd_marks, claim, even_labels, odd_labels, output, first_depth, second_depth, first_normals,
                    second_normals, first_ids, second_ids] = held;
                const std::array planes{even_marks, odd_marks};
                const id<MTLTexture> mask = planes[(marks.size() - 1U) % 2U];
                const Flood flood = flooded(steps, {even_labels, odd_labels}, extent);
                const auto frame = [&](id<MTLTexture> depth, id<MTLTexture> normals, id<MTLTexture> ids) {
                    const auto marked = [&](std::size_t at) -> Step {
                        const id<MTLTexture> prior = at == 0U ? depth : planes[(at - 1U) % 2U];
                        const Dispatch shape{.entry = std::format("outlines_{}", magic_enum::enum_name(marks[at]))};
                        switch (marks[at]) {
                        case Mark::identity:
                            return kernel(shape, extent, planes[at % 2U], {ids, depth, prior}, {settings[at]});
                        case Mark::crease:
                            return kernel(shape, extent, planes[at % 2U], {normals, depth, prior}, {settings[at]});
                        case Mark::silhouette:
                            return kernel(shape, extent, planes[at % 2U], {depth, depth, prior}, {settings[at], origin});
                        }
                        std::unreachable();
                    };
                    return chained({
                        std::views::indices(marks.size()) | std::views::transform(marked) | std::ranges::to<std::vector>(),
                        {kernel({.entry = "outline_claim"}, extent, claim, {mask, mask}, {claimed}), kernel({.entry = "outline_seeds"}, extent, even_labels, {claim})},
                        flood.passes,
                        {kernel({.entry = "outlines"}, extent, output, {flood.labels, claim, light, light, light}, {paint})},
                    });
                };
                return Workload{
                    .frames = {frame(first_depth, first_normals, first_ids), frame(second_depth, second_normals, second_ids)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * ((4U * marks.size()) + (2U * flood_count) + 7U),
                    .complexity = extent.pixels() * (marks.size() + flood_count),
                };
            });
    });
}

[[gnu::aligned(128)]] auto lines_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto flood_count = flood_steps(extent).size();
    const Convolution_edges response{.window = centered(3U, 3U), .response = {.strongest = 0U, .gain = 1.0F}, .count = 2U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, response),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, scharr_gradients),
            uploaded_value(harness, Edge_seeds{.threshold = 0.2F}),
            uploaded_value(harness, Lines_parameters{.width = 2.0F, .floor = 0.0F}),
            flood_buffers_of(harness, extent),
            texel_of(harness, {0.06F, 0.07F, 0.09F, 1.0F}),
            texel_of(harness, {0.95F, 0.92F, 0.88F, 1.0F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRG8Unorm),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatR32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [edge_settings, origin, gradients, seed_settings, line_settings, steps, ink, underlay, edges, seeds, even_labels, odd_labels, distance, output, first, second] = held;
                const Flood flood = flooded(steps, {even_labels, odd_labels}, extent);
                const auto frame = [&](id<MTLTexture> source) {
                    return chained({
                        {
                            swept("convolution_edges_tiled", response.window, {edge_settings, origin, gradients}, extent, edges, source),
                            kernel({.entry = "edge_seeds"}, extent, seeds, {edges}, {seed_settings}),
                            kernel({.entry = "outline_seeds"}, extent, even_labels, {seeds}),
                        },
                        flood.passes,
                        {
                            kernel({.entry = "image_seed_distance"}, extent, distance, {flood.labels}),
                            kernel({.entry = "lines"}, extent, output, {distance, ink, underlay}, {line_settings}),
                        },
                    });
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * ((texel_bytes * ((2U * flood_count) + 6U)) + (sizeof(float) * 2U)),
                    .complexity = extent.pixels() * (flood_count + 5U),
                };
            });
    });
}

[[gnu::aligned(128)]] auto local_tone_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent coarse = extent.reduced(tone_cell_level);
    const auto layers = static_cast<std::size_t>(tone_slices / 2);
    const auto slabs = std::vector(coarse.pixels() * layers, std::array{0.25F, 1.0F, 0.35F, 1.0F});
    constexpr std::array<std::array<float, 4>, 2> stop_range{std::array{-8.0F, 0.0F, 0.0F, 0.0F}, std::array{4.0F, 0.0F, 0.0F, 0.0F}};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Tone_stops{.density = 1.0F, .slices = tone_slices}),
            uploaded_value(harness,
                Local_tone_parameters{.highlights = 0.85F, .shadows = 1.15F, .detail = 1.1F, .scale = std::ldexp(1.0F, -static_cast<int>(tone_cell_level)), .pivot = std::log2(0.18F)}),
            harness.texture_array(coarse.size(), layers, MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{slabs})),
            image_of(harness, coarse, 0U),
            texels_of(harness, MTLSizeMake(stop_range.size(), 1U, 1U), stop_range),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            r32_plane_of(harness, extent, 0U, -8.0F),
            r32_plane_of(harness, extent, 1U, -8.0F),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [stops, grade, slab_array, cells, range, samples, output, first_levels, second_levels, first, second] = held;
                const auto frame = [&](id<MTLTexture> source, id<MTLTexture> levels) -> std::vector<Step> {
                    return {
                        kernel({.entry = "tone_stops"}, extent, samples, {source, levels, range}, {stops}),
                        kernel({.entry = "local_tone"}, extent, output, {source, samples, slab_array, cells}, {grade}),
                    };
                };
                return Workload{
                    .frames = {frame(first, first_levels), frame(second, second_levels)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * ((texel_bytes * 5U) + sizeof(float)),
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto warped_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Warp_kind kind) -> void {
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(texel_of(harness, {-1.0F, -1.0F, 1.0F, 1.0F}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) {
                const auto& [window, origin, output, first, second] = held;
                const auto sampled = std::views::indices(samples) | std::views::transform([&](std::uint32_t at) {
                    return record_bytes(Warp_sample_parameters{.gains = {1.0F, 1.0F, 1.0F, 1.0F}}, warp_maps_of(kind, extent, 1.0F + (0.25F * static_cast<float>(at)), window));
                }) | std::ranges::to<std::vector>();
                const auto record = record_bytes(Warped_parameters{.samples = samples}, concat_records(sampled));
                return uploaded(harness, std::span{record}.subspan(sizeof(rasm_metal_step_header))).transform([&](id<MTLBuffer> maps) {
                    const Dispatch shape{
                        .entry = "warped",
                        .indirect_resources = kind == Warp_kind::reprojection_polar ? std::vector<id<MTLAllocation>>{window} : std::vector<id<MTLAllocation>>{},
                    };
                    return Workload{
                        .frames = {{kernel(shape, extent, output, {first}, {maps, origin})}, {kernel(shape, extent, output, {second}, {maps, origin})}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * (1U + samples),
                        .complexity = extent.pixels() * samples,
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto st_map_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(texel_of(harness, {-1.0F, -1.0F, 1.0F, 1.0F}), uploaded_value(harness, rasm_metal_grid_origin{}), plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .and_then([&](const auto& held) {
                const auto& [window, origin, output] = held;
                const auto mapped = [&](float phase) {
                    const auto record = record_bytes(St_map_parameters{.width = extent.width, .height = extent.height}, empty_record_bytes(warp_maps_of(Warp_kind::displacement_twirl, extent, phase, window)));
                    return uploaded(harness, std::span{record}.subspan(sizeof(rasm_metal_step_header)));
                };
                return joined(mapped(1.0F), mapped(1.5F)).transform([&](const auto& maps) {
                    const auto& [opening, closing] = maps;
                    return Workload{
                        .frames = {{kernel({.entry = "st_map"}, extent, output, {}, {opening, origin})}, {kernel({.entry = "st_map"}, extent, output, {}, {closing, origin})}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes,
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto fitted_edges_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent edges{.width = std::max(extent.width, extent.height) + 1U, .height = 4U};
    const rasm_metal_projection_parameters lens = default_projection(extent);
    const auto distorted = [&lens](float k1) {
        return Fitted_edges{.lens = {.kind = lens.kind,
                                .upright = lens.upright,
                                .width = lens.width,
                                .height = lens.height,
                                .across = lens.across,
                                .down = lens.down,
                                .center = lens.center,
                                .size = lens.size,
                                .has_distortion = 1U,
                                .distortion = {.k1 = k1, .k2 = lens.distortion.k2, .p1 = lens.distortion.p1, .p2 = lens.distortion.p2, .k3 = lens.distortion.k3, .fold = lens.distortion.fold},
                                .sweep = lens.sweep,
                                .focal_ratio = lens.focal_ratio,
                                .panini = lens.panini,
                                .alpha = lens.alpha}};
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return generator_of(harness, edges, {.entry = "fitted_edges"}, uploaded_value(harness, distorted(-0.08F)), uploaded_value(harness, distorted(-0.14F)));
    });
}

[[gnu::aligned(128)]] auto lens_program_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Field_program coverage = field_program_of(3U);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(image_of(harness, extent, 2U), texel_of(harness, {0.02F, 0.02F, 0.03F, 1.0F})).and_then([&](const auto& held) {
            const auto& [laplacian, shade] = held;
            const auto records = concat_records(std::array{
                empty_record_bytes(),
                record_bytes(Sharpen_parameters{.laplacian = table_handle(laplacian), .rise = {}, .amount = 0.65F, .scale = 1.2F}),
                record_bytes(Pull_illumination_parameters{.color = table_handle(shade), .lens = default_projection(extent), .alpha = 0.35F}),
                record_bytes(Pull_coverage_parameters{.color = table_handle(shade), .program = coverage.layout, .alpha = 0.3F, .band = 12.0F}, coverage.steps),
                empty_record_bytes(),
            });
            return stitched_of(harness, extent, {"unpremultiply", "sharpen", "pull_illumination", "pull_coverage", "premultiply"}, records, {laplacian, shade});
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_optics(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    std::ranges::for_each(convolution_sides, [&](std::uint32_t side) {
        sized(*benchmark::RegisterBenchmark(std::format("imaging/optics/{}/{}x{}", convolution_entry(centered(side, side)), side, side), convolution_case, context, side));
    });
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/convolution_edges_tiled", convolution_edges_case, context), "filters", edge_filter_counts);
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/bloom", bloom_case, context, Commit_mode::unmeasured), "levels", bloom_levels);
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/bloom/pass_timestamps", bloom_case, context, Commit_mode::pass_timestamps),
        "levels",
        std::span{bloom_levels}.first<1U>(),
        std::span{resolutions}.first<2U>());
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/ghosts", ghosts_case, context), "copies", ghost_copy_counts);
    sized(*benchmark::RegisterBenchmark("imaging/optics/spread_veiling", spread_veiling_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/spread_bokeh", spread_bokeh_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/spectral_gain", spectral_gain_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/bokeh", bokeh_case, context), "cap", bokeh_caps, full_hd_only);
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/diffraction", diffraction_case, context), "bands", diffraction_band_counts);
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/flare", flare_case, context), "ghosts", flare_ghost_counts);
    sized(*benchmark::RegisterBenchmark("imaging/optics/rays", rays_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/kuwahara_quadrants", kuwahara_quadrants_case, context), "radius", quadrant_radii);
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/kuwahara_sectors", kuwahara_sectors_case, context), "radius", sector_radii, full_hd_only);
    std::ranges::for_each(stroke_rows, [&](std::span<const Mark> marks) {
        const auto name = marks | std::views::transform([](Mark mark) { return magic_enum::enum_name(mark); }) | std::views::join_with('_') | std::ranges::to<std::string>();
        sized(*benchmark::RegisterBenchmark(std::format("imaging/optics/outlines/{}", name), outlines_case, context, marks));
    });
    sized(*benchmark::RegisterBenchmark("imaging/optics/lines", lines_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/local_tone", local_tone_case, context));
    std::ranges::for_each(magic_enum::enum_values<Warp_kind>(), [&](Warp_kind kind) {
        sized_with_param(*benchmark::RegisterBenchmark(std::format("imaging/optics/warped/{}", magic_enum::enum_name(kind)), warped_case, context, kind), "samples", warp_sample_counts);
    });
    sized(*benchmark::RegisterBenchmark("imaging/optics/st_map", st_map_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/fitted_edges", fitted_edges_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/lens_program", lens_program_case, context));
}

}
