#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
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

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/optics/maps.h"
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

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;

// --- [MODELS] --------------------------------------------------------------------------

struct Noise_row {
    std::string_view name;
    rasm_metal_noise_basis_code basis;
    bool octaves;
};

struct Relief_row {
    std::string_view name;
    auto (*upload)(const Compute_harness&, const Surface_parameters&) -> std::expected<id<MTLBuffer>, Compute_error> = &uploaded_value<Surface_parameters>;
};

struct Ramp_row {
    std::string_view entry;
    rasm_metal_wave_profile_code profile;
    auto (*settings)(const Compute_harness&, Extent) -> std::expected<id<MTLBuffer>, Compute_error>;
};

struct Lattice {
    float spacing;
    float first_column;
    std::uint32_t columns;
    std::uint32_t rows;
    std::array<float, 4> travel;
    std::array<float, 3> slice;

    constexpr auto candidates() const noexcept -> std::uint32_t { return columns * rows; }

    constexpr auto entries() const noexcept -> std::array<std::array<float, 4>, 3> {
        return {std::array{spacing, first_column, static_cast<float>(columns), static_cast<float>(rows)}, travel, std::array{slice[0], slice[1], slice[2], 0.0F}};
    }
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array noise_rows{
    Noise_row{.name = "perlin", .basis = rasm_metal_noise_basis_code_perlin, .octaves = true},
    Noise_row{.name = "voronoi", .basis = rasm_metal_noise_basis_code_voronoi, .octaves = true},
    Noise_row{.name = "wave", .basis = rasm_metal_noise_basis_code_wave, .octaves = true},
    Noise_row{.name = "gabor", .basis = rasm_metal_noise_basis_code_gabor, .octaves = false},
    Noise_row{.name = "magic", .basis = rasm_metal_noise_basis_code_magic, .octaves = false},
    Noise_row{.name = "white", .basis = rasm_metal_noise_basis_code_white, .octaves = false},
};

constexpr std::array relief_rows{
    Relief_row{
        .name = "raindrops",
        .upload =
            [](const Compute_harness& harness, const Surface_parameters& base) static {
                return uploaded_value(harness,
                    Surface_raindrops_parameters{
                        .surface = base,
                        .density = 0.55F,
                        .size = 0.6F,
                        .variation = 0.35F,
                        .softness = 0.25F,
                        .lens = 0.8F,
                        .trails = 0.5F,
                        .direction = 0.0F,
                        .fall = 0.4F,
                    });
            },
    },
    Relief_row{.name = "blocks"},
    Relief_row{.name = "canvas"},
    Relief_row{
        .name = "frosted",
        .upload =
            [](const Compute_harness& harness, const Surface_parameters& base) static {
                return uploaded_value(harness, Surface_frosted_parameters{.surface = base, .octaves = {.detail = 4.0F, .roughness = 0.55F, .lacunarity = 2.0F}});
            },
    },
    Relief_row{.name = "tiny_lens"},
};

constexpr std::array ramp_rows{
    Ramp_row{
        .entry = "ramp_gradient",
        .profile = rasm_metal_wave_profile_code_saw,
        .settings =
            [](const Compute_harness& harness, Extent extent) static {
                return uploaded_value(harness,
                    Ramp_gradient{
                        .frame = {.rows = {{1.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 1.0F / static_cast<float>(extent.height)}, {-0.5F, -0.5F}}},
                        .extent = {1.0F, 1.0F},
                        .kind = gradient_kind_code_radial,
                    });
            },
    },
    Ramp_row{
        .entry = "stripe_layer",
        .profile = rasm_metal_wave_profile_code_sine,
        .settings =
            [](const Compute_harness& harness, Extent extent) static {
                return uploaded_value(harness,
                    Stripe_layer{
                        .frame = {.rows = {{1.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 1.0F / static_cast<float>(extent.height)}, {0.0F, 0.0F}}},
                        .bend = {1.0F, 0.25F},
                        .wavelength = 0.12F,
                        .start = 0.0F,
                    });
            },
    },
};

constexpr std::array lattices{
    Lattice{.spacing = 0.08F, .first_column = -8.0F, .columns = 16U, .rows = 2U, .travel = {0.0F, 0.0F, 0.0F, 0.0F}, .slice = {0.0F, 0.0F, 0.5F}},
    Lattice{.spacing = 0.12F, .first_column = -6.0F, .columns = 12U, .rows = 2U, .travel = {0.1F, -0.05F, 0.02F, 0.01F}, .slice = {0.0F, 0.5F, 0.5F}},
};

constexpr std::uint32_t lattice_candidates = std::ranges::fold_left(lattices | std::views::transform(&Lattice::candidates), 0U, std::plus{});
constexpr std::array<std::int64_t, 2> octave_counts{1, 4};
constexpr std::array<std::int64_t, 2> shutter_samples{1, 4};
constexpr std::array<std::int64_t, 2> program_shapes{4, 16};
constexpr Extent ramp_bin_extent{.width = 64U, .height = 64U};
constexpr Extent ramp_block_extent{.width = 8U, .height = 8U};
constexpr rasm_metal_packed_float3x2 lattice_frame{.rows = {{1.0F / 256.0F, 0.0F}, {0.0F, 1.0F / 256.0F}, {0.0F, 0.0F}}};
constexpr rasm_metal_iris_parameters disc_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.8F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};
constexpr rasm_metal_noise_source_parameters glint_noise = [] {
    rasm_metal_noise_source_parameters source = default_noise();
    source.dimensions = 4;
    return source;
}();
constexpr rasm_metal_noise_source_parameters voronoi_sites{
    .scale_x = 1.0F,
    .scale_y = 1.0F,
    .drift_x = 0.0F,
    .drift_y = 0.0F,
    .evolution = 0.0F,
    .octaves = {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F},
    .distortion = 0.0F,
    .dimensions = 2,
    .basis = rasm_metal_noise_basis_code_voronoi,
    .perlin = {},
    .voronoi = {.feature = rasm_metal_voronoi_feature_code_f1, .exponent = 2.0F, .randomness = 1.0F, .smoothness = 0.0F},
    .gabor = {},
    .magic = {},
    .wave = {},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shutter_of(const Compute_harness& harness, std::uint32_t count) -> std::expected<id<MTLTexture>, Compute_error> {
    const auto entries = std::views::indices(count) | std::views::transform([count](std::uint32_t idx) {
        return std::array{(static_cast<float>(idx) + 0.5F) / static_cast<float>(count), 1.0F / static_cast<float>(count), 0.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(count, 1U, 1U), entries);
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto fog_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Fog_layer settings{
            .lens = default_projection(extent),
            .noise = default_noise(),
            .frame = lattice_frame,
            .seed = default_seed(0U),
            .start = 0.5F,
            .extinction = 0.18F,
            .cutoff = 40.0F,
            .variation = 0.45F,
        };
        return joined(uploaded_value(harness, settings),
            ramp_of(harness, 32U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [record, colors, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> depth) {
                    return Dispatch{
                        .entry = "fog_layer",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = record}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = colors}, {.index = 2, .texture = depth}},
                    };
                };
                return Gpu_workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto starfield_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto layer = [](std::uint32_t frame) {
        return Starfield_layer{
            .stars = default_noise(rasm_metal_noise_basis_code_voronoi),
            .glint = glint_noise,
            .nebula = default_noise(),
            .frame = lattice_frame,
            .seed = default_seed(frame),
            .star_colors = 16U,
            .star_frequency = 12.0F,
            .star_falloff = 14.0F,
            .star_gain = 1.6F,
            .twinkle = 0.35F,
            .twinkle_phase = 0.25F + (1.5F * static_cast<float>(frame)),
            .nebula_density = 0.65F,
            .nebula_gain = 0.45F,
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return ramp_of(harness, 32U, 0U).and_then([&](id<MTLTexture> colors) {
            return generator_of(harness, extent, {.entry = "starfield_layer", .textures = {{.index = 1, .texture = colors}}}, uploaded_value(harness, layer(0U)), uploaded_value(harness, layer(1U)));
        });
    });
}

[[gnu::aligned(128)]] auto mosaic_cells_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent cells{.width = std::max(1U, extent.width / 16U), .height = std::max(1U, extent.height / 16U)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(plane_of(harness, cells, MTLPixelFormatRGBA32Float), plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U), image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [means, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::ranges::range_value_t<decltype(Gpu_workload::frames)> {
                    return {
                        Dispatch{.entry = "cell_means", .grid = cells.size(), .textures = {{.index = 0, .texture = means}, {.index = 1, .texture = source}}},
                        Dispatch{.entry = "mosaic_cells", .grid = extent.size(), .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = means}}},
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 3U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto mosaic_sites_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return uploaded_value(harness, Mosaic_sites{.pitch = 24.0F, .cells = voronoi_sites, .seed = default_seed(0U)}).and_then([&](id<MTLBuffer> record) {
            return filter_of(harness, extent, {.entry = "mosaic_sites", .buffers = {{.index = 0, .buffer = record}}});
        });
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
            .spot = rasm_metal_spot_function_code_round,
            .separation = separation_code_process,
        };
        return joined(uploaded_value(harness, settings), ramp_of(harness, 2U, 0U)).and_then([&](const auto& held) {
            const auto& [record, inks] = held;
            return filter_of(harness, extent, {.entry = "halftone_plates", .buffers = {{.index = 0, .buffer = record}}, .textures = {{.index = 2, .texture = inks}}});
        });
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
            .luminance = rec709_luminance,
            .coloring = glyph_coloring_code_input,
            .saturation = 0.85F,
            .jitter = 0.1F,
            .side = glyph_side,
            .seed = default_seed(0U),
        };
        return joined(uploaded_value(harness, settings),
            image_of(harness, atlas_extent, 2U),
            plane_of(harness, atlas_cells, MTLPixelFormatRGBA32Float),
            plane_of(harness, {.width = static_cast<std::uint32_t>(atlas_cells.pixels()), .height = 1U}, MTLPixelFormatRGBA32Float),
            plane_of(harness, cells, MTLPixelFormatRGBA32Float),
            ramp_of(harness, 2U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [record, atlas, atlas_means, ranks, means, colors, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::ranges::range_value_t<decltype(Gpu_workload::frames)> {
                    return {
                        Dispatch{.entry = "cell_means", .grid = cells.size(), .textures = {{.index = 0, .texture = means}, {.index = 1, .texture = source}}},
                        Dispatch{.entry = "cell_means", .grid = atlas_cells.size(), .textures = {{.index = 0, .texture = atlas_means}, {.index = 1, .texture = atlas}}},
                        Dispatch{.entry = "glyph_ranks", .grid = MTLSizeMake(atlas_cells.pixels(), 1U, 1U), .textures = {{.index = 0, .texture = ranks}, {.index = 1, .texture = atlas_means}}},
                        Dispatch{
                            .entry = "glyph_tiles",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = record}},
                            .textures =
                                {
                                    {.index = 0, .texture = output},
                                    {.index = 1, .texture = source},
                                    {.index = 2, .texture = atlas},
                                    {.index = 3, .texture = means},
                                    {.index = 4, .texture = ranks},
                                    {.index = 5, .texture = colors},
                                },
                        },
                    };
                };
                return Gpu_workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 3U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto focus_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Field_program program = field_program_of(static_cast<std::uint32_t>(state.range(2)));
    const auto record = [&program](
                            float feather, float cap) { return record_bytes(rasm_metal_focus_parameters{.program = program.layout, .feather = feather, .power = 2, .cap = cap}, program.steps); };
    const std::array records{record(64.0F, 32.0F), record(96.0F, 40.0F)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto upload = [&harness](std::span<const std::byte> bytes) { return uploaded(harness, bytes.subspan(sizeof(rasm_metal_step_header))); };
        return uploaded_value(harness, rasm_metal_grid_origin{}).and_then([&](id<MTLBuffer> origin) {
            return generator_of(harness, extent, {.entry = "focus", .buffers = {{.index = 1, .buffer = origin}}}, upload(records[0]), upload(records[1]), program.layout.count);
        });
    });
}

[[gnu::aligned(128)]] auto normals_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto settings = [&harness](std::uint32_t frame) { return uploaded_value(harness, rasm_metal_normals_parameters{.seed = default_seed(frame), .has_lines = 0U, .lines = 0}); };
        return generator_of(harness, extent, {.entry = "normals"}, settings(0U), settings(1U));
    });
}

