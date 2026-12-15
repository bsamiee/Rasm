#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <ranges>
#include <string>
#include <string_view>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/finish/film.h"
#include "graphics/imaging/finish/glitch.h"
#include "graphics/imaging/finish/grain.h"
#include "graphics/imaging/finish/television.h"
#include "graphics/imaging/finish/video.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/primitives.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Texture_binding;

// --- [MODELS] --------------------------------------------------------------------------

struct Palette_row {
    std::string_view name;
    bool thresholded;
};

struct Program_step {
    std::string function;
    std::vector<std::byte> record;
    std::vector<id<MTLAllocation>> reads{};
};

struct Program_row {
    std::string_view name;
    auto (*steps)(const Compute_harness&, Extent) -> std::expected<std::vector<Program_step>, Compute_error>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array palette_rows{
    Palette_row{.name = "ordered", .thresholded = true},
    Palette_row{.name = "white_noise", .thresholded = false},
    Palette_row{.name = "blue_noise", .thresholded = true},
};

constexpr std::array<std::int64_t, 2> palette_sizes{16, 64};
constexpr std::array<std::int64_t, 2> jpeg_generations{1, 4};
constexpr std::int32_t video_lines = 480;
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
    return texels_of(harness, MTLSizeMake(3U, 2U, 1U), weights);
}

auto threshold_tile_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t side = 8U;
    const auto entries = std::views::indices(side * side) | std::views::transform([](std::uint32_t idx) {
        const float value = (static_cast<float>((idx * 37U + 13U) % 64U) + 0.5F) / 64.0F;
        return std::array{value, value, value, 1.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(side, side, 1U), entries);
}

auto wavefront_of(const Compute_harness& harness, Extent extent, std::string entry, id<MTLBuffer> _Nonnull settings, id<MTLTexture> _Nonnull weights, std::vector<Texture_binding> reads)
    -> std::expected<Gpu_workload, Compute_error> {
    const rasm_metal_step_window window{.start = 0U, .end = static_cast<std::uint32_t>(extent.width + (weights.width * (extent.height - 1U)))};
    return uploaded_value(harness, window).and_then([&](id<MTLBuffer> steps) {
        return filter_of(harness,
            extent,
            {
                .entry = std::move(entry),
                .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = steps}},
                .textures = std::move(reads),
                .threadgroup = MTLSizeMake(32U, 4U, 1U),
                .indirect_resources = {weights},
                .threadgroups = MTLSizeMake(1U, 1U, 1U),
            });
    });
}

auto scaled(std::size_t factor) {
    return [factor](Gpu_workload workload) {
        workload.complexity *= factor;
        return workload;
    };
}

auto uniform_step(const Compute_harness& harness, std::string function, float max_code, bool thresholded) -> std::expected<std::vector<Program_step>, Compute_error> {
    return threshold_tile_of(harness).transform([&](id<MTLTexture> thresholds) {
        const Uniform_parameters settings{
            .max_code = max_code,
            .amount = 1.0F,
            .dither = {.thresholds = thresholded ? table_handle(thresholds) : rasm_metal_table_texture{}, .weights = {}, .offset = 0},
        };
        return std::vector{
            Program_step{
                .function = std::move(function),
                .record = record_bytes(settings),
                .reads = thresholded ? std::vector<id<MTLAllocation>>{thresholds} : std::vector<id<MTLAllocation>>{},
            },
        };
    });
}

