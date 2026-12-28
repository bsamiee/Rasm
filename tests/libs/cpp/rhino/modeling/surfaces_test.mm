#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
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
constexpr double straightening = 1.0e-3;

// --- [TYPES] ---------------------------------------------------------------------------

struct Frustum {
    double radius;
    double top;
    double height;

    auto volume() const -> double { return std::numbers::pi * height * ((radius * radius) + (radius * top) + (top * top)) / 3.0; }

    auto area() const -> double { return std::numbers::pi * (((radius + top) * std::hypot(height, top - radius)) + (radius * radius) + (top * top)); }
};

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

auto section(const ON_ArcCurve& curve [[clang::lifetimebound]], double seam = ON_UNSET_VALUE) -> rhino_loft_section {
    return {.curve = &curve, .brep = nullptr, .plane = {}, .seam = seam, .trim = 0, .reversed = false, .planar = false, .reserved = {}};
}

auto loft(rhino_loft_kind kind, rhino_loft_simplification simplification, const Frustum& frustum) -> std::expected<std::vector<std::unique_ptr<ON_Geometry>>, rhino_status> {
    const auto request = request_of(kind, simplification);
    const ON_ArcCurve lower{ON_Circle{ON_Plane::World_xy, frustum.radius}};
    const ON_ArcCurve upper{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, frustum.height}, ON_3dVector::ZAxis}, frustum.top}};
    const std::array sections{section(lower), section(upper)};
    @autoreleasepool {
        std::vector<std::unique_ptr<ON_Geometry>> result;
        std::int32_t refused{};
        const auto status = rhino_loft_create(&request, sections.data(), sections.size(), test::taking_geometry(result), &refused);
        return status == rhino_status_done ? std::expected<std::vector<std::unique_ptr<ON_Geometry>>, rhino_status>{std::move(result)} : std::unexpected{status};
    }
}

auto enclosed(const std::expected<std::vector<std::unique_ptr<ON_Geometry>>, rhino_status>& made) -> double {
    REQUIRE(made);
    REQUIRE(made->size() == 1U);
    const auto* brep = ON_Brep::Cast(made->front().get());
    REQUIRE(brep != nullptr);
    REQUIRE(brep->IsSolid());
    ON_MassProperties volume;
    REQUIRE(brep->VolumeMassProperties(volume));
    return std::abs(volume.m_mass);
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
    test::expect_geometry_refusal(rhino_status_declined, [&](ON_Geometry*& output) { return rhino_fit_create(&surface, rhino_fit_kind_straighten, straightening, &output); });
}

TEST_CASE("A solid straight loft between concentric circles encloses the volume of their frustum", "[modeling][loft]") {
    const auto frustum = GENERATE(Frustum{.radius = 1.25, .top = 1.25, .height = 2.5}, Frustum{.radius = 3.5, .top = 2.0, .height = 9.0}, Frustum{.radius = 1.25, .top = 2.0, .height = 2.5});
    CAPTURE(frustum.radius, frustum.top, frustum.height);
    CHECK_THAT(enclosed(loft(rhino_loft_kind_straight, rhino_loft_simplification_none, frustum)), Catch::Matchers::WithinRel(frustum.volume(), tolerance));
}

TEST_CASE("A refitted solid loft requested away from the main thread with no active document encloses its frustum within its surface area times the refit tolerance", "[isolated][modeling][loft]") {
    const auto kind = GENERATE(rhino_loft_kind_straight, rhino_loft_kind_normal);
    const auto frustum = GENERATE(Frustum{.radius = 1.25, .top = 2.0, .height = 2.5}, Frustum{.radius = 3.5, .top = 2.0, .height = 9.0});
    CAPTURE(kind, frustum.radius, frustum.top, frustum.height);
    REQUIRE(RhinoApp().ActiveDoc() == nullptr);
    const auto made = test::off_main_thread(loft, kind, rhino_loft_simplification_refit, frustum);
    CHECK_THAT(enclosed(made), Catch::Matchers::WithinAbs(frustum.volume(), frustum.area() * tolerance));
}

TEST_CASE("A loft names the section whose seam lies off its curve and hands over nothing", "[modeling][loft]") {
    const auto request = request_of(rhino_loft_kind_normal, rhino_loft_simplification_none);
    const std::array circles{
        ON_ArcCurve{ON_Circle{ON_Plane::World_xy, 1.0}},
        ON_ArcCurve{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, 1.0}, ON_3dVector::ZAxis}, 2.0}},
        ON_ArcCurve{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, 2.0}, ON_3dVector::ZAxis}, 1.0}}
    };
    const auto off = GENERATE(0UZ, 1UZ, 2UZ);
    const auto sections = std::views::indices(circles.size())
                          | std::views::transform([&](std::size_t index) { return section(circles[index], index == off ? circles[index].Domain().Max() + 1.0 : ON_UNSET_VALUE); })
                          | std::ranges::to<std::vector>();
    CAPTURE(off);
    std::vector<std::unique_ptr<ON_Geometry>> result;
    std::int32_t refused{};
    CHECK(rhino_loft_create(&request, sections.data(), sections.size(), test::taking_geometry(result), &refused) == rhino_status_out_of_range);
    CHECK(std::cmp_equal(refused, off));
    CHECK(result.empty());
}
