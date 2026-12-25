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
#include <format>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/procedural/atmosphere.h"
#include "graphics/imaging/procedural/cells.h"
#include "graphics/imaging/procedural/clouds.h"
#include "graphics/imaging/procedural/particles.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/imaging/procedural/shapes.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> octave_counts{1, 4};
constexpr std::array<std::int64_t, 2> program_shapes{4, 16};
constexpr Extent ramp_bin_extent{.width = 64U, .height = 64U};
constexpr Extent ramp_block_extent{.width = 8U, .height = 8U};
constexpr metal_packed_float3x2 lattice_frame{.rows = {{1.0F / 256.0F, 0.0F}, {0.0F, 1.0F / 256.0F}, {0.0F, 0.0F}}};
constexpr std::array quadrature{
    std::array{-0.86113631F, 0.34785485F, 0.0F, 0.0F},
    std::array{-0.33998104F, 0.65214515F, 0.0F, 0.0F},
    std::array{0.33998104F, 0.65214515F, 0.0F, 0.0F},
    std::array{0.86113631F, 0.34785485F, 0.0F, 0.0F}
};
constexpr std::array<std::int64_t, 2> shutter_samples{1, quadrature.size()};
constexpr metal_iris_parameters disc_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.8F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};
constexpr metal_noise_source_parameters glint_noise = [] {
    metal_noise_source_parameters source = default_noise();
    source.dimensions = 4;
    return source;
}();

// --- [TYPES] ---------------------------------------------------------------------------

struct Noise_row {
    std::string_view name;
    metal_noise_basis_code basis;
    bool octaves;
};

struct Lattice {
    std::array<float, 4> travel;
    std::array<float, 3> slice;
    float spacing;
    float first_column;
    std::uint32_t columns;
    std::uint32_t rows;

    constexpr auto candidates() const noexcept -> std::uint32_t { return columns * rows; }

