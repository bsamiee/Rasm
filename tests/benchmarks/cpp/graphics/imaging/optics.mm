#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/optics/bloom.h"
#include "graphics/imaging/optics/bokeh.h"
#include "graphics/imaging/optics/convolution.h"
#include "graphics/imaging/optics/diffraction.h"
#include "graphics/imaging/optics/edges.h"
#include "graphics/imaging/optics/flares.h"
#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/imaging/optics/outlines.h"
#include "graphics/imaging/optics/tone.h"
#include "graphics/imaging/optics/vignette.h"
#include "graphics/imaging/optics/warping.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
}

namespace bench::imaging {

namespace {

using test::metal::Commit_mode;
using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Step;
using test::metal::Stitched_graph;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Convolution_path : std::uint8_t { tiled, direct };

enum class Warp_kind : std::uint8_t { planar, turbulence, reprojection };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr MTLSize tile_group{.width = 32U, .height = 8U, .depth = 1U};
constexpr std::size_t convolution_tile_capacity = 16384U / texel_bytes;
constexpr std::uint32_t minimum_side = 8U;
constexpr float sector_uniformity = 2.0F;
constexpr std::int32_t tone_slices = 16;
constexpr std::size_t tone_cell_level = 4U;

constexpr std::array<std::int64_t, 3> convolution_sides{3, 9, 15};
constexpr std::array<std::int64_t, 2> edge_filter_counts{2, 4};
constexpr std::array<std::int64_t, 2> bloom_levels{4, 8};
constexpr std::array<std::int64_t, 1> timing_bloom_levels{8};
constexpr std::array<std::int64_t, 2> ghost_copy_counts{2, 4};
constexpr std::array<std::int64_t, 3> bokeh_caps{4, 16, 48};
constexpr std::array<std::int64_t, 2> diffraction_band_counts{4, 12};
constexpr std::array<std::int64_t, 2> flare_ghost_counts{4, 12};
constexpr std::array<std::int64_t, 2> quadrant_radii{4, 16};
constexpr std::array<std::int64_t, 3> sector_radii{4, 8, 12};
constexpr std::array<std::int64_t, 2> warp_sample_counts{1, 4};

constexpr metal_iris_parameters default_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.5F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};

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
    -3.0F / 32.0F
};

// --- [MODELS] --------------------------------------------------------------------------

struct Flood {
    std::vector<Step> passes;
    id<MTLTexture> labels;
};

struct Convolution_row {
    std::string_view name;
    Convolution_path path;
};

struct Warp_row {
    std::string_view name;
    Warp_kind kind;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto identity_mat4() noexcept -> metal_packed_float4x4 { return {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}}; }

constexpr auto default_camera(Extent extent) noexcept -> metal_camera_parameters { return {.view_to_world = identity_mat4(), .lens = default_projection(extent)}; }

constexpr auto centered(std::uint32_t width, std::uint32_t height) noexcept -> Convolution {
    return Convolution{
        .width = width,
        .height = height,
        .origin_x = -static_cast<std::int32_t>(width / 2U),
        .origin_y = -static_cast<std::int32_t>(height / 2U),
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp
    };
}

constexpr auto fits_tile(Convolution window) noexcept -> bool { return (tile_group.width + window.width - 1U) * (tile_group.height + window.height - 1U) <= convolution_tile_capacity; }

auto convolution_entry(Convolution window) -> std::string_view { return fits_tile(window) ? "convolution_tiled" : "convolution"; }

auto gaussian_of(std::uint32_t reach, float sigma) -> std::vector<float> {
    const auto weights = std::views::iota(-static_cast<std::int32_t>(reach), static_cast<std::int32_t>(reach) + 1)
                         | std::views::transform([sigma](std::int32_t tap) { return std::exp(-0.5F * std::pow(static_cast<float>(tap) / sigma, 2.0F)); })
                         | std::ranges::to<std::vector>();
    const float total = std::ranges::fold_left(weights, 0.0F, std::plus{});
    return weights | std::views::transform([total](float weight) { return weight / total; }) | std::ranges::to<std::vector>();
}

auto swept(std::string_view entry, Convolution window, std::array<id<MTLBuffer>, 3> buffers, Extent extent, id<MTLTexture> into, id<MTLTexture> source) -> Dispatch {
    return kernel({.entry = std::string{entry}, .threadgroup = fits_tile(window) ? std::optional{tile_group} : std::nullopt}, extent, into, {source}, {buffers[0], buffers[1], buffers[2]});
}

