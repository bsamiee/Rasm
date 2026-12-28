#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <limits>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/overlays.h"
}

namespace imaging {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array subject{0.75F, 0.25F, 0.5F, 1.0F};
constexpr std::array red{1.0F, 0.0F, 0.0F, 1.0F};
constexpr std::array blue{0.0F, 0.0F, 1.0F, 1.0F};
constexpr std::array green{0.0F, 1.0F, 0.0F, 1.0F};

constexpr float hatch_pitch = 4;
constexpr float hatch_duty = 0.5F;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto hatched = [](std::size_t x, std::size_t y, float filter_width) static -> float {
    const float phase = std::fmod(static_cast<float>(x + y + 1), hatch_pitch) / hatch_pitch;
    const float width = 2 * filter_width / hatch_pitch;
    const auto inked = [](float at) static { return std::floor(at) * hatch_duty + std::min(at - std::floor(at), hatch_duty); };
    return width == 0.0F ? static_cast<float>(phase < hatch_duty) : std::isinf(width) ? hatch_duty : (inked(phase + width / 2) - inked(phase - width / 2)) / width;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quarter-size light places a signed isoline at the interpolated stop and hatches only the burnt side by its filtered duty", "[gpu][color]") {
    const auto stops = GENERATE(-2, 0, 2);
    const auto filter_width = GENERATE(0.0F, 1.0F, 3.0F, std::numeric_limits<float>::infinity());
    CAPTURE(stops, filter_width);
    constexpr float reference = 0.24F;
    with_image(8, 4, [&](const Image& image) {
        const auto exposure = [stops](float fraction) {
            const float light = std::ldexp(reference * fraction, stops);
            return std::array{light, light, light, 1.0F};
        };
        const auto light = image.plane(std::array{exposure(0.625F), exposure(1.625F)}, 2);
        const auto above = image.solid(red);
        const auto below = image.solid(blue);
        const auto burn = image.solid(green);
        const imaging_overlay settings{
            .field = std::bit_cast<metal_table_texture>(light.gpuResourceID),
            .above = std::bit_cast<metal_table_texture>(above.gpuResourceID),
            .below = std::bit_cast<metal_table_texture>(below.gpuResourceID),
            .hatch = std::bit_cast<metal_table_texture>(burn.gpuResourceID),
            .measure = imaging_measure_light,
            .light = {.rgb = {.x = 0.25F, .y = 0.25F, .z = 0.5F}},
            .reference = reference,
            .spacing = 2,
            .origin_width = 0.5F,
            .line_width = 1,
            .above_opacity = 0.5F,
            .below_opacity = 0.5F,
            .kept_from = std::numeric_limits<float>::infinity(),
            .saturation = 0,
            .dim = 0.5F,
            .hatched_from = static_cast<float>(stops) + 0.5F,
            .hatch_opacity = 0.75F,
            .hatch_duty = hatch_duty,
            .hatch_filter = filter_width,
            .hatch_wave = {1 / hatch_pitch, 1 / hatch_pitch}
        };
        const auto actual = image.color_program("imaging_overlaid", settings, image.solid(subject, image.extent.width, image.extent.height), {light, above, below, burn});
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& pixel) {
            const auto ink = x == 3 ? (stops > 0 ? red : blue) : green;
            const float coverage = x == 3 ? (stops == 0 ? 0.25F : 0.5F) : x >= 5 ? 0.75F * hatched(x, y, filter_width) : 0.0F;
            const std::array expected{std::lerp(0.25F, ink[0], coverage), std::lerp(0.25F, ink[1], coverage), std::lerp(0.25F, ink[2], coverage), 1.0F};
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected, test::Tolerance{3e-6}));
        });
    });
}

