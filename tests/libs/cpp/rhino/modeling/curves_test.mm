#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <memory>
#include <numbers>
#include <ranges>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/modeling/curves.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The Rhino geometry solver projects an off-plane point onto the interior of a rational arc", "[modeling][curve]") {
    constexpr double radius = 2.0;
    const ON_Arc quarter{ON_Plane::World_xy, radius, std::numbers::pi / 2.0};
    ON_NurbsCurve curve;
    REQUIRE(quarter.GetNurbForm(curve) != 0);
    REQUIRE(curve.IsRational());
    REQUIRE(curve.SetDomain(-4.0, 6.0));
    const auto [x, y] = GENERATE(table<double, double>({{3.0, 4.0}, {4.0, 3.0}}));
    const double scale = radius / std::hypot(x, y);
    const ON_3dPoint expected{scale * x, scale * y, 0.0};
    double parameter = ON_UNSET_VALUE;
    REQUIRE(curve.GetClosestPoint(ON_3dPoint{x, y, 3.0}, &parameter));
    CHECK(curve.Domain().Includes(parameter, true));
    CHECK_THAT(curve.PointAt(parameter).DistanceTo(expected), Catch::Matchers::WithinAbs(0.0, tolerance));
}

TEST_CASE("A signed height ramp follows the surface normal and has the hypotenuse length", "[modeling][curve]") {
    const auto [first, last] = GENERATE(table<double, double>({{-2.0, 1.0}, {0.5, -0.5}}));
    const auto plane = GENERATE(ON_Plane::World_yz, ON_Plane::World_zx, ON_Plane::World_xy);
    ON_PlaneSurface surface{plane};
    REQUIRE(surface.SetExtents(0, ON_Interval{0.0, 4.0}, true));
    REQUIRE(surface.SetExtents(1, ON_Interval{0.0, 10.0}, true));
    const auto from = surface.PointAt(2.0, 2.0);
    const auto to = surface.PointAt(2.0, 8.0);
    ON_NurbsCurve path;
    REQUIRE(ON_LineCurve{from, to}.GetNurbForm(path) != 0);
    REQUIRE(path.SetDomain(0.0, 1.0));
    const std::array heights{rhino_height{.parameter = 0.0, .distance = first}, rhino_height{.parameter = 1.0, .distance = last}};
    const rhino_curve_edit edit{
        .kind = rhino_curve_edit_kind_offset_normal, .reserved = 0U, .data = {.offset = {.surface = &surface, .heights = heights.data(), .height_count = heights.size(), .tolerance = tolerance}}
    };
    std::unique_ptr<ON_Geometry> result;
    REQUIRE(rhino_curve_edit_apply(&path, &edit, std::out_ptr(result)) == rhino_status_done);
    const auto* lifted = ON_Curve::Cast(result.get());
    REQUIRE(lifted != nullptr);
    double length{};
    REQUIRE(lifted->GetLength(&length));
    CHECK_THAT(length, Catch::Matchers::WithinAbs(std::hypot(from.DistanceTo(to), last - first), tolerance));
    CHECK_THAT(lifted->PointAtStart().DistanceTo(from + first * plane.zaxis), Catch::Matchers::WithinAbs(0.0, tolerance));
    CHECK_THAT(lifted->PointAtEnd().DistanceTo(to + last * plane.zaxis), Catch::Matchers::WithinAbs(0.0, tolerance));
}

TEST_CASE("A height table that is empty, unordered, unset, or past the path ends refuses without an offset", "[modeling][curve]") {
    const auto [stations, reason] = GENERATE(table<std::vector<rhino_height>, rhino_status>(
        {{std::vector<rhino_height>{}, rhino_status_out_of_range},
            {std::vector{rhino_height{.parameter = 0.5, .distance = 1.0}, rhino_height{.parameter = 0.5, .distance = 2.0}}, rhino_status_invalid},
            {std::vector{rhino_height{.parameter = 0.0, .distance = ON_DBL_QNAN}, rhino_height{.parameter = 1.0, .distance = 2.0}}, rhino_status_invalid},
            {std::vector{rhino_height{.parameter = 0.0, .distance = 1.0}, rhino_height{.parameter = 1.5, .distance = 2.0}}, rhino_status_mismatched}}));
    CAPTURE(stations.size(), reason);
    ON_PlaneSurface surface{ON_Plane::World_xy};
    REQUIRE(surface.SetExtents(0, ON_Interval{0.0, 4.0}, true));
    REQUIRE(surface.SetExtents(1, ON_Interval{0.0, 10.0}, true));
    ON_NurbsCurve path;
    REQUIRE(ON_LineCurve{surface.PointAt(2.0, 2.0), surface.PointAt(2.0, 8.0)}.GetNurbForm(path) != 0);
    REQUIRE(path.SetDomain(0.0, 1.0));
    const rhino_curve_edit edit{
        .kind = rhino_curve_edit_kind_offset_normal, .reserved = 0U, .data = {.offset = {.surface = &surface, .heights = stations.data(), .height_count = stations.size(), .tolerance = tolerance}}
    };
    void* output = &surface;
    CHECK(rhino_curve_edit_apply(&path, &edit, &output) == reason);
    CHECK(output == nullptr);
}

