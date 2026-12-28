#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/breps.h"
#include "rhino/modeling/surfaces.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr double tolerance = 1.0e-6;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto through(ON_2dPoint uv, const ON_3dPoint& target) -> rhino_bend_constraint {
    return {.kind = rhino_bend_constraint_kind_point, .trim_or_side = 0, .geometry = nullptr, .uv = {.x = uv.x, .y = uv.y}, .point = std::bit_cast<rhino_point>(target)};
}

auto bend_of(std::span<const rhino_bend_constraint> constraints [[clang::lifetimebound]]) -> rhino_face_bend {
    return {.constraints = constraints.data(), .constraint_count = constraints.size(), .tolerance = tolerance, .seconds = 0.0, .cancellation = {}, .face = 0, .reserved = 0U};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Combining coincident seam marks joins both faces along one shared seam without losing area", "[modeling][brep]") {
    ON_PlaneSurface first{ON_Plane::World_xy};
    const ON_Interval width{0.0, 2.0};
    const ON_Interval height{0.0, 3.0};
    REQUIRE(first.SetExtents(0, width, true));
    REQUIRE(first.SetExtents(1, height, true));
    ON_PlaneSurface second{first};
    const auto seam = width.Max();
    REQUIRE(second.SetExtents(0, ON_Interval{seam, 2.0 * width.Length()}, true));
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
        test::expect_geometry_refusal(rhino_status_mismatched, [&](void*& output) { return rhino_brep_edit_apply(split.get(), &shortened, &output, &complete); });
        CHECK_FALSE(complete);
    }
}

TEST_CASE("Bending a face through an interior point holds the entire boundary in place", "[modeling][brep]") {
    ON_PlaneSurface patch{ON_Plane::World_xy};
    REQUIRE(patch.SetExtents(0, ON_Interval{0.0, 4.0}, true));
    REQUIRE(patch.SetExtents(1, ON_Interval{0.0, 10.0}, true));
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

TEST_CASE("A refused brep edit names the row that caused it", "[modeling][brep]") {
    ON_PlaneSurface patch{ON_Plane::World_xy};
    REQUIRE(patch.SetExtents(0, ON_Interval{0.0, 4.0}, true));
    REQUIRE(patch.SetExtents(1, ON_Interval{0.0, 10.0}, true));
    const std::unique_ptr<ON_Brep> brep{patch.BrepForm()};
    REQUIRE(brep != nullptr);
    SECTION("A bend names the point outside the face") {
        const std::array constraints{through(ON_2dPoint{1.0, 1.0}, ON_3dPoint{1.0, 1.0, 0.5}), through(ON_2dPoint{-1.0, 1.0}, ON_3dPoint{-1.0, 1.0, 0.5})};
        const auto bend = bend_of(constraints);
        std::int32_t refused{};
        test::expect_geometry_refusal(rhino_status_out_of_range, [&](void*& output) { return rhino_brep_face_bend(brep.get(), &bend, &output, &refused); });
        CHECK(refused == 1);
    }
    SECTION("An edge chain names the missing trim, and then the sample past its end") {
        const auto link = [](std::int32_t trim) static { return rhino_edge_chain_link{.trim = trim, .reversed = false, .reserved = {}}; };
        const auto [trims, positions, link_refused, sample_refused] = GENERATE_COPY(table<std::array<std::int32_t, 2>, std::array<double, 2>, std::int32_t, std::int32_t>(
            {{std::array{0, brep->m_T.Count()}, std::array{0.0, 1.0}, 1, -1}, {std::array{0, 1}, std::array{0.0, 1.5}, -1, 1}}));
        const std::array chain{link(trims[0]), link(trims[1])};
        unsigned deliveries{};
        rhino_edge_chain_refusal refusal{};
        const auto status =
            rhino_edge_chain_evaluate(brep.get(), chain.data(), chain.size(), rhino_tangent_direction_automatic, positions.data(), positions.size(), test::counting_rows(deliveries), &refusal);
        CHECK(status == rhino_status_out_of_range);
        CHECK(deliveries == 0U);
        CHECK(refusal.link == link_refused);
        CHECK(refusal.sample == sample_refused);
    }
    SECTION("A brep whose trim names a missing edge is refused before Rhino reads it") {
        brep->m_T[0].m_ei = brep->m_E.Count();
        const std::array constraints{through(ON_2dPoint{1.0, 1.0}, ON_3dPoint{1.0, 1.0, 0.5})};
        const auto bend = bend_of(constraints);
        const rhino_brep_edit unnest{.kind = rhino_brep_edit_kind_unnest, .reserved = 0U, .data = {.unnest = {.curves = rhino_unnest_curves_both, .extract_single_segments = false, .reserved = {}}}};
        std::int32_t refused{};
        test::expect_geometry_refusal(rhino_status_invalid, [&](void*& output) { return rhino_brep_face_bend(brep.get(), &bend, &output, &refused); });
        test::expect_geometry_refusal(rhino_status_invalid, [&](void*& output) { return rhino_brep_edit_apply(brep.get(), &unnest, &output, nullptr); });
        test::expect_geometry_refusal(rhino_status_invalid, [&](void*& output) { return rhino_fit_create(brep.get(), rhino_fit_kind_straighten, tolerance, &output); });
    }
}
