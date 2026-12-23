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
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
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
#include "graphics/shading/color.h"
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

// --- [VALUES] --------------------------------------------------------------------------

constexpr MTLSize tile_group{.width = 32U, .height = 8U, .depth = 1U};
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

// --- [TYPES] ---------------------------------------------------------------------------

enum class Convolution_path : std::uint8_t { tiled, direct };

enum class Warp_kind : std::uint8_t { planar, turbulence, reprojection };

// --- [FIXTURES] ------------------------------------------------------------------------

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

auto gaussian_of(std::uint32_t reach, float sigma) -> std::vector<float> {
    const auto weights = std::views::iota(-static_cast<std::int32_t>(reach), static_cast<std::int32_t>(reach) + 1)
                         | std::views::transform([sigma](std::int32_t tap) { return std::exp(-0.5F * std::pow(static_cast<float>(tap) / sigma, 2.0F)); })
                         | std::ranges::to<std::vector>();
    const float total = std::ranges::fold_left(weights, 0.0F, std::plus{});
    return weights | std::views::transform([total](float weight) { return weight / total; }) | std::ranges::to<std::vector>();
}

auto flood_steps(Extent extent) -> std::vector<Jump_flood> {
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(extent.width, extent.height) - 1U));
    const auto jumps =
        std::views::indices(levels) | std::views::reverse | std::views::transform([](std::uint32_t exponent) static { return Jump_flood{.step = static_cast<std::int32_t>(1U << exponent)}; });
    return std::views::concat(jumps, std::views::single(Jump_flood{.step = 1})) | std::ranges::to<std::vector>();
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

auto warp_maps_of(Warp_kind kind, Extent extent, float phase) -> std::vector<std::byte> {
    switch (kind) {
    case Warp_kind::planar:
        return record_bytes(Planar_map_parameters{
            .map = map_of(coordinate_map_code_planar),
            .homography = {.rows = {{0.98F, -0.02F, 0.0F, 0.0F}, {0.02F, 0.98F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {4.0F * phase, 3.0F * phase, 0.0F, 1.0F}}}
        });
    case Warp_kind::turbulence:
        return record_bytes(Displacement_map_parameters{.map = map_of(coordinate_map_code_displacement), .center = {0.5F, 0.5F}, .field = displacement_code_turbulence},
            record_bytes(Turbulence_parameters{.source = default_noise(), .amount = {0.05F * phase, 0.05F * phase}, .seed = default_seed(0U)}));
    case Warp_kind::reprojection: {
        const float half_angle = (phase - 1.0F) * std::numbers::pi_v<float> / 36.0F;
        return concat_records(std::array{
            record_bytes(Reprojection_map_parameters{
                .map = map_of(coordinate_map_code_reprojection),
                .output = default_projection(extent, metal_projection_code_stereographic),
                .input = default_projection(extent, metal_projection_code_rectilinear),
                .turn = {0.0F, std::sin(half_angle), 0.0F, std::cos(half_angle)},
                .output_window = {},
                .input_window = {}
            }),
            record_bytes(Polar_map_parameters{.map = map_of(coordinate_map_code_polar), .inverse = 1U, .center = {0.5F, 0.5F}, .feather = 0.0F})
        });
    }
    }
    std::unreachable();
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto convolution_workload(const Compute_harness& harness, const benchmark::State& state, Convolution_path path) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto side = static_cast<std::uint32_t>(state.range(2));
    const Convolution window = centered(side, side);
    const std::uint32_t reach = side / 2U;
    const auto row = gaussian_of(reach, std::max(0.5F, static_cast<float>(reach) / 3.0F));
    const auto weights =
        std::views::indices(row.size() * row.size()) | std::views::transform([&row](std::size_t at) { return row[at / row.size()] * row[at % row.size()]; }) | std::ranges::to<std::vector>();
    const bool tiled = path == Convolution_path::tiled;
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> origin, id<MTLBuffer> taps) {
            return filter_of(harness,
                extent,
                {.entry = tiled ? "convolution_tiled" : "convolution",
                    .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = taps}},
                    .threadgroup = tiled ? std::optional{tile_group} : std::nullopt},
                {.iterations = weights.size()});
        },
        harness.upload(std::views::single(window)),
        harness.upload(std::views::single(metal_grid_origin{})),
        harness.upload(weights));
}