    constexpr auto entries() const noexcept -> std::array<std::array<float, 4>, 3> {
        return {std::array{spacing, first_column, static_cast<float>(columns), static_cast<float>(rows)}, travel, std::array{slice[0], slice[1], slice[2], 0.0F}};
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto shutter_of(const Compute_harness& harness, std::uint32_t count) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr auto normalized = [] static {
        auto rule = quadrature;
        std::ranges::transform(quadrature, rule.begin(), [](const auto& node) static { return std::array{(node[0] + 1.0F) / 2, node[1] / 2, 0.0F, 0.0F}; });
        return rule;
    }();
    return count == 1U ? texel_of(harness, {0.5F, 1.0F, 0.0F, 0.0F}) : texels_of(harness, MTLSizeMake(normalized.size(), 1U, 1U), normalized);
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto fog_layer_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Fog_layer settings{
        .density = uniform_varying(1.0F),
        .view =
            {.camera = {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}}, .lens = default_projection(extent)},
                .depth = {.scale = 1.0F, .offset = 0.0F, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0U},
                .jitter = {}},
        .noise = default_noise(),
        .frame = lattice_frame,
        .seed = default_seed(0U),
        .start = 0.5F,
        .extinction = 0.18F,
        .cutoff = 40.0F,
        .variation = 0.45F,
        .falloff = 0.0F,
        .up = {.x = 0.0F, .y = 1.0F, .z = 0.0F},
        .sun = {.x = 0.0F, .y = 0.0F, .z = 1.0F},
        .glow = 0.0F,
        .forward = 0.0F
    };
    return lift(
        [&](id<MTLBuffer> record, id<MTLTexture> colors, id<MTLTexture> output) {
            return sampled_workload(harness, extent, output, {.content = Content::depth}, [&](id<MTLTexture> depth) -> std::vector<Step> {
                return {kernel({.entry = "fog_layer"}, extent, output, {colors, depth}, {record})};
            });
        },
        harness.upload(std::views::single(settings)),
        ramp_of(harness, 32U, 0U),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto starfield_layer_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto side = static_cast<float>(std::min(extent.width, extent.height));
    const auto width = static_cast<float>(extent.width);
    const auto height = static_cast<float>(extent.height);
    const auto layer = [&](std::uint32_t frame) {
        return Starfield_layer{
            .stars =
                {.population =
                        {.elements =
                                {.density = uniform_varying(0.35F),
                                    .size = uniform_varying(0.0009F),
                                    .gain = uniform_varying(0.018F),
                                    .attractor = {},
                                    .size_spread = {.table = {}, .law = metal_distribution_code_fixed, .location = 0.0F, .spread = 0.0F, .least = 0.0F, .most = 1.0F, .reserved = 0U},
                                    .gain_spread = {.table = {}, .law = metal_distribution_code_power, .location = 0.0F, .spread = 1.5F, .least = 1.0F, .most = 1625.5F, .reserved = 0U},
                                    .sites = {},
                                    .stream = {},
                                    .attitude = {},
                                    .ranks = {1.0F, 1.0F, 0.0F, 0.0F},
                                    .seed = default_seed(0U),
                                    .variation = {},
                                    .travel = {},
                                    .fall = {},
                                    .spacing = 1.0F / 130.0F,
                                    .separation = 0.0F,
                                    .evenness = 0.0F,
                                    .attraction = 0.0F,
                                    .alignment = 0.0F,
                                    .launch = 0.0F,
                                    .wander = 0.0F,
                                    .wander_rate = 0.0F,
                                    .lifetime = 0.0F,
                                    .onset = 0.5F,
                                    .time = 0.25F + (1.5F * static_cast<float>(frame)),
                                    .fade = 0.0F,
                                    .zoom = 0.0F,
                                    .parallax = 0.0F,
                                    .recession = 1.0F,
                                    .levels = 8U,
                                    .layers = 1U,
                                    .flying = 0U},
                            .clusters = {},
                            .cluster = {}},
                    .instrument = {},
                    .streak = {},
                    .zenith = {},
                    .extinction = {},
                    .flight = 0.0F,
                    .instrument_radius = 0.0F,
                    .halo = 0.02F,
                    .halo_radius = 0.0018F,
                    .halo_falloff = 1.5F,
                    .spikes = 0.0F,
                    .spike_length = 0.006F,
                    .spike_width = 1.0F,
                    .spike_count = 4.0F,
                    .spike_angle = 0.0F,
                    .twinkle = 0.35F,
                    .twinkle_rate = 3.0F,
                    .twinkle_color = 0.3F,
                    .shutter = 0.0F,
                    .floor = 1e-4F,
                    .crowding = 4.0F},
            .nebula = default_noise(),
            .frame = {.rows = {{1.0F / side, 0.0F}, {0.0F, 1.0F / side}, {-0.5F * width / side, -0.5F * height / side}}},
            .within = {.rows = {{side / width, 0.0F}, {0.0F, side / height}, {0.5F, 0.5F}}},
            .star_colors = 16U,
            .nebula_density = 0.65F,
            .nebula_gain = 0.45F,
            .dust = 0.6F,
            .dimming = 0.97F,
            .dust_noise = default_noise(),
            .nebula_mask = {},
            .dust_mask = {},
            .dust_band = {0.42F, 0.68F},
            .extinction = {.x = 0.8F, .y = 1.0F, .z = 1.3F},
            .nebula_power = 2.0F,
            .nebula_alignment = 1.0F,
            .dust_alignment = 1.0F,
            .reserved = 0U
        };
    };
    return ramp_of(harness, 32U, 0U).and_then([&](id<MTLTexture> colors) {
        return generator_of(
            harness, extent, {.entry = "starfield_layer", .textures = {{.index = 1, .texture = colors}}}, harness.upload(std::views::single(layer(0U))), harness.upload(std::views::single(layer(1U))));
    });
}

