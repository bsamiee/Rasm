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
#include <optional>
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
#include "graphics/imaging/procedural/particles.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/imaging/procedural/shapes.h"
#include "graphics/imaging/procedural/textures.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Step;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> octave_counts{1, 4};
constexpr std::array<std::int64_t, 2> shutter_samples{1, 4};
constexpr std::array<std::int64_t, 2> program_shapes{4, 16};
constexpr Extent ramp_bin_extent{.width = 64U, .height = 64U};
constexpr Extent ramp_block_extent{.width = 8U, .height = 8U};
constexpr metal_packed_float3x2 lattice_frame{.rows = {{1.0F / 256.0F, 0.0F}, {0.0F, 1.0F / 256.0F}, {0.0F, 0.0F}}};
constexpr metal_iris_parameters disc_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.8F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};
constexpr metal_noise_source_parameters glint_noise = [] {
    metal_noise_source_parameters source = default_noise();
    source.dimensions = 4;
    return source;
}();
constexpr metal_noise_source_parameters voronoi_sites{
    .scale_x = 1.0F,
    .scale_y = 1.0F,
    .drift_x = 0.0F,
    .drift_y = 0.0F,
    .evolution = 0.0F,
    .octaves = {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F},
    .distortion = 0.0F,
    .dimensions = 2,
    .basis = metal_noise_basis_code_voronoi,
    .perlin = {},
    .voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 2.0F, .randomness = 1.0F, .smoothness = 0.0F},
    .gabor = {},
    .magic = {},
    .wave = {}
};

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto particle_lattices() noexcept -> std::array<Lattice, 2> {
    return {
        Lattice{.travel = {0.0F, 0.0F, 0.0F, 0.0F}, .slice = {0.0F, 0.0F, 0.5F}, .spacing = 0.08F, .first_column = -8.0F, .columns = 16U, .rows = 2U},
        Lattice{.travel = {0.1F, -0.05F, 0.02F, 0.01F}, .slice = {0.0F, 0.5F, 0.5F}, .spacing = 0.12F, .first_column = -6.0F, .columns = 12U, .rows = 2U}
    };
}

auto quadrature_rule_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::array<std::array<float, 4>, 4> nodes{
        std::array{-0.86113631F, 0.34785485F, 0.0F, 0.0F},
        std::array{-0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.86113631F, 0.34785485F, 0.0F, 0.0F}
    };
    return texels_of(harness, MTLSizeMake(4U, 1U, 1U), nodes);
}

auto shutter_of(const Compute_harness& harness, std::uint32_t count) -> std::expected<id<MTLTexture>, Compute_error> {
    const auto entries = std::views::indices(count) | std::views::transform([count](std::uint32_t idx) {
        return std::array{(static_cast<float>(idx) + 0.5F) / static_cast<float>(count), 1.0F / static_cast<float>(count), 0.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(count, 1U, 1U), entries);
}

[[gnu::aligned(128)]] auto fog_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Fog_layer settings{
            .density = uniform_varying(1.0F),
            .lens = default_projection(extent),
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
            [&](id<MTLBuffer> record, id<MTLTexture> colors, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> depth) {
                    return Dispatch{
                        .entry = "fog_layer",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = record}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = colors}, {.index = 2, .texture = depth}}
                    };
                };
                return Gpu_workload{
                    .frames = {{frame(first)}, {frame(second)}}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes * 2U, .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(settings)),
            ramp_of(harness, 32U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth));
    });
}

