#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <expected>
#include <format>
#include <ranges>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/channels.h"
#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/matte.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Stitched_graph;

// --- [MODELS] --------------------------------------------------------------------------

struct Composite_row {
    std::string_view name;
    Blending_mode_code mode;
    Pixel_alpha_composition_mode_code alpha;
    std::uint32_t masks;
};

struct Lut_row {
    std::string_view name;
    Lut_interpolation_code interpolation;
    std::uint32_t size;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<Composite_row, 6> composite_rows{
    Composite_row{.name = "imaging/color/composited/normal", .mode = blending_mode_code_normal, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U},
    Composite_row{.name = "imaging/color/composited/multiply", .mode = blending_mode_code_multiply, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U},
    Composite_row{.name = "imaging/color/composited/soft_light", .mode = blending_mode_code_soft_light, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U},
    Composite_row{.name = "imaging/color/composited/hue", .mode = blending_mode_code_hue, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U},
    Composite_row{.name = "imaging/color/composited/dissolve", .mode = blending_mode_code_dissolve, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U},
    Composite_row{.name = "imaging/color/composited/masked_plus", .mode = blending_mode_code_overlay, .alpha = pixel_alpha_composition_mode_code_plus, .masks = 2U},
};

constexpr std::array<Lut_row, 3> lut_rows{
    Lut_row{.name = "imaging/color/lut_trilinear_17", .interpolation = lut_interpolation_code_trilinear, .size = 17U},
    Lut_row{.name = "imaging/color/lut_tetrahedral_17", .interpolation = lut_interpolation_code_tetrahedral, .size = 17U},
    Lut_row{.name = "imaging/color/lut_tetrahedral_33", .interpolation = lut_interpolation_code_tetrahedral, .size = 33U},
};

constexpr Primary_parameters default_primary{
    .offset = {.x = 0.01F, .y = 0.0F, .z = -0.01F},
    .anchor = 0.18F,
    .scale = {.x = 1.08F, .y = 1.02F, .z = 0.96F},
    .black = 0.0F,
    .white = 1.0F,
    .power = {.x = 1.05F, .y = 1.0F, .z = 0.98F},
    .luminance = rec709_luminance,
    .saturation = 1.12F,
    .vibrance = 0.25F,
    .clamp_black = 0.0F,
    .clamp_white = 65504.0F,
};

constexpr Gamut_compression_parameters default_gamut{
    .threshold = {.x = 0.815F, .y = 0.803F, .z = 0.880F},
    .scale = {.x = 0.332F, .y = 0.311F, .z = 0.266F},
    .power = 1.2F,
    .inverted = 0U,
};

constexpr Transfer_gamma_parameters default_gamma{
    .transfer = {.inverted = 0U},
    .exponent = 2.4F,
    .offset = 0.055F,
};

constexpr Aces_rendering default_aces_rendering{
    .aab_from_cone = {.c0 = {.x = 0.46F, .y = 0.46F, .z = 0.08F}, .c1 = {.x = 0.2F, .y = 0.7F, .z = 0.1F}, .c2 = {.x = 0.05F, .y = 0.15F, .z = 0.8F}},
    .cone_from_aab = {.c0 = {.x = 2.0F, .y = -1.2F, .z = 0.2F}, .c1 = {.x = -0.5F, .y = 1.8F, .z = -0.3F}, .c2 = {.x = 0.0F, .y = -0.2F, .z = 1.3F}},
    .reach_to_cone = identity_mat3(),
    .reach_from_cone = identity_mat3(),
    .limit_to_cone = identity_mat3(),
    .limit_from_cone = identity_mat3(),
    .adaptation = 0.5F,
    .white = 1.0F,
    .gamma = 0.59F,
    .ceiling = 100.0F,
    .forward_limit = 100.0F,
    .inverse_limit = 100.0F,
    .s2 = 0.18F,
    .m2 = 1.0F,
    .limit_j = 100.0F,
    .mid_j = 50.0F,
    .saturation = 1.0F,
    .saturation_threshold = 0.2F,
    .compression = 0.4F,
    .chroma_scale = 1.0F,
    .focus_distance = 1.35F,
    .lower_hull_gamma_inverse = 0.87F,
    .nominal_hues = {0.0F, 60.0F, 120.0F, 180.0F, 240.0F, 300.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F},
    .nominal_counts = {0, 60, 120, 180, 240, 300, 0, 0, 0, 0, 0, 0},
    .nominal_length = 6U,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stitched_workload(const Compute_harness& harness, Extent extent, std::vector<std::string> steps, std::vector<std::byte> records, std::vector<id<MTLAllocation>> indirect)
    -> std::expected<Workload, Compute_error> {
    return joined(uploaded(harness, records),
        uploaded_value(harness, rasm_metal_grid_origin{}),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        image_of(harness, extent, 0U),
        image_of(harness, extent, 1U))
        .transform([&](const auto& held) {
            const auto& [step_buffer, origin, output, first, second] = held;
            const auto frame = [&](id<MTLTexture> source) {
                return Dispatch{
                    .entry = "color_program",
                    .grid = extent.size(),
                    .buffers = {{.index = 0, .buffer = step_buffer}, {.index = 1, .buffer = origin}},
                    .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                    .indirect_resources = indirect,
                    .stitched = Stitched_graph{.function_name = "color_run", .steps = steps},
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
}

auto cube_texture_of(const Compute_harness& harness, std::uint32_t size) -> std::expected<id<MTLTexture>, Compute_error> {
    const std::uint32_t total = size * size * size;
    const std::uint32_t width = size * size;
    const std::uint32_t height = size;
    const float inv = 1.0F / static_cast<float>(std::max(1U, size - 1U));
    const auto entries = std::views::indices(total) | std::views::transform([size, inv](std::uint32_t idx) {
        const float red = static_cast<float>(idx % size) * inv;
        const float green = static_cast<float>((idx / size) % size) * inv;
        const auto layer = idx / (size * size);
        const float blue = static_cast<float>(layer) * inv;
        return std::array{std::pow(red, 0.95F), green * 1.02F, std::pow(blue, 1.05F), 1.0F};
    }) | std::ranges::to<std::vector>();
    return harness.texture(MTLSizeMake(width, height, 1), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

auto curve_table_of(const Compute_harness& harness, std::uint32_t rows) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t cols = 8U;
    const auto entries = std::views::indices(rows * cols) | std::views::transform([](std::uint32_t idx) -> std::array<float, 4> {
        const std::uint32_t col = idx % cols;
        return col == 0U   ? std::array{4.0F, 1.0F, 0.0F, 0.0F}
               : col <= 4U ? std::array{static_cast<float>(col - 1U) / 3.0F, std::pow(static_cast<float>(col - 1U) / 3.0F, 0.9F), 1.0F, 0.0F}
                           : std::array{1.0F, 1.0F, 1.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    return harness.texture(MTLSizeMake(cols, rows, 1), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

auto zone_table_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t cols = 8U;
    constexpr std::uint32_t rows = 4U;
    const auto entries = std::views::indices(rows * cols) | std::views::transform([](std::uint32_t idx) -> std::array<float, 4> {
        const std::uint32_t col = idx % cols;
        return col == 0U   ? std::array{static_cast<float>(zone_curve_code_forward), 0.5F, 1.0F, 0.0F}
               : col == 1U ? std::array{1.0F, 0.0F, 0.0F, 0.0F}
               : col == 2U ? std::array{3.0F, 0.0F, 0.0F, 0.0F}
               : col <= 5U ? std::array{static_cast<float>(col - 3U) * 0.5F, static_cast<float>(col - 3U) * 0.5F, 1.0F, 0.0F}
                           : std::array{1.0F, 1.0F, 1.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    return harness.texture(MTLSizeMake(cols, rows, 1), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto grade_chain_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const std::vector<std::string> steps{"unpremultiply", "primary", "gamut_compression", "aces_fitted", "transfer_gamma", "premultiply"};
        const std::array parts{
            empty_record_bytes(),
            record_bytes(default_primary),
            record_bytes(default_gamut),
            empty_record_bytes(),
            record_bytes(default_gamma),
            empty_record_bytes(),
        };
        return stitched_workload(harness, extent, steps, concat_records(parts), {});
    });
}

[[gnu::aligned(128)]] auto lut_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Lut_row row) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(cube_texture_of(harness, row.size), ramp_of(harness, 256U, 0U)).and_then([&](const auto& held) {
            const auto& [lattice, curve_tex] = held;
            const Cube_parameters cube_params{
                .interpolation = row.interpolation,
                .size = row.size,
                .domain_minimum = {0.0F, 0.0F, 0.0F},
                .domain_maximum = {1.0F, 1.0F, 1.0F},
                .lattice = table_handle(lattice),
            };
            const Channel_curve_parameters curve_params{
                .table = table_handle(curve_tex),
                .domain_minimum = {0.0F, 0.0F, 0.0F},
                .domain_maximum = {1.0F, 1.0F, 1.0F},
                .red = {.rising = 1U, .start = 0, .end = 255},
                .green = {.rising = 1U, .start = 0, .end = 255},
                .blue = {.rising = 1U, .start = 0, .end = 255},
                .length = 256U,
                .flags = channel_curve_flag_none,
                .hue_adjust = 1U,
            };
            const Range_parameters range_params{.gain = 0.98F, .offset = 0.01F, .low = 0.0F, .high = 1.0F};
            const Cdl_parameters cdl_params{
                .forward = 1U,
                .clamps = 1U,
                .slope = {.x = 1.04F, .y = 1.0F, .z = 0.97F},
                .offset = {.x = 0.01F, .y = 0.0F, .z = -0.01F},
                .power = {.x = 1.02F, .y = 1.0F, .z = 0.99F},
                .saturation = 1.08F,
                .luma = rec709_luminance,
            };
            const Affine_parameters affine_params{.matrix = identity_mat4()};
            const std::vector<std::string> steps{"cube", "channel_curve", "range", "cdl", "affine"};
            const std::array parts{record_bytes(cube_params), record_bytes(curve_params), record_bytes(range_params), record_bytes(cdl_params), record_bytes(affine_params)};
            return stitched_workload(harness, extent, steps, concat_records(parts), {lattice, curve_tex});
        });
    });
}

[[gnu::aligned(128)]] auto transfers_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Log_curve_parameters log_curve{
            .log2_slope = {.x = 0.15F, .y = 0.15F, .z = 0.15F},
            .log_side_offset = {.x = 0.5F, .y = 0.5F, .z = 0.5F},
            .lin_side_slope = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
            .lin_side_offset = {.x = 0.01F, .y = 0.01F, .z = 0.01F},
            .has_camera = 1U,
            .lin_side_break = {.x = 0.02F, .y = 0.02F, .z = 0.02F},
            .linear_slope = {.x = 5.0F, .y = 5.0F, .z = 5.0F},
        };
        const Log_parameters log_params{.curve = log_curve, .inverted = 0U};
        const Exponent_parameters exp_params{
            .mon_curve = 1U,
            .mirror = 1U,
            .pass_thru = 0U,
            .forward = 1U,
            .power = {.x = 2.2F, .y = 2.2F, .z = 2.2F},
            .offset = {.x = 0.055F, .y = 0.055F, .z = 0.055F},
        };
        const Transfer_pq_parameters pq_params{.transfer = {.inverted = 0U}, .range = {.white = 100.0F, .peak = 10000.0F}};
        const Transfer_hlg_parameters hlg_params{.transfer = {.inverted = 0U}, .range = {.white = 100.0F, .peak = 1000.0F}, .luminance = rec709_luminance};
        const Transfer_parameters aces_cc_params{.inverted = 0U};
        const Transfer_log_parameters tlog_params{
            .transfer = {.inverted = 0U},
            .curve = log_curve,
            .has_lower = 1U,
            .lower = lower_segment_code_power,
            .joint = 0.02F,
            .below = log_curve,
            .scale = 1.0F,
            .shift = 0.01F,
            .exponent = 1.5F,
        };
        const std::vector<std::string> steps{"log", "exponent", "transfer_gamma", "transfer_pq", "transfer_hlg", "transfer_aces_cc", "transfer_log"};
        const std::array parts{
            record_bytes(log_params),
            record_bytes(exp_params),
            record_bytes(default_gamma),
            record_bytes(pq_params),
            record_bytes(hlg_params),
            record_bytes(aces_cc_params),
            record_bytes(tlog_params),
        };
        return stitched_workload(harness, extent, steps, concat_records(parts), {});
    });
}

[[gnu::aligned(128)]] auto grading_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(zone_table_of(harness), curve_table_of(harness, 4U), curve_table_of(harness, 8U), ramp_of(harness, 64U, 0U), ramp_of(harness, 64U, 1U)).and_then([&](const auto& held) {
            const auto& [zones, rgb_curves, hue_curves, ramp_colors, ramp_opacity] = held;
            const Tone_parameters tone_params{.zones = table_handle(zones), .style = default_style(), .zone_count = 1U};
            const Rgb_curve_parameters rgb_params{.curves = table_handle(rgb_curves), .style = default_style(), .preserve_hue = 0.25F};
            const Hue_curve_parameters hue_params{.curves = table_handle(hue_curves), .style = default_style(), .luminance = rec709_luminance};
            const Hue_range_parameters hue_range_params{
                .center = {.x = 0.5F, .y = 0.5F, .z = 0.5F},
                .width = {.x = 0.25F, .y = 0.4F, .z = 0.4F},
                .softness = {.x = 0.1F, .y = 0.1F, .z = 0.1F},
                .style = default_style(),
                .luminance = rec709_luminance,
                .shift = 0.04F,
                .saturation = 1.15F,
                .gain = 1.05F,
                .isolated = 0U,
            };
            const Wheels_parameters wheels_params{
                .global = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                .shadows = {.x = 0.98F, .y = 1.0F, .z = 1.03F},
                .midtones = {.x = 1.02F, .y = 1.0F, .z = 0.99F},
                .highlights = {.x = 1.03F, .y = 1.01F, .z = 0.97F},
                .shadows_end = 0.35F,
                .highlights_start = 0.65F,
                .highlights_end = 1.0F,
                .luminance = rec709_luminance,
            };
            const Ramp_parameters ramp_params{.luminance = rec709_luminance, .offset = 0.0F, .colors = table_handle(ramp_colors), .opacity = table_handle(ramp_opacity)};
            const std::vector<std::string> steps{"primary", "tone", "rgb_curve", "hue_curve", "hue_range", "wheels", "ramp"};
            const std::array parts{
                record_bytes(default_primary),
                record_bytes(tone_params),
                record_bytes(rgb_params),
                record_bytes(hue_params),
                record_bytes(hue_range_params),
                record_bytes(wheels_params),
                record_bytes(ramp_params),
            };
            return stitched_workload(harness, extent, steps, concat_records(parts), {zones, rgb_curves, hue_curves, ramp_colors, ramp_opacity});
        });
    });
}

[[gnu::aligned(128)]] auto tone_curves_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(texel_of(harness, {1.5F, 1.5F, 1.5F, 1.0F}),
            texel_of(harness, {0.2F, 0.2F, 0.2F, 1.0F}),
            texel_of(harness, {2.0F, 2.0F, 2.0F, 1.0F}),
            texel_of(harness, {0.01F, 0.01F, 0.01F, 1.0F}),
            texel_of(harness, {0.45F, 0.42F, 0.38F, 1.0F}))
            .and_then([&](const auto& held) {
                const auto& [stat, log_mean, log_max, log_min, mean_col] = held;
                const Tone_curve_sigmoid_parameters sigmoid{.tone_curve = {.preserve_hue = 0.2F}, .white = 4.0F, .offset = 0.0F, .exponent = 1.2F, .skew = 1.0F, .middle_gray = 0.18F};
                const Tone_curve_segmented_parameters segmented{
                    .tone_curve = {.preserve_hue = 0.0F},
                    .toe = {0.15F, 0.12F},
                    .shoulder = 0.65F,
                    .end = 1.5F,
                    .top = 1.0F,
                    .gamma = 1.05F,
                    .white = 2.0F,
                };
                const Tone_curve_drago_parameters drago{.statistic = table_handle(stat), .tone_curve = {.preserve_hue = 0.1F}, .white = 4.0F, .bias = 0.85F, .scale = 1.0F};
                const Tone_curve_parameters reinhard{.preserve_hue = 0.1F};
                const Tone_curve_reinhard_extended_parameters reinhard_ext{.statistic = table_handle(stat), .tone_curve = {.preserve_hue = 0.1F}, .white = 4.0F};
                const Tone_curve_hable_parameters hable{
                    .statistic = table_handle(stat),
                    .tone_curve = {.preserve_hue = 0.0F},
                    .white = 11.2F,
                    .a = 0.15F,
                    .b = 0.50F,
                    .c = 0.10F,
                    .d = 0.20F,
                    .e = 0.02F,
                    .f = 0.30F,
                };
                const Eetf_parameters eetf{.source = 4000.0F, .peak = 1000.0F, .black = 0.001F, .knee_offset = 0.5F, .signal = {.white = 100.0F, .peak = 10000.0F}};
                const Photoreceptor_parameters photo{
                    .intensity = 0.2F,
                    .has_contrast = 0U,
                    .contrast = 0.6F,
                    .light = 0.5F,
                    .chromatic = 0.5F,
                    .luminance = rec709_luminance,
                    .log_mean = table_handle(log_mean),
                    .log_maximum = table_handle(log_max),
                    .log_minimum = table_handle(log_min),
                    .mean_color = table_handle(mean_col),
                };
                const Film_parameters film{
                    .pre_exposure = 0.0F,
                    .pre_filter = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                    .scale = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                    .rotation = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
                    .multiplier = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                    .log_range = {-6.0F, 6.0F},
                    .toe = {0.15F, 0.12F},
                    .shoulder = {0.75F, 0.85F},
                    .negative_exposure = 0.0F,
                    .negative_density = 1.6F,
                    .backlight = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                    .print_exposure = 0.0F,
                    .print_density = 1.4F,
                    .has_black_point = 0U,
                    .black_point = 0.0F,
                    .post_filter = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                    .weights = rec709_luminance,
                    .midtone_saturation = 1.1F,
                    .midtone_window = {0.5F, 0.35F},
                    .extension = identity_mat4(),
                    .back = identity_mat4(),
                };
                const std::vector<std::string> steps{
                    "negative_desaturation",
                    "tone_curve_sigmoid",
                    "tone_curve_segmented",
                    "tone_curve_drago",
                    "tone_curve_reinhard",
                    "tone_curve_reinhard_extended",
                    "tone_curve_hable",
                    "eetf",
                    "pbr_neutral",
                    "photoreceptor",
                    "film",
                    "aces_fitted",
                };
                const std::array parts{
                    empty_record_bytes(),
                    record_bytes(sigmoid),
                    record_bytes(segmented),
                    record_bytes(drago),
                    record_bytes(reinhard),
                    record_bytes(reinhard_ext),
                    record_bytes(hable),
                    record_bytes(eetf),
                    empty_record_bytes(),
                    record_bytes(photo),
                    record_bytes(film),
                    empty_record_bytes(),
                };
                return stitched_workload(harness, extent, steps, concat_records(parts), {stat, log_mean, log_max, log_min, mean_col});
            });
    });
}

