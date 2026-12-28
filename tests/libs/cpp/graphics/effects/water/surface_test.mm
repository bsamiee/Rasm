#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <numbers>

#include "graphics/effects/water/surface.h"
#include "metal/operation.hpp"

namespace effects {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto looking_down(float angle) -> shading_camera_view {
    const auto sine = std::sin(angle);
    const auto cosine = std::cos(angle);
    return {
        .camera =
            {.view_to_world = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, sine, -cosine, 0.0F}, {0.0F, cosine, sine, 0.0F}, {0.0F, 10.0F, 0.0F, 1.0F}}},
                .lens = {.kind = shading_camera_projection_rectilinear, .width = 1U, .height = 1U, .size = {0.001F, 0.001F}}},
        .depth = {.scale = 1.0F, .empty = -1.0F}
    };
}

auto mirrored(double angle, double index) -> double {
    const auto entering = std::cos(angle);
    const auto within = std::sqrt((index * index) - std::pow(std::sin(angle), 2.0));
    const auto across = (entering - within) / (entering + within);
    const auto along = (index * index * entering - within) / (index * index * entering + within);
    return 0.5 * ((across * across) + (along * along));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Still black water returns the share of an even sky that Fresnel gives", "[gpu][water]") {
    const auto degrees = GENERATE(0.0, 40.0, 70.0);
    CAPTURE(degrees);
    const auto angle = degrees * std::numbers::pi / 180.0;
    @autoreleasepool {
        const test::metal::Operation_stage stage{1U, 1U};
        const auto even = stage.plane({.width = 16U, .height = 16U}, [](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        const effect_water_scene scene{
            .look = {.absorption = {1.0F, 1.0F, 1.0F}, .ior = 1.333F, .depth = 100.0F},
            .view = looking_down(static_cast<float>(angle)),
            .surroundings = {.turn = {0.0F, 0.0F, 0.0F, 1.0F}, .gain = {1.0F, 1.0F, 1.0F}},
            .steps = 16U,
            .samples = 4U
        };
        const auto drawn = stage.picture(effect_water_plan, scene, effect_water_role_picture, {{effect_water_role_surroundings, even}});
        CHECK_THAT(double{drawn.front()[1]}, Catch::Matchers::WithinAbs(mirrored(angle, 1.333), 0.004));
    }
}

}