[[gnu::aligned(128)]] auto tiled_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr Extent tile{.width = 64U, .height = 64U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(image_of(harness, tile, 0U), image_of(harness, tile, 1U)).and_then([&](const auto& held) {
            const auto& [first, second] = held;
            const auto settings = [&harness](id<MTLTexture> _Nonnull source) {
                return uploaded_value(harness, rasm_metal_tiled_parameters{.tile = table_handle(source), .frame = identity_frame(), .has_seed = 1U, .seed = default_seed(0U)});
            };
            return generator_of(harness, extent, {.entry = "tiled", .indirect_resources = {first, second}}, settings(first), settings(second));
        });
    });
}

[[gnu::aligned(128)]] auto noise_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Noise_row& row) -> void {
    const Extent extent = extent_of(state);
    const auto octaves = row.octaves ? static_cast<std::size_t>(state.range(2)) : 1U;
    const auto settings = [&](std::uint32_t frame) {
        return rasm_metal_noise_parameters{
            .source = std::invoke(
                [&](rasm_metal_noise_source_parameters source) {
                    source.octaves.detail = row.octaves ? static_cast<float>(octaves) : source.octaves.detail;
                    return source;
                },
                default_noise(row.basis)),
            .frame = {.rows = {{1.0F / 128.0F, 0.0F}, {0.0F, 1.0F / 128.0F}, {0.75F * static_cast<float>(frame), -0.5F * static_cast<float>(frame)}}},
            .seed = default_seed(frame),
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return generator_of(harness, extent, {.entry = "noise"}, uploaded_value(harness, settings(0U)), uploaded_value(harness, settings(1U)), octaves);
    });
}