[[gnu::aligned(128)]] auto starfield_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto side = static_cast<float>(std::min(extent.width, extent.height));
    const auto width = static_cast<float>(extent.width);
    const auto height = static_cast<float>(extent.height);
    const auto layer = [&](std::uint32_t frame) {
        return Starfield_layer{
            .stars =
                {.elements =
                        {.density = uniform_varying(0.35F),
                            .size = uniform_varying(0.0009F),
                            .gain = uniform_varying(0.018F),
                            .seed = default_seed(0U),
                            .spacing = 1.0F / 130.0F,
                            .evenness = 0.0F,
                            .growth = 0.0F,
                            .rise = 4.0F / 3.0F,
                            .lifetime = 0.0F,
                            .onset = 0.5F,
                            .time = 0.25F + (1.5F * static_cast<float>(frame)),
                            .zoom = 0.0F,
                            .parallax = 0.0F,
                            .fade = 0.0F,
                            .levels = 8U,
                            .flying = 0U,
                            .travel = {}},
                    .streak = {},
                    .flight = 0.0F,
                    .halo = 0.02F,
                    .spikes = 0.0F,
                    .points = 4.0F,
                    .twinkle = 0.35F,
                    .rate = 3.0F},
            .nebula = default_noise(),
            .frame = {.rows = {{1.0F / side, 0.0F}, {0.0F, 1.0F / side}, {-0.5F * width / side, -0.5F * height / side}}},
            .within = {.rows = {{side / width, 0.0F}, {0.0F, side / height}, {0.5F, 0.5F}}},
            .star_colors = 16U,
            .nebula_density = 0.65F,
            .nebula_gain = 0.45F,
            .dust = 0.6F,
            .dimming = 0.97F,
            .jitter = -1.0F,
            .dust_noise = default_noise(),
            .nebula_mask = {},
            .dust_mask = {},
            .dust_band = {0.42F, 0.68F},
            .extinction = {0.8F, 1.0F, 1.3F},
            .nebula_power = 2.0F,
            .nebula_alignment = 1.0F,
            .dust_alignment = 1.0F,
            .variation = {},
            .spike_rotation = 0.0F,
            .spike_width = 1.0F
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return ramp_of(harness, 32U, 0U).and_then([&](id<MTLTexture> colors) {
            return generator_of(harness,
                extent,
                {.entry = "starfield_layer", .textures = {{.index = 1, .texture = colors}}},
                harness.upload(std::views::single(layer(0U))),
                harness.upload(std::views::single(layer(1U))));
        });
    });
}

[[gnu::aligned(128)]] auto mosaic_sites_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Mosaic_sites settings{.pitch = 24.0F, .cells = voronoi_sites, .seed = default_seed(0U), .finish = {}};
    const auto fine_cells = [size = settings.pitch / 4.0F](
                                std::uint32_t pixels) { return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / size), 1.0F, static_cast<float>(pixels))); };
    const auto site_cells = [&settings](std::uint32_t pixels) { return static_cast<std::uint32_t>(std::ceil(static_cast<float>(pixels) / settings.pitch)) + 4U; };
    const Extent fine{.width = fine_cells(extent.width), .height = fine_cells(extent.height)};
    const Extent sites{.width = site_cells(extent.width), .height = site_cells(extent.height)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> record, id<MTLTexture> grout, id<MTLTexture> means, id<MTLTexture> site_means, id<MTLTexture> output, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        kernel({.entry = "cell_means"}, fine, means, {source}),
                        kernel({.entry = "mosaic_site_means"}, sites, site_means, {source, means}, {record}),
                        kernel({.entry = "mosaic_sites"}, extent, output, {source, site_means, grout}, {record})
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = ((extent.pixels() * 3U) + (fine.pixels() * 2U) + (sites.pixels() * 2U)) * texel_bytes,
                    .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(settings)),
            texels_of(harness, MTLSizeMake(1U, 1U, 1U), std::to_array({std::array{0.0F, 0.0F, 0.0F, 1.0F}})),
            plane_of(harness, fine, MTLPixelFormatRGBA32Float),
            plane_of(harness, sites, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto halftone_plates_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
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
            .center_offset = {}
        };
        return lift(
            [&](id<MTLBuffer> record, id<MTLTexture> inks) {
                return filter_of(harness, extent, {.entry = "halftone_plates", .buffers = {{.index = 0, .buffer = record}}, .textures = {{.index = 2, .texture = inks}}});
            },
            harness.upload(std::views::single(settings)),
            ramp_of(harness, 2U, 0U));
    });
}

