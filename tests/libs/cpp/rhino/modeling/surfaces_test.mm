#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <memory>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/surfaces.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto request_of(rhino_loft_kind kind, rhino_loft_simplification simplification) -> rhino_loft {
    constexpr rhino_loft_end natural{
        .point = {}, .condition = rhino_loft_condition_natural, .direction = rhino_tangent_direction_automatic, .has_point = false, .matches_tangent = false, .reserved = {}
    };
    return {
        .start = natural,
        .end = natural,
        .tolerance = tolerance,
        .angle_tolerance_radians = 1.0e-2,
        .refit_tolerance = simplification == rhino_loft_simplification_refit ? tolerance : 0.0,
        .rebuild_points = 10,
        .kind = kind,
        .simplification = simplification,
        .closed = false,
        .solid = true,
        .splits_at_tangents = true,
        .reserved = 0
    };
}

auto section(const ON_ArcCurve& curve [[clang::lifetimebound]]) -> rhino_loft_section {
    return {.curve = &curve, .brep = nullptr, .plane = {}, .seam = ON_UNSET_VALUE, .trim = 0, .reversed = false, .planar = false, .reserved = {}};
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto creased(double deviation) -> ON_NurbsSurface {
    ON_NurbsSurface surface{3, false, 3, 2, 5, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    std::ranges::for_each(std::views::enumerate(std::array{0.0, 0.0, 0.5, 0.5, 1.0, 1.0}), [&surface](const auto& indexed) {
        const auto& [index, knot] = indexed;
        REQUIRE(surface.SetKnot(0, static_cast<int>(index), knot));
    });
    const int rows = surface.CVCount(1);
    std::ranges::for_each(std::views::indices(surface.CVCount()), [&surface, deviation, rows](int index) {
        const int u_index = index / rows;
        const int v_index = index % rows;
        REQUIRE(surface.SetCV(u_index, v_index, ON_3dPoint{static_cast<double>(u_index), 3.0 * v_index, u_index == 3 ? deviation : 0.0}));
    });
    REQUIRE(surface.IsValid());
    return surface;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Straightening a surface removes a tangent jump within tolerance at its double knot and declines a sharper one", "[modeling][surface]") {
    constexpr double accuracy = 1.0e-3;
    const auto surface = creased(1.0e-4);
    std::unique_ptr<ON_Geometry> result;
    REQUIRE(rhino_fit_create(&surface, rhino_fit_kind_straighten, accuracy, std::out_ptr(result)) == rhino_status_done);
    const auto* straightened = ON_Surface::Cast(result.get());
    REQUIRE(straightened != nullptr);
    ON_3dPoint at;
    ON_3dVector left;
    ON_3dVector right;
    ON_3dVector transverse;
    REQUIRE(straightened->Ev1Der(0.5, 0.5, at, left, transverse, 2));
    REQUIRE(straightened->Ev1Der(0.5, 0.5, at, right, transverse, 1));
    CHECK_THAT(std::atan2(ON_CrossProduct(left, right).Length(), left * right), Catch::Matchers::WithinAbs(0.0, 1.0e-7));
    const auto sharp = creased(1.0e-2);
    test::expect_geometry_refusal(rhino_status_declined, [&](ON_Geometry*& output) { return rhino_fit_create(&sharp, rhino_fit_kind_straighten, accuracy, &output); });
}

TEST_CASE("A solid loft made away from the main thread with no document open encloses its frustum within the tolerance of its surface", "[isolated][modeling][loft]") {
    constexpr double foot = 3.5;
    constexpr double head = 2.0;
    constexpr double height = 9.0;
    const auto [kind, simplification] =
        GENERATE(table<rhino_loft_kind, rhino_loft_simplification>({{rhino_loft_kind_straight, rhino_loft_simplification_none}, {rhino_loft_kind_normal, rhino_loft_simplification_refit}}));
    CAPTURE(kind, simplification);
    REQUIRE(RhinoApp().ActiveDoc() == nullptr);
    const auto request = request_of(kind, simplification);
    const ON_ArcCurve lower{ON_Circle{ON_Plane::World_xy, foot}};
    const ON_ArcCurve upper{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, height}, ON_3dVector::ZAxis}, head}};
    const std::array sections{section(lower), section(upper)};
    std::vector<std::unique_ptr<ON_Geometry>> made;
    std::int32_t refused{};
    const auto status = test::off_main_thread([&] { return rhino_loft_create(&request, sections.data(), sections.size(), test::taking_geometry(made), &refused); });
    REQUIRE(status == rhino_status_done);
    REQUIRE(made.size() == 1U);
    const auto* brep = ON_Brep::Cast(made.front().get());
    REQUIRE((brep != nullptr && brep->IsSolid()));
    ON_MassProperties solid;
    REQUIRE(brep->VolumeMassProperties(solid));
    const double volume = std::numbers::pi * height * ((foot * foot) + (foot * head) + (head * head)) / 3.0;
    const double area = std::numbers::pi * (((foot + head) * std::hypot(height, head - foot)) + (foot * foot) + (head * head));
    CHECK_THAT(std::abs(solid.m_mass), Catch::Matchers::WithinAbs(volume, area * tolerance));
}

TEST_CASE("A loft names the section whose seam lies off its curve and hands over nothing", "[modeling][loft]") {
    const auto request = request_of(rhino_loft_kind_normal, rhino_loft_simplification_none);
    const ON_ArcCurve circle{ON_Circle{ON_Plane::World_xy, 1.0}};
    const auto off = GENERATE(0UZ, 2UZ);
    std::array sections{section(circle), section(circle), section(circle)};
    sections[off].seam = circle.Domain().Max() + 1.0;
    std::vector<std::unique_ptr<ON_Geometry>> result;
    std::int32_t refused{};
    CHECK(rhino_loft_create(&request, sections.data(), sections.size(), test::taking_geometry(result), &refused) == rhino_status_out_of_range);
    CHECK(std::cmp_equal(refused, off));
    CHECK(result.empty());
}
