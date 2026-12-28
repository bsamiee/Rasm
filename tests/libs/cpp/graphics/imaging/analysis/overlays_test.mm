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
constexpr Light_weights even_light{.rgb = {.x = 0.25F, .y = 0.25F, .z = 0.5F}};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("One measure lays a color over each span of stops, a zebra over a band and a line of its width at every second stop", "[gpu][color]") {
    constexpr std::size_t side = 96;
    constexpr float reference = 0.24F;
    constexpr std::array yellow{1.0F, 1.0F, 0.0F, 1.0F};
    constexpr std::array white{1.0F, 1.0F, 1.0F, 1.0F};
    constexpr std::array black{0.0F, 0.0F, 0.0F, 1.0F};
    with_image(side, 1, [&](const Image& image) {
        const auto field = image.plane(side, 1, [](NSUInteger x, NSUInteger) static {
            const float light = reference * std::exp2((static_cast<float>(x) + 0.5F) / 16 - 3);
            return std::array{light, light, light, 1.0F};
        });
        const auto above = image.solid(white);
        const auto below = image.solid(black);
        const auto hatch = image.solid(yellow);
        const auto scale = image.plane(std::array{red, green, blue}, 3);
        const imaging_overlay settings{
            .field = std::bit_cast<metal_table_texture>(field.gpuResourceID),
            .above = std::bit_cast<metal_table_texture>(above.gpuResourceID),
            .below = std::bit_cast<metal_table_texture>(below.gpuResourceID),
            .hatch = std::bit_cast<metal_table_texture>(hatch.gpuResourceID),
            .scale = std::bit_cast<metal_table_texture>(scale.gpuResourceID),
            .measure = imaging_measure_light,
            .light = even_light,
            .reference = reference,
            .spacing = 2,
            .origin_width = 2,
            .line_width = 1,
            .above_opacity = 1,
            .below_opacity = 1,
            .kept_from = -std::numeric_limits<float>::infinity(),
            .hatched_from = 1.5F,
            .hatched_span = 1,
            .hatch_opacity = 1,
            .hatch_duty = 1,
            .scale_low = -2,
            .scale_high = 1,
            .scale_opacity = 1
        };
        const auto actual = image.color_program("imaging_overlaid", settings, image.solid(subject, side, 1), {field, above, below, hatch, scale});
        image.each_pixel(actual, [&](std::size_t x, std::size_t, const auto& pixel) {
            CAPTURE(x);
            const auto under = x >= 72 && x < 88 ? yellow : x >= 48 && x < 64 ? blue : x >= 32 && x < 48 ? green : x >= 16 && x < 32 ? red : subject;
            const auto ink = x < 64 ? black : white;
            const float covered = x == 47 || x == 48 ? 1.0F : x == 15 || x == 16 || x == 79 || x == 80 ? 0.5F : 0.0F;
            const std::array expected{std::lerp(under[0], ink[0], covered), std::lerp(under[1], ink[1], covered), std::lerp(under[2], ink[2], covered), 1.0F};
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-3}));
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
            .light = even_light,
            .origin = boundary,
            .origin_width = width,
            .below_opacity = 1,
            .kept_from = boundary,
            .saturation = 0,
            .dim = 0.5F,
            .hatched_from = boundary,
            .hatch_opacity = 1,
            .hatch_duty = 0.5F,
            .hatch_filter = std::numeric_limits<float>::infinity(),
            .hatch_wave = {0.25F, 0.25F}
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

}
