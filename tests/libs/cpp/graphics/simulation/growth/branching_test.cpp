#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/growth/branching.h"

namespace {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto cells = 40U;
constexpr simulation_branch_parameters root{
    .spacing = 0.05F,
    .reach = 0.2F,
    .clearance = 0.03F,
    .step = 0.012F,
    .speed = 0.01F,
    .persistence = 0.02F,
    .wander = 0.5F,
    .forking = 1.0F,
    .pull = {.x = 0, .y = 0.1F, .z = 0},
    .meeting = simulation_branch_meeting_apart,
    .generations = 2,
    .most = 1U << 14U,
    .seed = {.seed = 4, .draw = 0, .stream = 0},
    .girth = {.tip = 0.001F, .widest = 1.0F, .power = 2.0F, .thickening = 0.0F}
};
constexpr std::array starts{
    simulation_growth_tip{.position = {.x = 0.5F, .y = 0.03F, .z = 0}, .heading = {.x = 0, .y = 1, .z = 0}, .time = 0},
    simulation_growth_tip{.position = {.x = 0.03F, .y = 0.4F, .z = 0}, .heading = {.x = 1, .y = 0, .z = 0}, .time = 3}
};

auto openness_of(std::uint32_t across, auto open) -> std::vector<float> {
    return std::views::indices(across * across) | std::views::transform([=](std::uint32_t cell) { return open(cell % across, cell / across) ? 1.0F : 0.0F; }) | std::ranges::to<std::vector>();
}

auto scene_of(std::span<const simulation_growth_tip> tips, std::uint32_t across, std::span<const float> openness) -> simulation_growth_scene {
    return {
        .domain = {.size = {.x = 1.0F, .y = 1.0F, .z = 0.001F}, .lower = {}, .upper = {}},
        .cells = {across, across, 1U},
        .openness = openness.data(),
        .tips = tips.data(),
        .tip_count = tips.size()
    };
}

auto grown(auto grow, const simulation_growth_scene& scene, const auto& asked) -> std::vector<field_branch_station> {
    scheduling_refusal refusal{};
    std::vector<field_branch_station> rows(grow(&scene, &asked, nullptr, 0UZ, &refusal));
    INFO(refusal.control);
    REQUIRE(rows.size() > 20U);
    REQUIRE(grow(&scene, &asked, rows.data(), rows.size(), nullptr) == rows.size());
    return rows;
}

auto cross(packed_float3 from, packed_float3 to, packed_float3 at) -> double {
    return ((double{to.x} - double{from.x}) * (double{at.y} - double{from.y})) - ((double{to.y} - double{from.y}) * (double{at.x} - double{from.x}));
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rows run from parent to child along whole paths, the main one first, and radii add up at a fork by the power asked for", "[growth]") {
    auto asked = root;
    asked.girth.power = GENERATE(2.0F, 3.0F);
    const auto power = double{asked.girth.power};
    const auto rows = grown(simulation_branches_grow, scene_of(starts, cells, {}), asked);
    std::vector<double> joined(rows.size());
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::filter([&](std::size_t row) { return rows[row].parent > 0U; }), [&](std::size_t row) {
        const auto& to = rows[row];
        CAPTURE(row);
        REQUIRE(to.parent <= row);
        const auto& from = rows[to.parent - 1U];
        joined[to.parent - 1U] += std::pow(double{to.radius}, power);
        CHECK(to.order == from.order + (to.parent == row ? 0U : 1U));
        CHECK(to.arrival > from.arrival);
        CHECK_THAT(double{to.distance} - double{from.distance}, WithinRel(std::hypot(double{to.position.x} - double{from.position.x}, double{to.position.y} - double{from.position.y}), 1e-3));
    });
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::filter([&](std::size_t row) { return joined[row] > 0.0; }), [&](std::size_t row) {
        CAPTURE(row);
        CHECK_THAT(std::pow(double{rows[row].radius}, power), WithinRel(joined[row], 1e-3));
    });
    CHECK(std::ranges::is_sorted(rows, {}, &field_branch_station::order));
}