[[gnu::aligned(128)]] auto particle_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    constexpr std::uint32_t band = 64U;
    const Extent candidates{.width = lattice_candidates, .height = 1U + ((extent.height - 1U) / band)};
    const Extent sorted{.width = std::bit_ceil(lattice_candidates), .height = candidates.height};
    const auto stages = sort_network_of(lattice_candidates);
    const auto lattice_entries = lattices | std::views::transform(&Lattice::entries) | std::views::join | std::ranges::to<std::vector>();
    const auto layer = [](std::uint32_t frame) {
        return Particle_layer{
            .wind = default_noise(),
            .glint = glint_noise,
            .cells = {.spacing = 0.08F, .density = 0.65F, .size = 0.14F, .variation = 0.4F, .spread = 0.5F, .softness = 0.3F, .randomness = 0.8F, .largest = 1.2F, .disc = disc_iris},
            .seed = default_seed(frame),
            .velocity = {0.08F, -0.04F},
            .time = 1.0F + (0.5F * static_cast<float>(frame)),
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
            .band = band,
            .covering = 1U,
            .colors_count = 8U,
            .coating_count = 8U,
            .glow_count = 8U,
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Dust_field{.particles = layer(0U), .width = extent.width, .height = extent.height}),
            uploaded_value(harness, Dust_field{.particles = layer(1U), .width = extent.width, .height = extent.height}),
            uploaded_value(harness, layer(0U)),
            uploaded_value(harness, layer(1U)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, stages),
            texels_of(harness, MTLSizeMake(lattice_entries.size(), 1U, 1U), lattice_entries),
            ramp_of(harness, 24U, 0U),
            shutter_of(harness, samples),
            quadrature_rule_of(harness),
            plane_of(harness, candidates, MTLPixelFormatRGBA32Float),
            plane_of(harness, sorted, MTLPixelFormatRGBA32Float),
            plane_of(harness, sorted, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [dust_a, dust_b, layer_a, layer_b, origin, network, lattice, colors, shutter, quadrature, motes, even, odd, output] = held;
                const std::array pair{even, odd};
                const auto frame = [&](id<MTLBuffer> dust, id<MTLBuffer> record) {
                    return std::views::indices(stages.size() + 2U)
                           | std::views::transform([&](std::size_t pass) -> std::ranges::range_value_t<std::ranges::range_value_t<decltype(Gpu_workload::frames)>> {
                                 return pass == 0U ? Dispatch{
                                                         .entry = "dust_field",
                                                         .grid = candidates.size(),
                                                         .buffers = {{.index = 0, .buffer = dust}, {.index = 1, .buffer = origin}},
                                                         .textures = {{.index = 0, .texture = motes}, {.index = 1, .texture = lattice}},
                                                     }
                                        : pass <= stages.size() ? Dispatch{
                                                                      .entry = "image_row_sort",
                                                                      .grid = sorted.size(),
                                                                      .buffers = {{.index = 0, .buffer = network, .offset = (pass - 1U) * sizeof(Row_sort_stage)}},
                                                                      .textures = {{.index = 0, .texture = pair[(pass - 1U) % 2U]}, {.index = 1, .texture = pass == 1U ? motes : pair[pass % 2U]}},
                                                                      .threadgroup = sort_group_of(lattice_candidates),
                                                                  }
                                                                : Dispatch{
                                                                      .entry = "particle_layer",
                                                                      .grid = extent.size(),
                                                                      .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = origin}},
                                                                      .textures =
                                                                          {
                                                                              {.index = 0, .texture = output},
                                                                              {.index = 1, .texture = pair[(stages.size() - 1U) % 2U]},
                                                                              {.index = 2, .texture = colors},
                                                                              {.index = 3, .texture = lattice},
                                                                              {.index = 4, .texture = shutter},
                                                                              {.index = 5, .texture = quadrature},
                                                                          },
                                                                  };
                             })
                           | std::ranges::to<std::vector>();
                };
                return Gpu_workload{
                    .frames = {frame(dust_a, layer_a), frame(dust_b, layer_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels() * samples,
                };
            });
    });
}

