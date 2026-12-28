#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstdint>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/painting/stippling.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Dots that carry the darkness they stand for cover as much of a flat tone as it is dark", "[gpu][painting]") {
    const auto darkness = GENERATE(0.2F, 0.4F);
    CAPTURE(darkness);
    @autoreleasepool {
        const test::metal::Operation_stage stage{128U, 128U};
        const auto tone = stage.plane([light = 1.0F - darkness](std::uint32_t, std::uint32_t) { return std::array{light, light, light, 1.0F}; });
        const imaging_stipple stipple{
            .inking = 1.0F,
            .paper = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
            .covering = 1.0F,
            .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
            .dots = 64U,
            .rounds = 12U,
            .greatest_radius = 0.1F,
            .carrying = 1.0F,
            .relaxation = 1.0F,
            .power = 1.0F,
            .stretch = 1.0F
        };
        const auto shown = stage.picture(imaging_stipple_plan, stipple, imaging_stipple_role_finished, {{imaging_stipple_role_picture, tone}});
        const auto light = std::ranges::fold_left(shown, 0.0F, [](float held, const std::array<float, 4>& pixel) static { return held + pixel[0]; }) / static_cast<float>(shown.size());
        CHECK_THAT(1.0F - light, Catch::Matchers::WithinAbs(double{darkness}, 0.02));
    }
}

}
