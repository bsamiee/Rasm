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

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/color/overlays.h"
}

namespace imaging {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array subject{0.75F, 0.25F, 0.5F, 1.0F};
constexpr std::array red{1.0F, 0.0F, 0.0F, 1.0F};
constexpr std::array blue{0.0F, 0.0F, 1.0F, 1.0F};
constexpr std::array green{0.0F, 1.0F, 0.0F, 1.0F};

constexpr float hatch_pitch = 4;
constexpr Hatch_geometry hatching{.turn = 0, .duty = 0.5F, .phase = 0, .filter_width = 0};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto hatched = [](std::size_t x, std::size_t y, float filter_width) static -> float {
    const float phase = std::fmod(static_cast<float>(x + y + 1), hatch_pitch) / hatch_pitch;
    const float width = 2 * filter_width / hatch_pitch;
    const auto inked = [](float at) static { return std::floor(at) * hatching.duty + std::min(at - std::floor(at), hatching.duty); };
    return width == 0.0F ? static_cast<float>(phase < hatching.duty) : std::isinf(width) ? hatching.duty : (inked(phase + width / 2) - inked(phase - width / 2)) / width;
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
        const Contours_parameters settings{
            .light = std::bit_cast<metal_table_texture>(light.gpuResourceID),
            .above = std::bit_cast<metal_table_texture>(above.gpuResourceID),
            .below = std::bit_cast<metal_table_texture>(below.gpuResourceID),
            .burn = std::bit_cast<metal_table_texture>(burn.gpuResourceID),
            .luminance = {.x = 0.25F, .y = 0.25F, .z = 0.5F},
            .step = 2,
            .burn_stops = static_cast<float>(stops) + 0.5F,
            .saturation = 0,
            .dim = 0.5F,
            .line_width = 1,
            .zero_width = 0.5F,
            .line_opacity = {0.5F, 0.5F},
            .hatch_pitch = hatch_pitch,
            .burn_opacity = 0.75F,
            .hatch_geometry = {.turn = hatching.turn, .duty = hatching.duty, .phase = hatching.phase, .filter_width = filter_width},
            .reference_light = reference
        };
        const auto actual = image.color_program("contours", settings, image.solid(subject, image.extent.width, image.extent.height), {light, above, below, burn});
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
        const Isolation_parameters settings{
            .mask = std::bit_cast<metal_table_texture>(mask.gpuResourceID),
            .outline = std::bit_cast<metal_table_texture>(outline.gpuResourceID),
            .hatch = std::bit_cast<metal_table_texture>(hatch.gpuResourceID),
            .luminance = {.x = 0.25F, .y = 0.25F, .z = 0.5F},
            .saturation = 0,
            .dim = 0.5F,
            .line_width = width,
            .outline_opacity = 1,
            .hatch_pitch = hatch_pitch,
            .hatch_opacity = 1,
            .boundary = boundary,
            .hatch_geometry = {.turn = hatching.turn, .duty = hatching.duty, .phase = hatching.phase, .filter_width = std::numeric_limits<float>::infinity()}
        };
        float inked = 0;
        image.each_pixel(image.color_program("isolation", settings, image.solid(subject, side, 1), {mask, outline, hatch}), [&](std::size_t x, std::size_t, const auto& pixel) {
            const auto base = covered(x) >= boundary ? std::array{0.375F, 0.125F, 0.75F, 1.0F} : std::array{0.25F, 0.25F, 0.25F, 1.0F};
            const float ink = (pixel[0] - base[0]) / (1 - base[0]);
            inked += ink;
            CAPTURE(x, ink);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{std::lerp(base[0], 1.0F, ink), std::lerp(base[1], 0.0F, ink), std::lerp(base[2], 0.0F, ink), 1.0F}, test::Tolerance{1e-6}));
        });
        CHECK_THAT(inked, Catch::Matchers::WithinRel(width, 1e-3F));
    });
}

}