auto mosaic_sites_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    constexpr Mosaic_sites settings{
        .pitch = 24.0F,
        .cells =
            [] {
                metal_noise_source_parameters cells{};
                cells.scale_x = 1.0F;
                cells.scale_y = 1.0F;
                cells.octaves = {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F};
                cells.dimensions = 2;
                cells.basis = metal_noise_basis_code_voronoi;
                cells.voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 2.0F, .randomness = 1.0F, .smoothness = 0.0F};
                return cells;
            }(),
        .seed = default_seed(0U),
        .finish = {}
    };
    const auto fine_cells = [pitch = settings.pitch / 4.0F](
                                std::uint32_t pixels) { return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / pitch), 1.0F, static_cast<float>(pixels))); };
    const float jitter = settings.cells.voronoi.randomness;
    const float half_cell = 0.5F * (1.0F + jitter);
    const auto padding = 2U * (1U + static_cast<std::uint32_t>(std::ceil(std::hypot(half_cell, half_cell) + jitter)));
    const auto site_cells = [pitch = settings.pitch, padding](std::uint32_t pixels) { return static_cast<std::uint32_t>(std::ceil(1.0F / (pitch / static_cast<float>(pixels)))) + padding; };
    const Extent fine{.width = fine_cells(extent.width), .height = fine_cells(extent.height)};
    const Extent strip{.width = fine.width, .height = extent.height};
    const Extent sites{.width = site_cells(extent.width), .height = site_cells(extent.height)};
    return lift(
        [&](id<MTLBuffer> record, id<MTLTexture> grout, id<MTLTexture> rows, id<MTLTexture> means, id<MTLTexture> site_means, id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                return {
                    kernel({.entry = "cell_means"}, strip, rows, {source}),
                    kernel({.entry = "cell_means"}, fine, means, {rows}),
                    kernel({.entry = "mosaic_site_means"}, sites, site_means, {source, means}, {record}),
                    kernel({.entry = "mosaic_sites"}, extent, output, {source, site_means, grout}, {record})
                };
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(settings)),
        texel_of(harness, {0.0F, 0.0F, 0.0F, 1.0F}),
        plane_of(harness, strip, MTLPixelFormatRGBA32Float),
        plane_of(harness, fine, MTLPixelFormatRGBA32Float),
        plane_of(harness, sites, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto halftone_plates_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Halftone_plates settings{
        .cyan = {.rows = {{0.12F, -0.03F}, {0.03F, 0.12F}, {0.0F, 0.0F}}},
        .magenta = {.rows = {{0.03F, -0.12F}, {0.12F, 0.03F}, {0.0F, 0.0F}}},
        .yellow = {.rows = {{0.125F, 0.0F}, {0.0F, 0.125F}, {0.0F, 0.0F}}},
        .key = {.rows = {{0.09F, -0.09F}, {0.09F, 0.09F}, {0.0F, 0.0F}}},
        .luminance = rec709_luminance,
        .cross_onset = 0.5F,
        .spot = metal_spot_function_code_round,
        .separation = separation_code_process,
        .dot_gain = 0.0F,
        .black_replacement = 0.0F,
        .ink_limit = 4.0F,
        .ink_gamma = 1.0F,
        .center_offset = {},
        .inks = {.cyan = {0.0015F, 0.3535F, 0.772F}, .magenta = {0.7977F, 0.004F, 0.2162F}, .yellow = {1.0F, 0.8512F, 0.0015F}}
    };
    return lift(
        [&](auto record, auto inks) { return filter_of(harness, extent, {.entry = "halftone_plates", .buffers = {{.index = 0, .buffer = record}}, .textures = {{.index = 2, .texture = inks}}}); },
        harness.upload(std::views::single(settings)),
        ramp_of(harness, 2U, 0U));
}

auto glyph_tiles_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    constexpr std::uint32_t glyph_side = 16U;
    constexpr Extent atlas_cells{.width = 8U, .height = 8U};
    constexpr Extent rank_row{.width = atlas_cells.width * atlas_cells.height, .height = 1U};
    const Extent atlas_extent{.width = atlas_cells.width * glyph_side, .height = atlas_cells.height * glyph_side};
    const Extent cells{.width = std::max(1U, extent.width / glyph_side), .height = std::max(1U, extent.height / glyph_side)};
    constexpr Extent atlas_strip{.width = atlas_cells.width, .height = atlas_cells.height * glyph_side};
    const Extent strip{.width = cells.width, .height = extent.height};
    const Glyph_tiles settings{
        .luminance = rec709_luminance, .coloring = glyph_coloring_code_input, .saturation = 0.85F, .jitter = 0.1F, .side = glyph_side, .seed = default_seed(0U), .alignment = {}
    };
    return lift(
        [&](id<MTLBuffer> record,
            id<MTLTexture> atlas,
            id<MTLTexture> atlas_rows,
            id<MTLTexture> atlas_means,
            id<MTLTexture> ranks,
            id<MTLTexture> rows,
            id<MTLTexture> means,
            id<MTLTexture> colors,
            id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                return {
                    kernel({.entry = "cell_means"}, strip, rows, {source}),
                    kernel({.entry = "cell_means"}, cells, means, {rows}),
                    kernel({.entry = "cell_means"}, atlas_strip, atlas_rows, {atlas}),
                    kernel({.entry = "cell_means"}, atlas_cells, atlas_means, {atlas_rows}),
                    kernel({.entry = "glyph_inks"}, rank_row, ranks, {atlas_means}),
                    kernel({.entry = "glyph_tiles"}, extent, output, {source, atlas, means, ranks, colors}, {record})
                };
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(settings)),
        image_of(harness, atlas_extent, 2U),
        plane_of(harness, atlas_strip, MTLPixelFormatRGBA32Float),
        plane_of(harness, atlas_cells, MTLPixelFormatRGBA32Float),
        plane_of(harness, rank_row, MTLPixelFormatRGBA32Float),
        plane_of(harness, strip, MTLPixelFormatRGBA32Float),
        plane_of(harness, cells, MTLPixelFormatRGBA32Float),
        ramp_of(harness, 2U, 0U),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto focus_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Field_program program = field_program_of(static_cast<std::uint32_t>(state.range(2)));
    const auto record = [&program](float feather, float cap) { return record_bytes(metal_focus_parameters{.program = program.layout, .feather = feather, .power = 2, .cap = cap}, program.steps); };
    const std::array records{record(64.0F, 32.0F), record(96.0F, 40.0F)};
    const auto upload = [&harness](std::span<const std::byte> bytes) { return harness.upload(bytes.subspan(sizeof(metal_step_header))); };
    return generator_of(harness, extent, {.entry = "focus"}, upload(records[0]), upload(records[1]));
}

auto noise_workload(const Compute_harness& harness, const benchmark::State& state, const Noise_row& row) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto octaves = row.octaves ? static_cast<std::size_t>(state.range(2)) : 1U;
    const auto source = [&] {
        auto settings = default_noise(row.basis);
        settings.octaves.detail = static_cast<float>(octaves);
        return settings;
    }();
    const auto settings = [&](std::uint32_t frame) {
        return metal_noise_parameters{
            .source = source,
            .frame = {.rows = {{1.0F / 128.0F, 0.0F}, {0.0F, 1.0F / 128.0F}, {0.75F * static_cast<float>(frame), -0.5F * static_cast<float>(frame)}}},
            .seed = default_seed(frame),
            .fourth_coordinate = 0.0F
        };
    };
    return generator_of(harness, extent, {.entry = "noise"}, harness.upload(std::views::single(settings(0U))), harness.upload(std::views::single(settings(1U))));
}