auto convolution_edges_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto filters = static_cast<std::uint32_t>(state.range(2));
    const Convolution_edges record{.window = centered(3U, 3U), .response = {.strongest = 0U, .gain = 1.0F}, .count = filters};
    const auto weights = std::views::indices(filters * 9U) | std::views::transform([](std::size_t at) { return scharr_gradients[at % scharr_gradients.size()]; }) | std::ranges::to<std::vector>();
    return lift(
        [&](id<MTLBuffer> settings, id<MTLBuffer> origin, id<MTLBuffer> taps) {
            return filter_of(harness,
                extent,
                {.entry = "convolution_edges_tiled", .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = taps}}, .threadgroup = tile_group},
                {.iterations = filters});
        },
        harness.upload(std::views::single(record)),
        harness.upload(std::views::single(metal_grid_origin{})),
        harness.upload(weights));
}

auto bloom_workload(const Compute_harness& harness, const benchmark::State& state, Commit_mode mode) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto levels = static_cast<std::size_t>(state.range(2));
    const auto extents = std::views::indices(levels) | std::views::transform([extent](std::size_t level) { return reduced(extent, level + 1U); }) | std::ranges::to<std::vector>();
    const auto size = [&](std::size_t at) { return at == 0U ? extent : extents[at - 1U]; };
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
                const auto downsample = std::views::indices(levels) | std::views::transform([&](std::size_t at) -> Step {
                    return kernel({.entry = "bloom_downsample", .pass_label = "bloom_downsample"}, extents[at], pyramid[at], {finer(at)}, {at == 0U ? weighted : plain});
                });
                const auto merge = std::views::indices(levels) | std::views::reverse | std::views::transform([&](std::size_t at) -> Step {
                    return kernel({.entry = "bloom_merge", .pass_label = "bloom_merge"}, size(at), blended(at), {finer(at), blended(at + 1U)}, {merged[at]});
                });
                return std::views::concat(downsample, merge) | std::ranges::to<std::vector>();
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
}

auto ghosts_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto copies = static_cast<std::int32_t>(state.range(2));
    return lift(
        [&](id<MTLBuffer> settings, id<MTLTexture> target, id<MTLTexture> wide) {
            return sampled_workload(harness, extent, target, extent.pixels() * texel_bytes * 2U, {.iterations = static_cast<std::size_t>(copies)}, [&](id<MTLTexture> narrow) -> std::vector<Step> {
                return {kernel({.entry = "ghost_copies"}, extent, target, {narrow, wide}, {settings})};
            });
        },
        harness.upload(std::views::single(Ghost_copies{.count = copies, .first = -1.0F, .last = 0.5F, .modulation = 0.35F, .shift = 0.01F})),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        image_of(harness, extent, 2U));
}

auto bokeh_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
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
                const auto reduction = std::views::indices(levels) | std::views::transform([&](std::size_t at) {
                    return kernel({.entry = "image_minimum"}, minima[at], nearest[at], {at == 0U ? radii : nearest[at - 1U]}, {quads});
                });
                return std::views::concat(
                           std::views::single(
                               kernel({.entry = "color_program", .stitched = Stitched_graph{.function_name = "color_run", .steps = {"bokeh_depth"}}}, extent, radii, {depth}, {program, origin})),
                           reduction,
                           std::views::single(kernel({.entry = "bokeh_gather"}, extent, output, {source, radii, nearest.back()}, {gather, origin})))
                       | std::ranges::to<std::vector<Step>>();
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
}

