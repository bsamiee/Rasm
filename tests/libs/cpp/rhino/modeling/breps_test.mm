#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <memory>
#include <ranges>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/modeling/breps.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Combining coincident seam marks joins both faces along one shared seam without losing area", "[modeling][brep]") {
    ON_PlaneSurface first{ON_Plane::World_xy};
    REQUIRE(first.SetExtents(0, ON_Interval{0.0, 2.0}, true));
    REQUIRE(first.SetExtents(1, ON_Interval{0.0, 3.0}, true));
    ON_PlaneSurface second{first};
    REQUIRE(second.SetExtents(0, ON_Interval{2.0, 4.0}, true));
    std::unique_ptr<ON_Brep> split{first.BrepForm()};
    const std::unique_ptr<ON_Brep> adjacent{second.BrepForm()};
    REQUIRE(split != nullptr);
    REQUIRE(adjacent != nullptr);
    split->Append(*adjacent);
    const auto vertices = std::views::indices(split->m_V.Count()) | std::views::transform([&](int index) {
        const auto point = split->m_V[index].Point();
        return 1 + static_cast<int>(std::lround(point.x + 5.0 * point.y));
    }) | std::ranges::to<std::vector>();
    const auto edges = std::views::indices(split->m_E.Count()) | std::views::transform([&](int index) {
        const auto& edge = split->m_E[index];
        return std::abs(edge.PointAtStart().x - 2.0) <= tolerance && std::abs(edge.PointAtEnd().x - 2.0) <= tolerance ? 1 : index + 2;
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
        CHECK(std::ranges::count_if(std::views::indices(joined->m_E.Count()), [joined](int index) { return joined->m_E[index].m_ti.Count() == 2; }) == 1);
        ON_MassProperties area;
        REQUIRE(joined->AreaMassProperties(area));
        CHECK_THAT(area.m_mass, Catch::Matchers::WithinAbs(4.0 * 3.0, tolerance));
    }
    SECTION("A missing vertex or edge mark cannot produce a completed edit") {
        const auto [vertex_shortfall, edge_shortfall] = GENERATE(table<std::size_t, std::size_t>({{1UZ, 0UZ}, {0UZ, 1UZ}}));
        CAPTURE(vertex_shortfall, edge_shortfall);
        const auto shortened = combine(vertices.size() - vertex_shortfall, edges.size() - edge_shortfall);
        bool complete = true;
        void* output = split.get();
        CHECK(rhino_brep_edit_apply(split.get(), &shortened, &output, &complete) == rhino_status_mismatched);
        CHECK_FALSE(complete);
        CHECK(output == nullptr);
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
    const rhino_bend_constraint point{.kind = rhino_bend_constraint_kind_point, .trim_or_side = 0, .geometry = nullptr, .uv = {.x = 0.5, .y = 0.5}, .point = {.x = 2.0, .y = 5.0, .z = height}};
    const rhino_brep_edit edit{
        .kind = rhino_brep_edit_kind_bend_face, .reserved = 0U, .data = {.bend = {.constraints = &point, .constraint_count = 1U, .tolerance = tolerance, .seconds = 0.0, .face = 0, .reserved = 0U}}
    };
    std::unique_ptr<ON_Geometry> result;
    REQUIRE(rhino_brep_edit_apply(brep.get(), &edit, std::out_ptr(result), nullptr) == rhino_status_done);
    const auto* bent = ON_Surface::Cast(result.get());
    REQUIRE(bent != nullptr);
    CHECK_THAT(bent->PointAt(0.5, 0.5).DistanceTo(ON_3dPoint{2.0, 5.0, height}), Catch::Matchers::WithinAbs(0.0, tolerance));
    std::ranges::for_each(std::views::indices(11), [&](int step) {
        const auto t = step / 10.0;
        std::ranges::for_each(std::array{0.0, 1.0}, [&](double fixed) {
            CHECK_THAT(bent->PointAt(fixed, t).DistanceTo(patch.PointAt(fixed, t)), Catch::Matchers::WithinAbs(0.0, 1.0e-3));
            CHECK_THAT(bent->PointAt(t, fixed).DistanceTo(patch.PointAt(t, fixed)), Catch::Matchers::WithinAbs(0.0, 1.0e-3));
        });
    });
}