[[gnu::aligned(128)]] auto glyph_tiles_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr std::uint32_t glyph_side = 16U;
    constexpr Extent atlas_cells{.width = 8U, .height = 8U};
    const Extent atlas_extent{.width = atlas_cells.width * glyph_side, .height = atlas_cells.height * glyph_side};
    const Extent cells{.width = std::max(1U, extent.width / glyph_side), .height = std::max(1U, extent.height / glyph_side)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Glyph_tiles settings{
            .luminance = rec709_luminance, .coloring = glyph_coloring_code_input, .saturation = 0.85F, .jitter = 0.1F, .side = glyph_side, .seed = default_seed(0U), .alignment = {}
        };
        return lift(
            [&](id<MTLBuffer> record,
                id<MTLTexture> atlas,
                id<MTLTexture> atlas_means,
                id<MTLTexture> ranks,
                id<MTLTexture> means,
                id<MTLTexture> colors,
                id<MTLTexture> output,
                id<MTLTexture> first,
                id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                    return {
                        Dispatch{.entry = "cell_means", .grid = cells.size(), .textures = {{.index = 0, .texture = means}, {.index = 1, .texture = source}}},
                        Dispatch{.entry = "cell_means", .grid = atlas_cells.size(), .textures = {{.index = 0, .texture = atlas_means}, {.index = 1, .texture = atlas}}},
                        Dispatch{.entry = "glyph_ranks", .grid = MTLSizeMake(atlas_cells.pixels(), 1U, 1U), .textures = {{.index = 0, .texture = ranks}, {.index = 1, .texture = atlas_means}}},
                        Dispatch{
                            .entry = "glyph_tiles",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = record}},
                            .textures = {
                                {.index = 0, .texture = output},
                                {.index = 1, .texture = source},
                                {.index = 2, .texture = atlas},
                                {.index = 3, .texture = means},
                                {.index = 4, .texture = ranks},
                                {.index = 5, .texture = colors}
                            }
                        }
                    };
                };
                return Gpu_workload{.frames = {frame(first), frame(second)}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes * 3U, .complexity = extent.pixels()};
            },
            harness.upload(std::views::single(settings)),
            image_of(harness, atlas_extent, 2U),
            plane_of(harness, atlas_cells, MTLPixelFormatRGBA32Float),
            plane_of(harness, {.width = static_cast<std::uint32_t>(atlas_cells.pixels()), .height = 1U}, MTLPixelFormatRGBA32Float),
            plane_of(harness, cells, MTLPixelFormatRGBA32Float),
            ramp_of(harness, 2U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

[[gnu::aligned(128)]] auto focus_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Field_program program = field_program_of(static_cast<std::uint32_t>(state.range(2)));
    const auto record = [&program](float feather, float cap) { return record_bytes(metal_focus_parameters{.program = program.layout, .feather = feather, .power = 2, .cap = cap}, program.steps); };
    const std::array records{record(64.0F, 32.0F), record(96.0F, 40.0F)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto upload = [&harness](std::span<const std::byte> bytes) { return harness.upload(bytes.subspan(sizeof(metal_step_header))); };
        return harness.upload(std::views::single(metal_grid_origin{})).and_then([&](id<MTLBuffer> origin) {
            return generator_of(harness, extent, {.entry = "focus", .buffers = {{.index = 1, .buffer = origin}}}, upload(records[0]), upload(records[1]), program.layout.count);
        });
    });
}

