#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge {
    simd_double2 start;
    simd_double2 control;
    simd_double2 end;
};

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

auto rectangle(simd_double2 low, simd_double2 high) -> std::vector<simd_double2> { return {low, {high.x, low.y}, high, {low.x, high.y}}; }

auto outline(std::span<const simd_double2> corners) -> std::vector<Edge> {
    return std::views::indices(corners.size()) | std::views::transform([&](std::size_t at) {
        const auto next = corners[(at + 1UZ) % corners.size()];
        return Edge{corners[at], 0.5 * (corners[at] + next), next};
    }) | std::ranges::to<std::vector>();
}

auto tree_of(std::span<const std::vector<Edge>> outlines, double seam) -> std::vector<std::uint32_t> {
    const auto packed = [](simd_double2 at) { return packed_float3{static_cast<float>(at.x), static_cast<float>(at.y), 0}; };
    const auto leaves = std::views::indices(static_cast<std::uint32_t>(outlines.size()))
                        | std::views::transform([&](std::uint32_t shape) {
                              return outlines[shape] | std::views::transform([&, shape](const Edge& edge) {
                                  const simd_double2 leaving = 0.5 * (edge.start + edge.control);
                                  const simd_double2 arriving = 0.5 * (edge.control + edge.end);
                                  const simd_double2 middle = 0.5 * (leaving + arriving);
                                  const auto half = [&](simd_double2 start, simd_double2 control, simd_double2 end) {
                                      return field_tree_leaf{
                                          .start = packed(start),
                                          .start_along = 0,
                                          .control = packed(control),
                                          .end_along = 0,
                                          .end = packed(end),
                                          .source = shape,
                                          .widths = {},
                                          .shares = {0, 1},
                                          .contour = field_none
                                      };
                                  };
                                  return std::array{half(edge.start, leaving, middle), half(middle, arriving, edge.end)};
                              });
                          })
                        | std::views::join
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto count = static_cast<std::uint32_t>(leaves.size());
    std::vector<std::uint32_t> held(field_outline_tree_size(count) / sizeof(std::uint32_t));
    field_outline_tree_write(leaves.data(), count, static_cast<float>(seam), reinterpret_cast<field_tree*>(held.data()));
    return held;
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
    const std::vector outlines{outline(rectangle({0, 0}, {1, 1})), outline(rectangle({1, 0}, {2, 1}))};
    const std::vector points{packed_float3{0.9F, 0.5F, 0}, packed_float3{1.1F, 0.5F, 0}};
    const auto found = probe<field_nearest>("nearest_probe", points.size(), tree_of(outlines, 1e-6F), points, std::views::single(packed_float2{INFINITY, 0}));
    std::ranges::for_each(std::views::zip(std::views::indices(2U), found), [](const auto& pair) static {
        const auto& [unit, answer] = pair;
        CAPTURE(unit);
        CHECK(answer.source == unit);
        CHECK(Tolerance{.absolute = 1e-5}(static_cast<double>(answer.distance), -0.1));
    });
}

TEST_CASE_METHOD(shading::Probes, "A point outside a shape stays outside where the shape is thinner than its seam or ends in a cusp", "[gpu][shading][paths]") {
    struct Row {
        std::vector<Edge> outline;
        packed_float3 point;
        double distance;
    };

    constexpr double seam = 0x1p-7;
    constexpr double thin = 0.5 * seam;
    const auto sliver = outline(rectangle({0, 0}, {10, thin}));
    const std::vector<Edge> cusp{{{-1, -1}, {-0.5, 0}, {0, 0}}, {{0, 0}, {-0.5, 0}, {-1, 1}}, {{-1, 1}, {-1, 0}, {-1, -1}}};
    const std::vector<Edge> notch{{{0, 0}, {-0.5, 0}, {-1, -1}}, {{-1, -1}, {0, -1}, {1, -1}}, {{1, -1}, {1, 0}, {1, 1}}, {{1, 1}, {0, 1}, {-1, 1}}, {{-1, 1}, {-0.5, 0}, {0, 0}}};
    const auto [shape, point, distance] = GENERATE_COPY(values<Row>({
        {sliver, {3.3F, 1, 0}, 1 - thin},
        {sliver, {3.3F, -1, 0}, 1},
        {sliver, {5, 1, 0}, 1 - thin},
        {sliver, {11, 1, 0}, std::hypot(1, 1 - thin)},
        {sliver, {11, 0, 0}, 1},
        {cusp, {0.1F, 0.05F, 0}, std::hypot(0.1, 0.05)},
        {cusp, {0.1F, -0.05F, 0}, std::hypot(0.1, 0.05)},
        {cusp, {0.1F, 0, 0}, 0.1},
        {notch, {0.1F, 0.05F, 0}, -std::hypot(0.1, 0.05)},
        {notch, {0.1F, -0.05F, 0}, -std::hypot(0.1, 0.05)},
        {notch, {0.1F, 0, 0}, -0.1},
    }));
    CAPTURE(point.x, point.y);
    const auto found = probe<field_nearest>("nearest_probe", 1, tree_of(std::array{shape}, seam), std::vector{point}, std::views::single(packed_float2{INFINITY, 0})).front();
    CHECK(Tolerance{.absolute = 1e-5}(static_cast<double>(found.distance), distance));
}