TEST_CASE("Roots pass a wall through its gap and nowhere else", "[growth]") {
    const auto open = [](std::uint32_t column, std::uint32_t row) static { return row != 20U || (column >= 18U && column < 22U); };
    const auto openness = openness_of(cells, open);
    const auto rows = grown(simulation_branches_grow, scene_of(starts, cells, openness), root);
    CHECK(std::ranges::any_of(rows, [](const field_branch_station& row) static { return row.position.y > 0.6F; }));
    std::ranges::for_each(rows | std::views::filter([](const field_branch_station& row) static { return row.parent > 0U; }), [&](const field_branch_station& row) {
        const auto& from = rows[row.parent - 1U];
        const auto is_open = [&](std::uint32_t part) {
            const auto along = [&](float start, float end) { return static_cast<std::uint32_t>(std::lerp(start, end, static_cast<float>(part) / 16.0F) * float{cells}); };
            return open(along(from.position.x, row.position.x), along(from.position.y, row.position.y));
        };
        CAPTURE(row.position.x, row.position.y);
        CHECK(std::ranges::all_of(std::views::indices(17U), is_open));
    });
}

TEST_CASE("Pieces of a sheet never cross, whether a tip turns away or ends on what it meets", "[growth]") {
    auto asked = root;
    asked.meeting = GENERATE(simulation_branch_meeting_apart, simulation_branch_meeting_stopped);
    const auto rows = grown(simulation_branches_grow, scene_of(starts, cells, {}), asked);
    const auto pieces = rows | std::views::filter([](const field_branch_station& row) static { return row.parent > 0U; }) | std::views::transform([&](const field_branch_station& row) {
        return std::array{rows[row.parent - 1U].position, row.position};
    }) | std::ranges::to<std::vector>();
    const auto parted = [](const std::array<packed_float3, 2>& piece, const std::array<packed_float3, 2>& other) static {
        return cross(piece[0], piece[1], other[0]) * cross(piece[0], piece[1], other[1]) < -1e-18;
    };
    CHECK(std::ranges::count_if(pieces, [&](const auto& piece) { return std::ranges::any_of(pieces, [&](const auto& other) { return parted(piece, other) && parted(other, piece); }); }) == 0);
}

TEST_CASE("A start that moves and waits leaves the tree behind a wall as it was, down to the moment each piece came", "[growth]") {
    const auto openness = openness_of(cells, [](std::uint32_t column, std::uint32_t) static { return column != 20U; });
    const auto behind = [&](float place, float time) {
        const std::array tips{
            simulation_growth_tip{.position = {.x = place, .y = 0.03F, .z = 0}, .heading = {}, .time = time},
            simulation_growth_tip{.position = {.x = 0.8F, .y = 0.03F, .z = 0}, .heading = {}, .time = 3}
        };
        auto found = grown(simulation_branches_grow, scene_of(tips, cells, openness), root)
                     | std::views::filter([](const field_branch_station& row) static { return row.position.x > 0.55F; })
                     | std::views::transform([](const field_branch_station& row) static { return std::array{row.arrival, row.position.x, row.position.y, row.radius}; })
                     | std::ranges::to<std::vector>();
        std::ranges::sort(found);
        return found;
    };
    const auto held = behind(0.1F, 0);
    REQUIRE(held.size() > 20U);
    CHECK(behind(0.4F, 40) == held);
}

TEST_CASE("A discharge runs whole to its target through the one gap of a wall, and keeps no fork shorter than the least", "[growth]") {
    constexpr auto across = 50U;
    constexpr auto wall = 28.0F;
    constexpr auto least = 0.1F;
    constexpr std::array tips{simulation_growth_tip{.position = {.x = 0.3F, .y = 0.03F, .z = 0}, .heading = {.x = 0, .y = 1, .z = 0}, .time = 0}};
    constexpr packed_float3 target{.x = 0.25F, .y = 0.95F, .z = 0};
    constexpr simulation_discharge_parameters asked{
        .step = 0.02F,
        .speed = 1.0F,
        .exponent = 4.0F,
        .pull = 3.0F,
        .least = least,
        .strikes = 1,
        .most = 1U << 13U,
        .seed = {.seed = 5, .draw = 0, .stream = 0},
        .girth = {.tip = 0.001F, .widest = 0.01F, .power = 2, .thickening = 0}
    };
    const auto openness = openness_of(across, [](std::uint32_t column, std::uint32_t row) static { return row != 28U || (column >= 38U && column < 42U); });
    auto scene = scene_of(tips, across, openness);
    scene.targets = &target;
    scene.target_count = 1U;
    const auto rows = grown(simulation_discharge_grow, scene, asked);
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