[[gnu::aligned(128)]] auto noise_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Noise_row& row) -> void {
    const Extent extent = extent_of(state);
    const auto octaves = row.octaves ? static_cast<std::size_t>(state.range(2)) : 1U;
    const auto settings = [&](std::uint32_t frame) {
        return metal_noise_parameters{
            .source = std::invoke(
                [&](metal_noise_source_parameters source) {
                    source.octaves.detail = static_cast<float>(octaves);
                    return source;
                },
                default_noise(row.basis)),
            .frame = {.rows = {{1.0F / 128.0F, 0.0F}, {0.0F, 1.0F / 128.0F}, {0.75F * static_cast<float>(frame), -0.5F * static_cast<float>(frame)}}},
            .seed = default_seed(frame),
            .fourth_coordinate = 0.0F
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return harness.upload(std::views::single(metal_grid_origin{})).and_then([&](id<MTLBuffer> origin) {
            return generator_of(harness,
                extent,
                {.entry = "noise", .buffers = {{.index = 1, .buffer = origin}}},
                harness.upload(std::views::single(settings(0U))),
                harness.upload(std::views::single(settings(1U))),
                octaves);
        });
    });
}

[[gnu::aligned(128)]] auto particle_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr auto lattices = particle_lattices();
    constexpr std::uint32_t lattice_candidates = std::ranges::fold_left(lattices | std::views::transform(&Lattice::candidates), 0U, std::plus{});
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    constexpr std::uint32_t band = 64U;
    const Extent candidates{.width = lattice_candidates, .height = 1U + ((extent.height - 1U) / band)};
    const Extent field_extent{.width = lattice_candidates, .height = 5U * candidates.height};
    const Extent sorted{.width = std::bit_ceil(lattice_candidates), .height = candidates.height};
    const auto stages = sort_network_of(lattice_candidates);
    const auto lattice_entries = lattices | std::views::transform(&Lattice::entries) | std::views::join | std::ranges::to<std::vector>();
    const auto layer = [](std::uint32_t frame) {
        return Particle_layer{
            .wind = default_noise(),
            .glint = glint_noise,
            .elements =
                {.density = uniform_varying(0.65F),
                    .size = uniform_varying(0.007F),
                    .gain = uniform_varying(0.7F),
                    .seed = default_seed(frame),
                    .spacing = 0.08F,
                    .evenness = 0.0F,
                    .growth = 1.0F,
                    .rise = 0.5F,
                    .lifetime = 0.0F,
                    .onset = 0.5F,
                    .time = 1.0F + (0.5F * static_cast<float>(frame)),
                    .zoom = 0.0F,
                    .parallax = 0.0F,
                    .fade = 0.0F,
                    .levels = 1U,
                    .flying = 0U,
                    .travel = {}},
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
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> dust_a,
                id<MTLBuffer> dust_b,
                id<MTLBuffer> layer_a,
                id<MTLBuffer> layer_b,
                id<MTLBuffer> origin,
                id<MTLBuffer> network,
                id<MTLTexture> lattice,
                id<MTLTexture> colors,
                id<MTLTexture> shutter,
                id<MTLTexture> quadrature,
                id<MTLTexture> field,
                id<MTLTexture> motes,
                id<MTLTexture> even,
                id<MTLTexture> odd,
                id<MTLTexture> output) {
                const std::array pair{even, odd};
                const auto frame = [&](id<MTLBuffer> dust, id<MTLBuffer> record) {
                    const Dispatch placed{
                        .entry = "dust_field",
                        .grid = candidates.size(),
                        .buffers = {{.index = 0, .buffer = dust}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = field}, {.index = 1, .texture = lattice}}
                    };
                    const Dispatch bounds{
                        .entry = "dust_order", .grid = candidates.size(), .buffers = {{.index = 1, .buffer = origin}}, .textures = {{.index = 0, .texture = motes}, {.index = 1, .texture = field}}
                    };
                    const Dispatch drawn{
                        .entry = "particle_layer",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = origin}},
                        .textures = {
                            {.index = 0, .texture = output},
                            {.index = 1, .texture = pair[(stages.size() - 1U) % 2U]},
                            {.index = 2, .texture = colors},
                            {.index = 3, .texture = field},
                            {.index = 4, .texture = shutter},
                            {.index = 5, .texture = quadrature}
                        }
                    };
                    return std::views::concat(std::views::single(placed), std::views::single(bounds), row_sort_passes(sorted, network, stages.size(), motes, pair), std::views::single(drawn))
                           | std::ranges::to<std::vector<Step>>();
                };
                return Gpu_workload{
                    .frames = {frame(dust_a, layer_a), frame(dust_b, layer_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels() * samples
                };
            },
            harness.upload(std::views::single(Dust_field{.particles = layer(0U), .width = extent.width, .height = extent.height})),
            harness.upload(std::views::single(Dust_field{.particles = layer(1U), .width = extent.width, .height = extent.height})),
            harness.upload(std::views::single(layer(0U))),
            harness.upload(std::views::single(layer(1U))),
            harness.upload(std::views::single(metal_grid_origin{})),
            harness.upload(stages),
            texels_of(harness, MTLSizeMake(lattice_entries.size(), 1U, 1U), lattice_entries),
            ramp_of(harness, 24U, 0U),
            shutter_of(harness, samples),
            quadrature_rule_of(harness),
            plane_of(harness, field_extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, candidates, MTLPixelFormatRGBA32Float),
            plane_of(harness, sorted, MTLPixelFormatRGBA32Float),
            plane_of(harness, sorted, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float));
    });
}