auto particle_layer_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    constexpr std::array lattices{
        Lattice{.travel = {0.0F, 0.0F, 0.0F, 0.0F}, .slice = {0.0F, 0.0F, 0.5F}, .spacing = 0.08F, .first_column = -8.0F, .columns = 16U, .rows = 2U},
        Lattice{.travel = {0.1F, -0.05F, 0.02F, 0.01F}, .slice = {0.0F, 0.5F, 0.5F}, .spacing = 0.12F, .first_column = -6.0F, .columns = 12U, .rows = 2U}
    };
    constexpr std::uint32_t lattice_candidates = std::ranges::fold_left(lattices | std::views::transform(&Lattice::candidates), 0U, std::plus{});
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    constexpr std::uint32_t band = 64U;
    const Extent candidates{.width = lattice_candidates, .height = 1U + ((extent.height - 1U) / band)};
    const Extent field_extent{.width = lattice_candidates, .height = 5U * candidates.height};
    static_assert(lattice_candidates <= sort_row_texels);
    constexpr std::uint32_t network = std::max(2U, std::bit_ceil(lattice_candidates));
    constexpr std::int32_t descending = -1;
    const auto lattice_entries = lattices | std::views::transform(&Lattice::entries) | std::views::join | std::ranges::to<std::vector>();
    const auto layer = [](std::uint32_t frame) {
        return Particle_layer{
            .wind = default_noise(),
            .glint = glint_noise,
            .elements =
                {.density = uniform_varying(0.65F),
                    .size = uniform_varying(0.007F),
                    .gain = uniform_varying(0.7F),
                    .attractor = {},
                    .size_spread = {.table = {}, .law = metal_distribution_code_power, .location = 0.0F, .spread = 2.0F, .least = 1.0F, .most = 2.0F, .reserved = 0U},
                    .gain_spread = {.table = {}, .law = metal_distribution_code_power, .location = 0.0F, .spread = 4.0F, .least = 1.0F, .most = 1.41421F, .reserved = 0U},
                    .sites = {},
                    .stream = {},
                    .attitude = {},
                    .ranks = {1.0F, 1.0F, 0.0F, 0.0F},
                    .seed = default_seed(frame),
                    .variation = {},
                    .travel = {},
                    .fall = {},
                    .spacing = 0.08F,
                    .separation = 0.0F,
                    .evenness = 0.0F,
                    .attraction = 0.0F,
                    .alignment = 0.0F,
                    .launch = 0.0F,
                    .wander = 0.0F,
                    .wander_rate = 0.0F,
                    .lifetime = 0.0F,
                    .onset = 0.5F,
                    .time = 1.0F + (0.5F * static_cast<float>(frame)),
                    .fade = 0.0F,
                    .zoom = 0.0F,
                    .parallax = 0.0F,
                    .recession = 1.0F,
                    .levels = 1U,
                    .layers = 1U,
                    .flying = 0U},
            .scene = {},
            .disc = disc_iris,
            .velocity = {0.08F, -0.04F},
            .softness = 0.3F,
            .shutter = 0.05F,
            .depth = 1.8F,
            .focal = 0.8F,
            .defocus = 0.008F,
            .turbulence = 0.015F,
            .eddy = 0.4F,
            .evolution = 0.5F,
            .radiance = 1.2F,
            .incandescence = 0.25F,
            .fade = 0.3F,
            .fringe = 0.0F,
            .twinkle = 0.2F,
            .twinkle_rate = 1.0F,
            .nearest = 0.0F,
            .haze = 0.1F,
            .cooling = 0.5F,
            .band = band,
            .covering = 1U,
            .colors_count = 8U,
            .coating_count = 8U,
            .glow_count = 8U,
            .emitter = {},
            .launch = 0.0F,
            .rim = 0.0F,
            .cat_eye = 0.0F,
            .drop_range = 0.0F,
            .gravity = 0.0F,
            .reserved = 0U
        };
    };
    return lift(
        [&](id<MTLBuffer> first,
            id<MTLBuffer> second,
            id<MTLBuffer> channel,
            id<MTLTexture> lattice,
            id<MTLTexture> colors,
            id<MTLTexture> shutter,
            id<MTLTexture> aperture_rule,
            id<MTLTexture> field,
            id<MTLTexture> motes,
            id<MTLTexture> output) {
            const auto order = kernel({.entry = "sort_rows",
                                          .threadgroup_memory = {{.index = 0, .length = network * sizeof(std::uint64_t)}},
                                          .threadgroup = MTLSizeMake(std::min(network / 2U, 256U), 1U, 1U),
                                          .threadgroups = MTLSizeMake(1U, candidates.height, 1U)},
                candidates,
                motes,
                {field, field},
                {channel});
            const auto frame = [&](id<MTLBuffer> record) {
                const auto placed = kernel({.entry = "dust_field"}, candidates, field, {lattice}, {record});
                const auto drawn = kernel({.entry = "particle_layer"}, extent, output, {motes, colors, field, shutter, aperture_rule}, {record});
                return std::vector<Step>{placed, order, drawn};
            };
            return workload_of(output, std::array{first, second}, frame);
        },
        harness.upload(std::views::single(Dust_field{.particles = layer(0U), .width = extent.width, .height = extent.height})),
        harness.upload(std::views::single(Dust_field{.particles = layer(1U), .width = extent.width, .height = extent.height})),
        harness.upload(std::views::single(descending)),
        texels_of(harness, MTLSizeMake(lattice_entries.size(), 1U, 1U), lattice_entries),
        ramp_of(harness, 24U, 0U),
        shutter_of(harness, samples),
        texels_of(harness, MTLSizeMake(quadrature.size(), 1U, 1U), quadrature),
        plane_of(harness, field_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, candidates, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto ramp_gradient_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const Ramp_gradient gradient{
        .frame = {.rows = {{1.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 1.0F / static_cast<float>(extent.height)}, {-0.5F, -0.5F}}},
        .extent = {1.0F, 1.0F},
        .kind = gradient_kind_code_radial
    };
    return lift(
        [&](auto opening, auto closing, auto exclusive, auto inclusive, auto record, auto colors, auto bins, auto within, auto totals, auto groups, auto output) {
            const auto scan = [](id<MTLTexture> source, id<MTLTexture> target, id<MTLBuffer> inclusion, Extent span) {
                return kernel({.entry = "image_row_prefix", .threadgroup = MTLSizeMake(span.width, 1U, 1U)}, span, target, {source}, {inclusion});
            };
            const auto frame = [&](id<MTLBuffer> binning) -> std::vector<Step> {
                return {
                    kernel({.entry = "ramp_bins"}, ramp_bin_extent, bins, {colors}, {binning}),
                    scan(bins, within, exclusive, ramp_bin_extent),
                    kernel({.entry = "ramp_totals"}, ramp_block_extent, totals, {bins, within}),
                    scan(totals, groups, inclusive, ramp_block_extent),
                    kernel({.entry = "ramp_gradient"}, extent, output, {bins, within, totals, groups}, {record})
                };
            };
            return workload_of(output, std::array{opening, closing}, frame);
        },
        harness.upload(std::views::single(Ramp_bins{.profile = metal_wave_profile_code_saw, .offset = 0.0F, .duty = 0.5F})),
        harness.upload(std::views::single(Ramp_bins{.profile = metal_wave_profile_code_saw, .offset = 0.25F, .duty = 0.5F})),
        harness.upload(std::views::single(std::uint32_t{0U})),
        harness.upload(std::views::single(std::uint32_t{1U})),
        harness.upload(std::views::single(gradient)),
        ramp_of(harness, 32U, 0U),
        plane_of(harness, ramp_bin_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, ramp_bin_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, ramp_block_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, ramp_block_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto bolt_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    constexpr Extent paths_extent{.width = (1U << bolt_limit_levels) + 1U, .height = 8U};
    const metal_packed_float3x2 centered_frame{.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}};
    constexpr float reach = 0.35F;
    const auto path = [](float clock) {
        return Bolt_path{
            .length = 0.8F,
            .thickness = 0.015F,
            .displacement = 0.25F,
            .reach = reach,
            .spread = 0.65F,
            .taper = 0.7F,
            .clock = clock,
            .depth = 2,
            .seed = default_seed(0U),
            .roughness = 0.0F,
            .chance = 1.0F
        };
    };
    const Shape_layer paint{
        .frame = centered_frame,
        .gate = default_noise(),
        .seed = default_seed(0U),
        .band = 0.01F,
        .outline_offset = 0.004F,
        .outline_width = 0.012F,
        .roughness = 0.008F,
        .inverted = 0U,
        .roughness_frequency = 1.0F
    };
    return lift(
        [&](auto opening, auto closing, auto field, auto shape, auto colors, auto paths, auto distances, auto output) {
            const auto frame = [&](id<MTLBuffer> walk) -> std::vector<Step> {
                return {
                    kernel({.entry = "bolt_path"}, paths_extent, paths, {}, {walk}),
                    kernel({.entry = "bolt_field"}, extent, distances, {paths}, {field}),
                    kernel({.entry = "shape_layer"}, extent, output, {distances, colors}, {shape})
                };
            };
            return workload_of(output, std::array{opening, closing}, frame);
        },
        harness.upload(std::views::single(path(0.5F))),
        harness.upload(std::views::single(path(1.5F))),
        harness.upload(std::views::single(Bolt_field{.frame = centered_frame, .reach = reach, .gain = 1.0F})),
        harness.upload(std::views::single(paint)),
        ramp_of(harness, 2U, 0U),
        plane_of(harness, paths_extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto cloud_layer_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    return ramp_of(harness, 32U, 0U).and_then([&](id<MTLTexture> colors) {
        const auto layer = [&](std::uint32_t frame) {
            return Cloud_layer{
                .colors = table_handle(colors),
                .glow = {},
                .cover = {.coverage = {}, .value = 1.0F, .least = 1.0F},
                .noise = default_noise(),
                .bend = default_noise(),
                .frame = {.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}},
                .within = identity_frame(),
                .seed = default_seed(frame),
                .bend_reach = 0.25F,
                .vortex_radius = 0.9F,
                .vortex_twist = 1.2F,
                .vortex_tunnel = 0.4F,
                .vortex_turns = 0.2F + (0.5F * static_cast<float>(frame)),
                .vortex_arms = 3U,
                .envelope = {1.0F, 1.0F},
                .contrast = 1.0F,
                .extinction = {.x = 1.4F, .y = 1.4F, .z = 1.4F},
                .absorbed = 1.0F,
                .toward_light = {0.0F, 0.0F},
                .shadow = 0.0F,
                .bank = 0.0F
            };
        };
        return generator_of(harness, extent, {.entry = "cloud_layer", .indirect_resources = {colors}}, harness.upload(std::views::single(layer(0U))), harness.upload(std::views::single(layer(1U))));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_procedural(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array noise_rows{
        Noise_row{.name = "perlin", .basis = metal_noise_basis_code_perlin, .octaves = true},
        Noise_row{.name = "voronoi", .basis = metal_noise_basis_code_voronoi, .octaves = true},
        Noise_row{.name = "gabor", .basis = metal_noise_basis_code_gabor, .octaves = false}
    };
    register_workload(context, "imaging/procedural/fog_layer", fog_layer_workload);
    register_workload(context, "imaging/procedural/starfield_layer", starfield_layer_workload);
    register_workload(context, "imaging/procedural/mosaic_sites", mosaic_sites_workload);
    register_workload(context, "imaging/procedural/halftone_plates", halftone_plates_workload);
    register_workload(context, "imaging/procedural/glyph_tiles", glyph_tiles_workload);
    register_workload(context, "imaging/procedural/focus", focus_workload, Parameter{.name = "shapes", .values = program_shapes});
    std::ranges::for_each(noise_rows, [&](const Noise_row& row) {
        const auto name = std::format("imaging/procedural/noise/{}", row.name);
        const auto build = std::bind_back(noise_workload, row);
        row.octaves ? register_workload(context, name, build, Parameter{.name = "octaves", .values = octave_counts}) : register_workload(context, name, build);
    });
    register_workload(context, "imaging/procedural/particle_layer", particle_layer_workload, Parameter{.name = "samples", .values = shutter_samples});
    register_workload(context, "imaging/procedural/ramp_gradient", ramp_gradient_workload);
    register_workload(context, "imaging/procedural/bolt", bolt_workload);
    register_workload(context, "imaging/procedural/cloud_layer", cloud_layer_workload);
}

}
