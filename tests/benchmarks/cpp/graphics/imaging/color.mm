#import <Metal/Metal.h>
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
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/layers.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/primitives.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;

// --- [VALUES] --------------------------------------------------------------------------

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
    .clamp_white = 65504.0F,
    .lift = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
    .preserve_hue = 0.0F
};

constexpr Gamut_compression_parameters default_gamut{.threshold = {.x = 0.815F, .y = 0.803F, .z = 0.880F}, .scale = {.x = 0.332F, .y = 0.311F, .z = 0.266F}, .power = 1.2F, .inverted = 0U};

constexpr auto default_encoding = [] static {
    auto step = Imaging_transfer{};
    step.curve.law = shading_transfer_law_power;
    step.curve.exponent = {.x = 2.4F, .y = 2.4F, .z = 2.4F};
    step.curve.offset = {.x = 0.055F, .y = 0.055F, .z = 0.055F};
    return step;
}();

// --- [FIXTURES] ------------------------------------------------------------------------

auto cube_texture_of(const Compute_harness& harness, std::uint32_t size) -> std::expected<id<MTLTexture>, Compute_error> {
    const float inverse = 1.0F / static_cast<float>(std::max(2U, size) - 1U);
    const auto entries = std::views::indices(size * size * size) | std::views::transform([size, inverse](std::uint32_t at) {
        const auto level = [size, inverse](std::uint32_t axis) { return static_cast<float>(axis % size) * inverse; };
        return std::array{std::pow(level(at), 0.95F), level(at / size) * 1.02F, std::pow(level(at / (size * size)), 1.05F), 1.0F};
    }) | std::ranges::to<std::vector>();
    return texels_of(harness, MTLSizeMake(NSUInteger{size} * size, size, 1), entries);
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto grade_chain(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    return stitched_of(harness,
        extent_of(state),
        std::array{
            step("unpremultiply"),
            step("primary", default_primary),
            step("gamut_compression", default_gamut),
            step("tone_curve_rational", tone_curve_aces_fitted({.peak = 1.0F, .middle_gray = 0.18F})),
            step("imaging_transfer", default_encoding),
            step("premultiply")
        },
        {.alpha = metal_pixel_alpha_premultiplied});
}

auto grading(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const auto row_of = [](std::size_t knots, float gain, auto value, std::span<const std::array<float, 4>> prefix = {}) static {
        const std::array<std::array<float, 4>, 1> header{{{static_cast<float>(knots), gain, 0.0F, 0.0F}}};
        const auto offset = prefix.size() + header.size();
        const auto points = std::views::indices(std::bit_ceil(offset + knots) - offset) | std::views::transform([&](std::size_t at) {
            const float knot = static_cast<float>(std::min(at, knots - 1U)) / static_cast<float>(knots - 1U);
            return std::array{knot, value(knot), 1.0F, 0.0F};
        });
        return std::views::concat(prefix, header, points) | std::ranges::to<std::vector>();
    };
    const auto table = [&](std::uint32_t rows, std::span<const std::array<float, 4>> row) {
        const auto entries = std::views::repeat(row, rows) | std::views::join | std::ranges::to<std::vector>();
        return texels_of(harness, MTLSizeMake(row.size(), rows, 1U), entries);
    };
    constexpr auto zone_prefix = std::to_array<std::array<float, 4>>({{static_cast<float>(zone_curve_code_forward), 0.5F, 1.0F, 0.0F}, {1.0F}});
    const auto zone = row_of(3U, 0.0F, std::identity{}, zone_prefix);
    const auto curve = row_of(4U, 1.0F, [](float knot) static { return std::pow(knot, 0.9F); });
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
            const auto length = static_cast<std::uint32_t>(shaper.width * shaper.height);
            const Monotonic_span_parameters channel{.rising = 1U, .start = 0, .end = static_cast<std::int32_t>(length - 1U)};
            const Channel_curve_parameters channel_curve{
                .table = table_handle(shaper),
                .domain_minimum = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
                .domain_maximum = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                .red = channel,
                .green = channel,
                .blue = channel,
                .length = length,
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
                .tint = {0.0F, 0.0F, 0.0F, 0.0F},
                .isolated = 0U
            };
            return stitched_of(harness,
                extent_of(state),
                std::array{
                    step("cdl", cdl),
                    step("primary", default_primary),
                    step("wheels", wheels),
                    step("tone", Tone_parameters{.zones = table_handle(zones), .style = default_style(), .zone_count = 1U}, {zones}),
                    step("channel_curve", channel_curve, {shaper}),
                    step("rgb_curve", Rgb_curve_parameters{.curves = table_handle(rgb_curves), .style = default_style(), .preserve_hue = 0.25F}, {rgb_curves}),
                    step("hue_curve", Hue_curve_parameters{.curves = table_handle(hue_curves), .style = default_style(), .luminance = rec709_luminance}, {hue_curves}),
                    step("hue_range", hue_range),
                    step("ramp",
                        Ramp_parameters{.luminance = rec709_luminance, .offset = 0.0F, .darkest = 0.0F, .lightest = 1.0F, .colors = table_handle(ramp_colors), .opacity = table_handle(ramp_opacity)},
                        {ramp_colors, ramp_opacity})
                });
        },
        table(4U, zone),
        table(4U, curve),
        table(8U, curve),
        ramp_of(harness, 256U, 0U),
        ramp_of(harness, 64U, 0U),
        ramp_of(harness, 64U, 1U));
}

