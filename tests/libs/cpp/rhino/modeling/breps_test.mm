#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/breps.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sheet(const ON_Interval& u, const ON_Interval& v) -> ON_PlaneSurface {
    ON_PlaneSurface surface{ON_Plane::World_xy};
    REQUIRE(surface.SetExtents(0, u, true));
    REQUIRE(surface.SetExtents(1, v, true));
    return surface;
}

auto through(ON_2dPoint uv, const ON_3dPoint& target) -> rhino_bend_constraint {
    return {.kind = rhino_bend_constraint_kind_point, .trim_or_side = 0, .geometry = nullptr, .uv = {.x = uv.x, .y = uv.y}, .point = std::bit_cast<rhino_point>(target)};
}

auto bend_of(std::span<const rhino_bend_constraint> constraints [[clang::lifetimebound]]) -> rhino_face_bend {
    return {.constraints = constraints.data(), .constraint_count = constraints.size(), .tolerance = tolerance, .seconds = 0.0, .cancellation = {}, .face = 0, .reserved = 0U};
}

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

TEST_CASE("Combining coincident seam marks joins both faces along one shared seam without losing area", "[modeling][brep]") {
    const ON_Interval width{0.0, 2.0};
    const ON_Interval height{0.0, 3.0};
    const auto seam = width.Max();
    const auto first = sheet(width, height);
    const auto second = sheet(ON_Interval{seam, 2.0 * width.Length()}, height);
    std::unique_ptr<ON_Brep> split{first.BrepForm()};
    const std::unique_ptr<ON_Brep> adjacent{second.BrepForm()};
    REQUIRE(split != nullptr);
    REQUIRE(adjacent != nullptr);
    split->Append(*adjacent);
    const auto points = split->m_V | std::views::transform([](const ON_BrepVertex& vertex) static { return vertex.Point(); });
    const auto vertices =
        points | std::views::transform([&points](const ON_3dPoint& point) { return 1 + static_cast<int>(std::ranges::find(points, point) - points.begin()); }) | std::ranges::to<std::vector>();
    const auto edges = split->m_E | std::views::enumerate | std::views::transform([seam](const auto& indexed) {
        const auto& [index, edge] = indexed;
        return std::abs(edge.PointAtStart().x - seam) <= tolerance && std::abs(edge.PointAtEnd().x - seam) <= tolerance ? 1 : static_cast<int>(index) + 2;
    }) | std::ranges::to<std::vector>();
    const rhino_brep_edit edit{
        .kind = rhino_brep_edit_kind_combine,
        .reserved = 0U,
        .data = {.combine = {.vertex_marks = vertices.data(), .edge_marks = edges.data(), .vertex_count = vertices.size(), .edge_count = edges.size(), .tolerance = tolerance}}
    };
    std::unique_ptr<ON_Geometry> result;
    bool complete{};
    REQUIRE(rhino_brep_edit_apply(split.get(), &edit, std::out_ptr(result), &complete) == rhino_status_done);
    CHECK(complete);
    const auto* joined = ON_Brep::Cast(result.get());
    REQUIRE(joined != nullptr);
    REQUIRE(joined->IsValidTopology());
    CHECK(std::ranges::count_if(joined->m_E, [](const ON_BrepEdge& edge) static { return edge.m_ti.Count() == 2; }) == 1);
    ON_MassProperties area;
    REQUIRE(joined->AreaMassProperties(area));
    CHECK_THAT(area.m_mass, Catch::Matchers::WithinAbs((width.Length() + second.Domain(0).Length()) * height.Length(), tolerance));
}