auto chained(std::initializer_list<std::vector<Step>> parts) -> std::vector<Step> { return parts | std::views::join | std::ranges::to<std::vector>(); }

auto flood_steps(Extent extent) -> std::vector<Jump_flood> {
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(extent.width, extent.height) - 1U));
    return std::views::indices(levels + 1U)
           | std::views::transform([levels](std::uint32_t at) { return Jump_flood{.step = at < levels ? static_cast<std::int32_t>(1U << (levels - 1U - at)) : 1}; })
           | std::ranges::to<std::vector>();
}

auto flood_buffers_of(const Compute_harness& harness, Extent extent) -> std::expected<std::vector<id<MTLBuffer>>, Compute_error> {
    return test::metal::collected(flood_steps(extent) | std::views::transform([&harness](Jump_flood step) { return harness.upload(std::views::single(step)); }));
}

auto flooded(std::span<const id<MTLBuffer>> steps, std::array<id<MTLTexture>, 2> labels, Extent extent) -> Flood {
    return Flood{
        .passes = std::views::indices(steps.size()) | std::views::transform([&](std::size_t at) -> Step {
            return kernel({.entry = "jump_flood"}, extent, labels[(at + 1U) % 2U], {labels[at % 2U]}, {steps[at]});
        }) | std::ranges::to<std::vector>(),
        .labels = labels[steps.size() % 2U]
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
        .camera = default_camera(extent), .target = {target_x, 0.4F, -5.0F, 1.0F}, .position = {static_cast<float>(extent.width) * 0.45F, static_cast<float>(extent.height) * 0.42F}, .projected = 1U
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
            {.hotspot = {.first = 0U, .count = 8U, .offset = 0.0F},
                .starburst = {.first = 8U, .count = 8U, .offset = 0.0F},
                .bar = {.first = 16U, .count = 8U, .offset = 0.0F},
                .ring = {.first = 24U, .count = 8U, .offset = 0.0F},
                .ghosts = {.first = 32U, .count = 16U, .offset = 0.0F}},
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
        .bar_fall = 2.0F,
        .ghost_spacing = 1.0F
    };
}

auto map_of(Coordinate_map_code kind) noexcept -> Map_parameters {
    return Map_parameters{.kind = kind, .sampling = metal_sampling_code_linear, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .reach = 3};
}