auto cube_of(const Compute_harness& harness, const benchmark::State& state, Lut_interpolation_code interpolation) -> std::expected<Gpu_workload, Compute_error> {
    const auto size = static_cast<std::uint32_t>(state.range(2));
    return cube_texture_of(harness, size).and_then([&](id<MTLTexture> lattice) {
        const Cube_parameters cube{
            .interpolation = interpolation,
            .size = size,
            .domain_minimum = {.x = 0.0F, .y = 0.0F, .z = 0.0F},
            .domain_maximum = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
            .lattice = table_handle(lattice),
            .volume = {},
            .kept_tone = 0.0F,
            .kept_color = 0.0F,
            .extended = 0U,
            .reserved = 0U
        };
        return stitched_of(harness, extent_of(state), std::array{step("cube", cube, {lattice})});
    });
}

struct Stack {
    Blending_mode_code mode{blending_mode_code_normal};
    Pixel_alpha_composition_mode_code alpha{pixel_alpha_composition_mode_code_src_over};
    std::uint32_t panes{};
    bool masked{};
};

auto stack_records(const Stack& stack, Extent extent, id<MTLTexture> _Nonnull ground, id<MTLTexture> _Nonnull picture, id<MTLTexture> _Nonnull matte) -> std::vector<Layer_parameters> {
    constexpr std::uint32_t columns = 8U;
    constexpr float reduction = 4.0F;
    const Layer_parameters whole{
        .picture = table_handle(picture),
        .transmission = {},
        .mask = stack.masked ? table_handle(matte) : metal_table_texture{},
        .blending = {.mode = stack.mode, .space = blending_space_code_scene_linear, .white = 1.0F, .grey = 0.18F, .latitude = 0.0F, .luminance = rec709_luminance},
        .opacity = 0.78F,
        .alpha = stack.alpha,
        .fields = 0U,
        .seed = 0U,
        .placed = 0U,
        .corner = 0.0F,
        .frame = {},
        .crop_middle = {0.5F, 0.5F},
        .crop_size = {1.0F, 1.0F}
    };
    auto beneath = whole;
    beneath.picture = table_handle(ground);
    beneath.mask = {};
    beneath.blending.mode = blending_mode_code_normal;
    beneath.opacity = 1.0F;
    beneath.alpha = pixel_alpha_composition_mode_code_src;
    const auto pane = [&](std::uint32_t index) {
        const auto across = (static_cast<float>(index % columns) + 0.5F) / columns;
        const auto down = (static_cast<float>(index / columns) + 0.5F) / columns;
        auto placed = whole;
        placed.placed = 1U;
        placed.corner = 24.0F;
        placed.frame = {.rows = {{reduction, 0.0F}, {0.0F, reduction}, {-reduction * across * static_cast<float>(extent.width), -reduction * down * static_cast<float>(extent.height)}}};
        return placed;
    };
    const auto laid = stack.panes == 0U ? std::vector{whole} : std::views::indices(stack.panes) | std::views::transform(pane) | std::ranges::to<std::vector>();
    return std::views::concat(std::views::single(beneath), laid) | std::ranges::to<std::vector>();
}