[[gnu::aligned(128)]] auto ramp_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Ramp_row& row) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Ramp_bins{.profile = row.profile, .offset = 0.0F}),
            uploaded_value(harness, Ramp_bins{.profile = row.profile, .offset = 0.25F}),
            uploaded_value(harness, std::uint32_t{0U}),
            uploaded_value(harness, std::uint32_t{1U}),
            row.settings(harness, extent),
            ramp_of(harness, 32U, 0U),
            plane_of(harness, ramp_bin_extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, ramp_bin_extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, ramp_block_extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, ramp_block_extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [opening, closing, exclusive, inclusive, record, colors, bins, within, totals, groups, output] = held;
                const auto scan = [](id<MTLTexture> source, id<MTLTexture> target, id<MTLBuffer> inclusion, Extent span) {
                    return Dispatch{
                        .entry = "image_row_prefix",
                        .grid = span.size(),
                        .buffers = {{.index = 0, .buffer = inclusion}},
                        .textures = {{.index = 0, .texture = target}, {.index = 1, .texture = source}},
                        .threadgroup = MTLSizeMake(span.width, 1U, 1U),
                    };
                };
                const auto frame = [&](id<MTLBuffer> binning) -> std::ranges::range_value_t<decltype(Gpu_workload::frames)> {
                    return {
                        Dispatch{
                            .entry = "ramp_bins",
                            .grid = ramp_bin_extent.size(),
                            .buffers = {{.index = 0, .buffer = binning}},
                            .textures = {{.index = 0, .texture = bins}, {.index = 1, .texture = colors}},
                        },
                        scan(bins, within, exclusive, ramp_bin_extent),
                        Dispatch{
                            .entry = "ramp_totals",
                            .grid = ramp_block_extent.size(),
                            .textures = {{.index = 0, .texture = totals}, {.index = 1, .texture = bins}, {.index = 2, .texture = within}},
                        },
                        scan(totals, groups, inclusive, ramp_block_extent),
                        Dispatch{
                            .entry = std::string{row.entry},
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = record}},
                            .textures =
                                {
                                    {.index = 0, .texture = output},
                                    {.index = 1, .texture = bins},
                                    {.index = 2, .texture = within},
                                    {.index = 3, .texture = totals},
                                    {.index = 4, .texture = groups},
                                },
                        },
                    };
                };
                return Gpu_workload{
                    .frames = {frame(opening), frame(closing)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto corner_colors_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(ramp_of(harness, 4U, 0U), ramp_of(harness, 4U, 1U), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [first, second, output] = held;
            const auto frame = [&](id<MTLTexture> corners) {
                return Dispatch{.entry = "corner_colors", .grid = extent.size(), .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = corners}}};
            };
            return Gpu_workload{
                .frames = {{frame(first)}, {frame(second)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
        });
    });
}