TEST_CASE("Bends lie between the stations of a fork, on its sheet, and are measured along their own way", "[shading][paths]") {
    const auto depth = GENERATE(0U, 1U, 5U);
    CAPTURE(depth);
    const std::array given{
        field_branch_station{.position = {.x = 0, .y = 0, .z = 0}, .radius = 0.4F},
        field_branch_station{.position = {.x = 0, .y = 8, .z = 0}, .radius = 0.2F, .arrival = 8, .parent = 1},
        field_branch_station{.position = {.x = 6, .y = 8, .z = 0}, .radius = 0.2F, .arrival = 14, .parent = 2},
        field_branch_station{.position = {.x = 0, .y = 11, .z = 0}, .radius = 0, .arrival = 11, .parent = 2, .order = 1}
    };
    const field_branch_bends bends{.displacement = 0.3F, .roughness = 0.6F, .depth = depth, .drift = 0, .facing = {.x = 0, .y = 0, .z = 1}, .seed = {.seed = 7, .draw = 0, .stream = 0}};
    std::vector<field_branch_station> bent(field_branches_bend(given.data(), given.size(), &bends, nullptr, 0));
    const auto pieces = std::size_t{1} << depth;
    REQUIRE(bent.size() == 1 + (3 * pieces));
    REQUIRE(field_branches_bend(given.data(), given.size(), &bends, bent.data(), bent.size()) == bent.size());

    std::ranges::for_each(std::views::indices(given.size()), [&](std::size_t row) {
        const auto& kept = bent[row * pieces];
        CAPTURE(row);
        CHECK((kept.position.x == given[row].position.x && kept.position.y == given[row].position.y));
        CHECK_THAT(kept.radius, Catch::Matchers::WithinAbs(given[row].radius, 1e-6));
        CHECK(kept.order == given[row].order);
    });
    CHECK(bent[1 + (2 * pieces)].parent == 1 + pieces);
    std::ranges::for_each(std::views::indices(bent.size()) | std::views::drop(1), [&](std::size_t row) {
        const auto& to = bent[row];
        CAPTURE(row);
        REQUIRE((to.parent > 0U && to.parent <= row));
        const auto& from = bent[to.parent - 1U];
        CHECK(to.position.z == 0.0F);
        CHECK_THAT(double(to.distance) - double(from.distance), Catch::Matchers::WithinRel(std::hypot(double(to.position.x) - from.position.x, double(to.position.y) - from.position.y), 1e-3));
    });
}

TEST_CASE("Trees trimmed to a moment end where their tips were, and are as thick as they had grown by then", "[shading][paths]") {
    constexpr std::array given{
        field_branch_station{.position = {.x = 0, .y = 0, .z = 0}},
        field_branch_station{.position = {.x = 0, .y = 8, .z = 0}, .distance = 8, .arrival = 8, .parent = 1},
        field_branch_station{.position = {.x = 6, .y = 8, .z = 0}, .distance = 14, .arrival = 14, .parent = 2},
        field_branch_station{.position = {.x = 12, .y = 8, .z = 0}, .distance = 20, .arrival = 20, .parent = 3},
        field_branch_station{.position = {.x = 0, .y = 11, .z = 0}, .distance = 11, .arrival = 11, .parent = 2, .order = 1}
    };
    constexpr field_branch_girth girth{.tip = 0.3F, .widest = 0.45F, .power = 2, .thickening = 0};
    const auto trimmed = [&](float moment) {
        std::vector<field_branch_station> rows(given.size());
        rows.resize(field_branches_trim(given.data(), given.size(), moment, &girth, rows.data(), rows.size()));
        return rows;
    };
    const auto alike = [](const field_branch_station& row, double x, double y, double radius, std::uint32_t parent) {
        CAPTURE(row.position.x, row.position.y, row.radius, row.parent);
        CHECK(Tolerance{.absolute = 1e-5}(double(row.position.x), x));
        CHECK(Tolerance{.absolute = 1e-5}(double(row.position.y), y));
        CHECK(Tolerance{.absolute = 1e-5}(double(row.radius), radius));
        CHECK(row.parent == parent);
    };
    const auto forking = trimmed(10);
    REQUIRE(forking.size() == 4U);
    alike(forking[1], 0, 8, 0.3 * std::numbers::sqrt2, 1);
    alike(forking[2], 2, 8, 0.3, 2);
    alike(forking[3], 0, 10, 0.3, 2);
    const auto fresh = trimmed(8);
    REQUIRE(fresh.size() == 2U);
    alike(fresh[1], 0, 8, 0.3, 1);
    CHECK(trimmed(20).size() == given.size());
}

}