constexpr std::array program_rows{
    Program_row{
        .name = "ordered",
        .steps = [](const Compute_harness& harness, Extent) static { return uniform_step(harness, "uniform_ordered", 255.0F, true); },
    },
    Program_row{
        .name = "white_noise",
        .steps = [](const Compute_harness& harness, Extent) static { return uniform_step(harness, "uniform_white_noise", 255.0F, false); },
    },
    Program_row{
        .name = "blue_noise",
        .steps = [](const Compute_harness& harness, Extent) static { return uniform_step(harness, "uniform_blue_noise", 255.0F, true); },
    },
    Program_row{
        .name = "posterized",
        .steps =
            [](const Compute_harness& harness, Extent) static {
                return threshold_tile_of(harness).transform([](id<MTLTexture> thresholds) {
                    return std::vector{
                        Program_step{
                            .function = "posterized",
                            .record = record_bytes(Posterized_parameters{.max_code = 15.0F, .amount = 0.85F, .preserve_hue = 0.35F, .cell = 2.0F, .thresholds = table_handle(thresholds)}),
                            .reads = {thresholds},
                        },
                    };
                });
            },
    },
    Program_row{
        .name = "video",
        .steps =
            [](const Compute_harness& harness, Extent extent) static {
                return joined(image_of(harness, extent, 2U), image_of(harness, extent, 3U)).transform([](const auto& held) {
                    const auto& [draws, lowpass] = held;
                    return std::vector{
                        Program_step{
                            .function = "photon_noise",
                            .record = record_bytes(Photon_noise_parameters{.shot = 0.015F, .read = 0.002F, .mix = {0.5F, 0.5F, 0.5F, 0.5F}, .luminance = rec709_luminance, .seed = default_seed(0U)}),
                        },
                        Program_step{
                            .function = "grain",
                            .record = record_bytes(Grain_parameters{
                                .draws = table_handle(draws),
                                .mix = {0.06F, 0.06F, 0.06F, 0.08F},
                                .bias = 0.02F,
                                .luminance = rec709_luminance,
                                .shadows = 0.6F,
                                .midtones = 1.0F,
                                .highlights = 0.4F,
                                .slopes = {2.5F, 2.5F},
                                .onset = 0.5F,
                            }),
                            .reads = {draws},
                        },
                        Program_step{
                            .function = "raster",
                            .record = record_bytes(Raster_parameters{
                                .lines = video_lines,
                                .interlaced = 1U,
                                .count = 1,
                                .beam = {1.0F, 0.7F},
                                .mask = {.gap = 0.15F, .period = {3.0F, 3.0F}},
                                .pitch = 3.0F,
                                .strength = 0.55F,
                                .depth = 0.45F,
                            }),
                        },
                        Program_step{
                            .function = "snow",
                            .record = record_bytes(Snow_parameters{
                                .lines = video_lines,
                                .length = 12.0F,
                                .amount = 0.25F,
                                .density = 0.08F,
                                .hum = 0.05F,
                                .hum_phase = 0.2F,
                                .luma = rec709_luminance,
                                .seed = default_seed(1U),
                            }),
                        },
                        Program_step{
                            .function = "cross_color",
                            .record = record_bytes(Cross_color_parameters{
                                .lowpass = table_handle(lowpass),
                                .subcarrier = 227.5F,
                                .phase = 0.0F,
                                .advance = 0.5F,
                                .lines = video_lines,
                                .alternates = 1U,
                                .odd = 0U,
                                .amount = 0.35F,
                            }),
                            .reads = {lowpass},
                        },
                    };
                });
            },
    },
};

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto uniform_diffusion_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return floyd_steinberg_weights(harness).and_then([&](id<MTLTexture> weights) {
            const Uniform_parameters settings{.max_code = 15.0F, .amount = 1.0F, .dither = {.thresholds = {}, .weights = table_handle(weights), .offset = 1}};
            return uploaded_value(harness, settings).and_then([&](id<MTLBuffer> record) { return wavefront_of(harness, extent, "uniform_diffusion_kernel", record, weights, {}); });
        });
    });
}

[[gnu::aligned(128)]] auto palette_diffusion_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto colors = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(floyd_steinberg_weights(harness), ramp_of(harness, colors, 0U)).and_then([&](const auto& held) {
            const auto& [weights, entries] = held;
            const Palette_parameters settings{.strength = 1.0F, .dither = {.thresholds = {}, .weights = table_handle(weights), .offset = 1}};
            return uploaded_value(harness, settings).and_then([&](id<MTLBuffer> record) {
                return wavefront_of(harness, extent, "palette_diffusion_kernel", record, weights, {{.index = 2, .texture = entries}}).transform(scaled(colors));
            });
        });
    });
}

[[gnu::aligned(128)]] auto palette_dither_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Palette_row& row) -> void {
    const Extent extent = extent_of(state);
    const auto colors = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(threshold_tile_of(harness), ramp_of(harness, colors, 0U), uploaded_value(harness, rasm_metal_grid_origin{})).and_then([&](const auto& held) {
            const auto& [thresholds, entries, origin] = held;
            const Palette_parameters settings{.strength = 0.85F, .dither = {.thresholds = row.thresholded ? table_handle(thresholds) : rasm_metal_table_texture{}, .weights = {}, .offset = 0}};
            return uploaded_value(harness, settings).and_then([&](id<MTLBuffer> record) {
                return filter_of(harness,
                    extent,
                    {
                        .entry = std::format("palette_{}", row.name),
                        .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 2, .texture = entries}},
                        .indirect_resources = row.thresholded ? std::vector<id<MTLAllocation>>{thresholds} : std::vector<id<MTLAllocation>>{},
                    })
                    .transform(scaled(colors));
            });
        });
    });
}

[[gnu::aligned(128)]] auto damage_marks_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    constexpr float hairs = 3.0F;
    constexpr float hair_length = 48.0F;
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
        .hair_share = hairs * hair_length * hair_length / static_cast<float>(extent.pixels()),
        .hair_width = 1.2F,
        .hair_length = hair_length,
        .hair_curl = 0.35F,
        .hair_drift = 0.1F,
        .strand_octaves = {.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F},
        .site_octaves = {.detail = 2.0F, .roughness = 0.5F, .lacunarity = 2.0F},
        .site_exponent = 2.0F,
        .site_randomness = 0.85F,
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, marks), quadrature_rule_of(harness)).and_then([&](const auto& held) {
            const auto& [record, rule] = held;
            return filter_of(harness, extent, {.entry = "damage_marks", .buffers = {{.index = 0, .buffer = record}}, .textures = {{.index = 2, .texture = rule}}});
        });
    });
}