[[gnu::aligned(128)]] auto grid_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto layer = [](std::uint32_t frame) {
        return Grid_layer{
            .frame = {.rows = {{1.0F / 64.0F, 0.0F}, {0.0F, 1.0F / 64.0F}, {0.0F, 0.0F}}},
            .seed = default_seed(frame),
            .pattern = grid_pattern_code_brick,
            .row_height = 1.0F,
            .brick_width = 2.0F,
            .offset = 0.5F,
            .offset_frequency = 2,
            .squash = 1.0F,
            .squash_frequency = 2,
            .mortar_size = 0.06F,
            .band = 0.03F,
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return ramp_of(harness, 3U, 0U).and_then([&](id<MTLTexture> colors) {
            return generator_of(harness, extent, {.entry = "grid_layer", .textures = {{.index = 1, .texture = colors}}}, uploaded_value(harness, layer(0U)), uploaded_value(harness, layer(1U)));
        });
    });
}

[[gnu::aligned(128)]] auto relief_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Relief_row& row) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Surface_parameters opening{.scale = 0.06F, .time = 1.0F, .seed = default_seed(0U)};
        const Surface_parameters closing{.scale = 0.08F, .time = 2.5F, .seed = default_seed(1U)};
        return generator_of(harness, extent, {.entry = std::format("surface_{}", row.name)}, row.upload(harness, opening), row.upload(harness, closing));
    });
}

