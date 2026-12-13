#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/optics/flares.h"
}

using Catch::Matchers::WithinAbs;
using rasm::test::approx_vec;
using rasm::test::metal::Buffer_binding;
using rasm::test::metal::checked;
using rasm::test::metal::Compute_harness;
using rasm::test::metal::Texture_binding;
using rasm::test::metal::upload_buffer;

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double fp32_tolerance = 2e-6;
constexpr double transfer_tolerance = 2e-5;
constexpr double pq_relative_tolerance = 2e-4;
constexpr double gamut_inverse_tolerance = 3e-4;
constexpr float unwritten = -9999.0F;
constexpr float nan_value = std::numeric_limits<float>::quiet_NaN();
constexpr std::array<float, 4> sentinel{unwritten, unwritten, unwritten, unwritten};
static_assert(sizeof(std::array<float, 4>) == 4 * sizeof(float) && sizeof(std::array<float, 2>) == 2 * sizeof(float));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GPU]

constexpr auto guard_of(std::type_identity<std::array<float, 4>>) -> std::array<float, 4> { return sentinel; }

constexpr auto guard_of(std::type_identity<std::array<float, 2>>) -> std::array<float, 2> { return {unwritten, unwritten}; }

template <typename Output = std::array<float, 4>, std::ranges::contiguous_range Inputs>
auto compute(std::string_view entry, const Inputs& input) -> std::vector<Output> {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto source = upload_buffer(harness, input);
        constexpr Output guard = guard_of(std::type_identity<Output>{});
        constexpr std::size_t padding = std::tuple_size_v<std::array<float, 4>> / std::tuple_size_v<Output>;
        const std::vector initialized(input.size() + (2 * padding), guard);
        const auto destination = upload_buffer(harness, initialized);
        const std::array bindings{
            Buffer_binding{.index = 0, .buffer = source},
            Buffer_binding{.index = 1, .buffer = destination, .offset = padding * sizeof(Output)},
        };
        checked(harness.dispatch(entry, MTLSizeMake(input.size(), 1, 1), bindings));
        const auto observed = checked(harness.read<Output>(destination));
        REQUIRE(observed.size() == initialized.size());
        CHECK(std::ranges::equal(observed | std::views::take(padding), initialized | std::views::take(padding)));
        CHECK(std::ranges::equal(observed | std::views::drop(input.size() + padding), initialized | std::views::take(padding)));
        return observed | std::views::drop(padding) | std::views::take(input.size()) | std::ranges::to<std::vector>();
    }
}

constexpr auto composite = [](std::span<const std::array<float, 4>> backdrop,
                               std::span<const std::array<float, 4>> source,
                               Composited_parameters parameters,
                               rasm_metal_grid_origin origin = {}) static -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        REQUIRE(backdrop.size() == source.size());
        REQUIRE(origin.x < source.size());
        REQUIRE(origin.y == 0U);
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const MTLSize extent = MTLSizeMake(source.size(), 1, 1);
        const auto texture = [&](std::span<const std::array<float, 4>> pixels, MTLTextureUsage usage) {
            return checked(harness.texture(extent, MTLPixelFormatRGBA32Float, usage, std::as_bytes(pixels), pixels.size_bytes()));
        };
        const std::vector initialized(source.size(), sentinel);
        const auto output = texture(initialized, MTLTextureUsageShaderWrite);
        const std::array textures{
            Texture_binding{.index = 0, .texture = output},
            Texture_binding{.index = 1, .texture = texture(backdrop, MTLTextureUsageShaderRead)},
            Texture_binding{.index = 2, .texture = texture(source, MTLTextureUsageShaderRead)},
        };
        const std::array bindings{
            Buffer_binding{.index = 0, .buffer = upload_buffer(harness, std::array{parameters})},
            Buffer_binding{.index = 1, .buffer = upload_buffer(harness, std::array{origin})},
        };
        checked(harness.dispatch("composited", MTLSizeMake(source.size() - origin.x, 1, 1), bindings, {}, textures));
        return checked(harness.read_texture<std::array<float, 4>>(output));
    }
};

// --- [REFERENCE]

constexpr auto luminance = [](const auto& pixel) { return (0.30 * static_cast<double>(pixel[0])) + (0.59 * static_cast<double>(pixel[1])) + (0.11 * static_cast<double>(pixel[2])); };

