#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/vector_types.h>

#include <array>
#include <limits>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/grading.h"
}

namespace imaging {
namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float unbounded = std::numeric_limits<float>::infinity();
constexpr Hue_weight_parameters window{
    .center = {},
    .width = {.x = 1.0F / 6, .y = unbounded, .z = unbounded},
    .softness = {.x = 1.0F / 3, .y = 0, .z = 0},
    .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
    .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}
};
constexpr auto hues = std::to_array<std::array<float, 4>>({{1, 0, 1, 1}, {1, 0, 0, 1}, {0, 0, 1, 1}, {1, 1, 0, 1}, {0, 1, 1, 1}, {0, 1, 0, 1}});
constexpr std::array weights{1.0F, 0.896484375F, 0.896484375F, 0.103515625F, 0.103515625F, 0.0F};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A hue window keeps hues inside its width, fades through its softness by smootherstep, and wraps around the hue circle", "[gpu][color]") {
    with_image(hues.size(), 1, [](const Image& image) static {
        image.each_pixel(image.color_program("hue_weight", window, hues), [](NSUInteger x, NSUInteger, const auto& pixel) static {
            const float weight = weights[x];
            CAPTURE(x, hues[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{weight, weight, weight, 1.0F}, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("A hue range grades by its window, fading the rest to gray when isolated and otherwise turning hue at constant luminance", "[gpu][color]") {
    const auto isolated = GENERATE(0U, 1U);
    const Hue_range_parameters settings{.within = window, .shift = 1.0F / 3, .saturation = 0.5F, .gain = 2, .isolated = isolated};
    with_image(hues.size(), 1, [&](const Image& image) {
        image.each_pixel(image.color_program("hue_range", settings, hues), [&](NSUInteger x, NSUInteger, const auto& pixel) {
            constexpr simd_float3 luma{window.luminance.x, window.luminance.y, window.luminance.z};
            const auto [red, green, blue, alpha] = hues[x];
            const simd_float3 rgb{red, green, blue};
            const simd_float3 gray = simd_dot(luma, rgb);
            const auto turned = rgb.zxy - simd_dot(luma, rgb.zxy);
            const auto scale = settings.saturation * simd_norm_one(rgb - gray) / simd_norm_one(turned);
            const auto graded = settings.gain * (gray + scale * turned);
            const simd_float3 weight = weights[x];
            const auto expected = isolated != 0U ? simd_mix(gray, rgb, weight) : simd_mix(rgb, graded, weight);
            CAPTURE(isolated, hues[x], weights[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{expected.x, expected.y, expected.z, alpha}, test::Tolerance{5e-6, 5e-6}));
        });
    });
}

}
}
