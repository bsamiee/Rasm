#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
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

constexpr auto way_between(field_waypoint start, field_waypoint end) -> std::array<field_waypoint, 2> {
    end.from = 0U;
    return {start, end};
}

constexpr auto ahead = way_between({.position = {.x = -1.0e+6F, .y = 0, .z = -1.5e+5F}, .pressure = 1, .from = field_none}, {.position = {.x = 1.0e+6F, .y = 0, .z = -1.5e+5F}, .pressure = 1});
constexpr auto overhead = way_between({.position = {.x = -1.0e+6F, .y = 0, .z = 0}, .pressure = 1, .from = field_none}, {.position = {.x = 1.0e+6F, .y = 0, .z = 0}, .pressure = 1});
constexpr auto ending = way_between({.position = {.x = -1.0e+6F, .y = 0, .z = 0}, .pressure = 1, .from = field_none}, {.position = {.x = 0, .y = 0, .z = 0}, .pressure = 1});

auto still_curtain(const std::array<field_waypoint, 2>& way, float elevation, float span) -> effect_aurora {
    const auto level = std::cos(elevation);
    const auto upward = std::sin(elevation);
    auto aurora = effect_aurora_curtain;
    aurora.way = way.data();
    aurora.way_count = way.size();
    aurora.curtains.count = 1U;
    aurora.curtains.folds.depth = 0;
    aurora.curtains.curls.depth = 0;
    aurora.curtains.ray_depth = 0;
    aurora.samples = 256U;
    aurora.view = {
        .camera =
            {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, level, upward, 0}, {0, -upward, level, 0}, {0, 0, 0, 1}}},
                .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {span, span}}},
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
        const auto below = stage.picture(effect_aurora_plan, still_curtain(ahead, 0.5F, 0.01F), effect_aurora_role_heights, {}, table);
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
            auto aurora = still_curtain(ahead, elevation, 0.01F);
            aurora.curtains.thickness = thickness;
            return double{stage.picture(effect_aurora_plan, aurora, effect_aurora_role_light)[side * side / 2U][1]};
        };
        CHECK_THAT(light(3000) / light(30), WithinRel(100.0, 0.05));
    }
}

TEST_CASE("A curtain is as bright straight overhead as beside it", "[gpu][aurora]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto light = stage.picture(effect_aurora_plan, still_curtain(overhead, 0.5F * std::numbers::pi_v<float>, 0.01F), effect_aurora_role_light);
        const auto middle = std::span{light}.subspan(std::size_t{side} * (side / 2U), side);
        const auto [least, most] = std::ranges::minmax(middle | std::views::transform([](const std::array<float, 4>& texel) static { return double{texel[1]}; }));
        CHECK(most > 0.0);
        CHECK_THAT(least, WithinRel(most, 0.02));
    }
}

TEST_CASE("Curtains side by side end where their way does", "[gpu][aurora]") {
    @autoreleasepool {
        auto aurora = still_curtain(ending, 0.5F * std::numbers::pi_v<float>, 0.03F);
        aurora.curtains.count = 2U;
        aurora.curtains.spacing = 2000;
        aurora.curtains.thickness = 200;
        const test::metal::Operation_stage stage{side, side};
        const auto light = stage.picture(effect_aurora_plan, aurora, effect_aurora_role_light);
        const auto at = [&](std::uint32_t column, std::uint32_t row) { return light[(row * side) + column][1]; };
        CHECK(at(2U, 1U) > 0.0F);
        CHECK(at(6U, 2U) < 0.01F * at(2U, 1U));
    }
}

}