TEST_CASE("Refining a path on a curved surface preserves every fixed anchor in world space and traversal order", "[modeling][curve]") {
    const auto [levels, refined] = GENERATE(table<int, std::size_t>({{1, 5UZ}, {2, 9UZ}, {3, 17UZ}}));
    ON_NurbsSurface surface{3, false, 3, 2, 3, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(0, 1.0));
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    const auto section = std::array{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{2.0, 0.0, 2.0}, ON_3dPoint{4.0, 0.0, 0.0}};
    std::ranges::for_each(std::views::zip(std::views::iota(0), section), [&surface](const auto& indexed) {
        const auto& [index, point] = indexed;
        REQUIRE(surface.SetCV(index, 0, point));
        REQUIRE(surface.SetCV(index, 1, point + ON_3dVector{0.0, 10.0, 0.0}));
    });
    const std::array nodes{
        rhino_surface_node{.uv = {.x = 0.1, .y = 0.1}, .parameter = 0.0, .fixed = true, .reserved = {}},
        rhino_surface_node{.uv = {.x = 0.3, .y = 0.45}, .parameter = 1.0, .fixed = false, .reserved = {}},
        rhino_surface_node{.uv = {.x = 0.5, .y = 0.8}, .parameter = 2.0, .fixed = true, .reserved = {}},
        rhino_surface_node{.uv = {.x = 0.7, .y = 0.5}, .parameter = 3.0, .fixed = false, .reserved = {}},
        rhino_surface_node{.uv = {.x = 0.9, .y = 0.2}, .parameter = 4.0, .fixed = true, .reserved = {}}
    };
    std::vector<rhino_surface_node> path;
    const rhino_rows solved{.context = &path, .receive = [](void* context, const void* rows, std::size_t count) {
                                static_cast<decltype(path)*>(context)->append_range(std::views::counted(static_cast<const rhino_surface_node*>(rows), static_cast<std::ptrdiff_t>(count)));
                            }};
    REQUIRE(rhino_surface_curve_solve(&surface, nodes.data(), nodes.size(), nullptr, levels, false, solved) == rhino_status_done);
    CHECK(path.size() == refined);
    CHECK(std::ranges::adjacent_find(path, std::ranges::greater_equal{}, &rhino_surface_node::parameter) == path.end());
    auto fixed = path | std::views::filter(&rhino_surface_node::fixed);
    CHECK(std::ranges::equal(fixed, nodes | std::views::filter(&rhino_surface_node::fixed), [&](const auto& actual, const auto& given) {
        return surface.PointAt(actual.uv.x, actual.uv.y).DistanceTo(surface.PointAt(given.uv.x, given.uv.y)) <= ON_ZERO_TOLERANCE;
    }));
}

TEST_CASE("A surface solve refuses an unordered parameter, an unset tolerance, a level count past its limits, or an uncountable refinement without publishing", "[modeling][curve]") {
    const auto [middle, levels, accuracy, reason] = GENERATE(table<double, int, double, rhino_status>(
        {{1.0, 2, 0.0, rhino_status_invalid},
            {3.5, 2, 0.0, rhino_status_invalid},
            {2.0, 2, ON_UNSET_VALUE, rhino_status_invalid},
            {2.0, 0, 0.0, rhino_status_out_of_range},
            {2.0, std::numeric_limits<int>::digits, 0.0, rhino_status_out_of_range},
            {2.0, std::numeric_limits<int>::digits - 1, 0.0, rhino_status_out_of_range}}));
    CAPTURE(middle, levels, accuracy);
    ON_PlaneSurface surface{ON_Plane::World_xy};
    const std::array nodes{
        rhino_surface_node{.uv = {.x = 0.0, .y = 0.0}, .parameter = 0.0, .fixed = true, .reserved = {}},
        rhino_surface_node{.uv = {.x = 0.25, .y = 0.25}, .parameter = 1.0, .fixed = false, .reserved = {}},
        rhino_surface_node{.uv = {.x = 0.5, .y = 0.5}, .parameter = middle, .fixed = false, .reserved = {}},
        rhino_surface_node{.uv = {.x = 0.75, .y = 0.75}, .parameter = 3.0, .fixed = false, .reserved = {}},
        rhino_surface_node{.uv = {.x = 1.0, .y = 1.0}, .parameter = 4.0, .fixed = true, .reserved = {}}
    };
    unsigned publications{};
    const rhino_rows receive{.context = &publications, .receive = [](void* context, const void*, std::size_t) { ++*static_cast<unsigned*>(context); }};
    std::array<double, std::numeric_limits<int>::digits> tolerances{};
    tolerances.front() = accuracy;
    CHECK(rhino_surface_curve_solve(&surface, nodes.data(), nodes.size(), tolerances.data(), levels, false, receive) == reason);
    CHECK(publications == 0U);
}
