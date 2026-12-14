#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <format>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/optics/maps.h"
#include "graphics/imaging/procedural/atmosphere.h"
#include "graphics/imaging/procedural/cells.h"
#include "graphics/imaging/procedural/particles.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/imaging/procedural/shapes.h"
#include "graphics/imaging/procedural/textures.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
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
};

struct Relief_row {
    std::string_view name;
    auto (*upload)(const Compute_harness&, const Surface_parameters&) -> std::expected<id<MTLBuffer>, Compute_error> = &uploaded_value<Surface_parameters>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<Noise_row, 6> noise_rows{
    Noise_row{.name = "imaging/procedural/noise/perlin", .basis = rasm_metal_noise_basis_code_perlin},
    Noise_row{.name = "imaging/procedural/noise/voronoi", .basis = rasm_metal_noise_basis_code_voronoi},
    Noise_row{.name = "imaging/procedural/noise/gabor", .basis = rasm_metal_noise_basis_code_gabor},
    Noise_row{.name = "imaging/procedural/noise/magic", .basis = rasm_metal_noise_basis_code_magic},
    Noise_row{.name = "imaging/procedural/noise/wave", .basis = rasm_metal_noise_basis_code_wave},
    Noise_row{.name = "imaging/procedural/noise/white", .basis = rasm_metal_noise_basis_code_white},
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

constexpr std::array<std::int64_t, 2> octave_counts{1, 4};
constexpr std::array<std::int64_t, 2> shutter_samples{1, 4};
constexpr std::array<std::int64_t, 2> field_op_counts{3, 7};
constexpr rasm_metal_iris_parameters disc_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.8F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto particle_lattices_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::array<std::array<float, 4>, 6> entries{
        std::array{0.08F, -8.0F, 16.0F, 2.0F},
        std::array{0.0F, 0.0F, 0.0F, 0.0F},
        std::array{0.0F, 0.0F, 0.5F, 0.0F},
        std::array{0.12F, -6.0F, 12.0F, 2.0F},
        std::array{0.1F, -0.05F, 0.02F, 0.01F},
        std::array{0.0F, 0.5F, 0.5F, 0.0F},
    };
    return harness.texture(MTLSizeMake(6U, 1U, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

auto quadrature_of(const Compute_harness& harness, std::uint32_t count) -> std::expected<id<MTLTexture>, Compute_error> {
    const auto entries = std::views::indices(count) | std::views::transform([count](std::uint32_t idx) {
        const float frac = (static_cast<float>(idx) + 0.5F) / static_cast<float>(count);
        return std::array{frac, 1.0F / static_cast<float>(count), 0.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    return harness.texture(MTLSizeMake(count, 1U, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto fog_layer_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Fog_layer params{
            .lens = default_projection(extent),
            .noise = default_noise(),
            .frame = {.rows = {{1.0F / 256.0F, 0.0F}, {0.0F, 1.0F / 256.0F}, {0.0F, 0.0F}}},
            .seed = default_seed(0U),
            .start = 0.5F,
            .extinction = 0.18F,
            .cutoff = 40.0F,
            .variation = 0.45F,
        };
        return joined(uploaded_value(harness, params),
            ramp_of(harness, 32U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [settings, colors, output, depth_a, depth_b] = held;
                const auto frame = [&](id<MTLTexture> depth) {
                    return Dispatch{
                        .entry = "fog_layer",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = colors}, {.index = 2, .texture = depth}},
                    };
                };
                return Workload{
                    .frames = {{frame(depth_a)}, {frame(depth_b)}},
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
    run_workload(state, context, [&](const Compute_harness& harness) {
        rasm_metal_noise_source_parameters glint = default_noise(rasm_metal_noise_basis_code_perlin);
        glint.dimensions = 4;
        const Starfield_layer pa{
            .stars = default_noise(rasm_metal_noise_basis_code_voronoi),
            .glint = glint,
            .nebula = default_noise(rasm_metal_noise_basis_code_perlin),
            .frame = {.rows = {{1.0F / 256.0F, 0.0F}, {0.0F, 1.0F / 256.0F}, {0.0F, 0.0F}}},
            .seed = default_seed(0U),
            .star_colors = 16U,
            .star_frequency = 12.0F,
            .star_falloff = 14.0F,
            .star_gain = 1.6F,
            .twinkle = 0.35F,
            .twinkle_phase = 0.25F,
            .nebula_density = 0.65F,
            .nebula_gain = 0.45F,
        };
        Starfield_layer pb = pa;
        pb.seed = default_seed(1U);
        pb.twinkle_phase = 1.75F;
        return joined(uploaded_value(harness, pa), uploaded_value(harness, pb), ramp_of(harness, 32U, 0U), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [buf_a, buf_b, colors, output] = held;
            const auto frame = [&](id<MTLBuffer> settings) {
                return Dispatch{
                    .entry = "starfield_layer",
                    .grid = extent.size(),
                    .buffers = {{.index = 0, .buffer = settings}},
                    .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = colors}},
                };
            };
            return Workload{
                .frames = {{frame(buf_a)}, {frame(buf_b)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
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
                const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{.entry = "cell_means", .grid = cells.size(), .textures = {{.index = 0, .texture = means}, {.index = 1, .texture = source}}},
                        Dispatch{.entry = "mosaic_cells", .grid = extent.size(), .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = means}}},
                    };
                };
                return Workload{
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
        const Mosaic_sites params{.pitch = 24.0F, .cells = default_noise(rasm_metal_noise_basis_code_voronoi), .seed = default_seed(0U)};
        return joined(uploaded_value(harness, params), plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U), image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Dispatch{
                        .entry = "mosaic_sites",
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
    });
}

[[gnu::aligned(128)]] auto halftone_plates_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Halftone_plates params{
            .cyan = {.rows = {{0.12F, -0.03F}, {0.03F, 0.12F}, {0.0F, 0.0F}}},
            .magenta = {.rows = {{0.03F, -0.12F}, {0.12F, 0.03F}, {0.0F, 0.0F}}},
            .yellow = {.rows = {{0.125F, 0.0F}, {0.0F, 0.125F}, {0.0F, 0.0F}}},
            .key = {.rows = {{0.09F, -0.09F}, {0.09F, 0.09F}, {0.0F, 0.0F}}},
            .luminance = rec709_luminance,
            .cross_onset = 0.5F,
            .spot = rasm_metal_spot_function_code_round,
            .separation = separation_code_process,
        };
        return joined(uploaded_value(harness, params), ramp_of(harness, 5U, 0U), plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U), image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, inks, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Dispatch{
                        .entry = "halftone_plates",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = inks}},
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

[[gnu::aligned(128)]] auto glyph_tiles_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr std::uint32_t glyph_side = 16U;
    constexpr Extent atlas_cells{.width = 8U, .height = 8U};
    const Extent atlas_ext{.width = atlas_cells.width * glyph_side, .height = atlas_cells.height * glyph_side};
    const Extent cells{.width = std::max(1U, extent.width / 16U), .height = std::max(1U, extent.height / 16U)};
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Glyph_tiles params{
            .luminance = rec709_luminance,
            .coloring = glyph_coloring_code_input,
            .saturation = 0.85F,
            .jitter = 0.1F,
            .side = glyph_side,
            .seed = default_seed(0U),
        };
        return joined(uploaded_value(harness, params),
            image_of(harness, atlas_ext, 2U),
            plane_of(harness, atlas_cells, MTLPixelFormatRGBA32Float),
            plane_of(harness, {.width = static_cast<std::uint32_t>(atlas_cells.pixels()), .height = 1U}, MTLPixelFormatRGBA32Float),
            plane_of(harness, cells, MTLPixelFormatRGBA32Float),
            ramp_of(harness, 2U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, atlas, atlas_means, ranks, means, colors, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{.entry = "cell_means", .grid = atlas_cells.size(), .textures = {{.index = 0, .texture = atlas_means}, {.index = 1, .texture = atlas}}},
                        Dispatch{.entry = "glyph_ranks", .grid = MTLSizeMake(atlas_cells.pixels(), 1U, 1U), .textures = {{.index = 0, .texture = ranks}, {.index = 1, .texture = atlas_means}}},
                        Dispatch{.entry = "cell_means", .grid = cells.size(), .textures = {{.index = 0, .texture = means}, {.index = 1, .texture = source}}},
                        Dispatch{
                            .entry = "glyph_tiles",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = settings}},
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
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 3U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto distance_focus_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto ops = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        const auto prog_a = record_bytes(rasm_metal_field_program_parameters{.count = ops, .depth = 2U}, field_program_bytes(ops));
        const auto focus_a = record_bytes(rasm_metal_focus_parameters{.program = {.count = ops, .depth = 2U}, .feather = 64.0F, .power = 2, .cap = 32.0F}, field_program_bytes(ops));
        const auto focus_b = record_bytes(rasm_metal_focus_parameters{.program = {.count = ops, .depth = 2U}, .feather = 96.0F, .power = 2, .cap = 40.0F}, field_program_bytes(ops));
        return joined(uploaded(harness, std::span{prog_a}.subspan(sizeof(rasm_metal_step_header))),
            uploaded(harness, std::span{focus_a}.subspan(sizeof(rasm_metal_step_header))),
            uploaded(harness, std::span{focus_b}.subspan(sizeof(rasm_metal_step_header))),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [dist_buf, focus_buf_a, focus_buf_b, origin, dist_out, focus_out] = held;
                const auto frame = [&](id<MTLBuffer> fbuf) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "distance",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = dist_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = dist_out}},
                        },
                        Dispatch{.entry = "focus", .grid = extent.size(), .buffers = {{.index = 0, .buffer = fbuf}, {.index = 1, .buffer = origin}}, .textures = {{.index = 0, .texture = focus_out}}},
                    };
                };
                return Workload{
                    .frames = {frame(focus_buf_a), frame(focus_buf_b)},
                    .output = focus_out,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels() * ops,
                };
            });
    });
}

[[gnu::aligned(128)]] auto normals_tiled_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr Extent tile_ext{.width = 64U, .height = 64U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, rasm_metal_normals_parameters{.seed = default_seed(0U), .has_lines = 0U, .lines = 0}),
            uploaded_value(harness, rasm_metal_normals_parameters{.seed = default_seed(1U), .has_lines = 0U, .lines = 0}),
            plane_of(harness, tile_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [norm_a, norm_b, tile_tex, output] = held;
                const rasm_metal_tiled_parameters tiled_p{.tile = table_handle(tile_tex), .frame = identity_frame(), .has_seed = 1U, .seed = default_seed(0U)};
                return uploaded_value(harness, tiled_p).transform([&](id<MTLBuffer> tiled_buf) {
                    const auto frame = [&](id<MTLBuffer> norm_buf) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                        return {
                            Dispatch{.entry = "normals", .grid = tile_ext.size(), .buffers = {{.index = 0, .buffer = norm_buf}}, .textures = {{.index = 0, .texture = tile_tex}}},
                            Dispatch{
                                .entry = "tiled",
                                .grid = extent.size(),
                                .buffers = {{.index = 0, .buffer = tiled_buf}},
                                .textures = {{.index = 0, .texture = output}},
                                .indirect_resources = {tile_tex},
                            },
                        };
                    };
                    return Workload{
                        .frames = {frame(norm_a), frame(norm_b)},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes,
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto noise_basis_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, rasm_metal_noise_basis_code basis) -> void {
    const Extent extent = extent_of(state);
    const auto octaves = static_cast<float>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        rasm_metal_noise_source_parameters source = default_noise(basis);
        source.octaves.detail = octaves;
        const rasm_metal_noise_parameters pa{
            .source = source,
            .frame = {.rows = {{1.0F / 128.0F, 0.0F}, {0.0F, 1.0F / 128.0F}, {0.0F, 0.0F}}},
            .seed = default_seed(0U),
        };
        rasm_metal_noise_parameters pb = pa;
        pb.seed = default_seed(1U);
        pb.frame.rows[2] = {0.75F, -0.5F};
        return joined(uploaded_value(harness, pa), uploaded_value(harness, pb), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [buf_a, buf_b, output] = held;
            const auto frame = [&](id<MTLBuffer> settings) {
                return Dispatch{.entry = "noise", .grid = extent.size(), .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 0, .texture = output}}};
            };
            return Workload{
                .frames = {{frame(buf_a)}, {frame(buf_b)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels() * static_cast<std::size_t>(state.range(2)),
            };
        });
    });
}

