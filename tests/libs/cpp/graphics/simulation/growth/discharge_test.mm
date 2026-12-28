#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/shading/fields/paths.h"
#include "graphics/simulation/growth/discharge.h"

namespace {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A discharge runs whole to its target through the one gap of a wall, and keeps no fork shorter than the least", "[growth]") {
    constexpr auto across = 50U;
    constexpr auto wall = 28.0F;
    constexpr auto least = 0.1F;
    constexpr simulation_growth_tip tip{.position = {.x = 0.3F, .y = 0.03F, .z = 0}, .heading = {.x = 0, .y = 1, .z = 0}, .time = 0};
    constexpr packed_float3 target{.x = 0.25F, .y = 0.95F, .z = 0};
    const auto openness = std::views::indices(across * across)
                          | std::views::transform([](std::uint32_t cell) static { return cell / across != 28U || (cell % across >= 38U && cell % across < 42U) ? 1.0F : 0.0F; })
                          | std::ranges::to<std::vector>();
    const simulation_discharge_scene scene{
        .ground = {.domain = {.size = {.x = 1, .y = 1, .z = 0.001F}, .lower = {}, .upper = {}}, .cells = {across, across, 1U}, .openness = openness.data(), .opening = nullptr},
        .tips = &tip,
        .tip_count = 1U,
        .targets = &target,
        .target_count = 1U,
        .parameters = {
            .step = 0.02F,
            .speed = 1.0F,
            .duration = std::numeric_limits<float>::infinity(),
            .exponent = 4.0F,
            .pull = 3.0F,
            .least = least,
            .strikes = 1,
            .most = 1U << 13U,
            .seed = {.seed = 5, .draw = 0, .stream = 0},
            .girth = {.tip = 0.001F, .widest = 0.01F, .power = 2, .thickening = 0}
        }
    };
    std::vector<field_branch_station> rows(simulation_discharge_grow(&scene, nullptr, 0, nullptr));
    REQUIRE(rows.size() > 20U);
    REQUIRE(simulation_discharge_grow(&scene, rows.data(), rows.size(), nullptr) == rows.size());
    const auto way = rows | std::views::take_while([](const field_branch_station& row) static { return row.order == 0U; }) | std::ranges::to<std::vector>();
    CHECK(std::ranges::all_of(std::views::indices(way.size()), [&](std::size_t place) { return way[place].parent == place; }));
    CHECK(way.back().position.x == 0.25F);
    CHECK(way.back().position.y == 0.95F);
    auto reach = rows | std::views::transform(&field_branch_station::distance) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::reverse | std::views::filter([&](std::size_t place) { return rows[place].parent > 0U; }), [&](std::size_t place) {
        const auto& row = rows[place];
        const auto& from = rows[row.parent - 1U];
        const auto column = row.position.x * float{across};
        const bool passes = (row.position.y * float{across} > wall) != (from.position.y * float{across} > wall);
        CAPTURE(place, column);
        CHECK((!passes || (column > 37.0F && column < 43.0F)));
        CHECK((row.parent == place || reach[place] - from.distance >= least - 2e-4F));
        reach[row.parent - 1U] = std::max(reach[row.parent - 1U], reach[place]);
    });
}

}