auto warp_maps_of(Warp_kind kind, Extent extent, float phase, id<MTLTexture> _Nonnull window) -> std::vector<std::byte> {
    switch (kind) {
    case Warp_kind::planar:
        return record_bytes(Planar_map_parameters{
            .map = map_of(coordinate_map_code_planar),
            .homography = {.rows = {{0.98F, -0.02F, 0.0F, 0.0F}, {0.02F, 0.98F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {4.0F * phase, 3.0F * phase, 0.0F, 1.0F}}}
        });
    case Warp_kind::turbulence:
        return record_bytes(Displacement_map_parameters{.map = map_of(coordinate_map_code_displacement), .center = {0.5F, 0.5F}, .field = displacement_code_turbulence},
            record_bytes(Turbulence_parameters{.source = default_noise(), .amount = {0.05F * phase, 0.05F * phase}, .seed = default_seed(0U)}));
    case Warp_kind::reprojection:
        return concat_records(std::array{
            record_bytes(Reprojection_map_parameters{
                .map = map_of(coordinate_map_code_reprojection),
                .output = default_projection(extent, metal_projection_code_stereographic),
                .input = default_projection(extent, metal_projection_code_rectilinear),
                .turn = {0.0F, 0.0F, 0.0F, 1.0F},
                .output_window = table_handle(window),
                .input_window = table_handle(window)
            }),
            record_bytes(Polar_map_parameters{.map = map_of(coordinate_map_code_polar), .inverse = 1U, .center = {0.5F, 0.5F}, .feather = 0.0F})
        });
    }
    std::unreachable();
}

[[gnu::aligned(128)]] auto convolution_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Convolution_path path) -> void {
    const Extent extent = extent_of(state);
    const auto side = static_cast<std::uint32_t>(state.range(2));
    const Convolution window = centered(side, side);
    const std::uint32_t reach = side / 2U;
    const auto row = gaussian_of(reach, std::max(0.5F, static_cast<float>(reach) / 3.0F));
    const auto weights =
        std::views::indices(row.size() * row.size()) | std::views::transform([&row](std::size_t at) { return row[at / row.size()] * row[at % row.size()]; }) | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> settings, id<MTLBuffer> origin, id<MTLBuffer> taps, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        path == Convolution_path::tiled ? swept("convolution_tiled", window, {settings, origin, taps}, extent, output, source)
                                                        : kernel({.entry = "convolution"}, extent, output, {source}, {settings, origin, taps})
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes * 2U, .complexity = extent.pixels() * side * side
                };
            },
            harness.upload(std::views::single(window)),
            harness.upload(std::views::single(metal_grid_origin{})),
            harness.upload(weights),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto convolution_edges_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto filters = static_cast<std::uint32_t>(state.range(2));
    const Convolution_edges record{.window = centered(3U, 3U), .response = {.strongest = 0U, .gain = 1.0F}, .count = filters};
    const auto weights = std::views::indices(filters * 9U) | std::views::transform([](std::size_t at) { return scharr_gradients[at % scharr_gradients.size()]; }) | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> settings, id<MTLBuffer> origin, id<MTLBuffer> taps, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> { return {swept("convolution_edges_tiled", record.window, {settings, origin, taps}, extent, output, source)}; };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes * 2U, .complexity = extent.pixels() * filters
                };
            },
            harness.upload(std::views::single(record)),
            harness.upload(std::views::single(metal_grid_origin{})),
            harness.upload(weights),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto bloom_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Commit_mode mode) -> void {
    const Extent extent = extent_of(state);
    const auto levels = static_cast<std::size_t>(state.range(2));
    const auto extents = std::views::indices(levels) | std::views::transform([extent](std::size_t level) { return reduced(extent, level + 1U); }) | std::ranges::to<std::vector>();
    const auto size = [&](std::size_t at) { return at == 0U ? extent : extents[at - 1U]; };
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto planes = [&](std::span<const Extent> sizes) {
            return test::metal::collected(sizes | std::views::transform([&harness](Extent level) { return plane_of(harness, level, MTLPixelFormatRGBA16Float); }));
        };
        const auto merges = test::metal::collected(std::views::indices(levels) | std::views::transform([&](std::size_t at) {
            const float decay = std::exp2(-0.25F);
            const float halo = decay * (1.0F - std::pow(decay, static_cast<float>(levels - at))) / (1.0F - decay);
            return harness.upload(std::views::single(Bloom_merge{.weight = halo / (1.0F + halo), .tint = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}));
        }));
        return lift(
            [&](id<MTLBuffer> weighted,
                id<MTLBuffer> plain,
                const std::vector<id<MTLBuffer>>& merged,
                const std::vector<id<MTLTexture>>& pyramid,
                const std::vector<id<MTLTexture>>& blends,
                id<MTLTexture> target,
                id<MTLTexture> first,
                id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) {
                    const auto finer = [&](std::size_t at) { return at == 0U ? source : pyramid[at - 1U]; };
                    const auto blended = [&](std::size_t at) { return at == 0U ? target : at == levels ? pyramid[levels - 1U] : blends[at - 1U]; };
                    return std::views::indices(2U * levels) | std::views::transform([&](std::size_t pass) -> Step {
                        const std::size_t at = pass < levels ? pass : (2U * levels) - 1U - pass;
                        return pass < levels ? kernel({.entry = "bloom_downsample", .pass_label = "bloom_downsample"}, extents[at], pyramid[at], {finer(at)}, {at == 0U ? weighted : plain})
                                             : kernel({.entry = "bloom_merge", .pass_label = "bloom_merge"}, size(at), blended(at), {finer(at), blended(at + 1U)}, {merged[at]});
                    }) | std::ranges::to<std::vector>();
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = target,
                    .pixels = extent.pixels(),
                    .bytes = std::ranges::fold_left(std::views::indices(levels) | std::views::transform([&](std::size_t at) {
                        return (size(at).pixels() * (at == 0U ? texel_bytes : half_texel_bytes) * 3U) + (extents[at].pixels() * half_texel_bytes * 2U);
                    }),
                        0UZ,
                        std::plus{}),
                    .complexity = extent.pixels(),
                    .mode = mode
                };
            },
            harness.upload(std::views::single(Bloom_downsample{.weighted = 1U})),
            harness.upload(std::views::single(Bloom_downsample{.weighted = 0U})),
            merges,
            planes(extents),
            planes(std::span{extents}.first(levels - 1U)),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto ghosts_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto copies = static_cast<std::int32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> settings, id<MTLTexture> target, id<MTLTexture> first, id<MTLTexture> second, id<MTLTexture> wide) {
                const auto frame = [&](id<MTLTexture> narrow) -> std::vector<Step> { return {kernel({.entry = "ghost_copies"}, extent, target, {narrow, wide}, {settings})}; };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = target,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 3U,
                    .complexity = extent.pixels() * static_cast<std::size_t>(copies)
                };
            },
            harness.upload(std::views::single(Ghost_copies{.count = copies, .first = -1.0F, .last = 0.5F, .modulation = 0.35F, .shift = 0.01F})),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 2U));
    });
}

