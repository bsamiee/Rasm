#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <string>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/tone.h"
}

namespace imaging {

// --- [VALUES] --------------------------------------------------------------------------

constexpr Tone_curve_parameters paper{.peak = 1, .middle_gray = 0.18F};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto segmented(const Tone_curve_parameters& display) -> Tone_curve_segmented_parameters {
    return {.tone_curve = display, .toe = {0.25F, 0.125F}, .shoulder = 0.75F, .end = 4, .top = 1.25F, .gamma = 1, .white = 3};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each curve shows light as its paper states", "[gpu][color]") {
    constexpr double white = 11.2;
    const auto hable = [](double x) static { return (x * (0.15 * x + 0.1 * 0.5) + 0.2 * 0.02) / (x * (0.15 * x + 0.5) + 0.2 * 0.3) - 0.02 / 0.3; };
    const auto published = [&](std::string function, const auto& settings, auto curve) {
        CAPTURE(function);
        constexpr auto lights = std::to_array<float>({-0.125F, 0, 0.01F, 0.05F, 0.18F, 0.5F, 1, 4, 11.2F, 64});
        const auto source = lights | std::views::transform([](float light) static { return std::array{light, light, light, 0.5F}; }) | std::ranges::to<std::vector>();
        const auto expected = lights | std::views::transform([&](float light) {
            const double shown = curve(std::max(double{light}, 0.0));
            return std::array{shown, shown, shown, 0.5};
        }) | std::ranges::to<std::vector>();
        CHECK_THAT(transform_row(function, settings, source) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{1e-6, 1e-5}));
    };
    published("imaging_tone_curve_rational", tone_curve_reinhard(paper, std::numeric_limits<float>::infinity()), [](double x) static { return x / (1 + x); });
    published("imaging_tone_curve_rational", tone_curve_reinhard(paper, white), [&](double x) { return x * (1 + x / (white * white)) / (1 + x); });
    published("imaging_tone_curve_rational", tone_curve_hable(paper, 0.15F, 0.5F, 0.1F, 0.2F, 0.02F, 0.3F, white), [&](double x) { return hable(x) / hable(white); });
    published("imaging_tone_curve_rational", tone_curve_aces_fitted(paper), [](double x) static {
        const double exposed = 0.6 * x;
        return std::min(exposed * (2.51 * exposed + 0.03) / (exposed * (2.43 * exposed + 0.59) + 0.14), 1.0);
    });
    published("imaging_tone_curve_logarithmic", Tone_curve_logarithmic_parameters{.tone_curve = paper, .white = white, .bias = 0.85F}, [&](double x) {
        return std::log1p(x) / std::log10(1 + white) / std::log(2 + 8 * std::pow(x / white, std::log(0.85) / std::log(0.5)));
    });
    published("imaging_tone_curve_segmented", segmented(paper), [](double x) static {
        const auto level = [](double light) static {
            return light < 0.25 ? 0.125 * std::pow(light / 0.25, 2) : light < 0.75 ? light - 0.125 : 1.25 - 0.625 * std::pow(std::max(4.0 - light, 0.0) / 3.25, 5.2);
        };
        return level(x) / level(3);
    });
    published("imaging_tone_curve_neutral", paper, [](double x) static {
        const double shifted = x - (x < 0.08 ? x - 6.25 * x * x : 0.04);
        return shifted < 0.76 ? shifted : 1 - 0.24 * 0.24 / (shifted + 0.24 - 0.76);
    });
}

TEST_CASE("PBR Neutral moves a bright saturated color toward white as Khronos states", "[gpu][color]") {
    const auto source = std::to_array<std::array<float, 4>>({{4, 1, 0.02F, 1}});
    const double shift = 0.02 - 6.25 * 0.02 * 0.02;
    const double peak = 1 - 0.24 * 0.24 / (4 - shift + 0.24 - 0.76);
    const double kept = 1 / (0.15 * (4 - shift - peak) + 1);
    const auto channel = [&](double light) { return (light - shift) * peak / (4 - shift) * kept + peak * (1 - kept); };
    const std::array expected{channel(4), channel(1), channel(0.02), 1.0};
    CHECK_THAT(transform_row("imaging_tone_curve_neutral", paper, source) | std::views::join, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6, 1e-5}));
}

