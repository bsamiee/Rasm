#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/finish/film.h"
#include "graphics/imaging/finish/glitch.h"
#include "graphics/imaging/finish/grain.h"
#include "graphics/imaging/finish/television.h"
#include "graphics/imaging/finish/video.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Stitched_graph;

// --- [MODELS] --------------------------------------------------------------------------

struct Palette_row {
    std::string_view name;
    std::string_view entry;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<Palette_row, 3> palette_rows{
    Palette_row{.name = "imaging/finish/palette/ordered", .entry = "palette_ordered"},
    Palette_row{.name = "imaging/finish/palette/white_noise", .entry = "palette_white_noise"},
    Palette_row{.name = "imaging/finish/palette/blue_noise", .entry = "palette_blue_noise"},
};

constexpr std::array<std::int64_t, 2> palette_sizes{16, 64};
constexpr std::array<std::int64_t, 2> jpeg_generations{1, 4};
constexpr std::array<std::array<std::int64_t, 2>, 2> diffusion_sizes{std::array<std::int64_t, 2>{128, 128}, std::array<std::int64_t, 2>{512, 512}};
constexpr rasm_metal_iris_parameters mark_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.85F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto floyd_steinberg_weights(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::array<std::array<float, 4>, 6> weights{
        std::array{0.0F, 0.0F, 0.0F, 0.0F},
        std::array{0.0F, 0.0F, 0.0F, 0.0F},
        std::array{7.0F / 16.0F, 0.0F, 0.0F, 0.0F},
        std::array{3.0F / 16.0F, 0.0F, 0.0F, 0.0F},
        std::array{5.0F / 16.0F, 0.0F, 0.0F, 0.0F},
        std::array{1.0F / 16.0F, 0.0F, 0.0F, 0.0F},
    };
    return harness.texture(MTLSizeMake(3U, 2U, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{weights}));
}

auto threshold_tile_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t side = 8U;
    const auto entries = std::views::indices(side * side) | std::views::transform([](std::uint32_t idx) {
        const float value = (static_cast<float>((idx * 37U + 13U) % 64U) + 0.5F) / 64.0F;
        return std::array{value, value, value, 1.0F};
    }) | std::ranges::to<std::vector>();
    return harness.texture(MTLSizeMake(side, side, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

auto film_quadrature_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::array<std::array<float, 4>, 4> nodes{
        std::array{-0.86113631F, 0.34785485F, 0.0F, 0.0F},
        std::array{-0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.86113631F, 0.34785485F, 0.0F, 0.0F},
    };
    return harness.texture(MTLSizeMake(4U, 1U, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{nodes}));
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto uniform_diffusion_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(threshold_tile_of(harness), floyd_steinberg_weights(harness), plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U), image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [thresholds, weights, output, first, second] = held;
                const Uniform_parameters params{
                    .max_code = 15.0F,
                    .amount = 1.0F,
                    .dither = {.thresholds = table_handle(thresholds), .weights = table_handle(weights), .offset = 1},
                };
                const rasm_metal_step_window window{.start = 0U, .end = extent.width + (3U * (extent.height - 1U))};
                return joined(uploaded_value(harness, params), uploaded_value(harness, window)).transform([&](const auto& bufs) {
                    const auto& [params_buf, win_buf] = bufs;
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = "uniform_diffusion_kernel",
                            .buffers = {{.index = 0, .buffer = params_buf}, {.index = 1, .buffer = win_buf}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                            .threadgroup = tile_group,
                            .indirect_resources = {thresholds, weights},
                            .threadgroups = MTLSizeMake(1U, 1U, 1U),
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
    });
}

[[gnu::aligned(128)]] auto palette_dither_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::string_view entry) -> void {
    const Extent extent = extent_of(state);
    const auto colors = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(threshold_tile_of(harness),
            floyd_steinberg_weights(harness),
            ramp_of(harness, colors, 0U),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [thresholds, weights, entries, origin, output, first, second] = held;
                const Palette_parameters params{
                    .strength = 0.85F,
                    .dither = {.thresholds = table_handle(thresholds), .weights = table_handle(weights), .offset = 1},
                };
                return uploaded_value(harness, params).transform([&](id<MTLBuffer> params_buf) {
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = std::string{entry},
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = params_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = entries}},
                            .indirect_resources = {thresholds, weights},
                        };
                    };
                    return Workload{
                        .frames = {{frame(first)}, {frame(second)}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * 2U,
                        .complexity = extent.pixels() * colors,
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto palette_diffusion_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(threshold_tile_of(harness),
            floyd_steinberg_weights(harness),
            ramp_of(harness, 16U, 0U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [thresholds, weights, entries, output, first, second] = held;
                const Palette_parameters params{
                    .strength = 1.0F,
                    .dither = {.thresholds = table_handle(thresholds), .weights = table_handle(weights), .offset = 1},
                };
                const rasm_metal_step_window window{.start = 0U, .end = extent.width + (3U * (extent.height - 1U))};
                return joined(uploaded_value(harness, params), uploaded_value(harness, window)).transform([&](const auto& bufs) {
                    const auto& [params_buf, win_buf] = bufs;
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = "palette_diffusion_kernel",
                            .buffers = {{.index = 0, .buffer = params_buf}, {.index = 1, .buffer = win_buf}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = entries}},
                            .threadgroup = tile_group,
                            .indirect_resources = {thresholds, weights},
                            .threadgroups = MTLSizeMake(1U, 1U, 1U),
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
    });
}

[[gnu::aligned(128)]] auto film_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Spot_parameters spot{
            .mark = {.likelihood = 1.0F, .white = 0.35F, .seed = default_seed(0U)},
            .cells = {.spacing = 0.08F, .density = 0.25F, .size = 0.05F, .variation = 0.4F, .spread = 0.3F, .softness = 0.2F, .randomness = 0.8F, .largest = 1.1F, .disc = mark_iris},
        };
        const Damage_marks marks{
            .specks = spot,
            .dirt = spot,
            .blotches = spot,
            .scratches = {.likelihood = 1.0F, .white = 0.4F, .seed = default_seed(1U)},
            .scratch_count = 6.0F,
            .scratch_width = 1.5F,
            .scratch_drift = 0.2F,
            .hairs = {.likelihood = 1.0F, .white = 0.2F, .seed = default_seed(2U)},
            .hair_share = 0.2F,
            .hair_width = 1.2F,
            .hair_length = 48.0F,
            .hair_curl = 0.35F,
            .hair_drift = 0.1F,
            .strand_octaves = {.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F},
            .site_octaves = {.detail = 2.0F, .roughness = 0.5F, .lacunarity = 2.0F},
            .site_exponent = 2.0F,
            .site_randomness = 0.85F,
        };
        const Flicker_gain flicker{
            .depth = 0.12F,
            .position = 1.7F,
            .octaves = {.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F},
            .seed = default_seed(3U),
        };
        return joined(uploaded_value(harness, marks),
            uploaded_value(harness, flicker),
            film_quadrature_of(harness),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [marks_buf, flicker_buf, rule, damaged, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "damage_marks",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = marks_buf}},
                            .textures = {{.index = 0, .texture = damaged}, {.index = 1, .texture = source}, {.index = 2, .texture = rule}},
                        },
                        Dispatch{
                            .entry = "flicker_gain",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = flicker_buf}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = damaged}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 4U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto glitch_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Glitch_offsets off_p{.block = {48.0F, 16.0F}, .shift = {18.0F, 4.0F}, .jitter = 0.2F, .density = 0.35F, .tear = 8.0F, .tear_period = 128.0F, .seed = default_seed(0U)};
        const Glitch_corruption corr_p{.block = {32.0F, 12.0F}, .density = 0.4F, .luma = 0.35F, .chroma = 0.65F, .seed = default_seed(1U)};
        return joined(uploaded_value(harness, off_p),
            uploaded_value(harness, corr_p),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [off_buf, corr_buf, offsets, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{.entry = "glitch_offsets", .grid = extent.size(), .buffers = {{.index = 0, .buffer = off_buf}}, .textures = {{.index = 0, .texture = offsets}}},
                        Dispatch{
                            .entry = "glitch_corruption",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = corr_buf}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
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

[[gnu::aligned(128)]] auto jpeg_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto generations = static_cast<std::int32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Jpeg_parameters params{.quality = 55, .color = jpeg_color_code_ratio420, .generations = generations, .has_coded = 0U, .width = extent.width, .height = extent.height};
        return joined(uploaded_value(harness, params),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Dispatch{
                        .entry = "jpeg",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                        .threadgroup = MTLSizeMake(16U, 16U, 1U),
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels() * static_cast<std::size_t>(generations),
                };
            });
    });
}