TEST_CASE("Bending a face through an interior point holds the entire boundary in place", "[modeling][brep]") {
    auto patch = sheet(ON_Interval{0.0, 4.0}, ON_Interval{0.0, 10.0});
    REQUIRE(patch.SetDomain(0, 0.0, 1.0));
    REQUIRE(patch.SetDomain(1, 0.0, 1.0));
    ON_NurbsSurface surface;
    REQUIRE(patch.GetNurbForm(surface) != 0);
    const std::unique_ptr<ON_Brep> brep{surface.BrepForm()};
    REQUIRE(brep != nullptr);
    const auto height = GENERATE(-0.5, 1.0);
    const auto u = patch.Domain(0);
    const auto v = patch.Domain(1);
    auto target = patch.PointAt(u.Mid(), v.Mid());
    target.z = height;
    const std::array constraints{through(ON_2dPoint{u.Mid(), v.Mid()}, target)};
    const auto bend = bend_of(constraints);
    std::unique_ptr<ON_Geometry> result;
    std::int32_t refused{};
    REQUIRE(rhino_brep_face_bend(brep.get(), &bend, std::out_ptr(result), &refused) == rhino_status_done);
    CHECK(refused == -1);
    const auto* bent = ON_Surface::Cast(result.get());
    REQUIRE(bent != nullptr);
    CAPTURE(height);
    CHECK_THAT(bent->PointAt(u.Mid(), v.Mid()).DistanceTo(target), Catch::Matchers::WithinAbs(0.0, tolerance));
    std::ranges::for_each(std::views::indices(11), [&](int step) {
        const auto t = step / 10.0;
        const auto x = u.ParameterAt(t);
        const auto y = v.ParameterAt(t);
        std::ranges::for_each(std::array{ON_2dPoint{u.Min(), y}, ON_2dPoint{u.Max(), y}, ON_2dPoint{x, v.Min()}, ON_2dPoint{x, v.Max()}}, [&](ON_2dPoint uv) {
            CAPTURE(uv.x, uv.y);
            CHECK_THAT(bent->PointAt(uv.x, uv.y).DistanceTo(patch.PointAt(uv.x, uv.y)), Catch::Matchers::WithinAbs(0.0, 1.0e-3));
        });
    });
}

TEST_CASE("A brep call that is refused names the row that caused it", "[modeling][brep]") {
    const std::unique_ptr<ON_Brep> brep{sheet(ON_Interval{0.0, 4.0}, ON_Interval{0.0, 10.0}).BrepForm()};
    REQUIRE(brep != nullptr);
    SECTION("A bend names the point outside the face") {
        const std::array constraints{through(ON_2dPoint{1.0, 1.0}, ON_3dPoint{1.0, 1.0, 0.5}), through(ON_2dPoint{-1.0, 1.0}, ON_3dPoint{-1.0, 1.0, 0.5})};
        const auto bend = bend_of(constraints);
        std::int32_t refused{};
        test::expect_geometry_refusal(rhino_status_out_of_range, [&](ON_Geometry*& output) { return rhino_brep_face_bend(brep.get(), &bend, &output, &refused); });
        CHECK(refused == 1);
    }
    SECTION("An edge chain names the missing trim, and then the sample past its end") {
        const auto link = [](std::int32_t trim) static { return rhino_edge_chain_link{.trim = trim, .reversed = false, .reserved = {}}; };
        const auto past = brep->m_T.Count();
        const auto [trims, positions, row] =
            GENERATE_COPY(table<std::array<std::int32_t, 2>, std::array<double, 2>, std::int32_t>({{std::array{0, past}, std::array{0.0, 1.0}, 1}, {std::array{0, 1}, std::array{0.0, 1.5}, 3}}));
        const std::array chain{link(trims[0]), link(trims[1])};
        unsigned deliveries{};
        std::int32_t refused{};
        const auto status =
            rhino_edge_chain_evaluate(brep.get(), chain.data(), chain.size(), rhino_tangent_direction_automatic, positions.data(), positions.size(), test::counting_rows(deliveries), &refused);
        CHECK(status == rhino_status_out_of_range);
        CHECK(deliveries == 0U);
        CHECK(refused == row);
    }
    SECTION("A brep whose trim names a missing edge is refused before Rhino reads it") {
        brep->m_T[0].m_ei = brep->m_E.Count();
        const rhino_brep_edit unnest{.kind = rhino_brep_edit_kind_unnest, .data = {.unnest = {.curves = rhino_unnest_curves_both}}};
        test::expect_geometry_refusal(rhino_status_invalid, [&](ON_Geometry*& output) { return rhino_brep_edit_apply(brep.get(), &unnest, &output, nullptr); });
    }
}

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