[[gnu::aligned(128)]] auto particles_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    constexpr std::uint32_t band = 64U;
    constexpr std::uint32_t candidates = 64U;
    const Extent motes_ext{.width = candidates, .height = (extent.height + band - 1U) / band};
    const auto sort_stages = sort_network_of(candidates);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Particle_layer pa{
            .wind = default_noise(),
            .glint = default_noise(),
            .cells = {.spacing = 0.08F, .density = 0.65F, .size = 0.14F, .variation = 0.4F, .spread = 0.5F, .softness = 0.3F, .randomness = 0.8F, .largest = 1.2F, .disc = disc_iris},
            .seed = default_seed(0U),
            .velocity = {0.08F, -0.04F},
            .time = 1.0F,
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
        Particle_layer pb = pa;
        pb.time = 1.5F;
        pb.seed = default_seed(1U);
        return joined(uploaded_value(harness, Dust_field{.particles = pa, .width = extent.width, .height = extent.height}),
            uploaded_value(harness, Dust_field{.particles = pb, .width = extent.width, .height = extent.height}),
            uploaded_value(harness, pa),
            uploaded_value(harness, pb),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, sort_stages),
            particle_lattices_of(harness),
            ramp_of(harness, 24U, 0U),
            quadrature_of(harness, samples),
            quadrature_of(harness, 4U),
            plane_of(harness, motes_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, motes_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [dust_a, dust_b, part_a, part_b, origin, stages, lattices, table, rule, quad, motes_even, motes_odd, output] = held;
                const std::array pair{motes_even, motes_odd};
                const id<MTLTexture> sorted_motes = pair[sort_stages.size() % 2U];
                const auto frame = [&](id<MTLBuffer> dust_buf, id<MTLBuffer> part_buf) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return std::views::indices(sort_stages.size() + 2U)
                           | std::views::transform([&](std::size_t pass) -> std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass> {
                                 return pass == 0U ? Dispatch{
                                                         .entry = "dust_field",
                                                         .grid = motes_ext.size(),
                                                         .buffers = {{.index = 0, .buffer = dust_buf}, {.index = 1, .buffer = origin}},
                                                         .textures = {{.index = 0, .texture = motes_even}, {.index = 1, .texture = lattices}},
                                                     }
                                        : pass <= sort_stages.size() ? Dispatch{
                                                                           .entry = "image_row_sort",
                                                                           .grid = motes_ext.size(),
                                                                           .buffers = {{.index = 0, .buffer = stages, .offset = (pass - 1U) * sizeof(sort_stages[0])}},
                                                                           .textures = {{.index = 0, .texture = pair[pass % 2U]}, {.index = 1, .texture = pair[(pass - 1U) % 2U]}},
                                                                           .threadgroup = sort_group_of(candidates),
                                                                       }
                                                                     : Dispatch{
                                                                           .entry = "particle_layer",
                                                                           .grid = extent.size(),
                                                                           .buffers = {{.index = 0, .buffer = part_buf}, {.index = 1, .buffer = origin}},
                                                                           .textures =
                                                                               {{.index = 0, .texture = output},
                                                                                   {.index = 1, .texture = sorted_motes},
                                                                                   {.index = 2, .texture = table},
                                                                                   {.index = 3, .texture = lattices},
                                                                                   {.index = 4, .texture = rule},
                                                                                   {.index = 5, .texture = quad},},
                                                                       };
                             })
                           | std::ranges::to<std::vector>();
                };
                return Workload{
                    .frames = {frame(dust_a, part_a), frame(dust_b, part_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels() * samples,
                };
            });
    });
}