[[gnu::aligned(128)]] auto bolt_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr Extent paths_extent{.width = (1U << bolt_limit_levels) + 1U, .height = 8U};
    const rasm_metal_packed_float3x2 centered_frame{.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}};
    const auto path = [](float clock) {
        return Bolt_path{.length = 0.8F, .thickness = 0.015F, .displacement = 0.25F, .reach = 0.35F, .spread = 0.65F, .taper = 0.7F, .clock = clock, .depth = 2, .seed = default_seed(0U)};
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
        };
        return joined(uploaded_value(harness, path(0.5F)),
            uploaded_value(harness, path(1.5F)),
            uploaded_value(harness, Bolt_field{.frame = centered_frame}),
            uploaded_value(harness, paint),
            ramp_of(harness, 2U, 0U),
            plane_of(harness, paths_extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [opening, closing, field, shape, colors, paths, distances, output] = held;
                const auto frame = [&](id<MTLBuffer> walk) -> std::ranges::range_value_t<decltype(Gpu_workload::frames)> {
                    return {
                        Dispatch{.entry = "bolt_path", .grid = paths_extent.size(), .buffers = {{.index = 0, .buffer = walk}}, .textures = {{.index = 0, .texture = paths}}},
                        Dispatch{
                            .entry = "bolt_field",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = field}},
                            .textures = {{.index = 0, .texture = distances}, {.index = 1, .texture = paths}},
                        },
                        Dispatch{
                            .entry = "shape_layer",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = shape}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = distances}, {.index = 2, .texture = colors}},
                        },
                    };
                };
                return Gpu_workload{
                    .frames = {frame(opening), frame(closing)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 3U,
                    .complexity = extent.pixels(),
                };
            });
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
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return ramp_of(harness, 32U, 0U).and_then([&](id<MTLTexture> colors) {
            return generator_of(harness, extent, {.entry = "noise_layer", .textures = {{.index = 1, .texture = colors}}}, uploaded_value(harness, layer(0U)), uploaded_value(harness, layer(1U)));
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_procedural(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/procedural/fog_layer", fog_layer_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/starfield_layer", starfield_layer_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/mosaic_cells", mosaic_cells_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/mosaic_sites", mosaic_sites_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/halftone_plates", halftone_plates_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/glyph_tiles", glyph_tiles_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/procedural/focus", focus_case, context), "shapes", program_shapes);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/normals", normals_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/tiled", tiled_case, context));
    std::ranges::for_each(noise_rows, [&](const Noise_row& row) {
        auto& registered = *benchmark::RegisterBenchmark(std::format("imaging/procedural/noise/{}", row.name), noise_case, context, row);
        row.octaves ? sized_with_param(registered, "octaves", octave_counts) : sized(registered);
    });
    sized_with_param(*benchmark::RegisterBenchmark("imaging/procedural/particle_layer", particle_layer_case, context), "samples", shutter_samples);
    std::ranges::for_each(ramp_rows, [&](const Ramp_row& row) { sized(*benchmark::RegisterBenchmark(std::format("imaging/procedural/{}", row.entry), ramp_case, context, row)); });
    sized(*benchmark::RegisterBenchmark("imaging/procedural/corner_colors", corner_colors_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/grid_layer", grid_layer_case, context));
    std::ranges::for_each(relief_rows, [&](const Relief_row& row) { sized(*benchmark::RegisterBenchmark(std::format("imaging/procedural/relief/{}", row.name), relief_case, context, row)); });
    sized(*benchmark::RegisterBenchmark("imaging/procedural/bolt", bolt_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/noise_layer", noise_layer_case, context));
}

}