auto stack_of(const Compute_harness& harness, const benchmark::State& state, const Stack& stack) -> std::expected<Gpu_workload, Compute_error> {
    struct Frame {
        id<MTLTexture> picture;
        id<MTLBuffer> records;
    };

    const Extent extent = extent_of(state);
    const auto image = [&](std::uint32_t frame) { return image_of(harness, extent, frame, Content::natural, metal_pixel_alpha_premultiplied); };
    return lift(
        [&](id<MTLTexture> ground, id<MTLTexture> matte, id<MTLTexture> first, id<MTLTexture> second, id<MTLBuffer> size, id<MTLTexture> output) {
            const auto records = [&](id<MTLTexture> picture) { return harness.upload(stack_records(stack, extent, ground, picture, matte)); };
            return lift(
                [&](id<MTLBuffer> earlier, id<MTLBuffer> later) {
                    return workload_of(output, std::array{Frame{.picture = first, .records = earlier}, Frame{.picture = second, .records = later}}, [=](const Frame& frame) {
                        const std::vector<test::metal::Buffer_binding> buffers{{.buffer = frame.records}, {.index = 1U, .buffer = size}};
                        return test::metal::Step{test::metal::Render_pass{
                            .label = "layers",
                            .colors = {{.texture = output, .load = MTLLoadActionDontCare}},
                            .draws = {
                                {.vertex_entry = "imaging_layer_corners",
                                    .fragment_entry = "imaging_layer",
                                    .vertex_buffers = buffers,
                                    .fragment_buffers = buffers,
                                    .primitive = MTLPrimitiveTypeTriangleStrip,
                                    .vertex_count = 4U,
                                    .instance_count = 1U + std::max(stack.panes, 1U),
                                    .indirect_resources = {ground, matte, frame.picture}}
                            }
                        }};
                    });
                },
                records(first),
                records(second));
        },
        image(2U),
        image(3U),
        image(0U),
        image(1U),
        harness.upload(std::array{static_cast<std::uint32_t>(extent.width), static_cast<std::uint32_t>(extent.height)}),
        plane_of(harness, extent, MTLPixelFormatRGBA16Float, render_usage));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_color(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const auto stacked = [](Stack stack) static { return std::bind_back(stack_of, stack); };
    constexpr Parameter lattice{.name = "lattice", .values = lattice_sizes};
    register_workload(context, "imaging/color/grade_chain", grade_chain);
    register_workload(context, "imaging/color/grading", grading);
    register_workload(context, "imaging/color/cube/trilinear", std::bind_back(cube_of, lut_interpolation_code_trilinear), lattice);
    register_workload(context, "imaging/color/cube/tetrahedral", std::bind_back(cube_of, lut_interpolation_code_tetrahedral), lattice);
    register_workload(context, "imaging/color/layers/normal", stacked({}));
    register_workload(context, "imaging/color/layers/hue", stacked({.mode = blending_mode_code_hue}));
    register_workload(context, "imaging/color/layers/masked", stacked({.mode = blending_mode_code_overlay, .alpha = pixel_alpha_composition_mode_code_plus, .masked = true}));
    register_workload(context, "imaging/color/layers/titles", stacked({.panes = 40U, .masked = true}));
}

}