[[gnu::aligned(128)]] auto patterns_ramp_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr Extent bin_ext{.width = 64U, .height = 16U};
    constexpr Extent total_ext{.width = 16U, .height = 1U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Ramp_bins bins_a{.profile = rasm_metal_wave_profile_code_sine, .offset = 0.0F};
        const Ramp_bins bins_b{.profile = rasm_metal_wave_profile_code_triangle, .offset = 0.25F};
        const Ramp_gradient grad_p{
            .frame = {.rows = {{1.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 1.0F / static_cast<float>(extent.height)}, {-0.5F, -0.5F}}},
            .extent = {1.0F, 1.0F},
            .kind = gradient_kind_code_radial,
        };
        const Stripe_layer stripe_p{
            .frame = {.rows = {{1.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 1.0F / static_cast<float>(extent.height)}, {0.0F, 0.0F}}},
            .bend = {1.0F, 0.25F},
            .wavelength = 0.12F,
            .start = 0.0F,
        };
        return joined(uploaded_value(harness, bins_a),
            uploaded_value(harness, bins_b),
            uploaded_value(harness, std::uint32_t{0U}),
            uploaded_value(harness, std::uint32_t{1U}),
            uploaded_value(harness, grad_p),
            uploaded_value(harness, stripe_p),
            ramp_of(harness, 32U, 0U),
            plane_of(harness, bin_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, bin_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, total_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, total_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [ba, bb, exclusive, inclusive, grad_buf, stripe_buf, colors, bins, within, totals, groups, grad_out, stripe_out] = held;
                const auto frame = [&](id<MTLBuffer> bin_buf) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "ramp_bins",
                            .grid = bin_ext.size(),
                            .buffers = {{.index = 0, .buffer = bin_buf}},
                            .textures = {{.index = 0, .texture = bins}, {.index = 1, .texture = colors}},
                        },
                        Dispatch{
                            .entry = "image_row_prefix",
                            .grid = bin_ext.size(),
                            .buffers = {{.index = 0, .buffer = exclusive}},
                            .textures = {{.index = 0, .texture = within}, {.index = 1, .texture = bins}},
                            .threadgroup = MTLSizeMake(64U, 1U, 1U),
                        },
                        Dispatch{.entry = "ramp_totals", .grid = total_ext.size(), .textures = {{.index = 0, .texture = totals}, {.index = 1, .texture = bins}, {.index = 2, .texture = within}}},
                        Dispatch{
                            .entry = "image_row_prefix",
                            .grid = total_ext.size(),
                            .buffers = {{.index = 0, .buffer = inclusive}},
                            .textures = {{.index = 0, .texture = groups}, {.index = 1, .texture = totals}},
                            .threadgroup = MTLSizeMake(16U, 1U, 1U),
                        },
                        Dispatch{
                            .entry = "ramp_gradient",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = grad_buf}},
                            .textures =
                                {{.index = 0, .texture = grad_out}, {.index = 1, .texture = bins}, {.index = 2, .texture = within}, {.index = 3, .texture = totals}, {.index = 4, .texture = groups}},
                        },
                        Dispatch{
                            .entry = "stripe_layer",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = stripe_buf}},
                            .textures =
                                {
                                    {.index = 0, .texture = stripe_out},
                                    {.index = 1, .texture = bins},
                                    {.index = 2, .texture = within},
                                    {.index = 3, .texture = totals},
                                    {.index = 4, .texture = groups},
                                },
                        },
                    };
                };
                return Workload{
                    .frames = {frame(ba), frame(bb)},
                    .output = stripe_out,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto patterns_corners_grid_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Grid_layer grid_p{
            .frame = {.rows = {{1.0F / 64.0F, 0.0F}, {0.0F, 1.0F / 64.0F}, {0.0F, 0.0F}}},
            .seed = default_seed(0U),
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
        return joined(uploaded_value(harness, grid_p),
            ramp_of(harness, 4U, 0U),
            ramp_of(harness, 4U, 1U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [grid_buf, col_a, col_b, corner_out, grid_out] = held;
                const auto frame = [&](id<MTLTexture> colors) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{.entry = "corner_colors", .grid = extent.size(), .textures = {{.index = 0, .texture = corner_out}, {.index = 1, .texture = colors}}},
                        Dispatch{
                            .entry = "grid_layer",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = grid_buf}},
                            .textures = {{.index = 0, .texture = grid_out}, {.index = 1, .texture = colors}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(col_a), frame(col_b)},
                    .output = grid_out,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto relief_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Relief_row& row) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Surface_parameters base_a{.scale = 0.06F, .time = 1.0F, .seed = default_seed(0U)};
        const Surface_parameters base_b{.scale = 0.08F, .time = 2.5F, .seed = default_seed(1U)};
        const auto entry = std::format("surface_{}", row.name);
        return joined(row.upload(harness, base_a), row.upload(harness, base_b), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [buf_a, buf_b, output] = held;
            const auto frame = [&](id<MTLBuffer> settings) {
                return Dispatch{.entry = entry, .grid = extent.size(), .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 0, .texture = output}}};
            };
            return Workload{
                .frames = {{frame(buf_a)}, {frame(buf_b)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
        });
    });
}