TEST_CASE("Isolation outlines hard and soft masks alike with exactly the stated width of ink", "[gpu][color]") {
    constexpr std::size_t side = 24;
    constexpr float boundary = 0.375F;
    const auto width = GENERATE(1.0F, 3.0F);
    const auto softness = GENERATE(0.0F, 12.0F);
    CAPTURE(width, softness);
    with_image(side, 1, [&](const Image& image) {
        const auto covered = [=](std::size_t x) { return std::clamp(((static_cast<float>(x) + 0.5F - (static_cast<float>(side) / 2)) / std::max(softness, 1.0F)) + 0.5F, 0.0F, 1.0F); };
        const auto mask = image.plane(side, 1, [=](std::size_t x, std::size_t) { return std::array{covered(x), 0.0F, 0.0F, 1.0F}; });
        const auto outline = image.solid(red);
        const auto hatch = image.solid(blue);
        const imaging_overlay settings{
            .field = std::bit_cast<metal_table_texture>(mask.gpuResourceID),
            .below = std::bit_cast<metal_table_texture>(outline.gpuResourceID),
            .hatch = std::bit_cast<metal_table_texture>(hatch.gpuResourceID),
            .measure = imaging_measure_red,
            .light = {.rgb = {.x = 0.25F, .y = 0.25F, .z = 0.5F}},
            .origin = boundary,
            .origin_width = width,
            .below_opacity = 1,
            .kept_from = boundary,
            .saturation = 0,
            .dim = 0.5F,
            .hatched_from = boundary,
            .hatch_opacity = 1,
            .hatch_duty = hatch_duty,
            .hatch_filter = std::numeric_limits<float>::infinity(),
            .hatch_wave = {1 / hatch_pitch, 1 / hatch_pitch}
        };
        float inked = 0;
        image.each_pixel(image.color_program("imaging_overlaid", settings, image.solid(subject, side, 1), {mask, outline, hatch}), [&](std::size_t x, std::size_t, const auto& pixel) {
            const auto base = covered(x) >= boundary ? std::array{0.375F, 0.125F, 0.75F, 1.0F} : std::array{0.25F, 0.25F, 0.25F, 1.0F};
            const float ink = (pixel[0] - base[0]) / (1 - base[0]);
            inked += ink;
            CAPTURE(x, ink);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{std::lerp(base[0], 1.0F, ink), std::lerp(base[1], 0.0F, ink), std::lerp(base[2], 0.0F, ink), 1.0F}, test::Tolerance{1e-6}));
        });
        CHECK_THAT(inked, Catch::Matchers::WithinRel(width, 1e-3F));
    });
}

TEST_CASE("A scale colors each span of stops with its own ink and leaves the rest, as a zebra hatches one band alone", "[gpu][analysis]") {
    constexpr std::array inks{red, green, blue};
    constexpr std::array stops{-3.5F, -1.5F, -0.5F, 0.5F, 1.5F};
    const std::array<std::array<float, 4>, stops.size()> colored{subject, red, green, blue, subject};
    const auto zebra = GENERATE(false, true);
    CAPTURE(zebra);
    with_image(stops.size(), 1, [&](const Image& image) {
        const auto field = image.plane(stops.size(), 1, [&](NSUInteger x, NSUInteger) {
            const float light = 0.18F * std::exp2(stops[x]);
            return std::array{light, light, light, 1.0F};
        });
        const auto scale = image.plane(inks, inks.size());
        const auto hatch = image.solid(green);
        const imaging_overlay settings{
            .field = std::bit_cast<metal_table_texture>(field.gpuResourceID),
            .hatch = std::bit_cast<metal_table_texture>(hatch.gpuResourceID),
            .scale = std::bit_cast<metal_table_texture>(scale.gpuResourceID),
            .measure = imaging_measure_light,
            .light = {.rgb = {.x = 0.25F, .y = 0.25F, .z = 0.5F}},
            .reference = 0.18F,
            .kept_from = -std::numeric_limits<float>::infinity(),
            .hatched_from = -1,
            .hatched_span = 1,
            .hatch_opacity = zebra ? 1.0F : 0.0F,
            .hatch_duty = 1,
            .scale_low = -2,
            .scale_high = 1,
            .scale_opacity = zebra ? 0.0F : 1.0F
        };
        const auto actual = image.color_program("imaging_overlaid", settings, image.solid(subject, stops.size(), 1), {field, scale, hatch});
        image.each_pixel(actual, [&](std::size_t x, std::size_t, const auto& pixel) {
            CAPTURE(x);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(zebra ? (x == 2 ? green : subject) : colored[x], test::Tolerance{1e-6}));
        });
    });
}

}