TEST_CASE("An ACES rendering gives neutral light its flared contrast curve and the inverse recovers the scene light", "[gpu][color]") {
    const auto inverted = GENERATE(false, true);
    CAPTURE(inverted);
    constexpr float white = 1 / 28.13F;
    constexpr float achromatic = 1 / (3 * white);
    constexpr float opponent = 4096;
    constexpr float inverse = 1 / (3 * opponent);
    constexpr metal_packed_float3x3 identity{.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}};
    constexpr Aces_rendering rendering{
        .aab_from_cone = {.c0 = {.x = achromatic, .y = opponent, .z = 0}, .c1 = {.x = achromatic, .y = -opponent, .z = opponent}, .c2 = {.x = achromatic, .y = 0, .z = -opponent}},
        .cone_from_aab = {.c0 = {.x = white, .y = white, .z = white}, .c1 = {.x = 2 * inverse, .y = -inverse, .z = -inverse}, .c2 = {.x = inverse, .y = inverse, .z = -2 * inverse}},
        .reach_to_cone = identity,
        .reach_from_cone = identity,
        .limit_to_cone = identity,
        .limit_from_cone = identity,
        .adaptation = 1,
        .white = white,
        .gamma = 1.125F,
        .ceiling = 1,
        .forward_limit = 1024,
        .inverse_limit = 1.008F,
        .s2 = 0.92F,
        .m2 = 1.047F,
        .limit_j = 100,
        .mid_j = 34,
        .saturation = 1.3F,
        .saturation_threshold = 0.005F,
        .compression = 2.4F,
        .chroma_scale = 1,
        .focus_distance = 1.35F,
        .lower_hull_gamma_inverse = 1 / 1.14F,
        .nominal_hues = {},
        .nominal_counts = {},
        .nominal_length = 0
    };
    const auto neutral = [](float level) static { return std::array{level, level, level, 0.5F}; };
    const auto display_gray = [&](float light) {
        const double level = double(rendering.m2) * std::pow(double(light) / (double(light) + double(rendering.s2)), 1.15);
        return neutral(static_cast<float>(level * level / (level + 0.04)));
    };
    const auto ramp = [](auto sample) static { return std::array{sample(0.0F), sample(0.18F), sample(1.0F), sample(4.0F)}; };
    const auto scene = ramp(neutral);
    const auto display = ramp(display_gray);
    with_image(scene.size(), 1, [&](const Image& image) {
        constexpr NSUInteger hues = 361;
        const Image atlas{.gpu = image.gpu, .extent = MTLSizeMake(hues, 2, 1)};
        const auto tables = image.plane(atlas.pass("imaging_aces_table", {}, {image.uniform(rendering)}), hues);
        const auto handle = std::bit_cast<metal_table_texture>(tables.gpuResourceID);
        const auto settings = [&](bool direction) { return Aces_parameters{.tables = handle, .rendering = rendering, .inverted = static_cast<std::uint32_t>(direction)}; };
        const auto& input = inverted ? display : scene;
        const auto& expected = inverted ? scene : display;
        const auto plane = image.plane(input, input.size());
        CHECK_THAT(image.color_program("imaging_aces", settings(inverted), plane, {tables}) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{1e-6, 5e-4}));
    });
}

TEST_CASE("The ACES rendering for a display of 100 nits has the lightness ACES 2 publishes for its white and its middle gray", "[color]") {
    const auto rendering = imaging_aces_rendering_for(100, rec709_gamut);
    CHECK_THAT(rendering.limit_j, Catch::Matchers::WithinAbs(100, 1e-3));
    CHECK_THAT(rendering.mid_j, Catch::Matchers::WithinAbs(34.0965, 1e-3));
}

