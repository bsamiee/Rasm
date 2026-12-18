#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <limits>
#include <ranges>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/grading.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A hue window keeps hues inside its width, fades through its softness by smootherstep, and wraps around the hue circle", "[gpu][color]") {
    constexpr float unbounded = std::numeric_limits<float>::infinity();
    const Hue_weight_parameters settings{
        .center = {.x = 0, .y = 0, .z = 0},
        .width = {.x = 1.0F / 6, .y = unbounded, .z = unbounded},
        .softness = {.x = 1.0F / 3, .y = 0, .z = 0},
        .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
        .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}
    };
    constexpr std::array hues{
        std::array{1.0F, 0.0F, 1.0F, 1.0F},
        std::array{1.0F, 0.0F, 0.0F, 1.0F},
        std::array{0.0F, 0.0F, 1.0F, 1.0F},
        std::array{1.0F, 1.0F, 0.0F, 1.0F},
        std::array{0.0F, 1.0F, 1.0F, 1.0F},
        std::array{0.0F, 1.0F, 0.0F, 1.0F}
    };
    constexpr std::array weights{1.0F, 0.896484375F, 0.896484375F, 0.103515625F, 0.103515625F, 0.0F};
    const Image image{.extent = MTLSizeMake(hues.size(), 1, 1)};
    const auto actual = image.color_program("hue_weight", settings, hues);
    CHECK_THAT(actual | std::views::transform([](const auto& pixel) { return pixel[0]; }), Catch::Matchers::RangeEquals(weights, test::Tolerance{1e-6}));
}

}
