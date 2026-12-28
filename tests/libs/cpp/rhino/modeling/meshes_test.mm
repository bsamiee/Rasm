#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <numbers>
#include <ranges>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/meshes.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"
#include "testing/tolerance.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mesh_boolean_result {
    test::Geometry_batch<ON_Mesh> meshes;
    unsigned publications{};
    rhino_status status{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_mesh(const ON_BoundingBox& box) -> std::unique_ptr<ON_Mesh> {
    auto corners = test::box_corners(box);
    std::unique_ptr<ON_Mesh> mesh{RhinoMeshBox(corners.data(), 1, 1, 1)};
    REQUIRE(mesh != nullptr);
    return mesh;
}

auto combine(const ON_BoundingBox& lower, const ON_BoundingBox& upper, rhino_mesh_boolean_kind kind, rhino_cancellation cancellation = {}) -> Mesh_boolean_result {
    const auto lower_mesh = box_mesh(lower);
    const auto upper_mesh = box_mesh(upper);
    ON_SimpleArray<const ON_Mesh*> first{1};
    ON_SimpleArray<const ON_Mesh*> second{1};
    first.Append(lower_mesh.get());
    second.Append(upper_mesh.get());
    const rhino_mesh_boolean request{
        .kind = kind, .completes_open_cuts = false, .resolves_self_intersections = false, .reserved = {}, .tolerance = 1.0e-6, .overlap_tolerance = 1.0e-6, .cancellation = cancellation
    };
    Mesh_boolean_result result;
    result.status = rhino_mesh_boolean_create(&first, &second, &request, &result.meshes.pieces, test::counting_rows(result.publications));
    return result;
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto overlapping_boxes() -> std::array<ON_BoundingBox, 2> {
    return {ON_BoundingBox{ON_3dPoint::Origin, ON_3dPoint{4.0, 5.0, 6.0}}, ON_BoundingBox{ON_3dPoint{1.25, 2.0, 3.0}, ON_3dPoint{6.25, 6.0, 8.0}}};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A mesh boolean of two overlapping boxes counts their overlap volume once per operation", "[modeling][mesh]") {
    const auto [lower, upper] = overlapping_boxes();
    ON_BoundingBox intersection{lower};
    intersection.Intersection(upper);
    const double overlap = intersection.Volume();
    const auto [kind, volume] = GENERATE_COPY(table<rhino_mesh_boolean_kind, double>(
        {{rhino_mesh_boolean_kind_union, lower.Volume() + upper.Volume() - overlap}, {rhino_mesh_boolean_kind_difference, lower.Volume() - overlap}, {rhino_mesh_boolean_kind_intersection, overlap}}));
    CAPTURE(kind);
    const auto [result, publications, status] = combine(lower, upper, kind);
    REQUIRE(status == rhino_status_done);
    CHECK(publications == 1U);
    REQUIRE(result.pieces.Count() > 0);
    const auto actual = std::ranges::fold_left(result.pieces, 0.0, [](double total, const ON_Mesh* mesh) static {
        REQUIRE(mesh != nullptr);
        REQUIRE(mesh->IsClosed());
        ON_MassProperties properties;
        REQUIRE(mesh->VolumeMassProperties(properties));
        return total + std::abs(properties.m_mass);
    });
    CHECK_THAT(actual, Catch::Matchers::WithinAbs(volume, 1.0e-5));
}

TEST_CASE("A mesh boolean cancelled before it runs publishes neither meshes nor facts", "[modeling][mesh]") {
    const auto [lower, upper] = overlapping_boxes();
    const auto [result, publications, status] = combine(lower, upper, rhino_mesh_boolean_kind_union, {.context = nullptr, .requested = [](void*) static noexcept { return true; }});
    CHECK(status == rhino_status_declined);
    CHECK(result.pieces.Count() == 0);
    CHECK(publications == 0U);
}

TEST_CASE("Gaussian defect counts each seam once while preserving all per-corner samples", "[modeling][mesh]") {
    const ON_3dPoint right{2.0, 0.0, 0.0};
    const ON_3dPoint far{2.0, 2.0, 0.0};
    const ON_3dPoint left{0.0, 2.0, 0.0};
    const ON_3dPoint apex{1.0, 1.0, 2.0};
    const auto pyramid = test::unwelded_mesh(std::array{ON_3dPoint::Origin, left, far, right},
        std::array{left, ON_3dPoint::Origin, apex},
        std::array{far, left, apex},
        std::array{right, far, apex},
        std::array{ON_3dPoint::Origin, right, apex});
    ON_SimpleArray<double> samples;
    double defect{};
    REQUIRE(rhino_mesh_field_read(&pyramid, rhino_mesh_field_gaussian, &samples, &defect) == rhino_status_done);
    REQUIRE(samples.Count() == pyramid.VertexCount());
    CHECK(std::ranges::all_of(samples, ON_IsValidPositiveNumber));
    CHECK_THAT(defect, Catch::Matchers::WithinAbs(4.0 * std::numbers::pi, ON_ZERO_TOLERANCE));
}

TEST_CASE("Voronoi areas of an unwelded rectangle give each right-angle corner a quarter and each acute corner an eighth of its area", "[modeling][mesh]") {
    constexpr double width = 1.5;
    constexpr double height = 7.0;
    const auto [field, shares] = GENERATE(table<rhino_mesh_field, std::vector<double>>(
        {{rhino_mesh_field_voronoi, {1.0 / 8.0, 1.0 / 4.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 4.0}}, {rhino_mesh_field_topology_voronoi, {1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0}}}));
    CAPTURE(field);
    const ON_3dPoint opposite{width, height, 0.0};
    const auto mesh = test::unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{width, 0.0, 0.0}, opposite}, std::array{ON_3dPoint::Origin, opposite, ON_3dPoint{0.0, height, 0.0}});
    ON_SimpleArray<double> cells;
    double defect{};
    REQUIRE(rhino_mesh_field_read(&mesh, field, &cells, &defect) == rhino_status_done);
    const auto fractions = cells | std::views::transform([](double cell) static { return cell / (width * height); });
    CHECK_THAT(fractions, Catch::Matchers::RangeEquals(shares, test::Tolerance{.absolute = ON_ZERO_TOLERANCE}));
}

TEST_CASE("Voronoi areas refuse a mesh holding a quad", "[modeling][mesh]") {
    const auto mesh = test::unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{3.0, 0.0, 0.0}, ON_3dPoint{3.0, 2.0, 0.0}, ON_3dPoint{0.0, 2.0, 0.0}});
    ON_SimpleArray<double> cells;
    double defect{};
    CHECK(rhino_mesh_field_read(&mesh, rhino_mesh_field_voronoi, &cells, &defect) == rhino_status_mismatched);
    CHECK(cells.Count() == 0);
}