[[gnu::aligned(128)]] auto flicker_gain_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return uploaded_value(harness, Flicker_gain{.depth = 0.12F, .position = 1.7F, .octaves = {.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F}, .seed = default_seed(3U)})
            .and_then([&](id<MTLBuffer> record) { return filter_of(harness, extent, {.entry = "flicker_gain", .buffers = {{.index = 0, .buffer = record}}}); });
    });
}

[[gnu::aligned(128)]] auto glitch_offsets_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto offsets = [](std::uint32_t frame) {
        return Glitch_offsets{.block = {48.0F, 16.0F}, .shift = {18.0F, 4.0F}, .jitter = 0.2F, .density = 0.35F, .tear = 8.0F, .tear_period = 128.0F, .seed = default_seed(frame)};
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return generator_of(harness, extent, {.entry = "glitch_offsets"}, uploaded_value(harness, offsets(0U)), uploaded_value(harness, offsets(1U)));
    });
}

[[gnu::aligned(128)]] auto glitch_corruption_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return uploaded_value(harness, Glitch_corruption{.block = {32.0F, 12.0F}, .density = 0.4F, .luma = 0.35F, .chroma = 0.65F, .seed = default_seed(1U)}).and_then([&](id<MTLBuffer> record) {
            return filter_of(harness, extent, {.entry = "glitch_corruption", .buffers = {{.index = 0, .buffer = record}}});
        });
    });
}

[[gnu::aligned(128)]] auto jpeg_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent coded = extent.reduced(1U);
    const Jpeg_parameters settings{
        .quality = 25,
        .color = jpeg_color_code_ratio420,
        .generations = static_cast<std::int32_t>(state.range(2)),
        .has_coded = 1U,
        .width = coded.width,
        .height = coded.height,
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, settings), uploaded_value(harness, rasm_metal_grid_origin{})).and_then([&](const auto& held) {
            const auto& [record, origin] = held;
            return filter_of(harness, extent, {.entry = "jpeg", .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = origin}}})
                .transform(scaled(static_cast<std::size_t>(settings.generations)));
        });
    });
}

[[gnu::aligned(128)]] auto video_sync_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto sync = [&extent](std::uint32_t frame) {
        return Video_sync{
            .interlace = 0.5F,
            .jitter = 2.0F,
            .wrinkle = 3.0F,
            .wrinkle_band = 24.0F,
            .switching = 6.0F,
            .switch_band = 18.0F,
            .crest = static_cast<float>(extent.height) * 0.35F,
            .bounce = 1.5F,
            .lines = video_lines,
            .seed = default_seed(frame),
        };
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, rasm_metal_grid_origin{}), ramp_of(harness, 9U, 0U)).and_then([&](const auto& held) {
            const auto& [origin, taps] = held;
            return generator_of(harness,
                extent,
                {.entry = "video_sync", .buffers = {{.index = 1, .buffer = origin}}, .textures = {{.index = 1, .texture = taps}}},
                uploaded_value(harness, sync(0U)),
                uploaded_value(harness, sync(1U)));
        });
    });
}

[[gnu::aligned(128)]] auto color_program_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Program_row& row) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return row.steps(harness, extent).and_then([&](std::vector<Program_step> inner) {
            const auto program =
                std::array{
                    std::vector{Program_step{.function = "unpremultiply", .record = empty_record_bytes()}},
                    std::move(inner),
                    std::vector{Program_step{.function = "premultiply", .record = empty_record_bytes()}},
                }
                | std::views::join
                | std::ranges::to<std::vector>();
            return stitched_of(harness,
                extent,
                program | std::views::transform(&Program_step::function) | std::ranges::to<std::vector>(),
                program | std::views::transform(&Program_step::record) | std::views::join | std::ranges::to<std::vector>(),
                program | std::views::transform(&Program_step::reads) | std::views::join | std::ranges::to<std::vector>());
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_finish(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/finish/uniform_diffusion", uniform_diffusion_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/finish/palette/diffusion", palette_diffusion_case, context), "colors", palette_sizes);
    std::ranges::for_each(palette_rows, [&](const Palette_row& row) {
        sized_with_param(*benchmark::RegisterBenchmark(std::format("imaging/finish/palette/{}", row.name), palette_dither_case, context, row), "colors", palette_sizes);
    });
    sized(*benchmark::RegisterBenchmark("imaging/finish/damage_marks", damage_marks_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/finish/flicker_gain", flicker_gain_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/finish/glitch_offsets", glitch_offsets_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/finish/glitch_corruption", glitch_corruption_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/finish/jpeg", jpeg_case, context), "generations", jpeg_generations);
    sized(*benchmark::RegisterBenchmark("imaging/finish/video_sync", video_sync_case, context));
    std::ranges::for_each(
        program_rows, [&](const Program_row& row) { sized(*benchmark::RegisterBenchmark(std::format("imaging/finish/color_program/{}", row.name), color_program_case, context, row)); });
}

}