[[gnu::aligned(128)]] auto ramp_gradient_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Ramp_gradient gradient{
        .frame = {.rows = {{1.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 1.0F / static_cast<float>(extent.height)}, {-0.5F, -0.5F}}},
        .extent = {1.0F, 1.0F},
        .kind = gradient_kind_code_radial
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> opening,
                id<MTLBuffer> closing,
                id<MTLBuffer> exclusive,
                id<MTLBuffer> inclusive,
                id<MTLBuffer> record,
                id<MTLTexture> colors,
                id<MTLTexture> bins,
                id<MTLTexture> within,
                id<MTLTexture> totals,
                id<MTLTexture> groups,
                id<MTLTexture> output) {
                const auto scan = [](id<MTLTexture> source, id<MTLTexture> target, id<MTLBuffer> inclusion, Extent span) {
                    return Dispatch{
                        .entry = "image_row_prefix",
                        .grid = span.size(),
                        .buffers = {{.index = 0, .buffer = inclusion}},
                        .textures = {{.index = 0, .texture = target}, {.index = 1, .texture = source}},
                        .threadgroup = MTLSizeMake(span.width, 1U, 1U)
                    };
                };
                const auto frame = [&](id<MTLBuffer> binning) -> std::vector<Step> {
                    return {
                        Dispatch{
                            .entry = "ramp_bins",
                            .grid = ramp_bin_extent.size(),
                            .buffers = {{.index = 0, .buffer = binning}},
                            .textures = {{.index = 0, .texture = bins}, {.index = 1, .texture = colors}}
                        },
                        scan(bins, within, exclusive, ramp_bin_extent),
                        Dispatch{
                            .entry = "ramp_totals", .grid = ramp_block_extent.size(), .textures = {{.index = 0, .texture = totals}, {.index = 1, .texture = bins}, {.index = 2, .texture = within}}
                        },
                        scan(totals, groups, inclusive, ramp_block_extent),
                        Dispatch{
                            .entry = "ramp_gradient",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = record}},
                            .textures = {
                                {.index = 0, .texture = output}, {.index = 1, .texture = bins}, {.index = 2, .texture = within}, {.index = 3, .texture = totals}, {.index = 4, .texture = groups}
                            }
                        }
                    };
                };
                return Gpu_workload{.frames = {frame(opening), frame(closing)}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes, .complexity = extent.pixels()};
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
    });
}

