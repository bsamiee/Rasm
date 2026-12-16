#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <numbers>
#include <ranges>
#include <vector>

#include "rhino/modeling/surfaces.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Straightening repairs a small tangent jump but preserves a sharp crease", "[modeling][surface]") {
    constexpr double limit = 1.0e-3;
    const auto deviation = GENERATE(1.0e-4, 1.0e-2);
    ON_NurbsSurface surface{3, false, 3, 2, 5, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    std::ranges::for_each(std::views::zip(std::views::iota(0), std::array{0.0, 0.0, 0.5, 0.5, 1.0, 1.0}), [&surface](const auto& indexed) {
        const auto& [index, knot] = indexed;
        REQUIRE(surface.SetKnot(0, index, knot));
    });
    std::ranges::for_each(std::views::indices(10), [&surface, deviation](int index) {
        const int u_index = index / 2;
        const int v_index = index % 2;
        REQUIRE(surface.SetCV(u_index, v_index, ON_3dPoint{static_cast<double>(u_index), 3.0 * v_index, u_index == 3 ? deviation : 0.0}));
    });
    REQUIRE(surface.IsValid());
    std::unique_ptr<ON_Geometry> result;
    const auto status = rhino_fit_create(&surface, rhino_fit_kind_straighten, limit, std::out_ptr(result));
    const auto repairable = deviation < limit;
    REQUIRE(status == (repairable ? rhino_status_done : rhino_status_declined));
    REQUIRE(static_cast<bool>(result) == repairable);
    const auto* evaluated = repairable ? ON_Surface::Cast(result.get()) : &surface;
    REQUIRE(evaluated != nullptr);
    ON_3dPoint at;
    ON_3dVector left;
    ON_3dVector right;
    ON_3dVector transverse;
    REQUIRE(evaluated->Ev1Der(0.5, 0.5, at, left, transverse, 2));
    REQUIRE(evaluated->Ev1Der(0.5, 0.5, at, right, transverse, 1));
    CHECK_THAT(std::atan2(ON_CrossProduct(left, right).Length(), left * right), Catch::Matchers::WithinAbs(repairable ? 0.0 : std::atan(deviation), 1.0e-7));
}

TEST_CASE("A solid straight loft between concentric circles encloses the volume of their frustum", "[modeling][loft]") {
    const auto radius = GENERATE(1.25, 3.5);
    const auto top = GENERATE(1.25, 2.0);
    const auto height = GENERATE(2.5, 9.0);
    const ON_ArcCurve lower{ON_Circle{ON_Plane::World_xy, radius}};
    const ON_ArcCurve upper{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, height}, ON_3dVector::ZAxis}, top}};
    const std::array sections{
        rhino_loft_section{.curve = &lower, .brep = nullptr, .plane = {}, .seam = ON_UNSET_VALUE, .trim = 0, .reversed = false, .planar = false, .reserved = {}},
        rhino_loft_section{.curve = &upper, .brep = nullptr, .plane = {}, .seam = ON_UNSET_VALUE, .trim = 0, .reversed = false, .planar = false, .reserved = {}}
    };
    constexpr rhino_loft_end end{.point = {}, .condition = rhino_loft_condition_natural, .direction = rhino_tangent_direction_automatic,
        .has_point = false, .matches_tangent = false, .reserved = {}};
    const rhino_loft loft{.start = end, .end = end, .tolerance = tolerance, .angle_tolerance = 1.0e-2, .refit_tolerance = tolerance, .rebuild_points = 10,
        .kind = rhino_loft_kind_straight, .simplification = rhino_loft_simplification_none, .closed = false, .solid = true, .splits_at_tangents = true, .reserved = 0};
    ON_SimpleArray<ON_Geometry*> pieces;
    const auto status = rhino_loft_create(&loft, sections.data(), sections.size(), &pieces);
    const auto owned = pieces | std::views::transform([](ON_Geometry* piece) static { return std::unique_ptr<ON_Geometry>{piece}; }) | std::ranges::to<std::vector>();
    REQUIRE(status == rhino_status_done);
    REQUIRE(owned.size() == 1U);
    const auto* solid = ON_Brep::Cast(owned.front().get());
    REQUIRE(solid != nullptr);
    REQUIRE(solid->IsSolid());
    ON_MassProperties volume;
    REQUIRE(solid->VolumeMassProperties(volume));
    const auto expected = std::numbers::pi * height * (radius * radius + radius * top + top * top) / 3.0;
    CHECK_THAT(std::abs(volume.m_mass), Catch::Matchers::WithinRel(expected, tolerance));
}
