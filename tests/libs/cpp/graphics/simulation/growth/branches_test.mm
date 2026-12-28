#include <catch2/catch_message.hpp>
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
#include <span>
#include <vector>

#include "graphics/shading/fields/paths.h"
#include "graphics/simulation/growth/branches.h"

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

auto grown(const simulation_branch_parameters& asked, std::span<const float> openness = {}) -> std::vector<field_branch_station> {
    constexpr std::array tips{
        simulation_growth_tip{.position = {.x = 0.5F, .y = 0.03F, .z = 0}, .heading = {.x = 0, .y = 1, .z = 0}, .time = 0},
        simulation_growth_tip{.position = {.x = 0.03F, .y = 0.4F, .z = 0}, .heading = {.x = 1, .y = 0, .z = 0}, .time = 3}
    };
    const simulation_branch_scene scene{
        .ground = {.domain = {.size = {.x = 1.0F, .y = 1.0F, .z = 0.001F}, .lower = {}, .upper = {}}, .cells = {cells, cells, 1U}, .openness = openness.data(), .opening = nullptr},
        .tips = tips.data(),
        .tip_count = tips.size(),
        .parameters = asked
    };
    scheduling_refusal refusal{};
    std::vector<field_branch_station> rows(simulation_branches_grow(&scene, nullptr, 0, &refusal));
    INFO(refusal.control);
    REQUIRE(rows.size() > 50U);
    REQUIRE(simulation_branches_grow(&scene, rows.data(), rows.size(), nullptr) == rows.size());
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
    const auto rows = grown(asked);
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
    const auto open = [](std::uint32_t cell) static { return cell / cells != 20U || (cell % cells >= 18U && cell % cells < 22U); };
    const auto rows = grown(root, std::views::indices(cells * cells) | std::views::transform([&](std::uint32_t cell) { return open(cell) ? 1.0F : 0.0F; }) | std::ranges::to<std::vector>());
    CHECK(std::ranges::any_of(rows, [](const field_branch_station& row) static { return row.position.y > 0.6F; }));
    std::ranges::for_each(rows | std::views::filter([](const field_branch_station& row) static { return row.parent > 0U; }), [&](const field_branch_station& row) {
        const auto& from = rows[row.parent - 1U];
        const auto cell_at = [&](std::uint32_t part) {
            const auto along = [&](float start, float end) { return static_cast<std::uint32_t>(std::lerp(start, end, static_cast<float>(part) / 16.0F) * float{cells}); };
            return along(from.position.x, row.position.x) + (cells * along(from.position.y, row.position.y));
        };
        CAPTURE(row.position.x, row.position.y);
        CHECK(std::ranges::all_of(std::views::indices(17U) | std::views::transform(cell_at), open));
    });
}

TEST_CASE("Pieces of a sheet never cross, whether a tip turns away or ends on what it meets", "[growth]") {
    auto asked = root;
    asked.meeting = GENERATE(simulation_branch_meeting_apart, simulation_branch_meeting_stopped);
    const auto rows = grown(asked);
    const auto pieces = rows | std::views::filter([](const field_branch_station& row) static { return row.parent > 0U; }) | std::views::transform([&](const field_branch_station& row) {
        return std::array{rows[row.parent - 1U].position, row.position};
    }) | std::ranges::to<std::vector>();
    const auto parted = [](const std::array<packed_float3, 2>& piece, const std::array<packed_float3, 2>& other) static {
        return cross(piece[0], piece[1], other[0]) * cross(piece[0], piece[1], other[1]) < -1e-18;
    };
    CHECK(std::ranges::count_if(pieces, [&](const auto& piece) { return std::ranges::any_of(pieces, [&](const auto& other) { return parted(piece, other) && parted(other, piece); }); }) == 0);
}

TEST_CASE("Growth stopped at a moment is the beginning of longer growth", "[growth]") {
    constexpr auto moment = 24.0F;
    const auto places = [](const simulation_branch_parameters& asked) {
        auto found = grown(asked)
                     | std::views::filter([](const field_branch_station& row) static { return row.arrival <= moment; })
                     | std::views::transform([](const field_branch_station& row) static { return std::array{row.arrival, row.position.x, row.position.y}; })
                     | std::ranges::to<std::vector>();
        std::ranges::sort(found);
        return found;
    };
    auto asked = root;
    asked.duration = moment;
    CHECK(places(asked) == places(root));
}

}
