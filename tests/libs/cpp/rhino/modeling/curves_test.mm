#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/curves.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

// --- [FIXTURES] ------------------------------------------------------------------------

auto offset_from(const ON_Surface& surface, std::span<const rhino_height> heights, std::uint32_t max_refinements) -> rhino_curve_offset {
    return {
        .surface = &surface,
        .heights = heights.data(),
        .height_count = heights.size(),
        .tolerance = tolerance,
        .max_control_points = 0U,
        .max_refinements = max_refinements,
        .reserved = 0U,
        .cancellation = {}
    };
}

auto arched_sheet() -> ON_NurbsSurface {
    ON_NurbsSurface surface{3, false, 3, 2, 3, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(0, 1.0));
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    std::ranges::for_each(std::views::enumerate(std::array{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{2.0, 0.0, 2.0}, ON_3dPoint{4.0, 0.0, 0.0}}), [&surface](const auto& indexed) {
        const auto& [index, point] = indexed;
        REQUIRE(surface.SetCV(static_cast<int>(index), 0, point));
        REQUIRE(surface.SetCV(static_cast<int>(index), 1, point + ON_3dVector{0.0, 10.0, 0.0}));
    });
    return surface;
}

struct Offset_path {
    ON_PlaneSurface surface;
    ON_NurbsCurve path;

    explicit Offset_path(const ON_Plane& plane)
        : surface{plane} {
        REQUIRE(surface.SetExtents(0, ON_Interval{0.0, 4.0}, true));
        REQUIRE(surface.SetExtents(1, ON_Interval{0.0, 10.0}, true));
        const ON_Line line{surface.PointAt(2.0, 2.0), surface.PointAt(2.0, 8.0)};
        REQUIRE(ON_LineCurve{line, 0.0, 1.0}.GetNurbForm(path) != 0);
    }

    auto offset(std::span<const rhino_height> heights) const -> rhino_curve_offset { return offset_from(surface, heights, 10U); }
};

template <std::size_t Count, std::size_t Anchors>
auto surface_nodes(const std::array<ON_2dPoint, Count>& coordinates, std::array<std::size_t, Anchors> fixed) -> std::array<rhino_surface_node, Count> {
    std::array<rhino_surface_node, Count> nodes{};
    std::ranges::transform(std::views::indices(Count), nodes.begin(), [&](std::size_t index) {
        const auto& point = coordinates[index];
        return rhino_surface_node{.uv = {.x = point.x, .y = point.y}, .parameter = static_cast<double>(index), .fixed = std::ranges::contains(fixed, index), .reserved = {}};
    });
    return nodes;
}

constexpr auto curve_options(const double* tolerances, int levels) -> rhino_surface_curve_options {
    return {.tolerances = tolerances, .max_samples = 0U, .fitting_tolerance = 0.0, .levels = levels, .periodic = false, .reserved = {}};
}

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
    const Offset_path fixture{plane};
    const auto domain = fixture.path.Domain();
    const auto from = fixture.path.PointAtStart();
    const auto to = fixture.path.PointAtEnd();
    const std::array heights{rhino_height{.parameter = domain.Min(), .distance = first}, rhino_height{.parameter = domain.Max(), .distance = last}};
    const auto offset = fixture.offset(heights);
    rhino_curve_offset_report report{};
    std::unique_ptr<ON_Geometry> result;
    REQUIRE(rhino_curve_offset_normal(&fixture.path, &offset, &report, std::out_ptr(result)) == rhino_status_done);
    CHECK(report.stop == rhino_curve_offset_stop_converged);
    CHECK(report.sampled_deviation <= tolerance);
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
    const Offset_path fixture{ON_Plane::World_xy};
    const auto offset = fixture.offset(stations);
    rhino_curve_offset_report report{};
    test::expect_geometry_refusal(reason, [&](void*& output) { return rhino_curve_offset_normal(&fixture.path, &offset, &report, &output); });
    CHECK(report.stop == rhino_curve_offset_stop_unavailable);
}