[[gnu::aligned(128)]] auto video_sync_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Video_sync pa{
            .interlace = 0.5F,
            .jitter = 2.0F,
            .wrinkle = 3.0F,
            .wrinkle_band = 24.0F,
            .switching = 6.0F,
            .switch_band = 18.0F,
            .crest = static_cast<float>(extent.height) * 0.35F,
            .bounce = 1.5F,
            .lines = 480,
            .seed = default_seed(0U),
        };
        Video_sync pb = pa;
        pb.seed = default_seed(1U);
        return joined(
            uploaded_value(harness, pa), uploaded_value(harness, pb), uploaded_value(harness, rasm_metal_grid_origin{}), ramp_of(harness, 9U, 0U), plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [buf_a, buf_b, origin, taps, output] = held;
                const auto frame = [&](id<MTLBuffer> settings) {
                    return Dispatch{
                        .entry = "video_sync",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = taps}},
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

[[gnu::aligned(128)]] auto finish_stitchables_dither_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(threshold_tile_of(harness),
            floyd_steinberg_weights(harness),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [thresholds, weights, origin, output, first, second] = held;
                const Uniform_parameters uni{.max_code = 31.0F, .amount = 1.0F, .dither = {.thresholds = table_handle(thresholds), .weights = table_handle(weights), .offset = 1}};
                const Posterized_parameters post{.max_code = 15.0F, .amount = 0.85F, .preserve_hue = 0.35F, .cell = 2.0F, .thresholds = table_handle(thresholds)};
                const std::array parts{record_bytes(uni), record_bytes(uni), record_bytes(uni), record_bytes(uni), record_bytes(post)};
                return uploaded(harness, concat_records(parts)).transform([&](id<MTLBuffer> steps_buf) {
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = "color_program",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = steps_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                            .indirect_resources = {thresholds, weights},
                            .stitched = Stitched_graph{.function_name = "color_run", .steps = {"uniform_rounding", "uniform_ordered", "uniform_white_noise", "uniform_blue_noise", "posterized"}},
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
    });
}

[[gnu::aligned(128)]] auto finish_stitchables_grain_tv_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(image_of(harness, extent, 2U),
            image_of(harness, extent, 3U),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [draws, lowpass, origin, output, first, second] = held;
                const Photon_noise_parameters photon{.shot = 0.015F, .read = 0.002F, .mix = {0.5F, 0.5F, 0.5F, 0.5F}, .luminance = rec709_luminance, .seed = default_seed(0U)};
                const Grain_parameters grain_p{
                    .draws = table_handle(draws),
                    .mix = {0.06F, 0.06F, 0.06F, 0.08F},
                    .bias = 0.02F,
                    .luminance = rec709_luminance,
                    .shadows = 0.6F,
                    .midtones = 1.0F,
                    .highlights = 0.4F,
                    .slopes = {2.5F, 2.5F},
                    .onset = 0.5F,
                };
                const Raster_parameters raster_p{
                    .lines = 480,
                    .interlaced = 1U,
                    .count = 1,
                    .beam = {1.0F, 0.7F},
                    .mask = {.gap = 0.15F, .period = {3.0F, 3.0F}},
                    .pitch = 3.0F,
                    .strength = 0.55F,
                    .depth = 0.45F,
                };
                const Snow_parameters snow_p{.lines = 480, .length = 12.0F, .amount = 0.25F, .density = 0.08F, .hum = 0.05F, .hum_phase = 0.2F, .luma = rec709_luminance, .seed = default_seed(1U)};
                const Cross_color_parameters cross_p{
                    .lowpass = table_handle(lowpass),
                    .subcarrier = 227.5F,
                    .phase = 0.0F,
                    .advance = 0.5F,
                    .lines = 480,
                    .alternates = 1U,
                    .odd = 0U,
                    .amount = 0.35F,
                };
                const std::array parts{record_bytes(photon), record_bytes(grain_p), record_bytes(raster_p), record_bytes(snow_p), record_bytes(cross_p)};
                return uploaded(harness, concat_records(parts)).transform([&](id<MTLBuffer> steps_buf) {
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = "color_program",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = steps_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                            .indirect_resources = {draws, lowpass},
                            .stitched = Stitched_graph{.function_name = "color_run", .steps = {"photon_noise", "grain", "raster", "snow", "cross_color"}},
                        };
                    };
                    return Workload{
                        .frames = {{frame(first)}, {frame(second)}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * 4U,
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_finish(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/finish/uniform_diffusion", uniform_diffusion_case, context), diffusion_sizes);
    std::ranges::for_each(
        palette_rows, [&](const Palette_row& row) { sized_with_param(*benchmark::RegisterBenchmark(std::string{row.name}, palette_dither_case, context, row.entry), "colors", palette_sizes); });
    sized(*benchmark::RegisterBenchmark("imaging/finish/palette/diffusion", palette_diffusion_case, context), diffusion_sizes);
    sized(*benchmark::RegisterBenchmark("imaging/finish/film", film_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/finish/glitch", glitch_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/finish/jpeg", jpeg_case, context), "generations", jpeg_generations);
    sized(*benchmark::RegisterBenchmark("imaging/finish/video_sync", video_sync_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/finish/stitchables/dither", finish_stitchables_dither_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/finish/stitchables/grain_tv", finish_stitchables_grain_tv_case, context));
}

}
