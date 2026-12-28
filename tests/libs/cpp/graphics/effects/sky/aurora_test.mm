#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/effects/sky/aurora.h"
#include "graphics/shading/fields/paths.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 9U;
constexpr test::metal::Picture_size table{.width = 64U, .height = 256U};

constexpr std::array across_the_view{
    field_waypoint{.position = {.x = -1.0e+6F, .y = 0, .z = -1.5e+5F}, .pressure = 1, .from = field_none}, field_waypoint{.position = {.x = 1.0e+6F, .y = 0, .z = -1.5e+5F}, .pressure = 1, .from = 0U}
};

auto still_curtain(float elevation) -> effect_aurora {
    const auto level = std::cos(elevation);
    const auto upward = std::sin(elevation);
    auto aurora = effect_aurora_curtain;
    aurora.way = across_the_view.data();
    aurora.way_count = across_the_view.size();
    aurora.curtains = 1U;
    aurora.fold_depth = 0;
    aurora.curl_depth = 0;
    aurora.ray_depth = 0;
    aurora.samples = 256U;
    aurora.view = {
        .camera =
            {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, level, upward, 0}, {0, -upward, level, 0}, {0, 0, 0, 1}}},
                .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {0.01F, 0.01F}}},
        .depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0},
        .jitter = {}
    };
    return aurora;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fast electrons glow green above a violet hem and slow air above them red, as bright as measured", "[gpu][aurora]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto below = stage.picture(effect_aurora_plan, still_curtain(0.5F), effect_aurora_role_heights, {}, table);
        const auto altitude = [&](std::uint32_t column, std::size_t line, double share) {
            const auto total = double{below[((table.height - 1U) * table.width) + column][line]};
            const auto rows = std::views::indices(table.height);
            const auto row = std::ranges::find_if(rows, [&](std::uint32_t at) { return double{below[(at * table.width) + column][line]} >= share * total; });
            return 80.0 + (520.0 * std::pow(static_cast<double>(*row) / (table.height - 1.0), 2.0));
        };
        constexpr auto five_kiloelectronvolts = 36U;
        constexpr auto thirty_kiloelectronvolts = 53U;
        const auto green = altitude(five_kiloelectronvolts, 0U, 0.5);
        CHECK((green > 110.0 && green < 130.0));
        CHECK(altitude(five_kiloelectronvolts, 1U, 0.5) > 200.0);
        CHECK(altitude(thirty_kiloelectronvolts, 2U, 0.1) < altitude(thirty_kiloelectronvolts, 0U, 0.1));
        CHECK_THAT(double{below[((table.height - 1U) * table.width) + five_kiloelectronvolts][2]}, WithinRel(0.21, 0.15));
    }
}

TEST_CASE("A curtain sends light in proportion to its thickness, thinner than the places it is held at or wider", "[gpu][aurora]") {
    @autoreleasepool {
        const auto elevation = GENERATE(0.5F, 0.9F);
        CAPTURE(elevation);
        const test::metal::Operation_stage stage{side, side};
        const auto light = [&](float thickness) {
            auto aurora = still_curtain(elevation);
            aurora.thickness = thickness;
            return double{stage.picture(effect_aurora_plan, aurora, effect_aurora_role_light)[side * side / 2U][1]};
        };
        CHECK_THAT(light(3000) / light(30), WithinRel(100.0, 0.05));
    }
}

}