[[gnu::aligned(128)]] auto bokeh_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto cap = static_cast<float>(state.range(2));
    const auto shift = static_cast<std::size_t>(std::countr_zero(minimum_side));
    const auto levels = (static_cast<std::size_t>(std::bit_width(std::max(extent.width, extent.height) - 1U)) + shift - 1U) / shift;
    const auto minima = std::views::indices(levels) | std::views::transform([&](std::size_t at) { return reduced(extent, shift * (at + 1U)); }) | std::ranges::to<std::vector>();
    const Bokeh_depth_parameters depth_parameters{.radius_scale = uniform_varying(cap), .focus_distance = 3.0F, .focus_distance_residual = 0.0F, .cap = cap, .pad = 0U};
    const metal_bokeh_gather_parameters gather_parameters{
        .iris = default_iris,
        .fringe = 0.0F,
        .cap = cap,
        .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
        .cat_eye = 0.0F,
        .swirl = 0.0F,
        .highlights = 0.0F,
        .border = metal_wrap_mode_code_clamp,
        .depth = {}
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> program,
                id<MTLBuffer> origin,
                id<MTLBuffer> quads,
                id<MTLBuffer> gather,
                id<MTLTexture> radii,
                const std::vector<id<MTLTexture>>& nearest,
                id<MTLTexture> output,
                id<MTLTexture> first,
                id<MTLTexture> second,
                id<MTLTexture> first_depth,
                id<MTLTexture> second_depth) {
                const auto frame = [&](id<MTLTexture> source, id<MTLTexture> depth) {
                    return chained(
                        {{kernel({.entry = "color_program", .stitched = Stitched_graph{.function_name = "color_run", .steps = {"bokeh_depth"}}}, extent, radii, {depth}, {program, origin})},
                            std::views::indices(levels) | std::views::transform([&](std::size_t at) -> Step {
                                return kernel({.entry = "image_minimum"}, minima[at], nearest[at], {at == 0U ? radii : nearest[at - 1U]}, {quads});
                            }) | std::ranges::to<std::vector>(),
                            {kernel({.entry = "bokeh_gather"}, extent, output, {source, radii, nearest.back()}, {gather, origin})}});
                };
                return Gpu_workload{
                    .frames = {frame(first, first_depth), frame(second, second_depth)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * ((texel_bytes * 3U) + (sizeof(float) * 2U)),
                    .complexity = extent.pixels() * static_cast<std::size_t>(std::pow((2.0F * cap) + 1.0F, 2.0F))
                };
            },
            harness.upload(record_bytes(depth_parameters)),
            harness.upload(std::views::single(metal_grid_origin{})),
            harness.upload(std::views::single(minimum_side / 2U)),
            harness.upload(std::views::single(gather_parameters)),
            plane_of(harness, extent, MTLPixelFormatR32Float),
            test::metal::collected(minima | std::views::transform([&harness](Extent level) { return plane_of(harness, level, MTLPixelFormatR32Float); })),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth));
    });
}

[[gnu::aligned(128)]] auto diffraction_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto bands = static_cast<std::uint32_t>(state.range(2));
    const Extent spectrum{.width = 33U, .height = 64U};
    const Extent sections{.width = bands, .height = std::min(extent.height, 64U)};
    const Extent normalization{.width = bands, .height = 1U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLTexture> matching, id<MTLBuffer> origin, id<MTLTexture> lines, id<MTLTexture> totals, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
                const Diffraction_lines record{
                    .block = {.width = static_cast<std::int32_t>(extent.width), .height = static_cast<std::int32_t>(extent.height), .left = 0, .top = 0}, .matching = table_handle(matching)
                };
                return harness.upload(std::views::single(record)).transform([&](id<MTLBuffer> settings) {
                    const auto frame = [&](id<MTLTexture> power) -> std::vector<Step> {
                        return {
                            kernel({.entry = "diffraction_lines", .indirect_resources = {matching}}, sections, lines, {power}, {settings, origin}),
                            kernel({.entry = "image_sum_columns"}, normalization, totals, {lines}),
                            kernel({.entry = "diffraction", .indirect_resources = {matching}}, extent, output, {power, totals}, {settings, origin})
                        };
                    };
                    return Gpu_workload{
                        .frames = {frame(first), frame(second)}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes, .complexity = extent.pixels() * bands
                    };
                });
            },
            matching_table_of(harness, bands),
            harness.upload(std::views::single(metal_grid_origin{})),
            plane_of(harness, sections, MTLPixelFormatR32Float),
            plane_of(harness, normalization, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            r32_plane_of(harness, spectrum, 0U, 2.0F),
            r32_plane_of(harness, spectrum, 1U, 2.0F));
    });
}