[[gnu::aligned(128)]] auto shapes_bolt_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr Extent path_ext{.width = (1U << bolt_limit_levels) + 1U, .height = 8U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Bolt_path pa{.length = 0.8F, .thickness = 0.015F, .displacement = 0.25F, .reach = 0.35F, .spread = 0.65F, .taper = 0.7F, .clock = 0.5F, .depth = 2, .seed = default_seed(0U)};
        Bolt_path pb = pa;
        pb.clock = 1.5F;
        const Bolt_field field_p{.frame = {.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}}};
        const Shape_layer shape_p{
            .frame = field_p.frame,
            .gate = default_noise(),
            .seed = default_seed(0U),
            .band = 0.01F,
            .outline_offset = 0.004F,
            .outline_width = 0.012F,
            .roughness = 0.008F,
            .inverted = 0U,
        };
        return joined(uploaded_value(harness, pa),
            uploaded_value(harness, pb),
            uploaded_value(harness, field_p),
            uploaded_value(harness, shape_p),
            ramp_of(harness, 4U, 0U),
            plane_of(harness, path_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [path_a, path_b, field_buf, shape_buf, colors, paths, distances, output] = held;
                const auto frame = [&](id<MTLBuffer> path_buf) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{.entry = "bolt_path", .grid = path_ext.size(), .buffers = {{.index = 0, .buffer = path_buf}}, .textures = {{.index = 0, .texture = paths}}},
                        Dispatch{
                            .entry = "bolt_field",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = field_buf}},
                            .textures = {{.index = 0, .texture = distances}, {.index = 1, .texture = paths}},
                            .threadgroup = tile_group,
                        },
                        Dispatch{
                            .entry = "shape_layer",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = shape_buf}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = distances}, {.index = 2, .texture = colors}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(path_a), frame(path_b)},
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
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Noise_layer pa{
            .noise = default_noise(),
            .warp_basis = default_noise(),
            .frame = {.rows = {{2.0F / static_cast<float>(extent.width), 0.0F}, {0.0F, 2.0F / static_cast<float>(extent.height)}, {-1.0F, -1.0F}}},
            .seed = default_seed(0U),
            .colors = 32U,
            .warp = 0.25F,
            .has_vortex_shape = 1U,
            .arms = 3,
            .twist = 1.2F,
            .radius = 0.9F,
            .tunnel = 0.4F,
            .turns = 0.2F,
            .envelope_reciprocal = {1.0F, 1.0F},
            .has_extinction = 1U,
            .extinction = 1.4F,
        };
        Noise_layer pb = pa;
        pb.seed = default_seed(1U);
        pb.turns = 0.7F;
        return joined(uploaded_value(harness, pa), uploaded_value(harness, pb), ramp_of(harness, 32U, 0U), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [buf_a, buf_b, colors, output] = held;
            const auto frame = [&](id<MTLBuffer> settings) {
                return Dispatch{
                    .entry = "noise_layer",
                    .grid = extent.size(),
                    .buffers = {{.index = 0, .buffer = settings}},
                    .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = colors}},
                };
            };
            return Workload{
                .frames = {{frame(buf_a)}, {frame(buf_b)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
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
    sized_with_param(*benchmark::RegisterBenchmark("imaging/procedural/distance_focus", distance_focus_case, context), "ops", field_op_counts);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/normals_tiled", normals_tiled_case, context));
    std::ranges::for_each(
        noise_rows, [&](const Noise_row& row) { sized_with_param(*benchmark::RegisterBenchmark(std::string{row.name}, noise_basis_case, context, row.basis), "octaves", octave_counts); });
    sized_with_param(*benchmark::RegisterBenchmark("imaging/procedural/particles", particles_case, context), "samples", shutter_samples);
    sized(*benchmark::RegisterBenchmark("imaging/procedural/patterns_ramp", patterns_ramp_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/patterns_corners_grid", patterns_corners_grid_case, context));
    std::ranges::for_each(relief_rows, [&](const Relief_row& row) { sized(*benchmark::RegisterBenchmark(std::format("imaging/procedural/relief/{}", row.name), relief_case, context, row)); });
    sized(*benchmark::RegisterBenchmark("imaging/procedural/shapes_bolt", shapes_bolt_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/procedural/noise_layer", noise_layer_case, context));
}

}