[[gnu::aligned(128)]] auto bolt_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr Extent paths_extent{.width = (1U << bolt_limit_levels) + 1U, .height = 8U};
    const metal_packed_float3x2 centered_frame{.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}};
    const auto path = [](float clock) {
        return Bolt_path{
            .length = 0.8F,
            .thickness = 0.015F,
            .displacement = 0.25F,
            .reach = 0.35F,
            .spread = 0.65F,
            .taper = 0.7F,
            .clock = clock,
            .depth = 2,
            .seed = default_seed(0U),
            .roughness = 0.0F,
            .chance = 1.0F
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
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
            [&](id<MTLBuffer> opening, id<MTLBuffer> closing, id<MTLBuffer> field, id<MTLBuffer> shape, id<MTLTexture> colors, id<MTLTexture> paths, id<MTLTexture> distances, id<MTLTexture> output) {
                const auto frame = [&](id<MTLBuffer> walk) -> std::vector<Step> {
                    return {
                        Dispatch{.entry = "bolt_path", .grid = paths_extent.size(), .buffers = {{.index = 0, .buffer = walk}}, .textures = {{.index = 0, .texture = paths}}},
                        Dispatch{
                            .entry = "bolt_field", .grid = extent.size(), .buffers = {{.index = 0, .buffer = field}}, .textures = {{.index = 0, .texture = distances}, {.index = 1, .texture = paths}}
                        },
                        Dispatch{
                            .entry = "shape_layer",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = shape}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = distances}, {.index = 2, .texture = colors}}
                        }
                    };
                };
                return Gpu_workload{
                    .frames = {frame(opening), frame(closing)}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes * 3U, .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(path(0.5F))),
            harness.upload(std::views::single(path(1.5F))),
            harness.upload(std::views::single(Bolt_field{.frame = centered_frame, .reach = 0.35F, .gain = 1.0F})),
            harness.upload(std::views::single(paint)),
            ramp_of(harness, 2U, 0U),
            plane_of(harness, paths_extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float));
    });
}

[[gnu::aligned(128)]] auto noise_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto layer = [&extent](std::uint32_t frame) {
        return Noise_layer{
            .noise = default_noise(),
            .warp_basis = default_noise(),
            .frame = {.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}},
            .seed = default_seed(frame),
            .colors = 32U,
            .warp = 0.25F,
            .has_vortex_shape = 1U,
            .arms = 3,
            .twist = 1.2F,
            .radius = 0.9F,
            .tunnel = 0.4F,
            .turns = 0.2F + (0.5F * static_cast<float>(frame)),
            .envelope_reciprocal = {1.0F, 1.0F},
            .has_extinction = 1U,
            .extinction = 1.4F,
            .contrast = 1.0F,
            .flame = {0.0F, 0.0F},
            .lean = 0.0F,
            .flicker = 0.0F,
            .lighting = {0.0F, 0.0F},
            .shadow = 0.0F,
            .bank = 0.0F,
            .within = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}},
            .sparks = {},
            .leaks = {}
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return ramp_of(harness, 32U, 0U).and_then([&](id<MTLTexture> colors) {
            return generator_of(
                harness, extent, {.entry = "noise_layer", .textures = {{.index = 1, .texture = colors}}}, harness.upload(std::views::single(layer(0U))), harness.upload(std::views::single(layer(1U))));
        });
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
    sized(*benchmark::RegisterBenchmark("imaging/procedural/fog_layer", fog_layer_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/starfield_layer", starfield_layer_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/mosaic_sites", mosaic_sites_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/halftone_plates", halftone_plates_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/glyph_tiles", glyph_tiles_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/focus", focus_case, context), resolutions, Parameter{.name = "shapes", .values = program_shapes});
    std::ranges::for_each(noise_rows, [&](const Noise_row& row) {
        auto& registered = *benchmark::RegisterBenchmark(std::format("imaging/procedural/noise/{}", row.name), noise_case, context, row);
        row.octaves ? sized(registered, resolutions, Parameter{.name = "octaves", .values = octave_counts}) : sized(registered, resolutions);
    });
    sized(*benchmark::RegisterBenchmark("imaging/procedural/particle_layer", particle_layer_case, context), resolutions, Parameter{.name = "samples", .values = shutter_samples});
    sized(*benchmark::RegisterBenchmark("imaging/procedural/ramp_gradient", ramp_gradient_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/bolt", bolt_case, context), resolutions);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/noise_layer", noise_layer_case, context), resolutions);
}

}