[[gnu::aligned(128)]] auto aces_2_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, default_aces_rendering),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, {.width = 362U, .height = 2U}, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [aces_buf, origin, tables, output, first, second] = held;
                const Aces_parameters aces_params{.tables = table_handle(tables), .rendering = default_aces_rendering, .inverted = 0U};
                const std::array parts{empty_record_bytes(), record_bytes(aces_params), empty_record_bytes()};
                return uploaded(harness, concat_records(parts)).transform([&](id<MTLBuffer> step_buf) {
                    const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                        return {
                            Dispatch{
                                .entry = "aces_rendering",
                                .grid = MTLSizeMake(362U, 2U, 1U),
                                .buffers = {{.index = 0, .buffer = aces_buf}},
                                .textures = {{.index = 0, .texture = tables}},
                            },
                            Dispatch{
                                .entry = "color_program",
                                .grid = extent.size(),
                                .buffers = {{.index = 0, .buffer = step_buf}, {.index = 1, .buffer = origin}},
                                .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                                .indirect_resources = {tables},
                                .stitched = Stitched_graph{.function_name = "color_run", .steps = {"unpremultiply", "aces", "premultiply"}},
                            },
                        };
                    };
                    return Workload{
                        .frames = {frame(first), frame(second)},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * 2U,
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto channels_matte_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(image_of(harness, extent, 2U),
            ramp_of(harness, 256U, 0U),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::identities),
            image_of(harness, extent, 1U, Content::identities))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [secondary, matte_table, origin, output, first, second] = held;
                const Channels_parameters chan_params{
                    .source = table_handle(secondary),
                    .red = channel_source_code_input_red,
                    .green = channel_source_code_source_green,
                    .blue = channel_source_code_input_blue,
                    .alpha = channel_source_code_input_alpha,
                };
                const Matte_parameters matte_params{.table = table_handle(matte_table)};
                const std::vector<std::string> steps{"channels", "matte", "opaque"};
                const std::array parts{record_bytes(chan_params), record_bytes(matte_params), empty_record_bytes()};
                return uploaded(harness, concat_records(parts)).transform([&](id<MTLBuffer> step_buf) {
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = "color_program",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = step_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                            .indirect_resources = {secondary, matte_table},
                            .stitched = Stitched_graph{.function_name = "color_run", .steps = steps},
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

[[gnu::aligned(128)]] auto signal_color_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Signal_color{.color = {0.25F, 0.55F, 0.85F, 1.0F}}),
            uploaded_value(harness, Signal_color{.color = {0.75F, 0.35F, 0.15F, 1.0F}}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [first, second, origin, output] = held;
                const auto frame = [&](id<MTLBuffer> color_buf) {
                    return Dispatch{
                        .entry = "signal_color",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = color_buf}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}},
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

[[gnu::aligned(128)]] auto composited_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Composite_row row) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 2U),
            image_of(harness, extent, 3U),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            uploaded_value(harness, rasm_metal_grid_origin{}))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [backdrop_a, backdrop_b, layer, matte_tex, output, origin] = held;
                const Composited_parameters head{.mode = row.mode, .opacity = 0.78F, .alpha = row.alpha, .masks = row.masks};
                const auto masks = std::views::indices(row.masks) | std::views::transform([&](std::uint32_t idx) {
                    return record_bytes(Mask_parameters{
                        .matte = table_handle(matte_tex),
                        .operation = idx == 0U ? mask_operation_code_multiply : mask_operation_code_add,
                        .inverted = idx % 2U,
                        .key = mask_key_code_luminance,
                        .levels = {0.1F, 0.9F},
                        .luminance = rec709_luminance,
                    });
                }) | std::ranges::to<std::vector>();
                const auto payload = record_bytes(head, concat_records(masks));
                const auto bytes_no_header = std::span{payload}.subspan(sizeof(rasm_metal_step_header));
                return uploaded(harness, bytes_no_header).transform([&](id<MTLBuffer> step_buf) {
                    const auto frame = [&](id<MTLTexture> backdrop) {
                        return Dispatch{
                            .entry = "composited",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = step_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = backdrop}, {.index = 2, .texture = layer}},
                            .indirect_resources = row.masks > 0U ? std::vector<id<MTLAllocation>>{matte_tex} : std::vector<id<MTLAllocation>>{},
                        };
                    };
                    return Workload{
                        .frames = {{frame(backdrop_a)}, {frame(backdrop_b)}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * (3U + row.masks),
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_color(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/color/grade_chain", grade_chain_case, context));
    std::ranges::for_each(lut_rows, [&](const Lut_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, lut_case, context, row)); });
    sized(*benchmark::RegisterBenchmark("imaging/color/transfers", transfers_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/color/grading", grading_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/color/tone_curves", tone_curves_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/color/aces_2", aces_2_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/color/channels_matte", channels_matte_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/color/signal_color", signal_color_case, context));
    std::ranges::for_each(composite_rows, [&](const Composite_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, composited_case, context, row)); });
}

}
