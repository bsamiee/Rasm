#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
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
#include "rhino/modeling/breps.h"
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

auto sheet(const ON_Interval& u, const ON_Interval& v) -> ON_PlaneSurface {
    ON_PlaneSurface surface{ON_Plane::World_xy};
    REQUIRE(surface.SetExtents(0, u, true));
    REQUIRE(surface.SetExtents(1, v, true));
    return surface;
}

auto loft(rhino_loft_kind kind, rhino_loft_simplification simplification, const Frustum& frustum) -> std::expected<std::vector<std::unique_ptr<ON_Geometry>>, rhino_status> {
    constexpr rhino_loft_end natural{
        .point = {}, .condition = rhino_loft_condition_natural, .direction = rhino_tangent_direction_automatic, .has_point = false, .matches_tangent = false, .reserved = {}
    };
    const rhino_loft request{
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
    const auto section = [](const ON_ArcCurve& curve) static {
        return rhino_loft_section{.curve = &curve, .brep = nullptr, .plane = {}, .seam = ON_UNSET_VALUE, .trim = 0, .reversed = false, .planar = false, .reserved = {}};
    };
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
    const auto combine = [&vertices, &edges](std::size_t vertex_count, std::size_t edge_count) {
        return rhino_brep_edit{
            .kind = rhino_brep_edit_kind_combine,
            .reserved = 0U,
            .data = {.combine = {.vertex_marks = vertices.data(), .edge_marks = edges.data(), .vertex_count = vertex_count, .edge_count = edge_count, .tolerance = tolerance}}
        };
    };
    SECTION("Both trims share one seam") {
        const auto edit = combine(vertices.size(), edges.size());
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
    SECTION("A missing vertex or edge mark cannot produce a completed edit") {
        const auto [vertex_shortfall, edge_shortfall] = GENERATE(table<std::size_t, std::size_t>({{1UZ, 0UZ}, {0UZ, 1UZ}}));
        CAPTURE(vertex_shortfall, edge_shortfall);
        const auto shortened = combine(vertices.size() - vertex_shortfall, edges.size() - edge_shortfall);
        bool complete = true;
        test::expect_geometry_refusal(rhino_status_mismatched, [&](ON_Geometry*& output) { return rhino_brep_edit_apply(split.get(), &shortened, &output, &complete); });
        CHECK_FALSE(complete);
    }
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
    const rhino_bend_constraint point{
        .kind = rhino_bend_constraint_kind_point, .trim_or_side = 0, .geometry = nullptr, .uv = {.x = u.Mid(), .y = v.Mid()}, .point = std::bit_cast<rhino_point>(target)
    };
    const rhino_face_bend bend{.constraints = &point, .constraint_count = 1U, .tolerance = tolerance, .seconds = 0.0, .cancellation = {}, .face = 0, .reserved = 0U};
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

TEST_CASE("A brep whose trim names a missing edge is refused before Rhino reads it", "[modeling][brep]") {
    const std::unique_ptr<ON_Brep> brep{sheet(ON_Interval{0.0, 4.0}, ON_Interval{0.0, 10.0}).BrepForm()};
    REQUIRE(brep != nullptr);
    brep->m_T[0].m_ei = brep->m_E.Count();
    const rhino_brep_edit unnest{.kind = rhino_brep_edit_kind_unnest, .data = {.unnest = {.curves = rhino_unnest_curves_both}}};
    test::expect_geometry_refusal(rhino_status_invalid, [&](ON_Geometry*& output) { return rhino_brep_edit_apply(brep.get(), &unnest, &output, nullptr); });
}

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
