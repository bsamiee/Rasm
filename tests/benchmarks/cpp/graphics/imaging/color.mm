#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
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
#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> lattice_sizes{17, 33};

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
    .clamp_white = 65504.0F
};

constexpr Gamut_compression_parameters default_gamut{.threshold = {.x = 0.815F, .y = 0.803F, .z = 0.880F}, .scale = {.x = 0.332F, .y = 0.311F, .z = 0.266F}, .power = 1.2F, .inverted = 0U};

constexpr Transfer_gamma_parameters default_gamma{.transfer = {.inverted = 0U}, .exponent = 2.4F, .offset = 0.055F};

// --- [MODELS] --------------------------------------------------------------------------

struct Chain_row {
    std::string_view name;
    auto (*build)(const Compute_harness& harness, Extent extent) -> std::expected<Gpu_workload, Compute_error>;
};

struct Cube_row {
    std::string_view name;
    Lut_interpolation_code interpolation;
};

struct Composite_row {
    std::string_view name;
    Blending_mode_code mode;
    Pixel_alpha_composition_mode_code alpha;
    std::uint32_t masks;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cube_texture_of(const Compute_harness& harness, std::uint32_t size) -> std::expected<id<MTLTexture>, Compute_error> {
    const float inverse = 1.0F / static_cast<float>(std::max(1U, size - 1U));
    const auto entries = std::views::indices(size * size * size) | std::views::transform([size, inverse](std::uint32_t at) {
        const auto level = [size, inverse](std::uint32_t axis) { return static_cast<float>(axis % size) * inverse; };
        return std::array{std::pow(level(at), 0.95F), level(at / size) * 1.02F, std::pow(level(at / (size * size)), 1.05F), 1.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(NSUInteger{size} * size, size, 1), entries);
}

auto curve_table_of(const Compute_harness& harness, std::uint32_t rows) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t columns = 8U;
    const auto entries = std::views::indices(rows * columns) | std::views::transform([](std::uint32_t at) -> std::array<float, 4> {
        const std::uint32_t column = at % columns;
        const float knot = (static_cast<float>(column) - 1.0F) / 3.0F;
        return column == 0U ? std::array{4.0F, 1.0F, 0.0F, 0.0F} : column <= 4U ? std::array{knot, std::pow(knot, 0.9F), 1.0F, 0.0F} : std::array{1.0F, 1.0F, 1.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(columns, rows, 1), entries);
}

auto zone_table_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::uint32_t columns = 8U;
    constexpr std::uint32_t rows = 4U;
    const auto entries = std::views::indices(rows * columns) | std::views::transform([](std::uint32_t at) -> std::array<float, 4> {
        const std::uint32_t column = at % columns;
        const float knot = (static_cast<float>(column) - 3.0F) * 0.5F;
        return column == 0U   ? std::array{static_cast<float>(zone_curve_code_forward), 0.5F, 1.0F, 0.0F}
               : column == 1U ? std::array{1.0F, 0.0F, 0.0F, 0.0F}
               : column == 2U ? std::array{3.0F, 0.0F, 0.0F, 0.0F}
               : column <= 5U ? std::array{knot, knot, 1.0F, 0.0F}
                              : std::array{1.0F, 1.0F, 1.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(columns, rows, 1), entries);
}

auto grade_chain(const Compute_harness& harness, Extent extent) -> std::expected<Gpu_workload, Compute_error> {
    return stitched_of(harness,
        extent,
        std::array{step("unpremultiply"), step("primary", default_primary), step("gamut_compression", default_gamut), step("aces_fitted"), step("transfer_gamma", default_gamma), step("premultiply")});
}

auto grading(const Compute_harness& harness, Extent extent) -> std::expected<Gpu_workload, Compute_error> {
    return lift(
        [&](id<MTLTexture> zones, id<MTLTexture> rgb_curves, id<MTLTexture> hue_curves, id<MTLTexture> shaper, id<MTLTexture> ramp_colors, id<MTLTexture> ramp_opacity) {
            const Cdl_parameters cdl{
                .forward = 1U,
                .clamps = 1U,
                .slope = {.x = 1.04F, .y = 1.0F, .z = 0.97F},
                .offset = {.x = 0.01F, .y = 0.0F, .z = -0.01F},
                .power = {.x = 1.02F, .y = 1.0F, .z = 0.99F},
                .saturation = 1.08F,
                .luma = rec709_luminance
            };
            const Wheels_parameters wheels{
                .global = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                .shadows = {.x = 0.98F, .y = 1.0F, .z = 1.03F},
                .midtones = {.x = 1.02F, .y = 1.0F, .z = 0.99F},
                .highlights = {.x = 1.03F, .y = 1.01F, .z = 0.97F},
                .shadows_end = 0.35F,
                .highlights_start = 0.65F,
                .highlights_end = 1.0F,
                .luminance = rec709_luminance,
                .saturation = {.x = 1.0F, .y = 1.0F, .z = 1.0F}
            };
            const Channel_curve_parameters channel_curve{
                .table = table_handle(shaper),
                .domain_minimum = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
                .domain_maximum = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                .red = {.rising = 1U, .start = 0, .end = 255},
                .green = {.rising = 1U, .start = 0, .end = 255},
                .blue = {.rising = 1U, .start = 0, .end = 255},
                .length = 256U,
                .flags = channel_curve_flag_none,
                .hue_adjust = 1U
            };
            const Hue_range_parameters hue_range{
                .within =
                    {.center = {.x = 0.5F, .y = 0.5F, .z = 0.5F},
                        .width = {.x = 0.25F, .y = 0.4F, .z = 0.4F},
                        .softness = {.x = 0.1F, .y = 0.1F, .z = 0.1F},
                        .style = default_style(),
                        .luminance = rec709_luminance},
                .shift = 0.04F,
                .saturation = 1.15F,
                .gain = 1.05F,
                .isolated = 0U
            };
            return stitched_of(harness,
                extent,
                std::array{
                    step("cdl", cdl),
                    step("primary", default_primary),
                    step("wheels", wheels),
                    step("tone", Tone_parameters{.zones = table_handle(zones), .style = default_style(), .zone_count = 1U}, {zones}),
                    step("channel_curve", channel_curve, {shaper}),
                    step("rgb_curve", Rgb_curve_parameters{.curves = table_handle(rgb_curves), .style = default_style(), .preserve_hue = 0.25F}, {rgb_curves}),
                    step("hue_curve", Hue_curve_parameters{.curves = table_handle(hue_curves), .style = default_style(), .luminance = rec709_luminance}, {hue_curves}),
                    step("hue_range", hue_range),
                    step(
                        "ramp", Ramp_parameters{.luminance = rec709_luminance, .offset = 0.0F, .colors = table_handle(ramp_colors), .opacity = table_handle(ramp_opacity)}, {ramp_colors, ramp_opacity})
                });
        },
        zone_table_of(harness),
        curve_table_of(harness, 4U),
        curve_table_of(harness, 8U),
        ramp_of(harness, 256U, 0U),
        ramp_of(harness, 64U, 0U),
        ramp_of(harness, 64U, 1U));
}

auto built(const Compute_harness& harness, const benchmark::State& state, const Chain_row& row) -> std::expected<Gpu_workload, Compute_error> { return row.build(harness, extent_of(state)); }

auto built(const Compute_harness& harness, const benchmark::State& state, const Cube_row& row) -> std::expected<Gpu_workload, Compute_error> {
    const auto size = static_cast<std::uint32_t>(state.range(2));
    return cube_texture_of(harness, size).and_then([&](id<MTLTexture> lattice) {
        const Cube_parameters cube{
            .interpolation = row.interpolation, .size = size, .domain_minimum = {.x = 0.0F, .y = 0.0F, .z = 0.0F}, .domain_maximum = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .lattice = table_handle(lattice)
        };
        return stitched_of(harness, extent_of(state), std::array{step("cube", cube, {lattice})});
    });
}

auto built(const Compute_harness& harness, const benchmark::State& state, const Composite_row& row) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    return lift(
        [&](id<MTLTexture> first, id<MTLTexture> second, id<MTLTexture> layer, id<MTLTexture> matte, id<MTLTexture> output, id<MTLBuffer> origin) {
            const auto masks = std::views::indices(row.masks) | std::views::transform([&](std::uint32_t at) {
                return record_bytes(Mask_parameters{
                    .matte = table_handle(matte),
                    .operation = at == 0U ? mask_operation_code_multiply : mask_operation_code_add,
                    .inverted = at % 2U,
                    .key = mask_key_code_luminance,
                    .levels = {0.1F, 0.9F},
                    .luminance = rec709_luminance
                });
            }) | std::ranges::to<std::vector>();
            const auto record = record_bytes(Composited_parameters{.mode = row.mode, .opacity = 0.78F, .alpha = row.alpha, .masks = row.masks}, concat_records(masks));
            return harness.upload(std::span{record}.subspan(sizeof(metal_step_header))).transform([&](id<MTLBuffer> settings) {
                const auto frame = [&](id<MTLTexture> backdrop) {
                    return Dispatch{
                        .entry = "composited",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = backdrop}, {.index = 2, .texture = layer}},
                        .indirect_resources = row.masks > 0U ? std::vector<id<MTLAllocation>>{matte} : std::vector<id<MTLAllocation>>{}
                    };
                };
                return Gpu_workload{
                    .frames = {{frame(first)}, {frame(second)}}, .output = output, .pixels = extent.pixels(), .bytes = extent.pixels() * texel_bytes * (3U + row.masks), .complexity = extent.pixels()
                };
            });
        },
        image_of(harness, extent, 0U),
        image_of(harness, extent, 1U),
        image_of(harness, extent, 2U),
        image_of(harness, extent, 3U),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        harness.upload(std::views::single(metal_grid_origin{})));
}

template <typename Row>
[[gnu::aligned(128)]] auto color_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Row row) -> void {
    run_workload(state, context, [&](const Compute_harness& harness) { return built(harness, state, row); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_color(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array chain_rows{Chain_row{.name = "imaging/color/grade_chain", .build = grade_chain}, Chain_row{.name = "imaging/color/grading", .build = grading}};
    constexpr std::array cube_rows{
        Cube_row{.name = "imaging/color/cube/trilinear", .interpolation = lut_interpolation_code_trilinear},
        Cube_row{.name = "imaging/color/cube/tetrahedral", .interpolation = lut_interpolation_code_tetrahedral}
    };
    constexpr std::array composite_rows{
        Composite_row{.name = "imaging/color/composited/normal", .mode = blending_mode_code_normal, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U},
        Composite_row{.name = "imaging/color/composited/hue", .mode = blending_mode_code_hue, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U},
        Composite_row{.name = "imaging/color/composited/masked", .mode = blending_mode_code_overlay, .alpha = pixel_alpha_composition_mode_code_plus, .masks = 2U}
    };
    std::ranges::for_each(chain_rows, [&](const Chain_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, color_case<Chain_row>, context, row), resolutions); });
    std::ranges::for_each(cube_rows, [&](const Cube_row& row) {
        sized(*benchmark::RegisterBenchmark(std::string{row.name}, color_case<Cube_row>, context, row), resolutions, Parameter{.name = "lattice", .values = lattice_sizes});
    });
    std::ranges::for_each(composite_rows, [&](const Composite_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, color_case<Composite_row>, context, row), resolutions); });
}

}
