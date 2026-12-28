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

#include "graphics/shading/fields/branches.h"
#include "graphics/simulation/growth/branches.h"

namespace graphics::simulation {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto cells = 40U;
constexpr auto side = 1.0F;

struct Sheet {
    std::vector<float> openness;
    std::array<simulation_growth_tip, 2> tips{
        simulation_growth_tip{.position = {.x = 0.5F, .y = 0.03F, .z = 0}, .heading = {.x = 0, .y = 1, .z = 0}, .time = 0},
        simulation_growth_tip{.position = {.x = 0.03F, .y = 0.4F, .z = 0}, .heading = {.x = 1, .y = 0, .z = 0}, .time = 3}
    };
    simulation_branch_parameters parameters{
        .spacing = 0.05F,
        .reach = 0.2F,
        .clearance = 0.03F,
        .step = 0.012F,
        .speed = 0.01F,
        .duration = std::numeric_limits<float>::infinity(),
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

    auto grown() const -> std::vector<field_branch_station> {
        const simulation_branch_scene scene{
            .ground =
                {.domain = {.size = {.x = side, .y = side, .z = 0.001F}, .lower = {}, .upper = {}},
                    .cells = {cells, cells, 1U},
                    .openness = openness.empty() ? nullptr : openness.data(),
                    .opening = nullptr},
            .tips = tips.data(),
            .tip_count = tips.size(),
            .parameters = parameters
        };
        scheduling_refusal refusal{};
        std::vector<field_branch_station> rows(simulation_branches_grow(&scene, nullptr, 0, &refusal));
        INFO(refusal.control);
        REQUIRE(rows.size() > 50U);
        REQUIRE(simulation_branches_grow(&scene, rows.data(), rows.size(), nullptr) == rows.size());
        return rows;
    }
};

auto cross(packed_float3 from, packed_float3 to, packed_float3 at) -> double {
    return ((double{to.x} - double{from.x}) * (double{at.y} - double{from.y})) - ((double{to.y} - double{from.y}) * (double{at.x} - double{from.x}));
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Roots pass a wall through its gap and nowhere else", "[growth]") {
    constexpr auto wall = 20U;
    const auto open = [](std::uint32_t cell) static { return cell / cells != wall || (cell % cells >= 18U && cell % cells < 22U); };
    const Sheet sheet{.openness = std::views::indices(cells * cells) | std::views::transform([&](std::uint32_t cell) { return open(cell) ? 1.0F : 0.0F; }) | std::ranges::to<std::vector>()};
    const auto rows = sheet.grown();
    CHECK(std::ranges::any_of(rows, [](const field_branch_station& row) static { return row.position.y > 0.6F; }));
    std::ranges::for_each(rows | std::views::filter([](const field_branch_station& row) static { return row.parent > 0U; }), [&](const field_branch_station& row) {
        const auto& from = rows[row.parent - 1U];
        const auto inside = [&](std::uint32_t part) {
            const auto share = static_cast<float>(part) / 16.0F;
            const auto column = static_cast<std::uint32_t>(std::lerp(from.position.x, row.position.x, share) * float{cells});
            const auto line = static_cast<std::uint32_t>(std::lerp(from.position.y, row.position.y, share) * float{cells});
            return open(column + (cells * line));
        };
        CAPTURE(row.position.x, row.position.y);
        CHECK(std::ranges::all_of(std::views::indices(17U), inside));
    });
}

TEST_CASE("Rows run from parent to child along whole paths, the main one first", "[growth]") {
    const auto rows = Sheet{}.grown();
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::filter([&](std::size_t row) { return rows[row].parent > 0U; }), [&](std::size_t row) {
        const auto& to = rows[row];
        CAPTURE(row);
        REQUIRE(to.parent <= row);
        const auto& from = rows[to.parent - 1U];
        const bool goes_on = to.parent == row;
        CHECK(to.order == from.order + (goes_on ? 0U : 1U));
        CHECK(to.arrival > from.arrival);
        CHECK_THAT(double{to.distance} - double{from.distance}, WithinRel(std::hypot(double{to.position.x} - double{from.position.x}, double{to.position.y} - double{from.position.y}), 1e-3));
    });
    CHECK(std::ranges::is_sorted(rows, {}, &field_branch_station::order));
}

TEST_CASE("Pieces of a sheet never cross, whether a tip turns away or ends on what it meets", "[growth]") {
    Sheet sheet{};
    sheet.parameters.meeting = GENERATE(simulation_branch_meeting_apart, simulation_branch_meeting_stopped);
    const auto rows = sheet.grown();
    const auto pieces = std::views::indices(rows.size()) | std::views::filter([&](std::size_t row) { return rows[row].parent > 0U; }) | std::ranges::to<std::vector>();
    const auto start = [&](std::size_t piece) { return rows[rows[piece].parent - 1U].position; };
    const auto crosses = [&](std::size_t one, std::size_t other) {
        const auto [a, b, c, d] = std::array{start(one), rows[one].position, start(other), rows[other].position};
        constexpr auto least = 1e-9;
        return cross(a, b, c) * cross(a, b, d) < -least * least && cross(c, d, a) * cross(c, d, b) < -least * least;
    };
    const auto crossed = std::ranges::count_if(pieces, [&](std::size_t one) { return std::ranges::any_of(pieces, [&](std::size_t other) { return other < one && crosses(one, other); }); });
    CHECK(crossed == 0);
}

TEST_CASE("Growth stopped at a moment is the beginning of longer growth", "[growth]") {
    Sheet sheet{};
    const auto places = [&](float until) {
        auto found = sheet.grown() | std::views::filter([&](const field_branch_station& row) { return row.arrival <= until; }) | std::views::transform([](const field_branch_station& row) static {
            return std::array{row.arrival, row.position.x, row.position.y};
        }) | std::ranges::to<std::vector>();
        std::ranges::sort(found);
        return found;
    };
    constexpr auto moment = 24.0F;
    const auto whole = places(moment);
    sheet.parameters.duration = moment;
    CHECK(places(moment) == whole);
}

TEST_CASE("Radii add up at a fork by the power asked for", "[growth]") {
    Sheet sheet{};
    sheet.parameters.girth.power = GENERATE(2.0F, 3.0F);
    const auto power = double{sheet.parameters.girth.power};
    const auto rows = sheet.grown();
    std::vector<double> joined(rows.size());
    std::ranges::for_each(rows | std::views::filter([](const field_branch_station& row) static { return row.parent > 0U; }),
        [&](const field_branch_station& row) { joined[row.parent - 1U] += std::pow(double{row.radius}, power); });
    std::ranges::for_each(std::views::zip(rows, joined) | std::views::filter([](const auto& held) static { return std::get<1>(held) > 0.0; }), [&](const auto& held) {
        const auto& [row, sum] = held;
        CHECK_THAT(std::pow(double{row.radius}, power), WithinRel(sum, 1e-3));
    });
}

}