constexpr auto saturation = [](const auto& pixel) {
    const auto rgb = pixel | std::views::take(3);
    return static_cast<double>(std::ranges::max(rgb)) - static_cast<double>(std::ranges::min(rgb));
};

constexpr auto hlg_scene = [](double signal) {
    constexpr double hlg_a = 0.17883277;
    constexpr double hlg_b = 1.0 - (4.0 * hlg_a);
    const double hlg_c = 0.5 - (hlg_a * std::log(4.0 * hlg_a));
    return signal <= 0.5 ? std::pow(signal / std::numbers::sqrt3, 2.0) : (std::exp((signal - hlg_c) / hlg_a) + hlg_b) / 12.0;
};

constexpr auto acescc_code = [](double light) {
    constexpr double toe = 0x1p-16;
    return (std::log2(std::max(toe, light < 2.0 * toe ? toe + (light / 2.0) : light)) + 9.72) / 17.52;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

TEST_CASE("ST 2084 PQ anchors and negative light clamp survive GPU encoding and decoding", "[gpu][color]") {
    const auto [nits, signal] = GENERATE(table<float, double>({
        {0.0F, 0.0000007309559026},
        {100.0F, 0.508078421517399},
        {1000.0F, 0.751827096247041},
        {10000.0F, 1.0},
        {-100.0F, 0.0000007309559026},
    }));
    const float white = GENERATE(100.0F, 200.0F);
    const double light = static_cast<double>(std::max(nits, 0.0F)) / static_cast<double>(white);
    CAPTURE(nits, signal, white);
    const auto actual = compute<std::array<float, 2>>("pq_probe", std::views::single(std::array{nits / white, static_cast<float>(signal), white, 10000.0F})).front();
    CHECK_THAT(actual[0], Catch::Matchers::WithinAbs(signal, 1e-9) || Catch::Matchers::WithinRel(signal, pq_relative_tolerance));
    CHECK_THAT(actual[1], WithinAbs(light, transfer_tolerance) || Catch::Matchers::WithinRel(light, pq_relative_tolerance));
}

TEST_CASE("PQ negative signal decodes to black rather than a nonfinite luminance", "[gpu][color]") {
    const auto actual = compute<std::array<float, 2>>("pq_probe", std::views::single(std::array{0.0F, -0.1F, 100.0F, 10000.0F})).front();
    CHECK_THAT(actual, approx_vec(std::array{0.0000007309559026, 0.0}, 1e-9, transfer_tolerance));
}

TEST_CASE("BT.2100 HLG transfer preserves the square-root and logarithmic seam", "[gpu][color]") {
    const float signal = GENERATE(0.0F, 0.125F, 0.4999F, 0.5F, 0.5001F, 0.75F, 1.0F);
    const double scene = hlg_scene(static_cast<double>(signal));
    CAPTURE(signal, scene);
    const auto actual = compute<std::array<float, 2>>("hlg_probe", std::views::single(std::array{static_cast<float>(scene), signal, 0.0F, 0.0F})).front();
    CHECK_THAT(actual, approx_vec(std::array{static_cast<double>(signal), scene}, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("BT.2100 HLG OOTF scales chromatic and seam-adjacent signals by scene luminance", "[gpu][color]") {
    const std::array<float, 4> signal = GENERATE(std::array{0.4999F, 0.5F, 0.5001F, 1000.0F}, std::array{0.75F, 0.25F, 0.875F, 2000.0F}, std::array{0.25F, 0.25F, 0.25F, 500.0F});
    CAPTURE(signal);
    const std::array<double, 4> scene{hlg_scene(static_cast<double>(signal[0])), hlg_scene(static_cast<double>(signal[1])), hlg_scene(static_cast<double>(signal[2])), 1.0};
    const double luma = (0.2627 * scene[0]) + (0.6780 * scene[1]) + (0.0593 * scene[2]);
    const double gamma = 1.2 + (0.42 * std::log10(static_cast<double>(signal[3]) / 1000.0));
    const double gain = std::pow(luma, gamma) / luma;
    const std::array<double, 4> expected{scene[0] * gain, scene[1] * gain, scene[2] * gain, static_cast<double>(signal[3])};
    const auto display = compute("hlg_display", std::views::single(signal));
    CHECK_THAT(display.front(), approx_vec(expected, fp32_tolerance, transfer_tolerance));
    const std::array<float, 4> reference_display{static_cast<float>(expected[0]), static_cast<float>(expected[1]), static_cast<float>(expected[2]), signal[3]};
    CHECK_THAT(compute("hlg_signal", std::views::single(reference_display)).front(), approx_vec(signal, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("ACEScc encoding maps the toe and its two sides to the published log2 scale", "[gpu][color]") {
    constexpr float toe = 0x1p-16F;
    const float light = GENERATE_COPY(-1.0F, 0.0F, toe / 2.0F, toe, 2.0F * toe * 0.99F, 2.0F * toe, 2.0F * toe * 1.01F, 0.18F, 1.0F, 65504.0F);
    const double signal = acescc_code(static_cast<double>(light));
    const double bounded = static_cast<double>(std::max(light, 0.0F));
    CAPTURE(light, signal);
    const auto actual = compute<std::array<float, 2>>("acescc_probe", std::views::single(std::array{light, static_cast<float>(signal), 0.0F, 0.0F})).front();
    CHECK_THAT(actual, approx_vec(std::array{signal, bounded}, 1e-7, transfer_tolerance));
}

TEST_CASE("ACEScc decoding clamps above the largest half-float and preserves NaN in both directions", "[gpu][color]") {
    const auto actual = compute<std::array<float, 2>>("acescc_probe", std::array{std::array{nan_value, 2.0F, 0.0F, 0.0F}, std::array{1.0F, nan_value, 0.0F, 0.0F}});
    CHECK(std::isnan(actual[0][0]));
    CHECK_THAT(actual[0][1], WithinAbs(65504.0, 0.0));
    CHECK(std::isnan(actual[1][1]));
}

TEST_CASE("Camera log remains continuous and invertible across its linear join", "[gpu][color]") {
    const float light = GENERATE(-0.5F, 0.0F, 0.4999F, 0.5F, 0.5001F, 1.5F);
    const auto level = static_cast<double>(light);
    const double signal = level <= 0.5 ? 0.375 + (0.75 * level) : 0.75 + (0.5 * std::log2(level + 0.5));
    CAPTURE(light, signal);
    const auto actual = compute<std::array<float, 2>>("camera_log_probe", std::views::single(std::array{light, static_cast<float>(signal), 0.0F, 0.0F})).front();
    CHECK_THAT(actual, approx_vec(std::array{signal, level}, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("Exponent transforms preserve their declared negative-domain extension and moncurve join", "[gpu][color]") {
    const auto [entry, light, signal, decoded] = GENERATE(table<std::string_view, float, double, double>({
        {"exponent_basic", -0.5F, 0.0, 0.0},
        {"exponent_basic", 0.5F, 0.25, 0.5},
        {"exponent_mirror", -0.5F, -0.25, -0.5},
        {"exponent_pass", -0.5F, -0.5, -0.5},
        {"exponent_pass", 0.5F, 0.25, 0.5},
        {"exponent_mon", 0.125F, 0.08, 0.125},
        {"exponent_mon", 0.2499F, 0.159936, 0.2499},
        {"exponent_mon", 0.25F, 0.16, 0.25},
        {"exponent_mon", 0.2501F, 0.1600640064, 0.2501},
        {"exponent_mon", 0.75F, 0.64, 0.75},
        {"exponent_mon_mirror", -0.125F, -0.08, -0.125},
        {"exponent_mon_mirror", -0.75F, -0.64, -0.75},
    }));
    CAPTURE(entry, light, signal);
    const auto actual = compute<std::array<float, 2>>(entry, std::views::single(std::array{light, static_cast<float>(signal), 0.0F, 0.0F})).front();
    CHECK_THAT(actual, approx_vec(std::array{signal, decoded}, fp32_tolerance, transfer_tolerance));
}

TEST_CASE("ACES Reference Gamut Compression fixes neutrals and maps each published limit to zero", "[gpu][color]") {
    const auto [source, expected] = GENERATE(table<std::array<float, 4>, std::array<double, 4>>({
        {{0.0F, 0.0F, 0.0F, 1.0F}, {0.0, 0.0, 0.0, 1.0}},
        {{0.75F, 0.75F, 0.75F, 1.0F}, {0.75, 0.75, 0.75, 1.0}},
        {{-0.25F, -0.25F, -0.25F, 1.0F}, {-0.25, -0.25, -0.25, 1.0}},
        {{1.0F, 0.25F, 0.5F, 1.0F}, {1.0, 0.25, 0.5, 1.0}},
        {{-0.147F, 1.0F, -0.312F, 1.0F}, {0.0, 1.0, 0.0, 1.0}},
        {{1.0F, -0.264F, 0.5F, 1.0F}, {1.0, 0.0, 0.5, 1.0}},
        {{1.0F, -0.1F, -0.2F, 1.0F}, {1.0, 0.03348334022603994, 0.008588461205588094, 1.0}},
        {{1.0F, -0.6F, 0.03F, 1.0F}, {1.0, -0.03392929354671348, 0.05773075715265441, 1.0}},
        {{0.4F, 0.25F, -0.8F, 1.0F}, {0.4, 0.25, -0.008812740805968278, 1.0}},
    }));
    CAPTURE(source, expected);
    const auto compressed = compute("gamut_forward", std::views::single(source));
    CHECK_THAT(compressed.front(), approx_vec(expected, fp32_tolerance, transfer_tolerance));
    const auto rgb = compressed.front() | std::views::take(3);
    CHECK_THAT(std::ranges::max(rgb), WithinAbs(static_cast<double>(std::ranges::max(source | std::views::take(3))), fp32_tolerance));
    const std::array<float, 4> reference{static_cast<float>(expected[0]), static_cast<float>(expected[1]), static_cast<float>(expected[2]), static_cast<float>(expected[3])};
    CHECK_THAT(compute("gamut_inverse", std::views::single(reference)).front(), approx_vec(source, transfer_tolerance, gamut_inverse_tolerance));
}

TEST_CASE("ACES RGC inverse leaves distances beyond its asymptote unchanged", "[gpu][color]") {
    const std::array<float, 4> color = GENERATE(std::array{-1.0F, 1.0F, -1.0F, 1.0F}, std::array{1.0F, -1.0F, -1.0F, 1.0F});
    CAPTURE(color);
    CHECK_THAT(compute("gamut_inverse", std::views::single(color)).front(), approx_vec(color, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Opaque compositing evaluates every declared blend mode on asymmetric colors", "[gpu][color]") {
    constexpr std::array<float, 4> backdrop{0.125F, 0.5F, 0.875F, 1.0F};
    constexpr std::array<float, 4> source{0.75F, 0.25F, 0.375F, 1.0F};
    constexpr std::array<std::pair<Blending_mode_code, std::array<double, 4>>, magic_enum::enum_count<Blending_mode_code>()> rows{
        {
            {blending_mode_code_normal, {0.75, 0.25, 0.375, 1.0}},
            {blending_mode_code_multiply, {0.09375, 0.125, 0.328125, 1.0}},
            {blending_mode_code_screen, {0.78125, 0.625, 0.921875, 1.0}},
            {blending_mode_code_overlay, {0.1875, 0.25, 0.84375, 1.0}},
            {blending_mode_code_darken, {0.125, 0.25, 0.375, 1.0}},
            {blending_mode_code_lighten, {0.75, 0.5, 0.875, 1.0}},
            {blending_mode_code_color_dodge, {0.5, 2.0 / 3.0, 1.0, 1.0}},
            {blending_mode_code_color_burn, {0.0, 0.0, 2.0 / 3.0, 1.0}},
            {blending_mode_code_hard_light, {0.5625, 0.25, 0.65625, 1.0}},
            {blending_mode_code_soft_light, {0.234375, 0.375, 0.84765625, 1.0}},
            {blending_mode_code_difference, {0.625, 0.25, 0.5, 1.0}},
            {blending_mode_code_exclusion, {0.6875, 0.5, 0.59375, 1.0}},
            {blending_mode_code_hue, {0.933125, 0.183125, 0.370625, 1.0}},
            {blending_mode_code_saturation, {0.22625, 0.47625, 0.72625, 1.0}},
            {blending_mode_code_color, {0.765, 0.265, 0.39, 1.0}},
            {blending_mode_code_luminosity, {0.11, 0.485, 0.86, 1.0}},
            {blending_mode_code_add, {0.875, 0.75, 1.25, 1.0}},
            {blending_mode_code_subtract, {-0.625, 0.25, 0.5, 1.0}},
            {blending_mode_code_divide, {1.0 / 6.0, 2.0, 7.0 / 3.0, 1.0}},
            {blending_mode_code_linear_light, {0.625, 0.0, 0.625, 1.0}},
            {blending_mode_code_dissolve, {0.75, 0.25, 0.375, 1.0}},
            {blending_mode_code_linear_burn, {-0.125, -0.25, 0.25, 1.0}},
            {blending_mode_code_darker_color, {0.75, 0.25, 0.375, 1.0}},
            {blending_mode_code_lighter_color, {0.125, 0.5, 0.875, 1.0}},
            {blending_mode_code_vivid_light, {0.25, 0.0, 5.0 / 6.0, 1.0}},
            {blending_mode_code_pin_light, {0.5, 0.5, 0.75, 1.0}},
            {blending_mode_code_hard_mix, {0.0, 0.0, 1.0, 1.0}},
        },
    };
    static_assert(std::ranges::equal(rows | std::views::keys, magic_enum::enum_values<Blending_mode_code>()));
    const auto [mode, expected] = GENERATE_COPY(from_range(rows));
    CAPTURE(magic_enum::enum_name(mode), backdrop, source);
    const auto actual = composite(std::views::single(backdrop), std::views::single(source), {.mode = mode, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK_THAT(actual.front(), approx_vec(expected, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Blend modes resolve their piecewise boundaries and whole-color selections", "[gpu][color]") {
    const auto [mode, backdrop, source, expected] = GENERATE(table<Blending_mode_code, std::array<float, 4>, std::array<float, 4>, std::array<double, 4>>({
        {blending_mode_code_color_dodge, {0.0F, 0.25F, 1.0F, 1.0F}, {1.0F, 1.0F, 0.0F, 1.0F}, {0.0, 1.0, 1.0, 1.0}},
        {blending_mode_code_color_burn, {1.0F, 0.25F, 0.0F, 1.0F}, {0.0F, 0.0F, 1.0F, 1.0F}, {1.0, 0.0, 0.0, 1.0}},
        {blending_mode_code_divide, {0.25F, 0.0F, 0.75F, 1.0F}, {0.0F, 0.0F, 0.5F, 1.0F}, {0.25, 0.0, 1.5, 1.0}},
        {blending_mode_code_darker_color, {0.75F, 0.25F, 0.125F, 1.0F}, {0.125F, 0.875F, 0.625F, 1.0F}, {0.75, 0.25, 0.125, 1.0}},
        {blending_mode_code_lighter_color, {0.75F, 0.25F, 0.125F, 1.0F}, {0.125F, 0.875F, 0.625F, 1.0F}, {0.125, 0.875, 0.625, 1.0}},
        {blending_mode_code_hard_mix, {0.25F, 0.625F, 0.875F, 1.0F}, {0.75F, 0.25F, 0.25F, 1.0F}, {1.0, 0.0, 1.0, 1.0}},
        {blending_mode_code_soft_light, {0.2499F, 0.25F, 0.2501F, 1.0F}, {0.4999F, 0.5F, 0.5001F, 1.0F}, {0.249862510002, 0.25, 0.25015, 1.0}},
        {blending_mode_code_soft_light, {0.2499F, 0.25F, 0.2501F, 1.0F}, {0.875F, 0.875F, 0.875F, 1.0F}, {0.437399999988, 0.4375, 0.4375999925015, 1.0}},
        {blending_mode_code_soft_light, {0.125F, 0.25F, 0.375F, 1.0F}, {0.875F, 0.875F, 0.875F, 1.0F}, {0.2890625, 0.4375, 0.5530293267718458, 1.0}},
        {blending_mode_code_overlay, {0.5F, 0.0F, 1.0F, 1.0F}, {0.75F, 0.25F, 0.375F, 1.0F}, {0.75, 0.0, 1.0, 1.0}},
        {blending_mode_code_hard_light, {0.75F, 0.25F, 0.375F, 1.0F}, {0.5F, 0.0F, 1.0F, 1.0F}, {0.75, 0.0, 1.0, 1.0}},
    }));
    CAPTURE(magic_enum::enum_name(mode), backdrop, source);
    const auto actual = composite(std::views::single(backdrop), std::views::single(source), {.mode = mode, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK_THAT(actual.front(), approx_vec(expected, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Nonseparable PDF blend modes retain their target luminance and saturation when unclipped", "[gpu][color]") {
    constexpr std::array<float, 4> backdrop{0.25F, 0.5F, 0.65F, 1.0F};
    constexpr std::array<float, 4> source{0.625F, 0.375F, 0.4375F, 1.0F};
    const auto [mode, target_lum, target_sat] = GENERATE_COPY(table<Blending_mode_code, double, double>({
        {blending_mode_code_hue, luminance(backdrop), saturation(backdrop)},
        {blending_mode_code_saturation, luminance(backdrop), saturation(source)},
        {blending_mode_code_color, luminance(backdrop), saturation(source)},
        {blending_mode_code_luminosity, luminance(source), saturation(backdrop)},
    }));
    CAPTURE(magic_enum::enum_name(mode), backdrop, source);
    const auto actual = composite(std::views::single(backdrop), std::views::single(source), {.mode = mode, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U}).front();
    CHECK_THAT(luminance(actual), WithinAbs(target_lum, fp32_tolerance));
    CHECK_THAT(saturation(actual), WithinAbs(target_sat, fp32_tolerance));
    CHECK(std::ranges::all_of(actual | std::views::take(3), [](float channel) { return channel >= 0.0F && channel <= 1.0F; }));
}

TEST_CASE("PDF clip_color intersects the color ray with the unit cube without changing luminance", "[gpu][color]") {
    const auto [shifted, expected] = GENERATE(table<std::array<float, 4>, std::array<double, 4>>({
        {{-0.4F, 0.65F, 0.7F, 0.3405F}, {0.0, 0.48281566509115464, 0.5058068872383524, 0.3405}},
        {{0.5F, 0.6F, 1.5F, 0.669F}, {0.601684717208183, 0.6415162454873646, 1.0, 0.669}},
        {{-0.8F, 0.75F, 1.4F, 0.3565F}, {0.0, 0.4777993947254648, 0.6781668828361436, 0.3565}},
        {{-0.1F, 0.9F, 2.0F, 0.721F}, {0.5419077404222048, 0.7600469116497264, 1.0, 0.721}},
    }));
    CAPTURE(shifted);
    const auto actual = compute("clip_probe", std::views::single(shifted)).front();
    CHECK_THAT(actual, approx_vec(expected, fp32_tolerance, fp32_tolerance));
    CHECK_THAT(luminance(actual), WithinAbs(luminance(shifted), fp32_tolerance));
    CHECK(std::ranges::all_of(actual | std::views::take(3), [](float channel) { return channel >= -static_cast<float>(fp32_tolerance) && channel <= 1.0F + static_cast<float>(fp32_tolerance); }));
}

TEST_CASE("Porter-Duff operators integrate the source-only overlap and destination-only regions", "[gpu][color]") {
    constexpr std::array source_color{0.75, 0.125, 0.5};
    constexpr std::array backdrop_color{0.25, 0.875, 0.375};
    constexpr std::array<std::tuple<Pixel_alpha_composition_mode_code, bool, bool, bool, bool>, magic_enum::enum_count<Pixel_alpha_composition_mode_code>()> rows{
        {
            {pixel_alpha_composition_mode_code_src_over, true, true, true, false},
            {pixel_alpha_composition_mode_code_src, true, true, false, false},
            {pixel_alpha_composition_mode_code_src_atop, false, true, true, false},
            {pixel_alpha_composition_mode_code_src_in, false, true, false, false},
            {pixel_alpha_composition_mode_code_src_out, true, false, false, false},
            {pixel_alpha_composition_mode_code_dest, false, false, true, true},
            {pixel_alpha_composition_mode_code_dest_atop, true, false, false, true},
            {pixel_alpha_composition_mode_code_dest_over, true, false, true, true},
            {pixel_alpha_composition_mode_code_dest_in, false, false, false, true},
            {pixel_alpha_composition_mode_code_dest_out, false, false, true, false},
            {pixel_alpha_composition_mode_code_clear, false, false, false, false},
            {pixel_alpha_composition_mode_code_xor, true, false, true, false},
            {pixel_alpha_composition_mode_code_plus, true, true, true, true},
        },
    };
    static_assert(std::ranges::equal(rows | std::views::transform([](const auto& row) { return std::get<0>(row); }), magic_enum::enum_values<Pixel_alpha_composition_mode_code>()));
    const auto [mode, source_only, source_overlap, backdrop_only, backdrop_overlap] = GENERATE_COPY(from_range(rows));
    constexpr std::array alphas{
        std::pair{0.0, 0.0},
        std::pair{0.0, 0.625},
        std::pair{0.0, 1.0},
        std::pair{0.375, 0.0},
        std::pair{0.375, 0.625},
        std::pair{0.375, 1.0},
        std::pair{1.0, 0.0},
        std::pair{1.0, 0.625},
        std::pair{1.0, 1.0},
    };
    const auto premultiplied = [](const auto& colors, double alpha) {
        return std::array{static_cast<float>(colors[0] * alpha), static_cast<float>(colors[1] * alpha), static_cast<float>(colors[2] * alpha), static_cast<float>(alpha)};
    };
    const auto source = alphas | std::views::transform([&](const auto& pair) { return premultiplied(source_color, std::get<0>(pair)); }) | std::ranges::to<std::vector>();
    const auto backdrop = alphas | std::views::transform([&](const auto& pair) { return premultiplied(backdrop_color, std::get<1>(pair)); }) | std::ranges::to<std::vector>();
    const auto result = composite(backdrop, source, {.mode = blending_mode_code_normal, .opacity = 1.0F, .alpha = mode, .masks = 0U});
    REQUIRE(result.size() == alphas.size());
    std::ranges::for_each(std::views::zip(alphas, result), [&, mode](const auto& row) {
        const auto& [alpha, actual] = row;
        const auto [src_alpha, dst_alpha] = alpha;
        const double intersection = src_alpha * dst_alpha;
        const double src = (source_only ? src_alpha - intersection : 0.0) + (source_overlap ? intersection : 0.0);
        const double dst = (backdrop_only ? dst_alpha - intersection : 0.0) + (backdrop_overlap ? intersection : 0.0);
        const std::array<double, 4> expected{
            (src * source_color[0]) + (dst * backdrop_color[0]),
            (src * source_color[1]) + (dst * backdrop_color[1]),
            (src * source_color[2]) + (dst * backdrop_color[2]),
            std::min(1.0, src + dst),
        };
        CAPTURE(magic_enum::enum_name(mode), src_alpha, dst_alpha);
        CHECK_THAT(actual, approx_vec(expected, fp32_tolerance, fp32_tolerance));
    });
}

TEST_CASE("Partial opacity weights the source-only and overlapping regions of a multiply blend", "[gpu][color]") {
    const auto [opacity, expected] = GENERATE(table<float, std::array<float, 4>>({
        {0.0F, {0.125F, 0.25F, 0.375F, 0.5F}},
        {0.5F, {0.2109375F, 0.234375F, 0.390625F, 0.625F}},
        {1.0F, {0.296875F, 0.21875F, 0.40625F, 0.75F}},
    }));
    constexpr std::array<float, 4> backdrop{0.125F, 0.25F, 0.375F, 0.5F};
    constexpr std::array<float, 4> source{0.375F, 0.125F, 0.25F, 0.5F};
    CAPTURE(opacity, backdrop, source);
    const auto actual = composite(
        std::views::single(backdrop), std::views::single(source), {.mode = blending_mode_code_multiply, .opacity = opacity, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK_THAT(actual.front(), approx_vec(expected, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Offset compositing writes only the dispatched pixels and ignores hidden transparent colors", "[gpu][color]") {
    constexpr std::array backdrop{
        std::array{0.25F, 0.125F, 0.5F, 1.0F},
        std::array{0.0F, 0.25F, 0.0F, 0.25F},
        std::array{0.125F, 0.25F, 0.375F, 0.5F},
        std::array{0.75F, 0.125F, 0.25F, 0.0F},
    };
    constexpr std::array source{
        std::array{0.75F, 0.25F, 0.125F, 1.0F},
        std::array{0.5F, 0.0F, 0.0F, 0.5F},
        std::array{0.25F, 0.5F, 0.75F, 0.0F},
        std::array{0.375F, 0.125F, 0.25F, 0.5F},
    };
    const auto actual = composite(backdrop, source, {.mode = blending_mode_code_normal, .opacity = 1.0F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U}, {.x = 1U, .y = 0U});
    const std::array expected{sentinel, std::array{0.5F, 0.125F, 0.0F, 0.625F}, backdrop[2], source[3]};
    REQUIRE(actual.size() == expected.size());
    std::ranges::for_each(std::views::zip(actual, expected), [](const auto& row) static {
        const auto& [got, want] = row;
        CHECK_THAT(got, approx_vec(want, fp32_tolerance, fp32_tolerance));
    });
}

TEST_CASE("Dissolve chooses covered or uncovered pixels rather than interpolating colors", "[gpu][color]") {
    constexpr std::array<float, 4> backdrop{0.25F, 0.875F, 0.375F, 1.0F};
    constexpr std::array<float, 4> source{0.75F, 0.125F, 0.5F, 1.0F};
    constexpr std::size_t samples = 257;
    const auto actual = composite(
        std::vector(samples, backdrop), std::vector(samples, source), {.mode = blending_mode_code_dissolve, .opacity = 0.5F, .alpha = pixel_alpha_composition_mode_code_src_over, .masks = 0U});
    CHECK(std::ranges::all_of(actual, [&](const std::array<float, 4>& value) { return value == backdrop || value == source; }));
    CHECK(std::ranges::contains(actual, source));
    CHECK(std::ranges::contains(actual, backdrop));
}

TEST_CASE("Association and unassociation preserve straight color across partial and endpoint alpha", "[gpu][color]") {
    const auto [straight, premultiplied] = GENERATE(table<std::array<float, 4>, std::array<float, 4>>({
        {{0.75F, -0.25F, 2.0F, 0.25F}, {0.1875F, -0.0625F, 0.5F, 0.25F}},
        {{0.75F, -0.25F, 2.0F, 0.875F}, {0.65625F, -0.21875F, 1.75F, 0.875F}},
        {{0.75F, -0.25F, 2.0F, 0.0F}, {0.75F, -0.25F, 2.0F, 0.0F}},
        {{0.75F, -0.25F, 2.0F, 1.0F}, {0.75F, -0.25F, 2.0F, 1.0F}},
    }));
    CAPTURE(straight, premultiplied);
    const auto associated_pixels = compute("associate_probe", std::views::single(straight));
    CHECK_THAT(associated_pixels.front(), approx_vec(premultiplied, fp32_tolerance, fp32_tolerance));
    CHECK_THAT(compute("unassociate_probe", std::views::single(premultiplied)).front(), approx_vec(straight, fp32_tolerance, fp32_tolerance));
}

TEST_CASE("Flare spectra honor unequal color ranges and midpoint samples", "[gpu][color]") {
    @autoreleasepool {
        const auto [offset, green, blue] = GENERATE(table<float, float, float>({{0.0F, 0.75F, 0.25F}, {0.5F, 1.0F, 0.0F}}));
        constexpr std::array red{1.0F, 0.0F, 0.0F, 1.0F};
        constexpr std::array table{red, red, red, red, std::array{0.0F, 1.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 1.0F, 1.0F}, red, red};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto point = MTLSizeMake(1, 1, 1);
        const auto spectrum = checked(harness.texture(MTLSizeMake(table.size(), 1, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{table})));
        constexpr std::array unmasked{0.0F, 0.0F, 0.0F, 0.0F};
        const auto visibility = checked(harness.texture(point, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{unmasked})));
        const auto output = checked(harness.texture(point, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
        Flare_layer settings{};
        settings.anchor.position = {0.5F, 0.75F};
        settings.frame = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}};
        settings.spectra = {
            .hotspot = {.first = 0U, .count = 3U, .offset = 0.0F},
            .starburst = {.first = 3U, .count = 1U, .offset = 0.0F},
            .bar = {.first = 4U, .count = 2U, .offset = offset},
            .ring = {.first = 6U, .count = 1U, .offset = 0.0F},
            .ghosts = {.first = 0U, .count = 1U, .offset = 0.0F},
        };
        settings.hotspot_size = 1.0F;
        settings.hotspot_band = 1.0F;
        settings.starburst_length = 1.0F;
        settings.bar_gain = 1.0F;
        settings.bar_length = 1.0F;
        settings.bar_thickness = 2.0F;
        settings.bar_turn = {1.0F, 0.0F};
        settings.ring_width = 1.0F;
        settings.ring_band = 1.0F;
        const std::array bindings{
            Buffer_binding{.index = 0, .buffer = upload_buffer(harness, std::views::single(settings))},
            Buffer_binding{.index = 1, .buffer = upload_buffer(harness, std::array{rasm_metal_grid_origin{}})},
        };
        const std::array textures{Texture_binding{.index = 0, .texture = output}, Texture_binding{.index = 1, .texture = spectrum}, Texture_binding{.index = 2, .texture = visibility}};
        checked(harness.dispatch("flare_layer", point, bindings, std::nullopt, textures));
        constexpr float gain = 0.75F * 0.75F;
        rasm::test::metal::assert_pixels(checked(harness.read_texture<std::array<float, 4>>(output)), std::views::single(std::array{0.0F, gain * green, gain * blue, 1.0F}), fp32_tolerance);
    }
}