TEST_CASE("An offset out of refinements hands over its nearest curve and says it missed the tolerance, and a cancelled one hands over nothing", "[modeling][curve]") {
    const auto surface = arched_sheet();
    const std::unique_ptr<ON_Curve> section{surface.IsoCurve(0, surface.Domain(1).Mid())};
    ON_NurbsCurve path;
    REQUIRE((section && section->GetNurbForm(path) != 0));
    const std::array heights{rhino_height{.parameter = path.Domain().Min(), .distance = 1.0}};
    auto offset = offset_from(surface, heights, 0U);
    rhino_curve_offset_report report{};
    SECTION("Without a refinement") {
        std::unique_ptr<ON_Geometry> result;
        REQUIRE(rhino_curve_offset_normal(&path, &offset, &report, std::out_ptr(result)) == rhino_status_done);
        CHECK(ON_Curve::Cast(result.get()) != nullptr);
        CHECK(report.stop == rhino_curve_offset_stop_refinement_limit);
        CHECK(report.refinements == 0U);
        CHECK(report.sampled_deviation > tolerance);
    }
    SECTION("Cancelled before it starts") {
        offset.cancellation.requested = [](void*) static noexcept { return true; };
        test::expect_geometry_refusal(rhino_status_declined, [&](void*& output) { return rhino_curve_offset_normal(&path, &offset, &report, &output); });
        CHECK(report.stop == rhino_curve_offset_stop_cancelled);
    }
}

TEST_CASE("Refining a path on a curved surface samples every fixed node in place and names it", "[modeling][curve]") {
    const auto [levels, refined] = GENERATE(table<int, std::size_t>({{1, 5UZ}, {2, 9UZ}, {3, 17UZ}}));
    const auto surface = arched_sheet();
    const auto nodes = surface_nodes(std::array{ON_2dPoint{0.1, 0.1}, ON_2dPoint{0.3, 0.45}, ON_2dPoint{0.5, 0.8}, ON_2dPoint{0.7, 0.5}, ON_2dPoint{0.9, 0.2}}, std::array{0UZ, 2UZ, 4UZ});
    const auto options = curve_options(nullptr, levels);
    std::vector<rhino_surface_sample> path;
    path.reserve(refined);
    REQUIRE(rhino_surface_curve_solve(&surface, nodes.data(), nodes.size(), &options, test::collecting_rows<rhino_surface_sample>(path), nullptr) == rhino_status_done);
    CHECK(path.size() == refined);
    CHECK(std::ranges::adjacent_find(path, [](double lower, double upper) static { return !(lower < upper); }, &rhino_surface_sample::parameter) == path.end());
    auto fixed = path | std::views::filter([](const rhino_surface_sample& sample) static { return sample.node >= 0; });
    CHECK(std::ranges::equal(fixed, std::array{0, 2, 4}, {}, &rhino_surface_sample::node));
    CHECK(std::ranges::all_of(fixed, [&](const rhino_surface_sample& sample) {
        const auto& given = nodes.at(static_cast<std::size_t>(sample.node));
        return surface.PointAt(sample.uv.x, sample.uv.y).DistanceTo(surface.PointAt(given.uv.x, given.uv.y)) <= ON_ZERO_TOLERANCE;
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
    auto nodes = surface_nodes(std::array{ON_2dPoint{0.0, 0.0}, ON_2dPoint{0.25, 0.25}, ON_2dPoint{0.5, 0.5}, ON_2dPoint{0.75, 0.75}, ON_2dPoint{1.0, 1.0}}, std::array{0UZ, 4UZ});
    nodes[nodes.size() / 2U].parameter = middle;
    unsigned publications{};
    const std::array<double, std::numeric_limits<int>::digits> tolerances{accuracy};
    const auto options = curve_options(tolerances.data(), levels);
    CHECK(rhino_surface_curve_solve(&surface, nodes.data(), nodes.size(), &options, test::counting_rows(publications), nullptr) == reason);
    CHECK(publications == 0U);
}