[[gnu::aligned(128)]] auto flare_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto ghosts = static_cast<std::int32_t>(state.range(2));
    const Extent occlusion{.width = 25U, .height = 25U};
    const std::array anchors{anchor_of(extent, 1.2F), anchor_of(extent, -1.1F)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> first_occlusion,
                id<MTLBuffer> second_occlusion,
                id<MTLBuffer> first_layer,
                id<MTLBuffer> second_layer,
                id<MTLBuffer> origin,
                id<MTLTexture> table,
                id<MTLTexture> visibility,
                id<MTLTexture> output,
                id<MTLTexture> first_depth,
                id<MTLTexture> second_depth) {
                const auto frame = [&](id<MTLBuffer> occluded, id<MTLBuffer> layer, id<MTLTexture> depth) -> std::vector<Step> {
                    return {kernel({.entry = "flare_occlusion"}, occlusion, visibility, {depth}, {occluded}), kernel({.entry = "flare_layer"}, extent, output, {table, visibility}, {layer, origin})};
                };
                return Gpu_workload{
                    .frames = {frame(first_occlusion, first_layer, first_depth), frame(second_occlusion, second_layer, second_depth)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels() * static_cast<std::size_t>(ghosts)
                };
            },
            harness.upload(std::views::single(Flare_occlusion{.anchor = anchors[0], .radius = 12.0F})),
            harness.upload(std::views::single(Flare_occlusion{.anchor = anchors[1], .radius = 12.0F})),
            harness.upload(std::views::single(flare_layer_of(anchors[0], 1.2F, ghosts))),
            harness.upload(std::views::single(flare_layer_of(anchors[1], 1.5F, ghosts))),
            harness.upload(std::views::single(metal_grid_origin{})),
            ramp_of(harness, 48U, 0U),
            plane_of(harness, occlusion, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth));
    });
}

[[gnu::aligned(128)]] auto rays_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Anchor_parameters anchor = anchor_of(extent, 1.2F);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> occlusion,
                id<MTLBuffer> march,
                id<MTLBuffer> origin,
                id<MTLTexture> tint,
                id<MTLTexture> occluded,
                id<MTLTexture> output,
                id<MTLTexture> first,
                id<MTLTexture> second,
                id<MTLTexture> depth) {
                const auto frame = [&](id<MTLTexture> light) -> std::vector<Step> {
                    return {kernel({.entry = "ray_occlusion"}, extent, occluded, {light, depth}, {occlusion}), kernel({.entry = "ray_march"}, extent, output, {occluded, tint}, {march, origin})};
                };
                return Gpu_workload{.frames = {frame(first), frame(second)}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes * 5U, .complexity = extent.pixels()};
            },
            harness.upload(std::views::single(Ray_occlusion{.anchor = anchor})),
            harness.upload(std::views::single(Ray_march{.anchor = anchor, .seed = default_seed(0U), .reach = 0.65F, .jitter = 0.5F, .gain = 1.1F, .falloff = 1.0F, .samples = 32U})),
            harness.upload(std::views::single(metal_grid_origin{})),
            texel_of(harness, {1.0F, 0.92F, 0.78F, 1.0F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 0U, Content::depth));
    });
}