TEST_CASE("A picture edited in display space returns to the light that shows it, at any peak, with its hue kept and below zero", "[gpu][color]") {
    const auto peak = GENERATE(0.5F, 1.0F, 4.926F);
    const auto kept = GENERATE(0.0F, 0.4F, 1.0F);
    const auto scene = std::views::iota(-14, 6) | std::views::transform([](int stop) static {
        const auto light = std::exp2(static_cast<float>(stop));
        const std::array shares{std::array{1.0F, 0.6F, 0.35F}, std::array{0.02F, 1.0F, 0.9F}, std::array{0.3F, -0.1F, 1.0F}, std::array{1.0F, 1.0F, 0.0F}};
        const auto& share = shares[static_cast<std::size_t>(stop + 14) % shares.size()];
        return std::array{light * share[0], light * share[1], light * share[2], 1.0F};
    }) | std::ranges::to<std::vector>();
    with_image(scene.size(), 1, [&](const Image& image) {
        const auto returns = [&](const std::string& curve, auto settings, auto within) {
            CAPTURE(curve, peak, kept);
            const auto shown = image.color_program(curve, settings, image.plane(scene, scene.size()), {});
            std::invoke(within, settings).inverted = 1U;
            const auto restored = image.color_program(curve, settings, image.plane(shown, shown.size()), {});
            std::invoke(within, settings).inverted = 0U;
            const auto again = image.color_program(curve, settings, image.plane(restored, restored.size()), {});
            CHECK_THAT(again | std::views::join, Catch::Matchers::RangeEquals(shown | std::views::join, test::Tolerance{2e-5 * double{peak}, 0}));
            CHECK_THAT(restored | std::views::take(10) | std::views::join, Catch::Matchers::RangeEquals(scene | std::views::take(10) | std::views::join, test::Tolerance{1e-6, 1e-2}));
        };
        const Tone_curve_parameters display{.preserve_hue = kept, .peak = peak, .middle_gray = 0.18F, .mirrored = 1U};
        returns("imaging_tone_curve_sigmoid", Tone_curve_sigmoid_parameters{.tone_curve = display, .exponent = 1.5F, .skew = 1, .shown_gray = 0.18F}, &Tone_curve_sigmoid_parameters::tone_curve);
        returns("imaging_tone_curve_sigmoid", Tone_curve_sigmoid_parameters{.tone_curve = display, .exponent = 0.9F, .skew = 3, .shown_gray = 0.1F}, &Tone_curve_sigmoid_parameters::tone_curve);
        returns("imaging_tone_curve_rational", tone_curve_reinhard(display, std::numeric_limits<float>::infinity()), &Tone_curve_rational_parameters::tone_curve);
        returns("imaging_tone_curve_rational", tone_curve_reinhard(display, 16), &Tone_curve_rational_parameters::tone_curve);
        returns("imaging_tone_curve_rational", tone_curve_hable(display, 0.22F, 0.3F, 0.1F, 0.2F, 0.01F, 0.3F, 11.2F), &Tone_curve_rational_parameters::tone_curve);
        returns("imaging_tone_curve_logarithmic", Tone_curve_logarithmic_parameters{.tone_curve = display, .white = 11.2F, .bias = 0.85F}, &Tone_curve_logarithmic_parameters::tone_curve);
        returns("imaging_tone_curve_neutral", display, std::identity{});
    });
}

TEST_CASE("A dimmer display without a black of its own rolls off light below zero as the same light above it", "[gpu][color]") {
    constexpr Eetf_parameters display{.source = 1000, .peak = 400, .black = 0, .knee_offset = 0.5F, .signal = {.white = 203, .peak = 400}};
    const auto shown = transform_row("imaging_eetf", display, std::to_array<std::array<float, 4>>({{0.05F, 0.4F, 3, 1}, {-0.05F, -0.4F, -3, 1}}));
    CHECK_THAT(shown[1] | std::views::take(3), Catch::Matchers::RangeEquals(shown[0] | std::views::take(3) | std::views::transform(std::negate{}), test::Tolerance{1e-6}));
    CHECK(shown[0][0] > 0.04F);
}

TEST_CASE("A brighter display keeps middle gray and shows endless light at its peak", "[gpu][color]") {
    const auto peak = GENERATE(1.0F, 4.926F);
    const auto source = std::to_array<std::array<float, 4>>({{0.18F, 0.18F, 0.18F, 1}, {std::numeric_limits<float>::infinity(), 1, 0, 1}});
    const Tone_curve_parameters display{.peak = peak, .middle_gray = 0.18F};
    const auto reaches = [&](const std::string& curve, const auto& settings, double gray) {
        CAPTURE(curve, peak);
        const auto shown = transform_row(curve, settings, source);
        CHECK_THAT(shown[0][0], Catch::Matchers::WithinRel(gray, 1e-5));
        CHECK_THAT(shown[1][0], Catch::Matchers::WithinRel(double{peak}, 1e-5));
    };
    reaches("imaging_tone_curve_sigmoid", Tone_curve_sigmoid_parameters{.tone_curve = display, .exponent = 1.5F, .skew = 1, .shown_gray = 0.18F}, 0.18);
    reaches("imaging_tone_curve_rational", tone_curve_reinhard(display, std::numeric_limits<float>::infinity()), 0.18 / 1.18);
    reaches("imaging_tone_curve_rational", tone_curve_aces_fitted(display), 0.108 * (2.51 * 0.108 + 0.03) / (0.108 * (2.43 * 0.108 + 0.59) + 0.14));
    reaches("imaging_tone_curve_neutral", display, 0.14);
}

}
