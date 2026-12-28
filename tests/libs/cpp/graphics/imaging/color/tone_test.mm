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
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/shading/color/spaces.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr float endless = std::numeric_limits<float>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto sigmoid = [](Tone_curve_parameters display) static { return Tone_curve_sigmoid_parameters{.tone_curve = display, .exponent = 1.5F, .skew = 1, .shown_gray = 0.18F}; };

constexpr auto reinhard = [](Tone_curve_parameters display) static { return tone_curve_reinhard(display, endless); };

constexpr auto neutral = [](Tone_curve_parameters display) static { return display; };

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each curve shows light as its paper or Khronos states", "[gpu][color]") {
    constexpr double white = 11.2;
    constexpr Tone_curve_parameters paper{.peak = 1, .middle_gray = 0.18F};
    constexpr auto scene = std::to_array<std::array<float, 4>>({{-0.125F, 0, 0.01F, 0.5F}, {0.05F, 0.18F, 0.5F, 0.5F}, {1, 4, 11.2F, 0.5F}, {64, 1, 0.02F, 0.5F}});
    const auto published = [&](std::string function, const auto& settings, auto curve) {
        CAPTURE(function);
        const auto expected = scene | std::views::transform([&](const std::array<float, 4>& color) {
            const auto light = [&](std::size_t at) { return std::max(double(color[at]), 0.0); };
            const auto [red, green, blue] = curve(std::array{light(0), light(1), light(2)});
            return std::array{red, green, blue, double(color[3])};
        }) | std::ranges::to<std::vector>();
        CHECK_THAT(transform_row(std::move(function), settings, scene) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{1e-6, 1e-5}));
    };
    const auto apart = [](auto curve) static { return [curve](const std::array<double, 3>& light) { return std::array{curve(light[0]), curve(light[1]), curve(light[2])}; }; };
    const auto hable = [](double x) static { return (x * (0.15 * x + 0.1 * 0.5) + 0.2 * 0.02) / (x * (0.15 * x + 0.5) + 0.2 * 0.3) - 0.02 / 0.3; };
    published("imaging_tone_curve_rational", reinhard(paper), apart([](double x) static { return x / (1 + x); }));
    published("imaging_tone_curve_rational", tone_curve_reinhard(paper, float(white)), apart([](double x) static { return x * (1 + x / (white * white)) / (1 + x); }));
    published("imaging_tone_curve_rational", tone_curve_hable(paper, 0.15F, 0.5F, 0.1F, 0.2F, 0.02F, 0.3F, float(white)), apart([hable](double x) { return hable(x) / hable(white); }));
    published("imaging_tone_curve_rational", tone_curve_aces_fitted(paper), apart([](double x) static {
        const double exposed = 0.6 * x;
        return std::min(exposed * (2.51 * exposed + 0.03) / (exposed * (2.43 * exposed + 0.59) + 0.14), 1.0);
    }));
    published("imaging_tone_curve_logarithmic", Tone_curve_logarithmic_parameters{.tone_curve = paper, .white = float(white), .bias = 0.85F}, apart([](double x) static {
        return std::log1p(x) / std::log10(1 + white) / std::log(2 + 8 * std::pow(x / white, std::log(0.85) / std::log(0.5)));
    }));
    published("imaging_tone_curve_segmented",
        Tone_curve_segmented_parameters{.tone_curve = paper, .toe = {0.25F, 0.125F}, .shoulder = 0.75F, .end = 4, .top = 1.25F, .gamma = 1, .white = 3},
        apart([](double x) static {
            const auto level = [](double light) static {
                return light < 0.25 ? 0.125 * std::pow(light / 0.25, 2) : light < 0.75 ? light - 0.125 : 1.25 - 0.625 * std::pow(std::max(4.0 - light, 0.0) / 3.25, 5.2);
            };
            return level(x) / level(3);
        }));
    published("imaging_tone_curve_neutral", paper, [](const std::array<double, 3>& light) static {
        const double least = std::ranges::min(light);
        const double offset = least < 0.08 ? least - 6.25 * least * least : 0.04;
        const double peak = std::ranges::max(light) - offset;
        const double pressed = 1 - 0.24 * 0.24 / (peak + 0.24 - 0.76);
        const double kept = 1 / (0.15 * (peak - pressed) + 1);
        const auto channel = [=](double level) { return peak < 0.76 ? level - offset : (level - offset) * pressed / peak * kept + pressed * (1 - kept); };
        return std::array{channel(light[0]), channel(light[1]), channel(light[2])};
    });
}