[[gnu::aligned(128)]] auto kuwahara_quadrants_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto radius = static_cast<std::uint32_t>(state.range(2));
    const auto reach = static_cast<std::int32_t>(radius);
    const Extent wide{.width = extent.width + radius, .height = extent.height};
    const Extent grown{.width = extent.width + radius, .height = extent.height + radius};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> rows,
                id<MTLBuffer> columns,
                id<MTLBuffer> choice,
                id<MTLBuffer> origin,
                id<MTLTexture> row_means,
                id<MTLTexture> row_squares,
                id<MTLTexture> means,
                id<MTLTexture> squares,
                id<MTLTexture> output,
                id<MTLTexture> first,
                id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        kernel({.entry = "box_moments"}, wide, row_means, {row_squares, source, source}, {rows, origin}),
                        kernel({.entry = "box_moments"}, grown, means, {squares, row_means, row_squares}, {columns, origin}),
                        kernel({.entry = "kuwahara_quadrants"}, extent, output, {means, squares, source}, {choice})
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = (extent.pixels() * texel_bytes * 2U) + (wide.pixels() * texel_bytes * 4U) + (grown.pixels() * texel_bytes * 4U),
                    .complexity = extent.pixels() * radius
                };
            },
            harness.upload(std::views::single(Box_moments_parameters{.reach = reach, .across = 1, .down = 0, .square_values = 1U})),
            harness.upload(std::views::single(Box_moments_parameters{.reach = reach, .across = 0, .down = 1, .square_values = 0U})),
            harness.upload(std::views::single(Kuwahara_quadrants_parameters{.reach = reach, .finish = {}})),
            harness.upload(std::views::single(metal_grid_origin{})),
            plane_of(harness, wide, MTLPixelFormatRGBA32Float),
            plane_of(harness, wide, MTLPixelFormatRGBA32Float),
            plane_of(harness, grown, MTLPixelFormatRGBA32Float),
            plane_of(harness, grown, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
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
        return lift(
            [&](id<MTLBuffer> gradient_window,
                id<MTLBuffer> across_window,
                id<MTLBuffer> down_window,
                id<MTLBuffer> origin,
                id<MTLBuffer> gradients,
                id<MTLBuffer> blur,
                id<MTLBuffer> settings,
                id<MTLBuffer> brush,
                id<MTLTexture> tensor,
                id<MTLTexture> row,
                id<MTLTexture> smooth,
                id<MTLTexture> paint,
                id<MTLTexture> output,
                id<MTLTexture> first,
                id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        swept("convolution_tensor_tiled", scharr, {gradient_window, origin, gradients}, extent, tensor, source),
                        swept(convolution_entry(across), across, {across_window, origin, blur}, extent, row, tensor),
                        swept(convolution_entry(down), down, {down_window, origin, blur}, extent, smooth, row),
                        kernel({.entry = "kuwahara_sectors"}, extent, paint, {source, smooth}, {settings, origin}),
                        kernel({.entry = "brush_resolve"}, extent, output, {source, paint, smooth}, {brush, origin})
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 12U,
                    .complexity = extent.pixels() * static_cast<std::size_t>(std::pow((2.0F * radius) + 1.0F, 2.0F))
                };
            },
            harness.upload(std::views::single(scharr)),
            harness.upload(std::views::single(across)),
            harness.upload(std::views::single(down)),
            harness.upload(std::views::single(metal_grid_origin{})),
            harness.upload(scharr_gradients),
            harness.upload(gaussian_of(reach, sector_uniformity)),
            harness.upload(std::views::single(Kuwahara_sectors_parameters{.radius = uniform_varying(radius), .sharpness = 8.0F, .eccentricity = 1.0F, .finish = {}})),
            harness.upload(std::views::single(Brush_resolve_parameters{.finish = {}, .impasto = 1.0F, .length = 2.0F * radius, .bristle = std::max(1.0F, radius / 4.0F)})),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto outlines_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto flood_count = flood_steps(extent).size();
    const Outlines_parameters outline_settings{
        .pixels = uniform_varying(2.0F),
        .alignment = 0.0F,
        .first = 1U,
        .has_taper = 0U,
        .near = 1.0F,
        .has_world = 0U,
        .meters = 0.05F,
        .camera = default_camera(extent),
        .wobble = 0.0F,
        .breaks = 0.0F,
        .spacing = 0.0F,
        .seed = 0
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> identity_settings,
                id<MTLBuffer> crease_settings,
                id<MTLBuffer> silhouette_settings,
                const std::vector<id<MTLBuffer>>& steps,
                id<MTLBuffer> claimed,
                id<MTLBuffer> paint,
                id<MTLBuffer> origin,
                id<MTLTexture> light,
                id<MTLTexture> even_marks,
                id<MTLTexture> odd_marks,
                id<MTLTexture> claim,
                id<MTLTexture> even_labels,
                id<MTLTexture> odd_labels,
                id<MTLTexture> output,
                id<MTLTexture> first_depth,
                id<MTLTexture> second_depth,
                id<MTLTexture> first_normals,
                id<MTLTexture> second_normals,
                id<MTLTexture> first_ids,
                id<MTLTexture> second_ids) {
                const Flood flood = flooded(steps, {even_labels, odd_labels}, extent);
                const auto frame = [&](id<MTLTexture> depth, id<MTLTexture> normals, id<MTLTexture> ids) {
                    return chained(
                        {{kernel({.entry = "outlines_identity"}, extent, even_marks, {ids, depth, depth}, {identity_settings}),
                             kernel({.entry = "outlines_crease"}, extent, odd_marks, {normals, depth, even_marks}, {crease_settings}),
                             kernel({.entry = "outlines_silhouette"}, extent, even_marks, {depth, depth, odd_marks}, {silhouette_settings, origin}),
                             kernel({.entry = "outline_claim"}, extent, claim, {even_marks, even_marks}, {claimed}),
                             kernel({.entry = "outline_seeds"}, extent, even_labels, {claim})},
                            flood.passes,
                            {kernel({.entry = "outlines"}, extent, output, {flood.labels, claim, light, light, light}, {paint})}});
                };
                return Gpu_workload{
                    .frames = {frame(first_depth, first_normals, first_ids), frame(second_depth, second_normals, second_ids)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * ((2U * flood_count) + 19U),
                    .complexity = extent.pixels() * (3U + flood_count)
                };
            },
            harness.upload(std::views::single(Outlines_identity_parameters{.first = 1U})),
            harness.upload(std::views::single(Outlines_crease_parameters{.first = 0U, .cosine = 0.85F})),
            harness.upload(std::views::single(Outlines_silhouette_parameters{.first = 0U, .step_squared = 0.02F, .orthographic = 0U})),
            flood_buffers_of(harness, extent),
            harness.upload(std::views::single(Outline_claim{.first = 1U})),
            harness.upload(std::views::single(outline_settings)),
            harness.upload(std::views::single(metal_grid_origin{})),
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
            image_of(harness, extent, 1U, Content::identities));
    });
}

