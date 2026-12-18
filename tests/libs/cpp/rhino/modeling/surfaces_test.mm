#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <numbers>
#include <ranges>
#include <thread>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/modeling/surfaces.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr double straightening = 1.0e-3;
constexpr rhino_loft_end natural_end{
    .point = {}, .condition = rhino_loft_condition_natural, .direction = rhino_tangent_direction_automatic, .has_point = false, .matches_tangent = false, .reserved = {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto creased(double deviation) -> ON_NurbsSurface {
    ON_NurbsSurface surface{3, false, 3, 2, 5, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    std::ranges::for_each(std::views::enumerate(std::array{0.0, 0.0, 0.5, 0.5, 1.0, 1.0}), [&surface](const auto& indexed) {
        const auto& [index, knot] = indexed;
        REQUIRE(surface.SetKnot(0, static_cast<int>(index), knot));
    });
    std::ranges::for_each(std::views::indices(10), [&surface, deviation](int index) {
        const int u_index = index / 2;
        const int v_index = index % 2;
        REQUIRE(surface.SetCV(u_index, v_index, ON_3dPoint{static_cast<double>(u_index), 3.0 * v_index, u_index == 3 ? deviation : 0.0}));
    });
    REQUIRE(surface.IsValid());
    return surface;
}

auto solid(rhino_loft_kind kind, rhino_loft_simplification simplification, double refit_tolerance) -> rhino_loft {
    return rhino_loft{
        .start = natural_end,
        .end = natural_end,
        .tolerance = tolerance,
        .angle_tolerance = 1.0e-2,
        .refit_tolerance = refit_tolerance,
        .rebuild_points = 10,
        .kind = kind,
        .simplification = simplification,
        .closed = false,
        .solid = true,
        .splits_at_tangents = true,
        .reserved = 0
    };
}

struct Frustum {
    double radius;
    double top;
    double height;

    auto volume() const -> double { return std::numbers::pi * height * ((radius * radius) + (radius * top) + (top * top)) / 3.0; }

    auto area() const -> double { return std::numbers::pi * (((radius + top) * std::hypot(height, top - radius)) + (radius * radius) + (top * top)); }
};

struct Lofted {
    rhino_status status;
    std::vector<std::unique_ptr<ON_Geometry>> pieces;
};

auto lofted(const rhino_loft& loft, const Frustum& frustum) -> Lofted {
    const ON_ArcCurve lower{ON_Circle{ON_Plane::World_xy, frustum.radius}};
    const ON_ArcCurve upper{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, frustum.height}, ON_3dVector::ZAxis}, frustum.top}};
    const std::array sections{
        rhino_loft_section{.curve = &lower, .brep = nullptr, .plane = {}, .seam = ON_UNSET_VALUE, .trim = 0, .reversed = false, .planar = false, .reserved = {}},
        rhino_loft_section{.curve = &upper, .brep = nullptr, .plane = {}, .seam = ON_UNSET_VALUE, .trim = 0, .reversed = false, .planar = false, .reserved = {}}
    };
    ON_SimpleArray<ON_Geometry*> pieces;
    const auto status = rhino_loft_create(&loft, sections.data(), sections.size(), &pieces);
    return {.status = status, .pieces = pieces | std::views::transform([](ON_Geometry* piece) static { return std::unique_ptr<ON_Geometry>{piece}; }) | std::ranges::to<std::vector>()};
}

auto enclosed(const Lofted& made) -> double {
    REQUIRE(made.status == rhino_status_done);
    REQUIRE(made.pieces.size() == 1U);
    const auto* brep = ON_Brep::Cast(made.pieces.front().get());
    REQUIRE(brep != nullptr);
    REQUIRE(brep->IsSolid());
    ON_MassProperties volume;
    REQUIRE(brep->VolumeMassProperties(volume));
    return std::abs(volume.m_mass);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Straightening a surface removes a tangent jump within tolerance at its double knot", "[modeling][surface]") {
    const auto surface = creased(1.0e-4);
    std::unique_ptr<ON_Geometry> result;
    REQUIRE(rhino_fit_create(&surface, rhino_fit_kind_straighten, straightening, std::out_ptr(result)) == rhino_status_done);
    const auto* straightened = ON_Surface::Cast(result.get());
    REQUIRE(straightened != nullptr);
    ON_3dPoint at;
    ON_3dVector left;
    ON_3dVector right;
    ON_3dVector transverse;
    REQUIRE(straightened->Ev1Der(0.5, 0.5, at, left, transverse, 2));
    REQUIRE(straightened->Ev1Der(0.5, 0.5, at, right, transverse, 1));
    CHECK_THAT(std::atan2(ON_CrossProduct(left, right).Length(), left * right), Catch::Matchers::WithinAbs(0.0, 1.0e-7));
}

TEST_CASE("Straightening a surface declines a crease beyond tolerance without a result", "[modeling][surface]") {
    const auto surface = creased(1.0e-2);
    ON_Point sentinel;
    void* output = &sentinel;
    CHECK(rhino_fit_create(&surface, rhino_fit_kind_straighten, straightening, &output) == rhino_status_declined);
    CHECK(output == nullptr);
}

TEST_CASE("A solid straight loft between concentric circles encloses the volume of their frustum", "[modeling][loft]") {
    const auto [radius, top, height] = GENERATE(table<double, double, double>({{1.25, 1.25, 2.5}, {3.5, 2.0, 9.0}, {1.25, 2.0, 2.5}}));
    const Frustum frustum{.radius = radius, .top = top, .height = height};
    CAPTURE(radius, top, height);
    CHECK_THAT(enclosed(lofted(solid(rhino_loft_kind_straight, rhino_loft_simplification_none, 0.0), frustum)), Catch::Matchers::WithinRel(frustum.volume(), tolerance));
}

TEST_CASE("A refitted solid loft requested away from the main thread with no active document encloses its frustum within its surface area times the refit tolerance", "[modeling][loft]") {
    const auto kind = GENERATE(rhino_loft_kind_straight, rhino_loft_kind_normal);
    const auto [radius, top, height] = GENERATE(table<double, double, double>({{1.25, 2.0, 2.5}, {3.5, 2.0, 9.0}}));
    const Frustum frustum{.radius = radius, .top = top, .height = height};
    CAPTURE(kind, radius, top, height);
    REQUIRE(RhinoApp().ActiveDoc() == nullptr);
    Lofted made{};
    std::jthread{[&] { made = lofted(solid(kind, rhino_loft_simplification_refit, tolerance), frustum); }}.join();
    CHECK_THAT(enclosed(made), Catch::Matchers::WithinAbs(frustum.volume(), frustum.area() * tolerance));
}
