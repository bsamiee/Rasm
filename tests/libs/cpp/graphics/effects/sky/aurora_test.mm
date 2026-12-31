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

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/effects/presets.h"
#include "graphics/effects/sky/aurora.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/paths.h"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace effects {

namespace {

using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 9U;
constexpr test::metal::Extent table{.width = 64U, .height = 256U};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto curtain_path(float depth, float end = 1.0e+6F) -> std::array<field_waypoint, 2> {
    return {{{.position = {.x = -1.0e+6F, .y = 0, .z = depth}, .pressure = 1, .from = field_none}, {.position = {.x = end, .y = 0, .z = depth}, .pressure = 1, .from = 0U}}};
}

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
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        constexpr auto ahead = curtain_path(-1.5e+5F);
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
    });
}

TEST_CASE("Curtains straight overhead are as bright all along their way, and end where it does", "[gpu][aurora]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        constexpr auto upright = 0.5F * std::numbers::pi_v<float>;
        constexpr auto overhead = curtain_path(0);
        constexpr auto ending = curtain_path(0, 0);
        const auto lit = [&](const effect_aurora& aurora) { return stage.picture(effect_aurora_plan, aurora, effect_aurora_role_light) | std::views::elements<1> | std::ranges::to<std::vector>(); };
        const auto endless = lit(still_curtain(overhead, upright, 0.01F));
        const auto [least, most] = std::ranges::minmax(std::span{endless}.subspan(std::size_t{side} * (side / 2U), side));
        CHECK(most > 0.0F);
        CHECK_THAT(least, WithinRel(most, 0.02F));

        auto beside = still_curtain(ending, upright, 0.03F);
        beside.curtains.count = 2U;
        beside.curtains.spacing = 2000;
        beside.curtains.thickness = 200;
        const auto ended = lit(beside);
        const auto along = ended[side + 2U];
        CHECK(along > 0.0F);
        CHECK(ended[(2U * side) + 6U] < 0.01F * along);
    });
}

}