[[gnu::aligned(128)]] auto local_tone_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent coarse = reduced(extent, tone_cell_level);
    const auto layers = static_cast<std::size_t>(tone_slices / 2);
    const auto slabs = std::vector(coarse.pixels() * layers, std::array{0.25F, 1.0F, 0.35F, 1.0F});
    constexpr std::array<std::array<float, 4>, 2> stop_range{std::array{-8.0F, 0.0F, 0.0F, 0.0F}, std::array{4.0F, 0.0F, 0.0F, 0.0F}};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> stops,
                id<MTLBuffer> grade,
                id<MTLTexture> slab_array,
                id<MTLTexture> cells,
                id<MTLTexture> range,
                id<MTLTexture> samples,
                id<MTLTexture> output,
                id<MTLTexture> first_levels,
                id<MTLTexture> second_levels,
                id<MTLTexture> first,
                id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source, id<MTLTexture> levels) -> std::vector<Step> {
                    return {
                        kernel({.entry = "tone_stops"}, extent, samples, {source, levels, range}, {stops}),
                        kernel({.entry = "local_tone"}, extent, output, {source, samples, slab_array, cells}, {grade})
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first, first_levels), frame(second, second_levels)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * ((texel_bytes * 5U) + sizeof(float)),
                    .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(Tone_stops{.density = 1.0F, .slices = tone_slices})),
            harness.upload(std::views::single(Local_tone_parameters{
                .highlights = 0.85F, .shadows = 1.15F, .detail = 1.1F, .scale = std::ldexp(1.0F, -static_cast<int>(tone_cell_level)), .pivot = std::log2(0.18F), .base_mix = 0.6F
            })),
            harness.texture(coarse.size(), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{slabs}), {.slices = layers}),
            image_of(harness, coarse, 0U),
            texels_of(harness, MTLSizeMake(stop_range.size(), 1U, 1U), stop_range),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            r32_plane_of(harness, extent, 0U, -8.0F),
            r32_plane_of(harness, extent, 1U, -8.0F),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto warped_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Warp_kind kind) -> void {
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLTexture> window, id<MTLBuffer> origin, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
                const auto sampled = std::views::indices(samples) | std::views::transform([&](std::uint32_t at) {
                    return record_bytes(Warp_sample_parameters{.gains = {1.0F, 1.0F, 1.0F, 1.0F}}, warp_maps_of(kind, extent, 1.0F + (0.25F * static_cast<float>(at)), window));
                }) | std::ranges::to<std::vector>();
                const auto record = record_bytes(Warped_parameters{.share = uniform_varying(1.0F), .samples = samples, .reserved = 0U}, concat_records(sampled));
                return harness.upload(std::span{record}.subspan(sizeof(metal_step_header))).transform([&](id<MTLBuffer> maps) {
                    const Dispatch shape{.entry = "warped", .indirect_resources = kind == Warp_kind::reprojection ? std::vector<id<MTLAllocation>>{window} : std::vector<id<MTLAllocation>>{}};
                    return Gpu_workload{
                        .frames = {{kernel(shape, extent, output, {first}, {maps, origin})}, {kernel(shape, extent, output, {second}, {maps, origin})}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * (1U + samples),
                        .complexity = extent.pixels() * samples
                    };
                });
            },
            texel_of(harness, {-1.0F, -1.0F, 1.0F, 1.0F}),
            harness.upload(std::views::single(metal_grid_origin{})),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto lens_program_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Field_program coverage = field_program_of(3U);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLTexture> shade) {
                return stitched_of(harness,
                    extent,
                    std::array{
                        step("unpremultiply"),
                        step("pull_illumination",
                            Pull_illumination_parameters{.color = table_handle(shade), .lens = default_projection(extent), .alpha = 0.35F, .reach = 1.0F, .highlights = 0.0F, .reserved = 0U},
                            {shade}),
                        Program_step{
                            .function = "pull_coverage",
                            .record = record_bytes(
                                Pull_coverage_parameters{.color = table_handle(shade), .program = coverage.layout, .alpha = 0.3F, .band = 12.0F, .highlights = 0.0F, .reserved = 0U}, coverage.steps),
                            .reads = {shade}
                        },
                        step("premultiply")
                    });
            },
            texel_of(harness, {0.02F, 0.02F, 0.03F, 1.0F}));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_optics(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array convolution_rows{
        Convolution_row{.name = "imaging/optics/convolution/tiled", .path = Convolution_path::tiled}, Convolution_row{.name = "imaging/optics/convolution/direct", .path = Convolution_path::direct}
    };
    constexpr std::array warp_rows{
        Warp_row{.name = "imaging/optics/warped/planar", .kind = Warp_kind::planar},
        Warp_row{.name = "imaging/optics/warped/turbulence", .kind = Warp_kind::turbulence},
        Warp_row{.name = "imaging/optics/warped/reprojection", .kind = Warp_kind::reprojection}
    };
    std::ranges::for_each(convolution_rows, [&](const Convolution_row& row) {
        sized(*benchmark::RegisterBenchmark(std::string{row.name}, convolution_case, context, row.path), resolutions, Parameter{.name = "side", .values = convolution_sides});
    });
    sized(*benchmark::RegisterBenchmark("imaging/optics/convolution_edges", convolution_edges_case, context), resolutions, Parameter{.name = "filters", .values = edge_filter_counts});
    sized(*benchmark::RegisterBenchmark("imaging/optics/bloom", bloom_case, context, Commit_mode::unmeasured), resolutions, Parameter{.name = "levels", .values = bloom_levels});
    sized(
        *benchmark::RegisterBenchmark("imaging/optics/bloom/pass_timing", bloom_case, context, Commit_mode::pass_timestamps), full_hd_only, Parameter{.name = "levels", .values = timing_bloom_levels});
    sized(*benchmark::RegisterBenchmark("imaging/optics/ghosts", ghosts_case, context), resolutions, Parameter{.name = "copies", .values = ghost_copy_counts});
    sized(*benchmark::RegisterBenchmark("imaging/optics/bokeh", bokeh_case, context), full_hd_only, Parameter{.name = "cap", .values = bokeh_caps});
    sized(*benchmark::RegisterBenchmark("imaging/optics/diffraction", diffraction_case, context), resolutions, Parameter{.name = "bands", .values = diffraction_band_counts});
    sized(*benchmark::RegisterBenchmark("imaging/optics/flare", flare_case, context), resolutions, Parameter{.name = "ghosts", .values = flare_ghost_counts});
    sized(*benchmark::RegisterBenchmark("imaging/optics/rays", rays_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/optics/kuwahara/quadrants", kuwahara_quadrants_case, context), resolutions, Parameter{.name = "radius", .values = quadrant_radii});
    sized(*benchmark::RegisterBenchmark("imaging/optics/kuwahara/sectors", kuwahara_sectors_case, context), full_hd_only, Parameter{.name = "radius", .values = sector_radii});
    sized(*benchmark::RegisterBenchmark("imaging/optics/outlines", outlines_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/optics/local_tone", local_tone_case, context), resolutions);
    std::ranges::for_each(warp_rows, [&](const Warp_row& row) {
        sized(*benchmark::RegisterBenchmark(std::string{row.name}, warped_case, context, row.kind), resolutions, Parameter{.name = "samples", .values = warp_sample_counts});
    });
    sized(*benchmark::RegisterBenchmark("imaging/optics/lens_program", lens_program_case, context), resolutions);
}

}