TEST_CASE("The ACES 2 rendering for 100 nits shows neutral light on its published tone scale, and the inverse returns the scene", "[gpu][color]") {
    constexpr auto scene = std::to_array<std::array<float, 4>>({{0.18F, 0.18F, 0.18F, 1}, {1, 1, 1, 1}, {4, 4, 4, 1}, {0.3F, 0.2F, 0.1F, 1}});
    constexpr std::array published{0.1F, 0.4576F, 0.7872F};
    const auto rendering = imaging_aces_rendering_for(100, rec709_gamut);
    with_image(scene.size(), 1, [&](const Image& image) {
        const Image atlas{.gpu = image.gpu, .extent = MTLSizeMake(imaging_aces_table_width, imaging_aces_table_rows, 1)};
        const auto tables = image.plane(atlas.pass("imaging_aces_table", {}, {image.uniform(rendering)}), imaging_aces_table_width);
        const auto rendered = [&](std::uint32_t inverted, std::span<const std::array<float, 4>> from) {
            const Aces_parameters settings{.tables = std::bit_cast<metal_table_texture>(tables.gpuResourceID), .rendering = rendering, .inverted = inverted};
            return image.color_program("imaging_aces", settings, from, {tables});
        };
        const auto display = rendered(0U, scene);
        std::ranges::for_each(std::views::zip(published, display), [](const auto& row) static {
            const auto& [level, shown] = row;
            CHECK_THAT(shown, Catch::Matchers::RangeEquals(std::array{level, level, level, 1.0F}, test::Tolerance{0, 2e-3}));
        });
        CHECK_THAT(rendered(1U, display) | std::views::join, Catch::Matchers::RangeEquals(scene | std::views::join, test::Tolerance{1e-4, 1e-2}));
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
    constexpr std::size_t stops = 20;
    constexpr std::size_t dark = stops / 2;
    static constexpr auto shares = std::to_array<std::array<float, 3>>({{1, 0.6F, 0.35F}, {0.02F, 1, 0.9F}, {0.3F, -0.1F, 1}, {1, 1, 0}});
    const auto scene = std::views::indices(stops) | std::views::transform([](std::size_t stop) static {
        const float light = std::exp2(static_cast<float>(stop) - 14);
        const auto& [red, green, blue] = shares[stop % shares.size()];
        return std::array{light * red, light * green, light * blue, 1.0F};
    }) | std::ranges::to<std::vector>();
    with_image(stops, 1, [&](const Image& image) {
        const auto returns = [&](const std::string& curve, auto settings) {
            CAPTURE(curve, peak, kept);
            const auto along = [&](std::uint32_t inverted, std::span<const std::array<float, 4>> from) {
                return image.color_program(curve, settings(Tone_curve_parameters{.preserve_hue = kept, .peak = peak, .middle_gray = 0.18F, .mirrored = 1U, .inverted = inverted}), from);
            };
            const auto shown = along(0U, scene);
            const auto restored = along(1U, shown);
            CHECK_THAT(along(0U, restored) | std::views::join, Catch::Matchers::RangeEquals(shown | std::views::join, test::Tolerance{2e-5 * double{peak}, 0}));
            CHECK_THAT(restored | std::views::take(dark) | std::views::join, Catch::Matchers::RangeEquals(scene | std::views::take(dark) | std::views::join, test::Tolerance{1e-6, 1e-2}));
        };
        returns("imaging_tone_curve_sigmoid", sigmoid);
        returns(
            "imaging_tone_curve_sigmoid", [](Tone_curve_parameters display) static { return Tone_curve_sigmoid_parameters{.tone_curve = display, .exponent = 0.9F, .skew = 3, .shown_gray = 0.1F}; });
        returns("imaging_tone_curve_rational", reinhard);
        returns("imaging_tone_curve_rational", [](Tone_curve_parameters display) static { return tone_curve_reinhard(display, 16); });
        returns("imaging_tone_curve_rational", [](Tone_curve_parameters display) static { return tone_curve_hable(display, 0.22F, 0.3F, 0.1F, 0.2F, 0.01F, 0.3F, 11.2F); });
        returns("imaging_tone_curve_logarithmic", [](Tone_curve_parameters display) static { return Tone_curve_logarithmic_parameters{.tone_curve = display, .white = 11.2F, .bias = 0.85F}; });
        returns("imaging_tone_curve_neutral", neutral);
    });
}

TEST_CASE("A brighter display keeps middle gray and shows endless light at its peak", "[gpu][color]") {
    constexpr float peak = 4.926F;
    constexpr auto scene = std::to_array<std::array<float, 4>>({{0.18F, 0.18F, 0.18F, 1}, {endless, 1, 0, 1}});
    const auto reaches = [&](const std::string& curve, auto settings) {
        CAPTURE(curve);
        const auto shown = [&](float most) { return transform_row(curve, settings(Tone_curve_parameters{.peak = most, .middle_gray = 0.18F}), scene); };
        const auto white = shown(1);
        const auto brighter = shown(peak);
        CHECK_THAT(brighter[0][0], Catch::Matchers::WithinRel(white[0][0], 1e-5F));
        CHECK_THAT((std::array{white[1][0], brighter[1][0]}), Catch::Matchers::RangeEquals(std::array{1.0F, peak}, test::Tolerance{0, 1e-5}));
    };
    reaches("imaging_tone_curve_sigmoid", sigmoid);
    reaches("imaging_tone_curve_rational", reinhard);
    reaches("imaging_tone_curve_rational", tone_curve_aces_fitted);
    reaches("imaging_tone_curve_neutral", neutral);
}

TEST_CASE("A dimmer display without a black of its own rolls off light below zero as the same light above it", "[gpu][color]") {
    constexpr Eetf_parameters display{.source = 1000, .peak = 400, .knee_offset = 0.5F, .signal = {.white = 203, .peak = 400}};
    const auto shown = transform_row("imaging_eetf", display, std::to_array<std::array<float, 4>>({{0.05F, 0.4F, 3, 1}, {-0.05F, -0.4F, -3, 1}}));
    CHECK_THAT(shown[1] | std::views::take(3), Catch::Matchers::RangeEquals(shown[0] | std::views::take(3) | std::views::transform(std::negate{}), test::Tolerance{1e-6}));
    CHECK(shown[0][0] > 0.04F);
}

}
