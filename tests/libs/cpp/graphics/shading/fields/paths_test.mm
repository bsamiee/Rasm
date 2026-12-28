#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <random>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/shading/dispatch.hpp"
#include "graphics/shading/fields/paths.h"
#include "testing/tolerance.hpp"

namespace {

using test::Tolerance;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto tree_of(std::span<const field_waypoint> waypoints) -> std::vector<std::uint32_t> {
    const auto count = static_cast<std::uint32_t>(waypoints.size());
    std::vector<std::uint32_t> held(field_tree_size(waypoints.data(), count) / sizeof(std::uint32_t));
    field_tree_write(waypoints.data(), count, 0.5F, reinterpret_cast<field_tree*>(held.data()));
    return held;
}

auto on_page(double x, double y, std::uint32_t from, float smoothness = 0, float width = 0.1F) -> field_waypoint {
    return {.position = {static_cast<float>(x), static_cast<float>(y), 0}, .width = width, .facing = {0, 0, 1}, .pressure = 1, .from = from, .smoothness = smoothness};
}

auto closed(std::span<const simd_double2> corners, float smoothness) -> std::vector<field_waypoint> {
    return std::views::indices(corners.size() + 1UZ) | std::views::transform([&](std::size_t row) {
        const auto at = corners[row % corners.size()];
        return on_page(at.x, at.y, row == 0UZ ? +field_none : static_cast<std::uint32_t>(row - 1UZ), smoothness);
    }) | std::ranges::to<std::vector>();
}

auto place(const packed_float3& at) -> simd_double3 { return {at.x, at.y, at.z}; }

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "The nearest place on forking strokes is the one a search of every segment finds", "[gpu][shading][paths]") {
    constexpr std::uint32_t rows = 600;
    std::mt19937 draws{11};
    std::uniform_real_distribution<float> unit{0, 1};
    std::vector<field_waypoint> waypoints;
    std::ranges::for_each(std::views::indices(rows), [&](std::uint32_t row) {
        const auto from = row % 50U == 0U ? +field_none : row % 17U == 0U ? row - row % 50U : row - 1U;
        const packed_float3 start = from == field_none ? packed_float3{8 * unit(draws), 8 * unit(draws), 8 * unit(draws)} : waypoints[from].position;
        const auto moved = [&](float at) { return at + unit(draws) - 0.4F; };
        waypoints.push_back({.position = {moved(start.x), moved(start.y), moved(start.z)}, .width = 0.4F * unit(draws), .facing = {}, .pressure = unit(draws), .from = from, .smoothness = 0});
    });
    const auto points = std::views::indices(2'000) | std::views::transform([&](int) { return packed_float3{12 * unit(draws), 12 * unit(draws), 12 * unit(draws)}; }) | std::ranges::to<std::vector>();
    const auto found = probe<field_nearest>("nearest_probe", points.size(), tree_of(waypoints), points, std::views::single(packed_float2{INFINITY, 0}));
    const auto apart = [&](simd_double3 point, std::uint32_t row) {
        const auto start = place(waypoints[waypoints[row].from].position);
        const auto along = place(waypoints[row].position) - start;
        const auto share = std::clamp(simd_dot(point - start, along) / simd_length_squared(along), 0.0, 1.0);
        return std::pair{simd_distance(point, start + share * along), share};
    };
    const Tolerance close{.absolute = 2e-5};
    std::ranges::for_each(std::views::zip(points, found), [&](const auto& pair) {
        const auto& [at, answer] = pair;
        const auto point = place(at);
        const auto segments = std::views::indices(rows) | std::views::filter([&](std::uint32_t row) { return waypoints[row].from != field_none; });
        const auto least = std::ranges::min(segments | std::views::transform([&](std::uint32_t row) { return apart(point, row).first; }));
        REQUIRE(answer.source < rows);
        const auto [distance, share] = apart(point, answer.source);
        const auto& to = waypoints[answer.source];
        CAPTURE(point.x, point.y, point.z, answer.source);
        CHECK(close(static_cast<double>(answer.distance), least));
        CHECK(close(distance, least));
        CHECK(Tolerance{.absolute = 1e-3}(static_cast<double>(answer.width), std::lerp(double(waypoints[to.from].width), double(to.width), share)));
        CHECK(simd_distance(point - double(answer.distance) * place(answer.direction), place(waypoints[to.from].position) + share * (place(to.position) - place(waypoints[to.from].position))) < 1e-4);
    });
}

TEST_CASE_METHOD(shading::Probes, "A wide stroke covers a point that lies nearer the middle of a thin one", "[gpu][shading][paths]") {
    const std::vector waypoints{on_page(0, 0, field_none, 0, 1), on_page(10, 0, 0, 0, 1), on_page(0, 2, field_none), on_page(10, 2, 2)};
    const std::vector points{packed_float3{5, 1.2F, 0}};
    const auto tree = tree_of(waypoints);
    CHECK(probe<field_nearest>("nearest_probe", 1, tree, points, std::views::single(packed_float2{INFINITY, 0})).front().contour == 1U);
    CHECK(probe<field_nearest>("nearest_probe", 1, tree, points, std::views::single(packed_float2{INFINITY, 1})).front().contour == 0U);
}

TEST_CASE_METHOD(shading::Probes, "A smooth closed path through points of a circle is that circle, with its left side negative", "[gpu][shading][paths]") {
    constexpr double radius = 3;
    const auto corners = std::views::indices(24) | std::views::transform([](int at) {
        const double angle = 2 * std::numbers::pi * at / 24;
        return radius * simd_double2{std::cos(angle), std::sin(angle)};
    }) | std::ranges::to<std::vector>();
    const auto points = std::views::indices(500) | std::views::transform([](int at) {
        const double angle = 0.0126 * at + 0.003;
        const double reach = 0.5 + 0.009 * at;
        return packed_float3{static_cast<float>(reach * std::cos(angle)), static_cast<float>(reach * std::sin(angle)), 0};
    }) | std::ranges::to<std::vector>();
    const auto found = probe<field_nearest>("nearest_probe", points.size(), tree_of(closed(corners, 1)), points, std::views::single(packed_float2{INFINITY, 0}));
    std::ranges::for_each(std::views::zip(points, found), [&](const auto& pair) {
        const auto& [at, answer] = pair;
        const auto angle = std::atan2(double(at.y), double(at.x));
        CAPTURE(at.x, at.y);
        CHECK(Tolerance{.absolute = 2e-3}(static_cast<double>(answer.distance), std::hypot(double(at.x), double(at.y)) - radius));
        CHECK(Tolerance{.absolute = 5e-3}(static_cast<double>(answer.along), radius * (angle < 0 ? angle + 2 * std::numbers::pi : angle)));
    });
}

TEST_CASE_METHOD(shading::Probes, "A stroke reads the corner ahead and the length left, and reaches across the edge of its tile", "[gpu][shading][paths]") {
    const std::vector<simd_double2> corners{{1, 1}, {5, 1}, {5, 4}, {1, 4}};
    const auto tree = tree_of(closed(corners, 0));
    const std::vector points{packed_float3{4.5F, 0.75F, 0}, packed_float3{1.5F, 0.75F, 0}, packed_float3{2, 5.8F, 0}};
    const auto read = [&](float period, field_stroke_reading reading) {
        return probe<std::array<float, 4>>("stroke_probe", points.size(), tree, points, std::views::single(packed_float2{period, period}), std::views::single(reading));
    };
    const auto matches = [](const std::array<float, 4>& actual, const std::array<double, 4>& expected) {
        return std::ranges::equal(actual | std::views::transform([](float value) static { return static_cast<double>(value); }), expected, Tolerance{.absolute = 1e-4});
    };
    constexpr double right_angle = std::numbers::pi / 2;
    const auto placed = read(0, field_stroke_reading_place);
    const auto extended = read(0, field_stroke_reading_extent);
    CHECK(matches(placed[0], {0.15, 3.5, 1, 1}));
    CHECK(matches(extended[0], {14, 10.5, 0.5, right_angle}));
    CHECK(matches(extended[1], {14, 13.5, 0.5, right_angle}));
    CHECK(matches(read(6, field_stroke_reading_place)[2], {1.1, 1, 1, 1}));
}

TEST_CASE_METHOD(shading::Probes, "A point beside the border two units share lies inside its own", "[gpu][shading][paths]") {
    std::vector<field_tree_leaf> leaves;
    std::ranges::for_each(std::views::indices(2U), [&](std::uint32_t unit) {
        const auto left = static_cast<float>(unit);
        const std::array<simd_float2, 5> corners{{{left, 0}, {left + 1, 0}, {left + 1, 1}, {left, 1}, {left, 0}}};
        std::ranges::for_each(std::views::indices(8U), [&](std::uint32_t half) {
            const auto at = [&](float share) {
                const simd_float2 place = simd_mix(corners[half / 2U], corners[half / 2U + 1U], simd_float2{share, share});
                return packed_float3{place.x, place.y, 0};
            };
            const float start = 0.5F * static_cast<float>(half % 2U);
            leaves.push_back(
                {.start = at(start), .start_along = 0, .control = at(start + 0.25F), .end_along = 0, .end = at(start + 0.5F), .source = unit, .widths = {}, .shares = {0, 1}, .contour = field_none});
        });
    });
    const auto count = static_cast<std::uint32_t>(leaves.size());
    std::vector<std::uint32_t> tree(field_outline_tree_size(count) / sizeof(std::uint32_t));
    field_outline_tree_write(leaves.data(), count, 1e-6F, reinterpret_cast<field_tree*>(tree.data()));
    const std::vector points{packed_float3{0.9F, 0.5F, 0}, packed_float3{1.1F, 0.5F, 0}};
    const auto found = probe<field_nearest>("nearest_probe", points.size(), tree, points, std::views::single(packed_float2{INFINITY, 0}));
    std::ranges::for_each(std::views::zip(std::views::indices(2U), found), [](const auto& pair) static {
        const auto& [unit, answer] = pair;
        CAPTURE(unit);
        CHECK(answer.source == unit);
        CHECK(Tolerance{.absolute = 1e-5}(static_cast<double>(answer.distance), -0.1));
    });
}

}
