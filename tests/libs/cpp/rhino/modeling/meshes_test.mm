#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <functional>
#include <initializer_list>
#include <memory>
#include <numbers>
#include <ranges>
#include <vector>

#include "catch2/string_makers.hpp"
#include "catch2/tolerance.hpp"
#include "rhino/library_session.hpp"
#include "rhino/modeling/meshes.h"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Combined {
    std::vector<std::unique_ptr<ON_Mesh>> pieces;
    rhino_status status;
    unsigned publications;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_mesh(const ON_BoundingBox& box) -> std::unique_ptr<ON_Mesh> {
    std::array corners{box.Corner(0, 0, 0), box.Corner(1, 0, 0), box.Corner(1, 1, 0), box.Corner(0, 1, 0), box.Corner(0, 0, 1), box.Corner(1, 0, 1), box.Corner(1, 1, 1), box.Corner(0, 1, 1)};
    std::unique_ptr<ON_Mesh> mesh{RhinoMeshBox(corners.data(), 1, 1, 1)};
    REQUIRE(mesh != nullptr);
    return mesh;
}

auto combined(rhino_mesh_boolean_kind kind, rhino_cancellation cancellation = {}) -> Combined {
    const auto lower = box_mesh(ON_BoundingBox{ON_3dPoint::Origin, ON_3dPoint{4.0, 5.0, 6.0}});
    const auto upper = box_mesh(ON_BoundingBox{ON_3dPoint{1.25, 2.0, 3.0}, ON_3dPoint{6.25, 6.0, 8.0}});
    ON_SimpleArray<const ON_Mesh*> first;
    ON_SimpleArray<const ON_Mesh*> second;
    first.Append(lower.get());
    second.Append(upper.get());
    const rhino_mesh_boolean request{
        .kind = kind, .completes_open_cuts = false, .resolves_self_intersections = false, .reserved = {}, .tolerance = 1.0e-6, .overlap_tolerance = 1.0e-6, .cancellation = cancellation
    };
    unsigned publications{};
    ON_SimpleArray<ON_Mesh*> pieces;
    const auto status = rhino_mesh_boolean_create(&first, &second, &request, &pieces, test::counting_rows(publications));
    return {.pieces = {pieces.begin(), pieces.end()}, .status = status, .publications = publications};
}

auto unwelded(std::initializer_list<std::initializer_list<ON_3dPoint>> faces) -> ON_Mesh {
    ON_Mesh mesh;
    std::ranges::for_each(faces, [&mesh](auto corners) {
        const auto first = mesh.VertexCount();
        std::ranges::for_each(corners, [&mesh](const ON_3dPoint& corner) { REQUIRE(mesh.SetVertex(mesh.VertexCount(), corner)); });
        const bool added = corners.size() == 3UZ ? mesh.SetTriangle(mesh.FaceCount(), first, first + 1, first + 2) : mesh.SetQuad(mesh.FaceCount(), first, first + 1, first + 2, first + 3);
        REQUIRE(added);
    });
    return mesh;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A mesh boolean of two overlapping boxes counts their overlap volume once per operation", "[modeling][mesh]") {
    constexpr double overlap = (4.0 - 1.25) * (5.0 - 2.0) * (6.0 - 3.0);
    const auto [kind, volume] = GENERATE_COPY(table<rhino_mesh_boolean_kind, double>(
        {{rhino_mesh_boolean_kind_union, (4.0 * 5.0 * 6.0) + (5.0 * 4.0 * 5.0) - overlap},
            {rhino_mesh_boolean_kind_difference, (4.0 * 5.0 * 6.0) - overlap},
            {rhino_mesh_boolean_kind_intersection, overlap}}));
    CAPTURE(kind);
    const auto [pieces, status, publications] = combined(kind);
    REQUIRE(status == rhino_status_done);
    CHECK(publications == 1U);
    REQUIRE_FALSE(pieces.empty());
    const auto volumes = pieces | std::views::transform([](const auto& mesh) static {
        REQUIRE(mesh != nullptr);
        REQUIRE(mesh->IsClosed());
        ON_MassProperties properties;
        REQUIRE(mesh->VolumeMassProperties(properties));
        return std::abs(properties.m_mass);
    });
    CHECK_THAT(std::ranges::fold_left(volumes, 0.0, std::plus{}), Catch::Matchers::WithinAbs(volume, 1.0e-5));
}

TEST_CASE("A mesh boolean cancelled before it runs publishes neither meshes nor facts", "[modeling][mesh]") {
    const auto [pieces, status, publications] = combined(rhino_mesh_boolean_kind_union, {.context = nullptr, .requested = [](void*) static { return true; }});
    CHECK(status == rhino_status_declined);
    CHECK(pieces.empty());
    CHECK(publications == 0U);
}

TEST_CASE("Gaussian defect counts each seam once while preserving all per-corner samples", "[modeling][mesh]") {
    const ON_3dPoint right{2.0, 0.0, 0.0};
    const ON_3dPoint far{2.0, 2.0, 0.0};
    const ON_3dPoint left{0.0, 2.0, 0.0};
    const ON_3dPoint apex{1.0, 1.0, 2.0};
    const auto pyramid = unwelded({{ON_3dPoint::Origin, left, far, right}, {left, ON_3dPoint::Origin, apex}, {far, left, apex}, {right, far, apex}, {ON_3dPoint::Origin, right, apex}});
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
    const auto mesh = unwelded({{ON_3dPoint::Origin, ON_3dPoint{width, 0.0, 0.0}, opposite}, {ON_3dPoint::Origin, opposite, ON_3dPoint{0.0, height, 0.0}}});
    ON_SimpleArray<double> cells;
    double defect{};
    REQUIRE(rhino_mesh_field_read(&mesh, field, &cells, &defect) == rhino_status_done);
    const auto fractions = cells | std::views::transform([](double cell) static { return cell / (width * height); }) | std::ranges::to<std::vector>();
    CHECK_THAT(fractions, Catch::Matchers::RangeEquals(shares, test::Tolerance{.absolute = ON_ZERO_TOLERANCE}));
}

TEST_CASE("Voronoi areas refuse a mesh holding a quad", "[modeling][mesh]") {
    const auto mesh = unwelded({{ON_3dPoint::Origin, ON_3dPoint{3.0, 0.0, 0.0}, ON_3dPoint{3.0, 2.0, 0.0}, ON_3dPoint{0.0, 2.0, 0.0}}});
    ON_SimpleArray<double> cells;
    double defect{};
    CHECK(rhino_mesh_field_read(&mesh, rhino_mesh_field_voronoi, &cells, &defect) == rhino_status_mismatched);
    CHECK(cells.Count() == 0);
}