auto diffraction_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto bands = static_cast<std::uint32_t>(state.range(2));
    constexpr auto pupil_side = 64U;
    constexpr Extent spectrum{.width = pupil_side / 2U + 1U, .height = pupil_side};
    const Extent sections{.width = bands, .height = std::min(extent.height, pupil_side)};
    const Extent normalization{.width = bands, .height = 1U};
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
}

auto flare_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto ghosts = static_cast<std::int32_t>(state.range(2));
    const auto opening = flare_layer_of(anchor_of(extent, 3.0F), 1.2F, ghosts);
    const auto closing = flare_layer_of(anchor_of(extent, -3.0F), 1.5F, ghosts);
    const float radius = opening.hotspot_size * static_cast<float>(std::min(extent.width, extent.height));
    const auto span = 1U + static_cast<std::uint32_t>(std::ceil(2.0F * radius));
    const Extent aperture{.width = span, .height = span};
    const Extent columns{.width = span, .height = 1U};
    constexpr Extent mean{.width = 1U, .height = 1U};
    const auto inputs = [&](const Flare_layer& layer, std::uint32_t frame) {
        return lift([](id<MTLBuffer> occlusion, id<MTLBuffer> light, id<MTLTexture> depth) static { return std::tuple{occlusion, light, depth}; },
            harness.upload(std::views::single(Flare_occlusion{.anchor = layer.anchor, .radius = radius})),
            harness.upload(std::views::single(layer)),
            image_of(harness, extent, frame, Content::depth));
    };
    return lift(
        [&](const auto& first, const auto& second, id<MTLBuffer> origin, id<MTLTexture> table, id<MTLTexture> weights, id<MTLTexture> column_totals, id<MTLTexture> visibility, id<MTLTexture> output) {
            const auto frame = [&](id<MTLBuffer> occluded, id<MTLBuffer> layer, id<MTLTexture> depth) -> std::vector<Step> {
                return {
                    kernel({.entry = "flare_occlusion"}, aperture, weights, {depth}, {occluded}),
                    kernel({.entry = "image_sum_columns"}, columns, column_totals, {weights}),
                    kernel({.entry = "image_pyramid", .buffers = {{.index = 1U, .buffer = origin}}}, mean, visibility, {column_totals}),
                    kernel({.entry = "flare_layer"}, extent, output, {table, visibility}, {layer, origin})
                };
            };
            return Gpu_workload{
                .frames = {std::apply(frame, first), std::apply(frame, second)},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = (extent.pixels() + 3U * aperture.pixels() + 2U * (columns.pixels() + mean.pixels())) * texel_bytes,
                .complexity = extent.pixels() * (1U + static_cast<std::size_t>(ghosts))
            };
        },
        inputs(opening, 0U),
        inputs(closing, 1U),
        harness.upload(std::views::single(metal_grid_origin{})),
        ramp_of(harness, 48U, 0U),
        plane_of(harness, aperture, MTLPixelFormatRGBA32Float),
        plane_of(harness, columns, MTLPixelFormatRGBA32Float),
        plane_of(harness, mean, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto rays_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Anchor_parameters anchor = anchor_of(extent, 1.2F);
    const Ray_march settings{.anchor = anchor, .seed = default_seed(0U), .reach = 0.65F, .jitter = 0.5F, .gain = 1.1F, .falloff = 1.0F, .samples = 32U};
    return lift(
        [&](id<MTLBuffer> occlusion, id<MTLBuffer> march, id<MTLBuffer> origin, id<MTLTexture> tint, id<MTLTexture> occluded, id<MTLTexture> output, id<MTLTexture> depth) {
            const auto frame = [&](id<MTLTexture> light) -> std::vector<Step> {
                return {kernel({.entry = "ray_occlusion"}, extent, occluded, {light, depth}, {occlusion}), kernel({.entry = "ray_march"}, extent, output, {occluded, tint}, {march, origin})};
            };
            return sampled_workload(harness, extent, output, extent.pixels() * texel_bytes * 4U, {.iterations = settings.samples, .alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(Ray_occlusion{.anchor = anchor})),
        harness.upload(std::views::single(settings)),
        harness.upload(std::views::single(metal_grid_origin{})),
        texel_of(harness, {1.0F, 0.92F, 0.78F, 1.0F}),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        image_of(harness, extent, 0U, Content::depth));
}

auto kuwahara_quadrants_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto radius = static_cast<std::uint32_t>(state.range(2));
    const auto reach = static_cast<std::int32_t>(radius);
    const Extent wide{.width = extent.width + radius, .height = extent.height};
    const Extent grown{.width = extent.width + radius, .height = extent.height + radius};
    return lift(
        [&](id<MTLBuffer> rows,
            id<MTLBuffer> columns,
            id<MTLBuffer> choice,
            id<MTLBuffer> origin,
            id<MTLTexture> row_means,
            id<MTLTexture> row_squares,
            id<MTLTexture> means,
            id<MTLTexture> squares,
            id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                return {
                    kernel({.entry = "box_moments"}, wide, row_means, {row_squares, source, source}, {rows, origin}),
                    kernel({.entry = "box_moments"}, grown, means, {squares, row_means, row_squares}, {columns, origin}),
                    kernel({.entry = "kuwahara_quadrants"}, extent, output, {means, squares, source}, {choice})
                };
            };
            const auto bytes = (extent.pixels() + 4U * (wide.pixels() + grown.pixels())) * texel_bytes;
            return sampled_workload(harness, extent, output, bytes, {.iterations = radius, .alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(Box_moments_parameters{.reach = reach, .across = 1, .down = 0, .square_values = 1U})),
        harness.upload(std::views::single(Box_moments_parameters{.reach = reach, .across = 0, .down = 1, .square_values = 0U})),
        harness.upload(std::views::single(Kuwahara_quadrants_parameters{.reach = reach, .finish = {}})),
        harness.upload(std::views::single(metal_grid_origin{})),
        plane_of(harness, wide, MTLPixelFormatRGBA32Float),
        plane_of(harness, wide, MTLPixelFormatRGBA32Float),
        plane_of(harness, grown, MTLPixelFormatRGBA32Float),
        plane_of(harness, grown, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto kuwahara_sectors_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto radius = static_cast<float>(state.range(2));
    const auto reach = static_cast<std::uint32_t>(std::ceil(3.0F * sector_uniformity));
    const Convolution scharr = centered(3U, 3U);
    const Convolution across = centered((2U * reach) + 1U, 1U);
    const Convolution down = centered(1U, (2U * reach) + 1U);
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
            id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                return {
                    kernel({.entry = "convolution_tensor_tiled", .threadgroup = tile_group}, extent, tensor, {source}, {gradient_window, origin, gradients}),
                    kernel({.entry = "convolution_tiled", .threadgroup = tile_group}, extent, row, {tensor}, {across_window, origin, blur}),
                    kernel({.entry = "convolution_tiled", .threadgroup = tile_group}, extent, smooth, {row}, {down_window, origin, blur}),
                    kernel({.entry = "kuwahara_sectors"}, extent, paint, {source, smooth}, {settings, origin}),
                    kernel({.entry = "brush_resolve"}, extent, output, {source, paint, smooth}, {brush, origin})
                };
            };
            const auto taps = static_cast<std::size_t>(2.0F * radius + 1.0F);
            return sampled_workload(harness, extent, output, extent.pixels() * texel_bytes * 9U, {.reads = 3U, .iterations = taps * taps, .alpha = metal_pixel_alpha_premultiplied}, frame);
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
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto outlines_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto jumps = flood_steps(extent);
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
    return lift(
        [&](id<MTLBuffer> identity_settings,
            id<MTLBuffer> crease_settings,
            id<MTLBuffer> silhouette_settings,
            id<MTLBuffer> steps,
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
            const std::array labels{even_labels, odd_labels};
            const auto flood = std::views::indices(jumps.size()) | std::views::transform([&](std::size_t at) {
                return kernel(
                    {.entry = "jump_flood", .buffers = {{.index = 0, .buffer = steps, .offset = at * sizeof(Jump_flood)}}}, extent, labels[(at + 1U) % labels.size()], {labels[at % labels.size()]});
            }) | std::ranges::to<std::vector>();
            const auto frame = [&](id<MTLTexture> depth, id<MTLTexture> normals, id<MTLTexture> ids) {
                return std::views::concat(
                           std::array{
                               kernel({.entry = "outlines_identity"}, extent, even_marks, {ids, depth, depth}, {identity_settings}),
                               kernel({.entry = "outlines_crease"}, extent, odd_marks, {normals, depth, even_marks}, {crease_settings}),
                               kernel({.entry = "outlines_silhouette"}, extent, even_marks, {depth, depth, odd_marks}, {silhouette_settings, origin}),
                               kernel({.entry = "outline_claim"}, extent, claim, {even_marks, even_marks}, {claimed}),
                               kernel({.entry = "outline_seeds"}, extent, even_labels, {claim})
                           },
                           flood,
                           std::views::single(kernel({.entry = "outlines"}, extent, output, {labels[jumps.size() % labels.size()], claim, light, light, light}, {paint})))
                       | std::ranges::to<std::vector<Step>>();
            };
            return Gpu_workload{
                .frames = {frame(first_depth, first_normals, first_ids), frame(second_depth, second_normals, second_ids)},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes * ((2U * jumps.size()) + 19U),
                .complexity = extent.pixels() * (3U + jumps.size())
            };
        },
        harness.upload(std::views::single(Outlines_identity_parameters{.first = 1U})),
        harness.upload(std::views::single(Outlines_crease_parameters{.first = 0U, .cosine = 0.85F})),
        harness.upload(std::views::single(Outlines_silhouette_parameters{.first = 0U, .step_squared = 0.02F, .orthographic = 0U})),
        harness.upload(jumps),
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
}

auto local_tone_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Extent coarse = reduced(extent, tone_cell_level);
    const auto layers = static_cast<std::size_t>(tone_slices / 2);
    const auto slabs = std::vector(coarse.pixels() * layers, std::array{0.25F, 1.0F, 0.35F, 1.0F});
    constexpr std::array<std::array<float, 4>, 2> stop_range{std::array{-8.0F, 0.0F, 0.0F, 0.0F}, std::array{4.0F, 0.0F, 0.0F, 0.0F}};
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
                    kernel({.entry = "tone_stops"}, extent, samples, {source, levels, range}, {stops}), kernel({.entry = "local_tone"}, extent, output, {source, samples, slab_array, cells}, {grade})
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
        harness.upload(std::views::single(
            Local_tone_parameters{.highlights = 0.85F, .shadows = 1.15F, .detail = 1.1F, .scale = std::ldexp(1.0F, -static_cast<int>(tone_cell_level)), .pivot = std::log2(0.18F), .base_mix = 0.6F})),
        harness.texture(coarse.size(), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{slabs}), {.slices = layers}),
        image_of(harness, coarse, 0U),
        texels_of(harness, MTLSizeMake(stop_range.size(), 1U, 1U), stop_range),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        r32_plane_of(harness, extent, 0U, -8.0F),
        r32_plane_of(harness, extent, 1U, -8.0F),
        image_of(harness, extent, 0U),
        image_of(harness, extent, 1U));
}

auto warped_workload(const Compute_harness& harness, const benchmark::State& state, Warp_kind kind) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    const auto sampled = std::views::indices(samples) | std::views::transform([&](std::uint32_t at) {
        return record_bytes(Warp_sample_parameters{.gains = {1.0F, 1.0F, 1.0F, 1.0F}}, warp_maps_of(kind, extent, 1.0F + 0.25F * static_cast<float>(at)));
    }) | std::ranges::to<std::vector>();
    const auto record = record_bytes(Warped_parameters{.share = uniform_varying(1.0F), .samples = samples, .reserved = 0U}, concat_records(sampled));
    return lift(
        [&](id<MTLBuffer> maps, id<MTLBuffer> origin) {
            return filter_of(harness,
                extent,
                {.entry = "warped", .buffers = {{.index = 0, .buffer = maps}, {.index = 1, .buffer = origin}}},
                {.reads = samples, .iterations = samples, .alpha = metal_pixel_alpha_premultiplied});
        },
        harness.upload(std::span{record}.subspan(sizeof(metal_step_header))),
        harness.upload(std::views::single(metal_grid_origin{})));
}

auto lens_program_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Field_program coverage = field_program_of(3U);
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
                },
                {.alpha = metal_pixel_alpha_premultiplied});
        },
        texel_of(harness, {0.02F, 0.02F, 0.03F, 1.0F}));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_optics(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array convolution_rows{std::pair{"imaging/optics/convolution/tiled", Convolution_path::tiled}, std::pair{"imaging/optics/convolution/direct", Convolution_path::direct}};
    constexpr std::array warp_rows{
        std::pair{"imaging/optics/warped/planar", Warp_kind::planar},
        std::pair{"imaging/optics/warped/turbulence", Warp_kind::turbulence},
        std::pair{"imaging/optics/warped/reprojection", Warp_kind::reprojection}
    };
    const auto full_hd = [&](std::string_view name, auto build, Parameter parameter) {
        sized(*benchmark::RegisterBenchmark(std::string{name}, [context, build](benchmark::State& state) { workload_case(state, context, build); }), full_hd_only, parameter);
    };
    std::ranges::for_each(convolution_rows, [&](const auto& row) {
        const auto [name, path] = row;
        register_workload(context, name, std::bind_back(convolution_workload, path), Parameter{.name = "side", .values = convolution_sides});
    });
    register_workload(context, "imaging/optics/convolution_edges", convolution_edges_workload, Parameter{.name = "filters", .values = edge_filter_counts});
    register_workload(context, "imaging/optics/bloom", std::bind_back(bloom_workload, Commit_mode::unmeasured), Parameter{.name = "levels", .values = bloom_levels});
    full_hd("imaging/optics/bloom/pass_timing", std::bind_back(bloom_workload, Commit_mode::pass_timestamps), {.name = "levels", .values = timing_bloom_levels});
    register_workload(context, "imaging/optics/ghosts", ghosts_workload, Parameter{.name = "copies", .values = ghost_copy_counts});
    full_hd("imaging/optics/bokeh", bokeh_workload, {.name = "cap", .values = bokeh_caps});
    register_workload(context, "imaging/optics/diffraction", diffraction_workload, Parameter{.name = "bands", .values = diffraction_band_counts});
    register_workload(context, "imaging/optics/flare", flare_workload, Parameter{.name = "ghosts", .values = flare_ghost_counts});
    register_workload(context, "imaging/optics/rays", rays_workload);
    register_workload(context, "imaging/optics/kuwahara/quadrants", kuwahara_quadrants_workload, Parameter{.name = "radius", .values = quadrant_radii});
    full_hd("imaging/optics/kuwahara/sectors", kuwahara_sectors_workload, {.name = "radius", .values = sector_radii});
    register_workload(context, "imaging/optics/outlines", outlines_workload);
    register_workload(context, "imaging/optics/local_tone", local_tone_workload);
    std::ranges::for_each(warp_rows, [&](const auto& row) {
        const auto [name, kind] = row;
        register_workload(context, name, std::bind_back(warped_workload, kind), Parameter{.name = "samples", .values = warp_sample_counts});
    });
    register_workload(context, "imaging/optics/lens_program", lens_program_workload);
}

}
